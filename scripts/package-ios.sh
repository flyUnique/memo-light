#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
用法：scripts/package-ios.sh [输出目录]

生成 Release 设备归档 .xcarchive，默认输出到仓库的 dist/ios/。
设置 MEMOLIGHT_IOS_TEAM_ID 后使用 Xcode 自动签名并在本地导出 IPA。
MEMOLIGHT_IOS_EXPORT_METHOD 可选 debugging（默认）、release-testing、app-store-connect。
TestFlight 使用 app-store-connect。脚本核对导出包，不上传到 Apple。
需要由 Xcode 更新签名资源时，设置 MEMOLIGHT_IOS_ALLOW_PROVISIONING_UPDATES=1。
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
    usage >&2
    exit 2
fi

team_id="${MEMOLIGHT_IOS_TEAM_ID:-}"
method="${MEMOLIGHT_IOS_EXPORT_METHOD:-debugging}"
provisioning="${MEMOLIGHT_IOS_ALLOW_PROVISIONING_UPDATES:-0}"
case "$method" in
    debugging|release-testing|app-store-connect) ;;
    *) printf '不支持的 iOS 导出方式：%s\n' "$method" >&2; exit 2 ;;
esac
if [[ "$provisioning" != 0 && "$provisioning" != 1 ]]; then
    printf '%s\n' 'MEMOLIGHT_IOS_ALLOW_PROVISIONING_UPDATES 只能是 0 或 1。' >&2
    exit 2
fi
if [[ -n "$team_id" && ! "$team_id" =~ ^[A-Z0-9]{10}$ ]]; then
    printf '%s\n' 'MEMOLIGHT_IOS_TEAM_ID 必须是 10 位 Apple 开发团队 ID。' >&2
    exit 2
fi
if [[ -z "$team_id" && ( -n "${MEMOLIGHT_IOS_EXPORT_METHOD:-}" || "$provisioning" == 1 ) ]]; then
    printf '%s\n' '导出 IPA 或更新签名资源前请设置 MEMOLIGHT_IOS_TEAM_ID。' >&2
    exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${1:-$repo_root/dist/ios}"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
run_dir="$(mktemp -d "$output_dir/光影拾记-iOS.XXXXXX")"
archive="$run_dir/光影拾记.xcarchive"

archive_args=(
    -project "$repo_root/Memolight.xcodeproj"
    -scheme 'Memolight iOS' -configuration Release
    -destination 'generic/platform=iOS' -archivePath "$archive"
    -derivedDataPath "$repo_root/.build/packaging-ios"
    -disableAutomaticPackageResolution
    "OTHER_CFLAGS=\$(inherited) \"-ffile-prefix-map=$repo_root=.\""
)
if [[ -n "$team_id" ]]; then
    archive_args+=(CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=$team_id")
    if [[ "$provisioning" == 1 ]]; then
        archive_args+=(-allowProvisioningUpdates)
    fi
else
    archive_args+=(CODE_SIGNING_ALLOWED=NO)
fi
xcodebuild "${archive_args[@]}" archive

if [[ ! -f "$archive/Info.plist" || ! -f "$archive/Products/Applications/光影拾记.app/Memolight" ]]; then
    printf '%s\n' 'iOS 归档中缺少 光影拾记.app。' >&2
    exit 1
fi
printf '\n归档：%s\n' "$archive"

if [[ -z "$team_id" ]]; then
    printf '%s\n' '已生成未签名归档。设置 MEMOLIGHT_IOS_TEAM_ID 可导出 IPA。'
    exit 0
fi

options="$run_dir/ExportOptions.plist"
cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>destination</key><string>export</string>
    <key>method</key><string>$method</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$team_id</string>
</dict>
</plist>
PLIST

export_dir="$run_dir/export"
export_args=(-exportArchive -archivePath "$archive" -exportOptionsPlist "$options" -exportPath "$export_dir")
if [[ "$provisioning" == 1 ]]; then
    export_args+=(-allowProvisioningUpdates)
fi
xcodebuild "${export_args[@]}"

ipa="$(find "$export_dir" -maxdepth 1 -type f -name '*.ipa' -print -quit)"
if [[ -z "$ipa" ]]; then
    printf '%s\n' 'Xcode 导出目录中未找到 IPA。' >&2
    exit 1
fi

check_dir="$(mktemp -d "$run_dir/.verify.XXXXXX")"
trap 'rm -rf -- "$check_dir"' EXIT
ditto -x -k "$ipa" "$check_dir"
app="$check_dir/Payload/光影拾记.app"
codesign --verify --strict --deep "$app"
codesign --display --entitlements - --xml "$app" > "$check_dir/entitlements.plist"
security cms -D -i "$app/embedded.mobileprovision" > "$check_dir/profile.plist"
python3 - "$check_dir" "$archive" "$team_id" "$method" <<'PY'
import plistlib
import sys
from pathlib import Path

root, archive, team, method = sys.argv[1:]
root = Path(root)

def read_plist(path):
    with path.open("rb") as source:
        return plistlib.load(source)

expected_id = read_plist(Path(archive) / "Info.plist")["ApplicationProperties"]["CFBundleIdentifier"]
app_id = read_plist(root / "Payload/光影拾记.app/Info.plist")["CFBundleIdentifier"]
rights = read_plist(root / "entitlements.plist")
profile = read_plist(root / "profile.plist")
allowed = profile["Entitlements"]
signed_id = rights.get("application-identifier")
if app_id != expected_id or signed_id not in {f"{prefix}.{app_id}" for prefix in profile["ApplicationIdentifierPrefix"]}:
    sys.exit("导出包的应用标识与归档或签名不符。")
if allowed.get("application-identifier") != signed_id:
    sys.exit("描述文件与签名的 App ID 不符。")
if team not in profile["TeamIdentifier"] or rights.get("com.apple.developer.team-identifier") != team:
    sys.exit("签名或描述文件与指定团队不符。")
nfc = "com.apple.developer.nfc.readersession.formats"
if "TAG" not in rights.get(nfc, []) or not {"TAG", "*"}.intersection(allowed.get(nfc, [])):
    sys.exit("签名或描述文件缺少 NFC 标签读写权限。")
if method != "debugging" and (rights.get("get-task-allow") or allowed.get("get-task-allow")):
    sys.exit("分发包仍允许调试。")
if method == "app-store-connect" and (profile.get("ProvisionedDevices") or profile.get("ProvisionsAllDevices")):
    sys.exit("TestFlight 需要 App Store Connect 分发描述文件。")
print(f"导出签名核对通过：{app_id}（{method}）")
PY
printf '本地 IPA：%s\n' "$ipa"
