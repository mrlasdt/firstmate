#!/usr/bin/env bash
# Behavior tests for the bearings board as the one display of open decisions:
# a rebuild never brings an ended page back and keeps one pinned row, the cards
# are checked against every home, an answer reaches the second mate that owns
# the call, and an answer from firstmate shows on its card.
# Homes, lavish-axi, tailscale and gh are all fixtures, and the date is frozen.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$ROOT/tests/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-one-display)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/bearings-board-helpers.sh
# shellcheck disable=SC1091
. "$ROOT/tests/bearings-board-helpers.sh"

export FM_SNAPSHOT_NOW=2026-12-22T03:00:00Z
unset FM_SNAPSHOT_NOW_EPOCH

PAGE_ROW=bearings-board-page-

new_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

# A second mate home beside <home>, registered in its data/secondmates.md.
new_mate() {  # <home> <id>
  local mate="$1-mate-$2"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  ln -s "$ROOT/bin" "$mate/bin"
  : > "$mate/AGENTS.md"
  printf '%s\n' "$2" > "$mate/.fm-secondmate-home"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$mate/data/backlog.md"
  printf -- '- %s - fixture domain (home: %s; scope: fixture work; projects: sample; added 2026-12-01)\n' \
    "$2" "$mate" >> "$1/data/secondmates.md"
  printf '%s\n' "$mate"
}

# Run a bin/ script as <home> itself, with none of another home's overrides.
in_home() {  # <home> <script> <args...>
  local home=$1 script=$2
  shift 2
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/$script" "$@"
}

hold() {  # <home> <task-id> [extra hold args...]
  local home=$1 id=$2
  shift 2
  in_home "$home" fm-captain-hold.sh hold "$id" --title "Choose $id" \
    --reason "Which way for $id?" --repo sample "$@" >/dev/null \
    || fail "could not hold $id in $home"
}

# Publish a mate's summary ledger, the way its own supervision does.
ledger() {  # <mate>
  in_home "$1" fm-home-summary-refresh.sh >/dev/null 2>&1 \
    || fail "could not publish the ledger of $1"
}

card() {  # <key>
  jq -cn --arg key "$1" '{key:$key, type:"decision", repo:"sample", title:("Card " + $key),
    today:"a", after:"b", options:[{value:"yes",label:"Yes"},{value:"no",label:"No"}]}'
}

merge_card() {  # <task-id> <pr-number>
  jq -cn --arg id "$1" --arg url "https://github.com/example/sample/pull/$2" '{
    key:("merge." + $id), type:"merge", repo:"sample", title:("Merge " + $id), risk:"low",
    task_id:$id, pr_url:$url, options:[{value:"merge",label:"Merge now"},{value:"hold",label:"Not yet"}]}'
}

write_cards() {  # <path> <card-json>...
  local path=$1
  shift
  { [ "$#" -eq 0 ] || printf '%s\n' "$@"; } | jq -s '{schema:"fm-bearings-board.v1", home:"test-home",
    generated:"2026-12-22T03:00Z", prs_live:false, captains_call:., underway:[], landed:[],
    charted:[{id:"sample-queued",repo:"sample",title:"Queued work",reason:"",dispatchable:true}],
    charted_more:0}' > "$path"
}

board_page() { printf '%s\n' "$1/.lavish/bearings-board.html"; }

board_keys() {  # <home>
  extract_payload "$(board_page "$1")" | jq -r '[.captains_call[].key] | join(" ")'
}

card_field() {  # <home> <key> <jq-filter>
  extract_payload "$(board_page "$1")" \
    | jq -c --arg key "$2" ".captains_call[] | select(.key == \$key) | $3"
}

page_rows() {  # <home> <section: Queued|Done>
  awk -v want="## $2" -v row="$PAGE_ROW" '
    /^## / { inside = ($0 == want) }
    inside && index($0, row) && /^- / { print }
  ' "$1/data/backlog.md"
}

page_opens() {  # <home>: lavish-axi calls that opened or reopened the board page
  grep -c 'bearings-board\.html' "$1/lavish-state/calls" 2>/dev/null || true
}

render() {  # <home> [window-name]
  node "$HARNESS" "$(board_page "$1")" "${2-}"
}

# Run a build, keeping its stdout, stderr and status in OUT, ERR and RC.
build() {  # <home> <data> [build args...]
  local home=$1 data=$2
  shift 2
  RC=0
  OUT=$(run_board "$home" build "$data" "$@" 2>"$home/build.err") || RC=$?
  ERR=$(cat "$home/build.err")
}

must_build() {  # <home> <data> [build args...]
  build "$@"
  [ "$RC" -eq 0 ] || fail "build failed ($RC): $OUT $ERR"
}

# --- Slice 1: the page never comes back by itself, and it has one row ---

test_a_plain_rebuild_never_reopens_an_ended_page() {
  local home data
  home=$(new_home ended)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  end_session_as_captain "$home"
  : > "$home/lavish-state/calls"

  must_build "$home" "$data"
  assert_contains "$OUT" "session: closed, not reopened" "a rebuild did not leave the ended page closed: $OUT"
  [ ! -s "$home/lavish-state/open" ] || fail "a rebuild reopened the page he ended"
  [ "$(page_opens "$home")" = 0 ] || fail "a rebuild called lavish-axi on the ended page"
  for word in "served:" "bound:" "armed:" "listening:"; do
    assert_not_contains "$OUT" "$word" "a rebuild of an ended page still reported $word"
  done
  [ -z "$(page_rows "$home" Queued)" ] || fail "the pinned row stayed after the page ended"
  [ -n "$(page_rows "$home" Done)" ] || fail "the pinned row was not closed when the page ended"
  pass "a plain rebuild leaves an ended page closed and closes its row"
}

test_asking_for_the_page_reopens_it() {
  local home data
  home=$(new_home asked)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  end_session_as_captain "$home"

  must_build "$home" "$data" --asked
  assert_contains "$OUT" "session: reopened" "asking for the page did not reopen it: $OUT"
  [ -s "$home/lavish-state/open" ] || fail "the reopened page is not listed open"
  pass "build --asked reopens a page he ended"
}

test_rebuilds_keep_one_pinned_row() {
  local home data row id show
  home=$(new_home one-row)
  data="$home/payload.json"
  cat > "$home/lavish-state/tailscale.json" <<'EOF'
{"Web":{"host.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4387"}}}}}
EOF
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  must_build "$home" "$data"
  must_build "$home" "$data"

  [ "$(page_rows "$home" Queued | wc -l | tr -d ' ')" = 1 ] \
    || fail "rebuilds did not keep exactly one page row: $(cat "$home/data/backlog.md")"
  [ -z "$(page_rows "$home" Done)" ] || fail "a rebuild closed and refiled the page row"
  row=$(page_rows "$home" Queued)
  id=$(printf '%s\n' "$row" | sed -n "s/^- \\[.\\] \\(${PAGE_ROW}[0-9-]*\\).*/\\1/p")
  [ -n "$id" ] || fail "the page row has no id: $row"
  show=$(in_home "$home" fm-tasks-axi.sh show "$id" --full)
  assert_contains "$show" "http://127.0.0.1:4387/session/0123456789abcdef" "the row lost the local link"
  assert_contains "$show" "https://host.example.ts.net:8443/session/0123456789abcdef" "the row lost the tailnet link"
  assert_contains "$show" "priority: 0" "the row is not pinned"
  assert_not_contains "$show" "done with" "the row asks whether he is done with the page"
  [ "$(grep -c '^- \[ \]' "$home/data/backlog.md")" = 2 ] \
    || fail "rebuilds filed another task or hold: $(cat "$home/data/backlog.md")"

  # No card left open: the row closes, and it comes back only with a card.
  in_home "$home" fm-tasks-axi.sh "done" call-one >/dev/null
  write_cards "$data"
  must_build "$home" "$data"
  [ -z "$(page_rows "$home" Queued)" ] || fail "the row stayed with no card open"
  pass "rebuilds keep one pinned row that closes when no card is open"
}

test_a_failing_or_hung_tailscale_leaves_the_local_link() {
  local home data started show id mode
  for mode in 'exit 1' 'exec sleep 30'; do
    home=$(new_home "tailscale-${mode%% *}")
    data="$home/payload.json"
    printf '#!/usr/bin/env bash\n%s\n' "$mode" > "$home/fakebin/tailscale"
    hold "$home" call-one
    write_cards "$data" "$(card call-one)"
    started=$SECONDS
    must_build "$home" "$data" --asked
    [ $((SECONDS - started)) -lt 25 ] || fail "the build waited on tailscale ($mode)"
    id=$(page_rows "$home" Queued | sed -n "s/^- \\[.\\] \\(${PAGE_ROW}[0-9-]*\\).*/\\1/p")
    show=$(in_home "$home" fm-tasks-axi.sh show "$id" --full)
    assert_contains "$show" "http://127.0.0.1:4387/session/" "the row lost the local link ($mode)"
    assert_not_contains "$show" "https://" "the row invented a tailnet link ($mode)"
  done
  pass "a failing or hung tailscale still pins the local link"
}

test_one_build_reads_tailscale_once_for_cards_and_row() {
  local home data
  home=$(new_home one-read)
  data="$home/payload.json"
  cat > "$home/fakebin/tailscale" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LAVISH_FAKE_STATE/tailscale-calls"
printf '{"Web":{"host.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4387"}}}}}\n'
SH
  hold "$home" call-one
  write_cards "$data" "$(card call-one | jq -c '.about = "See http://127.0.0.1:4387/session/feed"')"
  must_build "$home" "$data" --asked
  [ -n "$(page_rows "$home" Queued)" ] || fail "no page row was filed"
  [ "$(wc -l < "$home/lavish-state/tailscale-calls" | tr -d ' ')" = 1 ] \
    || fail "one build read tailscale more than once: $(cat "$home/lavish-state/tailscale-calls")"
  pass "a build reads tailscale once for its cards and its pinned row"
}

test_a_row_whose_pin_failed_is_reused() {
  local home data real row id
  home=$(new_home pin-failed)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  real=$(command -v tasks-axi)
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
case "\$*" in update*--priority*) exit 1 ;; esac
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  must_build "$home" "$data" --asked
  assert_contains "$ERR" "pinned-row: not filed" "the failed pin was not reported: $ERR"
  rm "$home/fakebin/tasks-axi"

  must_build "$home" "$data"
  [ "$(page_rows "$home" Queued | wc -l | tr -d ' ')" = 1 ] \
    || fail "a failed pin filed a second page row: $(cat "$home/data/backlog.md")"
  row=$(page_rows "$home" Queued)
  id=$(printf '%s\n' "$row" | sed -n "s/^- \\[.\\] \\(${PAGE_ROW}[0-9-]*\\).*/\\1/p")
  assert_contains "$(in_home "$home" fm-tasks-axi.sh show "$id" --full)" "priority: 0" "the pin was not retried"
  pass "a page row whose pin failed is reused and pinned by the next rebuild"
}

test_an_archived_row_does_not_stick() {
  local home data id
  home=$(new_home archived-row)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  id=$(page_rows "$home" Queued | sed -n "s/^- \[.\] \(${PAGE_ROW}[0-9-]*\).*/\1/p")
  in_home "$home" fm-tasks-axi.sh "done" "$id" >/dev/null
  awk -v id="$id" 'index($0, id) && /^- / { skip = 1; next } skip && /^  / { next } { skip = 0; print }' \
    "$home/data/backlog.md" > "$home/backlog.new"
  mv "$home/backlog.new" "$home/data/backlog.md"

  must_build "$home" "$data" --asked
  assert_not_contains "$ERR" "pinned-row:" "the archived row was not treated as closed: $ERR"
  [ "$(page_rows "$home" Queued | wc -l | tr -d ' ')" = 1 ] || fail "the page was not pinned again: $ERR"
  pass "a row archived after it was closed does not stop the page being pinned"
}

test_a_row_he_closed_stays_closed_until_he_asks() {
  local home data id
  home=$(new_home closed-row)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  id=$(page_rows "$home" Queued | sed -n "s/^- \\[.\\] \\(${PAGE_ROW}[0-9-]*\\).*/\\1/p")
  in_home "$home" fm-tasks-axi.sh "done" "$id" >/dev/null

  must_build "$home" "$data"
  [ -z "$(page_rows "$home" Queued)" ] || fail "a rebuild refiled the row he closed"
  must_build "$home" "$data" --asked
  [ "$(page_rows "$home" Queued | wc -l | tr -d ' ')" = 1 ] || fail "asking again did not pin the page"
  pass "a row he closed comes back only when he asks for the page"
}

test_a_parked_page_row_keeps_its_date() {
  local home data id
  home=$(new_home parked-row)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  id=$(page_rows "$home" Queued | sed -n "s/^- \\[.\\] \\(${PAGE_ROW}[0-9-]*\\).*/\\1/p")
  in_home "$home" fm-captain-hold.sh hold "$id" --reason "Later" --until 2026-12-25 >/dev/null \
    || fail "could not park the page row"

  parked() {  # <when>
    [ "$(in_home "$home" fm-captain-hold.sh open "$id" --until)" = 2026-12-25 ] \
      || fail "$1 removed the date of the parked page row: $(cat "$home/data/backlog.md")"
  }
  must_build "$home" "$data"
  parked "a rebuild"
  must_build "$home" "$data" --asked
  parked "asking for the page"
  end_session_as_captain "$home"
  must_build "$home" "$data"
  parked "a rebuild of the ended page"
  pass "a page row set aside to a date keeps it across rebuilds"
}

test_a_plain_rebuild_of_an_open_page_only_writes_the_file() {
  local home data
  home=$(new_home live)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  : > "$home/lavish-state/calls"
  jq '.captains_call[0].title = "Card rewritten"' "$data" > "$data.new" && mv "$data.new" "$data"

  must_build "$home" "$data"
  assert_contains "$OUT" "session: live" "the open page was not reported live: $OUT"
  assert_contains "$OUT" "already-armed:" "the armed listener was replaced: $OUT"
  [ "$(page_opens "$home")" = 0 ] || fail "a rebuild called lavish-axi to open an open page"
  [ "$(card_field "$home" call-one .title)" = '"Card rewritten"' ] || fail "the page file was not rewritten"
  pass "a plain rebuild of an open page writes the file and opens nothing"
}

# Lavish refreshes an open page itself and restores a card's selected answer and
# note by the card's question and control identity; the page keeps the card he
# was on and his dispatch picks, which Lavish does not restore.
test_a_rebuild_keeps_an_unqueued_pick() {
  local home data before after out
  home=$(new_home picks)
  data="$home/payload.json"
  hold "$home" call-one
  hold "$home" call-two
  write_cards "$data" "$(card call-one)" "$(card call-two)"
  must_build "$home" "$data" --asked
  before=$(render "$home" | jq -c '.cards[1] | [.key, .controls]')

  in_home "$home" fm-tasks-axi.sh "done" call-one >/dev/null
  hold "$home" call-three
  write_cards "$data" "$(card call-three)" "$(card call-two)"
  must_build "$home" "$data"
  after=$(render "$home" | jq -c '.cards[1] | [.key, .controls]')
  [ "$before" = "$after" ] || fail "a kept card changed the identity its pick is restored by: $before / $after"

  out=$(render "$home" '{"card":"call-two","at":0,"dispatch":["sample-queued"]}')
  printf '%s' "$out" | jq -e '.shown == 1 and .picked == ["sample-queued"]
    and (.window_name | fromjson | .card == "call-two" and .dispatch == ["sample-queued"])' >/dev/null \
    || fail "the refreshed page lost the card he was on or his dispatch pick: $out"
  out=$(render "$home" '{"card":"call-gone","at":1}')
  printf '%s' "$out" | jq -e '.shown == 1 and .picked == []' >/dev/null \
    || fail "a settled card did not leave him at the same place: $out"
  pass "a rebuild keeps a selected, unqueued pick"
}

# --- Slice 2: the cards are checked against every home ---

test_a_long_mate_queue_hides_no_open_call() {
  local home data mate i
  home=$(new_home long-queue)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  hold "$mate" mate-call
  for i in 1 2 3; do
    in_home "$mate" fm-tasks-axi.sh add "queued-$i" "Ordinary work $i" --repo sample >/dev/null
  done
  FM_SNAPSHOT_SECONDMATE_QUEUED=2 FM_SNAPSHOT_SECONDMATE_DECISIONS=1 ledger "$mate"
  write_cards "$data"

  build "$home" "$data" --asked
  [ "$RC" -eq 1 ] || fail "an open call past the summary's bound did not stop the build ($RC): $OUT"
  assert_contains "$ERR" "missing-card: harbor/mate-call" "the cut call was not named: $ERR"
  pass "an open mate call past the summary's bound is still checked"
}

test_an_open_call_is_not_dropped_for_a_landed_pull_request() {
  local home data url=https://github.com/example/sample/pull/7
  home=$(new_home open-landed)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  jq --arg url "$url" '.captains_call[0].pr_url = $url
    | .landed = [{id:"earlier-work", repo:"sample", what:"shipped", owner:"crew", pr_url:$url}]' \
    "$data" > "$data.new" && mv "$data.new" "$data"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = call-one ] || fail "an open call was dropped for a landed PR: $ERR"
  pass "an open call stays on the board although its pull request landed"
}

test_a_merge_card_follows_its_pull_request_state() {
  local home data
  home=$(new_home pr-state)
  data="$home/payload.json"
  printf 'MERGED\n' > "$home/lavish-state/pr-27"
  printf 'CLOSED\n' > "$home/lavish-state/pr-28"
  printf 'fail\n' > "$home/lavish-state/pr-29"
  printf 'hang\n' > "$home/lavish-state/pr-30"
  write_cards "$data" "$(merge_card merged 27)" "$(merge_card closed 28)" \
    "$(merge_card unread 29)" "$(merge_card stuck 30)" "$(merge_card open 31)"

  must_build "$home" "$data" --asked
  # Not a stopwatch on the whole build, which a busy machine stretches: the hung
  # read finishes only if the build waited for it.
  assert_absent "$home/lavish-state/pr-30-hang-finished" "the build waited for a hung pull request read"
  [ "$(board_keys "$home")" = "merge.unread merge.stuck merge.open" ] \
    || fail "the cards do not follow their pull requests: $(board_keys "$home") $ERR"
  assert_contains "$ERR" "coverage-unknown: merge.unread" "a failed read was not named: $ERR"
  assert_contains "$ERR" "coverage-unknown: merge.stuck" "a hung read was not named: $ERR"
  assert_not_contains "$ERR" "coverage-unknown: merge.open" "a read card was named unknown: $ERR"

  # A dropped merge card no longer covers its task's open call.
  hold "$home" merged
  build "$home" "$data"
  [ "$RC" -eq 1 ] || fail "a call whose only card was dropped did not stop the build ($RC): $OUT"
  assert_contains "$ERR" "missing-card: main/merged" "the uncovered call was not named: $ERR"
  pass "a merge card follows its pull request state and keeps it when unread"
}

test_an_id_closed_in_one_home_belongs_to_the_open_one() {
  local home data mate
  home=$(new_home closed-twin)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  in_home "$home" fm-tasks-axi.sh add review-scope "Old work" --repo sample >/dev/null
  in_home "$home" fm-tasks-axi.sh "done" review-scope >/dev/null
  hold "$mate" review-scope
  ledger "$mate"
  write_cards "$data" "$(card review-scope)"

  must_build "$home" "$data" --asked
  [ "$(card_field "$home" review-scope .owner)" = '"harbor"' ] \
    || fail "the open home does not own the card: $(board_keys "$home") $ERR"

  printf 'on\n' > "$home/config/board-mate-answers"
  capture_answer "$home" lavish-000000000000eeee review-scope
  [ "$(records "$mate" review-scope)" = 1 ] \
    || fail "the answer did not reach the open call: $(cat "$home/lavish-000000000000eeee.out")"
  pass "an id closed in one home and open in another belongs to the open one"
}

test_a_call_closed_in_a_mate_home_is_dropped() {
  local home data mate
  home=$(new_home closed-in-mate)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  hold "$home" main-call
  hold "$mate" mate-done
  hold "$mate" mate-open
  in_home "$mate" fm-tasks-axi.sh "done" mate-done >/dev/null
  ledger "$mate"
  write_cards "$data" "$(card main-call)" "$(card mate-done)" "$(card mate-open)"
  jq '.captains_call[].owner = "composer-guess"' "$data" > "$data.new" && mv "$data.new" "$data"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "main-call mate-open" ] \
    || fail "a call closed in its own home kept its card: $(board_keys "$home") $ERR"
  assert_contains "$ERR" "dropped-landed-card: mate-done (no longer an open captain call)" "the drop was not named: $ERR"
  [ "$(card_field "$home" main-call .owner)" = '"main"' ] || fail "the main card has the wrong owner"
  [ "$(card_field "$home" mate-open .owner)" = '"harbor"' ] || fail "the mate card has the wrong owner"
  pass "a call closed in a mate home is dropped and each card names its owner"
}

credential_card() {  # <task-id>
  card "$1" | jq -c '.type = "credential"'
}

test_a_credential_card_is_dropped_only_when_its_task_is_done() {
  local home data mate
  home=$(new_home credential)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  hold "$home" main-done
  hold "$home" main-archived
  hold "$mate" mate-done
  in_home "$home" fm-tasks-axi.sh "done" main-archived >/dev/null
  awk 'index($0, "main-archived") && /^- / { skip = 1; print > archive; next }
    skip && /^  / { print > archive; next } { skip = 0; print > live }' \
    archive="$home/data/done-archive.md" live="$home/backlog.new" "$home/data/backlog.md"
  mv "$home/backlog.new" "$home/data/backlog.md"
  in_home "$home" fm-tasks-axi.sh "done" main-done >/dev/null
  in_home "$mate" fm-tasks-axi.sh "done" mate-done >/dev/null
  in_home "$home" fm-tasks-axi.sh add main-unheld "Log in" --repo sample >/dev/null
  in_home "$mate" fm-tasks-axi.sh add mate-unheld "Log in too" --repo sample >/dev/null
  ledger "$mate"
  write_cards "$data" "$(credential_card main-done)" "$(credential_card main-archived)" \
    "$(credential_card mate-done)" "$(credential_card main-unheld)" \
    "$(credential_card mate-unheld)" "$(credential_card nowhere)"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "main-unheld mate-unheld nowhere" ] \
    || fail "a credential card does not follow its task: $(board_keys "$home") $ERR"
  pass "a credential card is dropped only when its task is done in its home"
}

test_a_done_twin_takes_no_card_from_unfinished_work() {
  local home data harbor quay id
  home=$(new_home done-twin)
  data="$home/payload.json"
  harbor=$(new_mate "$home" harbor)
  quay=$(new_mate "$home" quay)
  for id in docs-update log-in; do
    in_home "$home" fm-tasks-axi.sh add "$id" "Old work" --repo sample >/dev/null
    in_home "$home" fm-tasks-axi.sh "done" "$id" >/dev/null
  done
  in_home "$quay" fm-tasks-axi.sh add api-key "Old work" --repo sample >/dev/null
  in_home "$quay" fm-tasks-axi.sh "done" api-key >/dev/null
  for id in docs-update log-in api-key; do
    in_home "$harbor" fm-tasks-axi.sh add "$id" "New work" --repo sample >/dev/null
    in_home "$harbor" fm-tasks-axi.sh start "$id" >/dev/null || fail "could not start $id"
  done
  ledger "$harbor"
  ledger "$quay"
  printf 'fail\n' > "$home/lavish-state/pr-40"
  write_cards "$data" "$(merge_card docs-update 40)" "$(credential_card log-in)" \
    "$(credential_card api-key)"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "merge.docs-update log-in api-key" ] \
    || fail "a finished same-named task dropped a live card: $(board_keys "$home") $ERR"
  pass "a finished task takes no card from unfinished work with the same id"
}

# A copy of bin/ whose task probe gets no answer from the home named harbor.
silent_harbor_board() {  # <name>
  local dir="$TMP_ROOT/$1-root" file
  mkdir -p "$dir/bin"
  for file in "$ROOT"/bin/*; do ln -s "$file" "$dir/bin/"; done
  rm "$dir/bin/fm-captain-hold.sh"
  cat > "$dir/bin/fm-captain-hold.sh" <<SH
#!/usr/bin/env bash
case "\${1-} \${FM_HOME-}" in "open "*-mate-harbor) exit 2 ;; esac
exec "$ROOT/bin/fm-captain-hold.sh" "\$@"
SH
  chmod +x "$dir/bin/fm-captain-hold.sh"
  printf '%s\n' "$dir/bin/fm-bearings-board.sh"
}

test_a_done_twin_takes_no_card_when_a_mate_gives_no_answer() {
  local home data mate id BOARD
  home=$(new_home silent-twin)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  cat > "$home/brief.json" <<'JSON'
{"question":"Old main question?","why_it_matters":"w","background":"b",
 "options":[{"value":"yes","label":"Yes","consequence":"c"},{"value":"no","label":"No","consequence":"d"}],
 "recommend_value":"no","recommend_reason":"r"}
JSON
  hold "$home" twin-call --brief-file "$home/brief.json"
  in_home "$home" fm-tasks-axi.sh "done" twin-call >/dev/null
  for id in docs-update api-key; do
    in_home "$home" fm-tasks-axi.sh add "$id" "Old work" --repo sample >/dev/null
    in_home "$home" fm-tasks-axi.sh "done" "$id" >/dev/null
    in_home "$mate" fm-tasks-axi.sh add "$id" "New work" --repo sample >/dev/null
    in_home "$mate" fm-tasks-axi.sh start "$id" >/dev/null || fail "could not start $id"
  done
  hold "$mate" twin-call
  ledger "$mate"
  printf 'fail\n' > "$home/lavish-state/pr-40"
  write_cards "$data" "$(merge_card docs-update 40)" "$(credential_card api-key)" \
    "$(card twin-call | jq -c '.recommend_value = "yes"')"
  BOARD=$(silent_harbor_board silent-twin)
  export FM_BEARINGS_BOARD_TEMPLATE="$ROOT/.agents/skills/bearings/assets/board-template.html"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "merge.docs-update api-key twin-call" ] \
    || fail "a finished same-named task dropped a card: $(board_keys "$home") $ERR"
  [ "$(card_field "$home" twin-call '[.owner, .brief, .recommend_value]')" = '[null,null,"yes"]' ] \
    || fail "an unknown owner took the main write-up: $(card_field "$home" twin-call .) $ERR"
  unset FM_BEARINGS_BOARD_TEMPLATE
  pass "a finished task takes no card when a mate gives no answer"
}

test_a_mate_card_keeps_its_own_write_up() {
  local home data mate
  home=$(new_home mate-brief)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  cat > "$home/brief.json" <<'JSON'
{"question":"Old main question?","why_it_matters":"w","background":"b",
 "options":[{"value":"yes","label":"Yes","consequence":"c"},{"value":"no","label":"No","consequence":"d"}],
 "recommend_value":"no","recommend_reason":"r"}
JSON
  hold "$home" twin-call --brief-file "$home/brief.json"
  in_home "$home" fm-tasks-axi.sh "done" twin-call >/dev/null
  hold "$mate" twin-call
  ledger "$mate"
  write_cards "$data" "$(card twin-call | jq -c '.recommend_value = "yes"')"

  must_build "$home" "$data" --asked
  [ "$(card_field "$home" twin-call '[.owner, .brief, .recommend_value]')" = '["harbor",null,"yes"]' ] \
    || fail "the main write-up reached a mate's card: $(card_field "$home" twin-call .) $ERR"
  pass "a mate's card does not take the main home's write-up"
}

test_a_card_no_home_has_takes_the_main_write_up() {
  local home data
  home=$(new_home unowned-brief)
  data="$home/payload.json"
  mkdir -p "$home/data/captain-briefs"
  cat > "$home/data/captain-briefs/stray-call.json" <<'JSON'
{"question":"Stored question?","why_it_matters":"w","background":"b",
 "options":[{"value":"yes","label":"Yes","consequence":"c"},{"value":"no","label":"No","consequence":"d"}],
 "recommend_value":"yes","recommend_reason":"r"}
JSON
  write_cards "$data" "$(card stray-call | jq -c '.recommend_value = "no"')"
  build "$home" "$data" --asked
  [ "$RC" -eq 1 ] || fail "a pick differing from the stored write-up was built ($RC): $OUT $ERR"
  assert_contains "$ERR" "card stray-call has recommend_value no but its write-up recommends yes" \
    "the refusal did not name both picks: $ERR"

  write_cards "$data" "$(card stray-call | jq -c '.recommend_value = "yes"')"
  must_build "$home" "$data" --asked
  [ "$(card_field "$home" stray-call '[.owner, .brief.question]')" = '[null,"Stored question?"]' ] \
    || fail "the stored write-up was lost: $(card_field "$home" stray-call .) $ERR"
  pass "a card no home has still takes the main write-up"
}

test_a_merge_card_for_a_merged_pull_request_is_dropped() {
  local home data mate i
  home=$(new_home merged)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  in_home "$home" fm-tasks-axi.sh add main-ship "Ship it" --repo sample >/dev/null
  in_home "$home" fm-tasks-axi.sh "done" main-ship --pr https://github.com/example/sample/pull/27 >/dev/null
  in_home "$mate" fm-tasks-axi.sh add mate-ship "Ship it too" --repo sample >/dev/null
  in_home "$mate" fm-tasks-axi.sh "done" mate-ship --pr https://github.com/example/sample/pull/28 >/dev/null
  ledger "$mate"
  for i in 27 28 99; do printf 'fail\n' > "$home/lavish-state/pr-$i"; done
  write_cards "$data" "$(merge_card other-task 27)" "$(merge_card mate-ship 99)" \
    "$(merge_card third-task 28)" "$(merge_card still-open 30)"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "merge.still-open" ] \
    || fail "a merge card stayed for merged work: $(board_keys "$home") $ERR"
  assert_contains "$ERR" "dropped-landed-card: merge.other-task" "the merged drop was not named: $ERR"
  pass "a merge card for a merged pull request is dropped in every home"
}

test_a_merge_card_ignores_the_same_id_landed_elsewhere() {
  local home data mate id url=https://github.com/example/sample/pull/43
  home=$(new_home merge-twin)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  for id in docs-update docs-notes; do
    in_home "$home" fm-tasks-axi.sh add "$id" "Main work" --repo sample >/dev/null
    in_home "$mate" fm-tasks-axi.sh add "$id" "Mate work" --repo sample >/dev/null
    in_home "$mate" fm-tasks-axi.sh "done" "$id" >/dev/null
  done
  in_home "$home" fm-tasks-axi.sh add follow-up "Follow up" --repo sample >/dev/null
  in_home "$home" fm-tasks-axi.sh "done" follow-up --pr "$url" >/dev/null
  ledger "$mate"
  printf 'fail\n' > "$home/lavish-state/pr-41"
  write_cards "$data" "$(merge_card docs-update 40)" "$(merge_card docs-notes 41)" \
    "$(merge_card follow-up 43)"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "merge.docs-update merge.docs-notes merge.follow-up" ] \
    || fail "a merge card was dropped for another home's task or with an open pull request: $(board_keys "$home") $ERR"
  pass "a merge card stays for a same-named task landed elsewhere or an open pull request"
}

# A copy of bin/ whose full fleet snapshot fails, as it does when a part of it
# that the board does not need cannot be read.
broken_snapshot_board() {  # <name>
  local dir="$TMP_ROOT/$1-root" file
  mkdir -p "$dir/bin"
  for file in "$ROOT"/bin/*; do ln -s "$file" "$dir/bin/"; done
  rm "$dir/bin/fm-fleet-snapshot.sh"
  cat > "$dir/bin/fm-fleet-snapshot.sh" <<SH
#!/usr/bin/env bash
[ "\${1-}" != --json ] || exit 1
exec "$ROOT/bin/fm-fleet-snapshot.sh" "\$@"
SH
  chmod +x "$dir/bin/fm-fleet-snapshot.sh"
  printf '%s\n' "$dir/bin/fm-bearings-board.sh"
}

test_a_failed_snapshot_still_checks_this_home() {
  local home data mate page BOARD
  home=$(new_home no-snapshot)
  data="$home/payload.json"
  page=$(board_page "$home")
  mate=$(new_mate "$home" harbor)
  cat > "$home/brief.json" <<'JSON'
{"question":"Main question?","why_it_matters":"w","background":"b",
 "options":[{"value":"yes","label":"Yes","consequence":"c"},{"value":"no","label":"No","consequence":"d"}],
 "recommend_value":"yes","recommend_reason":"r"}
JSON
  hold "$home" main-call --brief-file "$home/brief.json"
  hold "$mate" mate-call
  cp "$home/data/captain-briefs/main-call.json" "$home/data/captain-briefs/mate-call.json"
  write_cards "$data" "$(card main-call | jq -c '.recommend_value = "yes"')" "$(card mate-call)"
  BOARD=$(broken_snapshot_board no-snapshot)
  export FM_BEARINGS_BOARD_TEMPLATE="$ROOT/.agents/skills/bearings/assets/board-template.html"

  must_build "$home" "$data" --asked
  assert_contains "$ERR" "coverage-unknown: fleet snapshot unavailable" "the failed snapshot was not named: $ERR"
  [ "$(card_field "$home" main-call '[.owner, .brief.question]')" = '["main","Main question?"]' ] \
    || fail "the main card lost its owner or write-up: $(card_field "$home" main-call .) $ERR"
  [ "$(card_field "$home" mate-call '[.owner, .brief]')" = '[null,null]' ] \
    || fail "a card with an unknown owner took the main write-up: $(card_field "$home" mate-call .)"
  cp "$page" "$home/before.html"

  write_cards "$data" "$(card mate-call)"
  build "$home" "$data"
  [ "$RC" -eq 1 ] || fail "an open main call without a card was published ($RC): $OUT $ERR"
  assert_contains "$ERR" "missing-card: main/main-call" "the missing card was not named: $ERR"
  cmp -s "$home/before.html" "$page" || fail "a refused build still changed the page"

  chmod 000 "$home/data/backlog.md"
  build "$home" "$data"
  chmod 600 "$home/data/backlog.md"
  [ "$RC" -eq 1 ] || fail "a build that could not read this home's list was published ($RC): $OUT $ERR"
  cmp -s "$home/before.html" "$page" || fail "an unread home list still changed the page"
  unset FM_BEARINGS_BOARD_TEMPLATE
  pass "a failed fleet snapshot still checks this home's calls"
}

test_a_call_set_aside_to_a_date_waits_for_it() {
  local home data mate
  home=$(new_home parked)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  hold "$home" main-parked --until 2026-12-25
  hold "$mate" mate-parked --until 2026-12-25
  ledger "$mate"
  write_cards "$data" "$(card main-parked)" "$(card mate-parked)"

  must_build "$home" "$data" --asked
  [ -z "$(board_keys "$home")" ] || fail "a call set aside to Friday is still on the board: $(board_keys "$home")"
  assert_contains "$ERR" "dropped-landed-card: main-parked (set aside until 2026-12-25)" "the date was not named: $ERR"

  FM_SNAPSHOT_NOW=2026-12-26T03:00:00Z
  ledger "$mate"
  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "main-parked mate-parked" ] \
    || fail "a call did not come back after its date: $(board_keys "$home") $ERR"
  FM_SNAPSHOT_NOW=2026-12-22T03:00:00Z
  pass "a call set aside to a date stays off the board until then"
}

test_an_open_call_without_a_card_stops_the_build() {
  local home data mate page
  home=$(new_home missing)
  data="$home/payload.json"
  page=$(board_page "$home")
  mate=$(new_mate "$home" harbor)
  hold "$home" main-call
  in_home "$home" fm-tasks-axi.sh add blocker "Do first" --repo sample >/dev/null
  hold "$home" main-blocked
  in_home "$home" fm-tasks-axi.sh block main-blocked --by blocker >/dev/null
  ledger "$mate"
  write_cards "$data" "$(card main-call)"
  must_build "$home" "$data" --asked
  cp "$page" "$home/before.html"

  hold "$mate" mate-call
  ledger "$mate"
  build "$home" "$data"
  [ "$RC" -eq 1 ] || fail "an open mate call without a card did not stop the build ($RC): $OUT"
  assert_contains "$ERR" "missing-card: harbor/mate-call" "the missing card was not named: $ERR"
  assert_not_contains "$ERR" "missing-card: main/main-blocked" "a blocked call was reported missing: $ERR"
  assert_not_contains "$ERR" "$PAGE_ROW" "the page's own row was reported missing: $ERR"
  cmp -s "$home/before.html" "$page" || fail "a refused build still changed the page"

  write_cards "$data"
  build "$home" "$data"
  assert_contains "$ERR" "missing-card: main/main-call" "a missing main card was not named: $ERR"
  pass "an open call without a card stops the build before the page"
}

test_a_home_that_cannot_be_read_keeps_its_cards() {
  local home data mate
  home=$(new_home unreadable)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  rm "$mate/data/backlog.md"
  write_cards "$data" "$(card mate-unknown)"

  must_build "$home" "$data" --asked
  [ "$(board_keys "$home")" = "mate-unknown" ] || fail "a card was hidden on doubt: $ERR"
  assert_contains "$ERR" "coverage-unknown: harbor" "the unreadable home was not named: $ERR"
  pass "an unreadable mate home keeps its cards and is named"
}

test_one_id_open_in_two_homes_is_refused() {
  local home data mate
  home=$(new_home twice)
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  hold "$home" same-call
  hold "$mate" same-call
  ledger "$mate"
  write_cards "$data" "$(card same-call)"

  build "$home" "$data" --asked
  [ "$RC" -ne 0 ] || fail "one id open in two homes was accepted"
  assert_contains "$ERR" "same-call" "the refusal did not name the task: $ERR"
  assert_contains "$ERR" "main" "the refusal did not name the first home: $ERR"
  assert_contains "$ERR" "harbor" "the refusal did not name the second home: $ERR"
  assert_absent "$(board_page "$home")" "a refused build still wrote the page"
  pass "one id open in two homes is refused and names both"
}

# --- Slice 3: an answer for a mate's call reaches that mate ---

# Capture one board answer for <key> through a source bound to the main intake.
capture_answer() {  # <home> <source-id> <key> [selection]
  local home=$1 sid=$2 stub="$1/$2.sh" pick=${4:-yes}
  cat > "$stub" <<SH
#!/usr/bin/env bash
cat <<'OUT'
session:
  status: feedback
  session_ended: false
prompts[1]{tag,text,prompt}:
  "choice","$pick","Context data: {\"schema\":\"fm-bearings-answer.v1\",\"question\":\"$3\",\"selection\":\"$pick\",\"note\":\"\"}"
OUT
SH
  chmod +x "$stub"
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  run_procevent "$home" register lavish "$sid" -- "$stub" >/dev/null || fail "could not register $sid"
  in_home "$home" fm-captain-hold.sh bind "$sid" >/dev/null || fail "could not bind $sid"
  run_procevent "$home" start "$sid" >"$home/$sid.out" 2>&1 || fail "$sid did not run: $(cat "$home/$sid.out")"
  run_procevent "$home" retire "$sid" >/dev/null 2>&1 || true
}

records() {  # <home> <task-id>
  in_home "$1" fm-tasks-axi.sh show "$2" --full | grep -o 'Resolution recorded by' | wc -l | tr -d ' '
}

test_an_answer_reaches_the_owning_mate() {
  local home mate
  home=$(new_home mate-answer)
  mate=$(new_mate "$home" harbor)
  hold "$mate" mate-call
  cp "$mate/data/backlog.md" "$home/mate.before"
  cp "$home/data/backlog.md" "$home/main.before"

  capture_answer "$home" lavish-000000000000aaaa mate-call
  cmp -s "$home/mate.before" "$mate/data/backlog.md" || fail "with the switch off the mate task changed"
  cmp -s "$home/main.before" "$home/data/backlog.md" || fail "with the switch off the main list changed"

  printf 'on\n' > "$home/config/board-mate-answers"
  capture_answer "$home" lavish-000000000000bbbb mate-call
  [ "$(records "$mate" mate-call)" = 1 ] \
    || fail "the answer did not reach the mate: $(cat "$home/lavish-000000000000bbbb.out")"
  assert_contains "$(in_home "$mate" fm-tasks-axi.sh show mate-call --full)" "state: done" "the mate call stayed open"
  cmp -s "$home/main.before" "$home/data/backlog.md" || fail "the main list changed"

  capture_answer "$home" lavish-000000000000cccc mate-call
  [ "$(records "$mate" mate-call)" = 1 ] || fail "the same answer was recorded twice"
  pass "a board answer for a mate's call reaches that mate once, only when switched on"
}

test_an_id_open_in_two_mates_is_applied_to_neither() {
  local home first second
  home=$(new_home two-mates)
  first=$(new_mate "$home" harbor)
  second=$(new_mate "$home" lantern)
  hold "$first" shared-call
  hold "$second" shared-call
  printf 'on\n' > "$home/config/board-mate-answers"

  capture_answer "$home" lavish-000000000000dddd shared-call
  [ "$(records "$first" shared-call)" = 0 ] || fail "an ambiguous answer was applied to the first mate"
  [ "$(records "$second" shared-call)" = 0 ] || fail "an ambiguous answer was applied to the second mate"
  pass "an id open in two mate homes is applied to neither"
}

test_an_intake_that_dies_is_not_reported_as_fed() {
  local home
  home=$(new_home intake-dies)
  printf 'on\n' > "$home/config/board-mate-answers"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/tasks-axi"
  chmod +x "$home/fakebin/tasks-axi"

  capture_answer "$home" lavish-000000000000ffff call-one
  assert_not_contains "$(cat "$home/lavish-000000000000ffff.out")" "answers-fed:" \
    "an intake that never finished was reported as fed"
  pass "an intake that dies early is not reported as fed"
}

# --- Slice 5: a reconcile choice is stored where the call lives and shows on its card ---

export FM_CAPTAIN_HOLD_NOW=2026-12-22T03:05:00Z
RECHECK_LINE='{"k":"re-check","v":"under way since 22 Dec 10:05 VN"}'

# Choose Reconcile for <key> on the open board page and let the page's own
# listener capture it; returns once the capture is announced.
choose_reconcile() {  # <home> <key>
  local home=$1 sid wakes seen deadline
  sid=$(run_lavish_source_id "$home" "$(board_page "$home")") || fail "the board has no source id"
  wakes=$(grep -c "$sid" "$home/state/.wake-queue" 2>/dev/null || true)
  cat > "$home/lavish-state/poll-result" <<OUT
session:
  status: feedback
  session_ended: false
prompts[1]{tag,text,prompt}:
  "choice","reconcile","Context data: {\\"schema\\":\\"fm-bearings-answer.v1\\",\\"question\\":\\"$2\\",\\"selection\\":\\"reconcile\\",\\"note\\":\\"the path is up now\\"}"
OUT
  : > "$home/lavish-state/poll-trigger"
  deadline=$((SECONDS + 120))
  while :; do
    seen=$(grep -c "$sid" "$home/state/.wake-queue" 2>/dev/null || true)
    [ "${seen:-0}" -le "${wakes:-0}" ] || break
    [ "$SECONDS" -lt "$deadline" ] || fail "the reconcile choice was never captured and announced"
    sleep 0.2
  done
}

# The page is refreshed after the announcement, so wait for the card to change.
await_recheck() {  # <home> <key>
  local deadline=$((SECONDS + 90))
  until card_lines "$1" "$2" | grep -Fxq "$RECHECK_LINE"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

card_lines() {  # <home> <key>
  render "$1" | jq -c --arg key "$2" '.cards[] | select(.key == $key) | .lines[]'
}

requests() {  # <home>
  in_home "$1" fm-captain-hold.sh reconcile list
}

mate_board() {  # <name> -> sets home, mate, data
  home=$(new_home "$1")
  data="$home/payload.json"
  mate=$(new_mate "$home" harbor)
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$home" > "$mate/.fm-secondmate-parent"
  hold "$mate" mate-call
  ledger "$mate"
  write_cards "$data" "$(card mate-call)"
}

# A remote second mate whose registered home path happens to hold the call.
as_remote() {  # <home>
  sed 's/(home: /(host: far; root: \/srv\/fm; home: /' "$1/data/secondmates.md" > "$1/routes.new"
  mv "$1/routes.new" "$1/data/secondmates.md"
}

test_a_remote_mate_reconcile_is_only_announced() {
  local home mate data
  mate_board remote-recheck
  printf 'on\n' > "$home/config/board-mate-answers"
  as_remote "$home"
  capture_answer "$home" lavish-000000000000acac mate-call reconcile
  assert_contains "$(requests "$mate")" "reconcile-requests: 0" "a remote mate's call stored a request"
  assert_not_contains "$(cat "$home/lavish-000000000000acac.out")" "reconciles-fed:" "a refused request was reported as fed"
  pass "a reconcile for a remote mate's call is only announced"
}

test_a_reconcile_for_a_mate_call_is_stored_in_its_home() {
  local home mate data
  mate_board mate-recheck
  printf 'on\n' > "$home/config/board-mate-answers"
  must_build "$home" "$data" --asked
  [ -z "$(card_lines "$home" mate-call | grep re-check)" ] || fail "a fresh card already shows a re-check"

  choose_reconcile "$home" mate-call
  await_recheck "$home" mate-call \
    || fail "the card never showed the re-check: $(card_lines "$home" mate-call); mate: $(requests "$mate")"
  assert_contains "$(requests "$mate")" "mate-call	requested=2026-12-22T03:05:00Z" "the mate home stored no request"
  assert_contains "$(requests "$mate")" "captain note: the path is up now" "his note was lost"
  assert_contains "$(requests "$home")" "reconcile-requests: 0" "the main home stored a request for a mate's call"
  [ "$(records "$mate" mate-call)" = 0 ] || fail "a reconcile was recorded as his answer"
  in_home "$mate" fm-captain-hold.sh open mate-call || fail "a reconcile closed the call"

  printf 'The path was checked again.\n' > "$home/note.md"
  in_home "$mate" fm-captain-hold.sh reconcile note mate-call --note-file "$home/note.md" >/dev/null \
    || fail "the owning home could not note the request"
  assert_contains "$(requests "$mate")" "reconcile-requests: 0" "the note left the request pending"
  must_build "$home" "$data"
  [ -z "$(card_lines "$home" mate-call | grep re-check)" ] || fail "the line stayed after the re-check ended"

  choose_reconcile "$home" mate-call
  await_recheck "$home" mate-call || fail "the second re-check did not show"
  printf 'The path is up.\n' > "$home/evidence.md"
  in_home "$mate" fm-captain-hold.sh reconcile close mate-call --evidence-file "$home/evidence.md" >/dev/null \
    || fail "the owning home could not close the request"
  assert_contains "$(in_home "$mate" fm-tasks-axi.sh show mate-call --full)" "state: done" "the moot call stayed open"
  pass "a reconcile for a mate's call is stored in its home and shows on its card"
}

test_a_mate_reconcile_with_the_switch_off_is_only_announced() {
  local home mate data
  mate_board mate-recheck-off
  must_build "$home" "$data" --asked
  choose_reconcile "$home" mate-call
  sleep 1
  assert_contains "$(requests "$mate")" "reconcile-requests: 0" "a request was stored with the switch off"
  assert_contains "$(requests "$home")" "reconcile-requests: 0" "the main home stored a request"
  [ -z "$(card_lines "$home" mate-call | grep re-check)" ] || fail "the card claims a re-check"
  pass "with the switch off a mate's reconcile is only announced"
}

test_a_reconcile_for_a_main_call_shows_on_its_card() {
  local home data
  home=$(new_home main-recheck)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  choose_reconcile "$home" call-one
  await_recheck "$home" call-one || fail "the main card never showed the re-check"
  pass "a reconcile for a main call shows on its card"
}

test_a_reconcile_open_in_two_mates_is_stored_in_neither() {
  local home first second
  home=$(new_home two-mates-recheck)
  first=$(new_mate "$home" harbor)
  second=$(new_mate "$home" lantern)
  hold "$first" shared-call
  hold "$second" shared-call
  printf 'on\n' > "$home/config/board-mate-answers"
  capture_answer "$home" lavish-000000000000abab shared-call reconcile
  assert_contains "$(requests "$first")" "reconcile-requests: 0" "the first mate stored an ambiguous request"
  assert_contains "$(requests "$second")" "reconcile-requests: 0" "the second mate stored an ambiguous request"
  assert_not_contains "$(cat "$home/lavish-000000000000abab.out")" "reconciles-fed:" "a refused request was reported as fed"
  pass "a reconcile open in two mate homes is stored in neither"
}

# The next build that reaches its publish step, the automatic refresh included,
# first runs <home>/overtake.sh: the injected page's perl step is that point.
overtake_next_publish() {  # <home>
  cat > "$1/fakebin/perl" <<SH
#!/usr/bin/env bash
if [ -n "\${BOARD_JSON:-}" ] && mv "$1/overtake.sh" "$1/overtaking.sh" 2>/dev/null; then
  bash "$1/overtaking.sh" > "$1/overtake.log" 2>&1
  printf '%s\n' "\$?" > "$1/overtaken"
fi
exec "$(command -v perl)" "\$@"
SH
  chmod +x "$1/fakebin/perl"
}

polls() {  # <home>
  grep -c '^poll ' "$1/lavish-state/calls" || true
}

# The listener polls again only once the capture's refresh has returned.
await_next_poll() {  # <home> <count>
  local deadline=$((SECONDS + 90))
  until [ "$(polls "$1")" -gt "$2" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the listener never polled again"
    sleep 0.2
  done
}

stored_reply() {  # <home> <task-id>
  mkdir -p "$1/state/board-replies"
  printf '{"at":"2026-12-22T02:00:00Z","text":"for %s"}\n' "$2" > "$1/state/board-replies/$2.jsonl"
}

test_a_refresh_never_replaces_a_newer_page() {
  local home data deadline
  home=$(new_home overtaken-refresh)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  write_cards "$home/newer.json" "$(card call-one)" "$(card call-two)"
  overtake_next_publish "$home"
  cat > "$home/overtake.sh" <<SH
set -e
"$ROOT/bin/fm-captain-hold.sh" hold call-two --title 'Choose call-two' --reason 'Which way?' --repo sample
"$BOARD" build "$home/newer.json"
mkdir -p "$home/state/board-replies"
printf '{"at":"2026-12-22T02:00:00Z","text":"for call-two"}\\n' > "$home/state/board-replies/call-two.jsonl"
grep -c '^poll ' "$home/lavish-state/calls" > "$home/polls-at-publish"
SH

  choose_reconcile "$home" call-one
  deadline=$((SECONDS + 90))
  until [ -s "$home/overtaken" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "no refresh reached its publish step"
    sleep 0.2
  done
  [ "$(cat "$home/overtaken")" = 0 ] || fail "the newer build failed: $(cat "$home/overtake.log")"
  await_next_poll "$home" "$(cat "$home/polls-at-publish")"

  [ "$(board_keys "$home")" = "call-one call-two" ] \
    || fail "the refresh replaced the newer page: $(board_keys "$home")"
  [ -f "$home/state/board-replies/call-two.jsonl" ] || fail "the refresh removed a newer card's reply"
  must_build "$home" "$home/newer.json"
  [ "$(card_field "$home" call-two '.replies | length')" = 1 ] || fail "the newer card lost its reply"
  pass "a refresh overtaken by a newer build publishes nothing"
}

test_a_refresh_shows_the_recheck_beside_a_newer_call() {
  local home data
  home=$(new_home refresh-new-call)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked
  hold "$home" call-two
  stored_reply "$home" call-two

  choose_reconcile "$home" call-one
  await_recheck "$home" call-one || fail "a newer call kept the re-check off the page"
  [ "$(board_keys "$home")" = call-one ] || fail "the refresh changed the cards: $(board_keys "$home")"

  build "$home" "$data"
  [ "$RC" -ne 0 ] || fail "a composed build published without a card for an open call"
  assert_contains "$ERR" "missing-card: main/call-two" "the refusal did not name the call"
  write_cards "$data" "$(card call-one)" "$(card call-two)"
  must_build "$home" "$data"
  [ "$(card_field "$home" call-two '.replies | length')" = 1 ] || fail "the newer call lost its reply"
  pass "a refresh shows the re-check while a newer call waits for its card"
}

# --- Slice 4: an answer from firstmate shows on its card ---

reply() {  # <home> <text> <args...>
  local home=$1 sid
  printf '%s' "$2" > "$home/reply.md"
  shift 2
  sid=$(run_lavish_source_id "$home" "$(board_page "$home")")
  mkdir -p "$home/state/procevent-inbox"
  printf 'fixture\n' > "$home/state/procevent-inbox/$sid.1.result"
  printf 'lavish\n' > "$home/state/procevent-inbox/$sid.1.adapter"
  chmod 0600 "$home/state/procevent-inbox/$sid.1.result" "$home/state/procevent-inbox/$sid.1.adapter"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    LAVISH_FAKE_STATE="$home/lavish-state" LAVISH_FAKE_VERSION=0.1.90 \
    "$ROOT/bin/fm-procevent-lavish.sh" reply "$(board_page "$home")" \
    --agent-reply-file "$home/reply.md" --for-result "$sid" 1 "$@"
}

test_a_reply_shows_on_its_card() {
  local home data out text
  home=$(new_home reply)
  data="$home/payload.json"
  hold "$home" call-one
  hold "$home" call-two
  write_cards "$data" "$(card call-one)" "$(card call-two)"
  jq '.captains_call[1].replies = [{at:"2026-12-01T00:00:00Z",text:"composer invention"}]' \
    "$data" > "$data.new" && mv "$data.new" "$data"
  must_build "$home" "$data" --asked
  [ "$(card_field "$home" call-two .replies)" = null ] || fail "a composed reply reached the page"

  text='It is <img src=x onerror=alert(1)> **safe**: see https://example.com/why'
  FM_SNAPSHOT_NOW=2026-12-18T02:00:00Z
  out=$(reply "$home" "$text" --card call-one 2>&1) || fail "the reply was refused: $out"
  FM_SNAPSHOT_NOW=2026-12-22T03:00:00Z
  grep -q '^reply ' "$home/lavish-state/calls" || fail "the side box post was dropped"

  must_build "$home" "$data"
  [ "$(card_field "$home" call-one '.replies | length')" = 1 ] || fail "the card carries no reply"
  [ "$(card_field "$home" call-two .replies)" = null ] || fail "the reply reached another card"
  out=$(render "$home")
  printf '%s' "$out" | jq -e --arg text "$text" '.cards[0].replies
      == [{label:"answer from firstmate · 18 Dec 09:00 VN", text:$text}]
    and .cards[1].replies == [] and (.links | index("https://example.com/why")) != null' >/dev/null \
    || fail "the card does not draw the answer as text: $out"
  pass "an answer from firstmate shows on its card with the VN time"
}

test_a_failed_post_stores_nothing() {
  local home data out
  home=$(new_home reply-failed)
  data="$home/payload.json"
  hold "$home" call-one
  write_cards "$data" "$(card call-one)"
  must_build "$home" "$data" --asked

  if out=$(LAVISH_FAKE_REPLY_RC=1 reply "$home" 'never sent' --card call-one 2>&1); then
    fail "a refused post was reported as sent: $out"
  fi
  must_build "$home" "$data"
  [ "$(card_field "$home" call-one .replies)" = null ] || fail "a refused post still shows on the card"
  pass "a failed post stores nothing"
}

test_a_reply_leaves_with_its_card() {
  local home data out
  home=$(new_home reply-gone)
  data="$home/payload.json"
  hold "$home" call-one
  hold "$home" call-two
  write_cards "$data" "$(card call-one)" "$(card call-two)"
  must_build "$home" "$data" --asked
  out=$(reply "$home" 'for the first card' --card call-one 2>&1) || fail "the reply was refused: $out"

  hold "$home" call-one --until 2026-12-25
  must_build "$home" "$data"
  [ "$(board_keys "$home")" = call-two ] || fail "the set-aside card stayed: $(board_keys "$home")"
  hold "$home" call-one
  must_build "$home" "$data"
  [ "$(card_field "$home" call-one .replies)" = null ] || fail "a removed card's reply came back"
  pass "a reply is removed with its card"
}

test_a_plain_rebuild_never_reopens_an_ended_page
test_asking_for_the_page_reopens_it
test_rebuilds_keep_one_pinned_row
test_a_failing_or_hung_tailscale_leaves_the_local_link
test_one_build_reads_tailscale_once_for_cards_and_row
test_a_row_whose_pin_failed_is_reused
test_an_archived_row_does_not_stick
test_a_row_he_closed_stays_closed_until_he_asks
test_a_parked_page_row_keeps_its_date
test_a_plain_rebuild_of_an_open_page_only_writes_the_file
test_a_rebuild_keeps_an_unqueued_pick
test_a_long_mate_queue_hides_no_open_call
test_an_open_call_is_not_dropped_for_a_landed_pull_request
test_a_merge_card_follows_its_pull_request_state
test_an_id_closed_in_one_home_belongs_to_the_open_one
test_a_call_closed_in_a_mate_home_is_dropped
test_a_credential_card_is_dropped_only_when_its_task_is_done
test_a_done_twin_takes_no_card_from_unfinished_work
test_a_done_twin_takes_no_card_when_a_mate_gives_no_answer
test_a_mate_card_keeps_its_own_write_up
test_a_card_no_home_has_takes_the_main_write_up
test_a_merge_card_for_a_merged_pull_request_is_dropped
test_a_merge_card_ignores_the_same_id_landed_elsewhere
test_a_failed_snapshot_still_checks_this_home
test_a_call_set_aside_to_a_date_waits_for_it
test_an_open_call_without_a_card_stops_the_build
test_a_home_that_cannot_be_read_keeps_its_cards
test_one_id_open_in_two_homes_is_refused
test_an_answer_reaches_the_owning_mate
test_an_id_open_in_two_mates_is_applied_to_neither
test_an_intake_that_dies_is_not_reported_as_fed
test_a_reconcile_for_a_mate_call_is_stored_in_its_home
test_a_mate_reconcile_with_the_switch_off_is_only_announced
test_a_reconcile_for_a_main_call_shows_on_its_card
test_a_reconcile_open_in_two_mates_is_stored_in_neither
test_a_remote_mate_reconcile_is_only_announced
test_a_refresh_never_replaces_a_newer_page
test_a_refresh_shows_the_recheck_beside_a_newer_call
test_a_reply_shows_on_its_card
test_a_failed_post_stores_nothing
test_a_reply_leaves_with_its_card
