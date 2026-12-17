#!/bin/sh
# Requires every Zig source file in the repository (tracked or new, not ignored) to be formatted by the pinned
# `zig fmt`. Unformatted code is never committed, pushed or released: the pre-commit hook, CI, the release
# workflow and both validate scripts run this check.
# Usage: sh scripts/check_fmt.sh [--staged]   (exit 0 ok, 1 unformatted files, 2 setup error)
#   --staged   check only the Zig files staged for commit, as the index holds them (used by the pre-commit hook)
set -eu

ZIG_VERSION=0.17.1
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)
cd "$ROOT_DIR"

zv=$(zig version 2>/dev/null || true)
[ "$zv" = "$ZIG_VERSION" ] || { echo "check_fmt: need Zig $ZIG_VERSION (found '${zv:-none}')" >&2; exit 2; }

if [ "${1:-}" = "--staged" ]; then
    # Format-check the staged blobs, not the working tree, so a partially staged file is judged as committed.
    fail=0
    checked=0
    for f in $(git diff --cached --name-only --diff-filter=ACMR -- '*.zig'); do
        checked=$((checked + 1))
        if ! git show ":$f" | zig fmt --stdin --check >/dev/null 2>&1; then
            echo "not formatted: $f"
            fail=1
        fi
    done
    if [ "$fail" -ne 0 ]; then
        echo "check_fmt: run 'zig fmt' on the files above and stage them again" >&2
        exit 1
    fi
    echo "zig fmt: ok ($checked staged files)"
    exit 0
fi

list=$(git ls-files -co --exclude-standard -- '*.zig')
[ -n "$list" ] || { echo "zig fmt: ok (0 files)"; exit 0; }
# shellcheck disable=SC2086 # file names in this repository contain no whitespace
if ! bad=$(zig fmt --check $list); then
    printf 'not formatted: %s\n' $bad
    echo "check_fmt: run 'zig fmt' on the files above" >&2
    exit 1
fi
echo "zig fmt: ok ($(printf '%s\n' "$list" | wc -l | tr -d ' ') files)"
