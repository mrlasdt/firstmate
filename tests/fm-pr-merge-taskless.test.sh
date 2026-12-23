#!/usr/bin/env bash
# Entry point for the pr-merge-taskless feature test suite.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/pr-merge-taskless/run.test.sh"
