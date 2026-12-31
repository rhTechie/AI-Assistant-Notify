#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
PROJECTS_DIR="$TMP_DIR/projects"
RUNTIME_LOG="$TMP_DIR/runtime.log"
EVENT_LOG="$TMP_DIR/events.log"

cleanup() {
    stop_watcher
    rm -rf "$TMP_DIR"
}

trap cleanup EXIT

fail() {
    echo "Test failed: $*" >&2
    exit 1
}

stop_watcher() {
    if [ -n "${WATCHER_PID:-}" ] && kill -0 "$WATCHER_PID" 2>/dev/null; then
        kill "$WATCHER_PID" 2>/dev/null || true
        wait "$WATCHER_PID" 2>/dev/null || true
    fi
    WATCHER_PID=""
}

assert_contains() {
    local expected="$1"

    if ! grep -F -- "$expected" "$EVENT_LOG" >/dev/null 2>&1; then
        echo "Missing expected event: $expected" >&2
        echo "Recorded events:" >&2
        [ -f "$EVENT_LOG" ] && cat "$EVENT_LOG" >&2 || true
        exit 1
    fi
}

assert_not_contains() {
    local unexpected="$1"

    if grep -F -- "$unexpected" "$EVENT_LOG" >/dev/null 2>&1; then
        echo "Unexpected event text: $unexpected" >&2
        echo "Recorded events:" >&2
        cat "$EVENT_LOG" >&2
        exit 1
    fi
}

assert_message_not_contains() {
    local unexpected="$1"

    if awk -F'|' '{print $5}' "$EVENT_LOG" | grep -F -- "$unexpected" >/dev/null 2>&1; then
        echo "Unexpected text in notification message: $unexpected" >&2
        echo "Recorded events:" >&2
        cat "$EVENT_LOG" >&2
        exit 1
    fi
}

assert_event_count() {
    local expected_count="$1"
    local description="$2"
    local event_count

    event_count=$(wc -l < "$EVENT_LOG" 2>/dev/null || echo "0")
    if [ "$event_count" -ne "$expected_count" ]; then
        echo "Expected $expected_count $description, got $event_count." >&2
        cat "$EVENT_LOG" >&2
        exit 1
    fi
}

assert_runtime_log_contains() {
    local expected="$1"

    if ! grep -F -- "$expected" "$RUNTIME_LOG" >/dev/null 2>&1; then
        echo "Missing expected runtime log: $expected" >&2
        echo "Runtime log:" >&2
        [ -f "$RUNTIME_LOG" ] && cat "$RUNTIME_LOG" >&2 || true
        exit 1
    fi
}

assert_runtime_log_not_contains() {
    local unexpected="$1"

    if grep -F -- "$unexpected" "$RUNTIME_LOG" >/dev/null 2>&1; then
        echo "Unexpected runtime log text: $unexpected" >&2
        echo "Runtime log:" >&2
        [ -f "$RUNTIME_LOG" ] && cat "$RUNTIME_LOG" >&2 || true
        exit 1
    fi
}

wait_for_event_count() {
    local expected_count="$1"
    local attempts=100
    local count=0

    while [ "$attempts" -gt 0 ]; do
        count=$(wc -l < "$EVENT_LOG" 2>/dev/null || echo "0")
        if [ "$count" -ge "$expected_count" ]; then
            return 0
        fi
        attempts=$((attempts - 1))
        sleep 0.1
    done

    echo "Timed out waiting for $expected_count watcher events (got $count)." >&2
    echo "Recorded events:" >&2
    [ -f "$EVENT_LOG" ] && cat "$EVENT_LOG" >&2 || true
    exit 1
}

wait_for_runtime_log_contains() {
    local expected="$1"
    local attempts=100

    while [ "$attempts" -gt 0 ]; do
        if grep -F -- "$expected" "$RUNTIME_LOG" >/dev/null 2>&1; then
            return 0
        fi
        attempts=$((attempts - 1))
        sleep 0.1
    done

    echo "Timed out waiting for runtime log: $expected" >&2
    [ -f "$RUNTIME_LOG" ] && cat "$RUNTIME_LOG" >&2 || true
    exit 1
}

start_watcher() {
    export CLAUDE_PROJECTS_DIR="$PROJECTS_DIR"
    export CLAUDE_WATCH_INTERVAL=0.2
    : > "$RUNTIME_LOG"

    (
        # shellcheck disable=SC1091
        source "$REPO_ROOT/scripts/watchers/claude_watcher.sh"

        if (( $# > 0 )); then "$@"; fi

        notify_callback() {
            local watcher_type="$1"
            local event_type="$2"
            local message="$3"
            local session_id="$4"
            local event_id="$5"

            printf '%s|%s|%s|%s|%s\n' \
                "$watcher_type" \
                "$event_type" \
                "$session_id" \
                "$event_id" \
                "$message" >> "$EVENT_LOG"
        }

        claude_watcher_init
        claude_watcher_run notify_callback "$RUNTIME_LOG"
    ) &
    WATCHER_PID=$!
}

append_json_line() {
    local file_path="$1"
    local line="$2"

    mkdir -p "$(dirname "$file_path")"
    printf '%s\n' "$line" >> "$file_path"
}

user_prompt_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"
    local is_sidechain="${5:-false}"

    printf '{"type":"user","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":"%s"},"promptSource":"typed","uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$text" "$uuid"
}

tool_result_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local uuid="$4"
    local is_sidechain="${5:-false}"

    printf '{"type":"user","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s"}]},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$tool_use_id" "$uuid"
}

tool_result_text_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local text="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    printf '{"type":"user","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s","content":"%s"}]},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$tool_use_id" "$text" "$uuid"
}

async_agent_result_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local agent_id="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    tool_result_text_line "$session_id" "$cwd" "$tool_use_id" \
        "Async agent launched successfully. agentId: $agent_id" "$uuid" "$is_sidechain"
}

async_agent_result_array_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local agent_id="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    printf '{"type":"user","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s","content":[{"type":"text","text":"Async agent launched successfully.\\nagentId: %s"}]}]},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$tool_use_id" "$agent_id" "$uuid"
}

assistant_tool_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_name="$3"
    local tool_id="$4"
    local input_json="$5"
    local uuid="$6"
    local is_sidechain="${7:-false}"

    printf '{"type":"assistant","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"assistant","content":[{"type":"tool_use","name":"%s","id":"%s","input":%s}],"stop_reason":"tool_use"},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$tool_name" "$tool_id" "$input_json" "$uuid"
}

# An assistant tool_use record that also carries stop_reason=end_turn (for
# example a question or plan approval requested at the end of a turn).
assistant_tool_end_turn_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_name="$3"
    local tool_id="$4"
    local input_json="$5"
    local uuid="$6"
    local is_sidechain="${7:-false}"

    printf '{"type":"assistant","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"assistant","content":[{"type":"tool_use","name":"%s","id":"%s","input":%s}],"stop_reason":"end_turn"},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$tool_name" "$tool_id" "$input_json" "$uuid"
}

# SendMessage resume: an assistant SendMessage tool_use followed by a user
# tool_result. The result content is itself a JSON document, so build that
# record with jq to escape the embedded JSON string correctly.
send_message_tool_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local agent_id="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    assistant_tool_line "$session_id" "$cwd" "SendMessage" "$tool_use_id" \
        "{\"to\":\"$agent_id\",\"summary\":\"Resume agent\",\"message\":\"Please continue.\"}" \
        "$uuid" "$is_sidechain"
}

send_message_result_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local result_content="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    jq -cn \
        --arg sessionId "$session_id" \
        --arg cwd "$cwd" \
        --arg toolUseId "$tool_use_id" \
        --arg content "$result_content" \
        --arg uuid "$uuid" \
        --argjson isSidechain "$is_sidechain" \
        '{type:"user", isSidechain:$isSidechain, sessionId:$sessionId, cwd:$cwd, message:{role:"user", content:[{type:"tool_result", tool_use_id:$toolUseId, content:$content}]}, uuid:$uuid}'
}

# The real corpus also emits the tool_result content as an array of text
# blocks wrapping the same JSON document.
send_message_result_array_line() {
    local session_id="$1"
    local cwd="$2"
    local tool_use_id="$3"
    local result_content="$4"
    local uuid="$5"
    local is_sidechain="${6:-false}"

    jq -cn \
        --arg sessionId "$session_id" \
        --arg cwd "$cwd" \
        --arg toolUseId "$tool_use_id" \
        --arg content "$result_content" \
        --arg uuid "$uuid" \
        --argjson isSidechain "$is_sidechain" \
        '{type:"user", isSidechain:$isSidechain, sessionId:$sessionId, cwd:$cwd, message:{role:"user", content:[{type:"tool_result", tool_use_id:$toolUseId, content:[{type:"text", text:$content}]}]}, uuid:$uuid}'
}

send_message_resumed_content() {
    local agent_id="$1"

    printf '{"success":true,"message":"Resuming agent %s","resumedAgentId":"%s"}' \
        "$agent_id" "$agent_id"
}

send_message_failed_resumed_content() {
    local agent_id="$1"

    printf '{"success":false,"message":"Resume failed","resumedAgentId":"%s"}' \
        "$agent_id"
}

assistant_end_line() {
    local session_id="$1"
    local cwd="$2"
    local uuid="$3"
    local is_sidechain="${4:-false}"

    printf '{"type":"assistant","isSidechain":%s,"sessionId":"%s","cwd":"%s","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"},"uuid":"%s"}' \
        "$is_sidechain" "$session_id" "$cwd" "$uuid"
}

system_turn_duration_line() {
    local session_id="$1"
    local cwd="$2"
    local uuid="$3"

    printf '{"type":"system","subtype":"turn_duration","sessionId":"%s","cwd":"%s","uuid":"%s"}' \
        "$session_id" "$cwd" "$uuid"
}

interrupt_line() {
    local session_id="$1"
    local cwd="$2"
    local uuid="$3"

    printf '{"type":"user","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"uuid":"%s"}' \
        "$session_id" "$cwd" "$uuid"
}

system_user_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"

    printf '{"type":"user","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":"%s"},"promptSource":"system","uuid":"%s"}' \
        "$session_id" "$cwd" "$text" "$uuid"
}

system_user_array_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"

    printf '{"type":"user","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":[{"type":"text","text":"%s"}]},"promptSource":"system","uuid":"%s"}' \
        "$session_id" "$cwd" "$text" "$uuid"
}

task_notification_text() {
    local task_id="$1"
    local tool_use_id="$2"
    local status="${3:-completed}"

    printf '<task-notification><task-id>%s</task-id><tool-use-id>%s</tool-use-id><status>%s</status></task-notification>' \
        "$task_id" "$tool_use_id" "$status"
}

task_notification_task_only_text() {
    local task_id="$1"
    local status="${2:-completed}"

    printf '<task-notification><task-id>%s</task-id><status>%s</status></task-notification>' \
        "$task_id" "$status"
}

meta_user_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"

    printf '{"type":"user","isSidechain":false,"isMeta":true,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":"%s"},"uuid":"%s"}' \
        "$session_id" "$cwd" "$text" "$uuid"
}

untyped_user_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"

    printf '{"type":"user","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":"%s"},"uuid":"%s"}' \
        "$session_id" "$cwd" "$text" "$uuid"
}

queued_user_line() {
    local session_id="$1"
    local cwd="$2"
    local text="$3"
    local uuid="$4"

    printf '{"type":"user","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"user","content":"%s"},"promptSource":"queued","origin":{"kind":"human"},"uuid":"%s"}' \
        "$session_id" "$cwd" "$text" "$uuid"
}

queue_operation_line() {
    local session_id="$1"
    local operation="$2"
    local content="$3"
    local uuid="$4"
    local cwd="${5:-}"

    printf '{"type":"queue-operation","operation":"%s","sessionId":"%s","cwd":"%s","content":"%s","uuid":"%s"}' \
        "$operation" "$session_id" "$cwd" "$content" "$uuid"
}

SESSION_A="aaaaaaaa-1111-7111-8111-111111111111"
SESSION_B="bbbbbbbb-2222-7222-8222-222222222222"
SESSION_Q="cccccccc-3333-7333-8333-333333333333"
SESSION_I="dddddddd-4444-7444-8444-444444444444"
SESSION_SUB="eeeeeeee-5555-7555-8555-555555555555"
SESSION_T="ffffffff-6666-7666-8666-666666666666"
SESSION_M="99999999-7777-7777-8777-777777777777"
SESSION_P="abababab-8888-7888-8888-888888888888"
SESSION_N="cdcdcdcd-9999-7999-8999-999999999999"
SESSION_ASYNC="12341234-abcd-7abc-8abc-abcdefabcdef"
SESSION_SYNC="23452345-bcde-7bcd-8bcd-bcdefabcdefa"
SESSION_BGB="34563456-cdef-7cde-8cde-cdefabcdefab"
SESSION_GEN="45674567-defa-7def-8def-defabcdefabc"
SESSION_FAKE="56785678-efab-7efa-8efa-efabcdefabcd"
SESSION_TASKID="67896789-fabc-7fab-8fab-fabcdefabcde"
SESSION_RESUME="789a789a-abcd-7abc-8abc-abcdefabcdef"
SESSION_ARR="89ab89ab-bcde-7bcd-8bcd-bcdefabcdefa"
SESSION_ISO_A="9abc9abc-cdef-7cde-8cde-cdefabcdefab"
SESSION_ISO_B="abcdabcd-defa-7def-8def-defabcdefabc"
SESSION_GATE="bcdebcde-abcd-7abc-8abc-abcdefabcdef"
SESSION_R17_A="cafe0001-aaaa-7aaa-8aaa-aaaaaaaaaaaa"
SESSION_R17_B="cafe0002-bbbb-7bbb-8bbb-bbbbbbbbbbbb"
SESSION_R18="cafe0003-cccc-7ccc-8ccc-cccccccccccc"
SESSION_R19="cafe0004-dddd-7ddd-8ddd-dddddddddddd"
SESSION_R19_B="cafe0005-eeee-7eee-8eee-eeeeeeeeeeee"
SESSION_R20="cafe0006-aaaa-7aaa-8aaa-aaaaaaaaaaaa"
SESSION_R21_NA="cafe0007-bbbb-7bbb-8bbb-bbbbbbbbbbbb"
SESSION_R21_NB="cafe0008-cccc-7ccc-8ccc-cccccccccccc"
SESSION_R21_X="cafe0009-dddd-7ddd-8ddd-dddddddddddd"
SESSION_R21_Y="cafe000a-eeee-7eee-8eee-eeeeeeeeeeee"
SESSION_R21_GATE="cafe000b-ffff-7fff-8fff-ffffffffffff"
SESSION_R21_FAIL="cafe000c-abcd-7abc-8abc-abcdefabcdef"
SESSION_R22="cafe000d-1111-7111-8111-111111111111"
SESSION_R23="cafe000e-2222-7222-8222-222222222222"
SESSION_R24="cafe000f-3333-7333-8333-333333333333"
SESSION_R25="cafe0010-4444-7444-8444-444444444444"
SESSION_R26="cafe0011-5555-7555-8555-555555555555"
SESSION_R27="cafe0012-6666-7666-8666-666666666666"
SESSION_R28="cafe0013-7777-7777-8777-777777777777"
SESSION_R29="cafe0014-8888-7888-8888-888888888888"
SESSION_R30="cafe0015-9999-7999-8999-999999999999"
SESSION_R31="cafe0016-aaaa-7aaa-8aaa-aaaaaaaaaaaa"
SESSION_R32="cafe0017-bbbb-7bbb-8bbb-bbbbbbbbbbbb"
SESSION_R33="cafe0018-cccc-7ccc-8ccc-cccccccccccc"
SESSION_R34="cafe0019-dddd-7ddd-8ddd-dddddddddddd"
SESSION_R35="cafe001a-eeee-7eee-8eee-eeeeeeeeeeee"
SESSION_R36="cafe001b-ffff-7fff-8fff-ffffffffffff"
SESSION_R37="cafe001c-aaaa-7aaa-8aaa-aaaaaaaaaaaa"
SESSION_R38="cafe001d-3838-7383-8383-383838383838"
SESSION_R39="cafe001e-3939-7393-8393-393939393939"
SESSION_R40="cafe001f-4040-7404-8404-404040404040"

# ---------------------------------------------------------------------------
# Version detection and compatibility checks
# ---------------------------------------------------------------------------
(
    export CLAUDE_PROJECTS_DIR="$TMP_DIR/unit-projects"
    mkdir -p "$CLAUDE_PROJECTS_DIR/unit-project"

    # shellcheck disable=SC1091
    source "$REPO_ROOT/scripts/watchers/claude_watcher.sh"

    if ! claude_watcher_init; then
        echo "Expected claude_watcher_init to succeed for an existing projects dir." >&2
        exit 1
    fi
    if [ "$CLAUDE_WATCH_SOURCE" != "projects_jsonl" ]; then
        echo "Expected CLAUDE_WATCH_SOURCE=projects_jsonl, got '$CLAUDE_WATCH_SOURCE'." >&2
        exit 1
    fi

    fake_bin="$TMP_DIR/fake-bin"
    mkdir -p "$fake_bin"
    printf '#!/usr/bin/env bash\nprintf "2.1.314 (Claude Code)\\n"\n' > "$fake_bin/claude"
    chmod +x "$fake_bin/claude"
    export PATH="$fake_bin:$PATH"

    # A session record with a different version must not win over `claude --version`.
    printf '%s\n' \
        '{"type":"user","isSidechain":false,"sessionId":"9.9.9-session","cwd":"/tmp/unit-project","version":"9.9.9","message":{"role":"user","content":"unit prompt"},"uuid":"unit-user"}' \
        > "$CLAUDE_PROJECTS_DIR/unit-project/14141414-cccc-7ccc-8ccc-cccccccccccc.jsonl"

    detected_version=$(claude_installed_version_detect)
    if [ "$detected_version" != "2.1.314" ]; then
        echo "Expected claude_installed_version_detect to parse '2.1.314 (Claude Code)', got '$detected_version'." >&2
        exit 1
    fi

    if [ "$(claude_compatibility_status "")" != "unknown" ]; then
        echo "Expected empty version to report unknown compatibility." >&2
        exit 1
    fi
    if [ "$(claude_compatibility_status "2.1.314")" != "ok" ]; then
        echo "Expected verified max version 2.1.314 to report ok compatibility." >&2
        exit 1
    fi
    if [ "$(claude_compatibility_status "2.1.300")" != "ok" ]; then
        echo "Expected older version 2.1.300 to report ok compatibility." >&2
        exit 1
    fi
    if [ "$(claude_compatibility_status "2.1.315")" != "recheck needed" ]; then
        echo "Expected newer version without observed sessions to report recheck needed." >&2
        exit 1
    fi

    compat_dir="$TMP_DIR/compat-projects"
    compat_session="12121212-aaaa-7aaa-8aaa-aaaaaaaaaaaa"
    compat_file="$compat_dir/compat-project/$compat_session.jsonl"
    mkdir -p "$(dirname "$compat_file")"
    printf '%s\n' \
        '{"type":"user","isSidechain":false,"sessionId":"12121212-aaaa-7aaa-8aaa-aaaaaaaaaaaa","cwd":"/tmp/compat-project","version":"2.1.320","message":{"role":"user","content":"compatibility prompt"},"promptSource":"typed","uuid":"compat-user"}' \
        '{"type":"assistant","isSidechain":false,"sessionId":"12121212-aaaa-7aaa-8aaa-aaaaaaaaaaaa","cwd":"/tmp/compat-project","version":"2.1.320","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"},"uuid":"compat-assistant"}' > "$compat_file"

    CLAUDE_PROJECTS_DIR="$compat_dir"
    if [ "$(claude_compatibility_status "2.1.320")" != "event format observed" ]; then
        echo "Expected matching newer main-session evidence to report event format observed." >&2
        exit 1
    fi
    if [ "$(claude_compatibility_status "2.1.321")" != "recheck needed" ]; then
        echo "Expected a different newer version to still report recheck needed." >&2
        exit 1
    fi

    sidechain_file="$compat_dir/sidechain-project/13131313-bbbb-7bbb-8bbb-bbbbbbbbbbbb.jsonl"
    mkdir -p "$(dirname "$sidechain_file")"
    printf '%s\n' \
        '{"type":"user","isSidechain":true,"sessionId":"13131313-bbbb-7bbb-8bbb-bbbbbbbbbbbb","cwd":"/tmp/sidechain-project","version":"2.1.322","message":{"role":"user","content":"sidechain prompt"},"uuid":"side-user"}' \
        '{"type":"assistant","isSidechain":true,"sessionId":"13131313-bbbb-7bbb-8bbb-bbbbbbbbbbbb","cwd":"/tmp/sidechain-project","version":"2.1.322","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"},"uuid":"side-assistant"}' > "$sidechain_file"

    if [ "$(claude_compatibility_status "2.1.322")" != "recheck needed" ]; then
        echo "Expected sidechain-only evidence not to count as a real main session." >&2
        exit 1
    fi

    non_typed_file="$compat_dir/non-typed-project/15151515-eeee-7eee-8eee-eeeeeeeeeeee.jsonl"
    mkdir -p "$(dirname "$non_typed_file")"
    printf '%s\n' \
        '{"type":"user","isSidechain":false,"sessionId":"15151515-eeee-7eee-8eee-eeeeeeeeeeee","cwd":"/tmp/non-typed-project","version":"2.1.323","promptSource":"system","message":{"role":"user","content":"<task-notification>compat background task</task-notification>"},"uuid":"non-typed-user"}' \
        '{"type":"assistant","isSidechain":false,"sessionId":"15151515-eeee-7eee-8eee-eeeeeeeeeeee","cwd":"/tmp/non-typed-project","version":"2.1.323","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"},"uuid":"non-typed-assistant"}' > "$non_typed_file"

    if [ "$(claude_compatibility_status "2.1.323")" != "recheck needed" ]; then
        echo "Expected non-typed user records not to count as a real main session." >&2
        exit 1
    fi

    queued_file="$compat_dir/queued-project/16161616-ffff-7fff-8fff-ffffffffffff.jsonl"
    mkdir -p "$(dirname "$queued_file")"
    printf '%s\n' \
        '{"type":"user","isSidechain":false,"sessionId":"16161616-ffff-7fff-8fff-ffffffffffff","cwd":"/tmp/queued-project","version":"2.1.324","promptSource":"queued","origin":{"kind":"human"},"message":{"role":"user","content":"queued compatibility prompt"},"uuid":"queued-user"}' \
        '{"type":"assistant","isSidechain":false,"sessionId":"16161616-ffff-7fff-8fff-ffffffffffff","cwd":"/tmp/queued-project","version":"2.1.324","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"},"uuid":"queued-assistant"}' > "$queued_file"

    if [ "$(claude_compatibility_status "2.1.324")" != "event format observed" ]; then
        echo "Expected queued human prompts to count as a real main session." >&2
        exit 1
    fi
)

# ---------------------------------------------------------------------------
# Turn completion: history replay, tool context, message sanitization,
# turn_duration de-duplication, and newly created session files.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run1-projects"
session_a_file="$PROJECTS_DIR/project-x/$SESSION_A.jsonl"
mkdir -p "$(dirname "$session_a_file")"
append_json_line "$session_a_file" "$(user_prompt_line "$SESSION_A" "/tmp/private-parent/project-x" "historical-private-prompt" "hist-user")"
append_json_line "$session_a_file" "$(assistant_end_line "$SESSION_A" "/tmp/private-parent/project-x" "hist-assistant")"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="
assert_runtime_log_contains "source=projects_jsonl"

append_json_line "$session_a_file" "$(user_prompt_line "$SESSION_A" "/tmp/private-parent/project-x" "please run secret-prompt-body" "user-a")"
append_json_line "$session_a_file" "$(assistant_tool_line "$SESSION_A" "/tmp/private-parent/project-x" "Bash" "toolu_bash_1" '{"command":"curl -H Authorization:Bearer-secret-tool-param https://internal.example"}' "assistant-tool-a")"
append_json_line "$session_a_file" "$(tool_result_line "$SESSION_A" "/tmp/private-parent/project-x" "toolu_bash_1" "tool-result-a")"
append_json_line "$session_a_file" "$(assistant_end_line "$SESSION_A" "/tmp/private-parent/project-x" "assistant-end-a")"
append_json_line "$session_a_file" "$(system_turn_duration_line "$SESSION_A" "/tmp/private-parent/project-x" "system-a")"

wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_A|"
assert_contains '项目：project-x。'
assert_contains '最近工具：Bash。'
assert_not_contains 'historical-private-prompt'
assert_not_contains 'secret-prompt-body'
assert_not_contains 'Bearer-secret-tool-param'
assert_not_contains '/tmp/private-parent/project-x'
assert_message_not_contains "$SESSION_A"
assert_event_count 1 "turn-complete event after end_turn and turn_duration"

session_b_file="$PROJECTS_DIR/project-y/$SESSION_B.jsonl"
append_json_line "$session_b_file" "$(user_prompt_line "$SESSION_B" "/tmp/project-y" "new session prompt" "user-b")"
append_json_line "$session_b_file" "$(assistant_end_line "$SESSION_B" "/tmp/project-y" "assistant-end-b")"

wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_B|"
assert_contains '项目：project-y。'
assert_event_count 2 "events after a session file created while running"

stop_watcher

# ---------------------------------------------------------------------------
# Questions are notified once per tool_use id; interrupts suppress
# turn_duration; subagent files never notify.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run2-projects"
session_q_file="$PROJECTS_DIR/project-x/$SESSION_Q.jsonl"
session_i_file="$PROJECTS_DIR/project-x/$SESSION_I.jsonl"
session_sub_main_file="$PROJECTS_DIR/project-x/$SESSION_SUB.jsonl"
session_sub_agent_file="$PROJECTS_DIR/project-x/$SESSION_SUB/subagents/agent-1.jsonl"
mkdir -p "$(dirname "$session_q_file")" "$(dirname "$session_i_file")" "$(dirname "$session_sub_agent_file")"
: > "$session_q_file"
: > "$session_i_file"
: > "$session_sub_main_file"
: > "$session_sub_agent_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

question_tool_line=$(assistant_tool_line \
    "$SESSION_Q" "/tmp/private-parent/project-q" "AskUserQuestion" "toolu_question_1" \
    '{"questions":[{"question":"secret-question-body"}]}' "assistant-question-q")
append_json_line "$session_q_file" "$(user_prompt_line "$SESSION_Q" "/tmp/private-parent/project-q" "question turn prompt" "user-q")"
append_json_line "$session_q_file" "$question_tool_line"
append_json_line "$session_q_file" "$question_tool_line"

append_json_line "$session_i_file" "$(user_prompt_line "$SESSION_I" "/tmp/private-parent/project-i" "interrupt turn prompt" "user-i")"
append_json_line "$session_i_file" "$(assistant_tool_line "$SESSION_I" "/tmp/private-parent/project-i" "Bash" "toolu_i_bash" '{"command":"git status"}' "assistant-tool-i")"
append_json_line "$session_i_file" "$(interrupt_line "$SESSION_I" "/tmp/private-parent/project-i" "interrupt-i")"
append_json_line "$session_i_file" "$(system_turn_duration_line "$SESSION_I" "/tmp/private-parent/project-i" "system-i")"

append_json_line "$session_sub_agent_file" "$(user_prompt_line "$SESSION_SUB" "/tmp/private-parent/project-sub" "subagent prompt" "sub-user" true)"
append_json_line "$session_sub_agent_file" "$(assistant_tool_line "$SESSION_SUB" "/tmp/private-parent/project-sub" "AskUserQuestion" "toolu_sub_question" '{"questions":[{"question":"subagent-private-question"}]}' "sub-question" true)"
append_json_line "$session_sub_agent_file" "$(assistant_end_line "$SESSION_SUB" "/tmp/private-parent/project-sub" "sub-end" true)"

wait_for_event_count 1
sleep 0.5

assert_contains "claude|question_requested|$SESSION_Q|toolu_question_1|"
assert_contains '项目：project-q。'
assert_not_contains "claude|turn_complete|$SESSION_I|"
assert_not_contains "claude|question_requested|$SESSION_I|"
assert_not_contains "claude|turn_complete|$SESSION_SUB|"
assert_not_contains "claude|question_requested|$SESSION_SUB|"
assert_not_contains 'secret-question-body'
assert_not_contains 'subagent-private-question'
assert_message_not_contains "$SESSION_Q"
assert_event_count 1 "question event after duplicate AskUserQuestion and interrupt suppression"

append_json_line "$session_q_file" "$(assistant_end_line "$SESSION_Q" "/tmp/private-parent/project-q" "assistant-end-q")"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_Q|"
assert_not_contains "claude|turn_complete|$SESSION_I|"
assert_event_count 2 "events after the question turn completes"

stop_watcher

# ---------------------------------------------------------------------------
# Truncated/rewritten session files reset their offset and keep working.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run3-projects"
session_t_file="$PROJECTS_DIR/project-trunc/$SESSION_T.jsonl"
mkdir -p "$(dirname "$session_t_file")"
append_json_line "$session_t_file" "$(user_prompt_line "$SESSION_T" "/tmp/project-trunc" "before truncate prompt" "user-t-before")"
append_json_line "$session_t_file" "$(assistant_tool_line "$SESSION_T" "/tmp/project-trunc" "Bash" "toolu_t_before" '{"command":"ls"}' "assistant-t-before")"
append_json_line "$session_t_file" "$(assistant_end_line "$SESSION_T" "/tmp/project-trunc" "assistant-end-before")"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

: > "$session_t_file"
append_json_line "$session_t_file" "$(user_prompt_line "$SESSION_T" "/tmp/project-trunc" "after truncate prompt" "user-t-after")"
append_json_line "$session_t_file" "$(assistant_end_line "$SESSION_T" "/tmp/project-trunc" "assistant-end-after")"

wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_T|"
assert_runtime_log_contains "claude_watcher reset file=$session_t_file"
assert_event_count 1 "event after a truncated session file was rewritten"

stop_watcher

# ---------------------------------------------------------------------------
# isSidechain lines inside a main session file are ignored, while later
# main-session lines in that same file keep working.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run4-projects"
session_m_file="$PROJECTS_DIR/project-side/$SESSION_M.jsonl"
mkdir -p "$(dirname "$session_m_file")"
: > "$session_m_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_m_file" "$(user_prompt_line "$SESSION_M" "/tmp/private-parent/project-side" "mixed file prompt" "user-m")"
append_json_line "$session_m_file" "$(assistant_tool_line "$SESSION_M" "/tmp/private-parent/project-side" "AskUserQuestion" "toolu_m_side_question" '{"questions":[{"question":"sidechain-question-secret"}]}' "sidechain-question-m" true)"
append_json_line "$session_m_file" "$(assistant_end_line "$SESSION_M" "/tmp/private-parent/project-side" "sidechain-end-m" true)"
sleep 0.7
assert_event_count 0 "events after sidechain question and end_turn lines"
assert_not_contains 'sidechain-question-secret'

append_json_line "$session_m_file" "$(assistant_end_line "$SESSION_M" "/tmp/private-parent/project-side" "main-end-m" false)"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_M|"
assert_event_count 1 "event after a main-session end_turn following an ignored sidechain line"

stop_watcher

# ---------------------------------------------------------------------------
# A partially written line (no trailing newline) is not processed until the
# line is complete; the completed line is then read exactly once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run5-projects"
session_p_file="$PROJECTS_DIR/project-partial/$SESSION_P.jsonl"
mkdir -p "$(dirname "$session_p_file")"
: > "$session_p_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

printf '%s' "$(user_prompt_line "$SESSION_P" "/tmp/project-partial" "partial line prompt" "user-p")" >> "$session_p_file"
sleep 0.6
assert_event_count 0 "events for a partially written line without a trailing newline"

printf '\n' >> "$session_p_file"
append_json_line "$session_p_file" "$(assistant_end_line "$SESSION_P" "/tmp/project-partial" "assistant-end-p")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_P|"
assert_event_count 1 "event after the partial line was completed"
stop_watcher

# ---------------------------------------------------------------------------
# Only typed user prompts (promptSource=typed, not isMeta) start a new turn.
# Background task notifications, system reminders and slash command output
# must not produce a completion notification.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run6-projects"
session_n_file="$PROJECTS_DIR/project-nontyped/$SESSION_N.jsonl"
mkdir -p "$(dirname "$session_n_file")"
: > "$session_n_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_n_file" "$(system_user_line "$SESSION_N" "/tmp/project-nontyped" '<task-notification>secret-background-task</task-notification>' "system-n-1")"
append_json_line "$session_n_file" "$(assistant_end_line "$SESSION_N" "/tmp/project-nontyped" "end-after-system-n-1")"
append_json_line "$session_n_file" "$(system_turn_duration_line "$SESSION_N" "/tmp/project-nontyped" "duration-after-system-n-1")"
sleep 0.6
assert_event_count 0 "events for a background task notification turn"

append_json_line "$session_n_file" "$(meta_user_line "$SESSION_N" "/tmp/project-nontyped" '<system-reminder>secret-meta-reminder</system-reminder>' "meta-n-2")"
append_json_line "$session_n_file" "$(assistant_end_line "$SESSION_N" "/tmp/project-nontyped" "end-after-meta-n-2")"
sleep 0.6
assert_event_count 0 "events for a system-reminder turn"

append_json_line "$session_n_file" "$(untyped_user_line "$SESSION_N" "/tmp/project-nontyped" '<local-command-stdout>Set model</local-command-stdout>' "untyped-n-3")"
append_json_line "$session_n_file" "$(assistant_end_line "$SESSION_N" "/tmp/project-nontyped" "end-after-untyped-n-3")"
sleep 0.6
assert_event_count 0 "events for an untyped slash command turn"

append_json_line "$session_n_file" "$(user_prompt_line "$SESSION_N" "/tmp/project-nontyped" "real typed prompt" "typed-n-4")"
append_json_line "$session_n_file" "$(system_turn_duration_line "$SESSION_N" "/tmp/project-nontyped" "duration-after-typed-n-4")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_N|"
assert_not_contains 'secret-background-task'
assert_not_contains 'secret-meta-reminder'
assert_event_count 1 "event for the typed prompt after non-typed user lines"

# turn_duration alone completes the turn; a later end_turn must not repeat it.
append_json_line "$session_n_file" "$(assistant_end_line "$SESSION_N" "/tmp/project-nontyped" "end-after-typed-n-4")"
sleep 0.6
assert_event_count 1 "turn_duration and end_turn are de-duplicated"

# A queued human prompt (promptSource=queued) is a real turn and must notify.
append_json_line "$session_n_file" "$(queued_user_line "$SESSION_N" "/tmp/project-nontyped" "queued prompt" "queued-n-5")"
append_json_line "$session_n_file" "$(assistant_end_line "$SESSION_N" "/tmp/project-nontyped" "end-after-queued-n-5")"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_N|end-after-queued-n-5|"
assert_event_count 2 "event for a queued human prompt"
stop_watcher

# ---------------------------------------------------------------------------
# Async subagents: a turn is not complete while agents launched in the current
# turn are still running. Completion is withheld until every launched agent
# has sent a task notification.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run7-projects"
session_async_file="$PROJECTS_DIR/project-async/$SESSION_ASYNC.jsonl"
mkdir -p "$(dirname "$session_async_file")"
: > "$session_async_file"

AGENT_ID_1="agent-async-11111111"
AGENT_ID_2="agent-async-22222222"
ASYNC_NOTIFY_1=$(task_notification_text "$AGENT_ID_1" "toolu_async_1")
ASYNC_NOTIFY_2=$(task_notification_text "$AGENT_ID_2" "toolu_async_2")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# 1. Two async agents launched in one turn: premature end_turn/turn_duration
#    must not notify.
append_json_line "$session_async_file" "$(user_prompt_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "secret-async-prompt-body" "user-async-1")"
append_json_line "$session_async_file" "$(assistant_tool_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "Agent" "toolu_async_1" '{"description":"secret-agent-description-1","prompt":"secret-agent-prompt-1"}' "assistant-async-tool-1")"
append_json_line "$session_async_file" "$(assistant_tool_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "Agent" "toolu_async_2" '{"description":"secret-agent-description-2","prompt":"secret-agent-prompt-2"}' "assistant-async-tool-2")"
append_json_line "$session_async_file" "$(async_agent_result_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "toolu_async_1" "$AGENT_ID_1" "async-result-1")"
# One launch uses the array-of-text tool_result shape from the real corpus.
append_json_line "$session_async_file" "$(async_agent_result_array_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "toolu_async_2" "$AGENT_ID_2" "async-result-2")"
append_json_line "$session_async_file" "$(assistant_end_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "end-async-premature")"
append_json_line "$session_async_file" "$(system_turn_duration_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "duration-async-premature")"
sleep 0.6

assert_event_count 0 "events for a turn with two pending async agents"
assert_runtime_log_contains "claude_watcher defer"
assert_not_contains 'secret-async-prompt-body'
assert_not_contains 'secret-agent-description-1'
assert_not_contains 'secret-agent-prompt-1'

# 2. Agent 1 notifies via a promptSource=system user string. One agent is
#    still pending, so the following end_turn stays suppressed.
append_json_line "$session_async_file" "$(system_user_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "$ASYNC_NOTIFY_1" "system-async-notify-1")"
append_json_line "$session_async_file" "$(assistant_end_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "end-async-after-notify-1")"
sleep 0.6

assert_event_count 0 "events after one of two async agents notified"
assert_not_contains "claude|turn_complete|$SESSION_ASYNC|end-async-after-notify-1|"

# The same notification may also appear as queue-operation enqueue/remove
# lines; duplicate removals are idempotent and still leave agent 2 pending.
append_json_line "$session_async_file" "$(queue_operation_line "$SESSION_ASYNC" "enqueue" "$ASYNC_NOTIFY_1" "queue-async-enqueue-1")"
append_json_line "$session_async_file" "$(queue_operation_line "$SESSION_ASYNC" "remove" "$ASYNC_NOTIFY_1" "queue-async-remove-1")"
append_json_line "$session_async_file" "$(assistant_end_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "end-async-after-duplicate-1")"
sleep 0.6

assert_event_count 0 "events after duplicate task notifications for the same agent"

# 3. Agent 2 notifies via a top-level queue-operation event. Once the last
#    pending agent is gone the next end_turn notifies exactly once.
append_json_line "$session_async_file" "$(queue_operation_line "$SESSION_ASYNC" "enqueue" "$ASYNC_NOTIFY_2" "queue-async-enqueue-2")"
append_json_line "$session_async_file" "$(assistant_end_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "end-async-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_ASYNC|end-async-final|"
assert_not_contains "claude|turn_complete|$SESSION_ASYNC|end-async-premature|"
assert_not_contains "claude|turn_complete|$SESSION_ASYNC|end-async-after-notify-1|"
assert_event_count 1 "one turn_complete after the last async agent notified"
assert_message_not_contains "$SESSION_ASYNC"

# A following turn_duration is de-duplicated as before.
append_json_line "$session_async_file" "$(system_turn_duration_line "$SESSION_ASYNC" "/tmp/private-parent/project-async" "duration-async-final")"
sleep 0.6
assert_event_count 1 "turn_duration after the notified end_turn adds no event"
stop_watcher

# ---------------------------------------------------------------------------
# A synchronous Agent result (no async launch marker) is not tracked and the
# turn notifies normally.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run8-projects"
session_sync_file="$PROJECTS_DIR/project-sync/$SESSION_SYNC.jsonl"
mkdir -p "$(dirname "$session_sync_file")"
: > "$session_sync_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_sync_file" "$(user_prompt_line "$SESSION_SYNC" "/tmp/private-parent/project-sync" "secret-sync-prompt-body" "user-sync-1")"
append_json_line "$session_sync_file" "$(assistant_tool_line "$SESSION_SYNC" "/tmp/private-parent/project-sync" "Agent" "toolu_sync_1" '{"description":"sync-agent-description"}' "assistant-sync-tool-1")"
append_json_line "$session_sync_file" "$(tool_result_text_line "$SESSION_SYNC" "/tmp/private-parent/project-sync" "toolu_sync_1" "Agent completed synchronously. result-secret-sync" "sync-result-1")"
append_json_line "$session_sync_file" "$(assistant_end_line "$SESSION_SYNC" "/tmp/private-parent/project-sync" "end-sync")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_SYNC|end-sync|"
assert_event_count 1 "event for a synchronous Agent result"
assert_not_contains 'secret-sync-prompt-body'
assert_not_contains 'result-secret-sync'
assert_message_not_contains "$SESSION_SYNC"
stop_watcher

# ---------------------------------------------------------------------------
# A background Bash task notification never adds a pending agent, so the turn
# notifies normally.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run9-projects"
session_bgb_file="$PROJECTS_DIR/project-bash-bg/$SESSION_BGB.jsonl"
mkdir -p "$(dirname "$session_bgb_file")"
: > "$session_bgb_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_bgb_file" "$(user_prompt_line "$SESSION_BGB" "/tmp/private-parent/project-bash-bg" "secret-bash-bg-prompt-body" "user-bgb-1")"
append_json_line "$session_bgb_file" "$(assistant_tool_line "$SESSION_BGB" "/tmp/private-parent/project-bash-bg" "Bash" "toolu_bg_bash_1" '{"command":"make build &","run_in_background":true}' "assistant-bgb-tool-1")"
append_json_line "$session_bgb_file" "$(system_user_line "$SESSION_BGB" "/tmp/private-parent/project-bash-bg" "$(task_notification_text "bash-task-1" "toolu_bg_bash_1")" "system-bgb-notify-1")"
append_json_line "$session_bgb_file" "$(assistant_end_line "$SESSION_BGB" "/tmp/private-parent/project-bash-bg" "end-bash-bg")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_BGB|end-bash-bg|"
assert_event_count 1 "event for a background Bash task notification"
assert_not_contains 'secret-bash-bg-prompt-body'
assert_message_not_contains "$SESSION_BGB"
stop_watcher

# ---------------------------------------------------------------------------
# A new typed prompt bumps the generation, so a pending agent from the old
# turn no longer blocks the new turn. Its late notification is harmless.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run10-projects"
session_gen_file="$PROJECTS_DIR/project-generation/$SESSION_GEN.jsonl"
mkdir -p "$(dirname "$session_gen_file")"
: > "$session_gen_file"

AGENT_ID_GEN="agent-generation-1"
GEN_NOTIFY=$(task_notification_text "$AGENT_ID_GEN" "toolu_gen_1")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_gen_file" "$(user_prompt_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "secret-gen-old-prompt" "user-gen-1")"
append_json_line "$session_gen_file" "$(assistant_tool_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "Agent" "toolu_gen_1" '{"description":"gen-agent-description"}' "assistant-gen-tool-1")"
append_json_line "$session_gen_file" "$(async_agent_result_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "toolu_gen_1" "$AGENT_ID_GEN" "gen-async-result-1")"
append_json_line "$session_gen_file" "$(assistant_end_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "end-gen-premature")"
sleep 0.6

assert_event_count 0 "events for a suppressed turn with a pending async agent"

append_json_line "$session_gen_file" "$(user_prompt_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "secret-gen-new-prompt" "user-gen-2")"
append_json_line "$session_gen_file" "$(assistant_end_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "end-gen-new")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_GEN|end-gen-new|"
assert_not_contains "claude|turn_complete|$SESSION_GEN|end-gen-premature|"
assert_event_count 1 "new typed prompt notifies despite the old pending agent"
assert_not_contains 'secret-gen-old-prompt'
assert_not_contains 'secret-gen-new-prompt'
assert_message_not_contains "$SESSION_GEN"

# The old agent's late notification must not add or block events.
append_json_line "$session_gen_file" "$(system_user_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "$GEN_NOTIFY" "system-gen-late-notify-1")"
append_json_line "$session_gen_file" "$(assistant_end_line "$SESSION_GEN" "/tmp/private-parent/project-generation" "end-gen-late")"
sleep 0.6

assert_event_count 1 "late notification for an old-generation agent is harmless"
assert_not_contains "claude|turn_complete|$SESSION_GEN|end-gen-late|"
stop_watcher

# ---------------------------------------------------------------------------
# A non-Agent (Bash) tool result whose text starts with the async launch
# marker must not be tracked: only Agent/Task tool_use ids observed in the main
# session count. The turn completes normally with no deferral.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run11-projects"
session_fake_file="$PROJECTS_DIR/project-fake-marker/$SESSION_FAKE.jsonl"
mkdir -p "$(dirname "$session_fake_file")"
: > "$session_fake_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_fake_file" "$(user_prompt_line "$SESSION_FAKE" "/tmp/private-parent/project-fake-marker" "secret-fake-marker-prompt-body" "user-fake-1")"
append_json_line "$session_fake_file" "$(assistant_tool_line "$SESSION_FAKE" "/tmp/private-parent/project-fake-marker" "Bash" "toolu_fake_async_marker" '{"command":"grep -r Async transcript.log"}' "assistant-fake-tool-1")"
append_json_line "$session_fake_file" "$(tool_result_text_line "$SESSION_FAKE" "/tmp/private-parent/project-fake-marker" "toolu_fake_async_marker" "Async agent launched successfully. agentId: fake-agent (quoted from a transcript)" "fake-result-1")"
append_json_line "$session_fake_file" "$(assistant_end_line "$SESSION_FAKE" "/tmp/private-parent/project-fake-marker" "end-fake-marker")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_FAKE|end-fake-marker|"
assert_event_count 1 "event for a Bash result starting with the async marker"
assert_runtime_log_not_contains "claude_watcher defer"
assert_not_contains 'secret-fake-marker-prompt-body'
assert_not_contains 'fake-agent'
assert_not_contains 'Async agent launched successfully'
assert_message_not_contains "$SESSION_FAKE"
stop_watcher

# ---------------------------------------------------------------------------
# A stopped-agent notification may carry only <task-id> (the agentId) without
# <tool-use-id>; the agent lookup must still release the pending launch.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run12-projects"
session_taskid_file="$PROJECTS_DIR/project-taskid/$SESSION_TASKID.jsonl"
mkdir -p "$(dirname "$session_taskid_file")"
: > "$session_taskid_file"

AGENT_ID_TASKID="agent-taskid-11111111"
TASKID_NOTIFY=$(task_notification_task_only_text "$AGENT_ID_TASKID" "stopped")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_taskid_file" "$(user_prompt_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "secret-taskid-prompt-body" "user-taskid-1")"
append_json_line "$session_taskid_file" "$(assistant_tool_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "Agent" "toolu_taskid_1" '{"description":"taskid-agent-description"}' "assistant-taskid-tool-1")"
append_json_line "$session_taskid_file" "$(async_agent_result_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "toolu_taskid_1" "$AGENT_ID_TASKID" "taskid-async-result-1")"
append_json_line "$session_taskid_file" "$(assistant_end_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "end-taskid-premature")"
sleep 0.6
assert_event_count 0 "events with a pending agent before its task-id notification"

append_json_line "$session_taskid_file" "$(system_user_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "$TASKID_NOTIFY" "system-taskid-notify-1")"
append_json_line "$session_taskid_file" "$(assistant_end_line "$SESSION_TASKID" "/tmp/private-parent/project-taskid" "end-taskid-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_TASKID|end-taskid-final|"
assert_not_contains "claude|turn_complete|$SESSION_TASKID|end-taskid-premature|"
assert_event_count 1 "task-id-only stopped notification releases the pending agent"
assert_not_contains 'secret-taskid-prompt-body'
assert_not_contains 'agent-taskid-11111111'
assert_message_not_contains "$SESSION_TASKID"
stop_watcher

# ---------------------------------------------------------------------------
# A SendMessage resume notification repeats the same <task-id> with a new
# <tool-use-id>. It must be idempotent and must not clear the other pending
# agent.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run13-projects"
session_resume_file="$PROJECTS_DIR/project-resume/$SESSION_RESUME.jsonl"
mkdir -p "$(dirname "$session_resume_file")"
: > "$session_resume_file"

AGENT_ID_RESUME_1="agent-resume-11111111"
AGENT_ID_RESUME_2="agent-resume-22222222"
RESUME_NOTIFY_1=$(task_notification_text "$AGENT_ID_RESUME_1" "toolu_resume_1")
RESUME_NOTIFY_RESUMED=$(task_notification_text "$AGENT_ID_RESUME_1" "toolu_resume_1_resumed")
RESUME_NOTIFY_2=$(task_notification_text "$AGENT_ID_RESUME_2" "toolu_resume_2")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_resume_file" "$(user_prompt_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "secret-resume-prompt-body" "user-resume-1")"
append_json_line "$session_resume_file" "$(assistant_tool_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "Agent" "toolu_resume_1" '{"description":"resume-agent-1"}' "assistant-resume-tool-1")"
append_json_line "$session_resume_file" "$(assistant_tool_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "Agent" "toolu_resume_2" '{"description":"resume-agent-2"}' "assistant-resume-tool-2")"
append_json_line "$session_resume_file" "$(async_agent_result_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "toolu_resume_1" "$AGENT_ID_RESUME_1" "resume-async-result-1")"
append_json_line "$session_resume_file" "$(async_agent_result_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "toolu_resume_2" "$AGENT_ID_RESUME_2" "resume-async-result-2")"

append_json_line "$session_resume_file" "$(system_user_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "$RESUME_NOTIFY_1" "system-resume-notify-1")"
append_json_line "$session_resume_file" "$(system_user_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "$RESUME_NOTIFY_RESUMED" "system-resume-notify-1-resumed")"
append_json_line "$session_resume_file" "$(assistant_end_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "end-resume-mid")"
sleep 0.6

assert_event_count 0 "resume duplicate leaves the second agent pending"
assert_not_contains "claude|turn_complete|$SESSION_RESUME|end-resume-mid|"

append_json_line "$session_resume_file" "$(system_user_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "$RESUME_NOTIFY_2" "system-resume-notify-2")"
append_json_line "$session_resume_file" "$(assistant_end_line "$SESSION_RESUME" "/tmp/private-parent/project-resume" "end-resume-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_RESUME|end-resume-final|"
assert_not_contains "claude|turn_complete|$SESSION_RESUME|end-resume-mid|"
assert_event_count 1 "final agent notification completes the turn exactly once"
assert_not_contains 'secret-resume-prompt-body'
assert_message_not_contains "$SESSION_RESUME"
stop_watcher

# ---------------------------------------------------------------------------
# A promptSource=system notification may carry its body as an array of text
# blocks instead of a string; it must still release the pending agent.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run14-projects"
session_arr_file="$PROJECTS_DIR/project-array-notify/$SESSION_ARR.jsonl"
mkdir -p "$(dirname "$session_arr_file")"
: > "$session_arr_file"

AGENT_ID_ARR="agent-array-11111111"
ARR_NOTIFY=$(task_notification_text "$AGENT_ID_ARR" "toolu_array_notify_1")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_arr_file" "$(user_prompt_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "secret-array-notify-prompt-body" "user-arr-1")"
append_json_line "$session_arr_file" "$(assistant_tool_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "Agent" "toolu_array_notify_1" '{"description":"array-agent-description"}' "assistant-arr-tool-1")"
append_json_line "$session_arr_file" "$(async_agent_result_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "toolu_array_notify_1" "$AGENT_ID_ARR" "arr-async-result-1")"
append_json_line "$session_arr_file" "$(assistant_end_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "end-arr-premature")"
sleep 0.6
assert_event_count 0 "events with a pending agent before the array notification"

append_json_line "$session_arr_file" "$(system_user_array_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "$ARR_NOTIFY" "system-arr-notify-1")"
append_json_line "$session_arr_file" "$(assistant_end_line "$SESSION_ARR" "/tmp/private-parent/project-array-notify" "end-arr-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_ARR|end-arr-final|"
assert_not_contains "claude|turn_complete|$SESSION_ARR|end-arr-premature|"
assert_event_count 1 "array-of-text notification releases the pending agent"
assert_not_contains 'secret-array-notify-prompt-body'
assert_message_not_contains "$SESSION_ARR"
stop_watcher

# ---------------------------------------------------------------------------
# Task-id lookups are session-scoped: another session's task-id-only
# notification must not release this session's pending agent. Both sessions
# keep working independently. Barriers order the writes so the foreign
# notification is definitely processed before A's follow-up end_turn.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run15-projects"
session_iso_a_file="$PROJECTS_DIR/project-iso/$SESSION_ISO_A.jsonl"
session_iso_b_file="$PROJECTS_DIR/project-iso/$SESSION_ISO_B.jsonl"
mkdir -p "$(dirname "$session_iso_a_file")"
: > "$session_iso_a_file"
: > "$session_iso_b_file"

AGENT_ID_ISO="agent-iso-11111111"
ISO_NOTIFY_REAL=$(task_notification_text "$AGENT_ID_ISO" "toolu_iso_x")
ISO_NOTIFY_FOREIGN=$(task_notification_task_only_text "$AGENT_ID_ISO" "stopped")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# Barrier 1: A launches an async agent and prematurely ends the turn.
append_json_line "$session_iso_a_file" "$(user_prompt_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "secret-iso-a-prompt" "user-iso-a-1")"
append_json_line "$session_iso_a_file" "$(assistant_tool_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "Agent" "toolu_iso_x" '{"description":"iso-agent-description"}' "assistant-iso-a-tool-1")"
append_json_line "$session_iso_a_file" "$(async_agent_result_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "toolu_iso_x" "$AGENT_ID_ISO" "iso-a-async-result-1")"
append_json_line "$session_iso_a_file" "$(assistant_end_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "end-iso-a-premature")"
sleep 0.5

assert_event_count 0 "events after A's premature end_turn with its agent pending"
assert_not_contains "claude|turn_complete|$SESSION_ISO_A|end-iso-a-premature|"

# Barrier 2: B starts its own turn and emits a task-id-only notification for
# A's agent id. Wait so this is definitely processed before A's next end_turn.
append_json_line "$session_iso_b_file" "$(user_prompt_line "$SESSION_ISO_B" "/tmp/private-parent/project-iso" "secret-iso-b-prompt" "user-iso-b-1")"
append_json_line "$session_iso_b_file" "$(system_user_line "$SESSION_ISO_B" "/tmp/private-parent/project-iso" "$ISO_NOTIFY_FOREIGN" "system-iso-b-notify-foreign")"
sleep 0.5

# Barrier 3: A is still pending. If B's foreign notification leaked and cleared
# A's pending entry, this end_turn would notify; the prefix guard must prevent it.
append_json_line "$session_iso_a_file" "$(assistant_end_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "end-iso-a-still-pending")"
sleep 0.5

assert_event_count 0 "foreign session task-id notification does not release the pending agent"
assert_not_contains "claude|turn_complete|$SESSION_ISO_A|end-iso-a-still-pending|"

# A's real notification (with A's tool-use-id) releases it.
append_json_line "$session_iso_a_file" "$(system_user_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "$ISO_NOTIFY_REAL" "system-iso-a-notify-real")"
append_json_line "$session_iso_a_file" "$(assistant_end_line "$SESSION_ISO_A" "/tmp/private-parent/project-iso" "end-iso-a-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_ISO_A|end-iso-a-final|"
assert_not_contains "claude|turn_complete|$SESSION_ISO_A|end-iso-a-premature|"
assert_not_contains "claude|turn_complete|$SESSION_ISO_A|end-iso-a-still-pending|"

# Session B's own typed turn still notifies normally.
append_json_line "$session_iso_b_file" "$(assistant_end_line "$SESSION_ISO_B" "/tmp/private-parent/project-iso" "end-iso-b-final")"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_ISO_B|end-iso-b-final|"
assert_event_count 2 "both sessions complete independently"
assert_not_contains 'secret-iso-a-prompt'
assert_not_contains 'secret-iso-b-prompt'
assert_message_not_contains "$SESSION_ISO_A"
assert_message_not_contains "$SESSION_ISO_B"
stop_watcher

# ---------------------------------------------------------------------------
# Notification gating: only system/task-notification records may remove
# pending agents. A typed prompt that quotes a valid task-notification block
# starts a new generation and must notify its own end_turn, not be swallowed.
# Two agents are launched so a leaked removal of agent 1 still leaves agent 2
# blocking the stale generation.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run16-projects"
session_gate_file="$PROJECTS_DIR/project-gate/$SESSION_GATE.jsonl"
mkdir -p "$(dirname "$session_gate_file")"
: > "$session_gate_file"

AGENT_ID_GATE_1="agent-gate-11111111"
AGENT_ID_GATE_2="agent-gate-22222222"
GATE_QUOTED_NOTIFY="quoted transcript: $(task_notification_text "$AGENT_ID_GATE_1" "toolu_gate_1")"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_gate_file" "$(user_prompt_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "secret-gate-old-prompt" "user-gate-1")"
append_json_line "$session_gate_file" "$(assistant_tool_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "Agent" "toolu_gate_1" '{"description":"gate-agent-1"}' "assistant-gate-tool-1")"
append_json_line "$session_gate_file" "$(assistant_tool_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "Agent" "toolu_gate_2" '{"description":"gate-agent-2"}' "assistant-gate-tool-2")"
append_json_line "$session_gate_file" "$(async_agent_result_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "toolu_gate_1" "$AGENT_ID_GATE_1" "gate-async-result-1")"
append_json_line "$session_gate_file" "$(async_agent_result_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "toolu_gate_2" "$AGENT_ID_GATE_2" "gate-async-result-2")"

# A real typed prompt that happens to quote a task-notification block.
append_json_line "$session_gate_file" "$(user_prompt_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "$GATE_QUOTED_NOTIFY" "user-gate-2")"
append_json_line "$session_gate_file" "$(assistant_end_line "$SESSION_GATE" "/tmp/private-parent/project-gate" "end-gate-new")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_GATE|end-gate-new|"
assert_event_count 1 "typed prompt quoting a task notification is not swallowed"
assert_not_contains 'secret-gate-old-prompt'
assert_not_contains "$AGENT_ID_GATE_1"
assert_not_contains "$AGENT_ID_GATE_2"
assert_message_not_contains "$SESSION_GATE"
stop_watcher

# ---------------------------------------------------------------------------
# Two concurrent sessions, each with two async agents, interleaved one
# completion at a time. Notifications and pending state are session-scoped:
# A's completion must never release B's pending agents (or vice versa), and
# premature end_turns never notify. The two sessions deliberately share
# tool_use ids so a session-blind lookup would collide.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run17-projects"
session_r17_a_file="$PROJECTS_DIR/project-r17-a/$SESSION_R17_A.jsonl"
session_r17_b_file="$PROJECTS_DIR/project-r17-b/$SESSION_R17_B.jsonl"
mkdir -p "$(dirname "$session_r17_a_file")" "$(dirname "$session_r17_b_file")"
: > "$session_r17_a_file"
: > "$session_r17_b_file"

TOOL_R17_1="toolu_run17_shared_1"
TOOL_R17_2="toolu_run17_shared_2"
AGENT_R17_A1="agent-run17-a-11111111"
AGENT_R17_A2="agent-run17-a-22222222"
AGENT_R17_B1="agent-run17-b-11111111"
AGENT_R17_B2="agent-run17-b-22222222"
R17_NOTIFY_A1=$(task_notification_text "$AGENT_R17_A1" "$TOOL_R17_1")
R17_NOTIFY_A2=$(task_notification_text "$AGENT_R17_A2" "$TOOL_R17_2")
R17_NOTIFY_B1=$(task_notification_text "$AGENT_R17_B1" "$TOOL_R17_1")
R17_NOTIFY_B2=$(task_notification_text "$AGENT_R17_B2" "$TOOL_R17_2")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# Barrier 1: both sessions launch two async agents (one string result and one
# array-of-text result each) and end prematurely.
append_json_line "$session_r17_a_file" "$(user_prompt_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "secret-run17-a-prompt" "user-r17-a-1")"
append_json_line "$session_r17_a_file" "$(assistant_tool_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "Agent" "$TOOL_R17_1" '{"description":"run17-a-agent-1"}' "assistant-r17-a-tool-1")"
append_json_line "$session_r17_a_file" "$(assistant_tool_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "Agent" "$TOOL_R17_2" '{"description":"run17-a-agent-2"}' "assistant-r17-a-tool-2")"
append_json_line "$session_r17_a_file" "$(async_agent_result_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "$TOOL_R17_1" "$AGENT_R17_A1" "r17-a-async-result-1")"
append_json_line "$session_r17_a_file" "$(async_agent_result_array_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "$TOOL_R17_2" "$AGENT_R17_A2" "r17-a-async-result-2")"
append_json_line "$session_r17_a_file" "$(assistant_end_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "r17-a-premature")"
append_json_line "$session_r17_a_file" "$(system_turn_duration_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "r17-a-duration-premature")"

append_json_line "$session_r17_b_file" "$(user_prompt_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "secret-run17-b-prompt" "user-r17-b-1")"
append_json_line "$session_r17_b_file" "$(assistant_tool_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "Agent" "$TOOL_R17_1" '{"description":"run17-b-agent-1"}' "assistant-r17-b-tool-1")"
append_json_line "$session_r17_b_file" "$(assistant_tool_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "Agent" "$TOOL_R17_2" '{"description":"run17-b-agent-2"}' "assistant-r17-b-tool-2")"
append_json_line "$session_r17_b_file" "$(async_agent_result_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "$TOOL_R17_1" "$AGENT_R17_B1" "r17-b-async-result-1")"
append_json_line "$session_r17_b_file" "$(async_agent_result_array_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "$TOOL_R17_2" "$AGENT_R17_B2" "r17-b-async-result-2")"
append_json_line "$session_r17_b_file" "$(assistant_end_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "r17-b-premature")"
append_json_line "$session_r17_b_file" "$(system_turn_duration_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "r17-b-duration-premature")"
sleep 0.7

assert_event_count 0 "events while both sessions have two pending async agents"
assert_runtime_log_contains "claude_watcher defer"

# Barrier 2: A's first notification releases only A's first agent.
append_json_line "$session_r17_a_file" "$(system_user_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "$R17_NOTIFY_A1" "system-r17-a-notify-1")"
sleep 0.5
assert_event_count 0 "A still has one pending agent after its first notification"
assert_not_contains "claude|turn_complete|$SESSION_R17_A|r17-a-premature|"

# Barrier 3: B's first notification releases only B's first agent.
append_json_line "$session_r17_b_file" "$(system_user_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "$R17_NOTIFY_B1" "system-r17-b-notify-1")"
sleep 0.5
assert_event_count 0 "B still has one pending agent after its first notification"
assert_not_contains "claude|turn_complete|$SESSION_R17_B|r17-b-premature|"

# Barrier 4: B's notification must not have released A's remaining agent; this
# end_turn stays suppressed while A still has one agent pending.
append_json_line "$session_r17_a_file" "$(assistant_end_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "r17-a-still-pending")"
sleep 0.5
assert_event_count 0 "B's notification never releases A's pending agent"
assert_not_contains "claude|turn_complete|$SESSION_R17_A|r17-a-still-pending|"

# Barrier 5: A's second notification plus the end_turn completes A exactly once.
append_json_line "$session_r17_a_file" "$(system_user_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "$R17_NOTIFY_A2" "system-r17-a-notify-2")"
append_json_line "$session_r17_a_file" "$(assistant_end_line "$SESSION_R17_A" "/tmp/private-parent/project-r17-a" "r17-a-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R17_A|r17-a-final|"
assert_not_contains "claude|turn_complete|$SESSION_R17_A|r17-a-premature|"
assert_not_contains "claude|turn_complete|$SESSION_R17_A|r17-a-still-pending|"
assert_event_count 1 "A completes after both of its agents notified"

# Barrier 6: A's notifications must not have released B's remaining agent;
# B's end_turn stays suppressed.
append_json_line "$session_r17_b_file" "$(assistant_end_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "r17-b-still-pending")"
sleep 0.5
assert_event_count 1 "A's notifications never release B's pending agent"
assert_not_contains "claude|turn_complete|$SESSION_R17_B|r17-b-still-pending|"

# Barrier 7: B's second notification plus the end_turn completes B exactly once.
append_json_line "$session_r17_b_file" "$(system_user_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "$R17_NOTIFY_B2" "system-r17-b-notify-2")"
append_json_line "$session_r17_b_file" "$(assistant_end_line "$SESSION_R17_B" "/tmp/private-parent/project-r17-b" "r17-b-final")"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R17_B|r17-b-final|"
assert_not_contains "claude|turn_complete|$SESSION_R17_B|r17-b-premature|"
assert_not_contains "claude|turn_complete|$SESSION_R17_B|r17-b-still-pending|"
assert_not_contains "claude|turn_complete|$SESSION_R17_A|r17-a-still-pending|"
assert_event_count 2 "both sessions complete independently after their agents notified"
assert_not_contains 'secret-run17-a-prompt'
assert_not_contains 'secret-run17-b-prompt'
assert_not_contains 'run17-a-agent-1'
assert_not_contains 'run17-b-agent-1'
assert_message_not_contains "$SESSION_R17_A"
assert_message_not_contains "$SESSION_R17_B"
stop_watcher

# ---------------------------------------------------------------------------
# Interrupt then continue: the interrupt suppresses the interrupted turn and
# emits no turn_interrupted event (Claude has no interrupt notification). An
# end_turn/turn_duration arriving after the interrupt (with no pending agents
# left) must stay suppressed. A new typed prompt then starts a new generation
# that ignores a late launch from the interrupted generation, and that agent's
# late notification stays inert.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run18-projects"
session_r18_file="$PROJECTS_DIR/project-r18/$SESSION_R18.jsonl"
mkdir -p "$(dirname "$session_r18_file")"
: > "$session_r18_file"

TOOL_R18_OLD="toolu_run18_old_1"
AGENT_R18_OLD="agent-run18-old-11111111"
TOOL_R18_LATE="toolu_run18_late_1"
AGENT_R18_LATE="agent-run18-late-11111111"
R18_NOTIFY_OLD=$(task_notification_text "$AGENT_R18_OLD" "$TOOL_R18_OLD")
R18_NOTIFY_LATE=$(task_notification_text "$AGENT_R18_LATE" "$TOOL_R18_LATE")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# 1. A typed prompt launches an async agent; the premature end_turn and
#    turn_duration stay suppressed.
append_json_line "$session_r18_file" "$(user_prompt_line "$SESSION_R18" "/tmp/private-parent/project-r18" "secret-run18-old-prompt" "user-r18-1")"
append_json_line "$session_r18_file" "$(assistant_tool_line "$SESSION_R18" "/tmp/private-parent/project-r18" "Agent" "$TOOL_R18_OLD" '{"description":"run18-old-agent"}' "assistant-r18-tool-1")"
append_json_line "$session_r18_file" "$(async_agent_result_line "$SESSION_R18" "/tmp/private-parent/project-r18" "$TOOL_R18_OLD" "$AGENT_R18_OLD" "r18-async-result-1")"
append_json_line "$session_r18_file" "$(assistant_end_line "$SESSION_R18" "/tmp/private-parent/project-r18" "r18-old-premature")"
append_json_line "$session_r18_file" "$(system_turn_duration_line "$SESSION_R18" "/tmp/private-parent/project-r18" "r18-old-duration-premature")"
sleep 0.6
assert_event_count 0 "events with a pending agent before the interrupt"

# 2. The interrupt clears the active turn but must not emit anything, and no
#    turn_interrupted event type may exist.
append_json_line "$session_r18_file" "$(interrupt_line "$SESSION_R18" "/tmp/private-parent/project-r18" "r18-interrupt")"
sleep 0.6
assert_event_count 0 "events after the interrupt"
assert_not_contains "turn_interrupted"

# 2b. The interrupted turn's agent completion arrives and releases its pending
#     entry (the notification itself emits nothing). The end_turn/turn_duration
#     that follow now have no pending agent to mask them, so only the interrupt
#     suppression can keep the event count at zero.
append_json_line "$session_r18_file" "$(system_user_line "$SESSION_R18" "/tmp/private-parent/project-r18" "$R18_NOTIFY_OLD" "system-r18-notify-after-interrupt")"
sleep 0.4
assert_event_count 0 "the interrupted agent's notification emits nothing"
append_json_line "$session_r18_file" "$(assistant_end_line "$SESSION_R18" "/tmp/private-parent/project-r18" "end-after-interrupt")"
append_json_line "$session_r18_file" "$(system_turn_duration_line "$SESSION_R18" "/tmp/private-parent/project-r18" "duration-after-interrupt")"
sleep 0.6
assert_event_count 0 "end_turn and turn_duration after the interrupt stay suppressed"
assert_not_contains "claude|turn_complete|$SESSION_R18|end-after-interrupt|"

# 2c. A late async launch from the interrupted generation is recorded after the
#     interrupt (interleaved writes). It stays pending into the next generation.
append_json_line "$session_r18_file" "$(assistant_tool_line "$SESSION_R18" "/tmp/private-parent/project-r18" "Agent" "$TOOL_R18_LATE" '{"description":"run18-late-agent"}' "assistant-r18-tool-2")"
append_json_line "$session_r18_file" "$(async_agent_result_line "$SESSION_R18" "/tmp/private-parent/project-r18" "$TOOL_R18_LATE" "$AGENT_R18_LATE" "r18-async-result-2")"
sleep 0.5
assert_event_count 0 "a late launch from the interrupted generation adds no event"

# 3. A new typed prompt starts a new generation; the old pending agent does not
#    block it.
append_json_line "$session_r18_file" "$(user_prompt_line "$SESSION_R18" "/tmp/private-parent/project-r18" "secret-run18-new-prompt" "user-r18-2")"
append_json_line "$session_r18_file" "$(assistant_end_line "$SESSION_R18" "/tmp/private-parent/project-r18" "r18-new-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R18|r18-new-final|"
assert_not_contains "claude|turn_complete|$SESSION_R18|r18-old-premature|"
assert_not_contains "claude|turn_complete|$SESSION_R18|end-after-interrupt|"
assert_not_contains "turn_interrupted"
assert_event_count 1 "new typed prompt after an interrupt notifies exactly once"

# 4. The late agent's notification and another end_turn add no event.
append_json_line "$session_r18_file" "$(system_user_line "$SESSION_R18" "/tmp/private-parent/project-r18" "$R18_NOTIFY_LATE" "system-r18-late-notify")"
append_json_line "$session_r18_file" "$(assistant_end_line "$SESSION_R18" "/tmp/private-parent/project-r18" "r18-late-end")"
sleep 0.6
assert_event_count 1 "late notification for the interrupted generation is inert"
assert_not_contains "claude|turn_complete|$SESSION_R18|r18-late-end|"
assert_not_contains 'secret-run18-old-prompt'
assert_not_contains 'secret-run18-new-prompt'
assert_not_contains "$AGENT_R18_OLD"
assert_not_contains "$AGENT_R18_LATE"
assert_message_not_contains "$SESSION_R18"
stop_watcher

# ---------------------------------------------------------------------------
# AskUserQuestion while async agents are pending: the question is notified once
# (duplicate tool_use lines de-duplicate), the answer and intervening end_turns
# add nothing, and the agents' notifications eventually complete the turn. The
# question body must never leak into any event or notification message.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run19-projects"
session_r19_file="$PROJECTS_DIR/project-r19/$SESSION_R19.jsonl"
session_r19_b_file="$PROJECTS_DIR/project-r19-b/$SESSION_R19_B.jsonl"
mkdir -p "$(dirname "$session_r19_file")" "$(dirname "$session_r19_b_file")"
: > "$session_r19_file"
: > "$session_r19_b_file"

TOOL_R19_Q="toolu_run19_question"
TOOL_R19_1="toolu_run19_agent_1"
TOOL_R19_2="toolu_run19_agent_2"
AGENT_R19_1="agent-run19-11111111"
AGENT_R19_2="agent-run19-22222222"
R19_NOTIFY_1=$(task_notification_text "$AGENT_R19_1" "$TOOL_R19_1")
R19_NOTIFY_2=$(task_notification_text "$AGENT_R19_2" "$TOOL_R19_2")
R19_QUESTION_BODY="secret-run19-question-body"
R19_QUESTION_BODY_B="secret-run19-b-question-body"
R19_QUESTION_TOOL_LINE=$(assistant_tool_line "$SESSION_R19" "/tmp/private-parent/project-r19" "AskUserQuestion" "$TOOL_R19_Q" "{\"questions\":[{\"question\":\"$R19_QUESTION_BODY\"}]}" "assistant-r19-question")
# The second session deliberately reuses the same AskUserQuestion tool_use id.
R19_QUESTION_TOOL_LINE_B=$(assistant_tool_line "$SESSION_R19_B" "/tmp/private-parent/project-r19-b" "AskUserQuestion" "$TOOL_R19_Q" "{\"questions\":[{\"question\":\"$R19_QUESTION_BODY_B\"}]}" "assistant-r19-b-question")

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r19_file" "$(user_prompt_line "$SESSION_R19" "/tmp/private-parent/project-r19" "secret-run19-prompt" "user-r19-1")"
append_json_line "$session_r19_file" "$(assistant_tool_line "$SESSION_R19" "/tmp/private-parent/project-r19" "Agent" "$TOOL_R19_1" '{"description":"run19-agent-1"}' "assistant-r19-tool-1")"
append_json_line "$session_r19_file" "$(assistant_tool_line "$SESSION_R19" "/tmp/private-parent/project-r19" "Agent" "$TOOL_R19_2" '{"description":"run19-agent-2"}' "assistant-r19-tool-2")"
append_json_line "$session_r19_file" "$(async_agent_result_line "$SESSION_R19" "/tmp/private-parent/project-r19" "$TOOL_R19_1" "$AGENT_R19_1" "r19-async-result-1")"
append_json_line "$session_r19_file" "$(async_agent_result_array_line "$SESSION_R19" "/tmp/private-parent/project-r19" "$TOOL_R19_2" "$AGENT_R19_2" "r19-async-result-2")"
append_json_line "$session_r19_file" "$R19_QUESTION_TOOL_LINE"
# The same question line repeated must not notify twice.
append_json_line "$session_r19_file" "$R19_QUESTION_TOOL_LINE"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|question_requested|$SESSION_R19|$TOOL_R19_Q|"
assert_event_count 1 "one question event for the first session despite a duplicate line"

# A second session reuses the same AskUserQuestion tool_use id. Question dedup
# is session-scoped, so this must notify once more.
append_json_line "$session_r19_b_file" "$(user_prompt_line "$SESSION_R19_B" "/tmp/private-parent/project-r19-b" "secret-run19-b-prompt" "user-r19-b-1")"
append_json_line "$session_r19_b_file" "$R19_QUESTION_TOOL_LINE_B"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|question_requested|$SESSION_R19_B|$TOOL_R19_Q|"
assert_event_count 2 "one question event per session despite a shared tool_use id"

# Answering the question is a user tool_result line and emits nothing.
append_json_line "$session_r19_file" "$(tool_result_text_line "$SESSION_R19" "/tmp/private-parent/project-r19" "$TOOL_R19_Q" "answer text" "r19-answer")"
sleep 0.5
assert_event_count 2 "answering the question adds no event"

# The turn's end_turn is still suppressed: two agents are pending.
append_json_line "$session_r19_file" "$(assistant_end_line "$SESSION_R19" "/tmp/private-parent/project-r19" "r19-end-pending-2")"
sleep 0.5
assert_event_count 2 "end_turn with two pending agents adds no completion"
assert_not_contains "claude|turn_complete|$SESSION_R19|r19-end-pending-2|"

# One agent notified: one still pending, so the turn stays suppressed.
append_json_line "$session_r19_file" "$(system_user_line "$SESSION_R19" "/tmp/private-parent/project-r19" "$R19_NOTIFY_1" "system-r19-notify-1")"
append_json_line "$session_r19_file" "$(assistant_end_line "$SESSION_R19" "/tmp/private-parent/project-r19" "r19-end-pending-1")"
sleep 0.6
assert_event_count 2 "end_turn with one pending agent adds no completion"
assert_not_contains "claude|turn_complete|$SESSION_R19|r19-end-pending-1|"

# The last agent notifies: the final end_turn completes the turn exactly once.
append_json_line "$session_r19_file" "$(system_user_line "$SESSION_R19" "/tmp/private-parent/project-r19" "$R19_NOTIFY_2" "system-r19-notify-2")"
append_json_line "$session_r19_file" "$(assistant_end_line "$SESSION_R19" "/tmp/private-parent/project-r19" "r19-final")"
wait_for_event_count 3
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R19|r19-final|"
assert_not_contains "claude|turn_complete|$SESSION_R19|r19-end-pending-2|"
assert_not_contains "claude|turn_complete|$SESSION_R19|r19-end-pending-1|"
assert_not_contains "$R19_QUESTION_BODY"
assert_not_contains "$R19_QUESTION_BODY_B"
assert_message_not_contains "$R19_QUESTION_BODY"
assert_message_not_contains "$R19_QUESTION_BODY_B"
assert_message_not_contains "$SESSION_R19"
assert_message_not_contains "$SESSION_R19_B"
assert_event_count 3 "two question events plus one final completion"
stop_watcher

# ---------------------------------------------------------------------------
# SendMessage resume: an agent that already sent its completion notification
# can be resumed. The resume result (resumedAgentId) re-marks that agent
# pending, so premature end_turn/turn_duration after the resume stay deferred
# until the resumed agent notifies again. The resumed notification repeats the
# same task-id but may carry the SendMessage tool-use-id.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run20-projects"
session_r20_file="$PROJECTS_DIR/project-r20/$SESSION_R20.jsonl"
mkdir -p "$(dirname "$session_r20_file")"
: > "$session_r20_file"

TOOL_R20_1="toolu_r20_1"
SEND_R20="call_send_r20"
AGENT_R20_1="agent-r20-1"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# 1. Launch an async agent and end the turn prematurely: deferred.
append_json_line "$session_r20_file" "$(user_prompt_line "$SESSION_R20" "/tmp/private-parent/project-r20" "secret-r20-prompt" "user-r20-1")"
append_json_line "$session_r20_file" "$(assistant_tool_line "$SESSION_R20" "/tmp/private-parent/project-r20" "Agent" "$TOOL_R20_1" '{"description":"r20-agent"}' "assistant-r20-tool-1")"
append_json_line "$session_r20_file" "$(async_agent_result_line "$SESSION_R20" "/tmp/private-parent/project-r20" "$TOOL_R20_1" "$AGENT_R20_1" "r20-async-result-1")"
append_json_line "$session_r20_file" "$(assistant_end_line "$SESSION_R20" "/tmp/private-parent/project-r20" "end-r20-premature")"
append_json_line "$session_r20_file" "$(system_turn_duration_line "$SESSION_R20" "/tmp/private-parent/project-r20" "dur-r20-premature")"
sleep 0.6
assert_event_count 0 "events while the launched agent is pending"
assert_runtime_log_contains "claude_watcher defer"

# 2. The original agent notification releases it, but the turn is not ended.
append_json_line "$session_r20_file" "$(system_user_line "$SESSION_R20" "/tmp/private-parent/project-r20" "$(task_notification_text "$AGENT_R20_1" "$TOOL_R20_1")" "system-r20-notify-1")"
sleep 0.4
assert_event_count 0 "the original agent notification emits nothing"

# 3. SendMessage resumes the same agent. The resumedAgentId re-marks it
#    pending, so a premature end_turn/turn_duration must stay deferred.
append_json_line "$session_r20_file" "$(send_message_tool_line "$SESSION_R20" "/tmp/private-parent/project-r20" "$SEND_R20" "$AGENT_R20_1" "assistant-r20-send")"
append_json_line "$session_r20_file" "$(send_message_result_line "$SESSION_R20" "/tmp/private-parent/project-r20" "$SEND_R20" "$(send_message_resumed_content "$AGENT_R20_1")" "r20-send-result")"
append_json_line "$session_r20_file" "$(assistant_end_line "$SESSION_R20" "/tmp/private-parent/project-r20" "end-r20-while-resumed")"
append_json_line "$session_r20_file" "$(system_turn_duration_line "$SESSION_R20" "/tmp/private-parent/project-r20" "dur-r20-while-resumed")"
sleep 0.6
assert_event_count 0 "a resumed agent re-defers the turn"
assert_not_contains "claude|turn_complete|$SESSION_R20|end-r20-while-resumed|"

# 4. The resumed agent notifies again (same task-id, SendMessage tool-use-id);
#    the final end_turn completes the turn exactly once.
append_json_line "$session_r20_file" "$(system_user_line "$SESSION_R20" "/tmp/private-parent/project-r20" "$(task_notification_text "$AGENT_R20_1" "$SEND_R20")" "system-r20-notify-2")"
append_json_line "$session_r20_file" "$(assistant_end_line "$SESSION_R20" "/tmp/private-parent/project-r20" "end-r20-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R20|end-r20-final|"
assert_not_contains "claude|turn_complete|$SESSION_R20|end-r20-premature|"
assert_not_contains "claude|turn_complete|$SESSION_R20|end-r20-while-resumed|"
assert_event_count 1 "the resumed agent's notification completes the turn once"

# A following turn_duration is de-duplicated as before.
append_json_line "$session_r20_file" "$(system_turn_duration_line "$SESSION_R20" "/tmp/private-parent/project-r20" "dur-r20-final")"
sleep 0.6
assert_event_count 1 "turn_duration after the completed turn adds no event"

assert_not_contains 'secret-r20-prompt'
assert_not_contains "$AGENT_R20_1"
assert_message_not_contains "$SESSION_R20"
stop_watcher

# ---------------------------------------------------------------------------
# SendMessage resume negatives: only a successful resume of an agent launched
# in this session re-defers. A delivered/failed send without resumedAgentId
# notifies normally, and a cross-session resume neither defers the sending
# session nor clears the launching session's pending agent.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run21-projects"
session_r21_na_file="$PROJECTS_DIR/project-r21-na/$SESSION_R21_NA.jsonl"
session_r21_nb_file="$PROJECTS_DIR/project-r21-nb/$SESSION_R21_NB.jsonl"
session_r21_x_file="$PROJECTS_DIR/project-r21-x/$SESSION_R21_X.jsonl"
session_r21_y_file="$PROJECTS_DIR/project-r21-y/$SESSION_R21_Y.jsonl"
session_r21_gate_file="$PROJECTS_DIR/project-r21-gate/$SESSION_R21_GATE.jsonl"
session_r21_fail_file="$PROJECTS_DIR/project-r21-fail/$SESSION_R21_FAIL.jsonl"
mkdir -p "$(dirname "$session_r21_na_file")" "$(dirname "$session_r21_nb_file")" \
    "$(dirname "$session_r21_x_file")" "$(dirname "$session_r21_y_file")" \
    "$(dirname "$session_r21_gate_file")" "$(dirname "$session_r21_fail_file")"
: > "$session_r21_na_file"
: > "$session_r21_nb_file"
: > "$session_r21_x_file"
: > "$session_r21_y_file"
: > "$session_r21_gate_file"
: > "$session_r21_fail_file"

AGENT_R21_SHARED="agent-r21-shared"
TOOL_R21_X="toolu_r21_x"
SEND_R21_NA="call_send_r21_na"
SEND_R21_NB="call_send_r21_nb"
SEND_R21_Y="call_send_r21_y"
AGENT_R21_GATE="agent-r21-gate"
TOOL_R21_GATE="toolu_r21_gate"
BASH_R21_GATE="toolu_r21_gate_bash"
AGENT_R21_FAIL="agent-r21-fail"
TOOL_R21_FAIL="toolu_r21_fail"
SEND_R21_FAIL="call_send_r21_fail"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

# (a) SendMessage to an unknown peer; the result is delivered but carries no
#     resumedAgentId, so the turn notifies normally.
append_json_line "$session_r21_na_file" "$(user_prompt_line "$SESSION_R21_NA" "/tmp/private-parent/project-r21-na" "secret-r21-na-prompt" "user-r21-na-1")"
append_json_line "$session_r21_na_file" "$(send_message_tool_line "$SESSION_R21_NA" "/tmp/private-parent/project-r21-na" "$SEND_R21_NA" "agent-r21-unknown-a" "assistant-r21-na-send")"
append_json_line "$session_r21_na_file" "$(send_message_result_line "$SESSION_R21_NA" "/tmp/private-parent/project-r21-na" "$SEND_R21_NA" '{"success":true,"message":"delivered"}' "r21-na-result")"
append_json_line "$session_r21_na_file" "$(assistant_end_line "$SESSION_R21_NA" "/tmp/private-parent/project-r21-na" "end-r21-na")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_NA|end-r21-na|"
assert_event_count 1 "a delivered SendMessage without resumedAgentId does not defer"

# (b) A failed SendMessage result (success=false, no resumedAgentId) also
#     leaves the turn free to notify.
append_json_line "$session_r21_nb_file" "$(user_prompt_line "$SESSION_R21_NB" "/tmp/private-parent/project-r21-nb" "secret-r21-nb-prompt" "user-r21-nb-1")"
append_json_line "$session_r21_nb_file" "$(send_message_tool_line "$SESSION_R21_NB" "/tmp/private-parent/project-r21-nb" "$SEND_R21_NB" "agent-r21-unknown-b" "assistant-r21-nb-send")"
append_json_line "$session_r21_nb_file" "$(send_message_result_line "$SESSION_R21_NB" "/tmp/private-parent/project-r21-nb" "$SEND_R21_NB" '{"success":false,"message":"delivery failed"}' "r21-nb-result")"
append_json_line "$session_r21_nb_file" "$(assistant_end_line "$SESSION_R21_NB" "/tmp/private-parent/project-r21-nb" "end-r21-nb")"
wait_for_event_count 2
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_NB|end-r21-nb|"
assert_event_count 2 "a failed SendMessage result does not defer"

# (c) Barrier 1: A launches an async agent and ends its turn prematurely.
append_json_line "$session_r21_x_file" "$(user_prompt_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "secret-r21-x-prompt" "user-r21-x-1")"
append_json_line "$session_r21_x_file" "$(assistant_tool_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "Agent" "$TOOL_R21_X" '{"description":"r21-x-agent"}' "assistant-r21-x-tool-1")"
append_json_line "$session_r21_x_file" "$(async_agent_result_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "$TOOL_R21_X" "$AGENT_R21_SHARED" "r21-x-async-result-1")"
append_json_line "$session_r21_x_file" "$(assistant_end_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "end-r21-x-premature")"
sleep 0.5

assert_event_count 2 "A's pending agent keeps A's turn deferred"
assert_not_contains "claude|turn_complete|$SESSION_R21_X|end-r21-x-premature|"

# Barrier 2: B starts its first turn, then a second typed prompt bumps B to
# generation 2. B never launched agent-r21-shared, so it has no pending agent
# of its own.
append_json_line "$session_r21_y_file" "$(user_prompt_line "$SESSION_R21_Y" "/tmp/private-parent/project-r21-y" "secret-r21-y-prompt-1" "user-r21-y-1")"
sleep 0.3
assert_event_count 2 "B's first typed prompt adds no completion"

append_json_line "$session_r21_y_file" "$(user_prompt_line "$SESSION_R21_Y" "/tmp/private-parent/project-r21-y" "secret-r21-y-prompt-2" "user-r21-y-2")"
sleep 0.3
assert_event_count 2 "B's second typed prompt adds no completion"

# Barrier 3: B resumes A's agent from its generation-2 turn. B's end_turn must
# notify normally. The resume result uses the array-of-text content shape seen
# in the real corpus.
append_json_line "$session_r21_y_file" "$(send_message_tool_line "$SESSION_R21_Y" "/tmp/private-parent/project-r21-y" "$SEND_R21_Y" "$AGENT_R21_SHARED" "assistant-r21-y-send")"
append_json_line "$session_r21_y_file" "$(send_message_result_array_line "$SESSION_R21_Y" "/tmp/private-parent/project-r21-y" "$SEND_R21_Y" "$(send_message_resumed_content "$AGENT_R21_SHARED")" "r21-y-send-result")"
append_json_line "$session_r21_y_file" "$(assistant_end_line "$SESSION_R21_Y" "/tmp/private-parent/project-r21-y" "end-r21-y-final")"
wait_for_event_count 3
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_Y|end-r21-y-final|"
assert_event_count 3 "a cross-session resume does not defer B's generation-2 turn"

# Barrier 4: without the session-prefix guard, B's generation-2 resume would
# overwrite A's generation-1 pending entry, so A's end_turn would notify
# prematurely. A must stay deferred.
append_json_line "$session_r21_x_file" "$(assistant_end_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "end-r21-x-still-pending")"
sleep 0.5

assert_event_count 3 "B's cross-session resume leaves A's pending agent intact"
assert_not_contains "claude|turn_complete|$SESSION_R21_X|end-r21-x-still-pending|"

# Barrier 5: A's real notification releases it and A completes exactly once.
append_json_line "$session_r21_x_file" "$(system_user_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "$(task_notification_text "$AGENT_R21_SHARED" "$TOOL_R21_X")" "system-r21-x-notify-1")"
append_json_line "$session_r21_x_file" "$(assistant_end_line "$SESSION_R21_X" "/tmp/private-parent/project-r21-x" "end-r21-x-final")"
wait_for_event_count 4
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_X|end-r21-x-final|"
assert_not_contains "claude|turn_complete|$SESSION_R21_X|end-r21-x-premature|"
assert_not_contains "claude|turn_complete|$SESSION_R21_X|end-r21-x-still-pending|"
assert_event_count 4 "two negative turns plus B and A complete exactly once each"

# (d) Candidate gate: a Bash tool_result that merely contains a resume-looking
#     JSON document is not a SendMessage result. No SendMessage tool_use was
#     issued for that tool-use-id, so it must not re-mark the completed agent
#     and the turn notifies normally.
append_json_line "$session_r21_gate_file" "$(user_prompt_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "secret-r21-gate-prompt" "user-r21-gate-1")"
append_json_line "$session_r21_gate_file" "$(assistant_tool_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "Agent" "$TOOL_R21_GATE" '{"description":"r21-gate-agent"}' "assistant-r21-gate-tool-1")"
append_json_line "$session_r21_gate_file" "$(async_agent_result_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "$TOOL_R21_GATE" "$AGENT_R21_GATE" "r21-gate-async-result-1")"
append_json_line "$session_r21_gate_file" "$(system_user_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "$(task_notification_text "$AGENT_R21_GATE" "$TOOL_R21_GATE")" "system-r21-gate-notify-1")"
sleep 0.4
assert_event_count 4 "the gate scenario's agent notification emits nothing"

append_json_line "$session_r21_gate_file" "$(assistant_tool_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "Bash" "$BASH_R21_GATE" '{"command":"grep -r resumedAgentId transcript.log"}' "assistant-r21-gate-bash")"
append_json_line "$session_r21_gate_file" "$(send_message_result_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "$BASH_R21_GATE" "$(send_message_resumed_content "$AGENT_R21_GATE")" "r21-gate-bash-result")"
append_json_line "$session_r21_gate_file" "$(assistant_end_line "$SESSION_R21_GATE" "/tmp/private-parent/project-r21-gate" "end-r21-gate")"
wait_for_event_count 5
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_GATE|end-r21-gate|"
assert_event_count 5 "a non-SendMessage resume-shaped result does not defer"

# (e) A failed SendMessage result that still carries resumedAgentId must not
#     re-mark the agent: only successful resumes defer.
append_json_line "$session_r21_fail_file" "$(user_prompt_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "secret-r21-fail-prompt" "user-r21-fail-1")"
append_json_line "$session_r21_fail_file" "$(assistant_tool_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "Agent" "$TOOL_R21_FAIL" '{"description":"r21-fail-agent"}' "assistant-r21-fail-tool-1")"
append_json_line "$session_r21_fail_file" "$(async_agent_result_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "$TOOL_R21_FAIL" "$AGENT_R21_FAIL" "r21-fail-async-result-1")"
append_json_line "$session_r21_fail_file" "$(system_user_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "$(task_notification_text "$AGENT_R21_FAIL" "$TOOL_R21_FAIL")" "system-r21-fail-notify-1")"
sleep 0.4
assert_event_count 5 "the failed-resume scenario's agent notification emits nothing"

append_json_line "$session_r21_fail_file" "$(send_message_tool_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "$SEND_R21_FAIL" "$AGENT_R21_FAIL" "assistant-r21-fail-send")"
append_json_line "$session_r21_fail_file" "$(send_message_result_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "$SEND_R21_FAIL" "$(send_message_failed_resumed_content "$AGENT_R21_FAIL")" "r21-fail-result")"
append_json_line "$session_r21_fail_file" "$(assistant_end_line "$SESSION_R21_FAIL" "/tmp/private-parent/project-r21-fail" "end-r21-fail")"
wait_for_event_count 6
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R21_FAIL|end-r21-fail|"
assert_event_count 6 "a failed SendMessage with resumedAgentId does not defer"

assert_not_contains 'secret-r21-na-prompt'
assert_not_contains 'secret-r21-nb-prompt'
assert_not_contains 'secret-r21-x-prompt'
assert_not_contains 'secret-r21-y-prompt'
assert_not_contains 'secret-r21-gate-prompt'
assert_not_contains 'secret-r21-fail-prompt'
assert_not_contains "$AGENT_R21_SHARED"
assert_not_contains "$AGENT_R21_GATE"
assert_not_contains "$AGENT_R21_FAIL"
assert_message_not_contains "$SESSION_R21_NA"
assert_message_not_contains "$SESSION_R21_NB"
assert_message_not_contains "$SESSION_R21_X"
assert_message_not_contains "$SESSION_R21_Y"
assert_message_not_contains "$SESSION_R21_GATE"
assert_message_not_contains "$SESSION_R21_FAIL"
stop_watcher

# ---------------------------------------------------------------------------
# run22: ExitPlanMode waiting notification. A single plan-approval tool_use
# notifies once as plan_approval_requested with the project name, does not
# leak the plan/tool id/paths/session id, emits no turn_complete, and a
# duplicated line does not re-notify.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run22-projects"
session_r22_file="$PROJECTS_DIR/project-r22/$SESSION_R22.jsonl"
mkdir -p "$(dirname "$session_r22_file")"
: > "$session_r22_file"

TOOL_R22_PLAN="toolu_r22_plan"
R22_PLAN_BODY="secret-r22-plan-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r22_file" "$(user_prompt_line "$SESSION_R22" "/tmp/private-parent/project-r22" "secret-r22-prompt" "user-r22-1")"
R22_PLAN_TOOL_LINE=$(assistant_tool_line "$SESSION_R22" "/tmp/private-parent/project-r22" "ExitPlanMode" "$TOOL_R22_PLAN" "{\"plan\":\"$R22_PLAN_BODY\"}" "assistant-r22-plan")
append_json_line "$session_r22_file" "$R22_PLAN_TOOL_LINE"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|plan_approval_requested|$SESSION_R22|$TOOL_R22_PLAN|"
assert_contains 'Claude Code 正在等待你确认计划，请返回会话回答。 项目：project-r22。'
assert_not_contains "claude|turn_complete|$SESSION_R22|"
assert_not_contains '最近工具'
assert_not_contains "$R22_PLAN_BODY"
assert_not_contains 'secret-r22-prompt'
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$TOOL_R22_PLAN"
assert_message_not_contains "$SESSION_R22"
assert_message_not_contains '/tmp/private-parent'
assert_event_count 1 "plan approval event for a single ExitPlanMode tool_use"

# Replaying the exact same tool_use record must not notify again.
append_json_line "$session_r22_file" "$R22_PLAN_TOOL_LINE"
sleep 0.5
assert_event_count 1 "plan approval event after a duplicate ExitPlanMode line"
assert_not_contains "claude|turn_complete|$SESSION_R22|"
stop_watcher

# ---------------------------------------------------------------------------
# run23: ExitPlanMode with its approval tool_result appended in the same batch
# must not notify. The final end_turn still completes the turn once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run23-projects"
session_r23_file="$PROJECTS_DIR/project-r23/$SESSION_R23.jsonl"
mkdir -p "$(dirname "$session_r23_file")"
: > "$session_r23_file"

TOOL_R23_PLAN="toolu_r23_plan"
R23_PLAN_BODY="secret-r23-plan-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r23_file" "$(user_prompt_line "$SESSION_R23" "/tmp/private-parent/project-r23" "secret-r23-prompt" "user-r23-1")"
sleep 0.4
R23_PLAN_TOOL_LINE=$(assistant_tool_line "$SESSION_R23" "/tmp/private-parent/project-r23" "ExitPlanMode" "$TOOL_R23_PLAN" "{\"plan\":\"$R23_PLAN_BODY\"}" "assistant-r23-plan")
R23_PLAN_RESULT_LINE=$(tool_result_text_line "$SESSION_R23" "/tmp/private-parent/project-r23" "$TOOL_R23_PLAN" "User approved the plan" "r23-plan-result")
printf '%s\n%s\n' "$R23_PLAN_TOOL_LINE" "$R23_PLAN_RESULT_LINE" >> "$session_r23_file"
sleep 0.5
assert_event_count 0 "plan approval event when the tool_result arrives in the same batch"
assert_not_contains "claude|plan_approval_requested|$SESSION_R23|"

append_json_line "$session_r23_file" "$(assistant_end_line "$SESSION_R23" "/tmp/private-parent/project-r23" "r23-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R23|r23-final|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R23|"
assert_not_contains "$R23_PLAN_BODY"
assert_message_not_contains "$SESSION_R23"
assert_event_count 1 "one turn_complete after an approved plan"
stop_watcher

# ---------------------------------------------------------------------------
# run24: AskUserQuestion with a matching tool_result appended in the same batch
# must not produce a stale question_requested. A later end_turn completes.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run24-projects"
session_r24_file="$PROJECTS_DIR/project-r24/$SESSION_R24.jsonl"
mkdir -p "$(dirname "$session_r24_file")"
: > "$session_r24_file"

TOOL_R24_Q="toolu_r24_question"
R24_QUESTION_BODY="secret-r24-question-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r24_file" "$(user_prompt_line "$SESSION_R24" "/tmp/private-parent/project-r24" "secret-r24-prompt" "user-r24-1")"
sleep 0.4
R24_QUESTION_LINE=$(assistant_tool_line "$SESSION_R24" "/tmp/private-parent/project-r24" "AskUserQuestion" "$TOOL_R24_Q" "{\"questions\":[{\"question\":\"$R24_QUESTION_BODY\"}]}" "assistant-r24-question")
R24_ANSWER_LINE=$(tool_result_text_line "$SESSION_R24" "/tmp/private-parent/project-r24" "$TOOL_R24_Q" "Answer: option A" "r24-answer")
printf '%s\n%s\n' "$R24_QUESTION_LINE" "$R24_ANSWER_LINE" >> "$session_r24_file"
sleep 0.5
assert_event_count 0 "question event when the answer arrives in the same batch"
assert_not_contains "claude|question_requested|$SESSION_R24|"

append_json_line "$session_r24_file" "$(assistant_end_line "$SESSION_R24" "/tmp/private-parent/project-r24" "r24-final")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|turn_complete|$SESSION_R24|r24-final|"
assert_not_contains "claude|question_requested|$SESSION_R24|"
assert_not_contains "$R24_QUESTION_BODY"
assert_message_not_contains "$SESSION_R24"
assert_event_count 1 "one turn_complete after an in-band answered question"
stop_watcher

# ---------------------------------------------------------------------------
# run25: Late AskUserQuestion/ExitPlanMode after an interrupt must not notify
# or complete the turn. A new typed prompt starts a fresh turn in which a new
# question notifies normally.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run25-projects"
session_r25_file="$PROJECTS_DIR/project-r25/$SESSION_R25.jsonl"
mkdir -p "$(dirname "$session_r25_file")"
: > "$session_r25_file"

TOOL_R25_LATE_Q="toolu_r25_late_question"
TOOL_R25_LATE_P="toolu_r25_late_plan"
TOOL_R25_NEW_Q="toolu_r25_new_question"
R25_LATE_Q_BODY="secret-r25-late-question-body"
R25_LATE_P_BODY="secret-r25-late-plan-body"
R25_NEW_Q_BODY="secret-r25-new-question-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r25_file" "$(user_prompt_line "$SESSION_R25" "/tmp/private-parent/project-r25" "secret-r25-old-prompt" "user-r25-1")"
append_json_line "$session_r25_file" "$(interrupt_line "$SESSION_R25" "/tmp/private-parent/project-r25" "r25-interrupt")"
sleep 0.4
assert_event_count 0 "no event for the prompt and interrupt"

# The late tool_use lines arrive after the interrupt was processed.
append_json_line "$session_r25_file" "$(assistant_tool_line "$SESSION_R25" "/tmp/private-parent/project-r25" "AskUserQuestion" "$TOOL_R25_LATE_Q" "{\"questions\":[{\"question\":\"$R25_LATE_Q_BODY\"}]}" "assistant-r25-late-question")"
append_json_line "$session_r25_file" "$(assistant_tool_line "$SESSION_R25" "/tmp/private-parent/project-r25" "ExitPlanMode" "$TOOL_R25_LATE_P" "{\"plan\":\"$R25_LATE_P_BODY\"}" "assistant-r25-late-plan")"
append_json_line "$session_r25_file" "$(assistant_end_line "$SESSION_R25" "/tmp/private-parent/project-r25" "r25-late-end")"
sleep 0.6
assert_event_count 0 "late question/plan/end_turn after an interrupt add no event"
assert_not_contains "claude|question_requested|$SESSION_R25|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R25|"
assert_not_contains "claude|turn_complete|$SESSION_R25|"

# A real new user prompt starts a new turn; a question now notifies again.
append_json_line "$session_r25_file" "$(user_prompt_line "$SESSION_R25" "/tmp/private-parent/project-r25" "secret-r25-new-prompt" "user-r25-2")"
append_json_line "$session_r25_file" "$(assistant_tool_line "$SESSION_R25" "/tmp/private-parent/project-r25" "AskUserQuestion" "$TOOL_R25_NEW_Q" "{\"questions\":[{\"question\":\"$R25_NEW_Q_BODY\"}]}" "assistant-r25-new-question")"
wait_for_event_count 1
sleep 0.4

assert_contains "claude|question_requested|$SESSION_R25|$TOOL_R25_NEW_Q|"
assert_contains 'Claude Code 向你提出了问题，请返回会话回答。 项目：project-r25。'
assert_not_contains "claude|question_requested|$SESSION_R25|$TOOL_R25_LATE_Q|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R25|$TOOL_R25_LATE_P|"
assert_not_contains "claude|turn_complete|$SESSION_R25|r25-late-end|"
assert_not_contains "$R25_LATE_Q_BODY"
assert_not_contains "$R25_LATE_P_BODY"
assert_not_contains "$R25_NEW_Q_BODY"
assert_message_not_contains "$SESSION_R25"
assert_event_count 1 "new question notifies after a real user prompt following an interrupt"

append_json_line "$session_r25_file" "$(assistant_end_line "$SESSION_R25" "/tmp/private-parent/project-r25" "r25-final")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R25|r25-final|"
assert_event_count 2 "new turn completes after the resumed question"
stop_watcher

# ---------------------------------------------------------------------------
# run26: One assistant record carrying AskUserQuestion/ExitPlanMode tool_use
# with stop_reason=end_turn sends only the waiting notification, never a
# turn_complete. A later final end_turn record completes the turn once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run26-projects"
session_r26_file="$PROJECTS_DIR/project-r26/$SESSION_R26.jsonl"
mkdir -p "$(dirname "$session_r26_file")"
: > "$session_r26_file"

TOOL_R26_Q="toolu_r26_question"
TOOL_R26_P="toolu_r26_plan"
R26_Q_BODY="secret-r26-question-body"
R26_P_BODY="secret-r26-plan-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r26_file" "$(user_prompt_line "$SESSION_R26" "/tmp/private-parent/project-r26" "secret-r26-prompt" "user-r26-1")"
sleep 0.4
append_json_line "$session_r26_file" "$(assistant_tool_end_turn_line "$SESSION_R26" "/tmp/private-parent/project-r26" "AskUserQuestion" "$TOOL_R26_Q" "{\"questions\":[{\"question\":\"$R26_Q_BODY\"}]}" "assistant-r26-question-end")"
wait_for_event_count 1
sleep 0.4
assert_contains "claude|question_requested|$SESSION_R26|$TOOL_R26_Q|"
assert_contains '项目：project-r26。'
assert_not_contains "claude|turn_complete|$SESSION_R26|"
assert_event_count 1 "only question_requested for an end_turn question record"

append_json_line "$session_r26_file" "$(assistant_tool_end_turn_line "$SESSION_R26" "/tmp/private-parent/project-r26" "ExitPlanMode" "$TOOL_R26_P" "{\"plan\":\"$R26_P_BODY\"}" "assistant-r26-plan-end")"
wait_for_event_count 2
sleep 0.4
assert_contains "claude|plan_approval_requested|$SESSION_R26|$TOOL_R26_P|"
assert_not_contains "claude|turn_complete|$SESSION_R26|"
assert_event_count 2 "plan approval adds no turn_complete for an end_turn record"

append_json_line "$session_r26_file" "$(assistant_end_line "$SESSION_R26" "/tmp/private-parent/project-r26" "r26-final")"
wait_for_event_count 3
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R26|r26-final|"
assert_not_contains "$R26_Q_BODY"
assert_not_contains "$R26_P_BODY"
assert_message_not_contains "$SESSION_R26"
assert_event_count 3 "final end_turn completes once after waiting notifications"
stop_watcher

# ---------------------------------------------------------------------------
# run27: Two sequential AskUserQuestion tool_use lines with different ids in
# the same session each notify once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run27-projects"
session_r27_file="$PROJECTS_DIR/project-r27/$SESSION_R27.jsonl"
mkdir -p "$(dirname "$session_r27_file")"
: > "$session_r27_file"

TOOL_R27_Q1="toolu_r27_question_1"
TOOL_R27_Q2="toolu_r27_question_2"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r27_file" "$(user_prompt_line "$SESSION_R27" "/tmp/private-parent/project-r27" "secret-r27-prompt" "user-r27-1")"
append_json_line "$session_r27_file" "$(assistant_tool_line "$SESSION_R27" "/tmp/private-parent/project-r27" "AskUserQuestion" "$TOOL_R27_Q1" '{"questions":[{"question":"secret-r27-q1"}]}' "assistant-r27-q1")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R27|$TOOL_R27_Q1|"
assert_event_count 1 "first sequential question notifies once"

append_json_line "$session_r27_file" "$(assistant_tool_line "$SESSION_R27" "/tmp/private-parent/project-r27" "AskUserQuestion" "$TOOL_R27_Q2" '{"questions":[{"question":"secret-r27-q2"}]}' "assistant-r27-q2")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R27|$TOOL_R27_Q2|"
assert_not_contains "claude|turn_complete|$SESSION_R27|"
assert_not_contains 'secret-r27-q1'
assert_not_contains 'secret-r27-q2'
assert_message_not_contains "$SESSION_R27"
assert_event_count 2 "second sequential question with a new id notifies once"
stop_watcher

# ---------------------------------------------------------------------------
# run28: A compact-JSON whitespace variant (`"type" : "assistant"`) is still
# recognized and triggers the question notification.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run28-projects"
session_r28_file="$PROJECTS_DIR/project-r28/$SESSION_R28.jsonl"
mkdir -p "$(dirname "$session_r28_file")"
: > "$session_r28_file"

TOOL_R28_Q="toolu_r28_question"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r28_file" "$(user_prompt_line "$SESSION_R28" "/tmp/private-parent/project-r28" "secret-r28-prompt" "user-r28-1")"
sleep 0.4
R28_VARIANT_LINE=$(assistant_tool_line "$SESSION_R28" "/tmp/private-parent/project-r28" "AskUserQuestion" "$TOOL_R28_Q" '{"questions":[{"question":"secret-r28-question"}]}' "assistant-r28-question" | sed 's/"type":"assistant"/"type" : "assistant"/')
append_json_line "$session_r28_file" "$R28_VARIANT_LINE"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|question_requested|$SESSION_R28|$TOOL_R28_Q|"
assert_contains 'Claude Code 向你提出了问题，请返回会话回答。 项目：project-r28。'
assert_not_contains 'secret-r28-question'
assert_not_contains "claude|turn_complete|$SESSION_R28|"
assert_event_count 1 "question event from the whitespace-variant assistant record"
stop_watcher

# ---------------------------------------------------------------------------
# run29: Records with isSidechain as the string "true" and files under
# subagents/ must be ignored (no question/plan notification). A subsequent
# normal main-session ExitPlanMode still notifies, proving the watcher is live.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run29-projects"
session_r29_file="$PROJECTS_DIR/project-r29/$SESSION_R29.jsonl"
session_r29_subagent_file="$PROJECTS_DIR/project-r29/$SESSION_R29/subagents/agent-r29.jsonl"
mkdir -p "$(dirname "$session_r29_file")" "$(dirname "$session_r29_subagent_file")"
: > "$session_r29_file"
: > "$session_r29_subagent_file"

R29_SIDECHAIN_STRING='"true"'
TOOL_R29_SIDE_P="toolu_r29_side_plan"
TOOL_R29_SIDE_Q="toolu_r29_side_question"
TOOL_R29_SUB_P="toolu_r29_subagent_plan"
TOOL_R29_SUB_Q="toolu_r29_subagent_question"
TOOL_R29_MAIN_P="toolu_r29_main_plan"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r29_file" "$(assistant_tool_line "$SESSION_R29" "/tmp/private-parent/project-r29" "ExitPlanMode" "$TOOL_R29_SIDE_P" '{"plan":"secret-r29-side-plan"}' "assistant-r29-side-plan" "$R29_SIDECHAIN_STRING")"
append_json_line "$session_r29_file" "$(assistant_tool_line "$SESSION_R29" "/tmp/private-parent/project-r29" "AskUserQuestion" "$TOOL_R29_SIDE_Q" '{"questions":[{"question":"secret-r29-side-question"}]}' "assistant-r29-side-question" "$R29_SIDECHAIN_STRING")"

append_json_line "$session_r29_subagent_file" "$(assistant_tool_line "$SESSION_R29" "/tmp/private-parent/project-r29" "ExitPlanMode" "$TOOL_R29_SUB_P" '{"plan":"secret-r29-subagent-plan"}' "assistant-r29-subagent-plan" false)"
append_json_line "$session_r29_subagent_file" "$(assistant_tool_line "$SESSION_R29" "/tmp/private-parent/project-r29" "AskUserQuestion" "$TOOL_R29_SUB_Q" '{"questions":[{"question":"secret-r29-subagent-question"}]}' "assistant-r29-subagent-question" false)"
sleep 0.6

assert_event_count 0 "events from string-sidechain and subagent-file questions/plans"
assert_not_contains 'secret-r29-side-plan'
assert_not_contains 'secret-r29-side-question'
assert_not_contains 'secret-r29-subagent-plan'
assert_not_contains 'secret-r29-subagent-question'

append_json_line "$session_r29_file" "$(assistant_tool_line "$SESSION_R29" "/tmp/private-parent/project-r29" "ExitPlanMode" "$TOOL_R29_MAIN_P" '{"plan":"secret-r29-main-plan"}' "assistant-r29-main-plan" false)"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|plan_approval_requested|$SESSION_R29|$TOOL_R29_MAIN_P|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R29|$TOOL_R29_SIDE_P|"
assert_not_contains "claude|question_requested|$SESSION_R29|$TOOL_R29_SIDE_Q|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R29|$TOOL_R29_SUB_P|"
assert_not_contains "claude|question_requested|$SESSION_R29|$TOOL_R29_SUB_Q|"
assert_not_contains 'secret-r29-main-plan'
assert_event_count 1 "only the main-session ExitPlanMode notifies"
stop_watcher

# ---------------------------------------------------------------------------
# run30: Assistant text that merely mentions AskUserQuestion/ExitPlanMode is
# not a tool_use and must not trigger waiting notifications. The turn still
# completes normally.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run30-projects"
session_r30_file="$PROJECTS_DIR/project-r30/$SESSION_R30.jsonl"
mkdir -p "$(dirname "$session_r30_file")"
: > "$session_r30_file"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r30_file" "$(user_prompt_line "$SESSION_R30" "/tmp/private-parent/project-r30" "secret-r30-prompt" "user-r30-1")"
R30_TEXT_LINE=$(printf '{"type":"assistant","isSidechain":false,"sessionId":"%s","cwd":"%s","message":{"role":"assistant","content":[{"type":"text","text":"I will not call AskUserQuestion or ExitPlanMode secret-r30-text"}],"stop_reason":"tool_use"},"uuid":"assistant-r30-text"}' \
    "$SESSION_R30" "/tmp/private-parent/project-r30")
append_json_line "$session_r30_file" "$R30_TEXT_LINE"
sleep 0.5
assert_event_count 0 "no waiting notification for a text-only mention of tool names"
assert_not_contains "claude|question_requested|$SESSION_R30|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R30|"

append_json_line "$session_r30_file" "$(assistant_end_line "$SESSION_R30" "/tmp/private-parent/project-r30" "r30-final")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R30|r30-final|"
assert_not_contains "claude|question_requested|$SESSION_R30|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R30|"
assert_not_contains 'secret-r30-text'
assert_not_contains 'secret-r30-prompt'
assert_message_not_contains "$SESSION_R30"
assert_event_count 1 "one turn_complete for a text-only tool-name mention"
stop_watcher

# ---------------------------------------------------------------------------
# run31: A question tool_use with stop_reason=end_turn followed by a
# system turn_duration must produce only question_requested, never a
# turn_complete. The final normal end_turn completes the turn once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run31-projects"
session_r31_file="$PROJECTS_DIR/project-r31/$SESSION_R31.jsonl"
mkdir -p "$(dirname "$session_r31_file")"
: > "$session_r31_file"

TOOL_R31_Q="toolu_r31_question"
R31_Q_BODY="secret-r31-question-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r31_file" "$(user_prompt_line "$SESSION_R31" "/tmp/private-parent/project-r31" "secret-r31-prompt" "user-r31-1")"
append_json_line "$session_r31_file" "$(assistant_tool_end_turn_line "$SESSION_R31" "/tmp/private-parent/project-r31" "AskUserQuestion" "$TOOL_R31_Q" "{\"questions\":[{\"question\":\"$R31_Q_BODY\"}]}" "assistant-r31-question-end")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R31|$TOOL_R31_Q|"
assert_not_contains "claude|turn_complete|$SESSION_R31|"

append_json_line "$session_r31_file" "$(system_turn_duration_line "$SESSION_R31" "/tmp/private-parent/project-r31" "system-r31-duration")"
sleep 0.5
assert_event_count 1 "turn_duration after an end_turn question adds no completion"
assert_not_contains "claude|turn_complete|$SESSION_R31|"
assert_not_contains "$R31_Q_BODY"

append_json_line "$session_r31_file" "$(assistant_end_line "$SESSION_R31" "/tmp/private-parent/project-r31" "r31-final")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R31|r31-final|"
assert_not_contains "claude|turn_complete|$SESSION_R31|system-r31-duration|"
assert_message_not_contains "$SESSION_R31"
assert_event_count 2 "question waiting notification plus one final turn_complete"
stop_watcher

# ---------------------------------------------------------------------------
# run32: The same turn_duration suppression holds for an ExitPlanMode
# tool_use with stop_reason=end_turn; the final end_turn completes once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run32-projects"
session_r32_file="$PROJECTS_DIR/project-r32/$SESSION_R32.jsonl"
mkdir -p "$(dirname "$session_r32_file")"
: > "$session_r32_file"

TOOL_R32_P="toolu_r32_plan"
R32_P_BODY="secret-r32-plan-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r32_file" "$(user_prompt_line "$SESSION_R32" "/tmp/private-parent/project-r32" "secret-r32-prompt" "user-r32-1")"
append_json_line "$session_r32_file" "$(assistant_tool_end_turn_line "$SESSION_R32" "/tmp/private-parent/project-r32" "ExitPlanMode" "$TOOL_R32_P" "{\"plan\":\"$R32_P_BODY\"}" "assistant-r32-plan-end")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|plan_approval_requested|$SESSION_R32|$TOOL_R32_P|"
assert_not_contains "claude|turn_complete|$SESSION_R32|"

append_json_line "$session_r32_file" "$(system_turn_duration_line "$SESSION_R32" "/tmp/private-parent/project-r32" "system-r32-duration")"
sleep 0.5
assert_event_count 1 "turn_duration after an end_turn plan approval adds no completion"
assert_not_contains "claude|turn_complete|$SESSION_R32|"
assert_not_contains "$R32_P_BODY"

append_json_line "$session_r32_file" "$(assistant_end_line "$SESSION_R32" "/tmp/private-parent/project-r32" "r32-final")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R32|r32-final|"
assert_not_contains "claude|turn_complete|$SESSION_R32|system-r32-duration|"
assert_message_not_contains "$SESSION_R32"
assert_event_count 2 "plan waiting notification plus one final turn_complete"
stop_watcher

# ---------------------------------------------------------------------------
# run33: A waiting tool_use with an empty id falls back to the assistant
# record uuid as the event id. The question body must not leak.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run33-projects"
session_r33_file="$PROJECTS_DIR/project-r33/$SESSION_R33.jsonl"
mkdir -p "$(dirname "$session_r33_file")"
: > "$session_r33_file"

R33_FALLBACK_UUID="assistant-r33-fallback-unique"
R33_Q_BODY="secret-r33-question-body"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r33_file" "$(user_prompt_line "$SESSION_R33" "/tmp/private-parent/project-r33" "secret-r33-prompt" "user-r33-1")"
append_json_line "$session_r33_file" "$(assistant_tool_line "$SESSION_R33" "/tmp/private-parent/project-r33" "AskUserQuestion" "" "{\"questions\":[{\"question\":\"$R33_Q_BODY\"}]}" "$R33_FALLBACK_UUID")"
wait_for_event_count 1
sleep 0.3

assert_contains "claude|question_requested|$SESSION_R33|$R33_FALLBACK_UUID|"
if ! awk -F'|' -v sid="$SESSION_R33" -v uid="$R33_FALLBACK_UUID" \
    '$2 == "question_requested" && $3 == sid && $4 == uid { found = 1 } END { exit !found }' \
    "$EVENT_LOG"; then
    echo "Expected question_requested event_id to fall back to uuid '$R33_FALLBACK_UUID'." >&2
    cat "$EVENT_LOG" >&2
    exit 1
fi
assert_not_contains "$R33_Q_BODY"
assert_not_contains "claude|turn_complete|$SESSION_R33|"
assert_message_not_contains "$R33_Q_BODY"
assert_message_not_contains "$SESSION_R33"
assert_message_not_contains "$R33_FALLBACK_UUID"
assert_event_count 1 "question event with uuid fallback for an empty tool id"
stop_watcher

# ---------------------------------------------------------------------------
# run34: One turn requests AskUserQuestion(A) and ExitPlanMode(B). After
# tool_result(A) and a system turn_duration, B is still unresolved, so the
# watcher must emit no turn_complete and keep only the two waiting
# notifications. Once B is answered a final end_turn completes the turn once.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run34-projects"
session_r34_file="$PROJECTS_DIR/project-r34/$SESSION_R34.jsonl"
mkdir -p "$(dirname "$session_r34_file")"
: > "$session_r34_file"

TOOL_R34_Q="toolu_r34_question"
TOOL_R34_P="toolu_r34_plan"
R34_Q_BODY="secret-r34-question-body"
R34_P_BODY="secret-r34-plan-body"
R34_CWD="/tmp/private-parent/project-r34"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r34_file" "$(user_prompt_line "$SESSION_R34" "$R34_CWD" "secret-r34-prompt" "user-r34-1")"
append_json_line "$session_r34_file" "$(assistant_tool_line "$SESSION_R34" "$R34_CWD" "AskUserQuestion" "$TOOL_R34_Q" "{\"questions\":[{\"question\":\"$R34_Q_BODY\"}]}" "assistant-r34-question")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R34|$TOOL_R34_Q|"
assert_event_count 1 "question_requested before the plan approval"

append_json_line "$session_r34_file" "$(assistant_tool_line "$SESSION_R34" "$R34_CWD" "ExitPlanMode" "$TOOL_R34_P" "{\"plan\":\"$R34_P_BODY\"}" "assistant-r34-plan")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|plan_approval_requested|$SESSION_R34|$TOOL_R34_P|"
assert_not_contains "claude|turn_complete|$SESSION_R34|"
assert_not_contains '/tmp/private-parent'
assert_event_count 2 "both waiting notifications with no completion"

# Answering only A must not release the block held by the pending plan B.
append_json_line "$session_r34_file" "$(tool_result_text_line "$SESSION_R34" "$R34_CWD" "$TOOL_R34_Q" "Answer: option A" "r34-answer-q")"
sleep 0.5
assert_not_contains "claude|turn_complete|$SESSION_R34|"
assert_event_count 2 "answering A alone keeps both waiting notifications"

# turn_duration arrives while plan B is still unresolved: no turn_complete.
append_json_line "$session_r34_file" "$(system_turn_duration_line "$SESSION_R34" "$R34_CWD" "system-r34-duration")"
sleep 0.5
assert_not_contains "claude|turn_complete|$SESSION_R34|"
assert_not_contains "claude|turn_complete|$SESSION_R34|system-r34-duration|"
assert_event_count 2 "no turn_complete while ExitPlanMode B is unresolved"
assert_not_contains "$R34_Q_BODY"
assert_not_contains "$R34_P_BODY"
assert_not_contains 'secret-r34-prompt'
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$SESSION_R34"
assert_message_not_contains "$TOOL_R34_Q"
assert_message_not_contains "$TOOL_R34_P"
assert_message_not_contains '/tmp/private-parent'

# Resolve B and end the turn: exactly one completion.
append_json_line "$session_r34_file" "$(tool_result_text_line "$SESSION_R34" "$R34_CWD" "$TOOL_R34_P" "User approved the plan" "r34-answer-p")"
append_json_line "$session_r34_file" "$(assistant_end_line "$SESSION_R34" "$R34_CWD" "r34-final")"
wait_for_event_count 3
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R34|r34-final|"
assert_event_count 3 "one final turn_complete after both waiting tools are answered"
stop_watcher

# ---------------------------------------------------------------------------
# run35: A was notified and answered first, then the turn starts waiting on
# ExitPlanMode(B). A duplicate tool_result for the already answered A must not
# release B's block; a subsequent turn_duration must not emit turn_complete.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run35-projects"
session_r35_file="$PROJECTS_DIR/project-r35/$SESSION_R35.jsonl"
mkdir -p "$(dirname "$session_r35_file")"
: > "$session_r35_file"

TOOL_R35_Q="toolu_r35_question"
TOOL_R35_P="toolu_r35_plan"
R35_Q_BODY="secret-r35-question-body"
R35_P_BODY="secret-r35-plan-body"
R35_CWD="/tmp/private-parent/project-r35"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r35_file" "$(user_prompt_line "$SESSION_R35" "$R35_CWD" "secret-r35-prompt" "user-r35-1")"
append_json_line "$session_r35_file" "$(assistant_tool_line "$SESSION_R35" "$R35_CWD" "AskUserQuestion" "$TOOL_R35_Q" "{\"questions\":[{\"question\":\"$R35_Q_BODY\"}]}" "assistant-r35-question")"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R35|$TOOL_R35_Q|"
assert_event_count 1 "question_requested for A"

# Answer A before the plan approval starts waiting.
append_json_line "$session_r35_file" "$(tool_result_text_line "$SESSION_R35" "$R35_CWD" "$TOOL_R35_Q" "Answer: option A" "r35-answer-q")"
sleep 0.4
assert_not_contains "claude|turn_complete|$SESSION_R35|"
assert_event_count 1 "answered A adds no event"

append_json_line "$session_r35_file" "$(assistant_tool_line "$SESSION_R35" "$R35_CWD" "ExitPlanMode" "$TOOL_R35_P" "{\"plan\":\"$R35_P_BODY\"}" "assistant-r35-plan")"
wait_for_event_count 2
sleep 0.3
assert_contains "claude|plan_approval_requested|$SESSION_R35|$TOOL_R35_P|"
assert_event_count 2 "plan approval waiting notification for B"

# Duplicate tool_result for the already answered A must not unblock B.
append_json_line "$session_r35_file" "$(tool_result_text_line "$SESSION_R35" "$R35_CWD" "$TOOL_R35_Q" "Answer: option A duplicated" "r35-answer-q-dup")"
sleep 0.5
assert_not_contains "claude|turn_complete|$SESSION_R35|"
assert_event_count 2 "duplicate tool_result(A) keeps B's waiting notification"

append_json_line "$session_r35_file" "$(system_turn_duration_line "$SESSION_R35" "$R35_CWD" "system-r35-duration")"
sleep 0.5
assert_not_contains "claude|turn_complete|$SESSION_R35|"
assert_not_contains "claude|turn_complete|$SESSION_R35|system-r35-duration|"
assert_event_count 2 "no turn_complete while ExitPlanMode B is unresolved after duplicate result(A)"
assert_not_contains "$R35_Q_BODY"
assert_not_contains "$R35_P_BODY"
assert_not_contains 'secret-r35-prompt'
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$SESSION_R35"
assert_message_not_contains "$TOOL_R35_Q"
assert_message_not_contains "$TOOL_R35_P"
assert_message_not_contains '/tmp/private-parent'

# Resolve B and end the turn: exactly one completion.
append_json_line "$session_r35_file" "$(tool_result_text_line "$SESSION_R35" "$R35_CWD" "$TOOL_R35_P" "User approved the plan" "r35-answer-p")"
append_json_line "$session_r35_file" "$(assistant_end_line "$SESSION_R35" "$R35_CWD" "r35-final")"
wait_for_event_count 3
sleep 0.3
assert_contains "claude|turn_complete|$SESSION_R35|r35-final|"
assert_event_count 3 "one final turn_complete after B is answered"
stop_watcher

# ---------------------------------------------------------------------------
# run36: Batch 1 user + AskUserQuestion(A) emits question_requested once.
# Batch 2 tool_result(A) + repeated AskUserQuestion(A) + turn_duration must
# emit one turn_complete (the 0ce722b regression) and no second
# question_requested.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run36-projects"
session_r36_file="$PROJECTS_DIR/project-r36/$SESSION_R36.jsonl"
mkdir -p "$(dirname "$session_r36_file")"
: > "$session_r36_file"

TOOL_R36_Q="toolu_r36_question"
R36_Q_BODY="secret-r36-question-body"
R36_CWD="/tmp/private-parent/project-r36"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

R36_QUESTION_LINE=$(assistant_tool_line "$SESSION_R36" "$R36_CWD" "AskUserQuestion" "$TOOL_R36_Q" "{\"questions\":[{\"question\":\"$R36_Q_BODY\"}]}" "assistant-r36-question")
R36_ANSWER_LINE=$(tool_result_text_line "$SESSION_R36" "$R36_CWD" "$TOOL_R36_Q" "Answer: option A" "r36-answer")
R36_DURATION_LINE=$(system_turn_duration_line "$SESSION_R36" "$R36_CWD" "system-r36-duration")
printf '%s\n%s\n' \
    "$(user_prompt_line "$SESSION_R36" "$R36_CWD" "secret-r36-prompt" "user-r36-1")" \
    "$R36_QUESTION_LINE" >> "$session_r36_file"
wait_for_event_count 1
sleep 0.3
assert_contains "claude|question_requested|$SESSION_R36|$TOOL_R36_Q|"
assert_event_count 1 "one question_requested for the first batch"
assert_not_contains "claude|turn_complete|$SESSION_R36|"

# One batch: answer A, repeat the same AskUserQuestion(A), then turn_duration.
printf '%s\n%s\n%s\n' \
    "$R36_ANSWER_LINE" \
    "$R36_QUESTION_LINE" \
    "$R36_DURATION_LINE" >> "$session_r36_file"
sleep 0.8
assert_contains "claude|turn_complete|$SESSION_R36|system-r36-duration|"
if ! awk -F'|' -v sid="$SESSION_R36" -v tid="$TOOL_R36_Q" '
    $2 == "question_requested" && $3 == sid && $4 == tid { count++ }
    END { exit !(count == 1) }
' "$EVENT_LOG"; then
    echo "Expected exactly one question_requested for $TOOL_R36_Q." >&2
    cat "$EVENT_LOG" >&2
    exit 1
fi
assert_event_count 2 "one question_requested plus one turn_complete for the repeated waiting tool"
assert_not_contains "$R36_Q_BODY"
assert_not_contains 'secret-r36-prompt'
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$SESSION_R36"
assert_message_not_contains "$TOOL_R36_Q"
assert_message_not_contains '/tmp/private-parent'
stop_watcher

# ---------------------------------------------------------------------------
# run37: A single batch carries user + ExitPlanMode(A) + tool_result(A) +
# repeated ExitPlanMode(A) + end_turn. The already approved plan must not
# later emit a stale plan_approval_requested; only one turn_complete is
# expected.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run37-projects"
session_r37_file="$PROJECTS_DIR/project-r37/$SESSION_R37.jsonl"
mkdir -p "$(dirname "$session_r37_file")"
: > "$session_r37_file"

TOOL_R37_P="toolu_r37_plan"
R37_P_BODY="secret-r37-plan-body"
R37_CWD="/tmp/private-parent/project-r37"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

R37_PLAN_LINE=$(assistant_tool_line "$SESSION_R37" "$R37_CWD" "ExitPlanMode" "$TOOL_R37_P" "{\"plan\":\"$R37_P_BODY\"}" "assistant-r37-plan")
R37_RESULT_LINE=$(tool_result_text_line "$SESSION_R37" "$R37_CWD" "$TOOL_R37_P" "User approved the plan" "r37-answer-plan")
printf '%s\n%s\n%s\n%s\n%s\n' \
    "$(user_prompt_line "$SESSION_R37" "$R37_CWD" "secret-r37-prompt" "user-r37-1")" \
    "$R37_PLAN_LINE" \
    "$R37_RESULT_LINE" \
    "$R37_PLAN_LINE" \
    "$(assistant_end_line "$SESSION_R37" "$R37_CWD" "r37-final")" >> "$session_r37_file"
wait_for_event_count 1
sleep 0.6
assert_not_contains "claude|plan_approval_requested|$SESSION_R37|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R37|$TOOL_R37_P|"
assert_contains "claude|turn_complete|$SESSION_R37|r37-final|"
assert_event_count 1 "one turn_complete and no stale plan approval for the approved plan"
assert_not_contains "$R37_P_BODY"
assert_not_contains 'secret-r37-prompt'
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$SESSION_R37"
assert_message_not_contains "$TOOL_R37_P"
assert_message_not_contains '/tmp/private-parent'
stop_watcher

# ---------------------------------------------------------------------------
# run38: A single polling batch contains user -> ExitPlanMode(A) ->
# assistant.end_turn with no matching tool_result in between. The turn ends
# normally, so only turn_complete is expected; the unanswered plan approval
# must not be flushed as a stale plan_approval_requested, and the plan body,
# prompt, tool id and session id must not leak into notifications.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run38-projects"
session_r38_file="$PROJECTS_DIR/project-r38/$SESSION_R38.jsonl"
mkdir -p "$(dirname "$session_r38_file")"
: > "$session_r38_file"

TOOL_R38_PLAN="toolu_r38_plan"
R38_PLAN_BODY="secret-r38-plan-body"
R38_PROMPT="secret-r38-prompt"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

R38_USER_LINE=$(user_prompt_line "$SESSION_R38" "/tmp/private-parent/project-r38" "$R38_PROMPT" "user-r38-1")
R38_PLAN_LINE=$(assistant_tool_line "$SESSION_R38" "/tmp/private-parent/project-r38" "ExitPlanMode" "$TOOL_R38_PLAN" "{\"plan\":\"$R38_PLAN_BODY\"}" "assistant-r38-plan")
R38_END_LINE=$(assistant_end_line "$SESSION_R38" "/tmp/private-parent/project-r38" "r38-final")
# One printf keeps all three records in the same watcher poll batch, so the
# turn_complete is emitted before the end-of-batch pending-wait flush.
printf '%s\n%s\n%s\n' "$R38_USER_LINE" "$R38_PLAN_LINE" "$R38_END_LINE" >> "$session_r38_file"
wait_for_event_count 1
sleep 0.5

assert_contains "claude|turn_complete|$SESSION_R38|r38-final|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R38|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R38|$TOOL_R38_PLAN|"
assert_not_contains "claude|question_requested|$SESSION_R38|"
assert_not_contains "$R38_PLAN_BODY"
assert_not_contains "$R38_PROMPT"
assert_message_not_contains "$R38_PLAN_BODY"
assert_message_not_contains "$SESSION_R38"
assert_message_not_contains "$TOOL_R38_PLAN"
assert_not_contains '/tmp/private-parent'
assert_message_not_contains '/tmp/private-parent'
assert_event_count 1 "only turn_complete for an end_turn that abandons an unanswered ExitPlanMode"
stop_watcher

# ---------------------------------------------------------------------------
# run39: A normal typed user prompt that merely quotes the interrupt marker
# text in its body (e.g. "Explain [Request interrupted by user] please.") is
# not an interrupt. A following AskUserQuestion(A) must still notify normally,
# and no turn_complete is emitted because the turn has not ended. A genuine
# standalone interrupt record later in the same session still suppresses a
# late question without producing extra events.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run39-projects"
session_r39_file="$PROJECTS_DIR/project-r39/$SESSION_R39.jsonl"
mkdir -p "$(dirname "$session_r39_file")"
: > "$session_r39_file"

TOOL_R39_Q="toolu_r39_question"
TOOL_R39_LATE_Q="toolu_r39_late_question"
R39_Q_BODY="secret-r39-question-body"
R39_LATE_Q_BODY="secret-r39-late-question-body"
R39_PROMPT="Explain [Request interrupted by user] please."

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="

append_json_line "$session_r39_file" "$(user_prompt_line "$SESSION_R39" "/tmp/private-parent/project-r39" "$R39_PROMPT" "user-r39-1")"
sleep 0.4
assert_event_count 0 "no event for a typed prompt quoting the interrupt marker"

append_json_line "$session_r39_file" "$(assistant_tool_line "$SESSION_R39" "/tmp/private-parent/project-r39" "AskUserQuestion" "$TOOL_R39_Q" "{\"questions\":[{\"question\":\"$R39_Q_BODY\"}]}" "assistant-r39-question")"
sleep 0.6

assert_contains "claude|question_requested|$SESSION_R39|$TOOL_R39_Q|"
assert_contains 'Claude Code 向你提出了问题，请返回会话回答。 项目：project-r39。'
assert_not_contains "claude|turn_complete|$SESSION_R39|"
assert_not_contains "claude|plan_approval_requested|$SESSION_R39|"
assert_not_contains "$R39_Q_BODY"
assert_not_contains "$R39_PROMPT"
assert_not_contains '/tmp/private-parent'
assert_message_not_contains "$R39_Q_BODY"
assert_message_not_contains "$R39_PROMPT"
assert_message_not_contains "$SESSION_R39"
assert_message_not_contains "$TOOL_R39_Q"
assert_message_not_contains '/tmp/private-parent'
assert_event_count 1 "question_requested after a typed prompt that quotes the interrupt marker"

# Genuine standalone interrupt record still works: the late question and
# end_turn after it are ignored and add no event.
append_json_line "$session_r39_file" "$(interrupt_line "$SESSION_R39" "/tmp/private-parent/project-r39" "r39-interrupt")"
sleep 0.4
append_json_line "$session_r39_file" "$(assistant_tool_line "$SESSION_R39" "/tmp/private-parent/project-r39" "AskUserQuestion" "$TOOL_R39_LATE_Q" "{\"questions\":[{\"question\":\"$R39_LATE_Q_BODY\"}]}" "assistant-r39-late-question")"
append_json_line "$session_r39_file" "$(assistant_end_line "$SESSION_R39" "/tmp/private-parent/project-r39" "r39-late-end")"
sleep 0.5

assert_event_count 1 "a genuine standalone interrupt still suppresses a late question"
assert_not_contains "claude|question_requested|$SESSION_R39|$TOOL_R39_LATE_Q|"
assert_not_contains "claude|turn_complete|$SESSION_R39|"
assert_not_contains "$R39_LATE_Q_BODY"
assert_message_not_contains "$TOOL_R39_LATE_Q"
assert_message_not_contains "$R39_LATE_Q_BODY"
stop_watcher

# ---------------------------------------------------------------------------
# run40: Publish a whole batch at once. Only the first turn's duration and
# the last turn's question should notify, even though several turns overlap
# the same pending-wait flush.
# ---------------------------------------------------------------------------
PROJECTS_DIR="$TMP_DIR/run40-projects"
R40_CWD="/tmp/private-parent/project-r40"
mkdir -p "$PROJECTS_DIR/project-r40"
R40_PLAN=$(assistant_tool_line "$SESSION_R40" "$R40_CWD" ExitPlanMode plan-r40 '{}' plan)
{
    # A replayed approval must not block a duration-only completion.
    printf '%s\n' \
        "$(user_prompt_line "$SESSION_R40" "$R40_CWD" "first" user-1)" \
        "$R40_PLAN" \
        "$(tool_result_line "$SESSION_R40" "$R40_CWD" plan-r40 approved)" \
        "$R40_PLAN" \
        "$(system_turn_duration_line "$SESSION_R40" "$R40_CWD" resolved)"

    # Cancelling a tool produces this variant of the standalone marker.
    printf '%s\n' \
        "$(user_prompt_line "$SESSION_R40" "$R40_CWD" "second" user-2)" \
        "$(untyped_user_line "$SESSION_R40" "$R40_CWD" '[Request interrupted by user for tool use]' interrupt)" \
        "$(assistant_end_line "$SESSION_R40" "$R40_CWD" interrupted)"

    # A new prompt supersedes the pending question from the previous turn.
    printf '%s\n' \
        "$(user_prompt_line "$SESSION_R40" "$R40_CWD" "third" user-3)" \
        "$(assistant_tool_line "$SESSION_R40" "$R40_CWD" AskUserQuestion old-r40 '{}' old)" \
        "$(queued_user_line "$SESSION_R40" "$R40_CWD" "fourth" user-4)" \
        "$(assistant_tool_line "$SESSION_R40" "$R40_CWD" AskUserQuestion new-r40 '{}' new)"
} > "$TMP_DIR/run40.batch"

: > "$EVENT_LOG"
start_watcher
wait_for_runtime_log_contains "claude_watcher ready pid="
mv "$TMP_DIR/run40.batch" "$PROJECTS_DIR/project-r40/$SESSION_R40.jsonl"
wait_for_event_count 2
assert_contains "claude|turn_complete|$SESSION_R40|resolved|"
assert_contains "claude|question_requested|$SESSION_R40|new-r40|"
assert_event_count 2 "only the resolved turn and current question notify"
stop_watcher

# Pause initialization after the startup snapshot, then complete an existing
# turn and create a new session with a question before ready.
PROJECTS_DIR="$TMP_DIR/startup-projects"
startup_session="$PROJECTS_DIR/project-z/$SESSION_A.jsonl"
new_session="$PROJECTS_DIR/project-a/$SESSION_B.jsonl"
: > "$EVENT_LOG"
append_json_line "$startup_session" "$(user_prompt_line "$SESSION_A" /tmp/project-z "old turn" old-user)"
append_json_line "$startup_session" "$(assistant_end_line "$SESSION_A" /tmp/project-z old-end)"
append_json_line "$startup_session" "$(user_prompt_line "$SESSION_A" /tmp/project-z "active turn" active-user)"
install_startup_probe() {
    dd() {
        if [ "$1" = "if=$startup_session" ] && [ ! -e "$TMP_DIR/claude-snapshot-captured" ]; then
            : > "$TMP_DIR/claude-snapshot-captured"
            local attempts=200
            until [ -e "$TMP_DIR/resume-claude-watcher" ]; do
                ((attempts > 0)) || return 1
                attempts=$((attempts - 1))
                sleep 0.05
            done
        fi
        command dd "$@"
    }
}
start_watcher install_startup_probe
for ((i=0; i<200; i++)); do
    [ ! -e "$TMP_DIR/claude-snapshot-captured" ] || break
    sleep 0.05
done
[ -e "$TMP_DIR/claude-snapshot-captured" ]
assert_runtime_log_not_contains "claude_watcher ready pid="
append_json_line "$startup_session" "$(assistant_end_line "$SESSION_A" /tmp/project-z live-end)"
append_json_line "$new_session" "$(user_prompt_line "$SESSION_B" /tmp/project-a "new session" new-user)"
append_json_line "$new_session" "$(assistant_tool_line "$SESSION_B" /tmp/project-a AskUserQuestion live-question '{}' new-question)"
: > "$TMP_DIR/resume-claude-watcher"
wait_for_runtime_log_contains "claude_watcher ready pid="
wait_for_event_count 2
assert_contains "claude|turn_complete|$SESSION_A|live-end|"
assert_contains "claude|question_requested|$SESSION_B|live-question|"
assert_event_count 2 "only the two live events produced before ready"
stop_watcher

echo "claude watcher replay test passed."
