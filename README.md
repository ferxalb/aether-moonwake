![AETHER Moonwake](assets/moonwake-banner-lunar.png)

# AETHER Moonwake

Automate desktop apps by naming the controls you want to use. Moonwake can press a calculator button in the background while you keep typing in another window. **Local commands need no model or API key.**

[Get started](#get-started) · [Try the Linux demo](#try-the-linux-demo) · [Connect an MCP client](examples/mcp/README.md) · [Explore the design](#design) · [Privacy](PRIVACY.md)

## Get started

**Research preview · 0.0.1.rc-06** for macOS (Apple silicon and Intel) and Linux (x86_64, glibc 2.36+, X11 or XWayland). macOS support is experimental. [Check limitations](#limitations) or [migrate from OpenDive](docs/releases/v0.0.1.rc-02.md#upgrading-from-opendive).

**macOS: Moonwake is an app.** Open **Moonwake.app**; it needs no terminal. A first-run welcome offers **Try locally** (no account, no key, no network, no microphone) or **Configure AI**, and asks for Accessibility and Screen Recording only when you choose to. **Settings** (menu bar icon or ⌘,) covers General (open at login, global shortcut, language), Permissions (live status), Intelligence (local-only or AI-assisted, OpenAI key in the Keychain, model, reasoning effort) and Voice (explicit dictation, input device). To build the app yourself, run `sh packaging/macos/build_app.sh`; it produces a universal, signed `dist/app/Moonwake.app` and verifies it (see [macOS app](docs/reference.md#macos-app)).

The command line is optional on both platforms: a developer, automation and MCP interface. Run the [installer](install.sh) in a terminal to get it (and the app on macOS). It checks the release archive’s SHA-256 checksum before installing.

```sh
curl -fsSL https://raw.githubusercontent.com/ferxalb/aether-moonwake/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
```

- **macOS** — Open **Moonwake.app**. Grant Accessibility and Screen Recording to AETHER Moonwake from the welcome window or **Settings > Permissions** (`moonwake permissions` does the same from a terminal). While the app runs, **⌥Space** (configurable) opens the floating bar from any app. You type by default; the microphone stays off until you start dictation, which needs AI-assisted mode. Set `MOONWAKE_INPUT=typed` to forbid the microphone for the whole run (launch, the shortcut and the menu).
- **Linux** — Install any [missing libraries](docs/reference.md#installation) reported by the installer. Use the demo below to try Moonwake on a private display.

### Find a control without clicking it

Open an app with a visible Save button, then run these read-only commands.

```sh
moonwake doctor
moonwake observe
moonwake find 'button Save'
```

`doctor` checks your setup. `observe` lists the windows and controls Moonwake can see. If several Save buttons match, narrow the search with a nearby label, such as `moonwake find 'button Save right of "Cancel"'`.

## Try the Linux demo

Watch Moonwake calculate **7 + 5** in Galculator while Mousepad keeps keyboard focus. The demo uses a private virtual desktop and checks that the pointer stays put. It also shows what happens when a request is ambiguous or a control moves.

Run these commands on Debian or Ubuntu after installing Moonwake.

```sh
sudo apt-get install xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad
~/.local/share/moonwake/demo/desktop_demo.sh
```

To try the same calculation on your own desktop, follow the [CLI walkthrough](examples/cli/quickstart.sh).

## Design

1. **Find the target.** Moonwake builds a live map of windows and controls. It refuses to choose between equally good matches and rejects stale references.
2. **Act in the background.** Moonwake prefers accessibility actions and asks only before severe ones (see [Privacy and control](#privacy-and-control)). Interacting with the target window cancels pending actions.
3. **Check the result.** `Done.` means Moonwake observed a screen or accessibility change. `Unverified` means it sent input but could not prove the result: no change, an unrelated change, or a value that is not exactly what was requested. A replayed procedure stops at the first unverified step and retries only after confirmed non-execution or when repetition is safe (including possibly executed, nonconsequential `set_value`, `focus`, and `select` actions after the verification deadline, bound to the original control and window identity). Check the outcome before retrying.
4. **Authoritative task lifecycle.** Every accepted task, child operation and confirmation carries a correlated identity, cancellation generation and monotonic revision in the sans-I/O core (`task_lifecycle.zig`), guaranteeing exactly one terminal outcome (`done`, `unverified`, `failed` or `stopped`). Critical controls (`stop`, `pause`, `resume`, confirmations, takeover) travel on a dedicated priority inbox lane so frame or event traffic cannot drop them, and thread-safe snapshots (`odr_snapshot`) drive the CLI, MCP, C ABI and macOS UI. Generation 0 is a real generation: every worker result, desk step, confirmation and control is matched exactly against its task, operation and the current engine generation, never by wildcard. Stop is a request epoch plus a task-id watermark, so it applies exactly once and only to tasks admitted before it, even when its queued message is lost. Pause is validated and applied on the decision thread, so a Pause for a finished task cannot bump or pause its replacement. A correction is announced with an `admitted` event (`ODR_EV_ADMITTED`) that rebinds waiters to the new task. The embedder audio path (`odr_push_audio`) reaches the voice through a lock-free slot whose teardown waits for in-flight pushes.
5. **Ownership and delivery.** A submission accepted before a Stop is settled as stopped when it reaches the decision thread and never starts. Stop coverage, ownership and the generation read are one sequenced step (`sequencer.zig`), so a covered request can never launch work after Stop returns. A takeover reads the input owner under the same lock as its generation bump, and function results are matched by a one-shot operation token rather than the provider request id. Terminal outcomes, control acknowledgements and correction mappings are kept in a bounded 64-record result journal, separate from the lossy event ring. When it is full, the oldest unpinned record is evicted (a waiter pins the record it depends on; the oldest record goes only if every record is pinned) and writers never wait. Approvals are reported only after the engine accepts them. The macOS app answers confirmations inside the floating bar (confirm mode `ui`): the bar returns the task, confirmation and action ids it displayed, the runtime refuses a stale or repeated answer, Return never approves, and the engine's confirmation timeout still denies a prompt nobody answers. `odr_destroy` withdraws a pending system confirmation, joins every worker and frees the runtime.
6. **Local-only admission.** The runtime option `local_only` (the macOS default) is checked at the single point where any task enters the model path. A task that cannot run locally ends `failed` with an explanation, no provider request is created, and the key is not even loaded. Switching modes takes effect when the session is idle and never interrupts a running task.
7. **Untrusted accessibility.** Damage inside a control that its accessibility state does not explain strikes the control, and after three strikes Moonwake no longer presses it through accessibility. One narrow exception prevents Moonwake's own presses from being counted. Damage wholly inside a control that Moonwake just pressed is spared a strike when all of these hold:
   - the host confirmed the press;
   - the control's frame and the generation are unchanged;
   - no human input arrived since;
   - the evidence is within a short, window-limited period.

   The pixels are still sent to the model.
8. **Deterministic context.** The agent keeps one portable session store (`session.zig`, about 300 KiB inside the agent, no heap allocation) of protected state (objective, exact user instructions and corrections, declined decisions, uncertain effects), working records, compact episodic history and the current observation identity. Provenance separates user words, model claims, untrusted screen text and engine-verified outcomes; nothing a model asserts becomes a verified fact, and typed text is never retained. Before every request, admission (`ctx_budget.zig`, `agent_ctx.zig`) sizes it against configurable model limits (`Config.limits`: window, input and output caps, reserved generation budget, safety margin, working target), tags counts as exact, estimated or unknown and calibrates estimates with provider usage; compaction (`ctx_compact.zig`) runs at 60/75/85% and a chained WebSocket conversation rotates at 95% at a request boundary, rebuilt from the local store (`ctx_compile.zig`) with a full desktop map. The request sets `max_output_tokens` and `truncation: disabled`, so a request that cannot fit fails locally with a typed capacity error instead of being truncated silently by the provider. The provider-side conversation (response id, confirmed token size) is tracked separately from the session store and committed only when a response completes once.
9. **Visible agent cursor.** The core tracks where the agent acts separately from the user's pointer, and draws it above other windows without taking input. It is kept out of screenshots, so neither the model nor local verification sees it. Linux draws it from the runtime; on macOS only the app draws it.
010. **Approval policy.** The engine rates each action (`policy.levelFor`). `Config.confirm_risk` 3 is the automatic mode and 2 asks for every consequential step. Intent comes only from the text the user typed or said (instructions and corrections), never from model or screen text, and a negation grants nothing. While a confirmation is pending nothing is injected, so human input other than Escape does not take over.

[Explore the architecture](docs/reference.md#architecture) for details on the Zig core, platform workers, cancellation and screenshot redaction.

## Privacy and control

**Approvals.** By default Moonwake asks only before payments, irreversible effects, typing into secure fields, committing steps after on-screen prompt injection and provider safety checks, plus deleting, sending or account changes that your instruction did not ask for. Everything else runs, including foreground input. Choose **Settings > General > Approvals > Ask** (or `--confirm ask`) to approve every consequential step and every foreground action. The rules read control labels and key combinations, so an unlabelled control is not recognised.

Local searches and the demo stay on your machine. On macOS, **local mode is the default**: an instruction that needs a model is refused with an explanation and nothing is sent, whatever key exists, until you choose AI-assisted in Settings. In AI-assisted mode with an OpenAI key, unresolved tasks can send task text, a desktop map and screenshots to OpenAI. Voice mode sends speech for transcription. MCP clients can forward tool results to their own providers.

Moonwake masks detected secure fields in the tracked app and excluded windows in screenshots. **Other visible content can be shared.** Review [what leaves your device](PRIVACY.md) before connecting a provider. Use `--confirm deny` to refuse actions requiring approval during unattended runs.

## Limitations

Native Wayland without XWayland is unsupported for control. Apps with limited accessibility support may hide controls or ignore background input. A visible change alone cannot prove the intended result. [See platform limitations](docs/reference.md#limitations).

## Guides

| Goal | Start here |
| --- | --- |
| Manage your installation | [Update, roll back or uninstall](docs/reference.md#updates-and-permissions) · [Build from source](docs/reference.md#from-source) |
| Automate a workflow | [Record and replay steps](docs/reference.md#examples) · [Configure MCP](examples/mcp/README.md) |
| Embed Moonwake | [C SDK example](examples/c/desk_query.c) · [Core API](core/include/moonwake_core.h) |
| Work on Moonwake | [Contributing](CONTRIBUTING.md) · [Benchmarks](docs/reference.md#benchmarks) · [Security reports](SECURITY.md) |

[CHANGELOG](CHANGELOG.md) · [Apache 2.0 license](LICENSE)
