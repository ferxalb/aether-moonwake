![OpenDive](assets/opedive-banner.png)

<h1 align="center">OpenDive</h1>

OpenDive is a headless-first desktop automation engine written in Zig. It keeps a live map of the windows and controls on your desktop. It resolves requests like `button Open right of "Golf"` to exactly one control, or refuses if more than one matches. It acts through accessibility in the background, without moving your pointer or stealing focus, and reports an action as done only after it sees the effect.

You can use it from the **CLI**, from any **MCP** client, or embed it through a **C ABI**. Local work needs no model and no API key. A model is contacted only for tasks that cannot be resolved locally, and only when you configure a key.

> **Preview (`0.0.1.rc-01`).** Prebuilt binaries are published via GitHub Releases for macOS (`arm64`, `x86_64`) and Linux (`x86_64`, X11/XWayland). Native Wayland without XWayland is not supported for control. This release candidate is not production-ready. See [Limitations](#limitations).

## Quick install (macOS & Linux, self-updating)

```sh
curl -fsSL https://raw.githubusercontent.com/ferxalb/opendive/main/install.sh | sh
```

The POSIX `sh` installer detects your OS/architecture (preferring native `arm64` on Apple Silicon even under Rosetta 2), verifies the archive SHA-256 against `SHA256SUMS`, installs atomically into `~/.local` with rollback protection, and installs `opendive-update`:

```sh
opendive-update                         # self-update on the preview channel
opendive-update --channel stable        # switch to stable releases when 0.0.1 ships
opendive-update --check                 # exit 0 if current, 10 if update available
~/.local/share/opendive/install.sh --rollback
~/.local/share/opendive/uninstall.sh
```

On macOS, OpenDive installs as `OpenDive.app` (in `~/.local/lib/opendive`, with `opendive` on your PATH linking into it), and macOS grants the permissions to **OpenDive**, not to your terminal. `opendive permissions` opens the right System Settings pane, waits while you turn OpenDive on, and continues by itself. You do not need to restart the terminal:

```sh
opendive permissions          # Accessibility, then Screen Recording
opendive permissions status   # check without prompting (exit 0 when both are granted)
opendive doctor
```

## Quickstart (Linux, about 2 minutes, no API key)

```sh
# 1. Or install manually from the release archive:
sha256sum -c SHA256SUMS --ignore-missing
tar -xzf opendive-0.0.1.rc-01-linux-x86_64.tar.gz
./opendive-0.0.1.rc-01-linux-x86_64/install.sh            # installs into ~/.local; prints missing packages, if any
export PATH="$HOME/.local/bin:$PATH"

# 2. Run the self-contained demo on a private virtual display (your own desktop is not touched)
sudo apt-get install xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad
~/.local/share/opendive/demo/desktop_demo.sh
```

The demo starts galculator and mousepad on a private Xvfb display, with mousepad playing the role of the window you are working in. It then:

1. resolves controls locally and refuses an ambiguous query
2. computes 7 + 5 on galculator through accessibility, with each press verified
3. checks that your focus and pointer never moved
4. refuses a stale element reference after the window moved
5. completes `opendive run "click AC"` with zero model requests
6. lists the MCP tools

All 11 checks pass in the validation environment, and no credentials are used.

On your own X11 desktop:

```sh
opendive doctor                       # display, accessibility, capture; exit 0 when ready
opendive observe                      # compact live desktop map with snapshot-bound refs
opendive find 'button Save'           # local spatial resolution
opendive desk "act press button Save" # "Done." only after the effect is observed
```

## What it does

| Capability | How |
| --- | --- |
| **Local spatial resolution** | A bounded desktop map stores windows, accessibility elements, a 32-band spatial index and visual fingerprints. Queries support roles, labels and relations (`right of`, `left of`, `above`, `below`, `in "window"`, `nth:N`). Each result is `exact`, `likely`, `ambiguous`, `missing` or `suspect`, and OpenDive never picks between equally good matches. |
| **Verified actions** | Every action goes through the engine's policy, staleness and confirmation checks. The result is `Done.` only when independent evidence confirms it: XDamage pixels, or AT-SPI state, text or window events. Otherwise the result is `Unverified` (input was sent but no effect was seen) or `Not executed` (with a reason). |
| **Background execution** | AT-SPI actions (`press`, `set_value`) and window-targeted X11 events leave the physical pointer, keyboard focus and clipboard alone. Foreground input needs explicit authorization. |
| **Human control** | Human input on the agent's target window, or Ctrl-C, bumps the cancellation generation, so pending actions are discarded before posting. Unrelated human activity in other windows does not interrupt the agent. |
| **Snapshot-bound refs** | Refs such as `e56001004e01` are rejected after the element moved, was relabelled or disappeared. |
| **Procedures** | `desk proc record` learns parameterized steps from verified actions. Typed text is always a parameter and is never stored. Replay verifies each step. |
| **Model escalation** | `run`, `chat` and MCP `opendive_task` first try local intents and trusted procedures (0 requests). Tasks that cannot be resolved locally go to the OpenAI Responses API with a compact desktop map and a screenshot. |

## Installation

### From the release archive (Linux x86_64)

Requirements:

- glibc 2.36 or newer (Ubuntu 24.04, Debian 12 or newer)
- an X11 or XWayland session
- a D-Bus session bus and `at-spi2-core`
- the shared libraries listed in `DEPENDENCIES.txt`. On Ubuntu 24.04:

```sh
sudo apt-get install libx11-6 libxtst6 libxdamage1 libxfixes3 libxext6 libxcomposite1 \
    libatspi2.0-0t64 libdbus-1-3 libglib2.0-0t64 zlib1g at-spi2-core
```

```sh
./install.sh                         # ~/.local (no root needed)
sudo ./install.sh --prefix /usr/local
```

The installer copies these files and records every one in `<prefix>/share/opendive/install-manifest.txt`:

- `bin/opendive`
- `lib/libopendive.a` and `lib/libdive.a`
- `include/opendive.h` and `include/dive.h`
- `lib/pkgconfig/opendive.pc`
- documentation, examples and the demo under `share/`

**Uninstall:**

```sh
~/.local/share/opendive/uninstall.sh          # or <prefix>/share/opendive/uninstall.sh
```

It removes exactly the recorded files, plus any directories they leave empty. Procedure files you saved yourself are not touched.

### From source

```sh
# Zig 0.17.1 (pinned) and, on Ubuntu 24.04:
sudo apt-get install libx11-dev libxdamage-dev libxcomposite-dev libxtst-dev libxfixes-dev libatspi2.0-dev zlib1g-dev
cd libdive
zig build -Doptimize=ReleaseSafe     # zig-out/bin/opendive, zig-out/lib/*.a, zig-out/include/*.h
./zig-out/bin/opendive doctor
```

On macOS (experimental), install Xcode Command Line Tools and run `zig build -Doptimize=ReleaseSafe`, then `opendive permissions` to grant Accessibility and Screen Recording. A bare development binary is its own permission identity, and macOS may ask again after each rebuild. Release archives ship a signed `OpenDive.app` (see `packaging/macos/signing.sh`).

To build the release archive reproducibly, run `sh packaging/linux/dist.sh` (see [CONTRIBUTING.md](CONTRIBUTING.md#release-packaging)).

## Examples

**CLI.** [`examples/cli/quickstart.sh`](examples/cli/quickstart.sh) does the following, using only local commands:

```sh
opendive do "open calculator"                       # allowlisted launch
opendive desk "target galculator"                   # track this app's windows
opendive find 'button 7'
opendive desk "act press button 7"                  # Done.
opendive desk 'resolve button'                      # status=ambiguous candidates=8 (refuses to guess)
opendive desk "proc record add_five"                # learn a procedure from verified steps ...
opendive desk "act press button +" ; opendive desk "act press button 5"
opendive desk "proc stop" ; opendive desk "proc run add_five"
opendive run --target-title galculator "click AC"   # resolved locally: stats show "requests":0
```

Exit codes for `do`, `run` and `desk act`: `0` done (verified), `1` failed, refused, ambiguous or unverified, `2` stopped (run), `3` setup error.

**MCP.** Configure your client to run `opendive mcp --confirm deny`. [`examples/mcp/`](examples/mcp/README.md) has a client configuration, the tool list and `smoke.sh`, which runs `initialize`, `tools/list` and two tool calls over stdio. `opendive serve` exposes the same tools on a per-user Unix socket, and `opendive call <tool> '<json>'` uses it.

**C SDK.** [`examples/c/desk_query.c`](examples/c/desk_query.c):

```c
odr_options o = { .struct_size = sizeof o, .confirm_mode = ODR_CONFIRM_DENY };
odr_runtime *rt; odr_create(&o, &rt);
char out[65536];
size_t n = odr_desk_exec(rt, "act press button 7", 18, 1, out, sizeof out);   /* "Done." */
odr_destroy(rt);
```

```sh
cc desk_query.c -o desk_query $(pkg-config --cflags --libs opendive)
```

The core engine alone (`libdive.a`, [`dive.h`](libdive/include/dive.h)) is sans-I/O. You allocate `dive_memory_size()` bytes, call `dive_create`, then alternate `dive_feed` and `dive_poll`. See [`libdive/tests/c_abi_test.c`](libdive/tests/c_abi_test.c).

## Architecture

```diagram
 CLI (opendive ...)   MCP (stdio / Unix socket)   C ABI (odr_*)
          \                     |                     /
           +----------- runtime (one instance) ------+
           |  decision thread: sole writer of engine state
           |  workers: capture, AX (AT-SPI 2), input, monitor (XDamage/X11 events), aux, provider link
           |  SPSC/bounded queues between threads; every blocking call has a timeout
           +--> libdive core (sans-I/O, caller-owned memory, 0 steady-state heap allocations)
                engine (policy, verification, cancellation generations, virtual cursor)
                desk (map + 32-band spatial index), resolver, procedures, agent loop
           +--> platform layer: Linux X11/XTest/XDamage/XComposite/AT-SPI 2/zlib | macOS CG window list/CG events/AX/ImageIO| macOS CG/AX/ImageIO
```

- **Independent logical cursor and background-first execution.** The core keeps its own logical agent cursor (coordinates, trajectory, target identity, cancellation generation), separate from the on-screen overlay (on by default; `OPENDIVE_CURSOR_OVERLAY=0` hides it). On Linux the overlay is a shaped, input-transparent X11 window drawn from frames pre-rendered in Zig (`runtime/cursor_sprite.zig`) and kept server-side; it is hidden while the screen is captured, so models never see it. Background semantic actions (`DIVE_ACT_AX_PRESS`, `DIVE_ACT_SET_VALUE`) and window-targeted operations (`DIVE_ACT_BG_*`) are preferred. Foreground input requires `DIVE_EV_FOREGROUND_AUTH` or confirmation and is never escalated silently.
- **Model transport.** Requests run with `store=false`. Over WebSocket, turns chain through the connection-local cache; over HTTP, each turn is self-contained (task, bounded local summary, function results, current screenshot). The desktop map travels as per-turn input so instructions and tools stay a cacheable prefix. With `HTTPS_PROXY` set, the runtime opens the CONNECT tunnel itself and verifies TLS end to end through it; proxy sockets have 15 s send and receive timeouts.
- **Conflict-aware human control.** Conflicting human input on the target window, uncertain attribution, emergency cancellation, or any human input during shared foreground control bumps the generation (`DIVE_GEN_TAKEOVER` / `DIVE_GEN_CONFLICT`).
- **Event-driven observation and honest verification.** On Linux, a monitor thread subscribes to XDamage, SubstructureNotify and PropertyChange events, tracking X11 window IDs, stacking, geometry and damage. The AX worker keeps AT-SPI 2 event subscriptions across up to 8 tracked windows, including modal dialogs. Verification settles as soon as fresh independent evidence arrives, with bounded fallback deadlines.
- **Linux display backends.** `opendive capabilities` (MCP `opendive_capabilities`, C `odr_capabilities_json`) distinguishes `x11`, `xwayland`, `wayland` and `headless`, and reports XDamage, XComposite, XTest, AT-SPI 2, XDG portals and PipeWire. Control is implemented for X11 and XWayland only.
- **macOS process identity.** macOS charges privacy permissions to the *responsible* process, which for a command-line tool is the terminal or MCP client that started it. On macOS every command except `version` and `help` re-executes itself once with responsibility disclaimed (`OPENDIVE_RESPONSIBLE=1` marks the child), so the permissions belong to `OpenDive.app` in release installs. The parent is a waiter that holds no state: it shares the terminal and stdio, forwards signals sent by other processes (terminal signals already reach the child through the process group) and exits with the child's status. If the re-exec is unavailable, the command runs in-process as before. The service started by `call` and `desk` inherits the same identity. Release bundles are signed with one long-lived self-signed certificate, so the designated requirement (bundle id plus certificate) and the grants survive updates. `opendive permissions` reads progress from a fresh `permissions status` probe each second for at most 10 minutes, because a running process does not see a new Screen Recording grant. At the end it restarts a running service.
- **macOS adapter.** A monitor thread lists on-screen application windows from the window server (ids, owners, geometry and stacking need no permission; titles need Screen Recording). It polls with backoff, 250 ms after a change and up to 2 s while the desktop is stable, and lists at once on a map query or an action. Between listings it sleeps on a condition variable. The AX worker snapshots up to 8 windows of the target application (sheets and dialogs included) with one batched attribute read per element, and binds each window to its CGWindowID, so the map, the engine and the monitor share window identity. Keyboard focus comes from accessibility (the system-wide focused application), never from z-order or from the snapshot target. Background keys and text are posted to the owning process only when the target is that process's front window. Background pointer input is refused, and labelled controls use `AXPress` and `AXValue` instead. The takeover tap attributes pointer input to the window under the pointer. Keyboard input stays unattributed, and the engine treats it conservatively.
- **Perception.** Region capture, XComposite window capture with root-clip fallback, and zlib-compressed PNG encoding, all into caller-owned scratch buffers.
- **Deterministic core.** A single writer feeds events and monotonic time into caller-owned memory. The core returns commands and deadlines, and all platform calls and transport live in the runtime.
- **Desktop map.** One caller-sized block (`dive_desk_*`, additive to ABI 1) holds the map. Refs are bound to the snapshot that issued them. Resolution deduplicates Chromium parent and child wrapper labels, and refuses elements whose pixels contradict their accessibility data.
- **Executable memory.** Procedures record `state_changed`, `gone` and `title_changed` postconditions with structural anchors. Consequential steps always ask a person, and imported procedures stay untrusted until a verified run.

On Linux, GTK 4 reports window-relative positions, which the runtime converts using the window's X11 origin. Chromium needs `--force-renderer-accessibility`.

## Privacy and permissions

- **Nothing leaves the machine** unless an API key is configured and a model-assisted task cannot be resolved locally. In that case, the task text, a compact desktop map and **unredacted screenshots** of the main display are sent to the model provider.
- **MCP clients** receive tool results, including screenshots and the desktop map. Your client may forward them to its own provider.
- **Nothing is persisted by default.** Procedures are saved only to a path you choose. No logs or telemetry are written.
- **Permissions.** On Linux, access follows your X11 display and D-Bus session, and there are no prompts. On macOS, the window list (application names, window geometry and stacking) is read without a prompt. Element snapshots, actions and the takeover tap need Accessibility, and screenshots and window titles need Screen Recording. Both are granted to OpenDive itself, not to the terminal or MCP client that launches it, and `opendive permissions` walks you through them.
- **Safety.** Consequential actions (send, delete, purchase, credentials, system settings) require confirmation. Use `--confirm deny` when no person is present. `open <app>` launches only allowlisted applications.

Full details are in [PRIVACY.md](PRIVACY.md). To report vulnerabilities, see [SECURITY.md](SECURITY.md).

## Benchmarks

All numbers are *measured* on the Linux x86_64 release build in a Linux x86_64 container: Zig 0.17.1, ReleaseSafe build (microbenchmarks ReleaseFast), Xvfb at 1280x720, Openbox, AT-SPI 2, GTK3. Each comparison uses the frozen baseline commit `4a00bc5`, built the same way in the same container. No model or network was involved, so model-side savings are not measured. These numbers describe this environment only. They are not general performance claims.

| Workload (24 trials; ground truth from the application's own state file) | Baseline `4a00bc5` | Current (`0.0.1.rc-01`) |
| --- | --- | --- |
| Unique control: success, latency p50 / p95 / max | 24/24, 191 / 201 / 207 ms | `desk`: 24/24, 118 / 132 / 147 ms |
| Repeated control by row name: success, wrong target | 3/24 (coincidental), 0 | `desk`: 24/24, 0 |
| Repeated control latency p50 / p95 / max | 1272 / 1288 / 1288 ms | 117 / 125 / 128 ms |
| Full-screen capture and scale (20 runs) p50 / p95 | 8.78 / 11.61 ms | 4.68 / 6.16 ms |
| Screenshot encoding (20 runs) p50, mean size | 16.13 ms, 2700 KB (uncompressed) | 6.11 ms, 13 KB PNG on an empty Xvfb screen. Size depends on screen content. |
| Structured observation payload (`plan` / `find` / `map`) | n/a | 77 / 143 / 1673 bytes |
| MCP screenshot result (base64 JSON, 1280x720 test desktop) | n/a | 71.8 KB |
| Local service peak RSS / total CPU (48 desk operations) | n/a | 74.7 MiB / 3.78 s |
| CLI startup (`opendive version`, mean of 10) | 3 ms | 3 ms |
| Binary size, ReleaseSafe unstripped / release archive binary (stripped) | 10,349,376 B / n/a | 10,557,952 B / 1,725,896 B |
| Desk map memory (4096 elements, 0 heap allocations) | 2,209,656 B | 2,255,512 B |

Core microbenchmarks on 601 elements (5000 runs, ReleaseFast), p50 / p99, compared with the baseline:

- unchanged snapshot: 34 / 67 µs (baseline 29 / 47 µs)
- four damage rectangles: 4.7 / 9.4 µs (baseline 4.7 / 9.2 µs)
- relative query: 12.8 / 33 µs (baseline 12.7 / 27 µs)
- **anchor resolution of a repeated control: 217 / 454 µs (baseline 1186 / 1781 µs)**
- 64x40 region diff: 0.44 / 0.46 µs
- full-frame diff: 491 / 747 µs

To reproduce:

```sh
sh libdive/scripts/bench_desk.sh <baseline-binary> 24
cd libdive && zig build bench
DISPLAY=:N opendive bench --runs 20
```

## Validation

The release candidate passed the full Linux suite (`sh libdive/scripts/validate_linux.sh`): core unit and C ABI tests, runtime tests, WebSocket recovery tests, the GTK3 background-first suite, the desktop-map suite (34/34, GTK3 and Chromium) and the real-application suite (21/21, GTK4, modal dialogs, scrolling, unverified refusal, galculator, mousepad and MCP). It also passed the keyless demo (11/11) and a clean-container installation test from the release archive on Ubuntu 24.04. macOS was not validated for this release. `scripts/validate_macos.sh` exists for macOS hosts.

## Limitations

- **Research preview.** It is not production-ready and has no platform parity. Interfaces may change before 1.0, although the C ABI stays additive within ABI 1.
- **Linux needs X11 or XWayland.** On native Wayland without XWayland, OpenDive only reports portal and PipeWire availability. It does not capture or inject input.
- **Accessibility quality limits what can be resolved.** Applications without AT-SPI 2 support expose only pixels. Chromium needs accessibility enabled. Up to 8 windows are tracked at a time.
- **Background input is not universal.** Some toolkits ignore synthetic window-targeted X11 events. OpenDive reports those steps as `Unverified` instead of `Done`, and does not switch to foreground input without your authorization.
- **Verification is evidence-based, not semantic.** `Done.` means an independent pixel or accessibility change was observed after the action. It does not prove that the change was the one you intended.
- **Model escalation** uses the OpenAI Responses API only. Screenshots are not redacted. Voice input is macOS-only.
- **The binary archive** is built for x86_64 with glibc 2.36 or newer. Other architectures must build from source.
- **macOS** builds from the same sources but was not validated for this release. Expect rough edges. Background input covers keys and text only (no background clicks or scrolling), and whether an inactive application accepts them varies, so such steps may end as `Unverified`. Window changes are noticed by polling (up to 2 s late while the desktop is stable). Without Screen Recording, windows have no titles, so `target <text>` matches application names only.

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) for the engineering rules, [CHANGELOG.md](CHANGELOG.md) for release history, and [SECURITY.md](SECURITY.md) for vulnerability reports.

Licensed under the [Apache License 2.0](LICENSE).
