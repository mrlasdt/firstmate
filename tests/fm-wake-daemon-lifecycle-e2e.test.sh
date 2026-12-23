#!/usr/bin/env bash
# tests/fm-wake-daemon-lifecycle-e2e.test.sh - the watcher + supervise-daemon
# lifecycle, end to end, over one shared state root and a shimmed tmux:
#
#   routine status -> self-handled, queued
#   terminal status written while the watcher is DOWN -> caught on restart (catch-up)
#   drain queued records -> exactly ONE captain-relevant digest is buffered
#   housekeeping catch-all scan -> NO duplicate digest
#   buffered digest flushes to the supervisor pane as exactly ONE submission
#   stale working-pane: transient (self + marker) -> persistent (escalates once,
#     clears its marker) -> resumed/busy (clears without escalating)
#
# This proves the operator-visible routing/queueing/dedupe behavior through real
# fm-watch.sh runs plus the daemon's own functions. The captain-relevant
# status-phrase matrix and the lock-primitive races stay as focused units
# (fm-daemon.test.sh, fm-watcher-lock.test.sh) - an e2e cannot deterministically
# cover a race, and the phrase list is a product contract worth a dedicated test.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
DAEMON="$ROOT/bin/fm-supervise-daemon.sh"

# Source the daemon's pure functions (its main loop is guarded out under sourcing).
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=/dev/null
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-wake-daemon-e2e)

# Run the daemon-managed watcher once: under the supervise-daemon (away mode) the
# watcher is one-shot - it exits with a single reason line on EVERY wake and the
# daemon does the triage. This e2e exercises exactly that path, so it runs with
# state/.afk present (which the daemon owns) to keep the watcher one-shot; the
# always-on standalone triage is covered by fm-watch-triage.test.sh. fakebin
# shadows tmux. Echoes nothing; the caller reads $out.
run_watcher_once() {
  local state=$1 fakebin=$2 out=$3
  mkdir -p "$state"
  date '+%s' > "$state/.afk"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  # The watcher exits by itself once it wakes; the limit only stops a hung one,
  # so it must not sit near what a busy host needs.
  wait_for_exit "$!" 600
}

ack_handled_wakes() {  # <state> <drain-stderr>
  local state=$1 drain_err=$2 sequence generation
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$drain_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$drain_err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# --- Phase 1: routine self-handled, queued; terminal caught after restart ---
test_routine_then_terminal_after_restart() {
  local dir state fakebin out drain_out drain_err status_file
  dir=$(make_supercase wd-lifecycle)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  drain_err="$dir/drain.err"
  status_file="$state/task-w1.status"

  # A routine status fires a signal; the watcher queues it and exits.
  printf 'working: building\n' > "$status_file"
  run_watcher_once "$state" "$fakebin" "$out" || fail "watcher did not exit for the routine signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not report the routine signal"

  # Drain it and route through the daemon: a routine status self-handles.
  FM_STATE_OVERRIDE="$state" "$DRAIN" --no-status > "$drain_out" 2> "$drain_err" \
    || fail "drain after routine signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "routine signal was not queued"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "routine wake acknowledgement failed"
  [ ! -s "$state/.subsuper-escalations" ] || fail "routine status was escalated by the daemon"

  # The watcher is now DOWN (one-shot exit). A terminal status lands while it is
  # down; the next watcher run must catch it up (losslessness across restart).
  printf 'done: PR https://example.test/pr/900\n' >> "$status_file"
  : > "$out"
  run_watcher_once "$state" "$fakebin" "$out" || fail "restarted watcher did not exit for the terminal signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "terminal signal written while watcher down was not caught on restart"

  # Drain and route the terminal: exactly ONE digest is buffered.
  : > "$drain_out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --no-status > "$drain_out" 2> "$drain_err" \
    || fail "drain after terminal signal failed"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "terminal wake acknowledgement failed"
  [ -s "$state/.subsuper-escalations" ] || fail "captain-relevant terminal status was not buffered"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "expected exactly one buffered digest after the terminal signal"

  # The catch-all heartbeat scan must NOT re-escalate the same status (no dup).
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "catch-all scan duplicated the already-buffered digest"

  # With afk active, the buffered digest flushes to the supervisor pane as ONE
  # submission (one typed line + one Enter), then the buffer clears.
  local sent
  sent="$dir/sent.log"; : > "$sent"
  printf '❯\n' > "$dir/pane.txt"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "escalate_flush failed for the buffered digest"
  [ "$(grep -c '\[ENTER\]' "$sent")" -eq 1 ] || fail "buffered digest was not submitted exactly once"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after a successful flush"
  pass "lifecycle: routine self-handles, terminal survives a watcher restart, buffers once, no dup, injects once"
}

# --- Phase 2: stale working-pane transient -> persistent -> resumed ----------
test_stale_pane_transient_persistent_resume() {
  local dir state fakebin win key resumed_gen
  dir=$(make_supercase wd-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-stale-w2"
  key=$(printf '%s' "stale-w2" | tr ':/.' '___')
  printf 'working: compiling\n' > "$state/stale-w2.status"

  # Transient: first stale observation self-handles and records a marker.
  stale_marker_record "$win" "$state"
  case "$(FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")" in
    self\|*) : ;;
    *) fail "transient stale did not self-handle" ;;
  esac
  [ -e "$state/.subsuper-stale-$key" ] || fail "transient stale did not record a persistence marker"

  # Persistent: the marker ages past the threshold and the pane is still idle, so
  # housekeeping escalates exactly once and clears the marker.
  printf 'idle prompt $\n' > "$dir/pane.txt"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  : > "$state/.subsuper-escalations" 2>/dev/null || true
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state" \
    2>"$dir/housekeeping.err"
  [ ! -s "$dir/housekeeping.err" ] \
    || fail "missing task metadata leaked a raw read error: $(cat "$dir/housekeeping.err")"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent stale did not escalate"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after escalation"

  # Resumed: a fresh transient marker but the crew is provably working again ->
  # housekeeping clears the marker without escalating. The proof is the crew's
  # own semantic busy-state record (bin/fm-busy-lib.sh), not rendered pane text.
  stale_marker_record "$win" "$state"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  printf 'Working...\n' > "$dir/pane.txt"
  fm_write_meta "$state/stale-w2.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  resumed_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" stale-w2)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" stale-w2 busy --gen "$resumed_gen" \
    --source pi-ext --event agent-start
  : > "$state/.subsuper-escalations"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "resumed stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resumed (busy) stale was escalated"
  pass "lifecycle: stale pane transient self-handles, persistent escalates once and clears, resumed clears quietly"
}

# --- Phase 3: a daemon start carries only what the main session has not read --
# Main-session turns with no daemon: the real watcher wakes, the real drain
# presents and the wake is acknowledged, until the appended status has signaled.
# Other due wakes (a recovery resurface) can come first.
main_session_reads() {  # <state> <fakebin> <dir>
  local state=$1 fakebin=$2 dir=$3 turn=0
  while [ "$turn" -lt 4 ]; do
    run_watcher_once "$state" "$fakebin" "$dir/watch.out" || fail "watcher did not wake the main session"
    rm -f "$state/.afk"
    FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
      || fail "main session drain failed"
    ack_handled_wakes "$state" "$dir/drain.err" || fail "main session acknowledgement failed"
    ! grep -q '^signal:' "$dir/watch.out" || return 0
    turn=$((turn + 1))
  done
  fail "the appended status never signaled the main session: $(cat "$dir/watch.out")"
}

daemon_read_every_log() {  # <state>
  local f task
  for f in "$1"/*.status; do
    task=$(basename "$f" .status)
    [ "$(status_seen_offset "$1" "$task")" -eq "$(wc -c < "$f")" ] || return 1
  done
}

# Run the real daemon until its first pass has read every log and buffered
# <needle>, keep that buffer (everything its first digest would carry) in <out>,
# then stop it.
daemon_first_digest() {  # <state> <fakebin> <needle> <out>
  local state=$1 fakebin=$2 needle=$3 out=$4 pid i=0
  printf 'quiet\n' > "$state/.afk"
  rm -f "$state/.subsuper-escalations" "$state/.subsuper-last-scan" "$state/.subsuper-last-housekeep"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=tmux \
    FM_SUPERVISOR_TARGET=firstmate:supervisor FM_ESCALATE_BATCH_SECS=999999 FM_MAX_DEFER_SECS=0 \
    FM_HOUSEKEEPING_TICK=1 FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$DAEMON" > "$out.daemon" 2>&1 &
  pid=$!
  while [ "$i" -lt 300 ] \
    && ! { daemon_read_every_log "$state" && grep -F "$needle" "$state/.subsuper-escalations" >/dev/null 2>&1; }; do
    sleep 0.1
    i=$((i + 1))
  done
  cp "$state/.subsuper-escalations" "$out" 2>/dev/null || : > "$out"
  kill -TERM "$pid" 2>/dev/null || true
  wait_for_exit "$pid" 100 || fail "daemon did not stop: $(cat "$out.daemon")"
  rm -f "$state/.afk" "$state/.subsuper-escalations"
  grep -F "$needle" "$out" >/dev/null \
    || fail "the first digest never carried the unread line '$needle': $(cat "$out" "$out.daemon")"
}

test_daemon_start_skips_what_the_main_session_read() {
  local dir state fakebin mate crew
  dir=$(make_supercase wd-handled)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mate="$state/mate.status"
  crew="$state/task-c3.status"
  mkdir -p "$dir/config"
  printf 'mate\n' > "$dir/config/quiet-secondmates"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  export FM_CONFIG_OVERRIDE="$dir/config"

  # No daemon has ever run here: the main session read these itself.
  printf 'done [corr=0123456789abcdef]: old mate result\nnote: old mate note\n' > "$mate"
  printf 'done: old crew result\n' > "$crew"
  main_session_reads "$state" "$fakebin" "$dir"

  # A routine mate line lands while no session runs, so nobody has read it.
  printf 'done [corr=0123456789abcdef]: unread mate result one\n' >> "$mate"
  daemon_first_digest "$state" "$fakebin" 'unread mate result one' "$dir/first.digest"
  ! grep -F 'old ' "$dir/first.digest" >/dev/null \
    || fail "the first daemon start re-escalated lines already read: $(cat "$dir/first.digest")"

  # The daemon stops, the main session reads more on its own, and the next
  # start must not hand those back either.
  printf 'done: later crew result\n' >> "$crew"
  main_session_reads "$state" "$fakebin" "$dir"
  printf 'done [corr=0123456789abcdef]: unread mate result two\n' >> "$mate"
  daemon_first_digest "$state" "$fakebin" 'unread mate result two' "$dir/second.digest"
  ! grep -E 'old |later crew result|unread mate result one' "$dir/second.digest" >/dev/null \
    || fail "a daemon restart re-escalated lines already handled: $(cat "$dir/second.digest")"
  unset FM_CONFIG_OVERRIDE
  pass "lifecycle: a daemon start carries only the status lines nobody has handled"
}

# The daemon's own drain shows its status sections to nobody, so it must not
# count as the main session having read them.
test_daemon_drain_does_not_mark_status_read() {
  local dir state fakebin mate other
  dir=$(make_supercase wd-unread)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mate="$state/mate.status"
  other="$state/task-o4.status"
  mkdir -p "$dir/config"
  printf 'mate\n' > "$dir/config/quiet-secondmates"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  export FM_CONFIG_OVERRIDE="$dir/config"
  printf 'note: bootstrap\n' > "$mate"
  main_session_reads "$state" "$fakebin" "$dir"

  # The daemon drains a wake for another task while a mate line it has not yet
  # classified is waiting, and stops before its catch-all scan reaches it.
  printf 'working: building\n' > "$other"
  run_watcher_once "$state" "$fakebin" "$dir/watch.out" || fail "watcher did not wake for the other task"
  printf 'done [corr=0123456789abcdef]: waiting mate result\n' >> "$mate"
  FM_STATE_OVERRIDE="$state" handle_durable_wakes "$(cat "$dir/watch.out")" "$state" >/dev/null 2>&1 \
    || fail "the daemon could not handle the other task's wake"
  rm -f "$state/.afk"
  daemon_first_digest "$state" "$fakebin" 'waiting mate result' "$dir/next.digest"
  unset FM_CONFIG_OVERRIDE
  pass "lifecycle: a line the daemon drained but never classified still escalates"
}

# A session-start drain moves the presentation cursor past a whole unread span
# while printing only some of its lines; only printed lines count as handled.
test_daemon_start_goes_by_what_a_drain_printed() {
  local dir state fakebin passed shown
  dir=$(make_supercase wd-printed)
  state="$dir/state"
  fakebin="$dir/fakebin"
  passed="$state/task-p5.status"
  shown="$state/task-b6.status"

  printf 'failed: deploy broke, needs a human\nnote: logs attached\n' > "$passed"
  printf 'done: backstopped crew result\n' > "$shown"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "session-start drain failed"
  grep -F 'note: logs attached' "$dir/drain.out" >/dev/null \
    || fail "the drain did not print the note: $(cat "$dir/drain.out")"
  ! grep -F 'deploy broke' "$dir/drain.out" >/dev/null \
    || fail "fixture: the drain printed the failed line: $(cat "$dir/drain.out")"
  grep -F 'backstopped crew result' "$dir/drain.out" >/dev/null \
    || fail "the drain backstop did not print the done line: $(cat "$dir/drain.out")"

  daemon_first_digest "$state" "$fakebin" 'deploy broke' "$dir/first.digest"
  ! grep -F 'backstopped crew result' "$dir/first.digest" >/dev/null \
    || fail "a line the backstop printed was escalated again: $(cat "$dir/first.digest")"
  pass "lifecycle: a daemon start skips only the status lines a drain printed"
}

# The OPEN DECISIONS section prints a decision line to the session, so a daemon
# start counts it as shown; a decision no drain printed is still escalated.
test_daemon_start_goes_by_what_open_decisions_printed() {
  local dir state fakebin shown unseen
  dir=$(make_supercase wd-decisions)
  state="$dir/state"
  fakebin="$dir/fakebin"
  shown="$state/task-d7.status"
  unseen="$state/task-n8.status"

  printf 'needs-decision [key=pick-db]: choose a database\nnote: schema attached\n' > "$shown"
  printf 'note: first mate note\n' > "$unseen"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "session-start drain failed"
  grep -F 'choose a database' "$dir/drain.out" >/dev/null \
    || fail "the drain did not print the open decision: $(cat "$dir/drain.out")"

  printf 'failed: later build broke\n' >> "$shown"
  printf 'needs-decision [key=never-printed]: unseen call\n' >> "$unseen"
  daemon_first_digest "$state" "$fakebin" 'unseen call' "$dir/first.digest"
  grep -F 'later build broke' "$dir/first.digest" >/dev/null \
    || fail "a line no drain printed was not escalated: $(cat "$dir/first.digest")"
  ! grep -F 'choose a database' "$dir/first.digest" >/dev/null \
    || fail "a decision the drain printed was escalated again: $(cat "$dir/first.digest")"
  pass "lifecycle: a daemon start skips decisions a drain printed and escalates the ones it did not"
}

# The daemon's position stops at the first line no drain printed, but a line
# printed after it is still handled; and once the daemon has read past printed
# lines, the next drain no longer keeps their spans.
test_daemon_scan_skips_printed_lines_after_an_unprinted_one() {
  local dir state fakebin crew old_size spans
  dir=$(make_supercase wd-after-unprinted)
  state="$dir/state"
  fakebin="$dir/fakebin"
  crew="$state/task-u9.status"

  printf 'failed: early crash, needs a human\ndone: later crew result\n' > "$crew"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "session-start drain failed"
  grep -F 'later crew result' "$dir/drain.out" >/dev/null \
    || fail "fixture: the drain did not print the done line: $(cat "$dir/drain.out")"
  ! grep -F 'early crash' "$dir/drain.out" >/dev/null \
    || fail "fixture: the drain printed the failed line: $(cat "$dir/drain.out")"

  daemon_first_digest "$state" "$fakebin" 'early crash' "$dir/first.digest"
  ! grep -F 'later crew result' "$dir/first.digest" >/dev/null \
    || fail "a printed line after an unprinted one was escalated again: $(cat "$dir/first.digest")"

  old_size=$(wc -c < "$crew")
  printf 'note: follow-up\n' >> "$crew"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain2.out" 2> "$dir/drain2.err" \
    || fail "second drain failed"
  spans=$(awk -F '\t' '$1 == "task-u9" { print $5 }' "$state/.status-presentation-cursor")
  [ -n "$spans" ] || fail "the second drain recorded no printed span for the new note"
  ! printf '%s' "$spans" | tr ',' '\n' | awk -F- -v size="$old_size" '$2 + 0 <= size + 0 { found = 1 } END { exit !found }' \
    || fail "printed spans the daemon already read past were kept: $spans"
  pass "lifecycle: the daemon skips printed lines after an unprinted one and the drain drops spans it read past"
}

test_routine_then_terminal_after_restart
test_stale_pane_transient_persistent_resume
test_daemon_start_goes_by_what_a_drain_printed
test_daemon_start_skips_what_the_main_session_read
test_daemon_drain_does_not_mark_status_read
test_daemon_start_goes_by_what_open_decisions_printed
test_daemon_scan_skips_printed_lines_after_an_unprinted_one
