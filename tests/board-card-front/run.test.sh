#!/usr/bin/env bash
# The front of a decision card, one path end to end: a write-up file with the
# today, after, seen, not-checked and catch lines -> `fm-captain-hold.sh hold
# --brief-file` stores it -> `fm-bearings-board.sh build` puts it on the card ->
# the card shows it. Rendering is asserted through the built board under
# tests/assets/board-render-harness.mjs, and layout in headless Chrome (via
# chrome-devtools-axi) when that tool is installed.
# Temporary FM_HOME and a stubbed lavish-axi. BOARD_TEST_SHOTS=<dir> keeps the
# screenshots.
set -u
HERE=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$HERE/../lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot board-card-front)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi)
# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$HERE/../captain-hold-helpers.sh"

HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
HOME_DIR=$(make_home home)
fm_test_track_procevent_home "$HOME_DIR" "$HOME_DIR/procevent-claims"
mkdir -p "$HOME_DIR/lavish-state" "$HOME_DIR/data/captain-briefs"
cat > "$HOME_DIR/fakebin/lavish-axi" <<'SH'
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
chmod +x "$HOME_DIR/fakebin/lavish-axi"

BOARD_FILE="$HOME_DIR/.lavish/bearings-board.html"
build_board() { # <payload>
  env -u FM_BEARINGS_BOARD_TEMPLATE PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_PROCEVENT_CLAIM_ROOT="$HOME_DIR/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$HOME_DIR/lavish-state" \
    "$ROOT/bin/fm-bearings-board.sh" build "$1"
}

fails=0
ok() { echo "PASS $1"; }
no() { echo "FAIL $1"; fails=$((fails+1)); }

# --- write-ups --------------------------------------------------------------

OLD_WHY='The mail stops on Friday. Nobody is told when it stops.'
jq -n --arg why "$OLD_WHY" '{
  question: "Which day does the weekly mail go out?",
  why_it_matters: $why,
  background: "The mail is built by hand.\n\nTwo people read it.",
  options: [
    {value: "a", label: "Monday", consequence: "Readers get it at the start of the week."},
    {value: "b", label: "Friday", consequence: "Readers get it after the week closed."}],
  recommend_value: "a",
  recommend_reason: "Monday leaves time to act.",
  asked: "2026-07-14",
  report: "data/sample/report.md"}' > "$TMP_ROOT/old.json"

TODAY='The export fails each night and nobody sees it.'
AFTER='The export runs each night and a failure sends one mail.'
SEEN='The log of 3 nights shows the same stop at the second step.'
UNCHECKED='Whether the old files can be rebuilt.'
jq --arg today "$TODAY" --arg after "$AFTER" --arg seen "$SEEN" --arg unchecked "$UNCHECKED" '
  . + {today: $today, after: $after, seen: $seen, not_checked: $unchecked}
  | .options[0].catch = "One setting changes on the live job."
  | .options[1].catch = "none known"' "$TMP_ROOT/old.json" > "$TMP_ROOT/full.json"

# --- store a write-up with the new fields -----------------------------------

if run_captain "$HOME_DIR" hold card-full --title "Fix the nightly export" --reason "pick one" \
    --repo sample --brief-file "$TMP_ROOT/full.json" > "$TMP_ROOT/hold.log" 2>&1 \
  && jq -e --slurpfile in "$TMP_ROOT/full.json" 'del(.schema) == $in[0]' \
    "$HOME_DIR/data/captain-briefs/card-full.json" >/dev/null 2>&1; then
  ok "store_a_write_up_with_the_new_fields.all_fields_kept"
else
  no "store_a_write_up_with_the_new_fields.all_fields_kept: $(cat "$TMP_ROOT/hold.log")"
fi

# shellcheck source=bin/fm-decision-brief-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-decision-brief-lib.sh"
accepts() { jq "$1" "$TMP_ROOT/full.json" > "$TMP_ROOT/try.json" \
  && fm_decision_brief_normalize "$TMP_ROOT/try.json" >/dev/null 2>&1; }
bad=''
for limit in '.today:160' '.after:160' '.seen:200' '.not_checked:160' '.options[0].catch:120'; do
  field=${limit%:*} max=${limit##*:}
  accepts "$field = \"a\\nb\"" && bad="$bad $field-accepted-newline"
  accepts "$field = \"a\\rb\"" && bad="$bad $field-accepted-return"
  accepts "$field = (\"x\" * $max)" || bad="$bad $field-refused-at-$max"
  accepts "$field = (\"x\" * ($max + 1))" && bad="$bad $field-accepted-over-$max"
  accepts "$field = \"  \"" && bad="$bad $field-accepted-blank"
  accepts "$field = null" && bad="$bad $field-accepted-null"
done
accepts '.page = "https://example.com/decide"' || bad="$bad page-refused"
accepts '.page = "http://example.com/decide"' || bad="$bad page-http-refused"
for address in 'javascript:alert(1)' 'ftp://example.com/x' 'example.com' 'https://example.com/a b'; do
  accepts ".page = \"$address\"" && bad="$bad page-accepted-$address"
done
accepts '.unknown = "x"' && bad="$bad unknown-field-accepted"
if [ -z "$bad" ]; then
  ok "store_a_write_up_with_the_new_fields.limits"
else
  no "store_a_write_up_with_the_new_fields.limits:$bad"
fi

refusal() { jq "$1" "$TMP_ROOT/full.json" > "$TMP_ROOT/try.json" \
  && fm_decision_brief_normalize "$TMP_ROOT/try.json" 2>&1 >/dev/null; }
text=$(refusal '.seen = ("x" * 201) | .options[1].catch = "a\nb" | .page = "example.com"')
missing=''
for want in 'seen must be one line of 1 to 200 characters' \
  'options[1].catch must be one line of 1 to 120 characters' 'page must be an http or https address'; do
  [[ "$text" == *"$want"* ]] || missing="$missing [$want]"
done
if [ -z "$missing" ]; then
  ok "a_refused_write_up.names_each_field_and_limit"
else
  no "a_refused_write_up.names_each_field_and_limit: $text"
fi

# --- `brief` prints the new lines -------------------------------------------

text=$(run_captain "$HOME_DIR" brief card-full 2>&1)
missing=''
for want in $'Today\n'"$TODAY" $'After\n'"$AFTER" $'Seen\n'"$SEEN" $'Not checked\n'"$UNCHECKED" \
  'Catch: One setting changes on the live job.' 'Catch: none known'; do
  [[ "$text" == *"$want"* ]] || missing="$missing [${want//$'\n'/: }]"
done
if [ -z "$missing" ]; then
  ok "brief_prints_today_after_seen_not_checked_and_each_catch"
else
  no "brief_prints_today_after_seen_not_checked_and_each_catch: missing$missing"
fi

# --- a stored write-up without the new fields still shows -------------------

run_captain "$HOME_DIR" hold card-old --title "Pick the mail day" --reason "pick one" \
  --repo sample --brief-file "$TMP_ROOT/old.json" >/dev/null 2>&1 || no "hold the old write-up"
expected=$(cat <<EOF
Decision: Which day does the weekly mail go out?
Raised: 2026-07-14

Why it matters
$OLD_WHY

Background
The mail is built by hand.

Two people read it.

Options
- Monday [a]: Readers get it at the start of the week.
- Friday [b]: Readers get it after the week closed.

Recommendation
a: Monday leaves time to act.

Evidence: data/sample/report.md
EOF
)
text=$(run_captain "$HOME_DIR" brief card-old 2>&1)
if [ "$text" = "$expected" ] \
  && jq -e 'keys == ["asked","background","options","question","recommend_reason","recommend_value","report","schema","why_it_matters"]
      and ([.options[] | keys == ["consequence","label","value"]] | all)' \
    "$HOME_DIR/data/captain-briefs/card-old.json" >/dev/null; then
  ok "a_stored_write_up_without_the_new_fields_still_shows.brief_text_and_record_unchanged"
else
  no "a_stored_write_up_without_the_new_fields_still_shows.brief_text_and_record_unchanged: $text"
fi

# --- the board --------------------------------------------------------------

stored() { # <key> <jq filter over the old write-up>
  jq "{schema: \"fm-captain-brief.v1\"} + ($2)" "$TMP_ROOT/old.json" > "$HOME_DIR/data/captain-briefs/$1.json"
}
stored card-links '.'
stored card-hidden '.background = "The note is at https://example.com/only-background, not https://example.com/pull/9."'
stored card-same '.background = "Again https://example.com/same, and again." | .options[0].consequence = "See https://example.com/same."'
stored card-page '. + {page: "https://example.com/answer-here"}'
BAD='Run javascript:alert(1) or ftp://example.com/file now.'
# Every write-up field but page, which refuses such an address outright.
stored card-bad "{question: \"$BAD\", why_it_matters: \"$BAD\", background: \"$BAD\",
  options: [{value: \"a\", label: \"$BAD\", consequence: \"$BAD\", catch: \"$BAD\"}],
  recommend_value: \"a\", recommend_reason: \"$BAD\", report: \"$BAD\",
  today: \"$BAD\", after: \"$BAD\", seen: \"$BAD\", not_checked: \"$BAD\"}"
stored card-checked '. + {not_checked: "nothing", seen: "All 3 logs were read."}'
stored card-norec 'del(.recommend_value)'
stored card-owned '. + {today: "stored today", after: "The mail goes out Monday.",
  options: [.options[0] + {catch: "One setting changes."}, .options[1] + {catch: "none known"}]}'
stored card-unstated '. + {today: "stored today", after: "stored after"}'
stored card-two-pages '. + {page: "https://example.com/from-write-up"}'

card() { # <key> <title> [extra object]
  local extra=${3:-}
  [ -n "$extra" ] || extra='{}'
  jq -cn --arg key "$1" --arg title "$2" --argjson extra "$extra" '{
    key: $key, type: "decision", repo: "sample", title: $title, recommend_value: "a",
    today: "composer today", after: "composer after",
    options: [{value: "a", label: "Monday", hint: "short a"}, {value: "b", label: "Friday", hint: "short b"}]
  } + $extra'
}
payload() { # <dest> <card>...
  local dest=$1
  shift
  printf '%s\n' "$@" | jq -s '{
    schema: "fm-bearings-board.v1", home: "card-front-test", generated: "2026-07-15T00:00Z",
    prs_live: false, captains_call: ., underway: [], landed: [], charted: []
  }' > "$dest"
}

payload "$TMP_ROOT/cards.json" \
  "$(card card-full 'S201 Fix the nightly export' '{"about":"The export job."}')" \
  "$(card card-old 'S202 Pick the mail day' '{"about":"The weekly mail.","decide":"Which day?"}')" \
  "$(card card-links 'S203 Two addresses' '{"about":"See https://example.com/one and (https://example.com/two)."}')" \
  "$(card card-hidden 'S204 Hidden address' '{"pr_url":"https://example.com/pull/9"}')" \
  "$(card card-same 'S205 One address' '{"decide":"Read https://example.com/same.","pr_url":"https://example.com/same"}')" \
  "$(card card-page 'S206 Open the page' '{"options":[{"value":"a","label":"Done"}]}')" \
  "$(card card-bad 'S207 Unsafe addresses' "$(jq -cn --arg bad "$BAD" '{about:$bad, decide:$bad, options:[{value:"a", label:"Monday"}]}')")" \
  "$(card card-checked 'S208 All checked')" \
  "$(card card-norec 'S209 No recommendation' '{"recommend_value":"b"}' | jq -c 'del(.recommend_value)')" \
  "$(card card-owned 'S210 Other options typed' '{"recommend_value":"ship","options":[{"value":"ship","label":"Ship","hint":"typed"},{"value":"wait","label":"Wait"}]}')" \
  "$(card card-unstated 'S211 Nothing said on checks')" \
  "$(card card-own-page 'S212 Page with no write-up' '{"page":"https://example.com/own-page","detail":"Also https://example.com/in-detail."}')" \
  "$(card card-two-pages 'S213 Two pages' '{"page":"https://example.com/from-card?q=a'\''b"}')" \
  "$(card card-whole 'S214 Whole addresses' '{"page":"https://example.com/page?q=a'\''b","pr_url":"https://example.com/pull/7?q=c'\''d"}')"

render() { node "$HARNESS" "$1"; }
check() { # <name> <key> <jq boolean expr over that card>
  if jq -e --arg key "$2" "[.cards[] | select(.key == \$key)] | length == 1 and (.[0] | $3)" \
      <<<"$out" >/dev/null 2>&1; then
    ok "$1"
  else
    no "$1: $(jq -c --arg key "$2" '.cards[] | select(.key == $key)' <<<"$out" 2>/dev/null)"
  fi
}

if build_board "$TMP_ROOT/cards.json" > "$TMP_ROOT/build.log" 2>&1; then
  cp "$BOARD_FILE" "$TMP_ROOT/cards.html"
  out=$(render "$TMP_ROOT/cards.html")
else
  no "the board builds: $(cat "$TMP_ROOT/build.log")"
  out='{"cards":[]}'
fi

check "a_card_with_all_lines.the_write_up_replaces_the_composer_boxes" card-full \
  ".boxes == [{label:\"today\",text:\"$TODAY\"},{label:\"if you pick Monday\",text:\"$AFTER\"}]"
check "a_card_with_all_lines.question_seen_not_checked_and_reason" card-full \
  ".question == \"Which day does the weekly mail go out?\"
   and .lines == [{k:\"seen\",v:\"$SEEN\"},{k:\"not checked\",v:\"$UNCHECKED\"},
                  {k:\"why my pick\",v:\"Monday leaves time to act.\"}]"
check "a_card_with_all_lines.each_option_says_what_it_does_and_its_catch" card-full \
  '[.options[] | [.label, .hint, .catch, .rec]] == [
     ["Monday","Readers get it at the start of the week.","Catch: One setting changes on the live job.",true],
     ["Friday","Readers get it after the week closed.","Catch: none known",false],
     ["Reconcile","Re-check the latest state, then close this with evidence or keep it open with a note","",false]]'
check "a_card_with_all_lines.more_details_keeps_only_why_history_and_sources" card-full \
  '[.more[].k] == ["why it matters","background","raised","evidence"]'
check "a_stored_write_up_without_the_new_fields_still_shows.no_empty_line_on_the_card" card-old \
  '.lines == [{k:"why it matters",v:"'"$OLD_WHY"'"},{k:"why my pick",v:"Monday leaves time to act."}]
   and ([.options[] | .catch] == ["","",""]) and .page_button == null and .link_list == []
   and .context == [{k:"about",v:"The weekly mail."},{k:"decide",v:"Which day?"}]
   and .boxes[0] == {label:"today",text:"composer today"}'
check "not_checked_is_nothing.the_line_is_not_shown" card-checked \
  '[.lines[].k] == ["why it matters","seen","why my pick"]'
check "why_it_matters_with_two_sentences_old_write_up.whole_text_on_the_front" card-old \
  '.lines[0] == {k:"why it matters",v:"'"$OLD_WHY"'"} and [.more[].k] == ["background","raised","evidence"]'
check "two_addresses_in_about_write_up_stored.both_clickable_on_the_front" card-links \
  '.front_links == ["https://example.com/one","https://example.com/two"] and .link_list == []'
check "an_address_only_in_background_or_pr_url.clickable_on_the_front" card-hidden \
  '.link_list == ["https://example.com/pull/9","https://example.com/only-background"]'
check "an_address_already_clickable_on_the_front.not_listed_again" card-same \
  '(.front_links | unique) == ["https://example.com/same"] and .link_list == []'
check "a_card_whose_options_differ_from_its_write_up.the_write_up_options_are_drawn_and_answered" card-owned \
  '[.options[] | [.label, .catch, .rec]] == [
     ["Monday","Catch: One setting changes.",true],["Friday","Catch: none known",false],["Reconcile","",false]]
   and .options[0].hint == "Readers get it at the start of the week."
   and .boxes[1] == {label:"if you pick Monday",text:"The mail goes out Monday."}
   and .answer.data.selection == "a"'
check "before_and_after_but_no_not_checked_line.says_not_stated" card-unstated \
  '[.lines[] | select(.k == "not checked") | .v] == ["not stated"]'
check "page_on_a_card_with_no_write_up.is_the_main_button" card-own-page \
  '.page_button == "https://example.com/own-page" and .page_above_options
   and .link_list == ["https://example.com/in-detail"]'
check "page_on_both.the_write_up_page_is_the_button" card-two-pages \
  '.page_button == "https://example.com/from-write-up" and .link_list == ["https://example.com/from-card?q=a'\''b"]'
check "a_page_or_pr_address_with_a_quote.linked_whole_and_never_shortened" card-whole \
  '.page_button == "https://example.com/page?q=a'\''b"
   and .link_list == ["https://example.com/pull/7?q=c'\''d"]'
check "page_is_set.its_link_is_the_main_button_above_the_options" card-page \
  '.page_button == "https://example.com/answer-here" and .page_above_options and .link_list == []'
check "a_javascript_or_ftp_address_in_any_field.stays_text" card-bad \
  '.front_links == [] and .link_list == [] and .page_button == null
   and (.question | contains("javascript:alert(1)"))'
check "a_card_with_no_recommendation.second_box_is_titled_after" card-norec \
  '.boxes[1].label == "after" and .lines[-1].k == "recommendation"'
if jq -e '[.links[] | select(test("^https?://") | not)] == []' <<<"$out" >/dev/null 2>&1; then
  ok "a_javascript_or_ftp_address_in_any_field.no_link_anywhere_on_the_board"
else
  no "a_javascript_or_ftp_address_in_any_field.no_link_anywhere_on_the_board"
fi

# A javascript: page attached to the card is refused, never linked.
jq '.captains_call = [.captains_call[0] | .key = "card-nostore"
  | .brief = ($old[0] + {page: "javascript:alert(1)"})]' \
  --slurpfile old "$TMP_ROOT/old.json" "$TMP_ROOT/cards.json" > "$TMP_ROOT/bad-page.json"
if build_board "$TMP_ROOT/bad-page.json" >/dev/null 2>&1; then
  no "a_javascript_or_ftp_address_in_any_field.page_refused"
else
  ok "a_javascript_or_ftp_address_in_any_field.page_refused"
fi

jq '.captains_call = [.captains_call[0] | .key = "card-nostore" | .page = "javascript:alert(1)"]' \
  "$TMP_ROOT/cards.json" > "$TMP_ROOT/bad-page.json"
if build_board "$TMP_ROOT/bad-page.json" >/dev/null 2>&1; then
  no "a_javascript_or_ftp_address_in_any_field.card_page_refused"
else
  ok "a_javascript_or_ftp_address_in_any_field.card_page_refused"
fi

jq '.captains_call = [.captains_call[0] | .key = "card-nostore" | .brief = $old[0]
  | .options = [{value: "ship", label: "Ship"}, {value: "wait", label: "Wait"}] | .recommend_value = "ship"]' \
  --slurpfile old "$TMP_ROOT/old.json" "$TMP_ROOT/cards.json" > "$TMP_ROOT/unoffered.json"
if text=$(build_board "$TMP_ROOT/unoffered.json" 2>&1); then
  no "an_attached_write_up_recommending_an_unoffered_option.refused (build accepted it)"
elif [[ "$text" == *'card card-nostore has recommend_value ship but its write-up recommends a'* ]]; then
  ok "an_attached_write_up_recommending_an_unoffered_option.refused"
else
  no "an_attached_write_up_recommending_an_unoffered_option.refused: $text"
fi

for named in b missing; do
  jq --arg named "$named" '.captains_call = [.captains_call[1] | .after = "The mail goes out Friday."
    | if $named == "missing" then del(.recommend_value) else .recommend_value = $named end]' \
    "$TMP_ROOT/cards.json" > "$TMP_ROOT/other-pick.json"
  name="a_stored_write_up_without_after.composer_pick_${named}_refused"
  if text=$(build_board "$TMP_ROOT/other-pick.json" 2>&1); then
    no "$name (build accepted it)"
  elif [[ "$text" == *"card card-old has recommend_value $named but its write-up recommends a"* ]]; then
    ok "$name"
  else
    no "$name: $text"
  fi
done

jq '.captains_call = [.captains_call[0], (.captains_call[1] | .after = "The mail goes out Monday.")]' \
  "$TMP_ROOT/cards.json" > "$TMP_ROOT/same-pick.json"
if build_board "$TMP_ROOT/same-pick.json" > "$TMP_ROOT/build.log" 2>&1; then
  out=$(render "$BOARD_FILE")
  check "a_stored_write_up_without_after.composer_text_sits_under_the_pick_it_names" card-old \
    '.boxes[1] == {label:"if you pick Monday",text:"The mail goes out Monday."}
     and [.options[] | .rec] == [true,false,false]'
else
  no "a_stored_write_up_without_after.composer_text_sits_under_the_pick_it_names: $(cat "$TMP_ROOT/build.log")"
fi

# Nobody types the boxes again: the write-up alone supplies them.
jq '.captains_call = [(.captains_call[0] | del(.today, .after)), .captains_call[1]]' "$TMP_ROOT/cards.json" > "$TMP_ROOT/untyped.json"
if build_board "$TMP_ROOT/untyped.json" > "$TMP_ROOT/build.log" 2>&1; then
  out=$(render "$BOARD_FILE")
  check "a_card_with_all_lines.builds_with_no_composer_today_or_after" card-full \
    ".boxes == [{label:\"today\",text:\"$TODAY\"},{label:\"if you pick Monday\",text:\"$AFTER\"}]"
else
  no "a_card_with_all_lines.builds_with_no_composer_today_or_after: $(cat "$TMP_ROOT/build.log")"
fi

jq '.captains_call = [.captains_call[0], (.captains_call[1] | del(.today, .after))]' "$TMP_ROOT/cards.json" > "$TMP_ROOT/bare.json"
if text=$(build_board "$TMP_ROOT/bare.json" 2>&1); then
  no "a_write_up_without_today_and_after.card_must_still_carry_them (build accepted it)"
elif [[ "$text" == *'card card-old is missing "today"'*'card card-old is missing "after"'* ]]; then
  ok "a_write_up_without_today_and_after.card_must_still_carry_them"
else
  no "a_write_up_without_today_and_after.card_must_still_carry_them: $text"
fi

# --- layout -----------------------------------------------------------------

if ! command -v chrome-devtools-axi >/dev/null 2>&1 || [ ! -f "$TMP_ROOT/cards.html" ]; then
  echo "skip: chrome-devtools-axi not found or no board (browser layout checks not run)"
  echo "failures: $fails"; [ "$fails" -eq 0 ]; exit
fi
export CHROME_DEVTOOLS_AXI_SESSION=board-card-front-test
export CHROME_DEVTOOLS_AXI_CHROME_ARGS="--use-mock-keychain --password-store=basic"
export CHROME_DEVTOOLS_AXI_PORT=${BOARD_CARD_TEST_PORT:-9392}
AXI=chrome-devtools-axi
trap '$AXI stop >/dev/null 2>&1; fm_test_cleanup' EXIT
SHOTS=${BOARD_TEST_SHOTS:-$TMP_ROOT/shots}
mkdir -p "$SHOTS"

PROBE='(() => {
  const cards = [...document.querySelectorAll(".bb-decision")];
  const show = (key) => cards.filter((c) => {
    c.hidden = c.querySelector("form").getAttribute("data-lavish-question") !== key;
    return !c.hidden;
  })[0];
  const rect = (e) => e.getBoundingClientRect();
  const seen = (e) => !!e && e.checkVisibility() && rect(e).height > 0;
  const full = show("card-full");
  const today = full.querySelector(".bb-ba__box--today"), after = full.querySelector(".bb-ba__box--after");
  const out = {
    sideBySide: rect(today).right < rect(after).left && Math.abs(rect(today).top - rect(after).top) < 2,
    stacked: rect(today).bottom <= rect(after).top,
    lines: [...full.querySelectorAll(".bb-ln, .bb-opt__catch")].every(seen),
    moreClosed: !full.querySelector("details.bb-more").open,
    order: [".bb-decision__q", ".bb-ba", ".bb-ln", ".bb-opts", ".bb-freeform", "button[type=submit]", "details.bb-more"]
      .map((s) => rect(full.querySelector(s)).top).every((t, i, a) => i === 0 || t > a[i - 1])
  };
  const page = show("card-page"), button = page.querySelector(".bb-pagebtn");
  out.pageButton = seen(button) && rect(button).bottom <= rect(page.querySelector(".bb-opts")).top;
  const links = show("card-hidden");
  out.links = [...links.querySelectorAll(".bb-links a")].filter(seen).length;
  out.fits = document.documentElement.scrollWidth <= document.documentElement.clientWidth;
  show("card-full");
  return JSON.stringify(out);
})()'
probe() {
  $AXI eval "$PROBE" 2>&1 | python3 -I -c '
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
layout() { # <name> <viewport> <jq boolean expr>
  local json
  $AXI emulate --viewport "$2" >/dev/null 2>&1
  $AXI open "file://$TMP_ROOT/cards.html" >/dev/null 2>&1
  json=$(probe)
  $AXI screenshot "$SHOTS/card-front-${2%%x*}.png" --full-page >/dev/null 2>&1
  if jq -e "$3" <<<"$json" >/dev/null 2>&1; then ok "$1"; else no "$1: $json"; fi
}
layout "a_card_with_all_lines.side_by_side_and_in_order" 1280x900 \
  '.sideBySide and .lines and .moreClosed and .order and .pageButton and .links == 2 and .fits'
layout "a_card_with_all_lines.one_box_above_the_other_on_a_phone" 390x844 \
  '.stacked and .lines and .order and .pageButton and .links == 2 and .fits'

echo "failures: $fails"
[ "$fails" -eq 0 ]
