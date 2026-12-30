#!/usr/bin/env bash
# 从一个 Mac / CI 出的 IPA 里取 Linux 上做不出来的东西，放进 tools/linux/cache/：
#   Assets.car + AppIcon*.png（actool 编译的图标/图片/强调色）、依赖的资源包（SwiftTerm 的 default.metallib 要 Metal 编译器；
#   swift-crypto/nio 的隐私清单包 Linux 宿主下 SwiftPM 不生成）、
#   libswiftCompatibilitySpan.dylib（Xcode 工具链的兼容库）、两份 Info.plist（Xcode 生成的键作底稿）。
# 只有改了 Conch/Assets.xcassets 或升级 SwiftTerm 才需要重取；linux-build.sh 会按 commit 比对并提醒。
# 用法: tools/linux/refresh-cache.sh <Conch-unsigned.ipa>
set -euo pipefail
ipa=$(realpath "$1")
cd "$(dirname "$0")"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
unzip -q "$ipa" -d "$t"
A=$t/Payload/Conch.app
staged=$t/cache
mkdir -p "$staged/bundles"
cp "$A"/Assets.car "$A"/AppIcon*.png "$A"/Frameworks/libswiftCompatibilitySpan.dylib "$staged/"
cp -R "$A"/*.bundle "$staged/bundles/"
cp "$A"/Info.plist "$staged/Info.plist"
cp "$A"/PlugIns/ConchWidgets.appex/Info.plist "$staged/Widgets-Info.plist"
commit=$(python3 -c 'import plistlib,sys;print(plistlib.load(open(sys.argv[1],"rb"))["ConchCommit"])' "$A/Info.plist")
echo "commit=$commit" >"$staged/source"
rm -rf cache && mv "$staged" cache
echo "缓存已更新（来自提交 $commit 的包）：$(ls cache | tr '\n' ' ')"
