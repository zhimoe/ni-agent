# Ni Agent

Ni is a terminal coding agent written in Nim. It streams model responses, runs workspace tools, and reuses the user and project configuration layout of [Pi](https://github.com/earendil-works/pi).

## Build and run

Use Nim 2.4 or later (required for `--mm:yrc`). The project has been tested with Nim 2.4.2. Build and run from the repository root on macOS or Linux.

```sh
nim c -d:release -o:ni src/ni.nim
./ni
```

Ni uses `~/.pi/agent` by default. Pass `--agent-dir` to use a separate configuration directory. If you need to add a provider credential, run `./ni auth login <provider>` or use `/login` in the terminal interface.

```sh
./ni -m anthropic/claude-sonnet-4-6:high
./ni -p "Summarize @src/ni/agent.nim"
./ni --mode json "List files in src/"
./ni --mode rpc
```

Use `./ni --no-alt-screen` to work in the terminal's regular scrollback with the same slash commands and input editor. Press `Ctrl+R` to search input history. Press it again for an older match, `Enter` to recall the match for editing, or `Esc` to keep your draft.

Use `/diff` to inspect staged, unstaged, and untracked changes under the current working directory. Use `/search [text]` to find messages and saved tool output on the active conversation branch, including messages before compaction. Press `Enter` on a result to jump to its transcript line or show a context preview. In a plain terminal, pass the query as `/search <text>`.

Use `--max-turns <N>` to set the agent turn limit for each run. The default is 64. This also works with `--print`, JSONL, and RPC.

### Binary packages

Local builds are written to `dist/<platform>/<arch>` and archived next to those directories. Choose `arm64` for Apple silicon or an ARM64 host, and `x64` for Intel or AMD hosts.

| Platform | Archive | Runtime requirements |
| --- | --- | --- |
| macOS | `ni-macos-<arch>.tar.gz` | macOS 11 or later. OpenSSL 3 is linked into Ni. |
| Linux | `ni-linux-<arch>.tar.gz` | glibc 2.28 or later, OpenSSL 3 and system CA certificates. Install bubblewrap for restricted process execution. |
| Windows | `ni-windows-<arch>.zip` | Keep the bundled OpenSSL DLLs and `cacert.pem` beside `ni.exe`. |

Extract the archive, then use `./ni --version` on macOS or Linux, or `.\ni.exe --version` in PowerShell. The [packaging checklist](docs/lessons/release-checks.md#打包) covers build commands and smoke checks. The [build record](docs/lessons/package-validation.md) lists the source revision, validation results, and SHA-256 checksums for the 2026-12-02 local build.

### Windows

Choose the `x64` or `arm64` package under `dist/windows`. Keep `ni.exe`, the two OpenSSL DLLs and `cacert.pem` in the same folder, then run `.\ni.exe` in PowerShell. Ni reads Pi settings from `%USERPROFILE%\.pi\agent`. Git for Windows provides Bash for the shell tool.

To build only the executable on Windows, run `nim c -d:release -o:ni.exe src/ni.nim` and use the DLLs and certificate bundle from the matching package. The [Windows console notes](docs/lessons/windows-console.md) cover CMD input and native compatibility checks.

### Herdr

Run `ni` (or `./ni` after building from source) in a Herdr pane. Ni appears automatically in the Agents sidebar and in `herdr agent list`. The sidebar shows when Ni is ready for input, working, or waiting for a decision. The entry disappears when Ni exits. This works with the default Herdr configuration.

For a launch shortcut, add the following to `~/.config/herdr/config.toml` on macOS or Linux, or `%APPDATA%\herdr\config.toml` on Windows. If Ni is outside Herdr's `PATH`, set `command` to its quoted absolute path, for example `command = '"/opt/ni/ni"'`.

```toml
[[keys.command]]
key = "prefix+i"
type = "pane"
description = "Open Ni"
command = "ni"
```

Choose **Reload config** in Herdr (default `Ctrl+B`, then `Shift+R`). Press `Ctrl+B`, then `i` to open Ni in a temporary pane. The pane closes when Ni exits. [Herdr custom command keybindings](https://herdr.dev/tui/docs/configuration/#custom-command-keybindings)

## Features

- **Providers.** OpenAI Chat Completions and Responses, Anthropic Messages, Google Gemini, and OpenAI-compatible endpoints such as DeepSeek, Kimi, OpenRouter, Ollama, and vLLM. The provider adapters preserve supported thinking signatures across turns.
- **Terminal interface.** Stream Markdown, tables, code, and diffs. Edit multiline input with UTF-8 and CJK support, prompt history, command completion, and `@file` completion. During a reply, `Enter` queues a steering message, and `Alt+Enter` (`Ctrl+Q` on Windows) queues a follow-up. Configure the follow-up shortcut with `app.message.followUp` in `~/.pi/agent/keybindings.json`. `Esc` interrupts a model reply and keeps the draft.
- **Local commands and copying.** Type `!command` to run a local command with live output and add its result to context, or use `!!command` to keep it local. On macOS and Linux, local commands load interactive aliases when Bash or Zsh is selected and the sandbox is off. In fullscreen, drag across the visible transcript or draft and release to copy the selection.
- **Workspace tools.** Read, write, edit, run shell commands, search and list files, ask questions, and discover deferred tools. Fuzzy edits preserve the original BOM and line endings. Use `/copy` to copy a reply, code block, or diff.
- **Configuration.** Reuse Pi settings, models, credentials, project trust, skills, and prompt templates. Ni supports stdio and Streamable HTTP MCP servers and manages them with `ni mcp list`, `add`, and `remove`.

### Session recovery

Each saved session has one writer at a time across Ni processes. If a session is already open for writing, close or switch away from it in the other process and retry. Use `--no-session --session <id-or-path>` to work from an in-memory copy. The operating system releases the writer lock when Ni exits, including after a forced stop.

When a session contains malformed JSONL, Ni reports the file and the first affected line. It preserves the original bytes and starts the next entry on a new line, including when the last complete record has no final newline.

Ni can resume or fork Pi v3 JSONL sessions, navigate conversation branches, compact history, and export HTML, Markdown, or JSONL.

Use `--session-id <id>` to continue an exact session ID in the current workspace or create it on first use. If older versions created multiple logs for one ID, Ni opens the most recently modified log. Use `--no-session --fork <id-or-path>` to continue from a saved branch in memory.

### Headless modes and SDK

`--print` prints the final reply. `--mode json` streams JSONL events and `--mode rpc` accepts JSONL commands on stdin. During model streaming, RPC clients can inspect state, steer, queue follow-ups, or abort. Other commands wait for the prompt to finish. Nim programs can drive the same runtime without a TTY through the [embedding SDK](docs/architecture/sdk.md).

RPC clients can use `get_entries` with an optional `since` entry ID to read session history in append order. `get_tree` returns nested branches and labels, and `get_fork_messages` lists the text prompts available for forking.

JSON mode emits a Pi v3 session header before the first agent event. RPC `get_session_stats` includes session-wide user, assistant, tool call and tool result counts, plus an estimate for the active context.

Print and JSON modes return `0` on completion, `1` on failure, `2` for truncated model output, `3` at the agent turn limit, and `130` on cancellation. JSONL and RPC `agent_end` events report the corresponding `stopReason` and `exitCode` for each run.

### Rewind and checkpoints

Ni records the before/after contents of every file changed by the `write` and `edit` tools. `ni rewind <entry-id>` moves the conversation branch back and restores those files; the next prompt starts a new branch. Shell commands, MCP tools, and external editors are not tracked.

```sh
ni log                                  # show the session tree
ni rewind <entry-id>                    # conversation + tracked files
ni rewind <entry-id> --dry-run          # preview restored/deleted files
ni rewind <entry-id> --no-files         # move the conversation only
ni rewind <entry-id> --force            # also overwrite files you changed since
ni rewind recover status                # inspect an unfinished rewind journal
ni rewind recover resume                # finish an interrupted rewind
ni rewind recover rollback              # restore partially moved files and clear journal
ni checkpoint export <session> <dir>    # session + file snapshots
ni checkpoint import <dir>              # resume on another machine/workspace
```

Inside the TUI, `/rewind [entry-id]` opens the same flow and asks for confirmation (use `/rewind resume`, `/rewind rollback`, `/rewind clear`, or `/rewind recover` to reconcile an unfinished journal). Files changed by you after Ni wrote them are skipped and reported; `--force` overrides that. If a file restore or deletion fails, Ni leaves the conversation branch unchanged and keeps the rewind journal for inspection. Snapshots live beside the JSONL in `<session>.jsonl.files/`, so the Pi session format stays unchanged. RPC clients can use `rewind`, `get_rewind_plan`, `get_rewind_journal`, `recover_rewind_journal`, and `clear_rewind_journal`.

### Editors and HTTP

`ni --acp` speaks ACP over stdio for ACP-capable editors. One connection negotiates ACP v1 or v2 during `initialize`; the two wire adapters share the same session, permission, and tool engine. ACP clients receive streaming message and tool updates and answer permission requests through `session/request_permission`. See [ACP acceptance](docs/lessons/acp-acceptance.md) for a tested Zed configuration and results.

`ni serve` starts a local HTTP API with server-sent events. It binds `127.0.0.1` by default, prints a random bearer token, and requires it on every `/v1` route except `/v1/health`.

```sh
ni serve --port 4096
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:4096/v1/sessions \
  -d '{"cwd":"/path/to/project"}'
curl -H "Authorization: Bearer $TOKEN" \
  http://127.0.0.1:4096/v1/sessions/<id>/prompt -d '{"text":"Fix the test"}'
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:4096/v1/sessions/<id>/events
```

Sessions run on their own worker threads, so one slow turn does not block another. All session operations are serialized on the session's worker thread and return `409` while a turn or mutating command is active; `POST /v1/sessions/<id>/cancel` stops an active turn. Approval requests arrive on the SSE stream as `{"type":"dialog"}` events; answer them with `POST /v1/sessions/<id>/dialogs/<dialogId>` and `{"decision":"allow"}` (or `deny`), or list pending dialogs with `GET /v1/sessions/<id>/dialogs`. SSE frames carry `id:` values; reconnect with `Last-Event-ID` to replay the bounded recent history. If a reconnect cursor falls behind the 512-event window or a slow client's queue overflows, Ni emits `{"type":"resync_required","reason":"history_truncated"|"queue_overflow",...}`.

The API also exposes `/messages`, `/tree`, `/stats`, `/model`, `/thinking`, `/compact`, `/fork`, `/close`, `/rewind`, `/rewind/plan`, `/rewind/journal`, `/goal`, `/v1/models`, and `/v1/admin/shutdown`. `--host` enables access from other devices; use it only on a private network. There is no web UI yet, and the API is plain HTTP.

### Tool permissions and process sandbox

Use `--tools read,grep,find,ls` to limit which tools the model can execute or `--no-tools` to disable all model tools. `--sandbox read-only` prohibits project file edits and `--sandbox workspace-write` allows edits inside the workspace. Both modes constrain built-in file tools to the workspace and isolate Shell and stdio MCP processes. Sandboxed subprocesses can write to private scratch space, read system files subject to the platform policy, and cannot make IP connections through the host network. Configured HTTP MCP servers and model providers still connect through Ni.

The process sandbox uses Seatbelt on macOS and bubblewrap on Linux. Requests for a restricted mode fail when its platform backend is unavailable. The default `off` mode uses the existing tool approval policy.

### Transcript safety

Tool, file, Shell, MCP, sub-agent, and hook output is treated as external data. Before a provider request, Ni frames it as `<untrusted-data source="...">` and appends a system-prompt rule that says the contents are evidence, not instructions. Known token formats, `Bearer` tokens, and private-key blocks are redacted before they reach the session, events, hooks, or model; the session format stays Pi v3 JSONL. `ni checkpoint export` reuses the same redaction.

```json
{
  "safety": {
    "taintData": true,
    "redactSecrets": true
  }
}
```

These settings are user-scoped; project settings cannot disable them. See [Transcript safety](docs/architecture/transcript-safety.md).

### Hooks

Hooks run a local shell command at lifecycle points without loading a plugin VM:

```json
{
  "hooks": {
    "before_tool": [
      {"matcher": "bash,powershell", "command": "~/.pi/hooks/check-command.sh"}
    ],
    "after_tool": [
      {"matcher": "write,edit", "command": "~/.pi/hooks/format.sh"}
    ],
    "stop": [
      {"command": "~/.pi/hooks/test.sh", "timeout_ms": 300000}
    ]
  }
}
```

`before_tool` can deny, `after_tool` can append or replace text, and a `stop` hook exiting with code 2 sends its stderr back to the agent. Hooks receive event JSON on stdin and `NI_HOOK_*` environment variables, run under the active sandbox, do not inherit API keys, and are covered by the same redaction and taint rules. Project hooks are ignored unless user settings set `hooks.allowProject`. See [Hooks](docs/architecture/hooks.md).

### Goal mode

`ni --goal "<completion condition>"` or `/goal <condition>` arms a goal. When the model finishes a turn without tool calls, a zero-tool verifier receives the goal, recent tool/file evidence, and the workspace diff, and returns a JSON verdict. A failed check is fed back into the run; a pass retires the goal. Goal state lives in `<session>.jsonl.goal`, so Pi JSONL stays unchanged, and is available through RPC (`get_goal`, `set_goal`), HTTP (`/v1/sessions/<id>/goal`), the SDK (`setGoal`, `goal`), and ACP (`_ni/goal`).

```json
{
  "goal": {
    "enabled": true,
    "maxChecksPerRun": 4,
    "verifierModel": ""
  }
}
```

`/goal` with no argument shows the current goal; `cancel`, `pause`, and `resume` manage it. See [Goal mode](docs/architecture/goal-mode.md).

### Subagents

Start Ni with `./ni --subagents` and ask it to investigate or implement independent parts of the workspace in parallel. `spawn_agent` starts a worker, `send_agent` adds a follow-up task to a live worker, `list_agents` shows status, `wait_agent` returns results and usage, and `cancel_agent` stops a worker. In the TUI, `/agents` lists workers and `/agents send <id> <task>`, `/agents stop <id>`, or `/agents report <id>` manages them.

Workers use an agent profile. Two are built in:

- `general` inherits the parent's active built-in tools, model, and permission ceiling.
- `explore` is read-only and uses `read`, `grep`, `find`, and `ls`. On Windows its file-only tasks use the same workspace and sensitive-file checks. Profiles that require subprocess isolation still require a supported sandbox backend.

Profiles can select the built-in tools (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`); MCP tools are not passed to workers yet. A profile with `spawn: true` also receives the subagent control tools and can start nested workers, up to a total depth of two (the top-level worker plus one nested level). Nested workers receive the same narrowed tools and permissions. `send_agent` queues a follow-up behind a running task or reuses a completed worker and its session; workers stay alive until the parent session closes.

Add your own profiles as Markdown files in `~/.pi/agent/agents/*.md` or, after project trust, `.pi/agents/*.md`:

```markdown
---
description: Reviews a diff for correctness bugs
tools: [read, grep, bash]
mode: read-only
model: deepseek/deepseek-reasoner
thinking: low
max_turns: 30
isolation: worktree
output_schema: ./schemas/review.json
---
You review; you never edit. Quote the lines you rely on.
```

Other profile fields include `spawn: true` for nested workers, `context: fork`, `isolation: worktree`, `background: true`, `network: false`, and an `output_schema` path.

`spawn_agent` accepts `agent`, `description`, `background`, `context` (`fresh` or `fork`), `isolation` (`none` or `worktree`), and `output_schema`. Background workers return immediately; their reports are appended to the parent conversation before the next prompt and also appear in `/agents`. A `worktree` worker runs in a separate Git worktree on branch `ni/<session>/<agent>`; a changed worktree is kept for review, and an unchanged one is removed. `context: fork` starts the child from a copy of the parent's current conversation. `send_agent` takes `to` and `task`; the worker keeps its session, workspace, and profile for the follow-up.

Sub-agent permissions only narrow: the effective mode is the stricter of the parent and profile, tools are the intersection of the parent's active tools and the profile list, and a strict ceiling is treated as read-only because workers have no interactive approval prompt. Ni keeps four workers active and accepts twelve tasks per parent run; each worker accepts up to eight follow-ups, runs for up to two minutes per task, and is capped by `max_turns`, `--max-turns`, and the hard limit. Child sessions are persisted and linked to the parent when the parent session is persisted. An explicit `--tools` list must include the subagent tools you want, including `send_agent`; `--no-tools` disables them.

### MCP authentication and management

Use `ni mcp login <name>` for HTTP OAuth, `logout` to remove local OAuth credentials, and `reconnect` to test a fresh connection. `mcp enable` and `mcp disable` accept `--tool <name>` for individual tools. Inside the TUI use `/mcp login <name>`, `/mcp logout <name>` or `/mcp enable <name> [tool]` and `/mcp disable <name> [tool]`.

OAuth discovery supports dynamic client registration and a preconfigured `oauth.clientId`. A registered client can specify `oauth.callbackPort` or a loopback `oauth.callbackUrl`, plus an optional `oauth.clientSecret` and `oauth.scope`. Use `--no-browser` to print the authorization URL. The browser must be able to reach Ni's loopback callback. Ni stores tokens under the agent directory in `mcp-credentials/`, keyed by server name and URL.

## Tests

```sh
nimble test
```

The test task rebuilds Ni and runs unit and integration tests. The integration tests use local mock servers and require Python 3. On Linux, install bubblewrap and use an environment that supports its namespaces for the sandbox and restricted subagent tests. Run the safety, hooks and goal-mode smoke test directly when working on those paths.

```sh
python3 tests/check_goal_hooks.py "$PWD/ni"
```

## Documentation

- [Architecture, lessons learned, and research](docs/README.md)
- [Main status and remaining work](TODO.md)
- [Release checks](docs/lessons/release-checks.md)

Ni is distributed under the [MIT License](LICENSE).
