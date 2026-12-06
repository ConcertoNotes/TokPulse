#!/bin/bash
# Builds a universal TokPulse.app and wraps it in a compressed DMG with an /Applications shortcut.
#   → macos/dist/TOKPULSE-<version>-macOS-universal.dmg
set -euo pipefail
cd "$(dirname "$0")/.."
UNIVERSAL=1 ./scripts/build-app.sh
VERSION=$(cat ../VERSION)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R dist/TokPulse.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="dist/TOKPULSE-$VERSION-macOS-universal.dmg"
rm -f "$DMG"
hdiutil create -volname "TOKPULSE $VERSION" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null
shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo "Packaged $DMG ($(du -h "$DMG" | cut -f1))"
