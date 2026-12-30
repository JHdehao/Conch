#!/usr/bin/python3 -I
"""Linux 编译用的 SwiftDataMacros 替身（编译器宏插件，走 swift-syntax 的插件消息协议：
8 字节小端长度 + JSON）。Linux 工具链没有 Apple 的 SwiftDataMacros，Package.swift 用
-load-plugin-executable 把这个脚本挂成 SwiftDataMacros 模块。

只实现 Conch 用到的 @Query：展开文本逐字照抄 Xcode 26.2 的输出
（Mac 上 swiftc -Xfrontend -dump-macro-expansions 取得）：
    @Query(sort: \\Host.name) private var hosts: [Host]
  → 访问器  { get { _hosts.wrappedValue } }
  → 伴生    private(set) var _hosts: SwiftData.Query<[Host].Element, [Host]> = .init(sort: \\Host.name)
@Model 不在这里：Host.swift 用 tools/linux/generated/ 里 Mac 编译器预展开的版本。
遇到不认识的宏或写法就报编译错误，不猜。
"""
import json
import re
import struct
import sys

inp, out = sys.stdin.buffer, sys.stdout.buffer


def read():
    head = inp.read(8)
    if len(head) < 8:
        return None
    (n,) = struct.unpack("<Q", head)
    return json.loads(inp.read(n))


def send(msg):
    data = json.dumps(msg, ensure_ascii=False).encode()
    out.write(struct.pack("<Q", len(data)) + data)
    out.flush()


def error(syntax, message):
    loc = syntax["location"]
    pos = {"fileName": loc["fileName"], "offset": loc["offset"]}
    return {"expandMacroResult": {"expandedSource": None, "diagnostics": [{
        "message": message, "severity": "error", "position": pos,
        "highlights": [], "notes": [], "fixIts": []}]}}


def query(m):
    attr = m["attributeSyntax"]["source"].strip()
    am = re.fullmatch(r"@Query(?:\((.*)\))?", attr, re.S)
    decl = m["declSyntax"]["source"]
    rest = decl[decl.find(attr) + len(attr):] if attr in decl else decl
    dm = re.search(r"\bvar\s+(\w+)\s*:\s*([^=]+?)\s*$", rest, re.S)
    if not am or not dm:
        return error(m["attributeSyntax"], f"Linux 版 @Query 替身认不出这个写法: {decl.strip()}（改 tools/linux/swiftdata-macros.py）")
    args, name, typ = am.group(1) or "", dm.group(1), dm.group(2)
    if m["macroRole"] == "accessor":
        src = f"{{\n    get {{\n        _{name}.wrappedValue\n    }}\n}}"
    elif m["macroRole"] == "peer":
        src = f"private(set) var _{name}: SwiftData.Query<{typ}.Element, {typ}> = .init({args})"
    else:
        return error(m["attributeSyntax"], f"@Query 不该有 {m['macroRole']} 展开")
    return {"expandMacroResult": {"expandedSource": src, "diagnostics": []}}


while (msg := read()) is not None:
    kind, body = next(iter(msg.items()))
    if kind == "getCapability":
        send({"getCapabilityResult": {"capability": {"protocolVersion": 7}}})
    elif kind == "expandAttachedMacro" and body["macro"]["typeName"] == "QueryMacro":
        send(query(body))
    elif kind in ("expandAttachedMacro", "expandFreestandingMacro"):
        syn = body.get("attributeSyntax") or body["syntax"]
        send(error(syn, f"Linux 版 SwiftDataMacros 没实现 {body['macro']['typeName']}（见 tools/linux/swiftdata-macros.py）"))
    elif kind == "loadPluginLibrary":
        send({"loadPluginLibraryResult": {"loaded": False, "diagnostics": []}})
