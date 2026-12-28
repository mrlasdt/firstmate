#!/usr/bin/env bash
# Runs the bearings one-display suite from its own folder.
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/bearings-one-display/run.test.sh"
