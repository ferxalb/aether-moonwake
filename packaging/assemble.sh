#!/bin/sh
# Check the full distribution before making any assets public.
set -eu
install -m 755 install.sh dist/install.sh
cd dist
version=$1
set -- install.sh
for target in macos-arm64 macos-x86_64 linux-x86_64; do
    name="aether-moonwake-$version-$target"
    archive="$name.tar.gz"
    deps="DEPENDENCIES-$target.txt"
    [ -s "$deps" ] && [ -s "$archive" ] || { echo "Missing assets for $target" >&2; exit 1; }
    tar -tzf "$archive" > entries
    grep -Fxq "$name/bin/moonwake" entries
    grep -Fxq "$name/install.sh" entries
    rm entries
    set -- "$@" "$archive" "$deps"
done
sha256sum "$@" > SHA256SUMS
