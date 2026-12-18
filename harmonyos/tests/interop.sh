#!/usr/bin/env bash
set -euo pipefail
umask 077

cd "$(dirname "$0")/../.."
mkdir -p .build
host="${1:-swift}"
export MEMOLIGHT_HARMONY_INTEROP_HOST="$host"
work="$(mktemp -d "$PWD/.build/harmony-interop.XXXXXX")"
export MEMOLIGHT_ANDROID_INTEROP_DIR="$work"
photo="${2:-$PWD/Prototype/assets/lake.jpg}"
export MEMOLIGHT_ANDROID_INTEROP_PHOTO="$(cd "$(dirname "$photo")" && pwd)/$(basename "$photo")"
test -r "$MEMOLIGHT_ANDROID_INTEROP_PHOTO"
unset MEMOLIGHT_ANDROID_INTEROP_CHANNEL MEMOLIGHT_ANDROID_INTEROP_HOST

case "$host" in
    swift)
        swift build --build-tests
        swift test --skip-build --filter kotlinClientCanRejectSendReceiveAndReplay > "$work/host.log" 2>&1 &
        ;;
    android)
        android/gradlew -p android -PprotocolOnly :protocol:test --rerun-tasks \
            --tests com.memolight.protocol.AndroidHostInteropTest > "$work/host.log" 2>&1 &
        ;;
    *) printf '%s\n' '用法：harmonyos/tests/interop.sh [swift|android] [图片路径]' >&2; exit 2 ;;
esac
host_pid=$!
cleanup() {
    if kill -0 "$host_pid" 2>/dev/null; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -f "$work/invitation"
}
trap cleanup EXIT
for ((attempt = 0; attempt < 300; attempt++)); do
    if [[ -f "$work/invitation" ]]; then break; fi
    if ! kill -0 "$host_pid" 2>/dev/null; then
        cat "$work/host.log"
        exit 1
    fi
    sleep 0.1
done
if [[ ! -f "$work/invitation" ]]; then
    cat "$work/host.log"
    exit 1
fi
if ! node --test --test-name-pattern 'host exchanges' harmonyos/tests/protocol.test.mjs; then
    cat "$work/host.log"
    exit 1
fi
if ! wait "$host_pid"; then
    cat "$work/host.log"
    exit 1
fi
cat "$work/host.log"
printf '互通记录目录：%s\n' "$work"
