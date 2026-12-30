#!/usr/bin/env python3
"""String Catalog (.xcstrings) -> <lang>.lproj/<Table>.strings / .stringsdict（二进制 plist），
代替 Mac 上的 xcstringstool，给 Linux 编译用。

    xcstrings.py OUT_DIR Foo.xcstrings [Bar.xcstrings ...]

规则对照 Xcode 26.2 的产物核对过（tools/linux-build.sh --check-strings）：
  - 某语言有 stringUnit 就写进 .strings（源语言里 state=new 的除外）；
  - 某语言有 plural 变体就写进 .stringsdict（%#@value@ 形式）；
  - 某语言一条都没有就不生成该表。
"""
import json
import os
import plistlib
import re
import sys

out_dir, *catalogs = sys.argv[1:]
SPEC = re.compile(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j)?([@dDiuUxXoOfeEgGcCsSpaA])")


def value_type(variants):
    for v in variants:
        m = SPEC.search(v)
        if m:
            return (m.group(1) or "") + m.group(2)
    return "@"


for path in catalogs:
    table = os.path.basename(path).removesuffix(".xcstrings")
    cat = json.load(open(path))
    strings, dicts = {}, {}
    for key, entry in cat["strings"].items():
        for lang, loc in entry.get("localizations", {}).items():
            if "stringUnit" in loc:
                if lang == cat["sourceLanguage"] and loc["stringUnit"].get("state") == "new":
                    continue  # Xcode 自动补的源语言位置参数版（%1$@），xcstringstool 不输出
                strings.setdefault(lang, {})[key] = loc["stringUnit"]["value"]
            elif "variations" in loc:
                var = loc["variations"]
                if set(var) != {"plural"}:
                    raise SystemExit(f"{table}: 「{key}」({lang}) 有 {list(var)} 变体，脚本只支持 plural")
                cats = {c: u["stringUnit"]["value"] for c, u in var["plural"].items()}
                dicts.setdefault(lang, {})[key] = {
                    "NSStringLocalizedFormatKey": "%#@value@",
                    "value": {
                        "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                        "NSStringFormatValueTypeKey": value_type(cats.values()),
                        **cats,
                    },
                }
            elif "substitutions" in loc:
                raise SystemExit(f"{table}: 「{key}」({lang}) 用了 substitutions，脚本不支持")
    for kind, data in (("strings", strings), ("stringsdict", dicts)):
        for lang, d in data.items():
            os.makedirs(f"{out_dir}/{lang}.lproj", exist_ok=True)
            with open(f"{out_dir}/{lang}.lproj/{table}.{kind}", "wb") as f:
                plistlib.dump(d, f, fmt=plistlib.FMT_BINARY, sort_keys=True)
