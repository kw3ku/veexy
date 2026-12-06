#!/bin/bash
# Builds "Veexy.app" from Veexy.swift.
# Usage: ./build.sh            build into this folder
#        ./build.sh --install  also copy it into /Applications
set -euo pipefail
cd "$(dirname "$0")"

APP="Veexy.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" \
  Veexy.swift -o "$APP/Contents/MacOS/Veexy"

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
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
</dict>
</plist>
EOF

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
