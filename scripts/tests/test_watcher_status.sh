#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TEST_DIR=$(mktemp -d)
CLI_ROOT="$TEST_DIR/repo"
mkdir -p "$CLI_ROOT" "$TEST_DIR/mock-bin" "$TEST_DIR/runtime" \
    "$TEST_DIR/sessions" "$TEST_DIR/projects/claude-project"
cp -R "$REPO_ROOT/bin" "$REPO_ROOT/scripts" "$CLI_ROOT/"

cli() {
    TMPDIR="$TEST_DIR/runtime" PATH="$TEST_DIR/mock-bin:$PATH" "$CLI_ROOT/bin/ai-assistant-notify" "$@"
}

cleanup() {
    cli stop >/dev/null 2>&1 || true
    rm -rf -- "$TEST_DIR"
}
trap cleanup EXIT

cat > "$CLI_ROOT/.env" <<EOF
CODEX_FEISHU_WEBHOOK="https://example.invalid/codex"
CLAUDE_FEISHU_WEBHOOK="https://example.invalid/claude"
CODEX_SESSIONS_DIR="$TEST_DIR/sessions"
CLAUDE_PROJECTS_DIR="$TEST_DIR/projects"
CLAUDE_WATCH_INTERVAL=0.2
CODEX_NOTIFY_INTERRUPTED=false
FEISHU_NOTIFY_MAX_ATTEMPTS=2
FEISHU_NOTIFY_RETRY_BACKOFF_SECONDS=0
MOCK_ATTEMPTS_FILE="$TEST_DIR/mock-attempts"
EOF

cat > "$TEST_DIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
output_file=""
payload=""
while (( $# > 0 )); do
    case "$1" in
        -o) output_file="$2"; shift ;;
        -d) payload="$2"; shift ;;
    esac
    shift
done
if [[ "$payload" == *fail-project* ]]; then
    printf 'retryable failure\n' >> "$MOCK_ATTEMPTS_FILE"
    printf '{"code":123}\n' > "$output_file"
    printf '503'
else
    printf '{"code":0}\n' > "$output_file"
    printf '200'
fi
EOF
printf '#!/usr/bin/env bash\nprintf "codex-cli 0.158.0\\n"\n' > "$TEST_DIR/mock-bin/codex"
printf '#!/usr/bin/env bash\nprintf "2.1.314 (Claude Code)\\n"\n' > "$TEST_DIR/mock-bin/claude"
chmod +x "$TEST_DIR/mock-bin/curl" "$TEST_DIR/mock-bin/codex" "$TEST_DIR/mock-bin/claude"

assert_status() {
    if ! grep -Eq "$1" <<< "$STATUS_TEXT"; then
        printf 'Missing status matching %s\n%s\n' "$1" "$STATUS_TEXT" >&2
        return 1
    fi
}

wait_for_status() {
    local watcher="$1" attempts=100
    shift
    local pattern matched
    while (( attempts > 0 )); do
        STATUS_TEXT=$(cli status "$watcher")
        matched=1
        for pattern in "$@"; do
            if ! grep -Eq "$pattern" <<< "$STATUS_TEXT"; then
                matched=0
            fi
        done
        if (( matched )); then return 0; fi
        attempts=$((attempts - 1))
        sleep 0.1
    done
    printf 'Status did not match the requested fields for %s\n%s\n' "$watcher" "$STATUS_TEXT" >&2
    return 1
}

cli start >/dev/null
wait_for_status codex '^codex watcher is running' '^Uptime:' '^Core events: verified$'
if grep -Eq '^(Last event|Sessions|Send failures):' <<< "$STATUS_TEXT"; then
    printf 'Default status unexpectedly showed details\n%s\n' "$STATUS_TEXT" >&2
    exit 1
fi

# The display setting takes effect on the next query without restarting.
printf 'AI_ASSISTANT_NOTIFY_STATUS_DETAILS=true\n' >> "$CLI_ROOT/.env"
STATUS_TEXT=$(cli status codex)
assert_status '^Sessions: 0$'
assert_status '^Pending agents: —$'
assert_status '^Pending waits: —$'
assert_status '^Last event: —$'
assert_status '^Last success: —$'
assert_status '^Send failures: 0$'

# A filtered event is observable without creating a delivery result.
cat > "$TEST_DIR/sessions/rollout-success.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"codex-success","cwd":"/tmp/success-project"}}
{"type":"event_msg","payload":{"type":"task_started","turn_id":"interruption"}}
{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"interruption"}}
EOF
wait_for_status codex '^Sessions: 1$' '^Active turns: 0$' '^Last event: .* turn_interrupted$' '^Last success: —$' '^Send failures: 0$'

cat >> "$TEST_DIR/sessions/rollout-success.jsonl" <<'EOF'
{"type":"event_msg","payload":{"type":"task_started","turn_id":"success-turn"}}
{"type":"event_msg","payload":{"type":"task_complete","turn_id":"success-turn"}}
EOF
wait_for_status codex '^Last event: .* turn_complete$' '^Last success: [0-9]{4}-'
success_line=$(grep '^Last success: ' <<< "$STATUS_TEXT")

cat > "$TEST_DIR/sessions/rollout-failure.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"codex-failure","cwd":"/tmp/fail-project"}}
{"type":"event_msg","payload":{"type":"task_started","turn_id":"failed-turn"}}
{"type":"event_msg","payload":{"type":"task_failed","turn_id":"failed-turn"}}
EOF
wait_for_status codex '^Last event: .* turn_failed$' '^Send failures: 1$'
grep -Fxq "$success_line" <<< "$STATUS_TEXT"
[ "$(wc -l < "$TEST_DIR/mock-attempts")" -eq 2 ]

cat > "$TEST_DIR/projects/claude-project/claude-session.jsonl" <<'EOF'
{"type":"user","sessionId":"claude-session","cwd":"/tmp/claude-project","promptSource":"typed","message":{"content":"synthetic prompt"}}
{"type":"assistant","sessionId":"claude-session","message":{"content":[{"type":"tool_use","name":"Agent","id":"agent-tool"}]}}
{"type":"user","sessionId":"claude-session","message":{"content":[{"type":"tool_result","tool_use_id":"agent-tool","content":"Async agent launched successfully.\nagentId: test-agent"}]}}
{"type":"assistant","sessionId":"claude-session","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"question-tool"}]}}
EOF
wait_for_status claude '^Sessions: 1$' '^Active turns: 1$' '^Pending agents: 1$' '^Pending waits: 1$' \
    '^Last event: .* question_requested$' '^Last success: [0-9]{4}-' '^Send failures: 0$'

cat >> "$TEST_DIR/projects/claude-project/claude-session.jsonl" <<'EOF'
{"type":"user","sessionId":"claude-session","message":{"content":[{"type":"tool_result","tool_use_id":"question-tool","content":"answer"}]}}
{"type":"queue-operation","sessionId":"claude-session","content":"<task-notification><tool-use-id>agent-tool</tool-use-id><task-id>test-agent</task-id></task-notification>"}
{"type":"assistant","sessionId":"claude-session","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"finished"}]}}
EOF
wait_for_status claude '^Active turns: 0$' '^Pending agents: 0$' '^Pending waits: 0$' '^Last event: .* turn_complete$'

cli stop codex >/dev/null
wait_for_status codex '^codex watcher is not running' '^Last event: —$' '^Last success: —$' '^Send failures: —$'
cli start codex >/dev/null
wait_for_status codex '^codex watcher is running' '^Last event: —$' '^Last success: —$' '^Send failures: 0$'

echo "watcher status tests passed."
