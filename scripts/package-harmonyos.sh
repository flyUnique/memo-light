#!/usr/bin/env bash
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
project="$repo/harmonyos"
mode="${1:-debug}"
case "$mode" in
    debug|release|--prepare-assets) ;;
    *)
        printf '%s\n' '用法：scripts/package-harmonyos.sh [debug|release|--prepare-assets]' >&2
        exit 2
        ;;
esac

guide="$project/entry/src/main/resources/rawfile/UserGuide"
entry_media="$project/entry/src/main/resources/base/media"
mkdir -p "$guide" "$entry_media"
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
ohpm install
(cd entry && ohpm install)
hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode="$mode" --no-daemon
shopt -s nullglob
packages=(entry/build/default/outputs/default/*.hap)
if [[ ${#packages[@]} -eq 0 ]]; then
    printf '%s\n' '构建命令结束后没有找到 entry 模块的 HAP。' >&2
    exit 1
fi
output="$repo/dist/harmonyos/$mode"
mkdir -p "$output"
for package in "${packages[@]}"; do
    cp "$package" "$output/"
    printf '%s\n' "$output/${package##*/}"
done
