#!/usr/bin/env bash
# tests/fm-quiet-secondmates.test.sh - config/quiet-secondmates: a listed
# secondmate's routine status lines (its own captain holds, resolved answers,
# and done lines acknowledging a firstmate steer) stop waking the primary on
# their own and wait as unread for the next drain, while anything that needs
# the primary still wakes at once. Everything here drives the real
# bin/fm-watch.sh and bin/fm-wake-drain.sh over crafted status logs, so the
# rule is proven where the captain feels it: a wake turn that happens or does
# not, and an UNREAD STATUS section that must still carry the quiet lines.
# The classifier rule itself is stated in bin/fm-classify-lib.sh ("Quiet
# secondmates") and the setting in docs/configuration.md.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-quiet-secondmates-tests)

CORR=0123456789abcdef

# setup_case <name> <quiet-list|ABSENT> [<mate-id>]: a hermetic home whose mate
# status log holds one already-presented, already-seen bootstrap line, so every
# line a case appends is "new since the last drain and since the watcher last
# looked". <quiet-list> is the literal content of config/quiet-secondmates, or
# ABSENT for a home that never created the file.
# Sets: CASE_DIR CASE_STATE CASE_FAKEBIN CASE_OUT CASE_STATUS.
setup_case() {
  local name=$1 quiet=$2 mate=${3:-mate}
  CASE_DIR=$(make_case "$name")
  CASE_STATE="$CASE_DIR/state"
  CASE_FAKEBIN="$CASE_DIR/fakebin"
  CASE_OUT="$CASE_DIR/watch.out"
  CASE_STATUS="$CASE_STATE/$mate.status"
  mkdir -p "$CASE_DIR/config"
  : > "$CASE_DIR/config/supervision-host-off"
  [ "$quiet" = ABSENT ] || printf '%s\n' "$quiet" > "$CASE_DIR/config/quiet-secondmates"
  export FM_CONFIG_OVERRIDE="$CASE_DIR/config"
  printf 'kind=secondmate\n' > "$CASE_STATE/$mate.meta"
  printf 'note: bootstrap cursor line\n' > "$CASE_STATUS"
  FM_STATE_OVERRIDE="$CASE_STATE" "$DRAIN" >/dev/null 2>&1 \
    || fail "$name: the bootstrap drain failed"
  prime_status_seen "$CASE_STATE" "$CASE_STATUS" || fail "$name: could not mark the bootstrap line seen"
}

# Append the given lines to the case's mate log, then run one real watcher.
# `woke` requires the watcher to surface the append and exit with it queued;
# `quiet` requires it to take the append in (advance its seen marker) and keep
# polling with no exit and no queued wake. Returns 1 on the other outcome.
run_watcher() {  # <woke|quiet> <status-line>...
  local expect=$1 pid cycles=0
  shift
  printf '%s\n' "$@" >> "$CASE_STATUS"
  watch_bg "$CASE_STATE" "$CASE_FAKEBIN" "$CASE_OUT"
  pid=$!
  if [ "$expect" = woke ]; then
    wait_for_exit "$pid" 100 || { reap "$pid"; return 1; }
    grep -F "$CASE_STATUS" "$CASE_STATE/.wake-queue" >/dev/null 2>&1 || return 1
    return 0
  fi
  while [ "$cycles" -lt 2 ]; do
    wait_poll_cycle "$CASE_STATE" "$pid" 300 || { reap "$pid"; return 1; }
    cycles=$((cycles + 1))
  done
  reap "$pid"
  [ ! -s "$CASE_OUT" ] || return 1
  [ ! -s "$CASE_STATE/.wake-queue" ] || return 1
  # Positive evidence the watcher really read the append instead of idling past it.
  [ "$(cat "$CASE_STATE/.seen-mate_status" 2>/dev/null)" = "$(seen_sig "$CASE_STATUS")" ] || return 1
  return 0
}

drain_to() {  # <out-file>
  FM_STATE_OVERRIDE="$CASE_STATE" "$DRAIN" > "$1" 2>/dev/null || fail "drain failed: $(cat "$1")"
}

# A listed mate's routine line is held back and then read, once, at the next
# drain, which has no queued wake of any kind for that file.
assert_quiet_then_unread() {  # <case-label> <needle-in-drain> <status-line>...
  local label=$1 needle=$2 drain
  shift 2
  drain="$CASE_DIR/drain.out"
  run_watcher quiet "$@" \
    || fail "$label: the watcher woke (or never read) a listed mate's routine line: $(cat "$CASE_OUT" 2>/dev/null)"
  drain_to "$drain"
  grep -F 'UNREAD STATUS' "$drain" >/dev/null \
    || fail "$label: the quiet line never reached UNREAD STATUS: $(cat "$drain")"
  grep -F "$needle" "$drain" >/dev/null \
    || fail "$label: UNREAD STATUS lost the quiet line '$needle': $(cat "$drain")"
  if grep "$(printf '\tsignal\t')" "$drain" >/dev/null; then
    fail "$label: a signal wake was queued for a quiet line: $(cat "$drain")"
  fi
  # Presented once: after the caller acknowledges the presentation (the stopped
  # watcher leaves a recovery cycle that needs it), a further drain carries no
  # UNREAD STATUS section. (A still unanswered hold legitimately stays in OPEN
  # DECISIONS, which is not unread.)
  ack_stopped_cycle "$CASE_STATE" >/dev/null 2>&1 || fail "$label: could not acknowledge the presented cycle"
  drain_to "$drain"
  if grep -F 'UNREAD STATUS' "$drain" >/dev/null; then
    fail "$label: the quiet line was replayed as unread after it was presented: $(cat "$drain")"
  fi
}

test_absent_config_keeps_todays_wake() {
  setup_case absent-config ABSENT
  run_watcher woke "needs-decision [key=captain-hold-f1]: pick a registry" \
    || fail "with no config/quiet-secondmates the mate's own hold no longer woke the primary"
  pass "absent config: a mate's captain-hold line still wakes, unchanged"
}

test_listed_needs_decision_waits_as_unread() {
  setup_case listed-hold $'prime-mate\nmate'
  assert_quiet_then_unread listed-hold 'mate needs-decision [key=captain-hold-f1]: pick a registry' \
    "needs-decision [key=captain-hold-f1]: pick a registry"
  pass "listed mate: its own captain hold gives no wake and is read at the next drain"
}

test_listed_hold_also_folds_into_open_decisions() {
  local drain
  setup_case listed-hold-open 'mate'
  run_watcher quiet "needs-decision [key=captain-hold-f2]: pick a registry" \
    || fail "listed mate hold woke the primary"
  drain="$CASE_DIR/drain.out"
  drain_to "$drain"
  grep -F 'OPEN DECISIONS' "$drain" >/dev/null \
    || fail "a quiet hold that is still unanswered is missing from OPEN DECISIONS: $(cat "$drain")"
  grep -F 'captain-hold-f2' "$drain" >/dev/null \
    || fail "OPEN DECISIONS lost the quiet hold's key: $(cat "$drain")"
  pass "listed mate: a held-back hold still shows in OPEN DECISIONS at the next drain"
}

test_listed_resolved_waits_as_unread() {
  setup_case listed-resolved 'mate'
  assert_quiet_then_unread listed-resolved 'mate resolved [key=captain-hold-f1]: took the registry answer' \
    "resolved [key=captain-hold-f1]: took the registry answer"
  pass "listed mate: a recorded answer (resolved) gives no wake and is read at the next drain"
}

test_listed_steer_acknowledgement_waits_as_unread() {
  setup_case listed-ack 'mate'
  assert_quiet_then_unread listed-ack "done [corr=$CORR]: got it, will do" \
    "done [corr=$CORR]: got it, will do"
  pass "listed mate: a done line acknowledging a steer gives no wake and is read at the next drain"
}

test_listed_mixed_routine_lines_all_read_once() {
  setup_case listed-mixed 'mate'
  assert_quiet_then_unread listed-mixed "done [corr=$CORR]: acknowledged" \
    "needs-decision [key=captain-hold-m1]: choose A or B" \
    "resolved [key=captain-hold-m1]: took A" \
    "done [corr=$CORR]: acknowledged"
  pass "listed mate: several routine lines in one batch are all absorbed together"
}

test_listed_non_routine_lines_still_wake() {
  local line n=0
  for line in \
    'blocked [key=need-token]: cannot reach the registry' \
    'failed: build broke on main' \
    'done [at=1]: shipped the fix' \
    'done [key=merged-worker-1]: merged worker-1 https://github.com/o/r/pull/9' \
    "done [corr=$CORR]: PR https://github.com/o/r/pull/9 is ready for review" \
    "done [corr=$CORR]: opened a pull request for review" \
    'needs-decision [key=ask-primary]: should I rebase onto main' \
    'needs-decision: unkeyed question for the primary' \
    'note: routed reply landed in the parent stream' \
    'working [corr=0123456789abcdef]: mirrored line' \
    'shrug: an unknown verb' \
    'a line with no verb at all'; do
    n=$((n + 1))
    setup_case "listed-wakes-$n" 'mate'
    run_watcher woke "$line" \
      || fail "listed mate: '$line' did not wake the primary: $(cat "$CASE_OUT" 2>/dev/null)"
  done
  pass "listed mate: blocked, failed, PR-ready, ordinary done, other questions and unknown kinds still wake at once"
}

test_listed_routine_line_mixed_with_a_blocker_wakes() {
  setup_case listed-mixed-blocker 'mate'
  run_watcher woke \
    "needs-decision [key=captain-hold-m2]: choose A or B" \
    "blocked [key=need-token]: cannot reach the registry" \
    || fail "a blocker behind a routine hold line was held back with it"
  pass "listed mate: a routine line sharing a batch with a blocker wakes"
}

test_unlisted_mate_unchanged() {
  setup_case unlisted-hold $'other-mate\n# comment only\n'
  run_watcher woke "needs-decision [key=captain-hold-f1]: pick a registry" \
    || fail "a mate absent from config/quiet-secondmates lost its wake"
  setup_case unlisted-ack 'other-mate'
  run_watcher woke "done [corr=$CORR]: got it, will do" \
    || fail "an unlisted mate's steer acknowledgement stopped waking"
  pass "unlisted mate: both a hold and an acknowledgement wake exactly as before"
}

test_listing_does_not_quiet_an_ordinary_crewmate() {
  setup_case listed-crewmate 'crew'
  printf 'kind=ship\n' > "$CASE_STATE/crew.meta"
  printf 'note: bootstrap cursor line\n' > "$CASE_STATE/crew.status"
  prime_status_seen "$CASE_STATE" "$CASE_STATE/crew.status"
  printf 'needs-decision [key=captain-hold-c1]: pick a registry\n' >> "$CASE_STATE/crew.status"
  watch_bg "$CASE_STATE" "$CASE_FAKEBIN" "$CASE_OUT"
  local pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a listed id that is a crewmate (not a secondmate) was quieted"; }
  grep -F "$CASE_STATE/crew.status" "$CASE_STATE/.wake-queue" >/dev/null \
    || fail "the crewmate's decision was not queued"
  pass "a listed id whose record is not a secondmate keeps its wake"
}

test_relative_state_dir_finds_its_own_home_config() {
  local home="$TMP_ROOT/relative-state/home"
  mkdir -p "$home/state" "$home/config"
  printf 'mate\n' > "$home/config/quiet-secondmates"
  # A bare relative state dir (the caller's cwd is the home) must resolve to the
  # home's own config, not to the home's parent.
  mkdir -p "$TMP_ROOT/relative-state/config"
  : > "$TMP_ROOT/relative-state/config/quiet-secondmates"
  (
    cd "$home" || exit 2
    unset FM_HOME FM_CONFIG_OVERRIDE
    fm_quiet_secondmate_listed mate state
  ) || fail "a relative state dir did not find its own home's quiet-secondmates"
  (
    cd "$home" || exit 2
    unset FM_HOME FM_CONFIG_OVERRIDE
    ! fm_quiet_secondmate_listed other state
  ) || fail "a relative state dir listed an id its home does not list"
  pass "a relative state dir resolves its own home's config"
}

test_quiet_lines_surface_at_the_next_heartbeat() {
  local pid drain
  setup_case heartbeat-backstop 'mate'
  run_watcher quiet "needs-decision [key=captain-hold-h1]: pick a registry" \
    || fail "listed mate hold woke the primary before the heartbeat"
  # The first watcher run above stopped after absorbing, which leaves a downtime
  # marker a real, still-running watcher would never have; clear it so the run
  # below reports its own heartbeat rather than a recovery wake.
  rm -f "$CASE_STATE/.watcher-down"
  # Age the heartbeat marker so the very next watcher run is due its backstop scan.
  # A fixed epoch far in the past is older than any backed-off interval whatever
  # the real clock reads, so the test never races a tick of the wall clock.
  printf '3\n' > "$CASE_STATE/.heartbeat-streak"
  touch "$CASE_STATE/.last-heartbeat"
  set_mtime 1000000000 "$CASE_STATE/.last-heartbeat"
  PATH="$CASE_FAKEBIN:$PATH" FM_STATE_OVERRIDE="$CASE_STATE" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_CREW_STATE_BIN="$CASE_FAKEBIN/fm-crew-state.sh" "$WATCH" > "$CASE_OUT" &
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the heartbeat did not surface the held-back mate hold"; }
  grep -Fx heartbeat "$CASE_OUT" >/dev/null || fail "the heartbeat wake reason was not printed: $(cat "$CASE_OUT")"
  drain="$CASE_DIR/drain.out"
  drain_to "$drain"
  grep -F 'mate needs-decision [key=captain-hold-h1]: pick a registry' "$drain" >/dev/null \
    || fail "the heartbeat drain did not carry the held-back line: $(cat "$drain")"
  pass "a held-back mate hold surfaces at the next heartbeat"
}

test_listed_child_outcome_waits_as_unread() {
  setup_case listed-child-done 'mate'
  assert_quiet_then_unread listed-child-done \
    'mate done [key=child-outcome-worker-1-done-01234567]: child worker-1 done: PR https://github.com/o/r/pull/9 local CI green pr=https://github.com/o/r/pull/9 mode=no-mistakes yolo=on' \
    'done [key=child-outcome-worker-1-done-01234567]: child worker-1 done: PR https://github.com/o/r/pull/9 local CI green pr=https://github.com/o/r/pull/9 mode=no-mistakes yolo=on'
  setup_case listed-child-failed 'mate'
  assert_quiet_then_unread listed-child-failed \
    'mate failed [key=child-outcome-worker-2-failed-89abcdef]: child worker-2 failed: build broke' \
    'failed [key=child-outcome-worker-2-failed-89abcdef]: child worker-2 failed: build broke'
  pass "listed mate: child outcome lines (done and failed) give no wake and are read at the next drain"
}

test_listed_child_pr_ready_waits_as_unread() {
  setup_case listed-child-pr 'mate'
  assert_quiet_then_unread listed-child-pr \
    'mate done [key=child-pr-worker-1]: child worker-1 PR ready: https://github.com/o/r/pull/9 mode=no-mistakes yolo=on' \
    'done [key=child-pr-worker-1]: child worker-1 PR ready: https://github.com/o/r/pull/9 mode=no-mistakes yolo=on'
  pass "listed mate: a child PR-ready line gives no wake and is read at the next drain"
}

test_listed_child_lines_with_own_blocked_wakes() {
  setup_case listed-child-with-blocker 'mate'
  run_watcher woke \
    'done [key=child-pr-worker-1]: child worker-1 PR ready: https://github.com/o/r/pull/9 mode=no-mistakes yolo=on' \
    'done [key=child-outcome-worker-1-done-01234567]: child worker-1 done: PR https://github.com/o/r/pull/9 local CI green' \
    'blocked [key=need-token]: cannot reach the registry' \
    || fail "a mate's own blocked line behind child lines was held back with them"
  pass "listed mate: child lines sharing a batch with the mate's own blocked line wake"
}

fm_test_run \
  test_absent_config_keeps_todays_wake \
  test_listed_needs_decision_waits_as_unread \
  test_listed_hold_also_folds_into_open_decisions \
  test_listed_resolved_waits_as_unread \
  test_listed_steer_acknowledgement_waits_as_unread \
  test_listed_mixed_routine_lines_all_read_once \
  test_listed_child_outcome_waits_as_unread \
  test_listed_child_pr_ready_waits_as_unread \
  test_listed_child_lines_with_own_blocked_wakes \
  test_listed_non_routine_lines_still_wake \
  test_listed_routine_line_mixed_with_a_blocker_wakes \
  test_unlisted_mate_unchanged \
  test_listing_does_not_quiet_an_ordinary_crewmate \
  test_relative_state_dir_finds_its_own_home_config \
  test_quiet_lines_surface_at_the_next_heartbeat
