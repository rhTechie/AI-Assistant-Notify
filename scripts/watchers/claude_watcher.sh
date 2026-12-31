#!/usr/bin/env bash

set -euo pipefail

# Claude Code 监测模块

WATCHER_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/log_utils.sh"
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/jsonl_file_utils.sh"
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/watcher_status.sh"
# shellcheck disable=SC1091
source "$WATCHER_SCRIPT_DIR/../utils/process_utils.sh"

CLAUDE_PROJECTS_DIR="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
CLAUDE_WATCH_INTERVAL="${CLAUDE_WATCH_INTERVAL:-1}"
CLAUDE_WATCHER_VERIFIED_MAX_VERSION="${CLAUDE_WATCHER_VERIFIED_MAX_VERSION:-2.1.314}"
CLAUDE_WATCH_SOURCE=""
CLAUDE_RESTORE_TAIL_LINES="${CLAUDE_RESTORE_TAIL_LINES:-200}"

claude_project_name_from_cwd() {
    local cwd="$1"

    if [ -n "$cwd" ]; then
        basename "$cwd"
    else
        printf 'unknown'
    fi
}

claude_build_turn_message() {
    local event_type="$1"
    local cwd="$2"
    local context="$3"
    local message

    case "$event_type" in
        turn_complete)
            message="Claude Code 当前这一问已经回答结束，可以继续下一轮提问。"
            ;;
        question_requested)
            message="Claude Code 向你提出了问题，请返回会话回答。"
            ;;
        plan_approval_requested)
            message="Claude Code 正在等待你确认计划，请返回会话回答。"
            ;;
        *)
            message="Claude Code 状态发生变化。"
            ;;
    esac

    if [ -n "$cwd" ]; then
        message="${message} 项目：$(claude_project_name_from_cwd "$cwd")。"
    fi
    if [ -n "$context" ]; then
        message="${message} 最近工具：${context}。"
    fi

    printf '%s' "$message"
}

claude_emit_question_requested() {
    local notify_callback="$1"
    local session_id="$2"
    local tool_use_id="$3"
    local cwd="$4"

    local message
    message=$(claude_build_turn_message "question_requested" "$cwd" "")
    "$notify_callback" "claude" "question_requested" "$message" "$session_id" "$tool_use_id"
}

claude_emit_plan_approval_requested() {
    local notify_callback="$1"
    local session_id="$2"
    local tool_use_id="$3"
    local cwd="$4"

    local message
    message=$(claude_build_turn_message "plan_approval_requested" "$cwd" "")
    "$notify_callback" "claude" "plan_approval_requested" "$message" "$session_id" "$tool_use_id"
}

claude_emit_turn_complete() {
    local notify_callback="$1"
    local session_id="$2"
    local uuid="$3"
    local cwd="$4"
    local context="$5"

    local message
    message=$(claude_build_turn_message "turn_complete" "$cwd" "$context")
    "$notify_callback" "claude" "turn_complete" "$message" "$session_id" "$uuid"
}

claude_main_session_stats() {
    find "$CLAUDE_PROJECTS_DIR" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' \
        ! -path '*/subagents/*' -print0 2>/dev/null |
        sort -z | xargs -0 -r stat --printf '%n\0%s:%d:%i:%y:%z\0' -- 2>/dev/null
}

claude_recent_main_session_files() {
    local limit="$1"

    find "$CLAUDE_PROJECTS_DIR" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null |
        sort -nr |
        head -n "$limit" |
        sed 's/^[^ ]* //'
}

claude_latest_main_session_file() {
    local newest

    newest=$(find "$CLAUDE_PROJECTS_DIR" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null |
        sort -nr |
        head -n 1 |
        sed 's/^[^ ]* //')
    [ -n "$newest" ] || return 1

    printf '%s' "$newest"
}

claude_installed_version_detect() {
    local version

    if command -v claude >/dev/null 2>&1; then
        version=$(claude --version 2>/dev/null |
            sed -n 's/^[^0-9]*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' |
            head -n 1)
        if [ -n "$version" ]; then
            printf '%s' "$version"
            return 0
        fi
    fi

    local latest_file
    if latest_file=$(claude_latest_main_session_file); then
        version=$(jq -r 'select(.version? != null) | .version' "$latest_file" 2>/dev/null | head -n 1 || true)
        if [ -n "$version" ]; then
            printf '%s' "$version"
            return 0
        fi
    fi

    return 1
}

claude_version_to_sort_key() {
    local version="$1"

    printf '%s\n' "$version" | awk -F. '
        {
            major = ($1 == "" ? 0 : $1)
            minor = ($2 == "" ? 0 : $2)
            patch = ($3 == "" ? 0 : $3)
            printf "%09d%09d%09d\n", major, minor, patch
        }
    '
}

claude_version_gt() {
    local left="$1"
    local right="$2"

    [ "$(claude_version_to_sort_key "$left")" \> "$(claude_version_to_sort_key "$right")" ]
}

claude_session_file_has_events() {
    local file_path="$1"
    local installed_version="$2"

    jq -nRr --arg version "$installed_version" '
        def is_user_question:
            .type == "user"
            and ((.isMeta // false) != true)
            and (((.promptSource? // "") == "typed")
                or ((.promptSource? // "") == "queued")
                or ((.origin.kind? // "") == "human"))
            and ((.message.content? | type) == "string"
                or (((.message.content? | type) == "array")
                    and (any(.message.content[]?; .type == "tool_result") | not)));
        reduce inputs as $raw (
            { seen: false, found: false };
            (($raw | fromjson?) // {}) as $event
            | if (($event | type) != "object")
                  or ((($event.isSidechain | tostring | ascii_downcase) == "true")) then .
              elif (($event.version? // "") == $version and ($event | is_user_question)) then .seen = true
              elif .seen and (
                  ($event.type == "assistant" and (($event.message.stop_reason? // "") == "end_turn"))
                  or ($event.type == "system" and (($event.subtype? // "") == "turn_duration"))) then
                  .found = true
              else . end
        )
        | .found
    ' "$file_path" 2>/dev/null || true
}

claude_event_format_observed() {
    local installed_version="$1"
    local file

    while IFS= read -r file; do
        [ -n "$file" ] || continue
        case "$file" in
            */subagents/*) continue ;;
        esac

        if [ "$(claude_session_file_has_events "$file" "$installed_version")" = "true" ]; then
            return 0
        fi
    done < <(claude_recent_main_session_files 50)

    return 1
}

claude_compatibility_status() {
    local installed_version="$1"

    if [ -z "$installed_version" ]; then
        printf 'unknown'
        return
    fi

    if ! claude_version_gt "$installed_version" "$CLAUDE_WATCHER_VERIFIED_MAX_VERSION"; then
        printf 'ok'
        return
    fi

    if ! command -v jq >/dev/null 2>&1; then
        printf 'unknown'
        return
    fi

    if claude_event_format_observed "$installed_version"; then
        printf 'event format observed'
    else
        printf 'recheck needed'
    fi
}

claude_watcher_init() {
    if [ ! -d "$CLAUDE_PROJECTS_DIR" ]; then
        echo "Warning: Claude Code projects directory not found: $CLAUDE_PROJECTS_DIR" >&2
        return 1
    fi

    if ! command -v jq >/dev/null 2>&1; then
        echo "Warning: jq is required by the Claude Code watcher." >&2
        return 1
    fi

    CLAUDE_WATCH_SOURCE="projects_jsonl"
    return 0
}

watch_projects_jsonl() {
    local notify_callback="$1"
    local runtime_log="$2"

    declare -A claude_byte_offset_by_file=()
    declare -A claude_startup_size_by_file=()
    declare -A claude_signature_by_file=()
    declare -A claude_fingerprint_by_file=()
    declare -A claude_session_by_file=()
    declare -A claude_cwd_by_session=()
    declare -A claude_active_turn=()
    declare -A claude_notified_turn=()
    declare -A claude_last_tool=()
    # 已见 ID 用于去重，未解决的等待在通知发出后仍保留，待发队列仅保留一批。
    declare -A claude_seen_waits=()
    declare -A claude_open_wait_cwd=()
    declare -a claude_pending_wait_order=()
    declare -A claude_interrupted=()
    declare -A claude_generation=()
    declare -A claude_pending_agents=()
    declare -A claude_agent_lookup=()
    declare -A claude_agent_candidates=()
    declare -A claude_send_candidates=()

    claude_pending_count_current_generation() {
        local session_id="$1"
        local generation="$2"
        local key count=0
        local -a pending_keys=()

        if [ "${#claude_pending_agents[@]}" -gt 0 ]; then
            pending_keys=("${!claude_pending_agents[@]}")
        fi

        for key in "${pending_keys[@]}"; do
            case "$key" in
                "${session_id}|"*) ;;
                *) continue ;;
            esac
            if [ "${claude_pending_agents[$key]:-}" = "$generation" ]; then
                count=$((count + 1))
            fi
        done

        printf '%s' "$count"
    }

    claude_remove_task_notification() {
        local session_id="$1"
        local pairs="$2"
        local item tool_id task_id key lookup
        local -a notification_items=()

        [ -n "$pairs" ] || return 0
        IFS=',' read -r -a notification_items <<< "$pairs"

        for item in "${notification_items[@]}"; do
            [ -n "$item" ] || continue
            case "$item" in
                *=*)
                    tool_id="${item%%=*}"
                    task_id="${item#*=}"
                    ;;
                *)
                    tool_id=""
                    task_id="$item"
                    ;;
            esac

            key=""
            if [ -n "$tool_id" ]; then
                key="${session_id}|${tool_id}"
            fi

            # Notifications may omit the tool-use id; resolve it via agentId/task-id.
            if [ -z "$key" ] || [ -z "${claude_pending_agents[$key]+set}" ]; then
                if [ -n "$task_id" ]; then
                    lookup="${claude_agent_lookup[$task_id]:-}"
                    # Only resolve within the notification's own session; an agentId
                    # launched by another session must not remove its pending entry.
                    case "$lookup" in
                        "${session_id}|"*) key="$lookup" ;;
                        *) key="" ;;
                    esac
                fi
            fi

            if [ -n "$key" ]; then
                unset "claude_pending_agents[$key]"
            fi
        done

        return 0
    }

    claude_clear_agent_candidates_for_session() {
        local session_id="$1"
        local key
        local -a candidate_keys=()

        if [ "${#claude_agent_candidates[@]}" -gt 0 ]; then
            candidate_keys=("${!claude_agent_candidates[@]}")
        fi

        for key in "${candidate_keys[@]}"; do
            case "$key" in
                "${session_id}|"*) unset "claude_agent_candidates[$key]" ;;
            esac
        done
    }

    claude_clear_send_candidates_for_session() {
        local session_id="$1"
        local key
        local -a candidate_keys=()

        if [ "${#claude_send_candidates[@]}" -gt 0 ]; then
            candidate_keys=("${!claude_send_candidates[@]}")
        fi

        for key in "${candidate_keys[@]}"; do
            case "$key" in
                "${session_id}|"*) unset "claude_send_candidates[$key]" ;;
            esac
        done
    }

    claude_has_open_waits() {
        local session_id="$1"
        local key

        for key in "${!claude_open_wait_cwd[@]}"; do
            case "$key" in
                "${session_id}|"*) return 0 ;;
            esac
        done
        return 1
    }

    claude_clear_open_waits() {
        local session_id="$1"
        local key

        for key in "${!claude_open_wait_cwd[@]}"; do
            case "$key" in
                "${session_id}|"*) unset "claude_open_wait_cwd[$key]" ;;
            esac
        done
    }

    claude_mark_tool_result() {
        local session_id="$1"
        local tool_ids="$2"
        local tool_id
        local -a result_tool_ids=()

        [ -n "$tool_ids" ] || return 0
        IFS=',' read -r -a result_tool_ids <<< "$tool_ids"

        for tool_id in "${result_tool_ids[@]}"; do
            [ -n "$tool_id" ] || continue
            unset "claude_open_wait_cwd[${session_id}|${tool_id}]"
        done
    }

    claude_flush_pending_waits() {
        local notify_callback="$1"
        local item key wait_kind wait_session wait_tool_id wait_cwd

        if [ "${#claude_pending_wait_order[@]}" -gt 0 ]; then
            for item in "${claude_pending_wait_order[@]}"; do
                key="${item#*|}"
                # 同批已回答、回合已结束或文件已重置的等待无需再提醒。
                if [ -z "${claude_open_wait_cwd[$key]+set}" ]; then
                    continue
                fi
                wait_cwd="${claude_open_wait_cwd[$key]}"

                IFS='|' read -r wait_kind wait_session wait_tool_id <<< "$item"
                case "$wait_kind" in
                    plan)
                        claude_emit_plan_approval_requested \
                            "$notify_callback" \
                            "$wait_session" \
                            "$wait_tool_id" \
                            "$wait_cwd"
                        ;;
                    *)
                        claude_emit_question_requested \
                            "$notify_callback" \
                            "$wait_session" \
                            "$wait_tool_id" \
                            "$wait_cwd"
                        ;;
                esac
            done
        fi

        claude_pending_wait_order=()
    }

    claude_clear_session_state_for_session() {
        local session_id="$1"
        local key lookup_key lookup_value item
        local -a pending_keys=() lookup_keys=() kept_wait_order=()

        if [ "${#claude_pending_agents[@]}" -gt 0 ]; then
            pending_keys=("${!claude_pending_agents[@]}")
        fi
        for key in "${pending_keys[@]}"; do
            case "$key" in
                "${session_id}|"*) unset "claude_pending_agents[$key]" ;;
            esac
        done

        # Drop agentId lookups that pointed at the removed pending entries.
        if [ "${#claude_agent_lookup[@]}" -gt 0 ]; then
            lookup_keys=("${!claude_agent_lookup[@]}")
        fi
        for lookup_key in "${lookup_keys[@]}"; do
            lookup_value="${claude_agent_lookup[$lookup_key]:-}"
            case "$lookup_value" in
                "${session_id}|"*) unset "claude_agent_lookup[$lookup_key]" ;;
            esac
        done

        claude_clear_agent_candidates_for_session "$session_id"
        claude_clear_send_candidates_for_session "$session_id"
        claude_clear_open_waits "$session_id"
        for key in "${!claude_seen_waits[@]}"; do
            case "$key" in
                "${session_id}|"*) unset "claude_seen_waits[$key]" ;;
            esac
        done
        for item in "${claude_pending_wait_order[@]}"; do
            case "$item" in
                *"|${session_id}|"*) ;;
                *) kept_wait_order+=("$item") ;;
            esac
        done
        claude_pending_wait_order=("${kept_wait_order[@]}")
        unset "claude_active_turn[$session_id]"
        unset "claude_notified_turn[$session_id]"
        unset "claude_last_tool[$session_id]"
        unset "claude_generation[$session_id]"
        unset "claude_cwd_by_session[$session_id]"
        unset "claude_interrupted[$session_id]"
    }

    claude_clear_file_state() {
        local file="$1"
        local session_id="${claude_session_by_file[$file]:-}"
        if [ -n "$session_id" ]; then
            claude_clear_session_state_for_session "$session_id"
        fi
        unset "claude_byte_offset_by_file[$file]" "claude_startup_size_by_file[$file]"
        unset "claude_signature_by_file[$file]" "claude_fingerprint_by_file[$file]" "claude_session_by_file[$file]"
    }

    claude_process_line() {
        local file_path="$1"
        local line="$2"
        local is_sidechain event_type subtype stop_reason session_id cwd uuid
        local content_kind has_tool_result is_interrupt wait_uses tool_result_ids last_tool prompt_source origin_kind is_meta projected
        local async_launches notif_pairs agent_tool_ids tool_id
        local send_tool_ids send_resumes
        local launch_item launch_tool_id launch_agent_id launch_generation candidate_key agent_tool_id
        local send_item send_tool_id send_agent_id send_lookup send_generation
        local pending_count wait_item wait_kind wait_key had_wait_tool=0
        local prefilter_pattern='"type"[[:space:]]*:[[:space:]]*"(assistant|user|system|queue-operation)"'
        local -a launch_items=() agent_tool_id_list=() send_tool_id_list=() resume_items=() wait_items=()

        if ! [[ "$line" =~ $prefilter_pattern ]]; then
            return 0
        fi

        projected=$(printf '%s\n' "$line" | jq -r '
            select(type == "object")
            | def text_of:
                if type == "string" then .
                elif type == "array" then
                    ([.[]? | select((.type? // "") == "text") | (.text // "")] | join("\n"))
                else "" end;
              def is_task_notification_record:
                (.type == "queue-operation")
                or (.type == "user"
                    and (((.promptSource? // "") == "system")
                         or ((.origin.kind? // "") == "task-notification")));
              def notification_pairs:
                (if .type == "queue-operation" then (.content // "")
                 elif (.type == "user") and is_task_notification_record then (.message.content? // "")
                 else "" end | text_of) as $content
                | if ($content | contains("<task-notification>")) then
                    [ ($content | scan("<task-notification>[\\s\\S]*?</task-notification>"))
                      | ((capture("<tool-use-id>(?<v>[^<]*)</tool-use-id>")? // {}) | (.v // "")) as $tool
                      | ((capture("<task-id>(?<v>[^<]*)</task-id>")? // {}) | (.v // "")) as $task
                      | select((($tool | length) > 0) or (($task | length) > 0))
                      | "\($tool)=\($task)"
                    ] | join(",")
                  else "" end;
              def async_launches:
                if .type == "user" and (.message.content? | type) == "array" then
                    [ .message.content[]?
                      | select((.type? // "") == "tool_result")
                      | (.content | text_of) as $content
                      | select($content | test("^[[:space:]]*Async agent launched successfully\\."))
                      | (.tool_use_id // "") as $tool_id
                      | (($content | capture("agentId:[[:space:]]*(?<v>[A-Za-z0-9_.-]+)")? // {}) | (.v // "")) as $agent_id
                      | select(($tool_id | length) > 0)
                      | "\($tool_id)=\($agent_id)"
                    ] | join(",")
                  else "" end;
              def collect_agent_tool_ids:
                if .type == "assistant" and (.message.content? | type) == "array" then
                    [ .message.content[]?
                      | select((.type? // "") == "tool_use")
                      | select(((.name? // "") == "Agent") or ((.name? // "") == "Task"))
                      | (.id // "")
                      | select(length > 0)
                    ] | join(",")
                  else "" end;
              def collect_send_tool_ids:
                if .type == "assistant" and (.message.content? | type) == "array" then
                    [ .message.content[]?
                      | select((.type? // "") == "tool_use")
                      | select((.name? // "") == "SendMessage")
                      | (.id // "")
                      | select(length > 0)
                    ] | join(",")
                  else "" end;
              def collect_send_resumes:
                if .type == "user" and (.message.content? | type) == "array" then
                    [ .message.content[]?
                      | select((.type? // "") == "tool_result")
                      | (.content | text_of) as $content
                      | select($content | contains("\"resumedAgentId\""))
                      | ($content | fromjson? // {}) as $parsed
                      | select(($parsed.success? != false))
                      | (($parsed.resumedAgentId // "") | tostring) as $agent_id
                      | select(($agent_id | length) > 0)
                      | (.tool_use_id // "") as $tool_id
                      | select(($tool_id | length) > 0)
                      | "\($tool_id)=\($agent_id)"
                    ] | join(",")
                  else "" end;
              def wait_uses:
                if .type == "assistant" and (.message.content? | type) == "array" then
                    (.uuid // "") as $fallback_uuid
                    | [ .message.content[]?
                        | select((.type? // "") == "tool_use")
                        | select(((.name? // "") == "AskUserQuestion")
                            or ((.name? // "") == "ExitPlanMode"))
                        | (if ((.id? // "") | length) > 0 then .id else $fallback_uuid end) as $tid
                        | select(($tid | length) > 0)
                        | (if (.name == "ExitPlanMode") then "plan" else "question" end) as $kind
                        | "\($kind)=\($tid)"
                      ] | join(",")
                  else "" end;
              def tool_result_ids:
                if .type == "user" and (.message.content? | type) == "array" then
                    [ .message.content[]?
                      | select((.type? // "") == "tool_result")
                      | (.tool_use_id // "")
                      | select(length > 0)
                    ] | join(",")
                  else "" end;
              {
                is_sidechain: ((.isSidechain | tostring | ascii_downcase) == "true"),
                type: (.type // ""),
                subtype: (.subtype // ""),
                stop_reason: (.message.stop_reason // ""),
                session_id: (.sessionId // ""),
                cwd: (.cwd // ""),
                uuid: (.uuid // ""),
                content_kind: (.message.content? | type),
                has_tool_result: (
                    if (.message.content? | type) == "array"
                    then any(.message.content[]?; .type == "tool_result")
                    else false end
                ),
                is_interrupt: (
                    .type == "user" and
                    (.message.content? | if type == "array" and length == 1 and .[0].type? == "text"
                        then .[0].text else . end
                     | . == "[Request interrupted by user]" or . == "[Request interrupted by user for tool use]")
                ),
                wait_uses: wait_uses,
                tool_result_ids: tool_result_ids,
                last_tool: ([.message.content[]? | select(.type == "tool_use" and .name != "AskUserQuestion" and .name != "ExitPlanMode") | (.name // "")] | last // ""),
                prompt_source: (.promptSource // ""),
                origin_kind: (.origin.kind // ""),
                is_meta: (.isMeta == true),
                agent_tool_ids: collect_agent_tool_ids,
                async_launches: async_launches,
                notif_pairs: notification_pairs,
                send_tool_ids: collect_send_tool_ids,
                send_resumes: collect_send_resumes
              }
            | [ .is_sidechain, .type, .subtype, .stop_reason, .session_id, .cwd, .uuid,
                .content_kind, .has_tool_result, .is_interrupt, .wait_uses, .tool_result_ids, .last_tool,
                .prompt_source, .origin_kind, .is_meta,
                .agent_tool_ids, .async_launches, .notif_pairs, .send_tool_ids, .send_resumes ]
            | map(tostring | gsub("[\r\n\t\u001f]"; " ")) | join("\u001f")
        ' 2>/dev/null) || return 0
        [ -n "$projected" ] || return 0

        IFS=$'\x1f' read -r is_sidechain event_type subtype stop_reason session_id cwd uuid \
            content_kind has_tool_result is_interrupt wait_uses tool_result_ids last_tool prompt_source origin_kind is_meta \
            agent_tool_ids async_launches notif_pairs send_tool_ids send_resumes <<< "$projected" || true

        if [ "$is_sidechain" = "true" ]; then
            return 0
        fi

        if [ -z "$session_id" ]; then
            session_id="${claude_session_by_file[$file_path]:-$(basename "$file_path" .jsonl)}"
        fi
        claude_session_by_file["$file_path"]="$session_id"
        if [ -n "$cwd" ]; then
            claude_cwd_by_session["$session_id"]="$cwd"
        else
            cwd="${claude_cwd_by_session[$session_id]:-}"
        fi

        case "$event_type" in
            user)
                if [ "$content_kind" != "string" ] && [ "$content_kind" != "array" ]; then
                    return 0
                fi

                # 问题回答 / 计划审批结果：按 tool_use_id 移除本会话的待通知等待项。
                if [ -n "$tool_result_ids" ]; then
                    claude_mark_tool_result "$session_id" "$tool_result_ids"
                fi

                # 后台任务完成通知：按 tool-use-id（或 agentId 回退）解除挂起，
                # 通知本身绝不开启新一轮。
                if [ -n "$notif_pairs" ]; then
                    claude_remove_task_notification "$session_id" "$notif_pairs"
                    return 0
                fi

                # 异步 Agent/Task 启动结果：记录挂起，等待 task notification。
                if [ -n "$async_launches" ]; then
                    IFS=',' read -r -a launch_items <<< "$async_launches"
                    for launch_item in "${launch_items[@]}"; do
                        [ -n "$launch_item" ] || continue
                        launch_tool_id="${launch_item%%=*}"
                        launch_agent_id="${launch_item#*=}"
                        [ -n "$launch_tool_id" ] || continue
                        candidate_key="${session_id}|${launch_tool_id}"
                        # 只有本会话中由 Agent/Task tool_use 发起的调用才算异步子代理；
                        # Bash 输出里出现同样字样不得挂起回合。
                        if [ -z "${claude_agent_candidates[$candidate_key]+set}" ]; then
                            continue
                        fi
                        launch_generation="${claude_agent_candidates[$candidate_key]:-${claude_generation[$session_id]:-0}}"
                        unset "claude_agent_candidates[$candidate_key]"
                        claude_pending_agents["$candidate_key"]="$launch_generation"
                        if [ -n "$launch_agent_id" ]; then
                            claude_agent_lookup["$launch_agent_id"]="$candidate_key"
                        fi
                    done
                fi

                # SendMessage 恢复已完成的异步子 agent：结果里带回 resumedAgentId。
                # 只有本会话中真实发出过该 SendMessage 且目标属于本会话时才重新挂起，
                # 恢复到当前 generation，避免恢复后的子 agent 运行期间提前通知。
                if [ -n "$send_resumes" ]; then
                    IFS=',' read -r -a resume_items <<< "$send_resumes"
                    for send_item in "${resume_items[@]}"; do
                        [ -n "$send_item" ] || continue
                        send_tool_id="${send_item%%=*}"
                        send_agent_id="${send_item#*=}"
                        [ -n "$send_tool_id" ] || continue
                        [ -n "$send_agent_id" ] || continue
                        candidate_key="${session_id}|${send_tool_id}"
                        if [ -z "${claude_send_candidates[$candidate_key]+set}" ]; then
                            continue
                        fi
                        send_generation="${claude_send_candidates[$candidate_key]:-${claude_generation[$session_id]:-0}}"
                        unset "claude_send_candidates[$candidate_key]"
                        send_lookup="${claude_agent_lookup[$send_agent_id]:-}"
                        case "$send_lookup" in
                            "${session_id}|"*) ;;
                            *) continue ;;
                        esac
                        [ -n "$send_lookup" ] || continue
                        # 不覆盖 lookup：通知按新 tool-use-id 找不到挂起项时，
                        # 仍会回退到 agentId，从而释放这里重新挂起的原始键。
                        claude_pending_agents["$send_lookup"]="$send_generation"
                    done
                fi

                # 明确标为用户输入的内容即使原样引用中断标记，也应开启新回合。
                if [ "$is_interrupt" = "true" ] && [ "$prompt_source" != "typed" ] && \
                    [ "$prompt_source" != "queued" ] && [ "$origin_kind" != "human" ]; then
                    claude_active_turn["$session_id"]=0
                    claude_notified_turn["$session_id"]=1
                    claude_interrupted["$session_id"]=1
                    claude_clear_open_waits "$session_id"
                    return 0
                fi

                if [ "$has_tool_result" = "true" ]; then
                    return 0
                fi

                # 只有用户输入（typed/queued 或 origin.kind=human）才开启新一轮。
                # 后台任务通知（promptSource=system）、system-reminder（isMeta=true）
                # 和斜杠命令输出都不会触发完成通知。
                if [ "$is_meta" = "true" ]; then
                    return 0
                fi
                case "$prompt_source" in
                    typed|queued) ;;
                    *)
                        if [ "$origin_kind" != "human" ]; then
                            return 0
                        fi
                        ;;
                esac

                # 每个真实用户回合递增 generation；旧回合的挂起 Agent 不再阻塞新回合。
                claude_generation["$session_id"]=$(( ${claude_generation[$session_id]:-0} + 1 ))
                claude_active_turn["$session_id"]=1
                claude_notified_turn["$session_id"]=0
                unset "claude_interrupted[$session_id]"
                claude_clear_open_waits "$session_id"
                unset "claude_last_tool[$session_id]"
                ;;
            assistant)
                if [ -n "$agent_tool_ids" ]; then
                    IFS=',' read -r -a agent_tool_id_list <<< "$agent_tool_ids"
                    for agent_tool_id in "${agent_tool_id_list[@]}"; do
                        [ -n "$agent_tool_id" ] || continue
                        claude_agent_candidates["${session_id}|${agent_tool_id}"]="${claude_generation[$session_id]:-0}"
                    done
                fi

                # 记录本会话发出的 SendMessage tool_use，供对应 tool_result 校验。
                if [ -n "$send_tool_ids" ]; then
                    IFS=',' read -r -a send_tool_id_list <<< "$send_tool_ids"
                    for send_tool_id in "${send_tool_id_list[@]}"; do
                        [ -n "$send_tool_id" ] || continue
                        claude_send_candidates["${session_id}|${send_tool_id}"]="${claude_generation[$session_id]:-0}"
                    done
                fi

                if [ -n "$wait_uses" ]; then
                    had_wait_tool=1
                    IFS=',' read -r -a wait_items <<< "$wait_uses"
                    for wait_item in "${wait_items[@]}"; do
                        [ -n "$wait_item" ] || continue
                        wait_kind="${wait_item%%=*}"
                        tool_id="${wait_item#*=}"
                        [ -n "$tool_id" ] || continue
                        # 中断后的迟到提问不登记、不通知。
                        if [ -n "${claude_interrupted[$session_id]:-}" ]; then
                            continue
                        fi
                        wait_key="${session_id}|${tool_id}"
                        if [ -n "${claude_seen_waits[$wait_key]:-}" ]; then
                            continue
                        fi
                        # 即使同批就收到结果，也不能让重放的调用再次阻塞完成。
                        claude_seen_waits["$wait_key"]=1
                        claude_open_wait_cwd["$wait_key"]="$cwd"
                        claude_pending_wait_order+=("${wait_kind}|${wait_key}")
                    done
                fi

                if [ -n "$last_tool" ]; then
                    claude_last_tool["$session_id"]="$last_tool"
                fi

                if [ "$had_wait_tool" -eq 0 ] && [ "$stop_reason" = "end_turn" ]; then
                    pending_count=$(claude_pending_count_current_generation \
                        "$session_id" \
                        "${claude_generation[$session_id]:-0}")
                    if [ "$pending_count" -gt 0 ]; then
                        if [ "${restoring_history:-0}" = 0 ]; then
                            append_log "$runtime_log" "claude_watcher defer turn_complete file=$file_path pending_agents=$pending_count"
                        fi
                        return 0
                    fi
                    # 只有最终回答才结束等待；子 agent 尚未结束时保留等待项。
                    claude_clear_open_waits "$session_id"
                    if [ "${claude_active_turn[$session_id]:-0}" = "1" ] && \
                        [ "${claude_notified_turn[$session_id]:-0}" = "0" ]; then
                        claude_emit_turn_complete \
                            "$notify_callback" \
                            "$session_id" \
                            "$uuid" \
                            "$cwd" \
                            "${claude_last_tool[$session_id]:-}"
                        claude_notified_turn["$session_id"]=1
                        claude_active_turn["$session_id"]=0
                    fi
                fi
                ;;
            system)
                if [ "$subtype" = "turn_duration" ] && \
                    [ "${claude_active_turn[$session_id]:-0}" = "1" ] && \
                    [ "${claude_notified_turn[$session_id]:-0}" = "0" ] && \
                    ! claude_has_open_waits "$session_id"; then
                    pending_count=$(claude_pending_count_current_generation \
                        "$session_id" \
                        "${claude_generation[$session_id]:-0}")
                    if [ "$pending_count" -gt 0 ]; then
                        if [ "${restoring_history:-0}" = 0 ]; then
                            append_log "$runtime_log" "claude_watcher defer turn_complete file=$file_path pending_agents=$pending_count"
                        fi
                    else
                        claude_emit_turn_complete \
                            "$notify_callback" \
                            "$session_id" \
                            "$uuid" \
                            "$cwd" \
                            "${claude_last_tool[$session_id]:-}"
                        claude_notified_turn["$session_id"]=1
                        claude_active_turn["$session_id"]=0
                    fi
                fi
                ;;
            queue-operation)
                if [ -n "$notif_pairs" ]; then
                    claude_remove_task_notification "$session_id" "$notif_pairs"
                fi
                ;;
        esac

        return 0
    }

    claude_silent_notify() { :; }

    claude_restore_history() {
        local file="$1" end="$2" line
        local notify_callback=claude_silent_notify
        local restoring_history=1
        # The batch containing this restore may already have live waits from
        # other sessions. Keep the historical pending notifications local.
        local -a claude_pending_wait_order=()
        while IFS= read -r line; do
            claude_process_line "$file" "$line"
        done < <(jsonl_read_range "$file" 0 "$end" | tail -n "$CLAUDE_RESTORE_TAIL_LINES")
    }

    publish_claude_status() {
        [ -n "${WATCHER_STATUS_ID:-}" ] || return 0
        local sessions="${#claude_signature_by_file[@]}" waits="${#claude_open_wait_cwd[@]}"
        local turns=0 agents=0 session key

        if (( sessions > 0 && ${#claude_session_by_file[@]} == 0 )); then
            watcher_status_set_counts claude "$sessions" - - -
            return 0
        fi
        for session in "${!claude_active_turn[@]}"; do
            if [ "${claude_active_turn[$session]}" = 1 ]; then
                turns=$((turns + 1))
            fi
        done
        for key in "${!claude_pending_agents[@]}"; do
            session="${key%%|*}"
            if [ "${claude_active_turn[$session]:-0}" = 1 ] &&
                [ "${claude_pending_agents[$key]}" = "${claude_generation[$session]:-0}" ]; then
                agents=$((agents + 1))
            fi
        done
        watcher_status_set_counts claude "$sessions" "$turns" "$agents" "$waits"
    }

    local -a startup_stats=() files=()
    local file file_signature previous_signature file_size previous_size device inode timestamps identity previous_identity
    local i offset complete_end prefix_fingerprint fingerprint startup_size line
    local -A file_signatures=()

    # Take the startup snapshot before processing individual sessions. Restore
    # each transcript's state only when that transcript starts changing.
    mapfile -d '' -t startup_stats < <(claude_main_session_stats)
    append_log "$runtime_log" "claude_watcher snapshot captured pid=$$ source=projects_jsonl"
    for ((i=0; i+1<${#startup_stats[@]}; i+=2)); do
        file="${startup_stats[i]}"
        file_signature="${startup_stats[i+1]}"
        file_size="${file_signature%%:*}"
        fingerprint=$(jsonl_prefix_fingerprint "$file" "$file_size" 2>/dev/null) || continue
        claude_signature_by_file["$file"]="$file_signature"
        claude_fingerprint_by_file["$file"]="$fingerprint"
        claude_startup_size_by_file["$file"]="$file_size"
    done
    publish_claude_status
    append_log "$runtime_log" "claude_watcher ready pid=$$ source=projects_jsonl"

    while true; do
        file_signatures=()
        files=()
        while IFS= read -r -d '' file && IFS= read -r -d '' file_signature; do
            file_signatures["$file"]="$file_signature"
            files+=("$file")
        done < <(claude_main_session_stats)

        for file in "${!claude_signature_by_file[@]}"; do
            if [ ! -f "$file" ]; then
                append_log "$runtime_log" "claude_watcher remove missing file=$file"
                claude_clear_file_state "$file"
            fi
        done

        for file in "${files[@]}"; do
            file_signature="${file_signatures[$file]}"
            previous_signature="${claude_signature_by_file[$file]:-}"
            [ "$file_signature" != "$previous_signature" ] || continue
            IFS=: read -r file_size device inode timestamps <<< "$file_signature"
            identity="$device:$inode"

            if [ -z "$previous_signature" ]; then
                append_log "$runtime_log" "claude_watcher discovered file=$file"
            else
                IFS=: read -r previous_size device inode timestamps <<< "$previous_signature"
                previous_identity="$device:$inode"
                prefix_fingerprint=""
                if [ "$identity" = "$previous_identity" ] && (( file_size >= previous_size )); then
                    prefix_fingerprint=$(jsonl_prefix_fingerprint "$file" "$previous_size" 2>/dev/null) || continue
                fi
                if [ "$prefix_fingerprint" != "${claude_fingerprint_by_file[$file]}" ]; then
                    append_log "$runtime_log" "claude_watcher reset file=$file previous_size=$previous_size file_size=$file_size"
                    claude_clear_file_state "$file"
                elif (( file_size == previous_size )); then
                    claude_signature_by_file["$file"]="$file_signature"
                    continue
                fi
            fi

            fingerprint=$(jsonl_prefix_fingerprint "$file" "$file_size" 2>/dev/null) || continue
            offset="${claude_byte_offset_by_file[$file]:-0}"
            if [ -n "${claude_startup_size_by_file[$file]+set}" ]; then
                startup_size="${claude_startup_size_by_file[$file]}"
                offset=$(jsonl_complete_end "$file" 0 "$startup_size" 2>/dev/null) || continue
                if (( offset > 0 )); then
                    claude_restore_history "$file" "$offset"
                fi
                claude_byte_offset_by_file["$file"]="$offset"
                unset "claude_startup_size_by_file[$file]"
            fi

            complete_end=$(jsonl_complete_end "$file" "$offset" "$file_size" 2>/dev/null) || continue
            if (( complete_end > offset )); then
                while IFS= read -r line; do
                    claude_process_line "$file" "$line"
                done < <(jsonl_read_range "$file" "$offset" "$complete_end")
            fi
            claude_byte_offset_by_file["$file"]="$complete_end"
            claude_signature_by_file["$file"]="$file_signature"
            claude_fingerprint_by_file["$file"]="$fingerprint"
        done

        claude_flush_pending_waits "$notify_callback"
        publish_claude_status
        sleep "$CLAUDE_WATCH_INTERVAL"
    done
}

claude_watcher_run() {
    local notify_callback="$1"
    local runtime_log="$2"

    if [ ! -d "$CLAUDE_PROJECTS_DIR" ]; then
        append_log "$runtime_log" "claude_watcher failed source=unresolved projects=$CLAUDE_PROJECTS_DIR"
        return 1
    fi

    if ! command -v jq >/dev/null 2>&1; then
        append_log "$runtime_log" "claude_watcher failed source=unresolved reason=jq-missing"
        return 1
    fi

    CLAUDE_WATCH_SOURCE="projects_jsonl"
    append_log "$runtime_log" "claude_watcher started source=projects_jsonl projects=$CLAUDE_PROJECTS_DIR"
    watch_projects_jsonl "$notify_callback" "$runtime_log"
}
