#!/usr/bin/env bash
# Build an APK with the repository's pinned Android toolchain.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
case "${1:-debug}" in
    debug) task=assembleDebug; output=debug/app-debug.apk ;;
    release) task=assembleRelease; output=release/app-release-unsigned.apk ;;
    *) printf '%s\n' '用法：scripts/package-android.sh [debug|release]' >&2; exit 2 ;;
esac
"$repo/android/gradlew" -p "$repo/android" ":app:$task"
apk="$repo/android/app/build/outputs/apk/$output"
test -f "$apk"
printf '%s\n' "$apk"
