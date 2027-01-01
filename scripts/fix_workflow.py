# -*- coding: utf-8 -*-
"""完整重写 iOS build workflow（避免增量替换导致字符丢失）。"""

import io
import os

P = '.github/workflows/ios-build.yml'

LINES = [
    "name: iOS Build",
    "",
    "on:",
    "  push:",
    "    branches: [main]",
    "    tags: ['v*']",
    "  workflow_dispatch:",
    "  pull_request:",
    "",
    "# 注意：故意**不**配置 concurrency。",
    "# GitHub 的 concurrency + cancel-in-progress 会在每次 push 时杀掉正在排队的 run，",
    "# 导致 macOS runner 永远分配不到（日志为空、steps: 0）。",
    "",
    "jobs:",
    "  build:",
    "    name: Build unsigned ipa",
    "    runs-on: macos-15",
    "    timeout-minutes: 60",
    "",
    "    steps:",
    "      - name: Checkout",
    "        uses: actions/checkout@v4",
    "",
    "      # 选 Xcode：动态探测，runner 镜像升级也不会失效",
    "      - name: Select Xcode",
    "        run: |",
    "          set -euo pipefail",
    "          XCODE=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1 || true)",
    "          if [ -n \"${XCODE}\" ] && [ -d \"${XCODE}\" ]; then",
    "            echo \"Using $XCODE\"",
    "            echo \"DEVELOPER_DIR=$XCODE\" >> \"$GITHUB_ENV\"",
    "          else",
    "            echo \"No explicit Xcode found; using runner default\"",
    "          fi",
    "          xcodebuild -version",
    "",
    "      - name: Install XcodeGen",
    "        run: brew install xcodegen",
    "",
    "      - name: Generate Xcode project",
    "        run: |",
    "          set -euo pipefail",
    "          xcodegen generate --spec project.yml",
    "          ls -la HaiJiaoPlayer.xcodeproj",
    "",
    "      # 纯逻辑单测（URL 清洗 / HTML 解析）",
    "      - name: Run unit tests (SwiftPM)",
    "        run: swift test",
    "",
    "      - name: Build (simulator smoke test)",
    "        run: |",
    "          set -euo pipefail",
    "          xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \\",
    "            -sdk iphonesimulator -configuration Debug \\",
    "            -destination 'generic/platform=iOS Simulator' \\",
    "            CODE_SIGNING_ALLOWED=NO build \\",
    "            | tee /tmp/build-sim.log",
    "          tail -60 /tmp/build-sim.log",
    "",
    "      - name: Archive (unsigned)",
    "        run: |",
    "          set -euo pipefail",
    "          mkdir -p build",
    "          xcodebuild -project HaiJiaoPlayer.xcodeproj -scheme HaiJiaoPlayer \\",
    "            -sdk iphoneos -configuration Release \\",
    "            -archivePath build/HaiJiaoPlayer.xcarchive \\",
    "            CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=\"\" \\",
    "            archive \\",
    "            | tee /tmp/archive.log",
    "          tail -60 /tmp/archive.log",
    "",
    "      - name: Export ipa (unsigned)",
    "        run: |",
    "          set -euo pipefail",
    "          mkdir -p build/ipa",
    "          xcodebuild -exportArchive \\",
    "            -archivePath build/HaiJiaoPlayer.xcarchive \\",
    "            -exportOptionsPlist ExportOptions.plist \\",
    "            -exportPath build/ipa \\",
    "            | tee /tmp/export.log",
    "          ls -la build/ipa || true",
    "",
    "      # 兜底：把 .app 打成 Payload zip（全能签可直接重签这个）",
    "      - name: Package Payload zip (fallback)",
    "        if: always()",
    "        run: |",
    "          set -euo pipefail",
    "          APP=$(find build/HaiJiaoPlayer.xcarchive/Products -name '*.app' -maxdepth 3 2>/dev/null | head -1 || true)",
    "          if [ -n \"${APP}\" ]; then",
    "            rm -rf build/Payload",
    "            mkdir -p build/Payload",
    "            cp -R \"$APP\" build/Payload/",
    "            (cd build && ditto -c -k --keepParent Payload HaiJiaoPlayer-app.zip)",
    "            echo \"Payload zip ready\"",
    "            ls -la build/",
    "          else",
    "            echo \"no .app found (archive step may have failed)\"",
    "          fi",
    "",
    "      - name: Upload artifact",
    "        if: always()",
    "        uses: actions/upload-artifact@v4",
    "        with:",
    "          name: HaiJiaoPlayer-unsigned",
    "          path: |",
    "            build/ipa",
    "            build/HaiJiaoPlayer-app.zip",
    "          if-no-files-found: warn",
    "          retention-days: 7",
    "",
]

content = "\n".join(LINES)

# 自检：常见字符丢失特征
problems = []
if '\n          -e\n' in content:
    problems.append('set -e 丢字')
if '\n          -e\n' in content:
    problems.append('set -euo 丢字')
if problems:
    raise SystemExit('SELF-CHECK FAILED: %s' % problems)

d = os.path.dirname(P)
if not os.path.isdir(d):
    os.makedirs(d)
with io.open(P, 'w', encoding='utf-8') as f:
    f.write(content)

print('written', P, len(content), 'bytes')
