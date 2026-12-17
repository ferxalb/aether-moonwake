#!/bin/sh
# Clean-environment installation test. Run as root inside a fresh ubuntu:24.04 container:
#
#   docker run --rm -v "$PWD/dist:/dist:ro" -v "$PWD/packaging/linux/clean_install_test.sh:/t.sh:ro" \
#       ubuntu:24.04 sh /t.sh /dist/aether-moonwake-VERSION-linux-x86_64.tar.gz
#
# Installs the archive as an unprivileged user into ~/.local, checks permissions, dynamic dependencies, startup,
# CLI commands and MCP discovery, runs the keyless desktop demo against real applications, builds and runs the C SDK
# example, then uninstalls and checks that nothing is left behind.
set -u
ARCHIVE="$1"
PASS=0
FAIL=0
check() { if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  $1"; else FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ $# -gt 2 ] && printf '        %s\n' "$3"; fi; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends ca-certificates file binutils >/dev/null

useradd -m tester
T=/home/tester
NAME=$(basename "$ARCHIVE" .tar.gz)
VERSION=$(echo "$NAME" | sed 's/^aether-moonwake-\(.*\)-linux-x86_64$/\1/')
as() { su tester -s /bin/sh -c "cd $T && unset OPENAI_API_KEY && export PATH=$T/.local/bin:\$PATH && $1"; }

echo "=== clean install test: $NAME ==="
cp "$ARCHIVE" "$T/" && chown tester "$T/$NAME.tar.gz"
as "tar -xzf $NAME.tar.gz"
check "archive extracts into $NAME/" $([ -x "$T/$NAME/bin/moonwake" ]; echo $?)
perms=$(stat -c '%a %n' "$T/$NAME/bin/moonwake" "$T/$NAME/install.sh" "$T/$NAME/uninstall.sh" "$T/$NAME/share/moonwake/demo/desktop_demo.sh" "$T/$NAME/lib/libmoonwake.a" | tr '\n' ' ')
check "permissions: executables 755, libraries 644" $(echo "$perms" | grep -q "^755 .*moonwake 755 .*install.sh 755 .*uninstall.sh 755 .*desktop_demo.sh 644 .*libmoonwake.a"; echo $?) "$perms"
owners=$(tar -tvzf "$ARCHIVE" | awk '{print $2}' | sort -u | tr '\n' ' ')
check "archive entries owned by 0/0" $([ "$owners" = "0/0 " ]; echo $?) "$owners"
check "binary is a stripped x86-64 ELF" $(file "$T/$NAME/bin/moonwake" | grep -q 'x86-64.*stripped'; echo $?)

# Install before the runtime libraries exist: the installer must name what is missing.
out=$(as "./$NAME/install.sh" 2>&1)
check "install.sh into ~/.local succeeds" $?
check "install.sh reports missing shared libraries on a bare system" $(echo "$out" | grep -q 'Missing shared libraries'; echo $?) "$out"

apt-get install -y -qq --no-install-recommends libx11-6 libxtst6 libxdamage1 libxfixes3 libxext6 libxcomposite1 \
    libatspi2.0-0t64 libdbus-1-3 libglib2.0-0t64 zlib1g >/dev/null
missing=$(ldd "$T/.local/bin/moonwake" | grep 'not found' || true)
check "all shared libraries resolve after installing the documented packages" $([ -z "$missing" ]; echo $?) "$missing"

out=$(as "moonwake version"); check "moonwake version reports $VERSION" $([ "$out" = "moonwake $VERSION" ]; echo $?) "$out"
out=$(as "moonwake --help"); rc=$?; check "moonwake --help exits 0 and lists commands" $([ $rc -eq 0 ] && echo "$out" | grep -q 'doctor' && echo "$out" | grep -q 'desk'; echo $?)
out=$(as "moonwake capabilities"); check "capabilities reports a headless session without a display" $(echo "$out" | grep -q '"session":"headless"'; echo $?) "$out"
out=$(as "moonwake doctor" 2>&1); rc=$?
check "doctor explains the missing display and exits 1" $([ $rc -eq 1 ] && echo "$out" | grep -q 'no X11 display'; echo $?) "$out"
out=$(as "moonwake key status"); rc=$?
check "key status: no key, optional, exit 1" $([ $rc -eq 1 ] && echo "$out" | grep -q 'optional'; echo $?) "$out"
out=$(as "moonwake nonsense" 2>&1); rc=$?; check "unknown command exits 3" $([ $rc -eq 3 ]; echo $?)
mcp=$(as "printf '%s\n%s\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}' '{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}' | timeout 10 moonwake mcp 2>/dev/null")
check "MCP initialize + tools/list without a display" $(echo "$mcp" | grep -q '"serverInfo":{"name":"moonwake","version":"'"$VERSION"'"' && echo "$mcp" | grep -q moonwake_desk; echo $?) "$mcp"

# Desktop interaction with real applications (private virtual display inside the demo).
apt-get install -y -qq --no-install-recommends xvfb openbox dbus-x11 at-spi2-core xdotool galculator mousepad >/dev/null 2>&1
out=$(as "timeout 180 ./.local/share/moonwake/demo/desktop_demo.sh" 2>&1); rc=$?
echo "$out" | grep -E '✔|✘|checks passed' | sed 's/\x1b\[[0-9;]*m//g; s/^/        demo: /'
check "keyless desktop demo passes against galculator and mousepad" $rc

# C SDK example from the installed headers, library and pkg-config file.
apt-get install -y -qq --no-install-recommends build-essential pkg-config libx11-dev libxtst-dev libxdamage-dev \
    libxcomposite-dev libatspi2.0-dev zlib1g-dev >/dev/null 2>&1
out=$(as "./.local/share/moonwake/examples/c/build.sh ./desk_query" 2>&1); check "C SDK example builds with pkg-config" $? "$out"
out=$(as "dbus-run-session -- sh -c 'Xvfb :91 -screen 0 1280x720x24 -nolisten tcp >/dev/null 2>&1 & X=\$!; export DISPLAY=:91 GTK_MODULES=gail:atk-bridge NO_AT_BRIDGE=0; sleep 0.7; openbox >/dev/null 2>&1 & /usr/libexec/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 & galculator >/dev/null 2>&1 & sleep 2.5; moonwake find \"button 7\" || exit 9; ./desk_query \"target galculator\" \"find button 7\" \"act press button 7\"; r=\$?; kill \$X; exit \$r'" 2>&1); rc=$?
check "moonwake desk via PATH (on-demand service) and C SDK example press a galculator button (verified)" $([ $rc -eq 0 ] && echo "$out" | grep -q 'Done.'; echo $?) "$out"

out=$(as "./.local/share/moonwake/uninstall.sh" 2>&1); check "uninstall.sh succeeds" $? "$out"
left=$(find "$T/.local" \( -name '*moonwake*' -o -name 'moonwake_core.h' -o -name 'libmoonwake_core.a' \) 2>/dev/null)
check "uninstall leaves no AETHER Moonwake files" $([ -z "$left" ]; echo $?) "$left"

echo "=== clean install test: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
