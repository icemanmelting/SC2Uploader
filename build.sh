#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/SC2 Uploader.app"
pkill -x SC2Uploader || true
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/"
swiftc -parse-as-library -swift-version 5 -O -target arm64-apple-macos13.0 App.swift -o "$APP/Contents/MacOS/SC2Uploader"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SC2Uploader</string>
<key>CFBundleIdentifier</key><string>local.sc2uploader</string>
<key>CFBundleName</key><string>SC2 Uploader</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4</string>
<key>CFBundleVersion</key><string>$(date +%Y.%m.%d.%H%M)</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
touch "$APP"
echo "Built: $APP"
open "$APP"
