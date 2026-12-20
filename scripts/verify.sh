#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p target
work="$(mktemp -d "$PWD/target/verify.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
ditto -x -k dist/MyPaste-arm64.zip "$work"
app="$work/MyPaste.app"
bin="$app/Contents/MacOS/MyPaste"
codesign --verify --strict --deep --verbose=2 "$app"
cmp dist/MyPaste.app/Contents/MacOS/MyPaste "$bin"
test "$(lipo -archs "$bin")" = "arm64"
test "$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")" = "27.3"
test -s "$app/Contents/Resources/AppIcon.icns"
printf 'PASS ZIP signature, executable, architecture, minimum macOS and icon\n'
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -warnings-as-errors \
    tests/ReleaseSmoke.swift -o "$work/release-smoke"
"$work/release-smoke" "$bin"
