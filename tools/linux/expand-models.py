#!/usr/bin/env python3
"""把 SwiftData @Model 的宏展开拼回源码，给 Linux 编译用（Linux 工具链没有 SwiftDataMacros）。

    expand-models.py SRC.swift DUMP.txt OUT.swift

DUMP.txt 是 Mac 上 `swiftc -typecheck ... -Xfrontend -dump-macro-expansions` 的输出
（tools/linux/expand-models.sh 负责生成）。展开内容全部来自 Apple 的真编译器，这里只按位置拼接：
  - 去掉 `@Model`
  - 每个持久化属性：接上访问器（含 init 访问器），后面加伴生存储 `_<name>`
  - 类末尾加成员展开（_$backingData、schemaMetadata、init(backingData:) 等）
  - 文件末尾加扩展（PersistentModel / Observable 一致性）
`@Transient` 只是给 @Model 看的标记，自身展开为空，拼接时去掉。
"""
import hashlib
import re
import sys

src_path, dump_path, out_path = sys.argv[1:4]
src = open(src_path).read()
dump = open(dump_path).read()

SEP = "------------------------------\n"
parts = dump.split(SEP)
entries = []  # (name, body)
for i in range(0, len(parts) - 1, 2):
    name = parts[i].strip().splitlines()[-1] if parts[i].strip() else ""
    if name.startswith("@__swiftmacro_"):
        entries.append((name, parts[i + 1]))


def demangle(name):
    """@__swiftmacro_5Conch4HostC2id18_PersistedPropertyfMa_.swift -> (type, member, macro, kind)"""
    s = name[len("@__swiftmacro_"):].removesuffix(".swift")
    names = []
    i = 0
    member_follows = False
    while i < len(s) and s[i].isdigit():
        m = re.match(r"\d+", s[i:])
        n = int(m.group())
        i += len(m.group())
        names.append(s[i:i + n])
        i += n
        if s.startswith("LL", i):  # private 名字的区分符 <n>_<hash>LL，丢掉
            names.pop()
            i += 2
        if i < len(s) and s[i] == "C":  # 类后面跟成员名
            member_follows = True
            i += 1
    kind = re.match(r"fM([a-z])", s[i:])
    if not kind:
        raise SystemExit(f"认不出宏展开名: {name}")
    module, typ, *rest = names
    macro = rest[-1]
    member = rest[0] if member_follows and len(rest) == 2 else None
    return typ, member, macro, kind.group(1)


strip_transient = lambda t: re.sub(r"@Transient\s*", "", t)
members, extensions, accessors, peers = {}, {}, {}, {}
for name, body in entries:
    typ, member, macro, kind = demangle(name)
    if macro == "Transient":
        if body.strip():
            raise SystemExit(f"@Transient 展开不为空，脚本需要更新: {name}")
        continue
    if kind == "r":  # 成员属性：只是给属性加 @_PersistedProperty，其展开在 a/p 里
        continue
    body = strip_transient(body).rstrip("\n")
    if kind == "m" and macro == "Model":
        members[typ] = body
    elif kind == "e" and macro == "Model":
        extensions[typ] = body
    elif kind == "a" and macro == "_PersistedProperty":
        accessors[(typ, member)] = body
    elif kind == "p" and macro == "_PersistedProperty":
        peers[(typ, member)] = body
    else:
        raise SystemExit(f"没处理过的宏展开: {name} ({macro}, {kind})，脚本需要更新")

lines = src.split("\n")
out = []
i = 0
done_types = set()


def indent(text, pad):
    return "\n".join(pad + l if l.strip() else l for l in text.split("\n"))


while i < len(lines):
    line = lines[i]
    if line.strip() == "@Model":
        m = re.match(r"^(\s*)(?:final\s+)?class\s+(\w+)", lines[i + 1])
        if not m:
            raise SystemExit(f"@Model 下一行不是 class: {lines[i + 1]}")
        pad, typ = m.group(1), m.group(2)
        # 找类体范围（只数大括号；Host.swift 里的类体没有含大括号的字符串）
        depth = 0
        j = i + 1
        body_lines = []
        while True:
            l = lines[j]
            body_lines.append(l)
            depth += l.count("{") - l.count("}")
            if depth == 0 and "{" in "".join(body_lines):
                break
            j += 1
        cls = body_lines
        new = [cls[0]]
        d = cls[0].count("{") - cls[0].count("}")
        for l in cls[1:-1]:
            pm = re.match(r"^(\s*)var\s+(\w+)\s*:", l) if d == 1 else None
            if pm and (typ, pm.group(2)) in accessors:
                prop = pm.group(2)
                ppad = pm.group(1)
                acc = accessors.pop((typ, prop))
                new.append(l.rstrip() + " " + indent(acc, ppad).lstrip())
                if (typ, prop) in peers:
                    new.append(indent(peers.pop((typ, prop)), ppad))
            else:
                new.append(l)
            d += l.count("{") - l.count("}")
        new.append(indent("// —— @Model 成员展开 ——\n" + members.pop(typ), pad + "    "))
        new.append(cls[-1])
        out.extend(new)
        done_types.add(typ)
        i = j + 1
        continue
    out.append(line)
    i += 1

if accessors or peers or members:
    raise SystemExit(f"有展开没找到落点: {list(accessors) + list(peers) + list(members)}")

text = "\n".join(out).rstrip("\n") + "\n"
for typ in sorted(done_types):
    text += f"\n// —— @Model 扩展展开（{typ}）——\n" + extensions.pop(typ) + "\n"

sha = hashlib.sha256(src.encode()).hexdigest()
header = (f"// 自动生成，别手改：{src_path.split('/Conch/', 1)[-1]} 的 SwiftData @Model 预展开版（Linux 编译用）。\n"
          f"// 源文件 sha256: {sha}\n// 重新生成：tools/linux/expand-models.sh\n")
open(out_path, "w").write(header + text)
print(f"展开了 {', '.join(sorted(done_types))} -> {out_path}")
