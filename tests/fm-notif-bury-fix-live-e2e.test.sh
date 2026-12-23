#!/usr/bin/env bash
# Entry point for the opt-in live guard of the notif-bury-fix feature.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/notif-bury-fix/live-e2e.test.sh"
