#!/usr/bin/env bash
# CI 构建脚本：GitHub Actions 的 macOS job 共用（生成工程 → xcodebuild 未签名 → 打包 IPA）
set -euo pipefail

python3 Tools/gen_pbxproj.py

xcodebuild \
  -project XiaohaMon.xcodeproj \
  -target XiaohaMon \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  build \
  SYMROOT=build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  2>&1 | tee build.log

APP="build/Release-iphoneos/XiaohaMon.app"
test -d "$APP" || { echo "missing $APP"; exit 1; }
rm -rf Payload XiaohaMon-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/XiaohaMon.app
zip -qry XiaohaMon-unsigned.ipa Payload
ls -lh XiaohaMon-unsigned.ipa
