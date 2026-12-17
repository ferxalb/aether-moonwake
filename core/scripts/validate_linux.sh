#!/bin/sh
# Single reproducible Linux validation command for AETHER Moonwake.
# Runs: ReleaseSafe build, core unit tests, C ABI test, runtime tests, WebSocket tests,
# Linux background-first E2E, desktop spatial intelligence E2E (GTK3 + Chromium), and real-app E2E (GTK4 + galculator + mousepad + MCP).
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
cd "$ROOT_DIR"

if [ -z "${CHROMIUM:-}" ]; then
    for cand in /usr/bin/google-chrome /usr/bin/chromium /usr/bin/chromium-browser; do
        if [ -x "$cand" ]; then
            export CHROMIUM="$cand"
            break
        fi
    done
fi

echo "=== [0/6] Source formatting and file size limit ==="
sh scripts/check_fmt.sh
sh scripts/check_file_lines.sh

echo "=== [1/6] Build (ReleaseSafe) ==="
zig build -Doptimize=ReleaseSafe

echo "=== [2/6] Core unit & C ABI tests ==="
zig build test

echo "=== [3/6] Runtime & WebSocket tests ==="
zig build test-runtime
zig build test-ws

echo "=== [4/6] Linux background-first E2E (GTK3) ==="
sh scripts/run_linux_e2e.sh

echo "=== [5/6] Desktop spatial intelligence E2E (GTK3 + Chromium) ==="
sh scripts/run_desk_e2e.sh

echo "=== [6/6] Real-app Linux E2E (GTK4 + dialogs + galculator + mousepad + MCP) ==="
sh scripts/run_real_apps_e2e.sh

echo "=== VALIDATE_LINUX: ALL SUITES PASSED ==="
