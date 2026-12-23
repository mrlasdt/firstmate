#!/usr/bin/env bash
# Entry point for the host test slot feature suite (tests/host-test-slot/):
# firstmate's test and lint runs take one of the host's test-slot places, and a
# lint process is held to a memory footprint ceiling.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for suite in "$SCRIPT_DIR"/host-test-slot/*.test.sh; do
  bash "$suite" || exit $?
done
