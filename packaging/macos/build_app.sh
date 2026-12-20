#!/bin/sh
# Build a self-contained Moonwake.app locally: ReleaseSafe, stripped, universal (Apple silicon + Intel), signed, then
# verified. The app is the product; nothing here installs it or touches an existing installation.
#
#   sh packaging/macos/build_app.sh [--out DIR] [--arch universal|arm64|x86_64] [--src REPO]
#
#   --out   output folder (default: dist/app under the repository; never an install location)
#   --arch  default universal; a single architecture builds faster
#   --src   source tree to build (default: this repository); the packaging files always come from this script's tree
#
# Signing: with MOONWAKE_SIGN_IDENTITY (a certificate SHA-1, see signing.sh) permissions survive rebuilds; without it
# the bundle is signed ad hoc, which ties macOS permissions to this exact build. Nothing here notarizes the app.
set -eu

ZIG_VERSION=0.17.1
HERE=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
SRC=$HERE
OUT=$HERE/dist/app
ARCHS="arm64 x86_64"
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT=$2; shift 2 ;;
        --src) SRC=$2; shift 2 ;;
        --arch)
            case "$2" in
                universal) ARCHS="arm64 x86_64" ;;
                arm64|x86_64) ARCHS=$2 ;;
                *) echo "build_app: unknown arch '$2'" >&2; exit 2 ;;
            esac
            shift 2 ;;
        *) echo "build_app: unknown option '$1'" >&2; exit 2 ;;
    esac
done

[ "$(uname -s)" = Darwin ] || { echo "build_app: build on macOS" >&2; exit 1; }
zv=$(zig version 2>/dev/null || true)
[ "$zv" = "$ZIG_VERSION" ] || { echo "build_app: need Zig $ZIG_VERSION (found '${zv:-none}')" >&2; exit 1; }
CORE=$SRC/core
VERSION=$(sed -n 's/^pub const version = "\(.*\)";$/\1/p' "$CORE/runtime/runtime.zig")
[ -n "$VERSION" ] || { echo "build_app: no version in $CORE/runtime/runtime.zig" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$WORK/zig-cache}"
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$WORK/zig-local}"

for a in $ARCHS; do
    case "$a" in arm64) t=aarch64-macos ;; x86_64) t=x86_64-macos ;; esac
    echo "build_app: zig build $t (ReleaseSafe, stripped)"
    (cd "$CORE" && zig build install -j1 -Dtarget="$t" -Doptimize=ReleaseSafe -Dstrip=true -Dcpu=baseline --prefix "$WORK/prefix-$a")
done

APP=$OUT/Moonwake.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [ "$ARCHS" = "arm64 x86_64" ]; then
    lipo -create "$WORK/prefix-arm64/bin/moonwake" "$WORK/prefix-x86_64/bin/moonwake" -output "$APP/Contents/MacOS/moonwake"
else
    cp "$WORK/prefix-$ARCHS/bin/moonwake" "$APP/Contents/MacOS/moonwake"
fi
chmod 755 "$APP/Contents/MacOS/moonwake"
sh "$HERE/packaging/macos/icons.sh" "$SRC/assets" "$APP/Contents/Resources" "$WORK"
sed "s|@VERSION@|$VERSION|g" "$HERE/packaging/macos/Info.plist.in" > "$APP/Contents/Info.plist"
chmod 644 "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [ -n "${MOONWAKE_SIGN_IDENTITY:-}" ]; then
    set -- --sign "$MOONWAKE_SIGN_IDENTITY"
    [ -n "${MOONWAKE_SIGN_KEYCHAIN:-}" ] && set -- "$@" --keychain "$MOONWAKE_SIGN_KEYCHAIN"
    codesign --force --timestamp=none "$@" "$APP"
    signing="identity ${MOONWAKE_SIGN_IDENTITY%"${MOONWAKE_SIGN_IDENTITY#????????}"}..."
else
    codesign --force --sign - "$APP"
    signing="ad hoc (permissions are tied to this exact build)"
fi
sh "$HERE/packaging/macos/verify_app.sh" "$APP"
echo "build_app: $APP  version=$VERSION  archs=$ARCHS  signing=$signing  notarized=no"
