#!/usr/bin/env bash
# Regenerates the app icon from design/app-icon/render-icon.swift:
#   design/app-icon/icon.png (512px preview) and macos/ClusterDeckApp/Resources/AppIcon.icns
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
MASTER="$TMP/icon-1024.png"
swift "$ROOT/design/app-icon/render-icon.swift" "$MASTER"
SET="$TMP/AppIcon.iconset"; mkdir -p "$SET"
for base in 16 32 128 256 512; do
  sips -z "$base" "$base" "$MASTER" --out "$SET/icon_${base}x${base}.png" >/dev/null
  sips -z "$((base * 2))" "$((base * 2))" "$MASTER" --out "$SET/icon_${base}x${base}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$ROOT/macos/ClusterDeckApp/Resources/AppIcon.icns"
sips -z 512 512 "$MASTER" --out "$ROOT/design/app-icon/icon.png" >/dev/null
echo "icon ok -> macos/ClusterDeckApp/Resources/AppIcon.icns, design/app-icon/icon.png"
