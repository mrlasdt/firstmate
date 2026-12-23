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
SLICES=${BOARD_SLICES:-A B C D}   # A brief, B links, C note box, D counts; 2 and 3 = layout slices (opt-in: BOARD_SLICES="A B C D 2 3")
want() { case " $SLICES " in *" $1 "*) return 0;; esac; return 1; }
# A: scannable brief, open by default, More details behind a button
want A && check "A.brief_open_visual_first (question bold + options + reason visible on load, every briefed card)" \
  '.cardCount == 5 and ([.cards[0:3][] | .questionVisible and .questionBold and .optionsVisible and .reasonVisible] | all)'
want A && check "A.more_details_hidden_until_clicked (button present, background hidden, shown after click)" \
  '[.cards[0:3][] | .hasMoreDetails and .bgHiddenOnLoad and .bgVisibleAfterClick] | all'
# B: clickable links, http/https only, built as elements
want B && check "B.links_clickable (http/https addresses become new-tab anchors, trailing dot trimmed)" \
  '([.anchors[] | select(.href == "https://example.com/pull/7" and .text == .href and .target == "_blank" and (.rel | test("noopener")))] | length) == 1
   and ([.anchors[] | select(.href == "https://example.com/doc" and .text == .href and .target == "_blank")] | length) == 1'
want B && check "B.links_only_http_and_never_html (javascript: and ftp: stay text; payload HTML not injected)" \
  '([.anchors[] | select(.href | test("^https?://") | not)] | length) == 0 and .ftpText and (.injected | not)'
# C: Reconcile note box, visible on every card, travels in the keyed answer
want C && check "C.note_box_visible_on_every_decision_card_and_absent_on_merge_card" \
  '.notes | length == 5 and ([.[0:4][] | .present and .visible] | all) and (.[4].present | not)'
want C && check "C.reconcile_note_travels_with_selection (selection and note stay separate fields)" \
  '.answers[0] | .schema == "fm-bearings-answer.v1" and .question == "d1" and .selection == "reconcile" and .note == "typed note"'
# D: brief-control open counts ride along with the answer
want D && check "D.open_counts_sent_with_answers (card 1: More details opened 2x; card 4: Brief me 1x)" \
  '.answers[0].brief_opens == {"more_details": 2, "brief_me": 0} and .answers[1].brief_opens == {"more_details": 0, "brief_me": 1}'
# slices 2 and 3 (layout, vertical list): evaluated but not built yet
want 2 && check "slice2.captains_call_full_width_and_first (>=98% of content width, above the rest)" \
  '.callWidthRatio >= 0.98 and .callFirst'
want 2 && check "slice2.sections_collapsed_with_counts (charted 5, underway 3, landed 4; rows hidden on load)" \
  '[.sections[] | .found and (.rowVisibleOnLoad | not) and .headerHasCount] | all'
want 2 && check "slice2.click_expands_section" \
  '[.sections[] | (.rowVisibleOnLoad | not) and .rowVisibleAfterClick] | all'
want 3 && check "slice3.all_cards_visible_at_once (5 of 5)" '.allCardsVisibleAtOnce'
echo "failures: $fails"
[ "$fails" -eq 0 ]
