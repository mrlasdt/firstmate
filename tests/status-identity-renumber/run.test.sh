#!/usr/bin/env bash
# A status log keeps its saved read position across a reboot that renumbers the
# device. macOS can report a different st_dev for the same disk after a restart,
# while the inode, birth time, and every byte stay the same.
#
# The renumber is injected at the stat call: BASH_ENV defines functions that
# shadow `stat` and `/usr/bin/stat` in every script under test and substitute a
# chosen number for the %d format field. "Old-format" records are the ones
# written while the saved identity still carried that device number.
#
# The `bash -c` scripts below expand their positional parameters themselves.
# shellcheck disable=SC2016
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/watch-triage-helpers.sh
. "$SUITE_DIR/../watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-status-identity-renumber)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

STAT_SHIM="$TMP_ROOT/renumber-stat.sh"
cat > "$STAT_SHIM" <<'SH'
_fm_renumbered_stat() {
  local bin=$1 arg
  local args=()
  shift
  for arg in "$@"; do args+=("${arg//%d/$FM_TEST_DEVICE}"); done
  command "$bin" "${args[@]}"
}
stat() { _fm_renumbered_stat stat "$@"; }
/usr/bin/stat() { _fm_renumbered_stat /usr/bin/stat "$@"; }
SH

BEFORE_REBOOT=111
AFTER_REBOOT=222

on_device() {  # <device> <command...>
  local device=$1
  shift
  FM_TEST_DEVICE=$device BASH_ENV="$STAT_SHIM" "$@"
}

drain_on_device() {  # <device> <state>
  on_device "$1" env FM_STATE_OVERRIDE="$2" "$DRAIN" 2>/dev/null
}

# The identity an earlier release saved for <file> on <device>.
old_format_identity() {  # <file> <device>
  local out inode epoch birth
  if [ "$(uname)" = Darwin ]; then
    out=$(LC_ALL=C /usr/bin/stat -f '%i|%B|%FB' "$1") || return 1
  else
    out=$(LC_ALL=C stat -c '%i|%W|%w' "$1") || return 1
  fi
  inode=${out%%|*}; out=${out#*|}
  epoch=${out%%|*}; birth=${out#*|}
  if [ "$epoch" != 0 ] && [ -n "$birth" ]; then
    printf 'strong:%s:%s:%s' "$2" "$inode" "$birth"
  else
    printf 'weak:%s:%s' "$2" "$inode"
  fi
}

# --- the replay: drain, renumber, drain --------------------------------------

test_drain_presents_nothing_old_after_a_renumber() {
  local state status out
  state=$(make_case drain-renumber)/state
  status="$state/task.status"
  printf 'note: old history one\nneeds-decision [key=pick]: choose a target\nnote: old history two\n' > "$status"

  out=$(drain_on_device "$BEFORE_REBOOT" "$state") || fail "drain before the reboot failed"
  assert_contains "$out" 'old history one' "setup: the first drain did not present the history"

  out=$(drain_on_device "$AFTER_REBOOT" "$state") || fail "drain after the renumber failed"
  assert_not_contains "$out" 'old history one' "a renumbered device presented old history again"
  assert_not_contains "$out" 'old history two' "a renumbered device presented old history again"
  assert_contains "$out" 'choose a target' "the still-open decision disappeared after the renumber"

  printf 'note: written after the reboot\n' >> "$status"
  out=$(drain_on_device "$AFTER_REBOOT" "$state") || fail "drain of the new line failed"
  [ "$(printf '%s\n' "$out" | grep -c 'written after the reboot')" -eq 1 ] \
    || fail "the line appended after the renumber was not presented once: $out"
  assert_not_contains "$out" 'old history one' "the new line brought old history back"

  out=$(drain_on_device "$AFTER_REBOOT" "$state") || fail "final drain failed"
  assert_not_contains "$out" 'written after the reboot' "the new line was presented twice"
  pass "drain: nothing old after a renumber, the next appended line once"
}

# --- the watcher's own markers, through the real watcher ----------------------

run_watcher_on_device() {  # <device> <dir> <out>; sets WATCHER_PID
  on_device "$1" env PATH="$2/fakebin:$PATH" FM_STATE_OVERRIDE="$2/state" \
    FM_CREW_STATE_BIN="$2/fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$WATCH" > "$3" 2>/dev/null &
  WATCHER_PID=$!
}

assert_watcher_quiet_then_wakes() {  # <device> <dir> <label>
  local device=$1 dir=$2 label=$3 out="$2/watch.out"
  run_watcher_on_device "$device" "$dir" "$out"
  if ! wait_poll_cycle "$dir/state" "$WATCHER_PID" || ! wait_poll_cycle "$dir/state" "$WATCHER_PID"; then
    reap "$WATCHER_PID"
    fail "$label: the watcher woke on an unchanged log: $(cat "$out")"
  fi
  printf 'blocked: written after the reboot\n' >> "$dir/state/task.status"
  wait_for_exit "$WATCHER_PID" 100 || { reap "$WATCHER_PID"; fail "$label: the watcher ignored a new line"; }
  assert_contains "$(cat "$out")" "signal: $dir/state/task.status" "$label: the new line raised no signal"
}

test_watcher_stays_quiet_after_a_renumber() {
  local dir status
  dir=$(make_case watcher-renumber)
  status="$dir/state/task.status"
  printf 'blocked: old history\n' > "$status"
  on_device "$BEFORE_REBOOT" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_status_mark_current "$2" "$3"' \
    _ "$ROOT" "$dir/state" "$status" || fail "setup: could not record the watcher position"
  assert_watcher_quiet_then_wakes "$AFTER_REBOOT" "$dir" "current-format marker"
  pass "watcher: no wake for an already-read log after a renumber, a wake for the next line"
}

test_watcher_accepts_an_old_format_marker() {
  local dir status size identity device label
  # Recorded before the change, then read without or with a reboot in between.
  for device in "$BEFORE_REBOOT" "$AFTER_REBOOT"; do
    label="old-format marker read on device $device"
    dir=$(make_case "watcher-old-$device")
    status="$dir/state/task.status"
    printf 'blocked: old history\n' > "$status"
    size=$(size_of "$status")
    identity=$(old_format_identity "$status" "$BEFORE_REBOOT")
    printf 'v2\t%s\t%s@%s' "$(on_device "$BEFORE_REBOOT" bash -c '. "$1"; status_observed_signature "$2" "$3" "$4"' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$status" "$size" "$identity")" "$size" "$identity" \
      > "$dir/state/.seen-task_status"
    assert_watcher_quiet_then_wakes "$device" "$dir" "$label"
  done
  pass "watcher: an old-format marker keeps its position, with or without a renumber"
}

# --- the upgrade itself: a stuck worker's alerts across the old records ------

# Rewrite every identity saved under <state> into the form the previous release
# wrote, so the next watcher starts over records that release left behind.
to_old_format() {  # <state> <device>
  local state=$1 device=$2 file hex
  hex=$(printf '%s' "$device" | od -An -tx1 | tr -d ' \n')
  for file in "$state"/.[!.]*; do
    [ -f "$file" ] || continue
    LC_ALL=C sed -i.bak \
      -e "s/born:/strong:$device:/g" -e "s/inode:\([0-9]\)/weak:$device:\1/g" \
      -e "s/00626f726e3a/007374726f6e673a${hex}3a/g" -e "s/00696e6f64653a/007765616b3a${hex}3a/g" \
      "$file" || fail "could not rewrite $file"
    rm -f "$file.bak"
  done
}

STUCK_WINDOW="test:fm-stuck"

stuck_watcher() {  # <device> <dir> [env...]; sets WATCHER_PID, output in <dir>/watch.out
  local device=$1 dir=$2
  shift 2
  : > "$dir/watch.out"
  # Not through on_device: a backgrounded function leaves $! naming its subshell,
  # and a quiet round must stop the watcher itself.
  env FM_TEST_DEVICE="$device" BASH_ENV="$STAT_SHIM" PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$dir/state" \
    FM_FAKE_TMUX_WINDOW="$STUCK_WINDOW" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: idle · source: none' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$@" "$WATCH" > "$dir/watch.out" 2>/dev/null &
  WATCHER_PID=$!
}

stuck_alerts() {  # <dir> <label>
  wait_for_exit "$WATCHER_PID" 100 || { reap "$WATCHER_PID"; fail "$2: no alert"; }
  assert_not_contains "$(cat "$1/watch.out")" 'signal:' "$2: an already-read status was raised again"
}

stuck_stays_quiet() {  # <dir> <label>
  if ! wait_poll_cycle "$1/state" "$WATCHER_PID" || ! wait_poll_cycle "$1/state" "$WATCHER_PID"; then
    reap "$WATCHER_PID"
    fail "$2: an early or repeated alert: $(cat "$1/watch.out")"
  fi
  reap "$WATCHER_PID"
  [ ! -s "$1/watch.out" ] || fail "$2: an early or repeated alert: $(cat "$1/watch.out")"
}

stuck_case() {  # <name> <status-line> <status-age-secs>; prints the case dir
  local dir key
  dir=$(make_case "$1")
  key=$(watch_window_key "$STUCK_WINDOW")
  printf 'idle wedged content' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=grok\n' "$STUCK_WINDOW" > "$dir/state/task.meta"
  printf '%s\n' "$2" > "$dir/state/task.status"
  set_mtime "$(( $(date +%s) - $3 ))" "$dir/state/task.status"
  on_device "$BEFORE_REBOOT" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_status_mark_current "$2" "$3"' \
    _ "$ROOT" "$dir/state" "$dir/state/task.status" || fail "setup: could not record the watcher position"
  printf '%s' "$(hash_text 'idle wedged content')" > "$dir/state/.hash-$key"
  printf '1\n' > "$dir/state/.count-$key"
  printf '%s\n' "$dir"
}

test_stuck_worker_alerts_continue_over_old_format_records() {
  local device dir key since rung label
  for device in "$BEFORE_REBOOT" "$AFTER_REBOOT"; do
    label="stuck worker, upgraded watcher on device $device"
    dir=$(stuck_case "ladder-$device" 'working: still wedged' 0)
    key=$(watch_window_key "$STUCK_WINDOW")
    since="$dir/state/.stale-since-$key"
    printf '%s' "$(hash_text 'idle wedged content')" > "$dir/state/.stale-$key"
    for rung in 1 2; do
      echo $(( $(date +%s) - 500 )) > "$since"
      stuck_watcher "$BEFORE_REBOOT" "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=240
      stuck_alerts "$dir" "setup rung $rung"
    done
    to_old_format "$dir/state" "$BEFORE_REBOOT"
    grep -F '@strong:' "$dir/state/.seen-task_status" >/dev/null \
      || grep -F '@weak:' "$dir/state/.seen-task_status" >/dev/null \
      || fail "setup: the seen marker is not in the old form"

    date +%s > "$since"
    stuck_watcher "$device" "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=240
    stuck_stays_quiet "$dir" "$label, before the next rung is due"

    echo $(( $(date +%s) - 500 )) > "$since"
    stuck_watcher "$device" "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=240
    stuck_alerts "$dir" "$label"
    assert_contains "$(cat "$dir/watch.out")" 'escalation 3,' "$label: the ladder did not continue with its next rung"
  done
  pass "watcher: a stuck worker's ladder continues over old-format records, with no early or repeated alert"
}

test_declared_wait_recheck_continues_over_old_format_records() {
  local device dir key throttle label
  for device in "$BEFORE_REBOOT" "$AFTER_REBOOT"; do
    label="declared wait, upgraded watcher on device $device"
    dir=$(stuck_case "wait-$device" 'paused: waiting on the vendor' 500)
    key=$(watch_window_key "$STUCK_WINDOW")
    throttle="$dir/state/.paused-resurfaced-$key"
    stuck_watcher "$BEFORE_REBOOT" "$dir" FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_PAUSE_RESURFACE_SECS=240
    stuck_alerts "$dir" "setup recheck"
    [ -e "$throttle" ] || fail "setup: the first recheck recorded no throttle"
    ack_stopped_cycle "$dir/state" || fail "setup: could not acknowledge the first recheck"
    to_old_format "$dir/state" "$BEFORE_REBOOT"
    grep -E '007374726f6e673a|007765616b3a' "$throttle" >/dev/null \
      || fail "setup: the recheck throttle is not in the old form"

    printf 'idle wedged content, redrawn' > "$dir/pane.txt"
    stuck_watcher "$device" "$dir" FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_PAUSE_RESURFACE_SECS=240
    stuck_stays_quiet "$dir" "$label, inside the recheck window"
    ack_stopped_cycle "$dir/state" || true

    set_mtime "$(( $(date +%s) - 500 ))" "$throttle"
    printf 'idle wedged content, redrawn again' > "$dir/pane.txt"
    stuck_watcher "$device" "$dir" FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_PAUSE_RESURFACE_SECS=240
    stuck_alerts "$dir" "$label, after the recheck window"
    assert_contains "$(cat "$dir/watch.out")" 'awaiting external' "$label: the due recheck was not raised"
  done
  pass "watcher: a declared wait's recheck over old-format records is neither repeated early nor lost"
}

# --- old-format cursors read by the drain ------------------------------------

test_drain_accepts_old_format_cursors() {
  local state status out device presented identity probe
  for device in "$BEFORE_REBOOT" "$AFTER_REBOOT"; do
    state=$(make_case "cursor-old-$device")/state
    status="$state/task.status"
    probe="$state/../read-probe"
    printf 'note: old history one\nneeds-decision [key=pick]: choose a target\n' > "$status"
    presented=$(size_of "$status")
    identity=$(old_format_identity "$status" "$BEFORE_REBOOT")
    printf 'task\t%s\t%s\t0\t\n' "$identity" "$presented" > "$state/.status-presentation-cursor"
    printf 'version=%s:%s\noffset=%s\nident=%s\npick\tneeds-decision\tchoose a target\n' \
      "$FM_OPEN_DECISIONS_FOLD_VERSION" "$(_fm_status_kind "$status")" "$presented" "$identity" \
      > "$(_fm_open_decisions_cursor_path "$status")"
    printf 'note: unread before the change\n' >> "$status"

    out=$(FM_OPEN_DECISIONS_READ_PROBE="$probe" drain_on_device "$device" "$state") \
      || fail "drain over old-format cursors failed (device $device)"
    assert_not_contains "$out" 'old history one' "old-format cursor replayed history (device $device)"
    assert_contains "$out" 'unread before the change' "old-format cursor lost the unread line (device $device)"
    assert_contains "$out" 'choose a target' "old-format cursor lost the open decision (device $device)"
    [ "$(awk '{ sum += $NF } END { print sum + 0 }' "$probe")" -eq "$(($(size_of "$status") - presented))" ] \
      || fail "old-format decision cursor was refolded from the start (device $device): $(cat "$probe")"

    out=$(drain_on_device "$device" "$state") || fail "second drain failed (device $device)"
    assert_not_contains "$out" 'unread before the change' "the unread line was presented twice (device $device)"
  done
  pass "drain: old-format cursors keep their position and lose no unread line"
}

test_drain_backstop_accepts_an_old_format_outcome_index() {
  local state status out
  state=$(make_case outcome-index-old)/state
  status="$state/task.status"
  printf 'done: PR merged long ago\n' > "$status"
  printf 'fm-branch-outcome-index-v1\t1\t%s\t%s\n' "$(size_of "$status")" \
    "$(old_format_identity "$status" "$BEFORE_REBOOT")" > "$state/.task.branch-outcome-index"

  out=$(drain_on_device "$AFTER_REBOOT" "$state") || fail "drain over an old-format outcome index failed"
  assert_not_contains "$out" 'PR merged long ago' "an already-covered outcome was presented again"
  pass "drain: an old-format branch outcome index still covers its event"
}

# --- the watcher's other saved records ---------------------------------------

test_old_format_append_ledger_still_covers_its_bytes() {
  local state status size
  state=$(make_case ledger-old)/state
  status="$state/task.status"
  printf 'resolved [key=pick]: answered here\n' > "$status"
  size=$(size_of "$status")
  printf 'v1\nident=%s\n0\t%s\n' "$(old_format_identity "$status" "$BEFORE_REBOOT")" "$size" \
    > "$(status_home_appends_path "$status")"
  on_device "$AFTER_REBOOT" bash -c '. "$1/bin/fm-classify-lib.sh"; status_home_appends_covers "$2" 0 "$3"' \
    _ "$ROOT" "$status" "$size" || fail "this home's own appended bytes read as foreign after the change"
  pass "watcher: an old-format append ledger still covers this home's own lines"
}

test_old_format_recheck_throttle_still_matches() {
  local state status signature
  state=$(make_case throttle-old)/state
  status="$state/task.status"
  printf 'paused: waiting on the vendor\n' > "$status"
  signature=$(status_observed_signature "$status" "" "$(old_format_identity "$status" "$BEFORE_REBOOT")")
  printf 'declared:%s' "$signature" > "$state/.paused-resurfaced-win"
  on_device "$AFTER_REBOOT" env FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-watch.sh"
    stale_wait_throttled win "$(stale_wait_declaration task)"
  ' _ "$ROOT" || fail "an unchanged declared wait lost its recheck throttle and would alarm again"
  pass "watcher: an old-format recheck throttle still holds an unchanged wait"
}

# The saved position of an overdue pause decides whether later worker lines
# close its blocker; both supervision modes read it.
test_overdue_pause_position_survives_a_renumber() {
  local state status mode config
  for mode in watcher daemon; do
    state=$(make_case "overdue-$mode")/state
    config="$state/../config"
    mkdir -p "$config"
    : > "$config/pause-ceiling"
    status="$state/task.status"
    printf 'paused: waiting on the vendor\nblocked [key=paused-overdue-task]: wait overdue\n' > "$status"
    printf '%s %s:%s\n' "$BEFORE_REBOOT" "$(status_inode "$status")" "$(size_of "$status")" \
      > "$state/.paused-overdue-task"
    printf 'working: the vendor answered\n' >> "$status"
    on_device "$AFTER_REBOOT" env FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" bash -c '
      if [ "$2" = watcher ]; then
        . "$1/bin/fm-watch.sh"
        pause_overdue_reconcile task "$3/task.status"
      else
        . "$1/bin/fm-wake-lib.sh"
        . "$1/bin/fm-supervise-daemon.sh"
        reconcile_overdue_pause "$3" task
      fi
    ' _ "$ROOT" "$mode" "$state" >/dev/null 2>&1
    assert_contains "$(cat "$status")" 'resolved [key=paused-overdue-task]' "$mode: the overdue blocker stayed open after the worker moved on"
  done
  pass "watcher and daemon: a saved overdue-pause position survives a renumber"
}

status_inode() {  # <file>
  if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %i "$1"; else stat -c %i "$1"; fi
}

# --- a replaced file is still a different file -------------------------------

test_replaced_status_log_is_read_from_the_start() {
  local state status out
  state=$(make_case replaced)/state
  status="$state/task.status"
  printf 'note: first event\n' > "$status"
  drain_on_device "$BEFORE_REBOOT" "$state" >/dev/null || fail "setup drain failed"
  printf 'note: first event\n' > "$status.new"
  mv -f "$status.new" "$status"

  out=$(drain_on_device "$AFTER_REBOOT" "$state") || fail "drain of the replacement failed"
  assert_contains "$out" 'first event' "a replaced status log kept the old file's read position"
  pass "drain: a replaced status log is still read from the start"
}

# --- the Pi supervision reader of the same cursor ----------------------------

test_pi_reader_accepts_an_old_format_cursor() {
  local home state status presented
  command -v node >/dev/null 2>&1 || { pass "pi reader: skipped, node not installed"; return; }
  home="$TMP_ROOT/pi-home"
  state="$home/state"
  status="$state/mate.status"
  mkdir -p "$state" "$home/projects/approved"
  printf 'project=%s/projects/approved\nwindow=mate-window\nkind=secondmate\n' "$home" > "$state/mate.meta"
  printf 'needs-decision [key=old-hold]: deferred captain call\n' > "$status"
  presented=$(size_of "$status")
  printf 'mate\t%s\t%s\t0\t\n' "$(old_format_identity "$status" "$BEFORE_REBOOT")" "$presented" \
    > "$state/.status-presentation-cursor"
  printf 'done: sample PR merged\n' >> "$status"
  printf '1\t1\tsignal\tmate.status\tsignal: mate.status\n' > "$state/.wake-queue"

  LIB="$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" FM_HOME="$home" node --input-type=module <<'EOF' \
    || fail "pi reader: an old-format cursor made the whole log the new span"
import { pathToFileURL } from "node:url";
const { scopeForUnreadWake } = await import(pathToFileURL(process.env.LIB).href);
const scope = scopeForUnreadWake(`${process.env.FM_HOME}/state`, false, false, false);
process.exit(scope.eligibleSeqs.includes("1") ? 0 : 1);
EOF
  pass "pi reader: an old-format cursor still marks what was already presented"
}

test_drain_presents_nothing_old_after_a_renumber
test_watcher_stays_quiet_after_a_renumber
test_watcher_accepts_an_old_format_marker
test_stuck_worker_alerts_continue_over_old_format_records
test_declared_wait_recheck_continues_over_old_format_records
test_drain_accepts_old_format_cursors
test_drain_backstop_accepts_an_old_format_outcome_index
test_old_format_append_ledger_still_covers_its_bytes
test_old_format_recheck_throttle_still_matches
test_overdue_pause_position_survives_a_renumber
test_replaced_status_log_is_read_from_the_start
test_pi_reader_accepts_an_old_format_cursor
