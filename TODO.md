# main 状态与能力缺口

2026-12-02 审计。代码基线为合并后的 `7164bab`。当前源码仍报告 `0.6.0`，`v0.6.0` 标签指向较早的 `1d2fdc5`。使用入口见 [README](README.md)。

## 已可用

| 领域 | main 已有能力 |
| --- | --- |
| 会话与工作区 | Pi v3 JSONL 单写者、尾行修复、分支与恢复、当前对话全文搜索、工作区 `/diff`。支持 Ni `write`/`edit` 的文件回退与 checkpoint 导入导出。 |
| 终端与模型运行 | 全屏和普通终端模式、`Ctrl+R`、实时 `!` 输出、拖选和命令复制。支持轮数上限、错误分类与重试、循环检测、空回复恢复、缓存身份、用量回执。 |
| 长任务与扩展 | 持久 Goal 与零工具 verifier、Shell hooks、工具输出 taint 与已知凭据脱敏。子 Agent 支持 profiles、后台、续跑、有限嵌套、worktree 与结构化报告。 |
| 集成 | Pi 风格 JSONL/RPC、Nim 嵌入 SDK、ACP v1/v2、带权限对话框及有界事件重放的 HTTP/SSE、MCP stdio/HTTP/OAuth。 |
| 平台 | CI 定义 macOS ARM64、Linux x64、Windows x64 矩阵。Windows 打包脚本生成 x64 和 ARM64 便携包。 |

## 验证范围

| 环境 | 结果 |
| --- | --- |
| macOS ARM64 · Nim 2.4.2 · `7164bab` | `nimble test`、SDK 示例编译检查以及 PTY 滚动／拖选、PTY rewind、进阶子 Agent、ACP、HTTP/SSE、Goal/hooks 的独立回归全部通过。 |
| Ubuntu 24.04 ARM64 容器 · Nim 2.4.2 · `7164bab` | 编译、SDK 示例检查、PTY 滚动与 rewind、ACP、HTTP/SSE、Goal/hooks 通过。启用可用的 bubblewrap 命名空间后，Nim 套件仅沙箱测试的 Shell 退出码断言失败。进阶子 Agent 独立脚本有读流超时，见下文。 |
| Windows x64 / ARM64 · Nim 2.4.2 · `7164bab` | 两个目标的 `nim check` 通过。待用实际 Windows 运行当前版本和打包产物。 |
| GitHub Actions · `8b82114` | 合并前远端 `main` 的 macOS ARM64、Linux x64、Windows x64 均通过。此次合并提交仍需在 GitHub 矩阵验证。 [CI 记录](https://github.com/zhimoe/ni-agent/actions/runs/46456132459) |
| 真实编辑器 · `e8e7f83` | 已有 Zed 1.30.2 对话、流式更新、权限批准实测。Neovim 与真实编辑器中的取消、恢复需要补测。 [ACP 验收](docs/lessons/acp-acceptance.md) |

## P0 · 正确性与发布门槛

| 待补 | 证据与验收 |
| --- | --- |
| 会话恢复保留父链 | 已复现。原有用户消息与后续用户消息之间插入 Pi `branch_summary` 后，RPC `get_messages` 只返回后续用户消息。恢复与 fork 要保留穿过未知条目的父链，并对缺失工具结果、未知条目导出和损坏父链分别做回归。 [会话存储](src/ni/session.nim) |
| `ni serve` 启动参数严格校验 | 已复现。`--sandbox read-olny` 仍开始监听，源码回退到 `off`。无效 `--security` 回退到 `balanced`，未知选项被忽略，缺值参数触发运行时错误。所有非法配置都应在绑定端口前报错并非零退出。 [参数解析](src/ni/serve.nim) |
| 回退中断与部分失败恢复 | 代码已写 journal，但 CLI/TUI 发现未完成 journal 时只提示，单文件失败后仍可移动会话游标。用多文件中断或 I/O 失败用例明确恢复流程，核对文件与游标可对账，并保留冲突文件的用户改动。 [回退执行](src/ni/rewind.nim) |
| Linux 沙箱行为与 CI | 配好 bubblewrap 和可用的命名空间后复现测试失败。测试在 `/tmp` 下用 `../shell-outside.txt` 检查工作区外写入。宿主上没有落盘，Shell 却返回 0。bubblewrap 会为沙箱挂载独立的 `/tmp`。将宿主路径拒绝与沙箱临时目录写入分别验收，并覆盖网络、凭据及模型工具、TUI `!`、RPC Bash、附件、配置命令、MCP 和 hooks 的权限路径。 [测试](tests/test_tools_skills_mcp.nim) · [沙箱](src/ni/sandbox.nim) · [CI](.github/workflows/ci.yml) |
| Windows 原生验收 | 用待发布包核对受限模式的错误、ACP 管道、HTTP 端口发现、SSE 和权限卡，并记录原生 CMD/Windows Terminal 的 IME、剪贴板与退出恢复。 [发布验收](docs/lessons/release-checks.md) |
| 进阶子 Agent 测试稳定性 | Linux 上原脚本在等待第二轮 `agent_end` 时超时。诊断副本改用后台线程逐行读取后，同一个二进制连续通过三次。将脚本的 `select` 加缓冲读法替换为可移植的行读取，并按 JSON 事件类型等待。 [进阶子 Agent 脚本](tests/check_subagent_advanced.py) · [ACP 脚本的行读取](tests/check_acp.py) |

## P1 · 编程与自动化

| 待补 | 验收重点 |
| --- | --- |
| Pi 协议精确对照 | 固定 Pi 版本和客户端验证内容块边界、abort 后的队列、重试、压缩和扩展事件。保留已公开字段。 |
| Headless 结果与预算 | 提供最终 JSON、Schema、输出文件、总时限及用量预算。验证普通回复、截断、取消和超过预算的退出与输出。 |
| Git 评审和跨文件修改 | 增加只读 review、基线选择与带文件行号的结构化 findings。补多文件补丁预览及部分失败处理。 |
| 计划与阶段交接 | 只读 Plan Mode 通过工具策略约束。计划和清单可恢复，批准后再切换到执行。评估附带未完成项的模型主动 handoff。 |
| HTTP 与编辑器生命周期 | 慢 SSE 客户端可能遇到推送队列溢出，旧游标也可能超出历史窗口。补显式重同步契约，验证取消、恢复、关闭及权限响应在真实编辑器中的行为。 [SSE 实现](src/ni/serve.nim) · [ACP 验收](docs/lessons/acp-acceptance.md) |
| 诊断与发布 | 加入 `doctor`、配置来源、Shell 补全，验证可复用的打包与安装路径。统一披露 Linux 沙箱依赖和 Windows 平台能力。 |

## P2 · 按使用需求推进

- **权限、模型与扩展**。细粒度 allow/ask/deny 规则、Windows 进程沙箱、模型目录刷新与原生登录、跨请求用量归因、可复用命令及资源包锁定。
- **MCP**。延迟连接、动态工具列表、资源模板、结构化结果保真和能力协商。保留已有 OAuth 和 deferred 工具覆盖。
- **会话与并行**。跨工作区搜索、归档、独立侧问、主会话多根目录、跨进程后台任务、交互式 Shell PTY、子 Agent worktree 结果整合。
- **交互与语义工具**。键盘选区复制、工具日志折叠、主题与通用快捷键、剪贴板图片、LSP 与格式化。
- **浏览器与桌面**。先实测 Ni 的可选 Skill/MCP 接入，再评估结构化浏览器和桌面操作。 [集成调研](docs/research/agent-integrations.md)
