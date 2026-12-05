#!/usr/bin/env bash
# Live drive of the real fm-watch.sh against a disposable lab home and a private
# lab tmux server. Usage: drive.sh <repo-root> <scenario> <run-secs>
# scenarios: undated | dated-future | dated-past | released | dead-undated | dead-past-away | nohold
set -u
ROOTDIR=$1 SCEN=$2 SECS=${3:-25}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOTDIR/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 9
TDIR=$("$ROOTDIR/bin/fm-lab-home.sh" tmux-dir "$LAB") || exit 9
SOCK="$TDIR/tmux-$(id -u)/fm-lab"
T() { TMUX_TMPDIR="$TDIR" tmux -L fm-lab "$@"; }
cleanup() {
  [ -n "${WPID:-}" ] && kill "$WPID" 2>/dev/null
  [ -S "$SOCK" ] && T kill-server 2>/dev/null
  "$ROOTDIR/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1
  rm -rf "$LAB"
}
trap cleanup EXIT

# The lane: a real pane holding a static frame. A live agent stand-in keeps a
# non-shell foreground process; a dead one leaves a bare shell behind.
case "$SCEN" in
  dead-*) T new-session -d -s lab -n fm-wedge "bash --norc --noprofile" ;;
  *)      T new-session -d -s lab -n fm-wedge "sleep 100000" ;;
esac
sleep 1
case "$SCEN" in dead-*) T send-keys -t lab:fm-wedge 'clear; PS1=""; echo waiting at the gate' Enter; sleep 1 ;; esac
WIN=lab:fm-wedge
printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$WIN" > "$LAB/state/wedge.meta"
printf 'working: answering the dialog\n' > "$LAB/state/wedge.status"

# The backlog and the captain hold, through the real tools.
cat > "$LAB/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
done_keep = 10
TOML
printf '## In flight\n\n## Queued\n\n## Done\n' > "$LAB/data/backlog.md"
(cd "$LAB" && tasks-axi add wedge 'stuck at a captain-only dialog' --file data/backlog.md) >/dev/null || exit 9
H() { FM_HOME="$LAB" "$ROOTDIR/bin/fm-captain-hold.sh" "$@"; }
NOW_ARG=()
case "$SCEN" in
  undated|released|dead-undated) H hold wedge --reason 'awaiting the captain on the dialog' >/dev/null || exit 9 ;;
  dated-future) H hold wedge --reason 'awaiting the captain on the dialog' --until 2027-01-15 >/dev/null || exit 9 ;;
  dated-past|dead-past-away|past-away)
    # Recorded with a future date, then the watcher's injectable clock is set past it.
    H hold wedge --reason 'awaiting the captain on the dialog' --until 2026-12-10 >/dev/null || exit 9
    NOW_ARG=(FM_WATCH_NOW_EPOCH=1797033600) ;;  # 2026-12-11 00:00 UTC
  nohold) ;;
esac
if [ "$SCEN" = released ]; then
  printf 'Keep the dialog default.\n' > "$LAB/decision.txt"
  H answer wedge --decision-file "$LAB/decision.txt" --release >/dev/null || exit 9
fi
case "$SCEN" in *-away) true ;; *) false ;; esac && {
  FM_HOME="$LAB" "$ROOTDIR/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || exit 9
}
ls "$LAB/state" | grep -i -E "afk|away" | sed "s/^/away record: /"
echo "--- backlog row (tasks-axi show wedge):"
(cd "$LAB" && tasks-axi show wedge 2>&1 | grep -E '^  (state|held|hold_kind|hold_until):')
echo "--- fm-captain-hold.sh open wedge --identity --until (exit and output):"
H open wedge --identity --until; echo "exit=$?"

# The active no-mistakes run the lane belongs to (verdict hook).
cat > "$LAB/crew-state.sh" <<'EOF'
#!/usr/bin/env bash
echo 'state: working · source: run-step · ci running'
EOF
chmod +x "$LAB/crew-state.sh"

echo "--- watcher run ($SCEN, up to ${SECS}s, FM_STALE_ESCALATE_SECS=3, FM_PAUSE_RESURFACE_SECS=5):"
start=$(date +%s)
env -u NO_MISTAKES_GATE -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE \
  -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  TMUX="$SOCK,0,0" TMUX_TMPDIR="$TDIR" FM_HOME="$LAB" ${NOW_ARG[@]+"${NOW_ARG[@]}"} \
  FM_CREW_STATE_BIN="$LAB/crew-state.sh" FM_STALE_ESCALATE_SECS=3 FM_PAUSE_RESURFACE_SECS=5 \
  FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$ROOTDIR/bin/fm-watch.sh" > "$LAB/watch.out" 2> "$LAB/watch.err" &
WPID=$!
while kill -0 "$WPID" 2>/dev/null && [ $(( $(date +%s) - start )) -lt "$SECS" ]; do sleep 1; done
if kill -0 "$WPID" 2>/dev/null; then
  echo "watcher still running after ${SECS}s: no wake delivered"
  kill "$WPID"; wait "$WPID" 2>/dev/null
else
  wait "$WPID"; rc=$?; echo "watcher exited after $(( $(date +%s) - start ))s with a wake (exit=$rc)"
fi
WPID=
echo "--- watcher stdout (what firstmate would be woken with):"
cat "$LAB/watch.out"
echo "--- wake queue rows for the lane:"
awk -F '\t' '$4 ~ /fm-wedge/' "$LAB/state/.wake-queue" 2>/dev/null
echo "--- triage log lines for the lane:"
grep -F 'fm-wedge' "$LAB/state/.watch-triage.log" 2>/dev/null | sed 's/^/  /' | tail -12
echo "--- watcher stderr:"
tail -5 "$LAB/watch.err"
