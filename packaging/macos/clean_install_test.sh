#!/bin/sh
# Clean-prefix macOS installation, self-update, rollback and uninstall verification test.
#
#   sh packaging/macos/clean_install_test.sh <path/to/aether-moonwake-VERSION-macos-ARCH.tar.gz> [SHA256SUMS]
set -u

ARCHIVE="$1"
SUMS="${2:-}"
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WORK=$(cd "$(mktemp -d)" && pwd -P) # install.sh records physical paths: /var/folders is /private/var/folders
trap 'rm -rf "$WORK"' EXIT INT TERM
PREFIX="$WORK/prefix"
NAME=$(basename -- "$ARCHIVE" .tar.gz)
VERSION=$(printf '%s\n' "$NAME" | sed 's/^aether-moonwake-\(.*\)-macos-[^-]*$/\1/')

PASS=0
FAIL=0
check() {
    if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  $1"
    else FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ $# -gt 2 ] && printf '        %s\n' "$3"
    fi
}

echo "=== macOS clean install test: $NAME ==="

set -- --from-archive "$ARCHIVE" --prefix "$PREFIX" --app-dir "$WORK/Applications" --quiet
[ -n "$SUMS" ] && set -- "$@" --sha256sums "$SUMS"
sh "$REPO/install.sh" "$@"
check "install.sh --from-archive succeeds" $?

out=$("$PREFIX/bin/moonwake" version 2>&1 || true)
[ "$out" = "moonwake $VERSION" ]; check "moonwake version reports $VERSION" $? "$out"

out=$("$PREFIX/bin/moonwake" --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'doctor'
check "moonwake --help exits 0" $?

out=$("$PREFIX/bin/moonwake" capabilities 2>&1 || true)
printf '%s' "$out" | grep -q '"os":"macos"'
check "moonwake capabilities returns macOS JSON" $? "$out"

APP="$WORK/Applications/Moonwake.app"
for icon in Moonwake.icns MoonwakeTemplate.png MoonwakeTemplate@2x.png; do
    [ -s "$APP/Contents/Resources/$icon" ]; check "bundle includes $icon" $?
done
[ -L "$PREFIX/bin/moonwake" ] && [ "$(readlink "$PREFIX/bin/moonwake")" = "$APP/Contents/MacOS/moonwake" ]
check "bin/moonwake links into Moonwake.app" $? "$(readlink "$PREFIX/bin/moonwake" 2>&1)"
out=$(codesign --verify --strict "$APP" 2>&1); check "Moonwake.app signature is valid after install" $? "$out"
[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist" 2>/dev/null)" = dev.moonwake.agent ]
check "Moonwake.app bundle identifier is dev.moonwake.agent" $?
"$PREFIX/bin/moonwake" permissions status >/dev/null 2>&1; rc=$?
[ "$rc" -le 3 ]; check "moonwake permissions status reports a permission code (got $rc)" $?
out=$("$PREFIX/bin/moonwake" doctor 2>&1 || true)
printf "%s" "$out" | grep -q "permissions for:   Moonwake.app"; check "doctor attributes permissions to Moonwake.app" $? "$out"

[ -x "$PREFIX/bin/moonwake-update" ]; check "moonwake-update wrapper is installed and executable" $?
grep -qx "VERSION=$VERSION" "$PREFIX/share/moonwake/install-meta.env"
check "install-meta.env records VERSION=$VERSION" $?
[ -f "$PREFIX/lib/pkgconfig/moonwake.pc" ]; check "pkg-config file installed" $?

# Reinstall once to populate rollback snapshot, then test --rollback. Neither passes --app-dir: the recorded one holds.
sh "$REPO/install.sh" --from-archive "$ARCHIVE" --prefix "$PREFIX" --quiet
sh "$REPO/install.sh" --prefix "$PREFIX" --rollback --quiet
check "install.sh --rollback succeeds" $?
out=$(codesign --verify --strict "$APP" 2>&1); check "Moonwake.app signature is valid after rollback" $? "$out"

sh "$PREFIX/share/moonwake/uninstall.sh" >/dev/null
check "uninstall.sh succeeds" $?
[ ! -e "$APP" ]; check "uninstall removes Moonwake.app" $?

left=$(find "$PREFIX" \( -type f -o -type l \) 2>/dev/null || true)
[ -z "$left" ]; check "uninstall leaves zero files or links in prefix" $? "$left"

echo "=== macOS clean install test: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
