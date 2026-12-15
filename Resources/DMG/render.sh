#!/bin/bash
# 把 background.html 渲染成各语言的 DMG 底图：<输出目录>/background-<语言>.png，1320×1080 像素、144 dpi（Finder 按 660×540pt 显示）。
# 用法：Resources/DMG/render.sh <输出目录> [语言…]   不写语言就渲染 strings.json 里的全部。需要 Google Chrome 和 Inter 字体
# （fonts/Inter.ttf，OFL 授权：没装就双击安装或拷进 ~/Library/Fonts；CI 由发布流程装）
set -euo pipefail
OUT="$(mkdir -p "$1" && cd "$1" && pwd)"; shift
cd "$(dirname "$0")"
# 没装 Inter 时 Chrome 会悄悄换成别的字体，底图就和以前的版本不一样了：先查，没装就停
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
