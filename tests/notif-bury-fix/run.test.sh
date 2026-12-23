#!/usr/bin/env bash
# Behavior tests for "a supervision notification never extends a turn that the
# captain started": the Claude Stop-owned auto-arm (bin/fm-claude-stop-autoarm.sh)
# holds every exit-2 continuation while a captain-typed turn is running and
# delivers it as its own later turn once that turn has ended
# (docs/turnend-guard.md "Captain turn").
#
# Every case replays one session: a fake harness (a bash symlink named "claude")
# fires the real hook scripts in the order Claude Code does, a gated arm fixture
# closes when the case releases it, and the case's scenario moves an injected
# clock and the session transcript's mtime instead of waiting for real minutes.
# The ordering of the rewake against the turn's end is what each case asserts.
# shellcheck disable=SC2016 # single quotes are deliberate: the scenarios expand inside the fake harness child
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

# The injected clock: `date +%s` runs ahead by state/clock-offset seconds.
cat > "$FAKEBIN/date" <<'SH'
#!/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = +%s ] && [ -f "$FM_HOME/state/clock-offset" ]; then
  echo $(( $(/bin/date +%s) + $(cat "$FM_HOME/state/clock-offset") ))
else
  exec /bin/date "$@"
fi
SH
chmod +x "$FAKEBIN/date"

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
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
# Gated arm: the Nth foreground cycle closes only when the scenario releases it.
state="$FM_HOME/state"
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  exit 0
fi
echo "$$" >> "$state/arm-ran"
echo "${FM_SUPERVISION_HOST_PARK_SECONDS:-unset}" >> "$state/park-seconds"
n=$(wc -l < "$state/arm-ran" | tr -d ' ')
while [ ! -e "$state/arm-release-$n" ]; do
  [ ! -e "$state/.afk" ] || exit 0
  sleep 0.02
done
if [ -e "$state/arm-fail" ]; then
  printf 'watcher: FAILED - fixture arm failure\n'
  exit 1
fi
. "$FM_HOME/bin/fm-wake-lib.sh"
fm_wake_append signal task.status "fixture wake $n" || exit 1
touch "$state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture wake %s\n' "$n"
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  printf '%s\n' "$dir"
}

# The same home with the supervision host running, its park played by the fixture.
make_host_home() {
  local dir
  dir=$(make_home "$1")
  rm -f "$dir/config/supervision-host-off"
  cp "$dir/bin/fm-watch-arm.sh" "$dir/bin/fm-supervision-host.sh"
  printf '%s\n' "$dir"
}

# The session driver, run as the fake harness: it writes the session lock,
# provides the steps below, runs the case's scenario, and then ends whatever is
# still waiting. Every step appends to state/events in the order it really
# happened.
write_driver() {
  local dir=$1
  cat > "$dir/driver.sh" <<'SH'
#!/usr/bin/env bash
state="$FM_HOME/state"
hook="$FM_HOME/bin/fm-claude-stop-autoarm.sh"
transcript="$state/transcript.jsonl"
. "$FM_HOME/bin/fm-wake-lib.sh"
printf '%s\n' "$$" > "$state/.lock"

log() { printf '%s\n' "$1" >> "$state/events"; }
real_now() { /bin/date +%s; }
set_mtime() {  # <file> <epoch>
  touch -d "@$2" "$1" 2>/dev/null || touch -t "$(/bin/date -r "$2" +%Y%m%d%H%M.%S)" "$1"
}
clock() {  # <seconds ahead>: move the clock and leave the transcript silent
  printf '%s\n' "$1" > "$state/clock-offset.tmp"
  mv -f "$state/clock-offset.tmp" "$state/clock-offset"
}
at() {  # <seconds ahead>: move the clock of a turn that is still writing
  set_mtime "$transcript" "$(( $(real_now) + $1 ))"
  clock "$1"
}
stop_hook() {  # <stop_hook_active>
  jq -cn --arg t "$transcript" --argjson a "$1" \
    '{session_id:"sess-bury",hook_event_name:"Stop",stop_hook_active:$a,transcript_path:$t}' \
    | env SECONDS="${HOOK_AGE:-0}" "$hook"
}
arms() { wc -l 2>/dev/null < "$state/arm-ran" | tr -d ' '; }
wait_arms() {  # <count>
  local i
  for i in $(seq 1 500); do [ "$(arms || echo 0)" -ge "$1" ] 2>/dev/null && return 0; sleep 0.02; done
  log "arm-$1-never-ran"
}
start_owner() {
  ( stop_hook false > "$state/owner-out" 2>&1; log "owner-exit rc=$?" ) &
  wait_arms 1
}
owner_done() { grep -q '^owner-exit' "$state/events" 2>/dev/null; }
wait_owner() {
  local i
  for i in $(seq 1 200); do owner_done && return 0; sleep 0.05; done
  return 1
}
prompt() {  # <text>
  [ -e "$transcript" ] || : > "$transcript"
  jq -cn --arg p "$1" --arg t "$transcript" \
    '{session_id:"sess-bury",hook_event_name:"UserPromptSubmit",prompt:$p,transcript_path:$t}' \
    | "$hook" >> "$state/prompt-out" 2>&1
  log "prompt-submitted"
}
wake() {  # <arm number>: close that arm with a wake
  local i
  : > "$state/arm-release-$1"
  for i in $(seq 1 500); do grep -q "fixture wake $1" "$FM_WAKE_QUEUE" 2>/dev/null && break; sleep 0.02; done
  log "wake-$1-queued"
}
expect_held() {  # <label>
  sleep 2.5
  owner_done || log "held-$1"
}
turn_end() {  # async, as Claude runs it: with no open claim it parks an arm of its own
  at 0
  log "turn-ended"
  stop_hook true >> "$state/turn-end-out" 2>&1 &
  local i
  for i in $(seq 1 500); do
    [ -f "$state/.claude-captain-turn" ] && ! grep -q '^closed' "$state/.claude-captain-turn" || break
    sleep 0.02
  done
  clock 10
}
transcript_entry() {  # <epoch> <content json>
  jq -cn --argjson t "$1" --argjson c "$2" \
    '{type:"user",timestamp:($t | todate | sub("Z$"; ".123Z")),message:{role:"user",content:$c}}' >> "$transcript"
}
interrupt() {  # <epoch>
  transcript_entry "$1" '[{"type":"text","text":"[Request interrupted by user]"}]'
}

. "$FM_HOME/scenario.sh"

log "cleanup"
: > "$state/.afk"
rm -f "$state/.claude-captain-turn"
wait
SH
  chmod +x "$dir/driver.sh"
}

# run_session <dir> <scenario> - runs the driver; events land in state/events.
run_session() {
  local dir=$1
  printf '%s\n' "$2" > "$dir/scenario.sh"
  write_driver "$dir"
  env FM_HOME="$dir" PATH="$FAKEBIN:$PATH" \
    CAPTAIN_PROMPT='is the export fix merged yet?' \
    "$FAKE_CLAUDE" "$dir/driver.sh" > "$dir/state/driver-out" 2>&1 || true
}

events() {  # <dir>
  tr '\n' ' ' < "$1/state/events" 2>/dev/null
}

event_index() {  # <dir> <event-prefix>
  grep -n "^$2" "$1/state/events" 2>/dev/null | head -n 1 | cut -d: -f1
}

assert_before() {  # <dir> <first> <second> <message>
  local a b
  a=$(event_index "$1" "$2")
  b=$(event_index "$1" "$3")
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] \
    || fail "$4 (events: $(events "$1"))"
}

assert_event() {  # <dir> <event-prefix> <message>
  [ -n "$(event_index "$1" "$2")" ] || fail "$3 (events: $(events "$1"))"
}

# The captain's complaint, replayed: he asks something, the answer is written,
# and a supervision wake lands before that turn ends. The wake must arrive as its
# own turn AFTER the captain's turn ended, never as an exit-2 rewake that
# extends it (the extension is what buried the answer under the notification's
# own message).
test_wake_during_a_captain_turn_waits_for_the_turn_to_end() {
  local dir out
  dir=$(make_home "$TMP_ROOT/captain-turn")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"; wake 1; expect_held turn; turn_end; wait_owner'
  assert_before "$dir" turn-ended owner-exit "the wake reached the captain's chat before his turn ended"
  assert_event "$dir" "owner-exit rc=2" "the held wake must still be delivered as an exit-2 rewake"
  out=$(cat "$dir/state/owner-out")
  assert_contains "$out" "firstmate watcher wake" "the delivered rewake lost its banner"
  assert_contains "$out" "signal: task.status done: fixture wake 1" "the delivered rewake lost its wake line"
  [ ! -s "$dir/state/prompt-out" ] || fail "the prompt firing must print nothing: $(cat "$dir/state/prompt-out")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" = 1 ] || fail "only the first Stop firing may arm the watcher"
  pass "notif-bury: a wake queued during a captain turn is delivered after that turn ends"
}

# A prompt that is the watcher's own rewake, an operational input, or a
# notification wrapper is machine traffic: it opens no captain turn, so its wake
# is not held.
test_wake_during_a_machine_turn_is_not_held() {
  local dir
  dir=$(make_home "$TMP_ROOT/machine-turn")
  run_session "$dir" 'start_owner
prompt "<task-notification>
<summary>Stop hook feedback</summary>
</task-notification>"
wake 1; wait_owner; turn_end'
  assert_before "$dir" owner-exit turn-ended "a machine-started turn must not hold the wake until its end"
  pass "notif-bury: a machine-started turn does not hold a wake"
}

# No turn open at all (the idle case the rewake exists for): delivered at once.
test_wake_while_idle_is_delivered_at_once() {
  local dir
  dir=$(make_home "$TMP_ROOT/idle")
  run_session "$dir" 'start_owner; wake 1; wait_owner'
  assert_before "$dir" "owner-exit rc=2" cleanup "an idle wake must rewake at once"
  pass "notif-bury: an idle wake is delivered at once"
}

# A 20 minute turn with wakes at minute 2 and minute 15: neither reaches the
# chat before the turn ends, both stay in the durable queue, and the waiting
# claim stays alive for the turn-end guard and the pull guard.
test_a_long_turn_holds_every_wake_until_it_ends() {
  local dir
  dir=$(make_home "$TMP_ROOT/long-turn")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"
at 120; wake 1; expect_held minute-2
at 600; sleep 1.5
at 900; fm_wake_append signal other.status "fixture wake at minute 15"; expect_held minute-15
at 1200; sleep 1.5
at 0
set_mtime "$state/.claude-autoarm-epoch" "$(( $(real_now) - 3600 ))"
set_mtime "$state/.last-watcher-beat" "$(( $(real_now) - 3600 ))"
sleep 2.5
fm_autoarm_claim_open "$state" 300 && log claim-open
fm_autoarm_midturn_healthy "$state" 300 && log midturn-healthy
turn_end; wait_owner'
  assert_event "$dir" held-minute-2 "the minute 2 wake did not wait"
  assert_event "$dir" held-minute-15 "a turn longer than any fixed bound must still hold its wakes"
  assert_event "$dir" claim-open "the turn-end guard would see the waiting claim as dead"
  assert_event "$dir" midturn-healthy "the pull guard would report supervision off during the wait"
  assert_before "$dir" turn-ended "owner-exit rc=2" "the wakes must arrive after the turn ended"
  assert_grep 'fixture wake 1' "$dir/state/.wake-queue" "the minute 2 wake left the queue before delivery"
  assert_grep 'fixture wake at minute 15' "$dir/state/.wake-queue" "the minute 15 wake left the queue before delivery"
  pass "notif-bury: a 20 minute captain turn gets both of its wakes after it ends"
}

# Escape ends a turn with no Stop hook: the transcript's interrupt entry ends the
# wait. An older interrupt and a tool result quoting the marker do not.
test_an_interrupted_turn_gets_its_wake_at_once() {
  local dir
  dir=$(make_home "$TMP_ROOT/interrupted")
  run_session "$dir" 'interrupt "$(( $(real_now) - 100 ))"
start_owner; prompt "$CAPTAIN_PROMPT"
transcript_entry "$(real_now)" "[{\"type\":\"tool_result\",\"content\":\"[Request interrupted by user]\"}]"
wake 1; expect_held before-interrupt
interrupt "$(real_now)"
wait_owner'
  assert_event "$dir" held-before-interrupt "only this turn's own interrupt may end the wait"
  assert_before "$dir" "owner-exit rc=2" cleanup "an interrupted turn must get its wake promptly"
  pass "notif-bury: an interrupted captain turn gets its wake at once"
}

# A session that died mid-turn writes nothing more: one command's ten minutes of
# silence still holds, anything longer does not.
test_a_dead_turn_gets_its_wake_after_the_silence_bound() {
  local dir
  dir=$(make_home "$TMP_ROOT/dead-turn")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"; wake 1
clock 600; expect_held ten-minute-command
clock 700; wait_owner'
  assert_event "$dir" held-ten-minute-command "a command running ten minutes is still a live turn"
  assert_before "$dir" "owner-exit rc=2" cleanup "a silent turn must not starve the wake"
  pass "notif-bury: a dead captain turn gets its wake after the silence bound"
}

test_a_failure_notice_waits_for_the_captain_turn() {
  local dir
  dir=$(make_home "$TMP_ROOT/failure-notice")
  run_session "$dir" ': > "$state/arm-fail"
start_owner; prompt "$CAPTAIN_PROMPT"
: > "$state/arm-release-1"; : > "$state/arm-release-2"; wait_arms 2
expect_held failure
turn_end; wait_owner'
  assert_event "$dir" held-failure "the failure notice did not wait"
  assert_before "$dir" turn-ended "owner-exit rc=2" "the failure notice must arrive after the turn ended"
  assert_contains "$(cat "$dir/state/owner-out")" "auto-arm FAILED" "the delivered notice lost its text"
  pass "notif-bury: a failure notice waits for the captain turn to end"
}

# A signalled hook is being ended (Claude's timeout kill): it must not sit out
# the captain's turn holding its claim, or that turn's Stop defers to it and
# nothing is left armed.
test_term_during_the_wait_releases_the_claim_and_stop_rearms() {
  local dir
  dir=$(make_home "$TMP_ROOT/term-during-wait")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"; wake 1; expect_held turn
fm_autoarm_ledger_read "$state"; kill -TERM "$FM_AUTOARM_OWNER"
wait_owner
fm_autoarm_claim_open "$state" 300 || log claim-released
turn_end; wait_arms 2'
  assert_event "$dir" held-turn "the wake did not wait before the TERM"
  assert_before "$dir" owner-exit turn-ended "a signalled hook waited for the captain's turn"
  assert_event "$dir" claim-released "a signalled hook kept its claim open"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" = 2 ] \
    || fail "the turn's Stop did not arm again (events: $(events "$dir"))"
  assert_grep 'fixture wake 1' "$dir/state/.wake-queue" "the held wake left the queue"
  pass "notif-bury: a TERM during the wait releases the claim and the turn's Stop arms again"
}

# The captain's turn drained and acknowledged the held wake: nothing is left to
# say, so the same hook arms again and delivers the next wake.
test_a_wake_drained_during_the_turn_rearms() {
  local dir out
  dir=$(make_home "$TMP_ROOT/drained")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"; wake 1; expect_held turn
fm_recovery_marker_begin_handling "$state/.watcher-down"
fm_recovery_marker_snapshot "$state/.watcher-down"
fm_recovery_marker_ack "$state/.watcher-down" "${FM_RECOVERY_MARKER_TOKEN##*:}"
: > "$FM_WAKE_QUEUE"
turn_end; wait_arms 2; expect_held rearmed
wake 2; wait_owner'
  assert_event "$dir" held-rearmed "a drained wake must leave a fresh arm waiting, not end the hook"
  assert_before "$dir" wake-2-queued "owner-exit rc=2" "the next wake must be delivered"
  out=$(cat "$dir/state/owner-out")
  assert_contains "$out" "fixture wake 2" "the next rewake lost its wake line"
  assert_not_contains "$out" "fixture wake 1" "the handled wake must not be delivered again"
  pass "notif-bury: a wake drained during the captain turn arms the next cycle"
}

# The supervision host has no successor watcher, and a drain not yet
# acknowledged must not read as a failed hand-back.
test_a_host_wake_drained_but_unacked_rearms_without_an_alarm() {
  local dir
  dir=$(make_host_home "$TMP_ROOT/drained-host")
  run_session "$dir" 'start_owner; prompt "$CAPTAIN_PROMPT"; wake 1; expect_held turn
fm_recovery_marker_begin_handling "$state/.watcher-down"
turn_end; wait_arms 2; expect_held rearmed
wake 2; wait_owner'
  assert_event "$dir" held-rearmed "a drained wake must leave a fresh host park waiting"
  assert_event "$dir" "owner-exit rc=2" "the next wake must be delivered"
  assert_not_contains "$(cat "$dir/state/owner-out")" "FAILED" "a drained wake raised a false failure alarm"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a drained wake started a failure episode"
  pass "notif-bury: a host wake drained during the captain turn arms again without an alarm"
}

# A hook already 10000 seconds old has 17000 of its 27000 second park bound left,
# and every later park gets that, however many times it arms again.
test_every_later_host_park_gets_what_is_left_of_the_hook_lifetime() {
  local dir park n
  dir=$(make_host_home "$TMP_ROOT/park-budget")
  run_session "$dir" 'HOOK_AGE=10000; start_owner
for n in 1 2 3; do
  prompt "$CAPTAIN_PROMPT"; wake "$n"; expect_held "turn-$n"
  fm_recovery_marker_begin_handling "$state/.watcher-down"
  turn_end; wait_arms "$((n + 1))"
done'
  [ "$(wc -l < "$dir/state/park-seconds" | tr -d ' ')" = 4 ] \
    || fail "expected three re-arms (events: $(events "$dir"))"
  for n in 2 3 4; do
    park=$(sed -n "${n}p" "$dir/state/park-seconds")
    [ "$park" != unset ] && [ "$park" -le 17000 ] && [ "$park" -gt 16000 ] \
      || fail "park $n must get what is left of the hook's lifetime, got: $park"
  done
  pass "notif-bury: every later host park gets what is left of the hook's lifetime"
}

# An open record with no sign of life, left by a turn that never reported its
# end, holds nothing.
test_a_stale_turn_marker_never_holds_a_wake() {
  local dir
  dir=$(make_home "$TMP_ROOT/stale-marker")
  run_session "$dir" 'start_owner
printf "open %s\n" "$(( $(real_now) - 3600 ))" > "$state/.claude-captain-turn"
: > "$transcript"; set_mtime "$transcript" "$(( $(real_now) - 3600 ))"
wake 1; wait_owner'
  assert_before "$dir" "owner-exit rc=2" cleanup "a stale open-turn marker held a wake"
  pass "notif-bury: a stale open-turn marker never holds a wake"
}

fm_test_run \
  test_wake_during_a_captain_turn_waits_for_the_turn_to_end \
  test_wake_during_a_machine_turn_is_not_held \
  test_wake_while_idle_is_delivered_at_once \
  test_a_long_turn_holds_every_wake_until_it_ends \
  test_an_interrupted_turn_gets_its_wake_at_once \
  test_a_dead_turn_gets_its_wake_after_the_silence_bound \
  test_a_failure_notice_waits_for_the_captain_turn \
  test_term_during_the_wait_releases_the_claim_and_stop_rearms \
  test_a_wake_drained_during_the_turn_rearms \
  test_a_host_wake_drained_but_unacked_rearms_without_an_alarm \
  test_every_later_host_park_gets_what_is_left_of_the_hook_lifetime \
  test_a_stale_turn_marker_never_holds_a_wake
