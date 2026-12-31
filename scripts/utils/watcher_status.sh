#!/usr/bin/env bash

watcher_status_identity() {
    local pid="$1" stat_line
    local -a fields
    # /proc stat starts with a parenthesized process name. Start time is field
    # 22, counted from field 3 after removing that name.
    IFS= read -r stat_line 2>/dev/null < "/proc/$pid/stat" || return 1
    read -r -a fields <<< "${stat_line##*) }"
    [ -n "${fields[19]:-}" ] || return 1
    printf '%s:%s\n' "$pid" "${fields[19]}"
}

watcher_status_write() {
    local path="$1" data="$2" temp
    temp=$(mktemp "$path.XXXXXX") || return 1
    if ! printf '%s\n' "$data" > "$temp" || ! mv -f -- "$temp" "$path"; then
        rm -f -- "$temp"
        return 1
    fi
}

watcher_status_init() {
    local watcher="$1"
    WATCHER_STATUS_ID=$(watcher_status_identity "$$") || return 1
    WATCHER_STATUS_COUNTS=""
    (
        local path="$STATE_DIR/$watcher-status-delivery"
        exec 8>"$path.lock" || return 1
        flock -x 8 || return 1
        watcher_status_write "$path" "$WATCHER_STATUS_ID"$'\t-\t0'
    )
}

watcher_status_set_counts() {
    local watcher="$1" sessions="$2" turns="$3" agents="$4" waits="$5"
    local data
    [ -n "${WATCHER_STATUS_ID:-}" ] || return 0
    printf -v data '%s\t%s\t%s\t%s\t%s' "$WATCHER_STATUS_ID" "$sessions" "$turns" "$agents" "$waits"
    if [ "$data" != "$WATCHER_STATUS_COUNTS" ]; then
        if watcher_status_write "$STATE_DIR/$watcher-status-counts" "$data"; then
            WATCHER_STATUS_COUNTS="$data"
        fi
    fi
}

watcher_status_record_event() {
    local watcher="$1" event="$2" now
    [ -n "${WATCHER_STATUS_ID:-}" ] || return 0
    printf -v now '%(%F %T)T' -1
    watcher_status_write "$STATE_DIR/$watcher-status-event" "$WATCHER_STATUS_ID"$'\t'"$now $event"
}

watcher_status_record_delivery() (
    local watcher="$1" result="$2"
    local path="$STATE_DIR/$watcher-status-delivery" id last_success failures
    [ -n "${WATCHER_STATUS_ID:-}" ] || return 0
    # Queued sends and synchronous fallback sends can finish concurrently.
    exec 8>"$path.lock" || return 1
    flock -x 8 || return 1
    IFS=$'\t' read -r id last_success failures 2>/dev/null < "$path" || return 1
    [ "$id" = "$WATCHER_STATUS_ID" ] || return 0
    if [ "$result" = success ]; then
        printf -v last_success '%(%F %T)T' -1
    else
        failures=$((failures + 1))
    fi
    watcher_status_write "$path" "$id"$'\t'"$last_success"$'\t'"$failures"
)

watcher_status_show_details() {
    local watcher="$1" pid="$2" identity="" id
    local sessions="-" turns="-" agents="-" waits="-" event="-" last_success="-" failures="-"
    local saved_sessions saved_turns saved_agents saved_waits saved_event saved_success saved_failures

    if [ -n "$pid" ] && identity=$(watcher_status_identity "$pid"); then
        if IFS=$'\t' read -r id saved_sessions saved_turns saved_agents saved_waits \
            2>/dev/null < "$STATE_DIR/$watcher-status-counts" && [ "$id" = "$identity" ]; then
            sessions="$saved_sessions" turns="$saved_turns" agents="$saved_agents" waits="$saved_waits"
        fi
        if IFS=$'\t' read -r id saved_event 2>/dev/null < "$STATE_DIR/$watcher-status-event" &&
            [ "$id" = "$identity" ]; then
            event="$saved_event"
        fi
        if IFS=$'\t' read -r id saved_success saved_failures 2>/dev/null < "$STATE_DIR/$watcher-status-delivery" &&
            [ "$id" = "$identity" ]; then
            last_success="$saved_success" failures="$saved_failures"
        fi
    fi

    local value
    for value in sessions turns agents waits event last_success failures; do
        if [ "${!value}" = "-" ]; then
            printf -v "$value" '%s' '—'
        fi
    done
    printf 'Sessions: %s\nActive turns: %s\nPending agents: %s\nPending waits: %s\n' \
        "$sessions" "$turns" "$agents" "$waits"
    printf 'Last event: %s\nLast success: %s\nSend failures: %s\n' "$event" "$last_success" "$failures"
}
