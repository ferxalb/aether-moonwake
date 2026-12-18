# MCP examples

`moonwake mcp` is a Model Context Protocol server over standard input and output. `moonwake serve` exposes the same tools on a per-user Unix socket (mode 0600). `moonwake call <tool> '<json>'` starts that service when it is needed.

Run `sh smoke.sh` to see the protocol exchange. It needs no API key.

## Client configuration

Most MCP clients accept a command and its arguments. Use the absolute path of the installed binary:

```json
{
  "mcpServers": {
    "moonwake": {
      "command": "/home/YOU/.local/bin/moonwake",
      "args": ["mcp", "--confirm", "deny"]
    }
  }
}
```

`--confirm deny` refuses consequential steps, such as send, delete, purchase or system settings, because no person is present to approve them. Leave it out only when a person can answer the confirmation dialog.

## Tools

| Tool | Needs a model | Purpose |
|---|---|---|
| `moonwake_desk` | no | Live desktop map: `map`, `windows`, `find <query>`, `resolve <query>`, `act press/click/set/key/scroll ...`, `proc ...`, `plan ...`, `target <app or title>` |
| `moonwake_local` | no | Deterministic command: `open <app>`, `click <query>`, `type <text>`, `press <keys>`, `scroll up/down` |
| `moonwake_capabilities` | no | Platform capabilities (JSON) |
| `moonwake_screenshot` | no | Compressed screenshot of the main display (PNG on Linux) returned to the MCP client |
| `moonwake_status`, `moonwake_cancel`, `moonwake_pause`, `moonwake_resume` | no | Session statistics and control |
| `moonwake_task` | only when needed | Natural-language task. Simple intents and trusted procedures run locally. Other tasks escalate to the configured model provider. See [PRIVACY.md](../../PRIVACY.md). |

Every action is reported as `Done.` only after its effect is observed. `Unverified: ...` means the input was sent but no effect was confirmed. `Not executed ...` means the engine refused the action. Each of these sets `isError` in the result.

Only connect trusted clients. A connected client can observe and control your desktop.
