#!/usr/bin/env bash
# Spawn behavior for a +local-ci project, whose worker treats local CI as the CI
# and reports ready without waiting on GitHub checks (bin/fm-project-mode.sh
# owns the registry token, bin/fm-dod-lib.sh the contract). These drive the real
# spawn path with a fake terminal: the task launches only when the brief and the
# registry agree on the posture, and an on posture is recorded in the task
# metadata the merge and readiness tools read.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

BRIEF="$ROOT/bin/fm-brief.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-local-ci)

# make_case <name> <id> <registry-tokens> <mode> [<brief-flags>...]: a home
# whose registry holds the tokens, a project with a pooled worktree, and a brief
# scaffolded for the mode with the flags. Sets CASE_DIR, HOME_DIR, PROJECT_DIR,
# POOL_DIR, FAKEBIN_DIR.
make_case() {
  local name=$1 id=$2 tokens=$3 mode=$4 content
  shift 4
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJECT_DIR="$CASE_DIR/project"
  POOL_DIR="$CASE_DIR/pool"
  FAKEBIN_DIR=$(make_spawn_fakebin "$CASE_DIR/fake")
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config"
  printf 'codex\n' > "$HOME_DIR/config/crew-harness"
  printf -- '- project [%s] - fixture (added 2026-01-01)\n' "$tokens" > "$HOME_DIR/data/projects.md"
  touch "$HOME_DIR/state/.last-watcher-beat"
  git init --quiet -b main "$PROJECT_DIR"
  printf 'base\n' > "$PROJECT_DIR/README.md"
  git -C "$PROJECT_DIR" add README.md
  git -C "$PROJECT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git -C "$PROJECT_DIR" worktree add --quiet --detach "$POOL_DIR" "$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  FM_HOME="$HOME_DIR" "$BRIEF" "$id" project --mode "$mode" "$@" >/dev/null \
    || fail "the brief for $id should scaffold"
  content=$(cat "$HOME_DIR/data/$id/brief.md")
  content=${content//'{TASK}'/Report ready on local CI.}
  content=${content//'{FIRSTMATE_SPEC}'/Exercise the spawn path.}
  printf '%s\n' "$content" > "$HOME_DIR/data/$id/brief.md"
}

run_spawn() {  # <id> <args...>
  local id=$1
  shift
  fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" "$id" "$PROJECT_DIR" "$@"
}

test_spawn_records_local_ci_when_brief_and_registry_agree() {
  local id out status mode
  for mode in no-mistakes direct-PR; do
    id="local-ci-s-$mode"
    make_case "record-$mode" "$id" "no-mistakes-prod-only +local-ci" "$mode" --local-ci on
    out=$(run_spawn "$id" --mode "$mode" --yolo off); status=$?
    expect_code 0 "$status" "a +local-ci $mode spawn should launch"$'\n'"$out"
    assert_grep 'local_ci=on' "$HOME_DIR/state/$id.meta" "the $mode task record does not carry local_ci=on"
  done

  id=local-ci-s-plain
  make_case plain "$id" "no-mistakes" no-mistakes
  out=$(run_spawn "$id" --mode no-mistakes --yolo off); status=$?
  expect_code 0 "$status" "an ordinary no-mistakes spawn should launch"$'\n'"$out"
  assert_no_grep 'local_ci' "$HOME_DIR/state/$id.meta" "an ordinary task record mentions local_ci"

  id=local-ci-s-local
  make_case local "$id" "no-mistakes +local-ci" local-only
  out=$(run_spawn "$id" --mode local-only --yolo off); status=$?
  expect_code 0 "$status" "a local-only task on a +local-ci project should launch without the posture"$'\n'"$out"
  assert_no_grep 'local_ci' "$HOME_DIR/state/$id.meta" "a local-only task record mentions local_ci"
  pass "fm-spawn: an agreeing +local-ci brief launches and records local_ci=on; local-only and ordinary tasks record nothing"
}

test_spawn_refuses_a_local_ci_mismatch_before_launch() {
  local id out status
  id=local-ci-m1
  make_case missing "$id" "no-mistakes +local-ci" no-mistakes
  out=$(run_spawn "$id" --mode no-mistakes --yolo off); status=$?
  [ "$status" -ne 0 ] || fail "a +local-ci project launched on a brief without the token"$'\n'"$out"
  assert_contains "$out" "local-CI mismatch" "the refusal did not name the drift"
  assert_contains "$out" "--local-ci on" "the refusal did not name the scaffold flag to use"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refused spawn still published a task record"

  id=local-ci-m2
  make_case extra "$id" "direct-PR" direct-PR --local-ci on
  out=$(run_spawn "$id" --mode direct-PR --yolo off); status=$?
  [ "$status" -ne 0 ] || fail "a project without +local-ci launched on a local-ci=on brief"$'\n'"$out"
  assert_contains "$out" "local-CI mismatch" "the refusal did not name the drift"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refused spawn still published a task record"
  pass "fm-spawn: a brief and registry that disagree on +local-ci refuse before launch in both directions"
}

test_spawn_records_local_ci_when_brief_and_registry_agree
test_spawn_refuses_a_local_ci_mismatch_before_launch

echo "# all fm-spawn-local-ci tests passed"
