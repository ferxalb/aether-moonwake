#!/bin/sh
# Build the macOS release archive reproducibly (arm64 or x86_64).
#
#   sh packaging/macos/dist.sh [VERSION] [OUTDIR] [ARCH]
#
# VERSION defaults to the version compiled into the runtime (libdive/runtime/runtime.zig) and must match it.
# OUTDIR defaults to dist/.
# ARCH defaults to the host architecture (arm64 or x86_64). Cross-arch builds use the universal macOS SDK.
#
# Produces:
#   opendive-VERSION-macos-ARCH.tar.gz   OpenDive.app (signed), static libraries, headers, pkg-config, docs, examples, installer
#   DEPENDENCIES-macos-ARCH.txt          linked system frameworks and dylibs (otool -L)
#   SHA256SUMS                           checksums of artifacts in OUTDIR
set -eu

ZIG_VERSION=0.17.1
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
LIBDIVE="$REPO/libdive"
OUT="${2:-$REPO/dist}"

code_version=$(sed -n 's/^pub const version = "\(.*\)";$/\1/p' "$LIBDIVE/runtime/runtime.zig")
VERSION="${1:-$code_version}"
VERSION="${VERSION#v}"
[ "$VERSION" = "$code_version" ] || { echo "dist: requested $VERSION but runtime reports $code_version" >&2; exit 1; }

zv=$(zig version 2>/dev/null || true)
[ "$zv" = "$ZIG_VERSION" ] || { echo "dist: need Zig $ZIG_VERSION (found '${zv:-none}')" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || { echo "dist: build on macOS (Darwin)" >&2; exit 1; }

host_arch=$(uname -m)
ARCH="${3:-$host_arch}"
case "$ARCH" in
    arm64|aarch64) ARCH="arm64"; ZIG_TARGET="aarch64-macos"; ZIG_CPU="baseline" ;;
    x86_64|amd64)  ARCH="x86_64"; ZIG_TARGET="x86_64-macos"; ZIG_CPU="baseline" ;;
    *) echo "dist: unsupported macOS arch '$ARCH' (expected arm64 or x86_64)" >&2; exit 1 ;;
esac

if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$REPO" log -1 --format=%ct 2>/dev/null || echo 0)
fi
export SOURCE_DATE_EPOCH
commit=${OPENDIVE_COMMIT:-$(git -C "$REPO" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)}
dirty=""
if [ -z "${OPENDIVE_COMMIT:-}" ] && [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]; then dirty="-dirty"; fi

NAME="opendive-$VERSION-macos-$ARCH"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
STAGE="$WORK/$NAME"
PREFIX="$WORK/prefix"

echo "dist: building $NAME (target=$ZIG_TARGET, commit=$commit$dirty, Zig $zv, SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH)"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$WORK/zig-cache}"
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$WORK/zig-local}"
(cd "$LIBDIVE" && zig build install -j1 -Dtarget="$ZIG_TARGET" -Doptimize=ReleaseSafe -Dstrip=true -Dcpu="$ZIG_CPU" --prefix "$PREFIX")

mkdir -p "$STAGE/bin" "$STAGE/lib/pkgconfig" "$STAGE/include" "$STAGE/share/doc/opendive" \
    "$STAGE/share/opendive/examples/cli" "$STAGE/share/opendive/examples/mcp" "$STAGE/share/opendive/examples/c"

# The binary lives in OpenDive.app so macOS grants permissions to "OpenDive" (see libdive/runtime/mac_identity.zig);
# bin/opendive is a relative link into the bundle.
APP="$STAGE/OpenDive.app"
mkdir -p "$APP/Contents/MacOS"
install -m 755 "$PREFIX/bin/opendive" "$APP/Contents/MacOS/opendive"
sed "s|@VERSION@|$VERSION|g" "$REPO/packaging/macos/Info.plist.in" > "$APP/Contents/Info.plist"
chmod 644 "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
ln -s ../OpenDive.app/Contents/MacOS/opendive "$STAGE/bin/opendive"

# Sign the bundle (a signature is required on Apple Silicon). With OPENDIVE_SIGN_IDENTITY (a certificate SHA-1, see
# packaging/macos/signing.sh) permissions survive updates; an ad-hoc signature ties them to this exact build.
if [ -n "${OPENDIVE_SIGN_IDENTITY:-}" ]; then
    set -- --sign "$OPENDIVE_SIGN_IDENTITY"
    [ -n "${OPENDIVE_SIGN_KEYCHAIN:-}" ] && set -- "$@" --keychain "$OPENDIVE_SIGN_KEYCHAIN"
    codesign --force --timestamp=none "$@" "$APP"
    codesign -d -r- "$APP" 2>&1 | grep -q "certificate leaf = H" \
        || { echo "dist: signature lacks a certificate requirement" >&2; exit 1; }
else
    echo "dist: warning: OPENDIVE_SIGN_IDENTITY unset; ad-hoc signature, macOS will ask for permissions again after each update" >&2
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

# Strip local cache paths from static archives for privacy and reproducibility.
normalize_ar() {
    nd="$WORK/ar.$$"
    rm -rf "$nd" && mkdir -p "$nd"
    members=$(zig ar t "$1")
    names=""
    for m in $members; do
        b=$(basename -- "$m")
        case " $names " in *" $b "*) echo "dist: duplicate archive member $b in $1" >&2; exit 1 ;; esac
        zig ar p "$1" "$m" > "$nd/$b"
        names="$names $b"
    done
    rm -f "$2"
    (cd "$nd" && zig ar rcsD "$2" $names)
    rm -rf "$nd"
}
normalize_ar "$PREFIX/lib/libopendive.a" "$STAGE/lib/libopendive.a"
normalize_ar "$PREFIX/lib/libdive.a" "$STAGE/lib/libdive.a"
chmod 644 "$STAGE/lib/libopendive.a" "$STAGE/lib/libdive.a"
install -m 644 "$PREFIX/include/opendive.h" "$PREFIX/include/dive.h" "$STAGE/include/"
sed "s|@VERSION@|$VERSION|g" "$REPO/packaging/macos/opendive.pc.in" > "$STAGE/lib/pkgconfig/opendive.pc.in"
install -m 755 "$REPO/install.sh" "$STAGE/install.sh"
install -m 755 "$REPO/packaging/linux/uninstall.sh" "$STAGE/uninstall.sh"

for f in README.md LICENSE CHANGELOG.md SECURITY.md PRIVACY.md CONTRIBUTING.md; do
    install -m 644 "$REPO/$f" "$STAGE/share/doc/opendive/$f"
done
install -m 644 "$REPO/LICENSE" "$STAGE/LICENSE"
install -m 644 "$REPO/packaging/macos/README.txt" "$STAGE/README.txt"
install -m 755 "$REPO/examples/cli/quickstart.sh" "$STAGE/share/opendive/examples/cli/"
install -m 755 "$REPO/examples/mcp/smoke.sh" "$STAGE/share/opendive/examples/mcp/"
install -m 644 "$REPO/examples/mcp/README.md" "$STAGE/share/opendive/examples/mcp/"
install -m 644 "$REPO/examples/c/desk_query.c" "$STAGE/share/opendive/examples/c/"
install -m 755 "$REPO/examples/c/build.sh" "$STAGE/share/opendive/examples/c/"

cat > "$STAGE/BUILDINFO" <<EOF
name=opendive
version=$VERSION
commit=$commit$dirty
target=$ZIG_TARGET (cpu=$ZIG_CPU)
optimize=ReleaseSafe strip=true
zig=$zv
source_date_epoch=$SOURCE_DATE_EPOCH
EOF

# Ensure no build-machine paths or usernames leaked into staged artifacts.
leaks() { grep -rlaF -e "$REPO" -e "$WORK" -e "${HOME:-/nonexistent-home}/" -e ".cache/zig" -e ".zig-cache" "$STAGE"; }
if leaks >/dev/null 2>&1; then
    echo "dist: build paths leaked into:" >&2
    leaks >&2
    exit 1
fi

# Verify binary architecture and smoke-test when running on the native arch.
file "$APP/Contents/MacOS/opendive"
if [ "$ARCH" = "$host_arch" ]; then
    "$STAGE/bin/opendive" version | grep -qx "opendive $VERSION" \
        || { echo "dist: staged binary reports wrong version" >&2; exit 1; }
fi

mkdir -p "$OUT"
ARCHIVE="$OUT/$NAME.tar.gz"
# COPYFILE_DISABLE=1 prevents macOS bsdtar from emitting AppleDouble (._*) metadata files.
COPYFILE_DISABLE=1 tar -C "$WORK" -cf - "$NAME" | gzip -9 -n > "$ARCHIVE"

DEP_FILE="$OUT/DEPENDENCIES-macos-$ARCH.txt"
{
    echo "OpenDive $VERSION ($NAME) — runtime dependencies"
    echo
    echo "Linked system libraries and frameworks (otool -L):"
    otool -L "$APP/Contents/MacOS/opendive" | sed '1d'
    echo
    echo "Permissions: Accessibility and Screen Recording (run 'opendive permissions')."
    echo "Build toolchain: Zig $zv (target=$ZIG_TARGET, ReleaseSafe, -Dstrip=true, -Dcpu=$ZIG_CPU)."
} > "$DEP_FILE"

(cd "$OUT" && shasum -a 256 ./*.tar.gz DEPENDENCIES-macos-*.txt | sed 's| \./| |' > SHA256SUMS)
echo "dist: wrote $ARCHIVE"
cat "$OUT/SHA256SUMS"
