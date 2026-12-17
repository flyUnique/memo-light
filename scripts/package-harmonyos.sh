#!/usr/bin/env bash
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
project="$repo/harmonyos"
mode="${1:-debug}"
usage() {
    printf '%s\n' '用法：scripts/package-harmonyos.sh [debug|release|--prepare-assets] 或 scripts/package-harmonyos.sh signed <签名目录> <别名>' >&2
    exit 2
}
if [[ "$mode" == signed ]]; then
    [[ $# == 3 && -d "$2" && "$3" =~ ^[a-zA-Z0-9._-]+$ ]] || usage
    keys="$(cd -- "$2" && pwd -P)"
    for suffix in p12 cer p7b; do
        [[ -s "$keys/$3.$suffix" ]] || { echo "缺少签名文件 $3.$suffix" >&2; exit 2; }
    done
elif (( $# > 1 )) || [[ "$mode" != debug && "$mode" != release && "$mode" != --prepare-assets ]]; then
    usage
fi

guide="$project/entry/src/main/resources/rawfile/UserGuide"
entry_media="$project/entry/src/main/resources/base/media"
mkdir -p "$guide" "$entry_media"
cp "$repo/Apps/Assets.xcassets/MemolightLandscape.imageset/hero.jpg" "$entry_media/pairing_hero.jpg"
cp "$project/AppScope/resources/base/media/app_icon.png" "$entry_media/app_icon.png"
cp "$repo/docs/user-guide.html" "$repo/docs/user-guide.css" "$guide/"
cp -R "$repo/docs/guide-images" "$repo/docs/previews" "$guide/"
if [[ "$mode" == --prepare-assets ]]; then
    exit
fi

deveco="${DEVECO_STUDIO_HOME:-/Applications/DevEco-Studio.app/Contents}"
if [[ -x "$deveco/tools/hvigor/bin/hvigorw" ]]; then
    export PATH="$deveco/tools/hvigor/bin:$deveco/tools/ohpm/bin:$deveco/tools/node/bin:$PATH"
    export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$deveco/sdk}"
fi
if ! command -v hvigorw >/dev/null 2>&1; then
    printf '%s\n' '找不到 hvigorw。请安装 DevEco Studio，或通过 PATH 指向官方命令行工具。' >&2
    exit 2
fi
if ! command -v ohpm >/dev/null 2>&1; then
    printf '%s\n' '找不到 ohpm。请安装 DevEco Studio，或通过 PATH 指向官方命令行工具。' >&2
    exit 2
fi
if ! perl -MFindBin -MIPC::Cmd -e 1 2>/dev/null; then
    printf '%s\n' '构建鸿蒙传输 TLS 模块需要完整的 Perl 安装，包含 FindBin 和 IPC::Cmd。' >&2
    exit 2
fi
native_make="$(command -v gmake || command -v make || true)"
if [[ -z "$native_make" ]] || [[ "$("$native_make" --version 2>/dev/null)" != *'GNU Make'* ]]; then
    printf '%s\n' '构建鸿蒙传输 TLS 模块需要 GNU Make，请让 gmake 或 make 可通过 PATH 找到。' >&2
    exit 2
fi
if [[ -n "${MEMOLIGHT_OPENSSL_ARCHIVE:-}" ]]; then
    if [[ ! -f "$MEMOLIGHT_OPENSSL_ARCHIVE" ]]; then
        printf '%s\n' 'MEMOLIGHT_OPENSSL_ARCHIVE 指定的 OpenSSL 源码压缩包不存在。' >&2
        exit 2
    fi
    export MEMOLIGHT_OPENSSL_ARCHIVE="$(cd -- "$(dirname -- "$MEMOLIGHT_OPENSSL_ARCHIVE")" && pwd -P)/$(basename -- "$MEMOLIGHT_OPENSSL_ARCHIVE")"
fi

cd "$project"
output="$repo/dist/harmonyos/$mode"
if [[ "$mode" == signed ]]; then
    signer="${DEVECO_SDK_HOME:?请设置 DEVECO_SDK_HOME}/default/openharmony/toolchains/lib/hap-sign-tool.jar"
    [[ -f "$signer" ]] || { echo '未找到 SDK 中的 hap-sign-tool.jar。' >&2; exit 2; }
    umask 077
    mkdir -p "$repo/dist/harmonyos"
    stage="$(mktemp -d "$repo/dist/harmonyos/.signing.XXXXXXXX")"
    trap 'rm -rf -- "$stage"' EXIT
fi

# Only the signing tool may read the password from stdin.
ohpm install </dev/null
(cd entry && ohpm install) </dev/null
if [[ "$mode" == debug ]]; then
    hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode=debug --no-daemon </dev/null
    shopt -s nullglob
    packages=(entry/build/default/outputs/default/*.hap)
    (( ${#packages[@]} )) || { echo '没有找到调试 HAP。' >&2; exit 1; }
else
    hvigorw assembleApp --mode project -p product=production -p buildMode=release --no-daemon </dev/null
    packages=(entry/build/production/outputs/default/entry-default-unsigned.hap
              build/outputs/production/harmonyos-production-unsigned.app)
fi
for package in "${packages[@]}"; do
    [[ -s "$package" ]] || { echo "缺少构建产物 ${package##*/}" >&2; exit 1; }
done
if [[ "$mode" == signed ]]; then
    java -cp "$signer" "$repo/scripts/SignHarmonyOS.java" "$keys/$3" "$stage" "${packages[@]}"
    (cd "$stage" && shasum -a 256 Memolight-signed.app Memolight-signed.hap > SHA256SUMS)
    packages=("$stage/Memolight-signed.hap" "$stage/Memolight-signed.app" "$stage/SHA256SUMS")
fi
mkdir -p "$output"
for package in "${packages[@]}"; do
    if [[ "$mode" == signed ]]; then
        mv "$package" "$output/"
    else
        cp "$package" "$output/"
    fi
    printf '%s\n' "$output/${package##*/}"
done
