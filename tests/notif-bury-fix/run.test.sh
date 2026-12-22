#!/usr/bin/env bash
# Behavior tests for "a supervision notification never extends a turn that the
# captain started": the Claude Stop-owned auto-arm (bin/fm-claude-stop-autoarm.sh)
# holds a wake's exit-2 rewake while a captain-typed turn is open and delivers it
# as its own later turn once that turn has ended (docs/turnend-guard.md
# "Captain turn").
#
# Every case replays one session: a fake harness (a bash symlink named "claude")
# fires the real hook scripts in the order Claude Code does - a Stop hook that
# arms the watcher, a UserPromptSubmit hook when the captain types, a Stop hook
# when that turn ends - and a gated arm fixture closes with a wake while the
# captain's turn is still open. The ordering of the rewake against the turn's
# end is what each case asserts.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)

# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-notif-bury-fix)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"

install_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin"
  for f in fm-claude-stop-autoarm.sh fm-primary-scope-lib.sh fm-supervision-lib.sh fm-wake-lib.sh \
    fm-path-lib.sh fm-session-lock-lib.sh fm-omp-process-lib.sh fm-cursor-lib.sh fm-hook-host-lib.sh \
    fm-lock.sh fm-lease-lib.sh fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh \
    fm-supervision-engine-lib.sh fm-operational-input.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/$f"
  done
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh" \
    "$dir/bin/fm-operational-input.sh"
}

# A primary home with supervision need (one task in flight) and the supervision
# host opted out, so the plain arm and its handling successor are exercised.
make_home() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  install_scripts "$dir"
  printf '%s\n' "$dir"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
# Gated arm: the watcher cycle closes with one wake only when the test releases it.
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture wake\n'
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# The session driver, run as the fake harness. It writes the session lock, then
# fires the hooks in Claude Code's order:
#   1. a Stop hook (asyncRewake) that arms the watcher and later delivers the wake;
#   2. the captain types a prompt (UserPromptSubmit hook), as $PROMPT says;
#   3. the watcher cycle closes with a wake while that turn is still running;
#   4. $BEFORE_STOP seconds later the captain's turn ends (Stop hook).
# Every step appends to state/events in the order it really happened, and the
# first Stop hook's exit status is logged the moment it ends.
write_driver() {
  local dir=$1
  cat > "$dir/driver.sh" <<'SH'
#!/usr/bin/env bash
state="$FM_HOME/state"
hook="$FM_HOME/bin/fm-claude-stop-autoarm.sh"
log() { printf '%s\n' "$1" >> "$state/events"; }
printf '%s\n' "$$" > "$state/.lock"

(
  printf '%s\n' '{"session_id":"sess-bury","hook_event_name":"Stop","stop_hook_active":false}' \
    | "$hook" > "$state/owner-out" 2>&1
  log "owner-exit rc=$?"
) &
watcher_log=$!
for _ in $(seq 1 250); do [ -e "$state/arm-ran" ] && break; sleep 0.02; done

if [ -n "${PROMPT:-}" ]; then
  jq -cn --arg p "$PROMPT" '{session_id:"sess-bury",hook_event_name:"UserPromptSubmit",prompt:$p}' \
    | "$hook" >> "$state/prompt-out" 2>&1
  log "prompt-submitted"
fi

: > "$state/arm-release"
log "wake-queued"
sleep "${BEFORE_STOP:-1.5}"

if [ "${END_TURN:-1}" = 1 ]; then
  log "turn-ended"
  printf '%s\n' '{"session_id":"sess-bury","hook_event_name":"Stop","stop_hook_active":true}' \
    | "$hook" >> "$state/turn-end-out" 2>&1
fi
wait "$watcher_log"
SH
  chmod +x "$dir/driver.sh"
}

# run_session <dir> [VAR=value ...]  - runs the driver; events land in state/events.
run_session() {
  local dir=$1
  shift
  write_driver "$dir"
  env FM_HOME="$dir" "$@" "$FAKE_CLAUDE" "$dir/driver.sh" >/dev/null 2>&1 || true
}

event_index() {  # <dir> <event-prefix>
  grep -n "^$2" "$1/state/events" 2>/dev/null | head -n 1 | cut -d: -f1
}

assert_before() {  # <dir> <first> <second> <message>
  local a b
  a=$(event_index "$1" "$2")
  b=$(event_index "$1" "$3")
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] \
    || fail "$4 (events: $(tr '\n' ' ' < "$1/state/events" 2>/dev/null))"
}

CAPTAIN_PROMPT='is the monbot fix merged yet?'

# The captain's complaint, replayed: he asks something, the answer is written,
# and a supervision wake lands before that turn ends. The wake must arrive as its
# own turn AFTER the captain's turn ended, never as an exit-2 rewake that
# extends it (the extension is what buried the answer under the notification's
# own message).
test_wake_during_a_captain_turn_waits_for_the_turn_to_end() {
  local dir out
  dir=$(make_home "$TMP_ROOT/captain-turn")
  run_session "$dir" "PROMPT=$CAPTAIN_PROMPT" FM_CLAUDE_REWAKE_TURN_SETTLE=1
  assert_before "$dir" wake-queued turn-ended "the wake was never queued before the turn ended"
  assert_before "$dir" turn-ended owner-exit "the wake reached the captain's chat before his turn ended: it extends the turn and buries his answer"
  grep -q '^owner-exit rc=2' "$dir/state/events" || fail "the held wake must still be delivered as an exit-2 rewake: $(cat "$dir/state/events")"
  out=$(cat "$dir/state/owner-out")
  assert_contains "$out" "firstmate watcher wake" "the delivered rewake lost its banner"
  assert_contains "$out" "signal: task.status done: fixture wake" "the delivered rewake lost its wake line"
  pass "notif-bury: a wake queued during a captain turn is delivered after that turn ends"
}

# A prompt that is the watcher's own rewake, an operational input, or a
# notification wrapper is machine traffic: it opens no captain turn, so its wake
# is not held.
test_wake_during_a_machine_turn_is_not_held() {
  local dir
  dir=$(make_home "$TMP_ROOT/machine-turn")
  run_session "$dir" 'PROMPT=<task-notification>
<summary>Stop hook feedback</summary>
</task-notification>' FM_CLAUDE_REWAKE_TURN_SETTLE=1 END_TURN=1 BEFORE_STOP=1.5
  assert_before "$dir" wake-queued owner-exit "the wake must be delivered at once while no captain turn is open"
  assert_before "$dir" owner-exit turn-ended "a machine-started turn must not hold the wake until its end"
  pass "notif-bury: a machine-started turn does not hold a wake"
}

# No turn open at all (the idle case the rewake exists for): delivered at once.
test_wake_while_idle_is_delivered_at_once() {
  local dir
  dir=$(make_home "$TMP_ROOT/idle")
  run_session "$dir" PROMPT= END_TURN=0 BEFORE_STOP=1
  grep -q '^owner-exit rc=2' "$dir/state/events" || fail "an idle wake must rewake: $(cat "$dir/state/events" 2>/dev/null)"
  pass "notif-bury: an idle wake is delivered at once"
}

# A captain turn that never reports its end (interrupted, or one longer than the
# bound) cannot starve supervision: the wake is delivered once the bound passes.
test_a_turn_that_never_ends_cannot_starve_the_wake() {
  local dir
  dir=$(make_home "$TMP_ROOT/never-ends")
  run_session "$dir" "PROMPT=$CAPTAIN_PROMPT" END_TURN=0 BEFORE_STOP=4 FM_CLAUDE_REWAKE_TURN_HOLD_MAX=2
  grep -q '^owner-exit rc=2' "$dir/state/events" || fail "a wake held past its bound must still be delivered: $(cat "$dir/state/events" 2>/dev/null)"
  pass "notif-bury: a captain turn that never ends cannot hold a wake past its bound"
}

# The UserPromptSubmit firing records the turn and nothing else: it must not arm,
# claim a generation, or touch the wake queue.
test_prompt_firing_only_records_the_turn() {
  local dir arms
  dir=$(make_home "$TMP_ROOT/prompt-only")
  run_session "$dir" "PROMPT=$CAPTAIN_PROMPT" FM_CLAUDE_REWAKE_TURN_SETTLE=1
  arms=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$arms" = 1 ] || fail "only the Stop firing may arm the watcher; arm ran $arms times"
  [ ! -s "$dir/state/prompt-out" ] || fail "the prompt firing must print nothing: $(cat "$dir/state/prompt-out")"
  pass "notif-bury: the prompt firing records the turn without arming"
}

# A turn marker left by an interrupted turn, older than the bound, is stale and
# never holds a later wake.
test_a_stale_turn_marker_never_holds_a_wake() {
  local dir
  dir=$(make_home "$TMP_ROOT/stale-marker")
  printf 'open %s sess-old\n' "$(( $(date +%s) - 3600 ))" > "$dir/state/.claude-captain-turn"
  run_session "$dir" PROMPT= END_TURN=0 BEFORE_STOP=1 FM_CLAUDE_REWAKE_TURN_HOLD_MAX=30
  grep -q '^owner-exit rc=2' "$dir/state/events" || fail "a stale open-turn marker held a wake: $(cat "$dir/state/events" 2>/dev/null)"
  pass "notif-bury: a stale open-turn marker never holds a wake"
}

fm_test_run \
  test_wake_during_a_captain_turn_waits_for_the_turn_to_end \
  test_wake_during_a_machine_turn_is_not_held \
  test_wake_while_idle_is_delivered_at_once \
  test_a_turn_that_never_ends_cannot_starve_the_wake \
  test_prompt_firing_only_records_the_turn \
  test_a_stale_turn_marker_never_holds_a_wake
