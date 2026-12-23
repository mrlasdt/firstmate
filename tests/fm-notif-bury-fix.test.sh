#!/usr/bin/env bash
# Entry point for the notif-bury-fix feature test suite.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/notif-bury-fix/run.test.sh"
