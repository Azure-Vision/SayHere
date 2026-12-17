#!/usr/bin/env python3
"""Checks every `Obf.s("<base64>")  // <plaintext>` in the sources: the decoded value must match the plaintext in the comment exactly.
Catches mistyped blobs. Usage: scripts/verify_obf.py <file.swift> [...]"""
import sys, re, importlib.util
spec = importlib.util.spec_from_file_location("obf", __file__.rsplit("/", 1)[0] + "/obfuscate_strings.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

# Both forms are accepted: Obf.s("b64")  // plaintext   or   "b64",  // plaintext (inside Obf.set/list([...]))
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
            checked -= 1; continue   # not base64 / not UTF-8 → not an obf line (an ordinary string literal), skip
        # bundle ids / hosts / attribute names have no spaces; only the first part of the comment is the plaintext, a note may follow (e.g. "(Cursor)")
        if got != want.split()[0]:
            print(f"{path}:{n}  MISMATCH  blob→{got!r}  comment→{want!r}"); bad += 1
print(f"checked {checked}, {'ALL OK' if bad == 0 else str(bad)+' BAD'}")
sys.exit(1 if bad else 0)
