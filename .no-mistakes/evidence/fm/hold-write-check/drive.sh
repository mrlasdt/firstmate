#!/usr/bin/env bash
# Ad-hoc drive: a counter-style checker that rejects hand-typed decision codes, via real fm-captain-hold.sh hold.
set -u
ROOT=$1
. "$ROOT/tests/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-hwc-drive)
TASKS_AXI_BIN=$(command -v tasks-axi)
. "$ROOT/tests/captain-hold-helpers.sh"
home=$(make_home drive)
cat > "$home/checker.sh" <<'SH'
#!/usr/bin/env bash
# reject any text containing a hand-typed decision code like F213/S117 (counter codes would be marked "(counter)")
input=$(cat)
if printf '%s' "$input" | grep -Eq '\b[A-Z][0-9]{2,4}\b'; then
  echo "REFUSED: hand-typed decision code in hold text for $1" >&2
  exit 7
fi
exit 0
SH
chmod +x "$home/checker.sh"
echo "== no config: hand-typed code allowed (default behaviour)"
run_captain "$home" hold d-noconf --title t --reason "Decision F210 needed"; echo "rc=$?"
echo "== with config: clean reason"
printf '%s\n' "$home/checker.sh" > "$home/config/hold-write-check"
run_captain "$home" hold d-clean --title t --reason "Should we ship the thing"; echo "rc=$?"
echo "== with config: hand-typed code in reason"
run_captain "$home" hold d-bad --title t --reason "Decision F211 needed"; echo "rc=$?"
tasks_in "$home" show d-bad >/dev/null 2>&1 && echo "TASK WRITTEN (bad)" || echo "no task written"
echo "== multi-line reason hiding code on line 2"
run_captain "$home" hold d-ml --title t --reason $'ok\nDecision S117'; echo "rc=$?"
tasks_in "$home" show d-ml >/dev/null 2>&1 && echo "TASK WRITTEN (bad)" || echo "no task written"
echo "== code in brief question line 2, multi-line"
jq -n '{question:"Pick one\nS118 please",why_it_matters:"w",background:"b",options:[{value:"yes",label:"Y",consequence:"c"},{value:"no",label:"N",consequence:"c"}],recommend_value:"yes",recommend_reason:"r"}' > "$home/brief.json"
run_captain "$home" hold d-q --title t --reason "fine reason" --brief-file "$home/brief.json"; echo "rc=$?"
tasks_in "$home" show d-q >/dev/null 2>&1 && echo "TASK WRITTEN (bad)" || echo "no task written"
echo "== re-hold of clean task with bad reason"
run_captain "$home" hold d-clean --title t --reason "now F212"; echo "rc=$?"
