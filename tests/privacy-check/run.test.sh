#!/usr/bin/env bash
# Behavior tests for bin/fm-privacy-check.sh: a push that would publish a
# private word is refused with the commit, file and line but never the word, in
# the repository and in the no-mistakes gate clone; a lane gets a neutral commit
# identity where git would otherwise build one from the machine. Every word here
# is invented.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)

# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"
unset GIT_CONFIG_COUNT FM_CONFIG_OVERRIDE
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL

TMP_ROOT=$(fm_test_tmproot fm-privacy-check)
CHECK="$ROOT/bin/fm-privacy-check.sh"
ID=(-c user.name=Fixture -c user.email=fixture@example.invalid)

# g <args...>: git in the current case's work tree, with a fixture identity.
g() { git -C "$WORK" "${ID[@]}" "$@"; }

# new_case <name>: a work tree with one published commit, a bare remote, a home
# whose list holds one substring term and one whole-word term, and the hook.
new_case() {
  CASE="$TMP_ROOT/$1"
  WORK="$CASE/work"
  export FM_HOME="$CASE/home"
  mkdir -p "$FM_HOME/config"
  printf '# invented\nzanzibar\nword:quokka\n' > "$FM_HOME/config/private-words"
  git init -q --bare "$CASE/remote.git"
  git init -q -b main "$WORK"
  g remote add origin "$CASE/remote.git"
  printf 'base\n' > "$WORK/a.txt"
  g add -A
  g commit -qm base
  g push -q origin main
  "$CHECK" install "$WORK" || fail "install failed"
  g checkout -qb topic
}

# commit_file <path> <content> [message]
commit_file() {
  printf '%s\n' "$2" > "$WORK/$1"
  g add -A
  g commit -qm "${3:-change}"
}

# push_topic [remote-branch]: sets OUT and RC.
push_topic() {
  RC=0
  OUT=$(g push origin "HEAD:refs/heads/${1:-topic}" 2>&1) || RC=$?
}

# assert_refused <place> <label>
assert_refused() {
  [ "$RC" -ne 0 ] || fail "$2: the push should be refused"$'\n'"$OUT"
  assert_contains "$OUT" "$1" "$2: the refusal should name the place"
  case "$(printf '%s' "$OUT" | tr '[:upper:]' '[:lower:]')" in
    *zanzibar* | *quokka*) fail "$2: the refusal printed the private word"$'\n'"$OUT" ;;
  esac
}

fresh_topic() {
  g reset -q --hard origin/main
}

short() { g rev-parse --short HEAD; }

test_refuses_added_line_with_commit_file_and_line() {
  new_case line
  commit_file b.txt $'one\ntwo ZanziBar here'
  push_topic
  assert_refused "commit $(short): b.txt line 2" "added line"
  [ -z "$(git -C "$CASE/remote.git" for-each-ref refs/heads/topic)" ] \
    || fail "the refused branch reached the remote"
  # A later commit that removes the word does not unpublish the earlier one.
  commit_file b.txt clean
  push_topic
  assert_refused "b.txt line 2" "word removed by a later commit"
  pass "privacy check: an added line is refused with commit, file and line, never the word"
}

test_refuses_message_identity_branch_and_file_name() {
  new_case meta
  commit_file b.txt ok $'subject\n\nCo-Authored-By: Q <q@zanzibar.example>'
  push_topic
  assert_refused "commit $(short): commit message line 3" "co-author line"

  fresh_topic
  printf 'ok\n' > "$WORK/b.txt"
  g add -A
  git -C "$WORK" -c user.name=Quokka -c user.email=fixture@example.invalid commit -qm add
  push_topic
  assert_refused "commit $(short): author name or address" "author"
  assert_contains "$OUT" "committer name or address" "committer"

  fresh_topic
  commit_file b.txt ok
  push_topic fix/quokka-run
  assert_refused "the pushed branch or tag name" "branch name"

  fresh_topic
  commit_file zanzibar.txt zanzibar
  push_topic
  assert_refused "a file whose name holds a private word line 1" "file name"
  assert_contains "$OUT" "the name of an added file" "file name"
  pass "privacy check: messages, identities, branch names and file names are scanned"
}

test_refuses_merge_resolution_and_tag_text() {
  new_case merge
  g checkout -qb side main
  commit_file a.txt side
  g push -q origin side
  g checkout -qb other main
  commit_file a.txt other
  g push -q origin other
  g merge side >/dev/null 2>&1 || true
  printf 'zanzibar resolution\n' > "$WORK/a.txt"
  g commit -qam merge
  push_topic other
  assert_refused "commit $(short): a.txt line 1" "merge resolution"

  g checkout -q main
  g tag -a v1 -m 'release zanzibar'
  RC=0
  OUT=$(g push origin v1 2>&1) || RC=$?
  assert_refused "the pushed tag, line" "tag message"
  pass "privacy check: merge resolutions and annotated tags are scanned"
}

test_passes_clean_and_already_published_history() {
  new_case clean
  # Published before the list named it.
  : > "$FM_HOME/config/private-words"
  commit_file old.txt zanzibar
  g push -q origin HEAD:refs/heads/main
  g fetch -q origin
  printf 'zanzibar\nword:quokka\n' > "$FM_HOME/config/private-words"

  commit_file b.txt 'quokkas and xquokka are other words'
  push_topic
  expect_code 0 "$RC" "only new commits are scanned and whole words stay whole: $OUT"

  RC=0
  OUT=$(g push "$CASE/remote.git" origin/main:refs/heads/copy 2>&1) || RC=$?
  expect_code 0 "$RC" "a push by URL skips what that remote already has: $OUT"

  RC=0
  OUT=$(g push origin :copy 2>&1) || RC=$?
  expect_code 0 "$RC" "a deletion publishes nothing: $OUT"
  pass "privacy check: clean, already published and deletion pushes pass"
}

test_missing_list_says_so_and_passes() {
  new_case nolist
  rm "$FM_HOME/config/private-words"
  commit_file b.txt zanzibar
  push_topic
  expect_code 0 "$RC" "no list must not block a push: $OUT"
  assert_equals 1 "$(printf '%s\n' "$OUT" | grep -c '^privacy check:')" "one line says it was not checked"
  assert_contains "$OUT" "was not checked" "the line says the push was not checked"
  pass "privacy check: a machine with no list pushes as before"
}

test_covers_linked_worktrees_and_the_gate_clone() {
  new_case gate
  git init -q --bare "$CASE/gate.git"
  git -C "$CASE/gate.git" remote add origin "$CASE/remote.git"
  git -C "$CASE/gate.git" fetch -q origin
  g remote add no-mistakes "$CASE/gate.git"
  "$CHECK" install "$WORK" || fail "install with a gate clone failed"

  g worktree add -q -b lane "$CASE/lane" main
  printf 'zanzibar\n' > "$CASE/lane/l.txt"
  git -C "$CASE/lane" add -A
  git -C "$CASE/lane" "${ID[@]}" commit -qm add
  RC=0
  OUT=$(git -C "$CASE/lane" push origin lane 2>&1) || RC=$?
  assert_refused "l.txt line 1" "linked worktree"

  git -C "$CASE/gate.git" worktree add -q --detach "$CASE/run" origin/main
  printf 'zanzibar\n' > "$CASE/run/g.txt"
  git -C "$CASE/run" add -A
  git -C "$CASE/run" "${ID[@]}" commit -qm add
  RC=0
  # The pipeline has no FM_HOME and pushes by URL.
  OUT=$(env -u FM_HOME git -C "$CASE/run" push "$CASE/remote.git" HEAD:refs/heads/fromgate 2>&1) || RC=$?
  assert_refused "g.txt line 1" "gate run worktree"
  pass "privacy check: linked worktrees and the pipeline's clone are covered"
}

test_install_keeps_a_foreign_hook() {
  new_case foreign
  printf '#!/bin/sh\nexit 0\n' > "$WORK/.git/hooks/pre-push"
  RC=0
  OUT=$("$CHECK" install "$WORK" 2>&1) || RC=$?
  [ "$RC" -ne 0 ] || fail "install over a foreign hook should report failure"
  assert_equals $'#!/bin/sh\nexit 0' "$(cat "$WORK/.git/hooks/pre-push")" "the foreign hook is unchanged"
  pass "privacy check: a pre-push hook it did not write is left alone"
}

test_identity_fills_only_what_git_would_guess() {
  local source="$TMP_ROOT/identity/source" target="$TMP_ROOT/identity/target" fake="$TMP_ROOT/identity/fake"
  mkdir -p "$fake"
  git init -q "$source"
  git -C "$source" config user.name Neutral
  git -C "$source" config user.email 7+neutral@users.noreply.github.com

  git init -q "$target"
  "$CHECK" identity "$target" "$source" || fail "copying an identity failed"
  assert_equals 7+neutral@users.noreply.github.com "$(git -C "$target" config user.email)" "copied address"
  assert_equals Neutral "$(git -C "$target" config user.name)" "copied name"

  git -C "$target" config user.email kept@example.invalid
  "$CHECK" identity "$target" "$source" || fail "a second run failed"
  assert_equals kept@example.invalid "$(git -C "$target" config user.email)" "a configured identity is kept"

  printf '#!/bin/sh\nprintf "42\\nacct\\nAccount Name\\n"\n' > "$fake/gh"
  chmod +x "$fake/gh"
  git init -q "$target-gh"
  PATH="$fake:$PATH" "$CHECK" identity "$target-gh" || fail "deriving an identity failed"
  assert_equals 'Account Name' "$(git -C "$target-gh" config user.name)" "account name"
  assert_equals 42+acct@users.noreply.github.com "$(git -C "$target-gh" config user.email)" "noreply address"

  printf '#!/bin/sh\nexit 1\n' > "$fake/gh"
  git init -q "$target-offline"
  RC=0
  PATH="$fake:$PATH" "$CHECK" identity "$target-offline" 2>/dev/null || RC=$?
  [ "$RC" -ne 0 ] || fail "an unreadable account should be reported"
  [ -z "$(git -C "$target-offline" config user.email || true)" ] || fail "no identity should be invented"
  pass "privacy check: identity fills only what git would guess"
}

test_new_lane_takes_this_copys_identity() {
  local dir="$TMP_ROOT/spawn" code home proj wt fakebin out rc id=privacy-lane-a1
  code="$dir/code"
  home="$dir/home"
  proj="$dir/project"
  wt="$dir/wt"
  mkdir -p "$code"
  cp -R "$ROOT/bin" "$code/bin"
  git init -q -b main "$code"
  git -C "$code" "${ID[@]}" commit -qm code --allow-empty
  git -C "$code" config user.name Neutral
  git -C "$code" config user.email 7+neutral@users.noreply.github.com
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_test_spawn_home "$home" codex
  fm_test_spawn_brief "$home" "$id"
  fm_git_worktree "$proj" "$wt" wt-privacy

  rc=0
  out=$(ROOT="$code" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "spawn should succeed: $out"
  assert_equals 7+neutral@users.noreply.github.com "$(git -C "$wt" config user.email)" \
    "the new lane's commits use this copy's neutral address"
  pass "privacy check: a new lane takes this copy's neutral identity"
}

test_refuses_added_line_with_commit_file_and_line
test_refuses_message_identity_branch_and_file_name
test_refuses_merge_resolution_and_tag_text
test_passes_clean_and_already_published_history
test_missing_list_says_so_and_passes
test_covers_linked_worktrees_and_the_gate_clone
test_install_keeps_a_foreign_hook
test_identity_fills_only_what_git_would_guess
test_new_lane_takes_this_copys_identity
