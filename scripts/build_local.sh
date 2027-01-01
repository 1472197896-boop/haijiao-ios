#!/bin/bash
# 在 Mac 上构建海角播放器 iOS 版
#
# 用法：
#   cd haijiao-ios
#   ./scripts/build_local.sh            # 未签名 → build/HaiJiaoPlayer-unsigned.ipa（配合全能签）
#   ./scripts/build_local.sh signed     # 用 Xcode 里配好的证书自动签名 → build/ipa/*.ipa
#
# 前提：brew install xcodegen
set -e

cd "$(dirname "$0")/.."

SIGN_MODE="${1:-unsigned}"

# ---------- 1. 生成 Xcode 工程 ----------
if [ ! -d "HaiJiaoPlayer.xcodeproj" ]; then
  echo "==> 生成 Xcode 工程"
  if command -v xcodegen >/dev/null 2>&1; then
    xcodegen generate --spec project.yml
  else
    echo "未安装 xcodegen，请先执行： brew install xcodegen"
    exit 1
  fi
fi

mkdir -p build

# ---------- 2. 编译 ----------
if [ "$SIGN_MODE" = "signed" ]; then
  echo "==> Archive（自动签名，需要 Xcode 里已配好 Team）"
  xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \
    -sdk iphoneos -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath build/HaiJiaoPlayer.xcarchive \
    -allowProvisioningUpdates \
    archive
else
  echo "==> 编译 Release（真机 arm64，不签名）"
  # 注意：不签名就直接 build，不要 archive + -exportArchive
  # —— 未签名的 archive 用 -exportArchive 导出必然失败。
  xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \
    -configuration Release -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build/dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
    build
fi

# ---------- 3. 打包 ----------
if [ "$SIGN_MODE" = "unsigned" ]; then
  APP="build/dd/Build/Products/Release-iphoneos/HaiJiaoPlayer.app"
  if [ ! -d "$APP" ]; then
    echo "!! 找不到 $APP"
    exit 1
  fi
  echo "==> 打成 Payload 结构的 zip（= 未签名 ipa）"
  rm -rf build/Payload
  mkdir -p build/Payload
  cp -R "$APP" build/Payload/
  (cd build && ditto -c -k --keepParent Payload HaiJiaoPlayer-unsigned.ipa)
  echo
  echo "产物：build/HaiJiaoPlayer-unsigned.ipa"
  ls -lh build/HaiJiaoPlayer-unsigned.ipa
  echo
  echo "结构："
  unzip -l build/HaiJiaoPlayer-unsigned.ipa | head -15
  echo
  echo "→ 传到手机，用全能签重签即可安装。"
  exit 0
fi

echo "==> Export ipa（需要证书）"
mkdir -p build/ipa
xcodebuild -exportArchive -archivePath build/HaiJiaoPlayer.xcarchive \
  -exportOptionsPlist ExportOptions.plist -exportPath build/ipa || {
    echo "!! export 失败（多半是 ExportOptions.plist 里 method/teamID 没配好）"
    echo "   改 ExportOptions.plist 的 method 为 development 并填上你的 teamID，"
    echo "   或者直接用：" ./scripts/build_local.sh   （出未签名包 + 全能签）
    exit 1
  }

echo "产物：build/ipa/"
ls -lh build/ipa
