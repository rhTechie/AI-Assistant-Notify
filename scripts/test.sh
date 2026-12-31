#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

syntax_check() {
    local file

    for file in "$@"; do
        bash -n "$file"
    done
}

syntax_check \
    "$REPO_ROOT/bin/ai-assistant-notify" \
    "$REPO_ROOT/scripts/"*.sh \
    "$REPO_ROOT/scripts/watchers/codex_watcher.sh" \
    "$REPO_ROOT/scripts/watchers/claude_watcher.sh" \
    "$REPO_ROOT/scripts/utils/"*.sh \
    "$REPO_ROOT/scripts/tests/"*.sh

bash "$REPO_ROOT/scripts/tests/test_process_utils.sh"
bash "$REPO_ROOT/scripts/tests/test_log_utils.sh"
bash "$REPO_ROOT/scripts/tests/test_notification_queue.sh"
bash "$REPO_ROOT/scripts/tests/test_watcher_status.sh"
bash "$REPO_ROOT/scripts/tests/test_notify.sh"
bash "$REPO_ROOT/scripts/tests/test_codex_watcher.sh"
bash "$REPO_ROOT/scripts/tests/test_claude_watcher.sh"
