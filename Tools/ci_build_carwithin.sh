#!/usr/bin/env bash
# CarWithin CI 构建脚本：Codemagic 与 GitHub Actions 的 macOS job 共用
# 与官方 SOURCE-BUILD.md 同配方：generate_project.py → xcodebuild 未签名 → 打包 IPA
set -euo pipefail

# SOURCE-BUILD.md：公开 unsigned 构建必须固定 Bundle ID
export TDS_BUNDLE_IDENTIFIER="${TDS_BUNDLE_IDENTIFIER:-com.hanlinzhou.SameDeviceCarPlayPoC}"

echo "=== 环境诊断 ==="
{
  sw_vers || true
  xcodebuild -version || true
  swift --version 2>&1 | head -2 || true
  echo "--- generate_project.py ---"
  python3 Tools/generate_project.py
  echo "--- xcodebuild -list ---"
  xcodebuild -list -project TDSCarKit.xcodeproj 2>&1 || true
  echo "--- TDS_BUNDLE_IDENTIFIER=$TDS_BUNDLE_IDENTIFIER ---"
} 2>&1 | tee ci-diagnostics.txt

set -o pipefail
xcodebuild \
  -project TDSCarKit.xcodeproj \
  -scheme TDSCarKit \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/source \
  build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  2>&1 | tee build.log || {
    echo "=== xcodebuild 失败，build.log 末 120 行 ==="
    tail -120 build.log || true
    exit 1
  }

# 固定路径 + 全目录兜底
APP="build/source/Build/Products/Release-iphoneos/TDSCarKit.app"
if [ ! -d "$APP" ]; then
  APP=$(find "$PWD" -type d -name "TDSCarKit.app" -path "*Release-iphoneos*" 2>/dev/null | head -1)
fi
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
echo "BUILD OK"
