#!/bin/sh
# Clean-prefix macOS installation, self-update, rollback and uninstall verification test.
#
#   sh packaging/macos/clean_install_test.sh <path/to/opendive-VERSION-macos-ARCH.tar.gz> [SHA256SUMS]
set -u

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
[ "$out" = "opendive $VERSION" ]; check "opendive version reports $VERSION" $? "$out"

out=$("$PREFIX/bin/opendive" --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'doctor'
check "opendive --help exits 0" $?

out=$("$PREFIX/bin/opendive" capabilities 2>&1 || true)
printf '%s' "$out" | grep -q '"os":"macos"'
check "opendive capabilities returns macOS JSON" $? "$out"

APP="$PREFIX/lib/opendive/OpenDive.app"
[ -L "$PREFIX/bin/opendive" ] && [ "$(readlink "$PREFIX/bin/opendive")" = "$APP/Contents/MacOS/opendive" ]
check "bin/opendive links into OpenDive.app" $? "$(readlink "$PREFIX/bin/opendive" 2>&1)"
out=$(codesign --verify --strict "$APP" 2>&1); check "OpenDive.app signature is valid after install" $? "$out"
[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist" 2>/dev/null)" = dev.opendive.agent ]
check "OpenDive.app bundle identifier is dev.opendive.agent" $?
"$PREFIX/bin/opendive" permissions status >/dev/null 2>&1; rc=$?
[ "$rc" -le 3 ]; check "opendive permissions status reports a permission code (got $rc)" $?
out=$("$PREFIX/bin/opendive" doctor 2>&1 || true)
printf "%s" "$out" | grep -q "permissions for:   OpenDive.app"; check "doctor attributes permissions to OpenDive.app" $? "$out"

[ -x "$PREFIX/bin/opendive-update" ]; check "opendive-update wrapper is installed and executable" $?
grep -qx "VERSION=$VERSION" "$PREFIX/share/opendive/install-meta.env"
check "install-meta.env records VERSION=$VERSION" $?
[ -f "$PREFIX/lib/pkgconfig/opendive.pc" ]; check "pkg-config file installed" $?

# Reinstall once to populate rollback snapshot, then test --rollback.
sh "$REPO/install.sh" --from-archive "$ARCHIVE" --prefix "$PREFIX" --quiet
sh "$REPO/install.sh" --prefix "$PREFIX" --rollback --quiet
check "install.sh --rollback succeeds" $?
out=$(codesign --verify --strict "$APP" 2>&1); check "OpenDive.app signature is valid after rollback" $? "$out"

sh "$PREFIX/share/opendive/uninstall.sh" >/dev/null
check "uninstall.sh succeeds" $?

left=$(find "$PREFIX" \( -type f -o -type l \) 2>/dev/null || true)
[ -z "$left" ]; check "uninstall leaves zero files or links in prefix" $? "$left"

echo "=== macOS clean install test: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
