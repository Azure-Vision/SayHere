#!/bin/bash
# Makes the files for Sparkle auto-update (called at the end of ./build.sh release):
#   <output dir>/SayHere-<version>.zip   the notarized app (one for all languages), with an EdDSA signature
#   <output dir>/appcast.xml          the update feed, listing only this version; the app reads https://say.here/appcast.xml every 12 hours
# Usage: scripts/sparkle_update.sh <app path> <output dir> [download URL prefix, default https://say.here/download]
#   RELEASE_NOTES=<HTML file>  optional: release notes shown in the update window
# Signing key: locally the one in the keychain (made by Sparkle's generate_keys --account say-here); the script never reads out or prints the private key.
# The first time, the keychain may ask whether sign_update may use the key: choose "Always Allow".
# CI has no such keychain: the private key (the line generate_keys -x exports) is in the environment variable SPARKLE_ED_PRIVATE_KEY
# and goes to sign_update on standard input (--ed-key-file -), never into a file.
# Either way, the signature is then verified with the app's SUPublicEDKey (scripts/verify_sparkle_signature.swift); no appcast if it doesn't match.
set -euo pipefail
APP="$1"
OUT="$2"
PREFIX="${3:-https://say.here/download}"
cd "$(dirname "$0")/.."
TOOLS=".build/artifacts/sparkle/Sparkle/bin"   # Sparkle's own tools (downloaded by swift package resolve)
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
  # The public key in the app must pair with the private key in the keychain, or installed apps reject this update
  PUB="$("$TOOLS/generate_keys" --account "$ACCOUNT" -p 2>/dev/null | grep -oE '^[A-Za-z0-9+/=]{40,}$' || true)"
  [[ -n "$PUB" ]] || { echo "❌ 钥匙串里没有 Sparkle 签名密钥（账户 ${ACCOUNT}）"; exit 1; }
  [[ "$PUB" == "$PUBLIC_KEY" ]] || { echo "❌ App 的 SUPublicEDKey 和钥匙串里的签名密钥不是一对"; exit 1; }
fi

mkdir -p "$OUT"
ZIP="$OUT/SayHere-$VERSION.zip"
rm -f "$OUT"/SayHere-*.zip "$OUT/appcast.xml"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
SIG="$(sign_update "$ZIP")"   # prints sparkle:edSignature="…" length="…" (the signature isn't a secret, it can be public)
[[ "$SIG" =~ sparkle:edSignature=\"([^\"]+)\"\ length=\"([0-9]+)\" ]] || { echo "❌ sign_update 输出看不懂"; exit 1; }
ED_SIGNATURE="${BASH_REMATCH[1]}"
LENGTH="${BASH_REMATCH[2]}"
sign_update --verify "$ZIP" "$ED_SIGNATURE" >/dev/null
# Verify once more with the app's own public key (exactly what an installed app does when it gets the update)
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
