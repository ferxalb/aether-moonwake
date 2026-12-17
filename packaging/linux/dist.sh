#!/bin/sh
# Build the Linux x86_64 release archive reproducibly.
#
#   sh packaging/linux/dist.sh [VERSION] [OUTDIR]
#
# VERSION defaults to the version compiled into the runtime (core/runtime/runtime.zig) and must match it.
# OUTDIR defaults to dist/. Produces:
#   aether-moonwake-VERSION-linux-x86_64.tar.gz   binary, static libraries, headers, pkg-config file, docs, examples, demo
#   SHA256SUMS                             checksums of every archive in OUTDIR
#   DEPENDENCIES.txt                       shared libraries, glibc floor and package names
#
# Reproducibility: pinned Zig, baseline x86_64 CPU, stripped debug info (no build paths), sorted tar entries with fixed
# owner and mtime (SOURCE_DATE_EPOCH, default: the commit time), gzip without a timestamp. Building the same commit
# with the same Zig and the same system libraries produces identical bytes; packaging/linux/check_repro.sh checks it.
set -eu

ZIG_VERSION=0.17.1
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
LIBMOONWAKE="$REPO/core"
OUT="${2:-$REPO/dist}"

code_version=$(sed -n 's/^pub const version = "\(.*\)";$/\1/p' "$LIBMOONWAKE/runtime/runtime.zig")
VERSION="${1:-$code_version}"
VERSION="${VERSION#v}"
[ "$VERSION" = "$code_version" ] || { echo "dist: requested $VERSION but the runtime reports $code_version" >&2; exit 1; }

zv=$(zig version 2>/dev/null || true)
[ "$zv" = "$ZIG_VERSION" ] || { echo "dist: need Zig $ZIG_VERSION (found '${zv:-none}')" >&2; exit 1; }
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || { echo "dist: build on Linux x86_64" >&2; exit 1; }
tar --version 2>/dev/null | grep -q 'GNU tar' || { echo "dist: GNU tar is required" >&2; exit 1; }

if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$REPO" log -1 --format=%ct 2>/dev/null || echo 0)
fi
export SOURCE_DATE_EPOCH
commit=${MOONWAKE_COMMIT:-$(git -C "$REPO" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)}
dirty=""
if [ -z "${MOONWAKE_COMMIT:-}" ] && [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]; then dirty="-dirty"; fi

NAME="aether-moonwake-$VERSION-linux-x86_64"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
STAGE="$WORK/$NAME"
PREFIX="$WORK/prefix"

echo "dist: building $NAME (commit $commit$dirty, Zig $zv, SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH)"
# A multi-threaded compiler numbers anonymous constants in the bundled compiler_rt nondeterministically, so the
# compiler must run on one thread. `zig build -j1` only serializes build steps: Zig 0.17.1 does not forward it to
# the compiler processes, which size their thread pools from the CPU affinity mask. Pin the whole build to one CPU
# (inherited by every child) and check that the pin took effect.
# A private, empty Zig cache keeps objects built elsewhere (in parallel or by other versions) out of the archive.
command -v taskset >/dev/null 2>&1 || { echo "dist: taskset (util-linux) is required" >&2; exit 1; }
cpu=$(taskset -pc $$ | sed 's/.*: *//; s/[-,].*//')
[ "$(taskset -c "$cpu" nproc)" = 1 ] || { echo "dist: could not pin the build to one CPU" >&2; exit 1; }
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$WORK/zig-cache}" ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$WORK/zig-local}"
(cd "$LIBMOONWAKE" && taskset -c "$cpu" zig build install -j1 -Doptimize=ReleaseSafe -Dstrip=true -Dcpu=baseline --prefix "$PREFIX")

mkdir -p "$STAGE/bin" "$STAGE/lib/pkgconfig" "$STAGE/include" "$STAGE/share/doc/moonwake" \
    "$STAGE/share/moonwake/examples/cli" "$STAGE/share/moonwake/examples/mcp" "$STAGE/share/moonwake/examples/c" \
    "$STAGE/share/moonwake/demo"
install -m 755 "$PREFIX/bin/moonwake" "$STAGE/bin/moonwake"

# Zig names static-library members by their absolute cache paths (including the builder's home directory), which
# is neither private nor reproducible. Rewrite each archive with basename members in the original order.
normalize_ar() { # normalize_ar <input.a> <output.a>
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
normalize_ar "$PREFIX/lib/libmoonwake.a" "$STAGE/lib/libmoonwake.a"
normalize_ar "$PREFIX/lib/libmoonwake_core.a" "$STAGE/lib/libmoonwake_core.a"
chmod 644 "$STAGE/lib/libmoonwake.a" "$STAGE/lib/libmoonwake_core.a"
install -m 644 "$PREFIX/include/moonwake.h" "$PREFIX/include/moonwake_core.h" "$STAGE/include/"
sed "s|@VERSION@|$VERSION|g" "$REPO/packaging/linux/moonwake.pc.in" > "$STAGE/lib/pkgconfig/moonwake.pc.in"
install -m 755 "$REPO/install.sh" "$REPO/packaging/linux/uninstall.sh" "$STAGE/"
mkdir -p "$STAGE/share/doc/moonwake/assets"
install -m 644 "$REPO/assets/moonwake-banner-lunar.png" "$STAGE/share/doc/moonwake/assets/"
for f in README.md LICENSE CHANGELOG.md SECURITY.md PRIVACY.md CONTRIBUTING.md; do
    install -m 644 "$REPO/$f" "$STAGE/share/doc/moonwake/$f"
done
install -m 644 "$REPO/LICENSE" "$STAGE/LICENSE"
install -m 644 "$REPO/packaging/linux/README.txt" "$STAGE/README.txt"
install -m 755 "$REPO/examples/cli/quickstart.sh" "$STAGE/share/moonwake/examples/cli/"
install -m 755 "$REPO/examples/mcp/smoke.sh" "$STAGE/share/moonwake/examples/mcp/"
install -m 644 "$REPO/examples/mcp/README.md" "$STAGE/share/moonwake/examples/mcp/"
install -m 644 "$REPO/examples/c/desk_query.c" "$STAGE/share/moonwake/examples/c/"
install -m 755 "$REPO/examples/c/build.sh" "$STAGE/share/moonwake/examples/c/"
install -m 755 "$REPO/demo/desktop_demo.sh" "$STAGE/share/moonwake/demo/"

cat > "$STAGE/BUILDINFO" <<EOF
name=moonwake
version=$VERSION
commit=$commit$dirty
target=x86_64-linux-gnu (cpu=baseline)
optimize=ReleaseSafe strip=true
zig=$zv
source_date_epoch=$SOURCE_DATE_EPOCH
EOF

# The archive must not carry build-machine paths or user names.
leaks() { grep -rlaF -e "$REPO" -e "$WORK" -e "${HOME:-/nonexistent-home}/" -e ".cache/zig" -e ".zig-cache" "$STAGE"; }
if leaks >/dev/null 2>&1; then
    echo "dist: build paths leaked into:" >&2
    leaks >&2
    exit 1
fi

# Smoke test the staged binary before packaging.
"$STAGE/bin/moonwake" version | grep -qx "moonwake $VERSION" || { echo "dist: staged binary reports the wrong version" >&2; exit 1; }

find "$STAGE" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
mkdir -p "$OUT"
ARCHIVE="$OUT/$NAME.tar.gz"
(cd "$WORK" && tar --sort=name --format=gnu --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" \
    -cf - "$NAME") | gzip -9 -n > "$ARCHIVE"

# Dependency report: what the binary needs at run time and the oldest glibc it accepts.
{
    echo "AETHER Moonwake $VERSION ($NAME) — runtime dependencies"
    echo
    echo "Direct shared libraries (DT_NEEDED):"
    readelf -d "$STAGE/bin/moonwake" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/  \1/p'
    echo
    echo "Minimum glibc symbol version: $(objdump -T "$STAGE/bin/moonwake" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)"
    echo
    echo "Debian / Ubuntu 24.04 packages:"
    echo "  libx11-6 libxtst6 libxdamage1 libxfixes3 libxext6 libxcomposite1 libatspi2.0-0t64 libdbus-1-3 libglib2.0-0t64 zlib1g"
    echo "Desktop session: an X11 or XWayland display, a D-Bus session bus and at-spi2-core (AT-SPI 2 registry)."
    echo "Demo extras: xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad"
    echo "C SDK (static linking): build-essential pkg-config libx11-dev libxtst-dev libxdamage-dev libxcomposite-dev libatspi2.0-dev zlib1g-dev"
    echo
    echo "Build toolchain: Zig $zv (ReleaseSafe, -Dstrip=true, -Dcpu=baseline). No other build dependencies are vendored."
} > "$OUT/DEPENDENCIES.txt"

(cd "$OUT" && sha256sum ./*.tar.gz DEPENDENCIES.txt | sed 's| \./| |' > SHA256SUMS)
echo "dist: wrote $ARCHIVE"
cat "$OUT/SHA256SUMS"
