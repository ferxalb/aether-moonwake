# Contributing to AETHER Moonwake

Thank you for helping. Read [AGENTS.md](AGENTS.md) first: it contains the engineering rules every change must follow. Those rules cover the sans-I/O core, explicit ownership, no hidden allocation, bounded queues, labelled measurements and privacy. The short version is below.

## Ground rules

- **Languages:** Zig for implementation, C for interoperability, POSIX `sh` for automation. Do not add Python, including build and test helpers.
- **Toolchain:** Zig **0.17.1**, pinned. Other versions are not supported.
- **Small changes.** Do not add speculative abstractions. Add an interface only when a second real implementation exists.
- **Core (`core/src`):** no syscalls, threads, files, clocks or `std.Io`. The caller provides all memory, and steady-state heap allocation is zero (enforced by tests).
- **C ABI:** use `extern struct`, explicit-width integers, status codes and length-delimited buffers. Changes must be additive within ABI 1.
- **Measurements:** label every number as *measured* (with an anonymized host class, compiler, flags and run count), *estimate* or *hypothesis*. Do not claim one tool is "faster than" another unless both ran the same tasks on the same hardware.
- **Privacy:** never commit device details, host names, user names, local paths, screenshots of real desktops or API keys. Inspect your staged diff before you commit.
- **New dependencies** need a written reason, a license check (no AGPL in the default build) and a size and latency estimate.
- Update the README's Design section for anything that changes threads, queues, the ABI or privacy boundaries.

## Build and test (Linux)

```sh
# Ubuntu 24.04
sudo apt-get install libx11-dev libxdamage-dev libxcomposite-dev libxtst-dev libxfixes-dev libatspi2.0-dev \
    zlib1g-dev libgtk-3-dev libgtk-4-dev xvfb openbox xdotool dbus-x11 at-spi2-core galculator mousepad
cd core
zig build -Doptimize=ReleaseSafe
sh scripts/validate_linux.sh      # every Linux suite; run it before you open a pull request
```

The desktop suites run on private Xvfb displays (`:98`, `:94` and others) with their own D-Bus session. They do not touch your desktop. The Chromium checks need `google-chrome` or `chromium`. Set `CHROMIUM=/path/to/binary` if it is not on a standard path.

Performance-sensitive changes need before and after numbers from `zig build bench` and `scripts/bench_desk.sh <baseline-binary> 24`, built the same way on the same machine.

## Release packaging

```sh
sh packaging/linux/dist.sh            # dist/aether-moonwake-VERSION-linux-x86_64.tar.gz, SHA256SUMS, DEPENDENCIES.txt
sh packaging/linux/check_repro.sh     # two independent builds must be byte-identical
docker run --rm -v "$PWD/dist:/dist:ro" -v "$PWD/packaging/linux/clean_install_test.sh:/t.sh:ro" \
    ubuntu:24.04 sh /t.sh /dist/aether-moonwake-VERSION-linux-x86_64.tar.gz
```

Every branch push runs `ci.yml`: formatting of every Zig file, the file size limit, core symbols, the Linux and macOS validation suites and the installer tests. It never packages, signs or publishes. Unformatted Zig is refused locally too once the hook is enabled (`git config core.hooksPath .githooks`); check by hand with `sh core/scripts/check_fmt.sh`.

The release workflow runs only on a version tag push or by hand. To rehearse a signed build, run `gh workflow run release.yml --ref BRANCH -f version=VERSION` with the version from `core/runtime/runtime.zig`. Inspect the release-bundle artifact. Only a matching tag push can publish. Preview tags such as `v0.0.1.rc-02` publish immediately. Stable tags such as `v0.0.1` create a draft for manual publication. Public verification downloads every asset and checks installation on Linux.

On macOS, `sh packaging/macos/dist.sh` builds a signed `Moonwake.app` into the archive. macOS keeps a user's Accessibility and Screen Recording grants only while each release is signed by the same certificate. Create one once with `sh packaging/macos/signing.sh create <dir outside the repo>`, back it up, and store it as the repository secrets `MACOS_SIGN_P12_BASE64` and `MACOS_SIGN_P12_PASSWORD`. Locally, export `MOONWAKE_SIGN_IDENTITY` (the certificate SHA-1). Without it, `dist.sh` falls back to an ad-hoc signature and warns.

`dist.sh` builds serially (`-j1`) in a private, empty Zig cache. Parallel compilation and reused cache objects number anonymous constants in the bundled compiler runtime differently, which changes `libmoonwake.a`. Expect a clean build to take several minutes.

## Pull requests

- Describe what changed and why, and how you validated it (which suites, and their pass counts).
- Add tests for limits and failure paths, not only for the expected path.
- Add user-visible changes to `CHANGELOG.md` under *Unreleased*.
- By contributing, you agree that your contribution is licensed under the Apache License 2.0.

## Reporting bugs

Open an issue with `moonwake version`, `moonwake capabilities`, the command you ran, and what you expected compared with what happened. Report security issues privately as described in [SECURITY.md](SECURITY.md).
