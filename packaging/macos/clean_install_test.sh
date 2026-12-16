#!/bin/sh
# Clean-prefix macOS installation, self-update, rollback and uninstall verification test.
#
#   sh packaging/macos/clean_install_test.sh <path/to/opendive-VERSION-macos-ARCH.tar.gz> [SHA256SUMS]
set -eu

ARCHIVE="$1"
SUMS="${2:-}"
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
PREFIX="$WORK/prefix"
NAME=$(basename -- "$ARCHIVE" .tar.gz)
VERSION=$(printf '%s\n' "$NAME" | sed 's/^opendive-\(.*\)-macos-[^-]*$/\1/')

PASS=0
FAIL=0
check() {
    if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  $1"
    else FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ $# -gt 2 ] && printf '        %s\n' "$3"
    fi
}

echo "=== macOS clean install test: $NAME ==="

set -- --from-archive "$ARCHIVE" --prefix "$PREFIX" --quiet
[ -n "$SUMS" ] && set -- "$@" --sha256sums "$SUMS"
sh "$REPO/install.sh" "$@"
check "install.sh --from-archive succeeds" $?

out=$("$PREFIX/bin/opendive" version 2>&1 || true)
check "opendive version reports $VERSION" $([ "$out" = "opendive $VERSION" ]; echo $?) "$out"

out=$("$PREFIX/bin/opendive" --help 2>&1); rc=$?
check "opendive --help exits 0" $([ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'doctor'; echo $?)

out=$("$PREFIX/bin/opendive" capabilities 2>&1 || true)
check "opendive capabilities returns JSON" $(printf '%s' "$out" | grep -q '"platform"'; echo $?) "$out"

check "opendive-update wrapper is installed and executable" $([ -x "$PREFIX/bin/opendive-update" ]; echo $?)
check "install-meta.env records VERSION=$VERSION" $(grep -qx "VERSION=$VERSION" "$PREFIX/share/opendive/install-meta.env"; echo $?)
check "pkg-config file installed" $([ -f "$PREFIX/lib/pkgconfig/opendive.pc" ]; echo $?)

# Reinstall once to populate rollback snapshot, then test --rollback.
sh "$REPO/install.sh" --from-archive "$ARCHIVE" --prefix "$PREFIX" --quiet
sh "$REPO/install.sh" --prefix "$PREFIX" --rollback --quiet
check "install.sh --rollback succeeds" $?

sh "$PREFIX/share/opendive/uninstall.sh" >/dev/null
check "uninstall.sh succeeds" $?

left=$(find "$PREFIX" -type f 2>/dev/null || true)
check "uninstall leaves zero files in prefix" $([ -z "$left" ]; echo $?) "$left"

echo "=== macOS clean install test: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
