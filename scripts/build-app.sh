#!/bin/bash
# Builds "Zoom Chat Archive.app" (ad-hoc signed) into ./build/
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product ZoomChatArchive
swift build -c release --product zca
APP="build/Zoom Chat Archive.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ZoomChatArchive "$APP/Contents/MacOS/ZoomChatArchive"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp .build/release/zca build/zca
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --verbose=1 "$APP"
echo "Built: $APP"
echo "CLI:   build/zca"
echo "Install: move the app to /Applications (needed for 'Start at login'), then open it."
