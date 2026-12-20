#!/bin/bash
# Compare code identities without inspecting or changing privacy settings.
set -euo pipefail
if [[ $# -ne 2 ]]; then
    echo 'Usage: scripts/check-upgrade.sh installed.app candidate.app' >&2
    exit 2
fi
installed="$1"
candidate="$2"
for app in "$installed" "$candidate"; do
    if [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != local.xsj.MyPaste ]] ||
       ! codesign --verify --strict "$app"; then
        echo "无法验证 MyPaste 应用包 $app" >&2
        exit 2
    fi
done
# codesign prefixes implicit designated requirements with a comment marker.
requirement="$(codesign --display -r- "$installed" 2>&1 | sed -nE 's/^#? ?designated => //p')"
if [[ -z "$requirement" ]] || ! codesign --verify -R="$requirement" "$installed"; then
    echo '无法确认已安装版本的代码签名要求。' >&2
    exit 2
fi
if codesign --verify -R="$requirement" "$candidate" 2>/dev/null; then
    echo '新版符合已安装版本的签名要求。具体目标应用的授权仍由 macOS 决定。'
else
    echo '新版签名与已安装版本不匹配。升级后即使旧授权仍显示已开启，单击也可能只会复制。' >&2
    echo '若遇到此问题，请在「系统与 App 保护覆盖」中移除旧 MyPaste，再添加 /Applications/MyPaste.app 并确认允许控制所有 App。' >&2
    exit 1
fi
