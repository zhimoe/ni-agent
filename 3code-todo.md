# Ni 从 3code 可借鉴的优化清单（2026-11-30）

> **P0 实现状态（分支 `p0-reliability`）**
>
> - [x] Provider 错误分类、`Retry-After`、jitter、patient retry、重试 UI。
> - [x] 循环/flail 检测：相同调用 + 相同结果，先提示后中止；可在 `settings.json` 的 `loopDetection` 调整。
> - [x] Prompt cache 身份 sidecar + 恢复时前缀变化提示；每次 run 结束显示 token/cache/cost 回执。
> - [x] `/compact`、`/diff` 在 TUI 全屏时轮询按键，支持 Esc 取消并在结束后继续处理已提交的输入。
> - [x] 空回复自动继续：模型返回无文本、无工具的 `stop` 时，自动追加一次内部提示并重试，默认最多 2 次（`emptyReply.maxRetries`）。
> - [ ] 不透明 400 的一次摘要重试；`/mcp login` 仍是终端接管式交互。

从 3code 的视角看 Ni，不建议照搬它的 scrollback-only 和全局状态，也不建议抄它 `api.nim` / `turns.nim` 的单体结构。3code 真正值得学的是三套**运行纪律**：

1. 把 provider/model 差异当**数据**，不要写死在代码里；
2. 为长任务设计**显式协议**（goal / clear / plan / btw）；
3. 所有慢操作和失败都有确定的**异步或恢复路径**。

Ni 的底子其实更好：对象化 runtime、typed events、可注入的 provider/transport、MCP、分支会话。这些不要为了追功能拆掉。

## P0：先补“少烧 token、少卡死”

### 1. Provider 错误分类与智能重试

Ni 现在只按 `429/408/5xx/timeout` 子串判断，指数退避最多 3 次（`src/ni/provider.nim:2310` 附近）。3code 的 `retryCategory` 把错误分成认证、配额、过载、上下文、网络等，解析 `Retry-After`，支持 patient retry（等订阅额度恢复）和网络静默看门狗。

建议：

- 区分“可重试 / 换模型 / 需压缩 / 需用户处理”；
- 解析 `Retry-After`，加 jitter；
- 流式读取增加“N 秒无字节”检测；
- 不透明 400 尝试一次摘要后重发；
- 空回复/length 截断做一次继续或重试。

这类改动小，但直接减少失败轮次和无效 token。

### 2. 循环 / flail 检测

Ni 只有 64 轮上限，模型反复执行同一个失败命令会一直烧到上限。3code 的 flail detector 用工具调用指纹和结果相似度，先注入提示，再升级为中止。

建议在 `agent.nim` 的 tool loop 里加：

- `(工具名, 规范化参数)` 指纹；
- 连续相同失败 / 结果无新增行计数；
- 第一次提醒模型换方法，超过阈值中止当前 run；
- 阈值可配置，默认温和，避免误杀正常重读。

### 3. Prompt cache 身份与用量回执

3code 会把 `prompt_identity` 和 skills 目录持久化，resume 时重建**字节一致**的前缀，保证缓存命中；Ni 的 `runtimeSystemPrompt()` 每轮从当前配置、skills、MCP 重新计算，恢复会话后前缀可能变了。

建议：

- 在 session 里记录 system prompt / 工具 schema / skills 的 hash 或身份；
- resume 时对比，若变化则提示“缓存前缀已变”；
- 每轮结束显示 input/output/cache read/cost 的**回执行**，不只是 footer 累计值。

### 4. 慢命令不阻塞输入

3code 的硬性规则是“系统命令绝不阻塞”，`:btw` 都放 worker 线程。Ni 的 `/compact` 在命令处理里同步跑一次模型调用（`src/ni/tui.nim:1977`），`/diff` 会跑 git，`/mcp login` 会走浏览器 OAuth，这期间输入循环是停的。

建议做一个轻量 `CommandJob` 队列：

- 慢命令返回 job，UI 立即回到输入；
- 进度走 working status，结果作为 transcript 条目落地；
- 支持 Esc 取消；沿用现有 `AgentEvent`/redraw 机制即可。

## P1：补 3code 的“长任务协议”

### 5. Goal mode + verifier

这是 3code 最有辨识度的能力：把目标存进会话，每轮结束用**新上下文**的 verifier 只做一次判定，输入是目标 + 证据（文件变更、命令、测试结果），不信任 agent 自述；不满足就带着反馈继续，满足就退役。目标随 `.3log` 恢复。

Ni 可以做得更干净：

- session 增加 goal 与 goal-check 条目；
- 证据用现有 `workspace_diff.nim`、tool diff、会话工具日志拼；
- verifier 用独立 in-memory 会话或子进程，零工具、一次调用；
- verifier token 计入 ledger，设预算；
- TUI 渲染 `⚑` 目标和 `✓/✗` 判定行。

### 6. clear/handoff 与 plan 工具

3code 的 chunked mode 让模型在阶段末调用 `clear` 并留下交接说明，主动丢弃已用上下文；`update_plan` 把计划变成可勾选清单。

Ni 有 compaction，但那是 harness 主动摘要；建议加两个模型工具：

- `clear`：模型提供 handoff 文本，压缩/重置上下文后继续下一阶段；
- `plan`：持久化 checklist，TUI 渲染进度。

这比让模型一直背完整历史便宜得多。

### 7. `/btw` 侧问

3code 的 btw 用独立上下文回答旁支问题，不污染主会话，token 单独记账。Ni 有分支会话和子 Agent，实现成本不高：

- 从当前 leaf fork 一个内存会话，或复用只读子 Agent；
- 回答以 dim 行落在主 transcript；
- 用量计入回执，不计入主上下文。

## P2：补平台与安全

### 8. 模型能力目录 + 订阅登录

3code 的 862 条 known-good 是 Ni 最缺的经验数据，但不要照抄成代码表。建议：

- 把 context window、max output、vision、reasoning 映射、wire quirks、cache 支持做成 `models.json` 扩展字段；
- 启动时校验，未知组合只警告或用 `--experimental` 放行；
- 按需导入 3code 的 known-good 数据（MIT，注明来源）；
- 订阅 OAuth（ChatGPT / xAI / Google）参考 3code 的 `auth_*`，按各提供商条款实现。

### 9. 内核级沙箱策略

3code 的安全观值得 Ni 认真对待：不问问题、内核执行、allow/deny/ask + 持久授权，默认项目目录可写，常见构建链开箱即用，Windows 也有受限 token。

Ni 现在是 Seatbelt/bubblewrap 两档、Windows 不支持、偏审批。建议：

- 先补策略文件和 `ask` 授权（沿用现有 trust 模型）；
- 再加 Windows 后端；
- 3code 的 `sandwall` 是现成参考，可作为可选依赖，但不必因此放弃 Ni 的零依赖核心。

### 10. ACP + 文档化 SDK

Ni 的 core 不依赖 TUI，比 3code 更适合做这两件事：

- `ni --acp` 接入 Zed/JetBrains/Neovim；
- 提供稳定的 `AgentRuntime` 嵌入 API 和示例，而不是让用户直接 import 内部模块。

### 11. CI + 帧级 PTY 测试

3code 的 TTY 测试是标杆：192 个测试模块、PTY/ConPTY、帧快照和语义 checkpoint。Ni 的 `composeScreen` 是纯函数，做 golden frame 很容易：

- GitHub Actions 矩阵：macOS / Linux / Windows；
- 固定场景帧快照：滚动、sticky prompt、中文、tab、resize、流式尾部；
- 滚轮批处理、resize、取消的 soak 测试；
- 一个可复现的 token/延迟基准。

### 12. 小件

- 未发送草稿持久化（3code 的 draft）；
- `--private` 不落盘模式；
- 跨会话全文搜索（3code `-f`）；
- 工具输出 elision + OSC 8 文件链接 + 展开/折叠；
- retry 倒计时、逐轮 token 回执。

## 不要照搬 3code 的部分

- 进程级全局状态、单进程单 session；
- `api.nim` / `turns.nim` 单体，provider 按 family 字符串分支；
- scrollback-only（Ni 的 alt-screen TUI 是差异化，保留）；
- 无 MCP、无子 Agent 的产品选择；
- 862 条 combo 写死在源码里；
- `.3log` 全量重写（Ni 的追加 JSONL 更合适）；
- 过早引入 C ABI 插件（先把 hooks/MCP/ACP 做好）。

## 如果只做三件事

按投入产出，优先选：

1. **Provider 重试分类 + 循环检测 + cache 身份**——当天到一周内见效，直接省钱、少卡死；
2. **Goal mode + clear/plan**——3code 最有价值的长任务能力，和 Ni 的子 Agent 互补；
3. **沙箱策略 + CI/帧测试**——信任和发布质量，决定 Ni 能不能长期跑在真实项目里。

模型目录和订阅登录是否提前，取决于目标用户：如果大量使用订阅制模型，它应该和 P0 并列，而不是放在 P2。
