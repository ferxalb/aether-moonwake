# Changelog

All notable changes to AETHER Moonwake are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/). Before 1.0, minor versions may contain breaking changes. ABI changes stay additive within C ABI 1.

## [Unreleased]

### Added

- Automatic approval mode, now the default. It asks only before severe actions: payments, irreversible effects (erase, format, delete all, empty the Trash, shut down and similar), typing into secure fields, any committing step after on-screen prompt injection, and provider safety checks. Deleting, sending and account changes run without asking when your own instruction asked for them. Taking foreground control no longer asks; your input still stops the action.
- **Settings > General > Approvals** (Auto or Ask), `--confirm auto|ask|deny` and `ODR_OPT_ASK_EVERY_TIME`.

### Changed

- A confirmation now waits 120 s by default instead of 30 s.
- `--confirm dialog` and `--confirm deny` keep asking before every consequential step.

### Fixed

- Moving the mouse or clicking to answer a confirmation no longer counts as taking over, which cancelled the request and paused the task. Escape still cancels at once.

## [0.0.1.rc-06] — Preview

### Fixed

- macOS shows the agent cursor. The engine already tracked it, but the macOS adapter discarded every update, so nothing appeared on screen. The app now draws it in a click-through panel that follows accessibility presses and pointer actions, without moving the user's pointer, and hides after 2.5 s without changes. It redraws only when the engine reports a change. The command line on macOS still draws no cursor.
- macOS screenshots leave out Moonwake's own windows (the floating bar, settings and agent cursor). The ScreenCaptureKit filter now excludes the application instead of relying on the window sharing type, so these windows can no longer cover a target in what the model sees.
- A follow-up sent within 10 minutes of a failed model task now continues that conversation instead of starting from nothing. The provider chain is rebuilt from the local session store. A request the agent never ran (no API key or local-only) no longer reopens an older task.

## [0.0.1.rc-05] — Preview

### Added

- Deterministic context engine for the OpenAI agent path (`core/src/session.zig`, `ctx_budget.zig`, `ctx_compact.zig`, `ctx_compile.zig`, `agent_ctx.zig`): bounded protected, working, episodic and observation memory with provenance and revisions; per-model token limits with exact, estimated and unknown accounting; admission before dispatch; deterministic incremental compaction with hysteresis; rotation of a chained conversation near capacity; a typed capacity error when mandatory context cannot fit. `zig build bench-context` measures it.

- Activity timeline in the macOS floating bar: the original instruction is shown apart from a chronological, scrollable list of the runtime events of the task, with a distinct symbol for actions, warnings, failures, takeover and results. A result shows the outcome the runtime reported (done, failed, stopped or not verified), never one inferred from a dispatched action. Rows come from a fixed pool of 16, so memory stays bounded.
- Confirmations name the action only from the engine's own description of it (`core/src/confirm_meta.zig`: the kind of input, the target control and the text it carries). The approval button then reads the action (for example Press Control or Type Text); a confirmation without that description keeps the generic Allow. Task, confirmation and action ids, timeouts and duplicate rejection are unchanged.
- The idle bar shows the Moon's current phase (SF Symbols moon phases, from the mean synodic cycle).
- `MOONWAKE_INPUT=typed` keeps the macOS microphone closed for the whole run.
- Debug-only live capture (`MOONWAKE_HUD_LIVE_SHOT`) of the real bar over a neutral backdrop.
- Authoritative, platform-independent task lifecycle (`core/src/task_lifecycle.zig`) with correlated task, child-operation and confirmation identities, monotonic state revisions, capability derivation and a single-terminal-outcome guarantee (`done`, `unverified`, `failed`, `stopped`).
- Dual-lane priority inbox (`PriorityInbox`) protecting critical control transitions (`stop`, `pause`, `resume`, confirmations, takeover, submit) against data/frame queue saturation, plus coherent thread-safe runtime snapshots and explicit admission results.
- Additive C ABI 1 runtime extensions (`odr_snapshot`, `odr_submit_v2`, `odr_pause`, `odr_resume_v2`, `odr_stop_v2`, `odr_confirm_v2`, `odr_safety_answer_v2`, `odr_next_event_v2`) and lifecycle status fields in `moonwake_status`.
- Semantic verification for procedure replay (`core/src/verify.zig`): evidence is captured before each step and compared with fresh observations bound to the step's window, control identity and cancellation generation. Typed values are accepted only on exact equality (hash of the full value plus the stored prefix), and outcomes distinguish verified, pending, unverified, failed and stopped.
- Bounded local recovery (`core/src/recovery.zig`, `core/runtime/runtime_desk_replay.zig`): observation retries, target re-resolution and, only when safe, action repeats, each with a fixed budget, deterministic backoff, monotonic deadlines and cancellation checks at every boundary. Unexpected-window detection stops the run when a new visible window of the application is observed on a resolution fault or selected verification-deadline path (disabled when the baseline exceeds 16 windows; advancing after a met expectation refreshes the baseline without checking). `Procedure.unverified` counts runs that ended without proof; `proc info` and `stats` report it.
- Thin, SDK-compiled Objective-C (`.m`, `-fobjc-arc -Wall -Wextra -Werror`) adapters behind narrow C11 interfaces for macOS: `core/runtime/mac_pal_sck.m` / `mac_pal_sck.h` (ScreenCaptureKit `SCStreamOutput` conformance, compiler-generated blocks and pixel-buffer locking with explicit ownership contracts) and `core/runtime/mac_pal_appkit.m` / `mac_pal_appkit.h` (typed AppKit/Foundation helpers without eagerly linking AppKit into headless CLI binaries).
- Native Apple SDK ABI conformance test (`core/tests/macos_abi_test.m`, `zig build test-macos-abi`, `check-macos-abi-arm64`, `check-macos-abi-x86_64`) verifying struct sizes, alignments and offsets (mirrored in Zig tests in `cf.zig` and `mac_sck.zig`), SDK constants, callback signatures, selector arity, `@encode(BOOL)` encodings and ARC block copy/dispose and autorelease-pool lifetimes. Integrated into `core/scripts/validate_macos.sh`; Linux CI runs Zig-only `check-macos-arm64` / `check-macos-x86_64` checks (labeled distinctly from Apple SDK compilation and native execution).
- Moonwake.app is the macOS product. A first-run welcome window (Try locally or Configure AI, with permissions requested one at a time and a read-only first task), a native Settings window with a non-customizable toolbar (General, Permissions, Intelligence, Voice) and a short menu (status, Open Moonwake, dictation, task controls, Settings, About, Quit) replace the OpenAI-only Quick Setup panel. All text is available in six languages.
- Local-only admission (`Options.local_only`, the macOS default): a task that needs a model is refused with an explanation, nothing is sent and no key is loaded. AI-assisted mode is an explicit choice in Settings. Typed input is the default; dictation must be allowed in Settings and is started only by an explicit click or menu choice, and `MOONWAKE_INPUT=typed` still forbids the microphone outright.
- Typed settings model (`core/runtime/app_settings.zig`) with one-time migration of existing profiles, open at login through `SMAppService`, a configurable global shortcut that keeps the previous one when another app owns the new combination, live Accessibility, Screen Recording and microphone status refreshed when the app becomes active, and input-device selection for dictation.
- `packaging/macos/build_app.sh`, `verify_app.sh` and `launch_app.sh`: a reproducible local universal (Apple silicon and Intel) ReleaseSafe app build, bundle verification (identity, system-only dependencies, signature) and LaunchServices launch. The app command accepts `--prefs-domain dev.moonwake.<name>` to keep a fixture run's preferences in a separate domain.

### Changed

- The OpenAI key and model controls moved from the menu into Settings > Intelligence; the menu no longer carries provider configuration. The floating bar no longer opens in voice mode by default.
- The macOS floating bar is redesigned as one adaptive capsule (428 pt wide, 56 pt compact) on regular Liquid Glass (macOS 26 and later) or a HUD blur (macOS 15). The pause control, the spinner droplet and the narration bubble are folded into it. It separates the editable field from task status, shows an activity view built only from events the runtime reported, answers confirmations inside the bar (confirm mode `ui`; Return denies and never approves, and every answer carries its task, confirmation and action ids), keeps terminal results until dismissed, distinguishes unverified from completed, offers an editable retry after a failure, and is available in English, Spanish, Portuguese, French, German and Italian. Debug builds include a synthetic preview and a scripted interaction check (`core/scripts/validate_hud.sh`).
- The macOS floating bar uses system controls throughout: plain Liquid Glass that follows the light or dark appearance instead of a fixed cyan tint, glass bezel buttons (`NSBezelStyleGlass`, circular border, primary tint for Stop) for the microphone, Stop and the corner pause control, and the system spinner as the activity indicator. The narration bubble is system glass instead of forced white, without the drawn cursor marker. Earlier releases than macOS 26 fall back to borderless symbol buttons on a blur.
- The macOS floating HUD now renders exclusively from the runtime's authoritative snapshot and capabilities (`mac_hud_model.zig`), separating microphone state, transient notifications and terminal outcomes.
- macOS ScreenCaptureKit and fragile AppKit/Foundation calls now route through the SDK-compiled Objective-C adapters, keeping all policy, locking, wait-slot bookkeeping and state management in Zig while removing `core/runtime/mac_block.zig` (manual `_NSConcreteStackBlock` construction) and manual `objc_msgSend_stret` branching on x86_64. `activateIgnoringOtherApps:` now uses `-[NSApplication activate]` on macOS 14+ with an availability-guarded fallback.

### Security

- Consequential-action and prompt-injection checks now recognize words split by zero-width characters or soft hyphens (see the remaining limits in `docs/reference.md`). Keypad Enter and key combinations such as Shift+Command+D count as consequential in procedures.
- Malformed, oversized or excess provider safety checks are refused instead of dropped, and truncated arguments for typed text, function calls and modifier keys are rejected. Unrecognized multi-character key names are no longer typed as text. Batch summaries give only the length of typed text.
- Provider connections require `wss://` or `https://`, header values with control characters are rejected, direct WebSocket handshakes have socket timeouts, and a failed send closes the connection. API key buffers are wiped after use.
- The local service socket lives in an owner-only folder and accepts only connections from the same user. When `TMPDIR` is set the path is now `$TMPDIR/moonwake-<uid>/service.sock`.
- `desk proc save` and `load` accept only regular files, do not follow symbolic links and create files with mode 0600. Oversized files and malformed procedure records are rejected.
- The installer validates version strings, rejects archives with special files or unsafe link targets, and treats the install prefix as literal text.

### Fixed

- A live correction no longer disappears from a rebuilt request when it ages out of the 24-entry ring, when the note buffer is full or when the 1,200-byte summary is cut oldest-first; it is kept exactly and sent until the remote conversation holds it.
- Bounded copies of multibyte text (function results, summaries, steering) no longer split UTF-8 sequences; omissions carry an explicit marker, and a correction too long to steer is delivered through a fresh request instead of a truncated steer.
- A retried response no longer duplicates its text in the context; a duplicate completion event is applied once; typed text and `set_text` arguments are no longer kept in the progress summary; requests send `truncation: disabled` and `max_output_tokens` instead of relying on silent provider truncation.
- Procedure replay no longer ends `failed`, counts a failure or invalidates a procedure when an earlier dispatch of the step may have run: repeat-budget exhaustion, a later non-execution or denial, resolution exhaustion, an untrusted anchor and an observation outage now end `unverified` and leave the failure counters and trust alone. A confirmed execution whose expectation stays unmet is still a failure.
- Procedure replay no longer reports success without evidence. A step with no recorded expectation was accepted as met; `window_changed` was satisfied by any window; `value_changed` by any metadata update of the element; `value_is_param` by a matching prefix or an extra suffix; `title_changed` by a different window that reused the slot; `appears` and `gone` by states that already held. Each now needs a fresh transition on the bound identity, and the weaker cases end `unverified`.
- A successful replay no longer promotes an imported procedure to trusted unless the run was human-approved and every step had strong evidence. An unverified run is neither a success nor a failure of the procedure and never invalidates it.
- A replayed action whose acknowledgement was lost is no longer repeated unless repeating it is safe, and a refused confirmation or a stale generation ends recovery at once.
- `act set <field> = <text>` reports `Unverified` when the field does not hold exactly the requested text, instead of `Done.` on any observed change. `proc run` results beginning with `unverified` are MCP error results and settle the task as `unverified`.

- A teardown hang in the runtime: the capture worker could pass its loop test just before `destroy` cleared `running` and then wait on its condition without seeing the broadcast, so `destroy` joined it forever (seen in about one ReleaseSafe test run in four). The flag is now re-checked under the capture mutex.
- Automatic local commands and procedures no longer leave tasks orphaned without a terminal `finished` outcome, and escalation preserves the parent task identity.
- Stop is now authoritative across workers, queued actions, procedure replay steps, confirmation dialogs and provider requests (`link_current_req` invalidation); cancelled work never adopts a newer generation and stale completions or cross-task confirmations are rejected before mutation or dispatch.
- Eliminated unsafe `busy()` reads, orphaned `pause_pending`/`takeover_pending` flags, non-expiring conversations (`last_finish_ns`), dangling `Voice` pointers across runtime recreation, and unjoined takeover tap threads on teardown.
- The macOS floating prompt could not be typed into: voice mode hid the text field and the bar never took keyboard focus. The field is now always editable, the bar takes focus when it opens, and voice status shows as the field's placeholder.
- Fixed macOS floating bar control overlap between the prompt field and microphone button while Stop is shown, transparent `drop_gap` click interception, `Hide Moonwake` invoking Stop, missing Stop button during paused/confirmation states, and terminal-state spinner leaks.
- Task ownership: generation 0 is checked like any other generation (AX results, local proposals, confirmation workers, desk steps). A lost or delayed Stop never stops a later task, a stale Pause or takeover never pauses a replacement, a queued agent completion never ends the next task, and a local command or procedure stops running model work before it starts. Desk-step completions are matched per request instead of through a shared result slot.
- Confirmations: a standalone desk step's confirmation can be answered through `confirm`/`odr_confirm_v2`, Stop clears it, a rejected action retires only its own prompt, and automatic denials are applied on the decision thread without waiting on its own inbox.
- Delivery: `moonwake_task` recovers a terminal outcome from the snapshot when its event was dropped, follows a correction through the new `admitted` event (`ODR_EV_ADMITTED`), and text controls (`stop`, `resume`) are acknowledged with a `local_result` under their own id without superseding live work. Local commands no longer reopen the model follow-up window. Function results that arrive while a task is paused are kept.
- C ABI: `odr_submit` and `odr_submit_v2` reject unknown submit modes with -3, and every `_v2` control refuses a bad output header with -2 before any side effect. `odr_push_audio` can no longer race `odr_voice_stop` or `odr_destroy` (lock-free voice slot; teardown waits for in-flight pushes).
- Admission and ownership: a submission or correction accepted before Stop is settled as stopped instead of starting after the Stop. A takeover bump targets only the task that owned input at that moment. Function results use one-shot operation tokens, so a result is applied once and only to its own operation, and outstanding operations are revoked by Stop. The procedure commit re-checks cancellation under the desk lock, and Escape settles a standalone desk step.
- Delivery: a bounded result journal lets `moonwake_task` recover a terminal outcome, a control acknowledgement or a correction's parent after event-ring overflow or later admissions. A waiter checks it even under continuous event traffic.
- Confirmations: "Confirmed." is reported only after the engine accepts the answer; a stale approval reports that nothing was approved. Legacy approvals without an identity (`action_id` 0, or a safety approval without `confirm_id`) are rejected. The model follow-up window is no longer opened after a no-key failure.
- Teardown: the macOS confirmation alert can be withdrawn. `odr_destroy` and the CLI join every worker within one 250 ms poll and free all runtime memory: previously about 27 MB per create and destroy cycle (estimate) was never freed, and the link worker leaked its buffers. The CLI signal thread can no longer reach a destroyed runtime.
- Accessibility: repeated accessibility presses of one control no longer revoke its accessibility cover. Its own redraw after a verified press is not counted as a contradiction. Human input, cancellation, failed presses and damage outside the control still count.
- macOS: Escape stops a paused task even while the bar is hidden. The ticker keeps running while an accepted submission is still queued. Diagnostics are announced whatever the snapshot revision. The spinner, base tint and corner control are reconciled on every visibility change, and a success while hidden updates the base tint. The event tap reports itself unavailable instead of spinning when its run-loop source disappears.
- Tests: the C runtime ABI test no longer reads an ambient key or the Keychain.
- macOS: Hide only hides the bar; the event tap can be shut down before its run loop is published and releases its port; warnings and errors are announced to VoiceOver again; hiding clears a transient tint; partial transcripts are truncated on a UTF-8 boundary; and the bar's hit test converts the point into its own coordinates.
- Delivery: result pins are reference-counted and a pinned correction protects its parent task's record, so overlapping waiters and the correction-to-parent handoff cannot lose an outcome. Eviction builds the protected set once and scans the journal once, so it stays linear in the journal size under the event mutex.
- CLI output: writes from helper threads have a total deadline and are cancelled within one poll slice, so a stalled or trickling output pipe cannot hold up shutdown. A record cut short by that deadline is followed by a line break instead of merging with the next record.
- C ABI: `odr_create` released nothing when it rejected an oversized key, model or effort string (-5) or when the runtime failed to start (-4); the handle, which holds a copy of the key, leaked. It is now wiped and freed.
- Runtime: a screenshot or observation request could miss its wakeup when another waiter shared the capture condition variable; wakeups now reach every waiter. The provider-link guard `link_dead` is now set when the link thread exits.
- Build: `zig build check-macos-arm64` and `check-macos-x86_64` type-check the macOS executable, library and tests from any host. macOS code was compile-checked, not run.
- Vision: on ARM64 ReleaseSafe builds (the shipped macOS configuration), region differencing aborted with a false integer overflow whenever pixels differed. The overflow check on the vector absolute difference was miscompiled; the subtraction (max minus min, which cannot wrap) is now unchecked. Release machine code for the benchmarked paths is unchanged.
- Preflight: a capture failure during the pre-action pixel check rejects the queued actions instead of dispatching them unchecked.
- Pause: a correction accepted while paused no longer makes Resume stop the task; an unrelated cancellation while paused still does.
- Accessibility: a second press of the same control no longer erases the evidence of the first, so its redraw is not struck. Decision-thread readers use the snapshot slot they hold, and the window target reaches the accessibility worker by copy.
- Linux input: a drag is attributed to Moonwake for as long as it holds the button, and Stop during its first move posts no button input. App launch fails instead of inheriting stdio when a redirection cannot be set up. Background typing on macOS reports failure when cancellation discards the buffered tail.
- MCP and service: an oversized request is reported as soon as its line ends; a receive timeout no longer dispatches an unfinished request; a reply cut short ends the session instead of merging with the next reply; a torn CLI record is repaired only on its own output stream.
- macOS: the confirmation dialog uses the same normalized timeout as the engine; the success flash is no longer cleared by the next re-render of the same state; ScreenCaptureKit frames from a stopped stream are ignored after a restart. The C runtime ABI test builds without `<malloc.h>`.
- macOS ABI: fixed both `orderFrontRegardless` calls that passed a spurious `null` argument to a zero-argument selector (`mac_glass.zig`, `mac_hud_shot.zig`), fixed ARM64 Objective-C `BOOL` method encodings (`"c"` vs `@encode(BOOL)` `"B"`) for `MoonwakeFloatPanel.canBecomeKeyWindow` and `control:textView:doCommandBySelector:`, disposed failed class pairs on registration error, and released `CFArray`, `CGImage` and `NSBitmapImageRep` in the Debug screenshot helper (`mac_hud_shot.zig`).
- Invalid UTF-8 in long typed text could loop forever, and invalid WebSocket frames or empty server-sent events were accepted.
- Desktop map and vision: checkboxes, links and tabs are no longer merged away as wrappers, ambiguous template matches are detected whichever match is visited first, and window order and element counts stay correct after restacking or moving an element between windows.
- Runtime: a data race on procedure ownership between threads is removed, Xlib is initialized once across workers, and a contended output pipe no longer spins. On macOS, launching an app no longer leaves zombie processes.

## [0.0.1.rc-04] — Preview

### Added

- Pause and resume. While a task runs, a glass pause button appears in the top-right corner of the screen on macOS. It halts input at once (generation bump) and suspends the task in the same state as a human takeover, then turns into a play button that resumes it from a fresh screenshot. The MCP server gains `moonwake_pause`, and `moonwake_resume` continues tasks paused either way. A takeover event carries id 1 when the user paused.
- macOS narration points at its target. When the agent cursor is known, the bubble opens beside it with an arrow touching the control, preferring above and to the right and flipping at screen edges. Without a cursor it stays under the floating bar.
- The macOS floating prompt recalls earlier prompts with Up and Down. Up to 16 prompts of at most 256 bytes are kept in memory only, never on disk; the oldest is dropped first.
- Screenshots are redacted before they leave the process. Every frame encoded for the model or an MCP client has secure (password) fields of the tracked application and every window of an excluded application painted opaque on a scratch copy, so local pixel checks keep the real frame. Password managers are excluded by default (Passwords, Keychain Access, 1Password, Bitwarden, KeePassXC, Dashlane, Enpass). `MOONWAKE_REDACT_APPS` adds applications by exact name, and `MOONWAKE_REDACT_DEFAULTS=0` drops the built-in list. Secure-field rects are padded and follow their window when it moves after the accessibility snapshot. When there are more fields than the 32 tracked slots, the extra ones are merged into one bounding box, so more is covered rather than less. The `frames_redacted` statistic counts redacted frames.
- Prompt-injection tripwire. The desktop map of every model turn is scanned for text that addresses an AI agent and tries to override its instructions, in English, Spanish, Portuguese, French, German and Italian. Case, diacritics and punctuation are ignored, and only whole words match. On a hit, the task is tainted: you get a warning, the model gets one security notice, and every further proposal that can type, press or submit needs confirmation until the task ends. Looking, moving and scrolling are unaffected. The statistic is `injection_taints`.
- Action ladder. In background-first mode each model proposal runs at the least intrusive level that is semantically identical. A plain click on a pressable control becomes its accessibility press. Typing into the focused, empty, editable, non-secure field becomes setting its value, as long as the text has no line break or tab and fits 256 bytes. Keys, typing and scrolling go to the target window when the platform can deliver them there now (macOS: keys and text while the window is its process's frontmost one; Linux X11: every kind). A window-level action that fails or shows no effect takes the window level away from that window for the rest of the task, so the next proposal asks for foreground authorization instead of failing the same way again. The ladder never moves to the foreground on its own. Statistics: `rungs.accessibility`, `rungs.window`, `rungs.foreground`.
- Desktop-map deltas. On a chained WebSocket conversation, a turn sends only the map lines that changed since the last map the model received: the header, changed windows, `+` and `-` element lines, and closed windows. When nothing changed it sends a one-line notice. The full map is sent on a fresh chain, after a retry that the provider did not answer, and whenever the delta would not be smaller than 70% of the full map. The base advances only when a response commits on top of the turn that carried it. Statistics: `map_deltas`, `map_bytes_saved`.
- The confirmation lexicon covers "approve" (aprobar, aprovar, approuver, genehmigen/freigeben, approvare).

### Changed

- macOS floating bar redesigned as a compact tinted glass capsule: Liquid Glass on macOS 26 and later, a behind-window blur on earlier releases. The bar holds only the prompt or live transcript and the microphone. While a task runs it widens to show a stop button (Esc), and a glass droplet slides out beneath it as the activity indicator. Model, settings and mode switching moved to the bar's context menu. The bar tints orange when you take over and red on errors. The narration bubble is a white speech bubble with larger text and a white agent-cursor marker. Motion runs in Core Animation, honours Reduce Motion, and mode and state changes animate without blocking the main thread. The settings panel uses system colors.
- macOS floating bar: **⌥Space** opens or closes it from any app (Carbon hot key, no extra permission). The bar and bubble enter and leave along the same short path and can be reopened mid-exit. Esc stops a running task or hides the idle bar. The bar reopens where you dragged it during the session. A completed task turns it green for 1.2 s; a failed one shows the error state. VoiceOver announces completion, failure and takeover, and the icon buttons carry accessibility labels. The narration bubble follows the bar wherever it is placed.
- macOS floating UI does less work while idle. The state indicator no longer allocates colors on every 50 ms tick, microphone levels are quantized so only real changes reach AppKit, symbol images are built once, a streaming bubble is moved and ordered front only when needed, and the session timer has a 20% tolerance so the system can coalesce its wakeups.
- macOS capture uses a ScreenCaptureKit stream at the model's resolution, scaled by the system. The stream reports when the screen did not change, and then no frame is copied, scaled or compared. The stream starts when a frame is needed and stops when the capture worker goes idle, so the system recording indicator shows only while Moonwake is looking. CoreGraphics capture remains as the fallback, and `MOONWAKE_CAPTURE=cg` forces it. `stats` reports the backend as `capture`.
- macOS observes accessibility notifications of the tracked application, instead of waiting for the next poll. Windows created, moved, resized or retitled, values changing, focus moving, sheets and menus all trigger an accessibility snapshot and an immediate window listing. By design the AX worker pumps notifications every 25 ms and snapshots at most every 30 ms; this latency has not been measured yet. Verification therefore settles on accessibility evidence as it does on Linux. The window-server poll remains for other applications.

- macOS: the installer puts `Moonwake.app` in `~/Applications`, so Spotlight, Launchpad and Finder's Applications list find it. Earlier releases hid it in `~/.local/lib/moonwake`. An upgrade moves the existing bundle there and removes the old copy. `--app-dir <dir>` (or `MOONWAKE_APP_DIR`) picks another folder. A custom `--prefix` without `--app-dir` keeps the bundle inside the prefix, as before. The location is recorded in `install-meta.env` (`APP_DIR`) as a physical path, and updates, `--rollback` and `uninstall.sh` follow it. A failed relink keeps the previous bundle. `uninstall.sh` removes the bundle whole, including one `bin/moonwake` links to after an interrupted upgrade.

### Fixed

- Consequential-action confirmation recognised English words only, so controls such as "Enviar", "Eliminar", "Pagar", "Löschen" or "Supprimer" ran without asking. Labels are now folded (case and Latin diacritics) and matched by whole word against a lexicon in English, Spanish, Portuguese, French, German and Italian, grouped as destroy, send, pay, account and system. Whole-word matching also stops false matches such as "Postal" (post) or "Guardar borrador". Non-Latin scripts are not covered yet.
- Key combinations never asked for confirmation. Command or Control with Return (send), with Delete or Forward Delete (move to trash, empty trash, delete permanently), Shift with Delete, Shift+Command+D and Command+Q now ask; the delete combinations do not ask while a text field has focus, where they edit text.
- Return, Enter or Space could activate a consequential control without asking, because the key has no target: after Tab moved focus to "Send", in a dialog whose buttons include "Delete", or in a message field next to a send button. Such keys, and typed text that ends in a line break, now take the risk of the control they would activate. Without a focused element or a modal dialog in the accessibility map they stay routine, as before.
- `open <app>` and `focus <app>` took the typed words literally, so "open the calculator" failed. They now ignore articles and a trailing "app", accept Spanish ("abre la calculadora", "cambia a Safari"), map common translated and everyday names ("calculadora", "ajustes", "task manager") and, when nothing matches exactly, open the closest installed application ("calculater", "calc", "chrome"). The result names what was opened: `Calculator opened (for "calculadora")`. This works without a model or an API key. The closest match is used only for what a person typed; the model's `open_app` calls get the exact or translated name, or a failure. A stop or a takeover ends the search before the next launch. On Linux, matching stays within the launch allowlist and offers only programs installed on `PATH`.
- When no installed application matches and an API key is set, the request goes to the model instead of failing. Without a key, or with `moonwake do`, the local error stands.
- Requests that chain steps with "y", "luego" or "después" ("abre Notas y escribe hola") go to the model, like "and" and "then".

## [0.0.1.rc-03] — Preview

### Added

- `Moonwake.app` now has an icon, and the menu bar uses a template icon.
- Native macOS menu bar app and floating HUD (`moonwake app`): voice mode with automatic fallback to a typed prompt, and an OpenAI settings panel for the API key, model and reasoning effort.

### Fixed

- `moonwake permissions` on macOS: when macOS does not list Moonwake.app under Screen & System Audio Recording, the app is revealed in Finder with instructions to add it by dragging it to the list or with +. Previously the command waited for an entry that never appeared.

## [0.0.1.rc-02] — Preview

- Renamed the distribution to AETHER Moonwake. See the [migration guide](docs/releases/v0.0.1.rc-02.md#upgrading-from-opendive).
- Require signing credentials for macOS release builds and validate archive names and checksums before publication.

### Added

- macOS: AETHER Moonwake now has its own permission identity. Release archives ship a signed `Moonwake.app` (installed to `<prefix>/lib/moonwake`, with `bin/moonwake` linking into it), and every command re-executes itself as its own responsible process. Accessibility and Screen Recording are granted to **AETHER Moonwake** instead of the terminal or MCP client that launches it. Releases signed with one self-signed certificate keep the grants across updates (`packaging/macos/signing.sh`, CI secrets `MACOS_SIGN_P12_BASE64` and `MACOS_SIGN_P12_PASSWORD`).
- macOS: `moonwake permissions` asks for Accessibility, then Screen Recording. It opens the matching System Settings pane, waits up to 10 minutes while you turn AETHER Moonwake on and restarts a running service, so no terminal restart is needed. `moonwake permissions status` reports without prompting (exit 0 when both are granted, bit 0 Accessibility missing, bit 1 Screen Recording missing). `moonwake doctor` shows which identity holds the permissions.
- macOS window monitor over the window-server list. `observe`, `desk windows` and MCP `moonwake_desk` show on-screen application windows, owners, geometry and stacking without any permission. Polling backs off from 250 ms to 2 s while the desktop is stable and lists at once on a map query or an action.
- macOS accessibility snapshots cover up to 8 windows of the target application, including sheets and dialogs, with one batched attribute read per element. `target <text>` and `--target-title` now select the application whose window title or application name contains the text.
- macOS element roles and states match Linux: list items, cells, tree items, sliders, spin buttons, menus, toolbars, images and dialogs, plus the showing, checked, selected, expanded, editable, has-action and modal states that the resolver uses to choose actions.
- macOS background keys and text, posted to the owning process (`CGEventPostToPid`) only when the target is that process's front window.
- macOS takeover tap attributes pointer input to the window under the pointer, so human activity in other windows no longer interrupts a background task.
- `moonwake capabilities` on macOS reports the window list, the number of application windows, window title availability and background input support. `moonwake bench` reports the window-list cost.
- `scripts/validate_macos.sh` checks the live desktop map and MCP against a private service socket.
- `press_elements` function tool: presses several controls by label in one turn. Every label is resolved before anything runs; presses then run one at a time, each planned against the screen the previous one produced, and the result names what was pressed. Measured on a calculator task, Linux x86_64 container under Xvfb, Zig 0.17.1 ReleaseSafe, 3 runs: 2 model turns and 6.1–6.9 s end to end over WebSocket.
- The desktop map is sent as per-turn input instead of in the instructions, so instructions and tools form a stable, cacheable prefix.
- Function results appear in the event stream as `status` events (`result ok: …` / `result error: …`).

### Fixed

- HTTPS through a proxy (`HTTPS_PROXY`) sent requests in plaintext inside the CONNECT tunnel. The runtime now opens the tunnel itself (15 s socket timeouts, `Proxy-Authorization` when set, `NO_PROXY` honoured) and runs TLS over it with certificate verification.
- TLS request bodies larger than 16 KiB were truncated, so screenshot turns stalled until the timeout. The HTTP client write buffer is now one TLS record, so every flush sends the whole body.
- `--http` mode failed from the second turn: HTTP requests run with `store=false`, so the provider has no response to continue from. Each HTTP turn is now self-contained (task, local summary, function results as text, current screenshot). A lost WebSocket chain falls back the same way.
- Linux: the agent's own XTest input was taken for a human takeover. Input the runtime just posted is recognised for 300 ms (estimate) within 2 px and ignored by the takeover monitor. Escape always stops the agent.
- A chained turn that returns only function results no longer attaches a screenshot outside a computer call, which the provider rejects; the model is told to take a screenshot if it needs one.
- The desktop map listed hidden menu items with off-screen coordinates, which crowded the visible controls out of the model's context. Off-screen elements and elements outside their window are now left out.
- In background-first mode a click on a pressable control (button, toggle, menu item, link, tab; not editable or secure) runs as an accessibility press, so it no longer fails the pixel stale check.
- Linux: the agent cursor overlay showed as a black square because its window had no bounding shape. It is now an anti-aliased pointer with a gradient body, a light outline and a dark rim that stay visible on light and dark backgrounds, a click ripple and a red blocked state. With a compositing manager it uses a 32-bit visual with a soft shadow and translucent ripple; without one it falls back to a shaped window. Frames are rendered once at start-up (about 2 ms at 1x, 9 ms at 2x; measured, Linux x86_64 container, Zig 0.17.1 ReleaseSafe, 20 runs) and kept as server-side pixmaps, so each animation step is one move-and-restack request with no pixel upload. The sprite scales by 2x or 3x on high-density displays. If the X server has no Shape extension the overlay stays off.
- macOS accessibility windows had hash-derived ids that matched no other window source. They are now CGWindowIDs when the frame matches a window-server window.
- macOS reported the snapshot target as the focused window, so a background target could appear focused. Focus now comes from the system-wide focused application.
- macOS checkbox and radio button state was never read (their values are numbers, not strings).

### Changed

- Linux: the agent cursor overlay is on by default; `MOONWAKE_CURSOR_OVERLAY=0` hides it.
- The macOS platform adapter is split into modules of at most 450 lines each (`runtime/mac_*.zig`). `runtime/mac.zig` keeps the same interface.

## [0.0.1.rc-01] — 2026-12-15 — first public Preview Release Candidate

First release candidate on the road to `0.0.1` stable. Adds prebuilt macOS (`arm64`, `x86_64`) and Linux (`x86_64`) archives via GitHub Releases, plus a self-updating POSIX `sh` installer (`install.sh` and `moonwake-update`) with SHA-256 verification and automatic rollback.

### Platform status

- **macOS (`arm64`, `x86_64`):** preview binaries built on GitHub Actions with Zig 0.17.1 and ad-hoc signed.
- **Linux (`x86_64`, X11 or XWayland):** validated (see the README's *Validation* section). Binary archive provided.
- **Native Wayland without XWayland:** capability detection only. Capture and input are not supported.

### Included

- Headless desktop automation engine written in Zig: a sans-I/O core (`libmoonwake_core`, C ABI 1, caller-owned memory, no steady-state heap allocation) and a runtime with bounded worker threads.
- CLI: `doctor`, `capabilities`, `observe`, `find`, `desk`, `do`, `run`, `chat`, `mcp`, `serve`, `call`, `permissions`, `bench`, `key`, `version`.
- MCP server over stdio and a per-user Unix socket service. Tools: `moonwake_desk`, `moonwake_local`, `moonwake_task`, `moonwake_capabilities`, `moonwake_screenshot`, `moonwake_status`, `moonwake_cancel` and `moonwake_resume`.
- C SDK: `libmoonwake.a` with `moonwake.h` (`odr_*`), and the core `libmoonwake_core.a` with `moonwake_core.h` (`moonwake_*`).
- Local desktop map with a bounded spatial index, snapshot-bound element references, a resolver that refuses ambiguous matches, and learned parameterized procedures with verified replay.
- Independent virtual cursor and background-first execution: AT-SPI actions and window-targeted input preserve the user's pointer, focus and clipboard. Conflicting human input on the target bumps the cancellation generation.
- Event-driven Linux observation (XDamage, window lifecycle events, AT-SPI 2 subscriptions across up to 8 windows) and honest verification: an action with no observed effect is reported as unverified and never as done.
- Model escalation to the OpenAI Responses API (WebSocket, with HTTP streaming fallback) only for requests that cannot be resolved locally and only when an API key is configured.

### Fixed during release preparation

- Linux legacy (`--legacy-takeover`) mode: a local `type`, `press` or `scroll` issued before the first accessibility snapshot raced the first focus event and could be refused as "focus changed". The command now waits for the snapshot, as background-first mode already did.
- `moonwake do` exited 0 for some failed commands, for example `Unsupported key.`, because its exit code was inferred from the result text. The runtime now reports an explicit status: the `ODR_EV_LOCAL_RESULT` event id is 0 for success and 1 for failure. The CLI exit code and MCP `isError` for `moonwake_local` use this status.
- `desk act` (CLI, MCP and `odr_desk_exec`) reported a dispatched but unconfirmed action as "Not executed". It now reports `Unverified: dispatched, but no observable effect was confirmed`.
- Scroll steps during `desk proc record` were executed but silently left out of the recorded procedure. They are now refused while recording.
- Background and foreground typing on Linux typed the supported part of a string that contained unsupported characters. The whole string is now refused before any key is sent.
- Applications launched with `open <app>` were never reaped, which left zombie processes in long-running services. Launched processes are now tracked in a bounded table and reaped.
- `Runtime.destroy` did not release the Linux AT-SPI 2 listener and display connection, and a failed capture initialization leaked buffers. Both are fixed.
- `doctor` and `permissions` reported accessibility and screen capture as granted on Linux even without a display or an AT-SPI bus. They now report the probed state with remediation hints. An API key is reported as optional, so `doctor` exits 0 when local control is ready.
- `moonwake desk`, `observe`, `find` and `call` failed with "service unavailable" when `moonwake` was run from `PATH`, which is the normal installed case: the on-demand service was spawned from a bare argv[0]. On Linux it is now spawned from `/proc/self/exe`; elsewhere `PATH` is searched.
- `key set` on Linux now explains that only `OPENAI_API_KEY` is used and that nothing is stored.
- The error for a task that needs a model when no key is configured now states that nothing was sent, and no longer suggests `key set` on Linux.

### Added during release preparation

- Self-updating POSIX `sh` installer (`install.sh`, `moonwake-update`) with preview/stable channels, SHA-256 verification, tarball traversal checks, atomic replacement, automatic smoke-test rollback, and manifest-tracked uninstallation.
- macOS release packaging (`packaging/macos/dist.sh`, `clean_install_test.sh`, `moonwake.pc.in`) and multi-platform GitHub Actions release pipeline (`macos-arm64`, `macos-x86_64`, `linux-x86_64`).
- Reproducible Linux release archive (`packaging/linux/dist.sh`, `check_repro.sh`), with manifest-tracked install/uninstall, `pkg-config`, checksums and a dependency report.
- A keyless desktop demo with real applications (galculator and mousepad), plus CLI, MCP and C SDK examples.
- `-Dstrip=true` build option. Run-time tests now include the Linux platform adapter's unit tests.
- Documentation: rewritten README, PRIVACY.md, SECURITY.md and CONTRIBUTING.md.

### Known limitations

See the README's *Limitations* section. In short: this is a research preview and not production-ready. Screenshots sent on model escalation are not redacted. Linux control needs X11 or XWayland. The binary needs glibc 2.36 or newer. Voice input is available on macOS only.

[Unreleased]: https://github.com/ferxalb/aether-moonwake/compare/v0.0.1.rc-05...HEAD
[0.0.1.rc-05]: https://github.com/ferxalb/aether-moonwake/compare/v0.0.1.rc-04...v0.0.1.rc-05
[0.0.1.rc-04]: https://github.com/ferxalb/aether-moonwake/compare/v0.0.1.rc-03...v0.0.1.rc-04
[0.0.1.rc-03]: https://github.com/ferxalb/aether-moonwake/compare/v0.0.1.rc-02...v0.0.1.rc-03
[0.0.1.rc-02]: https://github.com/ferxalb/aether-moonwake/compare/v0.0.1.rc-01...v0.0.1.rc-02
[0.0.1.rc-01]: https://github.com/ferxalb/aether-moonwake/releases/tag/v0.0.1.rc-01
