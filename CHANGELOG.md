# Changelog

All notable changes to OpenDive are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/). Before 1.0, minor versions may contain breaking changes. ABI changes stay additive within C ABI 1.

## [Unreleased]

## [0.4.0] — 2026-12-15 — first public Research Preview

This is the first published release. Version 0.4.0 continues the version string the runtime has reported since the first commit. No earlier versions were released.

### Platform status

- **Linux x86_64 on X11 or XWayland:** validated (see the README's *Validation* section). Binary archive provided.
- **macOS:** experimental. Build from source only. It was not validated for this release.
- **Native Wayland without XWayland:** capability detection only. Capture and input are not supported.

### Included

- Headless desktop automation engine written in Zig: a sans-I/O core (`libdive`, C ABI 1, caller-owned memory, no steady-state heap allocation) and a runtime with bounded worker threads.
- CLI: `doctor`, `capabilities`, `observe`, `find`, `desk`, `do`, `run`, `chat`, `mcp`, `serve`, `call`, `permissions`, `bench`, `key`, `version`.
- MCP server over stdio and a per-user Unix socket service. Tools: `opendive_desk`, `opendive_local`, `opendive_task`, `opendive_capabilities`, `opendive_screenshot`, `opendive_status`, `opendive_cancel` and `opendive_resume`.
- C SDK: `libopendive.a` with `opendive.h` (`odr_*`), and the core `libdive.a` with `dive.h` (`dive_*`).
- Local desktop map with a bounded spatial index, snapshot-bound element references, a resolver that refuses ambiguous matches, and learned parameterized procedures with verified replay.
- Independent virtual cursor and background-first execution: AT-SPI actions and window-targeted input preserve the user's pointer, focus and clipboard. Conflicting human input on the target bumps the cancellation generation.
- Event-driven Linux observation (XDamage, window lifecycle events, AT-SPI 2 subscriptions across up to 8 windows) and honest verification: an action with no observed effect is reported as unverified and never as done.
- Model escalation to the OpenAI Responses API (WebSocket, with HTTP streaming fallback) only for requests that cannot be resolved locally and only when an API key is configured.

### Fixed during release preparation

- Linux legacy (`--legacy-takeover`) mode: a local `type`, `press` or `scroll` issued before the first accessibility snapshot raced the first focus event and could be refused as "focus changed". The command now waits for the snapshot, as background-first mode already did.
- `opendive do` exited 0 for some failed commands, for example `Unsupported key.`, because its exit code was inferred from the result text. The runtime now reports an explicit status: the `ODR_EV_LOCAL_RESULT` event id is 0 for success and 1 for failure. The CLI exit code and MCP `isError` for `opendive_local` use this status.
- `desk act` (CLI, MCP and `odr_desk_exec`) reported a dispatched but unconfirmed action as "Not executed". It now reports `Unverified: dispatched, but no observable effect was confirmed`.
- Scroll steps during `desk proc record` were executed but silently left out of the recorded procedure. They are now refused while recording.
- Background and foreground typing on Linux typed the supported part of a string that contained unsupported characters. The whole string is now refused before any key is sent.
- Applications launched with `open <app>` were never reaped, which left zombie processes in long-running services. Launched processes are now tracked in a bounded table and reaped.
- `Runtime.destroy` did not release the Linux AT-SPI 2 listener and display connection, and a failed capture initialization leaked buffers. Both are fixed.
- `doctor` and `permissions` reported accessibility and screen capture as granted on Linux even without a display or an AT-SPI bus. They now report the probed state with remediation hints. An API key is reported as optional, so `doctor` exits 0 when local control is ready.
- `opendive desk`, `observe`, `find` and `call` failed with "service unavailable" when `opendive` was run from `PATH`, which is the normal installed case: the on-demand service was spawned from a bare argv[0]. On Linux it is now spawned from `/proc/self/exe`; elsewhere `PATH` is searched.
- `key set` on Linux now explains that only `OPENAI_API_KEY` is used and that nothing is stored.
- The error for a task that needs a model when no key is configured now states that nothing was sent, and no longer suggests `key set` on Linux.

### Added during release preparation

- Reproducible release archive (`packaging/linux/dist.sh`, `check_repro.sh`), with an installer and an uninstaller that tracks every installed file, a `pkg-config` file, checksums and a dependency report.
- A GitHub Actions release workflow that pins the Zig version and checksum, runs the full validation suite, builds twice for reproducibility, tests installation in a clean container and creates a draft release.
- A keyless desktop demo with real applications (galculator and mousepad), plus CLI, MCP and C SDK examples.
- `-Dstrip=true` build option. Run-time tests now include the Linux platform adapter's unit tests.
- Documentation: rewritten README, PRIVACY.md, SECURITY.md and CONTRIBUTING.md.

### Known limitations

See the README's *Limitations* section. In short: this is a research preview and not production-ready. Screenshots sent on model escalation are not redacted. Linux control needs X11 or XWayland. The binary needs glibc 2.36 or newer. Voice input is available on macOS only.

[Unreleased]: https://github.com/ferxalb/opendive/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/ferxalb/opendive/releases/tag/v0.4.0
