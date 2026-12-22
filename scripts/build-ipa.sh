#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/prepare-tvbox.sh
bash scripts/prepare-app.sh

xcodebuild -project YuanyuanTV.xcodeproj -scheme YuanyuanTV \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/build/Device" CODE_SIGNING_ALLOWED=NO build

app="$PWD/build/Device/Build/Products/Release-iphoneos/YuanyuanTV.app"
trap 'echo "安装包检查未通过，脚本第 $LINENO 行" >&2' ERR
test -x "$app/YuanyuanTV"
test -f "$app/Assets.car"
test -s "$app/Tide.mp4"
test -s "$app/JavaHost/host.jar"
test -s "$app/JavaHost/apple-bindings.jar"
test -s "$app/lib/lib/modules"
test -s "$app/TVBox-LICENSE.txt"
test -s "$app/ThirdPartyNotices.txt"
grep -Fq 'mpv and libplacebo' "$app/ThirdPartyNotices.txt"
cmp scripts/tvbox-revision "$app/TVBox-revision.txt"
# JIMAGE_Open is found through dlsym. Swift calls TVAppleRuntimeRequest directly.
xcrun nm -gU "$app/YuanyuanTV" > build/exports.txt
grep ' _JIMAGE_Open$' build/exports.txt
grep ' _mpv_create$' build/exports.txt
bridge="$PWD/build/Device/Build/Intermediates.noindex/YuanyuanTV.build/Release-iphoneos/YuanyuanTV.build/Objects-normal/arm64/AppleRuntime.o"
xcrun nm -U "$bridge" | grep ' _TVAppleRuntimeRequest$'
test -z "$(find "$app" -name '*.class' -print -quit)"
plutil -lint "$app/Info.plist" "$app/PrivacyInfo.xcprivacy"
# SideStore 用包内的默认名称注册 App ID，中文桌面名称由系统本地化。
test "$(plutil -extract CFBundleDisplayName raw "$app/Info.plist")" = "YuanyuanTV"
test "$(plutil -extract CFBundleDisplayName raw "$app/zh-Hans.lproj/InfoPlist.strings")" = "沅沅影视"
xcrun lipo "$app/YuanyuanTV" -verify_arch arm64

stage=$(mktemp -d "$PWD/build/ipa.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
cp -R "$app" "$stage/Payload/"
(cd "$stage" && zip -qry YuanyuanTV.ipa Payload)
unzip -tq "$stage/YuanyuanTV.ipa"
mv "$stage/YuanyuanTV.ipa" build/YuanyuanTV.ipa
echo "未签名安装包 $PWD/build/YuanyuanTV.ipa"
