# AI Assistant Notify

监测 Codex 和 Claude Code 的对话状态，并在需要用户返回处理时通过飞书机器人发送通知。

当前脚本支持两个独立监听器：

- Codex：监听新版 `~/.codex/sessions/**/rollout-*.jsonl`
- Claude Code：监听 `~/.claude/projects/<项目>/<session-uuid>.jsonl` 主会话记录

两个监听器可以分别启停，也可以一起运行。

## 功能

- 监测 Codex 主会话的提问、完成、中断和失败事件
- 监测 Claude Code 主会话的一轮完整问答结束、`AskUserQuestion` 提问，以及 `ExitPlanMode` 计划审批等待
- 多 Agent 模式下忽略内部子会话，只通知用户主会话
- 提问通知提示返回对应会话回答，不发送问题正文
- 通知只包含项目名，以及结束通知中的最近工具名；不发送完整命令参数、绝对路径或 session id
- 飞书临时失败支持有边界的超时与重试
- 监听器使用独立的异步通知队列，避免网络重试阻塞事件读取
- 运行日志支持按大小轮转，事件通知可以按类型开关

## 原理

### Codex 数据源

Codex 监听器只读取新版会话文件：

```text
~/.codex/sessions/**/rollout-*.jsonl
```

只处理主会话记录。多 Agent 模式下的内部子会话会被过滤，避免子任务完成时重复通知。

### Claude Code 数据源

Claude Code 监听器读取主会话的 JSONL 文件：

```text
~/.claude/projects/<项目>/<session-uuid>.jsonl
```

该文件逐行追加记录。监听器只跟随主会话文件，并在文件层面排除子 agent：

```text
~/.claude/projects/<项目>/<session-uuid>/subagents/agent-*.jsonl
```

Claude Code 在以下三类场景发送通知：

1. **一轮完整问答结束**：记录中出现 `assistant.message.stop_reason=end_turn`，或 `system.subtype=turn_duration`。如果当前轮仍有异步启动的子 agent 在运行，则延后到它们全部结束后的最终回答再通知；通过 `SendMessage` 恢复的子 agent 也会重新视为挂起，直到它再次停止，完成通知继续延后；同一轮只通知一次。
2. **Claude 向用户提问**：主会话的 assistant 消息中出现 `tool_use`（`name=AskUserQuestion`），发送 `question_requested` 通知。该工具会阻塞等待用户在问题对话框中选择结构化选项或自由输入，普通子 agent 不可用；用户的回答在后续 user 消息中记录为匹配的 `tool_result`。
3. **Claude 请求确认计划**：计划模式下出现 `ExitPlanMode` 的 `tool_use`，阻塞等待用户批准或拒绝计划，发送 `plan_approval_requested` 通知。

提问与计划审批通知的判定规则：

- 只识别主会话文件新增记录中的真实 `tool_use`，排除子 agent 文件、`isSidechain` 记录，以及工具 schema 或文本中引用的名称
- 同一问题或同一次审批只通知一次
- 如果同一批记录中已经存在匹配的 `tool_result`（表示已回答、已审批或已自动继续），则不发送过期通知
- 中断回合之后迟到的提问或审批不发送通知
- 通知正文只包含项目名，不包含问题正文、选项、计划正文、工具参数、绝对路径、session id 或 tool id

中断（`[Request interrupted by user]`）**不发送通知**：Claude Code 的主会话会记录中断，但监听器按设计只抑制该轮的完成通知，不产生 `turn_interrupted`/`turn_failed` 事件；中断后继续提问会作为新一轮正常通知。监听器只把用户输入（`promptSource=typed` 或 `queued`，或 `origin.kind=human`）的记录视为新一轮开始；后台任务通知、系统提醒和斜杠命令输出不会触发完成通知。

**纯文本提问不属于 `AskUserQuestion`。** 如果 Claude 以普通文本向用户提问并正常结束回合，只会按 `turn_complete` 发送完成通知。本工具只负责监听通知，无法替模型触发提问；是否使用 `AskUserQuestion` 由 Claude Code/模型决定，也可以使用 plan 模式触发 `ExitPlanMode` 审批。

**权限审批不在监听范围内。** Claude Code 等待工具授权（权限审批弹窗）时不属于 `AskUserQuestion` 或 `ExitPlanMode`，也不会写入上述主会话事件，因此不会发送飞书通知。如果用户等待的是工具授权，本工具不会有提醒。

通知正文只包含项目名，以及结束通知中的最近一次工具名；不包含提问正文、选项、计划正文、工具参数、绝对路径或 session id。

### Claude 中途提问与不回复自动继续

Claude 的 `AskUserQuestion` 默认会一直等待用户回答。Claude Code 支持通过用户级设置让问题在空闲超时后自动继续：

- 配置位置：`~/.claude/settings.json` 顶层的 `askUserQuestionTimeout`；在受支持的终端/本地会话中，通过用户级 `~/.claude/settings.json` 或 managed 设置生效。项目级 `.claude/settings.json` / `.claude/settings.local.json` 会被忽略；Cloud sessions、Cowork 等不读取用户设置的场景不适用
- 可选值：`"60s"`、`"5m"`、`"10m"`、`"never"`，默认值为 `"never"`
- 空闲达到设定时间后，问题对话框会以当前选择继续，并告知 Claude 用户未回答、按其判断继续
- 也可通过 `/config` 中的 “Question auto-continue timeout” 调整
- 适用范围与限制：适用于终端内带选项的 `AskUserQuestion` 问题，不适用于 `ExitPlanMode` 计划审批或权限审批；后台会话、Remote Control、screen reader 等场景不适用
- 桌面/Web App 可能有自身的等待/继续行为；在终端未设置超时（默认 `"never"`）时不会自动继续

使用本工具监听无需修改 `~/.claude/settings.json`；如需“不回复也自动继续”，再按需配置上述超时。

## 使用前提

- 本机可运行 `bash`
- 本机可运行 `curl`
- 本机可运行 `flock`
- 本机可运行 `jq`（事件解析与兼容性检查需要）
- 已安装并在使用 Codex 和/或 Claude Code
- 至少配置一个飞书机器人 webhook

使用 Claude Code 监听器时，还需要：

- Claude Code 未关闭会话持久化
- 本机已经产生 `~/.claude/projects/` 下的主会话 JSONL 记录

## 获取仓库

```bash
git clone <your-repo-url>
cd AI-Assistant-Notify
```

## 快速开始

### 1. 创建飞书机器人

在飞书群中创建自定义机器人，并拿到 webhook。

建议为 Codex 和 Claude Code 分别创建机器人，便于区分通知来源。如果复用同一个机器人，请确保消息中的关键词满足该机器人的关键词校验。

### 2. 初始化配置

推荐只在仓库根目录放一份 `.env`：

```bash
cp .env.example .env
```

配置示例：

```bash
# Codex
CODEX_FEISHU_WEBHOOK="https://open.feishu.cn/open-apis/bot/v2/hook/your-codex-webhook"
CODEX_FEISHU_KEYWORD="Codex提醒"

# Claude Code
CLAUDE_FEISHU_WEBHOOK="https://open.feishu.cn/open-apis/bot/v2/hook/your-claude-webhook"
CLAUDE_FEISHU_KEYWORD="Claude提醒"

# 可选，以下均为默认值
FEISHU_NOTIFY_CONNECT_TIMEOUT_SECONDS=5
FEISHU_NOTIFY_MAX_TIME_SECONDS=15
FEISHU_NOTIFY_MAX_ATTEMPTS=3
FEISHU_NOTIFY_RETRY_BACKOFF_SECONDS=1
```

配置文件固定为仓库根目录 `.env`。只配置一个监听器也可以正常运行；`start` 和 `run` 只会启动已经配置 webhook 的监听器。

### 3. 测试飞书通知链路

```bash
./bin/ai-assistant-notify test-notify
```

该命令会向所有已配置的监听器发送测试消息。只配置了 Codex 时，只测试 Codex；只配置了 Claude Code 时，只测试 Claude Code。

### 4. 启动监测

```bash
./bin/ai-assistant-notify start
```

省略第二个参数时，`start` 读取 `.env` 中的 `AI_ASSISTANT_NOTIFY_WATCHER_TYPE`。例如设为 `claude`，直接运行 `start` 就只启动 Claude。支持逗号分隔多个监听器，例如：

```bash
AI_ASSISTANT_NOTIFY_WATCHER_TYPE="codex,claude"
```

名称两侧允许空格，重复名称只启动一次。配置缺失或为空时按 `all` 处理，启动所有已配置 webhook 的监听器。启动或重启时，先检查列表中的所有名称和 webhook，再执行操作。未知名称、空列表项及 `all,codex` 之类的混合写法会报错。当前支持 `codex` 和 `claude`。接入其他工具的监听器后可沿用这一列表格式。命令行也可以显式指定目标：

```bash
./bin/ai-assistant-notify start codex
./bin/ai-assistant-notify start claude
./bin/ai-assistant-notify start codex,claude
```

`start` 在后台运行。需要在前台运行时使用 `run`：

```bash
./bin/ai-assistant-notify run claude
```

### 5. 查看状态

```bash
./bin/ai-assistant-notify status
```

输出示例（未运行时）：

```text
Runtime log: /tmp/ai-assistant-notify/watch-runtime.log
Error log: /tmp/ai-assistant-notify/watch-errors.log
Config files: /path/to/AI-Assistant-Notify/.env

codex watcher is not running.
Codex: 0.162.0 (rollout_jsonl)
Core events: verified

claude watcher is not running.
Claude: 2.1.314 (projects_jsonl)
Core events: verified
```

`Codex` 或 `Claude` 一行显示本机版本和当前数据源。Codex 的数据源标识为 `rollout_jsonl`，Claude Code 的数据源标识为 `projects_jsonl`。

`Core events` 表示核心事件格式的检查结果，两个监听器含义相同：

- `verified`：版本在项目已验证范围内
- `recognized`：从当前版本的主会话中识别出同一轮的开始和结束事件
- `unconfirmed`：缺少足够的匹配记录，或事件格式尚无法识别
- `unavailable`：缺少版本、数据源或 `jq`，无法检查

`recognized` 只表示核心事件格式可被识别，不代表所有通知场景都经过回归测试。Codex 或 Claude Code 升级后无需手动调整已验证版本上限；若事件格式变化，仍需更新 watcher 的解析逻辑。

### 6. 停止监测

```bash
./bin/ai-assistant-notify stop
```

同样可以只停止一个监听器：

```bash
./bin/ai-assistant-notify stop codex
./bin/ai-assistant-notify stop claude
```

## CLI 参数

```text
./bin/ai-assistant-notify run     [watcher_type]
./bin/ai-assistant-notify start   [watcher_type]
./bin/ai-assistant-notify stop    [watcher_type]
./bin/ai-assistant-notify status  [watcher_type]
./bin/ai-assistant-notify restart [watcher_type]
./bin/ai-assistant-notify doctor
./bin/ai-assistant-notify test-notify
```

- `watcher_type` 支持逗号分隔的名称列表，例如 `codex,claude`，也可单独使用 `all`。`start`、`run`、`stop`、`status` 和 `restart` 省略目标时均读取 `AI_ASSISTANT_NOTIFY_WATCHER_TYPE`。缺失或为空时按 `all` 处理。显式指定目标时以命令行为准
- `all` 展开为当前版本已注册支持的全部监听器，目前为 Codex 和 Claude Code。以后接入并注册其他工具后，`all` 也会包含它们。启动时只启动其中已配置 webhook 的监听器，停止和状态查询覆盖整个注册列表
- `run` 在当前终端前台运行，适合调试
- `start` 在后台启动，并写入 `/tmp/ai-assistant-notify/` 下的 pid 和 lock 文件
- `initializing` 表示监听器正在初始化，`status` 显示 `running` 后即可处理通知。监听器在启动时记录已有会话文件的字节位置，历史状态在对应会话首次追加时恢复。快照之后追加的记录会作为新事件处理
- `stop` 停止选中的监听器；`stop all` 停止当前版本支持的全部监听器，显式指定时无需加载 `.env`
- `status` 查看运行状态、版本、数据源和核心事件兼容性
- `restart` 先停止再启动选中的监听器。修改默认列表只影响后续命令的目标，已在运行且不在新列表中的监听器会继续运行。需要停止它们时可显式指定名称或执行 `stop all`
- `doctor` 检查依赖、配置、监听器脚本和已配置的数据源
- `test-notify` 不依赖监听器进程，直接测试飞书 webhook

### 详细状态

`status` 默认显示运行状态、运行时长、版本、数据源和核心事件兼容性。在 `.env` 中设置 `AI_ASSISTANT_NOTIFY_STATUS_DETAILS=true` 后，`status` 还会显示以下指标：

| 指标 | 含义 |
| --- | --- |
| `Sessions` | 监听器已发现的主会话数。Codex 会在读取会话记录后确认其是否为主会话 |
| `Active turns` | 监听器已识别、仍在进行的轮次 |
| `Pending agents` | 当前活跃轮次中仍在等待的异步子代理数 |
| `Pending waits` | 尚未解决的提问或计划审批数 |
| `Last event` | 最近一次触发通知判断的业务事件及本机时间，涵盖被配置过滤的事件 |
| `Last success` | 最近一次收到飞书成功响应的本机时间 |
| `Send failures` | 当前监听器启动以来，尝试结束后仍发送失败的通知数。同一通知的多次重试合计只计一次 |

`—` 表示该项尚未采集或当前监听器未跟踪。历史文件仍按需恢复，查询详细指标直接读取监听器的运行快照。修改开关后再次执行 `status` 就能切换显示。首次更新到支持详细状态的版本时，已有进程需重新启动才会提供这些指标。

## 配置项

| 变量 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `CODEX_FEISHU_WEBHOOK` | 使用 Codex 时必填 | 无 | Codex 通知的飞书 webhook |
| `CODEX_FEISHU_KEYWORD` | 否 | `Codex提醒` | 拼接在 Codex 消息开头的关键词 |
| `CLAUDE_FEISHU_WEBHOOK` | 使用 Claude 时必填 | 无 | Claude Code 通知的飞书 webhook |
| `CLAUDE_FEISHU_KEYWORD` | 否 | `Claude提醒` | 拼接在 Claude 消息开头的关键词 |
| `AI_ASSISTANT_NOTIFY_WATCHER_TYPE` | 否 | `all` | 五个启停/状态命令省略目标时使用的逗号分隔列表，例如 `codex,claude`。也可单独使用 `all`，空值等同 `all` |
| `FEISHU_NOTIFY_CONNECT_TIMEOUT_SECONDS` | 否 | `5` | curl 连接超时 |
| `FEISHU_NOTIFY_MAX_TIME_SECONDS` | 否 | `15` | 单次请求总超时 |
| `FEISHU_NOTIFY_MAX_ATTEMPTS` | 否 | `3` | 最大尝试次数 |
| `FEISHU_NOTIFY_RETRY_BACKOFF_SECONDS` | 否 | `1` | 线性重试退避基数 |
| `CODEX_NOTIFY_COMPLETE` | 否 | `true` | 是否发送 Codex 完成通知 |
| `CODEX_NOTIFY_QUESTION` | 否 | `true` | 是否发送 Codex 提问通知 |
| `CODEX_NOTIFY_INTERRUPTED` | 否 | `true` | 是否发送 Codex 中断通知 |
| `CODEX_NOTIFY_FAILED` | 否 | `true` | 是否发送 Codex 失败通知 |
| `CLAUDE_NOTIFY_COMPLETE` | 否 | `true` | 是否发送 Claude 完成通知 |
| `CLAUDE_NOTIFY_QUESTION` | 否 | `true` | 是否发送 Claude 提问通知 |
| `CLAUDE_NOTIFY_PLAN_APPROVAL` | 否 | `true` | 是否发送 Claude 计划审批通知 |
| `NOTIFY_QUEUE_MAX_AGE_SECONDS` | 否 | 无限制 | 异步通知超过该年龄后丢弃，单位为秒 |
| `AI_ASSISTANT_NOTIFY_LOG_MAX_BYTES` | 否 | `10485760` | 单个日志文件达到该大小后轮转 |
| `AI_ASSISTANT_NOTIFY_LOG_MAX_FILES` | 否 | `3` | 日志轮转文件保留数量 |
| `AI_ASSISTANT_NOTIFY_STATUS_DETAILS` | 否 | `false` | 是否在 `status` 显示会话、等待和通知发送统计 |

关键词会作为消息前缀发送。飞书机器人如果启用了关键词校验，消息中的关键词必须与机器人配置一致。

## 测试与自检

语法检查、进程管理测试、飞书 mock 测试、Codex watcher 回放测试和 Claude watcher 回放测试：

```bash
./scripts/test.sh
```

如果脚本没有执行权限，可以先运行：

```bash
chmod +x ./bin/ai-assistant-notify ./scripts/test.sh ./scripts/tests/test_*.sh
```

## 排障

先看状态：

```bash
./bin/ai-assistant-notify status
```

再看日志：

- 运行日志：`/tmp/ai-assistant-notify/watch-runtime.log`
- 错误日志：`/tmp/ai-assistant-notify/watch-errors.log`

常见检查项：

- webhook 地址是否正确
- 飞书关键词是否和机器人配置一致
- 对应监听器是否已在 `.env` 中配置 webhook
- `status` 中对应监听器是否显示 `running`
- `status` 的 `Core events` 是否为 `unconfirmed` 或 `unavailable`
- 运行日志里是否出现 `notification sent watcher=codex type=turn_complete`
- 运行日志里是否出现 `notification sent watcher=claude type=turn_complete`、`notification sent watcher=claude type=question_requested` 或 `notification sent watcher=claude type=plan_approval_requested`
- `test-notify` 成功但真实对话没有通知时，优先检查运行日志和会话数据

Claude Code 相关检查：

- `~/.claude/projects/` 是否存在
- 对应项目目录下是否已有 `<session-uuid>.jsonl` 主会话文件
- 是否只看到 `<session-uuid>/subagents/agent-*.jsonl`。这些是子 agent 记录，按设计不会触发通知；子 agent 结束本身只会解除该子 agent 对主会话完成通知的延后
- 运行日志中是否出现 `claude_watcher defer turn_complete`。这表示当前轮仍有异步启动的子 agent 在运行，完成通知被延后
- 预期完成通知但未收到时，确认当前轮是否还有异步启动的子 agent 未结束；全部子 agent 结束后，最终回答到达时才发送完成通知
- 后台 Bash 任务不会延后完成通知，无需把它当作阻塞中的子 agent
- 若某个异步子 agent 没有发出结束记录，当前轮的完成通知会保持延后；发送新的提问会开始新一轮跟踪
- `status` 中 `Claude` 行的数据源是否为 `projects_jsonl`
- `status` 中 Claude 的 `Core events` 是否正常
- 是否在等待权限审批。权限审批弹窗不写入 `AskUserQuestion` 或 `ExitPlanMode` 事件，因此不会通知
- 是否在等待 `AskUserQuestion` 或 `ExitPlanMode`。只有这两种工具等待会触发提问/计划审批通知
- 是否希望不回复时自动继续。可查看 `~/.claude/settings.json` 顶层的 `askUserQuestionTimeout`（也可通过 `/config` 的 “Question auto-continue timeout” 调整）；未配置时默认为 `"never"`，问题会一直等待。该设置仅对终端内带选项的 `AskUserQuestion` 问题生效，不适用于 `ExitPlanMode`、权限审批，且项目级设置无效
- 若 Claude 以纯文本提问并结束回合，只按 `turn_complete` 通知，不要期待 `question_requested`
- 计划审批等待的通知正文只包含项目名，不包含计划正文；若收到 `plan_approval_requested`，请回到对应项目会话确认计划

Codex 相关检查：

- 检查 `~/.codex/sessions/` 下是否已有 `rollout-*.jsonl`
- `status` 中 Codex 的 `Core events` 是否正常
