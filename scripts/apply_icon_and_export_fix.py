#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Apply the iOS app-icon + Export-step fixes.

Everything is done with exact string replacements and hard assertions, so a
silent character loss (which bit us before with file_edit/file_write on this
repo) can never go unnoticed: every replacement raises if its anchor is
missing or ambiguous.

Changes:
 1. HaiJiaoPlayer/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json
      -> declare "filename": "AppIcon-1024.png" for the 1024x1024 universal
         iOS slot (without it actool produced no Assets.car at all).
 2. HaiJiaoPlayer/Resources/Info.plist
      -> add CFBundleIcons / CFBundleIconFiles so the built plist points at
         the compiled icon.
 3. project.yml
      -> set ASSETCATALOG_COMPILER_APPICON_NAME so actool actually processes
         the icon set, and include all app icon assets in the catalogue.
 4. .github/workflows/ios-build-intel.yml
      -> "Export ipa (unsigned)" gets continue-on-error: true (an unsigned
         export can never succeed without a Team ID, and CI ships the
         unsigned Payload zip instead).
      -> drop the "push" trigger: the Intel workflow is dispatched manually
         so a push does not queue a second, duplicate Intel build.
 5. .github/workflows/ios-build.yml  (arm64 workflow, same broken step)
      -> same continue-on-error: true.
 6. ExportOptions.plist
      -> comment explaining that CI does not use this file.

Usage: python3 scripts/apply_icon_and_export_fix.py
"""

import io
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))


def path(rel):
    return os.path.join(ROOT, rel)


def read(rel):
    with io.open(path(rel), 'r', encoding='utf-8') as f:
        return f.read()


def write(rel, content):
    with io.open(path(rel), 'w', encoding='utf-8') as f:
        f.write(content)
    print('  wrote %s (%d bytes)' % (rel, len(content.encode('utf-8'))))


def replace_once(text, old, new, label):
    n = text.count(old)
    if n != 1:
        raise SystemExit('ANCHOR PROBLEM (%s): found %d occurrences, expected 1\n---\n%s\n---'
                         % (label, n, old))
    out = text.replace(old, new)
    print('  patched: %s' % label)
    return out


# ---------------------------------------------------------------- 1. Contents.json
def step_contents_json():
    rel = 'HaiJiaoPlayer/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json'
    new = (
        '{\n'
        '  "images" : [\n'
        '    {\n'
        '      "filename" : "AppIcon-1024.png",\n'
        '      "idiom" : "universal",\n'
        '      "platform" : "ios",\n'
        '      "size" : "1024x1024"\n'
        '    }\n'
        '  ],\n'
        '  "info" : { "author" : "xcode", "version" : 1 }\n'
        '}\n'
    )
    write(rel, new)


# ---------------------------------------------------------------- 2. Info.plist
ICON_PLIST = '''\t<!--
\t  App 图标：1024x1024 母图放在
\t  Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png，
\t  由 actool 编译进 Assets.car
\t  （build setting ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon）。

\t  CFBundleIconName 指向 asset catalog 里的图标名，
\t  CFBundleIconFiles 是老式的 bundle 根目录 PNG 名字列表，
\t  两种查找方式都留着，保证图标一定能被找到。
\t-->
\t<key>CFBundleIcons</key>
\t<dict>
\t\t<key>CFBundlePrimaryIcon</key>
\t\t<dict>
\t\t\t<key>CFBundleIconName</key>
\t\t\t<string>AppIcon</string>
\t\t\t<key>CFBundleIconFiles</key>
\t\t\t<array>
\t\t\t\t<string>AppIcon</string>
\t\t\t</array>
\t\t</dict>
\t</dict>
\t<key>CFBundleIconFiles</key>
\t<array>
\t\t<string>AppIcon</string>
\t</array>
</dict>
</plist>
'''


def step_info_plist():
    rel = 'HaiJiaoPlayer/Resources/Info.plist'
    txt = read(rel)
    anchor = '</dict>\n</plist>\n'
    if txt.count(anchor) != 1:
        raise SystemExit('Info.plist: closing anchor not unique/found')
    txt = replace_once(txt, anchor, ICON_PLIST, 'Info.plist icon keys')
    write(rel, txt)


# ---------------------------------------------------------------- 3. project.yml
def step_project_yml():
    rel = 'project.yml'
    txt = read(rel)
    anchor = '        CODE_SIGN_IDENTITY: ""\n'
    if txt.count(anchor) != 1:
        raise SystemExit('project.yml: CODE_SIGN_IDENTITY anchor not found')
    add = (
        '        CODE_SIGN_IDENTITY: ""\n'
        '        # 让 actool 真正处理 AppIcon.appiconset，否则不会编译出\n'
        '        # Assets.car，装到设备上就是默认灰图标。\n'
        '        ASSETCATALOG_COMPILER_APPICON_NAME: "AppIcon"\n'
        '        ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS: "YES"\n'
    )
    txt = replace_once(txt, anchor, add, 'project.yml app icon build settings')
    write(rel, txt)


# ---------------------------------------------------------------- 4/5. workflows
EXPORT_STEP_OLD = '''      - name: Export ipa (unsigned)
        run: |
'''
EXPORT_STEP_NEW = '''      - name: Export ipa (unsigned)
        # 未签名导出必须填 Team ID，公开仓库没有签名证书，这一步**必然失败**，
        # 但 CI 本来就走「未签名 Payload zip」路线，所以让它失败也不要让
        # 整个 run 变红。
        continue-on-error: true
        run: |
'''


def step_workflow_intel():
    rel = '.github/workflows/ios-build-intel.yml'
    txt = read(rel)
    txt = replace_once(txt, EXPORT_STEP_OLD, EXPORT_STEP_NEW,
                       'ios-build-intel.yml: continue-on-error on Export step')
    # Intel workflow 只允许手动触发，避免 push 时和 arm64 workflow 一起排队
    # （而且会多排一个重复的 Intel 构建）。
    push_block = '''  workflow_dispatch:
  push:
    branches: [main]
'''
    dispatch_only = '''  workflow_dispatch:
'''
    txt = replace_once(txt, push_block, dispatch_only,
                       'ios-build-intel.yml: workflow_dispatch only (no push trigger)')
    write(rel, txt)


def step_workflow_arm64():
    rel = '.github/workflows/ios-build.yml'
    txt = read(rel)
    txt = replace_once(txt, EXPORT_STEP_OLD, EXPORT_STEP_NEW,
                       'ios-build.yml: continue-on-error on Export step')
    write(rel, txt)


# ---------------------------------------------------------------- 6. ExportOptions.plist
EXPORTOPTS_COMMENT_OLD = '''\t<!--
\t  仅给本地「有签名证书」时用。CI 走未签名 Payload zip，不用这个文件。

\t  method 必须是合法值：app-store / ad-hoc / package / enterprise /
\t  development / developer-id / mac-application。
\t  写 "release" 会直接报 Invalid value for method。
\t-->
'''
EXPORTOPTS_COMMENT_NEW = '''\t<!--
\t  **CI 不使用这个文件。**

\t  GitHub Actions 的 workflow 走的是「未签名 Payload zip」路线：
\t  archive 出 .app -> 打包成 Payload/HaiJiaoPlayer.app -> zip，
\t  拿到本机后用全能签之类的工具重签安装。

\t  这个 plist 只在你**本机有证书和 Team ID** 时手工跑
\t  `xcodebuild -exportArchive` 才有用。

\t  注意：
\t  1. 未签名导出必须有非空 teamID，空的会直接报
\t     `exportArchive "teamID" should be non-empty`。
\t     公开仓库拿不到 Team ID，所以 CI 的 Export 步骤标了
\t     continue-on-error —— 它失败是预期行为，不影响产物。
\t  2. method 必须是合法值：app-store / ad-hoc / package / enterprise /
\t     development / developer-id / mac-application。
\t     写 "release" 会直接报 Invalid value for method。
\t-->
'''


def step_export_options():
    rel = 'ExportOptions.plist'
    txt = read(rel)
    txt = replace_once(txt, EXPORTOPTS_COMMENT_OLD, EXPORTOPTS_COMMENT_NEW,
                       'ExportOptions.plist comment')
    write(rel, txt)


def main():
    print('1. AppIcon.appiconset/Contents.json')
    step_contents_json()
    print('2. Info.plist')
    step_info_plist()
    print('3. project.yml')
    step_project_yml()
    print('4. .github/workflows/ios-build-intel.yml')
    step_workflow_intel()
    print('5. .github/workflows/ios-build.yml')
    step_workflow_arm64()
    print('6. ExportOptions.plist')
    step_export_options()
    print('\nAll patches applied.')


if __name__ == '__main__':
    sys.exit(main())
