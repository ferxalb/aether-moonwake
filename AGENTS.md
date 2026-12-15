# AGENTS.md — Engineering principles for OpenDive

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

## Code rules (libdive, Zig)

- The core is **sans‑I/O**: no syscalls, threads, sockets, files, clocks or `std.Io`. Time and events come in as arguments; commands go out.
- **No hidden allocation.** The caller provides memory at `dive_create`. Use fixed arenas sized at comptime or at create. 0 heap
  allocations in steady state (enforced by test).
- **Explicit ownership.** Pointers that cross the ABI are borrowed for the duration of the call; copy what you keep. Never hold an
  IOSurface or a platform object in the core.
- **One writer.** Only the engine thread mutates engine state. Cross-thread communication uses SPSC rings with fixed capacity.
- Write SIMD explicitly with `@Vector`; LLVM loop vectorization is disabled in Zig 0.16/0.17.
- Pin the Zig version (currently 0.17.1). No `@cImport` (removed in 0.17) and no `translate-c` in the core.
- The C ABI uses `extern struct`, explicit-width integers, status codes, length-delimited buffers, nullability-annotated headers, and no
  unwinding or callbacks that re-enter the engine.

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

- Keep changes small. No speculative abstractions: add a trait or interface only when there is a second real implementation.
- New dependencies need a written reason, a license check (no AGPL in the default build), and a size/latency cost estimate.
- Perf-sensitive PRs include before/after numbers from `zig build bench` on the matrix classes affected.
- Update the design section in README.md for anything that changes threads, queues, the ABI or privacy boundaries.
