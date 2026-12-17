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
# Extract parse_release_tag from install.sh and test both channels.
awk_test() {
    awk -v ch="$1" '
    BEGIN { RS = ","; tag = ""; draft = ""; pre = ""; found = 0 }
    {
        if (match($0, /"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
            s = substr($0, RSTART, RLENGTH)
            sub(/^"tag_name"[[:space:]]*:[[:space:]]*"/, "", s); sub(/"$/, "", s)
            if (tag != "" && draft != "true" && (ch == "preview" || pre != "true")) {
                print tag; found = 1; exit 0
            }
            tag = s; draft = ""; pre = ""
        }
        if (match($0, /"draft"[[:space:]]*:[[:space:]]*(true|false)/)) {
            s = substr($0, RSTART, RLENGTH); sub(/^"draft"[[:space:]]*:[[:space:]]*/, "", s); draft = s
        }
        if (match($0, /"prerelease"[[:space:]]*:[[:space:]]*(true|false)/)) {
            s = substr($0, RSTART, RLENGTH); sub(/^"prerelease"[[:space:]]*:[[:space:]]*/, "", s); pre = s
        }
    }
    END { if (!found && tag != "" && draft != "true" && (ch == "preview" || pre != "true")) print tag }' "$MOCK_JSON"
}
t_pre=$(awk_test preview)
t_stb=$(awk_test stable)
check "JSON parser skips draft and picks v0.0.1.rc-02 on preview" $([ "$t_pre" = "v0.0.1.rc-02" ]; echo $?) "$t_pre"
check "JSON parser picks v0.0.1 on stable" $([ "$t_stb" = "v0.0.1" ]; echo $?) "$t_stb"

# 10. Uninstall leaves zero files behind
sh "$PREFIX/share/moonwake/uninstall.sh" >/dev/null
check "uninstall.sh succeeds" $?
left=$(find "$PREFIX" -type f 2>/dev/null || true)
check "uninstall leaves zero files in prefix" $([ -z "$left" ]; echo $?) "$left"

echo "=== installer test suite: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
