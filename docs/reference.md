# Moonwake reference

[Quick start](../README.md) · [Installation](#installation) · [Examples](#examples) · [Architecture](#architecture) · [Limitations](#limitations)

## Updates and permissions

The POSIX `sh` installer detects your OS/architecture (preferring native `arm64` on Apple Silicon even under Rosetta 2), verifies the archive SHA-256 against `SHA256SUMS`, installs atomically into `~/.local` with rollback protection, and installs `moonwake-update`:

```sh
moonwake-update                         # self-update on the preview channel
moonwake-update --channel stable        # switch to stable releases when 0.0.1 ships
moonwake-update --check                 # exit 0 if current, 10 if update available
~/.local/share/moonwake/install.sh --rollback
~/.local/share/moonwake/uninstall.sh
```

On macOS, AETHER Moonwake installs as `Moonwake.app` (in `~/Applications`, where Spotlight and Launchpad find it, with `moonwake` on your PATH linking into it; `--app-dir <dir>` picks another folder), and macOS grants the permissions to **AETHER Moonwake**, not to your terminal. `moonwake permissions` opens the right System Settings pane, waits while you turn AETHER Moonwake on, and continues by itself. You do not need to restart the terminal:

```sh
moonwake permissions          # Accessibility, then Screen Recording
moonwake permissions status   # check without prompting (exit 0 when both are granted)
moonwake doctor
```

## macOS app

Moonwake.app is the macOS product: one process that owns the AppKit run loop, the runtime and every window. Finder and LaunchServices start it with no arguments (bundle `dev.moonwake.agent`, menu bar only, macOS 15 or later); no terminal, shell script or subprocess is involved. The `moonwake` command is the same executable in a headless role.

- **Settings** is a native window with a non-customizable toolbar: General, Permissions, Intelligence and Voice. Every control is backed by behavior: the login item uses `SMAppService`, the shortcut is registered with the system (a combination another app owns is refused and the previous one kept), the language applies to every window, the mode gates model access, and dictation is a permission to start the microphone, never a trigger.
- **Materials** are `NSVisualEffectView` on macOS 15 and `NSGlassEffectView` on macOS 26 and later, chosen at run time. Appearance, Reduce Motion, Reduce Transparency and Increase Contrast follow the system, and the six languages are English, Spanish, Portuguese, French, German and Italian.
- **Preferences** live in the `dev.moonwake.agent` domain. A profile without a `Schema` value is migrated once: an existing OpenAI key keeps AI-assisted mode, anything else starts local, and a fresh install sees the welcome window. `moonwake app --prefs-domain dev.moonwake.<name>` (inside the bundle) selects a separate domain for fixture runs; there is no environment variable for it, and migration consults the shared Keychain only for the real domain.
- **Build and verify:** `sh packaging/macos/build_app.sh [--arch universal|arm64|x86_64]` builds ReleaseSafe, stripped, signs and runs `packaging/macos/verify_app.sh` (identity, minimum system, architectures, system-only dependencies, no build paths, signature). `sh packaging/macos/launch_app.sh [--typed] [--prefs-domain dev.moonwake.<name>]` opens the built app through LaunchServices. Set `MOONWAKE_SIGN_IDENTITY` (see `packaging/macos/signing.sh`) so permissions survive rebuilds; without it the signature is ad hoc and macOS asks again after each build. The build does not notarize.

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

The installer copies these files and records every one in `<prefix>/share/moonwake/install-manifest.txt`:

- `bin/moonwake`
- `lib/libmoonwake.a` and `lib/libmoonwake_core.a`
- `include/moonwake.h` and `include/moonwake_core.h`
- `lib/pkgconfig/moonwake.pc`
- documentation, examples and the demo under `share/`

**Uninstall:**

```sh
~/.local/share/moonwake/uninstall.sh          # or <prefix>/share/moonwake/uninstall.sh
```

It removes exactly the recorded files, plus any directories they leave empty. Procedure files you saved yourself are not touched.

### From source

```sh
# Zig 0.17.1 (pinned) and, on Ubuntu 24.04:
sudo apt-get install libx11-dev libxdamage-dev libxcomposite-dev libxtst-dev libxfixes-dev libatspi2.0-dev zlib1g-dev
cd core
zig build -Doptimize=ReleaseSafe     # zig-out/bin/moonwake, zig-out/lib/*.a, zig-out/include/*.h
./zig-out/bin/moonwake doctor
```

On macOS (experimental), install Xcode Command Line Tools and run `zig build -Doptimize=ReleaseSafe`, then `moonwake permissions` to grant Accessibility and Screen Recording. A bare development binary is its own permission identity, and macOS may ask again after each rebuild. Release archives ship a signed `Moonwake.app` (see `packaging/macos/signing.sh`).

From any host (for example Linux CI), `zig build check-macos-arm64` and `zig build check-macos-x86_64` type-check the macOS executable, library and tests for each architecture. They prove the macOS sources compile; they do not run them. The macOS code paths are exercised only by native macOS builds.

To build the release archive reproducibly, run `sh packaging/linux/dist.sh` (see [CONTRIBUTING.md](../CONTRIBUTING.md#release-packaging)).

## Examples

**CLI.** [`examples/cli/quickstart.sh`](../examples/cli/quickstart.sh) does the following, using only local commands:

```sh
moonwake do "open calculator"                       # allowlisted launch
moonwake desk "target galculator"                   # track this app's windows
moonwake find 'button 7'
moonwake desk "act press button 7"                  # Done.
moonwake desk 'resolve button'                      # status=ambiguous candidates=8 (refuses to guess)
moonwake desk "proc record add_five"                # learn a procedure from verified steps ...
moonwake desk "act press button +" ; moonwake desk "act press button 5"
moonwake desk "proc stop" ; moonwake desk "proc run add_five"
moonwake run --target-title galculator "click AC"   # resolved locally: stats show "requests":0
```

Exit codes for `do`, `run` and `desk act`: `0` done (verified), `1` failed, refused, ambiguous or unverified, `2` stopped (run), `3` setup error. `proc run` prints `ok steps=N` only when every step was verified; otherwise `unverified: <reason> at step N` (a failure exit, and an MCP error result) or `failed: <reason> at step N`. `act set <field> = <text>` reports `Done.` only when the field then holds exactly that text.

**MCP.** Configure your client to run `moonwake mcp --confirm deny`. [`examples/mcp/`](../examples/mcp/README.md) has a client configuration, the tool list and `smoke.sh`, which runs `initialize`, `tools/list` and two tool calls over stdio. `moonwake serve` exposes the same tools on a per-user Unix socket, and `moonwake call <tool> '<json>'` uses it.

**C SDK.** [`examples/c/desk_query.c`](../examples/c/desk_query.c):

```c
odr_options o = { .struct_size = sizeof o, .confirm_mode = ODR_CONFIRM_DENY };
odr_runtime *rt; odr_create(&o, &rt);
char out[65536];
size_t n = odr_desk_exec(rt, "act press button 7", 18, 1, out, sizeof out);   /* "Done." */
odr_destroy(rt);
```

```sh
cc desk_query.c -o desk_query $(pkg-config --cflags --libs moonwake)
```

The core engine alone (`libmoonwake_core.a`, [`moonwake_core.h`](../core/include/moonwake_core.h)) is sans-I/O. You allocate `moonwake_memory_size()` bytes, call `moonwake_create`, then alternate `moonwake_feed` and `moonwake_poll`. See [`core/tests/c_abi_test.c`](../core/tests/c_abi_test.c).

## OpenAI settings & floating voice HUD on macOS

Open `Moonwake.app` (or run `moonwake app`) to launch the native macOS floating assistant and menu bar icon.

- **Quick API key setup:** If no key is configured yet, or when you choose **OpenAI API Key & Settings…** (`⌘,`) or choose **Settings…** from the floating bar's context menu (right-click), a native frosted-glass setup panel opens. Click **Paste & Save** to validate and store an `sk-…` key from your clipboard into macOS Keychain in one click, or type into the secure field and press Return. Saving makes no API request. Use **Remove Key** or `moonwake key delete` to remove the stored key.
- **Latest OpenAI models & variable reasoning:** Choose between GPT-6.2 Sol (default), GPT-6.3 Astra, GPT-6.1 Terra and GPT-6 Luna, and adjust reasoning effort from `low` (default) through `medium`, `high`, `xhigh` and `max` (`none` is available for Terra and Luna). You can switch model or reasoning directly from the menu bar submenus or the Quick Setup panel; changes apply immediately to active idle floating sessions and to newly started CLI, MCP and service processes. Explicit `--model` and `--effort` options take priority (`MOONWAKE_MODEL` overrides the saved model and `OPENAI_API_KEY` overrides Keychain).
- **Voice-first floating HUD with automatic prompt fallback:** The floating HUD starts in voice mode using OpenAI's native `gpt-live-transcribe` streaming transcription session with local energy VAD (no audio is uploaded while silent). If no microphone is detected or microphone access is unavailable, Moonwake automatically opens the floating prompt cursor bar so you can type tasks immediately. All floating windows set `NSWindowSharingNone`, and the ScreenCaptureKit filter also excludes the Moonwake application, so they stay out of screen captures.
- **Floating bar:** Press **⌥Space** in any app to open or close the bar (the shortcut is skipped if another app already owns it; the menu bar item always works). It is one adaptive capsule, 428 pt wide and 56 pt tall, centered under the menu bar of the display that holds the pointer. It uses regular Liquid Glass on macOS 26 and later (including later releases, through the same system view) and a HUD blur on macOS 15, chosen at run time, and it follows the system appearance, accent color, Reduce Transparency, Increase Contrast and Reduce Motion. Text is shown in English, Spanish, Portuguese, French, German or Italian according to the system language (English otherwise). The editable instruction field is separate from the task status: while Moonwake works, the bar shows the current action and your request, with Pause and Stop on the right (Stop never moves) and a disclosure that opens the activity view, a list of the events the runtime actually reported for the task (kept in memory only) plus a field for corrections. Confirmations appear in the bar with the request, **Deny** and **Allow**: **Return denies, never approves**, Allow needs a click or Space on the focused button, Esc stops the task, and the answer carries the task, confirmation and action it was shown for, so a stale or repeated answer is refused by the runtime. If the bar is hidden when a prompt arrives, it opens without taking focus. Results stay until you dismiss them or send another request: completed (green check), unverified (orange warning with guidance to check the result yourself), failed (the request is editable for a retry) and stopped. Everything renders from the runtime's authoritative snapshot and capabilities (`mac_hud_model.zig`); Stop remains available whenever cancellation is possible, the spinner runs only while actively working, and while a stop completes the controls are disabled. You can always type: press Return to send. Click the microphone to dictate (a waveform follows the microphone level) or the same button, now an arrow, to send typed text. **Esc** clears typed text, then stops a cancellable task, or hides the bar when idle. Drag the bar anywhere: it reopens there while that display is connected. Up and Down recall earlier prompts (kept in memory only). Right-click for the model, Settings, the voice/typing switch, Stop Task and Hide Moonwake. Motion lasts about 0.15 to 0.2 s, can be interrupted and follows the Reduce Motion setting.

**Interface development (macOS, Debug builds only).** `MOONWAKE_HUD_PREVIEW=<scene> moonwake app` opens the floating bar on synthetic state with working controls and no key, network or permissions (scenes: `idle`, `listening`, `working`, `working-open`, `activity-full`, `paused`, `confirm`, `confirm-press`, `confirm-type`, `confirm-long`, `stopping`, `completed`, `unverified`, `failed`, `stopped`, `long`, `notice`, `nomic`). `MOONWAKE_HUD_APPEARANCE=dark|light`, `MOONWAKE_HUD_LANG=<code>` and `MOONWAKE_HUD_BLUR=1` (the macOS 15 material) select the variant, and `sh core/scripts/validate_hud.sh` drives the real controls and key events through scripted scenarios. A Debug build started with `MOONWAKE_HUD_LIVE_SHOT=<dir>` photographs the real bar over a neutral stand-in backdrop (these two windows only, never the desktop) whenever `<dir>/request` appears; the file holds the output path. Release builds contain none of this.

## Architecture

On macOS, open Moonwake from Spotlight, Launchpad or `~/Applications`, or run `moonwake app` to launch the menu bar icon and floating HUD (`mac_menu.zig`, `mac_session.zig`, `mac_session_events.zig`, `mac_hud_model.zig`, `mac_hud_layout.zig`, `mac_hud_strings.zig`, `mac_hud_activity.zig`, `mac_hud_wave.zig`, `mac_float_hud.zig` with its `_state`, `_view`, `_render`, `_body` and `_actions` modules, `mac_float_place.zig`, `mac_glass.zig`, `mac_hotkey.zig`, `mac_a11y.zig`, `mac_settings_panel.zig`). The main thread runs the AppKit UI and synchronizes from the runtime's thread-safe lifecycle snapshot on a lightweight timer; automation and capture run only while a floating session is active. CLI and MCP sessions run independently.

The `aether-moonwake` project builds the `moonwake` CLI. C clients use `moonwake_core.h` and `moonwake_*` for the core, or `moonwake.h` and `odr_*` for the runtime (including additive ABI 1 lifecycle extensions `odr_snapshot`, `odr_submit_v2`, `odr_pause`, `odr_resume_v2`, `odr_stop_v2`, `odr_confirm_v2`, `odr_safety_answer_v2` and `odr_next_event_v2`). Recompile clients against the renamed core symbols. On macOS the new bundle identity requires fresh permissions and uses a separate Keychain service.

```text
 CLI (moonwake ...)   MCP (stdio / Unix socket)   C ABI (odr_*)
          \                     |                     /
           +----------- runtime (one instance) ------+
           |  decision thread: sole writer of engine, agent & task lifecycle state
           |  dual-lane inbox: priority control lane (stop/pause/resume/confirm/takeover/submit) + bounded data lane
           |  workers: capture, AX (AT-SPI 2), input, monitor (XDamage/X11 events), aux, confirm, provider link
           |  coherent mutex-published RuntimeSnapshot; every blocking call has a timeout
           +--> libmoonwake_core (sans-I/O, caller-owned memory, 0 steady-state heap allocations)
                engine (policy, verification, cancellation generations, virtual cursor)
                task_lifecycle (correlated task/op/confirm IDs, revisions, capabilities, single terminal outcome)
                desk (map + 32-band spatial index), resolver, procedures, agent loop
           +--> platform layer: Linux X11/XTest/XDamage/XComposite/AT-SPI 2/zlib | macOS ScreenCaptureKit/CG window list/CG events/AX + AXObserver/ImageIO
```

- **Independent logical cursor and background-first execution.** The core keeps its own logical agent cursor (coordinates, trajectory, target identity, cancellation generation), separate from the on-screen overlay (on by default; `MOONWAKE_CURSOR_OVERLAY=0` hides it). On Linux the overlay is a shaped, input-transparent X11 window drawn from frames pre-rendered in Zig (`runtime/cursor_sprite.zig`) and kept server-side; it is hidden while the screen is captured, so models never see it. In the macOS app the decision thread leaves the newest cursor state in a one-slot mailbox (`runtime/mac_cursor_feed.zig`) and wakes the main run loop, where a click-through panel draws it (`runtime/mac_cursor_overlay.zig`); the capture filter excludes it with the rest of the application. The headless macOS command line has no overlay. Background semantic actions (`MOONWAKE_ACT_AX_PRESS`, `MOONWAKE_ACT_SET_VALUE`) and window-targeted operations (`MOONWAKE_ACT_BG_*`) are preferred. With `confirm_risk` below 3, foreground input requires `MOONWAKE_EV_FOREGROUND_AUTH` or confirmation; the automatic mode (3) runs it and relies on takeover.
- **Model transport.** Requests run with `store=false`. Over WebSocket, turns chain through the connection-local cache; over HTTP, each turn is self-contained (task, bounded local summary, function results, current screenshot). The desktop map travels as per-turn input so instructions and tools stay a cacheable prefix. On a chained WebSocket turn only the map lines that changed since the last map the model received are sent (core `map_delta.zig`); the base advances only when a response commits on top of the turn that carried it, and a fresh chain or a large change sends the full map. With `HTTPS_PROXY` set, the runtime opens the CONNECT tunnel itself and verifies TLS end to end through it; proxy sockets have 15 s send and receive timeouts.
- **Conflict-aware human control.** Conflicting human input on the target window, uncertain attribution, emergency cancellation, or any human input during shared foreground control bumps the generation (`MOONWAKE_GEN_TAKEOVER` / `MOONWAKE_GEN_CONFLICT`).
- **Event-driven observation and honest verification.** On Linux, a monitor thread subscribes to XDamage, SubstructureNotify and PropertyChange events, tracking X11 window IDs, stacking, geometry and damage. The AX worker keeps AT-SPI 2 event subscriptions across up to 8 tracked windows, including modal dialogs. Verification settles as soon as fresh independent evidence arrives, with bounded fallback deadlines.
- **Linux display backends.** `moonwake capabilities` (MCP `moonwake_capabilities`, C `odr_capabilities_json`) distinguishes `x11`, `xwayland`, `wayland` and `headless`, and reports XDamage, XComposite, XTest, AT-SPI 2, XDG portals and PipeWire. Control is implemented for X11 and XWayland only.
- **macOS process identity.** macOS charges privacy permissions to the *responsible* process, which for a command-line tool is the terminal or MCP client that started it. On macOS every command except `version` and `help` re-executes itself once with responsibility disclaimed (`MOONWAKE_RESPONSIBLE=1` marks the child), so the permissions belong to `Moonwake.app` in release installs. The parent is a waiter that holds no state: it shares the terminal and stdio, forwards signals sent by other processes (terminal signals already reach the child through the process group) and exits with the child's status. If the re-exec is unavailable, the command runs in-process as before. The service started by `call` and `desk` inherits the same identity. Release bundles are signed with one long-lived self-signed certificate, so the designated requirement (bundle id plus certificate) and the grants survive updates. `moonwake permissions` reads progress from a fresh `permissions status` probe each second for at most 10 minutes, because a running process does not see a new Screen Recording grant. At the end it restarts a running service.
- **macOS adapter.** A monitor thread lists on-screen application windows from the window server (ids, owners, geometry and stacking need no permission; titles need Screen Recording). It polls with backoff, 250 ms after a change and up to 2 s while the desktop is stable, and lists at once on a map query, an action, an observation request or an accessibility window notification. The AX worker keeps one `AXObserver` on the snapshotted application (`mac_observer.zig`; window created, moved, resized, retitled, value, focus, sheet, menu and layout notifications), pumps it every 25 ms without blocking and snapshots at most every 30 ms after notifications, so verification settles on accessibility evidence as it does with AT-SPI on Linux. Capture uses a ScreenCaptureKit stream at model resolution (`mac_sck.zig`): the sample callback copies the frame into one back buffer and returns, holding no surface; frames with status Idle cost nothing; the output size is fixed at start; the stream starts on demand and stops when the capture worker goes idle. CoreGraphics capture is the fallback (`MOONWAKE_CAPTURE=cg`). Between listings it sleeps on a condition variable. The AX worker snapshots up to 8 windows of the target application (sheets and dialogs included) with one batched attribute read per element, and binds each window to its CGWindowID, so the map, the engine and the monitor share window identity. Keyboard focus comes from accessibility (the system-wide focused application), never from z-order or from the snapshot target. Background keys and text are posted to the owning process only when the target is that process's front window. Background pointer input is refused, and labelled controls use `AXPress` and `AXValue` instead. The takeover tap attributes pointer input to the window under the pointer. Keyboard input stays unattributed, and the engine treats it conservatively.
- **Perception.** Region capture, XComposite window capture with root-clip fallback, and zlib-compressed PNG encoding, all into caller-owned scratch buffers.
- **Egress redaction.** One path for every frame that leaves the process (model requests and MCP screenshots): the AX worker publishes secure-field rects anchored to their windows, the capture worker re-anchors them to the monitor's current window positions, adds every window of an excluded application, and core `redact.zig` paints them opaque with `@Vector` stores on a scratch copy before encoding. At most 32 rects per frame; overflow merges into a bounding box (fail closed).
- **Model guards.** The decision thread scans each turn's map with core `injection.zig`; a hit taints the task, so every proposal that can type, press or submit is raised to the confirmation level until the task ends. Every proposal is lowered with core `action_ladder.zig` to the least intrusive equivalent rung (accessibility action, window-targeted input, foreground), using per-window platform capabilities; a window-rung failure or no-effect result removes the window rung for that window for the rest of the task. The ladder never climbs to the foreground on its own.
- **Linearization protocol.** `sequencer.zig` (sans-I/O) is the single authority for ordering; the runtime wraps every call in one mutex (`runtime_owner.zig`), so the order of acquisition is the linearization order. The mutex orders only Stop, activation, takeover and owner capture. The cancellation generation itself (`moonwake_cancel`, signal-safe, generation 0 is real) stays a lock-free atomic: those steps bump or read it inside the critical section, while decision-thread safety-net reads and signal-handler bumps happen outside the lock and are reconciled by the generation comparison at every boundary. Linearization points: *admission* (`reserve` plus pending registration; a full pending set or an exhausted id space is `rejected_queue_full`, never an eviction), *Stop* (generation bump, coverage watermark and epoch in one step; a text Stop covers only the requests reserved before it, and does not cancel an active task it does not cover), *activation* (coverage check, owner publication and generation read in one step: either the Stop came first and the request settles as stopped, or the Stop's bump is newer than the generation the work captured), *takeover* (bump plus owner capture), *owner-bound Stop* (a paused task's Escape acts only while that task still owns the generation), *correction* (revokes every outstanding function token) and *terminal commit* (the task releases ownership). Pending admissions are an exact bounded set, so any handling order is correct. A request recorded as covered is settled under its own id and never starts work. The independent sequential reference model and bounded exhaustive interleavings are in `sequencer.zig`; threaded stress and adversarial orderings are in `lifecycle_linearize_test.zig`. Assumptions: one decision thread, mutex fairness not required (every critical section is bounded and non-blocking), a call that returns is visible to later calls.
- **Result delivery.** The bounded result journal (64 records, full event text capacity, UTF-8-safe truncation) is separate from the lossy event ring. A waiter pins its request id; pins are reference-counted, so overlapping waiters on one id never release each other, and a pinned correction also protects its parent task's record, so the handoff from a correction to its parent cannot lose the outcome. At most 16 ids are pinned at once (beyond that the waiter relies on its deadline), and the limit is kept below half the journal so eviction always finds an unprotected victim (compile-time check). Eviction builds the protected set once and removes the oldest unprotected record in a single pass (O(capacity) under the event mutex); the oldest record is dropped only if every record is protected. Unpinned records expire after 10 minutes. A waiter makes a last journal and snapshot check before reporting a timeout. Admission backpressure, not eviction, bounds the number of in-flight requests.
- **Shutdown.** `destroy` closes admission, closes every worker queue (a closed queue refuses new work and lets its consumer drain and exit, so a full queue cannot block a join), joins every worker, and only then frees storage. CLI helper threads (stdin reader, event printer) are joined by their owner before `destroy`. A failed provider enqueue returns its scratch buffer to the pool. The decision loop handles at most 64 messages per iteration, so continuous producers cannot starve Stop, the safety net or the pump. CLI output is bounded: while a helper thread prints, each write has a 250 ms monotonic deadline and a cancellation flag checked every 25 ms (pipes and sockets are written without changing the descriptor's blocking mode), so a consumer that stopped reading, or reads one byte at a time, cannot hold up the join. When a bounded write drops part of a record, the next record starts on a fresh line so line-delimited consumers see one damaged line, not two merged ones. The service socket applies 10 s send and receive timeouts per connection.
- **Deterministic core.** A single writer feeds events and monotonic time into caller-owned memory. The core returns commands and deadlines, and all platform calls and transport live in the runtime.
- **Desktop map.** One caller-sized block (`moonwake_desk_*`, additive to ABI 1) holds the map. Refs are bound to the snapshot that issued them. Resolution deduplicates Chromium parent and child wrapper labels, and refuses elements whose pixels contradict their accessibility data.
- **Executable memory.** Procedures record `value_is_param`, `value_changed`, `state_changed`, `appears`, `gone` and `title_changed` postconditions with structural anchors. Consequential steps always ask a person, and imported procedures stay untrusted until a human-approved run in which every step was verified with strong evidence.
- **Semantic verification and bounded recovery.** A dispatched action, an acknowledgement or a redraw is never proof. `core/src/verify.zig` (pure, no allocation) captures evidence before each replayed step and compares fresh observations afterwards, bound to the step's window id and control identity (element id plus desk node generation, so a recreated or reused id is a different control). A typed value is accepted only on exact equality: the element mirror keeps a hash of the full raw value next to its 96-byte copy, so a longer value is proven by hash and a matching stored prefix, and a prefix, an extra suffix or a truncated copy alone never counts. A state that already held before the action, several matching controls, a secure field, a replaced control or a stale mirror is `unverified`, not verified. Outcomes are `verified`, `pending`, `unverified`, `failed` and `stopped`; the first unverified step ends the run and the steps after it are not executed. Legacy expectations: `window_changed` is bound to the step's window and satisfied only by an accessibility content change there (pixel damage alone is `unverified`), a step recorded with no expectation (`none`) is always `unverified`, and neither earns trust, nor does an unverified run count as a success or a failure of the procedure. `core/src/recovery.zig` (pure) holds the budgets: a missing, ambiguous or disabled target is observed again up to 4 times within 1.5 s with deterministic exponential backoff (10 ms doubling to 160 ms, no jitter), a failed refresh up to 3 times, and an action up to 2 times, only when the engine confirmed it did not run (a stale target, a focus change, a full queue) or when repeating it is safe by nature (`set_value`, `focus`, `select`, not consequential). A press, key or scroll whose acknowledgement was lost is never repeated; the run waits for evidence and then ends `unverified`. Unexpected-window detection checks for a new visible window of the application on resolution faults and on selected verification-deadline paths (not before every action or successful step); when `poll` advances after a met expectation it replaces the window baseline without checking, and the guard is disabled when the baseline exceeds 16 windows (`base_cap`), while anchor and identity checks still apply. Stop, takeover, denial and any generation change drop pending recovery at the next boundary (`Runner.setGen`, checked by `next`, `executedResult`, `poll` and `observationFailed`), acknowledgements carry a per-dispatch token, and a stopped run touches no counters. Waits are absolute monotonic deadlines slept toward in at most 5 ms cancellable slices (`runtime_desk_replay.zig`); no model is called.

On Linux, GTK 4 reports window-relative positions, which the runtime converts using the window's X11 origin. Chromium needs `--force-renderer-accessibility`.

## Benchmarks

All numbers are *measured* on the Linux x86_64 release build in a Linux x86_64 container: Zig 0.17.1, ReleaseSafe build (microbenchmarks ReleaseFast), Xvfb at 1280x720, Openbox, AT-SPI 2, GTK3. Each comparison uses the frozen baseline commit `4a00bc5`, built the same way in the same container. No model or network was involved, so model-side savings are not measured. These numbers describe this environment only. They are not general performance claims.

| Workload (24 trials; ground truth from the application's own state file) | Baseline `4a00bc5` | Recorded (`0.0.1.rc-01`) |
| --- | --- | --- |
| Unique control: success, latency p50 / p95 / max | 24/24, 191 / 201 / 207 ms | `desk`: 24/24, 118 / 132 / 147 ms |
| Repeated control by row name: success, wrong target | 3/24 (coincidental), 0 | `desk`: 24/24, 0 |
| Repeated control latency p50 / p95 / max | 1272 / 1288 / 1288 ms | 117 / 125 / 128 ms |
| Full-screen capture and scale (20 runs) p50 / p95 | 8.78 / 11.61 ms | 4.68 / 6.16 ms |
| Screenshot encoding (20 runs) p50, mean size | 16.13 ms, 2700 KB (uncompressed) | 6.11 ms, 13 KB PNG on an empty Xvfb screen. Size depends on screen content. |
| Structured observation payload (`plan` / `find` / `map`) | n/a | 77 / 143 / 1673 bytes |
| MCP screenshot result (base64 JSON, 1280x720 test desktop) | n/a | 71.8 KB |
| Local service peak RSS / total CPU (48 desk operations) | n/a | 74.7 MiB / 3.78 s |
| CLI startup (`moonwake version`, mean of 10) | 3 ms | 3 ms |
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
sh core/scripts/bench_desk.sh <baseline-binary> 24
cd core && zig build bench
DISPLAY=:N moonwake bench --runs 20
```

## Validation

RC-01 passed the full Linux suite (`sh core/scripts/validate_linux.sh`): core unit and C ABI tests, runtime tests, WebSocket recovery tests, the GTK3 background-first suite, the desktop-map suite (34/34, GTK3 and Chromium) and the real-application suite (21/21, GTK4, modal dialogs, scrolling, unverified refusal, galculator, mousepad and MCP). It also passed the keyless demo (11/11) and a clean-container installation test from the release archive on Ubuntu 24.04. macOS was not validated for this release. `scripts/validate_macos.sh` exists for macOS hosts.

## Limitations

- **Research preview.** It is not production-ready and has no platform parity. Interfaces may change before 1.0, although the C ABI stays additive within ABI 1.
- **Linux needs X11 or XWayland.** On native Wayland without XWayland, AETHER Moonwake only reports portal and PipeWire availability. It does not capture or inject input.
- **Accessibility quality limits what can be resolved.** Applications without AT-SPI 2 support expose only pixels. Chromium needs accessibility enabled. Up to 8 windows are tracked at a time.
- **Background input is not universal.** Some toolkits ignore synthetic window-targeted X11 events. AETHER Moonwake reports those steps as `Unverified` instead of `Done`, and does not switch to foreground input without your authorization.
- **Verification is evidence-based, not semantic.** `Done.` means an independent pixel or accessibility change was observed after the action. It does not prove that the change was the one you intended.
- **Model escalation** uses the OpenAI Responses API only. Screenshot redaction covers the tracked application's secure fields and excluded applications only. The prompt-injection tripwire recognises known phrases in six languages in the accessibility map, not text that appears only in pixels. Voice input is macOS-only.
- **Label checks are a safety net, not a boundary against hostile text.** The risk words and the prompt-injection tripwire read zero-width characters in two ways: all ignored, or all as word breaks. Text that hides one inside a word and uses another as the only break between words can match neither reading, so a control with such a label may not ask for confirmation. Screen text stays untrusted data in every case.
- **Crop suggestions follow known controls.** The `moonwake desk plan` query builds crops from the frames of changed controls. When one repaint covers both a control and an area without any, the crops can leave out that area. Request `goal=visual` when complete pixels matter. The model's own screenshots do not use these crops.
- **Repeated controls with equally distant labels.** When two labels are exactly as far from a repeated control, a saved procedure can remember one and later compare against the other. The control then scores lower and may be reported missing.
- **Use a private `TMPDIR` for the local service.** If `TMPDIR` names a directory that other users can write to and that lacks the sticky bit, another local user can swap the socket folder while the service starts and make it set mode 0600 on another of your files.
- **Install prefixes that contain a line break** install, but the uninstaller leaves their files behind. Remove that prefix by hand.
- **The Linux binary archive** is built for x86_64 with glibc 2.36 or newer. Other architectures must build from source.
- **macOS** builds from the same sources but was not validated for this release. Expect rough edges. Background input covers keys and text only (no background clicks or scrolling), and whether an inactive application accepts them varies, so such steps may end as `Unverified`. The tracked application's window changes arrive as accessibility notifications. Other applications' windows are noticed by polling (up to 2 s late while the desktop is stable). Without Screen Recording, windows have no titles, so `target <text>` matches application names only.

## Privacy and permissions

- When a key is configured and a task needs a model, the task text, a compact desktop map and screenshots of the main display are sent to the model provider. Screenshots have secure fields of the tracked application and windows of excluded applications (password managers by default, `MOONWAKE_REDACT_APPS` for more) painted out; everything else on the main display is visible.
- **MCP clients** receive tool results, including screenshots and the desktop map. Your client may forward them to its own provider.
- **Local history.** Procedures are saved only to a path you choose. No logs or telemetry are written.
- **Permissions.** On Linux, access follows your X11 display and D-Bus session, and there are no prompts. On macOS, the window list (application names, window geometry and stacking) is read without a prompt. Element snapshots, actions and the takeover tap need Accessibility, and screenshots and window titles need Screen Recording. Both are granted to AETHER Moonwake itself, not to the terminal or MCP client that launches it, and `moonwake permissions` walks you through them.
- **Safety.** In the default automatic mode only severe actions require confirmation (see the README); `--confirm ask` confirms every consequential action (send, delete, purchase, credentials, system settings). The engine recognises them by whole-word labels in English, Spanish, Portuguese, French, German and Italian, by key combinations (for example Command or Control with Return or Delete), and by the control a Return, Enter or Space press would activate. Use `--confirm deny` when no person is present. `open <app>` launches only allowlisted applications.

Full details are in [PRIVACY.md](../PRIVACY.md). To report vulnerabilities, see [SECURITY.md](../SECURITY.md).
