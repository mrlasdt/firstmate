#!/usr/bin/env bash
# Behavior tests for firstmate-owned Lavish page replies and handled enforcement.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)
FIXTURES="$SUITE_DIR/fixtures"

# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lavish-reply-on-page)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
mkdir -p "$LAVISH_AXI_STATE_DIR"

lavish_session() {  # <artifact> [session-url]
  perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -MEncode=decode -e '
    my ($path, $artifact, $url) = @ARGV;
    my $real = realpath($artifact) // die "missing fixture artifact";
    my $key = substr(sha256_hex($real), 0, 16);
    my $state = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $state = decode_json(<$in>); }
    $state->{sessions}{$key} = {
      key => $key, file => decode("UTF-8", $real), status => "open", url => $url,
    };
    open my $out, ">", $path or die $!;
    print $out encode_json($state);
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$1" "${2:-http://127.0.0.1:14387/session/0123456789abcdef}"
}

make_fake_lavish() {  # <bin-dir> <log-file>
  local bin_dir=$1 log_file=$2
  mkdir -p "$bin_dir"
  cat > "$bin_dir/lavish-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log_file"
case "\${1-}" in
  --version)
    printf 'lavish-axi 0.1.80\n'
    ;;
  reply)
    printf 'replied: ok\n'
    ;;
  poll)
    printf 'session:\n  status: ended\n  session_ended: true\n'
    ;;
  *)
    printf 'unexpected lavish-axi call: %s\n' "\$*" >&2
    exit 1
    ;;
esac
SH
  chmod +x "$bin_dir/lavish-axi"
}

seed_capture() {  # <home> <source-id> <seq> <fixture-file>
  local home=$1 id=$2 seq=$3 fixture=$4
  local inbox="$home/state/procevent-inbox"
  mkdir -p "$inbox"
  cp -- "$fixture" "$inbox/$id.$seq.result"
  chmod 0600 "$inbox/$id.$seq.result"
  printf 'lavish\n' > "$inbox/$id.$seq.adapter"
  chmod 0600 "$inbox/$id.$seq.adapter"
}

# --- 1. Invalid argument combinations print one plain error line, not usage ---
H_ARG="$TMP_ROOT/h-arg"
mkdir -p "$H_ARG/state"
BOARD="$TMP_ROOT/board.html"
printf '<h1>Bearings</h1>\n' > "$BOARD"
REPLY_FILE="$TMP_ROOT/reply.md"
printf 'Reply on the board.\n' > "$REPLY_FILE"

arg_err=''
arg_rc=0
arg_err=$(FM_HOME="$H_ARG" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD" --agent-reply-file "$REPLY_FILE" 2>&1) || arg_rc=$?
[ "$arg_rc" -eq 2 ] || fail "arm --agent-reply-file without --for exited $arg_rc instead of 2"
line_count=$(printf '%s\n' "$arg_err" | wc -l | tr -d ' ')
[ "$line_count" -eq 1 ] || fail "arm --agent-reply-file without --for dumped $line_count lines instead of one error line: $arg_err"
assert_contains "$arg_err" "reply" "arm error did not name the reply command"

reply_err=''
reply_rc=0
reply_err=$(FM_HOME="$H_ARG" "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" 2>&1) || reply_rc=$?
[ "$reply_rc" -eq 2 ] || fail "reply without --agent-reply-file exited $reply_rc instead of 2"
line_count=$(printf '%s\n' "$reply_err" | wc -l | tr -d ' ')
[ "$line_count" -eq 1 ] || fail "reply invalid args dumped $line_count lines instead of one error line: $reply_err"
assert_contains "$reply_err" "--agent-reply-file" "reply error did not name the missing flag"

handled_err=''
handled_rc=0
handled_err=$(FM_HOME="$H_ARG" "$ROOT/bin/fm-procevent.sh" handled src-1 1 --no-reply "answered in terminal" 2>&1) || handled_rc=$?
[ "$handled_rc" -eq 2 ] || fail "handled --no-reply exited $handled_rc instead of 2"
line_count=$(printf '%s\n' "$handled_err" | wc -l | tr -d ' ')
[ "$line_count" -eq 1 ] || fail "handled --no-reply dumped $line_count lines instead of one error line: $handled_err"
assert_contains "$handled_err" "--no-reply" "handled error did not name the unknown --no-reply option"

noforres_err=''
noforres_rc=0
noforres_err=$(FM_HOME="$H_ARG" "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" 2>&1) || noforres_rc=$?
[ "$noforres_rc" -eq 2 ] || fail "reply without --for-result exited $noforres_rc instead of 2"
line_count=$(printf '%s\n' "$noforres_err" | wc -l | tr -d ' ')
[ "$line_count" -eq 1 ] || fail "reply without --for-result dumped $line_count lines instead of one error line: $noforres_err"
assert_contains "$noforres_err" "--for-result" "reply error did not name the missing --for-result"
pass "invalid argument combinations print one plain error line naming the problem and right command"

# --- 2. Fixture replay of the four bearings-board captures (+ mix & ended) ---
H_REPLAY="$TMP_ROOT/h-replay"
mkdir -p "$H_REPLAY/state"
REPLAY_LOG="$TMP_ROOT/lavish-replay.log"
REPLAY_BIN=$(fm_fakebin "$TMP_ROOT/lavish-replay-bin")
make_fake_lavish "$REPLAY_BIN" "$REPLAY_LOG"
lavish_session "$BOARD"
board_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARD")

# 2a. Note-only annotation: refuses handled until reply --for-result, then succeeds
seed_capture "$H_REPLAY" "$board_id" 1 "$FIXTURES/note-only.result"
refuse_rc=0
refuse_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 1 2>&1) || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "note-only capture allowed handled without a reply"
assert_contains "$refuse_out" "reply" "refusal for note-only capture did not name reply path"
[ ! -e "$H_REPLAY/state/procevent-inbox/$board_id.1.handled" ] || fail "note-only capture was marked handled on refusal"

reply_out=$(PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_REPLAY" \
  "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" --for-result "$board_id" 1)
assert_contains "$reply_out" "replied: $board_id" "reply command did not report replied"
assert_contains "$(cat "$REPLAY_LOG")" "reply $BOARD --agent-reply-file $REPLY_FILE" \
  "reply command did not invoke lavish-axi reply"
[ -f "$H_REPLAY/state/procevent-inbox/$board_id.1.replied" ] || fail "reply command did not durably record .replied"

ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 1)
assert_contains "$ok_out" "handled: $board_id 1" "note-only capture did not close after reply"

# 2b. Captain message: a reply names its result; a second unanswered result stays refused
seed_capture "$H_REPLAY" "$board_id" 2 "$FIXTURES/captain-message.result"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 2 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "captain-message capture allowed handled without a reply"

seed_capture "$H_REPLAY" "$board_id" 8 "$FIXTURES/captain-message.result"
PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_REPLAY" \
  "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" --for-result "$board_id" 2 >/dev/null
[ -f "$H_REPLAY/state/procevent-inbox/$board_id.2.replied" ] || fail "reply did not record the named result"
[ ! -e "$H_REPLAY/state/procevent-inbox/$board_id.8.replied" ] || fail "reply recorded a result it was not asked to answer"
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 2)
assert_contains "$ok_out" "handled: $board_id 2" "captain-message capture did not close after reply"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 8 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "a result the reply did not name was closed without its own reply"

# 2c. Choice-plus-note (choice with non-empty note in Context data): refuses until reply, then succeeds
seed_capture "$H_REPLAY" "$board_id" 3 "$FIXTURES/choice-plus-note.result"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 3 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "choice-plus-note capture allowed handled without a reply"
PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_REPLAY" \
  "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" --for-result "$board_id" 3 >/dev/null
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 3)
assert_contains "$ok_out" "handled: $board_id 3" "choice-plus-note capture did not close after reply"

# 2d. Choice-plus-note mix (choice row + separate note annotation): refuses until reply, then succeeds
seed_capture "$H_REPLAY" "$board_id" 4 "$FIXTURES/choice-plus-note-mix.result"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 4 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "choice-plus-note-mix capture allowed handled without a reply"
PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_REPLAY" \
  "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" --for-result "$board_id" 4 >/dev/null
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 4)
assert_contains "$ok_out" "handled: $board_id 4" "choice-plus-note-mix capture did not close after reply"

# 2e. Choice-only answer: closes immediately without reply
seed_capture "$H_REPLAY" "$board_id" 5 "$FIXTURES/choice-only.result"
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 5)
assert_contains "$ok_out" "handled: $board_id 5" "choice-only capture was blocked from closing"

# 2f. Empty/ended result: closes immediately without reply
seed_capture "$H_REPLAY" "$board_id" 6 "$FIXTURES/ended-empty.result"
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 6)
assert_contains "$ok_out" "handled: $board_id 6" "ended-empty capture was blocked from closing"
pass "four bearings-board capture shapes enforce reply-before-handled while choice-only and ended-empty close directly"

# --- 3. Ended session: a message closes with plain handled; failed checks refuse ---
sed 's/status: feedback/status: ended/; s/session_ended: false/session_ended: true/' \
  "$FIXTURES/captain-message.result" > "$TMP_ROOT/ended-message.result"
seed_capture "$H_REPLAY" "$board_id" 7 "$TMP_ROOT/ended-message.result"
ended_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 7) \
  || fail "an ended session's message could not be closed with plain handled"
assert_contains "$ended_out" "handled: $board_id 7" "ended-session message did not close"
[ ! -e "$H_REPLAY/state/procevent-inbox/$board_id.7.replied" ] || fail "closing an ended session recorded a reply"
pass "an ended session's message closes with plain handled and no reply"

seed_capture "$H_REPLAY" "$board_id" 9 "$FIXTURES/captain-message.result"
rm -f -- "$H_REPLAY/state/procevent-inbox/$board_id.9.adapter"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 9 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "a capture with no readable adapter identity was closed unchecked"
[ ! -e "$H_REPLAY/state/procevent-inbox/$board_id.9.handled" ] || fail "an unchecked capture was marked handled"
pass "handled refuses a capture whose reply need cannot be determined"

# 2f. Live session captured in the feedback{text} form: a message there needs its reply too
seed_capture "$H_REPLAY" "$board_id" 12 "$FIXTURES/feedback-text.result"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 12 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "a live feedback{text} message was closed with no reply"
PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_REPLAY" \
  "$ROOT/bin/fm-procevent-lavish.sh" reply "$BOARD" --agent-reply-file "$REPLY_FILE" --for-result "$board_id" 12 >/dev/null
ok_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 12)
assert_contains "$ok_out" "handled: $board_id 12" "feedback{text} capture did not close after reply"

# A note captured on a live page cannot be replied to once a later capture shows the session ended
seed_capture "$H_REPLAY" "$board_id" 10 "$FIXTURES/captain-message.result"
refuse_rc=0
FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 10 >/dev/null 2>&1 || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail "a live-session message was closed with no reply and no later ended capture"
seed_capture "$H_REPLAY" "$board_id" 11 "$FIXTURES/ended-empty.result"
late_out=$(FM_HOME="$H_REPLAY" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 10) \
  || fail "an earlier unreplied message stayed stuck after the session ended"
assert_contains "$late_out" "handled: $board_id 10" "earlier unreplied message did not close after the session ended"
[ ! -e "$H_REPLAY/state/procevent-inbox/$board_id.10.replied" ] || fail "closing after session end recorded a reply"
pass "an unreplied message closes once a later capture shows the session ended"

# --- 4. Existing --for <task> worker path remains unchanged ---
H_WORKER="$TMP_ROOT/h-worker"
mkdir -p "$H_WORKER/state"
printf 'window=fmtest:fm-worker-1\nworktree=%s/wt\nproject=fmtest\n' "$H_WORKER" > "$H_WORKER/state/worker-1.meta"
fm_test_track_procevent_home "$H_WORKER"
worker_arm_out=$(PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_WORKER" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD" --for worker-1 --agent-reply-file "$REPLY_FILE")
assert_contains "$worker_arm_out" "armed: $board_id" "worker --for arm with --agent-reply-file regressed"
pass "existing --for <task> worker reply path remains unchanged"

# A worker-owned board's stuck unreplied message blocks `retire` until a later capture shows the session ended
seed_capture "$H_WORKER" "$board_id" 1 "$FIXTURES/captain-message.result"
retire_rc=0
retire_err=$(PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_WORKER" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARD" 2>&1) || retire_rc=$?
[ "$retire_rc" -ne 0 ] || fail "retire removed a board whose live message was still unacknowledged"
assert_contains "$retire_err" "unacknowledged" "refused retire did not name the unacknowledged round"
seed_capture "$H_WORKER" "$board_id" 2 "$FIXTURES/ended-empty.result"
FM_HOME="$H_WORKER" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 1 >/dev/null \
  || fail "the stuck message did not close once the session ended"
FM_HOME="$H_WORKER" "$ROOT/bin/fm-procevent.sh" handled "$board_id" 2 >/dev/null \
  || fail "the ended capture did not close"
PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_WORKER" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARD" >/dev/null 2>&1 \
  || fail "retire stayed blocked after every captured round was handled"
pass "a message stuck before the session ended no longer blocks retiring the worker-owned board"

# Re-arming a worker-owned board acknowledges its open round, so it owes the same page reply as `handled`
BOARD2="$TMP_ROOT/board2.html"
printf '<h1>Worker board</h1>\n' > "$BOARD2"
board2_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARD2")
lavish_session "$BOARD2"
rearm() {  # [extra listener args...]
  PATH="$REPLAY_BIN:$PATH" FM_HOME="$H_WORKER" "$ROOT/bin/fm-procevent.sh" \
    register-task lavish "$board2_id" worker-1 -- "$ROOT/bin/fm-procevent-lavish.sh" poll "$BOARD2" "$@"
}
rearm >/dev/null || fail "worker-owned board could not be registered for the re-arm test"
seed_capture "$H_WORKER" "$board2_id" 1 "$FIXTURES/captain-message.result"
rearm_rc=0
rearm >/dev/null 2>&1 || rearm_rc=$?
[ "$rearm_rc" -ne 0 ] || fail "re-arm closed a live round carrying a message with no reply"
[ ! -e "$H_WORKER/state/procevent-inbox/$board2_id.1.handled" ] || fail "refused re-arm still marked the round handled"
rearm_out=$(rearm --agent-reply-file "$REPLY_FILE") || fail "re-arm with a reply file was refused"
assert_contains "$rearm_out" "registered: $board2_id" "re-arm with a reply file did not register"
[ -e "$H_WORKER/state/procevent-inbox/$board2_id.1.handled" ] || fail "re-arm with a reply did not acknowledge the round"
[ -e "$H_WORKER/state/procevent-inbox/$board2_id.1.replied" ] || fail "re-arm with a reply did not record the reply"
pass "worker-owned re-arm refuses a live message without a reply and records the reply when given"
