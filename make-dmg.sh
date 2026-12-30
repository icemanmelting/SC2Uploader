#!/bin/bash
# Builds the app, then packages it as SC2Uploader-<version>.dmg next to this script.
set -e
cd "$(dirname "$0")"
bash build.sh
APP="$HOME/Applications/SC2 Uploader.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "SC2 Uploader" -srcfolder "$STAGE" -ov -format UDZO "SC2Uploader-$VERSION.dmg"
echo "Created: $PWD/SC2Uploader-$VERSION.dmg"
