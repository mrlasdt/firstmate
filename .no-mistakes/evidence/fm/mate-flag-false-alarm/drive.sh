#!/usr/bin/env bash
# Live drive: real lab main home + real seeded secondmate homes, real
# fm-captain-hold.sh holds publishing to the parent channel, real snapshot.
set -u
WT=${WT:?}; BIN=${BIN:-$WT/bin}; LAB=${LAB:?}; MATES=${MATES:?}
cd "$WT"
export TMUX_TMPDIR=$("$WT/bin/fm-lab-home.sh" tmux-dir "$LAB")
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX
seed_mate() {  # <id>
  local id=$1 mate="$MATES/$1"
  mkdir -p "$mate"
  cp "$WT/AGENTS.md" "$mate/AGENTS.md"
  ln -s "$BIN" "$mate/bin"
  FM_HOME="$LAB" FM_SECONDMATE_CHARTER="lab $id domain" FM_SECONDMATE_SCOPE="lab $id" \
    "$WT/bin/fm-home-seed.sh" "$id" "$mate" --no-projects >/dev/null || { echo "seed $id failed"; exit 1; }
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$mate/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$mate/.tasks.toml"
  printf '%s\n' "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$mate" "project=$mate" \
    harness=claude kind=secondmate mode=secondmate yolo=off "home=$mate" projects= > "$LAB/state/$id.meta"
}
mate_axi() { local id=$1; shift; (cd "$MATES/$id" && FM_HOME="$MATES/$id" tasks-axi "$@") >/dev/null; }
hold() { local id=$1 task=$2; FM_HOME="$MATES/$id" "$WT/bin/fm-captain-hold.sh" hold "$task" --reason "captain call pending" 2>&1 | sed "s/^/  [$id hold] /"; }

# prep: a mate working by itself (own in-flight task, no worker) with one
# decision held for the captain.
seed_mate prep
mate_axi prep add solo-refactor "Refactor the prep pipeline by myself" --kind ship --start
mate_axi prep add proto-s3-measure "Measure slice 3" --kind ship
hold prep proto-s3-measure
# drift: the parent line says a captain hold is open, but the home now holds
# the task for a non-captain reason (real disagreement).
seed_mate drift
mate_axi drift add parked-work "Parked work" --kind ship
hold drift parked-work
mate_axi drift unhold parked-work
mate_axi drift hold parked-work --reason "parked for later" --kind parked
# blocked: parent line open, home task now only blocked on a dependency.
seed_mate blocked
mate_axi blocked add dep-x "Dependency" --kind ship
mate_axi blocked add blocked-work "Blocked work" --kind ship
hold blocked blocked-work
mate_axi blocked unhold blocked-work
mate_axi blocked block blocked-work --by dep-x
for id in prep drift blocked; do
  FM_HOME="$MATES/$id" "$WT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 || echo "summary refresh $id failed"
done
echo "== parent channel lines (written by fm-captain-hold.sh into the lab main home) =="
for id in prep drift blocked; do echo "--- $LAB/state/$id.status"; cat "$LAB/state/$id.status"; done
echo "== mate backlogs =="
for id in prep drift blocked; do echo "--- $id"; grep -E '^- \[' "$MATES/$id/data/backlog.md"; done
