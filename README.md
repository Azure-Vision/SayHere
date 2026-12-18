<p align="center">
  <img src="assets/icon.png" width="112" alt="Say Here app icon">
</p>

<h1 align="center">Say Here</h1>

<p align="center">
  <b>Talk. Point. Paste.</b><br>
  Voice dictation for the Mac that sees what you point at.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-1a1a1a" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-1a1a1a?logo=apple&logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="https://say.here/download"><img src="https://img.shields.io/badge/download-Mac%20app-FF4B2B" alt="Download the Mac app"></a>
  <a href="https://say.here"><img src="https://img.shields.io/badge/website-say.here-77736B" alt="Website: say.here"></a>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

https://github.com/user-attachments/assets/a8397e1f-7970-4600-b282-cc0396799b89

Hold <kbd>fn</kbd> and talk. When words aren't enough, wiggle the mouse: a laser pointer lights up and Say Here screenshots exactly what you pointed at. Let go, and clean text with marked screenshots is pasted into whatever app you're in: an AI chat, Claude Code, Slack, WeChat, your email.

Say Here is a small native menu-bar app, and it's in beta. This repository holds the complete source of the Mac app.

<p align="center">
  <a href="https://say.here/download"><b>Download for Mac</b></a> · <a href="#build-from-source">Build from source</a> · <a href="https://say.here">say.here</a>
</p>

<p align="center">
  <a href="https://github.com/Azure-Vision/SayHere/stargazers">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/star-dark.png">
      <img src="assets/star-light.png" width="720" alt="If Say Here saves you time, give it a star on GitHub. Stars help other Mac users find it.">
    </picture>
  </a>
</p>

## Why

Next to a colleague, you'd point at the screen and say *"this one, line it up with the others."* To an AI, you end up typing *"the Choose button on the middle pricing card sits about 12 px lower than the other two…"*

Say Here lets you talk to your AI the way you'd talk to a teammate. It sends your words, plus a screenshot of every spot you pointed at or selected, each tied to the moment you said it. Most agents can't watch a video, and pasting a dozen images burns tokens. So for agents, Say Here writes everything as text and links the screenshots by file path. The agent opens a screenshot only when the words aren't enough.

<p align="center">
  <img src="assets/demo.gif" width="800" alt="Holding fn, the user says “This button sits lower than the other two. Can you line it up?” while circling the button with a red laser pointer. Say Here pastes the words and a marked screenshot into Claude, which fixes the CSS.">
</p>

## Features

- **Hold to talk.** <kbd>fn</kbd> by default. You can also pick a single modifier (like Right <kbd>⌥</kbd>), a combination, or a mouse button. Hold and release, or tap to start and tap again to stop.
- **Laser pointer.** Wiggle or circle the mouse while you talk. Check marks, crosses and arrows are recognized. Prefer precision? Point while holding a key instead.
- **Selections count too.** Drag to select while you talk, and the selection gets a close-up and a full-screen screenshot, with the spot marked. Selected text is read word for word through Accessibility, with OCR as a fallback. Plain clicks aren't recorded. Works across several displays.
- **Cloud or on-device transcription.** Cloud transcription streams while you talk, so text is ready about 0.2 s after you stop. On-device transcription runs Whisper through [WhisperKit](https://github.com/argmaxinc/WhisperKit): your voice never leaves the Mac.
- **Optional cleanup.** Removes filler words and false starts, and fixes misheard names using the words on your screen, while keeping your way of speaking. The original is always kept.
- **Pasted the way each app needs it.** Agents, terminals and code editors get Markdown with absolute file paths. Chat apps like WeChat, iMessage and Lark get text and images together. Slack and ChatGPT get text plus attachments. If you're not in a text box, the result waits on your clipboard in an editable card.
- **Writing style per app.** Personal chats, work chats, email, and AI & coding each get their own punctuation and capitalization. Your words don't change.
- **Dictionary that learns.** Add names and terms, import them from other dictation apps or macOS text replacements, and Say Here learns new words when you correct its output.
- **History and insights.** Replay any recording, re-transcribe it, or paste your last result again with <kbd>⌃</kbd><kbd>⌥</kbd><kbd>V</kbd>.
- **Native and light.** It uses SwiftUI and AppKit, updates itself with [Sparkle](https://sparkle-project.org), and its interface comes in 32 languages. The spoken language is detected automatically.

## How it works

```text
 hold fn ──▶ talk + point ──▶ release ──▶ transcribe ──▶ clean up ──▶ paste
              │                            cloud or        optional      into the app
              ├─ voice (microphone)        on-device                     you're in
              ├─ screen (ScreenCaptureKit)
              └─ selections, laser pointing
```

1. **Record.** While you hold the key, Say Here records your voice and the screen under the pointer. It also logs your selections (drags) and pointing gestures. Clicks aren't recorded. Screenshots are taken live, at the moment of each action.
2. **Transcribe.** Every word gets a timestamp, so each action lands next to the sentence you were saying.
3. **Clean up (optional).** Filler words go, and misheard words are fixed against the text on your screen.
4. **Write the note.** Your words come first, with each action on a `>` line above the paragraph it belongs to:

   ```markdown
   > Pointing at button「Select」 (00:02-00:04, Safari, screenshot: `/Users/you/.sayhere/x7w4/1.jpg`)

   This button sits lower than the other two. Can you line it up?

   (Above: what the user said while operating the screen. How to read it: https://say.here/agent.md)
   ```

5. **Paste.** If your cursor is in a text box, the note is pasted right in, and Say Here checks that it landed. Otherwise it stays on the clipboard.

Each recording is a plain folder that your agent can open:

```text
~/.sayhere/x7w4/
├── session.md        the note above
├── 1.jpg  1-full.jpg  1.txt   close-up, full screen, OCR text for action 1
├── rec.mp4           the full screen recording (kept 1 day by default)
├── transcript.json   timed transcript (the original before cleanup)
└── events.jsonl      every recorded mouse action (moves, selections, pointing), one per line
```

[`Resources/AGENT_GUIDE.md`](Resources/AGENT_GUIDE.md) (served at [say.here/agent.md](https://say.here/agent.md)) explains the format to agents. They read it once per conversation.

## Install

### Download

Get the notarized DMG from **[say.here/download](https://say.here/download)**. It's a universal app for Apple silicon and Intel and needs macOS 14 or later. On-device transcription is much slower on Intel Macs. Drag Say Here to Applications and open it. A short setup guide signs you in and walks you through the permissions.

**Plans.** Say Here needs a free say.here account. New accounts start with a Pro trial. On the Free plan, every feature stays, but transcription runs on your Mac without cleanup and a single recording is limited to 3 minutes. Pro adds cloud transcription and cleanup. See [say.here](https://say.here) for pricing.

### Build from source

You need macOS 14+ and Xcode with the Swift 6 toolchain. Releases are built with Xcode 26.

```bash
git clone https://github.com/Azure-Vision/SayHere.git
cd SayHere
./build.sh            # compile, bundle and sign → build/Say Here Dev.app
./build.sh install    # same, then copy to /Applications and launch it
```

A source build is called **Say Here Dev** (bundle ID `here.say.mac.dev`), and `build.sh` says so in a banner. It installs next to the official app instead of replacing it, keeps its own settings and recordings (`~/.sayhere-dev/`), and never updates itself: pull and rebuild to update.

`build.sh` runs `swift build -c release`, assembles the `.app` (Info.plist, resources, `Sparkle.framework`) and code-signs it. SwiftPM fetches WhisperKit and Sparkle on the first build. If the script says `Sparkle.framework` is missing, run `swift package resolve` and try again.

<details>
<summary><b>About code signing</b> (read this if permissions keep resetting)</summary>

<br>

macOS remembers Accessibility and Screen Recording permission per code signature. `build.sh` picks a signing identity in this order:

1. `$SIGN_ID`, if you set it
2. the maintainers' Developer ID certificate (you won't have it)
3. an **Apple Development** certificate from your keychain
4. **ad-hoc** signing (`-`)

An ad-hoc build works, but macOS treats every rebuild as a new app, so you'll need to allow Accessibility and Screen Recording again after each build. A free Apple Development certificate (Xcode → Settings → Accounts) keeps permissions across rebuilds:

```bash
security find-identity -v -p codesigning           # list your identities
SIGN_ID="Apple Development: Your Name (TEAMID)" ./build.sh install
```

Good to know:

- `./build.sh install` replaces only `/Applications/Say Here Dev.app`. It doesn't touch an installed copy of the official Say Here.
- Say Here Dev has no update feed, so Sparkle never offers it the official release.
- If both apps are running, both react to the hold-to-talk key. Quit one of them, or give them different keys.
- Say Here Dev keeps its recordings in `~/.sayhere-dev/`, so its automatic cleanup never touches the official app's `~/.sayhere/`. The two apps do share the downloaded on-device speech model.
- `./build.sh test` and `./build.sh release` (notarized DMGs plus the Sparkle update) are for maintainers and stop right away without the Developer ID certificate. A release also needs App Store Connect notarization credentials and the Sparkle signing key.

</details>

## Permissions

The setup guide asks for each permission, explains why, and ticks it off once it's granted. You can revisit them anytime under **Settings → Permissions**.

| Permission | What it's for | Without it |
|---|---|---|
| **Microphone** | Hearing what you say. | Only the screen and mouse are recorded. |
| **Screen & System Audio Recording** | Screenshots of what you point at, and the screen recording. System audio is **not** recorded. | Nothing can be captured. macOS may ask you to reopen Say Here after you allow it. |
| **Accessibility** | The hold-to-talk key and mouse button, pasting into text boxes, and reading selected text and button names exactly. | Selected text comes from OCR and may contain mistakes. The <kbd>⌥</kbd><kbd>⌘</kbd><kbd>R</kbd> start/stop shortcut still works. |

## Privacy & data

Recordings live on your Mac, in `~/.sayhere/` (`~/.sayhere-dev/` for a source build), excluded from Time Machine. By default, screen videos are deleted after 1 day, everything else after 7 days, and the folder is capped at 2 GB. You can change all three under **Settings → Data and Privacy**.

Here's everything that can leave your Mac:

| What | Where to | When |
|---|---|---|
| Your voice | Streamed **directly** from your Mac to a speech-to-text provider, using a short-lived token from say.here. It doesn't pass through say.here's servers. | Cloud transcription only. With **On this Mac** selected, audio never leaves the Mac. |
| Recognition hints: words from your screen near the cursor and from your Dictionary | The speech-to-text provider | Cloud transcription only |
| Text to clean up: what you said, plus related on-screen text. **Never screenshots.** | say.here, which forwards it to a language model | Cleanup is on (trial or Pro) |
| A few uncertain word corrections (short "before → after" pairs, never whole sentences) | say.here | When learning words from your edits needs a second opinion |
| Usage stats: timings, errors, crash and hang reports, with this Mac's random ID and, while you're signed in, your account. **No audio, screenshots or text.** | say.here | On by default, except in the EU/EEA, UK and Switzerland, where it's off until you turn it on. Toggle: **Settings → Data and Privacy → Share usage stats** |
| Recordings shared to **Help improve Say Here**: audio, transcripts, screenshots and the action timeline | say.here (stored in the US) | Only while that switch is on. Its default depends on your region and account. It never covers on-device recordings, the Free plan, or recordings where you used a password manager. Turn it off and delete what you've shared under **Settings → Data and Privacy**. |
| Feedback you send, with timing-only diagnostics of your last 10 recordings | say.here | When you send feedback. Your latest recording is attached only if you tick the box. |
| Account and plan checks, plus a random device ID used for rate limiting | say.here | While you use the app |
| Update checks | say.here/appcast.xml | About every 12 hours (Sparkle) |

The code behind this table is in [`Telemetry.swift`](Sources/SayHere/Telemetry.swift), [`Contribute.swift`](Sources/SayHere/Contribute.swift), [`Backend.swift`](Sources/SayHere/Backend.swift), [`CloudTranscriber.swift`](Sources/SayHere/CloudTranscriber.swift) and [`TranscriptPolisher.swift`](Sources/SayHere/TranscriptPolisher.swift). The full policy is at [say.here/privacy](https://say.here/privacy/).

## Configuration

Almost everything has a switch in the main window (menu-bar icon → **Open Say Here…**). Some advanced settings live in user defaults. Change them like this, then reopen the app:

```bash
defaults write here.say.mac keepDays -float 14       # the official app
defaults write here.say.mac.dev keepDays -float 14   # a source build (Say Here Dev)
```

| Key | Default | What it does |
|---|---|---|
| `transcriptionMode` | `cloud` | `cloud` or `local` (also in **Settings → Transcription**) |
| `whisperModel` | `openai_whisper-large-v3-v20240930_turbo_632MB` | WhisperKit model used for on-device transcription |
| `keepDays` / `keepVideoDays` / `maxTotalGB` | `7` / `1` / `2` | Automatic cleanup of `~/.sayhere` (`~/.sayhere-dev` for Say Here Dev) |
| `shareUsageData` | depends on region | Usage stats |
| `apiBase` | `https://say.here` | Backend URL. The `SAYHERE_API` environment variable takes precedence. |
| `featureContribute` | `true` | `false` hides **Help improve Say Here** completely |
| `featureAccount` | `true` | `false` turns off sign-in and plans (for development, see below) |

<details>
<summary><b>Developing without the hosted service</b></summary>

<br>

Cloud transcription and cleanup run through the hosted service at say.here, which keeps provider API keys out of the app. The service itself isn't part of this repository. To hack on the app without an account:

```bash
defaults write here.say.mac.dev featureAccount -bool false
defaults write here.say.mac.dev transcriptionMode local
```

Then reopen the app. On-device transcription downloads a 0.6 GB model the first time. After that, recording, pointing, screenshots and pasting all work offline.

For development builds, `SAYHERE_DIRECT=1` plus your own provider API keys skips the backend and calls the providers directly. See the comments at the top of [`Backend.swift`](Sources/SayHere/Backend.swift), [`CloudTranscriber.swift`](Sources/SayHere/CloudTranscriber.swift) and [`TranscriptPolisher.swift`](Sources/SayHere/TranscriptPolisher.swift). The cleanup prompt the hosted service uses isn't in this repository: for direct cleanup, put your own system prompt in `Resources/POLISH_PROMPT.md` (it's git-ignored). Environment variables only reach the app when you launch the binary from a terminal (`"build/Say Here Dev.app/Contents/MacOS/SayHere"`).

</details>

## Project layout

```text
Package.swift          SwiftPM manifest: one executable target, WhisperKit + Sparkle
build.sh               build, bundle, sign (and, for maintainers, notarize + package)
Resources/             agent guide, 32 UI languages (i18n/), sounds, menu-bar and app icons, DMG builder
scripts/               release helpers, string obfuscation, sound and translation generators
Sources/SayHere/       the app
```

<details>
<summary><b>Sources/SayHere, by role</b></summary>

<br>

| Role | Files |
|---|---|
| **App & lifecycle** | `main.swift` (entry point, plus the `--…` debug commands and self-checks), `AppDelegate`, `AppInstall`, `Updater`, `UpdateBanner`, `Features`, `TestBuild`, `L` (i18n), `Diag`, `Compat`, `Deadline` |
| **Keys & recording** | `FnKey`, `HotKey`, `MouseTalkKey`, `Shortcuts`, `ShortcutRecorder`, `ScreenRecorder`, `MultiScreen`, `AudioDucker`, `Sounds`, `RecordingLimit`, `CancelledRecording`, `TypingNudge` |
| **Pointing & screen reading** | `InputTracker`, `Pointing`, `PointerHold`, `LiveShots`, `Accessibility`, `ScreenContext`, `Windows` |
| **Transcription & cleanup** | `CloudTranscriber`, `LocalStreamTranscriber`, `Transcriber`, `LocalModel`, `AudioLoader`, `TranscriptPolisher`, `ScreenFilter`, `PinyinBackstop`, `Cleanup`, `Tone`, `Retranscribe` |
| **Dictionary** | `Vocabulary`, `VocabularyStore`, `VocabularyImport`, `VocabularyImportSheet`, `WindowWordReader`, `CorrectionLearner`, `CorrectionRecord` |
| **Output & paste** | `PostProcessor`, `SessionWriter`, `Clipboard`, `InputFocus`, `PasteCheck`, `PasteDomains`, `WebImageMemory`, `ResultEditor`, `Storage`, `Obf` |
| **Interface** | `Pill`, `StatusIcon`, `MainWindow`, `MainUI`, `MainHome`, `MainSettings`, `History`, `Insights`, `InsightsShare`, `Onboarding`, `PointerTryArea`, `RecordingPlayer`, `HealthMonitor`, `FeedbackWindow`, `Fields`, `Icons`, `KeyText`, `NoCopyTextEditor`, `SVGPath` |
| **Account, plans & service** | `Backend`, `Account`, `AccountMenu`, `AccountPage`, `SignInButtons`, `PlanUI`, `OnboardingPlan`, `DowngradeNotice`, `PlanSimulator`, `EduVerify`, `Vendor` |
| **Telemetry & data sharing** | `Telemetry` (also crash reports and feedback), `Contribute`, `ContributeDeletion` |

</details>

## Contributing

Bug reports, ideas and pull requests are welcome. Code comments are in English. [CONTRIBUTING.md](CONTRIBUTING.md) covers building, running the built-in self-checks, and code style. To report a security issue, see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). The Say Here name and logo are not covered by the license, and neither are a few third-party assets: see [NOTICE](NOTICE).

## Acknowledgements

- [WhisperKit](https://github.com/argmaxinc/WhisperKit) by Argmax, for on-device speech recognition
- [Sparkle](https://sparkle-project.org), for automatic updates
- [Inter](https://rsms.me/inter/) (SIL Open Font License), used in the installer artwork
- Thanks to [ztlllll](https://github.com/ztlllll) for contributing to Say Here

---

<p align="center">
  If Say Here is useful to you, <a href="https://github.com/Azure-Vision/SayHere/stargazers">a ★ on GitHub</a> helps other people find it. Thank you!
</p>
