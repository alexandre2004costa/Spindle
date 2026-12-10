#!/bin/zsh
# Builds Spindle.app into ./build
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/Spindle.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Spindle "$APP/Contents/MacOS/Spindle"
cp Support/Info.plist "$APP/Contents/Info.plist"
[ -f Support/AppIcon.icns ] && cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Support/Footage "$APP/Contents/Resources/Footage"
codesign --force --deep --sign - "$APP"
echo "Built $APP"
