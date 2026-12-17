# AGENTS.md — Engineering principles for AETHER Moonwake

Read README.md before editing. Review the affected interfaces and tests first.

## Repository rules

- Never record session notes, prompts, research references, competitor comparisons or private sources anywhere in the repository, including comments, tests, metadata and commit messages. Preserve licenses and required attribution.
- Use Zig for implementation, C for interoperability and POSIX shell for automation. No Python, including build and test helpers.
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
- **Pin and verify the Zig version (currently 0.17.1).** Zig changes syntax, builtins, and stdlib APIs across every minor release—never
  assume idioms from older or unreleased versions. Always verify against the pinned compiler and existing `core/` patterns. In 0.17.1:
  no `@cImport` (removed) and no `translate-c`; use `@splat` instead of removed array `**`; do not `@bitCast` `extern struct`/`extern union`
  (use `@ptrCast`/`@alignCast` or `std.mem.bytesToValue`/`bytesAsSlice`); use `callconv(.c)` and explicit type builtins (`@Struct`, `@Int`,
  etc.) instead of removed `@Type`; keep `.strip` uniform across modules in one executable and set `use_llvm = true` for stack protection.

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
  Zig/C struct, and keep `libmoonwake_core.a` free of unintended libc/compiler-rt symbols (`scripts/check_symbols.sh`).

## Code rules (host / PAL, Zig)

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
- Irreversible or external actions (send, delete, purchase, credential, system settings) need confirmation, enforced in the core.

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
