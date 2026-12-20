#!/bin/sh
# Verify a built Moonwake.app: structure, identity, signature, architectures and linked libraries. Exits non-zero on
# the first failed check and prints what it checked.
#
#   sh packaging/macos/verify_app.sh path/to/Moonwake.app
set -eu
APP=${1:?usage: verify_app.sh Moonwake.app}
fail() { echo "verify_app: FAIL: $*" >&2; exit 1; }
ok() { echo "verify_app: ok: $*"; }

[ -d "$APP/Contents/MacOS" ] || fail "no Contents/MacOS"
EXE=$APP/Contents/MacOS/moonwake
[ -x "$EXE" ] || fail "executable missing"
PLIST=$APP/Contents/Info.plist
plutil -lint "$PLIST" >/dev/null || fail "Info.plist is invalid"
pl() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }

[ "$(pl CFBundleIdentifier)" = "dev.moonwake.agent" ] || fail "bundle identifier is '$(pl CFBundleIdentifier)'"
[ "$(pl CFBundleExecutable)" = "moonwake" ] || fail "CFBundleExecutable"
[ "$(pl LSUIElement)" = "true" ] || fail "LSUIElement is not true"
[ "$(pl LSMinimumSystemVersion)" = "15.0" ] || fail "LSMinimumSystemVersion is '$(pl LSMinimumSystemVersion)'"
[ "$(pl CFBundlePackageType)" = "APPL" ] || fail "package type"
ok "identity dev.moonwake.agent, LSUIElement, macOS 15.0 minimum, version $(pl CFBundleShortVersionString)"

icon=$(pl CFBundleIconFile)
[ -f "$APP/Contents/Resources/$icon" ] || fail "icon $icon missing"
[ -f "$APP/Contents/Resources/MoonwakeTemplate.png" ] || fail "menu bar template image missing"
ok "icon and menu bar image present"

archs=$(lipo -archs "$EXE")
ok "architectures: $archs"

# Only system libraries and frameworks: the app must be self-contained.
bad=$(otool -L "$EXE" | sed '1d' | awk '{print $1}' | grep -v -e '^/usr/lib/' -e '^/System/Library/' || true)
[ -z "$bad" ] || fail "non-system dependencies: $bad"
ok "links only /usr/lib and /System/Library ($(otool -L "$EXE" | sed '1d' | wc -l | tr -d ' ') libraries)"

# No build-machine paths in the executable or the bundle metadata.
if grep -qaF -e "$HOME/" -e ".zig-cache" -e ".cache/zig" "$EXE" "$PLIST"; then fail "a build path leaked into the bundle"; fi
ok "no local build paths in the executable"

codesign --verify --strict --deep "$APP" 2>/dev/null || fail "signature does not verify"
id=$(codesign -dv "$APP" 2>&1 | sed -n 's/^Identifier=//p')
[ "$id" = "dev.moonwake.agent" ] || fail "signed identifier is '$id'"
if codesign -dv "$APP" 2>&1 | grep -q '^Signature=adhoc'; then kind="ad hoc, no team"; else kind="team $(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"; fi
ok "signature verifies, identifier $id ($kind)"
echo "verify_app: all checks passed"
