#!/bin/sh
# Real-application Linux integration & demonstration suite:
# Exercises GTK4, modal file chooser dialogs, scrolling, honest unverified-action refusal,
# production `moonwake run` local resolution (0 model requests), galculator, mousepad,
# keyboard modifiers/punctuation, MCP capabilities/PNG screenshot, and CLI shortcuts.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
BIN="$ROOT_DIR/zig-out/bin/moonwake"
WORK=$(mktemp -d)
PIDS=""
PASS=0
FAIL=0

cleanup() {
    for p in $PIDS; do kill "$p" 2>/dev/null || true; done
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

spawn() { "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }
has() { printf '%s' "$1" | grep -q -- "$2"; }

check() {
    name="$1"; rc="$2"; shift 2
    if [ "$rc" -eq 0 ]; then
        PASS=$((PASS + 1))
        printf 'PASS  %s\n' "$name"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s\n' "$name"
        if [ $# -gt 0 ]; then
            printf '        %s\n' "$*"
        fi
    fi
}

[ -x "$BIN" ] || { echo "missing binary: $BIN"; exit 1; }
cc -O2 -Wall -Wextra "$ROOT_DIR/tests/gtk4_app.c" -o "$WORK/gtk4_app" $(pkg-config --cflags --libs gtk4) || exit 1

if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    exec dbus-run-session -- sh "$0" "$@"
fi

export DISPLAY=":98"
export NO_AT_BRIDGE=0
export GTK_MODULES=gail:atk-bridge
export GTK_A11Y=atspi
export GSK_RENDERER=cairo
export TMPDIR="$WORK"
export MOONWAKE_PROCEDURES="$WORK/procs.odp"
unset OPENAI_API_KEY

spawn Xvfb "$DISPLAY" -screen 0 1280x720x24 -ac
sleep 0.5
spawn openbox --sm-disable
if [ -x /usr/libexec/at-spi-bus-launcher ]; then
    spawn /usr/libexec/at-spi-bus-launcher --launch-immediately
elif [ -x /usr/lib/at-spi2-core/at-spi-bus-launcher ]; then
    spawn /usr/lib/at-spi2-core/at-spi-bus-launcher --launch-immediately
fi
sleep 0.8

dk() { timeout 15 "$BIN" desk "$1" 2>&1; }
# wait_ui <title> <needle>: target <title> and poll `observe` until it shows <needle>, for at most 20 s.
# Apps start at different speeds on shared runners; a fixed sleep races the first window map.
wait_ui() {
    end=$(( $(date +%s) + 20 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        dk "target $1" >/dev/null
        ui=$(timeout 5 "$BIN" observe 2>&1)
        has "$ui" "$2" && return 0
        sleep 0.25
    done
    return 1
}
st() { grep "^$1=" "$WORK/gtk4_state.txt" 2>/dev/null | head -1 | cut -d= -f2-; }

echo "=== real-app Linux e2e ==="

# 1. Capabilities probe under live Xvfb + D-Bus + AT-SPI 2
caps=$("$BIN" capabilities 2>&1)
check "capabilities reports X11 + XDamage + XComposite + AT-SPI2 + zlib-png" \
    $(has "$caps" '"session":"x11"' && has "$caps" '"xdamage":true' && has "$caps" '"xcomposite":true' && has "$caps" '"atspi_bus":true' && has "$caps" '"compression":"zlib-png"'; echo $?) "$caps"

# 2. MCP stdio: initialize, tools/list, moonwake_capabilities, moonwake_screenshot (compressed PNG)
mcp_out=$(printf '%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"moonwake_capabilities","arguments":{}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"moonwake_screenshot","arguments":{}}}' \
    | timeout 15 "$BIN" mcp 2>/dev/null)
check "mcp exposes moonwake_capabilities and compressed image/png screenshot" \
    $(has "$mcp_out" 'moonwake_capabilities' && has "$mcp_out" '"mimeType":"image/png"'; echo $?)

# 3. GTK4 app: observe, find, verified click, unverified no-op refusal, toggle + state_changed procedure, scroll, modal dialog
spawn "$WORK/gtk4_app" "$WORK/gtk4_state.txt"
wait_ui "GTK4 Test App" "Increment"
obs=$(timeout 15 "$BIN" observe 2>&1)
check "CLI observe shows live GTK4 desktop map" $(has "$obs" "Increment"; echo $?) "$obs"
fnd=$(timeout 15 "$BIN" find "button Increment" 2>&1)
check "CLI find locates GTK4 Increment button" $(has "$fnd" "Increment"; echo $?) "$fnd"

out=$(dk 'act press button Increment')
check "GTK4 button press verified" $(has "$out" "Done"; echo $?) "$out"
sleep 0.35
check "GTK4 independent state: count=1" $([ "$(st count)" = "1" ]; echo $?) "count=$(st count)"

# Honest unverified-action refusal: unbound key produces zero visual or AX change
out=$(timeout 15 "$BIN" do --target-title "GTK4 Test App" "press escape" 2>&1)
rc_noop=$?
check "unverified no-effect action is NOT reported as Done" $([ "$rc_noop" -ne 0 ] && has "$out" "Unverified"; echo $?) "rc=$rc_noop out=$out"

# Toggle button & learn procedure with state_changed expectation
dk "proc record toggle_feat" >/dev/null
out=$(dk 'act press button Enable feature')
check "GTK4 toggle button verified" $(has "$out" "Done"; echo $?) "$out"
sleep 0.35
check "GTK4 independent state: checked=1" $([ "$(st checked)" = "1" ]; echo $?) "checked=$(st checked)"
out=$(dk "proc stop")
check "procedure learned from GTK4 toggle" $(has "$out" "learned toggle_feat"; echo $?) "$out"
out=$(dk "proc run toggle_feat")
check "procedure replays toggle and verifies state_changed" $(has "$out" "ok"; echo $?) "$out"
sleep 0.35
check "GTK4 independent state: checked=0 after replay" $([ "$(st checked)" = "0" ]; echo $?) "checked=$(st checked)"

# Open modal Choose File dialog & verify multi-window tracking sees dialog controls, then close it
out=$(dk 'act press button Choose File')
check "GTK4 modal Choose File dialog opened" $(has "$out" "Done"; echo $?) "$out"
sleep 0.5
wins=$(dk 'windows')
map=$(dk 'map')
check "multi-window map tracks modal Choose File dialog" $(has "$map" "Cancel" || has "$wins" "Choose File"; echo $?) "$wins | $map"
out=$(dk 'act press button Cancel')
check "modal Choose File dialog closed via Cancel" $(has "$out" "Done"; echo $?) "$out"
sleep 0.35
check "GTK4 independent state: dialog_closed=1" $([ "$(st dialog_closed)" = "1" ]; echo $?) "dialog_closed=$(st dialog_closed)"

# 4. Production `moonwake run` local agent-loop integration (NO API KEY -> proves 0 model requests!)
run_out=$(timeout 15 "$BIN" run --target-title "GTK4 Test App" "click Increment" 2>&1)
run_rc=$?
sleep 0.35
check "production moonwake run resolves 'click Increment' locally with 0 model requests" \
    $([ "$run_rc" -eq 0 ] && has "$run_out" '"requests":0'; echo $?) "rc=$run_rc out=$run_out"
check "GTK4 independent state: count=2 after moonwake run" $([ "$(st count)" = "2" ]; echo $?) "count=$(st count)"

# 5. Real scrolling on GTK4 scrolled list with independent ground-truth offset check
out=$(timeout 15 "$BIN" do --legacy-takeover --target-title "GTK4 Test App" "scroll down" 2>&1)
sleep 0.2
sval=$(st scroll)
check "GTK4 scrolled list scroll down verified" $(has "$out" "Done" && [ -n "$sval" ] && [ "$sval" != "0.0" ]; echo $?) "out=$out scroll=$sval"

# 6. Real desktop app: galculator
if command -v galculator >/dev/null 2>&1; then
    spawn galculator
    sleep 1.2
    dk "target galculator" >/dev/null
    gmap=$(dk "map")
    if has "$gmap" "7"; then
        dk 'act press button 7' >/dev/null
        dk 'act press button +' >/dev/null
        dk 'act press button 5' >/dev/null
        dk 'act press button =' >/dev/null
        sleep 0.2
        gmap2=$(dk "map")
        check "real app galculator: 7 + 5 = 12 verified in live map" $(has "$gmap2" "12"; echo $?) "$gmap2"
    else
        check "real app galculator mapped" 1 "$gmap"
    fi
fi

# 7. Real desktop app: mousepad (shifted punctuation + ctrl+a shortcut)
if command -v mousepad >/dev/null 2>&1; then
    spawn mousepad
    sleep 1.2
    dk "target Mousepad" >/dev/null
    out=$(timeout 15 "$BIN" do --target-title "Mousepad" "type Hello, AETHER Moonwake!" 2>&1)
    sleep 0.3
    out2=$(timeout 15 "$BIN" do --target-title "Mousepad" "press ctrl+a" 2>&1)
    check "real app mousepad: typed shifted punctuation and ctrl+a" \
        $(has "$out" "Done" && has "$out2" "Done"; echo $?) "type=$out key=$out2"
fi

echo "=== real-app Linux e2e: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
echo "REAL_APPS_E2E: ALL CHECKS PASSED"
