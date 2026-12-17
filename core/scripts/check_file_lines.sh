#!/bin/sh
# Enforces the 450-line limit on Zig and C sources as a ratchet.
# Files listed in file_lines_allowlist.txt ("<max lines> <repo-relative path>") predate the limit: each may shrink
# but never grow. Every other source file must stay at or below the limit.
# Usage: sh scripts/check_file_lines.sh        (exit 0 ok, 1 violation)
set -eu

LIMIT=450
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ALLOW="$SCRIPT_DIR/file_lines_allowlist.txt"
ROOT_DIR=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)
cd "$ROOT_DIR"

allowed() { # prints the ceiling for $1
    a=$(awk -v p="$1" '$2 == p { print $1; exit }' "$ALLOW")
    if [ -n "$a" ]; then echo "$a"; else echo "$LIMIT"; fi
}

fail=0
files=$(git ls-files -co --exclude-standard -- '*.zig' '*.c' '*.h')
for f in $files; do
    [ -f "$f" ] || continue
    n=$(wc -l < "$f" | tr -d ' ')
    max=$(allowed "$f")
    if [ "$n" -gt "$max" ]; then
        if [ "$max" -eq "$LIMIT" ]; then
            echo "FAIL $f: $n lines (limit $LIMIT): split it into cohesive modules"
        else
            echo "FAIL $f: $n lines (ceiling $max): pre-limit files may shrink, never grow"
        fi
        fail=1
    elif [ "$max" -gt "$LIMIT" ] && [ "$n" -lt "$max" ]; then
        if [ "$n" -le "$LIMIT" ]; then
            echo "note $f: now $n lines: remove it from $(basename "$ALLOW")"
        else
            echo "note $f: now $n lines: lower its ceiling in $(basename "$ALLOW")"
        fi
    fi
done

# Every allowlist entry must name an existing file, so the list cannot hide renamed or deleted files.
while read -r max path; do
    case "$max" in ''|'#'*) continue ;; esac
    if [ ! -f "$path" ]; then
        echo "FAIL $(basename "$ALLOW"): $path does not exist"
        fail=1
    fi
done < "$ALLOW"

if [ "$fail" -ne 0 ]; then exit 1; fi
echo "file lines: ok (limit $LIMIT)"
