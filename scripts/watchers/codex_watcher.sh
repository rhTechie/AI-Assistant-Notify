#!/usr/bin/env bash

set -euo pipefail

WATCHER_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/log_utils.sh"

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
            fromjson? | select(.type == "event_msg")
            | select(.payload.type == "task_started" or .payload.type == "task_complete" or .payload.type == "task_failed" or .payload.type == "turn_aborted")
            | .payload.turn_id as $id | select(($id|type)=="string" and ($id|length)>0)
        ' "$file" 2>/dev/null | jq -s -e '
            map(.payload) | {started: [.[] | select(.type=="task_started") | .turn_id], terminal: [.[] | select(.type=="task_complete" or .type=="task_failed" or .type=="turn_aborted") | .turn_id]} | any(.started[]; . as $id | (.terminal | index($id)) != null)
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
    if [ -d "$CODEX_SESSIONS_DIR" ]; then return 0; fi
    echo "Warning: no Codex rollout session directory found: $CODEX_SESSIONS_DIR" >&2
    return 1
}

watch_rollout_jsonl() {
    local notify_callback="$1" runtime_log="$2" sessions_dir="$3"
    declare -A rollout_offset_by_file=() rollout_size_by_file=() rollout_signature_by_file=() rollout_head_by_file=()
    declare -A rollout_session_by_file=() rollout_ignored_by_file=()
    declare -A session_cwd_by_id=() active_turn_by_session=() turn_context_by_id=() turn_cwd_by_id=()
    declare -A terminal_state_by_turn=() notified_question_by_call=()
    local -a terminal_order=()

    remember_terminal() {
        local turn_id="$1" state="$2" i old
        [ -n "${terminal_state_by_turn[$turn_id]:-}" ] && return
        terminal_state_by_turn["$turn_id"]="$state"
        terminal_order+=("$turn_id")
        while [ "${#terminal_order[@]}" -gt "$CODEX_TERMINAL_DEDUP_LIMIT" ]; do
            old="${terminal_order[0]}"
            unset 'terminal_order[0]' "terminal_state_by_turn[$old]"
            terminal_order=(${terminal_order[@]:1})
        done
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
    }

    process_rollout_line() {
        local file="$1" line="$2" replay="${3:-0}" parsed
        local record_type payload_type event_id cwd turn_id tool_name call_id is_subagent workdir session_id active terminal
        local raw_record raw_payload raw_event raw_cwd raw_turn raw_tool raw_call raw_subagent raw_workdir
        decode_field() { printf '%s' "$1" | base64 --decode 2>/dev/null | sed 's/^x//'; }
        parsed=$(jq -r '[.type // "", .payload.type // "", (.payload.id // .payload.session_id // ""), (.payload.cwd // ""), (.payload.turn_id // ""), (.payload.name // ""), (.payload.call_id // ""), (if (.payload.source.subagent? // null) != null or (.payload.thread_source // "") == "subagent" then "1" else "0" end), (.payload.workdir // "")] | map(("x" + tostring) | @base64) | @tsv' <<<"$line" 2>/dev/null) || return
        IFS=$'\t' read -r raw_record raw_payload raw_event raw_cwd raw_turn raw_tool raw_call raw_subagent raw_workdir <<<"$parsed"
        record_type=$(decode_field "$raw_record")
        payload_type=$(decode_field "$raw_payload")
        event_id=$(decode_field "$raw_event")
        cwd=$(decode_field "$raw_cwd")
        turn_id=$(decode_field "$raw_turn")
        tool_name=$(decode_field "$raw_tool")
        call_id=$(decode_field "$raw_call")
        is_subagent=$(decode_field "$raw_subagent")
        workdir=$(decode_field "$raw_workdir")
        session_id="${rollout_session_by_file[$file]:-}"

        if [ "$record_type" = session_meta ]; then
            if [ "$is_subagent" = 1 ]; then
                rollout_ignored_by_file["$file"]=1
                return
            fi
            if is_valid_map_key "$event_id"; then
                rollout_session_by_file["$file"]="$event_id"
                session_cwd_by_id["$event_id"]="$cwd"
            fi
            return
        fi
        [ "${rollout_ignored_by_file[$file]:-0}" = 1 ] && return
        is_valid_map_key "$session_id" || return

        case "$payload_type" in
            task_started)
                is_valid_map_key "$turn_id" || return
                active_turn_by_session["$session_id"]="$turn_id"
                unset "turn_context_by_id[$turn_id]" "turn_cwd_by_id[$turn_id]"
                terminal_state_by_turn["$turn_id"]=""
                [ -n "${session_cwd_by_id[$session_id]:-}" ] && turn_cwd_by_id["$turn_id"]="${session_cwd_by_id[$session_id]}"
                ;;
            function_call|custom_tool_call)
                if [ "$tool_name" = request_user_input ] || [ "$tool_name" = request_user_input_async ]; then
                    if is_valid_map_key "$call_id" && [ -z "${notified_question_by_call[$call_id]:-}" ]; then
                        notified_question_by_call["$call_id"]=1
                        [ "$replay" = 0 ] && emit_question_requested "$notify_callback" "$session_id" "$call_id" "${session_cwd_by_id[$session_id]:-}"
                    fi
                    return
                fi
                active="${active_turn_by_session[$session_id]:-}"
                is_valid_map_key "$active" || return
                [ "$tool_name" = exec_command ] && turn_context_by_id["$active"]=exec_command
                [ "$tool_name" = apply_patch ] && turn_context_by_id["$active"]=apply_patch
                [ -n "$workdir" ] && turn_cwd_by_id["$active"]="$workdir"
                ;;
            turn_aborted)
                is_valid_map_key "$turn_id" || return
                terminal="${terminal_state_by_turn[$turn_id]:-}"
                if [ -z "$terminal" ]; then
                    remember_terminal "$turn_id" interrupted
                    [ "$replay" = 0 ] && emit_turn_interrupted "$notify_callback" "$session_id" "$turn_id" "${turn_cwd_by_id[$turn_id]:-${session_cwd_by_id[$session_id]:-}}" "${turn_context_by_id[$turn_id]:-}"
                fi
                [ "${active_turn_by_session[$session_id]:-}" = "$turn_id" ] && unset "active_turn_by_session[$session_id]"
                ;;
            task_complete|task_failed)
                is_valid_map_key "$turn_id" || return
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

    seed_rollout_file_state() {
        local file="$1" offset="$2" signature="${3:-}" line
        [ -n "$signature" ] || signature=$(stat -c '%s:%y' -- "$file" 2>/dev/null || true)
        clear_file_state "$file"
        rollout_offset_by_file["$file"]="$offset"
        rollout_size_by_file["$file"]="$offset"
        rollout_signature_by_file["$file"]="$signature"
        rollout_head_by_file["$file"]="$(sed -n '1p' -- "$file" 2>/dev/null || true)"
        while IFS= read -r line; do process_rollout_line "$file" "$line" 1; done < <(head -c "$offset" -- "$file" 2>/dev/null || true)
    }

    local -a initial_files=() initial_sizes=() files=()
    local file file_size file_signature current_head offset chunk discovered i
    mapfile -d '' initial_files < <(find "$sessions_dir" -type f -name 'rollout-*.jsonl' -print0 2>/dev/null | sort -z)
    if [ "${#initial_files[@]}" -gt 0 ]; then
        while IFS= read -r -d '' file && IFS= read -r -d '' file_size; do initial_sizes+=("$file_size"); done < <(printf '%s\0' "${initial_files[@]}" | xargs -0 -r stat --printf '%n\0%s\0' -- 2>/dev/null || true)
        for i in "${!initial_files[@]}"; do
            [ -n "${initial_sizes[$i]:-}" ] || continue
            seed_rollout_file_state "${initial_files[$i]}" "${initial_sizes[$i]}" "${initial_sizes[$i]}:initial"
        done
    fi
    append_log "$runtime_log" "codex_watcher ready pid=$$ source=rollout_jsonl"

    while true; do
        files=()
        mapfile -d '' files < <(find "$sessions_dir" -type f -name 'rollout-*.jsonl' -print0 2>/dev/null | sort -z)
        declare -A file_signatures=()
        [ "${#files[@]}" -gt 0 ] && while IFS= read -r -d '' file && IFS= read -r -d '' file_signature; do file_signatures["$file"]="$file_signature"; done < <(printf '%s\0' "${files[@]}" | xargs -0 -r stat --printf '%n\0%s:%y\0' -- 2>/dev/null || true)

        for file in "${files[@]}"; do
            [ -n "$file" ] || continue
            discovered=0
            if [ -z "${rollout_offset_by_file[$file]:-}" ]; then
                append_log "$runtime_log" "codex_watcher discovered rollout file=$file"
                file_size="${file_signatures[$file]%%:*}"
                seed_rollout_file_state "$file" "${file_size:-0}" "${file_signatures[$file]:-}"
                discovered=1
            fi
            file_signature="${file_signatures[$file]:-}"
            [ -n "$file_signature" ] || continue
            file_size="${file_signature%%:*}"
            offset="${rollout_offset_by_file[$file]:-0}"
            current_head=$(sed -n '1p' -- "$file" 2>/dev/null || true)
            if [ "$discovered" -eq 0 ] && { [ "$file_size" -lt "$offset" ] || { [ -n "${rollout_head_by_file[$file]:-}" ] && [ "$current_head" != "${rollout_head_by_file[$file]}" ]; }; }; then
                append_log "$runtime_log" "codex_watcher reset rollout file=$file previous_offset=$offset file_size=$file_size"
                clear_file_state "$file"
                offset=0
            fi
            if [ "$file_size" -gt "$offset" ]; then
                while IFS= read -r line; do process_rollout_line "$file" "$line" 0; done < <(tail -c +$((offset + 1)) -- "$file" 2>/dev/null || true)
                rollout_offset_by_file["$file"]="$file_size"
            fi
            rollout_size_by_file["$file"]="$file_size"
            rollout_signature_by_file["$file"]="$file_signature"
            rollout_head_by_file["$file"]="$current_head"
        done
        sleep 1
    done
}

codex_watcher_run() {
    local notify_callback="$1" runtime_log="$2"
    codex_watcher_init || return 1
    append_log "$runtime_log" "codex_watcher started source=rollout_jsonl sessions=$CODEX_SESSIONS_DIR"
    watch_rollout_jsonl "$notify_callback" "$runtime_log" "$CODEX_SESSIONS_DIR"
}
