#!/usr/bin/env bash
# Behavior tests for a process-event lock holder, or a process identity read,
# that never returns: reconcile must stay bounded, one per home, and say so once.
#
# Each stuck holder is a real live process this test owns, and the unreadable
# identity is a fake `ps` that never answers for one pid. Nothing here touches
# the machine's own claim root or process state.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-stuck-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
STRAYS="$TMP_ROOT/strays"
: > "$STRAYS"

reap_strays() {
  local pid
  while IFS= read -r pid; do
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done < "$STRAYS"
}
trap 'reap_strays; fm_test_cleanup' EXIT

BLOCKER="$TMP_ROOT/blocker.sh"
cat > "$BLOCKER" <<'SH'
#!/usr/bin/env bash
while [ ! -e "$1" ]; do
  [ "$SECONDS" -lt 90 ] || exit 75
  sleep 0.2
done
SH
chmod +x "$BLOCKER"

pe() { FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }

register_blocker() {  # <home> <source-id>
  mkdir -p "$1/state"
  fm_test_track_procevent_home "$1"
  pe "$1" register lavish "$2" -- "$BLOCKER" "$TMP_ROOT/never" >/dev/null \
    || fail "could not register $2"
}

# Hold one lock from a live process that never releases it.
hold_lock() {  # <lock-path>
  local ready="$TMP_ROOT/held.$RANDOM$RANDOM" i=0
  mkdir -p "${1%/*}"
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  FM_STATE_OVERRIDE="$TMP_ROOT/holder-state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    while kill -0 "$4" 2>/dev/null; do sleep 0.2; done
  ' _ "$ROOT" "$1" "$ready" "$$" &
  HOLDER=$!
  printf '%s\n' "$HOLDER" >> "$STRAYS"
  while [ ! -e "$ready" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "could not hold $1"
    sleep 0.1
  done
}

drop_holder() {  # <pid>
  kill -KILL "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

age_lock() { touch -t 202001010000 "$1/pid"; }

returns_within() {  # <seconds> <pid>
  local i=0
  while kill -0 "$2" 2>/dev/null; do
    [ "$i" -lt "$(($1 * 10))" ] || return 1
    sleep 0.1
    i=$((i + 1))
  done
}

wake_count() {  # <home> <key-prefix>
  [ -e "$1/state/.wake-queue" ] || { printf '0\n'; return; }
  awk -F '\t' -v prefix="$2" 'index($4, prefix) == 1' "$1/state/.wake-queue" | grep -c . || true
}

# --- a source lock whose live holder never releases ---------------------------
HOME_A="$TMP_ROOT/home-a"
register_blocker "$HOME_A" aa-healthy
register_blocker "$HOME_A" stuck-src
STUCK_LOCK="$FM_PROCEVENT_CLAIM_ROOT/stuck-src.lock"
hold_lock "$STUCK_LOCK"
STUCK_HOLDER=$HOLDER

cycles=()
for n in 1 2 3 4 5; do
  pe "$HOME_A" reconcile > "$TMP_ROOT/cycle$n.out" 2>&1 &
  cycles+=("$!")
  printf '%s\n' "$!" >> "$STRAYS"
  sleep 1
done
sleep 2
alive=0
for pid in "${cycles[@]}"; do
  ! kill -0 "$pid" 2>/dev/null || alive=$((alive + 1))
done
[ "$alive" -le 1 ] || fail "$alive reconcile runs are alive at once behind one stuck lock holder"
for pid in "${cycles[@]}"; do
  returns_within 30 "$pid" || fail "a reconcile run never returned behind a stuck lock holder"
done
pass "overlapping reconcile cycles behind a stuck source lock stay single and return"

[ -e "$FM_PROCEVENT_CLAIM_ROOT/aa-healthy.claim" ] \
  || fail "the stuck source stopped reconcile from starting a healthy one: $(cat "$TMP_ROOT"/cycle*.out)"
pass "reconcile still serves the other sources"

[ "$(wake_count "$HOME_A" procevent:stuck-src:stranded:)" = 0 ] \
  || fail "a briefly held source lock was reported as stuck"
age_lock "$STUCK_LOCK"
pe "$HOME_A" reconcile >/dev/null 2>&1
pe "$HOME_A" reconcile >/dev/null 2>&1
[ "$(wake_count "$HOME_A" procevent:stuck-src:stranded:)" = 1 ] \
  || fail "a long-held source lock was not reported exactly once"
pass "a long-held source lock is reported once"

pe "$HOME_A" list > "$TMP_ROOT/list.out" 2>&1 &
pid=$!
printf '%s\n' "$pid" >> "$STRAYS"
returns_within 15 "$pid" || fail "list waited behind a stuck source lock"
[ "$(awk '$1 == "stuck-src" { print $3 }' "$TMP_ROOT/list.out")" = uncertain ] \
  || fail "list did not show the held source as uncertain: $(cat "$TMP_ROOT/list.out")"
pass "list shows a held source as uncertain instead of waiting"

# Another home shares the claim root and owns nothing here.
HOME_B="$TMP_ROOT/home-b"
mkdir -p "$HOME_B/state"
hold_lock "$FM_PROCEVENT_CLAIM_ROOT/aa-healthy.lock"
other_holder=$HOLDER
pe "$HOME_B" reconcile > "$TMP_ROOT/other.out" 2>&1 &
pid=$!
printf '%s\n' "$pid" >> "$STRAYS"
returns_within 15 "$pid" || fail "another home's reconcile waited behind a claim it does not own"
assert_contains "$(cat "$TMP_ROOT/other.out")" "uncertain=0" \
  "another home's stuck claim was counted against this home"
drop_holder "$other_holder"
drop_holder "$STUCK_HOLDER"
pass "another home's stuck claim does not delay this home"

# --- a reconcile that is itself stuck -----------------------------------------
HOME_C="$TMP_ROOT/home-c"
register_blocker "$HOME_C" c-src
RUN_LOCK="$HOME_C/state/.procevent-reconcile.lock"
hold_lock "$RUN_LOCK"
run_holder=$HOLDER
out=$(pe "$HOME_C" reconcile 2>&1) || fail "a cycle beside a running reconcile failed: $out"
assert_contains "$out" "already running" "a second reconcile ran beside the first"
[ ! -e "$FM_PROCEVENT_CLAIM_ROOT/c-src.claim" ] || fail "a second reconcile launched a source"
age_lock "$RUN_LOCK"
pe "$HOME_C" reconcile >/dev/null 2>&1
pe "$HOME_C" reconcile >/dev/null 2>&1
[ "$(wake_count "$HOME_C" procevent:reconcile:stranded:)" = 1 ] \
  || fail "a stuck reconcile was not reported exactly once"
drop_holder "$run_holder"
out=$(pe "$HOME_C" reconcile 2>&1) || fail "reconcile did not resume after the stuck run died: $out"
assert_contains "$out" "started=1" "reconcile did not resume after the stuck run died"
pass "one reconcile runs per home, and a stuck one is reported once"

# --- an extension result behind a stuck extension lifecycle lock --------------
HOME_D="$TMP_ROOT/home-d"
FAKE_ROOT="$TMP_ROOT/fake-root"
INBOX="$HOME_D/state/procevent-inbox"
mkdir -p "$HOME_D/state/procevent" "$INBOX" "$FAKE_ROOT"
cp -R "$ROOT/bin" "$FAKE_ROOT/bin"
LIFECYCLE_LOCK="$HOME_D/state/procevent/.extension-binding-lifecycle.lock"
# Like the real host, this cannot answer until it holds the lifecycle lock.
cat > "$FAKE_ROOT/bin/fm-extension.mjs" <<SH
#!/usr/bin/env bash
while [ -L "$LIFECYCLE_LOCK" ] || [ -d "$LIFECYCLE_LOCK" ]; do
  [ "\$SECONDS" -lt 90 ] || break
  sleep 0.2
done
exit 1
SH
chmod +x "$FAKE_ROOT/bin/fm-extension.mjs"
pe_fake() { FM_HOME="$HOME_D" "$FAKE_ROOT/bin/fm-procevent.sh" "$@"; }
digest="sha256:$(printf 'a%.0s' {1..64})"
printf 'payload\n' > "$INBOX/ext-src.1.result"
printf 'ext\n' > "$INBOX/ext-src.1.adapter"
(umask 077; printf '%s\n' schema=fm-procevent-extension-owner.v1 \
  extension_id=ai.example.ext extension_version=1.0.0 capability_version=1 \
  "package_digest=$digest" "binding_digest=$digest" > "$INBOX/ext-src.1.extension")
hold_lock "$LIFECYCLE_LOCK"
lifecycle_holder=$HOLDER
pe_fake reconcile > "$TMP_ROOT/ext.out" 2>&1 &
pid=$!
printf '%s\n' "$pid" >> "$STRAYS"
returns_within 20 "$pid" || fail "reconcile waited behind a stuck extension lifecycle lock"
[ "$(wake_count "$HOME_D" procevent:ext-src:1)" = 0 ] \
  || fail "a result was announced before its adapter could be asked about it"
drop_holder "$lifecycle_holder"
rm -rf "$LIFECYCLE_LOCK"
pe_fake reconcile >/dev/null 2>&1
[ "$(wake_count "$HOME_D" procevent:ext-src:1)" = 1 ] \
  || fail "the skipped result was not published once the lock was free"
pass "a stuck extension lifecycle lock defers the result instead of blocking"

# --- a process identity read that never returns -------------------------------
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/ps" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "\${STUCK_PID:-}" ]; then
    printf '%s\n' "\$\$" >> "$STRAYS"
    printf '%s\n' "\$\$" > "$TMP_ROOT/stuck-ps"
    exec sleep 120
  fi
done
exec $(command -v ps) "\$@"
SH
chmod +x "$FAKEBIN/ps"
sleep 90 &
target=$!
printf '%s\n' "$target" >> "$STRAYS"
read_pid_state() {
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  PATH="$FAKEBIN:$PATH" STUCK_PID=$target FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" \
    FM_STATE_OVERRIDE="$TMP_ROOT/identity-state" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_pid_state "$2" recorded-identity
    printf "%s\n" "$?" > "$3"
  ' _ "$ROOT" "$target" "$TMP_ROOT/pid-state" &
  pid=$!
  printf '%s\n' "$pid" >> "$STRAYS"
}
read_pid_state
returns_within 40 "$pid" || fail "an identity read that never returns hung its caller"
assert_contains "$(cat "$TMP_ROOT/pid-state")" "2" "an unreadable identity was not treated as uncertain"
[ -s "$TMP_ROOT/stuck-ps" ] || fail "the fake ps was never asked about the target"
returns_within 5 "$(cat "$TMP_ROOT/stuck-ps")" || fail "the abandoned identity read was left running"
pass "an identity read that never returns is bounded and reads as uncertain"

rm -f "$TMP_ROOT/stuck-ps" "$TMP_ROOT/pid-state"
read_pid_state
returns_within 5 "$pid" || fail "a later caller waited on the same unreadable process again"
assert_contains "$(cat "$TMP_ROOT/pid-state")" "2" "a remembered unreadable identity was not uncertain"
[ ! -e "$TMP_ROOT/stuck-ps" ] || fail "a later caller read the same live unreadable process again"
kill "$target" 2>/dev/null || true
pass "a live process whose identity read timed out is not read again"

printf '\nall procevent stuck-holder tests passed\n'
