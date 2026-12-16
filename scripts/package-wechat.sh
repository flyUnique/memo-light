#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/.build/wechat"
target="$PWD/wechat/miniprogram"
sdk="${WASI_SDK_PATH:-$work/wasi-sdk-35.0-arm64-macos}"
mkdir -p "$work"
fetch() {
    local url="$1" archive="$work/$2" hash="$3"
    if [[ ! -f "$archive" ]]; then
        curl -fsSL --retry 2 "$url" -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    echo "$hash  $archive" | shasum -a 256 -c -
    tar -xf "$archive" -C "$work"
}
if [[ ! -x "$sdk/bin/clang" ]]; then
    if [[ -n "${WASI_SDK_PATH:-}" || "$(uname -sm)" != "Darwin arm64" ]]; then
        echo '请用 WASI_SDK_PATH 指定 wasi-sdk 35 的安装目录。' >&2
        exit 1
    fi
    fetch https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-35/wasi-sdk-35.0-arm64-macos.tar.gz wasi.tar.gz \
        257b6c4cf1fa06006418c59e7c53a5ccf7d7020a8f18698ddef5550c17db3109
fi
fetch https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-3.6.8/mbedtls-3.6.8.tar.bz2 tls.tar.bz2 \
    bc54b818e87f49c0b3281dd85d24adaede0e63b4e822e3fbd49c005a38b9595b
tls="$work/mbedtls-3.6.8"
"$sdk/bin/clang" -Oz -mcpu=mvp -mexec-model=reactor -Wl,--strip-all,-z,stack-size=262144 \
    -I"$PWD/wechat/tls" -I"$tls/include" -I"$tls/library" '-DMBEDTLS_CONFIG_FILE="config.h"' \
    wechat/tls/client.c "$tls"/library/*.c -o "$work/tls.wasm"
cp "$work/tls.wasm" "$target/tls.wasm"
cp "$tls/LICENSE" "$target/mbedtls-license.txt"
cp Apps/Assets.xcassets/MemolightLandscape.imageset/hero.jpg "$target/hero.jpg"
node scripts/wechat-worker.mjs
printf '请用微信开发者工具导入 %s/wechat\n' "$PWD"

# Ship only the importable project. Never archive DevTools state, previous package files or signing material.
mkdir -p dist/wechat
staging="$(mktemp -d "$work/package.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
(
    cd wechat
    node - "$staging" <<'JS'
const fs = require('node:fs');
const project = require('./project.config.json');
if (process.env.WECHAT_APP_ID) {
    if (!/^wx[a-fA-F0-9]{16}$/.test(process.env.WECHAT_APP_ID)) throw new Error('Invalid WECHAT_APP_ID');
    project.appid = process.env.WECHAT_APP_ID;
}
fs.writeFileSync(process.argv[2] + '/project.config.json', JSON.stringify(project, null, 2) + '\n');
JS
    for file in miniprogram/{app.js,app.json,theme.json,hero.jpg,tls.wasm,mbedtls-license.txt,connection.js,invitation.js,library.js} \
        miniprogram/workers/{index,runtime,transfer,transport}.js miniprogram/pages/backup/index.{js,wxml,wxss}; do
        mkdir -p "$staging/$(dirname "$file")"
        cp "$file" "$staging/$file"
    done
)
archive="$PWD/dist/wechat/光影拾记-微信小程序.zip"
(cd "$staging" && zip -q -X -r "$work/$(basename "$staging").zip" project.config.json miniprogram)
mv "$staging.zip" "$archive"
unzip -tq "$archive"
