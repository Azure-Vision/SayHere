#!/bin/bash
# 编译并打包成 build/Say Here.app
# 用法：./build.sh            （签名身份自动选择：$SIGN_ID > Story Engine 的 Developer ID > Apple Development 证书 > ad-hoc）
#       ./build.sh install    （另外复制到 /Applications 并启动）
#         没有 Story Engine 的 Developer ID 的 Mac（从公开源码编的）编出来是 Say Here Dev：bundle id here.say.mac.dev、
#         不自动更新、录制放在 ~/.sayhere-dev，install 只换 /Applications/Say Here Dev.app，不碰正式版。
#         SAYHERE_DEV=1 强制编 Dev 版；SAYHERE_DEV=0 没有 Developer ID 也编正式版（只在私有仓库里认，维护者用 Apple Development 证书或 ad-hoc 签）
#       ./build.sh test       （只给维护者：要 Developer ID。测试版 build/Say Here Test.app：bundle id here.say.mac.test，不自动更新，
#                              登录回调用 sayhere-test://，免得和正式版抢 sayhere://；装到 /Applications 并启动，见 TestBuild.swift）
#       ./build.sh release    （发给别人用：Story Engine 的 Developer ID 签名 + Apple 公证，Apple 芯片和 Intel 通用，
#                              每种语言一个 build/SayHere-<版本>-<语言>.dmg；外加自动更新用的
#                              build/SayHere-<版本>.zip 和 build/appcast.xml，见 scripts/sparkle_update.sh）
#         公证凭据事先存进钥匙串（只需一次）：
#         xcrun notarytool store-credentials sayhere-notary --key <AuthKey_XXX.p8> --key-id <XXX> --issuer <Issuer ID>
#         CI 不用钥匙串里的 profile，直接给 API 密钥：
#         NOTARY_KEY_PATH=<AuthKey.p8> NOTARY_KEY_ID=<XXX> NOTARY_ISSUER=<Issuer ID>；
#         SKIP_SPARKLE=1 时不在这里签自动更新包（CI 单独一步做，Sparkle 私钥只给那一步）
set -euo pipefail
cd "$(dirname "$0")"

# 维护者的 Developer ID（Story Engine）：发布版必须用它签，平时编的也优先用它（见后面签名那段）
MAINTAINER_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Developer ID Application: Story Engine' | awk '{print $2}' || true)"
MODE="${1:-}"
case "${SAYHERE_DEV:-}" in
  ""|0|1) ;;
  *)
    echo "❌ SAYHERE_DEV must be 1 (Say Here Dev), 0 (official app, private repository only) or unset, not “${SAYHERE_DEV}”."
    echo "   （SAYHERE_DEV 只能是 1、0 或者不设）"
    exit 1
    ;;
esac
# test、release 只给维护者编（测试版会打开套餐模拟器、不报用量；发布版要公证）：先查证书再编。
# 编一次要几分钟，查晚了 build/ 里还会留下一个用正式版 bundle id、带更新地址的 App
if [[ "$MODE" == "release" || "$MODE" == "test" ]] && [[ -z "$MAINTAINER_ID" ]]; then
  echo "❌ ./build.sh $MODE is for the maintainer only: it needs the “Developer ID Application: Story Engine” certificate."
  echo "   To build from source, run ./build.sh (or ./build.sh install). That makes Say Here Dev."
  echo "   （./build.sh $MODE 只给维护者用，要钥匙串里的 Developer ID 证书；从源码编请用 ./build.sh 或 ./build.sh install）"
  exit 1
fi
# 别人从源码编的（这台 Mac 没有那个证书）别冒充正式版：编成 Say Here Dev（bundle id here.say.mac.dev、不自动更新）。
# 不然它和正式版同一个 bundle id：共用设置，Sparkle 会拿正式版的更新包把它换掉，install 还会删掉 /Applications 里的正式版。
# 发布版、test 不受影响；SAYHERE_DEV=1 在维护者的 Mac 上也编 Dev 版（核对公开源码的编法），
# SAYHERE_DEV=0 不管有没有证书都编正式版（只在私有仓库里认：公开的源码不编正式版的 bundle id）
DEV_BUILD=""
# 私有仓库的记号：发布用的 CI 配置，公开的源码里没有。
# 不拿 Resources/POLISH_PROMPT.md 当记号：公开的 README 让开发者自己放一份进去
PRIVATE_REPO=""
[[ -f .github/workflows/release.yml ]] && PRIVATE_REPO=1
dev_banner() {
  echo "================================================================================"
  echo "  Building Say Here Dev (here.say.mac.dev), not the official Say Here."
  echo "  It installs next to the official app as “Say Here Dev”, keeps its own settings"
  echo "  and recordings (~/.sayhere-dev), and never updates itself."
  echo "  （编的是 Say Here Dev，不是正式版：和正式版并排装，设置、录制分开，不自动更新）"
  echo "================================================================================"
}
if [[ "$MODE" != "release" && "$MODE" != "test" ]]; then
  case "${SAYHERE_DEV:-}" in
    1) DEV_BUILD=1 ;;
    0)
      if [[ -z "$PRIVATE_REPO" ]]; then
        echo "❌ SAYHERE_DEV=0 (build the official app) is for the maintainers' private repository. From source, use SAYHERE_DEV=1 or leave it unset."
        echo "   （SAYHERE_DEV=0 编正式版只给私有仓库用；从公开的源码编请用 SAYHERE_DEV=1 或者不设）"
        exit 1
      fi
      ;;
    "")
      if [[ -z "$MAINTAINER_ID" ]]; then
        # 私有仓库却找不到证书：多半是钥匙串锁着、证书过期或换了 Mac。
        # 别悄悄编成 Dev 版（install 完还以为换的是正式版）：停下来，让维护者选
        if [[ -n "$PRIVATE_REPO" ]]; then
          echo "❌ No “Developer ID Application: Story Engine” certificate, but this is the private repository, so it won't quietly build Say Here Dev."
          echo "   Official app: unlock the keychain or install the certificate (security find-identity -v -p codesigning must list it) and run again,"
          echo "                 or SAYHERE_DEV=0 ./build.sh … (signs the official app with an Apple Development certificate or ad-hoc)."
          echo "   Say Here Dev (what a public checkout builds): SAYHERE_DEV=1 ./build.sh …"
          echo "   （找不到 Developer ID 证书，可这是私有仓库，不自动改编 Dev 版。编正式版：解锁钥匙串、装好证书再运行，"
          echo "     或者 SAYHERE_DEV=0 ./build.sh …（用 Apple Development 证书或 ad-hoc 签）；编 Dev 版：SAYHERE_DEV=1 ./build.sh …）"
          exit 1
        fi
        DEV_BUILD=1
      fi
      ;;
  esac
fi
[[ -z "$DEV_BUILD" ]] || dev_banner

# 发布版同时编 Apple 芯片和 Intel（通用二进制，编译时间约翻倍）；平时只编本机的
ARCHS=()
[[ "${1:-}" == "release" ]] && ARCHS=(--arch arm64 --arch x86_64)
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)/SayHere"

APP="build/Say Here.app"
[[ "${1:-}" == "test" ]] && APP="build/Say Here Test.app"
[[ -n "$DEV_BUILD" ]] && APP="build/Say Here Dev.app"
rm -rf "$APP" build/AgentCapture.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SayHere"
cp Resources/AGENT_GUIDE.md "$APP/Contents/Resources/"   # 给 Agent 的读法说明
# 文字整理的提示词：发布版的 App 整理一律走后台（后台读 Resources/POLISH_PROMPT.md），bundle 里这份只有开发直连
# （SAYHERE_DIRECT=1 + OPENROUTER_API_KEY）才读，而直连时 TranscriptPolisher 也能从源码树读到同一份。所以发布版不打包它，
# 免得把我们的提示词随 App 发出去；平时 install / 本机编译仍带上，开发直连更稳。后台读的是私有仓库里的原文件，不受影响。
# 公开的源码里没有这份（提示词留在后台），没有就跳过
[[ "${1:-}" == "release" || ! -f Resources/POLISH_PROMPT.md ]] || cp Resources/POLISH_PROMPT.md "$APP/Contents/Resources/"
cp -R Resources/i18n "$APP/Contents/Resources/"           # 各语言的界面文字
cp Resources/AppIcon.icns "$APP/Contents/Resources/"      # App 图标
cp Resources/StatusBar/*.png "$APP/Contents/Resources/"   # 顶栏图标，@1x / @2x
cp Resources/Sounds/*.wav "$APP/Contents/Resources/"      # 开始 / 结束录制的提示音（scripts/make_sounds.py 生成）
cp Resources/SignIn/*.png "$APP/Contents/Resources/"      # 登录按钮上 Google 官方的彩色 G（取自 GoogleSignIn SDK，见 SignInButtons.swift）
# 自动更新用的 Sparkle.framework（SwiftPM 下载的二进制包，本身就是 Apple 芯片 + Intel 通用）
SPARKLE_FW=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
[[ -d "$SPARKLE_FW" ]] || { echo "❌ 找不到 ${SPARKLE_FW}，先运行 swift package resolve"; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Say Here</string>
    <key>CFBundleDisplayName</key><string>Say Here</string>
    <key>CFBundleIdentifier</key><string>here.say.mac</string>
    <key>CFBundleExecutable</key><string>SayHere</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>0.7.2</string>
    <key>CFBundleVersion</key><string>19</string>
    <!-- 登录：say.here 的登录网页完成后跳回 sayhere://auth?code=…（见 Account.swift） -->
    <key>CFBundleURLTypes</key>
    <array><dict>
        <key>CFBundleURLName</key><string>here.say.mac.auth</string>
        <key>CFBundleURLSchemes</key><array><string>sayhere</string></array>
    </dict></array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>NSMicrophoneUsageDescription</key><string>Say Here records your voice while you record the screen and turns it into text.</string>
    <key>NSHighResolutionCapable</key><true/>
    <!-- 自动更新（Sparkle）：每 12 小时在后台查一次 appcast；更新包要用钥匙串里 say-here 账户的 EdDSA 私钥签名，和这里的公钥对应 -->
    <key>SUFeedURL</key><string>https://say.here/appcast.xml</string>
    <key>SUPublicEDKey</key><string>pd+GX1xvs+ewtV/Up2SWVlZrkc+XWKDpc58X/N8qESw=</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUScheduledCheckInterval</key><integer>43200</integer>
    <!-- 声明支持的语言，Sparkle 的更新窗口才会按系统语言显示（否则只有英文 / 中文 / 日文） -->
    <key>CFBundleLocalizations</key><array>
        <string>en</string><string>zh-Hans</string><string>zh-Hant</string><string>ja</string><string>ko</string>
        <string>es</string><string>fr</string><string>de</string><string>it</string><string>pt-BR</string>
        <string>pt-PT</string><string>ru</string><string>uk</string><string>pl</string><string>nl</string>
        <string>sv</string><string>da</string><string>nb</string><string>fi</string><string>cs</string><string>tr</string>
        <string>el</string><string>he</string><string>ar</string><string>hi</string><string>id</string>
        <string>ms</string><string>th</string><string>vi</string><string>ro</string><string>hu</string><string>ca</string>
    </array>
</dict>
</plist>
PLIST
# 测试版：和正式版并排装的 Say Here Test。登录回调换成 sayhere-test://：两个 App 都注册 sayhere:// 时，
# macOS 只交给系统记着的那一个（2026-11-23 起记成了测试版），正式版就一直登录不上（2026-12-10 遇到）。
# 不自动更新（不然 Sparkle 会把它换成正式版的包）
if [[ "${1:-}" == "test" ]]; then
  PB=/usr/libexec/PlistBuddy
  $PB -c "Set :CFBundleIdentifier here.say.mac.test" -c "Set :CFBundleName Say Here Test" -c "Set :CFBundleDisplayName Say Here Test" \
      -c "Set :CFBundleURLTypes:0:CFBundleURLName here.say.mac.test.auth" -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 sayhere-test" \
      -c "Delete :SUFeedURL" -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"
fi
# Dev 版（从公开源码编的，见开头 DEV_BUILD）：换 bundle id 和名字，不自动更新。登录回调和测试版一样用 sayhere-test://
# （登录页认 app=test，见 Account.callbackScheme），不和装着的正式版抢 sayhere://
if [[ -n "$DEV_BUILD" ]]; then
  PB=/usr/libexec/PlistBuddy
  $PB -c "Set :CFBundleIdentifier here.say.mac.dev" -c "Set :CFBundleName Say Here Dev" -c "Set :CFBundleDisplayName Say Here Dev" \
      -c "Set :CFBundleURLTypes:0:CFBundleURLName here.say.mac.dev.auth" -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 sayhere-test" \
      -c "Delete :SUFeedURL" -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"
fi
# 系统权限提示里的说明文字（麦克风）按系统语言显示
for lang in zh-Hans zh-Hant ja; do mkdir -p "$APP/Contents/Resources/$lang.lproj"; done
printf '"NSMicrophoneUsageDescription" = "录制屏幕时同步录下你的讲解语音，并转写成文字。";\n' > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
printf '"NSMicrophoneUsageDescription" = "錄製螢幕時同步錄下你的講解語音，並轉寫成文字。";\n' > "$APP/Contents/Resources/zh-Hant.lproj/InfoPlist.strings"
printf '"NSMicrophoneUsageDescription" = "画面の録画中にあなたの声を録音し、文字に書き起こします。";\n' > "$APP/Contents/Resources/ja.lproj/InfoPlist.strings"
mkdir -p "$APP/Contents/Resources/en.lproj"

# 发布版：剥掉符号表再签名。release 二进制的 nm 里有约 5 万个符号、其中约 2 万个是我们自己的类型 / 函数名
# （PasteCheck.verify、InputFocus.classify…），逆向时等于送了张地图。先把符号抽进一份 dSYM 存到 build/ 供崩溃符号化，
# 再 strip。dSYM 不进 DMG、不进 Sparkle zip（都只打包 .app，dSYM 在 build/ 里），发布流程把它另存在不公开的地方。
# 必须在 codesign 之前 strip（strip 会使签名失效）。平时的 install / 本机版不剥，留着符号好调试。
if [[ "${1:-}" == "release" ]]; then
  DSYM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  DSYM="build/SayHere-$DSYM_VERSION.dSYM"
  rm -rf "$DSYM"
  dsymutil "$APP/Contents/MacOS/SayHere" -o "$DSYM"
  # dSYM 要和这个二进制对得上（UUID 一样）、每个架构都有函数信息，否则剥完符号后这一版的崩溃再也符号化不了。
  # 在签名、公证之前检查，有问题马上停
  dsym_uuids() { dwarfdump --uuid "$1" | awk '{print $2, $3}' | sort; }
  [[ -n "$(dsym_uuids "$APP/Contents/MacOS/SayHere")" && "$(dsym_uuids "$APP/Contents/MacOS/SayHere")" == "$(dsym_uuids "$DSYM")" ]] \
    || { echo "❌ ${DSYM} 和 App 的二进制 UUID 不同"; exit 1; }
  DSYM_FUNCS="$(dwarfdump --statistics "$DSYM" | sed -n 's/.*"#functions": \([0-9]*\).*/\1/p' | awk 'NR==1||$1<m{m=$1} END{print m+0}')"
  (( DSYM_FUNCS > 0 )) || { echo "❌ ${DSYM} 里有架构没有函数信息（dsymutil 没找到 .build 里的目标文件？）"; exit 1; }
  strip -rSx "$APP/Contents/MacOS/SayHere"   # -r 保留动态引用的符号，-S 去调试符号，-x 去本地符号（Swift 内部类型名多是本地符号）
  echo "✅ 已剥离符号；dSYM 存到 ${DSYM}（私有，别放进 DMG / zip；函数最少的架构有 ${DSYM_FUNCS} 个）"
fi

# 用固定证书签名，系统权限（屏幕录制/麦克风）在重新编译后不会失效；没有证书时退回 ad-hoc。
# 发布版必须用 Story Engine 的 Developer ID，并带安全时间戳（公证要求）
TIMESTAMP=""
if [[ "${1:-}" == "release" ]]; then
  SIGN_ID="$MAINTAINER_ID"
  [[ -n "$SIGN_ID" ]] || { echo "❌ 钥匙串里没有 “Developer ID Application: Story Engine …” 证书"; exit 1; }
  TIMESTAMP="--timestamp"
fi
# 平时编的也优先用发布版的 Developer ID：系统的录屏、辅助功能权限是按签名认的，
# 本机装的测试版和正式版签名不同，就会被当成两个 App，切换一次权限就“开着却不生效”（得删掉重新授权）
SIGN_ID="${SIGN_ID:-$MAINTAINER_ID}"
# 没有 Developer ID 时用 Apple Development 证书，但每次要用同一个：开发证书的签名只认证书上的名字，
# 换了一张名字不同的证书，macOS 就当成另一个 App，已经给的辅助功能、录屏权限全部失效（2026-11-19 遇到过：
# 这台 Mac 有三张开发证书，以前取钥匙串列表的第一张，顺序不固定，编一次就可能换一张）。
# 先用和 /Applications 里那份同名的证书（权限接着用），没有就按名字、指纹排序取第一张（每次一样）
if [[ -z "${SIGN_ID:-}" ]]; then
  DEV_IDS="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Apple Development' | awk '{h=$2; $1=""; $2=""; sub(/^ +/, ""); print $0 "\t" h}' | LC_ALL=C sort || true)"
  INSTALLED_CN="$(codesign -dvv "/Applications/${APP#build/}" 2>&1 | sed -n 's/^Authority=\(Apple Development: .*\)$/\1/p' | head -1 || true)"
  if [[ -n "$INSTALLED_CN" ]]; then
    SIGN_ID="$(printf '%s\n' "$DEV_IDS" | awk -F'\t' -v cn="\"$INSTALLED_CN\"" '$1 == cn {print $2; exit}')"
  fi
  SIGN_ID="${SIGN_ID:-$(printf '%s\n' "$DEV_IDS" | head -1 | cut -f2)}"
fi
SIGN_ID="${SIGN_ID:--}"
# Sparkle 里的可执行部分（含 XPC 服务）先逐个签名（hardened runtime，公证要求），再签 App 本身；
# App 不用 --deep，免得把 App 的 entitlements 套到 Sparkle 的组件上
SPARKLE_IN="$APP/Contents/Frameworks/Sparkle.framework"
for part in "$SPARKLE_IN/Versions/B/XPCServices/Installer.xpc" "$SPARKLE_IN/Versions/B/XPCServices/Downloader.xpc" \
            "$SPARKLE_IN/Versions/B/Autoupdate" "$SPARKLE_IN/Versions/B/Updater.app" "$SPARKLE_IN"; do
  codesign --force --options runtime $TIMESTAMP --preserve-metadata=entitlements --sign "$SIGN_ID" "$part"
done
codesign --force --options runtime $TIMESTAMP --sign "$SIGN_ID" \
  --entitlements /dev/stdin "$APP" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
ENT
echo "✅ 已生成 ${APP}（签名：${SIGN_ID}）"
[[ -z "$DEV_BUILD" ]] || dev_banner

if [[ "${1:-}" == "install" ]]; then
  DEST="/Applications/${APP#build/}"   # 正式版 Say Here.app；Dev 版 Say Here Dev.app，正式版不动
  pkill -f "${APP#build/}/Contents/MacOS/SayHere" 2>/dev/null || true   # 只退出要换的这一个（测试版、Dev 版的进程名也是 SayHere）
  if [[ -z "$DEV_BUILD" ]]; then
    pkill -x AgentCapture 2>/dev/null || true   # 改名前的版本
    rm -rf /Applications/AgentCapture.app       # 改名前装的旧版
  fi
  rm -rf "$DEST"
  cp -R "$APP" /Applications/
  env -u OPENROUTER_API_KEY open "$DEST"   # 别把终端里的开发 Key 带进日常用的 App
  echo "✅ 已安装到 ${DEST} 并启动"
fi

if [[ "${1:-}" == "test" ]]; then
  # 只退出测试版（两个的进程名都是 SayHere，不能 pkill -x）
  pkill -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" >/dev/null || break; sleep 0.5; done
  # 还没退出就别换：不然 open 只把旧进程叫到前面，测的还是旧版
  ! pgrep -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" >/dev/null || { echo "❌ 测试版 5 秒内没退出，先手动退出再运行"; exit 1; }
  rm -rf "/Applications/Say Here Test.app"
  cp -R "$APP" /Applications/
  # 马上让系统按新的 Info.plist 登记：旧的测试版登记的是 sayhere://，不重新登记的话系统可能还把正式版的登录结果交给它
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Say Here Test.app"
  env -u OPENROUTER_API_KEY open "/Applications/Say Here Test.app"
  echo "✅ 测试版已安装到 /Applications/Say Here Test.app 并启动（登录回调 sayhere-test://）"
  # 系统还把 sayhere:// 交给测试版的话（以前记下的默认设置），正式版仍然登录不上：提醒，不替用户改
  SAYHERE_OPENS="$(swift -e 'import AppKit; print(NSWorkspace.shared.urlForApplication(toOpen: URL(string: "sayhere://auth")!)?.path ?? "")' 2>/dev/null || true)"
  if [[ "$SAYHERE_OPENS" == *"Say Here Test.app"* ]]; then
    echo "⚠️ sayhere:// 仍由测试版打开，正式版会登录不上。改回正式版："
    echo "   swift -e 'import CoreServices; print(LSSetDefaultHandlerForURLScheme(\"sayhere\" as CFString, \"here.say.mac\" as CFString))'"
  fi
fi

# 发布：公证 App → 钉上公证票据 → 每种语言装一个 DMG（安装窗口底图是这种语言的“拖到 Applications”引导）→ DMG 签名、公证、钉票据。
# DMG 底图是固定图片，Finder 不会按系统语言换，所以一种语言一个包，官网按访客语言给对应的：build/SayHere-<版本>-<语言>.dmg
# 只出部分语言：DMG_LANGS="en zh-Hans" ./build.sh release（默认 Resources/DMG/strings.json 里的全部）
if [[ "${1:-}" == "release" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  # 公证凭据：给了 NOTARY_KEY_ID 就用 API 密钥文件（CI），否则用钥匙串里的 profile（本机）
  if [[ -n "${NOTARY_KEY_ID:-}" ]]; then
    NOTARY=(--key "${NOTARY_KEY_PATH:?NOTARY_KEY_ID 要和 NOTARY_KEY_PATH 一起给}" --key-id "$NOTARY_KEY_ID" \
            --issuer "${NOTARY_ISSUER:?NOTARY_KEY_ID 要和 NOTARY_ISSUER 一起给}")
  else
    NOTARY=(--keychain-profile "${NOTARY_PROFILE:-sayhere-notary}")
  fi
  ZIP="build/SayHere-notarize.zip"
  rm -f "$ZIP" build/SayHere-*.dmg
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" "${NOTARY[@]}" --wait
  xcrun stapler staple "$APP"
  rm -f "$ZIP"
  # 做 DMG 用 dmgbuild（装在 build/.dmgvenv，只装一次）
  VENV="build/.dmgvenv"
  [[ -x "$VENV/bin/python" ]] || /usr/bin/python3 -m venv "$VENV"
  "$VENV/bin/python" -c "import dmgbuild" 2>/dev/null || "$VENV/bin/pip" install -q "dmgbuild==1.6.5"
  read -r -a LANGS <<< "${DMG_LANGS:-$(/usr/bin/python3 -c 'import json; print(" ".join(json.load(open("Resources/DMG/strings.json"))))')}"
  Resources/DMG/render.sh build/dmg-bg "${LANGS[@]}"
  # 已经挂着一个“Say Here”卷的话新卷会改名、底图失效：先卸掉
  hdiutil detach "/Volumes/Say Here" -quiet 2>/dev/null || true
  PIDS=()
  for lang in "${LANGS[@]}"; do
    DMG="build/SayHere-$VERSION-$lang.dmg"
    # hdiutil 偶尔报 “Resource busy”（GitHub 的 Mac 机器上常见）：删掉半成品、卸掉残留的卷，再试，最多 3 次
    for try in 1 2 3; do
      "$VENV/bin/python" -I Resources/DMG/make_dmg.py "$APP" "build/dmg-bg/background-$lang.png" "$DMG" && break
      [[ $try -lt 3 ]] || { echo "❌ ${lang} 的 DMG 试了 3 次都没做成"; exit 1; }
      echo "⚠️ ${lang} 的 DMG 没做成，5 秒后再试"
      rm -f "$DMG"; hdiutil detach "/Volumes/Say Here" -quiet 2>/dev/null || true; sleep 5
    done
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
    # 各语言的 DMG 一起送去公证
    ( xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait > "build/notarize-$lang.log" 2>&1 \
        && grep -q "status: Accepted" "build/notarize-$lang.log" && xcrun stapler staple -q "$DMG" ) &
    PIDS+=($!)
  done
  FAILED=0
  for i in "${!PIDS[@]}"; do wait "${PIDS[$i]}" || { echo "❌ ${LANGS[$i]} 公证失败，见 build/notarize-${LANGS[$i]}.log"; FAILED=1; }; done
  [[ $FAILED == 0 ]] || exit 1
  rm -f build/notarize-*.log
  for lang in "${LANGS[@]}"; do spctl --assess --type open --context context:primary-signature "build/SayHere-$VERSION-$lang.dmg"; done
  spctl --assess --type execute -v "$APP"
  echo "✅ 已生成 ${#LANGS[@]} 个 DMG（签名 + 公证）：build/SayHere-$VERSION-<语言>.dmg"
  # 自动更新：已公证的 App 打成 zip（不分语言）+ EdDSA 签名 + appcast.xml，放官网后已安装的 App 会自己检测到
  [[ -n "${SKIP_SPARKLE:-}" ]] || scripts/sparkle_update.sh "$APP" build
fi
