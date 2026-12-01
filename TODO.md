# Ni 必补功能

功能差距和版本基线见 [CLI Agent 对比](docs/cli-agent-comparison.md)。

## 0.5.0 后已补齐

- [x] **文件级 Rewind 与 Checkpoint**。`write`/`edit` 记录 before/after 快照，`ni rewind` 按 LCA 撤销/重放文件改动，默认跳过用户后改的文件；支持 `ni log`、`ni checkpoint export/import`、TUI `/rewind` 和 RPC `rewind`。
- [x] **进阶子 Agent**。Markdown profiles（`general`/`explore` 内置，用户与项目目录可扩展）、background 报告、Git worktree 隔离、JSON Schema 结构化报告、context fork，以及权限/工具收紧。子会话持久化并链接父会话。
- [x] **子 Agent 续跑与嵌套**。`send_agent` 可向运行中或已完成的 worker 追加任务；worker 复用原会话和工作区，运行中的任务按顺序续跑。带 `spawn: true` 的 profile 可再派发一层子 Agent，总深度上限为 2，权限和工具继续逐层收紧。
- [x] **不可信内容 taint 与密钥脱敏**。文件、Shell、MCP、子 Agent 和 hook 输出在模型请求中包入 `<untrusted-data>`；常见 token、Bearer 和私钥块在写入会话/事件前替换。实现见 `redaction.nim`、`taint.nim`。
- [x] **Shell hooks v1**。用户级 `user_prompt` / `before_tool` / `after_tool` / `stop` hooks，支持拒绝、结果追加/替换和 stop 继续；受 sandbox、超时、环境白名单和项目信任约束。
- [x] **Goal Mode 与 verifier**。`/goal`、`--goal`、RPC/HTTP/SDK/ACP 入口；goal 状态放 sidecar，零工具 verifier 基于工具、文件和 diff 证据判定，不满足时带反馈继续。
- [ ] **Windows ACP/HTTP 实机验收**。`check_acp.py` 与 `check_http.py` 已去掉 POSIX 专用等待方式，并在 CI 的 Windows runner 中加入入口；仍需在原生 Windows 上确认 ACP 管道、HTTP 端口发现和权限对话框，并记录结果。
- [x] **嵌入 SDK、ACP 与 HTTP**。`src/ni/sdk.nim` 提供无 TTY 的 `NiAgent` facade 和示例；`ni --acp` 同进程协商 ACP v1/v2（Zed 1.30.2 实机验收通过，见 `docs/acp-acceptance.md`）；`ni serve` 提供 loopback HTTP API、SSE 事件 ID/`Last-Event-ID` 重放、每会话 worker、Bearer token、409 busy、权限对话框和优雅关闭。
- [x] **`Ctrl+R` 输入历史搜索**。按内容搜索过去的提示或 `!` 命令。再次按 `Ctrl+R` 查看更早的结果，`Enter` 将选中项带回编辑器，`Esc` 恢复原草稿。
- [x] **普通终端模式**。`--no-alt-screen` 使用终端自己的历史和复制。普通模式可继续使用斜杠命令、多行编辑和 `!`。
- [x] **`!` 命令实时输出**。运行时显示已经输出的内容，结束后保留完整行和退出状态。Shell 别名、`!!` 上下文规则和命令队列继续适用。
- [x] **单次运行轮数**。`--max-turns <N>` 可覆盖默认的 64 轮。到达限制时自动化退出码仍为 `3`，恰好在最后一轮完成时返回成功。
- [x] **工作区 `/diff`**。分组显示当前目录下暂存、未暂存和未跟踪的 Git 改动。
- [x] **对话全文搜索**。`/search [关键词]` 搜索活动分支中保存的消息和工具输出，含压缩前历史，选择后跳转到原文或显示上下文。
- [x] **只读子 Agent**。`--subagents` 启用独立子进程，支持派发、列表、等待和取消。工具范围继承父任务，返回子任务用量，父任务结束时回收运行中的进程。

## 上一轮已补齐

- [x] **工具执行权限**。执行入口校验启用状态。全量禁用、显式名单、MCP 和 deferred 工具发现都遵守同一限制，重载后保留启动选项。
- [x] **文件和网络边界**。只读和工作区可写模式覆盖模型发起的文件工具、Shell 和 stdio MCP。macOS 已验证写入和网络限制，Linux bubblewrap 通过编译检查。Windows 请求受限模式时会报告后端不可用。配置的 HTTP MCP 由 Ni 连接。
- [x] **一致的 UTF-8 与 JSONL**。模型请求、会话、JSONL 事件和 RPC 响应共享编码入口。回归覆盖了非法 UTF-8 的历史工具输出和 RPC Bash。
- [x] **取消与上下文恢复**。模型、重试等待、Shell 和 MCP 调用支持取消。溢出或长度终止时最多压缩重试一次，保留成组的工具调用与结果。
- [x] **恢复会话与分支**。`--continue`、`/resume`、`/tree` 重建历史和模型状态，分支游标可跨进程保存。真实终端验证了搜索第 15 条以外的会话和重启后恢复。
- [x] **Pi RPC 兼容**。补齐模型轮换、重试与 Bash 取消、fork/clone、消息、工具进度、队列、压缩、重试和任务结束事件。同一客户端已对照 Pi 与 Ni 验证消息生命周期和分支命令。
- [x] **MCP OAuth 与连接管理**。支持发现、浏览器 PKCE 登录、Token 保存与刷新、自动重连、逐服务和工具启停，并区分认证、网络和协议故障。覆盖了本地授权服务的端到端测试。

## 第二轮已修复

- [x] **会话 ID**。同一工作区按完整 `--session-id` 继续已有会话，首次使用时创建。旧版本为同一 ID 生成多份日志时，继续最近修改的一份。
- [x] **临时 fork**。`--no-session --fork` 载入源会话的活动分支并在内存中继续。
- [x] **运行结束状态**。print、JSONL 和 RPC 区分完成、截断、轮数上限、模型错误和取消。
- [x] **配置重载**。重载保留显式系统提示、安全模式、资源路径，以及 Skills、模板和上下文文件的发现开关。
- [x] **Pi JSONL 与 RPC 字段**。JSONL 先发 `session` 首帧，RPC 统计提供全会话的分角色计数和活动上下文估算。

## P0 · 修好现有入口

- [x] **0.3.0 会话写入与尾行恢复**。同一保存会话只允许一个 Ni 进程写入，显式 ID 的查找与创建作为一个操作。无换行的有效记录和截断记录都与下一次追加隔开，损坏记录给出文件与行号。
- [x] **0.3.0 启动参数校验**。无效的 `--mode`、`--security`、`--thinking` 和缺值参数在启动模型或 MCP 前失败。
- [ ] **会话恢复的边界**。验证不完整的工具事务，恢复与 fork 时沿父链处理未知条目。
- [ ] **权限和沙箱验收**。明确模型工具、用户 Shell、附件、配置解析和 MCP 管理的权限边界，覆盖授权范围、失败路径与凭据处理。Linux 用实际 bubblewrap 测试，Windows 验证不支持时的提示与退出行为。

## P1 · 日常编程与脚本

- [ ] **Pi 协议验收**。用同一客户端对照 Pi 1.6.0，补内容块边界、取消后的队列、重试与压缩事件。保留现有 Ni 客户端可依赖的字段。
- [ ] **Headless CLI**。支持最终 JSON、Schema、输出文件和运行预算。让手动压缩与模型请求共用取消语义，记录可归因的用量。
- [ ] **Git 编程工作流**。先交付只读 review，再做带预览的跨文件补丁和文件 checkpoint。回滚时识别用户在文件上的后续修改。
- [ ] **只读 Plan Mode**。用工具策略实施只读限制，支持交互提问、计划确认与执行阶段，提供可恢复的任务清单。
- [ ] **跨平台发布与诊断**。为 macOS、Linux 和 Windows 建立构建与运行矩阵，补打包验证、安装、升级、补全、`doctor` 和配置来源诊断。

## P2 · 按使用需求推进

- [ ] **工作区与终端任务**。支持多根目录、托管 worktree、后台 Shell 状态、交互式 PTY 和模型工具日志视图。
- [ ] **可配置扩展**。先支持 Hooks、可复用命令、项目包与版本锁定，再评估完整 Pi 扩展兼容和 CodeMode。
- [ ] **供应商与会话管理**。补原生登录、模型目录刷新、scoped models、故障回退、上下文用量和跨项目搜索、归档、导入导出。
- [ ] **MCP 和集成**。补延迟连接、动态工具、资源模板、结构化结果与能力协商，再提供客户端 SDK 和 ACP。
- [ ] **交互与语义工具**。补键盘选区复制、日志折叠、主题与通用快捷键、图片交互、LSP 与格式化。
- [ ] **长任务与并行**。补子 Agent 续跑、隔离工作树与结果合并，再做持久目标、后台会话和跨进程队列。
- [ ] **浏览器与桌面操作**。Ego Browser 可以先走现有 Skills 和 MCP。桌面操作和子 Agent 的依赖、风险与验收见 [能力评估](docs/agent-capability-evaluation.md)。
