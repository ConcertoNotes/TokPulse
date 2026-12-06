#!/bin/bash
# Builds TokPulse.app (release, arm64+x86_64 when possible) into macos/dist/.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-release}
# UNIVERSAL=1 → arm64 + x86_64 in one binary (Apple silicon + Intel Macs).
ARCH_FLAGS=""
if [ "${UNIVERSAL:-0}" = "1" ]; then ARCH_FLAGS="--arch arm64 --arch x86_64"; fi
cp ../protocol/pricing.json Sources/TokPulseCore/Resources/pricing.json
swift build -c "$CONFIG" $ARCH_FLAGS -Xswiftc -gnone --product TokPulse
swift build -c "$CONFIG" $ARCH_FLAGS -Xswiftc -gnone --product tokpulse-statusline
swift build -c "$CONFIG" $ARCH_FLAGS -Xswiftc -gnone --product tokpulse-cli
BIN=$(swift build -c "$CONFIG" $ARCH_FLAGS -Xswiftc -gnone --show-bin-path)
APP=dist/TokPulse.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/TokPulse" "$BIN/tokpulse-statusline" "$BIN/tokpulse-cli" "$APP/Contents/MacOS/"
cp -R "$BIN/TokPulse_TokPulseCore.bundle" "$BIN/TokPulse_TokPulse.bundle" "$APP/Contents/Resources/"
if [ ! -f dist/AppIcon.icns ]; then   # all icons come from public/logo.png
  (cd .. && swift scripts/make-brand-assets.swift >/dev/null)
  iconutil -c icns dist/AppIcon.iconset -o dist/AppIcon.icns
  rm -rf dist/AppIcon.iconset
fi
cp dist/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
VERSION=$(cat ../VERSION)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TokPulse</string>
  <key>CFBundleDisplayName</key><string>序脉 TOKPULSE</string>
  <key>CFBundleIdentifier</key><string>app.tokpulse.monitor</string>
  <key>CFBundleExecutable</key><string>TokPulse</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"
echo "Built $APP"
