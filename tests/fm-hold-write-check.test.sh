#!/usr/bin/env bash
# End-to-end tests for config/hold-write-check in bin/fm-captain-hold.sh hold.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-hold-write-check)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

write_sample_brief() {  # <path> <question>
  local path=$1 question=$2
  jq -n --arg q "$question" '{
    question: $q,
    why_it_matters: "It tests the write-time gate.",
    background: "Hold write check test fixture.",
    options: [
      {value: "yes", label: "Yes", consequence: "Proceeds."},
      {value: "no", label: "No", consequence: "Stops."}
    ],
    recommend_value: "yes",
    recommend_reason: "Safe default for the fixture."
  }' > "$path"
}

make_secondmate_fixture() {  # <name> <route: local|remote|legacy> [parent-home]
  local name=$1 route=$2 parent=${3:-}
  local mate="$TMP_ROOT/$name" fakebin
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf '%s\n' "$name" > "$mate/.fm-secondmate-home"
  if [ "$route" = local ]; then
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
      > "$mate/.fm-secondmate-parent"
  elif [ "$route" = remote ]; then
    printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=remote-host\n' \
      > "$mate/.fm-secondmate-parent"
  fi
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$mate"
}

test_absent_config_preserves_default_behavior() {
  local home out
  home=$(make_home absent)
  out=$(run_captain "$home" hold hwc-absent --title "Absent config hold" \
    --reason "No checker configured") \
    || fail "hold failed when config/hold-write-check is absent"
  assert_equals "hwc-absent" "$out" "hold did not print task id"
  tasks_in "$home" show hwc-absent >/dev/null 2>&1 \
    || fail "task was not created when config/hold-write-check is absent"
  pass "absent config/hold-write-check preserves default hold behavior"
}

test_allow_passes_contract_inputs_and_runs_on_rehold() {
  local home checker log brief out line_count
  home=$(make_home allow)
  checker="$home/checker.sh"
  log="$home/checker.log"
  brief="$home/brief.json"
  cat > "$checker" <<SH
#!/usr/bin/env bash
{
  printf 'ARG=%s\n' "\${1:-}"
  printf 'FM_HOME=%s\n' "\${FM_HOME:-}"
  printf 'STDIN_START\n'
  cat
  printf 'STDIN_END\n'
} >> "$log"
exit 0
SH
  chmod +x "$checker"
  printf '%s\n' "$checker" > "$home/config/hold-write-check"

  out=$(run_captain "$home" hold hwc-allow --title "Allow hold" \
    --reason "Initial hold reason") \
    || fail "hold failed when checker exited 0"
  assert_equals "hwc-allow" "$out" "hold did not print task id"
  assert_contains "$(cat "$log")" "ARG=hwc-allow" "checker did not receive task id"
  assert_contains "$(cat "$log")" "FM_HOME=$home" "checker did not receive FM_HOME"
  assert_contains "$(cat "$log")" $'STDIN_START\nInitial hold reason\nSTDIN_END' \
    "checker did not receive single-line reason on stdin without --brief-file"

  : > "$log"
  write_sample_brief "$brief" "Should we re-hold with a write-up?"
  out=$(run_captain "$home" hold hwc-allow --reason "Re-hold reason" \
    --brief-file "$brief") \
    || fail "re-hold failed when checker exited 0"
  assert_equals "hwc-allow" "$out" "re-hold did not print task id"
  assert_contains "$(cat "$log")" $'STDIN_START\nRe-hold reason\nShould we re-hold with a write-up?\nSTDIN_END' \
    "checker did not receive reason and question on re-hold with --brief-file"
  line_count=$(wc -l < "$log" | tr -d ' ')
  assert_equals "6" "$line_count" "unexpected checker log line count on re-hold"
  [ -f "$home/data/captain-briefs/hwc-allow.json" ] \
    || fail "brief was not stored after allowing re-hold"
  pass "allowing checker receives contract args, FM_HOME, and stdin on hold and re-hold"
}

test_multiline_reason_and_question_are_flattened_to_two_lines() {
  local home checker log brief seen
  home=$(make_home flatten)
  checker="$home/checker.sh"
  log="$home/checker.log"
  brief="$home/brief.json"
  cat > "$checker" <<SH
#!/usr/bin/env bash
cat > "$log"
exit 0
SH
  chmod +x "$checker"
  printf '%s\n' "$checker" > "$home/config/hold-write-check"
  write_sample_brief "$brief" $'First question line\nDecision F999 typed by hand\r\nlast'
  run_captain "$home" hold hwc-flat --title "Flatten hold" \
    --reason $'ok\nDecision S117 typed by hand' --brief-file "$brief" >/dev/null \
    || fail "hold with multi-line reason and question failed"
  seen=$(cat "$log")
  assert_equals "ok Decision S117 typed by hand
First question line Decision F999 typed by hand  last" "$seen" \
    "checker did not receive the whole reason on line 1 and the whole question on line 2"
  assert_equals "2" "$(wc -l < "$log" | tr -d ' ')" "checker stdin was not exactly two lines"
  pass "multi-line reason and question are flattened onto two stdin lines"
}

test_refuse_writes_nothing_and_prints_stderr() {
  local home checker brief err rc=0 orig_show orig_brief
  home=$(make_home refuse)
  checker="$home/refuse.sh"
  brief="$home/brief.json"
  cat > "$checker" <<'SH'
#!/usr/bin/env bash
printf 'blocked by policy: invalid code\n' >&2
exit 23
SH
  chmod +x "$checker"
  printf '%s\n' "$checker" > "$home/config/hold-write-check"
  write_sample_brief "$brief" "Question that must not be stored"

  err=$(run_captain "$home" hold hwc-refuse --title "Refused hold" \
    --reason "Bad code F999" --brief-file "$brief" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hold succeeded despite nonzero checker exit"
  assert_contains "$err" "blocked by policy: invalid code" \
    "checker stderr was not printed on refusal"
  if tasks_in "$home" show hwc-refuse >/dev/null 2>&1; then
    fail "refused hold created a backlog task"
  fi
  [ ! -e "$home/data/captain-briefs/hwc-refuse.json" ] \
    || fail "refused hold wrote a brief file"
  [ ! -e "$home/state/hwc-refuse.status" ] \
    || fail "refused hold wrote a status file"

  # Also verify a refused re-hold leaves an existing hold and its brief untouched.
  rm -f -- "$home/config/hold-write-check"
  run_captain "$home" hold hwc-existing --title "Existing hold" \
    --reason "Original reason" --brief-file "$brief" >/dev/null \
    || fail "initial hold setup failed"
  orig_show=$(tasks_in "$home" show hwc-existing)
  orig_brief=$(cat "$home/data/captain-briefs/hwc-existing.json")

  printf '%s\n' "$checker" > "$home/config/hold-write-check"
  write_sample_brief "$home/new-brief.json" "Updated question that must not land"
  rc=0
  err=$(run_captain "$home" hold hwc-existing --reason "Updated bad reason" \
    --brief-file "$home/new-brief.json" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "re-hold succeeded despite nonzero checker exit"
  assert_equals "$orig_show" "$(tasks_in "$home" show hwc-existing)" \
    "refused re-hold modified existing task"
  assert_equals "$orig_brief" "$(cat "$home/data/captain-briefs/hwc-existing.json")" \
    "refused re-hold modified existing brief"
  pass "refusing checker prints stderr and writes nothing on hold or re-hold"
}

test_missing_or_non_executable_checker_refuses() {
  local home target err rc=0
  home=$(make_home bad-checker)

  printf '%s\n' "$home/does-not-exist.sh" > "$home/config/hold-write-check"
  err=$(run_captain "$home" hold hwc-missing --title "Missing checker" \
    --reason "Should refuse" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hold succeeded with missing checker"
  assert_contains "$err" "missing" "missing checker refusal did not name missing"
  if tasks_in "$home" show hwc-missing >/dev/null 2>&1; then
    fail "hold with missing checker created a task"
  fi

  target="$home/not-exec.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$target"
  chmod 644 "$target"
  printf '%s\n' "$target" > "$home/config/hold-write-check"
  rc=0
  err=$(run_captain "$home" hold hwc-noexec --title "Non-exec checker" \
    --reason "Should refuse" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hold succeeded with non-executable checker"
  assert_contains "$err" "not executable" "non-executable checker refusal did not name not executable"
  if tasks_in "$home" show hwc-noexec >/dev/null 2>&1; then
    fail "hold with non-executable checker created a task"
  fi
  pass "missing and non-executable checkers refuse the hold and write nothing"
}

test_timeout_refuses_and_writes_nothing() {
  local home checker err rc=0
  home=$(make_home timeout)
  checker="$home/slow.sh"
  cat > "$checker" <<'SH'
#!/usr/bin/env bash
sleep 5
exit 0
SH
  chmod +x "$checker"
  printf '%s\n' "$checker" > "$home/config/hold-write-check"

  err=$(FM_HOLD_WRITE_CHECK_TIMEOUT_SECS=1 \
    run_captain "$home" hold hwc-timeout --title "Timeout hold" \
    --reason "Should time out" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hold succeeded despite checker timeout"
  assert_contains "$err" "timed out" "timeout refusal did not mention timed out"
  if tasks_in "$home" show hwc-timeout >/dev/null 2>&1; then
    fail "timed-out hold created a task"
  fi
  pass "timed-out checker refuses the hold and writes nothing"
}

test_local_secondmate_uses_primary_config_with_own_fm_home() {
  local parent local_mate remote_mate legacy_mate checker log err rc=0
  parent=$(make_home primary-parent)
  local_mate=$(make_secondmate_fixture local-mate local "$parent")
  remote_mate=$(make_secondmate_fixture remote-mate remote)
  legacy_mate=$(make_secondmate_fixture legacy-mate legacy)

  checker="$parent/primary-checker.sh"
  log="$parent/primary-checker.log"
  cat > "$checker" <<SH
#!/usr/bin/env bash
printf 'ARG=%s FM_HOME=%s\n' "\${1:-}" "\${FM_HOME:-}" >> "$log"
read -r reason || true
if [ "\$reason" = "refuse me" ]; then
  printf 'primary checker refused mate hold\n' >&2
  exit 1
fi
exit 0
SH
  chmod +x "$checker"
  printf '%s\n' "$checker" > "$parent/config/hold-write-check"

  # Local-route secondmate has no config/hold-write-check of its own, yet is governed
  # by primary's config while receiving its own FM_HOME.
  err=$(run_captain "$local_mate" hold mate-refused --title "Mate refused" \
    --reason "refuse me" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "local-route secondmate was not refused by primary config"
  assert_contains "$err" "primary checker refused mate hold" \
    "local-route secondmate did not print primary checker stderr"
  if tasks_in "$local_mate" show mate-refused >/dev/null 2>&1; then
    fail "refused local-route secondmate hold wrote to the secondmate backlog"
  fi
  assert_contains "$(cat "$log")" "ARG=mate-refused FM_HOME=$local_mate" \
    "checker did not receive local-route secondmate FM_HOME on refusal"

  : > "$log"
  run_captain "$local_mate" hold mate-allowed --title "Mate allowed" \
    --reason "allow me" >/dev/null \
    || fail "local-route secondmate hold was not allowed"
  assert_contains "$(cat "$log")" "ARG=mate-allowed FM_HOME=$local_mate" \
    "checker did not receive local-route secondmate FM_HOME on allow"
  tasks_in "$local_mate" show mate-allowed >/dev/null 2>&1 \
    || fail "allowed local-route secondmate hold was not written"

  # Remote-route and legacy secondmates use their own home's config (absent here).
  run_captain "$remote_mate" hold remote-ok --title "Remote ok" \
    --reason "refuse me" >/dev/null \
    || fail "remote-route secondmate should use its own absent config"
  run_captain "$legacy_mate" hold legacy-ok --title "Legacy ok" \
    --reason "refuse me" >/dev/null \
    || fail "legacy secondmate should use its own absent config"
  pass "local-route secondmate uses primary config with own FM_HOME while remote/legacy use own config"
}

test_local_secondmate_with_missing_parent_home_refuses() {
  local mate missing err rc=0
  missing="$TMP_ROOT/moved-primary"
  mate=$(make_secondmate_fixture orphan-mate local "$missing")

  err=$(run_captain "$mate" hold mate-orphan --title "Orphan mate" \
    --reason "Should refuse" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "local-route secondmate held despite a missing parent home"
  assert_contains "$err" "$missing" "missing parent home refusal did not name the parent home"
  if tasks_in "$mate" show mate-orphan >/dev/null 2>&1; then
    fail "hold with a missing parent home created a task"
  fi
  pass "local-route secondmate with a missing parent home refuses the hold"
}

test_absent_config_preserves_default_behavior
test_allow_passes_contract_inputs_and_runs_on_rehold
test_multiline_reason_and_question_are_flattened_to_two_lines
test_refuse_writes_nothing_and_prints_stderr
test_missing_or_non_executable_checker_refuses
test_timeout_refuses_and_writes_nothing
test_local_secondmate_uses_primary_config_with_own_fm_home
test_local_secondmate_with_missing_parent_home_refuses
