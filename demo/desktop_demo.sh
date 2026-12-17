#!/bin/sh
# AETHER Moonwake local desktop demonstration (no API key, no network, no model).
#
# Starts a private virtual X11 desktop (Xvfb + Openbox + AT-SPI 2) so your own session is never touched, opens two
# real Linux applications and shows:
#   1. local spatial resolution   find / resolve controls in the live desktop map, refusing ambiguity
#   2. verified actions            7 + 5 = on galculator through accessibility; "Done." only after the effect is seen
#   3. background execution        your focused window (mousepad) and the pointer never move while the agent works
#   4. snapshot-bound safety       a ref issued before the window moved is refused; a fresh resolution works
#   5. local agent loop            `moonwake run "click AC"` completes with zero model requests
#   6. MCP discovery               the same tools over the Model Context Protocol (stdio)
#
# usage: desktop_demo.sh [--keep] [--screenshot FILE]
#   --keep            leave the virtual desktop running and print how to attach (DISPLAY) until Ctrl-C
#   --screenshot F    save a PNG of the final virtual desktop (needs ImageMagick 'import')
# env:   MOONWAKE=/path/to/moonwake (default: next to this script, then PATH)
#
# Requirements (Debian/Ubuntu):
#   sudo apt-get install xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad
set -u

# A private session bus keeps the demo's accessibility registry separate from your desktop's.
if [ "${MOONWAKE_DEMO_IN_SESSION:-}" != 1 ] && command -v dbus-run-session >/dev/null 2>&1; then
    MOONWAKE_DEMO_IN_SESSION=1 exec dbus-run-session -- sh "$0" "$@"
fi

KEEP=0
SHOT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --keep) KEEP=1; shift ;;
        --screenshot) SHOT="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "desktop_demo.sh: unknown argument $1" >&2; exit 2 ;;
    esac
done

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN="${MOONWAKE:-}"
if [ -z "$BIN" ]; then
    for cand in "$HERE/../../../bin/moonwake" "$HERE/../core/zig-out/bin/moonwake"; do
        [ -x "$cand" ] && BIN=$(CDPATH= cd -- "$(dirname -- "$cand")" && pwd)/moonwake && break
    done
    [ -n "$BIN" ] || BIN=$(command -v moonwake || true)
fi
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "moonwake binary not found: set MOONWAKE=/path/to/moonwake" >&2; exit 3; }

missing=""
for t in Xvfb openbox dbus-run-session xdotool galculator mousepad; do
    command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
done
ATSPI=""
for cand in /usr/libexec/at-spi-bus-launcher /usr/lib/at-spi2-core/at-spi-bus-launcher; do
    [ -x "$cand" ] && ATSPI="$cand" && break
done
[ -n "$ATSPI" ] || missing="$missing at-spi-bus-launcher(at-spi2-core)"
if [ -n "$missing" ]; then
    echo "missing:$missing" >&2
    echo "install: sudo apt-get install xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad" >&2
    exit 3
fi


# Credentials are never used by this demo: every step is resolved locally.
unset OPENAI_API_KEY
WORK=$(mktemp -d)
export TMPDIR="$WORK" # private service socket for this demo
PIDS=""
cleanup() {
    for p in $PIDS; do kill "$p" 2>/dev/null || true; done
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM
spawn() { "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }

DNUM=77
while [ -e "/tmp/.X11-unix/X$DNUM" ] || [ -e "/tmp/.X$DNUM-lock" ]; do DNUM=$((DNUM + 1)); done
export DISPLAY=":$DNUM"
export NO_AT_BRIDGE=0 GTK_MODULES=gail:atk-bridge GTK_A11Y=atspi
spawn Xvfb "$DISPLAY" -screen 0 1280x720x24 -nolisten tcp
i=0; while ! xdotool getdisplaygeometry >/dev/null 2>&1; do i=$((i + 1)); [ $i -gt 50 ] && { echo "Xvfb did not start" >&2; exit 1; }; sleep 0.1; done
spawn openbox --sm-disable
spawn "$ATSPI" --launch-immediately
sleep 0.8

PASS=0
FAIL=0
step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
show() { printf '%s\n' "$1" | sed 's/^/   /'; }
ok() { PASS=$((PASS + 1)); printf '   \033[32m✔ %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '   \033[31m✘ %s\033[0m\n' "$1"; }
ms() { date +%s%N | cut -c1-13; }
dk() { timeout 20 "$BIN" desk "$1" 2>&1; }

printf 'AETHER Moonwake desktop demo — %s, private display %s, no API key\n' "$("$BIN" version)" "$DISPLAY"

step "Start two real applications"
spawn mousepad
spawn galculator
i=0
while [ -z "$(xdotool search --onlyvisible --class galculator 2>/dev/null | head -1)" ] || [ -z "$(xdotool search --onlyvisible --class mousepad 2>/dev/null | head -1)" ]; do
    i=$((i + 1)); [ $i -gt 100 ] && { bad "applications did not start"; exit 1; }; sleep 0.1
done
sleep 1.0
CALC=$(xdotool search --onlyvisible --class galculator | head -1)
EDIT=$(xdotool search --onlyvisible --class mousepad | head -1)
xdotool windowmove "$CALC" 40 60 windowmove "$EDIT" 520 60
# You are "working" in mousepad: it has keyboard focus and your pointer rests inside it.
xdotool windowactivate --sync "$EDIT" >/dev/null 2>&1 || xdotool windowfocus --sync "$EDIT"
xdotool mousemove 800 300
sleep 0.5
FOCUS0=$(xdotool getwindowfocus 2>/dev/null)
PTR0=$(xdotool getmouselocation 2>/dev/null | cut -d' ' -f1-2)
show "galculator (agent target) and mousepad (your focused window); pointer at $PTR0"

step "Capabilities (moonwake capabilities)"
caps=$("$BIN" capabilities)
show "$caps"
case "$caps" in *'"session":"x11"'*'"atspi_bus":true'*) ok "X11 session with AT-SPI 2 accessibility" ;; *) bad "X11 + AT-SPI 2 not detected" ;; esac

step "1. Local spatial resolution (no model)"
dk "target galculator" >/dev/null
t0=$(ms); out=$("$BIN" find 'button 7' 2>&1); t1=$(ms)
show "$ moonwake find 'button 7'   ($((t1 - t0)) ms)"
show "$out"
case "$out" in *7*) ok "control found in the live accessibility map" ;; *) bad "find returned nothing" ;; esac
out=$(dk 'resolve button 7')
show "$ moonwake desk 'resolve button 7'"
show "$out"
case "$out" in status=exact*) ok "unique control resolved exactly" ;; *) bad "expected an exact resolution" ;; esac
out=$(dk 'resolve button')
show "$ moonwake desk 'resolve button'"
show "$out"
case "$out" in status=ambiguous*) ok "ambiguous query refused instead of guessing" ;; *) bad "expected ambiguity to be refused" ;; esac

step "2. Verified actions in the background: 7 + 5 ="
for b in 7 + 5 =; do
    t0=$(ms); out=$(dk "act press button $b"); t1=$(ms)
    show "$ moonwake desk 'act press button $b'  ->  $out  ($((t1 - t0)) ms)"
    case "$out" in Done.*) ;; *) bad "press $b was not verified" ;; esac
done
sleep 0.3
out=$(dk 'find 12')
show "$ moonwake desk 'find 12'"
show "$out"
case "$out" in *'"12'*) ok "galculator display reads 12 in the live map" ;; *) bad "result 12 not observed" ;; esac

step "3. Independence: your focus and pointer were not touched"
FOCUS1=$(xdotool getwindowfocus 2>/dev/null)
PTR1=$(xdotool getmouselocation 2>/dev/null | cut -d' ' -f1-2)
show "focus before/after: $FOCUS0 / $FOCUS1   pointer before/after: $PTR0 / $PTR1"
[ "$FOCUS0" = "$FOCUS1" ] && ok "keyboard focus stayed on mousepad" || bad "focus moved"
[ "$PTR0" = "$PTR1" ] && ok "physical pointer did not move" || bad "pointer moved"

step "4. Safety: a reference is bound to the snapshot that issued it"
ref=$(dk 'resolve button 7' | grep -o 'ref=e[0-9a-f]*' | head -1 | cut -d= -f2)
xdotool windowmove "$CALC" 60 90
sleep 0.6
out=$(dk "act press $ref")
show "$ moonwake desk 'act press $ref'   (after the window moved)"
show "$out"
case "$out" in Done.*) bad "stale reference was executed" ;; *) ok "stale reference refused; nothing executed" ;; esac
out=$(dk 'act press button 7')
show "$ moonwake desk 'act press button 7'   (fresh resolution at the new position)  ->  $out"
case "$out" in Done.*) ok "fresh resolution works at the new position" ;; *) bad "fresh resolution failed" ;; esac

step "5. 'moonwake run' resolves simple intents locally (0 model requests)"
out=$(timeout 20 "$BIN" run --target-title galculator "click AC" 2>&1); rc=$?
show "$ moonwake run --target-title galculator 'click AC'   (exit $rc)"
show "$out"
if [ $rc -eq 0 ] && printf '%s' "$out" | grep -q '"requests":0'; then ok "task done locally with zero model requests"; else bad "expected local completion with 0 requests"; fi

step "6. MCP discovery (moonwake mcp over stdio)"
mcp=$(printf '%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"demo","version":"0"}}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' | timeout 15 "$BIN" mcp 2>/dev/null)
tools=$(printf '%s' "$mcp" | grep -o '"name":"moonwake_[a-z_]*"' | cut -d'"' -f4 | tr '\n' ' ')
show "tools: $tools"
case "$tools" in *moonwake_desk*) ok "MCP server lists its tools" ;; *) bad "MCP tools/list failed" ;; esac

if [ -n "$SHOT" ]; then
    if command -v import >/dev/null 2>&1 && import -window root "$SHOT" 2>/dev/null; then show "screenshot: $SHOT"; else show "screenshot skipped (ImageMagick 'import' not available)"; fi
fi

printf '\n%d checks passed, %d failed. Model requests: 0. Nothing was persisted.\n' "$PASS" "$FAIL"
if [ "$KEEP" = 1 ]; then
    echo "Virtual desktop kept on DISPLAY=$DISPLAY (attach a VNC server or run more moonwake commands with DISPLAY=$DISPLAY TMPDIR=$WORK). Ctrl-C to stop."
    while :; do sleep 3600; done
fi
[ "$FAIL" -eq 0 ]
