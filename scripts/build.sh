#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=27.0
export CARGO_TARGET_DIR="$PWD/target"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --app-only ) ]]; then
    echo 'Usage: scripts/build.sh [--app-only]' >&2
    exit 2
fi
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
identity="${MYPASTE_SIGN_IDENTITY:-}"
store="$HOME/Library/Application Support/MyPasteSigning"
options=(--timestamp=none)
if [[ -n "$identity" ]]; then
    if [[ "$identity" != "-" ]]; then options=(--timestamp); fi
elif [[ -d "$store" ]]; then
    # A configured local identity must never silently fall back to ad hoc.
    identity="$(cat "$store/identity.sha1")"
    [[ "$identity" =~ ^[A-F0-9]{40}$ ]] || { echo '本机签名标识无效' >&2; exit 1; }
    options+=(--keychain "$HOME/Library/Keychains/login.keychain-db")
    echo '使用已固定的 MyPaste 本机签名，仅供本机使用。'
else
    identity=-
    echo '建议在首次安装前运行 ./scripts/setup-signing.sh 配置固定本机签名。' >&2
fi
codesign --force --sign "$identity" "${options[@]}" --options runtime "$app"
if [[ -z "${MYPASTE_SIGN_IDENTITY:-}" && "$identity" != "-" ]]; then
    codesign --verify -R="identifier \"local.xsj.MyPaste\" and certificate leaf = H\"$identity\"" "$app"
fi
codesign --verify --deep --strict --verbose=2 "$app"
test "$(lipo -archs "$app/Contents/MacOS/MyPaste")" = "arm64"
if [[ -d /Applications/MyPaste.app ]]; then
    # A change of identity is expected with ad hoc signing. Warn before an
    # upgrade without blocking a local build or resetting any system grant.
    ./scripts/check-upgrade.sh /Applications/MyPaste.app "$app" || {
        if [[ $? -ne 1 ]]; then echo '未能完成升级前的签名对比，请在安装前手动核对。' >&2; fi
    }
fi
if [[ "${1:-}" != --app-only ]]; then
    ditto -c -k --keepParent "$app" "$staging/MyPaste-arm64.zip"
fi
if [[ -e dist/MyPaste.app ]]; then mv dist/MyPaste.app "$staging/previous.app"; fi
mv "$app" dist/MyPaste.app
if [[ "${1:-}" != --app-only ]]; then
    mv "$staging/MyPaste-arm64.zip" dist/MyPaste-arm64.zip
fi
if [[ "$identity" == "-" ]]; then
    printf 'LOCAL BUILD: ad hoc signature only. Use the app built here. Downloaded ZIPs may be blocked by Gatekeeper.\n'
fi
printf 'Built %s/dist/MyPaste.app\n' "$PWD"
