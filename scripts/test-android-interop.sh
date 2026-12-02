#!/usr/bin/env bash
set -euo pipefail
umask 077

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
photo="${1:-$repo/Prototype/assets/lake.jpg}"
if [[ ! -f "$photo" || ! -r "$photo" ]]; then
    printf '%s\n' '请提供一张可读取的合成或仓库测试样张。' >&2
    exit 2
fi
photo="$(cd -- "$(dirname -- "$photo")" && pwd -P)/$(basename -- "$photo")"
mkdir -p "$repo/.build"
work="$(mktemp -d "$repo/.build/android-interop.XXXXXX")"
export MEMOLIGHT_ANDROID_INTEROP_DIR="$work"
export MEMOLIGHT_ANDROID_INTEROP_PHOTO="$photo"

cd "$repo"
case "${MEMOLIGHT_ANDROID_INTEROP_HOST:-swift}" in
    android)
        swift build --build-tests
        "$repo/android/gradlew" -p "$repo/android" -PprotocolOnly :protocol:test \
            --tests com.memolight.protocol.AndroidHostInteropTest --rerun-tasks > "$work/kotlin.log" 2>&1 &
        host_log="$work/kotlin.log"
        ;;
    swift)
        swift test --filter kotlinClientCanRejectSendReceiveAndReplay > "$work/mac.log" 2>&1 &
        host_log="$work/mac.log"
        ;;
    *)
        printf '%s\n' 'MEMOLIGHT_ANDROID_INTEROP_HOST 可选 swift 或 android。' >&2
        exit 2
        ;;
esac
host_pid=$!
cleanup() {
    if kill -0 "$host_pid" 2>/dev/null; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -f -- "$work/invitation" "$work/host-verification"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 180; attempt++)); do
    if [[ -f "$work/invitation" ]]; then break; fi
    if ! kill -0 "$host_pid" 2>/dev/null; then
        cat "$host_log"
        exit 1
    fi
    sleep 0.5
done
if [[ ! -f "$work/invitation" ]]; then
    cat "$host_log"
    exit 1
fi
if [[ "${MEMOLIGHT_ANDROID_INTEROP_HOST:-swift}" == "android" ]]; then
    swift test --skip-build --filter swiftClientCanRejectSendReceiveAndReplayWithAndroidHost
else
    "$repo/android/gradlew" -p "$repo/android" -PprotocolOnly :protocol:test \
        --tests com.memolight.protocol.MacInteropTest --rerun-tasks
fi
wait "$host_pid"
cat "$host_log"
printf '互通记录目录：%s\n' "$work"
