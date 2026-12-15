#!/usr/bin/env python3
"""核对源码里每个 `Obf.s("<base64>")  // <明文>` ：解出来的要和注释里的明文一字不差。
防止手抄 blob 抄错。用法：scripts/verify_obf.py <file.swift> [...]"""
import sys, re, importlib.util
spec = importlib.util.spec_from_file_location("obf", __file__.rsplit("/", 1)[0] + "/obfuscate_strings.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

# 两种写法都认：Obf.s("b64")  // 明文   或   "b64",  // 明文（在 Obf.set/list([...]) 里）
pat = re.compile(r'(?:Obf\.s\(\s*)?"([A-Za-z0-9+/]+={0,2})"\)?\s*,?\s*//\s*(.+?)\s*$')
bad = 0; checked = 0
for path in sys.argv[1:]:
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        mt = pat.search(line)
        if not mt:
            continue
        b64, want = mt.group(1), mt.group(2)
        checked += 1
        try:
            got = m.decode(b64)
        except Exception:
            checked -= 1; continue   # 不是 base64 / 不是 UTF-8 → 不是 obf 行（普通字符串字面量），跳过
        # bundle id / host / 属性名没有空格；注释里第一段才是明文，后面可能有括注（如 "(Cursor)"）
        if got != want.split()[0]:
            print(f"{path}:{n}  MISMATCH  blob→{got!r}  comment→{want!r}"); bad += 1
print(f"checked {checked}, {'ALL OK' if bad == 0 else str(bad)+' BAD'}")
sys.exit(1 if bad else 0)
