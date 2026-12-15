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

- **Local desktop map.** A bounded, incrementally updated map of windows, accessibility elements, spatial relations, visual fingerprints, damage and interaction history lives in one caller-sized block (`dive_desk_*`, additive to ABI 1). It answers a fixed text grammar (`opendive desk help`). That is deterministic resolution, not natural-language understanding: `find`, `resolve`, `actions`, `plan`, `cond`, `map`. Refs (`e<hex>`) are bound to the snapshot that issued them and are rejected after the element moved, was relabelled or disappeared. Resolution refuses ambiguity and refuses elements whose pixels contradict their accessibility data. The map uses the engine's damage-tile type and, in the runtime, the same frame diff and accessibility snapshots; one short mutex guards it across the decision, capture and tool threads. Nothing from the screen or accessibility tree is persisted by default.
- **Executable memory.** `proc record`, `stop`, `run`, `save` and `load` learn a procedure from steps that were executed and verified. A procedure stores anchors (label, hierarchy, relative geometry, neighbours), not coordinates, and replays only when the window set is compatible. Typed text is always a declared parameter (`{name}=example` while recording; the example is never stored). Secure fields are never recorded, consequential steps always ask a human, and imported files stay untrusted until a verified run. A cached step goes through the same engine gates as any other action and can raise, never lower, the risk.

For embedding, start with [the C example](libdive/tests/c_abi_test.c) and [public header](libdive/include/dive.h). Allocate the size returned by `dive_memory_size`, initialize with `dive_create`, then alternate `dive_feed` and `dive_poll`. Refresh the deadline after each input and check the generation immediately before posting an action.

## Desktop map

```sh
opendive desk map                                        # compact elements with snapshot-bound refs
opendive desk find 'button Open right of "Golf"'
opendive desk resolve 'button Save'                      # exact, likely, ambiguous, missing or suspect
opendive desk act press 'button Open right of "Golf"'    # executes through the normal safety path
opendive desk proc record open_golf                      # then act ..., then: opendive desk proc stop
opendive desk proc run open_golf
opendive desk plan goal=changed since=120                # cheapest sufficient observation level
```

The same commands are the MCP tool `opendive_desk`. On Linux, GTK 4 applications report window-relative positions only, so the runtime adds the window's X11 origin. Chromium needs accessibility enabled (`--force-renderer-accessibility` and the session accessibility status set to enabled).

### Measurements

All numbers are *measured* on a Linux x86_64 container with Zig 0.17.1, ReleaseSafe (microbenchmarks ReleaseFast) and a virtual display under Xvfb. The baseline is the previous commit built the same way. No model or network was involved, so inference savings are not measured; the table counts steps that needed no model round trip.

| Workload (24 trials, outcome read from the application's own state file) | Baseline | Current |
|---|---|---|
| Unique control, one-shot `do`: success, p50 latency | 24/24, 183 ms | 24/24, 187 ms |
| Repeated control chosen by row name: success, wrong target | 3/24 (coincidence), 0 | 24/24 via `desk`, 0 |
| Same workload, p50 latency | 1264 ms | 1242 ms (the engine's effect-verification timeout dominates) |
| Observation for one decision | screenshot, about 3.7 MB as base64 (stored PNG path) | 76 to 1611 bytes of text |
| Binary size | 9,574,872 B | 10,332,824 B (+7.9%) |
| Map memory (4096 elements, 1440x900, 32 px tiles) | n/a | 2,209,656 B in one caller block |

Core microbenchmarks on 601 elements, p50 and p99: unchanged snapshot 37 and 178 us, damage of four rects 6.6 and 27 us, relative query 14 and 71 us, anchor resolution of a repeated control 1.45 and 2.4 ms, 64x40 region diff 0.48 and 0.49 us, full-frame diff 395 and 578 us. The anchor resolution cost is quadratic in repeated labels; a spatial index would likely flatten it (hypothesis, not measured). Reproduce with `scripts/bench_desk.sh` and `zig build bench`.

## Tests

Run these from `libdive`. The core suite includes a C consumer compiled against the public header.

```sh
zig build test
zig build test-runtime
sh scripts/run_linux_e2e.sh      # Linux Xvfb + Openbox + AT-SPI 2 + GTK3 integration suite
sh scripts/run_desk_e2e.sh       # desktop map: repeated controls, stale refs, procedures, themes, text, browser
sh scripts/bench_desk.sh <baseline-binary> 24   # baseline vs current on identical workloads
sh scripts/validate_macos.sh     # macOS native validation suite
```

[Apache License 2.0](LICENSE)
