#!/usr/bin/env bash
# Behavior tests for the open-task count: fm-fleet-snapshot.sh --open-tasks
# counts every home's own task list, and the bearings board shows that count and
# nothing the composer typed. Homes and lavish-axi are fixtures, and the date is
# frozen.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$ROOT/tests/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-open-task-count)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

# shellcheck source=tests/bearings-board-helpers.sh
# shellcheck disable=SC1091
. "$ROOT/tests/bearings-board-helpers.sh"

export FM_SNAPSHOT_NOW=2026-12-22T03:00:00Z
unset FM_SNAPSHOT_NOW_EPOCH

new_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/config" "$home/projects"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

register() {  # <home> <id> <mate-home>
  printf -- '- %s - fixture domain (home: %s; scope: fixture work; projects: sample; added 2026-12-01)\n' \
    "$2" "$3" >> "$1/data/secondmates.md"
}

new_mate() {  # <home> <id>
  local mate="$1-mate-$2"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  ln -s "$ROOT/bin" "$mate/bin"
  : > "$mate/AGENTS.md"
  printf '%s\n' "$2" > "$mate/.fm-secondmate-home"
  register "$1" "$2" "$mate"
  printf '%s\n' "$mate"
}

row() {  # <id> [metadata]
  printf -- '- [ ] %s - Task %s %s (repo: sample)\n' "$1" "$1" "${2-}"
}

queued_rows() {  # <prefix> <count>
  local i=1
  while [ "$i" -le "$2" ]; do row "$1-$i"; i=$((i + 1)); done
}

# Main home: 2 being built, 5 ready, 3 waiting, 2 behind, 12 open in all.
seed_main() {  # <home>
  {
    printf '## In flight\n\n'
    row built-1
    row built-2
    printf '\n## Queued\n\n'
    row ready-plain
    row ready-after-done 'blocked-by: finished-here'
    row ready-after-archived 'blocked-by: finished-long-ago'
    row ready-date-arrived '(hold: wait for the date) (hold-kind: future) (hold-until: 2026-12-22)'
    row ready-both-finished 'blocked-by: finished-here blocked-by: finished-long-ago'
    row wait-captain '(hold: which way) (hold-kind: captain)'
    row wait-person '(hold: vendor reply) (hold-kind: external)'
    row wait-date '(hold: after the window) (hold-kind: future) (hold-until: 2027-01-05)'
    row behind-open 'blocked-by: ready-plain'
    row behind-missing 'blocked-by: never-recorded'
    printf '\n## Done\n\n- [x] finished-here - Task finished (repo: sample) (done 2026-12-20)\n'
  } > "$1/data/backlog.md"
  printf '## Archived 2026-12-01\n- [x] finished-long-ago - Old task (repo: sample) (done 2026-11-01)\n' \
    > "$1/data/done-archive.md"
}

count() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --open-tasks
}

split_of() {  # <json> <jq-object>
  printf '%s' "$1" | jq -c "$2 | [.total, .being_built, .ready, .waiting, .behind]"
}

test_the_count_covers_every_open_task_of_every_home() {
  local home mate out
  home=$(new_home every-home)
  seed_main "$home"
  mate=$(new_mate "$home" long-list)
  { printf '## In flight\n\n'; row mate-built; printf '\n## Queued\n\n'; queued_rows mate 25; printf '\n## Done\n'; } \
    > "$mate/data/backlog.md"
  out=$(count "$home") || fail "the count failed"
  [ "$(split_of "$out" '.')" = '[38,3,30,3,2]' ] || fail "wrong totals: $out"
  [ "$(split_of "$out" '.homes[] | select(.id == "main")')" = '[12,2,5,3,2]' ] || fail "wrong main split: $out"
  [ "$(split_of "$out" '.homes[] | select(.id == "long-list")')" = '[26,1,25,0,0]' ] \
    || fail "a second mate's list was cut: $out"
  printf '%s' "$out" | jq -e '(.homes[] | select(.id == "main") | .queued | sort)
    == ["behind-missing","behind-open","ready-after-archived","ready-after-done","ready-both-finished",
        "ready-date-arrived","ready-plain","wait-captain","wait-date","wait-person"]' >/dev/null \
    || fail "wrong queued tasks: $out"
  printf '%s' "$out" | jq -e '.schema == "fm-open-tasks.v1" and .unread == []' >/dev/null \
    || fail "unexpected shape: $out"
  pass "the count covers every open task of every home, split by what holds it"
}

test_a_home_that_cannot_be_read_is_named() {
  local home out mate
  home=$(new_home unread)
  seed_main "$home"
  register "$home" gone-mate "$TMP_ROOT/no-such-home"
  mate=$(new_mate "$home" no-list)
  register "$home" far-mate /srv/far-mate
  sed -i.bak 's|^- far-mate - fixture domain (home:|- far-mate - fixture domain (host: far; root: /srv/fm; home:|' \
    "$home/data/secondmates.md"
  out=$(count "$home") || fail "the count failed"
  printf '%s' "$out" | jq -e '([.unread[].id] | sort) == ["far-mate","gone-mate","no-list"]
    and ([.homes[].id] == ["main"]) and .total == 12' >/dev/null \
    || fail "an unreadable home was counted or not named: $out (mate $mate)"
  pass "a home that cannot be read is named instead of counted as zero"
}

# Build from a payload whose composer typed its own queued count, with one card
# for <call-task> and <charted-ids> listed in Charted Next.
build_board() {  # <home> <call-task> <charted-ids-json>
  local data="$1/payload.json"
  write_valid_payload "$data"
  jq --arg call "$2" --argjson charted "$3" '
    .captains_call = [{key:$call, type:"decision", repo:"sample", title:"Which way",
      today:"a", after:"b", options:[{value:"yes",label:"Yes"}]}]
    | .charted = [$charted[] | {id:., repo:"sample", title:., reason:"", dispatchable:false}]
    | .charted_more = 987654 | .open_tasks = {total:5}' "$data" > "$data.new"
  mv "$data.new" "$data"
  run_board "$1" build "$data" --asked >/dev/null 2>"$1/build.err" \
    || fail "the board did not build: $(cat "$1/build.err")"
  node "$HARNESS" "$1/.lavish/bearings-board.html" || fail "the board could not be rendered"
}

# A listed row and a card take their queued task out of "more queued"; a row from
# a home that is not counted takes nothing out.
test_the_board_shows_its_own_count() {
  local home mate out
  home=$(new_home board)
  seed_main "$home"
  mate=$(new_mate "$home" long-list)
  { printf '## Queued\n\n'; queued_rows mate 25; } > "$mate/data/backlog.md"
  register "$home" gone-mate "$TMP_ROOT/no-such-home"
  out=$(build_board "$home" wait-captain '["ready-plain","far-queued","far-gated"]') || exit 1
  printf '%s' "$out" | jq -e '
    .error == ""
    and ([.stats[] | select(.label == "open tasks")]
      == [{n:37, label:"open tasks",
           split:["2 being built","30 ready","3 waiting on a person or a date","2 behind another task","not counted: gone-mate"]}])
    and (.more == ["+33 more queued - ask firstmate for the full chart"])
    and (.charted_sub == "showing 3 of 36")
  ' >/dev/null || fail "the board did not show its own count: $out"
  assert_grep 'uncounted: gone-mate' "$home/build.err" "the build did not name the uncounted home"
  assert_no_grep '987654' "$home/.lavish/bearings-board.html" "the composer's number reached the page"
  pass "the board shows its own count, whatever the composer typed"
}

test_a_held_in_flight_task_is_not_more_queued() {
  local home out
  home=$(new_home held-in-flight)
  { printf '## In flight\n\n'; row held-built '(hold: which way) (hold-kind: captain)'; printf '\n## Queued\n\n## Done\n'; } \
    > "$home/data/backlog.md"
  out=$(build_board "$home" held-built '[]') || exit 1
  printf '%s' "$out" | jq -e '
    .error == "" and .more == [] and .charted_sub == "" and .empty == ["Nothing is queued."]
  ' >/dev/null || fail "an In flight task was counted as queued: $out"
  pass "a held In flight task is never counted as more queued"
}

test_a_shown_id_takes_out_one_queued_task() {
  local home mate out
  home=$(new_home shared-id)
  { printf '## Queued\n\n'; row which-way '(hold: which way) (hold-kind: captain)'; row upstream-sync; } \
    > "$home/data/backlog.md"
  mate=$(new_mate "$home" twin)
  { printf '## Queued\n\n'; row upstream-sync; } > "$mate/data/backlog.md"
  out=$(build_board "$home" which-way '["upstream-sync"]') || exit 1
  printf '%s' "$out" | jq -e '
    .error == "" and .more == ["+1 more queued - ask firstmate for the full chart"]
    and .charted_sub == "showing 1 of 2"
  ' >/dev/null || fail "one listed row took out two queued tasks: $out"
  pass "a shown id takes out one queued task, not its namesake in another home"
}

test_an_uncounted_home_keeps_the_board_from_saying_nothing_is_queued() {
  local home out
  home=$(new_home nothing-listed)
  { printf '## In flight\n\n'; row held-built '(hold: which way) (hold-kind: captain)'; } > "$home/data/backlog.md"
  register "$home" gone-mate "$TMP_ROOT/no-such-home"
  out=$(build_board "$home" held-built '[]') || exit 1
  printf '%s' "$out" | jq -e '.error == "" and .empty == ["No queued work is listed."]' >/dev/null \
    || fail "the board claimed an empty queue it could not see: $out"
  pass "an uncounted home keeps the board from saying nothing is queued"
}

test_the_count_covers_every_open_task_of_every_home
test_a_home_that_cannot_be_read_is_named
test_the_board_shows_its_own_count
test_a_held_in_flight_task_is_not_more_queued
test_a_shown_id_takes_out_one_queued_task
test_an_uncounted_home_keeps_the_board_from_saying_nothing_is_queued
