#!/usr/bin/env bash
# Builds ClusterDeck.app (and optionally a .dmg): Rust FFI static lib + UniFFI bindings +
# SwiftUI executable, bundled and ad-hoc signed (ADR-0016).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/macos/ClusterDeckApp"
DIST="$ROOT/dist-app"
APP_NAME="ClusterDeck"
APP="$DIST/$APP_NAME.app"
VERSION="$(awk '/^\[workspace.package\]/{f=1;next} f&&/^version *=/{gsub(/"/,"",$3);print $3;exit}' "$ROOT/Cargo.toml")"
[[ -n "$VERSION" ]] || { echo "could not read workspace version" >&2; exit 1; }
# Apple's bundle version keys take only numbers, so a pre-release suffix is dropped there;
# ClusterDeckVersion (shown in the UI) and the DMG name keep the full version.
PLIST_VERSION="${VERSION%%-*}"

if [[ "$(uname -m)" == "arm64" ]]; then TARGET="aarch64-apple-darwin"; else TARGET="x86_64-apple-darwin"; fi
DMG=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --dmg) DMG=1; shift ;;
    --no-dmg) DMG=0; shift ;;
    -h|--help) echo "Usage: $0 [--target aarch64-apple-darwin|x86_64-apple-darwin] [--dmg|--no-dmg]"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$TARGET" in
  aarch64-apple-darwin) SWIFT_ARCH=arm64; DMG_ARCH=aarch64 ;;
  x86_64-apple-darwin)  SWIFT_ARCH=x86_64; DMG_ARCH=x64 ;;
  *) echo "unsupported target: $TARGET" >&2; exit 2 ;;
esac
LIBDIR="$ROOT/target/$TARGET/release"

echo "[1/5] Rust FFI + UniFFI bindings ($TARGET)"
"$ROOT/scripts/gen-bindings.sh" --target "$TARGET"

echo "[2/5] SwiftUI app ($SWIFT_ARCH, release)"
swift build --package-path "$PKG" -c release --arch "$SWIFT_ARCH" -Xlinker "-L$LIBDIR"
BIN="$(swift build --package-path "$PKG" -c release --arch "$SWIFT_ARCH" --show-bin-path)/ClusterDeckApp"
[[ -f "$BIN" ]] || { echo "missing $BIN" >&2; exit 1; }

echo "[3/5] Bundling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ClusterDeckApp"
cp "$PKG/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>ClusterDeckApp</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>com.dasomel.clusterdeck</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>ClusterDeck</string>
  <key>CFBundleDisplayName</key><string>ClusterDeck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${PLIST_VERSION}</string>
  <key>CFBundleVersion</key><string>${PLIST_VERSION}</string>
  <key>ClusterDeckVersion</key><string>${VERSION}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>ClusterDeck opens Terminal and asks for administrator approval to update /etc/hosts and /etc/resolver.</string>
</dict>
</plist>
PLIST
# Ad-hoc ("-") avoids the hard "app is damaged" Gatekeeper block on Apple Silicon; it does not
# remove the standard unidentified-developer warning (no Developer ID certificate yet).
# D-SIGN: an ad-hoc signature changes with every build, so macOS privacy grants (Files and
# Folders, Local Network) are asked again after each rebuild. For local testing, set
# CLUSTERDECK_SIGN_IDENTITY to a stable code-signing identity from your login keychain
# (`security find-identity -v -p codesigning`); grants then survive rebuilds. Releases stay
# ad-hoc until a Developer ID exists. Escape hatch: unset the variable.
SIGN_IDENTITY="${CLUSTERDECK_SIGN_IDENTITY:--}"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "[4/5] Ad-hoc signing"
else
  echo "[4/5] Signing with \"$SIGN_IDENTITY\""
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"

if [[ "$DMG" -eq 1 ]]; then
  OUT="$DIST/${APP_NAME}_${VERSION}_${DMG_ARCH}.dmg"
  STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
  cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
  rm -f "$OUT"
  echo "[5/5] DMG -> $OUT"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
  echo "Done: $APP  $OUT"
else
  echo "[5/5] skipped DMG"; echo "Done: $APP"
fi
