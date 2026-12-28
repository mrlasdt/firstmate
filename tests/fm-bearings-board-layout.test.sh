#!/usr/bin/env bash
# Entry point for the bearings-board layout feature test suite.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/bearings-board-layout/run.test.sh"
