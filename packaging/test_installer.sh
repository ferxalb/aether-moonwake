#!/bin/sh
# Automated offline test suite for install.sh (security, atomic upgrade, rollback, JSON parsing, uninstall).
#
#   sh packaging/test_installer.sh
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM

PASS=0
FAIL=0
check() {
    if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  $1"
    else FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ $# -gt 2 ] && printf '        %s\n' "$3"
    fi
}

sha256_of() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
    else sha256sum "$1" | awk '{print $1}'
    fi
}

make_mock_archive() { # make_mock_archive <ver> <out_tar_gz> [broken=0|1] [extra_file]
    ver="$1"; out="$2"; broken="${3:-0}"; extra="${4:-}"
    stage="$WORK/stage-$ver-$broken"
    rm -rf "$stage"
    top="aether-moonwake-$ver-macos-x86_64"
    mkdir -p "$stage/$top/bin" "$stage/$top/lib/pkgconfig" "$stage/$top/include" "$stage/$top/share/doc/moonwake"
    if [ "$broken" -eq 1 ]; then
        printf '#!/bin/sh\nexit 1\n' > "$stage/$top/bin/moonwake"
    else
        printf '#!/bin/sh\n[ "${1:-}" = "version" ] && echo "moonwake %s" && exit 0\necho ok\n' "$ver" > "$stage/$top/bin/moonwake"
    fi
    chmod 755 "$stage/$top/bin/moonwake"
    printf 'prefix=@PREFIX@\nVersion: %s\n' "$ver" > "$stage/$top/lib/pkgconfig/moonwake.pc.in"
    printf '/* header */\n' > "$stage/$top/include/moonwake.h"
    printf 'doc\n' > "$stage/$top/share/doc/moonwake/README.md"
    [ -n "$extra" ] && printf 'stale\n' > "$stage/$top/$extra"
    cp "$REPO/install.sh" "$stage/$top/install.sh"
    cp "$REPO/packaging/linux/uninstall.sh" "$stage/$top/uninstall.sh"
    chmod 755 "$stage/$top/install.sh" "$stage/$top/uninstall.sh"
    COPYFILE_DISABLE=1 tar -C "$stage" -czf "$out" "$top"
}

echo "=== AETHER Moonwake installer test suite ==="

# 1. Syntax check all packaging & installer scripts
sh -n "$REPO/install.sh" && sh -n "$REPO/packaging/macos/dist.sh" && sh -n "$REPO/packaging/macos/clean_install_test.sh" \
    && sh -n "$REPO/packaging/linux/dist.sh" && sh -n "$REPO/packaging/linux/uninstall.sh"
check "all shell scripts pass POSIX sh -n" $?

# 2. Build mock archives for v0.0.1.rc-01, v0.0.1.rc-02, and broken v0.0.1.rc-03
A1="$WORK/aether-moonwake-0.0.1.rc-01-macos-x86_64.tar.gz"
A2="$WORK/aether-moonwake-0.0.1.rc-02-macos-x86_64.tar.gz"
A3="$WORK/aether-moonwake-0.0.1.rc-03-macos-x86_64.tar.gz"
make_mock_archive "0.0.1.rc-01" "$A1" 0 "share/doc/moonwake/OLD_ONLY.txt"
make_mock_archive "0.0.1.rc-02" "$A2" 0
make_mock_archive "0.0.1.rc-03" "$A3" 1

SUMS="$WORK/SHA256SUMS"
printf '%s  %s\n%s  %s\n%s  %s\n' \
    "$(sha256_of "$A1")" "$(basename "$A1")" \
    "$(sha256_of "$A2")" "$(basename "$A2")" \
    "$(sha256_of "$A3")" "$(basename "$A3")" > "$SUMS"

# 3. Fresh install with verified SHA256SUMS
PREFIX="$WORK/prefix"
sh "$REPO/install.sh" --from-archive "$A1" --sha256sums "$SUMS" --prefix "$PREFIX" --quiet
check "fresh install v0.0.1.rc-01 with SHA-256 verification" $?
got=$("$PREFIX/bin/moonwake" version)
check "installed binary reports 0.0.1.rc-01" $([ "$got" = "moonwake 0.0.1.rc-01" ]; echo $?) "$got"
check "OLD_ONLY.txt present in rc-01" $([ -f "$PREFIX/share/doc/moonwake/OLD_ONLY.txt" ]; echo $?)
check "moonwake-update wrapper installed" $([ -x "$PREFIX/bin/moonwake-update" ]; echo $?)
check "install-meta.env has VERSION=0.0.1.rc-01" $(grep -qx "VERSION=0.0.1.rc-01" "$PREFIX/share/moonwake/install-meta.env"; echo $?)

# 4. Tampered SHA256SUMS must be rejected BEFORE install
BAD_SUMS="$WORK/BAD_SUMS"
printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$(basename "$A2")" > "$BAD_SUMS"
rc=0; sh "$REPO/install.sh" --from-archive "$A2" --sha256sums "$BAD_SUMS" --prefix "$PREFIX" --quiet 2>/dev/null || rc=$?
check "tampered SHA-256 is rejected" $([ "$rc" -ne 0 ]; echo $?)

# 5. Path traversal archive must be rejected
EVIL="$WORK/evil.tar.gz"
mkdir -p "$WORK/evil_src/sub" && printf 'x' > "$WORK/evil_src/sub/f"
(cd "$WORK/evil_src/sub" && COPYFILE_DISABLE=1 tar -czf "$EVIL" ../sub/f 2>/dev/null || true)
if [ -s "$EVIL" ]; then
    rc=0; sh "$REPO/install.sh" --from-archive "$EVIL" --prefix "$PREFIX" --quiet 2>/dev/null || rc=$?
    check "path traversal tarball is rejected" $([ "$rc" -ne 0 ]; echo $?)
fi

# 6. Upgrade rc-01 -> rc-02 removes stale files from previous manifest
sh "$REPO/install.sh" --from-archive "$A2" --sha256sums "$SUMS" --prefix "$PREFIX" --quiet
check "upgrade v0.0.1.rc-01 -> v0.0.1.rc-02 succeeds" $?
got=$("$PREFIX/bin/moonwake" version)
check "upgraded binary reports 0.0.1.rc-02" $([ "$got" = "moonwake 0.0.1.rc-02" ]; echo $?) "$got"
check "stale file OLD_ONLY.txt removed on upgrade" $([ ! -e "$PREFIX/share/doc/moonwake/OLD_ONLY.txt" ]; echo $?)

# 7. Broken rc-03 triggers automatic rollback back to rc-02
rc=0; sh "$REPO/install.sh" --from-archive "$A3" --sha256sums "$SUMS" --prefix "$PREFIX" --quiet 2>/dev/null || rc=$?
check "broken rc-03 fails smoke test with non-zero exit" $([ "$rc" -ne 0 ]; echo $?)
got=$("$PREFIX/bin/moonwake" version)
check "automatic rollback restored 0.0.1.rc-02" $([ "$got" = "moonwake 0.0.1.rc-02" ]; echo $?) "$got"

# 8. Manual --rollback restores rc-02 (or prior snapshot) cleanly
sh "$REPO/install.sh" --from-archive "$A1" --sha256sums "$SUMS" --prefix "$PREFIX" --quiet
sh "$REPO/install.sh" --from-archive "$A2" --sha256sums "$SUMS" --prefix "$PREFIX" --quiet
sh "$REPO/install.sh" --prefix "$PREFIX" --rollback --quiet
got=$("$PREFIX/bin/moonwake" version)
check "manual --rollback restored 0.0.1.rc-01" $([ "$got" = "moonwake 0.0.1.rc-01" ]; echo $?) "$got"

# 9. Pure-awk GitHub Releases JSON parser test (draft skipped, preview vs stable)
MOCK_JSON="$WORK/releases.json"
cat > "$MOCK_JSON" <<'EOF'
[
  {"tag_name": "v0.0.2.rc-01", "draft": true, "prerelease": true},
  {"tag_name": "v0.0.1.rc-02", "draft": false, "prerelease": true},
  {"tag_name": "v0.0.1", "draft": false, "prerelease": false}
]
EOF
# Exercise the actual installer through the release API and archive URL boundary.
mkdir "$WORK/mock"
cat > "$WORK/mock/uname" <<'EOF'
#!/bin/sh
echo "$TEST_OS"
EOF
cat > "$WORK/mock/curl" <<'EOF'
#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
out=$2
for url do :; done
case "$url" in
    https://api.github.com/repos/*/releases*) cp "$FIXTURES/releases.json" "$out" ;;
    */SHA256SUMS) cp "$FIXTURES/SHA256SUMS" "$out" ;;
    *) echo "$url" > "$FIXTURES/request"; exit 22 ;;
esac
EOF
chmod +x "$WORK/mock/"*
for target in macos-arm64 macos-x86_64 linux-x86_64; do
    case "$target" in macos-*) os=Darwin ;; *) os=Linux ;; esac
    for channel in preview stable; do
        case "$channel" in preview) version=0.0.1.rc-02 ;; stable) version=0.0.1 ;; esac
        : > "$WORK/request"
        if TEST_OS="$os" FIXTURES="$WORK" PATH="$WORK/mock:$PATH" MOONWAKE_VERSION='' \
            sh "$REPO/install.sh" --repo test/project --channel "$channel" --arch "${target#*-}" \
            --prefix "$WORK/new" --quiet 2>/dev/null; then exit 1; fi
        expected="https://github.com/test/project/releases/download/v$version/aether-moonwake-$version-$target.tar.gz"
        check "$target $channel release URL" "$([ "$(cat "$WORK/request")" = "$expected" ]; echo $?)"
    done
done

# A prefix is literal data: the placeholder, awk/sed metacharacters, quotes and trailing newlines survive installation.
ODD="$WORK/odd @PREFIX@ a\\n&'q
"
rc=0; timeout_run() { if command -v timeout >/dev/null 2>&1; then timeout 60 "$@"; else "$@"; fi; }
timeout_run sh "$REPO/install.sh" --from-archive "$A2" --sha256sums "$SUMS" --prefix "$ODD" --quiet || rc=$?
check "a prefix containing @PREFIX@ installs and terminates" "$rc"
printf 'prefix=%s\nVersion: 0.0.1.rc-02\n' "$ODD" > "$WORK/odd.pc"
check "moonwake.pc holds the prefix literally" $(cmp -s "$WORK/odd.pc" "$ODD/lib/pkgconfig/moonwake.pc"; echo $?)
printf '#!/bin/sh\nprintf "%%s|" "$@"\n' > "$ODD/share/moonwake/install.sh"
got=$("$ODD/bin/moonwake-update" --check)
check "moonwake-update passes the prefix unchanged" "$([ "$got" = "--prefix|$ODD|--update|--check|" ]; echo $?)" "$got"
rm -rf "$ODD"

# 10. Uninstall leaves zero files behind
sh "$PREFIX/share/moonwake/uninstall.sh" >/dev/null
check "uninstall.sh succeeds" $?
left=$(find "$PREFIX" -type f 2>/dev/null || true)
check "uninstall leaves zero files in prefix" $([ -z "$left" ]; echo $?) "$left"

# 11. macOS: Moonwake.app moves from the hidden prefix to ~/Applications, survives rollback and is uninstalled whole
make_mock_app_archive() { # make_mock_app_archive <ver> <out_tar_gz>: release layout, bin/moonwake links into the bundle
    ver="$1"; out="$2"; top="aether-moonwake-$ver-macos-x86_64"; stage="$WORK/app-stage-$ver"
    rm -rf "$stage" && mkdir -p "$stage/$top/bin" "$stage/$top/Moonwake.app/Contents/MacOS"
    printf '#!/bin/sh\n[ "${1:-}" = "version" ] && echo "moonwake %s" && exit 0\necho ok\n' "$ver" \
        > "$stage/$top/Moonwake.app/Contents/MacOS/moonwake"
    chmod 755 "$stage/$top/Moonwake.app/Contents/MacOS/moonwake"
    printf 'plist\n' > "$stage/$top/Moonwake.app/Contents/Info.plist"
    ln -s ../Moonwake.app/Contents/MacOS/moonwake "$stage/$top/bin/moonwake"
    cp "$REPO/install.sh" "$REPO/packaging/linux/uninstall.sh" "$stage/$top/"
    COPYFILE_DISABLE=1 tar -C "$stage" -czf "$out" "$top"
}
M1="$WORK/aether-moonwake-0.0.1.rc-01-macos-x86_64.app.tar.gz"
M2="$WORK/aether-moonwake-0.0.1.rc-02-macos-x86_64.app.tar.gz"
make_mock_app_archive "0.0.1.rc-01" "$M1"
make_mock_app_archive "0.0.1.rc-02" "$M2"
H="$(cd "$WORK" && pwd -P)/home"; mkdir -p "$H" # install.sh records physical paths (macOS: /var is /private/var)
APPS_APP="$H/Applications/Moonwake.app"; LEGACY="$H/.local/lib/moonwake/Moonwake.app"; META="$H/.local/share/moonwake/install-meta.env"
mac_install() {
    HOME="$H" TEST_OS=Darwin PATH="$WORK/mock:$PATH" MOONWAKE_PREFIX='' MOONWAKE_APP_DIR='' \
        sh "$REPO/install.sh" --arch x86_64 --quiet "$@"
}

# An install made before APP_DIR existed: bundle in the hidden prefix, nothing recorded.
mac_install --from-archive "$M1" --app-dir "$H/.local/lib/moonwake"
grep -v '^APP_DIR=' "$META" > "$META.tmp" && mv "$META.tmp" "$META"
check "legacy layout: bundle in ~/.local/lib/moonwake" $([ -x "$LEGACY/Contents/MacOS/moonwake" ]; echo $?)

mac_install --from-archive "$M2"
check "upgrade with the default prefix succeeds" $?
check "upgrade moves Moonwake.app to ~/Applications" $([ -x "$APPS_APP/Contents/MacOS/moonwake" ]; echo $?)
got=$(readlink "$H/.local/bin/moonwake")
check "bin/moonwake links into ~/Applications" $([ "$got" = "$APPS_APP/Contents/MacOS/moonwake" ]; echo $?) "$got"
check "upgrade removes the legacy bundle and its folder" $([ ! -e "$H/.local/lib/moonwake" ]; echo $?)
check "install-meta.env records APP_DIR" $(grep -qxF "APP_DIR=$APPS_APP" "$META"; echo $?)
got=$("$H/.local/bin/moonwake" version)
check "moved bundle runs 0.0.1.rc-02" $([ "$got" = "moonwake 0.0.1.rc-02" ]; echo $?) "$got"

mac_install --rollback
got=$("$H/.local/bin/moonwake" version)
check "--rollback restores 0.0.1.rc-01 into ~/Applications" $([ "$got" = "moonwake 0.0.1.rc-01" ] && [ -d "$APPS_APP" ]; echo $?) "$got"
check "--rollback does not recreate the legacy bundle" $([ ! -e "$LEGACY" ]; echo $?)
check "--rollback keeps APP_DIR in install-meta.env" $(grep -qxF "APP_DIR=$APPS_APP" "$META"; echo $?)
MANIFEST_H="$H/.local/share/moonwake/install-manifest.txt"
check "--rollback lists the bundle where it is now" \
    $(grep -qxF "$APPS_APP/Contents/MacOS/moonwake" "$MANIFEST_H" && ! grep -q "/lib/moonwake/" "$MANIFEST_H"; echo $?)

mac_install --from-archive "$M2" --app-dir "$H/Applications/."
check "another spelling of the bundle folder keeps the new bundle" \
    $([ "$("$H/.local/bin/moonwake" version)" = "moonwake 0.0.1.rc-02" ] && [ -d "$APPS_APP" ]; echo $?)

# Records from before a move (an upgrade stopped after relinking): uninstall still follows the link.
grep -v '^APP_DIR=' "$META" > "$META.tmp" && mv "$META.tmp" "$META"
HOME="$H" sh "$H/.local/share/moonwake/uninstall.sh" >/dev/null
check "uninstall removes Moonwake.app from ~/Applications" $([ ! -e "$APPS_APP" ]; echo $?)
left=$(find "$H/.local" \( -type f -o -type l \) 2>/dev/null || true)
check "uninstall leaves zero files or links in ~/.local" $([ -z "$left" ]; echo $?) "$left"

mac_install --from-archive "$M2" --prefix "$WORK/custom"
check "a custom prefix keeps the bundle inside the prefix" \
    $([ -d "$WORK/custom/lib/moonwake/Moonwake.app" ] && [ ! -e "$APPS_APP" ]; echo $?)
rc=0; mac_install --from-archive "$M2" --app-dir relative/dir 2>/dev/null || rc=$?
check "a relative --app-dir is rejected" $([ "$rc" -ne 0 ]; echo $?)
rm -rf "$WORK/custom" "$H/.local" "$H/Applications"

# A link that cannot be replaced fails the install and keeps the bundle bin/moonwake still names.
mac_install --from-archive "$M1" --app-dir "$H/.local/lib/moonwake"
grep -v '^APP_DIR=' "$META" > "$META.tmp" && mv "$META.tmp" "$META"
mkdir -p "$WORK/mock-ln" && printf '#!/bin/sh\nexit 1\n' > "$WORK/mock-ln/ln" && chmod +x "$WORK/mock-ln/ln"
rc=0; PATH="$WORK/mock-ln:$PATH" mac_install --from-archive "$M2" 2>/dev/null || rc=$?
check "a failed relink fails the install" $([ "$rc" -ne 0 ]; echo $?)
check "a failed relink keeps the old bundle working" \
    $([ "$("$H/.local/bin/moonwake" version)" = "moonwake 0.0.1.rc-01" ] && [ -d "$LEGACY" ]; echo $?)
rm -rf "$H/.local" "$H/Applications"

# Rolling back to a release without a bundle removes the bundle in use, even with another --app-dir.
mac_install --from-archive "$A1"
mac_install --from-archive "$M2"
mac_install --rollback --app-dir "$WORK/Other"
check "rollback to a standalone release removes the linked bundle" \
    $([ ! -e "$APPS_APP" ] && [ ! -L "$H/.local/bin/moonwake" ] && [ "$("$H/.local/bin/moonwake" version)" = "moonwake 0.0.1.rc-01" ]; echo $?)

echo "=== installer test suite: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
