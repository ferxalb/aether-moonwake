#!/bin/sh
# Enforces the 450-line limit on every Zig and C source file in the repository (tracked or new, not ignored).
# Usage: sh scripts/check_file_lines.sh        (exit 0 ok, 1 violation)
set -eu

LIMIT=450
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)
cd "$ROOT_DIR"

fail=0
checked=0
for f in $(git ls-files -co --exclude-standard -- '*.zig' '*.c' '*.h'); do
    [ -f "$f" ] || continue
    checked=$((checked + 1))
    n=$(wc -l < "$f" | tr -d ' ')
    if [ "$n" -gt "$LIMIT" ]; then
        echo "FAIL $f: $n lines (limit $LIMIT): split it into cohesive modules"
        fail=1
    fi
done

if [ "$fail" -ne 0 ]; then exit 1; fi
echo "file lines: ok ($checked files, limit $LIMIT)"
