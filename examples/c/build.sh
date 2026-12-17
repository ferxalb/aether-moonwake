#!/bin/sh
# Build the C SDK example against an installed AETHER Moonwake (install.sh puts moonwake.pc in <prefix>/lib/pkgconfig).
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT="${1:-./desk_query}"
if ! pkg-config --exists moonwake 2>/dev/null; then
    for p in "${HOME:-}/.local/lib/pkgconfig" /usr/local/lib/pkgconfig; do
        [ -f "$p/moonwake.pc" ] && PKG_CONFIG_PATH="$p${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" && export PKG_CONFIG_PATH && break
    done
fi
# The static library needs the X11, XTest, XDamage, XComposite, AT-SPI 2, GLib, D-Bus and zlib development packages:
#   sudo apt-get install build-essential pkg-config libx11-dev libxtst-dev libxdamage-dev libxcomposite-dev \
#        libatspi2.0-dev zlib1g-dev
cc -std=c11 -Wall -Wextra -O2 "$HERE/desk_query.c" -o "$OUT" $(pkg-config --cflags --libs moonwake)
echo "built $OUT"
