#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
CODEX_SESSIONS_DIR="$TMP_DIR/sessions"
RUNTIME_LOG="$TMP_DIR/runtime.log"
EVENT_LOG="$TMP_DIR/events.log"
WATCHER_PID=""

cleanup() {
    if [ -n "$WATCHER_PID" ] && kill -0 "$WATCHER_PID" 2>/dev/null; then
        kill "$WATCHER_PID" 2>/dev/null || true
        wait "$WATCHER_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$CODEX_SESSIONS_DIR/2026/05/29"
: > "$EVENT_LOG"

append_rollout_line() { printf '%s\n' "$2" >> "$1"; }
wait_for_event_count() {
    local expected="$1" attempts=200 count=0
    while [ "$attempts" -gt 0 ]; do
        count=$(wc -l < "$EVENT_LOG" 2>/dev/null || echo 0)
        [ "$count" -ge "$expected" ] && return 0
        sleep 0.1
        attempts=$((attempts - 1))
    done
    echo "Timed out waiting for $expected events, got $count" >&2
    cat "$EVENT_LOG" >&2 2>/dev/null || true
    exit 1
}
assert_contains() { grep -F -- "$1" "$EVENT_LOG" >/dev/null || { echo "missing: $1" >&2; cat "$EVENT_LOG" >&2; exit 1; }; }
assert_not_contains() { ! grep -F -- "$1" "$EVENT_LOG" >/dev/null || { echo "unexpected: $1" >&2; cat "$EVENT_LOG" >&2; exit 1; }; }

source "$REPO_ROOT/scripts/watchers/codex_watcher.sh"
if [ "$(codex_compatibility_status '')" != unknown ]; then
    echo "empty version should be unknown" >&2
    exit 1
fi
if ! version_gt 0.141.0 0.140.0 || version_gt 0.140.0 0.141.0; then
    echo "version comparison failed" >&2
    exit 1
fi

notify_callback() {
    printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$4" "$5" "$3" >> "$EVENT_LOG"
}

MAIN="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T15-53-42-019e72b9-87cb-79b1-b8cf-534ecf01bec7.jsonl"
OTHER="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T15-53-43-019e72b9-aaaaaaaa-7aaa-8aaa-aaaaaaaaaaaa.jsonl"
SUB="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T15-53-44-019e72b9-bbbbbbbb-7bbb-8bbb-bbbbbbbbbbbb.jsonl"
RESTART="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T15-53-45-019e72b9-cccccccc-7ccc-8ccc-cccccccccccc.jsonl"
: > "$MAIN"; : > "$OTHER"; : > "$SUB"

# Existing active state is reconstructed without replaying an old notification.
append_rollout_line "$RESTART" '{ "payload" : { "cwd":"/tmp/restart-project", "id":"019e72b9-cccccccc-7ccc-8ccc-cccccccccccc" }, "type":"session_meta" }'
append_rollout_line "$RESTART" '{"payload":{"turn_id":"turn-restart","type":"task_started"},"type":"event_msg"}'

(
    export CODEX_SESSIONS_DIR
    source "$REPO_ROOT/scripts/watchers/codex_watcher.sh"
    codex_watcher_run notify_callback "$RUNTIME_LOG"
) &
WATCHER_PID=$!
sleep 0.2

# Main session uses whitespace and reordered JSON fields. Duplicate question and terminal events are deduplicated.
append_rollout_line "$MAIN" '{"payload":{"cwd":"/tmp/main-project","session_id":"019e72b9-87cb-79b1-b8cf-534ecf01bec7"},"type":"session_meta"}'
append_rollout_line "$MAIN" '{"payload":{"type":"task_started","turn_id":"turn-main"},"type":"event_msg"}'
append_rollout_line "$MAIN" '{"payload":{"call_id":"call-question","name":"request_user_input_async","type":"function_call"},"type":"response_item"}'
append_rollout_line "$MAIN" '{"payload":{"type":"function_call","name":"request_user_input_async","call_id":"call-question"},"type":"response_item"}'
append_rollout_line "$MAIN" '{"payload":{"workdir":"/tmp/main-workdir","name":"exec_command","type":"function_call","call_id":"call-exec"},"type":"response_item"}'
append_rollout_line "$MAIN" '{"payload":{"type":"task_complete","turn_id":"turn-main"},"type":"event_msg"}'
append_rollout_line "$MAIN" '{"payload":{"type":"task_complete","turn_id":"turn-main"},"type":"event_msg"}'

# A separate session must retain its own cwd when a tool omits workdir.
append_rollout_line "$OTHER" '{"type":"session_meta","payload":{"id":"019e72b9-aaaaaaaa-7aaa-8aaa-aaaaaaaaaaaa","cwd":"/tmp/other-project"}}'
append_rollout_line "$OTHER" '{"type":"event_msg","payload":{"turn_id":"turn-other","type":"task_started"}}'
append_rollout_line "$OTHER" '{"type":"response_item","payload":{"name":"apply_patch","type":"function_call","call_id":"call-patch"}}'
append_rollout_line "$OTHER" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-other"}}'

# Subagent files never generate notifications.
append_rollout_line "$SUB" '{"type":"session_meta","payload":{"id":"019e72b9-bbbbbbbb-7bbb-8bbb-bbbbbbbbbbbb","cwd":"/tmp/private","source":{"subagent":{"depth":1}}}}'
append_rollout_line "$SUB" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-subagent"}}'
append_rollout_line "$SUB" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-subagent"}}'

# Completion following an interruption is suppressed, while an unrelated failed turn is reported once.
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-interrupt"}}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"turn-interrupt"}}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-interrupt"}}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-failed"}}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"task_failed","turn_id":"turn-failed"}}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":{"type":"task_failed","turn_id":"turn-failed"}}'

append_rollout_line "$RESTART" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-restart"}}'
wait_for_event_count 6

assert_contains 'codex|question_requested|019e72b9-87cb-79b1-b8cf-534ecf01bec7|call-question|Codex 向你提出了问题，请返回会话回答。 项目：main-project。'
assert_contains 'codex|turn_complete|019e72b9-87cb-79b1-b8cf-534ecf01bec7|turn-main|Codex 当前这一问已经回答结束，可以继续下一轮提问。 项目：main-workdir。 最近工具：exec_command。'
assert_contains 'codex|turn_complete|019e72b9-aaaaaaaa-7aaa-8aaa-aaaaaaaaaaaa|turn-other|Codex 当前这一问已经回答结束，可以继续下一轮提问。 项目：other-project。 最近工具：apply_patch。'
assert_contains 'codex|turn_interrupted|019e72b9-87cb-79b1-b8cf-534ecf01bec7|turn-interrupt|'
assert_contains 'codex|turn_failed|019e72b9-87cb-79b1-b8cf-534ecf01bec7|turn-failed|'
assert_contains 'codex|turn_complete|019e72b9-cccccccc-7ccc-8ccc-cccccccccccc|turn-restart|'
assert_not_contains '|turn-subagent|'
assert_not_contains '|turn-interrupt|Codex 当前这一问已经回答结束'
if [ "$(wc -l < "$EVENT_LOG")" -ne 6 ]; then echo "expected 6 events" >&2; cat "$EVENT_LOG" >&2; exit 1; fi

# A file created before startup is snapshotted, then appended during the initial scan. The append is not lost.
: > "$EVENT_LOG"
for i in $(seq -w 1 40); do : > "$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T16-00-$i-019e72b9-dddddddd-7ddd-8ddd-dddddddddddd.jsonl"; done
STARTUP="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T16-99-99-019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee.jsonl"
: > "$STARTUP"
(
    export CODEX_SESSIONS_DIR
    source "$REPO_ROOT/scripts/watchers/codex_watcher.sh"
    codex_watcher_run notify_callback "$RUNTIME_LOG"
) &
WATCHER_PID=$!
sleep 1
append_rollout_line "$STARTUP" '{"type":"session_meta","payload":{"id":"019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee","cwd":"/tmp/startup-project"}}'
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-startup"}}'
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-startup"}}'
wait_for_event_count 1
assert_contains 'turn-startup'

kill "$WATCHER_PID" 2>/dev/null || true; wait "$WATCHER_PID" 2>/dev/null || true; WATCHER_PID=""

echo "codex rollout watcher test passed."
