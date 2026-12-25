#!/usr/bin/env bash
# CI 构建脚本：GitHub Actions 的 macOS job 共用
# xcodegen 生成工程 → xcodebuild 未签名 → 打包 IPA
set -euo pipefail

# xcodegen：镜像预装则直接用，否则 brew 装
if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi
xcodegen generate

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

# 全目录搜索产物（不依赖 SYMROOT 解析位置）
APP=$(find "$PWD" -type d -name "XiaohaMon.app" -path "*Release-iphoneos*" 2>/dev/null | head -1)
if [ -z "$APP" ]; then
  APP=$(find "$HOME/Library/Developer/Xcode/DerivedData" -type d -name "XiaohaMon.app" -path "*Release-iphoneos*" 2>/dev/null | head -1)
fi
test -n "$APP" || { echo "FATAL: XiaohaMon.app not found"; find "$PWD" -maxdepth 4 -type d -name "*.app"; exit 1; }
echo "APP=$APP"

rm -rf Payload XiaohaMon-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/XiaohaMon.app
zip -qry XiaohaMon-unsigned.ipa Payload
ls -lh XiaohaMon-unsigned.ipa
