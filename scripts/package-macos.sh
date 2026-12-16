#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
用法：scripts/package-macos.sh [输出目录]

生成 Release 通用版 .xcarchive 和包含 光影拾记.app 的 ZIP。
默认输出到仓库的 dist/macos/。
使用 Developer ID Application 签名时设置 MEMOLIGHT_MAC_SIGN_IDENTITY。
另外设置 MEMOLIGHT_MAC_NOTARY_PROFILE 后，会提交给 Apple 公证并装订凭证。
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

identity="${MEMOLIGHT_MAC_SIGN_IDENTITY:-}"
profile="${MEMOLIGHT_MAC_NOTARY_PROFILE:-}"
if [[ "$identity" == - || ( -n "$profile" && -z "$identity" ) ]]; then
    printf '%s\n' '正式签名或公证需要设置 Developer ID Application 签名身份。' >&2
    exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${1:-$repo_root/dist/macos}"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
run_dir="$(mktemp -d "$output_dir/光影拾记-macOS.XXXXXX")"
archive="$run_dir/光影拾记.xcarchive"
zip="$run_dir/光影拾记-macOS.zip"

signing_args=(CODE_SIGN_IDENTITY=-)
if [[ -n "$identity" ]]; then
    signing_args=(
        CODE_SIGN_STYLE=Manual
        "CODE_SIGN_IDENTITY=$identity"
        ENABLE_HARDENED_RUNTIME=YES
        'OTHER_CODE_SIGN_FLAGS=$(inherited) --timestamp'
    )
fi

xcodebuild -project "$repo_root/Memolight.xcodeproj" \
    -scheme 'Memolight Mac' -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$archive" \
    -derivedDataPath "$repo_root/.build/packaging-macos" \
    -disableAutomaticPackageResolution \
    "OTHER_CFLAGS=\$(inherited) \"-ffile-prefix-map=$repo_root=.\"" \
    'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO "${signing_args[@]}" archive

app="$archive/Products/Applications/光影拾记.app"
if [[ ! -f "$archive/Info.plist" || ! -f "$app/Contents/MacOS/Memolight" ]]; then
    printf '%s\n' 'Mac 归档中缺少 光影拾记.app。' >&2
    exit 1
fi

architectures="$(xcrun lipo -archs "$app/Contents/MacOS/Memolight")"
if [[ " $architectures " != *" arm64 "* || " $architectures " != *" x86_64 "* ]]; then
    printf 'Mac 归档缺少预期架构。本次构建包含 %s。\n' "$architectures" >&2
    exit 1
fi
codesign --verify --deep --strict --all-architectures "$app"
if [[ -n "$identity" ]]; then
    for arch in arm64 x86_64; do
        details="$(codesign --display --verbose=4 --arch "$arch" "$app" 2>&1)"
        if ! grep -q '^Authority=Developer ID Application:' <<< "$details" ||
            ! grep -q '^Timestamp=' <<< "$details" ||
            ! grep -q 'flags=.*runtime' <<< "$details"; then
            printf '请检查 %s 的 Developer ID 签名、时间戳和强化运行时。\n' "$arch" >&2
            exit 1
        fi
    done
fi

if [[ -n "$profile" ]]; then
    submission="$run_dir/notary-submission.zip"
    result="$run_dir/notary-result.plist"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$submission"
    xcrun notarytool submit "$submission" --keychain-profile "$profile" --wait --output-format plist > "$result"
    if [[ "$(plutil -extract status raw "$result")" != Accepted ]]; then
        printf '公证未通过，请查看提交结果：%s\n' "$result" >&2
        exit 1
    fi
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    codesign --verify --deep --strict --all-architectures "$app"
    spctl --assess --type execute "$app"
    rm -f -- "$submission"
    printf '%s\n' 'Apple 公证、凭证装订和系统验证通过。'
elif [[ -n "$identity" ]]; then
    printf '%s\n' '已使用 Developer ID 签名，尚未公证。'
else
    printf '%s\n' '仅使用本机临时签名，尚未公证。'
fi
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
printf '\n归档：%s\nZIP：%s\n' "$archive" "$zip"
