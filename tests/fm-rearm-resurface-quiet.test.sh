#!/usr/bin/env bash
# tests/fm-rearm-resurface-quiet.test.sh - check: rearm-resurface must not open
# main turns when the wake queue is empty or holds only branch-eligible rows,
# while real check/decision/failure rows still reach main and routine outcomes
# stay durably readable at the next drain.
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"

test_offer_rearm_resurface_delegates_to_queue_contents() {
  local dir state offer
  dir=$(make_home offer-rearm attended)
  state="$dir/state"

  # Signal row in queue -> branch-eligible (not forced main-only).
  printf '1700000001\t1\tsignal\tdemo.status\tworking: step one\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=1' "rearm-resurface with a signal row must be offered to the branch"

  # Heartbeat row in queue -> branch-eligible.
  printf '1700000002\t2\theartbeat\theartbeat\theartbeat: quiet\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=1' "rearm-resurface with a heartbeat row must be offered to the branch"

  # Routine check row only -> branch-eligible.
  printf '1700000009\t9\tcheck\tmonbot-alert.check.sh\tcheck: monbot-alert.check.sh: night runbook step 3 queued\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=1' "rearm-resurface with a routine check row must be offered to the branch"

  # Main-only check row (real-board answer) only -> stays main-only.
  printf '1700000003\t3\tcheck\tprocevent:tg:1\tcheck: procevent lavish lavish-abcdef0123456789 1\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=0' "rearm-resurface with a main-only check row must stay main-only"

  # Needs-decision signal row only -> stays main-only.
  printf '1700000004\t4\tsignal\tdemo.status\tneeds-decision: pick A or B\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=0' "rearm-resurface with a needs-decision row must stay main-only"

  # Main-only check row mixed with a routine signal row -> main must present the check row.
  printf '1700000005\t5\tcheck\tprocevent:tg:1\tcheck: procevent lavish lavish-abcdef0123456789 1\n1700000006\t6\tsignal\tdemo.status\tworking: step one\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=0' "rearm-resurface with a main-only check row mixed with a signal row must stay main-only"

  # Needs-decision row mixed with a routine signal row -> main-only.
  printf '1700000007\t7\tsignal\tdemo.status\tneeds-decision: pick A or B\n1700000008\t8\tsignal\tdemo.status\tworking: step one\n' > "$state/.wake-queue"
  offer=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" node "$ROOT/bin/fm-branch-dispatch.mjs" offer <<< 'check: rearm-resurface')
  assert_contains "$offer" 'eligible=0' "rearm-resurface with a needs-decision row mixed with a signal row must stay main-only"

  pass "offer: check: rearm-resurface routes by queue contents"
}

test_empty_rearm_resurface_suppressed_by_host() {
  local home watcher_pid
  home=$(make_home empty-rearm attended)
  # Seed a pending downtime marker with an empty wake queue before host start.
  printf 'pending:downtime:empty-gen-1\n' > "$home/state/.watcher-down"
  chmod 0600 "$home/state/.watcher-down"
  : > "$home/state/.wake-queue"

  start_host "$home"
  wait_until 150 grep -qs 'suppressed	empty-rearm-resurface	check: rearm-resurface' "$home/state/.supervision-host.log" \
    || fail "empty rearm-resurface was not suppressed: $(cat "$home/state/.supervision-host.log" 2>/dev/null)"
  [ "$(grep -cv '^watcher: started pid=' "$home/host.out")" -eq 0 ] \
    || fail "empty rearm-resurface opened a main wake: $(cat "$home/host.out")"
  [ ! -s "$home/host.rc" ] || fail "empty rearm-resurface exited the host to main: $(cat "$home/host.out")"
  wait_until 150 watcher_live "$home" || fail "host did not start a fresh watcher after suppressing empty rearm"
  stop_home_processes "$home"
  pass "host: empty check: rearm-resurface is suppressed without waking main"
}

test_signal_rearm_resurface_handled_by_branch_and_deferred_durably() {
  local home drained
  home=$(make_home signal-rearm attended)
  printf '1700000010\t10\tsignal\tdemo.status\tworking: build step\n' > "$home/state/.wake-queue"
  printf '10\n' > "$home/state/.wake-queue.seq"
  printf 'pending:downtime:sig-gen-1\n' > "$home/state/.watcher-down"
  chmod 0600 "$home/state/.watcher-down"

  start_host "$home"
  wait_until 250 handled_at_least "$home" 1 \
    || fail "signal rearm-resurface was not handled by branch: $(cat "$home/host.out" 2>/dev/null; cat "$home/state/.supervision-host.log" 2>/dev/null)"
  [ "$(grep -cv '^watcher: started pid=' "$home/host.out")" -eq 0 ] \
    || fail "signal rearm-resurface opened a main wake: $(cat "$home/host.out")"
  assert_grep '"verdict":"routine"' "$home/state/branch-outcomes.jsonl" "branch did not record routine outcome"

  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  assert_contains "$drained" "BRANCH OUTCOMES, ROUTINE" "next drain must surface deferred routine outcome"
  assert_contains "$drained" "demo" "next drain must include the task id from the deferred routine outcome"
  stop_home_processes "$home"
  pass "host: signal rearm-resurface routes to branch and defers routine outcome durably"
}

test_check_rearm_resurface_still_wakes_main() {
  local home
  home=$(make_home check-rearm attended)
  printf '1700000020\t20\tcheck\tsupervision-host-return:9\tcheck: supervision-host outcome 9 for demo [routine] was recorded after the captain returned, so the return brief may not show it; relay it to the captain: built\n' > "$home/state/.wake-queue"
  printf '20\n' > "$home/state/.wake-queue.seq"
  printf 'pending:downtime:chk-gen-1\n' > "$home/state/.watcher-down"
  chmod 0600 "$home/state/.watcher-down"

  start_host "$home"
  wait_until_deadline 60 host_exited "$home" \
    || fail "check rearm-resurface did not pass through to main: $(cat "$home/state/.supervision-host.log" 2>/dev/null)"
  assert_re '^check: rearm-resurface$' "$home/host.out" "check rearm-resurface must reach main"
  assert_re '	pass-through	attended	main-only	check: rearm-resurface' "$home/state/.supervision-host.log" \
    "check rearm-resurface must be logged as main-only pass-through"
  pass "host: check-backed rearm-resurface still wakes main"
}

test_offer_rearm_resurface_delegates_to_queue_contents
test_empty_rearm_resurface_suppressed_by_host
test_signal_rearm_resurface_handled_by_branch_and_deferred_durably
test_check_rearm_resurface_still_wakes_main
printf 'FM_TEST_COMPLETE\n'
