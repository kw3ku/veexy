#!/bin/bash
# Builds "Veexy.app" from Veexy.swift.
# Usage: ./build.sh            build into this folder
#        ./build.sh --install  also copy it into /Applications
#        ./build.sh --release  build for Intel and Apple silicon, signed for download, as a zip
set -euo pipefail
cd "$(dirname "$0")"

APP="Veexy.app"
SOURCES="Veexy.swift"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

ARCHS="$(uname -m)"
[ "${1:-}" = "--release" ] && ARCHS="x86_64 arm64"
PARTS="$(mktemp -d)"
trap 'rm -rf "$PARTS"' EXIT
for ARCH in $ARCHS; do
  swiftc -O -parse-as-library -target "$ARCH-apple-macos13.0" $SOURCES -o "$PARTS/$ARCH"
done
lipo -create "$PARTS"/* -output "$APP/Contents/MacOS/Veexy"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Veexy</string>
  <key>CFBundleDisplayName</key><string>Veexy</string>
  <key>CFBundleIdentifier</key><string>local.veexy</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>Veexy</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.2</string>
  <key>CFBundleVersion</key><string>4</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
</dict>
</plist>
EOF

if [ "${1:-}" = "--release" ]; then
  IDENTITY="$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')"
  [ -n "$IDENTITY" ] || { echo "No Developer ID Application certificate found."; exit 1; }
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  codesign --verify --strict "$APP"
  ditto -c -k --keepParent "$APP" Veexy.zip
  echo "Built: $(pwd)/Veexy.zip (not notarized yet)"
  exit 0
fi

# ADHOC=1 skips the keychain, which can stop to ask for a password.
[ -n "${ADHOC:-}" ] && IDENTITY="" ||
IDENTITY="$(security find-identity -v -p codesigning | awk 'NR==1 && $2 ~ /^[0-9A-F]{40}$/ {print $2}')"
if [ -z "$IDENTITY" ] || ! codesign --force --timestamp=none --sign "$IDENTITY" "$APP" 2>/dev/null; then
  codesign --force --sign - "$APP"
fi
echo "Built: $(pwd)/$APP"

if [ "${1:-}" = "--install" ]; then
  rm -rf "/Applications/$APP"
  cp -R "$APP" "/Applications/$APP"
  echo "Installed: /Applications/$APP"
fi
