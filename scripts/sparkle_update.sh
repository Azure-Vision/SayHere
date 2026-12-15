#!/bin/bash
# 生成 Sparkle 自动更新用的文件（./build.sh release 最后会调用）：
#   <输出目录>/SayHere-<版本>.zip   已公证的 App 打包（不分语言），带 EdDSA 签名
#   <输出目录>/appcast.xml          更新清单，只列这一版；App 每 12 小时读一次 https://say.here/appcast.xml
# 用法：scripts/sparkle_update.sh <App 路径> <输出目录> [下载地址前缀，默认 https://say.here/download]
#   RELEASE_NOTES=<HTML 文件>  可选：更新窗口里显示的更新说明
# 签名私钥：本机用钥匙串里的（Sparkle 的 generate_keys --account say-here 生成），脚本不读出、不打印私钥。
# 第一次签名时钥匙串可能弹窗问是否允许 sign_update 使用密钥：选“始终允许”。
# CI 没有那个钥匙串：私钥（generate_keys -x 导出的那一行）放在环境变量 SPARKLE_ED_PRIVATE_KEY 里，
# 经标准输入交给 sign_update（--ed-key-file -），不写进文件。
# 两种方式签完都用 App 的 SUPublicEDKey 再验一次（scripts/verify_sparkle_signature.swift），对不上就不出 appcast。
set -euo pipefail
APP="$1"
OUT="$2"
PREFIX="${3:-https://say.here/download}"
cd "$(dirname "$0")/.."
TOOLS=".build/artifacts/sparkle/Sparkle/bin"   # Sparkle 自带的工具（swift package resolve 时下载）
ACCOUNT="say-here"
[[ -x "$TOOLS/sign_update" ]] || { echo "❌ 找不到 $TOOLS/sign_update，先运行 swift package resolve"; exit 1; }

plist() { /usr/libexec/PlistBuddy -c "Print $1" "$APP/Contents/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
MINOS="$(plist LSMinimumSystemVersion)"

PUBLIC_KEY="$(plist SUPublicEDKey)"
if [[ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]]; then
  sign_update() { printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | tr -d '[:space:]' | "$TOOLS/sign_update" --ed-key-file - "$@"; }
else
  sign_update() { "$TOOLS/sign_update" --account "$ACCOUNT" "$@"; }
  # App 里的公钥要和钥匙串里的私钥是一对，否则已安装的 App 会拒绝这个更新
  PUB="$("$TOOLS/generate_keys" --account "$ACCOUNT" -p 2>/dev/null | grep -oE '^[A-Za-z0-9+/=]{40,}$' || true)"
  [[ -n "$PUB" ]] || { echo "❌ 钥匙串里没有 Sparkle 签名密钥（账户 ${ACCOUNT}）"; exit 1; }
  [[ "$PUB" == "$PUBLIC_KEY" ]] || { echo "❌ App 的 SUPublicEDKey 和钥匙串里的签名密钥不是一对"; exit 1; }
fi

mkdir -p "$OUT"
ZIP="$OUT/SayHere-$VERSION.zip"
rm -f "$OUT"/SayHere-*.zip "$OUT/appcast.xml"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
SIG="$(sign_update "$ZIP")"   # 输出 sparkle:edSignature="…" length="…"（签名不是密钥，可以公开）
[[ "$SIG" =~ sparkle:edSignature=\"([^\"]+)\"\ length=\"([0-9]+)\" ]] || { echo "❌ sign_update 输出看不懂"; exit 1; }
ED_SIGNATURE="${BASH_REMATCH[1]}"
LENGTH="${BASH_REMATCH[2]}"
sign_update --verify "$ZIP" "$ED_SIGNATURE" >/dev/null
# 再用 App 自己的公钥验一次（已安装的 App 收到更新时就是这么验的）
swift scripts/verify_sparkle_signature.swift "$PUBLIC_KEY" "$ED_SIGNATURE" "$ZIP"

/usr/bin/python3 -I - "$VERSION" "$BUILD" "$MINOS" "$PREFIX/$(basename "$ZIP")" "$ED_SIGNATURE" "$LENGTH" \
  "${RELEASE_NOTES:-}" "$OUT/appcast.xml" <<'PY'
import sys, email.utils
from xml.sax.saxutils import escape, quoteattr
version, build, minos, url, sig, length, notes_file, out = sys.argv[1:]
desc = ""
if notes_file:
    notes = open(notes_file, encoding="utf-8").read().replace("]]>", "]]]]><![CDATA[>")
    desc = f"\n      <description><![CDATA[{notes}]]></description>"
xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Say Here</title>
    <link>https://say.here/</link>
    <item>
      <title>Say Here {escape(version)}</title>
      <pubDate>{email.utils.formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{escape(minos)}</sparkle:minimumSystemVersion>{desc}
      <enclosure url={quoteattr(url)} length={quoteattr(length)} type="application/octet-stream" sparkle:edSignature={quoteattr(sig)}/>
    </item>
  </channel>
</rss>
"""
open(out, "w", encoding="utf-8").write(xml)
PY
echo "✅ 自动更新：${ZIP}（$VERSION / build ${BUILD}，已签名）+ $OUT/appcast.xml（下载地址 $PREFIX/）"
