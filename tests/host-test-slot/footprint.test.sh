#!/usr/bin/env bash
# The memory ceiling of fm_exec_timed (bin/fm-timeout-lib.sh), which bounds each
# lint root on macOS: it judges a process by its physical footprint, which counts
# compressed and swapped pages, not by resident memory.
#
# macOS cannot be made to compress a chosen process without filling the machine's
# memory, so the low resident size is injected through a `ps` stand-in and the
# footprint through a `footprint` stand-in, each found on PATH.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$SUITE_DIR/../lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-host-test-slot-footprint)
REAL_PS=$(command -v ps)

# A `ps` that reports every process's resident memory as FAKE_RSS_KIB.
write_ps() {  # <dir>
  cat > "$1/ps" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-axo pid=,pgid=,rss=" ]; then
  "$REAL_PS" -axo pid=,pgid= | awk -v rss="\${FAKE_RSS_KIB:-512}" '{ print \$1, \$2, rss }'
  exit 0
fi
exec "$REAL_PS" "\$@"
SH
  chmod +x "$1/ps"
}

# A `footprint` that reports FAKE_FOOTPRINT_BYTES for each requested pid, in the
# real tool's shape, or fails as it does when it can read nothing.
write_footprint() {  # <dir>
  cat > "$1/footprint" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_FOOTPRINT_BYTES:-}" ] || exit 66
while [ "$#" -gt 0 ]; do
  if [ "$1" = -p ]; then
    printf 'fake [%s]: 64-bit    Footprint: %s B (16384 bytes per page)\n' "$2" "$FAKE_FOOTPRINT_BYTES"
    printf 'Summary Footprint: 999999999999 B\n'
    shift
  fi
  shift
done
SH
  chmod +x "$1/footprint"
}

# Run <command> under a 200000 KiB ceiling; sets RC and ERR.
bounded() {  # <path-dir> <command...>
  local dir=$1
  shift
  RC=0
  ( PATH="$dir:$PATH" FM_EXEC_TIMED_MAX_RSS_KIB=200000 fm_exec_timed 60 1 "$@" ) 2> "$TMP_ROOT/err" || RC=$?
  ERR=$(cat "$TMP_ROOT/err")
}

test_footprint_over_the_ceiling_stops_a_low_resident_process() {
  local dir="$TMP_ROOT/over"
  mkdir -p "$dir"
  write_ps "$dir"
  write_footprint "$dir"
  FAKE_FOOTPRINT_BYTES=1073741824 FAKE_RSS_KIB=512 bounded "$dir" sleep 30
  [ "$RC" -eq 251 ] || fail "a 1 GiB footprint at 512 KiB resident ended with $RC, not 251"$'\n'"$ERR"
  assert_contains "$ERR" 'process memory 1048576 KiB exceeded ceiling 200000 KiB' "the measured footprint was not reported"
  pass "a footprint over the ceiling stops a process whose resident memory is small"
}

test_footprint_under_the_ceiling_is_left_alone() {
  local dir="$TMP_ROOT/under"
  mkdir -p "$dir"
  write_ps "$dir"
  write_footprint "$dir"
  FAKE_FOOTPRINT_BYTES=1048576 FAKE_RSS_KIB=900000 bounded "$dir" sleep 2
  [ "$RC" -eq 0 ] || fail "a small footprint was stopped on its resident figure (rc=$RC)"$'\n'"$ERR"
  pass "the footprint decides when it can be read"
}

test_resident_memory_is_used_when_no_footprint_can_be_read() {
  local dir="$TMP_ROOT/fallback"
  mkdir -p "$dir"
  write_ps "$dir"
  write_footprint "$dir"
  FAKE_FOOTPRINT_BYTES='' FAKE_RSS_KIB=300000 bounded "$dir" sleep 30
  [ "$RC" -eq 251 ] || fail "an unreadable footprint left the ceiling unenforced (rc=$RC)"$'\n'"$ERR"
  pass "resident memory is judged when no footprint can be read"
}

# The stand-ins assume the real tool's output; this holds the parser to it.
test_real_footprint_is_read_on_macos() {
  local dir="$TMP_ROOT/real"
  if ! command -v footprint >/dev/null 2>&1; then
    pass "skipped: no footprint tool on this host"
    return
  fi
  mkdir -p "$dir"
  write_ps "$dir"
  FAKE_RSS_KIB=512 bounded "$dir" perl -e 'my $held = "x" x (300 * 1024 * 1024); sleep 30'
  [ "$RC" -eq 251 ] || fail "a real 300 MiB process was not stopped (rc=$RC)"$'\n'"$ERR"
  pass "a real process over the ceiling is stopped on the footprint macOS reports"
}

fm_test_run \
  test_footprint_over_the_ceiling_stops_a_low_resident_process \
  test_footprint_under_the_ceiling_is_left_alone \
  test_resident_memory_is_used_when_no_footprint_can_be_read \
  test_real_footprint_is_read_on_macos
