#!/bin/bash
# 在 Mac 上构建（用户有全能签，可以自己选签名方式）
#
# 用法：
#   cd haijiao-ios
#   ./scripts/build_local.sh            # 归档 + 导出（不签名，走 ExportOptions.plist）
#   ./scripts/build_local.sh signed     # 归档 + 导出（用 Xcode 里配好的签名证书）
#
# 前提：
#   brew install xcodegen && xcodegen generate
set -e

cd "$(dirname "$0")/.."

SIGN_MODE="${1:-unsigned}"

if [ ! -d "HaiJiaoPlayer.xcodeproj" ]; then
  echo "==> 生成 Xcode 工程"
  if command -v xcodegen >/dev/null 2>&1; then
    xcodegen generate --spec project.yml
  else
    echo "未安装 xcodegen，请先执行： brew install xcodegen"
    exit 1
  fi
fi

echo "==> Archive (Release, iphoneos)"
if [ "$SIGN_MODE" = "signed" ]; then
  # 用 Xcode 里 Signing & Capabilities 配好的证书（自动签名）
  xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \
    -sdk iphoneos -configuration Release \
    -archivePath build/HaiJiaoPlayer.xcarchive \
    -allowProvisioningUpdates \
    archive
else
  # 不签名：只出 .xcarchive 和未签名 .app，用户自己用全能签
  xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \
    -sdk iphoneos -configuration Release \
    -archivePath build/HaiJiaoPlayer.xcarchive \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM="" \
    archive
fi

echo "==> Export ipa"
mkdir -p build/ipa
xcodebuild -exportArchive -archivePath build/HaiJiaoPlayer.xcarchive \
  -exportOptionsPlist ExportOptions.plist -exportPath build/ipa || {
    # 没装证书时 export 会失败；那就直接把 .app 打成 Payload.zip 给全能签
    echo "!! export 失败（多半是没有证书），改为导出 Payload.zip 供全能签使用"
    APP=$(find build/HaiJiaoPlayer.xcarchive/Products -maxdepth 3 -name "*.app" | head -1)
    mkdir -p build/Payload
    cp -R "$APP" build/Payload/
    (cd build && ditto -c -k --keepParent Payload HaiJiaoPlayer-app.zip)
    echo "产物：build/HaiJiaoPlayer-app.zip"
    exit 0
  }

echo "产物：build/ipa/"
ls -la build/ipa
