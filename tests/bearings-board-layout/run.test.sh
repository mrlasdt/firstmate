#!/usr/bin/env bash
# Layout evaluation for the bearings board template: renders it with a fixed
# payload in headless Chrome (via chrome-devtools-axi) and asserts the three
# slices: scannable brief, collapsed secondary sections, vertical card list.
set -u
HERE=$(cd "$(dirname "$0")" && pwd -P)
ROOT=$(cd "$HERE/../.." && pwd -P)
TEMPLATE=${BOARD_TEMPLATE:-$ROOT/.agents/skills/bearings/assets/board-template.html}
OUT=${BOARD_TEST_OUT:-$(mktemp -d)}
SHOTS=${BOARD_TEST_SHOTS:-$OUT}
mkdir -p "$OUT" "$SHOTS"
export CHROME_DEVTOOLS_AXI_SESSION=board-layout-test
export CHROME_DEVTOOLS_AXI_CHROME_ARGS="--use-mock-keychain --password-store=basic"
export CHROME_DEVTOOLS_AXI_PORT=${BOARD_TEST_PORT:-9391}
AXI=chrome-devtools-axi
trap '$AXI stop >/dev/null 2>&1' EXIT

python3 - "$TEMPLATE" "$HERE/fixture.json" "$OUT/board.html" <<'PY'
import sys
t, f, o = sys.argv[1:]
open(o, "w").write(open(t).read().replace("__FM_BEARINGS_BOARD_DATA__", open(f).read()))
PY

$AXI open "file://$OUT/board.html" >/dev/null 2>&1
$AXI resize 1280 900 >/dev/null 2>&1
$AXI screenshot "$SHOTS/${BOARD_SHOT_NAME:-board}.png" --full-page >/dev/null 2>&1
raw=$($AXI eval "$(cat "$HERE/probe.js")" 2>&1)
printf '%s\n' "$raw" > "$OUT/probe.raw"
json=$(printf '%s' "$raw" | python3 -c '
import sys,re,json
s=sys.stdin.read()
m=re.search(r"^result: (.*)$", s, re.M)
v=None
if m:
    try:
        v=json.loads(m.group(1))
        while isinstance(v,str): v=json.loads(v)
    except Exception:
        v=None
print(json.dumps(v))')
printf '%s\n' "$json" > "$OUT/probe.json"
if [ "$json" = null ]; then echo "FAIL probe: no readable result (see $OUT/probe.raw)"; exit 2; fi

fails=0
check() { # <test name> <jq boolean expr>
  if [ "$(jq -r "$2" <<<"$json")" = true ]; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi
}
# slice 1: scannable brief, open by default, More details behind a button
check "slice1.brief_open_visual_first (question bold + options + reason visible on load, every card)" \
  '.cardCount == 3 and ([.cards[] | .questionVisible and .questionBold and .optionsVisible and .reasonVisible] | all)'
check "slice1.more_details_hidden_until_clicked (button present, background hidden, shown after click)" \
  '[.cards[] | .hasMoreDetails and .bgHiddenOnLoad and .bgVisibleAfterClick] | all'
# slice 2: layout
check "slice2.captains_call_full_width_and_first (>=98% of content width, above the rest)" \
  '.callWidthRatio >= 0.98 and .callFirst'
check "slice2.sections_collapsed_with_counts (charted 5, underway 3, landed 4; rows hidden on load)" \
  '[.sections[] | .found and (.rowVisibleOnLoad | not) and .headerHasCount] | all'
check "slice2.click_expands_section" \
  '[.sections[] | (.rowVisibleOnLoad | not) and .rowVisibleAfterClick] | all'
# slice 3: vertical list
check "slice3.all_cards_visible_at_once (3 of 3)" '.allCardsVisibleAtOnce'
echo "failures: $fails"
[ "$fails" -eq 0 ]
