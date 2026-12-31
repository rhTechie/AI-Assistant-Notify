#!/usr/bin/env bash

# Asynchronous notification delivery for watcher processes.

notification_queue_fifo() {
    printf '%s/%s-notify.fifo' "$STATE_DIR" "$1"
}

notification_queue_pid_file() {
    printf '%s/%s-notify.pid' "$STATE_DIR" "$1"
}

notification_queue_cleanup() {
    local watcher_type="$1"
    local fifo
    local pid_file

    fifo=$(notification_queue_fifo "$watcher_type")
    pid_file=$(notification_queue_pid_file "$watcher_type")
    rm -f -- "$fifo" "$pid_file"
}

notification_queue_start() {
    local watcher_type="$1"
    local runtime_log="$2"
    local error_log="$3"
    local fifo
    local pid_file
    local existing_pid

    fifo=$(notification_queue_fifo "$watcher_type")
    pid_file=$(notification_queue_pid_file "$watcher_type")
    existing_pid=$(cat "$pid_file" 2>/dev/null || true)
    if [ -n "$existing_pid" ] && pid_is_alive "$existing_pid"; then
        return 0
    fi

    rm -f -- "$fifo" "$pid_file"
    mkfifo -m 600 -- "$fifo"

    (
        exec 7<>"$fifo"
        trap 'exec 7>&-; rm -f -- "$fifo" "$pid_file"' EXIT
        while IFS=$'\t' read -r event_type message id1 id2 queued_at; do
            [ -n "$event_type" ] || continue
            local_error_file=$(mktemp "${TMPDIR:-/tmp}/ai-assistant-notify-queue-error.XXXXXX")
            if [ -n "${NOTIFY_QUEUE_MAX_AGE_SECONDS:-}" ] && \
                [[ "${NOTIFY_QUEUE_MAX_AGE_SECONDS}" =~ ^[0-9]+$ ]] && \
                [ "$queued_at" -gt 0 ] && \
                [ $(( $(date +%s) - queued_at )) -gt "$NOTIFY_QUEUE_MAX_AGE_SECONDS" ]; then
                append_log "$runtime_log" "notification dropped watcher=$watcher_type type=$event_type reason=queue_age"
                rm -f -- "$local_error_file"
                continue
            fi
            if send_feishu_notification "$watcher_type" "$message" >/dev/null 2>"$local_error_file"; then
                if [ -n "${WATCHER_STATUS_ID:-}" ]; then
                    watcher_status_record_delivery "$watcher_type" success || true
                fi
                append_log "$runtime_log" "notification sent watcher=${watcher_type} type=${event_type} id1=${id1:-unknown} id2=${id2:-unknown}"
            else
                if [ -n "${WATCHER_STATUS_ID:-}" ]; then
                    watcher_status_record_delivery "$watcher_type" failure || true
                fi
                append_log "$error_log" "notify failed watcher=${watcher_type} type=${event_type} id1=${id1:-unknown} id2=${id2:-unknown} error=$(tr '\n' ' ' < "$local_error_file")"
            fi
            rm -f -- "$local_error_file"
        done <&7
    ) &
    printf '%s\n' "$!" > "$pid_file"
}

notification_queue_enqueue() {
    local watcher_type="$1"
    local event_type="$2"
    local message="$3"
    local id1="${4:-unknown}"
    local id2="${5:-unknown}"
    local fifo

    fifo=$(notification_queue_fifo "$watcher_type")
    [ -p "$fifo" ] || return 1
    case "$event_type$watcher_type$message$id1$id2" in
        *$'\t'*) return 1 ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$event_type" "$message" "$id1" "$id2" "$(date +%s)" > "$fifo"
}

notification_queue_stop() {
    local watcher_type="$1"
    local pid_file
    local pid

    pid_file=$(notification_queue_pid_file "$watcher_type")
    pid=$(cat "$pid_file" 2>/dev/null || true)
    if pid_is_safe "$pid" && pid_is_alive "$pid"; then
        kill -TERM -- "$pid" 2>/dev/null || true
        for _ in {1..20}; do
            pid_is_alive "$pid" || break
            sleep 0.05
        done
        if pid_is_alive "$pid"; then
            kill -KILL -- "$pid" 2>/dev/null || true
        fi
    fi
    notification_queue_cleanup "$watcher_type"
}
