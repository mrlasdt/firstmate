#!/usr/bin/env bash
# Layout test for the bearings board: runs the plain `fm-bearings-board.sh build`
# (stubbed lavish-axi, temporary FM_HOME), then lays the built board out in
# headless Chrome (via chrome-devtools-axi) and asserts the page's layout.
# BOARD_TEST_SHOTS=<dir> keeps the screenshots.
set -u
HERE=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$HERE/../lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot bearings-board-layout)
HOME_DIR="$TMP_ROOT/home"
SHOTS=${BOARD_TEST_SHOTS:-$TMP_ROOT/shots}
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/lavish-state" "$SHOTS"
fm_test_track_procevent_home "$HOME_DIR" "$HOME_DIR/procevent-claims"
FAKEBIN=$(fm_fakebin "$HOME_DIR")
cat > "$FAKEBIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
chmod +x "$FAKEBIN/lavish-axi"

plain_build() { # <payload>
  env -u FM_BEARINGS_BOARD_TEMPLATE PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROCEVENT_CLAIM_ROOT="$HOME_DIR/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$HOME_DIR/lavish-state" \
    "$ROOT/bin/fm-bearings-board.sh" build "$1"
}
BOARD_FILE="$HOME_DIR/.lavish/bearings-board.html"
payload_of() {
  sed -n '/<script id="bearings-data" type="application\/json">/,/<\/script>/p' "$BOARD_FILE" | sed '1d;$d'
}

fails=0
ok() { echo "PASS $1"; }
no() { echo "FAIL $1"; fails=$((fails+1)); }

# A decision card that would lose a before/after box is refused by name.
for case_ in 'del(.captains_call[1].after)|d2|after' \
  'del(.captains_call[0].today)|d1|today' \
  '.captains_call[2].after = "  "|d3|after'; do
  IFS='|' read -r filter key field <<<"$case_"
  jq "$filter" "$HERE/fixture.json" > "$TMP_ROOT/bad.json"
  rm -f "$BOARD_FILE"
  if out=$(plain_build "$TMP_ROOT/bad.json" 2>&1); then
    no "refused.$key.$field (build accepted it)"
  elif [[ "$out" == *"card $key "*"\"$field\""* ]] && [ ! -e "$BOARD_FILE" ]; then
    ok "refused.$key.$field (named; no board written)"
  else
    no "refused.$key.$field: $out"
  fi
done

rm -f "$BOARD_FILE"
if ! plain_build "$HERE/fixture.json" > "$TMP_ROOT/build.log" 2>&1; then
  cat "$TMP_ROOT/build.log"; echo "FAIL the plain build"; exit 1
fi
check_payload() { # <name> <jq expr>
  if payload_of | jq -e "$2" >/dev/null; then ok "$1"; else no "$1"; fi
}
check_payload "payload.recommended_option_first_and_reconcile_last" \
  '[.captains_call[2].options[].value] == ["alias","rename","reconcile"]'
check_payload "payload.full_options_filled_from_the_write_up_in_card_order" \
  '.captains_call[2].full_options == [{label:"Alias both",text:"CONSEQ-3B Safe, clutter."},{label:"Rename",text:"CONSEQ-3A Clean but breaking."}]'
jq '.captains_call[0].full_options = [{label:"Mine",text:"kept"}]' "$HERE/fixture.json" > "$TMP_ROOT/own.json"
plain_build "$TMP_ROOT/own.json" >/dev/null 2>&1
check_payload "payload.full_options_from_the_payload_are_kept" \
  '.captains_call[0].full_options == [{label:"Mine",text:"kept"}]'
plain_build "$HERE/fixture.json" >/dev/null 2>&1

if ! command -v chrome-devtools-axi >/dev/null 2>&1; then
  echo "skip: chrome-devtools-axi not found (browser layout checks not run)"
  echo "failures: $fails"; [ "$fails" -eq 0 ]; exit
fi
export CHROME_DEVTOOLS_AXI_SESSION=board-layout-test
export CHROME_DEVTOOLS_AXI_CHROME_ARGS="--use-mock-keychain --password-store=basic"
export CHROME_DEVTOOLS_AXI_PORT=${BOARD_TEST_PORT:-9391}
AXI=chrome-devtools-axi
trap '$AXI stop >/dev/null 2>&1; fm_test_cleanup' EXIT

$AXI open "file://$BOARD_FILE" >/dev/null 2>&1
$AXI emulate --color-scheme light --viewport "1280x900" >/dev/null 2>&1
$AXI screenshot "$SHOTS/${BOARD_SHOT_NAME:-board}.png" --full-page >/dev/null 2>&1
probe() { # <js file>
  $AXI eval "$(cat "$1")" 2>&1 | python3 -c '
import sys,re,json
m=re.search(r"^result: (.*)$", sys.stdin.read(), re.M)
v=None
if m:
    try:
        v=json.loads(m.group(1))
        while isinstance(v,str): v=json.loads(v)
    except Exception:
        v=None
print(json.dumps(v))'
}
json=$(probe "$HERE/probe.js")
printf '%s\n' "$json" > "$TMP_ROOT/probe.json"
[ -n "${BOARD_TEST_SHOTS:-}" ] && cp "$TMP_ROOT/probe.json" "$SHOTS/${BOARD_SHOT_NAME:-board}-probe.json"
if [ "$json" = null ]; then echo "FAIL probe: no readable result"; exit 2; fi
check() { # <name> <jq boolean expr>
  if [ "$(jq -r "$2" <<<"$json")" = true ]; then ok "$1"; else no "$1"; fi
}
check "layout.captains_call_full_width_above_charted_next_then_the_rest" \
  '.callWidthRatio >= 0.98 and .callAboveCharted and .chartedAboveRest'
check "layout.larger_captains_call_title" '.titleSize == "26px"'
check "layout.today_and_after_side_by_side_on_every_decision_card" \
  '(.cards | length) == 5 and ([.cards[0:4][] | .todayVisible and .afterVisible and .sideBySide] | all)
   and .cards[0].afterLabel == "after: Exponential backoff"'
check "layout.options_then_reconcile_then_text_box_then_queue_then_more_details_last" \
  '[.cards[0:3][] | .order and .reconcileLast and .recFirst and .moreLast] | all'
check "layout.text_box_on_every_decision_card" '[.cards[0:4][] | .noteVisible] | all'
check "layout.more_details_closed_then_lists_each_option_in_full" \
  '[.cards[0:3][] | .moreClosedOnLoad and .moreOpensWithOptions] | all'
check "links.clickable_on_the_card" \
  '["https://example.com/about","https://example.com/today","https://example.com/doc"] - [.anchors[] | select(.target == "_blank") | .href] == []'
check "links.only_http_and_payload_html_never_injected" \
  '([.anchors[] | select(.href | test("^https?://") | not)] | length) == 0 and (.injected | not)'
check "answers.same_bytes_as_the_intake_reads" \
  '.answers == ["{\"schema\":\"fm-bearings-answer.v1\",\"question\":\"d1\",\"selection\":\"reconcile\",\"note\":\"typed note\",\"close\":\"release\"}",
                "{\"schema\":\"fm-bearings-answer.v1\",\"question\":\"d4\",\"selection\":\"yes\",\"note\":\"\"}"]'

$AXI emulate --color-scheme dark --viewport "1280x900" >/dev/null 2>&1
$AXI open "file://$BOARD_FILE" >/dev/null 2>&1
$AXI screenshot "$SHOTS/${BOARD_SHOT_NAME:-board}-dark.png" --full-page >/dev/null 2>&1
dark=$($AXI eval '() => getComputedStyle(document.body).backgroundColor' 2>&1)
case "$dark" in *"rgb(26, 23, 19)"*) ok "layout.dark_on_a_dark_system" ;; *) no "layout.dark_on_a_dark_system: $dark" ;; esac

echo "failures: $fails"
[ "$fails" -eq 0 ]
