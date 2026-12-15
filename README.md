# OpenDive

OpenDive is a desktop automation engine written in Zig. Run a local command on macOS, connect an MCP client over standard input and output, or embed the event loop in a host application through the C API.

## Try it on macOS

Install Zig 0.17.1 and the Xcode Command Line Tools. From the repository root, build the CLI and inspect its commands without granting desktop access.

```sh
cd libdive
zig build -Doptimize=ReleaseSafe
./zig-out/bin/opendive --help
```

Use `opendive do` for local commands that need no model. Desktop actions may require Accessibility and Screen Recording permissions. Only give trusted clients access to the MCP server. They can observe and control the desktop.

Model-assisted tasks can send instructions and screen content to OpenAI. Close sensitive windows first. Use `opendive key set` to read a key from standard input into the macOS Keychain. Set `OPENDIVE_MODEL` to a compatible model available to your account. Use `--confirm deny` to reject actions flagged for confirmation.

## Design

- **Independent logical cursor & background-first execution.** The core maintains an independent logical agent cursor (display coordinates, smooth trajectory, window-relative transforms, target identity, interaction state, and cancellation generation) separate from optional overlay rendering. Background semantic accessibility actions (`DIVE_ACT_AX_PRESS`, `DIVE_ACT_SET_VALUE`) and supported window-targeted operations (`DIVE_ACT_BG_*`) are preferred so the user's physical pointer, keyboard focus, active window, and clipboard are preserved. Foreground/global input requires explicit authorization (`DIVE_EV_FOREGROUND_AUTH` or confirmation) and is never silently escalated.
- **Conflict-aware human control.** Unrelated human activity in other windows does not suspend independent background operations. Conflicting human input on the agent's target window/region, uncertain attribution, emergency cancellation, or any human input during shared foreground control immediately bumps the generation (`DIVE_GEN_TAKEOVER` / `DIVE_GEN_CONFLICT`) so pending actions are discarded before posting.
- **Selective observation & validation.** The core tracks damaged regions, window geometry (`DIVE_EV_WINDOW_STATE`), and accessibility updates, rejecting stale targets and contradictory accessibility metadata before posting. Optional cursor overlays are excluded from display capture.
- **Deterministic integration.** A single writer feeds events and monotonic time into caller-owned memory. The core returns commands (including `DIVE_CMD_CURSOR_UPDATE`) and deadlines. Platform calls (macOS CoreGraphics/Accessibility/ImageIO and Linux X11/XTest/XDamage/AT-SPI 2) and persistent WebSocket transport (with keepalive pings, `response.steer`, and reconnect reconciliation) live in the runtime.

For embedding, start with [the C example](libdive/tests/c_abi_test.c) and [public header](libdive/include/dive.h). Allocate the size returned by `dive_memory_size`, initialize with `dive_create`, then alternate `dive_feed` and `dive_poll`. Refresh the deadline after each input and check the generation immediately before posting an action.

## Tests

Run these from `libdive`. The core suite includes a C consumer compiled against the public header.

```sh
zig build test
zig build test-runtime
sh scripts/run_linux_e2e.sh      # Linux Xvfb + Openbox + AT-SPI 2 + GTK3 integration suite
sh scripts/validate_macos.sh     # macOS native validation suite
```

[Apache License 2.0](LICENSE)
