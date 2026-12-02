#!/usr/bin/env bash
# <root> : run that checkout's real fleet + bearings snapshot against the lab home
set -u; ROOTDIR=$1
export TMUX_TMPDIR=$("$ROOTDIR/bin/fm-lab-home.sh" tmux-dir "$LAB")
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX
cd "$ROOTDIR"
FM_HOME="$LAB" "$ROOTDIR/bin/fm-fleet-snapshot.sh" --json > "$OUT.fleet.json"; echo "fleet exit=$?"
FM_HOME="$LAB" "$ROOTDIR/bin/fm-bearings-snapshot.sh" --json > "$OUT.bearings.json"; echo "bearings exit=$?"
jq -r '.secondmate_current.records[] | "\(.id): state=\(.current.state) contradiction=\(.contradiction) " + ([.parent_event.reconciliation.decisions[] | "\(.key)=\(.verdict)"] | join(" "))' "$OUT.fleet.json"
echo "-- bearings secondmates[] (what the pane/board read) --"
jq -r '.secondmates[] | "\(.id): state=\(.state) contradiction=\(.contradiction) doing=\(.doing)"' "$OUT.bearings.json"
