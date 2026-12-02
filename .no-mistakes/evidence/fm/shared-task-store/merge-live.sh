#!/usr/bin/env bash
# Live merge scenario: four per-home lists (main, monbot-mate, sandbox-mate, prep-mate)
# folded into the one shared list by the shipped bin/fm-backlog-merge.sh.
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
unset FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE FM_HOME NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS
toml() { printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 10\n' > "$1/.tasks.toml"; }
mkhome() { "$ROOT/bin/fm-lab-home.sh" create "$1" >/dev/null; mkdir -p "$1/bin"; printf '# Firstmate\n' > "$1/AGENTS.md"; toml "$1"; }
MAIN=$LAB/main; mkhome "$MAIN"; : > "$MAIN/data/secondmates.md"
mkmate() { local h=$LAB/$1; mkhome "$h"; printf '%s\n' "$2" > "$h/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$h/.fm-secondmate-parent"
  printf -- '- %s - %s work (home: %s; scope: %s work; projects: alpha; added 2026-07-09)\n' "$2" "$2" "$h" "$2" >> "$MAIN/data/secondmates.md"; printf '%s\n' "$h"; }
MB=$(mkmate monbot-mate monbot); SB=$(mkmate sandbox-mate sandbox); PR=$(mkmate prep-mate prep)
cat > "$MAIN/data/backlog.md" <<'B'
## In flight
- [ ] main-live - main work in flight (since 2026-11-20)

## Queued
- [ ] retry-policy - decide the retry policy (since 2026-11-01)
  Main notes on retry.
- [ ] dash-fix - fix the dashboard chart (since 2026-11-01)
- [ ] same-task - identical in main and monbot (since 2026-11-01)
  Same body.

## Done
B
cat > "$MB/data/backlog.md" <<'B'
## In flight

## Queued
- [ ] retry-policy - monbot view of the retry policy (since 2026-11-05)
  Captain told monbot directly: pick B, exponential backoff.
- [ ] same-task - identical in main and monbot (since 2026-11-01)
  Same body.
- [ ] mb-alerts - tune monbot alerts (since 2026-11-05) (hold: which pager) (hold-kind: captain)
- [ ] mb-cleanup - clean old monitors (since 2026-11-05)

## Done
- [x] mb-old - shipped monitor v1 (done 2026-10-01)
B
cat > "$SB/data/backlog.md" <<'B'
## In flight
- [ ] sb-live - sandbox experiment running (since 2026-11-10)

## Queued
- [ ] dash-fixes - Fix the dashboard chart (since 2026-11-10)
- [ ] sb-next - next sandbox idea (since 2026-11-10) blocked-by: sb-live
- [ ] dash-fix - sandbox take on the dashboard chart (since 2026-11-10) (hold: pick chart lib) (hold-kind: captain)

## Done
B
cat > "$PR/data/backlog.md" <<'B'
## In flight
- [ ] main-live - prep copy of main's in-flight task (since 2026-11-21)

## Queued
- [ ] prep-a - prepare release notes (since 2026-11-12)

## Done
B
snap() { for f in "$MAIN" "$MB" "$SB" "$PR"; do cat "$f/data/backlog.md" "$f/data/done-archive.md" "$f/data/backlog-owners.tsv" 2>/dev/null; done | shasum | cut -c1-12; }
ids() { bash -c '. "$1"; fm_shared_backlog_row_ids "$2"' _ "$ROOT/bin/fm-shared-backlog-lib.sh" "$1"; }
echo "task rows before: main=$(ids "$MAIN/data/backlog.md" | wc -l | tr -d ' ') monbot=$(ids "$MB/data/backlog.md" | wc -l | tr -d ' ') sandbox=$(ids "$SB/data/backlog.md" | wc -l | tr -d ' ') prep=$(ids "$PR/data/backlog.md" | wc -l | tr -d ' ')"
B1=$(snap); echo "checksum of all lists before dry run: $B1"
echo; echo '$ [main] fm-backlog-merge.sh            (default = dry run)'
(cd "$MAIN" && FM_HOME="$MAIN" FM_BACKLOG_MERGE_STAMP=demo "$ROOT/bin/fm-backlog-merge.sh" 2>&1); echo "  -> exit=$?"
B2=$(snap); echo "checksum after dry run: $B2 (unchanged: $([ "$B1" = "$B2" ] && echo yes || echo NO))"
[ -e "$MAIN/data/backlog-owners.tsv" ] && echo "owners file written by dry run: YES" || echo "owners file written by dry run: no"
echo; echo '$ [main] fm-backlog-merge.sh --apply'
(cd "$MAIN" && FM_HOME="$MAIN" FM_BACKLOG_MERGE_STAMP=demo "$ROOT/bin/fm-backlog-merge.sh" --apply 2>&1); echo "  -> exit=$?"
echo; echo "--- shared list after apply ---"; cat "$MAIN/data/backlog.md"
echo "--- owners ---"; cat "$MAIN/data/backlog-owners.tsv"
echo "--- duplicate ids in shared list: [$(ids "$MAIN/data/backlog.md" | sort | uniq -d | tr '\n' ' ')]"
echo "--- prep-mate own list (conflict kept for a human) ---"; cat "$PR/data/backlog.md"
echo "--- main archive ---"; cat "$MAIN/data/done-archive.md" 2>/dev/null || echo "(none)"
echo; echo '$ [monbot-mate] fm-tasks-axi.sh list'; (cd "$MB" && FM_HOME="$MB" "$ROOT/bin/fm-tasks-axi.sh" list 2>&1)
echo; echo '$ [monbot-mate] fm-tasks-axi.sh show retry-policy --full'; (cd "$MB" && FM_HOME="$MB" "$ROOT/bin/fm-tasks-axi.sh" show retry-policy --full 2>&1); echo "  -> exit=$?"
echo; echo '$ [main] fm-tasks-axi.sh show retry-policy --full'; (cd "$MAIN" && FM_HOME="$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show retry-policy --full 2>&1)
echo; echo '$ [main] fm-tasks-axi.sh show mb-alerts'; (cd "$MAIN" && FM_HOME="$MAIN" "$ROOT/bin/fm-tasks-axi.sh" show mb-alerts 2>&1) | grep -E "id:|held:|hold_reason"; echo; echo "\$ [sandbox-mate] fm-tasks-axi.sh list   (after merge; its conflicting dash-fix stays in its own list until settled)"; (cd "$SB" && FM_HOME="$SB" "$ROOT/bin/fm-tasks-axi.sh" list 2>&1); echo "--- sandbox-mate own list ---"; cat "$SB/data/backlog.md"
A1=$(cat "$MAIN/data/backlog.md" "$MAIN/data/backlog-owners.tsv" "$MAIN/data/done-archive.md" 2>/dev/null | shasum | cut -c1-12)
echo; echo '$ [main] fm-backlog-merge.sh --apply   (rerun)'
(cd "$MAIN" && FM_HOME="$MAIN" FM_BACKLOG_MERGE_STAMP=demo "$ROOT/bin/fm-backlog-merge.sh" --apply 2>&1); echo "  -> exit=$?"
A2=$(cat "$MAIN/data/backlog.md" "$MAIN/data/backlog-owners.tsv" "$MAIN/data/done-archive.md" 2>/dev/null | shasum | cut -c1-12)
echo "shared store unchanged by rerun: $([ "$A1" = "$A2" ] && echo yes || echo NO)"
echo; echo '$ [sandbox-mate] fm-backlog-merge.sh --dry-run   (adversarial: not from primary)'
(cd "$SB" && FM_HOME="$SB" "$ROOT/bin/fm-backlog-merge.sh" --dry-run 2>&1); echo "  -> exit=$?"
