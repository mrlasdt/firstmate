#!/usr/bin/env bash
# Runs the open-task count suite from its own folder.
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/open-task-count/run.test.sh"
