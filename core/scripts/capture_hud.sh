#!/bin/sh
# Captures the floating bar's states from the Debug preview (synthetic state) over a neutral stand-in backdrop: only the
# bar and the backdrop are photographed, never the desktop. Needs an unlocked, awake display on macOS with Zig 0.17.1.
# Usage: sh scripts/capture_hud.sh [output-dir]   (default: ../assets/shots/preview, which is git-ignored)
# The preview never reads the Keychain or opens the microphone: a placeholder key and typed mode are set explicitly.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT_DIR"
OUT=${1:-"$ROOT_DIR/../assets/shots/preview"}
mkdir -p "$OUT"
zig build >/dev/null
BIN="$ROOT_DIR/zig-out/bin/moonwake"
fail=0

# shot <scene> <appearance> <language> <file>
shot() {
    rm -f "$4"
    OPENAI_API_KEY=preview-placeholder MOONWAKE_INPUT=typed MOONWAKE_HUD_PREVIEW="$1" MOONWAKE_HUD_SHARE=1 \
        MOONWAKE_HUD_APPEARANCE="$2" MOONWAKE_HUD_LANG="$3" MOONWAKE_HUD_SHOT="$4" "$BIN" app >/dev/null 2>&1 &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 0.25; i=$((i + 1)); done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    # A locked or sleeping display yields a featureless image of a few KB.
    if [ -f "$4" ] && [ "$(wc -c <"$4")" -gt 8000 ]; then echo "ok   $(basename "$4")"; else echo "FAIL $(basename "$4") (missing or blank: is the display unlocked?)"; fail=1; fi
}

for scene in idle working activity-full confirm confirm-press confirm-type completed unverified failed stopped; do
    for appearance in light dark; do shot "$scene" "$appearance" en "$OUT/$scene-$appearance.png"; done
done
shot confirm-type dark de "$OUT/confirm-type-de-dark.png"
shot confirm-long light en "$OUT/confirm-long-light.png"
shot long light en "$OUT/long-light.png"

[ "$fail" -eq 0 ] && echo "HUD_CAPTURE: COMPLETE" || { echo "HUD_CAPTURE: FAILED"; exit 1; }
