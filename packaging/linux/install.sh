#!/bin/sh
# Install OpenDive from an extracted release archive.
#
#   ./install.sh                     install into ~/.local (no root needed)
#   ./install.sh --prefix /usr/local install system-wide (run with sudo)
#
# Every installed path is recorded in <prefix>/share/opendive/install-manifest.txt; uninstall with
# <prefix>/share/opendive/uninstall.sh. Nothing outside <prefix> is touched.
set -eu

PREFIX="${HOME:-}/.local"
while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) [ $# -ge 2 ] || { echo "install.sh: --prefix needs a directory" >&2; exit 2; }; PREFIX="$2"; shift 2 ;;
        --prefix=*) PREFIX="${1#--prefix=}"; shift ;;
        -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "install.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done
case "$PREFIX" in
    /*) ;;
    *) echo "install.sh: prefix must be an absolute path (got '$PREFIX')" >&2; exit 2 ;;
esac

SRC=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
[ -x "$SRC/bin/opendive" ] || { echo "install.sh: run me from the extracted archive (bin/opendive not found)" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || { echo "install.sh: this archive is for Linux x86_64" >&2; exit 1; }

MANIFEST_DIR="$PREFIX/share/opendive"
MANIFEST="$MANIFEST_DIR/install-manifest.txt"
mkdir -p "$PREFIX/bin" "$PREFIX/lib/pkgconfig" "$PREFIX/include" "$PREFIX/share/doc/opendive" "$MANIFEST_DIR"
TMP_MANIFEST="$MANIFEST.tmp.$$"
: > "$TMP_MANIFEST"

put() { # put <mode> <source-relative> <destination-absolute>
    mkdir -p "$(dirname -- "$3")"
    cp "$SRC/$2" "$3.tmp.$$"
    chmod "$1" "$3.tmp.$$"
    mv -f "$3.tmp.$$" "$3"
    printf '%s\n' "$3" >> "$TMP_MANIFEST"
}

put 755 bin/opendive "$PREFIX/bin/opendive"
put 644 lib/libopendive.a "$PREFIX/lib/libopendive.a"
put 644 lib/libdive.a "$PREFIX/lib/libdive.a"
put 644 include/opendive.h "$PREFIX/include/opendive.h"
put 644 include/dive.h "$PREFIX/include/dive.h"
sed "s|@PREFIX@|$PREFIX|g" "$SRC/lib/pkgconfig/opendive.pc.in" > "$PREFIX/lib/pkgconfig/opendive.pc"
chmod 644 "$PREFIX/lib/pkgconfig/opendive.pc"
printf '%s\n' "$PREFIX/lib/pkgconfig/opendive.pc" >> "$TMP_MANIFEST"

(cd "$SRC" && find share -type f | LC_ALL=C sort) | while IFS= read -r f; do
    case "$f" in
        *.sh) put 755 "$f" "$PREFIX/$f" ;;
        *) put 644 "$f" "$PREFIX/$f" ;;
    esac
done
put 755 uninstall.sh "$MANIFEST_DIR/uninstall.sh"
printf '%s\n' "$MANIFEST" >> "$TMP_MANIFEST"
mv -f "$TMP_MANIFEST" "$MANIFEST"
chmod 644 "$MANIFEST"

echo "Installed OpenDive $("$PREFIX/bin/opendive" version | cut -d' ' -f2) into $PREFIX"

# Report missing shared libraries (the binary links the system X11, AT-SPI 2, GLib, D-Bus and zlib libraries).
if command -v ldd >/dev/null 2>&1; then
    missing=$(ldd "$PREFIX/bin/opendive" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ')
    if [ -n "$missing" ]; then
        echo
        echo "Missing shared libraries: $missing"
        echo "On Debian/Ubuntu install them with:"
        echo "  sudo apt-get install libx11-6 libxtst6 libxdamage1 libxfixes3 libxext6 libxcomposite1 libatspi2.0-0t64 libdbus-1-3 libglib2.0-0t64 zlib1g"
        echo "(on releases before Ubuntu 24.04 / Debian 13 drop the 't64' suffixes)"
    fi
fi

case ":${PATH:-}:" in
    *":$PREFIX/bin:"*) ;;
    *) echo; echo "Add $PREFIX/bin to PATH, e.g.: export PATH=\"$PREFIX/bin:\$PATH\"" ;;
esac
echo
echo "Next: opendive doctor        (checks display, accessibility and capture)"
echo "      $PREFIX/share/opendive/demo/desktop_demo.sh   (self-contained local demo, no API key)"
echo "Uninstall: $MANIFEST_DIR/uninstall.sh"
