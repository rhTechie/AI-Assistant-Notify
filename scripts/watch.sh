#!/usr/bin/env bash

set -euo pipefail

usage() {
    cat <<'EOF'
Usage:
  ./bin/ai-assistant-notify run [watcher_type]
  ./bin/ai-assistant-notify start [watcher_type]
  ./bin/ai-assistant-notify stop [watcher_type]
  ./bin/ai-assistant-notify status [watcher_type]
  ./bin/ai-assistant-notify restart [watcher_type]
  ./bin/ai-assistant-notify doctor
  ./bin/ai-assistant-notify test-notify

Arguments:
  watcher_type    Optional. Comma-separated names (codex,claude), or all.
                  An explicit argument overrides the configured default.

Environment:
  AI_ASSISTANT_NOTIFY_WATCHER_TYPE  Default list for start/run/stop/status/restart. Empty or unset means all.
  CODEX_FEISHU_WEBHOOK            Feishu webhook URL for Codex notifications.
  CODEX_FEISHU_KEYWORD            Optional. Keyword for Codex. Default: Codex提醒
  CLAUDE_FEISHU_WEBHOOK           Feishu webhook URL for Claude notifications.
  CLAUDE_FEISHU_KEYWORD           Optional. Keyword for Claude. Default: Claude提醒
  FEISHU_NOTIFY_CONNECT_TIMEOUT_SECONDS  Optional. Connect timeout. Default: 5
  FEISHU_NOTIFY_MAX_TIME_SECONDS         Optional. Total request timeout. Default: 15
  FEISHU_NOTIFY_MAX_ATTEMPTS             Optional. Maximum attempts. Default: 3
  FEISHU_NOTIFY_RETRY_BACKOFF_SECONDS    Optional. Linear retry backoff. Default: 1
  AI_ASSISTANT_NOTIFY_STATUS_DETAILS     Optional. Show watcher metrics in status. Default: false

Note:
  - 配置文件固定为仓库根目录 .env
  - all expands to the registered watchers supported by this version
  - start/run skip unconfigured watchers when the target is all
  - stop/status/restart use the same configured default as start/run
EOF
}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib_env.sh"
REPO_ROOT=$(repo_root_from_script_path "${BASH_SOURCE[0]}")
ENV_FILE="$REPO_ROOT/.env"
SUPPORTED_WATCHERS=(codex claude)

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib_notify.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/utils/process_utils.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/utils/log_utils.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/utils/watcher_status.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/utils/notification_queue.sh"

umask 077

STATE_DIR="${TMPDIR:-/tmp}/ai-assistant-notify"
RUNTIME_LOG="$STATE_DIR/watch-runtime.log"
ERROR_LOG_FILE="$STATE_DIR/watch-errors.log"

secure_state_dir "$STATE_DIR"
secure_state_file "$RUNTIME_LOG"
secure_state_file "$ERROR_LOG_FILE"
secure_state_file "$STATE_DIR/codex_watcher.pid"
secure_state_file "$STATE_DIR/codex_watcher.lock"
secure_state_file "$STATE_DIR/claude_watcher.pid"
secure_state_file "$STATE_DIR/claude_watcher.lock"

notify_event_enabled() {
    local watcher_type="$1"
    local event_type="$2"
    local variable=""
    local value

    case "$watcher_type:$event_type" in
        codex:turn_complete) variable="CODEX_NOTIFY_COMPLETE" ;;
        codex:question_requested) variable="CODEX_NOTIFY_QUESTION" ;;
        codex:turn_interrupted) variable="CODEX_NOTIFY_INTERRUPTED" ;;
        codex:turn_failed) variable="CODEX_NOTIFY_FAILED" ;;
        claude:turn_complete) variable="CLAUDE_NOTIFY_COMPLETE" ;;
        claude:question_requested) variable="CLAUDE_NOTIFY_QUESTION" ;;
        claude:plan_approval_requested) variable="CLAUDE_NOTIFY_PLAN_APPROVAL" ;;
        *) return 0 ;;
    esac

    value="${!variable:-true}"
    case "${value,,}" in
        0|false|no|off) return 1 ;;
        *) return 0 ;;
    esac
}

watcher_process_marker() {
    local watcher_type="$1"

    printf 'ai-assistant-notify:%s:%s:%s\n' "$watcher_type" "$REPO_ROOT" "$STATE_DIR"
}

legacy_watcher_command() {
    local watcher_type="$1"
    local watcher_script="$SCRIPT_DIR/watchers/${watcher_type}_watcher.sh"
    local pid_file="$STATE_DIR/${watcher_type}_watcher.pid"
    local lock_file="$STATE_DIR/${watcher_type}_watcher.lock"

    printf '%s' "
            # 重新加载工具函数
            source \"$SCRIPT_DIR/utils/log_utils.sh\"
            source \"$SCRIPT_DIR/utils/process_utils.sh\"
            source \"$SCRIPT_DIR/lib_notify.sh\"

            printf '%s\\n' \"\$\$\" > \"$pid_file\"
            append_log \"$RUNTIME_LOG\" \"${watcher_type}_watcher started pid=\$\$\"
            trap 'if [ -f \"$pid_file\" ] && [ \"\$(cat \"$pid_file\" 2>/dev/null)\" = \"\$\$\" ]; then rm -f \"$pid_file\"; fi; rm -f \"$lock_file\"' EXIT

            source \"$watcher_script\"
            ${watcher_type}_watcher_run notify_callback \"$RUNTIME_LOG\"
        "
}

load_config() {
    load_repo_env "$ENV_FILE"
}

watcher_webhook_variable() {
    local watcher="$1"

    case "$watcher" in
        codex)
            printf 'CODEX_FEISHU_WEBHOOK\n'
            ;;
        claude)
            printf 'CLAUDE_FEISHU_WEBHOOK\n'
            ;;
        *)
            return 1
            ;;
    esac
}

is_watcher_configured() {
    local watcher="$1"

    case "$watcher" in
        codex)
            [ -n "${CODEX_FEISHU_WEBHOOK:-}" ] && [ "${CODEX_FEISHU_WEBHOOK:-}" != "https://open.feishu.cn/open-apis/bot/v2/hook/replace-with-your-codex-webhook" ]
            ;;
        claude)
            [ -n "${CLAUDE_FEISHU_WEBHOOK:-}" ] && [ "${CLAUDE_FEISHU_WEBHOOK:-}" != "https://open.feishu.cn/open-apis/bot/v2/hook/replace-with-your-claude-webhook" ]
            ;;
        *)
            return 1
            ;;
    esac
}

get_configured_watchers() {
    local watcher

    for watcher in "${SUPPORTED_WATCHERS[@]}"; do
        if is_watcher_configured "$watcher"; then
            printf '%s\n' "$watcher"
        fi
    done
}

collect_watcher_targets() {
    local watcher_type="$1"
    local watcher
    local -a requested_watchers=()

    SELECTED_WATCHERS=()

    if [ "$watcher_type" = "all" ]; then
        while IFS= read -r watcher; do
            [ -n "$watcher" ] || continue
            SELECTED_WATCHERS+=("$watcher")
        done < <(get_configured_watchers)

        if [ "${#SELECTED_WATCHERS[@]}" -eq 0 ]; then
            echo "Error: no watcher is configured in .env" >&2
            return 1
        fi
        return 0
    fi

    IFS=, read -r -a requested_watchers <<< "$watcher_type"
    for watcher in "${requested_watchers[@]}"; do
        if ! is_watcher_configured "$watcher"; then
            echo "Error: $(watcher_webhook_variable "$watcher") is not configured in .env" >&2
            return 1
        fi
    done

    SELECTED_WATCHERS=("${requested_watchers[@]}")
}

notify_callback() {
    local watcher_type="$1"
    local event_type="$2"
    local message="$3"
    local id1="${4:-unknown}"
    local id2="${5:-unknown}"
    local error_file

    watcher_status_record_event "$watcher_type" "$event_type" || true
    notify_event_enabled "$watcher_type" "$event_type" || return 0
    if notification_queue_enqueue "$watcher_type" "$event_type" "$message" "$id1" "$id2"; then
        return 0
    fi

    error_file=$(mktemp "$STATE_DIR/notify-stderr.XXXXXX")
    if send_feishu_notification "$watcher_type" "$message" >/dev/null 2>"$error_file"; then
        watcher_status_record_delivery "$watcher_type" success || true
        append_log "$RUNTIME_LOG" "notification sent watcher=${watcher_type} type=${event_type} id1=${id1} id2=${id2}"
    else
        watcher_status_record_delivery "$watcher_type" failure || true
        append_log "$ERROR_LOG_FILE" "notify failed watcher=${watcher_type} type=${event_type} id1=${id1} id2=${id2} error=$(tr '\n' ' ' < "$error_file")"
    fi
    rm -f "$error_file"
}

start_watcher_process() {
    local watcher_type="$1"
    local watcher_script="$SCRIPT_DIR/watchers/${watcher_type}_watcher.sh"
    local pid_file="$STATE_DIR/${watcher_type}_watcher.pid"
    local lock_file="$STATE_DIR/${watcher_type}_watcher.lock"
    local marker
    local legacy_command
    local child_command

    marker=$(watcher_process_marker "$watcher_type")
    legacy_command=$(legacy_watcher_command "$watcher_type")

    if ! is_watcher_configured "$watcher_type"; then
        echo "Warning: ${watcher_type} webhook not configured, skipping." >&2
        return 1
    fi

    if [ ! -f "$watcher_script" ]; then
        echo "Error: watcher script not found: $watcher_script" >&2
        return 1
    fi

    # shellcheck disable=SC1090
    source "$watcher_script"

    if ! "${watcher_type}_watcher_init"; then
        echo "Warning: ${watcher_type} watcher init failed, skipping." >&2
        return 1
    fi

    if is_watcher_running "$pid_file" "$marker" "$legacy_command"; then
        local pid
        pid=$(read_pid_file "$pid_file")
        if grep -Fq "${watcher_type}_watcher ready pid=$pid " "$RUNTIME_LOG"; then
            echo "${watcher_type} watcher is already running (pid $pid)."
        else
            echo "${watcher_type} watcher is initializing (pid $pid)."
        fi
        return 0
    fi

    exec 9>"$lock_file"
    if ! flock -n 9; then
        local lock_attempts=300
        while [ "$lock_attempts" -gt 0 ]; do
            if flock -n 9; then
                break
            fi
            sleep 0.1
            lock_attempts=$((lock_attempts - 1))
        done
        if [ "$lock_attempts" -eq 0 ]; then
            echo "Error: ${watcher_type} watcher is already starting." >&2
            return 1
        fi
    fi

    # 导出必要的环境变量和函数
    export STATE_DIR RUNTIME_LOG ERROR_LOG_FILE
    export CODEX_FEISHU_WEBHOOK CODEX_FEISHU_KEYWORD
    export CODEX_SESSIONS_DIR
    export CLAUDE_FEISHU_WEBHOOK CLAUDE_FEISHU_KEYWORD
    export CLAUDE_PROJECTS_DIR CLAUDE_WATCH_INTERVAL
    export -f notify_callback notify_event_enabled send_feishu_notification json_escape append_log
    export -f notification_queue_fifo notification_queue_pid_file notification_queue_cleanup
    export -f notification_queue_start notification_queue_stop notification_queue_enqueue

    child_command="
            # 重新加载工具函数
            source \"$SCRIPT_DIR/utils/log_utils.sh\"
            source \"$SCRIPT_DIR/utils/process_utils.sh\"
            source \"$SCRIPT_DIR/lib_notify.sh\"
            source \"$SCRIPT_DIR/utils/watcher_status.sh\"

            watcher_status_init \"$watcher_type\" || WATCHER_STATUS_ID=''
            write_pid_file \"$pid_file\" \"\$\$\"
            append_log \"$RUNTIME_LOG\" \"${watcher_type}_watcher started pid=\$\$\"
            notification_queue_start \"$watcher_type\" \"$RUNTIME_LOG\" \"$ERROR_LOG_FILE\"
            trap '
                exit_status=\$?
                if [ \"\$exit_status\" -ne 0 ]; then
                    append_log \"$RUNTIME_LOG\" \"${watcher_type}_watcher exited pid=\$\$ status=\$exit_status\"
                fi
                notification_queue_stop \"$watcher_type\"
                remove_pid_file_for_pid \"$pid_file\" \"\$\$\"
            ' EXIT

            source \"$watcher_script\"
            ${watcher_type}_watcher_run notify_callback \"$RUNTIME_LOG\"
        "

    if command -v setsid >/dev/null 2>&1; then
        nohup setsid bash -c "$child_command" "$marker" </dev/null >>"$RUNTIME_LOG" 2>&1 &
    else
        nohup bash -c "$child_command" "$marker" </dev/null >>"$RUNTIME_LOG" 2>&1 &
    fi

    local attempts=60
    while [ "$attempts" -gt 0 ]; do
        local pid
        pid=$(read_pid_file "$pid_file")
        if [ -n "$pid" ] && pid_is_alive "$pid"; then
            if grep -Fq "${watcher_type}_watcher ready pid=$pid " "$RUNTIME_LOG"; then
                echo "${watcher_type} watcher started (pid ${pid:-unknown})."
                return 0
            elif grep -Fq "${watcher_type}_watcher snapshot captured pid=$pid " "$RUNTIME_LOG"; then
                echo "${watcher_type} watcher started and is initializing (pid ${pid})."
                return 0
            fi
        fi
        if [ -n "$pid" ] && ! pid_is_alive "$pid"; then
            break
        fi
        sleep 0.1
        attempts=$((attempts - 1))
    done

    pid=$(read_pid_file "$pid_file")
    if [ -n "$pid" ] && watcher_process_matches "$pid" "$marker" "$legacy_command"; then
        echo "${watcher_type} watcher process launched (pid $pid). Startup snapshot pending. Check $RUNTIME_LOG."
        return 0
    fi

    echo "${watcher_type} watcher failed to start. Check $RUNTIME_LOG." >&2
    return 1
}

stop_watcher_process() {
    local watcher_type="$1"
    local pid_file="$STATE_DIR/${watcher_type}_watcher.pid"
    local pid
    local pids
    local stopped=0
    local marker
    local legacy_command

    marker=$(watcher_process_marker "$watcher_type")
    legacy_command=$(legacy_watcher_command "$watcher_type")

    pid=$(read_pid_file "$pid_file")
    if terminate_pid "$pid" "$marker" "$legacy_command"; then
        stopped=1
    fi

    pids=$(list_running_pids "$marker" "$legacy_command" || true)
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        if terminate_pid "$pid" "$marker" "$legacy_command"; then
            stopped=1
        fi
    done <<< "$pids"

    pid=$(read_pid_file "$pid_file")
    if ! watcher_process_matches "$pid" "$marker" "$legacy_command"; then
        rm -f -- "$pid_file"
    fi

    local lock_attempts=40
    while [ "$lock_attempts" -gt 0 ]; do
        if (exec 8>"$STATE_DIR/${watcher_type}_watcher.lock"; flock -n 8); then
            break
        fi
        sleep 0.05
        lock_attempts=$((lock_attempts - 1))
    done

    if [ "$stopped" -eq 1 ]; then
        echo "${watcher_type} watcher stopped."
    else
        echo "${watcher_type} watcher is not running."
    fi
}

watcher_display_name() {
    case "$1" in
        codex)
            printf 'Codex\n'
            ;;
        claude)
            printf 'Claude\n'
            ;;
        *)
            printf '%s\n' "$1"
            ;;
    esac
}

status_watcher_process() {
    local watcher_type="$1"
    local pid_file="$STATE_DIR/${watcher_type}_watcher.pid"
    local watcher_script="$SCRIPT_DIR/watchers/${watcher_type}_watcher.sh"
    local installed_version=""
    local compatibility_status=""
    local event_status=""
    local source_name="unknown"
    local source_var
    local display_name
    local marker
    local legacy_command
    local pid=""
    local details="${AI_ASSISTANT_NOTIFY_STATUS_DETAILS:-false}"

    marker=$(watcher_process_marker "$watcher_type")
    legacy_command=$(legacy_watcher_command "$watcher_type")

    if is_watcher_running "$pid_file" "$marker" "$legacy_command"; then
        pid=$(read_pid_file "$pid_file")
        if grep -Fq "${watcher_type}_watcher ready pid=$pid " "$RUNTIME_LOG"; then
            echo "${watcher_type} watcher is running (pid ${pid:-unknown})."
        else
            echo "${watcher_type} watcher is initializing (pid ${pid:-unknown})."
        fi
        if [ -n "$pid" ] && [ -r "/proc/$pid/stat" ]; then
            echo "Uptime: $(ps -o etime= -p "$pid" 2>/dev/null | sed 's/^ *//' || printf 'unknown')"
        fi
    else
        echo "${watcher_type} watcher is not running."
    fi

    if [ -f "$watcher_script" ]; then
        # shellcheck disable=SC1090
        source "$watcher_script"
        installed_version=$("${watcher_type}_installed_version_detect" 2>/dev/null || true)
        if "${watcher_type}_watcher_init" >/dev/null 2>&1; then
            source_var="$(printf '%s' "$watcher_type" | tr '[:lower:]' '[:upper:]')_WATCH_SOURCE"
            source_name="${!source_var:-unknown}"
        fi
        compatibility_status=$("${watcher_type}_compatibility_status" "$installed_version" 2>/dev/null || true)
        case "$compatibility_status" in
            ok) event_status="verified" ;;
            'event format observed') event_status="recognized" ;;
            'recheck needed') event_status="unconfirmed" ;;
            *) event_status="unavailable" ;;
        esac
        display_name=$(watcher_display_name "$watcher_type")
        echo "${display_name}: ${installed_version:-unknown} ($source_name)"
        echo "Core events: $event_status"
    fi

    case "${details,,}" in
        true|yes|on|1) watcher_status_show_details "$watcher_type" "$pid" ;;
    esac
}

normalize_watcher_type() {
    local watcher_type="${1:-all}"
    local value_source="${2:-watcher type}"
    local remaining item supported found
    local -a watchers=()

    # Trim around the whole value and each comma-delimited name. Splitting by
    # hand preserves empty trailing entries so typos cannot select extra tools.
    remaining="${watcher_type#"${watcher_type%%[![:space:]]*}"}"
    remaining="${remaining%"${remaining##*[![:space:]]}"}"
    if [ -z "$remaining" ] || [ "$remaining" = all ]; then
        printf 'all\n'
        return 0
    fi

    while :; do
        item="${remaining%%,*}"
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        found=0
        for supported in "${SUPPORTED_WATCHERS[@]}"; do
            if [ "$item" = "$supported" ]; then
                found=1
                break
            fi
        done
        if [ "$found" -eq 0 ]; then
            echo "Error: unsupported $value_source entry '${item:-<empty>}' (expected a comma-separated list of ${SUPPORTED_WATCHERS[*]}, or all alone)." >&2
            return 1
        fi
        # Deduplicate without changing the requested startup order.
        found=0
        for supported in "${watchers[@]}"; do
            if [ "$item" = "$supported" ]; then found=1; break; fi
        done
        if [ "$found" -eq 0 ]; then watchers+=("$item"); fi
        [[ "$remaining" == *,* ]] || break
        remaining="${remaining#*,}"
    done
    local IFS=,
    printf '%s\n' "${watchers[*]}"
}

resolve_watcher_type() {
    if [ -n "${1:-}" ]; then
        normalize_watcher_type "$1"
    else
        normalize_watcher_type "${AI_ASSISTANT_NOTIFY_WATCHER_TYPE:-all}" AI_ASSISTANT_NOTIFY_WATCHER_TYPE
    fi
}

run_command() {
    local watcher_type
    local watcher
    local start_failed=0
    local pid_file
    local marker
    local legacy_command
    local pid

    watcher_type=$(resolve_watcher_type "${1:-}") || return 1

    collect_watcher_targets "$watcher_type" || return 1

    RUN_STARTED_WATCHERS=()
    RUN_CLEANUP_DONE=0
    trap 'run_signal_handler INT' INT
    trap 'run_signal_handler TERM' TERM
    trap 'run_cleanup_started_watchers' EXIT

    for watcher in "${SELECTED_WATCHERS[@]}"; do
        pid_file="$STATE_DIR/${watcher}_watcher.pid"
        marker=$(watcher_process_marker "$watcher")
        legacy_command=$(legacy_watcher_command "$watcher")
        if ! is_watcher_running "$pid_file" "$marker" "$legacy_command"; then
            # Record the ownership before the startup call. A signal can be
            # delivered while start_watcher_process is waiting for readiness,
            # before the normal success path gets a chance to record its PID.
            RUN_STARTED_WATCHERS+=("$watcher:")
        fi

        if ! start_watcher_process "$watcher"; then
            start_failed=1
        fi

        # start_watcher_process deliberately keeps the startup lock until its
        # child has been verified. The child inherited that descriptor, so the
        # foreground coordinator must release its copy before starting another
        # watcher or waiting for shutdown.
        exec 9>&-
    done

    if [ "$start_failed" -ne 0 ]; then
        run_cleanup_started_watchers
        return 1
    fi

    local running
    while :; do
        running=0
        for entry in "${RUN_STARTED_WATCHERS[@]:-}"; do
            [ -n "$entry" ] || continue
            pid=${entry#*:}
            if [ -z "$pid" ]; then
                watcher=${entry%%:*}
                pid=$(read_pid_file "$STATE_DIR/${watcher}_watcher.pid")
            fi
            if pid_is_alive "$pid"; then
                running=1
                break
            fi
        done
        [ "$running" -eq 1 ] || break
        sleep 0.2
    done
}

run_cleanup_started_watchers() {
    local entry
    local watcher
    local pid
    local marker
    local legacy_command

    [ "${RUN_CLEANUP_DONE:-0}" -eq 0 ] || return 0
    RUN_CLEANUP_DONE=1

    for entry in "${RUN_STARTED_WATCHERS[@]:-}"; do
        [ -n "$entry" ] || continue
        watcher=${entry%%:*}
        pid=${entry#*:}
        if [ -z "$pid" ]; then
            pid=$(read_pid_file "$STATE_DIR/${watcher}_watcher.pid")
        fi
        marker=$(watcher_process_marker "$watcher")
        legacy_command=$(legacy_watcher_command "$watcher")
        terminate_pid "$pid" "$marker" "$legacy_command" || true
        remove_pid_file_for_pid "$STATE_DIR/${watcher}_watcher.pid" "$pid"
        local lock_attempts=40
        while [ "$lock_attempts" -gt 0 ]; do
            if (exec 8>"$STATE_DIR/${watcher}_watcher.lock"; flock -n 8); then
                break
            fi
            sleep 0.05
            lock_attempts=$((lock_attempts - 1))
        done
    done
}

run_signal_handler() {
    local signal_name="$1"
    local exit_code=143

    [ "$signal_name" = "INT" ] && exit_code=130
    run_cleanup_started_watchers
    trap - INT TERM EXIT
    exit "$exit_code"
}

start_command() {
    local watcher_type

    watcher_type=$(resolve_watcher_type "${1:-}") || return 1
    collect_watcher_targets "$watcher_type" || return 1
    start_selected_watchers
}

start_selected_watchers() {
    local watcher
    local start_failed=0

    for watcher in "${SELECTED_WATCHERS[@]}"; do
        if ! start_watcher_process "$watcher"; then
            start_failed=1
        fi
    done

    return "$start_failed"
}

stop_command() {
    local watcher_type
    local watcher
    local -a targets=()

    watcher_type=$(resolve_watcher_type "${1:-}") || return 1

    if [ "$watcher_type" = "all" ]; then
        targets=("${SUPPORTED_WATCHERS[@]}")
    else
        IFS=, read -r -a targets <<< "$watcher_type"
    fi
    for watcher in "${targets[@]}"; do
        stop_watcher_process "$watcher"
    done
}

status_command() {
    local watcher_type
    local watcher
    local first=1
    local -a targets=()

    watcher_type=$(resolve_watcher_type "${1:-}") || return 1

    echo "Runtime log: $RUNTIME_LOG"
    echo "Error log: $ERROR_LOG_FILE"
    if [ -n "${AI_ASSISTANT_NOTIFY_ENV_FILE:-}" ]; then
        echo "Config files: $AI_ASSISTANT_NOTIFY_ENV_FILE"
    else
        echo "Config files: not loaded"
    fi
    echo ""

    if [ "$watcher_type" = "all" ]; then
        targets=("${SUPPORTED_WATCHERS[@]}")
    else
        IFS=, read -r -a targets <<< "$watcher_type"
    fi
    for watcher in "${targets[@]}"; do
        if [ "$first" -eq 0 ]; then echo ""; fi
        first=0
        if is_watcher_configured "$watcher"; then
            status_watcher_process "$watcher"
        else
            echo "${watcher} watcher: not configured"
        fi
    done
}

restart_command() {
    local watcher_type

    watcher_type=$(resolve_watcher_type "${1:-}") || return 1
    collect_watcher_targets "$watcher_type" || return 1
    stop_command "$watcher_type" || return 1
    start_selected_watchers
}

doctor_command() {
    local failed=0
    local dependency
    local watcher
    local watcher_script

    for dependency in bash curl flock jq; do
        if command -v "$dependency" >/dev/null 2>&1; then
            printf 'dependency %s: ok\n' "$dependency"
        else
            printf 'dependency %s: missing\n' "$dependency"
            failed=1
        fi
    done
    if [ -f "$ENV_FILE" ]; then
        printf 'config: %s\n' "$ENV_FILE"
    else
        printf 'config: missing (%s)\n' "$ENV_FILE"
        failed=1
    fi
    for watcher in "${SUPPORTED_WATCHERS[@]}"; do
        watcher_script="$SCRIPT_DIR/watchers/${watcher}_watcher.sh"
        if [ -f "$watcher_script" ]; then
            printf '%s watcher script: ok\n' "$watcher"
        else
            printf '%s watcher script: missing\n' "$watcher"
            failed=1
        fi
        if is_watcher_configured "$watcher" && [ -f "$watcher_script" ]; then
            if (source "$watcher_script"; "${watcher}_watcher_init" >/dev/null 2>&1); then
                printf '%s data source: ok\n' "$watcher"
            else
                printf '%s data source: unavailable\n' "$watcher"
                failed=1
            fi
        else
            printf '%s webhook: not configured\n' "$watcher"
        fi
    done
    return "$failed"
}

test_notify() {
    local watcher
    local message
    local failed=0
    local configured=()

    while IFS= read -r watcher; do
        [ -n "$watcher" ] || continue
        configured+=("$watcher")
    done < <(get_configured_watchers)

    if [ "${#configured[@]}" -eq 0 ]; then
        echo "Error: no watcher is configured in .env" >&2
        exit 1
    fi

    for watcher in "${configured[@]}"; do
        case "$watcher" in
            codex)
                message="Codex 飞书通知链路测试。"
                ;;
            claude)
                message="Claude 飞书通知链路测试。"
                ;;
            *)
                message="${watcher} 飞书通知链路测试。"
                ;;
        esac

        echo "Testing ${watcher} notification..."
        if send_feishu_notification "$watcher" "$message"; then
            echo "✓ ${watcher} notification sent successfully."
        else
            echo "✗ ${watcher} notification failed." >&2
            failed=1
        fi
    done

    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
}

COMMAND="${1:-}"
WATCHER_TYPE="${2:-}"

case "$COMMAND" in
    run)
        load_config
        run_command "$WATCHER_TYPE"
        ;;
    start)
        load_config
        start_command "$WATCHER_TYPE"
        ;;
    stop)
        if [ -z "$WATCHER_TYPE" ] && [ -f "$ENV_FILE" ]; then
            load_config
        fi
        stop_command "$WATCHER_TYPE"
        ;;
    status)
        load_config
        status_command "$WATCHER_TYPE"
        ;;
    restart)
        load_config
        restart_command "$WATCHER_TYPE"
        ;;
    doctor)
        load_config || true
        doctor_command
        ;;
    test-notify)
        load_config
        test_notify
        ;;
    *)
        usage
        exit 1
        ;;
esac
