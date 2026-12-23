#!/usr/bin/env bash
# Opt-in credentialed live guard for the captain-turn wait in
# bin/fm-claude-stop-autoarm.sh (docs/turnend-guard.md "Captain turn").
# Drives the real installed Claude Code with the real tracked hook registration
# in an isolated project and FM_HOME: the captain's second turn is still running
# when the arm closes with a wake. The captain's answer must be that turn's own
# final result and the wake must then arrive as its own later turn, so the
# answer is never replaced by the notification's reply. A vacuity guard proves
# the wake really closed while the captain's turn was still open.
# shellcheck disable=SC2016 # the model, not this test shell, reads the prompt text
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

fm_live_gate opt-in FM_NOTIF_BURY_LIVE_E2E claude

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-notif-bury-live.XXXXXX") || fail "cannot create the lab directory"
PROJECT="$LAB/project"
HOME_DIR="$LAB/fmhome"
STREAM="$LAB/stream.jsonl"
FIFO="$LAB/in.fifo"
CLAUDE_VERSION=$(claude --version)
CPID=''

cleanup() {
  exec 3>&- 2>/dev/null || true
  [ -z "$CPID" ] || kill "$CPID" 2>/dev/null || true
  rm -rf "$LAB"
}
trap cleanup EXIT

git clone -q "$ROOT" "$PROJECT"
cp -R "$ROOT/bin/." "$PROJECT/bin/"
cp "$ROOT/.claude/settings.json" "$PROJECT/.claude/settings.json"

mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data"
printf 'project=fixture\nwindow=fixture\nbackend=tmux\n' > "$HOME_DIR/state/task.meta"
printf '9999999\n' > "$HOME_DIR/state/.lock"
: > "$HOME_DIR/config/supervision-host-off"

# The first arm closes with a wake after a delay long enough to land inside the
# captain's second turn; the second arm (the handling successor and the
# post-wake arm) closes the supervision need.
cat > "$PROJECT/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
N=$(cat "$FM_HOME/state/arm-count" 2>/dev/null || echo 0); N=$((N+1)); echo "$N" > "$FM_HOME/state/arm-count"
echo "arm-run=$N at=$(date +%s)" >> "$FM_HOME/state/arm-ran"
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then printf 'watcher: started pid=%s (beacon fresh)\n' "$$"; exit 0; fi
if [ "$N" -ge 3 ]; then rm -f "$FM_HOME/state/task.meta"; printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"; exit 0; fi
sleep 14
printf 'pending:downtime:fixture-generation-%s\n' "$N" > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-wake-%s\n' "$N"
echo "arm-closed at=$(date +%s)" >> "$FM_HOME/state/arm-ran"
exit 0
SH
cat > "$PROJECT/bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
echo "drain at=$(date +%s)" >> "$FM_HOME/state/drain-ran"
[ "$(wc -l < "$FM_HOME/state/drain-ran")" -lt 2 ] || rm -f "$FM_HOME/state/task.meta"
printf 'stale: fixture-wake drained\n'
SH
chmod +x "$PROJECT/bin/fm-watch-arm.sh" "$PROJECT/bin/fm-wake-drain.sh"

mkfifo "$FIFO"
(
  cd "$PROJECT" || exit 1
  env -u FM_TASK_ID -u FM_TASK_INBOX -u FM_ALLOW_SUBAGENT -u CLAUDE_CODE_SESSION_ID \
    -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_MESSAGING_SOCKET -u CLAUDE_CODE_MESSAGING_TOKEN \
    -u CLAUDE_PID FM_HOME="$HOME_DIR" CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 \
    claude -p --input-format stream-json --output-format stream-json --verbose --model sonnet --effort low \
    --dangerously-skip-permissions --settings '{"feedbackDrafts":"off"}' < "$FIFO" > "$STREAM" 2> "$LAB/stderr.txt"
) &
CPID=$!
exec 3> "$FIFO"
send() { jq -cn --arg t "$1" '{type:"user",message:{role:"user",content:$t}}' >&3; }
results() { grep -c '"type":"result"' "$STREAM" 2>/dev/null || true; }
wait_results() {  # <count> <seconds>
  local i
  for i in $(seq 1 "$2"); do
    [ "$(results)" -ge "$1" ] && return 0
    sleep 1
  done
  return 1
}

send 'Standing rules: whenever a Stop hook feedback message wakes you, run exactly bin/fm-wake-drain.sh once with Bash, then reply with exactly WAKE-ACK and stop. Never run bin/fm-watch-arm.sh. Never use any other tool unless a message tells you to. Now reply with exactly CYCLE0 and stop.'
wait_results 1 180 || fail "Claude never finished the first turn: $(tail -c 600 "$LAB/stderr.txt")"
send "Run 'sleep 30' with Bash, then reply with exactly ANSWER-FOR-CAPTAIN and stop."
wait_results 2 180 || fail "Claude never finished the captain's turn"
echo "captain-turn-result at=$(date +%s)" >> "$HOME_DIR/state/arm-ran"
wait_results 3 120 || fail "the wake never arrived as its own later turn after the captain's turn"
exec 3>&-
sleep 2

RESULTS=$(jq -r 'select(.type == "result") | .result' "$STREAM" | paste -sd, -)
[ "$RESULTS" = "CYCLE0,ANSWER-FOR-CAPTAIN,WAKE-ACK" ] \
  || fail "the captain's answer must be its own turn's result and the wake its own later turn, got: $RESULTS"
CLOSED=$(sed -n 's/^arm-closed at=//p' "$HOME_DIR/state/arm-ran" | head -n 1)
ANSWERED=$(sed -n 's/^captain-turn-result at=//p' "$HOME_DIR/state/arm-ran" | head -n 1)
[ -n "$CLOSED" ] && [ -n "$ANSWERED" ] && [ "$CLOSED" -lt "$ANSWERED" ] \
  || fail "vacuous run: the wake did not close while the captain's turn was still open (closed=$CLOSED answered=$ANSWERED)"
[ "$(wc -l < "$HOME_DIR/state/drain-ran" | tr -d ' ')" = 2 ] \
  || fail "expected the session-start drain plus exactly one wake drain"
printf 'ok - Claude %s live E2E kept the captain'"'"'s answer as its own turn'"'"'s result and delivered the wake that closed mid-turn as a later turn\n' "$CLAUDE_VERSION"
