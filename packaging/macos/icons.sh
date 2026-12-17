#!/bin/sh
# Render both scale factors before signing the bundle.
set -eu
assets=$1
resources=$2
icons=$3/Moonwake.iconset
mkdir -p "$icons" "$resources"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=
        if [ "$scale" = 2 ]; then suffix=@2x; fi
        px=$((size * scale))
        sips -s format png -z "$px" "$px" "$assets/moonwake-app-icon.svg" \
            --out "$icons/icon_${size}x${size}$suffix.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$resources/Moonwake.icns"
sips -s format png "$assets/MoonwakeTemplate.svg" --out "$resources/MoonwakeTemplate.png" >/dev/null
sips -s format png -z 36 36 "$assets/MoonwakeTemplate.svg" --out "$resources/MoonwakeTemplate@2x.png" >/dev/null
