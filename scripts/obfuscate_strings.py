#!/usr/bin/env python3
"""Obfuscates valuable strings (target apps' bundle ids, AX attribute names, etc.) into base64,
so `strings` on the shipped binary doesn't show them in plain text. Same algorithm as Sources/SayHere/Obf.swift:
  obf[i] = plain[i] ^ KEY[i % len(KEY)] ^ (i & 0xFF)   then base64
XOR is reversible: decoding is the same step. Not encryption, just a higher bar for static reverse engineering.

Usage:
  scripts/obfuscate_strings.py swift com.a.b com.c.d   # prints Obf.s("…") /* plaintext */ to paste into Swift
  scripts/obfuscate_strings.py encode <plaintext...>     # prints only the base64
  scripts/obfuscate_strings.py decode <base64...>        # decodes back to plaintext (to check a blob in Swift)
  scripts/obfuscate_strings.py selftest                  # self-test: the algorithm round-trips

Changing KEY means changing Obf.swift too and regenerating every blob."""
import sys
import base64

KEY = [0x5b, 0xa7, 0x13, 0xf2, 0x6e, 0xc4, 0x39, 0x8d,
       0x51, 0xbe, 0x02, 0xd6, 0x7a, 0x41, 0x9c, 0x28]


def _xor(data: bytes) -> bytes:
    return bytes((data[i] ^ KEY[i % len(KEY)] ^ (i & 0xFF)) for i in range(len(data)))


def encode(s: str) -> str:
    return base64.b64encode(_xor(s.encode("utf-8"))).decode("ascii")


def decode(b64: str) -> str:
    return _xor(base64.b64decode(b64)).decode("utf-8")


def _selftest() -> int:
    cases = ["", "a", "com.tinyspeck.slackmacgap", "AXReplaceRangeWithText",
             "public.app-category.graphics-design", "飞书", "a" * 300]
    ok = True
    for c in cases:
        if decode(encode(c)) != c:
            print("FAIL round-trip:", repr(c)); ok = False
    print("selftest:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__); return 2
    cmd, rest = argv[1], argv[2:]
    if cmd == "selftest":
        return _selftest()
    if cmd == "encode":
        for s in rest:
            print(encode(s))
        return 0
    if cmd == "decode":
        for b in rest:
            print(decode(b))
        return 0
    if cmd == "swift":
        for s in rest:
            print(f'Obf.s("{encode(s)}")  // {s}')
        return 0
    print(__doc__); return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
