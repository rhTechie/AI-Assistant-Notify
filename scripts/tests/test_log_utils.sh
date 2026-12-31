#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_DIR"' EXIT

source "$REPO_ROOT/scripts/utils/log_utils.sh"

AI_ASSISTANT_NOTIFY_LOG_MAX_BYTES=1
AI_ASSISTANT_NOTIFY_LOG_MAX_FILES=2
log_file="$TMP_DIR/runtime.log"
append_log "$log_file" first
append_log "$log_file" second
append_log "$log_file" third

[ -f "$log_file.1" ] || { echo "missing first rotated log" >&2; exit 1; }
[ -f "$log_file.2" ] || { echo "missing second rotated log" >&2; exit 1; }

echo "log utility tests passed."
