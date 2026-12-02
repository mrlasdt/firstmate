#!/usr/bin/env bash
# Live scenario driver: runs the shipped firstmate scripts against a disposable
# lab home (one primary "main" plus local mates) and prints a transcript.
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
unset FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE FM_HOME NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS
SCAFFOLD=$'## In flight\n\n## Queued\n\n## Done\n'
toml() { printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 10\n' > "$1/.tasks.toml"; }
mkhome() { "$ROOT/bin/fm-lab-home.sh" create "$1" >/dev/null; mkdir -p "$1/bin"; printf '# Firstmate\n' > "$1/AGENTS.md"; toml "$1"; printf '%s' "$SCAFFOLD" > "$1/data/backlog.md"; }
MAIN=$LAB/main; mkhome "$MAIN"; : > "$MAIN/data/secondmates.md"
mkmate() { # name id [kind]
  local h=$LAB/$1; mkhome "$h"; printf '%s\n' "$2" > "$h/.fm-secondmate-home"
  case "${3:-local}" in
    local) printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$h/.fm-secondmate-parent" ;;
    broken) printf 'schema=nonsense\n' > "$h/.fm-secondmate-parent" ;;
  esac
  printf -- '- %s - %s work (home: %s; scope: %s work; projects: alpha; added 2026-07-09)\n' "$2" "$2" "$h" "$2" >> "$MAIN/data/secondmates.md"
  printf '%s\n' "$h"; }
tx() { local h=$1; shift; (cd "$h" && FM_HOME="$h" "$ROOT/bin/fm-tasks-axi.sh" "$@"); }
run() { echo "\$ [$(basename "$1")] ${*:2}"; local h=$1; shift; (cd "$h" && FM_HOME="$h" "$@") 2>&1; echo "  -> exit=$?"; }
hdr() { echo; echo "=================== $* ==================="; }
SCEN=${2:-all}

if [ "$SCEN" = all ] || [ "$SCEN" = decision ]; then
hdr "S1 decision made with monbot-mate directly reaches main (one record)"
MB=$(mkmate monbot-mate monbot)
run "$MB" "$ROOT/bin/fm-captain-hold.sh" hold mb-pick --title "Pick the retry policy" --reason "captain must pick A or B" --repo alpha
run "$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show mb-pick --full
printf 'Chosen: B - exponential backoff, cap 5 tries\n' > "$LAB/answer.txt"
echo "# captain answers in the MATE home, not in main"
run "$MB" "$ROOT/bin/fm-captain-hold.sh" answer mb-pick --release --decision-file "$LAB/answer.txt"
echo "# main reads the same record"
run "$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show mb-pick --full
echo "# only ONE backlog file holds the task:"
grep -l 'mb-pick' "$MAIN/data/backlog.md" "$MB/data/backlog.md"
echo "owners.tsv:"; cat "$MAIN/data/backlog-owners.tsv"
fi

if [ "$SCEN" = all ] || [ "$SCEN" = filter ]; then
hdr "S2 each mate loads only its own part (filter), main sees everything"
SB=$(mkmate sandbox-mate sandbox); PR=$(mkmate prep-mate prep)
tx "$MAIN" add main-a "Main task A" --kind ship --repo alpha >/dev/null
tx "$SB" add sb-a "Sandbox task A" --kind ship --repo alpha >/dev/null
tx "$PR" add prep-a "Prep task A" --kind ship --repo alpha >/dev/null
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" list
run "$PR" "$ROOT/bin/fm-tasks-axi.sh" ready
run "$MAIN" "$ROOT/bin/fm-tasks-axi.sh" list
echo "# sandbox-mate fleet snapshot backlog ids:"
(cd "$SB" && FM_HOME="$SB" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) | jq -c '[.backlog.records[].id]'
echo "# main fleet snapshot backlog ids:"
(cd "$MAIN" && FM_HOME="$MAIN" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) | jq -c '[.backlog.records[].id]'

hdr "S3 adversarial: a mate tries to write another owner's task"
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" start prep-a
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" hold main-a --reason sneaky --kind captain
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" mv sb-a prep-a --to done
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" render
echo "# prep-a and main-a after the attempts (main view):"
run "$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show prep-a
run "$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show main-a

hdr "S4 foreign blocker shown read-only, never counted as mate's own work"
tx "$MAIN" add main-q "Main queued blocker" --kind ship --repo alpha >/dev/null
tx "$SB" add sb-after "Sandbox after main-q" --kind ship --repo alpha --blocked-by main-q >/dev/null
run "$SB" "$ROOT/bin/fm-tasks-axi.sh"
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" show sb-after
run "$SB" "$ROOT/bin/fm-tasks-axi.sh" ready
fi

if [ "$SCEN" = all ] || [ "$SCEN" = handoff ]; then
hdr "S5 handoff to a mate keeps and names a link owned by a third mate"
BV=$(mkmate bv1-mate bv1); BE=$(mkmate beta-mate beta)
tx "$MAIN" add m "Main blocker m" --kind ship --repo alpha >/dev/null
tx "$BV" add q "bv1 task q" --kind ship --repo alpha --blocked-by m >/dev/null
printf 'window=firstmate:fm-beta\nkind=secondmate\nharness=claude\nbackend=tmux\nhome=%s\nworktree=%s\n' "$BE" "$BE" > "$MAIN/state/beta.meta"
mkdir -p "$LAB/fakebin"; printf '#!/bin/sh\nexit 0\n' > "$LAB/fakebin/tmux"; chmod +x "$LAB/fakebin/tmux"
echo "# (tmux stubbed only so the post-handoff wake ping goes nowhere; the owner change is real)"
(cd "$MAIN" && PATH="$LAB/fakebin:$PATH" FM_HOME="$MAIN" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-backlog-handoff.sh" beta m 2>&1); echo "  -> exit=$?"
echo "owners.tsv:"; cat "$MAIN/data/backlog-owners.tsv"
run "$BV" "$ROOT/bin/fm-tasks-axi.sh" show q
run "$BE" "$ROOT/bin/fm-tasks-axi.sh" list
fi

if [ "$SCEN" = all ] || [ "$SCEN" = inbox ]; then
hdr "S6 adversarial: inbox status in a mate with an unreadable parent record"
BR=$(mkmate broken-mate brk broken)
run "$BR" "$ROOT/bin/fm-inbox.sh" status
echo "# compare: healthy local mate inbox status backlog section"
OK=$(mkmate ok-mate okm); tx "$OK" add ok-a "OK task" --kind ship --repo alpha >/dev/null
run "$OK" "$ROOT/bin/fm-inbox.sh" status
echo "# compare: a primary home with no backlog file"
NB=$LAB/nobacklog; mkhome "$NB"; rm "$NB/data/backlog.md"
run "$NB" "$ROOT/bin/fm-inbox.sh" status
fi
