#!/bin/sh
# Single automated native macOS validation script for AETHER Moonwake.
# Run on macOS with Zig 0.17.1 and Xcode Command Line Tools installed.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT_DIR"

echo "=== AETHER Moonwake macOS Validation ==="
echo "toolchain: $(zig version)"

echo "--- 0. Source formatting, file size limit and Linux type-check ---"
sh scripts/check_fmt.sh
sh scripts/check_file_lines.sh
zig build check-linux

echo "--- 1. Core unit tests + C ABI consumer test (Debug) ---"
zig build test

echo "--- 2. Build macOS CLI and libmoonwake.a (ReleaseSafe) ---"
zig build -Doptimize=ReleaseSafe

echo "--- 3. Core, runtime, native Apple SDK ABI & WebSocket tests (ReleaseSafe) ---"
zig build test -Doptimize=ReleaseSafe
zig build test-macos-abi -Doptimize=ReleaseSafe
zig build check-macos-abi-arm64 -Doptimize=ReleaseSafe
zig build check-macos-abi-x86_64 -Doptimize=ReleaseSafe
zig build test-runtime -Doptimize=ReleaseSafe
zig build test-ws -Doptimize=ReleaseSafe

echo "--- 4. Binary size & CLI smoke ---"
ls -lh zig-out/bin/moonwake zig-out/lib/libmoonwake_core.a zig-out/lib/libmoonwake.a
./zig-out/bin/moonwake --version
./zig-out/bin/moonwake do help

echo "--- 5. Permissions, display, capture, AX & tap diagnostics ---"
./zig-out/bin/moonwake doctor || true

echo "--- 6. Core microbenchmarks (ReleaseFast, --quick) ---"
zig build bench -- --quick

echo "--- 7. Core symbol hygiene check ---"
# Xcode ships llvm-nm inside its toolchain without putting it on PATH.
if ! command -v llvm-nm >/dev/null 2>&1 && nm_path=$(xcrun --find llvm-nm 2>/dev/null); then
    PATH="$(dirname "$nm_path"):$PATH"
fi
if command -v llvm-nm >/dev/null 2>&1; then
    sh scripts/check_symbols.sh "$(command -v zig)" .zig-cache/symcheck
else
    echo "FAIL: llvm-nm not found; cannot verify core symbol hygiene" >&2
    exit 1
fi

echo "--- 8. Live desktop map from the window server (no permission needed) ---"
BIN="$ROOT_DIR/zig-out/bin/moonwake"
# A private service socket: never talk to an already running service built from other sources.
SVC_DIR=$(mktemp -d)
export TMPDIR="$SVC_DIR"
trap 'pkill -f "^$BIN serve\$" 2>/dev/null || true; rm -rf "$SVC_DIR"' EXIT
caps=$("$BIN" capabilities)
case "$caps" in
    *'"window_list":true'*) ;;
    *) echo "FAIL: window server list unavailable"; exit 1 ;;
esac
wins=$(printf '%s\n' "$caps" | sed -n 's/.*"windows":\([0-9]*\).*/\1/p')
mapw=$("$BIN" observe | sed -n '1s/.* windows \([0-9]*\).*/\1/p')
echo "application windows: window server $wins, desktop map $mapw"
if [ "${wins:-0}" -gt 0 ] && [ "${mapw:-0}" -eq 0 ]; then
    echo "FAIL: windows are on screen but the desktop map is empty"
    exit 1
fi
case "$caps" in
    *'"accessibility":true'*)
        elems=$("$BIN" desk windows | sed -n 's/.* elements=\([0-9]*\).*/\1/p' | awk '{s+=$1} END {print s+0}')
        echo "accessibility elements in the map: $elems"
        if [ "${mapw:-0}" -gt 0 ] && [ "$elems" -eq 0 ]; then
            echo "FAIL: accessibility is granted and $mapw windows are open, but no elements reached the map"
            exit 1
        elif [ "${mapw:-0}" -eq 0 ]; then
            echo "no application windows open: element snapshot not exercised"
        fi
        ;;
    *) echo "accessibility not granted: element snapshot not exercised" ;;
esac

echo "--- 9. MCP over stdio ---"
mcp_count=$(MOONWAKE="$BIN" sh ../examples/mcp/smoke.sh | grep -c '"result"' || true)
echo "MCP results: $mcp_count"
if [ "$mcp_count" -lt 4 ]; then
    echo "FAIL: expected at least 4 MCP results, got $mcp_count"
    exit 1
fi

echo "MACOS_VALIDATION: COMPLETE"
