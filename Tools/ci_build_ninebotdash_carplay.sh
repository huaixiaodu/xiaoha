#!/usr/bin/env bash
# 构建 NinebotDash + CarPlay 输入源未签名 IPA（Codemagic / 本地 macOS 通用）。
# 依赖：Xcode（iOS 16 SDK 及以上）、PlistBuddy。MFi 身份文件由调用方预先放到 iOSApp/BundledIdentity/。
set -o pipefail
cd "${CM_BUILD_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" iOSApp/Info.plist)
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" iOSApp/Info.plist)
IPA_NAME="NinebotDash-CarPlay-${VERSION}-build${BUILD}-unsigned.ipa"
echo "== NinebotDash+CarPlay ${VERSION} (${BUILD}) =="

if ! xcodebuild \
  -project NinebotDash.xcodeproj \
  -scheme NinebotDash \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build 2>&1 | tee build.log; then
  echo "BUILD FAILED"
  grep -E "error:|BUILD FAILED" build.log | head -n 80 || true
  exit 1
fi

rm -rf Payload
mkdir -p Payload
cp -R build/Build/Products/Release-iphoneos/NinebotDash.app Payload/
if [ -d iOSApp/BundledIdentity ]; then
  cp iOSApp/BundledIdentity/* Payload/NinebotDash.app/ 2>/dev/null || true
fi
rm -f "$IPA_NAME" NinebotDash-CarPlay-unsigned.ipa
zip -qry "$IPA_NAME" Payload
cp "$IPA_NAME" NinebotDash-CarPlay-unsigned.ipa
ls -lh "$IPA_NAME"
