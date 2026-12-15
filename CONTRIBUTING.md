# Contributing to Say Here

Thanks for helping. Bug reports, ideas and pull requests are all welcome. For anything bigger than a small fix, please open an issue first so we can agree on the approach before you put in the work.

## Build and run

```bash
./build.sh            # → build/Say Here Dev.app
./build.sh install    # also copies it to /Applications and launches it
```

You need macOS 14 or later and Xcode with the Swift 6 toolchain. A source build is called Say Here Dev (bundle ID `here.say.mac.dev`): it installs next to the official app, keeps its own settings and recordings (`~/.sayhere-dev/`) and doesn't update itself. `./build.sh test` and `./build.sh release` are for maintainers only. If macOS keeps asking for Accessibility or Screen Recording after every rebuild, sign with an Apple Development certificate. The *About code signing* section of the [README](README.md#build-from-source) explains how.

To work without a say.here account, turn off sign-in and use on-device transcription:

```bash
defaults write here.say.mac.dev featureAccount -bool false
defaults write here.say.mac.dev transcriptionMode local
```

## Run the self-checks

The app binary doubles as a test runner. Most of the logic that decides what gets recorded, listed and pasted has a built-in self-check. Each one runs offline on made-up data, doesn't touch other apps, and exits with a non-zero code when something fails.

```bash
swift build -c release
.build/release/SayHere --focus-decision-check   # is the cursor in a text box? should we paste?
.build/release/SayHere --window-check           # which window is under the pointer
.build/release/SayHere --paste-context-check    # text around the cursor before pasting
.build/release/SayHere --paste-verify-check     # did the paste land?
.build/release/SayHere --web-paste-check        # what each website gets
.build/release/SayHere --obf-check              # obfuscated rule tables decode correctly
.build/release/SayHere --pointing-sim           # laser-pointer detection on synthetic mouse paths
```

`main.swift` lists every `--…` command, each with a comment that explains it. Some of them, such as `--learn-check` and `--screen-filter-check`, cover a single area in depth. Others are debugging tools that need permissions or a recording folder, such as `--process <session folder>` and `--preview <session folder>`. Debug commands use a throwaway dictionary and throwaway settings, so they won't touch your own.

When you change behaviour, please add a case to the matching self-check, and mention in the pull request which checks you ran. CI builds every pull request with `swift build`; the self-checks aren't run there, so please run them locally.

## Code style

- Swift, built with the Swift 6 toolchain in Swift 5 language mode (see `Package.swift`). Four-space indentation. Match the style of the file you're editing.
- Comments explain *why*. Most existing comments are in Chinese, and new comments in English are just as welcome.
- User-facing text goes through `L.t("key")`, never a hard-coded string. Add the English text to `Resources/i18n/en.json`. Other languages fall back to English until they're translated, so you don't need to translate your change.
- Keep the app light: please discuss new dependencies in an issue first.
- Be careful with anything that reads the screen, the clipboard or keystrokes, or that sends data off the Mac. If your change affects what leaves the Mac, update the *Privacy & data* section of the README in the same pull request.

## Pull requests

- Keep each pull request focused on one change, and describe what you tested: which self-checks you ran, and which apps you pasted into.
- Screenshots or a short clip help a lot for anything visual.
- By contributing, you agree that your contribution is licensed under the [MIT License](LICENSE).

## Reporting security issues

Please don't open a public issue. See [SECURITY.md](SECURITY.md).
