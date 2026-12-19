#!/usr/bin/env bash
# Behavior tests for the generic process-to-event runner and its Lavish adapter.
#
# The source under test is a fake blocking process that returns only when its
# trigger file appears, so completion is a real process event and no test here
# depends on a discovery timer. The Lavish adapter is exercised through its own
# public commands against the currently published poll shape; no live Lavish
# server is started.
#
# Delivery is deliberately NOT asserted as at-least-once or lossless: the
# published Lavish poll clears feedback destructively before returning it, so
# the only durability under test is the runner's own - output that reached the
# runner is stored before it is announced.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-tests)
wait_for() {  # <file> [tries]
  local f=$1 n=${2:-100}
  for _ in $(seq 1 "$n"); do [ -s "$f" ] && return 0; sleep 0.1; done
  return 1
}
# Lavish idle-stop on reconcile: a review page whose window has been closed
# (browser_disconnected / ended) for at least 1 day with no open captain-held
# task pointing to it is retired, while the bearings board, pages tied to an
# open hold (by write-up or body/session id), pages closed under 1 day, and
# freshly re-armed pages are kept.
IDLE_HOME="$TMP_ROOT/lavish-idle-home"
IDLE_BIN="$TMP_ROOT/lavish-idle-bin"
IDLE_STATE="$TMP_ROOT/lavish-idle-state"
mkdir -p "$IDLE_HOME/state" "$IDLE_HOME/data" "$IDLE_HOME/config" "$IDLE_HOME/.lavish" "$IDLE_BIN" "$IDLE_STATE"
fm_test_track_procevent_home "$IDLE_HOME"

cat > "$IDLE_BIN/lavish-axi" <<'EOF'
#!/usr/bin/env bash
case "${1-}" in
  --version) echo "0.1.80"; exit 0 ;;
  reply) exit 0 ;;
  poll)
    art=${2-}
    marker="$art.polled"
    if [ ! -e "$marker" ]; then
      : > "$marker"
      case "$art" in
        *reconnected*)
          printf 'session:\n  file: %s\n  status: feedback\n' "$art"
          exit 0
          ;;
        *)
          printf 'session:\n  file: %s\n  status: browser_disconnected\n' "$art"
          exit 0
          ;;
      esac
    fi
    # Blocks like a real poll with no event; the bound only keeps an escaped
    # stub from living forever. It must outlast a slow host, because a poll that
    # returns empty is a later non-closed result that restarts the closed clock.
    exec sleep 600
    ;;
esac
EOF
chmod +x "$IDLE_BIN/lavish-axi"

IDLE_PAGE="$TMP_ROOT/idle-page.html"
IDLE_BOARD="$IDLE_HOME/.lavish/bearings-board.html"
IDLE_HELD_BRIEF="$TMP_ROOT/idle-held-brief.html"
IDLE_HELD_BODY="$TMP_ROOT/idle-held-body.html"
IDLE_RECONN="$TMP_ROOT/idle-reconnected.html"
printf '<h1>idle</h1>\n' > "$IDLE_PAGE"
printf '<h1>board</h1>\n' > "$IDLE_BOARD"
printf '<h1>brief</h1>\n' > "$IDLE_HELD_BRIEF"
printf '<h1>body</h1>\n' > "$IDLE_HELD_BODY"
printf '<h1>reconnected</h1>\n' > "$IDLE_RECONN"

perl -MJSON::PP -MCwd=realpath -e '
  my ($state_file, @files) = @ARGV;
  my %sessions;
  my $i = 1;
  for my $f (@files) {
    my $r = realpath($f);
    my $sid = sprintf("%016x", $i++);
    $sessions{$sid} = { file => $r, url => "http://127.0.0.1:43210/session/$sid" };
  }
  open my $fh, ">", $state_file or die $!;
  print $fh encode_json({ sessions => \%sessions });
  close $fh;
' "$IDLE_STATE/state.json" "$IDLE_PAGE" "$IDLE_BOARD" "$IDLE_HELD_BRIEF" "$IDLE_HELD_BODY" "$IDLE_RECONN"

for art in "$IDLE_PAGE" "$IDLE_BOARD" "$IDLE_HELD_BRIEF" "$IDLE_HELD_BODY" "$IDLE_RECONN"; do
  PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$art" >/dev/null \
    || fail "idle-stop test failed to arm $art"
done

idle_page_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$IDLE_PAGE")
idle_board_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$IDLE_BOARD")
idle_brief_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$IDLE_HELD_BRIEF")
idle_body_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$IDLE_HELD_BODY")
idle_reconn_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$IDLE_RECONN")

for id in "$idle_page_id" "$idle_board_id" "$idle_brief_id" "$idle_body_id" "$idle_reconn_id"; do
  wait_for "$IDLE_HOME/state/procevent-inbox/$id.1.result" \
    || fail "timed out waiting for initial capture of $id"
done

idle_brief_real=$(perl -MCwd=realpath -e 'print realpath($ARGV[0])' "$IDLE_HELD_BRIEF")
FM_HOME="$IDLE_HOME" "$ROOT/bin/fm-tasks-axi.sh" add idle-hold-brief --title "Hold brief decision" --kind captain >/dev/null \
  || fail "failed to add idle-hold-brief"
FM_HOME="$IDLE_HOME" "$ROOT/bin/fm-tasks-axi.sh" hold idle-hold-brief --kind captain --reason "Need choice" >/dev/null \
  || fail "failed to hold idle-hold-brief"
mkdir -p "$IDLE_HOME/data/captain-briefs"
cat > "$IDLE_HOME/data/captain-briefs/idle-hold-brief.json" <<EOF
{
  "schema": "fm-captain-brief.v1",
  "question": "Review the page?",
  "why_it_matters": "Important",
  "background": "See $idle_brief_real.",
  "options": [{"value": "a", "label": "A", "consequence": "Do A"}],
  "recommend_value": "a",
  "recommend_reason": "Best"
}
EOF

FM_HOME="$IDLE_HOME" "$ROOT/bin/fm-tasks-axi.sh" add idle-hold-body --title "Hold body decision" --kind captain --body "Review session 0000000000000004" >/dev/null \
  || fail "failed to add idle-hold-body"
FM_HOME="$IDLE_HOME" "$ROOT/bin/fm-tasks-axi.sh" hold idle-hold-body --kind captain --reason "Need choice" >/dev/null \
  || fail "failed to hold idle-hold-body"

idle_min_epoch=$(perl -MList::Util=min -e 'print min(map { (stat($_))[9] } @ARGV)' \
  "$IDLE_HOME/state/procevent-inbox/$idle_page_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_board_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_brief_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_body_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_reconn_id.1.result")
idle_max_epoch=$(perl -MList::Util=max -e 'print max(map { (stat($_))[9] } @ARGV)' \
  "$IDLE_HOME/state/procevent-inbox/$idle_page_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_board_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_brief_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_body_id.1.result" \
  "$IDLE_HOME/state/procevent-inbox/$idle_reconn_id.1.result")

PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
  FM_LAVISH_IDLE_NOW_EPOCH=$((idle_min_epoch + 86399)) \
  "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "reconcile failed under 1 day"
[ -e "$IDLE_HOME/state/procevent/$idle_page_id.source" ] \
  || fail "idle page closed under 1 day was retired"

PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
  FM_LAVISH_IDLE_NOW_EPOCH=$((idle_max_epoch + 86400)) \
  "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "reconcile failed at 1 day"

[ ! -e "$IDLE_HOME/state/procevent/$idle_page_id.source" ] \
  || fail "idle page closed for 1 day with no open decision was not retired"
[ -e "$IDLE_HOME/state/procevent/$idle_board_id.source" ] \
  || fail "bearings board was retired by idle stop"
[ -e "$IDLE_HOME/state/procevent/$idle_brief_id.source" ] \
  || fail "page tied to open hold brief was retired by idle stop"
[ -e "$IDLE_HOME/state/procevent/$idle_body_id.source" ] \
  || fail "page tied to open hold body session id was retired by idle stop"
[ -e "$IDLE_HOME/state/procevent/$idle_reconn_id.source" ] \
  || fail "page with feedback result was retired by idle stop"

# Closing the hold allows the now-unheld closed page to retire on reconcile.
FM_HOME="$IDLE_HOME" "$ROOT/bin/fm-tasks-axi.sh" "done" idle-hold-brief >/dev/null \
  || fail "failed to close idle-hold-brief"
PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
  FM_LAVISH_IDLE_NOW_EPOCH=$((idle_max_epoch + 86400)) \
  "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "reconcile failed after hold closed"
[ ! -e "$IDLE_HOME/state/procevent/$idle_brief_id.source" ] \
  || fail "page whose hold was closed was not retired"

# Re-arming a previously retired page ignores stale results from before the new registration.
sleep 1
rm -f -- "$IDLE_PAGE.polled"
PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$IDLE_PAGE" >/dev/null \
  || fail "failed to re-arm $IDLE_PAGE"
PATH="$IDLE_BIN:$PATH" LAVISH_AXI_STATE_DIR="$IDLE_STATE" FM_HOME="$IDLE_HOME" \
  FM_LAVISH_IDLE_NOW_EPOCH=$((idle_max_epoch + 86400)) \
  "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "reconcile failed after re-arm"
[ -e "$IDLE_HOME/state/procevent/$idle_page_id.source" ] \
  || fail "re-armed page was retired by stale result from prior registration"

pass "lavish idle stop retires pages closed for 1 day without open decisions while keeping holds and bearings board"

printf '\nall procevent tests passed\n'
