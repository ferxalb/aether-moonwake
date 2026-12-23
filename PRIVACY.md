# Privacy and permissions

AETHER Moonwake observes and controls your desktop. This page explains what it can access, what stays on your machine and what can leave it. The descriptions apply to version 0.0.1.rc-06 and are based on the source code in this repository.

## Summary

| Mode | Network | What leaves the machine |
| --- | --- | --- |
| `doctor`, `capabilities`, `observe`, `find`, `desk ...`, `do ...`, demo, C SDK `odr_desk_exec` | none | nothing |
| `run` / `chat` / MCP `moonwake_task` when the request resolves locally (simple intents, trusted procedures) | none | nothing; `"requests":0` in the statistics shows that no request was made |
| `run` / `chat` / MCP `moonwake_task` when the request escalates to a model | HTTPS/WSS to the model provider | see [Model escalation](#model-escalation) |
| MCP tools called by an MCP client | none from AETHER Moonwake | tool results go to **your MCP client**, which may forward them to its own model provider |
| `chat --voice` and the voice mode of the floating HUD in `Moonwake.app` (macOS only) | WSS to the transcription endpoint | microphone audio while speech is detected |

Without an API key (`OPENAI_API_KEY`, or the Keychain on macOS), AETHER Moonwake never contacts a model provider. Tasks that need a model then fail with an error. They do not fall back to anything else.

## What AETHER Moonwake can access

- **Screen pixels.** Linux uses X11 (XComposite window capture, root-window region capture) and XDamage change notifications. macOS uses a ScreenCaptureKit stream while frames are needed, with CoreGraphics as the fallback. Frames are kept in memory only and reused in fixed buffers.
- **Accessibility tree.** Linux uses AT-SPI 2 and macOS uses the Accessibility API. AETHER Moonwake reads window titles, application names, element roles, labels, values, states and geometry for up to 8 tracked windows. It does not read values of secure (password) fields: the map shows them as `secure` with no value.
- **Window list (macOS).** The window server's list of on-screen windows: application name, process id, window geometry and stacking, and the window title only when Screen Recording is granted. macOS shows no prompt for this list. It is kept in memory only.
- **Input.** Linux uses XTest for foreground input, X events sent to a specific window for background input, and AT-SPI actions. macOS uses CoreGraphics events. Synthetic input is tagged so the engine can tell it apart from human input.
- **Applications.** The `open <app>` command launches only applications from a fixed allowlist, for example galculator, mousepad, gedit, firefox and google-chrome. Arbitrary commands are refused.

## Permissions

- **Linux:** No permission prompt is shown. Access follows your session. Any process that can open your X11 display can capture and control it, and any process on your D-Bus session bus can read the accessibility tree. `moonwake permissions` and `moonwake doctor` report whether the X11 display and the AT-SPI 2 bus are reachable. Native Wayland sessions without XWayland do not allow global capture or input this way. AETHER Moonwake reports their portal and PipeWire status but cannot control them. See the README's [Limitations](README.md#limitations).
- **macOS (experimental):** Accessibility is required for element snapshots, actions, synthetic input and the takeover tap, and Screen Recording for screenshots and window titles. Both permissions are granted to AETHER Moonwake itself (`Moonwake.app`, bundle id `dev.moonwake.agent`), not to the terminal or MCP client that launches it. Granting AETHER Moonwake does not extend access to anything else that client runs. `moonwake permissions` triggers the system prompts and opens System Settings. `moonwake permissions status` checks without prompting. To revoke access, turn AETHER Moonwake off in System Settings > Privacy & Security. The window list is available without either permission, so `observe` shows windows even before they are granted.

## What is stored

Nothing from the screen, accessibility tree, microphone or typed text is written to disk by default.

- **Procedures** (`desk proc record/stop`) are kept in memory. They are written to disk only when you run `desk proc save <path>`, and only to the path you give. Procedures store structural anchors (role, relative position and, for persistable roles, labels) and parameter *names*. Typed text is never stored, including the example value given while recording. Secure fields are never recorded. Imported procedures stay untrusted until a verified run.
- **Local service socket.** `moonwake serve` and `moonwake call` use `$TMPDIR/moonwake-<uid>/service.sock` when `TMPDIR` is set, otherwise `$XDG_RUNTIME_DIR/moonwake-<uid>.sock` (or a private folder in `/tmp`). The folder is accessible only to you, and the socket has mode 0600 and is removed on exit.
- **API key.** On Linux the key is read only from the `OPENAI_API_KEY` environment variable and never stored. On macOS, `moonwake key set` stores it in the Keychain.
- AETHER Moonwake writes no logs, telemetry or crash reports.

## Model escalation

A model request happens only when all of the following are true: on macOS the app is set to AI-assisted mode (local mode, the default, never sends a task and does not load the key), an API key is configured, you started a model-assisted command (`run`, `chat` or MCP `moonwake_task`), and the request could not be resolved locally. The request goes to `api.openai.com` by default, or to the endpoint in `MOONWAKE_RESPONSES_WS_URL` or `MOONWAKE_RESPONSES_URL`. Each request can contain:

1. Your task text and corrections.
2. Fixed operating instructions.
3. A **compact desktop map**, at most about 1.5 KB: application and window names, plus roles, labels and non-secure values of visible controls. On a chained conversation later turns carry only the lines that changed.
4. A **compressed screenshot of the main display** at up to 1280 px wide, plus further screenshots after actions while the task runs. **Screenshots are redacted, but only in part.** Before encoding, AETHER Moonwake paints opaque boxes over:
   - the secure (password) fields of the tracked application, padded, and following their window if it moved after the accessibility snapshot;
   - every window of an excluded application. By default these are Passwords, Keychain Access, 1Password, Bitwarden, KeePassXC, Dashlane and Enpass. Add more with `MOONWAKE_REDACT_APPS="Signal, Messages"` (exact application names) or remove the defaults with `MOONWAKE_REDACT_DEFAULTS=0`.

   Everything else visible on the main display may be included: other applications' secure fields, documents, notifications and messages. Close or move sensitive windows, or exclude their applications, before you escalate a task. The same redaction applies to screenshots returned to MCP clients.
5. Results of earlier steps in the same task, such as "done", "unverified" or a refusal reason.

How long the provider keeps this data and how it uses it are governed by your agreement with that provider.

## Safety controls that apply to every mode

- In the default automatic mode, human confirmation is required for payments, irreversible effects, typing into secure fields, committing steps after on-screen injection, provider safety checks, and deleting, sending or account changes your instruction did not ask for. With **Approvals: Ask** (or `--confirm ask`), consequential actions (send, delete, purchase, credentials, system settings) all require it. Actions are recognised whether they come from a labelled control (English, Spanish, Portuguese, French, German or Italian), a key combination, or a Return, Enter or Space press that would activate such a control. Labels in non-Latin scripts are not recognised yet. Use `--confirm deny` to refuse them automatically when no person is present.
- Text on the screen is treated as data. If the desktop map contains text that addresses an AI agent and tries to override its instructions (for example "ignore previous instructions" or "si eres una IA"), the task is tainted. Every further step that types, presses or submits then needs your confirmation, and the model is told to follow only your task. This is a tripwire, not a guarantee: injected text that avoids the known phrases, or appears only in pixels, is not detected.
- The confirmation lexicon also covers "approve" and its translations.
- Human input on the agent's target window stops pending actions immediately. In legacy mode, any human input stops them.
- An action is reported as `Done.` only after its effect is observed. Otherwise it is reported as `Unverified` or refused.
- Only connect trusted MCP clients. A connected client can observe and control your desktop through the tools listed in [examples/mcp](examples/mcp/README.md).
