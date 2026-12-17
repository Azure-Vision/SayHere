#!/bin/bash
# Renders background.html into a DMG background per language: <output dir>/background-<language>.png, 1320×1080 pixels, 144 dpi (Finder shows 660×540pt).
# Usage: Resources/DMG/render.sh <output dir> [language…]   Without languages it renders all of strings.json. Needs Google Chrome and the Inter font
# (fonts/Inter.ttf, OFL license: if missing, double-click to install or copy into ~/Library/Fonts; CI installs it in the release workflow)
set -euo pipefail
OUT="$(mkdir -p "$1" && cd "$1" && pwd)"; shift
cd "$(dirname "$0")"
# Without Inter, Chrome quietly substitutes another font and the background no longer matches earlier versions: check first, stop if it's missing
printf 'import AppKit\nexit(NSFontManager.shared.availableMembers(ofFontFamily: "Inter") == nil ? 1 : 0)\n' | swift - \
  || { echo "❌ 没装 Inter 字体：打开 Resources/DMG/fonts/Inter.ttf 安装（或拷进 ~/Library/Fonts）后再试"; exit 1; }
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
LANGS=("$@")
[[ ${#LANGS[@]} -eq 0 ]] && LANGS=($(/usr/bin/python3 -c 'import json; print(" ".join(json.load(open("strings.json"))))'))
{ printf 'window.STRINGS = '; cat strings.json; printf ';\n'; } > _strings.js
trap 'rm -f "$PWD/_strings.js"' EXIT
for lang in "${LANGS[@]}"; do
  png="$OUT/background-$lang.png"
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=2 \
    --window-size=660,540 --allow-file-access-from-files \
    --screenshot="$png" "file://$PWD/background.html?lang=$lang" 2>/dev/null
  sips -s dpiWidth 144 -s dpiHeight 144 "$png" >/dev/null
done
echo "已渲染 ${#LANGS[@]} 张底图到 $OUT"
