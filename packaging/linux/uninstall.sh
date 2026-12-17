#!/bin/sh
# Remove an AETHER Moonwake installation made by install.sh. Only the files listed in install-manifest.txt (next to this
# script) are removed, then any directories they leave empty. User data is never touched: procedure files you saved
# with `desk proc save <path>` stay where you put them.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MANIFEST="$HERE/install-manifest.txt"
PREFIX=$(CDPATH= cd -- "$HERE/../.." && pwd) # this script lives in <prefix>/share/moonwake
[ -f "$MANIFEST" ] || { echo "uninstall.sh: no install manifest at $MANIFEST" >&2; exit 1; }

dirs=""
while IFS= read -r f; do
    case "$f" in
        /*) ;;
        *) continue ;; # never act on relative paths
    esac
    if [ -f "$f" ] || [ -L "$f" ]; then
        rm -f -- "$f"
        dirs="$dirs
$(dirname -- "$f")"
    fi
done < "$MANIFEST"

# Remove rollback snapshot created by install.sh upgrades, if any.
rm -rf -- "$HERE/.rollback"

# Remove now-empty directories below the prefix, deepest first (rmdir refuses non-empty ones).
printf '%s\n' "$dirs" | awk 'NF' | sort -u -r | while IFS= read -r d; do
    while [ -n "$d" ] && [ "$d" != / ] && [ "$d" != "$PREFIX" ] && rmdir -- "$d" 2>/dev/null; do d=$(dirname -- "$d"); done
done
echo "AETHER Moonwake removed."
