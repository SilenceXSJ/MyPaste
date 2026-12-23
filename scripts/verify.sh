#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:---local}"
if [[ $# -gt 1 || ( "$mode" != --local && "$mode" != --distribution ) ]]; then
    echo 'Usage: scripts/verify.sh [--local | --distribution]' >&2
    exit 2
fi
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
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "0.4.2"
test "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" = "6"
test -s "$app/Contents/Resources/AppIcon.icns"
printf 'PASS ZIP integrity, executable, architecture, minimum macOS and icon\n'
# codesign checks integrity only. A downloaded app must additionally pass
# policy inspection, including the notarization ticket in the final ZIP.
if [[ "$mode" == --distribution ]]; then
    syspolicy_check distribution "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=4 "$app"
    printf 'PASS distribution policy, stapled ticket and Gatekeeper\n'
else
    printf 'LOCAL ONLY: this test does not certify a downloaded ZIP. Use --distribution for Gatekeeper checks.\n'
fi
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -warnings-as-errors \
    tests/ReleaseSmoke.swift -o "$work/release-smoke"
"$work/release-smoke" "$app"
"$work/release-smoke" "$app" --onboarding
