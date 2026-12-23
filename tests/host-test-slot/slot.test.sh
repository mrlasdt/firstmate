#!/usr/bin/env bash
# Behavior tests for the host test slot: firstmate's test and lint entry points
# run through `test-slot` when the host has one (bin/fm-test-slot-lib.sh).
#
# Every case uses a stub test-slot on a temporary PATH, so no host limiter, its
# queue, or its load can change a result. The stub keeps the real tool's
# observable contract: N flock slots, AGENTIC_TEST_SLOT_HELD for the command,
# straight through when already held, and signals forwarded to the direct child
# only.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$SUITE_DIR/../lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
LINT="$ROOT/bin/fm-lint.sh"
TMP_ROOT=$(fm_test_tmproot fm-host-test-slot)
STUB="$TMP_ROOT/stub"
mkdir -p "$STUB"

# PATH with every directory that provides a real test-slot removed, so the
# no-limiter cases are true on a machine that has one installed.
BASE_PATH=
IFS=: read -r -a path_dirs <<<"$PATH"
for dir in "${path_dirs[@]}"; do
  [ -n "$dir" ] && [ ! -e "$dir/test-slot" ] || continue
  BASE_PATH=${BASE_PATH:+$BASE_PATH:}$dir
done

cat > "$STUB/test-slot" <<'PY'
#!/usr/bin/env python3
import fcntl, os, signal, subprocess, sys, time

state = os.environ["STUB_SLOT_DIR"]


def say(line):
    with open(os.path.join(state, "stub.log"), "a") as log:
        log.write(line + "\n")


command = sys.argv[1:]
if os.environ.get("AGENTIC_TEST_SLOT_HELD"):
    os.execvp(command[0], command)
say("called " + " ".join(command))
if os.environ.get("STUB_SLOT_REFUSE"):
    sys.exit(97)
waited = False
slot = None
while slot is None:
    for n in range(1, int(os.environ.get("STUB_SLOT_LIMIT", "2")) + 1):
        fd = os.open(os.path.join(state, "slot-%d" % n), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            slot = n
            break
        except OSError:
            os.close(fd)
    else:
        if not waited:
            say("waiting")
            waited = True
        time.sleep(0.05)
child = subprocess.Popen(command, env=dict(os.environ, AGENTIC_TEST_SLOT_HELD=str(slot)))
for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(number, lambda got, _frame: child.send_signal(got))
code = child.wait()
sys.exit(128 - code if code < 0 else code)
PY
chmod +x "$STUB/test-slot"

# A fresh case directory: its own stub state, event log, and fixture scripts.
new_case() {  # <name>
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE"
  : > "$CASE/events"
  : > "$CASE/stub.log"
}

# Environment of an ordinary local run: no held slot, no test or CI marker.
ungated_env=(env -u AGENTIC_TEST_SLOT_HELD -u FM_TEST_SEAM -u CI -u GITHUB_ACTIONS)
with_stub() {
  "${ungated_env[@]}" PATH="$STUB:$BASE_PATH" STUB_SLOT_DIR="$CASE" CASE="$CASE" "$@"
}
without_stub() {
  "${ungated_env[@]}" PATH="$BASE_PATH" CASE="$CASE" "$@"
}

count_lines() {  # <file> <prefix>
  grep -c "^$2" "$1" || true
}

# Poll a condition for at most 60s: a bound on a broken run, never a timing claim.
wait_until() {  # <description> <command...>
  local what=$1 i=0
  shift
  while ! "$@"; do
    i=$((i + 1))
    [ "$i" -lt 1200 ] || fail "timed out waiting for $what"$'\n'"events: $(cat "$CASE/events")"$'\n'"stub: $(cat "$CASE/stub.log")"
    sleep 0.05
  done
}

starts_at_least() {  # <n>
  [ "$(count_lines "$CASE/events" start)" -ge "$1" ]
}

# A test script that records its start and runs until the case releases it.
write_held_script() {  # <name>
  cat > "$CASE/$1.test.sh" <<'SH'
#!/usr/bin/env bash
name=${0##*/}
name=${name%.test.sh}
printf 'start %s\n' "$name" >> "$CASE/events"
while [ ! -e "$CASE/release.$name" ] && [ -d "$CASE" ]; do sleep 0.05; done
printf 'ok - %s\n' "$name"
SH
}

# A ShellCheck stand-in that does the same for a lint run.
write_held_shellcheck() {
  cat > "$CASE/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'version: 0.11.0\n'
  exit 0
fi
name=${!#}
name=${name##*/}
name=${name%.sh}
printf 'start %s\n' "$name" >> "$CASE/events"
printf '%s\n' "$$" >> "$CASE/pids"
while [ ! -e "$CASE/release.$name" ] && [ -d "$CASE" ]; do sleep 0.05; done
exit "${SHELLCHECK_STUB_RC:-0}"
SH
  chmod +x "$CASE/shellcheck"
}

at_limit_or_all_started() {
  starts_at_least 3 || { starts_at_least 2 && grep -q '^waiting' "$CASE/stub.log"; }
}

test_three_test_runs_execute_two_at_a_time() {
  local name pids=() first pid
  new_case three-runs
  for name in a b c; do
    write_held_script "$name"
    with_stub "$RUNNER" "$CASE/$name.test.sh" > "$CASE/$name.out" 2>&1 &
    pids+=("$!")
  done
  wait_until 'two runs executing and a third waiting' at_limit_or_all_started
  [ "$(count_lines "$CASE/events" start)" -eq 2 ] \
    || fail "three test runs executed at once with a two-slot limiter"
  first=$(sed -n 's/^start //p' "$CASE/events" | head -n 1)
  : > "$CASE/release.$first"
  wait_until 'the third run starting once one ends' starts_at_least 3
  for name in a b c; do : > "$CASE/release.$name"; done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail "a slotted test run failed"$'\n'"$(cat "$CASE"/*.out)"
  done
  pass "three test runs started together execute two at a time, the third when one ends"
}

test_three_lint_runs_execute_two_at_a_time() {
  local name pids=() first pid
  new_case three-lints
  write_held_shellcheck
  for name in a b c; do
    printf '#!/usr/bin/env bash\n' > "$CASE/$name.sh"
    "${ungated_env[@]}" PATH="$CASE:$STUB:$BASE_PATH" STUB_SLOT_DIR="$CASE" CASE="$CASE" \
      "$LINT" "$CASE/$name.sh" > "$CASE/$name.out" 2>&1 &
    pids+=("$!")
  done
  wait_until 'two lints executing and a third waiting' at_limit_or_all_started
  [ "$(count_lines "$CASE/events" start)" -eq 2 ] \
    || fail "three lint runs executed at once with a two-slot limiter"
  first=$(sed -n 's/^start //p' "$CASE/events" | head -n 1)
  : > "$CASE/release.$first"
  wait_until 'the third lint starting once one ends' starts_at_least 3
  for name in a b c; do : > "$CASE/release.$name"; done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail "a slotted lint run failed"$'\n'"$(cat "$CASE"/*.out)"
  done
  pass "three lint runs started together execute two at a time, the third when one ends"
}

test_host_without_a_limiter_is_unchanged() {
  local name pids=() pid
  new_case no-limiter
  for name in a b c; do
    write_held_script "$name"
    without_stub "$RUNNER" "$CASE/$name.test.sh" > "$CASE/$name.out" 2>&1 &
    pids+=("$!")
  done
  wait_until 'all three runs executing' starts_at_least 3
  for name in a b c; do : > "$CASE/release.$name"; done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail "an unslotted test run failed"
  done
  pass "without test-slot on PATH every run starts at once"
}

write_passing_script() {  # <name>
  printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$1" > "$CASE/$1.test.sh"
}

test_ci_and_firstmate_suites_never_wait() {
  local marker
  new_case ci
  write_passing_script leaf
  for marker in CI=true GITHUB_ACTIONS=true FM_TEST_SEAM=1 AGENTIC_TEST_SLOT_HELD=1; do
    with_stub env "$marker" "$RUNNER" "$CASE/leaf.test.sh" > "$CASE/out" 2>&1 \
      || fail "run with $marker failed"$'\n'"$(cat "$CASE/out")"
    [ ! -s "$CASE/stub.log" ] || fail "a run with $marker asked for a slot: $(cat "$CASE/stub.log")"
  done
  pass "CI, a run inside a firstmate test, and a held slot start without asking for one"
}

test_nested_run_does_not_deadlock() {
  new_case nested
  write_passing_script leaf
  printf '#!/usr/bin/env bash\nexec "%s" "%s"\n' "$RUNNER" "$CASE/leaf.test.sh" > "$CASE/outer.test.sh"
  with_stub env STUB_SLOT_LIMIT=1 "$RUNNER" "$CASE/outer.test.sh" > "$CASE/out" 2>&1 &
  local pid=$!
  wait_until 'the nested run finishing' eval "! kill -0 $pid 2>/dev/null || grep -q '^waiting' '$CASE/stub.log'"
  if grep -q '^waiting' "$CASE/stub.log"; then
    kill "$pid" 2>/dev/null
    fail "a run started inside a slot waited for a second one"
  fi
  wait "$pid" || fail "nested run failed"$'\n'"$(cat "$CASE/out")"
  assert_contains "$(cat "$CASE/out")" 'ok - leaf' "the nested run did not execute"
  [ "$(count_lines "$CASE/stub.log" called)" -eq 1 ] || fail "the nested run asked for its own slot"
  pass "a test that itself calls the runner shares its run's slot"
}

test_inspection_modes_never_ask_for_a_slot() {
  local args out
  new_case inspect
  printf '{"scripts":[],"families":[],"summary":{}}\n' > "$CASE/lane.json"
  while IFS= read -r args; do
    # shellcheck disable=SC2086 # Each table row is a whole argument list.
    out=$(with_stub env STUB_SLOT_REFUSE=1 $args 2>&1) \
      || fail "inspection failed: $args"$'\n'"$out"
    [ ! -s "$CASE/stub.log" ] || fail "inspection asked for a slot: $args"
  done <<EOF
$RUNNER --help
$RUNNER --list --all
$RUNNER --list-scheduled --proven-isolated
$RUNNER --list-families
$RUNNER --list-lanes
$RUNNER --list-concurrent-safe-families
$RUNNER --concurrent-safe-family-jobs-max pure-contract-unit
$RUNNER --check-coverage
$LINT --help
$LINT --list-files
$LINT --required-version
$ROOT/bin/fm-test-isolation-proof.sh --help
$ROOT/bin/fm-test-isolation-proof.sh --list
$ROOT/bin/fm-test-isolation-proof.sh --list-exclusions
$ROOT/bin/fm-test-linux.sh --help
$ROOT/bin/fm-test-linux.sh --list tests/fm-lint.test.sh
EOF
  pass "listing, help and coverage modes never ask for a slot"
}

test_other_whole_suite_runners_take_a_slot() {
  local rc
  new_case suites
  rc=0
  with_stub env STUB_SLOT_REFUSE=1 "$ROOT/bin/fm-test-isolation-proof.sh" --jobs 2 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 97 ] || fail "the isolation proof did not go through test-slot (rc=$rc)"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CASE/docker"
  chmod +x "$CASE/docker"
  rc=0
  with_stub env STUB_SLOT_REFUSE=1 FM_CONTAINER_RUNTIME="$CASE/docker" \
    "$ROOT/bin/fm-test-linux.sh" tests/fm-lint.test.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 97 ] || fail "the Linux container runner did not go through test-slot (rc=$rc)"
  assert_grep 'fm-test-isolation-proof.sh --jobs 2' "$CASE/stub.log" "the slot does not name the isolation proof"
  assert_grep 'fm-test-linux.sh tests/fm-lint.test.sh' "$CASE/stub.log" "the slot does not name the Linux run"
  pass "the isolation proof and the Linux container run take a slot"
}

normalize_run_output() {
  sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/TIME/; s/duration_ms=[0-9]+/duration_ms=N/g' "$1"
}

test_exit_status_and_output_pass_through() {
  local plain=0 slotted=0
  new_case passthrough
  printf '#!/usr/bin/env bash\necho out-line\necho err-line >&2\nexit 7\n' > "$CASE/bad.test.sh"
  without_stub "$RUNNER" "$CASE/bad.test.sh" > "$CASE/plain.out" 2> "$CASE/plain.err" || plain=$?
  with_stub "$RUNNER" "$CASE/bad.test.sh" > "$CASE/slot.out" 2> "$CASE/slot.err" || slotted=$?
  [ "$slotted" -eq "$plain" ] && [ "$plain" -ne 0 ] || fail "exit status changed: plain=$plain slotted=$slotted"
  [ "$(normalize_run_output "$CASE/plain.out")" = "$(normalize_run_output "$CASE/slot.out")" ] \
    || fail "stdout changed under a slot"$'\n'"$(cat "$CASE/slot.out")"
  [ "$(cat "$CASE/plain.err")" = "$(cat "$CASE/slot.err")" ] \
    || fail "stderr changed under a slot"$'\n'"$(cat "$CASE/slot.err")"
  [ "$(count_lines "$CASE/stub.log" called)" -eq 1 ] || fail "the slotted run never asked for a slot"

  write_held_shellcheck
  : > "$CASE/release.lintme"
  printf '#!/usr/bin/env bash\n' > "$CASE/lintme.sh"
  slotted=0
  "${ungated_env[@]}" PATH="$CASE:$STUB:$BASE_PATH" STUB_SLOT_DIR="$CASE" CASE="$CASE" SHELLCHECK_STUB_RC=3 \
    "$LINT" "$CASE/lintme.sh" >/dev/null 2>&1 || slotted=$?
  [ "$slotted" -eq 3 ] || fail "lint exit status 3 came out as $slotted"

  # A branch that changes a lint definition file is announced by --changed.
  local repo="$CASE/repo" mode
  mkdir -p "$repo/bin/backends" "$repo/tests"
  cp "$LINT" "$ROOT/bin/fm-test-slot-lib.sh" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-lint-workflows.sh"
  chmod +x "$repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\n' > "$repo/bin/backends/a.sh"
  printf '#!/usr/bin/env bash\n' > "$repo/tests/b.sh"
  fm_git_identity
  fm_git_init_commit "$repo"
  git -C "$repo" add .
  git -C "$repo" commit -qm base
  git -C "$repo" checkout -qb change
  printf '\n' >> "$repo/bin/fm-timeout-lib.sh"
  printf '#!/usr/bin/env bash\necho "version: 0.11.0"\n' > "$CASE/shellcheck"
  for mode in without_stub with_stub; do
    : > "$CASE/stub.log"
    BASE_PATH="$CASE:$BASE_PATH" "$mode" "$repo/bin/fm-lint.sh" --changed \
      > "$CASE/$mode.out" 2> "$CASE/$mode.err" || fail "--changed lint failed"$'\n'"$(cat "$CASE/$mode.err")"
  done
  [ "$(count_lines "$CASE/stub.log" called)" -eq 1 ] || fail "the slotted lint never asked for a slot"
  [ "$(cat "$CASE/without_stub.out")" = "$(cat "$CASE/with_stub.out")" ] \
    || fail "lint stdout changed under a slot"$'\n'"$(cat "$CASE/with_stub.out")"
  [ "$(cat "$CASE/without_stub.err")" = "$(cat "$CASE/with_stub.err")" ] \
    || fail "lint stderr changed under a slot"$'\n'"$(cat "$CASE/with_stub.err")"
  pass "exit status and output are the same with and without a slot"
}

# A test script that leaves the kinds of process an interrupt can miss: a plain
# child, a child ignoring every signal, one in its own process group, and one
# whose parent is already gone.
write_stubborn_script() {
  cat > "$CASE/stubborn.test.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$CASE/pids"
sleep 300 &
printf '%s\n' "$!" >> "$CASE/pids"
( trap '' INT TERM HUP; exec sleep 300 ) &
printf '%s\n' "$!" >> "$CASE/pids"
perl -e 'setpgrp(0, 0); exec "sleep", "300"' &
printf '%s\n' "$!" >> "$CASE/pids"
( sleep 300 & printf '%s\n' "$!" >> "$CASE/pids" )
# The script stays in a foreground command: bash 3.2 interrupted in `wait` exits
# 129 instead of dying by the signal, with or without a slot.
sh -c 'printf "%s\n" "$$" >> "$CASE/pids"; printf "start stubborn\n" >> "$CASE/events"; exec sleep 300'
SH
}

all_gone() {
  local pid
  while IFS= read -r pid; do
    kill -0 "$pid" 2>/dev/null && return 1
  done < "$CASE/pids"
  return 0
}

# Signal an executing slotted run and require a clean end: the conventional
# status, no surviving process, and a slot the next run gets without waiting.
# <target> is `process` for the run's own pid, `group` for what Ctrl-C does.
assert_interrupt_frees_slot() {  # <signal> <expected-status> <target> <held-command...>
  local signal=$1 expected=$2 target=$3 pid victim rc=0
  shift 3
  : > "$CASE/events"
  : > "$CASE/pids"
  : > "$CASE/stub.log"
  set -m
  # A suite started in the background inherits an ignored SIGINT, which a shell
  # cannot undo, so restore the default for the run that is about to be signalled.
  "${ungated_env[@]}" PATH="$CASE:$STUB:$BASE_PATH" STUB_SLOT_DIR="$CASE" CASE="$CASE" STUB_SLOT_LIMIT=1 \
    perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or exit 127' -- "$@" > "$CASE/int.out" 2>&1 &
  pid=$!
  set +m
  wait_until 'the run starting' starts_at_least 1
  victim=$pid
  [ "$target" = process ] || victim=-$pid
  kill -s "$signal" -- "$victim"
  wait_until "the run ending after $signal" eval "! kill -0 $pid 2>/dev/null"
  wait "$pid" || rc=$?
  [ "$rc" -eq "$expected" ] || fail "$signal to the $target ended the run with $rc, not $expected"$'\n'"$(cat "$CASE/int.out")"
  if ! all_gone; then
    local left
    left=$(while IFS= read -r victim; do ps -o pid=,command= -p "$victim"; done < "$CASE/pids")
    while IFS= read -r victim; do kill -9 "$victim" 2>/dev/null; done < "$CASE/pids"
    fail "$signal to the $target left processes behind:"$'\n'"$left"
  fi
  write_passing_script after
  with_stub env STUB_SLOT_LIMIT=1 "$RUNNER" "$CASE/after.test.sh" > "$CASE/after.out" 2>&1 \
    || fail "the run after an interrupt failed"
  ! grep -q '^waiting' "$CASE/stub.log" || fail "the interrupted run kept its slot"
}

test_interrupted_test_run_frees_its_slot_and_leaves_no_children() {
  new_case interrupt
  write_stubborn_script
  assert_interrupt_frees_slot TERM 143 process "$RUNNER" "$CASE/stubborn.test.sh"
  assert_interrupt_frees_slot INT 130 group "$RUNNER" "$CASE/stubborn.test.sh"
  assert_interrupt_frees_slot HUP 129 process "$RUNNER" "$CASE/stubborn.test.sh"
  pass "TERM, Ctrl-C and HUP end a slotted test run with no children and a free slot"
}

test_interrupted_lint_run_frees_its_slot_and_leaves_no_children() {
  new_case interrupt-lint
  write_held_shellcheck
  printf '#!/usr/bin/env bash\n' > "$CASE/slow.sh"
  assert_interrupt_frees_slot TERM 143 process "$LINT" "$CASE/slow.sh"
  pass "TERM ends a slotted lint run with no children and a free slot"
}

fm_test_run \
  test_three_test_runs_execute_two_at_a_time \
  test_three_lint_runs_execute_two_at_a_time \
  test_host_without_a_limiter_is_unchanged \
  test_ci_and_firstmate_suites_never_wait \
  test_nested_run_does_not_deadlock \
  test_inspection_modes_never_ask_for_a_slot \
  test_other_whole_suite_runners_take_a_slot \
  test_exit_status_and_output_pass_through \
  test_interrupted_test_run_frees_its_slot_and_leaves_no_children \
  test_interrupted_lint_run_frees_its_slot_and_leaves_no_children
