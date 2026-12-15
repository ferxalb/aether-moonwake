#!/bin/sh
# Single automated native macOS validation script for OpenDive.
# Run on macOS with Zig 0.17.1 and Xcode Command Line Tools installed.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT_DIR"

echo "=== OpenDive macOS Validation ==="
echo "toolchain: $(zig version)"

echo "--- 1. Core unit tests + C ABI consumer test ---"
zig build test

echo "--- 2. Build macOS CLI and libopendive.a (ReleaseSafe) ---"
zig build -Doptimize=ReleaseSafe

echo "--- 3. Runtime unit tests (macOS) ---"
zig build test-runtime

echo "--- 4. Binary size & CLI smoke ---"
ls -lh zig-out/bin/opendive zig-out/lib/libdive.a zig-out/lib/libopendive.a
./zig-out/bin/opendive --version
./zig-out/bin/opendive do help

echo "--- 5. Permissions, display, capture, AX & tap diagnostics ---"
./zig-out/bin/opendive doctor || true

echo "--- 6. Core microbenchmarks (ReleaseFast, --quick) ---"
zig build bench -- --quick

echo "--- 7. Core symbol hygiene check ---"
if command -v llvm-nm >/dev/null 2>&1; then
    sh scripts/check_symbols.sh "$(command -v zig)" .zig-cache/symcheck
else
    echo "skipping check_symbols.sh (llvm-nm not on PATH)"
fi

echo "MACOS_VALIDATION: COMPLETE"
