# OpenDive

OpenDive is a headless-first desktop automation engine written in Zig for Linux and macOS. Run local commands or natural-language tasks from the CLI, connect an MCP client over standard input and output, or embed the event loop in a host application through the C API.

## Build and run

Install Zig 0.17.1 (plus X11/XDamage/XComposite/XTest/AT-SPI 2/zlib development libraries on Linux, or Xcode Command Line Tools on macOS). From the repository root, build the CLI and inspect its commands and platform capabilities:

```sh
cd libdive
zig build -Doptimize=ReleaseSafe
./zig-out/bin/opendive --help
./zig-out/bin/opendive capabilities
```

Use `opendive do`, `opendive observe`, `opendive find`, and `opendive desk` for deterministic local operations that need no model. Desktop actions may require Accessibility and Screen Recording permissions (macOS) or an active X11/AT-SPI 2 session (Linux). Only give trusted clients access to the MCP server. They can observe and control the desktop.

Model-assisted tasks (`opendive run`, `opendive chat`) resolve simple spatial intents and trusted procedures locally with zero model requests, and escalate novel or ambiguous goals to OpenAI with a compact structured desktop summary alongside a compressed screenshot. Close sensitive windows first. Use `opendive key set` (macOS Keychain) or `OPENAI_API_KEY`. Set `OPENDIVE_MODEL` to a compatible model available to your account. Use `--confirm deny` to reject actions flagged for confirmation.

## Design

- **Independent logical cursor & background-first execution.** The core maintains an independent logical agent cursor (display coordinates, smooth trajectory, window-relative transforms, target identity, interaction state, and cancellation generation) separate from optional overlay rendering. Background semantic accessibility actions (`DIVE_ACT_AX_PRESS`, `DIVE_ACT_SET_VALUE`) and supported window-targeted operations (`DIVE_ACT_BG_*`) are preferred so the user's physical pointer, keyboard focus, active window, and clipboard are preserved. Foreground/global input requires explicit authorization (`DIVE_EV_FOREGROUND_AUTH` or confirmation) and is never silently escalated.
- **Conflict-aware human control.** Unrelated human activity in other windows does not suspend independent background operations. Conflicting human input on the agent's target window/region, uncertain attribution, emergency cancellation, or any human input during shared foreground control immediately bumps the generation (`DIVE_GEN_TAKEOVER` / `DIVE_GEN_CONFLICT`) so pending actions are discarded before posting.
- **Event-driven observation & honest verification.** On Linux, a dedicated monitor thread subscribes to XDamage, SubstructureNotify, and PropertyChange events (tracking canonical X11 window IDs, stacking order, geometry, and damage rectangles) while the AX worker maintains live AT-SPI 2 event subscriptions (`window:*`, `object:state-changed:*`, `object:text-changed`, `object:children-changed`, `object:property-change:*`, `object:bounds-changed`) across up to 8 tracked windows (including sibling modal dialogs and file choosers). Action verification settles immediately once fresh independent evidence (XDamage, AT-SPI 2 state/focus/window updates) confirms the effect, retaining bounded fallback deadlines; actions with no observable effect are reported as unverified and never classified as `Done`.
- **Linux display backends & Wayland status.** `opendive capabilities` (and MCP `opendive_capabilities` / C ABI `odr_capabilities_json`) distinguishes `x11`, `xwayland`, native `wayland`, and `headless` sessions, reporting XDamage, XComposite, XTest, AT-SPI 2, XDG Desktop Portal (`ScreenCast`, `RemoteDesktop`, `Screenshot`), and PipeWire availability. Full background-first observation and control are implemented for X11 and XWayland; native Wayland without XWayland reports portal/PipeWire capability status honestly without attempting unsupported X11 calls.
- **Targeted perception & compression.** Linux capture supports targeted region capture, XComposite window-specific capture with root-clip fallback, a fast 32-bit TrueColor blitter, and real zlib-compressed PNG encoding with PNG Sub filtering in caller-owned scratch buffers.
- **Deterministic integration.** A single writer feeds events and monotonic time into caller-owned memory. The core returns commands (including `DIVE_CMD_CURSOR_UPDATE`) and deadlines. Platform calls (Linux X11/XTest/XDamage/XComposite/AT-SPI 2/zlib and macOS CoreGraphics/Accessibility/ImageIO) and persistent WebSocket transport (with keepalive pings, `response.steer`, and reconnect reconciliation) live in the runtime.
- **Local desktop map & bounded spatial index.** A bounded, incrementally updated map of windows, accessibility elements, spatial relations, visual fingerprints, damage and interaction history lives in one caller-sized block (`dive_desk_*`, additive to ABI 1, 0 steady-state heap allocations). A 32-band uniform spatial index accelerates neighbour and anchor lookups. Refs (`e<hex>`) are bound to the snapshot that issued them and are rejected after the element moved, was relabelled, or disappeared. Resolution refuses ambiguity (while deduplicating Chromium parent-child wrapper labels) and refuses elements whose pixels contradict their accessibility data. Nothing from the screen or accessibility tree is persisted by default.
- **Executable memory & agent-loop integration.** `proc record`, `stop`, `run`, `save`, and `load` learn parameterized procedures from verified steps, recording `state_changed`, `gone`, and `title_changed` postconditions alongside structural anchors. Trusted procedures and structured spatial intents (`click`, `set ... to ...`, `type ... into ...`, `scroll`) resolve directly inside `opendive run` and `opendive chat` without network inference; escalations attach a compact structured desktop summary to the model request. Typed text is always a declared parameter (`{name}=example` while recording; the example is never stored), secure fields are never recorded, consequential steps always ask a human, and imported files stay untrusted until a verified run.

For embedding, start with [the C example](libdive/tests/c_abi_test.c), [core header](libdive/include/dive.h), and [runtime header](libdive/include/opendive.h) (including `odr_desk_exec` and `odr_capabilities_json`). Allocate the size returned by `dive_memory_size`, initialize with `dive_create`, then alternate `dive_feed` and `dive_poll`.

## Desktop map

```sh
opendive capabilities                                    # display server (X11/XWayland/Wayland), AT-SPI 2, portals
opendive observe                                         # compact live desktop map with snapshot-bound refs
opendive find 'button Open right of "Golf"'
opendive desk resolve 'button Save'                      # exact, likely, ambiguous, missing or suspect
opendive desk act press 'button Open right of "Golf"'    # executes through the normal safety and verification path
opendive desk act scroll down
opendive desk proc record open_golf                      # then act ..., then: opendive desk proc stop
opendive desk proc run open_golf
opendive desk plan goal=changed since=120                # cheapest sufficient observation level
```

The same commands are exposed via MCP (`opendive_desk`, `opendive_capabilities`, `opendive_local`, `opendive_task`, `opendive_screenshot`). On Linux, GTK 4 applications report window-relative positions only, so the runtime adds the window's X11 origin. Chromium needs accessibility enabled (`--force-renderer-accessibility` and the session accessibility status set to enabled).

### Measurements

All numbers below are *measured* on a Linux x86_64 container with Zig 0.17.1, ReleaseSafe (microbenchmarks ReleaseFast), Xvfb + Openbox + AT-SPI 2 + GTK3, against the frozen baseline commit (`4a00bc5`) built the same way. No model or network was involved, so model inference savings are not measured or estimated.

| Workload (24 trials, ground truth read from application state file) | Frozen Baseline | Current |
|---|---|---|
| Unique control (`desk` vs one-shot `do`): success, p50 / p95 / max | 24/24, 252 / 267 / 269 ms | 24/24, 187 / 201 / 234 ms |
| Repeated control by row name: success, wrong target | 3/24 (coincidence), 0 | 24/24 via `desk`, 0 |
| Repeated control latency: p50 / p95 / max | 1308 / 1320 / 1320 ms | 172 / 194 / 211 ms (7.6x faster p50) |
| Full-screen capture+scale (1280x720, 20 runs): p50 / p95 | 16.59 / 17.23 ms | 7.86 / 8.87 ms (2.1x faster) |
| Full-screen PNG encode (1280x720, 20 runs): p50, mean size | 24.25 ms, 2700 KB (uncompressed) | 13.42 ms, 50 KB (zlib-png, 54x smaller) |
| Structured observation payload (`plan` / `find` / `map`) | n/a | 77 / 143 / 1673 bytes |
| MCP screenshot base64 JSON payload (1280x720) | ~3.7 MB | 68.8 KB |
| Service peak RSS / total CPU (48 desk operations) | n/a | 75.1 MiB / 6.06 s |
| CLI cold startup (`opendive version`, 10 runs mean) | 6 ms | 6 ms |
| Binary size (ReleaseSafe) | 10,327,904 B | 10,514,184 B (+1.8%) |
| Map memory (4096 elements, 32-band spatial index, 0 heap alloc) | 2,209,656 B | 2,255,512 B (+45 KB) |

Core microbenchmarks on 601 elements (1000 runs, ReleaseFast, p50 / p99): unchanged snapshot 69 / 120 us, damage of four rects 9.1 / 32.9 us, relative query 22.7 / 56.5 us, anchor resolution of a repeated control **374 / 471 us** (down from 2,184 / 2,608 us baseline — 5.8x faster via the bounded 32-band spatial index), 64x40 region diff 0.87 / 0.93 us, full-frame diff 603 / 773 us. Reproduce with `scripts/bench_desk.sh` and `zig build bench`.

## Tests

Run these from `libdive`. The single reproducible Linux validation command builds `ReleaseSafe` and runs all unit, C ABI, runtime, WebSocket, GTK3, Chromium, GTK4, dialog, calculator, text editor, and MCP suites:

```sh
sh scripts/validate_linux.sh     # single reproducible Linux validation command
```

Individual suites:

```sh
zig build test
zig build test-runtime
zig build test-ws
sh scripts/run_linux_e2e.sh      # Linux Xvfb + Openbox + AT-SPI 2 + GTK3 background-first suite
sh scripts/run_desk_e2e.sh       # desktop map: repeated controls, stale refs, procedures, themes, text, Chromium
sh scripts/run_real_apps_e2e.sh  # GTK4, modal dialogs, scrolling, unverified refusal, galculator, mousepad, MCP
sh scripts/bench_desk.sh <baseline-binary> 24   # baseline vs current on identical workloads
sh scripts/validate_macos.sh     # macOS native validation suite
```

[Apache License 2.0](LICENSE)
