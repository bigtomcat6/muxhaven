#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root=$(cd -P "$(dirname "$0")/../.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/muxhaven-icon.XXXXXXXX")
trap 'rm -r "$scratch"' EXIT
/usr/bin/xcrun swift -module-cache-path "$scratch/ModuleCache" "$root/scripts/app/export-icon.swift" \
    "$root/assets/app-icon/master.png" "$scratch/AppIcon.iconset"
/usr/bin/iconutil --convert icns --output "$scratch/AppIcon.icns" "$scratch/AppIcon.iconset"
/usr/bin/base64 -b 76 -i "$scratch/AppIcon.icns" -o "$scratch/AppIcon.icns.base64"
/bin/cp "$scratch/AppIcon.icns.base64" "$root/scripts/app/AppIcon.icns.base64"
/bin/cp "$scratch/AppIcon.iconset/icon_512x512@2x.png" "$root/assets/app-icon/preview.png"
printf 'Updated packaged ICNS and 1024px preview from assets/app-icon/master.png\n'
