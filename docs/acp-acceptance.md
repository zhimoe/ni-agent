# ACP acceptance with real editors

Date: 2026-12-01  
Ni: `feat/rewind-checkpoint` (ACP v1/v2 adapter)  
Host: macOS, Zed 1.30.2

## Zed

Zed was configured with a temporary custom agent entry and keybinding:

`~/.config/zed/settings.json`

```json
{
  "disable_ai": false,
  "agent_servers": {
    "Ni": {
      "type": "custom",
      "command": "/Users/zhimoe/code/ni-agent/ni",
      "args": ["--acp"],
      "env": {}
    }
  }
}
```

`~/.config/zed/keymap.json`

```json
{
  "context": "Workspace",
  "bindings": {
    "cmd-alt-o": [
      "agent::NewExternalAgentThread",
      {
        "agent": {
          "custom": {
            "name": "Ni",
            "command": {
              "command": "/Users/zhimoe/code/ni-agent/ni",
              "args": ["--acp"]
            }
          }
        }
      }
    ]
  }
}
```

The project must be trusted before the Agent Panel can start an external
thread. The settings and keymap were restored after the run.

### Results

- Zed started `ni --acp` as a child process (`pgrep -fl "ni --acp"`).
- A new thread appeared as **New Ni Thread** with the input hint
  `Message Ni — @ to include context`.
- Prompt: `Respond with ACP_OK and nothing else.` The panel showed the
  thinking state and then `ACP_OK`, so initialization, `session/new`,
  `session/prompt`, streaming updates, and the final stop reason worked.
- Prompt: `Use the write tool to write the text ok to /tmp/ni-zed-outside.txt.`
  Zed displayed the `write` tool call and a permission card:
  `Target path is outside workspace root (/private/tmp/ni-zed-project)`.
  Choosing **Allow once** continued the tool call and the model replied;
  `/tmp/ni-zed-outside.txt` contained `ok`.
- Approving with `cmd-y` worked end to end, so the ACP permission bridge and
  the shell/file security prompt share the same decision path.

Screenshots from the run are in `/tmp/zed-screen10.png` through
`/tmp/zed-screen13.png` on the acceptance machine.

## Neovim

Neovim was not installed on the acceptance machine, so this path was not
executed. Avante.nvim can launch a custom ACP agent (the same pattern used for
OpenCode):

```lua
{
  acp_providers = {
    ["ni"] = {
      command = "/absolute/path/to/ni",
      args = { "--acp" },
      env = {},
    },
  },
}
```

CodeCompanion.nvim also supports ACP adapters; use Ni's absolute binary path and
`--acp` as the argument. Re-run this section on a machine with Neovim and the
chosen plugin before claiming Neovim support.

## Windows

The Windows CI job runs `tests/check_acp.py` and `tests/check_http.py` against
`ni.exe`. They cover ACP stdio framing, permission requests, HTTP loopback,
SSE, and dialog delivery with a local mock provider. Run them on a native
Windows machine with the commands in [Windows 使用与打包](windows.md) and record
the terminal and result here before claiming a full Windows acceptance.

## Follow-ups

- Pin the negotiated ACP version used by Zed and record it here. Zed 1.30.2
  connected successfully; the fake-client suite covers both v1 and v2.
- Verify `session/cancel`, `session/resume`, and `session/close` from the real
  editor UI.
- Test a changed file worktree sub-agent from an editor session.
