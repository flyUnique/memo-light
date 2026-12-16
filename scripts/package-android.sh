#!/usr/bin/env bash
# Build an APK with the repository's pinned Android toolchain.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
usage() {
    printf '%s\n' '用法：scripts/package-android.sh [debug|release] 或 scripts/package-android.sh signed <密钥库> <别名>' >&2
    exit 2
}
mode="${1:-debug}"
if [[ "$mode" == signed ]]; then
    [[ $# == 3 && -f "$2" && -n "$3" ]] || usage
    for tool in zipalign apksigner; do
        command -v "$tool" >/dev/null || { echo "请将 Android SDK Build-Tools 加入 PATH，缺少 $tool。" >&2; exit 2; }
    done
elif (( $# > 1 )); then
    usage
fi

case "$mode" in
    debug) task=assembleDebug; output=debug/app-debug.apk ;;
    release|signed) task=assembleRelease; output=release/app-release-unsigned.apk ;;
    *) usage ;;
esac
"$repo/android/gradlew" -p "$repo/android" ":app:$task" </dev/null
apk="$repo/android/app/build/outputs/apk/$output"
test -f "$apk"
if [[ "$mode" == signed ]]; then
    # Only apksigner reads the password. Keep failed or unverified output out of dist.
    zipalign -c -P 16 4 "$apk"
    mkdir -p "$repo/dist/android"
    stage="$(mktemp -d "$repo/dist/android/.signing.XXXXXXXX")"
    trap 'rm -rf -- "$stage"' EXIT
    apksigner sign --ks "$2" --ks-key-alias "$3" --ks-pass stdin \
        --v4-signing-enabled false --out "$stage/app-release.apk" "$apk"
    apksigner verify --verbose --print-certs "$stage/app-release.apk"
    zipalign -c -P 16 4 "$stage/app-release.apk"
    apk="$repo/dist/android/app-release.apk"
    mv "$stage/app-release.apk" "$apk"
fi
printf '%s\n' "$apk"
