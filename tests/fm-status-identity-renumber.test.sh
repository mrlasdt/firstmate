#!/usr/bin/env bash
# Entry point for the status-identity-renumber test suite.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/status-identity-renumber/run.test.sh"
