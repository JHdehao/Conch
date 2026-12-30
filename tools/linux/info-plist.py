#!/usr/bin/env python3
"""给 Linux 组装的 Conch.app 写 Info.plist（主程序 + 小组件扩展）。

    info-plist.py APP_DIR CACHE_DIR BUILD COMMIT [VERSION]

VERSION 默认 0.1.BUILD（旧私有版本号）；发布时传 tag 里的版本，如 0.2.1。

底稿是 Mac/CI 包里 Xcode 生成的 Info.plist（cache/），再叠上仓库里当前的：
  Conch-Info.plist 全部键、project.pbxproj 里 Conch 目标的 INFOPLIST_KEY_*（不带 [sdk=] 的简单键）、
  版本号、提交号。所以改权限说明、Conch-Info.plist 不用重取缓存；
  Xcode 合成的键（图标、场景、启动屏、方向）沿用底稿。
"""
import plistlib
import re
import sys

app, cache, build, commit = sys.argv[1:5]
short_version = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else f"0.1.{build}"

info = plistlib.load(open(f"{cache}/Info.plist", "rb"))
info.update(plistlib.load(open("Conch-Info.plist", "rb")))

pbx = open("Conch.xcodeproj/project.pbxproj").read()
# Conch 目标的配置块：带 ASSETCATALOG_COMPILER_APPICON_NAME 的那个（Release 和 Debug 一样，取第一个）
block = next(b for b in re.findall(r"buildSettings = \{(.*?)\n\t\t\t\};", pbx, re.S)
             if "ASSETCATALOG_COMPILER_APPICON_NAME" in b)
for key, val in re.findall(r'^\s*INFOPLIST_KEY_(\w+) = (.*);$', block, re.M):
    val = val.strip()
    if val.startswith('"'):
        val = val[1:-1].replace('\\"', '"')
    if key.startswith(("NS", "CFBundle", "LS")) and not key.endswith("_Generation"):
        info[key] = True if val == "YES" else val
bid = re.search(r"PRODUCT_BUNDLE_IDENTIFIER = ([\w.]+);", block).group(1)

version = short_version
info.update(CFBundleIdentifier=bid, CFBundleShortVersionString=version,
            CFBundleVersion=str(build), ConchCommit=commit)
plistlib.dump(info, open(f"{app}/Info.plist", "wb"), fmt=plistlib.FMT_BINARY)

w = plistlib.load(open(f"{cache}/Widgets-Info.plist", "rb"))
w.update(CFBundleIdentifier=f"{bid}.Widgets", CFBundleShortVersionString=version, CFBundleVersion=str(build))
plistlib.dump(w, open(f"{app}/PlugIns/ConchWidgets.appex/Info.plist", "wb"), fmt=plistlib.FMT_BINARY)
