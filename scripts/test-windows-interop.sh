#!/usr/bin/env bash
set -euo pipefail
umask 077

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo"
mode="${1:-swift}"
case "$mode" in
    swift|windows) ;;
    *) printf '用法：scripts/test-windows-interop.sh [swift|windows]\n' >&2; exit 2 ;;
esac

mkdir -p .build
work="$(mktemp -d "$PWD/.build/windows-interop.XXXXXX")"
export MEMOLIGHT_WINDOWS_INTEROP_MODE="$mode"
export MEMOLIGHT_ANDROID_INTEROP_DIR="$work"
export MEMOLIGHT_ANDROID_INTEROP_PHOTO="$PWD/Prototype/assets/lake.jpg"
export MEMOLIGHT_ANDROID_INTEROP_CHANNEL="${MEMOLIGHT_ANDROID_INTEROP_CHANNEL:-lan-device}"
unset MEMOLIGHT_ANDROID_INTEROP_HOST
gradle_test=(android/gradlew -p android -PwindowsOnly --project-cache-dir "$work/gradle-cache"
    :windows:test --tests com.memolight.desktop.pairing.DesktopSwiftInteropTest --rerun)

fail() {
    printf '%s\n本机验证日志：%s\n' "$1" "$work" >&2
    exit 1
}
swift build --build-tests > "$work/build.log" 2>&1 || fail 'Swift 互通测试构建失败。'
if [[ "$mode" == swift ]]; then
    swift test --skip-build --filter kotlinClientCanRejectSendReceiveAndReplay > "$work/host.log" 2>&1 &
    client=("${gradle_test[@]}")
else
    export MEMOLIGHT_ANDROID_INTEROP_HOST=android
    "${gradle_test[@]}" > "$work/host.log" 2>&1 &
    client=(swift test --skip-build --filter swiftClientCanRejectSendReceiveAndReplayWithAndroidHost)
fi
host_pid=$!
cleanup() {
    if kill -0 "$host_pid" 2>/dev/null; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -f -- "$work/invitation"
}
trap cleanup EXIT
for ((attempt = 0; attempt < 450; attempt++)); do
    if [[ -f "$work/invitation" ]]; then break; fi
    if ! kill -0 "$host_pid" 2>/dev/null; then fail '邀请端在发布邀请前退出。'; fi
    sleep 0.1
done
[[ -f "$work/invitation" ]] || fail '等待互通邀请超时。'
"${client[@]}" > "$work/client.log" 2>&1 || fail '加入端互通测试失败。'
wait "$host_pid" || fail '邀请端互通测试失败。'
printf 'Windows JVM 适配器与 Swift 互通通过（%s 邀请）。\n本机验证日志：%s\n' "$mode" "$work"
