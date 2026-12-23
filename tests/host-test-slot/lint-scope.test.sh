#!/usr/bin/env bash
# Which files a local lint covers when a changed file is sourced by others: the
# changed files plus their direct consumers, never the whole repository. CI keeps
# the whole-repository rule, which tests/fm-lint.test.sh covers.
#
# Each case is a throwaway git repository carrying a copy of bin/fm-lint.sh and a
# ShellCheck stand-in that records what it was asked to check.
set -u

SUITE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$SUITE_DIR/../lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-host-test-slot-lint)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
cat > "$FAKEBIN/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'version: 0.11.0\n'
  exit 0
fi
follow=no
for arg in "$@"; do [ "$arg" != --external-sources ] || follow=yes; done
printf '%s external-sources=%s\n' "${!#}" "$follow" >> "$LINTED"
SH
chmod +x "$FAKEBIN/shellcheck"
fm_git_identity

# main: a helper, a script sourcing it, a test sourcing that script's own helper
# only, and an unrelated script. HEAD is a branch off main.
new_repo() {  # <name>
  REPO="$TMP_ROOT/$1"
  LINTED="$REPO.linted"
  mkdir -p "$REPO/bin/backends" "$REPO/tests"
  cp "$ROOT/bin/fm-lint.sh" "$REPO/bin/fm-lint.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$REPO/bin/fm-timeout-lib.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$REPO/bin/fm-lint-workflows.sh"
  chmod +x "$REPO/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nhelper() { :; }\n' > "$REPO/bin/helper.sh"
  printf '#!/usr/bin/env bash\n# shellcheck source=bin/helper.sh\n. ./helper.sh\n' > "$REPO/bin/user.sh"
  printf '#!/usr/bin/env bash\n# shellcheck source=bin/user.sh\n. ../bin/user.sh\n' > "$REPO/tests/indirect.test.sh"
  printf '#!/usr/bin/env bash\n:\n' > "$REPO/bin/other.sh"
  printf '#!/usr/bin/env bash\n:\n' > "$REPO/bin/backends/one.sh"
  git -C "$REPO" init -q -b main
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m base
  git -C "$REPO" checkout -q -b feature
}

# Lint the repository the way the validation pipeline does: no arguments.
lint() {  # [env assignments...]
  : > "$LINTED"
  env -u CI -u GITHUB_ACTIONS "$@" PATH="$FAKEBIN:$PATH" LINTED="$LINTED" \
    "$REPO/bin/fm-lint.sh" > "$REPO.out" 2>&1 || fail "lint failed"$'\n'"$(cat "$REPO.out")"
}

linted() {
  LC_ALL=C sort "$LINTED"
}

test_changed_helper_lints_it_and_its_direct_consumers() {
  new_repo helper
  printf '# more\n' >> "$REPO/bin/helper.sh"
  lint
  [ "$(linted)" = $'bin/helper.sh external-sources=yes\nbin/user.sh external-sources=yes' ] \
    || fail "a changed helper linted: $(linted)"
  pass "a changed helper lints itself and the scripts that source it, following sources"
}

test_deleted_helper_still_lints_its_consumers() {
  new_repo deleted
  git -C "$REPO" rm -q bin/helper.sh
  lint
  [ "$(linted)" = 'bin/user.sh external-sources=yes' ] || fail "a deleted helper linted: $(linted)"
  pass "a deleted helper still lints the scripts that sourced it"
}

test_unsourced_change_lints_only_the_changed_file() {
  new_repo plain
  printf '# more\n' >> "$REPO/bin/other.sh"
  lint
  [ "$(linted)" = 'bin/other.sh external-sources=no' ] || fail "an unsourced change linted: $(linted)"
  pass "a change nothing sources lints only the changed file"
}

test_lint_definition_change_stays_local_sized() {
  new_repo definition
  printf '# more\n' >> "$REPO/bin/fm-lint.sh"
  lint
  [ "$(linted)" = 'bin/fm-lint.sh external-sources=no' ] || fail "a lint definition change linted: $(linted)"
  pass "a lint definition change does not lint the whole repository locally"
}

test_ci_still_lints_the_whole_repository() {
  new_repo ci
  printf '# more\n' >> "$REPO/bin/helper.sh"
  lint CI=true
  local all
  all=$(cd "$REPO" && printf '%s external-sources=yes\n' bin/*.sh bin/backends/*.sh tests/*.sh | LC_ALL=C sort)
  [ "$(linted)" = "$all" ] || fail "CI linted a subset: $(linted)"
  pass "CI still lints every file"
}

fm_test_run \
  test_changed_helper_lints_it_and_its_direct_consumers \
  test_deleted_helper_still_lints_its_consumers \
  test_unsourced_change_lints_only_the_changed_file \
  test_lint_definition_change_stays_local_sized \
  test_ci_still_lints_the_whole_repository
