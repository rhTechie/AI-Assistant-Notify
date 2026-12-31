#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_DIR"' EXIT

STATE_DIR="$TMP_DIR/state"
RUNTIME_LOG="$STATE_DIR/runtime.log"
ERROR_LOG_FILE="$STATE_DIR/errors.log"
mkdir -p "$STATE_DIR"

source "$REPO_ROOT/scripts/utils/process_utils.sh"
source "$REPO_ROOT/scripts/utils/log_utils.sh"
source "$REPO_ROOT/scripts/lib_notify.sh"
source "$REPO_ROOT/scripts/utils/notification_queue.sh"

CODEX_FEISHU_WEBHOOK="https://example.invalid/codex"
export CODEX_FEISHU_WEBHOOK

curl() {
    local output_file=""
    local argument
    while [ "$#" -gt 0 ]; do
        argument="$1"
        shift
        if [ "$argument" = "-o" ]; then
            output_file="$1"
            shift
        fi
    done
    printf '%s' '{"code":0}' > "$output_file"
    printf '200'
}
export -f curl

notification_queue_start codex "$RUNTIME_LOG" "$ERROR_LOG_FILE"
notification_queue_enqueue codex turn_complete "queue test" session-1 turn-1
notification_queue_enqueue codex turn_complete "queue test 2" session-2 turn-2

attempts=50
while [ "$attempts" -gt 0 ]; do
    if grep -Fq 'notification sent watcher=codex type=turn_complete id1=session-1 id2=turn-1' "$RUNTIME_LOG" 2>/dev/null; then
        break
    fi
    sleep 0.05
    attempts=$((attempts - 1))
done
grep -Fq 'notification sent watcher=codex type=turn_complete id1=session-1 id2=turn-1' "$RUNTIME_LOG"
grep -Fq 'notification sent watcher=codex type=turn_complete id1=session-2 id2=turn-2' "$RUNTIME_LOG"
notification_queue_stop codex

echo "notification queue tests passed."
