#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=27.0
export CARGO_TARGET_DIR="$PWD/target"
mkdir -p target dist
cargo build --release --locked --lib
staging="$(mktemp -d "$PWD/target/package.XXXXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
app="$staging/MyPaste.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp resources/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
xcrun swiftc -swift-version 6 -target arm64-apple-macosx27.0 \
    -warnings-as-errors -O -whole-module-optimization -import-objc-header bridge/MyPaste.h \
    mac/*.swift target/release/libmypaste_core.a -lsqlite3 -o "$app/Contents/MacOS/MyPaste"
xcrun swift -target arm64-apple-macosx27.0 scripts/Icon.swift "$staging/AppIcon.iconset"
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$staging/AppIcon.iconset"
codesign --force --sign - --timestamp=none --options runtime "$app"
codesign --verify --deep --strict --verbose=2 "$app"
test "$(lipo -archs "$app/Contents/MacOS/MyPaste")" = "arm64"
ditto -c -k --keepParent "$app" "$staging/MyPaste-arm64.zip"
if [[ -e dist/MyPaste.app ]]; then mv dist/MyPaste.app "$staging/previous.app"; fi
mv "$app" dist/MyPaste.app
mv "$staging/MyPaste-arm64.zip" dist/MyPaste-arm64.zip
printf 'Built %s/dist/MyPaste.app\n' "$PWD"
