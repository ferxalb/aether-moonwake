# AGENTS.md — Engineering principles for AETHER Moonwake

Read README.md before editing. Review the affected interfaces and tests first.

## Repository rules

- **English is the default and source language.** Every repository artifact defaults strictly to English: source code, identifiers, comments, error/log/CLI output, tests, documentation, `CHANGELOG.md`, commit messages, and pull requests. Non-English text is allowed ONLY inside explicit localization tables translated *from* English (for example `core/runtime/mac_hud_strings.zig` and `core/runtime/mac_app_strings.zig`), never as hardcoded UI strings, fallback text, or default output. When a task involves localizing UI, update the English source string first and ensure all supported locales stay in sync.
- **No environment-variable configuration or test hooks.** AETHER Moonwake is a native desktop application, not a web service or env-var-driven script. Do NOT add new `MOONWAKE_*` (or similar) environment variables to configure app behavior, redirect native OS stores (e.g., `MOONWAKE_PREFS_DOMAIN` or other `CFPreferences`/Keychain/socket overrides), switch UI modes, override language or appearance, or wire debug/test/screenshot hooks.
  - Store user settings in native OS storage (`CFPreferences` / Keychain on macOS, XDG config on Linux) and expose them through the app's real Settings UI and typed option structs.
  - Isolate tests and fixtures by passing explicit parameters/domain arguments/typed structs into functions—never via `getenv` or mutating process environment variables.
  - Never add environment-based backdoors or experiment switches to production runtime paths. When touching modules that already read ad-hoc `MOONWAKE_*` variables, replace them with explicit parameters or native settings instead of extending them.
  - Keep existing environment variables strictly frozen to genuinely necessary external/OS contracts (e.g., standard `HTTPS_PROXY`, `OPENAI_API_KEY` CLI override, or internal re-exec markers such as `MOONWAKE_RESPONSIBLE`); never invent new ones.
- Never record session notes, prompts, research references, competitor comparisons or private sources anywhere in the repository, including comments, tests, metadata and commit messages. Preserve licenses and required attribution.
- Use Zig for implementation, C for interoperability, thin SDK-compiled Objective-C (`.m`) adapters where required on macOS, and POSIX shell for automation. No Python, including build and test helpers. Do not introduce Swift unless a concrete required capability is strictly Swift-only.
- Keep changes small and maintainable. Name units explicitly, check conversions and overflow, bound resource use as workloads grow, and test limits and failure paths.

## Prime directives

1. **Eliminate work before accelerating it.** Ask first whether the work needs to happen at all (idle frames, unchanged tiles, resolution the
   model discards, a polling loop). Optimize only what remains.
2. **Measure, label and never fabricate.** Every number is tagged *measured* (with anonymized host class, compiler, flags and run count), *estimate* or
   *hypothesis*. No "faster than X" without the same tasks, the same hardware and the same model.
3. **Predictable tails over good averages.** Design for p99/max. Every blocking call has a timeout. Every queue has a bound and a
   written overflow policy.
4. **The human always wins.** Untagged user input stops the agent within one frame. Cancellation is a generation bump that is checked at
   every boundary, not a flag that someone polls "eventually".
5. **Strict modularization (≤ 450 lines per file).** No single source file may exceed 450 lines. Whenever a file exceeds this limit,
   modularize it into cohesive, single-responsibility units with narrow, explicit interfaces, low coupling, and clean ownership boundaries
   so the codebase stays stable, readable, and easy to scale.
6. **Combine Zig and C at their finest.** Use each language where it excels: Zig for core logic, comptime invariants, explicit memory
   control, and SIMD; C11 for stable ABI headers and thin shims over macro- or header-heavy OS libraries. Keep the Zig/C seam narrow,
   zero-overhead, UB-free, and machine-verified on both sides.

## Code rules (libmoonwake_core, Zig)

- The core is **sans‑I/O**: no syscalls, threads, sockets, files, clocks or `std.Io`. Time and events come in as arguments; commands go out.
- **No hidden allocation.** The caller provides memory at `moonwake_create`. Use fixed arenas sized at comptime or at create. 0 heap
  allocations in steady state (enforced by test).
- **Explicit ownership.** Pointers that cross the ABI are borrowed for the duration of the call; copy what you keep. Never hold an
  IOSurface or a platform object in the core.
- **One writer.** Only the engine thread mutates engine state. Cross-thread communication uses SPSC rings with fixed capacity.
- Write SIMD explicitly with `@Vector`; LLVM loop vectorization is disabled in Zig 0.16/0.17.
- **Pin and verify Zig 0.17.1 — zero legacy idioms from model memory.** Zig breaks syntax, builtins, build APIs, and `std` APIs across every minor release. Never rely on model memory of older Zig versions (0.11–0.16) or unreleased `master` features. Before using any unfamiliar syntax, builtin, `build.zig` API, or `std` function, check the official Zig 0.17.1 documentation, the installed compiler's `lib/std/`, and existing `core/` patterns. Known mandatory 0.17.1 rules:
  - No `@cImport` (removed) and no `translate-c`; write minimal `extern "c"` declarations or thin C/Objective-C adapters.
  - Use `@splat` instead of removed array `**`.
  - Do not `@bitCast` `extern struct`/`extern union` (use `@ptrCast`/`@alignCast` or `std.mem.bytesToValue`/`bytesAsSlice`).
  - Use `callconv(.c)` and explicit type builtins (`@Struct`, `@Int`, etc.) instead of removed `@Type`.
  - Keep `.strip` uniform across all modules in one executable and set `use_llvm = true` for stack protection.
  - Prefer pure Zig (comptime invariants, `@Vector`, explicit allocators, zero hidden allocations) over wrappers or legacy helpers; verify compilation directly with the pinned `zig` 0.17.1 binary.
- **Official Zig 0.17.1 references (mandatory when verifying APIs or language rules):**
  - Language reference & stdlib docs: <https://ziglang.org/documentation/0.17.1/>
  - 0.17.0 breaking changes & release notes: <https://ziglang.org/download/0.17.0/release-notes.html>
  - 0.17.1 release announcement: <https://ziglang.org/news/0.17.1-released/>
  - Pinned release portal: <https://ziglang.org/download/>

## Code rules (Zig / C boundary)

- **Right language for the job.** Put core logic, state machines, scheduling, policy, arenas, and `@Vector` SIMD in Zig. Use C11 for
  public ABI headers (`include/*.h`) and thin platform shims over macro- or header-heavy C libraries (e.g. X11, AT-SPI 2, D-Bus, GLib,
  zlib). For small, stable plain-C OS APIs (e.g. CoreFoundation/CoreGraphics), prefer minimal hand-written `extern "c"` declarations in Zig.
- **Thin C shims only.** C platform shims translate OS calls into flat, bounded structs and status codes; keep business logic, policy,
  and orchestration in Zig. C files follow the same ≤ 450-line modularization limit.
- **Strict, UB-free ABI types.** Cross the boundary only with `extern struct`/`extern union`, explicit-width integers, explicit padding,
  opaque handles, length-delimited borrowed buffers, and nullability-annotated headers. Never pass Zig enums as inbound C discriminants:
  use raw `u32` and reject unknown values with status codes. Version structs additively via `abi_version` and `struct_size`. No unwinding
  and no callbacks that re-enter the engine.
- **Machine-verified agreement.** Compile C sources and C ABI tests strictly (`-std=c11 -Wall -Wextra -Werror`). Assert matching sizes
  and field offsets on both sides (`_Static_assert`/`offsetof` in C and `@sizeOf`/`@offsetOf` in Zig) for every public and internal
  Zig/C struct, and keep `libmoonwake_core.a` free of unintended libc/compiler-rt symbols (`core/scripts/check_symbols.sh`).

## Code rules (host / PAL, Zig & macOS Objective-C adapters)

- **Mandatory Apple documentation & Human Interface Guidelines compliance — never invent.** Before designing, modifying, or reviewing ANY macOS UI, window, control, material, animation, accessibility behavior, permission flow, selector, constant, enum, struct layout, callback signature, block, or availability guard:
  1. Read the relevant official Apple documentation and Human Interface Guidelines.
  2. Verify every exact symbol, selector arity, parameter type, return type, enum value, and `API_AVAILABLE` version against the real local Apple SDK headers (`xcrun --show-sdk-path`).
  3. **Never invent, guess, or copy from memory** selectors, Objective-C type encodings, enum integers, struct offsets, deprecation statuses, or UI patterns. If an API cannot be verified in the docs or SDK headers, stop and verify first.
- **Official Apple references (mandatory for macOS work):**
  - Human Interface Guidelines (macOS): <https://developer.apple.com/design/human-interface-guidelines/macos>
  - Designing for macOS (HIG platform guide): <https://developer.apple.com/design/human-interface-guidelines/platforms/designing-for-macos>
  - AppKit documentation: <https://developer.apple.com/documentation/appkit>
  - AppKit Views and Controls: <https://developer.apple.com/documentation/appkit/views-and-controls>
  - ScreenCaptureKit documentation: <https://developer.apple.com/documentation/screencapturekit>
  - Objective-C Runtime documentation: <https://developer.apple.com/documentation/objectivec>
- **Thin, SDK-compiled Objective-C adapters (`.m` / `.h`).** Keep all core logic, runtime, orchestration, state machines, locking, wait pools, verification, and policies in Zig. Keep public ABIs in C11. Use thin ARC-enabled Objective-C adapters (`core/runtime/mac_pal_*.m`, compiled with `-fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=15.0`) behind narrow C11 headers for fragile AppKit/Foundation messaging, `ScreenCaptureKit`, compiler-generated blocks, struct-returning methods (`NSRect`/`CGSize`/`CGPoint` — never hand-written `objc_msgSend_stret` branches), `BOOL` overrides/delegates (never hardcode `"c"` vs `"B"`: on arm64 macOS `BOOL` is `_Bool` / `"B"`, on x86_64 it is `signed char` / `"c"`), and ownership-sensitive APIs. Preserve direct Zig `extern "c"` declarations for small, stable plain-C APIs (`CoreFoundation`, `CoreGraphics`, `ApplicationServices`/AX, `Security`, `AudioToolbox`).
- **Explicit cross-language ownership (ARC ↔ C/Zig).** Every `.h` header for an Objective-C adapter must document ownership of every parameter and return value. Never mix ARC and manual `retain`/`release`/`autorelease` on the same reference without an explicit documented transfer (`__bridge` borrowed, `__bridge_retained` caller-owned released via the adapter's `*_release`, explicit `__autoreleasing` local for autoreleased returns). Never leave failed `objc_allocateClassPair` pairs undisposed (`objc_disposeClassPair`).
- **Zero manual blocks & zero unverified selectors.** Do not hand-roll `_NSConcreteStackBlock` structs or string-encoded method signatures for new code; let Clang generate blocks (with real copy/dispose descriptors) and check selector signatures and arities against the SDK. Always guard versioned APIs with `@available(...)` (e.g., macOS 14+ `activate`/`NSSymbolBounceEffect`, macOS 26+ `NSGlassEffectView`/`NSBezelStyleGlass`/`NSControlBorderShapeCapsule`). Modernize deprecated APIs only when a supported replacement preserves required behavior; never remove working fallbacks indiscriminately.
- **No eager framework bloat in headless CLI.** Do not eagerly link `AppKit`, `Foundation`, `QuartzCore`, `ServiceManagement`, or `AVFoundation` into headless CLI binaries; look up classes lazily (`objc_getClass` / `dlopen`) and verify `otool -L` remains free of unintended eager frameworks.
- **SDK-backed conformance & honest validation labels.** Maintain `core/tests/macos_abi_test.m` covering struct sizes/alignments/offsets (mirrored in Zig tests in `cf.zig` and `mac_sck.zig`), SDK constants, callback signatures, selector arity, `@encode(BOOL)` per architecture, ARC block copy/dispose, and ARC autorelease lifetimes. Validate ARM64 and x86_64 independently (`zig build test-macos-abi`, `check-macos-abi-arm64`, `check-macos-abi-x86_64`), and always distinguish **Zig-only cross-target checks** (`check-linux`, `check-macos-arm64`, `check-macos-x86_64`, no Apple SDK) from **real Apple SDK compilation** and **native execution**.
- Apple frameworks are called only from the PAL. Keep framework types out of the ABI.
- SCK callbacks return fast; hold ≤ 1 surface; never change the output size live.
- Real-time audio threads never lock, allocate or log.
- Synthetic input is always tagged (`eventSourceUserData`) and posted in slices of ≤ 8 ms with a generation check before each post.
- AX calls run on the AX worker with per-element timeouts (default 250 ms), never on the main thread.

## Privacy and safety

- **Keep personal device details private.** Never publish CPU/GPU models, clock speeds, core counts, installed RAM,
  monitor models, display settings, device identifiers, hostnames, usernames, local paths or OS build IDs.
  This applies to agent replies, docs, screenshots, logs, benchmark artifacts, commits and pull requests.
- Report only a broad host class (e.g. macOS desktop), toolchain, flags, run count and application metrics.
  Use repository-relative links. Inspect staged changes and attachments before sharing. Redact or omit sensitive
  information first. This rule takes precedence over benchmark reporting requirements.
- Every outbound byte goes through the core's egress gate. Do not add a second path.
- Nothing from the screen, microphone or AX is persisted by default. Redact secure fields and user-excluded apps before encoding.
- Confirmations are enforced in the core. The default automatic mode asks only before severe actions: payments, irreversible effects,
  typing into secure fields, committing steps after on-screen prompt injection and provider safety checks, plus deleting, sending
  or account changes the user's instruction did not ask for. Intent comes only from the user's typed or spoken words, never from
  model or screen text. The ask mode confirms every consequential action (send, delete, purchase, credential, system settings)
  and foreground control.

## Process

- **Formatted or not delivered.** Every Zig file must pass the pinned `zig fmt` before it is committed, pushed, reviewed or
  released (`sh core/scripts/check_fmt.sh`). Enable the hook once per clone: `git config core.hooksPath .githooks`.
  Never commit with `--no-verify`. If the pinned `zig fmt` rewrites code (not only whitespace), build and test the result.
- **Branches: at most 3, only when asked, none orphaned.** The repository (local and remote) never holds more than 3
  branches, `main` included. Create, rename, stack or push a branch only when the user asks for it. Every branch
  other than `main` has an open pull request; delete it locally and remotely as soon as it is merged or abandoned.
- **CI validates, release releases.** Branch pushes run `ci.yml` only (format, size limit, symbols, Linux and macOS suites,
  installer tests). `release.yml` runs only on a version tag push or a manual dispatch; never trigger it from commits.
- Keep changes small. No speculative abstractions: add a trait or interface only when there is a second real implementation.
- New dependencies need a written reason, a license check (no AGPL in the default build), and a size/latency cost estimate.
- Perf-sensitive PRs include before/after numbers from `zig build bench` on the matrix classes affected.
- Update the design section in README.md for anything that changes threads, queues, the ABI or privacy boundaries.
