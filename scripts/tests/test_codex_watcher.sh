#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
CODEX_SESSIONS_DIR="$TMP_DIR/sessions"
RUNTIME_LOG="$TMP_DIR/runtime.log"
EVENT_LOG="$TMP_DIR/events.log"
WATCHER_PID=""

stop_watcher() {
    if [ -n "$WATCHER_PID" ] && kill -0 "$WATCHER_PID" 2>/dev/null; then
        kill "$WATCHER_PID" 2>/dev/null || true
        wait "$WATCHER_PID" 2>/dev/null || true
    fi
    WATCHER_PID=""
}

cleanup() {
    stop_watcher
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$CODEX_SESSIONS_DIR/2026/05/29"
: > "$EVENT_LOG"

append_rollout_line() { printf '%s\n' "$2" >> "$1"; }
launch_watcher() {
    : > "$RUNTIME_LOG"
    (
        if (( $# > 0 )); then "$@"; fi
        codex_watcher_run notify_callback "$RUNTIME_LOG"
    ) &
    WATCHER_PID=$!
}
wait_for_ready() {
    local attempts=200
    while ((attempts > 0)); do
        if rg -q 'codex_watcher ready ' "$RUNTIME_LOG"; then
            return 0
        fi
        if ! kill -0 "$WATCHER_PID" 2>/dev/null; then
            break
        fi
        attempts=$((attempts - 1))
        sleep 0.1
    done
    echo "Codex watcher did not reach ready" >&2
    cat "$RUNTIME_LOG" >&2
    return 1
}
start_watcher() {
    launch_watcher
    wait_for_ready
}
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

# History can contain a previous question, unrelated tools and malformed records.
# The watcher must still reach ready and emit only new events.
append_rollout_line "$RESTART" '{ "payload" : { "cwd":"/tmp/restart-project", "id":"019e72b9-cccccccc-7ccc-8ccc-cccccccccccc", "cli_version":"0.180.0" }, "type":"session_meta" }'
append_rollout_line "$RESTART" '{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"call-without-active-turn"}}'
append_rollout_line "$RESTART" '{"payload":{"turn_id":"turn-history","type":"task_started"},"type":"event_msg"}'
append_rollout_line "$RESTART" '{"type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","call_id":"call-history"}}'
append_rollout_line "$RESTART" '{"payload":{"turn_id":"turn-history","type":"task_complete"},"type":"event_msg"}'
append_rollout_line "$RESTART" '{"invalid-json"'
append_rollout_line "$RESTART" '{"type":"event_msg","payload":[]}'
append_rollout_line "$RESTART" '{"payload":{"turn_id":"turn-restart","type":"task_started"},"type":"event_msg"}'
if [ "$(codex_compatibility_status 0.180.0)" != 'event format observed' ]; then
    echo "Expected to recognize a matching main-session start and completion" >&2
    exit 1
fi

start_watcher

# Main session uses whitespace and reordered JSON fields. Duplicate question and terminal events are deduplicated.
append_rollout_line "$MAIN" '{"payload":{"cwd":"/tmp/main-project","session_id":"019e72b9-87cb-79b1-b8cf-534ecf01bec7"},"type":"session_meta"}'
append_rollout_line "$MAIN" '{"payload":{"type":"task_started","turn_id":"turn-main"},"type":"event_msg"}'
append_rollout_line "$MAIN" '{"payload":{"call_id":"call-question","name":"request_user_input_async","type":"function_call"},"type":"response_item"}'
append_rollout_line "$MAIN" '{"payload":{"type":"function_call","name":"request_user_input_async","call_id":"call-question"},"type":"response_item"}'
append_rollout_line "$MAIN" '{"type":"event_msg","payload":42}'
append_rollout_line "$MAIN" 'invalid JSONL'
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
assert_not_contains 'call-history'
assert_not_contains 'turn-history'
assert_not_contains '|turn-interrupt|Codex 当前这一问已经回答结束'
if [ "$(wc -l < "$EVENT_LOG")" -ne 6 ]; then echo "expected 6 events" >&2; cat "$EVENT_LOG" >&2; exit 1; fi

# Pause after collecting the startup sizes, before ready. Complete an existing
# turn and create a new rollout while the watcher is paused.
stop_watcher
: > "$EVENT_LOG"
for i in $(seq -w 1 300); do : > "$CODEX_SESSIONS_DIR/2026/05/29/rollout-empty-$i.jsonl"; done
STARTUP="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T16-99-99-019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee.jsonl"
append_rollout_line "$STARTUP" '{"type":"session_meta","payload":{"id":"019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee","cwd":"/tmp/startup-project"}}'
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-startup"}}'
append_rollout_line "$STARTUP" '{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"call-startup","workdir":"/tmp/startup-workdir"}}'
for ((i=0; i<1000; i++)); do append_rollout_line "$STARTUP" '{"type":"unrelated","payload":{}}'; done

IDLE="$CODEX_SESSIONS_DIR/2026/05/29/rollout-idle.jsonl"
append_rollout_line "$IDLE" '{"type":"session_meta","payload":{"id":"idle","cwd":"/tmp/idle"}}'
for ((i=0; i<1000; i++)); do append_rollout_line "$IDLE" '{"type":"unrelated","payload":{}}'; done
install_startup_probe() {
    dd() {
        local arg
        local gate=""
        if [ "$1" = "if=$STARTUP" ]; then
            if [ ! -e "$TMP_DIR/snapshot-captured" ]; then
                gate=snapshot-captured
            elif [ ! -e "$TMP_DIR/history-replay-started" ]; then
                for arg in "$@"; do
                    if [[ "$arg" == count=* ]] && (( ${arg#count=} > 8192 )); then
                        gate=history-replay-started
                    fi
                done
            fi
        elif [ "$1" = "if=$IDLE" ]; then
            for arg in "$@"; do
                if [[ "$arg" == count=* ]] && (( ${arg#count=} > 8192 )); then
                    : > "$TMP_DIR/idle-history-read"
                fi
            done
        fi
        if [ -n "$gate" ]; then
            : > "$TMP_DIR/$gate"
            local attempts=200
            until [ -e "$TMP_DIR/release-$gate" ]; do
                ((attempts > 0)) || return 1
                attempts=$((attempts - 1))
                sleep 0.05
            done
        fi
        command dd "$@"
    }
}
launch_watcher install_startup_probe
for ((i=0; i<200; i++)); do
    [ ! -e "$TMP_DIR/snapshot-captured" ] || break
    sleep 0.05
done
[ -e "$TMP_DIR/snapshot-captured" ] || { echo 'startup snapshot was not captured' >&2; exit 1; }
if grep -q 'codex_watcher ready ' "$RUNTIME_LOG"; then
    echo 'watcher reported ready before the startup gate was released' >&2
    exit 1
fi
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-startup"}}'
NEW_DURING_STARTUP="$CODEX_SESSIONS_DIR/2026/05/29/rollout-new-during-startup.jsonl"
append_rollout_line "$NEW_DURING_STARTUP" '{"type":"session_meta","payload":{"id":"new-session","cwd":"/tmp/new-project"}}'
append_rollout_line "$NEW_DURING_STARTUP" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-new-during-startup"}}'
append_rollout_line "$NEW_DURING_STARTUP" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-new-during-startup"}}'
: > "$TMP_DIR/release-snapshot-captured"
wait_for_ready
for ((i=0; i<200; i++)); do
    [ ! -e "$TMP_DIR/history-replay-started" ] || break
    sleep 0.05
done
[ -e "$TMP_DIR/history-replay-started" ] || { echo 'active session history was not restored' >&2; exit 1; }
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-during-restore"}}'
append_rollout_line "$STARTUP" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-during-restore"}}'
: > "$TMP_DIR/release-history-replay-started"
wait_for_event_count 3
assert_contains '|turn-startup|Codex 当前这一问已经回答结束，可以继续下一轮提问。 项目：startup-workdir。 最近工具：exec_command。'
assert_contains '|turn-new-during-startup|'
assert_contains '|turn-during-restore|'
[ ! -e "$TMP_DIR/idle-history-read" ]
[ "$(wc -l < "$EVENT_LOG")" -eq 3 ]

# An unterminated JSONL record remains buffered until its newline arrives.
: > "$EVENT_LOG"
PARTIAL="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T16-99-98-019e72b9-ffffffff-7fff-8fff-ffffffffffff.jsonl"
append_rollout_line "$PARTIAL" '{"type":"session_meta","payload":{"id":"019e72b9-ffffffff-7fff-8fff-ffffffffffff","cwd":"/tmp/partial-project"}}'
sleep 1.2
append_rollout_line "$PARTIAL" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-partial"}}'
printf '%s' '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-partial"}}' >> "$PARTIAL"
sleep 1.3
[ "$(wc -l < "$EVENT_LOG")" -eq 0 ] || { echo "partial record was processed too early" >&2; exit 1; }
printf '\n' >> "$PARTIAL"
wait_for_event_count 1
assert_contains 'turn-partial'

stop_watcher

# A partial record present before startup is retained until its newline arrives.
: > "$EVENT_LOG"
STARTUP_PARTIAL="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T17-00-00-019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee.jsonl"
printf '%s' '{"type":"session_meta","payload":{"id":"019e72b9-eeeeeeee-7eee-8eee-eeeeeeeeeeee","cwd":"/tmp/startup-partial"}}' > "$STARTUP_PARTIAL"
start_watcher
printf '\n' >> "$STARTUP_PARTIAL"
append_rollout_line "$STARTUP_PARTIAL" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-startup-partial"}}'
append_rollout_line "$STARTUP_PARTIAL" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-startup-partial"}}'
wait_for_event_count 1
assert_contains 'turn-startup-partial'

: > "$EVENT_LOG"
RESET_FILE="$CODEX_SESSIONS_DIR/2026/05/29/rollout-2026-05-29T17-00-01-019e72b9-ffffffff-7fff-8fff-ffffffffffff.jsonl"
: > "$RESET_FILE"
sleep 1.2
append_rollout_line "$RESET_FILE" '{"type":"session_meta","payload":{"id":"019e72b9-ffffffff-7fff-8fff-ffffffffffff","cwd":"/tmp/reset-project"}}'
append_rollout_line "$RESET_FILE" '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-reset-old"}}'
append_rollout_line "$RESET_FILE" '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-reset-old"}}'
wait_for_event_count 1
sed -i 's/turn-reset-old/turn-reset-new/g' "$RESET_FILE"
wait_for_event_count 2
assert_contains 'turn-reset-new'

stop_watcher

echo "codex rollout watcher test passed."
