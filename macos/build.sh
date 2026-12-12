#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d /private/tmp/mouse-battery-build.XXXXXX)
app="$build_dir/MouseBatteryTray.app"
mkdir -p "$app/Contents/MacOS" dist
cp macos/Info.plist "$app/Contents/Info.plist"
swiftc -O -module-cache-path "$build_dir/modules" -target arm64-apple-macosx12.0 macos/main.swift -o "$app/Contents/MacOS/MouseBatteryTray"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto --norsrc --noextattr "$app" dist/MouseBatteryTray.app
ditto -c -k --norsrc --noextattr --keepParent "$app" dist/MouseBatteryTray-macOS-arm64.zip
printf 'Built dist/MouseBatteryTray.app and dist/MouseBatteryTray-macOS-arm64.zip\n'
