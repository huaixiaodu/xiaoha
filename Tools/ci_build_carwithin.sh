#!/usr/bin/env bash
# CarWithin CI 构建脚本：Codemagic 与 GitHub Actions 的 macOS job 共用
# generate_project.py 生成工程 → xcodebuild 未签名 → 打包 IPA
set -euo pipefail

python3 Tools/generate_project.py

xcodebuild \
  -project TDSCarKit.xcodeproj \
  -scheme TDSCarKit \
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
APP=$(find "$PWD" -type d -name "TDSCarKit.app" -path "*Release-iphoneos*" 2>/dev/null | head -1)
if [ -z "$APP" ]; then
  APP=$(find "$HOME/Library/Developer/Xcode/DerivedData" -type d -name "TDSCarKit.app" -path "*Release-iphoneos*" 2>/dev/null | head -1)
fi
test -n "$APP" || { echo "FATAL: TDSCarKit.app not found"; find "$PWD" -maxdepth 5 -type d -name "*.app"; exit 1; }
echo "APP=$APP"

rm -rf Payload CarWithin-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/TDSCarKit.app
zip -qry CarWithin-unsigned.ipa Payload
ls -lh CarWithin-unsigned.ipa
