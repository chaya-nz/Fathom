#!/bin/bash
# Builds dist/Fathom.app (universal when possible) and dist/Fathom-<version>.dmg.
# Signs ad hoc unless SIGN_IDENTITY is set (e.g. "Developer ID Application: …").
set -euo pipefail
cd "$(dirname "$0")/.."
ARCHS="${ARCHS:---arch arm64 --arch x86_64}"
swift build -c release --product Fathom $ARCHS
BIN="$(swift build -c release --product Fathom $ARCHS --show-bin-path)/Fathom"
APP=dist/Fathom.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Fathom"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
TMP=$(mktemp -d); swift Packaging/make-icon.swift "$TMP/AppIcon.iconset" >/dev/null
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"; rm -rf "$TMP"
codesign --force --options runtime --timestamp=none -s "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --verbose=2 "$APP"
VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Packaging/Info.plist)
rm -f "dist/Fathom-$VER.dmg"
STAGE=$(mktemp -d); cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -volname Fathom -srcfolder "$STAGE" -ov -format UDZO "dist/Fathom-$VER.dmg" >/dev/null; rm -rf "$STAGE"
lipo -info "$APP/Contents/MacOS/Fathom"
echo "Built $APP and dist/Fathom-$VER.dmg"
