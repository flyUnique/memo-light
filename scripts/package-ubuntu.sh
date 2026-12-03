#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

if (( $# > 1 )); then
    fail '用法：scripts/package-ubuntu.sh [输出目录]'
fi
[[ "$(uname -s)" == Linux && -r /etc/os-release ]] || fail '请在 Ubuntu 24.04 LTS 上构建安装包。'
source /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] || fail '请在 Ubuntu 24.04 LTS 上构建安装包。'
[[ "$(dpkg --print-architecture)" == amd64 && "$(uname -m)" == x86_64 ]] || fail '请使用 Ubuntu amd64 构建环境。'

[[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/jpackage" ]] || fail '请将 JAVA_HOME 指向包含 jpackage 的 JDK 21。'
case "$("$JAVA_HOME/bin/jpackage" --version)" in
    21|21.*|21-*) ;;
    *) fail '请使用 JDK 21。' ;;
esac
for command in fakeroot dpkg-deb unzip; do
    command -v "$command" >/dev/null || fail "缺少构建工具 $command。"
done

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${1:-"$repo/dist"}"
bridge="$repo/desktop/native/linux/NearbyBridge"
install -Dm 0644 -- "$bridge" "$repo/desktop/build/nativeResources/linux/NearbyBridge"

"$repo/android/gradlew" -p "$repo/android" -PdesktopOnly :desktop:test :desktop:packageDeb

shopt -s nullglob
packages=("$repo"/desktop/build/compose/binaries/main/deb/*.deb)
(( ${#packages[@]} == 1 )) || fail '应生成一个 .deb 安装包。'
package="${packages[0]}"
[[ "$(dpkg-deb --field "$package" Package)" == memolight ]] || fail '安装包名称应为 memolight。'
[[ "$(dpkg-deb --field "$package" Architecture)" == amd64 ]] || fail '安装包架构应为 amd64。'
package_dependencies="$(dpkg-deb --field "$package" Depends)"
[[ "$package_dependencies" == *heif-thumbnailer* && "$package_dependencies" == *libheif-plugin-libde265* ]] ||
    fail '安装包缺少 HEIC 缩略图依赖。'

staging="$(mktemp -d)"
trap 'rm -rf -- "$staging"' EXIT
dpkg-deb --extract "$package" "$staging"
app_dir="$staging/opt/memolight"
[[ -x "$app_dir/bin/Memolight" ]] || fail '安装包缺少应用启动器。'
[[ -f "$app_dir/lib/runtime/lib/modules" ]] || fail '安装包缺少 Java 运行时。'
bundled_bridge="$app_dir/lib/app/resources/NearbyBridge"
[[ -r "$bundled_bridge" ]] && cmp -s -- "$bridge" "$bundled_bridge" || fail '安装包缺少有效的蓝牙辅助程序。'

guide_jar=
for jar in "$app_dir"/lib/app/*.jar; do
    if unzip -Z1 "$jar" | grep -Fx 'UserGuide/user-guide.html' >/dev/null; then
        guide_jar="$jar"
        break
    fi
done
[[ -n "$guide_jar" ]] || fail '安装包缺少离线使用指南。'
unzip -q "$guide_jar" 'UserGuide/*' -d "$staging"
for file in "$repo/docs"/{user-guide.html,user-guide.css,guide-images/*,previews/*}; do
    relative="${file#"$repo/docs/"}"
    cmp -s -- "$file" "$staging/UserGuide/$relative" || fail "离线指南文件缺失或内容不同：$relative"
done

mkdir -p -- "$output_dir"
destination="$(cd -- "$output_dir" && pwd -P)/${package##*/}"
cp -- "$package" "$destination"
printf '%s\n' "$destination"
