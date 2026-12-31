#!/usr/bin/env bash

set -euo pipefail

WATCHER_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/log_utils.sh"
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/jsonl_file_utils.sh"
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/watcher_status.sh"

CODEX_SESSIONS_DIR="${CODEX_SESSIONS_DIR:-$HOME/.codex/sessions}"
CODEX_VERSION_FILE="${CODEX_VERSION_FILE:-$HOME/.codex/version.json}"
CODEX_CLI_PACKAGE_FILE="${CODEX_CLI_PACKAGE_FILE:-$HOME/.nvm/versions/node/v24.1.0/lib/node_modules/@openai/codex/package.json}"
CODEX_WATCH_SOURCE="rollout_jsonl"
CODEX_WATCHER_VERIFIED_MAX_VERSION="${CODEX_WATCHER_VERIFIED_MAX_VERSION:-0.158.0}"
CODEX_TERMINAL_DEDUP_LIMIT="${CODEX_TERMINAL_DEDUP_LIMIT:-4096}"

is_valid_map_key() {
    local key="${1:-}"
    [ -n "$key" ] && [[ "$key" =~ ^[A-Za-z0-9_.:-]+$ ]]
}

project_name_from_cwd() {
    local cwd="$1"
    [ -n "$cwd" ] && basename -- "$cwd" || printf 'unknown'
}

codex_rollout_stats() {
    find "$1" -type f -name 'rollout-*.jsonl' -print0 2>/dev/null |
        sort -z | xargs -0 -r stat --printf '%n\0%s:%d:%i:%y:%z\0' -- 2>/dev/null
}

build_turn_message() {
    local event_type="$1" cwd="$2" context="$3" message
    case "$event_type" in
        turn_complete) message="Codex 当前这一问已经回答结束，可以继续下一轮提问。" ;;
        turn_interrupted) message="Codex 当前这一问已被中断。" ;;
        turn_failed) message="Codex 当前这一问执行失败，请查看终端中的错误信息。" ;;
        question_requested) message="Codex 向你提出了问题，请返回会话回答。" ;;
        *) message="Codex 状态发生变化。" ;;
    esac
    [ -n "$cwd" ] && message="${message} 项目：$(project_name_from_cwd "$cwd")。"
    [ -n "$context" ] && message="${message} 最近工具：${context}。"
    printf '%s' "$message"
}

emit_turn_interrupted() {
    local notify_callback="$1" thread_id="$2" turn_id="$3" cwd="$4" context="$5"
    "$notify_callback" codex turn_interrupted "$(build_turn_message turn_interrupted "$cwd" "$context")" "$thread_id" "$turn_id"
}

emit_turn_complete() {
    local notify_callback="$1" thread_id="$2" turn_id="$3" cwd="$4" context="$5"
    "$notify_callback" codex turn_complete "$(build_turn_message turn_complete "$cwd" "$context")" "$thread_id" "$turn_id"
}

emit_turn_failed() {
    local notify_callback="$1" thread_id="$2" turn_id="$3" cwd="$4" context="$5"
    "$notify_callback" codex turn_failed "$(build_turn_message turn_failed "$cwd" "$context")" "$thread_id" "$turn_id"
}

emit_question_requested() {
    local notify_callback="$1" thread_id="$2" call_id="$3" cwd="$4"
    "$notify_callback" codex question_requested "$(build_turn_message question_requested "$cwd" "")" "$thread_id" "$call_id"
}

rollout_session_id_from_file() {
    local file_name session_id
    file_name=$(basename -- "$1")
    session_id=$(sed -E 's/^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-([0-9a-f-]+)\.jsonl$/\1/' <<<"$file_name")
    [ "$session_id" != "$file_name" ] && printf '%s' "$session_id"
}

# Project each JSONL record independently. Unknown and malformed records can
# occur in the same stream as valid events and must not stop the watcher.
codex_project_rollout_records() {
    jq -Rr '
        fromjson?
        | select(type == "object" and (.payload | type) == "object")
        | .payload as $p
        | select(
            .type == "session_meta"
            or (.type == "event_msg" and
                ($p.type == "task_started" or $p.type == "task_complete"
                 or $p.type == "task_failed" or $p.type == "turn_aborted"))
            or (.type == "response_item" and
                ($p.type == "function_call" or $p.type == "custom_tool_call")
                and ($p.name == "request_user_input" or $p.name == "request_user_input_async"
                     or $p.name == "exec_command" or $p.name == "apply_patch"))
        )
        | [ .type, $p.type, ($p.id // $p.session_id), $p.cwd, $p.turn_id,
            $p.name, $p.call_id,
            (($p.source.subagent? // null) != null or $p.thread_source == "subagent"),
            $p.workdir ]
        | map(if type == "boolean" then tostring
              elif type == "string" then gsub("[\u0000-\u001f\u007f]"; " ")
              else "" end)
        | join("\u001f")
    '
}

codex_installed_version_detect() {
    local version
    if command -v codex >/dev/null 2>&1; then
        version=$(codex --version 2>/dev/null | sed -n 's/^codex-cli[[:space:]]\+\([^[:space:]]\+\)$/\1/p')
        [ -n "$version" ] && { printf '%s' "$version"; return 0; }
    fi
    if [ -f "$CODEX_CLI_PACKAGE_FILE" ]; then
        version=$(sed -n '1,40p' "$CODEX_CLI_PACKAGE_FILE" 2>/dev/null | sed -n 's/.*"version":[[:space:]]*"\([^"]*\)".*/\1/p')
        [ -n "$version" ] && { printf '%s' "$version"; return 0; }
    fi
    return 1
}

codex_latest_version_detect() {
    local version
    if [ -f "$CODEX_VERSION_FILE" ]; then
        version=$(sed -n '1p' "$CODEX_VERSION_FILE" 2>/dev/null | sed -n 's/.*"latest_version":"\([^"]*\)".*/\1/p')
        [ -n "$version" ] && { printf '%s' "$version"; return 0; }
    fi
    return 1
}

version_to_sort_key() {
    awk -F. '{ printf "%09d%09d%09d\n", ($1==""?0:$1), ($2==""?0:$2), ($3==""?0:$3) }' <<<"$1"
}

version_gt() {
    [ "$(version_to_sort_key "$1")" \> "$(version_to_sort_key "$2")" ]
}

codex_rollout_event_format_observed() {
    local installed_version="$1" file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        if ! jq -e -R --arg version "$installed_version" '
            fromjson? | select(.type == "session_meta" and (.payload.cli_version // "") == $version)
            | select((.payload.thread_source // "") != "subagent")
            | select((.payload.source.subagent? // null) == null)
        ' < <(head -n 1 -- "$file") >/dev/null 2>&1; then
            continue
        fi
        if jq -e -R '
            fromjson? | select(type == "object" and .type == "event_msg" and (.payload | type) == "object")
            | select(.payload.type == "task_started" or .payload.type == "task_complete" or .payload.type == "task_failed" or .payload.type == "turn_aborted")
            | .payload.turn_id as $id | select(($id|type)=="string" and ($id|length)>0)
        ' "$file" 2>/dev/null | jq -s -e '
            reduce .[].payload as $event ({started: {}, matched: false};
                if $event.type == "task_started" then .started[$event.turn_id] = true
                elif .started[$event.turn_id] then .matched = true
                else . end)
            | .matched
        ' >/dev/null 2>&1; then
            return 0
        fi
    done < <(find "$CODEX_SESSIONS_DIR" -type f -name 'rollout-*.jsonl' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 50 | sed 's/^[^ ]* //')
    return 1
}

codex_compatibility_status() {
    local installed_version="$1"
    [ -n "$installed_version" ] || { printf 'unknown'; return; }
    if ! version_gt "$installed_version" "$CODEX_WATCHER_VERIFIED_MAX_VERSION"; then
        printf 'ok'; return
    fi
    command -v jq >/dev/null 2>&1 || { printf 'unknown'; return; }
    [ -d "$CODEX_SESSIONS_DIR" ] || { printf 'unknown'; return; }
    if codex_rollout_event_format_observed "$installed_version"; then printf 'event format observed'; else printf 'recheck needed'; fi
}

codex_watcher_init() {
    if [ ! -d "$CODEX_SESSIONS_DIR" ]; then
        echo "Warning: no Codex rollout session directory found: $CODEX_SESSIONS_DIR" >&2
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo "Warning: jq is required by the Codex watcher." >&2
        return 1
    fi
}

watch_rollout_jsonl() {
    local notify_callback="$1" runtime_log="$2" sessions_dir="$3"
    declare -A rollout_offset_by_file=() rollout_signature_by_file=() rollout_fingerprint_by_file=()
    declare -A rollout_startup_size_by_file=() rollout_session_by_file=() rollout_ignored_by_file=()
    declare -A session_cwd_by_id=() active_turn_by_session=() turn_context_by_id=() turn_cwd_by_id=()
    declare -A terminal_state_by_turn=() notified_question_by_call=()
    local -a terminal_order=()
    local terminal_cursor=0
    local terminal_limit="$CODEX_TERMINAL_DEDUP_LIMIT"
    if ! [[ "$terminal_limit" =~ ^[1-9][0-9]{0,5}$ ]]; then
        terminal_limit=4096
    fi

    remember_terminal() {
        local turn_id="$1" state="$2" old
        old="${terminal_order[$terminal_cursor]:-}"
        if [ -n "$old" ]; then
            unset "terminal_state_by_turn[$old]"
        fi
        terminal_state_by_turn["$turn_id"]="$state"
        terminal_order[$terminal_cursor]="$turn_id"
        terminal_cursor=$(( (terminal_cursor + 1) % terminal_limit ))
    }

    clear_file_state() {
        local file="$1" session turn
        session="${rollout_session_by_file[$file]:-}"
        if [ -n "$session" ]; then
            turn="${active_turn_by_session[$session]:-}"
            unset "session_cwd_by_id[$session]" "active_turn_by_session[$session]"
            [ -n "$turn" ] && unset "turn_context_by_id[$turn]" "turn_cwd_by_id[$turn]"
        fi
        unset "rollout_session_by_file[$file]" "rollout_ignored_by_file[$file]"
        unset "rollout_offset_by_file[$file]" "rollout_startup_size_by_file[$file]"
        unset "rollout_signature_by_file[$file]" "rollout_fingerprint_by_file[$file]"
    }

    process_rollout_record() {
        local file="$1" projected="$2" replay="$3"
        local record_type payload_type event_id cwd turn_id tool_name call_id is_subagent workdir session_id active terminal
        IFS=$'\x1f' read -r record_type payload_type event_id cwd turn_id tool_name call_id is_subagent workdir <<< "$projected"
        session_id="${rollout_session_by_file[$file]:-}"

        if [ "$record_type" = session_meta ]; then
            if [ "$is_subagent" = true ]; then
                rollout_ignored_by_file["$file"]=1
                return 0
            fi
            if is_valid_map_key "$event_id"; then
                rollout_session_by_file["$file"]="$event_id"
                session_cwd_by_id["$event_id"]="$cwd"
            fi
            return 0
        fi
        [ "${rollout_ignored_by_file[$file]:-0}" = 1 ] && return 0
        is_valid_map_key "$session_id" || return 0

        case "$payload_type" in
            task_started)
                is_valid_map_key "$turn_id" || return 0
                [ -z "${terminal_state_by_turn[$turn_id]:-}" ] || return 0
                active_turn_by_session["$session_id"]="$turn_id"
                unset "turn_context_by_id[$turn_id]" "turn_cwd_by_id[$turn_id]"
                [ -n "${session_cwd_by_id[$session_id]:-}" ] && turn_cwd_by_id["$turn_id"]="${session_cwd_by_id[$session_id]}"
                ;;
            function_call|custom_tool_call)
                if [ "$tool_name" = request_user_input ] || [ "$tool_name" = request_user_input_async ]; then
                    if is_valid_map_key "$call_id" && [ -z "${notified_question_by_call[$call_id]:-}" ]; then
                        notified_question_by_call["$call_id"]=1
                        [ "$replay" = 0 ] && emit_question_requested "$notify_callback" "$session_id" "$call_id" "${session_cwd_by_id[$session_id]:-}"
                    fi
                    return 0
                fi
                active="${active_turn_by_session[$session_id]:-}"
                is_valid_map_key "$active" || return 0
                [ "$tool_name" = exec_command ] && turn_context_by_id["$active"]=exec_command
                [ "$tool_name" = apply_patch ] && turn_context_by_id["$active"]=apply_patch
                [ -n "$workdir" ] && turn_cwd_by_id["$active"]="$workdir"
                ;;
            turn_aborted)
                is_valid_map_key "$turn_id" || return 0
                terminal="${terminal_state_by_turn[$turn_id]:-}"
                if [ -z "$terminal" ]; then
                    remember_terminal "$turn_id" interrupted
                    [ "$replay" = 0 ] && emit_turn_interrupted "$notify_callback" "$session_id" "$turn_id" "${turn_cwd_by_id[$turn_id]:-${session_cwd_by_id[$session_id]:-}}" "${turn_context_by_id[$turn_id]:-}"
                fi
                [ "${active_turn_by_session[$session_id]:-}" = "$turn_id" ] && unset "active_turn_by_session[$session_id]"
                ;;
            task_complete|task_failed)
                is_valid_map_key "$turn_id" || return 0
                terminal="${terminal_state_by_turn[$turn_id]:-}"
                if [ -z "$terminal" ]; then
                    remember_terminal "$turn_id" "$payload_type"
                    if [ "$replay" = 0 ]; then
                        if [ "$payload_type" = task_failed ]; then
                            emit_turn_failed "$notify_callback" "$session_id" "$turn_id" "${turn_cwd_by_id[$turn_id]:-${session_cwd_by_id[$session_id]:-}}" "${turn_context_by_id[$turn_id]:-}"
                        else
                            emit_turn_complete "$notify_callback" "$session_id" "$turn_id" "${turn_cwd_by_id[$turn_id]:-${session_cwd_by_id[$session_id]:-}}" "${turn_context_by_id[$turn_id]:-}"
                        fi
                    fi
                fi
                [ "${active_turn_by_session[$session_id]:-}" = "$turn_id" ] && unset "active_turn_by_session[$session_id]"
                unset "turn_context_by_id[$turn_id]" "turn_cwd_by_id[$turn_id]"
                ;;
        esac
        return 0
    }

    process_rollout_range() {
        local file="$1" from="$2" to="$3" replay="$4" record
        while IFS= read -r record; do
            process_rollout_record "$file" "$record" "$replay"
        done < <(jsonl_read_range "$file" "$from" "$to" | codex_project_rollout_records)
    }

    publish_codex_status() {
        [ -n "${WATCHER_STATUS_ID:-}" ] || return 0
        local sessions="${#rollout_session_by_file[@]}" turns="${#active_turn_by_session[@]}"

        # Startup deliberately leaves historical files unclassified until
        # they change. The number of rollout paths is not a main-session count.
        if (( sessions + ${#rollout_ignored_by_file[@]} < ${#rollout_signature_by_file[@]} && sessions == 0 )); then
            sessions="-"
            turns="-"
        fi
        watcher_status_set_counts codex "$sessions" "$turns" - -
    }

    local -a startup_stats=() files=()
    local file file_signature previous_signature file_size previous_size device inode timestamps identity previous_identity
    local i offset complete_end prefix_fingerprint fingerprint startup_size
    local -A file_signatures=()

    # Capture all offsets before doing per-file work. Anything appended beyond
    # this snapshot is live, even if it arrives before the ready message.
    mapfile -d '' -t startup_stats < <(codex_rollout_stats "$sessions_dir")
    append_log "$runtime_log" "codex_watcher snapshot captured pid=$$ source=rollout_jsonl"
    for ((i=0; i+1<${#startup_stats[@]}; i+=2)); do
        file="${startup_stats[i]}"
        file_signature="${startup_stats[i+1]}"
        file_size="${file_signature%%:*}"
        fingerprint=$(jsonl_prefix_fingerprint "$file" "$file_size" 2>/dev/null) || continue
        rollout_signature_by_file["$file"]="$file_signature"
        rollout_fingerprint_by_file["$file"]="$fingerprint"
        rollout_startup_size_by_file["$file"]="$file_size"
    done
    publish_codex_status
    append_log "$runtime_log" "codex_watcher ready pid=$$ source=rollout_jsonl"

    while true; do
        file_signatures=()
        files=()
        while IFS= read -r -d '' file && IFS= read -r -d '' file_signature; do
            file_signatures["$file"]="$file_signature"
            files+=("$file")
        done < <(codex_rollout_stats "$sessions_dir")

        for file in "${!rollout_signature_by_file[@]}"; do
            if [ ! -f "$file" ]; then
                clear_file_state "$file"
            fi
        done

        for file in "${files[@]}"; do
            file_signature="${file_signatures[$file]}"
            previous_signature="${rollout_signature_by_file[$file]:-}"
            [ "$file_signature" != "$previous_signature" ] || continue
            IFS=: read -r file_size device inode timestamps <<< "$file_signature"
            identity="$device:$inode"

            if [ -z "$previous_signature" ]; then
                append_log "$runtime_log" "codex_watcher discovered rollout file=$file"
            else
                IFS=: read -r previous_size device inode timestamps <<< "$previous_signature"
                previous_identity="$device:$inode"
                prefix_fingerprint=""
                if [ "$identity" = "$previous_identity" ] && (( file_size >= previous_size )); then
                    prefix_fingerprint=$(jsonl_prefix_fingerprint "$file" "$previous_size" 2>/dev/null) || continue
                fi
                if [ "$prefix_fingerprint" != "${rollout_fingerprint_by_file[$file]}" ]; then
                    append_log "$runtime_log" "codex_watcher reset rollout file=$file previous_size=$previous_size file_size=$file_size"
                    clear_file_state "$file"
                elif (( file_size == previous_size )); then
                    # A timestamp change alone does not replay any history.
                    rollout_signature_by_file["$file"]="$file_signature"
                    continue
                fi
            fi

            fingerprint=$(jsonl_prefix_fingerprint "$file" "$file_size" 2>/dev/null) || continue
            offset="${rollout_offset_by_file[$file]:-0}"
            if [ -n "${rollout_startup_size_by_file[$file]+set}" ]; then
                # Restore just this session, and only replay complete records
                # that were already present in the startup snapshot.
                startup_size="${rollout_startup_size_by_file[$file]}"
                offset=$(jsonl_complete_end "$file" 0 "$startup_size" 2>/dev/null) || continue
                if (( offset > 0 )); then
                    process_rollout_range "$file" 0 "$offset" 1
                fi
                rollout_offset_by_file["$file"]="$offset"
                unset "rollout_startup_size_by_file[$file]"
            fi

            complete_end=$(jsonl_complete_end "$file" "$offset" "$file_size" 2>/dev/null) || continue
            if (( complete_end > offset )); then
                process_rollout_range "$file" "$offset" "$complete_end" 0
            fi
            rollout_offset_by_file["$file"]="$complete_end"
            rollout_signature_by_file["$file"]="$file_signature"
            rollout_fingerprint_by_file["$file"]="$fingerprint"
        done
        publish_codex_status
        sleep 1
    done
}

codex_watcher_run() {
    local notify_callback="$1" runtime_log="$2"
    codex_watcher_init || return 1
    append_log "$runtime_log" "codex_watcher started source=rollout_jsonl sessions=$CODEX_SESSIONS_DIR"
    watch_rollout_jsonl "$notify_callback" "$runtime_log" "$CODEX_SESSIONS_DIR"
}
