. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
# fresh world: remote repo, local clone, lab home, knobs
reset_world() {  # [registry posture]
  rm -rf "$W/remote.git" "$W/seed" "$W/lab" "$W/emu-run"/{knobs,merged}.json "$W/emu-run/requests.log"
  mkdir -p "$W/emu-run" "$W/home" "$W/tmp"
  git init -q --bare -b main "$W/remote.git"
  git clone -q "$W/remote.git" "$W/seed" 2>/dev/null
  git -C "$W/seed" checkout -q -b main 2>/dev/null
  printf 'rule 1\n' > "$W/seed/AGENTS.md"; git -C "$W/seed" add -A; git -C "$W/seed" commit -qm base; git -C "$W/seed" push -q origin main
  for n in 12 13; do
    git -C "$W/seed" checkout -q -b "instr-gate/u$n" main
    printf 'rule from u%s\n' "$n" > "$W/seed/rule-u$n.md"; git -C "$W/seed" add -A; git -C "$W/seed" commit -qm "u$n"; git -C "$W/seed" push -q origin "instr-gate/u$n"
  done
  "$ROOT/bin/fm-lab-home.sh" create "$W/lab" >/dev/null
  git clone -q "$W/remote.git" "$W/lab/projects/agentic-setup"
  git -C "$W/lab/projects/agentic-setup" remote set-url origin https://github.com/acme/agentic-setup.git
  printf -- '- agentic-setup %s - rule files (added 2026-01-01)\n' "${1:-[direct-PR +yolo]}" > "$W/lab/data/projects.md"
  echo '{}' > "$W/emu-run/knobs.json"
}
knobs() { printf '%s\n' "$1" > "$W/emu-run/knobs.json"; }
head_of() { git -C "$W/remote.git" rev-parse "refs/heads/instr-gate/u$1"; }
merge() { run "$ROOT/bin/fm-pr-merge.sh" "$@"; }
run() {
  local rc=0 shown
  shown=$(printf '%q ' "$@"); shown=${shown//"$ROOT"\//}; shown=${shown//"$W"/\$W}
  printf '\n$ %s\n' "$shown"
  "$@" > "$W/out" 2>&1 || rc=$?
  sed "s|$W|\$W|g; s|$ROOT/||g" "$W/out"
  printf '[exit %s]\n' "$rc"
}
state() {
  printf -- '--- remote main: '; git -C "$W/remote.git" log -1 --format='%h %s' main
  printf -- '--- ledger: '; cat "$W/lab/data/taskless-merges.log" 2>/dev/null || echo '(none)'
  printf -- '--- wake queue: '; cut -f3- "$W/lab/state/.wake-queue" 2>/dev/null || echo '(none)'
  printf -- '--- forge requests: '; if [ -s "$W/emu-run/requests.log" ]; then echo; sed 's/^/      /' "$W/emu-run/requests.log"; else echo '(none)'; fi
}
merges_sent() { printf -- '--- merge mutations sent to forge: %s\n' "$(cat "$W/emu-run/requests.log" 2>/dev/null | grep -c mergePullRequest)"; }
