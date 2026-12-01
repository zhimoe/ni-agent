# Ni 路线图：文件级 Rewind、子 Agent 进阶、ACP/HTTP 与可嵌入 SDK

> 状态：设计提案，2026-12-01  
> 范围：只讨论方案与影响，不包含本次实现。  
> 相关代码：[会话树](../src/ni/session.nim)、[工具](../src/ni/tools.nim)、[子 Agent](../src/ni/subagents.nim)、[Agent 运行时](../src/ni/agent.nim)、[RPC](../src/ni/rpc.nim)、[TUI](../src/ni/tui.nim)。

## 0. 总结与建议顺序

| 能力 | 用户价值 | 核心改动 | 复杂度 | 建议阶段 |
|---|---|---|---|---|
| 文件级 rewind / checkpoint | 回滚对话的同时恢复文件；可分享、可复现 | 文件快照 sidecar、会话事件关联、rewind 引擎 | M–L | 第 1 阶段 |
| 可嵌入 SDK + ACP | 编辑器、Web、脚本和第三方程序复用同一内核 | core facade、事件协议、ACP adapter | M | 第 2 阶段 |
| 子 Agent profiles / 后台 / worktree / 结构化报告 | 并行调研、隔离实现、可编排的报告 | 子 Agent manager、worker 协议、profile 系统 | L | 第 3 阶段 |
| HTTP API + Web UI | 本地/远程 API、浏览器界面、自动化 | HTTP/SSE server、会话并发、认证 | M–L | 第 4 阶段 |

建议顺序：**文件级 rewind → SDK/ACP → 子 Agent 进阶 → HTTP API/Web UI**。

理由：

1. rewind 会改变会话持久化的边界，越早做越能避免后面再迁移数据；子 Agent 的 worktree/文件变更也可以复用同一套快照。
2. SDK 和 ACP 主要是对现有对象化 runtime 的封装，风险相对低，但能尽早验证“核心是否真的与 TUI 解耦”。
3. 子 Agent 的 manager、background、worktree、结构化报告是跨会话、跨进程的生命周期改造，放在会话/事件模型稳定之后。
4. HTTP API 需要先解决并发、认证、SSE 和进程内多会话，放在 SDK 之后最自然。

如果只有一个人开发，可以按 1 → SDK/ACP → 2 → HTTP 串行；如果有并行能力，1 和 SDK 可以同时推进。

---

## 1. 文件级 Rewind / Checkpoint

### 1.1 含义

现在 Ni 的会话是一棵 Pi v3 JSONL 树：可以切分支、恢复历史对话，但**文件不会跟着回退**。用户把对话切回三条消息前，工作区仍然是当前状态；模型之前改坏的文件不会自动恢复。

文件级 rewind 要做的是：

- 每次 `write` / `edit` 实际改变文件时，记录**修改前**和**修改后**的完整内容快照。
- 快照绑定到会话树上的具体 entry，而不是绑定到整个进程。
- `/rewind <entry>` 同时做两件事：
  1. 把对话的 leaf 移到目标 entry；
  2. 撤销目标之后旧分支上的文件修改，重新应用目标分支自己的修改。
- 下一条用户消息从目标 entry 继续，形成新分支。
- 可选地，把会话树 + 文件快照导出为 checkpoint，在另一台机器导入继续。

它不是 git 的替代品，也不是整个工作区的快照；只覆盖 **Ni 自己通过 `write` / `edit` 写过的文件**。

### 1.2 使用场景

- 模型一次重构把多个文件改坏：回退到重构前的 entry，文件恢复，再换一种方案。
- 两条实现路线对比：在同一个 entry 上做 A 方案，rewind 回起点，再做 B 方案；文件也回到起点。
- 长会话中误删/误改：不必切到终端用 git 或手动还原。
- 复现问题：把会话和文件快照一起导出，别人导入后从同一状态继续。
- 子 Agent 并行修改后，父会话 rewind 时恢复子 Agent 改过的文件（第 3 阶段能力）。
- 与 `/tree`、`/fork`、`/search` 组合使用：先定位历史 entry，再 rewind 到那里。

### 1.3 当前 Ni 的实现边界

- [session.nim](../src/ni/session.nim) 使用 Pi v3 JSONL 树：`SessionEntryKind` 包括 `message`、`model_change`、`thinking_level_change`、`compaction`、`session_info`、`label`；`branchTo` 只移动 leaf，`.leaf` sidecar 保存分支游标。
- `activeBranchEntries` 从 leaf 沿 `parentId` 回溯；`buildActiveContext` 只重建消息。
- `write` / `edit` 在 [tools.nim](../src/ni/tools.nim) 中直接 `writeFile`，只产生文本 diff，不保存修改前内容。
- `/tree`、`/fork`、`/clear`、`/resume` 存在，没有 `/rewind`。
- 会话写入是追加式 JSONL；工具结果写入后才返回 entry id（目前 `appendObservedMessage` 不返回 id，需要扩展）。
- `workspace_diff.nim` 只能看当前工作区 diff。
- Shell 命令、MCP 远端工具、外部编辑器对文件的修改没有统一拦截点。

### 1.4 目标行为

CLI：

```sh
ni log                                  # 显示当前会话的 entry 树
ni rewind                               # 选择当前会话的最近 entry
ni rewind <entry-id>                    # 对话 + 文件
ni rewind <entry-id> --no-files         # 只动对话
ni rewind <entry-id> --force            # 覆盖用户之后手动改过的文件
ni rewind <entry-id> --dry-run          # 只显示将恢复/删除的文件
ni checkpoint export <session> <dir>
ni checkpoint import <dir> [--session-dir <dir>]
```

TUI：

```text
/rewind                 # 选择器：entry、时间、摘要、将影响的文件数
/rewind <id>            # 直接执行
```

确认页至少展示：

- 目标 entry 的时间、模型、用户消息摘要；
- 将恢复/删除的文件列表；
- 检测到“用户在 Ni 之后又改过”的文件，默认跳过；
- 是否同时移动对话。

语义细节：

- 目标 entry 可以是当前分支上的祖先，也可以是另一条分支上的 entry。
- 旧 head 到目标之间：按从新到旧撤销文件变更。
- 目标如果不在旧 head 的祖先链上：先撤销到两者的最近公共祖先（LCA），再应用 LCA 到目标之间的文件变更。
- 文件恢复后，`session.branchTo(target)`，下一条 prompt 从目标分支继续。
- 用户手动改过的文件：比较当前内容与记录中的 `after` 哈希；不一致时跳过并报告，`--force` 才覆盖。
- 路径限制在会话 cwd 和已授权的 write roots 内；解析 symlink 后越界则拒绝。
- Shell 命令修改的文件明确不追踪；UI 和文档都要说明。
- 子 Agent 的文件变更在后续阶段纳入；第一阶段只处理主会话的 `write` / `edit`。

### 1.5 数据模型

#### 推荐方案 A：Pi JSONL 不变，文件快照放 sidecar

```text
<session>.jsonl
<session>.jsonl.leaf
<session>.jsonl.files/
  index.jsonl
  blobs/<sha256>
```

`index.jsonl` 每行一条：

```json
{
  "version": 1,
  "entryId": "a1b2c3d4",
  "toolCallId": "call_123",
  "tool": "edit",
  "path": "src/ni/agent.nim",
  "before": "sha256:...",
  "after": "sha256:...",
  "existedBefore": true,
  "existedAfter": true,
  "mode": 420,
  "bytes": 1234,
  "ts": "2026-12-01T..."
}
```

- `before` / `after` 是内容哈希，实际内容在 `blobs/` 中按哈希去重。
- 文件不存在用 `existed=false` + 空哈希表示；删除操作也能表达。
- 目录、二进制文件都按字节保存；大文件设上限（建议 8 MiB/文件，总配额可配置），超限记录 `skipped`，rewind 时明确报告。
- 快照在工具执行前/后读取；blob 先落盘，再追加 session entry，最后写 index。崩溃时最多留下孤儿 blob，后续可清理。
- `index.jsonl` 以 entryId 为键；分支关系仍由 session JSONL 的 `parentId` 决定，不复制树结构。

优点：

- 不改变 Pi v3 会话格式；Pi 仍能读取对话和分支。
- 快照体积与 JSONL 解耦；大文件不会把日志撑爆。
- Ni 可以独立实现 rewind/checkpoint，不依赖 Pi 的扩展机制。

缺点：

- sidecar 与 JSONL 是两份数据，需要一致性维护。
- Pi 用户拿不到文件 rewind；只有 Ni 能解释 sidecar。
- 导出/导入必须成对搬运。

#### 备选方案 B：新增 `file_change` session entry

在 JSONL 中增加 Ni 自定义 entry 类型，记录路径和 blob 哈希。优点是 rewind 完全沿会话树走，天然可回放；缺点是 Pi 可能不认识该类型，跨工具兼容性下降。

**建议采用方案 A**，把 Pi 兼容放在第一位；方案 B 只在确认 Pi 侧能安全忽略未知 entry 后再考虑。

#### 哈希算法

Nim 标准库目前有 `std/sha1` 和 `std/md5`，没有开箱即用的 SHA-256。建议：

- 首选实现一个小型纯 Nim SHA-256（或引入经过审计的最小实现），用于内容寻址；
- 如果第一阶段要极简，可暂用 SHA-1，但在文档中明确它只用于本地去重，不作为安全校验；
- 不直接用 `hash()`（Nim 整数哈希）作为跨进程/跨机器的内容标识。

### 1.6 捕获架构

不希望在每个工具里复制一遍文件读写逻辑。建议在工具元数据和 Agent loop 上做统一捕获：

1. 扩展 `AgentTool`（[tools.nim](../src/ni/tools.nim)）：

```nim
type
  MutationPathProc* = proc(args: JsonNode, ctx: ToolContext): seq[string] {.closure.}

  AgentTool* = object
    # 现有字段...
    mutationPaths*: MutationPathProc   # write/edit 返回目标路径；只读工具为 nil
```

2. `write` / `edit` 提供 `mutationPaths`：

- `write`: `args{"path"}`
- `edit`: `args{"path"}`
- 未来的 `apply_patch`、内置移动/删除工具也声明自己的路径。
- MCP 工具默认不声明，除非显式配置。

3. Agent loop 在 `invokeTool` 前后：

```text
paths = tool.mutationPaths(args, ctx)
before = snapshot(paths)          # 读取内容、存在性、mode
outp = tool.execute(args, ctx)
after = snapshot(paths)
if before != after:
    record(entryId, toolCallId, tool, path, before, after)
```

4. 需要把 `appendObservedMessage` 改为返回 entry id，或让 Agent loop 在追加工具结果后读取 `session.leafId`，作为快照索引键。

5. 快照失败不能影响工具结果：记录诊断，继续执行；rewind 时把该 entry 标记为“快照不完整”。

6. 并发：当前主 Agent 的工具调用是顺序的；子 Agent 是独立进程/独立 session，不共享主进程文件快照。worktree 子 Agent 的路径隔离由 worktree 本身保证。

### 1.7 Rewind 算法

```text
oldHead = session.leafId
target  = 目标 entry
lca     = commonAncestor(oldHead, target)

undo = fileChangesOnPath(oldHead -> lca)   # 不含 lca，按时间从新到旧
redo = fileChangesOnPath(lca -> target)    # 含 target，按时间从旧到新

for change in undo:
    current = read(change.path)
    if current.hash != change.after and not force:
        skip(change.path); report
    else:
        restore(change.before)   # 不存在则删除

for change in redo:
    restore(change.after)

session.branchTo(target)
restoreTranscript()
```

同一个路径在 undo/redo 中可能出现多次。建议先按路径折叠为“净变化”：

- 对每个路径，取 undo 段最早的 `before` 和 redo 段最晚的 `after`；
- 用户修改检测仍以 undo 段最后一次记录的 `after` 为基准；
- 折叠可以减少中间态写入和崩溃窗口。

执行顺序与原子性：

- 单文件用“临时文件 + rename”写入，尽量保留 mode。
- 多文件无法做到真正原子；建议先写 rewind journal（目标 entry、待处理路径、已完成路径），崩溃后下次启动可以提示恢复或重试。
- 默认先 `--dry-run` 预览，再确认执行；TUI 确认页显示文件数。

安全约束：

- 不恢复会话 cwd / write roots 之外的路径；
- 拒绝路径穿越和指向外部的 symlink；
- 不恢复凭据目录、`.git` 内部文件（除非当前 security policy 明确允许写）；
- 记录的是“Ni 写过的内容”，不是任意文件系统快照；用户要理解这一点。

### 1.8 TUI / CLI / RPC

TUI：

- `/rewind` 复用现有选择器组件（`selectSearchableOption` / `promptQuestionWidget`），展示 entry 列表和文件变更摘要。
- 选择后先显示确认页；`Esc` 取消；执行时暂停 dock，完成后 `restoreTranscript` 并打印摘要。
- 如果会话有未提交的草稿，rewind 不应清空编辑器；只重置会话和文件。
- `/tree` 仍然只切对话；`/rewind` 是“对话 + 文件”的显式操作，避免误伤。

CLI / 自动化：

- `ni rewind` 在无 TTY 时要求显式 entry id，或使用 `--to <id>`；不要默认选最近 entry 造成危险操作。
- `ni --mode json/rpc` 增加 `rewind` 命令或方法；返回恢复/跳过/失败的路径列表。
- 所有模式共享同一个 rewind engine，不要只在 TUI 实现。

### 1.9 Checkpoint 导出/导入

第一阶段建议使用**目录 bundle**，不引入压缩依赖：

```text
checkpoint-dir/
  session.jsonl
  session.jsonl.leaf
  files/index.jsonl
  files/blobs/<hash>
  manifest.json
```

`manifest.json` 记录：

- checkpoint 格式版本、Ni 版本、创建时间；
- session id、cwd、entry 数、head；
- blob 清单与哈希、总大小；
- 子 Agent session 列表（后续阶段）；
- 不包含 auth/credentials。

导入：

- 校验 manifest 版本、blob 哈希、路径是否安全；
- 复制到 sessions 目录，保留 session id 或按需重命名；
- 不覆盖已存在的同名 session，除非 `--force`；
- Pi 仍可读取其中的 `session.jsonl`，但文件快照只有 Ni 能用。

如果以后需要“单文件 checkpoint”，再考虑 tar/zip 或 JSON+base64；不要在零依赖阶段强行塞一个压缩库。

### 1.10 测试与验收

单元测试：

- `write` 创建新文件、覆盖已有文件、`edit` 修改；
- 同一路径多次修改的 blob 去重；
- 分支 A/B：LCA 计算、undo/redo 顺序；
- 用户手动改文件后的 skip / `--force`；
- 删除文件、文件不存在、目录、二进制、大文件 skip；
- 路径越界、symlink 越界、凭据目录拒绝；
- `--no-session` 不写快照；
- Pi session 没有 sidecar 时正常加载。

集成测试：

- CLI `ni rewind <id> --dry-run` 输出正确；
- `--mode json/rpc` 的 rewind 响应字段；
- TUI `/rewind` 的 PTY 流程（确认、取消、恢复后画面）；
- checkpoint export/import 后继续 prompt；
- 崩溃注入：中途 kill，下次启动能报告/恢复 journal。

验收标准：

- 在任意分支上 rewind 后，文件和 active context 都对应目标 entry；
- 用户之后手动改过的文件不会被静默覆盖；
- session JSONL 仍能被 Pi 读取；
- 没有 sidecar 的旧会话不报错，只是不具备文件回滚能力；
- 1,000 次小文件写入后，索引与 blob 不重复膨胀；rewind 100 个文件在可接受时间内完成。

### 1.11 风险与开放问题

- **存储增长**：需要 blob GC/保留策略（按 session 删除、按时间清理、checkpoint 引用计数）。
- **一致性**：JSONL、index、blob 三者的崩溃顺序需要明确规定；建议 blob → entry → index。
- **哈希算法**：SHA-256 实现成本 vs SHA-1 的本地使用；需要安全评审。
- **原子性**：多文件 rewind 失败后的恢复语义。
- **范围预期**：shell/MCP 写文件不追踪，用户可能误以为 rewind 能恢复一切；UI 必须明确。
- **子 Agent/ worktree**：它们的文件修改何时纳入、如何与父会话 rewind 联动。
- **Pi 兼容**：sidecar 方案不影响 Pi，但 Pi 用户看不到文件快照；是否需要在 Pi 格式外提供导出说明。

---

## 2. 子 Agent：Profiles、后台、Worktree、结构化报告

### 2.1 含义

把现有“只读、一次性、父进程内轮询”的子 Agent 扩展成可配置、可后台运行、可隔离工作区、可返回结构化结果的多 Agent 系统。

四个能力分开看：

1. **Profiles**：用 Markdown + frontmatter 定义子 Agent 的角色、工具、权限、模型、预算、是否可再派生子 Agent。
2. **Background**：父 Agent 不必等待子 Agent 完成；子 Agent 在后台跑，报告稍后送达。
3. **Worktree**：子 Agent 在独立 git worktree 中工作，不直接污染父工作区；适合并行写操作。
4. **Structured reports**：父 Agent 可以要求子 Agent 按 JSON Schema 返回结果，便于程序化汇总。

### 2.2 使用场景

- **探索型**：`explore` profile，只读 `read/grep/find/ls`，快速定位代码；模型便宜、预算低。
- **审查型**：`reviewer` profile，只读 + 固定输出 schema（findings 列表），用于 code review。
- **实现型**：`implementer` profile，在独立 worktree 改代码，返回分支、提交、diff stat。
- **测试型**：`tester` profile，在 worktree 里跑测试，返回结构化失败列表。
- **后台调研**：父 Agent 继续和用户对话，后台子 Agent 查资料/跑长测试，完成后以报告形式回到上下文。
- **并行方案**：多个 worktree 子 Agent 同时尝试不同实现，父 Agent 汇总 diff 后选择。
- **自动化编排**：SDK/HTTP 调用方要求 JSON 结果，用于 CI 或外部工作流。

### 2.3 当前 Ni 的实现

- `--subagents` 开启；[subagents.nim](../src/ni/subagents.nim) 的 `SubagentPool` 是 **per-run** 的。
- 每个子 Agent 是一个独立子进程（[subagent_worker.nim](../src/ni/subagent_worker.nim)），stdin/stdout 传 JSON 帧。
- 当前只读工具：`read/grep/find/ls`；最多 4 并发、12 个/父 run、2 分钟、8 轮。
- 结果只有文本 + usage/turns/stopReason；没有 profile、后台、worktree、schema。
- 父 run 结束 `pool.close()`，子进程全部结束；后台能力需要改变生命周期。

### 2.4 目标接口

工具参数（示意）：

```json
{
  "agent": "explore",
  "task": "Find where retry classification is implemented",
  "description": "find retry logic",
  "background": false,
  "context": "fresh",
  "isolation": "none",
  "output_schema": { "type": "object", "required": ["findings"] }
}
```

工具集合：

- `spawn_agent`：启动一个子 Agent。
- `list_agents`：列出运行中/已完成任务、profile、状态、tokens、worktree。
- `wait_agent`：等待指定任务并取报告（前台）。
- `send_agent`：向运行中的子 Agent 追加消息。
- `stop_agent`：取消一个子 Agent。
- TUI `/agents`：列表、查看日志、停止、清理 worktree。

Profile 文件：

```text
~/.pi/agent/agents/*.md
<project>/.pi/agents/*.md        # 需要项目 trust
```

```markdown
---
description: Reviews a diff for correctness bugs
tools: [read, grep]
mode: read-only
model: deepseek/deepseek-reasoner
thinking: high
maxTurns: 30
spawn: false
network: false
context: fresh
isolation: none
outputSchema: ./schemas/review.json
---
You review; you never edit. Quote lines you rely on.
```

内置 profile：

- `general`：继承父工具/模型/权限。
- `explore`：只读搜索，禁止写；在工作区外也只写临时目录（如果启用 shell）。

### 2.5 架构方案

#### 2.5.1 Profile 加载与校验

新增 `subagent_profiles.nim`：

- 复用/抽取 [skills.nim](../src/ni/skills.nim) 的 frontmatter 解析逻辑，避免重复实现 YAML 子集。
- 校验：
  - `description` 必填；
  - `tools` 只能收窄父工具，允许 `mcp__server__*` 形式；
  - `mode` 不能比父级更宽；
  - `model` 必须能解析；
  - `maxTurns` 有上限；
  - `outputSchema` 必须是合法 JSON，最好只支持 JSON Schema 的常见子集。
- 项目 profile 仅在项目信任后加载；profile 不能扩大父级权限。
- 诊断进入启动 banner / `/agents`，不静默忽略。

#### 2.5.2 Manager 生命周期

当前 `SubagentPool` 由 `runPrompt` 创建和关闭；后台能力要求把它提升为会话级：

```text
AgentRuntime
  └── SubagentManager
        ├── profiles
        ├── jobs: Table[jobId, SubagentJob]
        ├── foreground waiters
        └── background report queue
```

- `SubagentManager` 随 `AgentRuntime` 创建，跨多个 `runPrompt` 存活。
- 前台任务：父 run 内等待，可被父 abort 取消。
- 后台任务：父 run 结束后继续；完成时把报告追加到父 session（作为一条 harness report message/notice），下次 prompt 前可见。
- **进程退出**：当前 worker 通过监视父 stdin 退出；后台任务默认不跨 Ni 进程退出。若要做“退出后继续”，需要独立守护进程/持久化 job 状态，建议不在第一阶段。
- TUI/readline 模式通过 `onIdleTick`/事件循环 poll manager；JSONL/RPC 需要显式事件。

#### 2.5.3 Worker 通信

父进程通过 stdin 写入一条 `SubagentRequest` JSON。worker 通过 stdout 返回帧，每个进程可接收后续 `followup` 帧：

```json
{"type":"ready","profile":"explore","sessionId":"child-session-id","sessionPath":"..."}
{"type":"usage","turns":3,"usage":{...}}
{"type":"result","profile":"explore","turns":5,"usage":{...},
 "stopReason":"stop","output":"...","error":"","schemaError":"",
 "structured":{...},"sessionId":"child-session-id","sessionPath":"..."}
```

请求包含任务、profile、cwd、模型与访问信息、thinking、安全模式、工具白名单、轮数/超时、输出 schema、会话位置、context 模式和嵌套深度：

```json
{
  "task": "...",
  "profile": "explore",
  "cwd": "...",
  "model": {...},
  "thinking": "high",
  "security": "readOnly",
  "tools": ["read","grep"],
  "maxTurns": 8,
  "timeoutSeconds": 120,
  "contextMode": "fresh",
  "outputSchema": {...},
  "parentSessionPath": "...",
  "depth": 1
}
```

父进程还必须校验帧大小、工具白名单和结果 schema；worker 不能自行扩大权限。

#### 2.5.4 权限收窄

子 Agent 的有效权限：

```text
mode       = stricter(parent.mode, profile.mode)
tools      = parent.activeTools ∩ profile.tools
writeRoots = parent.writeRoots ∩ profile.writeRoots
network    = parent.network && profile.network
model      = profile.model ?? parent.model
maxTurns   = min(parent剩余预算, profile.maxTurns, 全局上限)
depth      = parent.depth + 1; 超过 maxDepth 拒绝
```

- 审批请求回到父 UI/ACP/HTTP，标注 agent 名称和任务摘要。
- 子 Agent 不能启动超过父级权限的子 Agent。
- 费用/ token 进入父 run 的 ledger；后台任务单独记录，完成后汇总。
- 取消父 run 时，前台子 Agent 取消；后台子 Agent 是否取消由策略决定（默认后台不随父 run 取消，但可 `/agents stop`）。

#### 2.5.5 Worktree

- 父进程在 `agentDir/worktrees/<session>/<job>` 下执行 `git worktree add`，分支名 `ni/<sessionId>/<jobId>`。
- 子 Agent 的 `cwd` 设为 worktree；安全策略 write roots 设为该 worktree。
- 完成后：
  - 无变更：移除 worktree 和分支；
  - 有变更：保留 worktree，报告 branch、commits、diff stat；父 Agent/用户决定 merge/cherry-pick；
  - `/agents cleanup` 或任务完成策略负责清理。
- Windows 需要 Git for Windows；没有 git 时 profile 的 `isolation: worktree` 失败并回退/报错，不能静默改成直接写父工作区。
- worktree 里子 Agent 的文件修改也应记录快照；父会话 rewind 时，需要沿 subagent 链接恢复（依赖第 1 阶段扩展）。

#### 2.5.6 结构化报告

- `outputSchema` 支持 JSON Schema 常见子集：type、properties、required、items、enum、additionalProperties。
- 子 Agent 最终输出要求是 JSON；worker 解析并校验：
  - 成功：`result.structured` 返回对象；
  - 失败：把校验错误发回子 Agent 重试一次；仍失败则 `result.error`，父 Agent 决定是否接受文本。
- 父工具结果同时包含 `output`（文本）和 `structured`（JSON），TUI 可折叠展示。
- 报告加 taint/来源标记，避免子 Agent 输出被当成系统指令（参考 oi 的 `<untrusted-data>` 思路）。
- schema 不应允许无限深度/巨大数组；设置大小上限。

#### 2.5.7 Context fork

- `context: fresh`：子 Agent 只看到 task + profile instructions。
- `context: fork`：从父会话当前 leaf 复制 active context（消息、工具调用/结果配对、压缩摘要），再加 task。
- 需要定义一个明确的切点：建议在父的 spawn 工具调用之前，避免把“正在等待子 Agent”的未完成状态复制进去。
- fork 的 token 成本高，profile 应显式声明是否允许；默认 fresh。
- fork 子 Agent 的 system prompt/工具 schema 可以不同，不能假设前缀缓存命中。

### 2.6 影响

正面：

- 子 Agent 从“只读工具”升级为可编排的角色系统。
- worktree 让并行写操作可控，避免互相覆盖。
- 后台运行提升长任务体验。
- 结构化报告让 SDK/HTTP/CI 能可靠消费结果。

代价/风险：

- 生命周期从 per-run 变成 session 级，需要处理进程、取消、清理、退出。
- 并发子 Agent 会放大 token 成本和文件冲突风险。
- Worktree 依赖 git，Windows/无 git 场景需要降级。
- 权限收窄、审批路由、结果 taint 都需要严格测试。
- 子 Agent 的 session 链接、文件快照、rewind 跨会话一致性复杂。
- 后台报告进入父上下文会改变缓存前缀，需要策略（只在空闲/下一轮注入，或作为 out-of-band 通知）。

### 2.7 测试与验收

- profile 发现、frontmatter 校验、项目 trust 门控。
- 权限只能收窄：父 read-only 时子不能写；profile 声明写但父只读时拒绝。
- 后台任务：父 run 结束后继续、报告送达、`/agents stop` 能取消。
- worktree：创建/清理/有变更保留、分支命名、diff stat、无 git 报错。
- 结构化报告：合法 schema、非法输出重试、超大输出拒绝。
- context fork：消息配对、工具结果、压缩摘要正确。
- 并发上限、max depth、预算、父取消传播。
- Windows/Linux/macOS 子进程与路径测试。

---

## 3. ACP / HTTP API 与可嵌入 SDK

### 3.1 含义

把 Ni 的核心从“只能通过 TUI/RPC 使用”变成稳定的多前端内核：

```text
                 ┌──────────── TUI（现有）
                 ├──────────── print / JSONL / Pi RPC（现有）
Ni Core ─────────┤
（AgentRuntime） ├──────────── ACP adapter（编辑器）
                 ├──────────── HTTP + SSE（Web/自动化）
                 └──────────── Nim SDK / 第三方嵌入
```

三者共享同一套会话、工具、权限、模型、子 Agent 和事件；区别只在传输和 UI。

### 3.2 使用场景

- **编辑器**：Zed、JetBrains、Neovim 通过 ACP 连接 Ni，获得流式回复、工具调用、权限确认、会话恢复。
- **Web/远程**：本地浏览器 UI；或在可信网络中让另一台机器/手机访问；CI 服务通过 HTTP 驱动。
- **自动化**：脚本创建 session、发 prompt、订阅 SSE、取消、读取结果。
- **嵌入**：其他 Nim 程序把 Ni 作为库使用（桌面应用、内部工具、测试 harness）。
- **多会话**：同一进程内多个独立会话并行，适合 daemon/SDK。

### 3.3 当前 Ni 的状态

- [agent.nim](../src/ni/agent.nim) 的 `AgentRuntime` 已经是对象化的：`cfg`、`providerRegistry`、`toolRegistry`、`mcpManager`、`security`、`session`、`currentModel`、`runPrompt`、事件回调。
- [tui.nim](../src/ni/tui.nim) 负责 TUI 和大部分交互命令；`DockViewport` 与 TUI 强绑定。
- [rpc.nim](../src/ni/rpc.nim) 提供 Pi 兼容的 stdio JSONL RPC，但仍是单进程、单主会话风格。
- `--mode json`、`--print` 是单向输出。
- 没有 ACP、HTTP server、Web UI、公开 SDK 文档。
- 全局状态：TUI 的 `activeRunAbort`、`herdr` reporter 等不应进入 SDK；`agent.nim` 本身比较干净，但依赖 `mcp`/`trust`/`config` 的初始化较重。

### 3.4 可嵌入 SDK

#### 3.4.1 目标 API

新增 `src/ni/sdk.nim`（或 `src/ni/core.nim` + thin SDK facade），只暴露稳定类型：

```nim
type
  NiAgentOptions* = object
    cwd*, agentDir*: string
    model*: string
    thinking*: ThinkingLevel
    tools*: seq[string]
    security*: SecurityMode
    sessionPath*: string
    resume*: bool
    maxTurns*: int
    subagents*: bool

  NiAgent* = ref object
    # 内部持有 AgentRuntime、SessionManager、MCP、配置

  NiEvent* = object
    kind*: AgentEventKind
    text*: string
    toolName*: string
    usage*: Usage
    # ...

proc newNiAgent*(opts: NiAgentOptions): NiAgent
proc prompt*(a: NiAgent; text: string; onEvent: proc(ev: NiEvent); abort: AbortFlag = nil): AgentMessage
proc promptAsync*(a: NiAgent; text: string; onEvent: ...): NiTurnHandle
proc interrupt*(a: NiAgent)
proc close*(a: NiAgent)
proc sessionId*(a: NiAgent): string
proc sessionPath*(a: NiAgent): string
proc loadSession*(a: NiAgent; path: string)
proc forkSession*(a: NiAgent; entryId: string): NiAgent
proc setModel*(a: NiAgent; providerModel: string)
```

要求：

- **不 import tui/editor/terminal_io**；SDK 可以在无 TTY 环境运行。
- 不在模块级保存会话状态；每个 `NiAgent` 独立。
- 事件类型稳定、可序列化；错误用异常/错误字段明确区分。
- `prompt` 阻塞，`promptAsync` 用线程或 async 包装；线程安全边界写清楚。
- 会话加载/恢复、MCP、skills、prompt templates、security 与 CLI 行为一致。
- 版本号/兼容策略：SDK API 走 semver；新增字段优先，破坏性变更升 major。
- 示例：`examples/embed_ni.nim`，CI 编译并跑一个 mock provider 的最小用例。

#### 3.4.2 为什么 Ni 适合先做 SDK

- `AgentRuntime` 已经是对象，不是全局单例；
- `provider`/`transport`/`sandbox` 已可注入；
- 子 Agent 是独立进程，不依赖 TUI；
- SDK 可以先把 TUI 的 `runAgentTurnDocked` 逻辑抽成 `AgentRunner`，TUI 只是事件消费者。

主要工作不是“造 runtime”，而是**清理初始化、事件、错误和生命周期**，并写文档/示例。

### 3.5 ACP adapter

#### 3.5.1 协议形态

- stdio 上的 JSON-RPC（与 RPC 类似，但方法/通知按 ACP 规范）。
- 入口：`ni --acp`；不启动 TUI；stdout 只输出协议帧，诊断走 stderr。
- 需要先确认目标 ACP 版本：ACP v1 稳定版或 v2 preview（oi 使用 v2 preview）。建议 adapter 层隔离版本差异，先支持编辑器实际使用的主版本，并用真实客户端验收。

#### 3.5.2 会话映射

- ACP `session/new` → 创建 Ni `SessionManager`，返回 session id。
- ACP `session/load` / `session/resume` → 打开 Ni session JSONL；保留分支树。
- ACP `session/prompt` → `AgentRuntime.runPrompt`；流式 `session/update` 通知。
- ACP `session/cancel` → 设置 `AbortFlag`，并取消该 session 的前台子 Agent。
- 权限请求：把 `security.prompt` / `ask_question` 映射为 ACP 的 permission/request；如果客户端不支持，则拒绝写操作或使用配置的默认策略。
- 终端/文件系统能力：Ni 自己执行工具，不要求客户端提供 fs/terminal；但 ACP 客户端可能声明这些能力，需要能力协商时明确“服务端工具”模式。
- 模型/effort：接受 ACP 参数或使用配置默认；在 update 中报告当前模型。
- 会话恢复：ACP session id ↔ Ni session id/path；分支/rewind 是 Ni 扩展能力，先不强制暴露给 ACP。

#### 3.5.3 并发与线程

- ACP 读取线程解析 JSON-RPC；每个 session 的 turn 在 worker 线程或事件循环中运行。
- 写入 stdout 必须串行化（一个 writer 队列），避免交错 JSON。
- 一个 ACP 进程可以支持多个 session；每个 session 一个 `AgentRuntime`，但共享 provider registry? 需要按 session 隔离 config/model；MCP manager 是否共享决定资源与隔离。
- 取消、进程退出、子 Agent 清理要有统一生命周期。

#### 3.5.4 测试

- 一个 Python/TypeScript fake ACP client：initialize、new、prompt、stream、cancel、load。
- 用真实 Zed/Neovim 手工验收（文档记录版本）。
- JSON-RPC 错误、权限拒绝、未知方法、取消中退出。
- Windows/macOS/Linux stdio 行为。

### 3.6 HTTP API + SSE

#### 3.6.1 入口与安全

```sh
ni serve --http                    # 127.0.0.1:4096
ni serve --http --host 0.0.0.0     # 显式开放，默认不允许
```

- 默认只绑定 loopback；启动时打印随机 bearer token。
- 所有请求要求 `Authorization: Bearer <token>`（健康检查可例外）。
- 默认关闭 CORS；需要 Web UI 时显式配置允许来源。
- 请求体大小、并发数、session 数、turn 超时、日志脱敏都要有上限。
- 复用 Ni 的 trust/sandbox/security；HTTP 不是权限旁路。
- 不默认开启远程访问；文档强调风险。

#### 3.6.2 API 草案（`/v1`）

```text
GET  /v1/health
GET  /v1/models
POST /v1/sessions                    {cwd, model, ...} -> {sessionId}
GET  /v1/sessions
GET  /v1/sessions/{id}
POST /v1/sessions/{id}/prompt        {text} -> 202 {turnId}
POST /v1/sessions/{id}/cancel
GET  /v1/sessions/{id}/events        SSE（AgentEvent 映射）
GET  /v1/sessions/{id}/messages
POST /v1/sessions/{id}/fork          {entryId}
POST /v1/sessions/{id}/rewind        {entryId, files, force}   # 第 1 阶段之后
POST /v1/sessions/{id}/command       {command}
```

SSE 事件建议：

```text
event: message
data: {"type":"text_delta","text":"..."}

event: tool
data: {"type":"tool_start","name":"read","args":{...}}

event: usage
data: {"input":...,"output":...,"cacheRead":...}

event: error
data: {"message":"..."}
```

- 事件 id 用递增序号；支持 `Last-Event-ID` 重连是一期之后的能力。
- 同一 session 同时只允许一个 active turn；第二个 prompt 返回 409 或排队策略明确。
- `/cancel` 立即设置 abort；SSE 发送 `cancelled`。

#### 3.6.3 并发模型

这是 HTTP 的主要技术风险：

- `AgentRuntime.runPrompt` 是同步的，工具执行可能阻塞。
- Nim `asynchttpserver` 在事件循环中处理请求；不能直接在里面跑一个长 turn 阻塞其他请求。
- 方案：
  1. 每个 session 一个 worker thread + 事件队列；HTTP 线程只读写队列，SSE 从队列消费。需要严格的消息类型和 ORC 线程边界。
  2. 或者实现 async turn driver，把 provider 的 async 流和工具执行都纳入事件循环；工具执行需要线程池/子进程。
- 建议 MVP：**每 session 一个 worker，串行 turn；HTTP 层管理 session registry 和 token**。先不做多进程 daemon。
- 子 Agent 本来就是子进程；MCP stdio 也是子进程；避免在 worker 内再嵌套共享全局状态。
- 退出：停止接收新 turn，取消运行中的 turn，关闭子 Agent/MCP，flush SSE，关闭 server。

#### 3.6.4 Web UI

- 第一阶段可以只提供 HTTP API + 一个最小静态页面（无构建步骤），用于查看 session、发 prompt、看流式输出。
- 静态资源嵌入二进制或用 `--web-dir`；不要引入前端构建链。
- 页面必须使用 token；不要默认把 token 写进 URL。
- 复杂 UI（文件树、diff、rewind 时间线）放到后续。

### 3.7 架构影响

正面：

- 核心/前端边界被正式固定，TUI 变成消费者之一。
- 编辑器、Web、CI、嵌入场景共享同一套行为，减少分叉。
- 更容易测试：事件流、会话生命周期可以用 fake client 驱动。
- 为将来的 C ABI、远程 agent、多会话 daemon 打基础。

代价：

- 需要稳定的事件/会话 API 和版本策略。
- 多会话/多线程会暴露当前 TUI 里的一些隐式全局状态，需要审计。
- HTTP/ACP 的权限、认证、超时、取消、清理都要单独测试。
- API 一旦公开，兼容性成本上升。
- 资源消耗：多会话 + 子 Agent + MCP 可能同时运行，需要并发/内存上限。

### 3.8 测试与验收

SDK：

- 无 TTY 环境创建 agent、prompt、stream、cancel、close；
- 两个 agent 实例互不影响；
- 从 session 文件恢复后继续 prompt；
- mock provider 的 SSE、工具调用、错误/重试；
- CI 编译 example。

ACP：

- fake client 全流程；
- 真实编辑器手工验收（记录版本）；
- 权限拒绝、取消、会话恢复；
- stdout 只包含协议帧。

HTTP：

- curl 创建 session、prompt、SSE、cancel、fork；
- 两个 session 并发；
- token 缺失/错误返回 401；
- 非 loopback 默认拒绝；
- 请求体/并发上限；
- SSE 断开后不泄漏 worker；
- 退出清理。

---

## 4. 里程碑与依赖

| 里程碑 | 内容 | 依赖 | 粗略规模 |
|---|---|---|---|
| M1 | 文件快照 sidecar、write/edit 捕获、rewind 引擎、CLI `/rewind` | 无 | 1–2 周 |
| M2 | checkpoint 目录导出/导入、TUI rewind 选择器、RPC rewind | M1 | 3–5 天 |
| M3 | SDK facade、示例、无 TUI 测试 | 核心稳定 | 3–5 天 |
| M4 | ACP adapter、fake client、编辑器验收 | M3 | 1 周 |
| M5 | 子 Agent profile 加载、manager 生命周期、foreground/background | M1/M3 有益 | 1–2 周 |
| M6 | worktree、结构化报告、context fork、子 Agent 快照联动 | M5 + M1 | 1–2 周 |
| M7 | HTTP/SSE API、token、会话并发、最小 Web UI | M3 | 1–2 周 |

建议先合并 M1/M2；M3/M4 可以和 M5 并行；M7 最后做，因为它需要最稳定的并发模型。

---

## 5. 暂不纳入本路线图

- 用 SQLite 替换 Pi JSONL（会破坏 Pi 兼容；事件日志可以后续作为 sidecar 索引）。
- C ABI / 完整 daemon / 远程多租户。
- 追踪 shell/MCP/外部编辑器的文件修改（成本高，先用文档限定）。
- 后台子 Agent 跨 Ni 进程退出继续运行（需要守护进程/持久化 job，先不做）。
- Web UI 的完整文件树/diff/时间线。
- 自动合并 worktree 子 Agent 的修改（先报告，用户/父 Agent 决定）。

---

## 6. 需要评审确认的问题

1. 文件快照放在 **sidecar** 还是新增 session entry？推荐 sidecar，是否接受 Pi 用户看不到文件快照？
2. 快照哈希用 SHA-256 纯 Nim 实现，还是先用 SHA-1？大文件上限和总配额多少？
3. rewind 失败后的 journal/恢复语义；是否接受多文件非原子？
4. 子 Agent 后台报告是否自动进入父上下文，还是只在 `wait_agent`/下一轮注入？
5. worktree 有变更时默认保留还是自动清理？分支命名/合并策略由谁决定？
6. ACP 先支持哪个版本/客户端；HTTP 是否需要远程访问，还是只允许 loopback？
7. SDK 的稳定性承诺范围；是否首发就承诺 semver？
8. 哪个里程碑先做：如果只能选一个，建议先做文件级 rewind。

---

## 7. 参考

- [oi DESIGN](https://github.com/egoist/oi/blob/main/DESIGN.md)：事件树、rewind、checkpoint、子 Agent、客户端分层。
- [oi 架构](https://github.com/egoist/oi/blob/main/docs/architecture.md)。
- [oi Rewind](https://github.com/egoist/oi/blob/main/docs/rewind.md)。
- [oi Sub-agents](https://github.com/egoist/oi/blob/main/docs/subagents.md)。
- ACP：<https://agentclientprotocol.com>
- Pi 会话格式：<https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/session-format.md>
