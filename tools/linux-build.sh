#!/usr/bin/env bash
# 在 Linux 上编 Conch 的无签名 iOS 包（不用 Mac / GitHub Actions）。产物跟 CI 的 Conch-unsigned.ipa 同结构。
#
#   tools/linux-build.sh [--debug] [--build N] [--version X.Y.Z] [-o OUT.ipa]
#
# 默认 Release（整模块优化，同 CI）；--debug 编得快、可增量。
# --build N：CFBundleVersion（默认 0）；--version X.Y.Z：CFBundleShortVersionString（默认 0.1.N）。
#
# 环境（默认值可用环境变量覆盖）：
#   SWIFT_ENV    Swift 6.2.3 + xtool 环境脚本（默认 ~/data/sdk/swift/env.sh）
#   SWIFT_SDKS   darwin.artifactbundle 所在目录（默认 ~/data/sdk/swift-sdks）
#   SPM_MIRRORS  可选 SwiftPM 镜像目录（默认 ~/data/sdk/spm-mirrors）
#   SWIFT_BUILD_THREADS  并行编译线程数（默认 CPU 核数）
#   SWIFT_RELEASE_WMO=1  用整模块优化（单核、约 7 分钟）；默认按文件并行（约 2.5 分钟）
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
CONF=release BUILD=0 VERSION="" OUT=build/linux/Conch-linux.ipa
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONF=debug ;;
    --build) BUILD=$2; shift ;;
    --version) VERSION=$2; shift ;;
    -o) OUT=$2; shift ;;
    *) sed -n '2,8p' "$0"; exit 2 ;;
  esac
  shift
done
# shellcheck source=/dev/null
. "${SWIFT_ENV:-$HOME/data/sdk/swift/env.sh}"
SDKS=${SWIFT_SDKS:-$HOME/data/sdk/swift-sdks}
MIRRORS=${SPM_MIRRORS:-$HOME/data/sdk/spm-mirrors}
B=build/linux P=build/linux/pkg C=tools/linux/cache
RESOLVED=Conch.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved

# 1. SwiftData @Model 预展开（Linux 没有 SwiftDataMacros）：Host.swift 改了就得重新展开（要 Mac）
want=$(sha256sum Conch/Models/Host.swift | cut -c1-64)
have=$(sed -n 's#^// 源文件 sha256: ##p' tools/linux/generated/Host.swift)
[ "$want" = "$have" ] || { echo "== Host.swift 改过，重新展开 @Model（用 Mac 的编译器）"; tools/linux/expand-models.sh; }

# 2. Mac 专属产物缓存（图标库、Metal 着色器）：对应源文件改过就提醒（不拦，包照出，只是图标/着色器是旧的）
cc=$(sed -n 's/^commit=//p' $C/source)
git diff --quiet "$cc" -- Conch/Assets.xcassets 2>/dev/null ||
  echo "!! Conch/Assets.xcassets 比缓存（提交 $cc）改过：图标/图片还是旧的。拿新的 Mac/CI 包跑 tools/linux/refresh-cache.sh 更新" >&2
git diff --quiet "$cc" -- "$RESOLVED" 2>/dev/null ||
  echo "!! 依赖版本比缓存（提交 $cc）改过：SwiftTerm 的 default.metallib 可能不匹配，必要时 refresh-cache.sh" >&2

# 3. SwiftPM 外壳：源码目录软链回仓库，依赖走本机镜像（家宽直连 GitHub 克隆常断）
mkdir -p $P/Sources/Conch $P/Sources/ConchWidgets
cp tools/linux/Package.swift $P/Package.swift
[ -f $P/Package.resolved ] && cmp -s "$RESOLVED" $P/Package.resolved || cp "$RESOLVED" $P/Package.resolved
ln -sfn ../../../../../Conch $P/Sources/Conch/App
ln -sfn ../../../../../Shared $P/Sources/Conch/Shared
ln -sfn ../../../../../tools/linux/generated $P/Sources/Conch/Generated
if [ -d vendor/kernarium/Loader/headers ]; then
  mkdir -p $P/Sources/KernariumLoader
  ln -sfn ../../../../../vendor/kernarium/Loader/include $P/Sources/KernariumLoader/include
  ln -sfn ../../../../../vendor/kernarium/Loader/headers $P/Sources/KernariumLoader/headers
  for f in $ROOT/vendor/kernarium/Loader/*.mm; do ln -sfn "$f" $P/Sources/KernariumLoader/; done
else
  echo "-- 没有 vendor/kernarium：公版构建，Linux VM 运行时功能关闭" >&2
fi
ln -sfn ../../../../../ConchWidgets $P/Sources/ConchWidgets/App
ln -sfn ../../../../../Shared $P/Sources/ConchWidgets/Shared
# SwiftTerm：提交跟 Package.resolved 一致，清单里 `#if os(Linux) || os(Windows)` 改成只看 Windows
st=$(python3 -c 'import json,sys;print(next(p["state"]["revision"] for p in json.load(open(sys.argv[1]))["pins"] if p["identity"]=="swiftterm"))' "$RESOLVED")
if [ "$(cat $P/deps/SwiftTerm/.linux-version 2>/dev/null)" != "$st" ]; then
  rm -rf $P/deps/SwiftTerm
  src=https://github.com/migueldeicaza/SwiftTerm; [ -d "$MIRRORS/SwiftTerm.git" ] && src=$MIRRORS/SwiftTerm.git
  git clone -q --no-checkout "$src" $P/deps/SwiftTerm
  git -C $P/deps/SwiftTerm -c advice.detachedHead=false checkout -q "$st"
  sed -i 's/^#if os(Linux) || os(Windows)$/#if os(Windows)/' $P/deps/SwiftTerm/Package.swift
  grep -q '^#if os(Windows)$' $P/deps/SwiftTerm/Package.swift || { echo "SwiftTerm 清单的平台判断变了，改 linux-build.sh"; exit 1; }
  echo "$st" >$P/deps/SwiftTerm/.linux-version
fi
# 补齐终端工具条 ^C 退出 TUI 键与 Kitty 模式下 Esc 序列
python3 - "$P/deps/SwiftTerm/Sources/SwiftTerm/iOS/iOSAccessoryView.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if "func ctrlC" not in s:
    old_esc = "    @objc func esc (_ sender: AnyObject) { clickAndSend ([0x1b]) }"
    new_esc = """    @objc func esc (_ sender: AnyObject) {
        if !(terminalView?.getTerminal().keyboardEnhancementFlags.isEmpty ?? true) {
            clickAndSend([0x1b, 0x5b, 0x32, 0x37, 0x75])
        } else {
            clickAndSend ([0x1b])
        }
    }
    @objc func ctrlC (_ sender: AnyObject) {
        #if os(iOS)
        UIDevice.current.playInputClick()
        #endif
        guard let tv = terminalView else { return }
        tv.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
        controlModifier = true
        tv.insertText("c")
    }"""
    assert old_esc in s, "SwiftTerm esc anchor changed"
    s = s.replace(old_esc, new_esc, 1)
    old_left = """            self.controlButton = controlButton
            leftViews.append(makeButton("", #selector(tab), icon: "arrow.right.to.line.compact"))
        } else {
            leftViews.append(makeButton ("esc", #selector(esc), isNormal: false))
            let controlButton = makeButton ("ctrl", #selector(ctrl), isNormal: false)
            leftViews.append(controlButton)
            self.controlButton = controlButton"""
    new_left = """            self.controlButton = controlButton
            leftViews.append(makeButton("^C", #selector(ctrlC), isNormal: false))
            leftViews.append(makeButton("", #selector(tab), icon: "arrow.right.to.line.compact"))
        } else {
            leftViews.append(makeButton ("esc", #selector(esc), isNormal: false))
            let controlButton = makeButton ("ctrl", #selector(ctrl), isNormal: false)
            leftViews.append(controlButton)
            self.controlButton = controlButton
            leftViews.append(makeButton("^C", #selector(ctrlC), isNormal: false))"""
    assert old_left in s, "SwiftTerm leftViews anchor changed"
    s = s.replace(old_left, new_left, 1)
    p.write_text(s)
PY
python3 - "$P/deps/SwiftTerm/Sources/SwiftTerm/iOS/iOSTextInput.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if "terminalAccessory?.controlModifier ?? controlModifier" not in s:
    anchor = "    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {"
    patch = """    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        if (terminalAccessory?.controlModifier ?? controlModifier),
           let text = markedText, text.count == 1,
           let scalar = text.unicodeScalars.first, scalar.isASCII {
            if let rangeToClear = _markedTextRange {
                beginTextInputEdit()
                textInputStorage.removeSubrange(rangeToClear.fullRange(in: textInputStorage))
                _markedTextRange = nil
                let start = rangeToClear.startPosition
                _selectedTextRange = TextRange(from: start, to: start)
                endTextInputEdit()
            }
            insertText(text)
            return
        }"""
    assert anchor in s, "SwiftTerm setMarkedText anchor changed"
    s = s.replace(anchor, patch, 1)
    p.write_text(s)
PY
if [ -d "$MIRRORS" ]; then
  mkdir -p $P/.swiftpm/configuration
  python3 - "$RESOLVED" "$MIRRORS" >$P/.swiftpm/configuration/mirrors.json <<'PY'
import json, os, sys
pins = json.load(open(sys.argv[1]))["pins"]
m = []
for p in pins:
    local = os.path.join(sys.argv[2], os.path.basename(p["location"]).removesuffix(".git") + ".git")
    if os.path.isdir(local):
        m.append({"original": p["location"], "mirror": local})
print(json.dumps({"object": m, "version": 1}, indent=1))
PY
fi

# 4. 编译（SDK 路径给 Package.swift 的 -isysroot 用）
export CONCH_IOS_SDK=$(ls -d "$SDKS"/darwin.artifactbundle/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS[0-9]*.sdk | tail -1)
echo "== swift build ($CONF)"
# SwiftPM 不跟踪 -lconch_wda / -lsculta_wasm：库换了要删掉旧可执行文件，否则增量编译不重链
for lib in Frameworks/ConchWDA.xcframework/ios-arm64/libconch_wda.a Frameworks/Sculta/ios-arm64/libsculta_wasm.a; do
  [ -f "$lib" ] && [ "$lib" -nt $P/.build/arm64-apple-ios/$CONF/Conch ] && rm -f $P/.build/arm64-apple-ios/$CONF/Conch
done
# Release 默认关掉 WMO 按文件并行编（16 核约 2.5 分钟；SwiftPM 的 release 默认 WMO 是单 frontend 进程单核约 7 分钟）。
# 需要严格对齐 Xcode/CI 的整模块优化时设 SWIFT_RELEASE_WMO=1（单核，约 7 分钟）；SWIFT_BUILD_THREADS 可改并行度。
THREADS=${SWIFT_BUILD_THREADS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}
OPT_FLAGS=(-Xswiftc -no-whole-module-optimization)
if [ "${SWIFT_RELEASE_WMO:-0}" = 1 ]; then
  OPT_FLAGS=(-Xswiftc -num-threads -Xswiftc "$THREADS")
fi
(cd $P && swift build --swift-sdks-path "$SDKS" --swift-sdk arm64-apple-ios -c $CONF \
  -j "$THREADS" "${OPT_FLAGS[@]}" 2>&1) | tee $B/build.log |
  grep -E "error:|Compiling|Build complete|Linking" | grep -vE "^\[[0-9]+/[0-9]+\] Compiling" || true
grep -q "Build complete" $B/build.log || {
  grep -E "error:" $B/build.log | sed -E "s#^$ROOT/##; s#^.*/build/linux/pkg/Sources/Conch/App/#Conch/#" | sort -u | head -40
  echo "编译失败（完整日志 $B/build.log）"; exit 1
}
bin=$P/.build/arm64-apple-ios/$CONF

# 5. 组装 Conch.app（结构对照 CI 包）
APP=$B/Payload/Conch.app
rm -rf $B/Payload && mkdir -p $APP/Frameworks $APP/PlugIns/ConchWidgets.appex
cp $bin/Conch $APP/
cp $bin/ConchWidgets $APP/PlugIns/ConchWidgets.appex/
# 依赖的资源包用缓存：SwiftTerm 的着色器要 Metal 编译器，swift-crypto/nio 的隐私清单包 Linux 宿主下 SwiftPM 不生成
cp -R $C/bundles/*.bundle $APP/
cp -R Frameworks/PDFium.xcframework/ios-arm64/PDFium.framework $APP/Frameworks/
rm -rf $APP/Frameworks/PDFium.framework/{Headers,Modules}
cp $C/Assets.car $C/AppIcon*.png $APP/
cp $C/libswiftCompatibilitySpan.dylib $APP/Frameworks/
# 基础镜像默认不打进包（外置，App 内从网址下载）；设置 CONCH_LINUX_ROOTFS 才内置一份
LINUX_ROOTFS="${CONCH_LINUX_ROOTFS:-}"
if [ -n "$LINUX_ROOTFS" ] && [ -f "$LINUX_ROOTFS" ]; then
  cp "$LINUX_ROOTFS" "$APP/linux-rootfs.erofs"
fi
# Kernarium 运行时及其 Metal / Mesa GPU 依赖框架（可选私有组件；公开库没有时跳过，对应功能不编入）
fw_names=()
for fw in KRuntime_6_18_4K.framework KosmicKrisp.framework MesaEGL.framework MesaGallium.framework; do
  if [ ! -d "Frameworks/$fw" ]; then
    echo "-- 缺少可选 framework：Frameworks/$fw（公开构建跳过，Linux VM/GPU 运行时功能关闭）" >&2
    continue
  fi
  fw_names+=("$fw")
  cp -R "Frameworks/$fw" "$APP/Frameworks/"
  rm -rf "$APP/Frameworks/$fw"/{Headers,Modules,_CodeSignature}
done
if [ ${#fw_names[@]} -gt 0 ]; then
python3 - "$APP/Frameworks" "${fw_names[@]}" <<'PY'
import pathlib, plistlib, sys
fw_dir = pathlib.Path(sys.argv[1])
for name in sys.argv[2:]:
    plist = fw_dir / name / "Info.plist"
    if plist.exists():
        data = plistlib.loads(plist.read_bytes())
        if data.get("MinimumOSVersion") != "18.0":
            data["MinimumOSVersion"] = "18.0"
            plist.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
PY
fi
python3 tools/linux/xcstrings.py $APP Conch/Localizable.xcstrings Conch/InfoPlist.xcstrings
printf 'APPL????' >$APP/PkgInfo
python3 tools/linux/info-plist.py "$APP" "$C" "$BUILD" "$(git rev-parse --short=7 HEAD)$(git diff --quiet HEAD -- Conch Shared ConchWidgets || echo +)" "$VERSION"

# 6. 打包
mkdir -p "$(dirname "$OUT")"
OUT=$(realpath "$OUT")
rm -f "$OUT" && (cd $B && zip -qry "$OUT" Payload)
echo "== 出包 $OUT ($(du -h "$OUT" | cut -f1)，${VERSION:-0.1.$BUILD} / build $BUILD)"
