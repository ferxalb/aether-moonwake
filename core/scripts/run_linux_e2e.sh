#!/bin/sh
# Reproducible live Linux Xvfb + Openbox + AT-SPI 2 + GTK3 integration test suite for AETHER Moonwake.
# Exercises the production `moonwake` binary against real graphical applications with concurrent
# simulated human input, comparing background-first execution against legacy takeover.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN="$ROOT_DIR/zig-out/bin/moonwake"
WORK="$ROOT_DIR/.zig-cache/e2e"
mkdir -p "$WORK"

if [ ! -x "$BIN" ]; then
    echo "error: $BIN not found; run 'zig build -Doptimize=ReleaseSafe' in core/ first" >&2
    exit 1
fi

# Compile the real GTK3 test application
cc -O2 -Wall -Wextra "$ROOT_DIR/tests/gtk_test_app.c" -o "$WORK/gtk_test_app" $(pkg-config --cflags --libs gtk+-3.0)

DISP=":98"
XVFB_PID=""
WM_PID=""
APP_A_PID=""
APP_B_PID=""
HUMAN_PID=""
DBUS_PID=""

cleanup() {
    for p in "$HUMAN_PID" "$APP_A_PID" "$APP_B_PID" "$WM_PID" "$XVFB_PID" "$DBUS_PID"; do
        if [ -n "$p" ]; then
            kill "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$WORK/state_a.txt" "$WORK/state_b.txt" "$WORK/human.stop"
}
trap cleanup EXIT INT TERM

# Start isolated Xvfb display
Xvfb "$DISP" -screen 0 1280x720x24 -ac +extension XTEST +extension DAMAGE +extension SHAPE >/dev/null 2>&1 &
XVFB_PID=$!
sleep 0.6

export DISPLAY="$DISP"
export GTK_MODULES="gail:atk-bridge"
export NO_AT_BRIDGE=0

# Start isolated D-Bus session + AT-SPI 2 registry
eval "$(dbus-launch --sh-syntax)"
DBUS_PID="${DBUS_SESSION_BUS_PID:-}"
if [ -x /usr/libexec/at-spi-bus-launcher ]; then
    /usr/libexec/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
elif [ -x /usr/lib/at-spi2-core/at-spi-bus-launcher ]; then
    /usr/lib/at-spi2-core/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
fi
sleep 0.4

openbox >/dev/null 2>&1 &
WM_PID=$!
sleep 0.5

STATE_A="$WORK/state_a.txt"
STATE_B="$WORK/state_b.txt"
rm -f "$STATE_A" "$STATE_B"

# Launch two independent real GTK3 applications
"$WORK/gtk_test_app" "Agent Target" 40 40 "$STATE_A" >/dev/null 2>&1 &
APP_A_PID=$!
"$WORK/gtk_test_app" "Human Workspace" 560 40 "$STATE_B" >/dev/null 2>&1 &
APP_B_PID=$!
sleep 1.2

WIN_A=$(xdotool search --name "Agent Target" | head -n 1)
WIN_B=$(xdotool search --name "Human Workspace" | head -n 1)
if [ -z "$WIN_A" ] || [ -z "$WIN_B" ]; then
    echo "FAIL: could not locate GTK3 test windows (WIN_A='$WIN_A', WIN_B='$WIN_B')" >&2
    exit 1
fi

# Focus App B (Human Workspace) and place physical pointer inside App B
xdotool windowactivate --sync "$WIN_B"
xdotool mousemove --sync 720 180
sleep 0.2

ACTIVE_BEFORE=$(xdotool getactivewindow)
eval "$(xdotool getmouselocation --shell)"
PX_BEFORE=$X
PY_BEFORE=$Y

echo "=== AETHER Moonwake Live Linux X11 + AT-SPI2 Integration Suite ==="
echo "display=1280x720 win_a=$WIN_A win_b=$WIN_B active_before=$ACTIVE_BEFORE ptr_before=${PX_BEFORE},${PY_BEFORE}"

# ------------------------------------------------------------------------------
# Test 1: Background-first execution while human continuously operates App B
# ------------------------------------------------------------------------------
rm -f "$WORK/human.stop"
(
    i=0
    while [ ! -f "$WORK/human.stop" ] && [ "$i" -lt 40 ]; do
        hx=$((700 + (i % 5) * 15))
        hy=$((180 + (i % 3) * 10))
        xdotool mousemove "$hx" "$hy" 2>/dev/null || true
        if [ $((i % 4)) -eq 0 ]; then
            xdotool key --window "$WIN_B" a 2>/dev/null || true
        fi
        sleep 0.05
        i=$((i + 1))
    done
) &
HUMAN_PID=$!

BG_OK=0
BG_FALSE_TAKEOVER=0
BG_FOCUS_STOLEN=0
BG_PTR_DISPLACED=0
T_START=$(date +%s%N)

for iter in 1 2 3 4 5; do
    OUT=$("$BIN" do --target-title "Agent Target" "click Increment" 2>&1 || true)
    if echo "$OUT" | grep -qi "took over"; then
        BG_FALSE_TAKEOVER=$((BG_FALSE_TAKEOVER + 1))
    fi
    CUR_ACTIVE=$(xdotool getactivewindow 2>/dev/null || echo 0)
    if [ "$CUR_ACTIVE" != "$WIN_B" ]; then
        BG_FOCUS_STOLEN=$((BG_FOCUS_STOLEN + 1))
    fi
    eval "$(xdotool getmouselocation --shell)"
    # Human pointer must remain inside App B's x-region (>= 560), never warped into App A (40..460)
    if [ "$X" -lt 500 ]; then
        BG_PTR_DISPLACED=$((BG_PTR_DISPLACED + 1))
    fi
done

T_END=$(date +%s%N)
touch "$WORK/human.stop"
wait "$HUMAN_PID" 2>/dev/null || true
HUMAN_PID=""

COUNT_A=$(grep '^count=' "$STATE_A" | cut -d= -f2)
BG_AVG_MS=$(( (T_END - T_START) / 5000000 ))
echo "TEST1_BG_FIRST: count_a=$COUNT_A/5 false_takeovers=$BG_FALSE_TAKEOVER focus_stolen=$BG_FOCUS_STOLEN ptr_displaced=$BG_PTR_DISPLACED avg_ms=$BG_AVG_MS"

# ------------------------------------------------------------------------------
# Test 2: A/B Comparison against --legacy-takeover on the exact same workload
# ------------------------------------------------------------------------------
rm -f "$WORK/human.stop"
(
    i=0
    while [ ! -f "$WORK/human.stop" ] && [ "$i" -lt 40 ]; do
        hx=$((700 + (i % 5) * 15))
        hy=$((180 + (i % 3) * 10))
        xdotool mousemove "$hx" "$hy" 2>/dev/null || true
        sleep 0.04
        i=$((i + 1))
    done
) &
HUMAN_PID=$!

LEG_FALSE_TAKEOVER=0
for iter in 1 2 3 4 5; do
    OUT=$("$BIN" do --legacy-takeover --target-title "Agent Target" "click Increment" 2>&1 || true)
    if echo "$OUT" | grep -qi "took over"; then
        LEG_FALSE_TAKEOVER=$((LEG_FALSE_TAKEOVER + 1))
    fi
done

touch "$WORK/human.stop"
wait "$HUMAN_PID" 2>/dev/null || true
HUMAN_PID=""
COUNT_A_AFTER_LEG=$(grep '^count=' "$STATE_A" | cut -d= -f2)
echo "TEST2_LEGACY_AB: legacy_false_takeovers=$LEG_FALSE_TAKEOVER/5 count_a_after=$COUNT_A_AFTER_LEG"

# ------------------------------------------------------------------------------
# Test 3: Contradictory / Disabled AX element conservative rejection
# ------------------------------------------------------------------------------
DIS_OUT=$("$BIN" do --target-title "Agent Target" "click Disabled Action" 2>&1 || true)
DIS_REJECTED=0
if echo "$DIS_OUT" | grep -qi "contradiction\|Not executed"; then
    DIS_REJECTED=1
fi
echo "TEST3_DISABLED_AX: rejected=$DIS_REJECTED output=\"$(echo "$DIS_OUT" | tr '\n' ' ')\""

# ------------------------------------------------------------------------------
# Test 4: Visual Cursor Overlay enabled + background execution (focus & pointer preserved)
# ------------------------------------------------------------------------------
COUNT_BEFORE_OV=$(grep '^count=' "$STATE_A" | cut -d= -f2)
OV_OUT=$(MOONWAKE_CURSOR_OVERLAY=1 "$BIN" do --target-title "Agent Target" "click Increment" 2>&1 || true)
COUNT_AFTER_OV=$(grep '^count=' "$STATE_A" | cut -d= -f2)
CUR_ACTIVE_OV=$(xdotool getactivewindow 2>/dev/null || echo 0)
echo "TEST4_OVERLAY_BG: count_delta=$((COUNT_AFTER_OV - COUNT_BEFORE_OV)) active_preserved=$( [ "$CUR_ACTIVE_OV" = "$WIN_B" ] && echo 1 || echo 0 )"

# ------------------------------------------------------------------------------
# Test 5: Consequential action ("Submit") requires explicit confirmation (policy gate)
# ------------------------------------------------------------------------------
SUB_OUT=$("$BIN" do --confirm deny --target-title "Agent Target" "click Submit" 2>&1 || true)
SUBMITS_A=$(grep '^submits=' "$STATE_A" | cut -d= -f2)
SUB_DENIED=0
if echo "$SUB_OUT" | grep -qi "declined"; then
    SUB_DENIED=1
fi
echo "TEST5_POLICY_GATE: submits_a=$SUBMITS_A denied=$SUB_DENIED"

# ------------------------------------------------------------------------------
# Assertions
# ------------------------------------------------------------------------------
FAIL=0
[ "$COUNT_A" -eq 5 ] || { echo "FAIL: expected count_a=5 in background-first mode, got $COUNT_A" >&2; FAIL=1; }
[ "$BG_FALSE_TAKEOVER" -eq 0 ] || { echo "FAIL: expected 0 false takeovers in background-first mode, got $BG_FALSE_TAKEOVER" >&2; FAIL=1; }
[ "$BG_FOCUS_STOLEN" -eq 0 ] || { echo "FAIL: expected 0 focus thefts, got $BG_FOCUS_STOLEN" >&2; FAIL=1; }
[ "$BG_PTR_DISPLACED" -eq 0 ] || { echo "FAIL: expected 0 physical pointer displacements, got $BG_PTR_DISPLACED" >&2; FAIL=1; }
[ "$DIS_REJECTED" -eq 1 ] || { echo "FAIL: expected disabled AX element to be conservatively rejected" >&2; FAIL=1; }
[ "$((COUNT_AFTER_OV - COUNT_BEFORE_OV))" -eq 1 ] || { echo "FAIL: expected overlay background press to increment count" >&2; FAIL=1; }
[ "$CUR_ACTIVE_OV" = "$WIN_B" ] || { echo "FAIL: focus was stolen during overlay background press" >&2; FAIL=1; }
[ "$SUBMITS_A" -eq 0 ] && [ "$SUB_DENIED" -eq 1 ] || { echo "FAIL: expected consequential Submit action to be denied under --confirm deny" >&2; FAIL=1; }

if [ "$FAIL" -eq 0 ]; then
    echo "LINUX_E2E: ALL CHECKS PASSED"
fi
exit "$FAIL"
