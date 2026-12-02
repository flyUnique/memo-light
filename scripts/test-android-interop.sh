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
swift test --filter kotlinClientCanRejectSendReceiveAndReplay > "$work/mac.log" 2>&1 &
host_pid=$!
cleanup() {
    if kill -0 "$host_pid" 2>/dev/null; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -f -- "$work/invitation"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 180; attempt++)); do
    if [[ -f "$work/invitation" ]]; then break; fi
    if ! kill -0 "$host_pid" 2>/dev/null; then
        cat "$work/mac.log"
        exit 1
    fi
    sleep 0.5
done
if [[ ! -f "$work/invitation" ]]; then
    cat "$work/mac.log"
    exit 1
fi
"$repo/android/gradlew" -p "$repo/android" -PprotocolOnly :protocol:test \
    --tests com.memolight.protocol.MacInteropTest --rerun-tasks
wait "$host_pid"
cat "$work/mac.log"
printf '互通记录目录：%s\n' "$work"
