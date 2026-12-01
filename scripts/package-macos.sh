#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
用法：scripts/package-macos.sh [输出目录]

生成 Release 通用版 .xcarchive 和包含 Memolight.app 的 ZIP。
默认输出到仓库的 dist/macos/。
如需使用 Developer ID 签名，设置 MEMOLIGHT_MAC_SIGN_IDENTITY。
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
    usage >&2
    exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${1:-$repo_root/dist/macos}"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
run_dir="$(mktemp -d "$output_dir/Memolight-macOS.XXXXXX")"
archive="$run_dir/Memolight.xcarchive"
zip="$run_dir/Memolight-macOS.zip"

signing_args=(CODE_SIGN_IDENTITY=-)
if [[ -n "${MEMOLIGHT_MAC_SIGN_IDENTITY:-}" ]]; then
    signing_args=(
        CODE_SIGN_STYLE=Manual
        "CODE_SIGN_IDENTITY=$MEMOLIGHT_MAC_SIGN_IDENTITY"
        ENABLE_HARDENED_RUNTIME=YES
    )
fi

xcodebuild -project "$repo_root/Memolight.xcodeproj" \
    -scheme 'Memolight Mac' -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$archive" \
    -derivedDataPath "$repo_root/.build/packaging-macos" \
    -disableAutomaticPackageResolution \
    'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO "${signing_args[@]}" archive

app="$archive/Products/Applications/Memolight.app"
if [[ ! -f "$archive/Info.plist" || ! -f "$app/Contents/MacOS/Memolight" ]]; then
    printf '%s\n' 'Mac 归档中缺少 Memolight.app。' >&2
    exit 1
fi

architectures="$(xcrun lipo -archs "$app/Contents/MacOS/Memolight")"
if [[ " $architectures " != *" arm64 "* || " $architectures " != *" x86_64 "* ]]; then
    printf 'Mac 归档缺少预期架构。本次构建包含 %s。\n' "$architectures" >&2
    exit 1
fi
codesign --verify --strict "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
printf '\n归档：%s\nZIP：%s\n' "$archive" "$zip"
