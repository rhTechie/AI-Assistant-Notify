#!/usr/bin/env bash

# 日志工具函数

append_log() {
    local log_file="$1"
    local message="$2"
    local max_bytes="${AI_ASSISTANT_NOTIFY_LOG_MAX_BYTES:-10485760}"
    local max_files="${AI_ASSISTANT_NOTIFY_LOG_MAX_FILES:-3}"
    local index

    mkdir -p "$(dirname "$log_file")"
    printf '%s %s\n' "$(date '+%F %T')" "$message" >> "$log_file"

    if ! [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || ! [[ "$max_files" =~ ^[1-9][0-9]*$ ]]; then
        return 0
    fi

    if [ "$(stat -c '%s' "$log_file" 2>/dev/null || printf '0')" -le "$max_bytes" ]; then
        return 0
    fi

    for ((index=max_files; index>=1; index--)); do
        if [ "$index" -eq 1 ]; then
            mv -f -- "$log_file" "${log_file}.1" 2>/dev/null || true
        elif [ -f "${log_file}.$((index - 1))" ]; then
            mv -f -- "${log_file}.$((index - 1))" "${log_file}.${index}" 2>/dev/null || true
        fi
    done
}

extract_with_sed() {
    local line="$1"
    local expr="$2"

    printf '%s\n' "$line" | sed -n "$expr"
}
