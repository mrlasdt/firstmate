#!/usr/bin/env bash
# tests/fm-shared-backlog.test.sh - the shared task store: one backlog for the
# primary home and every local secondmate, filtered by owner, serialized by one
# lock, and merged into place by bin/fm-backlog-merge.sh.
#
# Every case runs against temporary homes through the shipped executables; no
# real home, network, or wall clock is involved (the merge backup stamp is
# pinned).
set -u

# shellcheck source=tests/secondmate-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found (the shared store drives the real binary)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-shared-backlog)
FAKEBIN=$(make_fake_tmux "$TMP_ROOT/default-fake")
export PATH="$FAKEBIN:$PATH"
export FM_FAKE_TMUX_LOG="$TMP_ROOT/default-tmux.log"
export FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/default-fake/pane.txt"
export FM_FAKE_TMUX_WINDOW='firstmate:fm-none'
export FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_SEND_RETRIES=1
unset FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_HOME

SCAFFOLD='## In flight

## Queued

## Done
'

mk_primary() {  # <name> -> echoes the home
  local home="$TMP_ROOT/$1"
  mark_firstmate_home "$home"
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '%s' "$SCAFFOLD" > "$home/data/backlog.md"
  : > "$home/data/secondmates.md"
  printf '%s\n' "$home"
}

# mk_mate <primary> <name> <id> [local|remote|legacy|broken]
mk_mate() {
  local primary=$1 name=$2 id=$3 kind=${4:-local} home
  home="$TMP_ROOT/$name"
  seed_secondmate_home_marker "$home" "$id"
  mkdir -p "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '%s' "$SCAFFOLD" > "$home/data/backlog.md"
  case "$kind" in
    local) printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$primary" > "$home/.fm-secondmate-parent" ;;
    remote) printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=box\n' > "$home/.fm-secondmate-parent" ;;
    broken) printf 'schema=nonsense\n' > "$home/.fm-secondmate-parent" ;;
    legacy) ;;
  esac
  printf -- '- %s - %s work (home: %s; scope: %s work; projects: alpha; added 2026-07-09)\n' \
    "$id" "$id" "$home" "$id" >> "$primary/data/secondmates.md"
  printf '%s\n' "$home"
}

# tx <home> <fm-tasks-axi args...>
tx() {
  local home=$1
  shift
  (cd "$home" && FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$@")
}

add_task() {  # <home> <id> <title>
  tx "$1" add "$2" "$3" --kind ship --repo alpha >/dev/null 2>&1
}

owner_line() {  # <primary> <id>
  awk -F '\t' -v id="$2" '$1 == id { print $2 }' "$1/data/backlog-owners.tsv" 2>/dev/null
}

ids_in() {  # <backlog file>
  bash -c '. "$1"; fm_shared_backlog_row_ids "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$1" | LC_ALL=C sort
}

test_local_mate_resolves_to_the_primary_list() {
  local primary mate out
  primary=$(mk_primary map-main)
  mate=$(mk_mate "$primary" map-mate mapmate)
  out=$(bash -c '. "$1"; fm_shared_backlog_map "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$mate/data") \
    || fail "a local mate did not resolve"
  assert_equals "$primary/data" "$out" "a local mate must map to its primary's data directory"
  out=$(bash -c '. "$1"; fm_shared_backlog_map "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$primary/data") \
    || fail "the primary did not resolve"
  assert_equals "$primary/data" "$out" "the primary must map to itself"
  pass "a local secondmate resolves to its primary home's data"
}

test_remote_legacy_and_broken_records() {
  local primary remote legacy broken out rc
  primary=$(mk_primary kinds-main)
  remote=$(mk_mate "$primary" kinds-remote rem remote)
  legacy=$(mk_mate "$primary" kinds-legacy leg legacy)
  broken=$(mk_mate "$primary" kinds-broken brk broken)
  out=$(bash -c '. "$1"; fm_shared_backlog_map "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$remote/data")
  assert_equals "$remote/data" "$out" "a remote-route mate keeps its own list"
  out=$(bash -c '. "$1"; fm_shared_backlog_map "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$legacy/data")
  assert_equals "$legacy/data" "$out" "a legacy mate without a parent record keeps its own list"
  rc=0
  out=$(bash -c '. "$1"; fm_shared_backlog_map "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$broken/data" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable parent record silently forked the list: $out"
  rc=0
  out=$(tx "$broken" add nope "Nope" --kind ship --repo alpha 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a write through an unreadable parent record succeeded"
  assert_equals "" "$(ids_in "$broken/data/backlog.md")" "the broken home's own list gained a task"
  assert_equals "" "$(ids_in "$primary/data/backlog.md")" "the primary list gained a task through a broken record"
  pass "remote and legacy mates keep their own list and a broken record refuses instead of forking"
}

test_owner_is_recorded_and_filters_reads() {
  local primary mate other out
  primary=$(mk_primary owner-main)
  mate=$(mk_mate "$primary" owner-mate alpha1)
  other=$(mk_mate "$primary" owner-other beta1)
  add_task "$primary" main-task "Main task" || fail "main add failed"
  add_task "$mate" alpha-task "Alpha task" || fail "mate add failed"
  add_task "$other" beta-task "Beta task" || fail "other mate add failed"
  assert_equals "alpha1" "$(owner_line "$primary" alpha-task)" "the adding mate was not recorded as owner"
  assert_equals "beta1" "$(owner_line "$primary" beta-task)" "the second mate was not recorded as owner"
  assert_equals "" "$(owner_line "$primary" main-task)" "a main task carries a stray owner line"
  assert_equals "alpha-task
beta-task
main-task" "$(ids_in "$primary/data/backlog.md")" "the shared file does not hold every task once"
  assert_equals "" "$(ids_in "$mate/data/backlog.md" | head -1)" "a mate's own file gained a row instead of the shared list"
  out=$(tx "$mate" list 2>&1) || fail "mate list failed: $out"
  assert_contains "$out" alpha-task "the mate does not see its own task"
  assert_not_contains "$out" main-task "the mate sees a main task"
  assert_not_contains "$out" beta-task "the mate sees another mate's task"
  out=$(tx "$primary" list 2>&1) || fail "main list failed: $out"
  assert_contains "$out" alpha-task "main does not see the mate's task"
  assert_contains "$out" beta-task "main does not see the other mate's task"
  assert_contains "$out" main-task "main does not see its own task"
  pass "add records the owner and a mate lists only its own tasks while main sees all"
}

test_foreign_writes_are_refused() {
  local primary mate out rc before after
  primary=$(mk_primary refuse-main)
  mate=$(mk_mate "$primary" refuse-mate alpha1)
  add_task "$primary" main-task "Main task" || fail "main add failed"
  add_task "$mate" alpha-task "Alpha task" || fail "mate add failed"
  before=$(cat "$primary/data/backlog.md")
  for cmd in "show main-task" "start main-task" "done main-task" "update main-task --title Hijack" "hold main-task --reason x"; do
    rc=0
    # shellcheck disable=SC2086
    out=$(tx "$mate" $cmd 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "the mate ran '$cmd' on a main task: $out"
  done
  after=$(cat "$primary/data/backlog.md")
  assert_equals "$before" "$after" "a refused foreign write changed the shared list"
  tx "$mate" update alpha-task --title "Alpha renamed" >/dev/null 2>&1 || fail "the mate cannot update its own task"
  assert_contains "$(tx "$primary" show alpha-task 2>&1)" "Alpha renamed" "the mate's own update did not land"
  tx "$primary" update alpha-task --title "Main may edit" >/dev/null 2>&1 || fail "main cannot edit a mate task"
  rc=0
  out=$(tx "$mate" render 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "render ran in a mate home against the shared file: $out"
  pass "a mate's write on a task it does not own is refused and main may change any task"
}

test_mate_sees_its_foreign_blockers_read_only() {
  local primary mate out rc before cmd
  primary=$(mk_primary blockview-main)
  mate=$(mk_mate "$primary" blockview-mate bv1)
  add_task "$primary" deep-blk "Deep blocker" || fail "main add failed"
  tx "$primary" add near-blk "Near blocker" --kind ship --repo alpha --blocked-by deep-blk >/dev/null 2>&1 || fail "main blocked add failed"
  add_task "$primary" unrelated "Unrelated main work" || fail "main add failed"
  tx "$mate" add mate-dep "Mate dependent" --kind ship --repo alpha --blocked-by near-blk >/dev/null 2>&1 || fail "mate blocked add failed"
  add_task "$mate" mate-free "Mate free work" || fail "mate add failed"
  out=$(tx "$mate" ready 2>&1) || fail "the mate cannot list ready work: $out"
  assert_contains "$out" mate-free "the mate's unblocked task is not ready"
  assert_not_contains "$out" mate-dep "the mate's blocked task reads as ready"
  out=$(tx "$mate" list 2>&1) || fail "the mate cannot list: $out"
  assert_contains "$out" near-blk "the mate cannot see the task blocking its work"
  assert_contains "$out" deep-blk "the mate cannot see the blocker's own blocker"
  assert_not_contains "$out" unrelated "the mate sees main work that blocks nothing of its own"
  tx "$mate" show near-blk >/dev/null 2>&1 || fail "the mate cannot show the task blocking its work"
  before=$(cat "$primary/data/backlog.md")
  for cmd in "start near-blk" "update near-blk --title Hijack" "done deep-blk"; do
    rc=0
    # shellcheck disable=SC2086
    out=$(tx "$mate" $cmd 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "the mate ran '$cmd' on a blocker it does not own: $out"
  done
  assert_equals "$before" "$(cat "$primary/data/backlog.md")" "a refused write on a visible blocker changed the shared list"
  pass "a mate sees the foreign tasks its work is blocked by, read-only, and blocked work is not ready"
}

test_minted_add_is_owned_under_its_real_id() {
  local primary mate out minted
  primary=$(mk_primary mint-main)
  mate=$(mk_mate "$primary" mint-mate mint1)
  out=$(tx "$mate" add "Quick note here" --mint 2>&1) || fail "the mate's minted add failed: $out"
  minted=$(ids_in "$primary/data/backlog.md")
  [ -n "$minted" ] || fail "the minted add left no row in the shared list: $out"
  assert_equals "mint1" "$(owner_line "$primary" "$minted")" "the minted id is not owned by the adding mate"
  assert_equals "" "$(owner_line "$primary" "Quick note here")" "an owner line is keyed by the title"
  assert_contains "$(tx "$mate" list 2>&1)" "$minted" "the mate does not see the task it minted"
  tx "$mate" update "$minted" --title "Renamed note" >/dev/null 2>&1 || fail "the mate cannot update the task it minted"
  out=$(tx "$primary" add "Main note" --mint 2>&1) || fail "the primary's minted add failed: $out"
  assert_equals "mint1" "$(cut -f2 "$primary/data/backlog-owners.tsv" | LC_ALL=C sort -u)" "the primary's minted add recorded an owner other than main"
  pass "an add records its owner under the id it really created, minted or given"
}

test_every_moved_id_is_checked_and_whole_list_verbs_are_refused() {
  local primary mate out rc dest before
  primary=$(mk_primary mv-main)
  mate=$(mk_mate "$primary" mv-mate mv1)
  dest="$TMP_ROOT/mv-dest/backlog.md"
  mkdir -p "${dest%/*}"
  printf '%s' "$SCAFFOLD" > "$dest"
  add_task "$primary" main-task "Main task" || fail "main add failed"
  add_task "$mate" alpha-task "Alpha task" || fail "mate add failed"
  add_task "$mate" beta-task "Beta task" || fail "mate add failed"
  before=$(cat "$primary/data/backlog.md")
  rc=0
  out=$(tx "$mate" mv alpha-task main-task --to "$dest" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the mate moved a main task by naming it second: $out"
  assert_equals "$before" "$(cat "$primary/data/backlog.md")" "a refused move changed the shared list"
  assert_equals "" "$(ids_in "$dest")" "a refused move reached the destination"
  rc=0
  out=$(tx "$mate" public-followup list 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a whole-list verb ran in a mate home: $out"
  out=$(tx "$primary" mv alpha-task beta-task --to "$dest" 2>&1) || fail "the primary could not move two mate tasks: $out"
  assert_equals "alpha-task
beta-task" "$(ids_in "$dest")" "the primary's move did not land both tasks"
  assert_equals "" "$(owner_line "$primary" alpha-task)$(owner_line "$primary" beta-task)" "a moved task kept its owner line"
  pass "a mate move checks every id it names, whole-list verbs are refused, and a move clears every moved owner"
}

# lib_call <function> <data-dir> [args...]: runs one backlog library function in a
# fresh shell, printing the recorded error when it fails.
lib_call() {
  # shellcheck disable=SC2016
  bash -c '. "$1/bin/fm-tasks-axi-lib.sh"; . "$1/bin/fm-backlog-transition-lib.sh"; shift
    FM_BACKLOG_TRANSITION_ERROR=
    "$@"; rc=$?
    [ "$rc" -eq 0 ] || printf "%s\n" "$FM_BACKLOG_TRANSITION_ERROR" >&2
    exit "$rc"' _ "$ROOT" "$@"
}

test_untrusted_parent_or_backend_refuses_every_backlog_path() {
  local primary mate broken shim log real out rc fn call
  primary=$(mk_primary trust-main)
  mate=$(mk_mate "$primary" trust-mate tr1)
  broken=$(mk_mate "$primary" trust-broken trb broken)
  for fn in fm_backlog_file fm_backlog_root fm_backlog_data_relative; do
    rc=0
    out=$(lib_call "$fn" "$broken/data" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || fail "$fn fell back to the broken home's own list: $out"
    assert_equals "" "$out" "$fn printed a path through a broken parent record"
  done
  rc=0
  out=$(tx "$broken" list 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a list through a broken parent record succeeded: $out"
  out=$(cd "$broken" && FM_HOME="$broken" "$ROOT/bin/fm-inbox.sh" status 2>&1) || true
  assert_contains "$out" "backlog unreadable: secondmate parent record" "inbox status hid a broken parent record"
  assert_not_contains "$out" "no backlog at" "inbox status called a broken parent record a missing backlog"

  add_task "$mate" own-task "Own task" || fail "mate add failed"
  printf 'backend = "beads"\n' > "$primary/.tasks.toml"
  real=$(command -v tasks-axi)
  shim="$TMP_ROOT/trust-shim"
  log="$TMP_ROOT/trust-shim.log"
  mkdir -p "$shim"
  : > "$log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$log" "$real" > "$shim/tasks-axi"
  chmod +x "$shim/tasks-axi"
  for fn in "fm_backlog_row_list" "fm_backlog_row_show own-task" "fm_backlog_mutate start own-task"; do
    read -r -a call <<< "$fn"
    rc=0
    out=$(PATH="$shim:$PATH" lib_call "${call[0]}" "$mate/data" ${call[@]+"${call[@]:1}"} 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$fn ran for a mate whose primary is not markdown: $out"
    assert_contains "$out" "markdown backlog adapter" "$fn did not name the unsupported backend"
  done
  rc=0
  out=$(PATH="$shim:$PATH" tx "$mate" list 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the wrapper listed for a mate whose primary is not markdown: $out"
  assert_not_contains "$(cat "$log")" "own-task" "tasks-axi ran on the mate's task through a non-markdown primary"
  assert_equals "" "$(grep -E '^(list|show|start)( |$)' "$log")" "tasks-axi read or wrote for a mate whose primary is not markdown"
  pass "a broken parent record and a non-markdown primary refuse every backlog read and write"
}

test_concurrent_writers_lose_nothing() {
  local primary m1 m2 m3 i pids='' p total ids dup
  primary=$(mk_primary conc-main)
  m1=$(mk_mate "$primary" conc-m1 mate1)
  m2=$(mk_mate "$primary" conc-m2 mate2)
  m3=$(mk_mate "$primary" conc-m3 mate3)
  for h in "$primary" "$m1" "$m2" "$m3"; do
    (
      i=0
      while [ "$i" -lt 6 ]; do
        i=$((i + 1))
        add_task "$h" "w-$(basename "$h")-$i" "Task $i of $(basename "$h")" || exit 1
      done
    ) &
    pids="$pids $!"
  done
  for p in $pids; do
    wait "$p" || fail "a concurrent writer failed"
  done
  ids=$(ids_in "$primary/data/backlog.md")
  total=$(printf '%s\n' "$ids" | grep -c .)
  assert_equals 24 "$total" "concurrent adds lost or duplicated tasks"
  dup=$(printf '%s\n' "$ids" | uniq -d)
  assert_equals "" "$dup" "a concurrent add duplicated an id"
  assert_equals 6 "$(grep -c 'mate2' "$primary/data/backlog-owners.tsv")" "owner lines were lost under concurrency"
  assert_equals 18 "$(wc -l < "$primary/data/backlog-owners.tsv" | tr -d ' ')" "the owners file lost or gained entries under concurrency"
  [ ! -d "$primary/data/.backlog.lock" ] || [ -z "$(ls -A "$primary/data/.backlog.lock" 2>/dev/null)" ] \
    || fail "a lock was left behind after every writer finished"
  pass "four concurrent writers serialize through one lock with no lost task or owner"
}

test_stale_lock_is_recovered() {
  local primary mate
  primary=$(mk_primary stale-main)
  mate=$(mk_mate "$primary" stale-mate sm1)
  mkdir -p "$primary/data/.backlog.lock"
  printf '99999999\n' > "$primary/data/.backlog.lock/pid"
  add_task "$mate" after-stale "After a stale lock" || fail "a dead holder's lock blocked the writer"
  assert_equals "after-stale" "$(ids_in "$primary/data/backlog.md")" "the write after a stale lock did not land"
  pass "a lock left by a dead process does not block writers"
}

# finish_task <home> <id> <title>: add, start and complete one task.
finish_task() {
  local verb='done'
  add_task "$1" "$2" "$3" || return 1
  tx "$1" start "$2" >/dev/null 2>&1 || return 1
  tx "$1" "$verb" "$2" >/dev/null 2>&1
}

test_done_pruning_is_per_owner() {
  local primary mate i
  primary=$(mk_primary prune-main)
  mate=$(mk_mate "$primary" prune-mate pm1)
  for i in 1 2 3; do
    finish_task "$primary" "m-$i" "Main $i" || fail "main task m-$i did not complete"
  done
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    finish_task "$mate" "p-$i" "Mate $i" || fail "mate task p-$i did not complete"
  done
  for i in 1 2 3; do
    grep -q "^- \[x\] m-$i " "$primary/data/backlog.md" || fail "the mate's completions pruned main's done task m-$i"
  done
  assert_equals 10 "$(grep -c '^- \[x\] p-' "$primary/data/backlog.md")" "the mate's own done_keep was not honored"
  assert_present "$primary/data/done-archive.md" "the overflow was not archived"
  grep -q 'p-1 ' "$primary/data/done-archive.md" || fail "the mate's oldest done task was not archived"
  grep -q 'm-1 ' "$primary/data/done-archive.md" && fail "main's done task was archived by the mate's overflow"
  pass "done pruning counts each owner's tasks separately"
}

test_pruning_removes_a_multi_paragraph_body_whole() {
  local primary mate body out
  primary=$(mk_primary prune-body-main)
  mate=$(mk_mate "$primary" prune-body-mate pb1)
  finish_task "$primary" main-done "Main done" || fail "main task did not complete"
  body="$TMP_ROOT/prune-body.txt"
  printf 'first paragraph of old work\n\nsecond paragraph of old work\n' > "$body"
  tx "$mate" add old-work "Old work" --kind ship --repo alpha --body-file "$body" >/dev/null 2>&1 || fail "mate add with a body failed"
  tx "$mate" start old-work >/dev/null 2>&1 || fail "mate start failed"
  tx "$mate" 'done' old-work >/dev/null 2>&1 || fail "mate done failed"
  assert_grep "second paragraph of old work" "$primary/data/backlog.md" "the fixture body lost its second paragraph"
  out=$(tx "$mate" prune --keep 0 2>&1) || fail "the mate's prune failed: $out"
  assert_not_contains "$(ids_in "$primary/data/backlog.md")" old-work "the pruned task stayed in the list"
  assert_not_contains "$(cat "$primary/data/backlog.md")" "paragraph of old work" "a paragraph of the pruned task stayed in the list"
  assert_grep "second paragraph of old work" "$primary/data/done-archive.md" "the pruned body was not archived whole"
  assert_contains "$(ids_in "$primary/data/backlog.md")" main-done "pruning the mate's task removed main's"
  pass "pruning a task removes every paragraph of its body"
}

test_captain_hold_from_a_mate_is_one_record() {
  local primary mate out
  primary=$(mk_primary hold-main)
  mate=$(mk_mate "$primary" hold-mate hm1)
  mkdir -p "$mate/state"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-captain-hold.sh" hold mate-call --title "Mate call" \
    --reason "captain must pick" --repo alpha 2>&1) || fail "the mate could not hold a decision: $out"
  assert_equals "hm1" "$(owner_line "$primary" mate-call)" "the held decision is not owned by the mate that made it"
  out=$(tx "$primary" show mate-call --full 2>&1) || fail "main cannot see the mate's decision: $out"
  assert_contains "$out" "held: yes" "main sees the decision as not held"
  printf 'Chosen: A\n' > "$TMP_ROOT/hold-answer.txt"
  (cd "$primary" && FM_HOME="$primary" "$ROOT/bin/fm-captain-hold.sh" answer mate-call --release \
    --decision-file "$TMP_ROOT/hold-answer.txt" >/dev/null 2>&1) || fail "main could not answer the mate's decision"
  out=$(tx "$mate" show mate-call --full 2>&1) || fail "the mate cannot read the answered decision"
  assert_contains "$out" "held: no" "an answer given in main did not reach the mate's view"
  pass "a decision held in a mate home and answered in main is one shared record"
}

test_session_start_reads_the_filtered_list() {
  local primary mate other out
  primary=$(mk_primary ss-main)
  mate=$(mk_mate "$primary" ss-mate ss1)
  other=$(mk_mate "$primary" ss-other ss2)
  add_task "$primary" main-only "Main only" || fail "add failed"
  add_task "$mate" mate-only "Mate only" || fail "add failed"
  add_task "$other" other-only "Other only" || fail "add failed"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-fleet-snapshot.sh" 2>&1) || true
  assert_contains "$out" mate-only "the mate's snapshot lacks its own task"
  assert_not_contains "$out" main-only "the mate's snapshot shows a main task"
  assert_not_contains "$out" other-only "the mate's snapshot shows another mate's task"
  out=$(cd "$primary" && FM_HOME="$primary" "$ROOT/bin/fm-fleet-snapshot.sh" 2>&1) || true
  assert_contains "$out" main-only "main's snapshot lacks a main task"
  assert_contains "$out" mate-only "main's snapshot lacks the mate's task"
  assert_contains "$out" other-only "main's snapshot lacks the other mate's task"
  pass "the fleet snapshot filters a mate's view and leaves main's whole"
}

test_reemit_points_each_home_at_a_backlog_it_can_read() {
  local primary mate out pointer
  primary=$(mk_primary re-main)
  mate=$(mk_mate "$primary" re-mate re1)
  add_task "$primary" main-only "Main only" || fail "add failed"
  add_task "$mate" mate-only "Mate only" || fail "add failed"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-session-start.sh" --reemit 2>&1) || true
  pointer=$(printf '%s\n' "$out" | grep 'not reprinted in a context re-emit;.*fm-tasks-axi.sh list' || true)
  assert_contains "$pointer" "run bin/fm-tasks-axi.sh list" "the mate's re-emit does not point at its owner view"
  assert_not_contains "$out" "fm-backlog-view." "the mate's re-emit points at a temporary view that session start deletes"
  out=$(cd "$primary" && FM_HOME="$primary" "$ROOT/bin/fm-session-start.sh" --reemit 2>&1) || true
  assert_contains "$out" "read $primary/data/backlog.md (or bin/fm-tasks-axi.sh list)" \
    "main's re-emit does not point at its real backlog file"
  pass "a re-emit points a shared mate at its owner view and main at its real backlog file"
}

test_handoff_to_a_shared_mate_changes_the_owner() {
  local primary mate out
  primary=$(mk_primary hand-main)
  mate=$(mk_mate "$primary" hand-mate hd1)
  add_task "$primary" routed "Routed item" || fail "add failed"
  cat > "$primary/state/hd1.meta" <<EOF
window=firstmate:fm-hd1
kind=secondmate
harness=claude
backend=tmux
home=$mate
worktree=$mate
EOF
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-hd1' \
    "$ROOT/bin/fm-backlog-handoff.sh" hd1 routed 2>&1) || fail "handoff to a shared mate failed: $out"
  assert_equals "hd1" "$(owner_line "$primary" routed)" "the handed-off task was not given to the mate"
  assert_contains "$(tx "$mate" list 2>&1)" routed "the mate cannot see the task handed to it"
  assert_equals "routed" "$(ids_in "$primary/data/backlog.md")" "the task left the shared list"
  assert_equals "" "$(ids_in "$mate/data/backlog.md" | head -1)" "the task was copied into the mate's own file"
  pass "handing a task to a shared mate changes its owner without moving a row"
}

# ---- migration ------------------------------------------------------------

test_handoff_to_a_shared_mate_moves_whole_connected_sets() {
  local primary mate out rc
  primary=$(mk_primary set-main)
  mate=$(mk_mate "$primary" set-mate st1)
  add_task "$primary" blk "Blocker" || fail "add failed"
  tx "$primary" add dep "Dependent" --kind ship --repo alpha --blocked-by blk >/dev/null 2>&1 || fail "blocked add failed"
  finish_task "$primary" old "Finished blocker" || fail "finish failed"
  tx "$primary" add after-old "After old" --kind ship --repo alpha --blocked-by old >/dev/null 2>&1 || fail "blocked add failed"
  cat > "$primary/state/st1.meta" <<EOF
window=firstmate:fm-st1
kind=secondmate
harness=claude
backend=tmux
home=$mate
worktree=$mate
EOF
  for key in dep blk; do
    rc=0
    out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-st1' \
      "$ROOT/bin/fm-backlog-handoff.sh" st1 "$key" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "handing off $key without the rest of its connected set succeeded: $out"
    assert_contains "$out" "also hand off" "the refusal does not name the rest of the set: $out"
    assert_equals "" "$(owner_line "$primary" blk)$(owner_line "$primary" dep)" "a refused handoff of $key changed an owner"
  done
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-st1' \
    "$ROOT/bin/fm-backlog-handoff.sh" st1 blk dep 2>&1) || fail "handing off the whole set failed: $out"
  assert_equals "st1" "$(owner_line "$primary" blk)" "the blocker of the set was not handed off"
  assert_equals "st1" "$(owner_line "$primary" dep)" "the dependent of the set was not handed off"
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-st1' \
    "$ROOT/bin/fm-backlog-handoff.sh" st1 after-old 2>&1) || fail "a task blocked only by Done work could not be handed off: $out"
  assert_equals "st1" "$(owner_line "$primary" after-old)" "the task blocked only by Done work was not handed off"
  pass "a handoff to a shared mate takes a whole connected set or changes nothing"
}

test_handoff_keeps_links_to_another_mates_task() {
  local primary mate beta out rc
  primary=$(mk_primary link-main)
  mate=$(mk_mate "$primary" link-mate bv1)
  beta=$(mk_mate "$primary" link-beta beta)
  add_task "$primary" m "Main blocker" || fail "add failed"
  tx "$primary" add p "Main dependent" --kind ship --repo alpha --blocked-by m >/dev/null 2>&1 || fail "blocked add failed"
  tx "$mate" add q "Mate dependent" --kind ship --repo alpha --blocked-by m >/dev/null 2>&1 || fail "mate blocked add failed"
  cat > "$primary/state/beta.meta" <<EOF
window=firstmate:fm-beta
kind=secondmate
harness=claude
backend=tmux
home=$beta
worktree=$beta
EOF
  rc=0
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-beta' \
    "$ROOT/bin/fm-backlog-handoff.sh" beta m 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "handing off m without its main dependent p succeeded: $out"
  assert_contains "$out" "also hand off: p"$'\n' "the refusal names more than the main-owned rest of the set: $out"
  assert_equals "" "$(owner_line "$primary" m)" "a refused handoff changed an owner"
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-beta' \
    "$ROOT/bin/fm-backlog-handoff.sh" beta m p 2>&1) || fail "a handoff linked to another mate's task was refused: $out"
  assert_contains "$out" "kept link: q (owner bv1) blocked-by m" "the handoff does not name the kept cross-owner link: $out"
  assert_equals "beta" "$(owner_line "$primary" m)" "m was not handed off"
  assert_equals "beta" "$(owner_line "$primary" p)" "p was not handed off"
  assert_equals "bv1" "$(owner_line "$primary" q)" "the other mate's task changed owner"
  out=$(tx "$mate" show q 2>&1) || fail "the mate cannot show its task: $out"
  assert_contains "$out" "blocked: yes" "the kept link no longer blocks the other mate's task"
  pass "a handoff keeps and names links to a task another mate owns"
}

# assert_rows_name_real_blockers <output> <where>: in a listing from the fixture
# below, main's tasks never appear as rows of their own, and each mate row names
# its real main blocker rather than itself.
assert_rows_name_real_blockers() {
  local out=$1 where=$2 pair id blocker line
  if printf '%s\n' "$out" | grep -Eq '^ +main-(fly|q|held),'; then
    fail "main's task reads as a row of its own in $where: $out"
  fi
  for pair in mate-r1:main-fly mate-r2:main-q mate-r3:main-held; do
    id=${pair%%:*}
    blocker=${pair#*:}
    line=$(printf '%s\n' "$out" | grep -E "^ +$id," | head -1)
    assert_contains "$line" "$blocker" "$id does not name its real blocker $blocker in $where"
    assert_not_contains "${line#*"$id",}" "$id" "$id reads as blocked by itself in $where"
  done
}

test_mate_reads_count_only_its_own_rows() {
  local primary mate out verb id
  primary=$(mk_primary own-main)
  mate=$(mk_mate "$primary" own-mate ow1)
  add_task "$primary" main-fly "Main in flight" || fail "add failed"
  tx "$primary" start main-fly >/dev/null 2>&1 || fail "start failed"
  add_task "$primary" main-q "Main queued" || fail "add failed"
  add_task "$primary" main-held "Main held" || fail "add failed"
  tx "$primary" hold main-held --reason "captain call" --kind captain >/dev/null 2>&1 || fail "hold failed"
  tx "$mate" add mate-r1 "Mate after flight" --kind ship --repo alpha --blocked-by main-fly >/dev/null 2>&1 || fail "mate blocked add failed"
  tx "$mate" add mate-r2 "Mate after queued" --kind ship --repo alpha --blocked-by main-q >/dev/null 2>&1 || fail "mate blocked add failed"
  tx "$mate" add mate-r3 "Mate after held" --kind ship --repo alpha --blocked-by main-held >/dev/null 2>&1 || fail "mate blocked add failed"
  add_task "$mate" mate-free "Mate free" || fail "mate add failed"
  out=$(tx "$mate" ready 2>&1) || fail "the mate's tasks-axi ready failed: $out"
  assert_contains "$out" mate-free "the mate's free task is missing from ready"
  for id in main-fly main-q main-held; do
    assert_not_contains "$out" "$id" "main's task $id reads as the mate's ready work"
  done
  out=$(tx "$mate" 2>&1) || fail "the mate's tasks-axi dashboard failed: $out"
  assert_contains "$out" mate-free "the mate's free task is missing from the dashboard"
  assert_contains "$out" "ready: 1" "the mate's dashboard does not count only its free task as ready"
  assert_rows_name_real_blockers "$out" "the mate's dashboard"
  out=$(tx "$mate" ready --include-held 2>&1)
  for id in mate-r1 mate-r2 mate-r3 main-held; do
    assert_not_contains "$out" "$id" "$id reads as the mate's ready or held work"
  done
  assert_contains "$(tx "$mate" show mate-r2 2>&1)" "blocked: yes" "the mate's task blocked by main's queued task is not blocked"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) || fail "the mate's snapshot failed"
  assert_equals '["blocked_by","blocked_by_ids","unresolved_blocker_ids"]' \
    "$(printf '%s' "$out" | jq -c '[paths(strings | select(. == "main-fly" or . == "main-q" or . == "main-held")) | map(strings) | last] | unique')" \
    "the mate's snapshot names main's tasks other than as its own tasks' blockers"
  assert_equals "[]" "$(printf '%s' "$out" | jq -c '.main_inventory.orphan_in_flight')" \
    "the mate's snapshot reports main's in-flight task as an orphan"
  assert_equals '["main-fly","main-q","main-held"]' "$(printf '%s' "$out" | jq -c '[.backlog.records[] | select(.id | test("^mate-r[0-9]$")) | .unresolved_blocker_ids[]]')" \
    "the mate's snapshot does not read its tasks as blocked by main's open tasks"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-session-start.sh" 2>&1) || true
  assert_contains "$out" mate-free "the mate's digest lacks its own task"
  assert_rows_name_real_blockers "$out" "the mate's digest"
  assert_not_contains "$(printf '%s\n' "$out" | sed -n '/^ready queued/,/^(shown/p')" mate-r2 "the mate's digest lists its blocked task as ready"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-inbox.sh" status 2>&1) || true
  assert_not_contains "$out" main-fly "the mate's inbox status lists main's in-flight task"
  out=$(bash -c '. "$1/bin/fm-tasks-axi-lib.sh"; . "$1/bin/fm-backlog-transition-lib.sh"
    fm_backlog_row_probe "$2" main-q; printf "%s\n" "$FM_BACKLOG_ROW_RESULT"
    fm_backlog_row_probe "$2" mate-r2; printf "%s|%s\n" "$FM_BACKLOG_ROW_RESULT" "$FM_BACKLOG_ROW_STATE"' _ "$ROOT" "$mate/data" 2>&1)
  assert_equals "not_found"$'\n'"found|queued no yes" "$out" "the dispatch probe reports main's task as the mate's or loses the mate's blocked state"
  pass "a mate's ready, digest, snapshot, inbox, and dispatch reads count only its own rows"
}

test_mate_home_records_skip_foreign_blockers() {
  local primary mate out
  primary=$(mk_primary rec-main)
  mate=$(mk_mate "$primary" rec-mate rc1)
  add_task "$primary" main-fly "Main in flight" || fail "add failed"
  tx "$primary" start main-fly >/dev/null 2>&1 || fail "start failed"
  add_task "$primary" main-held "Main held" || fail "add failed"
  tx "$primary" hold main-held --reason "main call" --kind captain >/dev/null 2>&1 || fail "hold failed"
  tx "$mate" add mate-after "Mate after main" --kind ship --repo alpha --blocked-by main-fly --blocked-by main-held >/dev/null 2>&1 || fail "mate blocked add failed"
  add_task "$mate" mate-fly "Mate in flight" || fail "mate add failed"
  tx "$mate" start mate-fly >/dev/null 2>&1 || fail "mate start failed"
  add_task "$mate" mate-held "Mate held" || fail "mate add failed"
  tx "$mate" hold mate-held --reason "mate call" --kind captain >/dev/null 2>&1 || fail "mate hold failed"
  : > "$mate/config/record-hygiene"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-session-start.sh" 2>&1) || true
  assert_contains "$out" "RECORD_HYGIENE: In-flight backlog row without metadata: mate-fly" \
    "the mate's record-hygiene report does not check its own in-flight task"
  assert_not_contains "$out" "without metadata: main-fly" \
    "the mate's record-hygiene report calls main's in-flight blocker an orphan"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-afk-return.sh" check 2>&1) || true
  out=$(printf '%s\n' "$out" | sed -n '/^Waiting on you:/,/^Tried and failed/p')
  assert_contains "$out" mate-held "the mate's return brief does not list its own held task"
  assert_not_contains "$out" main-held "the mate's return brief lists main's held blocker as its own hold"
  pass "a mate home's record hygiene and held listing skip the other owners' blocker rows"
}

test_mate_snapshot_reads_blockers_as_main_does() {
  local primary mate out verb='done'
  primary=$(mk_primary snap-main)
  mate=$(mk_mate "$primary" snap-mate sn1)
  add_task "$primary" main-gone "Main finishing" || fail "add failed"
  tx "$primary" start main-gone >/dev/null 2>&1 || fail "start failed"
  add_task "$primary" main-open "Main open" || fail "add failed"
  tx "$mate" add mate-after-gone "Mate after the finished task" --kind ship --repo alpha --blocked-by main-gone >/dev/null 2>&1 || fail "mate blocked add failed"
  tx "$mate" hold mate-after-gone --reason "mate call" --kind captain >/dev/null 2>&1 || fail "mate hold failed"
  tx "$mate" add mate-after-open "Mate after the open task" --kind ship --repo alpha --blocked-by main-open >/dev/null 2>&1 || fail "mate blocked add failed"
  tx "$primary" "$verb" main-gone >/dev/null 2>&1 || fail "main's done failed"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) || fail "the mate's snapshot failed"
  assert_equals '[]' "$(printf '%s' "$out" | jq -c '[.backlog.records[] | select(.id == "mate-after-gone") | .unresolved_blocker_ids[]]')" \
    "the mate's snapshot still reads main's finished task as an open blocker"
  assert_equals '"live"' "$(printf '%s' "$out" | jq -c '.backlog.records[] | select(.id == "mate-after-gone") | .hold_bucket')" \
    "the mate's hold behind main's finished task does not read as a live decision"
  assert_equals '["main-open"]' "$(printf '%s' "$out" | jq -c '[.backlog.records[] | select(.id == "mate-after-open") | .unresolved_blocker_ids[]]')" \
    "the mate's snapshot does not read main's open task as an open blocker"
  assert_equals '["mate-after-gone","mate-after-open"]' "$(printf '%s' "$out" | jq -c '[.backlog.records[] | select(.structured) | .id] | sort')" \
    "the mate's snapshot lists tasks other than its own"
  pass "a mate's snapshot reads another owner's blockers as main does: finished ones clear, open ones block"
}

test_mate_manual_digest_names_real_blockers() {
  local primary mate out line
  primary=$(mk_primary man-main)
  mate=$(mk_mate "$primary" man-mate mn1)
  add_task "$primary" main-fly "Main in flight" || fail "add failed"
  tx "$primary" start main-fly >/dev/null 2>&1 || fail "start failed"
  tx "$mate" add mate-r1 "Mate after flight" --kind ship --repo alpha --blocked-by main-fly >/dev/null 2>&1 || fail "mate blocked add failed"
  printf 'manual\n' > "$mate/config/backlog-backend"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-session-start.sh" 2>&1) || true
  assert_contains "$out" "manual backend" "the mate's digest did not use the manual listing"
  line=$(printf '%s\n' "$out" | grep -E '^- \[ \] mate-r1 - ' | head -1)
  assert_contains "$line" "blocked-by: main-fly" "the mate's manual digest does not name its real blocker"
  assert_not_contains "$line" "blocked-by: mate-r1" "the mate's manual digest reads its task as blocked by itself"
  assert_not_contains "$out" "- [ ] main-fly - " "the mate's manual digest lists main's task as its own"
  pass "a mate's manual digest names each task's real blocker"
}

test_blocker_with_a_reason_still_blocks() {
  local primary mate out line rc
  primary=$(mk_primary why-main)
  mate=$(mk_mate "$primary" why-mate wy1)
  add_task "$primary" main-q "Main queued" || fail "add failed"
  add_task "$primary" main-b "Main blocker" || fail "add failed"
  tx "$primary" add main-d "Main dependent" --kind ship --repo alpha --blocked-by main-b >/dev/null 2>&1 || fail "blocked add failed"
  tx "$mate" add mate-r "Mate after main" --kind ship --repo alpha --blocked-by main-q >/dev/null 2>&1 || fail "mate blocked add failed"
  add_task "$mate" mate-free "Mate free" || fail "mate add failed"
  sed -i.bak -e 's/blocked-by: main-q/& - waits on main/' -e 's/blocked-by: main-b/& - needs the blocker/' "$primary/data/backlog.md"
  rm -f "$primary/data/backlog.md.bak"
  grep -q 'blocked-by: main-q - waits on main' "$primary/data/backlog.md" || fail "the fixture lacks the reason form"
  out=$(tx "$mate" ready 2>&1) || fail "the mate's ready failed: $out"
  assert_contains "$out" mate-free "the mate's free task is missing from ready"
  assert_not_contains "$out" mate-r "the mate's task waiting on main's open task with a reason reads as ready"
  out=$(tx "$mate" show mate-r 2>&1) || fail "the mate cannot show its task: $out"
  assert_contains "$out" "blocked: yes" "the mate's task waiting on main with a reason is not blocked"
  assert_contains "$out" "blocked_by: main-q" "the mate's task does not name its real blocker"
  out=$(tx "$mate" 2>&1) || fail "the mate's dashboard failed: $out"
  assert_contains "$out" "ready: 1" "the mate's dashboard counts its blocked task as ready"
  line=$(printf '%s\n' "$out" | grep -E '^ +mate-r,' | head -1)
  assert_contains "$line" main-q "the mate's dashboard does not name the real blocker"
  assert_not_contains "${line#*mate-r,}" mate-r "the mate's dashboard reads its task as blocked by itself"
  out=$(cd "$mate" && FM_HOME="$mate" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) || fail "the mate's snapshot failed"
  assert_equals '["main-q"]' "$(printf '%s' "$out" | jq -c '[.backlog.records[] | select(.id == "mate-r") | .unresolved_blocker_ids[]]')" \
    "the mate's snapshot does not read its task as blocked by main's open task"
  cat > "$primary/state/wy1.meta" <<EOF
window=firstmate:fm-wy1
kind=secondmate
harness=claude
backend=tmux
home=$mate
worktree=$mate
EOF
  rc=0
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_WINDOW='firstmate:fm-wy1' \
    "$ROOT/bin/fm-backlog-handoff.sh" wy1 main-b 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "handing off main-b without its dependent that names a reason succeeded: $out"
  assert_contains "$out" "also hand off: main-d" "the refusal does not name the dependent with a reason: $out"
  assert_equals "" "$(owner_line "$primary" main-b)" "a refused handoff changed an owner"
  pass "a blocked-by token followed by a reason blocks in every reader and handoff"
}

merge_run() {  # <primary> [args]
  local primary=$1
  shift
  (cd "$primary" && FM_HOME="$primary" FM_BACKLOG_MERGE_STAMP=stamp1 "$ROOT/bin/fm-backlog-merge.sh" "$@")
}

seed_merge_fixture() {  # <name> -> sets MG_PRIMARY MG_MATE_A MG_MATE_B
  MG_PRIMARY=$(mk_primary "$1-main")
  MG_MATE_A=$(mk_mate "$MG_PRIMARY" "$1-a" amate)
  MG_MATE_B=$(mk_mate "$MG_PRIMARY" "$1-b" bmate)
  # Legacy-shaped lists: the mates still hold their own files, as before migration.
  cat > "$MG_PRIMARY/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] shared-id - main version of the shared id (since 2026-11-01)
  Main body line.
- [ ] same-title - Fix the login page (since 2026-11-01)
- [ ] dup-id - identical everywhere (since 2026-11-01)
  Same body.

## Done
EOF
  cat > "$MG_MATE_A/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] shared-id - mate version of the shared id (since 2026-11-02)
  Mate body line with a write-up link data/shared-id/report.md.
- [ ] a-blocker - a blocker (since 2026-11-02)
- [ ] a-child - waits on the colliding id (since 2026-11-02) blocked-by: shared-id
- [ ] dup-id - identical everywhere (since 2026-11-01)
  Same body.
- [ ] login-fix - fix the login page (since 2026-11-02)
- [ ] mates-id - first mate version of an id only the mates use (since 2026-11-02)

## Done
- [x] a-old - finished long ago (done 2026-10-01)
EOF
  cat > "$MG_MATE_B/data/backlog.md" <<'EOF'
## In flight
- [ ] b-live - b work in flight (since 2026-11-03)

## Queued
- [ ] shared-id - second mate version of the shared id (since 2026-11-03)
- [ ] mates-id - second mate version of an id only the mates use (since 2026-11-03)
  Second mate decision: ship it behind a flag.

## Done
EOF
  printf '## Archived 2026-09-01\n- [x] a-ancient - old (done 2026-08-01)\n' > "$MG_MATE_A/data/done-archive.md"
}

test_merge_dry_run_reports_and_changes_nothing() {
  local out before
  seed_merge_fixture mg-dry
  before=$(cat "$MG_PRIMARY/data/backlog.md" "$MG_MATE_A/data/backlog.md" "$MG_MATE_B/data/backlog.md")
  out=$(merge_run "$MG_PRIMARY" 2>&1) || fail "the dry run failed: $out"
  assert_contains "$out" "dry run" "the default mode did not say it is a dry run"
  assert_contains "$out" "MAP      amate  shared-id  amate [queued] onto the record [queued] owned by main, which stays the one record" \
    "the id collision with main was not mapped onto main's record with both sections"
  assert_contains "$out" "MAP      bmate  shared-id  bmate [queued] onto the record [queued] owned by main" \
    "the second mate's collision with main was not its own mapping line"
  assert_contains "$out" "MAP      bmate  mates-id  bmate [queued] onto the record [queued] owned by amate" \
    "the id collision between mates was not mapped onto the first mate's record"
  assert_not_contains "$out" "amate-shared-id" "the dry run still plans a renamed copy"
  assert_contains "$out" "DUP      amate  dup-id" "an identical task was not reported as a duplicate"
  assert_contains "$out" "NEARDUP  amate  login-fix" "a same-title near-duplicate was not flagged"
  assert_contains "$out" "MOVE     amate  a-blocker" "a plain task was not planned as a move"
  assert_contains "$out" "MOVE     bmate  b-live" "the in-flight task was not planned as a move"
  assert_equals "$before" "$(cat "$MG_PRIMARY/data/backlog.md" "$MG_MATE_A/data/backlog.md" "$MG_MATE_B/data/backlog.md")" \
    "the dry run changed a list"
  assert_absent "$MG_PRIMARY/data/backlog-owners.tsv" "the dry run wrote owners"
  assert_absent "$MG_PRIMARY/data/backlog-merge-backup" "the dry run wrote a backup"
  out=$(merge_run "$MG_PRIMARY" --dry-run 2>&1) || fail "explicit --dry-run failed"
  pass "the dry run prints every move, collision, duplicate and near-duplicate and writes nothing"
}

test_merge_apply_keeps_every_task() {
  local out ids
  seed_merge_fixture mg-apply
  out=$(merge_run "$MG_PRIMARY" --apply 2>&1) || fail "apply failed: $out"
  ids=$(ids_in "$MG_PRIMARY/data/backlog.md" | tr '\n' ' ')
  for id in shared-id same-title dup-id a-blocker a-child login-fix mates-id a-old b-live; do
    case " $ids" in *" $id "*) ;; *) fail "task $id is missing after the merge: $ids" ;; esac
  done
  assert_equals "9" "$(ids_in "$MG_PRIMARY/data/backlog.md" | wc -l | tr -d ' ')" "the merge created or dropped a record: $ids"
  assert_equals "" "$(ids_in "$MG_PRIMARY/data/backlog.md" | uniq -d)" "the merge created a duplicate id"
  assert_equals "amate" "$(owner_line "$MG_PRIMARY" dup-id)" "a duplicate did not take the mate as owner"
  assert_equals "" "$(owner_line "$MG_PRIMARY" shared-id)" "main's mapped record lost its main ownership"
  assert_equals "amate" "$(owner_line "$MG_PRIMARY" mates-id)" "the first mate's record lost its owner when the second mapped onto it"
  assert_equals "bmate" "$(owner_line "$MG_PRIMARY" b-live)" "an in-flight task has the wrong owner"
  out=$(tx "$MG_PRIMARY" show shared-id --full 2>&1) || fail "main cannot read its mapped record: $out"
  assert_contains "$out" "main version of the shared id" "main's record is no longer the one record"
  assert_contains "$out" "Main body line." "main's task body was changed"
  assert_contains "$out" "Merge note" "the mapped record carries no dated merge note"
  assert_contains "$out" "amate (queued)" "the merge note does not name the first mate"
  assert_contains "$out" "mate version of the shared id (since 2026-11-02)" "the first mate's differing row text was lost"
  assert_contains "$out" "Mate body line with a write-up link data/shared-id/report.md." "the first mate's body or write-up link was lost"
  assert_contains "$out" "second mate version of the shared id (since 2026-11-03)" "the second mate's differing row text was lost"
  out=$(tx "$MG_MATE_A" show mates-id --full 2>&1) || fail "the first mate cannot read the record the second mapped onto: $out"
  assert_contains "$out" "Second mate decision: ship it behind a flag." "the second mate's decision text was lost in the mate-to-mate mapping"
  assert_grep "a-child - waits on the colliding id (since 2026-11-02) blocked-by: shared-id" "$MG_PRIMARY/data/backlog.md" \
    "a blocked-by link no longer names the one record of its blocker"
  assert_grep "a-ancient" "$MG_PRIMARY/data/done-archive.md" "the mate's done archive was lost"
  assert_equals "" "$(ids_in "$MG_MATE_A/data/backlog.md")" "a mate list still holds tasks after the merge"
  assert_present "$MG_PRIMARY/data/backlog-merge-backup/stamp1/amate/backlog.md" "the mate list was not backed up"
  assert_present "$MG_PRIMARY/data/backlog-merge-backup/stamp1/main/backlog.md" "the main list was not backed up"
  assert_grep "mate version of the shared id" "$MG_PRIMARY/data/backlog-merge-backup/stamp1/amate/backlog.md" \
    "the backup does not hold the original mate list"
  assert_contains "$(tx "$MG_MATE_A" list 2>&1)" a-blocker "the mate cannot see its task after the merge"
  assert_not_contains "$(tx "$MG_MATE_A" list 2>&1)" b-live "the mate sees another mate's task after the merge"
  pass "apply keeps every task, maps same-id records onto one with a merge note, preserves bodies and links, and backs up first"
}

test_merge_apply_is_idempotent() {
  local out before after
  seed_merge_fixture mg-idem
  merge_run "$MG_PRIMARY" --apply >/dev/null 2>&1 || fail "first apply failed"
  before=$(cat "$MG_PRIMARY/data/backlog.md" "$MG_PRIMARY/data/backlog-owners.tsv" "$MG_PRIMARY/data/done-archive.md")
  out=$(merge_run "$MG_PRIMARY" --apply 2>&1) || fail "second apply failed: $out"
  assert_contains "$out" "nothing to merge" "the rerun did not report nothing to do"
  after=$(cat "$MG_PRIMARY/data/backlog.md" "$MG_PRIMARY/data/backlog-owners.tsv" "$MG_PRIMARY/data/done-archive.md")
  assert_equals "$before" "$after" "the rerun changed the shared store"
  assert_absent "$MG_PRIMARY/data/backlog-merge-backup/stamp1-2" "an empty rerun wrote another backup"
  pass "a second apply finds nothing to merge and writes nothing"
}

test_merge_recovers_after_an_interrupted_apply() {
  local out before
  seed_merge_fixture mg-resume
  cp "$MG_MATE_A/data/done-archive.md" "$TMP_ROOT/mg-resume-a-archive.keep"
  merge_run "$MG_PRIMARY" --apply >/dev/null 2>&1 || fail "apply failed"
  before=$(cat "$MG_PRIMARY/data/backlog.md" "$MG_PRIMARY/data/backlog-owners.tsv" "$MG_PRIMARY/data/done-archive.md")
  # Simulate a crash after the main list, owners and main archive were written
  # but before the mate archive and lists were reset. The mate lists come back
  # in a different row and section order, so detection cannot lean on order.
  cp "$TMP_ROOT/mg-resume-a-archive.keep" "$MG_MATE_A/data/done-archive.md"
  cat > "$MG_MATE_A/data/backlog.md" <<'EOF'
## Done
- [x] a-old - finished long ago (done 2026-10-01)

## Queued
- [ ] mates-id - first mate version of an id only the mates use (since 2026-11-02)
- [ ] login-fix - fix the login page (since 2026-11-02)
- [ ] dup-id - identical everywhere (since 2026-11-01)
  Same body.
- [ ] a-child - waits on the colliding id (since 2026-11-02) blocked-by: shared-id
- [ ] a-blocker - a blocker (since 2026-11-02)
- [ ] shared-id - mate version of the shared id (since 2026-11-02)
  Mate body line with a write-up link data/shared-id/report.md.

## In flight
EOF
  cat > "$MG_MATE_B/data/backlog.md" <<'EOF'
## Queued
- [ ] mates-id - second mate version of an id only the mates use (since 2026-11-03)
  Second mate decision: ship it behind a flag.
- [ ] shared-id - second mate version of the shared id (since 2026-11-03)

## In flight
- [ ] b-live - b work in flight (since 2026-11-03)

## Done
EOF
  out=$(merge_run "$MG_PRIMARY" 2>&1) || fail "the dry run after an interruption failed: $out"
  assert_contains "$out" "ALREADY  amate  shared-id  already carried as a merge note" "a half-merged mapping was not recognised"
  assert_contains "$out" "ALREADY  bmate  shared-id  already carried as a merge note" "a second half-merged mapping was not recognised"
  assert_contains "$out" "ALREADY  bmate  mates-id  already carried as a merge note" "a half-merged mate-to-mate mapping was not recognised"
  assert_contains "$out" "ALREADY  amate  mates-id  already merged" "a moved record that gained a note was not recognised"
  assert_contains "$out" "ALREADY  amate  a-child  already merged" "a blocked task was not recognised"
  assert_contains "$out" "ALREADY  bmate  b-live" "an already merged task was not recognised"
  assert_contains "$out" "ARCHIVE  amate  its done archive is already in the main archive" "an appended archive was not recognised"
  assert_contains "$out" "summary: 0 task(s) to merge" "the rerun plans to write a task or note again"
  merge_run "$MG_PRIMARY" --apply >/dev/null 2>&1 || fail "the resume apply failed"
  assert_equals "$before" "$(cat "$MG_PRIMARY/data/backlog.md" "$MG_PRIMARY/data/backlog-owners.tsv" "$MG_PRIMARY/data/done-archive.md")" \
    "the resume changed the shared list, owners, or archive"
  assert_equals "1" "$(grep -c 'a-ancient' "$MG_PRIMARY/data/done-archive.md")" "the resume appended the mate archive twice"
  assert_equals "" "$(ids_in "$MG_MATE_A/data/backlog.md")" "the resume left tasks in the first mate list"
  assert_equals "" "$(ids_in "$MG_MATE_B/data/backlog.md")" "the resume left tasks in the second mate list"
  assert_equals "" "$(cat "$MG_MATE_A/data/done-archive.md")" "the resume left the mate archive in place"
  pass "a merge interrupted before the mate lists and archive were reset resumes without adding a task, note, or archive twice"
}

test_merge_leaves_state_conflicts_untouched() {
  local primary mate out main_before mate_rows
  primary=$(mk_primary mg-conflict-main)
  mate=$(mk_mate "$primary" mg-conflict-a cmate)
  cat > "$primary/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] live-id - main copy, queued (since 2026-11-01)
- [ ] held-id - main copy, held (since 2026-11-01) (hold: captain decision pending) (hold-kind: captain)
- [ ] mate-held - main copy, unheld (since 2026-11-01)
- [ ] done-id - main copy, still open (since 2026-11-01)
- [ ] same-id - main copy (since 2026-11-01)

## Done
EOF
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] live-id - mate copy, being worked (since 2026-11-02)
  Mate running child note.

## Queued
- [ ] held-id - mate copy, unheld (since 2026-11-02)
- [ ] mate-held - mate copy, held (since 2026-11-02) (hold: waiting on vendor) (hold-kind: external)
- [ ] same-id - mate copy (since 2026-11-02)
- [ ] mate-only - a plain mate task (since 2026-11-02)

## Done
- [x] done-id - mate copy, finished (done 2026-11-03)
EOF
  main_before=$(cat "$primary/data/backlog.md")
  out=$(merge_run "$primary" 2>&1) || fail "the dry run failed: $out"
  assert_contains "$out" "CONFLICT cmate  live-id  cmate [in flight] differs in state from the record [queued] owned by main" \
    "an in-flight mate copy of a queued id was not a conflict naming both sections"
  assert_contains "$out" "CONFLICT cmate  held-id  cmate [queued] differs in state from the record [queued, hold: captain decision pending]" \
    "a held main copy was not a conflict naming its hold"
  assert_contains "$out" "CONFLICT cmate  mate-held  cmate [queued, hold: waiting on vendor] differs in state from the record [queued]" \
    "a held mate copy was not a conflict naming its hold"
  assert_contains "$out" "CONFLICT cmate  done-id  cmate [done] differs in state from the record [queued]" \
    "a Done mate copy of an open id was not a conflict"
  assert_contains "$out" "MAP      cmate  same-id  cmate [queued] onto the record [queued] owned by main" \
    "a same-section unheld copy no longer maps"
  assert_contains "$out" "4 conflict(s) left for a human" "the summary does not count the conflicts"
  out=$(merge_run "$primary" --apply 2>&1) || fail "apply with conflicts failed: $out"
  assert_contains "$out" "4 conflicting record(s) stay in their mate lists" "apply did not say the conflicts were left"
  assert_equals "1" "$(grep -c 'Merge note' "$primary/data/backlog.md")" "a conflict gained a merge note, or the mapping lost its note"
  assert_equals "$main_before" "$(grep -v -e '^  Merge note' -e '^  |' -e '^- \[ \] mate-only ' "$primary/data/backlog.md")" \
    "apply changed a main record that was in conflict"
  assert_grep "mate copy (since 2026-11-02)" "$primary/data/backlog.md" "the mapped copy's text was not carried as a note"
  for id in live-id held-id mate-held done-id same-id; do
    assert_equals "" "$(owner_line "$primary" "$id")" "apply gave the mate the record $id"
  done
  assert_equals "cmate" "$(owner_line "$primary" mate-only)" "the plain mate task did not move"
  mate_rows=$(grep -e '^- ' -e '^  ' "$mate/data/backlog.md")
  assert_equals "- [ ] live-id - mate copy, being worked (since 2026-11-02)
  Mate running child note.
- [ ] held-id - mate copy, unheld (since 2026-11-02)
- [ ] mate-held - mate copy, held (since 2026-11-02) (hold: waiting on vendor) (hold-kind: external)
- [x] done-id - mate copy, finished (done 2026-11-03)" "$mate_rows" "the mate's conflicting records did not survive byte-exact in its own list"
  assert_grep "## In flight" "$mate/data/backlog.md" "the mate list lost its sections"
  main_before=$(cat "$primary/data/backlog.md" "$mate/data/backlog.md" "$primary/data/backlog-owners.tsv")
  out=$(merge_run "$primary" --apply 2>&1) || fail "the rerun with conflicts failed: $out"
  assert_contains "$out" "nothing to merge" "a rerun with only conflicts left wanted to write"
  assert_equals "$main_before" "$(cat "$primary/data/backlog.md" "$mate/data/backlog.md" "$primary/data/backlog-owners.tsv")" \
    "a rerun with only conflicts left changed a list"
  pass "a same-id copy in another section or under a hold is a conflict both records survive, and a same-section unheld copy still maps"
}

test_merge_apply_keeps_a_write_made_while_it_waits() {
  local tmpd holder pid rc=0 waited=0
  seed_merge_fixture mg-race
  tmpd="$TMP_ROOT/mg-race-tmp"
  mkdir -p "$tmpd"
  sleep 60 &
  holder=$!
  mkdir "$MG_PRIMARY/data/.backlog.lock"
  printf '%s\n' "$holder" > "$MG_PRIMARY/data/.backlog.lock/pid"
  (TMPDIR="$tmpd" FM_SHARED_BACKLOG_LOCK_WAIT=30 merge_run "$MG_PRIMARY" --apply > "$TMP_ROOT/mg-race.out" 2>&1) &
  pid=$!
  while [ -z "$(ls "$tmpd")" ] && [ "$waited" -lt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
  waited=0
  while ! ls "$tmpd"/*/plan.tsv >/dev/null 2>&1 && [ "$waited" -lt 20 ]; do sleep 0.1; waited=$((waited + 1)); done
  # Another home's write lands under the lock while the merge waits for it.
  { cat "$MG_PRIMARY/data/backlog.md"; printf -- '- [x] late-write - finished by another home during the merge (done 2026-11-04)\n'; } \
    > "$MG_PRIMARY/data/backlog.md.late" && mv "$MG_PRIMARY/data/backlog.md.late" "$MG_PRIMARY/data/backlog.md"
  rm -rf "$MG_PRIMARY/data/.backlog.lock"
  kill "$holder" 2>/dev/null || true
  wait "$pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "apply failed after the lock was released: $(cat "$TMP_ROOT/mg-race.out")"
  assert_grep "late-write" "$MG_PRIMARY/data/backlog.md" "apply overwrote a write another home made while the merge ran"
  assert_grep "a-blocker" "$MG_PRIMARY/data/backlog.md" "apply did not merge after waiting for the lock"
  pass "apply reads the main list only under the shared-store lock, so a concurrent write is kept"
}

test_merge_refuses_text_it_would_lose() {
  local out rc=0
  seed_merge_fixture mg-stray
  printf '\nA stray note that is not a task.\n' >> "$MG_MATE_A/data/backlog.md"
  out=$(merge_run "$MG_PRIMARY" --apply 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "apply merged a list with text that is not a task: $out"
  assert_contains "$out" "would be lost" "the refusal did not name the lost text"
  assert_absent "$MG_PRIMARY/data/backlog-owners.tsv" "a refused merge wrote owners"
  assert_absent "$MG_PRIMARY/data/backlog-merge-backup" "a refused merge wrote a backup"
  assert_not_contains "$(cat "$MG_PRIMARY/data/backlog.md")" a-blocker "a refused merge changed the main list"
  pass "apply refuses a mate list with text it would lose and writes nothing"
}

test_merge_skips_remote_and_legacy_mates() {
  local primary legacy remote out
  primary=$(mk_primary mg-skip-main)
  legacy=$(mk_mate "$primary" mg-skip-legacy leg legacy)
  remote=$(mk_mate "$primary" mg-skip-remote rem remote)
  printf '## Queued\n- [ ] keep-me - stays put (since 2026-11-01)\n\n## Done\n' > "$legacy/data/backlog.md"
  printf '## Queued\n- [ ] keep-me-too - stays put (since 2026-11-01)\n\n## Done\n' > "$remote/data/backlog.md"
  out=$(merge_run "$primary" --apply 2>&1) || fail "apply with only unmergeable mates failed: $out"
  assert_contains "$out" "SKIP     leg" "a legacy mate was not reported as skipped"
  assert_contains "$out" "SKIP     rem" "a remote mate was not reported as skipped"
  assert_grep "keep-me " "$legacy/data/backlog.md" "a legacy mate's list was touched"
  assert_grep "keep-me-too " "$remote/data/backlog.md" "a remote mate's list was touched"
  pass "remote-route and legacy mates keep their own lists through the merge"
}

test_merge_runs_only_from_the_primary() {
  local primary mate out rc=0
  primary=$(mk_primary mg-only-main)
  mate=$(mk_mate "$primary" mg-only-mate om1)
  out=$(merge_run "$mate" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the merge ran from a secondmate home: $out"
  pass "the merge refuses to run from a secondmate home"
}

fm_test_run \
  test_local_mate_resolves_to_the_primary_list \
  test_remote_legacy_and_broken_records \
  test_owner_is_recorded_and_filters_reads \
  test_foreign_writes_are_refused \
  test_mate_sees_its_foreign_blockers_read_only \
  test_minted_add_is_owned_under_its_real_id \
  test_every_moved_id_is_checked_and_whole_list_verbs_are_refused \
  test_untrusted_parent_or_backend_refuses_every_backlog_path \
  test_concurrent_writers_lose_nothing \
  test_stale_lock_is_recovered \
  test_done_pruning_is_per_owner \
  test_pruning_removes_a_multi_paragraph_body_whole \
  test_captain_hold_from_a_mate_is_one_record \
  test_session_start_reads_the_filtered_list \
  test_reemit_points_each_home_at_a_backlog_it_can_read \
  test_handoff_to_a_shared_mate_changes_the_owner \
  test_handoff_to_a_shared_mate_moves_whole_connected_sets \
  test_handoff_keeps_links_to_another_mates_task \
  test_mate_reads_count_only_its_own_rows \
  test_mate_home_records_skip_foreign_blockers \
  test_mate_snapshot_reads_blockers_as_main_does \
  test_mate_manual_digest_names_real_blockers \
  test_blocker_with_a_reason_still_blocks \
  test_merge_dry_run_reports_and_changes_nothing \
  test_merge_apply_keeps_every_task \
  test_merge_apply_is_idempotent \
  test_merge_recovers_after_an_interrupted_apply \
  test_merge_leaves_state_conflicts_untouched \
  test_merge_apply_keeps_a_write_made_while_it_waits \
  test_merge_refuses_text_it_would_lose \
  test_merge_skips_remote_and_legacy_mates \
  test_merge_runs_only_from_the_primary
