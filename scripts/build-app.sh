#!/bin/bash
# Builds dist/AgentRelay.app from source. Needs only Xcode; downloads nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=1.0.0
APP=dist/AgentRelay.app
swift build -c release --product AgentRelay -j 2
BIN="$(swift build -c release --show-bin-path)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AgentRelay" "$APP/Contents/MacOS/"
cp -R Sources/RelayCore/Resources/en.lproj Sources/RelayCore/Resources/ru.lproj "$APP/Contents/Resources/"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swift scripts/icon.swift "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.agentrelay.app</string>
<key>CFBundleName</key><string>AgentRelay</string>
<key>CFBundleExecutable</key><string>AgentRelay</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>ru</string></array>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# Signed for this Mac only. Sharing it with others would need a Developer ID and notarization.
codesign --force --options runtime --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
