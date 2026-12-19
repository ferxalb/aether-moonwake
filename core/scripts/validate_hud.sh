#!/bin/sh
# Drives the macOS floating bar through scripted interactions in the Debug-only preview (synthetic state, no key,
# network or permissions) and checks the shown mode after each. Real controls are clicked and real key events are
# posted to the bar's window. Run on macOS with Zig 0.17.1: sh scripts/validate_hud.sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT_DIR"
zig build >/dev/null
BIN="$ROOT_DIR/zig-out/bin/moonwake"
fail=0

# scenario <name> <scene> <script>: the script must print SCRIPT PASSED within 20 seconds.
scenario() {
    out=$(mktemp)
    MOONWAKE_INPUT=typed MOONWAKE_HUD_PREVIEW="$2" MOONWAKE_HUD_SCRIPT="$3" "$BIN" app >"$out" 2>&1 &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 80 ]; do sleep 0.25; i=$((i + 1)); done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if grep -q "SCRIPT PASSED" "$out" && ! grep -q "^FAIL" "$out"; then
        echo "ok   $1"
    else
        echo "FAIL $1"; sed 's/^/     /' "$out"; fail=1
    fi
    rm -f "$out"
}

scenario "Return never approves a confirmation (it denies)" confirm "wait:6,expect:confirm,key:return,wait:2,expect:stopped"
scenario "Allow answers once; a second click changes nothing" confirm "wait:6,click:allow,wait:2,expect:completed,click:allow,wait:2,expect:completed"
scenario "Deny stops the prompt" confirm "wait:6,click:deny,wait:2,expect:stopped"
scenario "Esc stops a confirmation instead of approving" confirm "wait:6,key:esc,wait:2,expect:stopping,wait:20,expect:stopped"
scenario "Stop cancels; a duplicate Stop while stopping is ignored" working "wait:6,click:stop,wait:2,expect:stopping,click:stop,click:stop,wait:20,expect:stopped"
scenario "Pause and resume round trip" working "wait:6,click:pause,wait:2,expect:paused,click:pause,wait:2,expect:working"
scenario "Stop from paused" paused "wait:6,expect:paused,click:stop,wait:20,expect:stopped"
scenario "Esc stops a running task" working "wait:6,key:esc,wait:2,expect:stopping"
scenario "Rapid pause and resume does not wedge the bar" working "wait:6,repeat:40:pause,wait:4,click:stop,wait:20,expect:stopped"
scenario "Dismiss returns a result to idle" completed "wait:6,expect:completed,click:dismiss,wait:2,expect:idle"
scenario "Edit reopens the failed request; Return sends it as a new task" failed "wait:6,expect:failed,click:action,wait:2,field:,type:retry the move,key:return,wait:3,expect:working"
scenario "Hide and reopen keep the bar idle" idle "wait:6,expect:idle,hide,wait:6,show,wait:4,expect:idle"
scenario "Disclosure toggles without changing the task" working "wait:6,click:disclosure,wait:3,expect:working,click:disclosure,wait:3,expect:working"
scenario "A described action is allowed once, by its own label" confirm-press "wait:6,expect:confirm,click:allow,wait:2,expect:completed,click:allow,wait:2,expect:completed"
scenario "A described action is denied with Deny" confirm-type "wait:6,expect:confirm,click:deny,wait:2,expect:stopped"
scenario "The activity timeline opens and closes while the task keeps working" activity-full "wait:6,expect:working,click:disclosure,wait:3,expect:working,click:disclosure,wait:3,expect:working"
scenario "A typed correction is sent with Return" working "wait:6,click:disclosure,wait:3,type:use the other folder,key:return,wait:3,expect:working"

[ "$fail" -eq 0 ] && echo "HUD_VALIDATION: COMPLETE" || { echo "HUD_VALIDATION: FAILED"; exit 1; }
