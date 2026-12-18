#!/bin/bash
# Compile and package as build/Say Here.app
# Usage: ./build.sh            (signing identity picked automatically: $SIGN_ID > Story Engine's Developer ID > Apple Development certificate > ad-hoc)
#       ./build.sh install    (also copies it to /Applications and launches it)
#         On a Mac without Story Engine's Developer ID (a build from the public source) this makes Say Here Dev: bundle id here.say.mac.dev,
#         no auto-update, recordings in ~/.sayhere-dev; install replaces only /Applications/Say Here Dev.app and leaves the official app alone.
#         SAYHERE_DEV=1 forces the Dev build (not with release, which stops instead); SAYHERE_DEV=0 builds the official app even without
#         the Developer ID (private repository only; the maintainer signs with an Apple Development certificate or ad-hoc)
#       ./build.sh test       (maintainer only: needs the Developer ID. Test build build/Say Here Test.app: bundle id here.say.mac.test, no auto-update,
#                              sign-in callback sayhere-test:// so it doesn't take sayhere:// from the official app; installs to /Applications and launches, see TestBuild.swift)
#       ./build.sh release    (for distribution: Story Engine's Developer ID signature + Apple notarization, universal Apple silicon + Intel,
#                              one build/SayHere-<version>-<language>.dmg per language; plus, for auto-update,
#                              build/SayHere-<version>.zip and build/appcast.xml, see scripts/sparkle_update.sh)
#         Store the notarization credentials in the keychain first (once):
#         xcrun notarytool store-credentials sayhere-notary --key <AuthKey_XXX.p8> --key-id <XXX> --issuer <Issuer ID>
#         CI doesn't use the keychain profile; it passes the API key directly:
#         NOTARY_KEY_PATH=<AuthKey.p8> NOTARY_KEY_ID=<XXX> NOTARY_ISSUER=<Issuer ID>;
#         SKIP_SPARKLE=1 skips signing the auto-update package here (CI does it in a separate step; only that step gets the Sparkle private key)
set -euo pipefail
cd "$(dirname "$0")"

# The maintainer's Developer ID (Story Engine): release builds must be signed with it, everyday builds prefer it too (see the signing section below)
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
# release always builds the official app (Developer ID, notarized): there is no Dev release, so SAYHERE_DEV=1 stops here
# instead of being ignored (test ignores it and builds Say Here Test, as before)
if [[ "$MODE" == "release" && "${SAYHERE_DEV:-}" == "1" ]]; then
  echo "❌ SAYHERE_DEV=1 asks for Say Here Dev, but ./build.sh release only builds the official Say Here (Developer ID, notarized)."
  echo "   For a release, unset SAYHERE_DEV (or set it to 0). For Say Here Dev, run SAYHERE_DEV=1 ./build.sh (or ./build.sh install)."
  exit 1
fi
# test and release are built by the maintainer only (the test build turns on the plan simulator and reports no usage; release needs notarization):
# check the certificate before building.
# A build takes minutes, and checking late would also leave an app in build/ with the official bundle id and update feed
if [[ "$MODE" == "release" || "$MODE" == "test" ]] && [[ -z "$MAINTAINER_ID" ]]; then
  echo "❌ ./build.sh $MODE is for the maintainer only: it needs the “Developer ID Application: Story Engine” certificate."
  echo "   To build from source, run ./build.sh (or ./build.sh install). That makes Say Here Dev."
  echo "   （./build.sh $MODE 只给维护者用，要钥匙串里的 Developer ID 证书；从源码编请用 ./build.sh 或 ./build.sh install）"
  exit 1
fi
# A build from source by someone else (no such certificate on this Mac) must not pose as the official app: it becomes Say Here Dev
# (bundle id here.say.mac.dev, no auto-update).
# Otherwise it would share the official bundle id: shared settings, Sparkle would replace it with the official update, and install would delete
# the official app in /Applications.
# release and test are unaffected (release stops on SAYHERE_DEV=1, see above); SAYHERE_DEV=1 builds Dev on the maintainer's Mac too (to check how the public source builds),
# SAYHERE_DEV=0 builds the official app with or without the certificate (private repository only: the public source never builds the official bundle id)
DEV_BUILD=""
# Marker of the private repository: the release CI config, which the public source doesn't have.
# Not Resources/POLISH_PROMPT.md: the public README tells developers to put their own copy there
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
        # Private repository but no certificate: most likely a locked keychain, an expired certificate or a new Mac.
        # Don't quietly build Dev (after install you'd think the official app was replaced): stop and let the maintainer choose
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

# Release builds compile for both Apple silicon and Intel (universal binary, about twice the build time); otherwise only for this Mac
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
cp Resources/AGENT_GUIDE.md "$APP/Contents/Resources/"   # how-to-read guide for agents
# The clean-up prompt: in release builds clean-up always goes through the backend (the backend reads Resources/POLISH_PROMPT.md); the copy in the bundle
# is read only by the direct developer connection (SAYHERE_DIRECT=1 + OPENROUTER_API_KEY), and then TranscriptPolisher can read the same file
# from the source tree. So release builds leave it out, and our prompt doesn't ship with the app; everyday install / local builds still include it,
# which makes the direct connection sturdier. The backend reads the original file in the private repository and is unaffected.
# The public source doesn't have this file (the prompt stays on the backend): skipped when missing
[[ "${1:-}" == "release" || ! -f Resources/POLISH_PROMPT.md ]] || cp Resources/POLISH_PROMPT.md "$APP/Contents/Resources/"
cp -R Resources/i18n "$APP/Contents/Resources/"           # UI text for each language
cp Resources/AppIcon.icns "$APP/Contents/Resources/"      # app icon
cp Resources/StatusBar/*.png "$APP/Contents/Resources/"   # menu bar icons, @1x / @2x
cp Resources/Sounds/*.wav "$APP/Contents/Resources/"      # start / stop recording sounds (made by scripts/make_sounds.py)
cp Resources/SignIn/*.png "$APP/Contents/Resources/"      # Google's official colored G for the sign-in button (from the GoogleSignIn SDK, see SignInButtons.swift)
# Sparkle.framework for auto-update (a binary package downloaded by SwiftPM, already universal Apple silicon + Intel)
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
    <key>CFBundleShortVersionString</key><string>0.7.4</string>
    <key>CFBundleVersion</key><string>21</string>
    <!-- Sign-in: the say.here sign-in page returns to sayhere://auth?code=… when done (see Account.swift) -->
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
    <!-- Auto-update (Sparkle): checks the appcast in the background every 12 hours; updates must be signed with the EdDSA private key of the keychain account say-here, matching the public key here -->
    <key>SUFeedURL</key><string>https://say.here/appcast.xml</string>
    <key>SUPublicEDKey</key><string>pd+GX1xvs+ewtV/Up2SWVlZrkc+XWKDpc58X/N8qESw=</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUScheduledCheckInterval</key><integer>43200</integer>
    <!-- Declare the supported languages so Sparkle's update window follows the system language (otherwise only English / Chinese / Japanese) -->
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
# Test build: Say Here Test, installed next to the official app. The sign-in callback becomes sayhere-test://: when both apps register sayhere://,
# macOS hands it only to the one it remembers (the test build since 2026-11-23), and the official app could never sign in (hit on 2026-12-10).
# No auto-update (otherwise Sparkle would replace it with the official package)
if [[ "${1:-}" == "test" ]]; then
  PB=/usr/libexec/PlistBuddy
  $PB -c "Set :CFBundleIdentifier here.say.mac.test" -c "Set :CFBundleName Say Here Test" -c "Set :CFBundleDisplayName Say Here Test" \
      -c "Set :CFBundleURLTypes:0:CFBundleURLName here.say.mac.test.auth" -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 sayhere-test" \
      -c "Delete :SUFeedURL" -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"
fi
# Dev build (from the public source, see DEV_BUILD at the top): different bundle id and name, no auto-update. Sign-in callback sayhere-test://
# like the test build (the sign-in page understands app=test, see Account.callbackScheme), so it doesn't take sayhere:// from an installed official app
if [[ -n "$DEV_BUILD" ]]; then
  PB=/usr/libexec/PlistBuddy
  $PB -c "Set :CFBundleIdentifier here.say.mac.dev" -c "Set :CFBundleName Say Here Dev" -c "Set :CFBundleDisplayName Say Here Dev" \
      -c "Set :CFBundleURLTypes:0:CFBundleURLName here.say.mac.dev.auth" -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 sayhere-test" \
      -c "Delete :SUFeedURL" -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"
fi
# The explanation in the system permission prompt (microphone), in the system language
for lang in zh-Hans zh-Hant ja; do mkdir -p "$APP/Contents/Resources/$lang.lproj"; done
printf '"NSMicrophoneUsageDescription" = "录制屏幕时同步录下你的讲解语音，并转写成文字。";\n' > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
printf '"NSMicrophoneUsageDescription" = "錄製螢幕時同步錄下你的講解語音，並轉寫成文字。";\n' > "$APP/Contents/Resources/zh-Hant.lproj/InfoPlist.strings"
printf '"NSMicrophoneUsageDescription" = "画面の録画中にあなたの声を録音し、文字に書き起こします。";\n' > "$APP/Contents/Resources/ja.lproj/InfoPlist.strings"
mkdir -p "$APP/Contents/Resources/en.lproj"

# Release: strip the symbol table, then sign. nm on the release binary lists ~50,000 symbols, ~20,000 of them our own type / function names
# (PasteCheck.verify, InputFocus.classify…): a map for anyone reverse-engineering it. First extract the symbols into a dSYM in build/ for crash
# symbolication, then strip. The dSYM goes into neither the DMG nor the Sparkle zip (both package only the .app; the dSYM stays in build/);
# The release pipeline keeps it somewhere private.
# Strip before codesign (stripping invalidates the signature). Everyday install / local builds keep their symbols for debugging.
if [[ "${1:-}" == "release" ]]; then
  DSYM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  DSYM="build/SayHere-$DSYM_VERSION.dSYM"
  rm -rf "$DSYM"
  dsymutil "$APP/Contents/MacOS/SayHere" -o "$DSYM"
  # The dSYM must match this binary (same UUID) and have function info for every architecture, or this version's crashes can never be
  # symbolicated once stripped. Checked before signing and notarizing, so a problem stops the build right away
  dsym_uuids() { dwarfdump --uuid "$1" | awk '{print $2, $3}' | sort; }
  [[ -n "$(dsym_uuids "$APP/Contents/MacOS/SayHere")" && "$(dsym_uuids "$APP/Contents/MacOS/SayHere")" == "$(dsym_uuids "$DSYM")" ]] \
    || { echo "❌ ${DSYM} 和 App 的二进制 UUID 不同"; exit 1; }
  DSYM_FUNCS="$(dwarfdump --statistics "$DSYM" | sed -n 's/.*"#functions": \([0-9]*\).*/\1/p' | awk 'NR==1||$1<m{m=$1} END{print m+0}')"
  (( DSYM_FUNCS > 0 )) || { echo "❌ ${DSYM} 里有架构没有函数信息（dsymutil 没找到 .build 里的目标文件？）"; exit 1; }
  strip -rSx "$APP/Contents/MacOS/SayHere"   # -r keeps dynamically referenced symbols, -S drops debug symbols, -x drops local symbols (most Swift internal type names are local)
  echo "✅ 已剥离符号；dSYM 存到 ${DSYM}（私有，别放进 DMG / zip；函数最少的架构有 ${DSYM_FUNCS} 个）"
fi

# Sign with a fixed certificate so system permissions (screen recording / microphone) survive a rebuild; fall back to ad-hoc without one.
# Release builds must use Story Engine's Developer ID with a secure timestamp (required for notarization)
TIMESTAMP=""
if [[ "${1:-}" == "release" ]]; then
  SIGN_ID="$MAINTAINER_ID"
  [[ -n "$SIGN_ID" ]] || { echo "❌ 钥匙串里没有 “Developer ID Application: Story Engine …” 证书"; exit 1; }
  TIMESTAMP="--timestamp"
fi
# Everyday builds prefer the release Developer ID too: macOS ties screen recording and accessibility permissions to the signature;
# if the locally installed test and official builds are signed differently they count as two apps, and one switch leaves permissions
# "on but not working" (remove and grant again)
SIGN_ID="${SIGN_ID:-$MAINTAINER_ID}"
# Without a Developer ID use an Apple Development certificate, but always the same one: a development signature is known only by the name on
# the certificate; switch to one with a different name and macOS sees another app, so every accessibility and screen recording permission is lost
# (hit on 2026-11-19: this Mac has three development certificates, we used to take the first in the keychain list, whose order isn't stable,
# so any build could switch).
# First the certificate with the same name as the copy in /Applications (permissions carry over), else the first by name and fingerprint (the same every time)
if [[ -z "${SIGN_ID:-}" ]]; then
  DEV_IDS="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Apple Development' | awk '{h=$2; $1=""; $2=""; sub(/^ +/, ""); print $0 "\t" h}' | LC_ALL=C sort || true)"
  INSTALLED_CN="$(codesign -dvv "/Applications/${APP#build/}" 2>&1 | sed -n 's/^Authority=\(Apple Development: .*\)$/\1/p' | head -1 || true)"
  if [[ -n "$INSTALLED_CN" ]]; then
    SIGN_ID="$(printf '%s\n' "$DEV_IDS" | awk -F'\t' -v cn="\"$INSTALLED_CN\"" '$1 == cn {print $2; exit}')"
  fi
  SIGN_ID="${SIGN_ID:-$(printf '%s\n' "$DEV_IDS" | head -1 | cut -f2)}"
fi
SIGN_ID="${SIGN_ID:--}"
# Sign Sparkle's executables (XPC services included) one by one first (hardened runtime, required for notarization), then the app itself;
# no --deep for the app, so the app's entitlements aren't applied to Sparkle's components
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
  DEST="/Applications/${APP#build/}"   # Say Here.app for the official build; Say Here Dev.app for Dev, leaving the official app alone
  pkill -f "${APP#build/}/Contents/MacOS/SayHere" 2>/dev/null || true   # quit only the one being replaced (the test and Dev builds' processes are also named SayHere)
  if [[ -z "$DEV_BUILD" ]]; then
    pkill -x AgentCapture 2>/dev/null || true   # versions from before the rename
    rm -rf /Applications/AgentCapture.app       # old install from before the rename
  fi
  rm -rf "$DEST"
  cp -R "$APP" /Applications/
  env -u OPENROUTER_API_KEY open "$DEST"   # don't pass the terminal's development key on to the everyday app
  echo "✅ 已安装到 ${DEST} 并启动"
fi

if [[ "${1:-}" == "test" ]]; then
  # Quit only the test build (both processes are named SayHere, so no pkill -x)
  pkill -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" >/dev/null || break; sleep 0.5; done
  # Don't replace it while it's still running: open would just bring the old process forward and you'd be testing the old build
  ! pgrep -f "/Applications/Say Here Test.app/Contents/MacOS/SayHere" >/dev/null || { echo "❌ 测试版 5 秒内没退出，先手动退出再运行"; exit 1; }
  rm -rf "/Applications/Say Here Test.app"
  cp -R "$APP" /Applications/
  # Register the new Info.plist right away: the old test build registered sayhere://, and without re-registering macOS may still hand it
  # the official app's sign-in result
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Say Here Test.app"
  env -u OPENROUTER_API_KEY open "/Applications/Say Here Test.app"
  echo "✅ 测试版已安装到 /Applications/Say Here Test.app 并启动（登录回调 sayhere-test://）"
  # If macOS still hands sayhere:// to the test build (a remembered default), the official app still can't sign in: warn, don't change it for the user
  SAYHERE_OPENS="$(swift -e 'import AppKit; print(NSWorkspace.shared.urlForApplication(toOpen: URL(string: "sayhere://auth")!)?.path ?? "")' 2>/dev/null || true)"
  if [[ "$SAYHERE_OPENS" == *"Say Here Test.app"* ]]; then
    echo "⚠️ sayhere:// 仍由测试版打开，正式版会登录不上。改回正式版："
    echo "   swift -e 'import CoreServices; print(LSSetDefaultHandlerForURLScheme(\"sayhere\" as CFString, \"here.say.mac\" as CFString))'"
  fi
fi

# Release: notarize the app → staple the ticket → one DMG per language (the install window background is that language's "drag to Applications"
# guide) → sign, notarize and staple the DMGs.
# The DMG background is a fixed image that Finder doesn't switch by system language, so one package per language; the website serves the visitor's:
# build/SayHere-<version>-<language>.dmg
# Only some languages: DMG_LANGS="en zh-Hans" ./build.sh release (default: all of Resources/DMG/strings.json)
if [[ "${1:-}" == "release" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  # Notarization credentials: the API key file when NOTARY_KEY_ID is set (CI), otherwise the keychain profile (local)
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
  # DMGs are made with dmgbuild (installed once into build/.dmgvenv)
  VENV="build/.dmgvenv"
  [[ -x "$VENV/bin/python" ]] || /usr/bin/python3 -m venv "$VENV"
  "$VENV/bin/python" -c "import dmgbuild" 2>/dev/null || "$VENV/bin/pip" install -q "dmgbuild==1.6.5"
  read -r -a LANGS <<< "${DMG_LANGS:-$(/usr/bin/python3 -c 'import json; print(" ".join(json.load(open("Resources/DMG/strings.json"))))')}"
  Resources/DMG/render.sh build/dmg-bg "${LANGS[@]}"
  # If a "Say Here" volume is already mounted, the new one gets renamed and loses its background: unmount it first
  hdiutil detach "/Volumes/Say Here" -quiet 2>/dev/null || true
  PIDS=()
  for lang in "${LANGS[@]}"; do
    DMG="build/SayHere-$VERSION-$lang.dmg"
    # hdiutil sometimes reports "Resource busy" (common on GitHub's Mac runners): delete the partial DMG, unmount leftover volumes, retry, up to 3 times
    for try in 1 2 3; do
      "$VENV/bin/python" -I Resources/DMG/make_dmg.py "$APP" "build/dmg-bg/background-$lang.png" "$DMG" && break
      [[ $try -lt 3 ]] || { echo "❌ ${lang} 的 DMG 试了 3 次都没做成"; exit 1; }
      echo "⚠️ ${lang} 的 DMG 没做成，5 秒后再试"
      rm -f "$DMG"; hdiutil detach "/Volumes/Say Here" -quiet 2>/dev/null || true; sleep 5
    done
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
    # Send every language's DMG to notarization together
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
  # Auto-update: the notarized app zipped (one for all languages) + EdDSA signature + appcast.xml; once on the website, installed apps find it
  [[ -n "${SKIP_SPARKLE:-}" ]] || scripts/sparkle_update.sh "$APP" build
fi
