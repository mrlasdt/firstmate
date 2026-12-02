#!/usr/bin/env bash
set -u
WT=${WT:?}; LAB=${LAB:?}; MATES=${MATES:?}; BIN=$WT/bin
cd "$WT"
export TMUX_TMPDIR=$("$WT/bin/fm-lab-home.sh" tmux-dir "$LAB")
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX
seed_mate() {
  local id=$1 mate="$MATES/$1"
  mkdir -p "$mate"; cp "$WT/AGENTS.md" "$mate/AGENTS.md"; ln -s "$BIN" "$mate/bin"
  FM_HOME="$LAB" FM_SECONDMATE_CHARTER="lab $id domain" FM_SECONDMATE_SCOPE="lab $id" \
    "$WT/bin/fm-home-seed.sh" "$id" "$mate" --no-projects >/dev/null || { echo "seed $id failed"; exit 1; }
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$mate/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$mate/.tasks.toml"
  printf '%s\n' "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$mate" "project=$mate" \
    harness=claude kind=secondmate mode=secondmate yolo=off "home=$mate" projects= > "$LAB/state/$id.meta"
}
mate_axi() { local id=$1; shift; (cd "$MATES/$id" && FM_HOME="$MATES/$id" tasks-axi "$@") >/dev/null; }
hold() { local id=$1 task=$2; FM_HOME="$MATES/$id" "$WT/bin/fm-captain-hold.sh" hold "$task" --reason "captain call pending" 2>&1 | sed "s/^/  [$id hold] /"; }
# prep: the captain answers proto-s3-measure (release), then the mate holds it again -> occurrence 2.
printf 'Go ahead and measure.\n' > /tmp/fmlive-scripts/answer.txt
FM_HOME="$MATES/prep" "$WT/bin/fm-captain-hold.sh" answer proto-s3-measure --decision-file /tmp/fmlive-scripts/answer.txt --release 2>&1 | sed 's/^/  [prep answer] /'
hold prep proto-s3-measure
# gone: held through the script, then closed directly behind the channel's back.
seed_mate gone
mate_axi gone add closed-call "Closed call" --kind ship
hold gone closed-call
mate_axi gone done closed-call
# ids: real holds on build-2 and deploy, plus stale parent lines naming look-alike tasks.
seed_mate ids
mate_axi ids add build-2 "Build two" --kind ship
mate_axi ids add deploy "Deploy" --kind ship
hold ids build-2
hold ids deploy
printf 'needs-decision [key=captain-hold-build-1]: captain hold build: stale look-alike\n' >> "$LAB/state/ids.status"
printf 'needs-decision [key=captain-hold-deploy-prod-1]: captain hold deploy-prod: stale look-alike\n' >> "$LAB/state/ids.status"
for id in prep gone ids; do FM_HOME="$MATES/$id" "$WT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 || echo "refresh $id failed"; done
echo "== parent channel lines =="
for id in prep gone ids; do echo "--- $id.status"; cat "$LAB/state/$id.status"; done
echo "== mate backlogs =="
for id in prep gone ids; do echo "--- $id"; grep -E '^- \[' "$MATES/$id/data/backlog.md"; done
