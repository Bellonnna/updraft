#!/bin/zsh
# Regenerate assets/AppIcon.icns and docs/images/icon.png from tools/icon/AppIcon.swift.
set -euo pipefail
ROOT="${0:A:h:h}"; TMP=$(mktemp -d)
swiftc -O -parse-as-library -o "$TMP/make-icon" "$ROOT/tools/icon/AppIcon.swift"
"$TMP/make-icon" "$TMP/AppIcon.iconset" "${1:-$TMP/options.png}"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$ROOT/assets/AppIcon.icns"
cp "$TMP/AppIcon.iconset/icon_128x128@2x.png" "$ROOT/docs/images/icon.png"
echo "icon written: assets/AppIcon.icns, docs/images/icon.png"
