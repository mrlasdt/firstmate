#!/usr/bin/env bash
# Behavior tests for bin/fm-pr-merge.sh's taskless form: merging a registered
# project's pull request that no task produced, with the task form's guards, the
# captain-approval flag or a registered +yolo, and a ledger line as the merge record.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SUITE_DIR/../.." && pwd)

# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
unset FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-pr-merge-taskless)
# shellcheck source=tests/pr-merge-helpers.sh
. "$ROOT/tests/pr-merge-helpers.sh"

URL=https://github.com/example/repo/pull/9
HEAD_SHA=1111111111111111111111111111111111111111
OTHER_SHA=2222222222222222222222222222222222222222

# add_project <case_dir> <name> <registry-token> <origin-url>
add_project() {
  local case_dir=$1 name=$2 posture=$3 origin=$4
  printf -- '- %s %s - fixture (added 2026-01-01)\n' "$name" "$posture" \
    >> "$case_dir/home/data/projects.md"
  fm_git_init_commit "$case_dir/home/projects/$name"
  git -C "$case_dir/home/projects/$name" remote add origin "$origin"
}

# A case with a GitHub forge and two registered projects over the same
# repository: "strict" requires green checks, "local" is +local-ci.
taskless_case() {
  local case_dir
  case_dir=$(make_case "$1")
  add_gh_mocks "$case_dir" "$HEAD_SHA"
  : > "$case_dir/gh-axi.log"
  add_project "$case_dir" strict '[direct-PR +yolo]' https://github.com/Example/Repo.git
  add_project "$case_dir" local '[direct-PR +yolo +local-ci]' https://github.com/example/repo.git
  printf '%s\n' "$case_dir"
}

# run_taskless <case_dir> <args...>; sets RC, leaves stdout and stderr files.
run_taskless() {
  local case_dir=$1
  shift
  RC=0
  run_pr_merge "$case_dir" "$@" > "$case_dir/stdout" 2> "$case_dir/stderr" || RC=$?
}

merge_taskless() {  # <case_dir> <project> [extra args...]
  local case_dir=$1 project=$2
  shift 2
  run_taskless "$case_dir" --project "$project" "$URL" \
    --expected-head "$HEAD_SHA" --captain-approved "$@"
}

ledger() {
  printf '%s\n' "$1/home/data/taskless-merges.log"
}

# A refusal made before the forge was asked to merge leaves no merge call and no
# ledger line.
assert_refused() {  # <case_dir> <label> <stderr-fragment>
  local case_dir=$1 label=$2 fragment=$3
  [ "$RC" -ne 0 ] || fail "$label: the merge was not refused"
  assert_grep "$fragment" "$case_dir/stderr" "$label: the refusal did not name its reason"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "$label: the forge was asked to merge"
  assert_absent "$(ledger "$case_dir")" "$label: a merge was recorded"
}

test_merges_and_records_when_every_guard_passes() {
  local case_dir
  case_dir=$(taskless_case green)

  merge_taskless "$case_dir" strict

  expect_code 0 "$RC" "green: the taskless merge should succeed"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep "verified: $URL is merged" "$case_dir/stdout" "green: the proved merge was not reported"
  assert_grep " $URL project=strict head=$HEAD_SHA authority=attended checks=green" "$(ledger "$case_dir")" \
    "green: the merge was not recorded in the ledger"
  assert_grep "check: merged without a task: strict $URL" "$case_dir/state/.wake-queue" \
    "green: the landed merge was not published to supervision"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" "green: a taskless merge wrote task metadata"
  pass "a taskless merge passes every guard, merges at the expected head, and is recorded"
}

test_local_ci_project_waives_checks_and_says_so() {
  local case_dir
  case_dir=$(taskless_case local-ci-red)
  write_github_red_json "$case_dir" "$HEAD_SHA" ci

  merge_taskless "$case_dir" local

  expect_code 0 "$RC" "local-ci: a +local-ci project should merge despite a failed check"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep 'checks=waived-no-local-ci-run basis=owner-word+expected-head' "$(ledger "$case_dir")" \
    "local-ci: the ledger did not say the checks were waived with no local CI run"
  assert_grep "GitHub checks waived by local-ci; no local CI run is known for this head, and the merge rests on the owner's word and the expected head" \
    "$case_dir/stderr" "local-ci: the run did not say what the merge rests on"
  assert_no_grep 'local CI verified' "$case_dir/stderr" "local-ci: the run claimed a local CI run"

  case_dir=$(taskless_case local-ci-behind)
  jq -c '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  merge_taskless "$case_dir" local
  assert_refused "$case_dir" behind-words 'never updates its source branch'
  assert_no_grep 'local CI verified' "$case_dir/stderr" "local-ci behind: the run claimed a local CI run"
  assert_no_grep 'rerun local CI' "$case_dir/stderr" "local-ci behind: the run asked to rerun a local CI that never ran"
  pass "a +local-ci project merges without green checks and claims no local CI run"
}

test_a_failed_merge_command_is_settled_by_reading_the_pull_request() {
  local case_dir
  case_dir=$(taskless_case failed-but-merged)
  printf '1\n' > "$case_dir/github-merge-rc"

  merge_taskless "$case_dir" strict

  expect_code 0 "$RC" "failed-but-merged: a merge GitHub reports as landed should succeed"
  assert_grep "verified: $URL is merged" "$case_dir/stdout" "failed-but-merged: the merge was not reported"
  assert_grep " $URL project=strict head=$HEAD_SHA " "$(ledger "$case_dir")" \
    "failed-but-merged: the landed merge was not recorded"
  assert_grep "check: merged without a task: strict $URL" "$case_dir/state/.wake-queue" \
    "failed-but-merged: the landed merge was not published to supervision"

  case_dir=$(taskless_case failed-and-open)
  printf '1\n' > "$case_dir/github-merge-rc"
  write_github_outcome "$case_dir" OPEN false false main
  merge_taskless "$case_dir" strict
  [ "$RC" -ne 0 ] || fail "failed-and-open: a failed merge was reported as success"
  assert_absent "$(ledger "$case_dir")" "failed-and-open: an unmerged pull request was recorded"

  local rc
  for rc in 0 1; do
    case_dir=$(taskless_case "unreadable-$rc")
    printf '%s\n' "$rc" > "$case_dir/github-merge-rc"
    : > "$case_dir/github-graphql-fail"
    FM_TEST_GH_MERGE_STATE=open merge_taskless "$case_dir" strict
    [ "$RC" -ne 0 ] || fail "unreadable-$rc: success was reported for an unreadable outcome"
    assert_grep "the merge may have landed and nothing was recorded; check it with: gh pr view $URL --json state,mergedAt" \
      "$case_dir/stderr" "unreadable-$rc: the error did not say how to check"
    assert_absent "$(ledger "$case_dir")" "unreadable-$rc: an unproved merge was recorded"
  done
  pass "a failed merge command records a merge GitHub confirms, and says how to check one it cannot read"
}

test_ssh_alias_origin_names_the_same_repository() {
  local case_dir
  case_dir=$(taskless_case ssh-alias)
  git -C "$case_dir/home/projects/strict" remote set-url origin git@github.com-work:example/repo.git
  cat > "$case_dir/fakebin/ssh" <<'SH'
#!/usr/bin/env bash
[ "$*" = '-G github.com-work' ] || exit 1
printf 'user git\nhostname github.com\nport 22\n'
SH
  chmod +x "$case_dir/fakebin/ssh"

  merge_taskless "$case_dir" strict

  expect_code 0 "$RC" "ssh-alias: an origin written with an SSH host alias should match"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "an origin written with an SSH host alias is read as its real host"
}

test_authority_and_head_flags_are_required() {
  local case_dir
  case_dir=$(taskless_case flags)

  run_taskless "$case_dir" --project strict "$URL" --captain-approved
  assert_refused "$case_dir" no-head '--expected-head'

  run_taskless "$case_dir" --project strict "$URL" --captain-approved --expected-head "${HEAD_SHA:0:12}"
  assert_refused "$case_dir" short-head 'full lowercase commit sha'
  pass "a taskless merge needs a full expected head, and the task form takes no approval flag"
}

test_yolo_project_merges_without_the_word() {
  local case_dir
  case_dir=$(taskless_case yolo-green)

  run_taskless "$case_dir" --project strict "$URL" --expected-head "$HEAD_SHA"

  expect_code 0 "$RC" "yolo: a +yolo project should merge without --captain-approved"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep "merge authority: project strict's registered +yolo" "$case_dir/stdout" \
    "yolo: the output did not say the merge rests on +yolo"
  assert_grep "authority=attended checks=green basis=standing-yolo" "$(ledger "$case_dir")" \
    "yolo: the ledger did not record +yolo as the basis"

  case_dir=$(taskless_case yolo-local-ci)
  write_github_red_json "$case_dir" "$HEAD_SHA" ci
  run_taskless "$case_dir" --project local "$URL" --expected-head "$HEAD_SHA"
  expect_code 0 "$RC" "yolo local-ci: a +yolo +local-ci project should merge without --captain-approved"
  assert_grep 'checks=waived-no-local-ci-run basis=standing-yolo+expected-head' "$(ledger "$case_dir")" \
    "yolo local-ci: the ledger did not record +yolo as the basis"
  assert_grep "the merge rests on the project's registered +yolo and the expected head" \
    "$case_dir/stderr" "yolo local-ci: the waiver note named the wrong authority"
  assert_no_grep "owner's word" "$case_dir/stderr" "yolo local-ci: the run claimed the owner's word"

  case_dir=$(taskless_case yolo-red)
  write_github_red_json "$case_dir" "$HEAD_SHA" ci
  run_taskless "$case_dir" --project strict "$URL" --expected-head "$HEAD_SHA"
  assert_refused "$case_dir" yolo-red "check 'ci' is not green"
  pass "a +yolo project merges without the owner's word and keeps the check guards"
}

test_project_without_yolo_needs_the_word() {
  local case_dir
  case_dir=$(taskless_case no-yolo)
  add_project "$case_dir" manual '[direct-PR +local-ci]' https://github.com/example/repo.git

  run_taskless "$case_dir" --project manual "$URL" --expected-head "$HEAD_SHA"
  assert_refused "$case_dir" no-yolo '--captain-approved'

  merge_taskless "$case_dir" manual
  expect_code 0 "$RC" "no-yolo: the owner's word should merge"
  assert_grep "merge authority: the owner's word (--captain-approved)" "$case_dir/stdout" \
    "no-yolo: the output did not say the merge rests on the owner's word"
  assert_grep 'checks=waived-no-local-ci-run basis=owner-word+expected-head' "$(ledger "$case_dir")" \
    "no-yolo: the ledger did not record the owner's word"
  pass "a project without +yolo is refused without the owner's word"
}

test_waivers_and_protected_forge_args_are_refused() {
  local case_dir flag
  case_dir=$(taskless_case waivers)

  for flag in --attended-override --update-branch --allow-no-pipeline '--allow-red ci' '--allow-missing ci'; do
    # shellcheck disable=SC2086  # The flag and its value are two arguments.
    merge_taskless "$case_dir" strict $flag
    assert_refused "$case_dir" "waiver $flag" 'does not take'
  done

  merge_taskless "$case_dir" strict -- --admin
  assert_refused "$case_dir" admin 'protection bypass'

  run_taskless "$case_dir" task-x1 "$URL" --captain-approved
  assert_refused "$case_dir" task-form '--captain-approved applies only'
  pass "a taskless merge takes no waiver or override, and the task form takes no approval flag"
}

test_project_and_repository_guards() {
  local case_dir
  case_dir=$(taskless_case identity)

  merge_taskless "$case_dir" unknown
  assert_refused "$case_dir" unregistered 'is not registered'

  printf -- '- ghost [direct-PR] - no clone (added 2026-01-01)\n' >> "$case_dir/home/data/projects.md"
  merge_taskless "$case_dir" ghost
  assert_refused "$case_dir" no-clone 'no origin remote'

  add_project "$case_dir" elsewhere '[direct-PR +local-ci]' https://github.com/example/other.git
  merge_taskless "$case_dir" elsewhere
  assert_refused "$case_dir" wrong-repository "not project elsewhere's repository"

  add_project "$case_dir" otherhost '[direct-PR +local-ci]' https://gitlab.example/example/repo.git
  merge_taskless "$case_dir" otherhost
  assert_refused "$case_dir" wrong-host "not project otherhost's repository"

  add_project "$case_dir" reviewed '[direct-PR forge=external]' https://github.com/example/repo.git
  merge_taskless "$case_dir" reviewed
  assert_refused "$case_dir" external-forge 'forge=external'
  pass "a taskless merge is bound to a registered project's own repository"
}

test_a_pull_request_a_live_task_owns_is_refused() {
  local case_dir
  case_dir=$(taskless_case bound)
  printf 'pr=%s\n' https://github.com/Example/repo/pull/9 >> "$case_dir/state/task-x1.meta"

  merge_taskless "$case_dir" strict

  assert_refused "$case_dir" bound 'belongs to task task-x1'
  pass "a pull request a task owns is merged through that task, so its captain hold still applies"
}

test_live_pull_request_guards() {
  local case_dir name filter fragment project
  while IFS='|' read -r name project filter fragment; do
    case_dir=$(taskless_case "live-$name")
    jq -c "$filter" "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    merge_taskless "$case_dir" "$project"
    assert_refused "$case_dir" "$name" "$fragment"
  done <<CASES
closed|local|.state = "CLOSED"|not open
draft|local|.isDraft = true|is a draft
conflicting|local|.mergeable = "CONFLICTING"|not MERGEABLE
moved-head|local|.headRefOid = "$OTHER_SHA"|not the expected head
red-check|strict|.statusCheckRollup[0].conclusion = "FAILURE"|check 'ci' is not green
behind-local|local|.mergeStateStatus = "BEHIND"|is behind its base
behind-strict|strict|.mergeStateStatus = "BEHIND"|is behind its base
CASES

  case_dir=$(taskless_case live-unreported)
  write_github_required "$case_dir" classic:release
  merge_taskless "$case_dir" strict
  assert_refused "$case_dir" unreported "required check 'release' has not reported"

  case_dir=$(taskless_case live-queue)
  printf 'merge_method=SQUASH\n' > "$case_dir/github-rules"
  merge_taskless "$case_dir" strict
  [ "$RC" -ne 0 ] || fail "queue: a base branch with a merge queue was not refused"
  assert_grep 'merge-queue' "$case_dir/stderr" "queue: the refusal did not name the queue"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "queue: the forge was asked to merge"
  pass "a taskless merge refuses on each failing live guard"
}

test_an_unproved_merge_is_not_reported_or_recorded() {
  local case_dir label queued
  for label in open queued; do
    queued=false
    [ "$label" = open ] || queued=true
    case_dir=$(taskless_case "unproved-$label")
    write_github_outcome "$case_dir" OPEN false "$queued" main

    merge_taskless "$case_dir" strict

    [ "$RC" -ne 0 ] || fail "unproved-$label: success was reported without state MERGED"
    assert_no_grep "verified: $URL" "$case_dir/stdout" "unproved-$label: a merge was reported"
    assert_absent "$(ledger "$case_dir")" "unproved-$label: an unproved merge was recorded"
  done
  pass "a taskless merge reports and records success only once the forge says MERGED"
}

test_an_unwritable_ledger_refuses_before_the_merge() {
  local case_dir
  case_dir=$(taskless_case unwritable)
  mkdir "$case_dir/home/data/taskless-merges.log"

  merge_taskless "$case_dir" strict

  [ "$RC" -ne 0 ] || fail "unwritable: the merge was not refused"
  assert_grep 'merge ledger' "$case_dir/stderr" "unwritable: the refusal did not name the ledger"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "unwritable: the forge was asked to merge"
  pass "a merge that could not be recorded is never started"
}

test_secondmate_home_reports_the_merge_upward() {
  local case_dir
  case_dir=$(taskless_case secondmate)
  printf '%s\n' mate-x > "$case_dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$case_dir/home/.fm-secondmate-parent"

  merge_taskless "$case_dir" strict

  expect_code 0 "$RC" "secondmate: the merge should succeed"
  assert_grep "done [key=merged-repo-9]: merged without a task $URL" \
    <(sed -E 's/ \[at=[0-9]+\]//' "$case_dir/state/parent-replies.status") \
    "secondmate: the landed merge was not reported to the parent"
  pass "a secondmate home reports a taskless merge on its parent channel"
}

test_away_posture_is_recorded_as_the_authority() {
  local case_dir
  case_dir=$(taskless_case away)
  write_away_record "$case_dir" --words 'merge the rule pull request'

  merge_taskless "$case_dir" strict

  expect_code 0 "$RC" "away: a green merge should proceed under the away record"
  assert_grep 'authority=away' "$(ledger "$case_dir")" "away: the ledger did not record away authority"
  assert_grep "check: merged without a task: strict $URL away" "$case_dir/state/.wake-queue" \
    "away: the published outcome did not say away"
  pass "a taskless merge made while away is recorded under away authority"
}

test_gitlab_and_forgejo_are_refused_without_a_task() {
  local case_dir
  case_dir=$(make_gitlab_case gitlab)
  add_project "$case_dir" lab '[direct-PR]' "$MR_PROJECT_URL.git"
  run_taskless "$case_dir" --project lab "$MR_URL" --expected-head "$MR_HEAD" --captain-approved
  [ "$RC" -ne 0 ] || fail "gitlab: a merge without a task was not refused"
  assert_grep 'supports only GitHub pull requests' "$case_dir/stderr" "gitlab: the refusal did not name its reason"
  assert_no_grep 'mr merge' "$case_dir/glab.log" "gitlab: the forge was asked to merge"
  assert_absent "$(ledger "$case_dir")" "gitlab: a merge was recorded"

  case_dir=$(make_forgejo_case forgejo)
  add_project "$case_dir" forge '[direct-PR forge=forgejo]' "https://$FJ_HOST/$FJ_OWNER/$FJ_REPO.git"
  run_taskless "$case_dir" --project forge "$FJ_URL" --expected-head "$FJ_HEAD" --captain-approved
  [ "$RC" -ne 0 ] || fail "forgejo: a merge without a task was not refused"
  assert_grep 'supports only GitHub pull requests' "$case_dir/stderr" "forgejo: the refusal did not name its reason"
  assert_no_grep '/merge' "$case_dir/tea.log" "forgejo: the forge was asked to merge"
  assert_absent "$(ledger "$case_dir")" "forgejo: a merge was recorded"
  pass "a merge without a task is refused for GitLab and Forgejo"
}

fm_test_run \
  test_merges_and_records_when_every_guard_passes \
  test_local_ci_project_waives_checks_and_says_so \
  test_ssh_alias_origin_names_the_same_repository \
  test_authority_and_head_flags_are_required \
  test_yolo_project_merges_without_the_word \
  test_project_without_yolo_needs_the_word \
  test_waivers_and_protected_forge_args_are_refused \
  test_project_and_repository_guards \
  test_a_pull_request_a_live_task_owns_is_refused \
  test_live_pull_request_guards \
  test_an_unproved_merge_is_not_reported_or_recorded \
  test_an_unwritable_ledger_refuses_before_the_merge \
  test_secondmate_home_reports_the_merge_upward \
  test_away_posture_is_recorded_as_the_authority \
  test_a_failed_merge_command_is_settled_by_reading_the_pull_request \
  test_gitlab_and_forgejo_are_refused_without_a_task
