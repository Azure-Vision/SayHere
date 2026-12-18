<p align="center">
  <img src="assets/icon.png" width="112" alt="Say Here 图标">
</p>

<h1 align="center">Say Here</h1>

<p align="center">
  <b>说出来，指出来，贴过去。</b><br>
  看得见屏幕的 Mac 语音输入。
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-1a1a1a" alt="MIT 许可证"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-1a1a1a?logo=apple&logoColor=white" alt="macOS 14 及以上">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="https://say.here/download"><img src="https://img.shields.io/badge/下载-Mac%20版-FF4B2B" alt="下载 Mac 版"></a>
  <a href="https://say.here"><img src="https://img.shields.io/badge/官网-say.here-77736B" alt="官网 say.here"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文
</p>

<p align="center">
  <a href="https://say.here/zh-Hans/#film"><img src="assets/launch-poster.zh-CN.png" width="720" alt="播放 52 秒的 Say Here 短片（英文原声，中文字幕）：“How do you show AI this?”"></a>
</p>

按住 <kbd>fn</kbd> 说话；光靠嘴说不清的时候，晃一晃鼠标，激光笔就亮起来，Say Here 会把你指的地方截下来。松开 fn，整理好的文字连同标了位置的截图，直接贴进你正在用的 App：AI 对话框、Claude Code、Slack、微信、邮件都行。

Say Here 是一个常驻顶栏的原生小工具，目前在公测（Beta）。这个仓库就是 Mac 版 App 的完整源码。

<p align="center">
  <a href="https://say.here/download"><b>下载 Mac 版</b></a> · <a href="#从源码编译">从源码编译</a> · <a href="https://say.here/zh-Hans/">官网</a>
</p>

<p align="center">
  <a href="https://github.com/Azure-Vision/SayHere/stargazers">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/star-dark.zh-CN.png">
      <img src="assets/star-light.zh-CN.png" width="720" alt="如果 Say Here 帮你省下了时间，欢迎在 GitHub 上点个 Star。Star 能让更多 Mac 用户发现它。">
    </picture>
  </a>
</p>

## 为什么做它

坐在同事旁边，你只要指着屏幕说一句“这个，跟另外两个对齐”。换成跟 AI 说，就得打一长串：“定价页中间那张 Pro 卡片上的 Choose 按钮，比左右两个低了大约 12 像素……”

Say Here 让你像跟同事说话一样跟 AI 说话：它把你说的话，和你说话时指过、划选过的每一处截图，按时间对齐交给对方。大多数 Agent 看不了视频，一口气塞十几张图又费 token，所以给 Agent 的版本以文字为主，截图只写文件路径，文字说不清时它再去打开。

<p align="center">
  <img src="assets/demo.gif" width="800" alt="按住 fn，一边说“这个按钮比另外两个低，帮我对齐”，一边用红色激光笔圈住那个按钮；松开后，文字和标好位置的截图一起贴进 Claude，Claude 随即改好了 CSS。">
</p>

## 功能

- **按住说话**：默认 <kbd>fn</kbd>，也可以换成单个修饰键（比如右 <kbd>⌥</kbd>）、组合键或鼠标按键。可以按住说、松开停，也可以按一下开始、再按一下结束。
- **激光笔**：说话时晃一晃或绕个圈就是“指”。能认出打勾、打叉和箭头。想指得更准，也可以改成按住某个键时才算“指”。
- **划选也会记下来**：边说边拖动划选，划选的地方会有一张局部截图和一张全屏截图，标出位置。划选的文字通过系统辅助功能逐字读取，读不到时用 OCR。单纯的点击不记。多块屏幕也支持。
- **云端或本机转写**：云端是边说边转，松开后约 0.2 秒出字；本机转写用 [WhisperKit](https://github.com/argmaxinc/WhisperKit) 跑 Whisper，声音不出这台 Mac。
- **可选的整理**：去掉“嗯”“那个”和说错重来的部分，参照屏幕上的文字改正听错的人名和术语，保留你说话的风格。原文一直保留。
- **按目标 App 贴不同的版本**：Agent、终端、代码编辑器拿到带绝对路径的 Markdown；微信、iMessage、飞书这类聊天软件拿到图文混排；Slack、ChatGPT 拿到文字和附件。光标不在输入框里时，结果放在剪贴板，并弹出一张可以修改的卡片。
- **按 App 切换语气**：私人聊天、工作聊天、邮件、AI 与编程各有一套标点和大小写规则，你说的词不会被改。
- **会学习的词表**：可以手动加人名、术语，也可以从别的听写软件或系统“文本替换”里导入；你改正了结果里的错词，它会记住。
- **历史与统计**：每次录制都能回放、重新转写；按 <kbd>⌃</kbd><kbd>⌥</kbd><kbd>V</kbd> 可以把上一次的结果再贴一遍。
- **原生、轻巧**：SwiftUI + AppKit 编写，用 [Sparkle](https://sparkle-project.org) 自动更新。界面有 32 种语言，说话的语言自动识别。

## 工作原理

```text
 按住 fn ──▶ 边说边指 ──▶ 松开 ──▶ 转写 ──▶ 整理 ──▶ 粘贴
             │                    云端或本机   可选     到你正在用的 App
             ├─ 声音（麦克风）
             ├─ 屏幕（ScreenCaptureKit）
             └─ 划选、激光笔
```

1. **录制**：按住期间录下你的声音和光标所在的那块屏幕，并记下划选（拖动）和“指”的动作，点击不记。截图在每个动作发生的那一刻实时截取。
2. **转写**：每个词都带时间戳，所以每个动作都能对到你当时正在说的那句话。
3. **整理（可选）**：去掉口头禅，对照屏幕上的文字改正听错的词。
4. **生成笔记**：以你说的话为主线，每个动作单独一行、以 `>` 开头，写在它所属的那段话上面。界面语言是中文时，动作描述也是中文：

   ```markdown
   > 指着 按钮「选择」 (00:02-00:04, Safari, 截图：`/Users/you/.sayhere/x7w4/1.jpg`)

   这个按钮比另外两个低，帮我对齐。

   （以上用户一边操作一边口述，读法见 https://say.here/agent.md）
   ```

5. **粘贴**：光标在输入框里就直接贴进去，并确认真的贴上了；否则留在剪贴板里。

每次录制都是一个普通文件夹，Agent 可以直接打开：

```text
~/.sayhere/x7w4/
├── session.md        上面那份笔记
├── 1.jpg  1-full.jpg  1.txt   第 1 个动作的局部截图、全屏截图、全屏 OCR 文字
├── rec.mp4           完整录屏（默认保留 1 天）
├── transcript.json   带时间戳的转写（含整理前的原文）
└── events.jsonl      每行一条记下的鼠标动作（移动、划选、指示）
```

给 Agent 看的读法说明是 [`Resources/AGENT_GUIDE.md`](Resources/AGENT_GUIDE.md)（线上地址 [say.here/agent.md](https://say.here/agent.md)），每个对话里读一遍就够了。

## 安装

### 直接下载

从 **[say.here/download](https://say.here/download)** 下载经过 Apple 公证的 DMG。安装包同时支持 Apple 芯片和 Intel，需要 macOS 14 或更高版本；Intel Mac 上的本机转写会慢很多。把 Say Here 拖进“应用程序”后打开，设置向导会带你登录、开好权限。

**套餐**：使用 Say Here 需要注册一个免费的 say.here 账号，新账号先试用 Pro。免费版功能都在，只是转写在本机进行、不做整理，单次录音最长 3 分钟；Pro 用云端转写和整理。价格见 [say.here](https://say.here)。

### 从源码编译

需要 macOS 14 及以上，以及带 Swift 6 工具链的 Xcode（正式版用 Xcode 26 编译）。

```bash
git clone https://github.com/Azure-Vision/SayHere.git
cd SayHere
./build.sh            # 编译、打包、签名 → build/Say Here Dev.app
./build.sh install    # 同上，再复制到 /Applications 并启动
```

自己编译的版本叫 **Say Here Dev**（Bundle ID `here.say.mac.dev`），`build.sh` 会用一个醒目的提示说明这一点。它和正式版并排安装、不会替换它，设置和录制（`~/.sayhere-dev/`）各存各的，也不会自动更新：要更新就拉取代码重新编译。

`build.sh` 先跑 `swift build -c release`，再拼出 `.app`（Info.plist、资源文件、`Sparkle.framework`）并签名。第一次编译时 SwiftPM 会拉取 WhisperKit 和 Sparkle；如果提示找不到 `Sparkle.framework`，先运行 `swift package resolve` 再重试。

<details>
<summary><b>关于代码签名</b>（权限老是失效时看这里）</summary>

<br>

macOS 按代码签名记住辅助功能和录屏权限。`build.sh` 按下面的顺序挑签名身份：

1. 环境变量 `$SIGN_ID`（如果你设了）
2. 维护者的 Developer ID 证书（你不会有）
3. 钥匙串里的 **Apple Development** 证书
4. **ad-hoc** 签名（`-`）

ad-hoc 签名能用，但每编译一次，macOS 都会当成一个新 App，辅助功能和录屏权限得重新打开。用免费的 Apple Development 证书（Xcode → 设置 → 账户）就不会有这个问题：

```bash
security find-identity -v -p codesigning           # 列出可用的签名身份
SIGN_ID="Apple Development: Your Name (TEAMID)" ./build.sh install
```

另外要注意：

- `./build.sh install` 只替换 `/Applications/Say Here Dev.app`，不会动已安装的正式版 Say Here。
- Say Here Dev 没有更新源，Sparkle 不会把正式版推给它。
- 两个 App 同时开着时，按住说话的键两边都会响应。退出其中一个，或者给它们设不同的键。
- Say Here Dev 的录制存在 `~/.sayhere-dev/`，它的自动清理不会碰正式版的 `~/.sayhere/`。两个 App 共用下载好的本机语音识别模型。
- `./build.sh test` 和 `./build.sh release`（公证过的 DMG 和自动更新包）只给维护者用，没有 Developer ID 证书会马上停下。发布还需要 App Store Connect 公证凭据和 Sparkle 签名私钥。

</details>

## 权限

设置向导会逐个说明为什么需要，开好后自动打勾。之后也可以在 **设置 → 权限** 里查看。

| 权限 | 用来做什么 | 没有的话 |
|---|---|---|
| **麦克风** | 听你说话。 | 只录屏幕和鼠标，不录声音。 |
| **屏幕与系统录音** | 截下你指的地方，以及录屏。**不录**系统声音。 | 什么都截不了。开启后 macOS 可能要求重新打开 Say Here。 |
| **辅助功能** | 按住说话的快捷键和鼠标按键、自动粘贴进输入框、准确读出划选的文字和按钮名。 | 划选的文字改用 OCR 识别，可能有错。<kbd>⌥</kbd><kbd>⌘</kbd><kbd>R</kbd> 开始 / 结束快捷键照样能用。 |

## 隐私与数据

录制文件都存在本机的 `~/.sayhere/` 里（自己编译的 Say Here Dev 存在 `~/.sayhere-dev/`），不进 Time Machine 备份。默认录屏视频 1 天后删除，其余内容 7 天后删除，整个文件夹最多占用 2 GB。这三项都能在 **设置 → 数据与隐私** 里修改。

下面是所有可能离开你这台 Mac 的数据：

| 内容 | 发到哪里 | 什么时候 |
|---|---|---|
| 你的声音 | 用 say.here 发的临时令牌，从你的 Mac **直接**传给语音识别服务商，不经过 say.here 的服务器 | 只在云端转写时。选了“本机”，声音不出这台 Mac |
| 识别提示词：光标附近屏幕上的词、你词表里的词 | 语音识别服务商 | 只在云端转写时 |
| 要整理的文字：你说的话和相关的屏幕文字，**从不包括截图** | say.here，再转给语言模型 | 开着整理时（试用或 Pro） |
| 少量拿不准的改词（简短的“改前 → 改后”，从不发整句） | say.here | 从你的修改里学词、规则拿不准时 |
| 使用统计：耗时、出错、闪退和卡死报告，带这台 Mac 的随机编号，登录时还关联你的账户；**不含声音、截图和文字** | say.here | 默认开启；在欧盟 / 欧洲经济区、英国、瑞士默认关闭，需要你自己打开。开关在 **设置 → 数据与隐私 → 分享使用统计** |
| “帮助改进 Say Here”分享的录制：声音、转写、截图、操作时间线 | say.here（存放在美国） | 只在这个开关打开时。默认开还是关取决于地区和账号；本机转写的录制、免费版、用过密码管理器的录制一律不传。可以在 **设置 → 数据与隐私** 关掉，并删除已分享的内容 |
| 你发送的反馈，附最近 10 次录制的诊断记录（只有耗时等数字） | say.here | 你发送反馈时。勾选了才会附上最近一次录制 |
| 账号和套餐核对，以及一个用于限流的随机设备号 | say.here | 使用期间 |
| 检查更新 | say.here/appcast.xml | 约每 12 小时一次（Sparkle） |

对应的代码在 [`Telemetry.swift`](Sources/SayHere/Telemetry.swift)、[`Contribute.swift`](Sources/SayHere/Contribute.swift)、[`Backend.swift`](Sources/SayHere/Backend.swift)、[`CloudTranscriber.swift`](Sources/SayHere/CloudTranscriber.swift) 和 [`TranscriptPolisher.swift`](Sources/SayHere/TranscriptPolisher.swift)。完整的隐私政策见 [say.here](https://say.here/privacy/)。

## 配置

绝大多数设置都在主窗口里（点顶栏图标 → **打开 Say Here…**）。少数高级选项存在 user defaults 里，这样改，然后重新打开 App：

```bash
defaults write here.say.mac keepDays -float 14       # 正式版
defaults write here.say.mac.dev keepDays -float 14   # 自己编译的 Say Here Dev
```

| 键 | 默认值 | 作用 |
|---|---|---|
| `transcriptionMode` | `cloud` | `cloud` 或 `local`（也可以在 **设置 → 转写与整理** 里选） |
| `whisperModel` | `openai_whisper-large-v3-v20240930_turbo_632MB` | 本机转写用的 WhisperKit 模型 |
| `keepDays` / `keepVideoDays` / `maxTotalGB` | `7` / `1` / `2` | `~/.sayhere` 的自动清理（Say Here Dev 是 `~/.sayhere-dev`） |
| `shareUsageData` | 按地区 | 使用统计 |
| `apiBase` | `https://say.here` | 后台地址。环境变量 `SAYHERE_API` 优先 |
| `featureContribute` | `true` | 设为 `false` 时完全隐藏“帮助改进 Say Here” |
| `featureAccount` | `true` | 设为 `false` 时关闭登录和套餐（开发用，见下文） |

<details>
<summary><b>不连官方服务也能开发</b></summary>

<br>

云端转写和整理走 say.here 的托管服务，这样 App 里不用放任何服务商的 Key。那套服务不在这个仓库里。想不注册账号就改 App：

```bash
defaults write here.say.mac.dev featureAccount -bool false
defaults write here.say.mac.dev transcriptionMode local
```

然后重新打开 App。本机转写第一次要下载约 0.6 GB 的模型，之后录制、指点、截图、粘贴都能离线完成。

开发时设 `SAYHERE_DIRECT=1`，再给上你自己的服务商 API Key，就能绕过后台直接调用服务商，具体见 [`Backend.swift`](Sources/SayHere/Backend.swift)、[`CloudTranscriber.swift`](Sources/SayHere/CloudTranscriber.swift)、[`TranscriptPolisher.swift`](Sources/SayHere/TranscriptPolisher.swift) 开头的注释。托管服务用的整理提示词不在这个仓库里：要直连整理，把你自己的系统提示词放进 `Resources/POLISH_PROMPT.md`（已在 .gitignore 里）。环境变量只有从终端启动可执行文件（`"build/Say Here Dev.app/Contents/MacOS/SayHere"`）时才会传给 App。

</details>

## 目录结构

```text
Package.swift          SwiftPM 配置：一个可执行目标，依赖 WhisperKit + Sparkle
build.sh               编译、打包、签名（维护者发版时还负责公证和打包 DMG）
Resources/             给 Agent 的读法说明、32 种界面语言（i18n/）、提示音、顶栏和 App 图标、DMG 制作脚本
scripts/               发版辅助、字符串混淆、提示音和翻译生成脚本
Sources/SayHere/       App 源码
```

<details>
<summary><b>Sources/SayHere 按职责分组</b></summary>

<br>

| 职责 | 文件 |
|---|---|
| **App 与生命周期** | `main.swift`（入口，以及 `--…` 调试命令和自检）、`AppDelegate`、`AppInstall`、`Updater`、`UpdateBanner`、`Features`、`TestBuild`、`L`（多语言）、`Diag`、`Compat`、`Deadline` |
| **快捷键与录制** | `FnKey`、`HotKey`、`MouseTalkKey`、`Shortcuts`、`ShortcutRecorder`、`ScreenRecorder`、`MultiScreen`、`AudioDucker`、`Sounds`、`RecordingLimit`、`CancelledRecording`、`TypingNudge` |
| **指点与读屏** | `InputTracker`、`Pointing`、`PointerHold`、`LiveShots`、`Accessibility`、`ScreenContext`、`Windows` |
| **转写与整理** | `CloudTranscriber`、`LocalStreamTranscriber`、`Transcriber`、`LocalModel`、`AudioLoader`、`TranscriptPolisher`、`ScreenFilter`、`PinyinBackstop`、`Cleanup`、`Tone`、`Retranscribe` |
| **词表** | `Vocabulary`、`VocabularyStore`、`VocabularyImport`、`VocabularyImportSheet`、`WindowWordReader`、`CorrectionLearner`、`CorrectionRecord` |
| **输出与粘贴** | `PostProcessor`、`SessionWriter`、`Clipboard`、`InputFocus`、`PasteCheck`、`PasteDomains`、`WebImageMemory`、`ResultEditor`、`Storage`、`Obf` |
| **界面** | `Pill`、`StatusIcon`、`MainWindow`、`MainUI`、`MainHome`、`MainSettings`、`History`、`Insights`、`InsightsShare`、`Onboarding`、`PointerTryArea`、`RecordingPlayer`、`HealthMonitor`、`FeedbackWindow`、`Fields`、`Icons`、`KeyText`、`NoCopyTextEditor`、`SVGPath` |
| **账号、套餐与服务** | `Backend`、`Account`、`AccountMenu`、`AccountPage`、`SignInButtons`、`PlanUI`、`OnboardingPlan`、`DowngradeNotice`、`PlanSimulator`、`EduVerify`、`Vendor` |
| **统计与数据分享** | `Telemetry`（含闪退报告和反馈）、`Contribute`、`ContributeDeletion` |

</details>

## 参与贡献

欢迎报告问题、提建议和提交 Pull Request。代码注释统一用英文。编译、运行内置自检和代码风格见 [CONTRIBUTING.md](CONTRIBUTING.md)（英文）。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。

## 许可证

[MIT](LICENSE)。Say Here 的名称和标志不在许可范围内，几项第三方素材也不在，见 [NOTICE](NOTICE)。

## 致谢

- Argmax 的 [WhisperKit](https://github.com/argmaxinc/WhisperKit)：本机语音识别
- [Sparkle](https://sparkle-project.org)：自动更新
- [Inter](https://rsms.me/inter/)（SIL Open Font License）：用于安装包界面
- 感谢 [ztlllll](https://github.com/ztlllll) 对 Say Here 的贡献

---

<p align="center">
  如果 Say Here 对你有用，<a href="https://github.com/Azure-Vision/SayHere/stargazers">在 GitHub 上点个 ★</a>，能让更多人发现它。谢谢！
</p>
