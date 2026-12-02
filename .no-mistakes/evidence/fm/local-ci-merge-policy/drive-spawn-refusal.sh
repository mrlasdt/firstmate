#!/usr/bin/env bash
# Live: the real fm-spawn.sh in a disposable lab home refuses a brief whose
# local-ci posture disagrees with the registry, before any launch.
set -u
WT=$1; cd "$WT" || exit 1
LAB=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")" && pwd -P); trap 'rm -rf "$LAB"' EXIT
bin/fm-lab-home.sh create "$LAB" >/dev/null
export FM_HOME=$LAB HOME=$LAB/user-home CLAUDE_CONFIG_DIR=
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS
mkdir -p "$HOME"; printf 'codex\n' > "$LAB/config/crew-harness"
for p in billing normal; do
  git init -q -b main "$LAB/projects/$p"; echo x > "$LAB/projects/$p/README.md"
  git -C "$LAB/projects/$p" add README.md; git -C "$LAB/projects/$p" -c user.name=t -c user.email=t@example.invalid commit -qm init
done
cat > "$LAB/data/projects.md" <<'REG'
- billing [no-mistakes +local-ci] - billing-blocked (added 2026-12-03)
- normal [direct-PR] - normal (added 2026-12-03)
REG
fill() { sed -i '' -e 's/{TASK}/Toy task./' -e 's/{FIRSTMATE_SPEC}/Toy spec./' "$LAB/data/$1/brief.md"; }
echo "== registry billing=+local-ci, brief scaffolded WITHOUT --local-ci =="
bin/fm-brief.sh lc-a billing --mode no-mistakes; fill lc-a
bin/fm-spawn.sh lc-a "$LAB/projects/billing" --mode no-mistakes --yolo off 2>&1 | tail -3; echo "exit=${PIPESTATUS[0]}"
echo "task record published? $( [ -e "$LAB/state/lc-a.meta" ] && echo yes || echo no)"
echo "== registry normal (no token), brief scaffolded WITH --local-ci on =="
bin/fm-brief.sh lc-b normal --mode direct-PR --local-ci on; fill lc-b
bin/fm-spawn.sh lc-b "$LAB/projects/normal" --mode direct-PR --yolo off 2>&1 | tail -3; echo "exit=${PIPESTATUS[0]}"
echo "task record published? $( [ -e "$LAB/state/lc-b.meta" ] && echo yes || echo no)"
