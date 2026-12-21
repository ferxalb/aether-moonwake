#!/bin/sh
# Live desktop-map integration suite: real GTK3 applications under Xvfb + Openbox + AT-SPI 2 + D-Bus.
# Results are verified from state files the applications write themselves, never from the engine's own output.
# Usage: scripts/run_desk_e2e.sh [--keep-evidence DIR]
set -u

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN="$ROOT_DIR/zig-out/bin/moonwake"
WORK="$ROOT_DIR/.zig-cache/desk_e2e"
EVID=""
[ "${1:-}" = "--keep-evidence" ] && EVID="${2:-}"
mkdir -p "$WORK"; : > "$WORK/last.log"
[ -x "$BIN" ] || { echo "error: build first: zig build -Doptimize=ReleaseSafe" >&2; exit 1; }
cc -O2 -Wall -Wextra "$ROOT_DIR/tests/gtk_desk_app.c" -o "$WORK/gtk_desk_app" $(pkg-config --cflags --libs gtk+-3.0) || exit 1

DISP=":96"
PIDS=""
cleanup() {
    pkill -f "moonwake serve" 2>/dev/null || true
    for p in $PIDS; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

spawn() { "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }

pkill -f "moonwake serve" 2>/dev/null || true
spawn Xvfb "$DISP" -screen 0 1280x720x24 -ac +extension XTEST +extension DAMAGE
sleep 0.7
export DISPLAY="$DISP" GTK_MODULES="gail:atk-bridge" NO_AT_BRIDGE=0
eval "$(dbus-launch --sh-syntax)"
PIDS="$PIDS $DBUS_SESSION_BUS_PID"
for l in /usr/libexec/at-spi-bus-launcher /usr/lib/at-spi2-core/at-spi-bus-launcher; do
    [ -x "$l" ] && { spawn "$l" --launch-immediately; break; }
done
sleep 0.5
spawn openbox
sleep 0.5

PASS=0
FAIL=0
check() { # name, condition-exit-status
    if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  $1"; else FAIL=$((FAIL + 1)); echo "FAIL  $1"; tail -n 6 "$WORK/last.log" | cut -c1-160 | sed "s/^/        /"; fi
}
dk() { o=$(timeout 60 "$BIN" desk "$@" 2>&1); printf "%s\n" "> $*" "$o" >> "$WORK/last.log"; printf "%s\n" "$o"; }
state() { grep "^$1=" "$WORK/state.txt" 2>/dev/null | cut -d= -f2-; }
has() { printf '%s' "$1" | grep -q -- "$2"; }
now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

start_app() { # title x y [env...]
    t="$1"; x="$2"; y="$3"
    rm -f "$WORK/state.txt"
    spawn "$WORK/gtk_desk_app" "$t" "$x" "$y" "$WORK/state.txt"
    APP_PID=$!
    i=0; while [ ! -f "$WORK/state.txt" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    sleep 0.6
    dk "target $t" >/dev/null
}
stop_app() { kill "$APP_PID" 2>/dev/null || true; sleep 0.3; }

echo "=== desk e2e: $(date +%Y-%m-%d) ==="
start_app "Desk A" 40 40
dk "windows" >/dev/null

# 1. Repeated controls: the same label resolves by spatial relation, never by guessing.
out=$(dk "resolve button Open")
check "repeated controls are reported ambiguous, not guessed" $(has "$out" "status=ambiguous"; echo $?)
out=$(dk 'act press button Open right of Delta')
check "relative query presses the right row" $(has "$out" "Done"; echo $?)
check "app state: exactly Delta opened" $([ "$(state opened)" = "Delta," ]; echo $?)

# 2. Consequential controls are declined by the engine even when the desk resolved them.
out=$(dk 'act press button Delete right of Charlie')
check "consequential target is not executed without a human" $(has "$out" "Not executed"; echo $?)
check "app state: nothing deleted" $([ -z "$(state deleted)" ]; echo $?)

# 3. Misleading accessibility data: two controls claim the name "Save".
out=$(dk 'act press button Save')
check "duplicate accessible names refuse to act" $(has "$out" "ambiguous"; echo $?)
check "app state: neither Save nor Help fired" $([ "$(state saves)" = "0" ] && [ "$(state help_clicks)" = "0" ]; echo $?)

# 4. Stale reference after the window moved.
ref=$(dk 'resolve button Open right of Echo' | sed -n 's/.*ref=\(e[0-9a-f]*\).*/\1/p' | head -1)
xdotool search --name "Desk A" | head -1 | xargs -I{} xdotool windowmove {} 300 120
sleep 0.5
out=$(dk "act press $ref")
check "snapshot-bound ref is rejected after the window moved" $(has "$out" "stale ref"; echo $?)
check "app state: Echo was not opened by a stale ref" $([ "$(state opened)" = "Delta," ]; echo $?)
out=$(dk 'act press button Open right of Echo')
check "fresh resolution works at the new position" $(has "$out" "Done"; echo $?)
check "app state: Echo opened" $([ "$(state opened)" = "Delta,Echo," ]; echo $?)
stop_app

# 5. Executable memory: learn on one layout, replay after the list was reordered.
start_app "Desk B" 40 40
dk "proc record open_golf" >/dev/null
dk 'act press button Open right of Golf' >/dev/null
out=$(dk "proc stop")
check "procedure learned from a verified step" $(has "$out" "learned open_golf with 1"; echo $?)
dk 'act press button Reverse list' >/dev/null
check "app state: list reversed" $([ "$(state reversed)" = "1" ]; echo $?)
# Wait for the new AT-SPI layout without replaying a side effect.
i=0
while [ "$i" -lt 10 ]; do
    out=$(dk "resolve button Open right of Golf")
    has "$out" "ref=e[0-9a-f]" && break
    i=$((i + 1))
    sleep 0.1
done
check "Golf resolves after reorder" $(has "$out" "ref=e[0-9a-f]"; echo $?)
out=$(dk "proc run open_golf")
check "procedure replays on the reordered layout" $(has "$out" "ok steps=1"; echo $?)
check "app state: Golf opened, nothing else" $([ "$(state opened)" = "Golf," ] && [ "$(state last)" = "open:Golf" ]; echo $?)

# 6. Parameterized text: the example value is never stored.
dk "proc record fill" >/dev/null
dk 'act set textfield Name = {name}=alice' >/dev/null
out=$(dk "proc stop")
check "parameterized procedure learned" $(has "$out" "learned fill"; echo $?)
check "app state: example text typed once" $([ "$(state entry)" = "alice" ]; echo $?)
out=$(dk "proc run fill")
check "missing parameter is refused" $(has "$out" "failed\|refused"; echo $?)
out=$(dk "proc run fill name=bob")
check "procedure replays with a new value" $(has "$out" "ok steps=1"; echo $?)
check "app state: new text present" $([ "$(state entry)" = "bob" ]; echo $?)
# 6b. Semantic verification end to end, judged by the application's own state file.
out=$(dk "proc run fill name=bob")
check "a value already shown before the replay is unverified, never ok" $(has "$out" "unverified: preexisting_state"; echo $?) "$out"
check "app state: text still bob" $([ "$(state entry)" = "bob" ]; echo $?)
long=$(printf 'q%.0s' $(seq 1 110))
out=$(dk "proc run fill name=$long")
check "a value too long to be observed in full is unverified, not ok" $(has "$out" "unverified: value_truncated"; echo $?) "$out"
check "app state: the action itself ran with the full text" $([ "$(state entry)" = "$long" ]; echo $?)
out=$(dk "proc list")
check "unverified runs are counted apart and do not invalidate the procedure" $(has "$out" "state=valid" && has "$out" "unverified=2"; echo $?) "$out"
out=$(dk "proc run fill name=carol")
check "the procedure still replays and verifies after unverified runs" $(has "$out" "ok steps=1"; echo $?) "$out"
check "app state: carol" $([ "$(state entry)" = "carol" ]; echo $?)
dk "proc save $WORK/procs.txt" >/dev/null
check "saved procedures never contain typed values" $(! grep -q "alice\|bob" "$WORK/procs.txt"; echo $?)

# 7. Secure fields are never filled by desk-resolved steps nor recorded.
out=$(dk 'act set Password = hunter2')
check "secure field refuses" $(has "$out" "secure"; echo $?)

# 7b. Multi-line text editing through accessibility, verified from the application's own state.
start_app "Desk E" 40 40
out=$(dk 'act set textfield Notes = hello world')
# The new window may still be settling: the engine then refuses before acting and asks to resolve again. Follow that
# once, only for that refusal and only while the application confirms that nothing was typed.
if has "$out" "target changed before the action ran" && [ -z "$(state text)" ]; then
    out=$(dk 'act set textfield Notes = hello world')
fi
check "text area filled through accessibility" $(has "$out" "Done"; echo $?)
check "app state: notes text equals what was typed" $([ "$(state text)" = "hello world" ]; echo $?)
stop_app

# 8. False-positive reuse: an imported procedure is untrusted; a different app is incompatible.
dk "proc drop open_golf" >/dev/null
printf 'moonwake-procedures 1\n' > "$WORK/empty.txt"
out=$(dk "proc load $WORK/procs.txt")
check "imported procedures are untrusted" $(has "$out" "untrusted"; echo $?)
out=$(dk "proc run fill name=eve")
check "imported procedure is refused until verified" $(has "$out" "refused"; echo $?)
stop_app

# 9. Theme change: semantic identity survives a different look.
start_app "Desk C" 40 40
dk "proc record open_bravo" >/dev/null
dk 'act press button Open right of Bravo' >/dev/null
dk "proc stop" >/dev/null
stop_app
GTK_THEME=Adwaita:dark; export GTK_THEME
start_app "Desk D" 40 40
unset GTK_THEME
out=$(dk "proc run open_bravo")
check "procedure replays under a different theme" $(has "$out" "ok steps=1"; echo $?)
check "app state: Bravo opened under the new theme" $([ "$(state opened)" = "Bravo," ]; echo $?)

# 10. Concurrent human activity: the pointer and focus stay with the human during an AX action.
xdotool mousemove 900 500
before=$(xdotool getmouselocation --shell | tr '\n' ' ')
dk 'act press button Open right of Hotel' >/dev/null
after=$(xdotool getmouselocation --shell | tr '\n' ' ')
check "pointer undisturbed by a background press" $([ "$before" = "$after" ]; echo $?)
check "app state: Hotel opened" $(has "$(state opened)" "Hotel,"; echo $?)
stop_app

# 11. Browser navigation (skipped when no Chromium is installed).
CHROMIUM=${CHROMIUM:-/opt/pw-browsers/chromium}
if [ -x "$CHROMIUM" ]; then
    dbus-send --session --dest=org.a11y.Bus --print-reply /org/a11y/bus org.freedesktop.DBus.Properties.Set string:org.a11y.Status string:IsEnabled variant:boolean:true >/dev/null 2>&1
    "$CHROMIUM" --no-sandbox --disable-dev-shm-usage --ozone-platform=x11 \
        --force-renderer-accessibility --user-data-dir="$WORK/profile" \
        --no-first-run --no-default-browser-check --disable-search-engine-choice-screen \
        --disable-gpu --disable-background-networking \
        --window-position=40,40 --window-size=900,500 \
        "file://$ROOT_DIR/tests/web/page.html" >"$WORK/chrome.log" 2>&1 &
    BR_PID=$!
    PIDS="$PIDS $BR_PID"
    W=""
    i=0
    while [ "$i" -lt 40 ]; do
        W=$(xdotool search --name "Page One" 2>/dev/null | head -1 || true)
        [ -n "$W" ] && break
        sleep 0.5
        i=$((i + 1))
    done
    if [ -z "$W" ]; then
        echo "warn: browser window 'Page One' did not appear within 20s; chrome.log:" >&2
        tail -n 20 "$WORK/chrome.log" >&2 || true
    else
        sleep 2
    fi
    dk "target Google Chrome" >/dev/null
    out=$(dk 'act press link Go to second')
    sleep 1.5
    check "browser: link navigation executed" $(has "$out" "Done"; echo $?)
    check "browser: page changed (title read from the window manager)" $([ -n "$W" ] && xdotool getwindowname "$W" | grep -q "Page Two"; echo $?)
    dk 'act press link Back' >/dev/null
    sleep 1.5
    check "browser: back navigation" $([ -n "$W" ] && xdotool getwindowname "$W" | grep -q "Page One"; echo $?)
    dk 'act press button Increase' >/dev/null
    sleep 0.8
    check "browser: button handler ran" $([ -n "$W" ] && xdotool getwindowname "$W" | grep -q "Clicked 1"; echo $?)
    kill "$BR_PID" 2>/dev/null || true
else
    echo "SKIP  browser workflow (no Chromium at $CHROMIUM)"
fi

echo "=== desk e2e: $PASS passed, $FAIL failed ==="
[ -n "$EVID" ] && { mkdir -p "$EVID"; cp "$WORK/procs.txt" "$EVID/" 2>/dev/null; }
[ "$FAIL" -eq 0 ] && echo "DESK_E2E: ALL CHECKS PASSED"
[ "$FAIL" -eq 0 ]
