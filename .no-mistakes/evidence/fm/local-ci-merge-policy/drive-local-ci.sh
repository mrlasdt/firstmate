#!/usr/bin/env bash
# Live CLI walk-through of the +local-ci posture in a disposable lab home.
# Real firstmate scripts run end to end; only the GitHub forge is replaced by
# the repository's own fake `gh` from tests/fm-pr-merge.test.sh (GitHub Actions
# is billing-blocked, and merging a real PR is outward-facing).
# Usage: drive-local-ci.sh <worktree>
set -u
WT=$1
cd "$WT" || exit 1
# Load the merge test's fake-forge helpers (everything before its first test).
. tests/lib.sh
eval "$(sed -n '1,812p' tests/fm-pr-merge.test.sh | grep -v '/lib.sh"$')"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
trap 'rm -rf "$LAB" "$TMP_ROOT"' EXIT
bin/fm-lab-home.sh create "$LAB" >/dev/null
export FM_HOME=$LAB
cat > "$LAB/data/projects.md" <<'REG'
- demo [no-mistakes +yolo +local-ci] - billing-blocked fork (added 2026-12-03)
- dpr [direct-PR +local-ci] - billing-blocked direct-PR repo (added 2026-12-03)
- plain [no-mistakes] - normal repo (added 2026-12-03)
- lonly [local-only +local-ci] - local only (added 2026-12-03)
- gerr [no-mistakes forge=gerrit +local-ci] - gerrit (added 2026-12-03)
REG
hr() { printf '\n===== %s =====\n' "$*"; }

hr "S1 registry: fm-project-mode.sh --local-ci <project>"
for p in demo dpr plain lonly gerr unknown; do
  out=$(bin/fm-project-mode.sh --local-ci "$p" 2>"$LAB/err"); rc=$?
  printf '%-8s -> %s (exit %s)%s\n' "$p" "$out" "$rc" "$( [ -s "$LAB/err" ] && printf '\n          stderr: %s' "$(cat "$LAB/err")")"
done
printf 'default posture for demo: %s\n' "$(bin/fm-project-mode.sh demo)"

hr "S2 brief: fm-brief.sh t-nm demo --mode no-mistakes --local-ci on"
bin/fm-brief.sh t-nm demo --mode no-mistakes --local-ci on
sed -n '/^# Definition of done/,$p' "$LAB/data/t-nm/brief.md" | grep -n -e 'Delivery contract' -e 'skip ci' -e 'local CI green' -e 'checks green' -e 'GitHub checks' -e 'never abort'

hr "S2b brief: direct-PR --local-ci on"
bin/fm-brief.sh t-dpr dpr --mode direct-PR --local-ci on
sed -n '/^# Definition of done/,$p' "$LAB/data/t-dpr/brief.md" | grep -n -e 'Delivery contract' -e 'Local CI' -e 'local CI green' -e 'GitHub checks'

hr "S2c brief: no-mistakes --pr manual --local-ci on"
bin/fm-brief.sh t-man demo --mode no-mistakes --pr manual --local-ci on
sed -n '/^# Definition of done/,$p' "$LAB/data/t-man/brief.md" | grep -n -e 'Delivery contract' -e 'skip' -e 'local CI green' -e 'checks --watch'

hr "S2d brief: an ordinary no-mistakes brief (no --local-ci)"
bin/fm-brief.sh t-plain plain --mode no-mistakes
sed -n '/^# Definition of done/,$p' "$LAB/data/t-plain/brief.md" | grep -n -e 'Delivery contract' -e 'skip ci' -e 'local CI' -e 'checks green' | head -5

hr "S2e adversarial: --local-ci on for local-only / forge=gerrit / bogus value"
bin/fm-brief.sh t-lo lonly --mode local-only --local-ci on; echo "exit=$?"
bin/fm-brief.sh t-ge gerr --mode no-mistakes --forge gerrit --local-ci on; echo "exit=$?"
bin/fm-brief.sh t-bo demo --mode no-mistakes --local-ci maybe; echo "exit=$?"

hr "S5 readiness: the gate accepts 'local CI green' as a ready report"
( . bin/fm-dod-lib.sh
  for n in 'PR https://github.com/o/r/pull/9 local CI green' 'PR https://github.com/o/r/pull/9 checks green' 'local CI green, no PR'; do
    fm_dod_note_reports_ci_ready "$n" && r=ready || r=not-ready
    printf '%-52s -> %s (url=%s)\n' "\"$n\"" "$r" "$(fm_dod_ready_note_url "$n" || true)"
  done )

HEAD_SHA=e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1
OTHER=e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3e3
URL=https://github.com/example/repo/pull/90
mkcase() { # name local_ci(on|off) recorded_head
  local c; c=$(make_case "$1"); add_gh_mocks "$c" "$HEAD_SHA"
  [ "$2" = on ] && echo local_ci=on >> "$c/state/task-x1.meta"
  printf 'pr=%s\n' "$URL" >> "$c/state/task-x1.meta"
  [ -z "$3" ] || printf 'pr_head=%s\n' "$3" >> "$c/state/task-x1.meta"
  write_github_required "$c" classic:build
  write_github_red_json "$c" "$HEAD_SHA" build   # billing-failed check run
  printf '%s\n' "$c"
}
merge() { local c=$1; shift; run_pr_merge "$c" task-x1 "$URL" "$@"; echo "exit=$?"; }

hr "S3 merge: +local-ci task, required check 'build' FAILED from billing"
c=$(mkcase lc-billing on "$HEAD_SHA")
merge "$c" 2>&1
echo "--- forge calls: $(grep -c '^pr merge' "$c/gh.log") merge call(s): $(grep '^pr merge' "$c/gh.log")"
echo "--- second accepted merge call:"; merge "$c" 2>&1 | tail -2
echo "--- merge_checks_waived lines in task record: $(grep -cx 'merge_checks_waived=local-ci' "$c/state/task-x1.meta")"

hr "S3b merge: +local-ci task, zero GitHub checks ever reported"
c=$(mkcase lc-zero on "$HEAD_SHA"); write_github_rollup_json "$c" "$HEAD_SHA"
merge "$c" 2>&1 | tail -3

hr "S4 adversarial: same billing-failed PR WITHOUT +local-ci"
c=$(mkcase plain-billing off "$HEAD_SHA")
merge "$c" 2>&1
echo "--- merge calls: $(grep -c '^pr merge' "$c/gh.log"); waiver lines: $(grep -c merge_checks_waived "$c/state/task-x1.meta")"

hr "S4b adversarial: +local-ci, PR head moved off the local-CI-verified pr_head"
c=$(mkcase lc-moved on "$OTHER"); merge "$c" 2>&1; echo "--- merge calls: $(grep -c '^pr merge' "$c/gh.log")"

hr "S4c adversarial: +local-ci, no recorded pr_head and no --expected-head"
c=$(mkcase lc-unbound on ""); merge "$c" 2>&1; echo "--- merge calls: $(grep -c '^pr merge' "$c/gh.log")"

hr "S4d adversarial: +local-ci, draft PR"
c=$(mkcase lc-draft on "$HEAD_SHA"); jq -c '.isDraft=true' "$c/github-view.json" > "$c/v" && mv "$c/v" "$c/github-view.json"
merge "$c" 2>&1; echo "--- merge calls: $(grep -c '^pr merge' "$c/gh.log")"

hr "S4e adversarial: +local-ci, PR BEHIND base with --update-branch"
c=$(mkcase lc-behind on "$HEAD_SHA"); jq -c '.mergeStateStatus="BEHIND"' "$c/github-view.json" > "$c/v" && mv "$c/v" "$c/github-view.json"
merge "$c" --update-branch 2>&1; echo "--- update/merge calls: $(grep -c -e 'update-branch' -e '^pr merge' "$c/gh.log")"
