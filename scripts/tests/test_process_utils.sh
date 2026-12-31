#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TMP_DIR=$(mktemp -d)
TEST_PIDS=""

# shellcheck disable=SC1091
source "$REPO_ROOT/scripts/utils/process_utils.sh"

cleanup() {
    local pid

    for pid in $TEST_PIDS; do
        if pid_is_alive "$pid"; then
            kill -TERM -- "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    done
    rm -rf -- "$TMP_DIR"
}

fail() {
    echo "$*" >&2
    exit 1
}

assert_equal() {
    local expected="$1"
    local actual="$2"

    [ "$expected" = "$actual" ] || fail "Expected <$expected>, got <$actual>."
}

assert_process_alive() {
    local pid="$1"

    pid_is_alive "$pid" || fail "Expected process $pid to be alive."
}

assert_process_dead() {
    local pid="$1"

    ! pid_is_alive "$pid" || fail "Expected process $pid to be stopped."
}

wait_for_match() {
    local pid="$1"
    local marker="$2"
    local legacy_command="${3:-}"
    local attempts=50

    while [ "$attempts" -gt 0 ]; do
        if watcher_process_matches "$pid" "$marker" "$legacy_command"; then
            return 0
        fi
        sleep 0.02
        attempts=$((attempts - 1))
    done

    return 1
}

register_pid() {
    TEST_PIDS="$TEST_PIDS $1"
}

trap cleanup EXIT

for unsafe_pid in "" 0 1 -1 abc 1.5; do
    if pid_is_safe "$unsafe_pid"; then
        fail "Unsafe PID <$unsafe_pid> was accepted."
    fi
    if pid_is_alive "$unsafe_pid"; then
        fail "Unsafe PID <$unsafe_pid> was reported alive."
    fi
done

unrelated_marker="ai-assistant-notify:test:unrelated:$$"
unrelated_pid_file="$TMP_DIR/unrelated.pid"
sleep 60 &
unrelated_pid=$!
register_pid "$unrelated_pid"
write_pid_file "$unrelated_pid_file" "$unrelated_pid"

if is_watcher_running "$unrelated_pid_file" "$unrelated_marker"; then
    fail "A live unrelated PID was accepted as a watcher."
fi
[ ! -e "$unrelated_pid_file" ] || fail "Rejected unrelated PID file was not removed."
if terminate_pid "$unrelated_pid" "$unrelated_marker"; then
    fail "terminate_pid accepted an unrelated process."
fi
assert_process_alive "$unrelated_pid"

exact_marker="ai-assistant-notify:test:exact:$$"
exact_pid_file="$TMP_DIR/exact.pid"
bash -c 'exec -a "$1" sleep 60' _ "$exact_marker" &
exact_pid=$!
register_pid "$exact_pid"
wait_for_match "$exact_pid" "$exact_marker" || fail "Exact marker process was not recognized."

is_watcher_running "$exact_pid_file" "$exact_marker" || fail "Exact marker fallback failed."
assert_equal "$exact_pid" "$(read_pid_file "$exact_pid_file")"

old_pattern=$(printf '%s%s' 'codex_watcher.sh' ' run unrelated')
bash -c 'exec -a "$1" sleep 60' _ "$old_pattern" &
old_pattern_pid=$!
register_pid "$old_pattern_pid"
sleep 0.05

if watcher_process_matches "$old_pattern_pid" "$exact_marker"; then
    fail "Old substring pattern matched the exact watcher marker."
fi
if list_running_pids "$exact_marker" | grep -Fx -- "$old_pattern_pid" >/dev/null 2>&1; then
    fail "Old substring process appeared in exact marker fallback."
fi
assert_process_alive "$old_pattern_pid"

terminate_pid "$exact_pid" "$exact_marker" || fail "Exact marker process could not be terminated."
wait "$exact_pid" 2>/dev/null || true
assert_process_dead "$exact_pid"

legacy_command='trap "exit 0" TERM; while :; do sleep 0.1; done'
legacy_marker="ai-assistant-notify:test:legacy:$$"
bash -c "$legacy_command" &
legacy_pid=$!
register_pid "$legacy_pid"
wait_for_match "$legacy_pid" "$legacy_marker" "$legacy_command" || fail "Exact legacy argv was not recognized."
terminate_pid "$legacy_pid" "$legacy_marker" "$legacy_command" || fail "Exact legacy process could not be terminated."
wait "$legacy_pid" 2>/dev/null || true
assert_process_dead "$legacy_pid"

insecure_state_dir="$TMP_DIR/insecure-state"
mkdir "$insecure_state_dir"
chmod 777 "$insecure_state_dir"
secure_state_dir "$insecure_state_dir"
assert_equal 700 "$(stat -c '%a' "$insecure_state_dir")"

insecure_state_file="$insecure_state_dir/runtime.log"
: > "$insecure_state_file"
chmod 666 "$insecure_state_file"
secure_state_file "$insecure_state_file"
assert_equal 600 "$(stat -c '%a' "$insecure_state_file")"

mkdir "$TMP_DIR/state-target"
ln -s "$TMP_DIR/state-target" "$TMP_DIR/state-link"
if secure_state_dir "$TMP_DIR/state-link" 2>/dev/null; then
    fail "Symbolic-link state directory was accepted."
fi

ln -s "$TMP_DIR/missing-target" "$insecure_state_dir/dangling-link"
if secure_state_file "$insecure_state_dir/dangling-link" 2>/dev/null; then
    fail "Dangling symbolic-link state file was accepted."
fi

runtime_root="$TMP_DIR/runtime-root"
state_dir="$runtime_root/ai-assistant-notify"
lock_file="$state_dir/codex_watcher.lock"
mkdir -p "$state_dir"
chmod 700 "$state_dir"
cli_marker="ai-assistant-notify:codex:$REPO_ROOT:$state_dir"

bash -c '
    trap "exit 0" TERM
    exec 9>"$1"
    flock -n 9 || exit 2
    while :; do sleep 0.1; done
' "$cli_marker" "$lock_file" &
lock_holder_pid=$!
register_pid "$lock_holder_pid"
wait_for_match "$lock_holder_pid" "$cli_marker" || fail "Lock holder marker was not recognized."

if (exec 8>"$lock_file"; flock -n 8); then
    fail "Expected the watcher lock to be held."
fi

stop_output=$(TMPDIR="$runtime_root" "$REPO_ROOT/bin/ai-assistant-notify" stop codex)
case "$stop_output" in
    *"codex watcher stopped."*) ;;
    *) fail "Fallback stop did not report a stopped watcher: $stop_output" ;;
esac

wait "$lock_holder_pid" 2>/dev/null || true
assert_process_dead "$lock_holder_pid"
[ -f "$lock_file" ] || fail "Stop removed the persistent lock path."
assert_equal 600 "$(stat -c '%a' "$lock_file")"
(exec 8>"$lock_file"; flock -n 8) || fail "Lock remained held after the watcher stopped."

cli_root="$TMP_DIR/cli-repo"
cli_home="$TMP_DIR/cli-home"
cli_runtime_root="$TMP_DIR/cli-runtime"
cli_state_dir="$cli_runtime_root/ai-assistant-notify"
mkdir -p "$cli_home/.codex/sessions" "$cli_home/.claude/projects" "$cli_runtime_root"
mkdir -p "$cli_root"
cp -R "$REPO_ROOT/bin" "$REPO_ROOT/scripts" "$cli_root/"
printf '%s\n' \
    'CODEX_FEISHU_WEBHOOK="https://example.invalid/codex"' \
    'CLAUDE_FEISHU_WEBHOOK="https://example.invalid/claude"' > "$cli_root/.env"
cat > "$cli_root/scripts/watchers/codex_watcher.sh" <<'EOF'
#!/usr/bin/env bash

codex_watcher_init() {
    CODEX_WATCH_SOURCE="test"
}

codex_watcher_run() {
    local notify_callback="$1"
    local runtime_log="$2"

    trap 'append_log "$runtime_log" "codex_test received TERM"; exit 143' TERM
    if [ -n "${TEST_STARTUP_GATE:-}" ]; then
        until [ -f "$TEST_STARTUP_GATE/snapshot" ]; do sleep 0.05; done
        append_log "$runtime_log" "codex_watcher snapshot captured pid=$$ source=test"
        until [ -f "$TEST_STARTUP_GATE/ready" ]; do sleep 0.05; done
    fi
    append_log "$runtime_log" "codex_watcher ready pid=$$ source=test"
    while :; do
        sleep 1
    done
}
EOF
chmod +x "$cli_root/scripts/watchers/codex_watcher.sh"
cat > "$cli_root/scripts/watchers/claude_watcher.sh" <<'EOF'
#!/usr/bin/env bash

claude_watcher_init() {
    CLAUDE_WATCH_SOURCE="test"
}

claude_watcher_run() {
    append_log "$2" "claude_watcher ready pid=$$ source=test"
    while :; do
        sleep 1
    done
}
EOF
chmod +x "$cli_root/scripts/watchers/claude_watcher.sh"

start_output=$(HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" start codex)
case "$start_output" in
    *"codex watcher started"*) ;;
    *) fail "Isolated watcher did not start: $start_output" ;;
esac

started_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
register_pid "$started_pid"
started_marker="ai-assistant-notify:codex:$cli_root:$cli_state_dir"
wait_for_match "$started_pid" "$started_marker" || fail "Started watcher did not expose the exact marker."
grep -Fq "codex_watcher ready pid=$started_pid " "$cli_state_dir/watch-runtime.log" || fail "Started watcher did not become ready."
status_output=$(HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" status codex)
case "$status_output" in
    *"codex watcher is running (pid $started_pid)."*) ;;
    *) fail "Status did not report the ready watcher: $status_output" ;;
esac
assert_equal 700 "$(stat -c '%a' "$cli_state_dir")"
assert_equal 600 "$(stat -c '%a' "$cli_state_dir/codex_watcher.pid")"
assert_equal 600 "$(stat -c '%a' "$cli_state_dir/codex_watcher.lock")"

second_start_output=$(HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" start codex)
case "$second_start_output" in
    *"already running (pid $started_pid)"*) ;;
    *) fail "Second start did not preserve the single watcher: $second_start_output" ;;
esac

HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" stop codex >/dev/null
wait "$started_pid" 2>/dev/null || true
assert_process_dead "$started_pid"
[ ! -e "$cli_state_dir/codex_watcher.pid" ] || fail "Stopped watcher left its PID file behind."
[ -f "$cli_state_dir/codex_watcher.lock" ] || fail "Stopped watcher removed its persistent lock path."

# The CLI must not confirm the startup boundary while the watcher only has a
# PID. Once the snapshot is captured it can report initialization in progress.
startup_gate="$TMP_DIR/startup-gate"
mkdir -p "$startup_gate"
startup_output_file="$TMP_DIR/startup-output.log"
TEST_STARTUP_GATE="$startup_gate" HOME="$cli_home" TMPDIR="$cli_runtime_root" \
    "$cli_root/bin/ai-assistant-notify" start codex > "$startup_output_file" 2>&1 &
startup_cli_pid=$!
register_pid "$startup_cli_pid"
for ((i=0; i<100; i++)); do
    [ ! -s "$cli_state_dir/codex_watcher.pid" ] || break
    sleep 0.05
done
startup_watcher_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
pid_is_safe "$startup_watcher_pid" || fail "Startup probe did not write a PID."
register_pid "$startup_watcher_pid"
sleep 0.2
assert_process_alive "$startup_cli_pid"
[ ! -s "$startup_output_file" ] || fail "The CLI confirmed startup before the snapshot."
: > "$startup_gate/snapshot"
wait "$startup_cli_pid" || fail "Start failed after the snapshot was captured."
grep -Fq 'watcher started and is initializing' "$startup_output_file" ||
    fail "Start did not report the initialization phase."
: > "$startup_gate/ready"
HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" stop codex >/dev/null

# Foreground run owns only the watcher it started and cleans it up when
# interrupted. The CLI runs from the temporary copy, so this test never reads
# the repository's real .env.
printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=" codex, codex "' >> "$cli_root/.env"
run_output="$TMP_DIR/run-output.log"
run_runtime_root="$TMP_DIR/cli-run-runtime"
run_state_dir="$run_runtime_root/ai-assistant-notify"
mkdir -p "$run_runtime_root"
HOME="$cli_home" TMPDIR="$run_runtime_root" "$cli_root/bin/ai-assistant-notify" run >"$run_output" 2>&1 &
run_pid=$!
TEST_PIDS="$TEST_PIDS $run_pid"

run_attempts=50
while [ "$run_attempts" -gt 0 ]; do
    if [ -f "$run_state_dir/codex_watcher.pid" ]; then
        break
    fi
    sleep 0.1
    run_attempts=$((run_attempts - 1))
done
if [ ! -f "$run_state_dir/codex_watcher.pid" ]; then
    cat "$run_output" >&2 || true
    fail "Foreground run did not start Codex."
fi

run_codex_pid=$(read_pid_file "$run_state_dir/codex_watcher.pid")
run_codex_marker="ai-assistant-notify:codex:$cli_root:$run_state_dir"
wait_for_match "$run_codex_pid" "$run_codex_marker" || fail "Foreground Codex watcher was not recognized."
[ ! -s "$run_state_dir/claude_watcher.pid" ] || fail "Foreground run started Claude despite the configured target."

kill -TERM "$run_pid" 2>/dev/null || true
run_status=0
wait "$run_pid" 2>/dev/null || run_status=$?
[ "$run_status" -eq 143 ] || fail "Interrupted foreground run returned $run_status."
[ ! -e "$run_state_dir/codex_watcher.pid" ] || fail "Interrupted run left Codex PID file behind."
[ -f "$run_state_dir/codex_watcher.lock" ] || fail "Interrupted run removed the persistent lock path."
(exec 8>"$run_state_dir/codex_watcher.lock"; flock -n 8) || fail "Interrupted run left the watcher lock held."

isolated_cli() {
    HOME="$cli_home" TMPDIR="$cli_runtime_root" "$cli_root/bin/ai-assistant-notify" "$@"
}

# Changing the configured target controls future starts. An explicit CLI
# target still wins, and an invalid default cannot stop running watchers.
printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=claude' >> "$cli_root/.env"
isolated_cli start >/dev/null
claude_pid=$(read_pid_file "$cli_state_dir/claude_watcher.pid")
assert_process_alive "$claude_pid"
register_pid "$claude_pid"
[ ! -s "$cli_state_dir/codex_watcher.pid" ] || fail "Start also launched Codex with the Claude default."

isolated_cli start all >/dev/null
codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
assert_process_alive "$codex_pid"
register_pid "$codex_pid"
assert_equal "$claude_pid" "$(read_pid_file "$cli_state_dir/claude_watcher.pid")"

printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=invalid' >> "$cli_root/.env"
if restart_output=$(isolated_cli restart 2>&1); then
    fail "Restart accepted an invalid default."
fi
[[ "$restart_output" == *AI_ASSISTANT_NOTIFY_WATCHER_TYPE* ]] || fail "Restart did not identify the invalid setting."
assert_process_alive "$codex_pid"
assert_process_alive "$claude_pid"
for configured_command in stop status; do
    if invalid_output=$(isolated_cli "$configured_command" 2>&1); then
        fail "$configured_command accepted an invalid configured default."
    fi
    [[ "$invalid_output" == *AI_ASSISTANT_NOTIFY_WATCHER_TYPE* ]] ||
        fail "$configured_command did not identify the invalid default."
done
assert_process_alive "$codex_pid"
assert_process_alive "$claude_pid"

isolated_cli restart codex >/dev/null
new_codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
assert_process_alive "$new_codex_pid"
register_pid "$new_codex_pid"
[ "$new_codex_pid" != "$codex_pid" ] || fail "Explicit restart did not replace Codex."
assert_equal "$claude_pid" "$(read_pid_file "$cli_state_dir/claude_watcher.pid")"
assert_process_alive "$claude_pid"

printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=claude' >> "$cli_root/.env"
isolated_cli restart >/dev/null
new_claude_pid=$(read_pid_file "$cli_state_dir/claude_watcher.pid")
assert_process_alive "$new_claude_pid"
register_pid "$new_claude_pid"
[ "$new_claude_pid" != "$claude_pid" ] || fail "Restart did not replace Claude."
assert_process_alive "$new_codex_pid"
assert_equal "$new_codex_pid" "$(read_pid_file "$cli_state_dir/codex_watcher.pid")"
status_output=$(isolated_cli status)
[[ "$status_output" != *"codex watcher"* ]] || fail "Default status included Codex despite the Claude default."
[[ "$status_output" == *"claude watcher is running (pid $new_claude_pid)."* ]] || fail "Status hid the selected Claude watcher."
status_output=$(isolated_cli status all)
[[ "$status_output" == *"codex watcher is running (pid $new_codex_pid)."* ]] || fail "Explicit status all omitted Codex."
[[ "$status_output" == *"claude watcher is running (pid $new_claude_pid)."* ]] || fail "Explicit status all omitted Claude."

printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=' >> "$cli_root/.env"
isolated_cli start >/dev/null
codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
assert_process_alive "$codex_pid"
register_pid "$codex_pid"
assert_process_alive "$new_claude_pid"

printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=claude' >> "$cli_root/.env"
isolated_cli stop >/dev/null
assert_process_alive "$codex_pid"
assert_process_dead "$new_claude_pid"
isolated_cli stop all >/dev/null
assert_process_dead "$codex_pid"

# A comma-separated config preserves order, tolerates surrounding spaces and
# starts each watcher just once even when its name appears more than once.
printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=" claude, codex,claude "' >> "$cli_root/.env"
list_output=$(isolated_cli start)
claude_pid=$(read_pid_file "$cli_state_dir/claude_watcher.pid")
codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
register_pid "$claude_pid"
register_pid "$codex_pid"
assert_process_alive "$claude_pid"
assert_process_alive "$codex_pid"
[ "$(grep -c '^claude watcher ' <<< "$list_output")" -eq 1 ] || fail "Duplicate Claude target was not deduplicated."
[ "$(grep -c '^codex watcher ' <<< "$list_output")" -eq 1 ] || fail "Duplicate Codex target was not deduplicated."
[[ "$list_output" == "claude watcher "* ]] || fail "List startup did not preserve the configured order."

list_status=$(isolated_cli status)
[ "$(grep -c '^claude watcher ' <<< "$list_status")" -eq 1 ] || fail "List status repeated Claude."
[ "$(grep -c '^codex watcher ' <<< "$list_status")" -eq 1 ] || fail "List status repeated Codex."
[[ "$list_status" == *"claude watcher is running (pid $claude_pid)."* ]] || fail "List status omitted Claude."
[[ "$list_status" == *"codex watcher is running (pid $codex_pid)."* ]] || fail "List status omitted Codex."

for invalid_list in 'codex,opencode' 'codex,' ',claude' 'codex,,claude' 'all,codex' 'codex,all'; do
    printf 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=%q\n' "$invalid_list" >> "$cli_root/.env"
    if list_output=$(isolated_cli restart 2>&1); then
        fail "Restart accepted invalid list <$invalid_list>."
    fi
    [[ "$list_output" == *AI_ASSISTANT_NOTIFY_WATCHER_TYPE* ]] ||
        fail "Invalid list error did not identify the config setting."
    assert_equal "$codex_pid" "$(read_pid_file "$cli_state_dir/codex_watcher.pid")"
    assert_equal "$claude_pid" "$(read_pid_file "$cli_state_dir/claude_watcher.pid")"
    assert_process_alive "$codex_pid"
    assert_process_alive "$claude_pid"
done

# Explicit CLI lists override even an invalid configured default.
isolated_cli restart 'codex,claude,codex' >/dev/null
new_codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
new_claude_pid=$(read_pid_file "$cli_state_dir/claude_watcher.pid")
register_pid "$new_codex_pid"
register_pid "$new_claude_pid"
[ "$new_codex_pid" != "$codex_pid" ] || fail "Explicit list restart did not replace Codex."
[ "$new_claude_pid" != "$claude_pid" ] || fail "Explicit list restart did not replace Claude."
isolated_cli stop 'codex,claude,codex' >/dev/null
assert_process_dead "$new_codex_pid"
assert_process_dead "$new_claude_pid"

# An empty setting falls back to the entire registry for status and stop.
printf '%s\n' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE=' >> "$cli_root/.env"
isolated_cli start >/dev/null
codex_pid=$(read_pid_file "$cli_state_dir/codex_watcher.pid")
claude_pid=$(read_pid_file "$cli_state_dir/claude_watcher.pid")
register_pid "$codex_pid"
register_pid "$claude_pid"
status_output=$(isolated_cli status)
[[ "$status_output" == *"codex watcher is running (pid $codex_pid)."* ]] || fail "Empty default did not include Codex in status."
[[ "$status_output" == *"claude watcher is running (pid $claude_pid)."* ]] || fail "Empty default did not include Claude in status."
isolated_cli stop >/dev/null
assert_process_dead "$codex_pid"
assert_process_dead "$claude_pid"

# "all" follows the registry when a new watcher is registered by a later version.
sed -i 's/^SUPPORTED_WATCHERS=(codex claude)$/SUPPORTED_WATCHERS=(codex claude test_agent)/' "$cli_root/scripts/watch.sh"
status_output=$(isolated_cli status)
[[ "$status_output" == *"test_agent watcher: not configured"* ]] || fail "All did not expand to the extended watcher registry."
sed -i 's/^SUPPORTED_WATCHERS=(codex claude test_agent)$/SUPPORTED_WATCHERS=(codex claude)/' "$cli_root/scripts/watch.sh"

# Validate the whole list before launching any watcher.
printf '%s\n' 'CLAUDE_FEISHU_WEBHOOK=""' 'AI_ASSISTANT_NOTIFY_WATCHER_TYPE="codex,claude"' >> "$cli_root/.env"
if list_output=$(isolated_cli start 2>&1); then
    fail "Start accepted a list containing an unconfigured webhook."
fi
[[ "$list_output" == *CLAUDE_FEISHU_WEBHOOK* ]] || fail "Missing webhook error did not identify Claude."
[ ! -s "$cli_state_dir/codex_watcher.pid" ] || fail "List validation started Codex before discovering the missing Claude webhook."

echo "process utility regression test passed."
