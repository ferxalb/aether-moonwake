#!/bin/sh
# Remove an AETHER Moonwake installation made by install.sh. Only the files listed in install-manifest.txt (next to this
# script) and, on macOS, the Moonwake.app bundle are removed, then any directories they leave empty. User data is never
# touched: procedure files you saved with `desk proc save <path>` stay where you put them.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MANIFEST="$HERE/install-manifest.txt"
PREFIX=$(CDPATH= cd -- "$HERE/../.." && pwd) # this script lives in <prefix>/share/moonwake
[ -f "$MANIFEST" ] || { echo "uninstall.sh: no install manifest at $MANIFEST" >&2; exit 1; }

dirs=""
# macOS: remove Moonwake.app whole, wherever install.sh put it (~/Applications by default): the bundle install-meta.env
# records and the one bin/moonwake links to. They differ only if an upgrade stopped while moving the bundle.
recorded=$(sed -n 's/^APP_DIR=//p' "$HERE/install-meta.env" 2>/dev/null | head -n 1)
linked=$(readlink "$PREFIX/bin/moonwake" 2>/dev/null || true)
case "$linked" in /*/Moonwake.app/Contents/MacOS/moonwake) linked=${linked%/Contents/MacOS/moonwake} ;; *) linked="" ;; esac
for app in "$recorded" "$linked"; do
    case "$app" in /*/Moonwake.app) rm -rf -- "$app" ;; *) continue ;; esac
    case "$app" in "$PREFIX"/*) dirs="$dirs
$(dirname -- "$app")" ;; esac
done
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
