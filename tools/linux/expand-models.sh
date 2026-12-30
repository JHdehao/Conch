#!/usr/bin/env bash
# 重新生成 tools/linux/generated/Host.swift（SwiftData @Model 预展开版，Linux 编译用）。
# 只有 Conch/Models/Host.swift 改了才需要跑；linux-build.sh 发现 sha256 对不上会提示。
# 需要一台有 Xcode 的 Mac（用 MAC=user@host 指定），只用它的编译器展开宏，不编整个工程。
set -euo pipefail
cd "$(dirname "$0")/../.."
MAC="${MAC:?请设置 MAC=user@host（一台装有 Xcode 的 Mac，仅用于展开 @Model 宏）}"
SRC=Conch/Models/Host.swift
dump=$(mktemp)
trap 'rm -f "$dump"' EXIT

# Host.swift 引用了别处的 Color(light:dark:)，给个桩让类型检查过；宏展开不依赖它
ssh -o BatchMode=yes "$MAC" 'd=$(mktemp -d) && cat > "$d/Host.swift" &&
  printf "import SwiftUI\nextension Color { init(light: Int, dark: Int) { self.init(.white) } }\n" > "$d/stub.swift" &&
  cd "$d" && xcrun -sdk iphoneos swiftc -typecheck -target arm64-apple-ios18.0 -swift-version 5 -module-name Conch \
    Host.swift stub.swift -Xfrontend -dump-macro-expansions 2>&1; rc=$?; rm -rf "$d"; exit $rc' <"$SRC" >"$dump" || {
  { rg -n 'error:' "$dump" || true; } | head -20 >&2
  echo "Mac 上类型检查失败（上面是报错）" >&2
  exit 1
}
python3 tools/linux/expand-models.py "$SRC" "$dump" tools/linux/generated/Host.swift
