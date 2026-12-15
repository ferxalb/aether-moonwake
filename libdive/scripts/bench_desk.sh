#!/bin/sh
# Frozen-baseline vs current comparison on identical graphical workloads (Xvfb + Openbox + AT-SPI 2 + GTK3).
# Ground truth is the state file the application itself writes. No model, no network, no credentials.
#
# usage: scripts/bench_desk.sh BASELINE_BINARY [RUNS] [OUT_DIR]
#   BASELINE_BINARY  opendive built from the untouched checkout
#   RUNS             trials per workload (default 24)
#   OUT_DIR          raw per-trial TSV + summary (default evidence/desk_bench; gitignored)
set -u

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
NEW="$ROOT_DIR/zig-out/bin/opendive"
OLD="${1:?baseline binary required}"
RUNS="${2:-24}"
OUT="${3:-$ROOT_DIR/evidence/desk_bench}"
WORK="$ROOT_DIR/.zig-cache/desk_bench"
mkdir -p "$WORK" "$OUT"
cc -O2 -Wall -Wextra "$ROOT_DIR/tests/gtk_desk_app.c" -o "$WORK/gtk_desk_app" $(pkg-config --cflags --libs gtk+-3.0) || exit 1

PIDS=""
cleanup() { pkill -f "opendive serve" 2>/dev/null; pkill -f "opendive_base serve" 2>/dev/null; for p in $PIDS; do kill "$p" 2>/dev/null; done; }
trap cleanup EXIT INT TERM
spawn() { "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }

pkill -f "opendive serve" 2>/dev/null
sleep 0.5
rm -f /tmp/.X94-lock
spawn Xvfb :94 -screen 0 1280x720x24 -ac +extension XTEST +extension DAMAGE
sleep 0.7
export DISPLAY=:94 GTK_MODULES="gail:atk-bridge" NO_AT_BRIDGE=0
eval "$(dbus-launch --sh-syntax)"
PIDS="$PIDS $DBUS_SESSION_BUS_PID"
for l in /usr/libexec/at-spi-bus-launcher /usr/lib/at-spi2-core/at-spi-bus-launcher; do
    [ -x "$l" ] && { spawn "$l" --launch-immediately; break; }
done
sleep 0.5
spawn openbox
sleep 0.5

now_ns() { date +%s%N; }
state() { grep "^$1=" "$WORK/state.txt" 2>/dev/null | cut -d= -f2-; }
start_app() {
    rm -f "$WORK/state.txt"
    spawn "$WORK/gtk_desk_app" "Bench App" 40 40 "$WORK/state.txt"
    APP_PID=$!
    i=0; while [ ! -f "$WORK/state.txt" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    sleep 0.8
}
stop_app() { kill "$APP_PID" 2>/dev/null; sleep 0.3; }

NAMES="Alpha Bravo Charlie Delta Echo Foxtrot Golf Hotel"
RAW="$OUT/trials.tsv"
printf 'impl\tworkload\ttrial\twanted\tok\twrong\tlatency_us\tresp_bytes\n' > "$RAW"

# record impl workload trial wanted ok wrong t0 t1 resp
rec() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$(( ($8 - $7) / 1000 ))" "$9" >> "$RAW"; }

# ---------------------------------------------------------------------------------------------------------
# W1: unique control ("Reverse list"). Success = the list order flipped (observed by the app).
# W2: repeated control (the Open button of a named row). Success = exactly that row opened.
# ---------------------------------------------------------------------------------------------------------
run_w1() { # impl label cmd...
    impl="$1"; shift
    start_app
    t=1
    while [ $t -le "$RUNS" ]; do
        before=$(state reversed)
        t0=$(now_ns)
        out=$("$@" 2>&1)
        t1=$(now_ns)
        sleep 0.15
        after=$(state reversed)
        ok=0; [ "$before" != "$after" ] && ok=1
        rec "$impl" W1_unique_control "$t" "reverse" "$ok" 0 "$t0" "$t1" "$(printf '%s' "$out" | wc -c)"
        t=$((t + 1))
    done
    stop_app
}

run_w2() { # impl mode
    impl="$1"; mode="$2"
    start_app
    t=1
    set -- $NAMES
    while [ $t -le "$RUNS" ]; do
        idx=$(( (t - 1) % 8 + 1 ))
        eval "name=\${$idx}"
        # fresh app every full cycle so each row can be "newly opened"
        if [ "$t" -gt 1 ] && [ "$idx" -eq 1 ]; then stop_app; start_app; fi
        before=$(state opened)
        t0=$(now_ns)
        case "$mode" in
            old) out=$("$OLD" do --target-title "Bench App" "click Open" 2>&1) ;;
            new_do) out=$("$NEW" do --target-title "Bench App" "click Open" 2>&1) ;;
            desk) out=$(timeout 30 "$NEW" desk "act press button Open right of $name" 2>&1) ;;
        esac
        t1=$(now_ns)
        sleep 0.15
        after=$(state opened)
        ok=0; wrong=0
        case "$after" in *"$name,"*) case "$before" in *"$name,"*) ;; *) ok=1 ;; esac ;; esac
        # any row that appeared besides the wanted one
        newrows=$(printf '%s' "$after" | tr ',' '\n' | grep -c .)
        oldrows=$(printf '%s' "$before" | tr ',' '\n' | grep -c .)
        added=$((newrows - oldrows))
        if [ "$added" -gt 0 ] && [ "$ok" -eq 0 ]; then wrong=1; fi
        if [ "$added" -gt 1 ]; then wrong=1; fi
        rec "$impl" "W2_repeated_control" "$t" "$name" "$ok" "$wrong" "$t0" "$t1" "$(printf '%s' "$out" | wc -c)"
        t=$((t + 1))
    done
    stop_app
}

# Baseline and current binary, one-shot `do` (identical path: this isolates regressions in the shared pipeline).
run_w1 baseline "$OLD" do --target-title "Bench App" "click Reverse list"
run_w1 current_do "$NEW" do --target-title "Bench App" "click Reverse list"
run_w2 baseline old
run_w2 current_do new_do

# Persistent service path (desk resolver). Start the service once, as a user session would.
(setsid "$NEW" serve --idle 900 >/dev/null 2>&1 </dev/null &)
sleep 1
timeout 30 "$NEW" desk "target Bench App" >/dev/null 2>&1
run_w1 current_desk timeout 30 "$NEW" desk "act press button Reverse list"
timeout 30 "$NEW" desk "target Bench App" >/dev/null 2>&1
run_w2 current_desk desk

# ---------------------------------------------------------------------------------------------------------
# Resource figures for the service: resident memory and CPU over the whole run.
# ---------------------------------------------------------------------------------------------------------
SPID=$(pgrep -f "opendive serve" | head -1)
if [ -n "$SPID" ]; then
    rss_kb=$(grep VmHWM "/proc/$SPID/status" | tr -s ' ' | cut -d' ' -f2)
    ticks=$(cut -d' ' -f14,15 "/proc/$SPID/stat")
    set -- $ticks
    cpu_ms=$(( ($1 + $2) * 10 ))
    printf 'service_peak_rss_kb\t%s\nservice_cpu_ms_total\t%s\n' "$rss_kb" "$cpu_ms" > "$OUT/service.tsv"
fi
bytes_old=$(wc -c < "$OLD")
bytes_new=$(wc -c < "$NEW")
printf 'binary_bytes_baseline\t%s\nbinary_bytes_current\t%s\n' "$bytes_old" "$bytes_new" >> "$OUT/service.tsv"

# Observation payloads: a screenshot a model would receive vs the structured map text.
start_app
timeout 30 "$NEW" desk "target Bench App" >/dev/null 2>&1
map_bytes=$(timeout 30 "$NEW" desk "map" | wc -c)
find_bytes=$(timeout 30 "$NEW" desk 'find button Open right of "Golf"' | wc -c)
plan_bytes=$(timeout 30 "$NEW" desk "plan" | wc -c)
SHOT=$( ( printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"bench","version":"0"}}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"opendive_screenshot","arguments":{}}}'; sleep 3 ) | timeout 8 "$NEW" mcp 2>/dev/null | tail -1 | wc -c)
printf 'obs_bytes_map\t%s\nobs_bytes_find\t%s\nobs_bytes_plan\t%s\nobs_bytes_screenshot_base64_json\t%s\n' "$map_bytes" "$find_bytes" "$plan_bytes" "$SHOT" >> "$OUT/service.tsv"
stop_app

# ---------------------------------------------------------------------------------------------------------
# Summary (sorted latency percentiles, success and wrong-target counts).
# ---------------------------------------------------------------------------------------------------------
{
    echo "host_class: Linux x86_64 container, Xvfb + Openbox + AT-SPI 2 + GTK3, ReleaseSafe, Zig $(zig version), runs/workload=$RUNS"
    for impl in baseline current_do current_desk; do
        for wl in W1_unique_control W2_repeated_control; do
            rows=$(awk -F'\t' -v i="$impl" -v w="$wl" '$1==i && $2==w' "$RAW")
            n=$(printf '%s\n' "$rows" | grep -c .)
            ok=$(printf '%s\n' "$rows" | awk -F'\t' '{s+=$5} END{print s+0}')
            wr=$(printf '%s\n' "$rows" | awk -F'\t' '{s+=$6} END{print s+0}')
            sorted=$(printf '%s\n' "$rows" | cut -f7 | sort -n)
            p50=$(printf '%s\n' "$sorted" | awk -v n="$n" 'NR==int((n+1)*0.50+0.5)' )
            p95=$(printf '%s\n' "$sorted" | awk -v n="$n" 'NR==int(n*0.95+0.5)')
            mx=$(printf '%s\n' "$sorted" | tail -1)
            printf '%-13s %-22s n=%-3s success=%-3s wrong_target=%-3s latency_us p50=%s p95=%s max=%s\n' "$impl" "$wl" "$n" "$ok" "$wr" "$p50" "$p95" "$mx"
        done
    done
    cat "$OUT/service.tsv"
} | tee "$OUT/summary.txt"
