import Carbon.HIToolbox
import AppKit
import ScreenCaptureKit
import SwiftUI
import AVFoundation

// Command-line mode: rerun post-processing on an existing recording directory (debugging / recovering when post-processing failed)
//   SayHere --process <session dir>
/// --use-vocabulary: debug commands use the command-line debug build's own vocabulary (vocabulary.debug.enc). Without it they always use a throwaway empty vocabulary (see useScratchVocabulary)
let useDebugVocabulary = CommandLine.arguments.contains("--use-vocabulary")
let args = CommandLine.arguments.filter { $0 != "--use-vocabulary" }
/// Debug commands (self-checks, evals: --learn-check, --cloud-stream, --process ...) neither read nor write the command-line debug build's own vocabulary
/// or the word-learning switches in settings; they get a throwaway empty vocabulary and defaults domain, deleted on exit. Words left in the debug
/// build's vocabulary (the ZGLM an old self-check wrote) were sent to recognition as hints and handed to cleanup, so an eval "without context"
/// actually carried an unrelated word and borderline examples flipped. To use it anyway: add --use-vocabulary
func useScratchVocabulary() {
    Vocabulary.useSettingsForTesting(MemoryDefaults())   // Word-learning switches and the like: in memory only
    Vocabulary.useStoreForTesting(.temporary())
    atexit { VocabularyStore.removeTemporaries() }
}
if args.count >= 2, args[1].hasPrefix("--"), args[1] != AppInstall.relaunchArgument, args[1] != AppInstall.ejectArgument {
    VocabularyStore.sweepStaleSelfTests()   // Left behind by self-checks that were killed earlier
    if !useDebugVocabulary { useScratchVocabulary() }
}
// Debug commands, self-checks: line-buffered output (when killed, the log shows which step it stopped at; writing to a file buffers a whole block by default)
if args.count >= 2, args[1].hasPrefix("--") { setvbuf(stdout, nil, _IOLBF, 0) }
if args.count >= 3, args[1] == "--process" {
    let dir = URL(fileURLWithPath: args[2])
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    do {
        let events = try dec.decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json")))
        let meta = try dec.decode(SessionMeta.self, from: Data(contentsOf: dir.appendingPathComponent(".meta.json")))
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                // --reuse: keep the transcript.json already in the directory (only regenerate screenshots and the timeline; for debugging filtering and segmenting)
                let reuse = args.contains("--reuse")
                    ? try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))) : nil
                let md = try await PostProcessor.run(dir: dir, events: events, meta: meta, reuse: reuse) { print("…", $0) }
                print(md.path)
            } catch {
                print("失败:", error)
            }
            sem.signal()
        }
        sem.wait()
        exit(0)
    } catch {
        print("读取失败:", error)
        exit(1)
    }
}

// Debug: put one recording's result on the clipboard the way the app does (plain text + HTML / RTFD with images)
//   SayHere --copy <session dir>
if args.count >= 3, args[1] == "--copy" {
    let md = URL(fileURLWithPath: args[2]).appendingPathComponent("session.md")
    guard let text = try? String(contentsOf: md, encoding: .utf8) else { print("读不到", md.path); exit(1) }
    // Run the NSApplication event loop like the app: the text is provided lazily at paste time, and Slack's ⌘V monitor needs it to get events too.
    // Quits when the clipboard is replaced by other content or after 2 hours (after quitting, only the representations already read stay on the clipboard).
    // --press <seconds>: press ⌘V for you once after that many seconds (counts as the user's own press, tests "one press pastes everything"; launch with open -a to have Accessibility permission)
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let press = args.firstIndex(of: "--press").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
    Task { @MainActor in
        await Clipboard.copy(session: text, dir: md.deletingLastPathComponent())
        print("已复制：", NSPasteboard.general.types?.map(\.rawValue) ?? [])
        fflush(stdout)
        if let press { DispatchQueue.main.asyncAfter(deadline: .now() + press) { AX.pressPaste() } }
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            if !PasteController.shared.ownsClipboard || Date().timeIntervalSince(start) > 7200 { exit(0) }
        }
    }
    app.run()
}

// Debug: put it on the clipboard, wait a few seconds (put the cursor in the target app's input field), then paste automatically as after a recording; quit after 30 seconds.
// Pressing ⌘V needs Accessibility permission: launch with open -g -n -a "/Applications/Say Here.app" --args --paste-test <session dir> [seconds]
//   SayHere --paste-test <session dir> [seconds to wait, default 3]
if args.count >= 3, args[1] == "--paste-test" {
    let md = URL(fileURLWithPath: args[2]).appendingPathComponent("session.md")
    guard let text = try? String(contentsOf: md, encoding: .utf8) else { print("读不到", md.path); exit(1) }
    let delay = args.count >= 4 ? Double(args[3]) ?? 3 : 3
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        await Clipboard.copy(session: text, dir: md.deletingLastPathComponent())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // Don't press ⌘V when the screen is locked (during testing the Mac auto-locked and ⌘V pasted into the login field)
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            if session?["CGSSessionScreenIsLocked"] as? Bool == true { print("屏幕锁着，不粘贴"); exit(2) }
            PasteController.shared.autoPaste()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 30) { exit(0) }
    }
    app.run()
}

// Debug: measure how much time "screenshot and OCR during recording" saves. Really records N seconds of screen and fakes a few clicks / selections /
// scrolls on a schedule (without touching the mouse); afterwards processes it once with the shots taken during recording and once the old way (frames from
// the screen video, then OCR), and writes the timings to a log file.
// Needs Screen Recording permission: open -g -n -a "/Applications/Say Here.app" --args --live-test <log file> [seconds, default 12]
// Measures: time from pressing the shortcut (here: the program starting to record) to the screen recording starting and to the first microphone samples;
// with the screen read (ScreenContextRead) running in the background and without it, a few times each.
// Needs Microphone and Screen Recording permission already granted (otherwise it doesn't measure and shows no prompt); temp files are deleted afterwards
//   SayHere --audio-start-check [runs per variant, default 4]
if args.count >= 2, args[1] == "--audio-start-check" {
    let n = args.count >= 3 ? Int(args[2]) ?? 4 : 4
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, CGPreflightScreenCaptureAccess() else {
        print("没有麦克风或录屏权限：不量"); exit(0)
    }
    NSApplication.shared.setActivationPolicy(.prohibited)
    Task { @MainActor in
        for withRead in [false, true, false, true] {
            var t0s: [Int] = [], audios: [Int] = [], missed: [Int] = []
            for _ in 0..<n {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-audio-start-\(UUID().uuidString)")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let key = CACurrentMediaTime()
                let read = withRead ? ScreenContextRead.start(front: NSWorkspace.shared.frontmostApplication) : nil
                let rec = ScreenRecorder()
                do { try await rec.start(to: dir.appendingPathComponent("rec.mp4")) } catch { print("开始失败：", error.localizedDescription); continue }
                // Like the app: the cloud-transcription feed is attached only after starting; check for audio already recorded before that but never sent
                let hooked = CACurrentMediaTime()
                let lockFirst = NSLock(); var firstFed: CFTimeInterval?
                rec.onAudio = { _ in lockFirst.withLock { if firstFed == nil { firstFed = CACurrentMediaTime() } } }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                t0s.append(Int((rec.t0 - key) * 1000))
                if let a = rec.firstAudioAt { audios.append(Int((a - key) * 1000)) }
                if let a = rec.firstAudioAt { missed.append(Int((max(0, hooked - a)) * 1000)) }
                _ = lockFirst.withLock { firstFed }
                try? await rec.stop()
                _ = read?.result
                try? FileManager.default.removeItem(at: dir)
            }
            print(withRead ? "读屏同时跑" : "不读屏    ", "按下→录屏开始", t0s, "ms；按下→第一段声音", audios, "ms；接上转写之前已录到的", missed, "ms")
        }
        exit(0)
    }
    RunLoop.main.run()
}

if args.count >= 3, args[1] == "--live-test" {
    let logURL = URL(fileURLWithPath: args[2])
    let seconds = args.count >= 4 ? Double(args[3]) ?? 12 : 12
    func log(_ s: String) {
        let line = s + "\n"
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
        else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            let dir = try Storage.newSessionDir()
            let rec = ScreenRecorder()
            try await rec.start(to: Storage.videoURL(in: dir))
            let live = LiveShots()
            var events: [InputEvent] = []
            // Fake events: happen at t seconds and are added to the list only then (like the real ones, a point is recorded when the wiggle stops, a drag on release; clicks and scrolls are no longer recorded)
            let plan: [(Double, InputEvent)] = {
                func point(_ t: Double, _ x: Double, _ y: Double) -> InputEvent {
                    var e = InputEvent(kind: .point, t: t, x: x, y: y); e.endT = t + 0.6
                    e.path = [[t, x - 0.02, y], [t + 0.3, x + 0.02, y], [t + 0.6, x, y]]
                    return e
                }
                var p1 = point(1.0, 0.3, 0.3)
                p1.app = "Test"
                var d = InputEvent(kind: .drag, t: 2.0, x: 0.2, y: 0.4, button: "left"); d.endT = 2.8; d.endX = 0.5; d.endY = 0.4
                d.path = [[2.0, 0.2, 0.4], [2.8, 0.5, 0.4]]
                let p2 = point(4.0, 0.6, 0.5), p3 = point(8.0, 0.4, 0.6), p4 = point(seconds - 1.5, 0.7, 0.3)
                return [(1.6, p1), (2.8, d), (4.6, p2), (8.6, p3), (seconds - 0.9, p4)]
            }()
            var next = 0
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() - start < seconds {
                let now = CACurrentMediaTime() - rec.t0
                while next < plan.count, now >= plan[next].0 {
                    events.append(plan[next].1); next += 1
                }
                live.poll(events: events, now: now) { rec.currentFrame() }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            live.poll(events: events, now: CACurrentMediaTime() - rec.t0) { rec.currentFrame() }
            live.stop()
            try await rec.stop()
            let meta = SessionMeta(startedAt: Date(), videoWidth: Int(rec.videoSize.width), videoHeight: Int(rec.videoSize.height))
            let empty = TranscriptOutput(language: nil, model: "test", prompt: nil, segments: [])
            var t = CACurrentMediaTime()
            _ = try await PostProcessor.run(dir: dir, events: events, meta: meta, live: live, reuse: empty) { _ in }
            let withLive = CACurrentMediaTime() - t
            let md1 = (try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8)) ?? ""
            t = CACurrentMediaTime()
            _ = try await PostProcessor.run(dir: dir, events: events, meta: meta, reuse: empty) { _ in }
            let without = CACurrentMediaTime() - t
            log(String(format: "录了 %.0f 秒，%d 个操作；录制时截图：停止后处理 %.2f 秒；老办法：%.2f 秒", seconds, events.count, withLive, without))
            log(md1)
            log("会话目录：" + dir.path)
        } catch { log("失败：\(error)") }
        exit(0)
    }
    app.run()
}

// Debug: preview the text and attachments pasted into chat apps / ChatGPT
//   SayHere --preview <session dir>
if args.count >= 3, args[1] == "--preview" {
    let md = URL(fileURLWithPath: args[2]).appendingPathComponent("session.md")
    guard let text = try? String(contentsOf: md, encoding: .utf8) else { print("读不到", md.path); exit(1) }
    let blocks = Clipboard.parse(text)
    print("===== 聊天软件（Slack、微信、WhatsApp…）=====\n" + Clipboard.readableText(blocks))
    let targets = Clipboard.pasteTargets(blocks, dir: md.deletingLastPathComponent())
    print("\n===== 云端 AI（ChatGPT、Claude、Gemini…网页版，编辑器的 AI 对话框）=====\n" + (targets.first { $0.name == "ChatGPT" }?.text ?? ""))
    print("\n===== 第二次 ⌘V 的附件 =====")
    for t in targets {
        print(t.name, "：", t.files.map(\.lastPathComponent).joined(separator: " "))
        guard !t.steps.isEmpty else { continue }
        for (k, step) in t.steps.enumerated() {
            switch step {
            case .text(let s): print("   \(k + 1). 文字：", s.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(80))
            case .files(let u): print("   \(k + 1). 文件：", u.map(\.lastPathComponent).joined(separator: " "))
            case .image(let u): print("   \(k + 1). 图片：", u.lastPathComponent)
            }
        }
    }
    exit(0)
}

// Debug: transcribe an audio file directly
//   SayHere --transcribe <audio file>
if args.count >= 3, args[1] == "--transcribe" {
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let out = try await Transcriber.transcribe(audioURL: URL(fileURLWithPath: args[2]), keywords: Array(args.dropFirst(3))) { print("…", $0) }
            print("language:", out.language ?? "-")
            for s in out.segments { print(String(format: "[%.1f-%.1f]", s.start, s.end), s.text) }
        } catch {
            print("失败:", error)
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

// Debug: check Accessibility reads (must run as the app to use its permission):
//   open -W --stdout /tmp/ax.txt -a "/Applications/Say Here.app" --args --ax-probe
//   optional x y arguments (global coordinates, several pairs allowed); without them uses the current cursor position
// Debug: sample points on a grid in an app's frontmost window and list the UI elements hit (to see what an app's elements are called and which are containers)
//   open -W -n --stdout /tmp/scan.txt -a "/Applications/Say Here.app" --args --ax-scan <app name> [step, default 20]
if args.count >= 3, args[1] == "--ax-scan" {
    let name = args[2], step = max(4, args.count >= 4 ? CGFloat(Double(args[3]) ?? 20) : 20)   // A step that's too small (0, negative) would never finish scanning
    print("trusted:", AX.isTrusted)
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    guard let info = list.first(where: { ($0[kCGWindowOwnerName as String] as? String) == name && ($0[kCGWindowLayer as String] as? Int) == 0 }),
          let pid = info[kCGWindowOwnerPID as String] as? pid_t,
          let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { print("没找到窗口：", name); exit(1) }
    let turnedOn = AX.enableWebAccessibility(pid: pid, allowEUI: true)
    Thread.sleep(forTimeInterval: turnedOn == AX.enhancedUserInterface ? 3 : 1.5)   // Turned on via AXEnhancedUserInterface (new ChatGPT): takes 2-3 seconds
    let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    print("window:", r)
    for l in AX.debugScan(r, step: step) { print(l) }
    // If we turned it on, turn it back off (while on, VS Code thinks a screen reader is running, shows a prompt and switches to screen-reader-optimized mode)
    if let turnedOn { AX.restoreWebAccessibility(pid: pid, attribute: turnedOn) }
    exit(0)
}

if args.count >= 2, args[1] == "--ax-probe" {
    var points: [CGPoint] = []
    var rest = Array(args.dropFirst(2)).compactMap { Double($0) }
    while rest.count >= 2 { points.append(CGPoint(x: rest[0], y: rest[1])); rest.removeFirst(2) }
    if points.isEmpty { points = [CGEvent(source: nil)?.location ?? .zero] }
    print("trusted:", AX.isTrusted)
    var turnedOn: [pid_t: String] = [:]
    for p in points {
        // Turn on the web accessibility tree of the app under the cursor (Electron / Chrome); wait only once per app
        if let w = Windows.topmost(at: p) {
            if let attr = AX.enableWebAccessibility(pid: w.pid, allowEUI: true) {   // Right after turning it on, 0.8 seconds is sometimes not enough to read it; AXEnhancedUserInterface (new ChatGPT) takes 2-3 seconds
                turnedOn[w.pid] = attr; Thread.sleep(forTimeInterval: attr == AX.enhancedUserInterface ? 3 : 1.5)
            }
            print("at", p, "app:", w.app ?? "?")
        }
        print("  element:", AX.describeElement(at: p) ?? "nil")
        print("  pointing:", AX.describeElement(at: p, nearText: 60) ?? "nil")
        print("  selected:", AX.selectedText(at: p).map { "\"\($0.prefix(200))\"" } ?? "nil")
    }
    // If we turned it on, turn it back off (while on, VS Code thinks a screen reader is running, shows a prompt and switches to screen-reader-optimized mode)
    for (pid, attr) in turnedOn { AX.restoreWebAccessibility(pid: pid, attribute: attr) }
    exit(0)
}

// Debug: what the three shortcuts and a few common combinations might conflict with
//   open -W -n --stdout /tmp/c.txt -a "/Applications/Say Here.app" --args --shortcut-conflicts
if args.count >= 2, args[1] == "--shortcut-conflicts" {
    func mk(_ f: NSEvent.ModifierFlags, _ k: Int) -> Shortcut { Shortcut(modifiers: f.rawValue, keyCode: UInt16(k)) }
    let samples: [(String, Shortcut)] = [
        ("talk", Shortcuts.talk), ("toggle", Shortcuts.toggle), ("pasteLast", Shortcuts.pasteLast),
        ("⌃Space", mk(.control, kVK_Space)), ("⌘Space", mk(.command, kVK_Space)), ("⌥Space", Shortcut.optionSpace),
        ("⌘⇧4", mk([.command, .shift], kVK_ANSI_4)), ("⌃⌥V", mk([.control, .option], kVK_ANSI_V)),
    ]
    for (name, s) in samples { print(name, s.display, "→", s.conflictDescription ?? "无") }
    exit(0)
}

// Debug: pop up the menu bar menu and capture it as an image (to check layout, indentation; flashes on screen briefly)
//   open -W -n -a "/Applications/Say Here.app" --args --menu-preview /tmp/menu.png
if args.count >= 3, args[1] == "--menu-preview" {
    let out = args[2]
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let menu = MainActor.assumeIsolated { AppDelegate().buildStatusMenu() }
    let pid = ProcessInfo.processInfo.processIdentifier
    let t = Timer(timeInterval: 0.6, repeats: false) { _ in
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        if let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }), let id = w[kCGWindowNumber as String] as? Int {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-o", "-x", "-l\(id)", out]
            try? p.run(); p.waitUntilExit()
        }
        menu.cancelTracking()
    }
    RunLoop.main.add(t, forMode: .common)
    let screen = NSScreen.main?.visibleFrame ?? .zero
    menu.popUp(positioning: nil, at: NSPoint(x: screen.maxX - 420, y: screen.maxY - 10), in: nil)
    print(FileManager.default.fileExists(atPath: out) ? "ok" : "no window captured")
    exit(0)
}

// Debug: an app's current input focus (it doesn't need to be frontmost)
//   open -W --stdout /tmp/f.txt -a "/Applications/Say Here.app" --args --focus-probe com.tencent.xinWeChat
if args.count >= 3, args[1] == "--focus-probe" {
    print("trusted:", AX.isTrusted)
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == args[2] {
        print("pid", app.processIdentifier, app.localizedName ?? "")
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var turnedOn: [String] = []   // Only turn off the ones we turned on; leave those that were already on (e.g. turned on by the app while recording)
        for attr in args.dropFirst(3) {   // Optional: turn these switches on before reading, e.g. AXManualAccessibility AXEnhancedUserInterface
            var v: CFTypeRef?
            let wasOn = AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success && (v as? Bool) == true
            let r = AXUIElementSetAttributeValue(el, attr as CFString, kCFBooleanTrue)
            print("set", attr, r.rawValue)
            // Ignore the return value: AXEnhancedUserInterface reports -25208 on new ChatGPT yet is turned on. Turn back off everything that was off (setting false on one that never turned on does no harm)
            if !wasOn { turnedOn.append(attr) }
        }
        if args.count > 3 { Thread.sleep(forTimeInterval: args.contains(AX.enhancedUserInterface) ? 3 : 1.5) }   // AXEnhancedUserInterface (new ChatGPT) takes 2-3 seconds
        print(AX.describeFocus(pid: app.processIdentifier))
        if ProcessInfo.processInfo.environment["SAYHERE_INPUTS"] != nil { print(AX.describeInputs(pid: app.processIdentifier)) }
        for attr in turnedOn { AXUIElementSetAttributeValue(el, attr as CFString, kCFBooleanFalse) }
    }
    exit(0)
}

// Debug: read whether ChatGPT is in Chat or Work mode (must run as the app). Prints two lines each time:
//   app: what's read with the same limits as the app uses when pasting (0.15 seconds, 300 elements); full: no limits (5 seconds, 5000). If the two differ, the limits are too low.
//   Each line has the verdict (work=work/chat/nil), the reason (reason, see AX.ChatGPTModeRead), the input field's placeholder, the focus role, how many levels up it searched,
//   how many elements it looked at, how many it skipped (lists, conversation messages), how many sidebars it put last, the mode-indicating controls it saw, the time taken
//   open -W --stdout /tmp/m.txt -a "/Applications/Say Here.app" --args --chatgpt-mode [--repeat seconds] [--dump]
//   --repeat: read once a second for that many seconds (switch modes, type, and watch)
if args.count >= 2, args[1] == "--chatgpt-mode" {
    let repeats = args.firstIndex(of: "--repeat").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 1
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && Clipboard.chatGPTApps.contains(app.bundleIdentifier ?? "") {
        let pid = app.processIdentifier
        let switches = AX.webSwitches(pid: pid)
        print(app.bundleIdentifier ?? "", "pid", pid, "manual:", switches.manual.map { "\($0)" } ?? "-", "EUI:", switches.eui.map { "\($0)" } ?? "-")
        // If we turned it on here: wait for the tree to be built before reading, turn it back off after (it used to be left on)
        let turnedOn = AX.enableWebAccessibility(pid: pid, allowEUI: true)
        if let turnedOn { print("turned on", turnedOn, "— waiting 3 s"); Thread.sleep(forTimeInterval: 3) }
        if args.contains("--dump") { AX.debugFocused(pid: pid) }
        for i in 0..<max(1, repeats) {
            if i > 0 { Thread.sleep(forTimeInterval: 1) }
            print("[\(i + 1)] app: ", AX.chatGPTMode(pid: pid))
            print("[\(i + 1)] full:", AX.chatGPTMode(pid: pid, seconds: 5, limit: 5000))
            fflush(stdout)
        }
        if let turnedOn { AX.restoreWebAccessibility(pid: pid, attribute: turnedOn) }
    }
    exit(0)
}

// Debug: open an app's web accessibility tree through the app's own path (WebAXSession) and see how long until its own input focus is recognized as an input field
// (it doesn't need to be frontmost), then turn it back off; two rounds of on/off (it must open again after being turned off). Finally prints both switches' values, which should both be back as they were
//   SayHere --webax-check com.openai.codex   (needs Accessibility permission: run it directly from a terminal that has it, or with the installed app)
if args.count >= 3, args[1] == "--webax-check" {
    print("trusted:", AX.isTrusted)
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == args[2] {
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier
        print("pid", pid, app.localizedName ?? "", "chromium:", AX.isChromiumApp(pid: pid))
        print("before:", AX.webAXReport(pid: pid, bundleID: bundleID).line)
        for round in 1...2 {
            let t0 = Date()
            WebAXSession.shared.enable(pid, allowEUI: true)   // Treat it as the paste target (as when the cursor is in its input field)
            var last = "", found: TimeInterval?
            // Same loop as waiting for the input field after a recording; here it watches until the warm-up ends (with several windows, their contents appear one after another)
            _ = WebAXSession.shared.waitWhileWarming(pid, timeout: 5) {
                let r = AX.webAXReport(pid: pid, bundleID: bundleID)
                if r.line != last { print(String(format: "  [%d] %.1fs", round, Date().timeIntervalSince(t0)), r.line); last = r.line }
                if r.input, found == nil { found = Date().timeIntervalSince(t0) }
                return false
            }
            print("  [\(round)] input", found.map { String(format: "found after %.1fs", $0) } ?? "NOT found")
            if round == 1, ProcessInfo.processInfo.environment["SAYHERE_INPUTS"] != nil { print(AX.describeInputs(pid: pid)) }
            if Clipboard.chatGPTApps.contains(bundleID ?? "") {
                print("  [\(round)] ChatGPT mode:", AX.chatGPTMode(pid: pid))
            }
            WebAXSession.shared.restoreNow()
            Thread.sleep(forTimeInterval: 1)
            print("  [\(round)] after restore:", AX.webAXReport(pid: pid, bundleID: bundleID).line)
        }
    }
    exit(0)
}

// Debug: after a few seconds, look at the input focus at that moment: the frontmost app, the focused element's type, whether it's editable, whether it counts as an input field (auto-paste decides by this)
//   open -g -n -a "/Applications/Say Here.app" --args --focus-check [seconds, default 3]   (needs Accessibility permission, so run it with the installed app; results go to /tmp/sayhere-focus.txt)
if args.count >= 2, args[1] == "--focus-check" {
    let delay = args.count >= 3 ? Double(args[2]) ?? 3 : 3
    Thread.sleep(forTimeInterval: delay)
    var lines = AX.focusReport()
    if let front = NSWorkspace.shared.frontmostApplication {
        let p = AX.focusProbe(frontPID: front.processIdentifier, bundleID: front.bundleIdentifier)
        lines.append("focus: \(p.state.rawValue) (\(p.reason)\(p.role.map { " " + $0 } ?? ""))")
    }
    try? lines.joined(separator: "\n").write(toFile: "/tmp/sayhere-focus.txt", atomically: true, encoding: .utf8)
    exit(0)
}

// Debug: put one recording on the system clipboard the way a given app would get it, then quit (presses no keys, doesn't touch that app), so you can press ⌘V in the real app and see how the mixed text and images paste.
// The formats are the same as for a real paste (HTML / RTFD / plain text / Feishu's format), only all written up front (a real paste provides them when read).
// Two-step paste apps (Slack etc.), piecewise paste (Notion), unrecognized web pages: only the first step is on the clipboard, the later steps are printed
//   SayHere --paste-preview <session dir> [bundle id, default the frontmost app now] [focus tag: a domain in a browser / doc.local / ide-chat.local / chatgpt-work.local]
//   add --dry-run: only print, don't touch the system clipboard
if args.count >= 3, args[1] == "--paste-preview" {
    let dry = args.contains("--dry-run")
    let args = args.filter { $0 != "--dry-run" }
    let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)
    guard let md = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) else { print("读不到", dir.path + "/session.md"); exit(1) }
    let front = args.count >= 4 ? args[3] : (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
    let key = args.count >= 5 ? args[4] : nil
    final class Box: @unchecked Sendable { var c: Clipboard.Contents? }
    let box = Box()
    let sem = DispatchSemaphore(value: 0)
    Task { box.c = await Clipboard.contents(session: md, dir: dir); sem.signal() }
    sem.wait()
    guard let c = box.c else { exit(1) }
    // Put it on a private pasteboard first (provided lazily at paste time), read it back per type, then write it to the system clipboard as is (stays after quitting)
    let scratch = NSPasteboard(name: NSPasteboard.Name("sayhere.preview." + UUID().uuidString))
    let pc = PasteController()
    pc.pasteboard = scratch
    pc.previewLoad(agentText: c.agentText, larkData: c.lark, targets: c.targets, rich: c.rich, front: front, focusKey: key)
    let item = NSPasteboardItem()
    var formats: [String] = []
    // Only UTI-style types (old names like "NSStringPboardType" are aliases of the same content; the system maps them itself)
    for t in scratch.types ?? [] where t != PasteController.transientType && t.rawValue.contains(".") {
        guard let d = scratch.data(forType: t) else { continue }
        item.setData(d, forType: t)
        formats.append("\(t.rawValue)（\(d.count) 字节）")
    }
    let plain = scratch.string(forType: .string)
    scratch.releaseGlobally()
    if !dry {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }
    print("App:", front.isEmpty ? "-" : front, key.map { "焦点标记: " + $0 } ?? "")
    print("内容类别:", pc.contentKind(), pc.currentTargetName.map { "（粘贴目标 \($0)）" } ?? "")
    print(dry ? "（--dry-run：没动系统剪贴板）格式:" : "放进系统剪贴板的格式:", formats.joined(separator: "、"))
    if let name = pc.currentTargetName, let t = c.targets.first(where: { $0.name == name }), t.steps.count > 1 || !t.files.isEmpty {
        let rest = t.steps.count > 1 ? t.steps.dropFirst().map { step -> String in
            switch step {
            case .text(let s): return "文字（\(s.count) 字）"
            case .files(let us): return us.map(\.lastPathComponent).joined(separator: "、")
            case .image(let u): return "图片 " + u.lastPathComponent
            }
        } : [t.files.map(\.lastPathComponent).joined(separator: "、")]
        print("真的粘贴时之后还会接着贴（这里没放）:", rest.joined(separator: " → "))
    }
    print("—— 纯文本那一份 ——\n" + (plain ?? "（没有纯文本）"))
    exit(0)
}

// Debug: print a line every half second: the frontmost app, who has Secure Input on (front / other / none), the focus verdict at that moment.
// For apps like WeChat whose UI exposes nothing: does Secure Input turn on when you click the input field vs. the chat history (if the switch follows focus, it tells whether the cursor is in the input field, see FocusDecision.secureInput).
// Read-only: clicks nothing, presses no keys
//   open -W --stdout /tmp/s.txt -a "/Applications/Say Here Test.app" --args --secure-input-watch [seconds, default 20]
if args.count >= 2, args[1] == "--secure-input-watch" {
    let seconds = args.count >= 3 ? Double(args[2]) ?? 20 : 20
    let until = Date().addingTimeInterval(seconds)
    while Date() < until {
        if let front = NSWorkspace.shared.frontmostApplication {
            let p = AX.focusProbe(frontPID: front.processIdentifier, bundleID: front.bundleIdentifier)
            print(String(format: "%.1f", until.timeIntervalSinceNow), front.bundleIdentifier ?? "-",
                  "secure_input:", InputFocus.secureInputHolder(front: front.processIdentifier), "focus:", p.state.rawValue, p.reason)
            fflush(stdout)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))   // Let the frontmost app update (with Thread.sleep it always reads the one from the start)
    }
    exit(0)
}

// Self-check: deciding after a recording whether the cursor is in an input field (yes / definitely not / can't tell): fake focused elements in, verdicts out; which apps
// don't get a blind paste when it can't tell; recognizing the ChatGPT desktop app. Touches no app. Exit code 0 when all pass
//   SayHere --focus-decision-check
if args.count >= 2, args[1] == "--focus-decision-check" {
    exit(InputFocus.selfCheck() ? 0 : 1)
}

// Self-check: which window counts as under the cursor (floating layers like the hint layer and the pill don't count; Say Here's own main window and settings do), and whether hitting our own element counts.
// Fake window list, touches no app. Exit code 0 when all pass
//   SayHere --window-check
if args.count >= 2, args[1] == "--window-check" {
    exit(Windows.selfCheck() ? 0 : 1)
}

// Self-check: the text read before and after the cursor before pasting (zero-width characters don't count; an input field showing only its placeholder counts as empty) and what to add on either side (PasteController.affix).
// Uses prewritten input field contents, touches no app. Exit code 0 when all pass
//   SayHere --paste-context-check
if args.count >= 2, args[1] == "--paste-context-check" {
    exit(PasteController.contextSelfCheck() ? 0 : 1)
}

// Self-check: how the after-paste check reaches a verdict (input field unchanged but the clipboard was read = not pasted), which modifier keys to wait for before pressing ⌘V,
// putting it back when the clipboard was replaced, the verdict added to .diag.json. Uses prewritten input field contents and a private pasteboard; touches no app, presses no keys. Exit code 0 when all pass
//   SayHere --paste-verify-check
if args.count >= 2, args[1] == "--paste-verify-check" {
    exit(PasteCheck.selfCheck() ? 0 : 1)
}

// Self-check: unrecognized web pages (Clipboard.webTargetName): which version various apps and URLs pick, no local paths in the web version's text, screenshots pasted one by one in order,
// how to tell the screenshots didn't paste. Touches no app. Given a session dir, also prints a before/after of what it pastes into a web page (the original for agents / the text and steps an unrecognized page gets). Exit code 0 when all pass
//   SayHere --web-paste-check [session dir]
if args.count >= 2, args[1] == "--web-paste-check" {
    exit(Clipboard.webSelfCheck(sessionDir: args.count >= 3 ? URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath) : nil) ? 0 : 1)
}

// Self-check: the obfuscated rule tables (Obf.swift) all decode to valid content with the right counts. No plaintext left in the binary: only checks counts and "printable, non-empty".
// Add --dump to also print the decoded content to stdout (not string literals, so not in the binary) for checking by hand during development. Exit code 0 when all pass
//   SayHere --obf-check [--dump]
if args.count >= 2, args[1] == "--obf-check" {
    let dump = args.contains("--dump")
    var failed = false
    func printable(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F } }
    func check(_ name: String, _ items: [String], _ expected: Int) {
        let bad = items.filter { !printable($0) }
        let ok = items.count == expected && bad.isEmpty
        print(ok ? "✓" : "✗", "\(name): \(items.count)/\(expected)", bad.isEmpty ? "" : "坏: \(bad)")
        if !ok { failed = true }
        if dump { for s in items.sorted() { print("    ·", s) } }
    }
    check("BlindPaste.deniedCategories", Array(BlindPaste.deniedCategories), 4)
    check("BlindPaste.files", BlindPaste.files, 8)
    check("BlindPaste.canvas", BlindPaste.canvas, 36)
    check("BlindPaste.remote", BlindPaste.remote, 22)
    check("BlindPaste.system", BlindPaste.system, 11)
    check("BlindPaste.notificationUI", BlindPaste.notificationUI, 1)
    check("Clipboard.richApps", Array(Clipboard.richApps), 6)
    check("Clipboard.agentApps", Array(Clipboard.agentApps), 4)
    check("Clipboard.codeEditors", Clipboard.codeEditors, 21)
    check("Clipboard.developerToolsCategory", [Clipboard.developerToolsCategory], 1)
    check("Clipboard.browsers", Array(Clipboard.browsers), 19)
    check("Clipboard.ideApps", Array(Clipboard.ideApps), 8)
    check("Clipboard.terminalApps", Array(Clipboard.terminalApps), 10)
    check("Clipboard.larkApps", Array(Clipboard.larkApps), 4)
    check("Clipboard.chatApps.bundleIDs", Clipboard.chatApps.flatMap { Array($0.bundleIDs) }, 23)
    check("Clipboard.chatApps.hosts", Clipboard.chatApps.flatMap { $0.hosts }, 9)
    check("Clipboard.aiApps.bundleIDs", Clipboard.aiApps.flatMap { Array($0.bundleIDs) }, 2)
    check("Clipboard.aiApps.hosts", Clipboard.aiApps.flatMap { $0.hosts }, 25)
    check("ToneTarget.claudeDesktop", [ToneTarget.claudeDesktop], 1)
    check("AX attrs", [AX.manualAccessibility, AX.enhancedUserInterface, AX.editableAncestorAttribute,
                       AX.domClassListAttribute, AX.selectedTextMarkerRange, AX.stringForTextMarkerRange,
                       InputFocus.replaceTextAttribute], 7)
    check("InputFocus.textReadAttributes", Array(InputFocus.textReadAttributes), 4)
    exit(failed ? 1 : 0)
}

// Self-check: the admin gate on the plan simulator (see Features.planSimulator, Account.isAdmin). is_admin decodes from the /me JSON and
// defaults to not admin; non-test builds only get the simulator when adminUnlocked is on (so regular accounts can't turn off usage reporting). No network, doesn't change account state. Exit code 0 when all pass
//   SayHere --admin-gate-check
if args.count >= 2, args[1] == "--admin-gate-check" {
    var ok = true
    func check(_ c: Bool, _ m: String) { print(c ? "✓" : "✗", m); if !c { ok = false } }
    func decode(_ json: String) -> Account.User? { try? JSONDecoder().decode(Account.User.self, from: Data(json.utf8)) }
    check(decode(#"{"id":"u1","is_admin":true}"#)?.isAdmin == true, "is_admin:true → 管理员")
    check(decode(#"{"id":"u1","is_admin":false}"#)?.isAdmin == false, "is_admin:false → 不是管理员")
    check(decode(#"{"id":"u1"}"#)?.isAdmin == nil, "缺 is_admin（旧服务端）→ nil（当不是管理员）")
    let isTest = Bundle.main.bundleIdentifier?.hasSuffix(".test") == true
    let saved = Features.adminUnlocked
    Features.adminUnlocked = false
    check(Features.planSimulator == isTest, "非管理员：planSimulator 只看是不是测试版（这里 \(isTest)）")
    Features.adminUnlocked = true
    check(Features.planSimulator, "管理员：planSimulator 开")
    Features.adminUnlocked = saved
    exit(ok ? 0 : 1)
}

// Debug: the apps running on this Mac (regular apps, not background processes or Say Here itself) and which kind each would be judged as after a recording. For each app:
// 1. its own input focus (it doesn't need to be frontmost; Chromium apps often don't report focus when not in front);
// 2. open the web accessibility tree through the app's own path (WebAXSession) (two switches, only the safe ones), wait out the warm-up, then look at the focus again and search the window for elements recognizable as input fields
//    — where found, a cursor in its input field will be recognized; where none is found and the UI can't be read (WeChat, QQ), a cursor in the input field still ends up as "can't tell" and follows the blind-paste rules;
// 3. turn every switch we turned on back off and check that both switches are back as they were.
// Launches, quits and switches no apps; types nothing, pastes nothing. You can check just a few: SayHere --input-survey com.openai.codex com.tencent.xinWeChat
//   SayHere --input-survey   (needs Accessibility permission: run it directly from a terminal that has it)
if args.count >= 2, args[1] == "--input-survey" {
    print("trusted:", AX.isTrusted)
    let only = Set(args.dropFirst(2))
    let own = ProcessInfo.processInfo.processIdentifier
    let apps = NSWorkspace.shared.runningApplications.filter {
        let id = $0.bundleIdentifier ?? ""
        return $0.activationPolicy == .regular && $0.processIdentifier != own && !id.hasPrefix("here.say.") && (only.isEmpty || only.contains(id))
    }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    func show(_ s: Bool?) -> String { s.map { $0 ? "1" : "0" } ?? "-" }
    func show(_ p: AX.FocusProbe) -> String { "\(p.state.rawValue)(\(p.reason)\(p.role.map { " " + $0 } ?? ""))" }
    let original = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, AX.webSwitches(pid: $0.processIdentifier)) })
    let before = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, AX.appFocusProbe(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier)) })
    // Turn them all on together (each app builds its tree at the same time), then wait for each in turn until the warm-up is over (at most 5 seconds)
    for app in apps { WebAXSession.shared.enable(app.processIdentifier, allowEUI: true) }   // Treat each one as the paste target
    for app in apps { _ = WebAXSession.shared.waitWhileWarming(app.processIdentifier, timeout: 5) { false } }
    // Electron's AXManualAccessibility still reads back 0 after being set to true (measured on Claude, Slack; the tree is in fact built), so this column only means something for EUI
    print("| App | bundle ID | 内核 | 分类 | 开关原样 (manual/EUI) | 打开后读回 | 打开前焦点 | 打开后焦点 | 文本框 (认得出/全部) | 光标在输入框里时 | 看不出来时闭眼粘贴 |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    var unknownApps: [String] = []
    for app in apps {
        let pid = app.processIdentifier, id = app.bundleIdentifier ?? "-"
        let traits = AppTraits(app)
        let now = AX.webSwitches(pid: pid), was = original[pid]!
        let after = AX.appFocusProbe(pid: pid, bundleID: app.bundleIdentifier)
        let scan = AX.inputScan(pid: pid, bundleID: app.bundleIdentifier)
        let denial = BlindPaste.denial(bundleID: app.bundleIdentifier, category: traits.categoryType)
        // No input field found: if the UI is readable, there's just no input field in the window right now (it would be recognized if there were); only unreadable ones end up as "can't tell" even with the cursor in the input field
        let readable = scan.inputs > 0 || AX.exposesContent(pid: pid)
        let verdict = scan.inputs > 0 ? "input" + (scan.sample.map { "：" + $0 } ?? "")
            : readable ? "此刻窗口里没有输入框（界面读得到）" : "unknown（界面读不到）"
        if !readable { unknownApps.append("\(app.localizedName ?? id)（\(denial.map { "不闭眼贴：" + $0 } ?? "闭眼贴")）") }
        print("| \(app.localizedName ?? "-") | \(id) | \(traits.kind ?? "-") | \(traits.category ?? "-") | \(show(was.manual))/\(show(was.eui)) | \(show(now.manual))/\(show(now.eui)) | \(show(before[pid]!)) | \(show(after)) | \(scan.inputs)/\(scan.textBoxes)（看了 \(scan.elements) 个元素） | \(verdict) | \(denial.map { "✗ " + $0 } ?? "✓") |")
    }
    print("\n光标在输入框里也会落到“看不出来”的：" + (unknownApps.isEmpty ? "无" : unknownApps.joined(separator: "、")))
    // Turn back off: only what we turned on (leave what was already on), then check
    WebAXSession.shared.restoreNow()
    Thread.sleep(forTimeInterval: 1)
    var mismatched: [String] = []
    for app in apps {
        let was = original[app.processIdentifier]!, now = AX.webSwitches(pid: app.processIdentifier)
        if was.manual != now.manual || was.eui != now.eui {
            mismatched.append("\(app.localizedName ?? "-")：原来 \(show(was.manual))/\(show(was.eui))，现在 \(show(now.manual))/\(show(now.eui))")
        }
    }
    print(mismatched.isEmpty ? "开关全部回到原样" : "开关没回到原样：\n" + mismatched.joined(separator: "\n"))
    exit(mismatched.isEmpty ? 0 : 1)
}

// Debug: lowering other audio while recording (AudioDucker): lower, restore, don't restore when the volume was changed in between, the mute level, restoring after a crash.
//   SayHere --duck-test   (briefly lowers the system volume for about 2 seconds, then restores the volume from before the test)
if args.count >= 2, args[1] == "--duck-test" {
    MainActor.assumeIsolated { AudioDucker.shared.selfTest().forEach { print($0) } }
    exit(0)
}

// Self-check: how the "Auto" level decides speakers vs. headphones (OutputRoute): checks made-up devices one by one, then what this Mac's current output device counts as.
//   SayHere --duck-route-check   (read-only, doesn't change the volume)
if args.count >= 2, args[1] == "--duck-route-check" {
    exit(MainActor.assumeIsolated { AudioDucker.routeCheck() } ? 0 : 1)
}

// Self-check: which actions go into the AI version and get screenshots (PostProcessor.listingSelfCheck: scrolls and pauses are never listed; the name is kept)
//   SayHere --scroll-check
if args.count >= 2, args[1] == "--scroll-check" {
    exit(PostProcessor.listingSelfCheck() ? 0 : 1)
}

/// Part of --pointing-sim: flinging over and overshooting, coming in from another screen, the cursor jumping (PointingTracker.Approach). Returns the number of failing cases.
/// From user interviews: flinging from one place to somewhere far away (even another screen) got recorded as a "point". Each case states what's expected: no light, or one light (and as fast as before the change).
/// When we get real user trajectories, add them in approachReplayCases' format ([(seconds, x, y)], screen points, recording coordinates × screen size)
func pointingApproachSim() -> Int {
    struct Case {
        var name: String
        var seconds: Double
        var f: (Double) -> CGPoint
        var lit: Bool                 // Expected at sensitivity 0.5: lights once (true) or never (false)
        var runEnd: Double = 0        // When the fling ends (or it enters the screen): the delay until lighting is measured from here
        var display = CGRect(x: 0, y: 0, width: 1920, height: 1200)   // The recorded screen (global coordinates); frames outside it are fed as "on another screen"
    }
    func bell(_ u: Double) -> Double { let v = max(0, min(1, u)); return 10 * pow(v, 3) - 15 * pow(v, 4) + 6 * pow(v, 5) }
    /// Fling: from → to in dur seconds (bell-shaped speed), overshoot by `over` pt, then correct back per `fixes` (each: position relative to the target in pt (along the fling direction), duration)
    func fling(_ from: CGPoint, _ to: CGPoint, dur: Double, over: Double, fixes: [(Double, Double)], start: Double = 0.3) -> (Double) -> CGPoint {
        let dx = Double(to.x - from.x), dy = Double(to.y - from.y), d = hypot(dx, dy), ux = dx / d, uy = dy / d
        var keys: [(t: Double, s: Double)] = [(start, -d), (start + dur, over)]
        for (s, dt) in fixes { keys.append((keys.last!.t + dt, s)) }
        return { t in
            var s = keys[0].s
            if t >= keys.last!.t { s = keys.last!.s } else if t > keys[0].t {
                let i = keys.firstIndex { $0.t >= t }!
                let a = keys[i - 1], b = keys[i]
                s = a.s + (b.s - a.s) * bell((t - a.t) / (b.t - a.t))
            }
            return CGPoint(x: Double(to.x) + ux * s, y: Double(to.y) + uy * s)
        }
    }
    /// Jitter of a resting hand (sum of 2-11 Hz sines, at most about ±a pt)
    func jitter(_ t: Double, _ a: Double) -> Double {
        let w: Double = 2 * Double.pi
        return a * (0.5 * sin(w * 2.3 * t) + 0.3 * sin(w * 5.1 * t + 1) + 0.2 * sin(w * 10.7 * t + 2))
    }
    func shaky(_ f: @escaping (Double) -> CGPoint, _ a: Double = 1.5) -> (Double) -> CGPoint {
        { t in let p = f(t); return CGPoint(x: p.x + CGFloat(jitter(t, a)), y: p.y + CGFloat(jitter(t + 0.37, a))) }
    }
    var cases: [Case] = []
    let a = CGPoint(x: 200, y: 700), b = CGPoint(x: 1000, y: 500), c = CGPoint(x: 1500, y: 1000)
    // Overshoot + correction: should never light (some used to, see the "before the change" column below)
    cases.append(Case(name: "甩 800pt 冲过头 40pt 拉回", seconds: 1.5,
                      f: shaky(fling(a, b, dur: 0.35, over: 40, fixes: [(-8, 0.15), (0, 0.12)])), lit: false))
    cases.append(Case(name: "甩 800pt 冲过头 80pt 拉回两下", seconds: 1.6,
                      f: shaky(fling(a, b, dur: 0.3, over: 80, fixes: [(-30, 0.14), (12, 0.12), (0, 0.1)])), lit: false))
    cases.append(Case(name: "斜甩 1300pt 冲过头 60pt 三下修正", seconds: 1.8,
                      f: shaky(fling(CGPoint(x: 300, y: 100), c, dur: 0.4, over: 60, fixes: [(-25, 0.12), (15, 0.1), (-6, 0.1), (0, 0.08)])), lit: false))
    cases.append(Case(name: "甩 500pt 冲过头 50pt 拉回", seconds: 1.4,
                      f: shaky(fling(CGPoint(x: 1400, y: 300), CGPoint(x: 900, y: 300), dur: 0.3, over: 50, fixes: [(-15, 0.13), (0, 0.1)])), lit: false))
    cases.append(Case(name: "甩 1600pt 用力冲过头 120pt 来回修正", seconds: 1.8,
                      f: shaky(fling(CGPoint(x: 100, y: 600), CGPoint(x: 1700, y: 600), dur: 0.45, over: 120, fixes: [(-50, 0.15), (25, 0.12), (-10, 0.1), (0, 0.08)])), lit: false))
    // Flung in from the left screen (x < 0), overshooting and correcting
    cases.append(Case(name: "从左边屏幕甩进来 冲过头 60pt", seconds: 1.6,
                      f: shaky(fling(CGPoint(x: -900, y: 600), CGPoint(x: 500, y: 650), dur: 0.4, over: 60, fixes: [(-20, 0.13), (8, 0.1), (0, 0.1)])), lit: false))
    cases.append(Case(name: "从右边屏幕慢慢进来后修正两下", seconds: 2.0,
                      f: shaky({ t in
                          let x: Double = t < 1.0 ? 2300 - 600 * t : 1700 + 30 * sin(2 * .pi * 2.5 * (t - 1.0)) * max(0, 1 - (t - 1.0) / 0.4)
                          return CGPoint(x: x, y: 400) }), lit: false))
    // The cursor jumped 700pt in one frame (an app moved the cursor, something on another screen was clicked), then a small correction with hand tremor
    cases.append(Case(name: "光标跳 700pt 后修正一下", seconds: 1.5,
                      f: shaky({ t in
                          let x: Double = t < 0.5 ? 300 : 1000 + 30 * sin(2 * .pi * 2.5 * (t - 0.5)) * (t < 0.9 ? 1 : 0)
                          return CGPoint(x: x, y: 500) }), lit: false))
    // Really pointing after the fling: must light, and as fast as before (see the "delay" column)
    cases.append(Case(name: "甩 800pt 后左右晃 25pt 2.5Hz", seconds: 2.4,
                      f: { t in
                          let p = fling(a, b, dur: 0.35, over: 30, fixes: [(0, 0.12)])(t)
                          return t < 0.8 ? p : CGPoint(x: p.x + 25 * sin(2 * .pi * 2.5 * (t - 0.8)), y: p.y) }, lit: true, runEnd: 0.65))
    cases.append(Case(name: "甩 800pt 后接着晃 40pt 3Hz", seconds: 2.2,
                      f: { t in
                          let p = fling(a, b, dur: 0.35, over: 0, fixes: [])(t)
                          return t < 0.65 ? p : CGPoint(x: p.x + 40 * sin(2 * .pi * 3 * (t - 0.65)), y: p.y) }, lit: true, runEnd: 0.65))
    cases.append(Case(name: "甩 600pt 后上下晃 30pt 3Hz（垂直于甩）", seconds: 2.2,
                      f: { t in
                          let p = fling(CGPoint(x: 1500, y: 500), CGPoint(x: 900, y: 500), dur: 0.3, over: 20, fixes: [(0, 0.1)])(t)
                          return t < 0.7 ? p : CGPoint(x: p.x, y: p.y + 30 * sin(2 * .pi * 3 * (t - 0.7))) }, lit: true, runEnd: 0.6))
    cases.append(Case(name: "甩 800pt 后绕圈 r40 1.5圈/秒", seconds: 2.4,
                      f: { t in
                          let p = fling(a, b, dur: 0.35, over: 0, fixes: [])(t)
                          let k: Double = max(0, t - 0.65)
                          return CGPoint(x: p.x - 40 + 40 * cos(2 * .pi * 1.5 * k), y: p.y + 40 * sin(2 * .pi * 1.5 * k)) }, lit: true, runEnd: 0.65))
    cases.append(Case(name: "甩 1000pt 后用力大幅晃 ±120pt 2.5Hz", seconds: 2.2,
                      f: { t in
                          let p = fling(CGPoint(x: 100, y: 500), CGPoint(x: 1100, y: 500), dur: 0.35, over: 0, fixes: [])(t)
                          return t < 0.65 ? p : CGPoint(x: p.x + 120 * sin(2 * .pi * 2.5 * (t - 0.65)), y: p.y) }, lit: true, runEnd: 0.65))
    cases.append(Case(name: "从左边屏幕甩进来后晃 ±30pt 3Hz", seconds: 2.2,
                      f: { t in
                          let p = fling(CGPoint(x: -900, y: 600), CGPoint(x: 500, y: 650), dur: 0.4, over: 0, fixes: [])(t)
                          return t < 0.7 ? p : CGPoint(x: p.x + 30 * sin(2 * .pi * 3 * (t - 0.7)), y: p.y) }, lit: true, runEnd: 0.7))
    cases.append(Case(name: "光标跳 700pt 后晃 ±25pt 3Hz", seconds: 2.0,
                      f: { t in t < 0.5 ? CGPoint(x: 300, y: 500) : CGPoint(x: 1000 + 25 * sin(2 * .pi * 3 * (t - 0.5)), y: 500) }, lit: true, runEnd: 0.5))
    // A slowly decelerating fling (trackpad inertia, ease-out: an exponentially decaying tail), overshooting then pulling back twice: once below 30% of the average speed, the last 0.5 seconds
    // no longer cover 250pt, so recognizing the fling and confirming the stop must be separate (PointingTracker.candidate), or it never sees a fling and the corrections light anyway (review measured 50/62 lighting out of 144 combinations)
    for tau in [0.25, 0.4, 0.6] {
        let tEnd = 0.3 + 4.6 * tau
        let momentum: (Double) -> Double = { t in   // Along the fling direction, relative to the target: -800 → +80 (overshoot)
            t <= 0.3 ? -800 : -800 + 880 * (1 - exp(-(t - 0.3) / tau)) / (1 - exp(-4.6))
        }
        let fixes: [(Double, Double)] = [(tEnd, 80), (tEnd + 0.15, -40), (tEnd + 0.3, 20), (tEnd + 0.45, 0)]
        cases.append(Case(name: String(format: "惯性甩 800pt（τ %.2f 秒）冲过头 80pt 拉回两下", tau), seconds: tEnd + 0.8, f: shaky({ t in
            var s = momentum(min(t, tEnd))
            if t > tEnd {
                if let i = fixes.firstIndex(where: { $0.0 >= t }) {
                    let a = fixes[i - 1], b = fixes[i]
                    s = a.1 + (b.1 - a.1) * bell((t - a.0) / (b.0 - a.0))
                } else { s = 0 }
            }
            return CGPoint(x: 1700 + 0.8 * s, y: 1000 + 0.6 * s) }), lit: false))
        cases.append(Case(name: String(format: "惯性甩 800pt（τ %.2f 秒）后接着晃 ±20pt 4Hz", tau), seconds: tEnd + 1.5, f: shaky({ t in
            let s = momentum(min(t, tEnd)) + (t > tEnd ? 20 * sin(2 * .pi * 4 * (t - tEnd)) : 0)
            return CGPoint(x: 1700 + 0.8 * s, y: 1000 + 0.6 * s) }), lit: true, runEnd: tEnd))
    }
    // Review: a gentle ±8pt wiggle after the fling (16pt back and forth, never 10pt from the start) used to count zero passes, never lighting in the whole 2 seconds
    cases.append(Case(name: "甩 900pt 后垂直轻晃 ±8pt 4Hz", seconds: 2.8,
                      f: { t in
                          let p = fling(CGPoint(x: 200, y: 600), CGPoint(x: 1100, y: 600), dur: 0.4, over: 0, fixes: [])(t)
                          return t < 0.7 ? p : CGPoint(x: p.x, y: p.y + 8 * sin(2 * .pi * 4 * (t - 0.7))) }, lit: true, runEnd: 0.7))
    for r in approachReplayCases() { cases.append(Case(name: r.name, seconds: r.keys.last!.0, f: replayKeys(r.keys), lit: r.lit, runEnd: r.runEnd)) }

    struct Run { var gestures = 0; var onset: Double? }
    func run(_ k: Case, sens: Double, guarded: Bool) -> Run {
        PointingTracker.approachGuard = guarded
        defer { PointingTracker.approachGuard = true }
        let tr = PointingTracker()
        tr.sensitivity = sens
        var r = Run()
        tr.onGesture = { _, _, _, _ in r.gestures += 1 }
        var t = 0.0
        while t <= k.seconds + 0.8 {
            let p = k.f(min(t, k.seconds))
            tr.step(p, t: t, onDisplay: k.display.contains(p))
            if r.onset == nil, tr.laserOn { r.onset = t }
            t += 1.0 / 120
        }
        tr.reset(final: true)
        return r
    }
    // For speed, run only three levels (least sensitive, default, most sensitive); the before-the-change version runs only the default (to compare how fast it lights)
    let levels = [0, 0.5, 1.0]
    print("\n甩过去冲过头 / 从别的屏幕进来 / 光标跳（灵敏度 0 / 0.5 / 1 各记几次；括号里是改动前在 0.5 记几次）")
    var failed = 0
    for k in cases {
        let now = levels.map { run(k, sens: $0, guarded: true) }
        let old = run(k, sens: 0.5, guarded: false)
        var problems: [String] = []
        let mid = now[1]
        if k.lit {
            if mid.gestures != 1 { problems.append("灵敏度 0.5 应亮一次") }
            // As fast as before: lights no more than 0.15 seconds later than before the change (where it didn't light before, within 0.8 seconds after the fling)
            if let o = mid.onset {
                let limit = old.onset.map { $0 + 0.15 } ?? k.runEnd + 0.8
                if o > limit + 1e-9 { problems.append(String(format: "亮得太晚（%.2f，限 %.2f）", o, limit)) }
            }
        } else {
            // Overshoot and correction: no level lights
            if let i = now.firstIndex(where: { $0.gestures > 0 }) { problems.append(String(format: "灵敏度 %.2f 亮了", levels[i])) }
        }
        if !problems.isEmpty { failed += 1 }
        let counts = now.map { "\($0.gestures)" }.joined(separator: " ") + "（\(old.gestures)）"
        let delay = k.lit ? "  延迟 " + [mid, old].map { $0.onset.map { String(format: "%.2f", $0 - k.runEnd) } ?? "—" }.joined(separator: "（改动前 ") + "）" : ""
        print((problems.isEmpty ? "  ✓ " : "  ✗ ") + k.name + "  " + counts + delay + (problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")))
    }
    // Drawing a big circle from rest (at a radius of 250pt or more, the 0.5-second arc also "moves 250pt in a straight line"): mustn't count as a fling in; same count as before the change, lighting no more than 0.15 seconds later
    for (r, rps) in [(250.0, 0.8), (320.0, 0.6), (400.0, 0.5), (400.0, 1.0)] {
        for turns in [1.0, 1.5] {
            let secs = 0.3 + turns / rps
            let k = Case(name: String(format: "画大圈 r%.0f %.1f 圈/秒 %.1f 圈", r, rps, turns), seconds: secs, f: { t in
                let a = min(max(0, t - 0.3) * rps, turns) * 2 * .pi
                return CGPoint(x: 960 + r * cos(a), y: 600 + r * sin(a)) }, lit: true, runEnd: 0.3)
            let now = run(k, sens: 0.5, guarded: true), old = run(k, sens: 0.5, guarded: false)
            var problems: [String] = []
            if now.gestures != old.gestures { problems.append("改动前记 \(old.gestures) 次，现在 \(now.gestures) 次") }
            if let o = old.onset, let n = now.onset, n > o + 0.15 + 1e-9 { problems.append(String(format: "亮得晚了 %.2f 秒", n - o)) }
            if !problems.isEmpty { failed += 1 }
            let mark: String = problems.isEmpty ? "  ✓ " : "  ✗ "
            let onsets: String = [now, old].map { (r: Run) -> String in r.onset.map { String(format: "%.2f", $0) } ?? "—" }.joined(separator: "（改动前 ")
            let tail: String = problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")
            print(mark + k.name + "  灵敏度 0.5 记 \(now.gestures)（改动前 \(old.gestures)）  亮起 " + onsets + "）" + tail)
        }
    }
    failed += flingGrid(full: false)   // 24 representative ones, only with fling-in recognition; all 432 and the before/after comparison are in --pointing-fling-grid (about 1 minute)
    return failed
}

/// Combinations of overshoot + correction (fling distance, duration, overshoot amount, number of corrections, speed of each, sideways drift during corrections, horizontal / diagonal),
/// run once with and once without "fling in" recognition, counting how many combinations light at each sensitivity level. With it none should light; the ones lighting without it are the case from the interviews
/// full = false: only the 24 representative ones (overshoot 80/150pt, 0.16 seconds per correction, with sideways drift, 2/4 slow-decay corrections and 4 fast-decay ones; these kinds lit most before the change),
/// for --pointing-sim; all 432 are in --pointing-fling-grid
func flingGrid(verbose: Bool = false, full: Bool = true) -> Int {
    func bell(_ u: Double) -> Double { let v = max(0, min(1, u)); return 10 * pow(v, 3) - 15 * pow(v, 4) + 6 * pow(v, 5) }
    struct V { var name: String; var f: (Double) -> CGPoint; var seconds: Double }
    var vs: [V] = []
    for L in [500.0, 1400.0] {
        for dur in [0.3] {
            for over in [30.0, 80.0, 150.0] {
                for n in [1, 2, 4] {
                    for decay in [0.45, 0.8] {
                        for tau in [0.08, 0.16, 0.25] {
                            for side in [0.0, 20.0] {
                                for diag in [false, true] where full || (tau == 0.16 && side > 0 && over > 50 && (decay > 0.5 ? n > 1 : n == 4)) {
                                    let ux: Double = diag ? 0.8 : 1, uy: Double = diag ? 0.6 : 0
                                    let start = CGPoint(x: 1800 - ux * L, y: 1100 - uy * L)
                                    // Corrections: +over → -over*decay → +over*decay² ... (relative to the target, along the fling direction); each also drifts sideways ±side (shrinking each time)
                                    var keys: [(t: Double, s: Double, q: Double)] = [(0.3, -L, 0), (0.3 + dur, over, 0)]
                                    var amp = over
                                    for i in 0..<n {
                                        amp *= decay
                                        let sign: Double = i % 2 == 0 ? -1 : 1
                                        keys.append((keys.last!.t + tau, sign * amp, side * amp / over * (i % 2 == 0 ? 1 : -1)))
                                    }
                                    keys.append((keys.last!.t + tau, 0, 0))
                                    let end = keys.last!.t
                                    let f: (Double) -> CGPoint = { t in
                                        var s = keys[0].s, q = 0.0
                                        if t >= end { s = 0 } else if t > keys[0].t {
                                            let i = keys.firstIndex { $0.t >= t }!
                                            let a = keys[i - 1], b = keys[i], k = bell((t - a.t) / (b.t - a.t))
                                            s = a.s + (b.s - a.s) * k; q = a.q + (b.q - a.q) * k
                                        }
                                        return CGPoint(x: 1800 + ux * s - uy * q, y: 1100 + uy * s + ux * q)
                                    }
                                    vs.append(V(name: String(format: "%@甩 %.0fpt %.2fs 冲过头 %.0f 修正 %d 下×%.2f 每下 %.2fs 旁带 %.0f",
                                                             diag ? "斜" : "横", L, dur, over, n, decay, tau, side), f: f, seconds: end + 0.2))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    let levels = [0.5, 1.0]   // Default and most sensitive (running every level is too slow)
    var oldLit = Array(repeating: 0, count: levels.count), newLit = oldLit
    for v in vs {
        for (i, sens) in levels.enumerated() {
            for guarded in full ? [false, true] : [true] {
                PointingTracker.approachGuard = guarded
                let tr = PointingTracker()
                tr.sensitivity = sens
                var n = 0
                tr.onGesture = { _, _, _, _ in n += 1 }
                var t = 0.0
                while t <= v.seconds + 0.8 { tr.step(v.f(min(t, v.seconds)), t: t); t += 1.0 / 120 }
                tr.reset(final: true)
                if n > 0 {
                    if guarded { newLit[i] += 1 } else { oldLit[i] += 1 }
                    if verbose { print(String(format: "  %@ 灵敏度 %.2f：%@亮了", v.name, sens, guarded ? "认甩过来也" : "不认甩过来时")) }
                }
            }
        }
    }
    PointingTracker.approachGuard = true
    let ok = newLit.allSatisfy { $0 == 0 }
    print((ok ? "  ✓ " : "  ✗ ") + "冲过头修正的 \(vs.count) 种组合，灵敏度 0.5 / 1 各亮了几种：认甩过来 " + newLit.map(String.init).joined(separator: "/")
          + (full ? "，不认（改动前） " + oldLit.map(String.init).joined(separator: "/") : "（改动前的对比见 --pointing-fling-grid）"))
    return ok ? 0 : 1
}

/// Part of --pointing-sim: drawing check marks, crosses, arrows (GestureShape). Returns the number of failing cases.
/// 1. Recognizing the shape itself: pass the drawn path straight to GestureShape.classify; the ones it should recognize must come out right; wiggles, circles, back-and-forth sweeps and flings must never be recognized as a shape.
/// 2. Whether the wiggle detector lights on these shapes (count only: drawing one check mark or one arrow usually has no back-and-forth, so it doesn't light; we don't loosen detection to recognize shapes);
///    when it lights, whether the recorded "point" carries the shape and whether the arrow's position is its tip
func pointingShapeSim() -> Int {
    func bell(_ u: Double) -> Double { let v = max(0, min(1, u)); return 10 * pow(v, 3) - 15 * pow(v, 4) + 6 * pow(v, 5) }
    /// Draw stroke by stroke through the vertices (bell-shaped speed per stroke); vertices are pt relative to origin (y down), stroke i takes secs[i]; hold still for 0.3 seconds first
    func stroke(_ origin: CGPoint, _ v: [(Double, Double)], _ secs: [Double], hold: Double = 0.3) -> (f: (Double) -> CGPoint, seconds: Double) {
        var keys: [Double] = [hold]
        for s in secs { keys.append(keys.last! + s) }
        let f: (Double) -> CGPoint = { t in
            guard t > keys[0] else { return CGPoint(x: origin.x + v[0].0, y: origin.y + v[0].1) }
            guard let i = keys.firstIndex(where: { $0 >= t }) else { return CGPoint(x: origin.x + v.last!.0, y: origin.y + v.last!.1) }
            let a = v[i - 1], b = v[i], k = bell((t - keys[i - 1]) / (keys[i] - keys[i - 1]))
            return CGPoint(x: origin.x + a.0 + (b.0 - a.0) * k, y: origin.y + a.1 + (b.1 - a.1) * k)
        }
        return (f, keys.last!)
    }
    func jitter(_ t: Double, _ a: Double) -> Double {
        let w: Double = 2 * Double.pi
        return a * (0.5 * sin(w * 2.3 * t) + 0.3 * sin(w * 5.1 * t + 1) + 0.2 * sin(w * 10.7 * t + 2))
    }
    let o = CGPoint(x: 800, y: 500)
    struct Shape { var name: String; var f: (Double) -> CGPoint; var seconds: Double; var expect: GestureShape?; var tip: CGPoint? }
    var shapes: [Shape] = []
    func add(_ name: String, _ v: [(Double, Double)], _ secs: [Double], _ expect: GestureShape?, tip: (Double, Double)? = nil, shake: Double = 1) {
        let s = stroke(o, v, secs)
        shapes.append(Shape(name: name, f: { t in let p = s.f(t); return CGPoint(x: p.x + CGFloat(jitter(t, shake)), y: p.y + CGFloat(jitter(t + 0.37, shake))) },
                            seconds: s.seconds, expect: expect, tip: tip.map { CGPoint(x: o.x + $0.0, y: o.y + $0.1) }))
    }
    add("小勾", [(0, 0), (25, 30), (85, -50)], [0.15, 0.25], .check)
    add("大勾", [(0, 0), (50, 60), (190, -120)], [0.2, 0.3], .check)
    add("快勾", [(0, 0), (30, 35), (110, -70)], [0.08, 0.12], .check)
    add("连勾三下", [(0, 0), (25, 30), (85, -50), (0, 0), (25, 30), (85, -50), (0, 0), (25, 30), (85, -50)],
        [0.12, 0.18, 0.2, 0.12, 0.18, 0.2, 0.12, 0.18], nil)   // Traced back and forth several times: not recognized (better none than wrong)
    add("叉", [(0, 0), (80, 80), (80, 0), (0, 80)], [0.22, 0.15, 0.22], .cross)
    add("大叉", [(0, 0), (160, 150), (150, 0), (0, 160)], [0.3, 0.2, 0.3], .cross)
    add("叉（先右上后左上）", [(0, 80), (80, 0), (0, 0), (80, 80)], [0.2, 0.15, 0.2], .cross)
    add("箭头 →（来回画倒刺）", [(0, 0), (220, 0), (190, -30), (220, 0), (190, 30)], [0.35, 0.12, 0.1, 0.12], .arrow, tip: (220, 0))
    add("箭头 ↘", [(0, 0), (160, 160), (160, 115), (160, 160), (115, 160)], [0.35, 0.12, 0.1, 0.12], .arrow, tip: (160, 160))
    add("箭头 ↑（三角箭头）", [(0, 200), (0, 0), (-30, 35), (30, 35), (0, 0)], [0.35, 0.12, 0.15, 0.12], .arrow, tip: (0, 0))
    add("箭头 ←", [(250, 0), (0, 0), (35, -30), (0, 0), (35, 30)], [0.35, 0.12, 0.1, 0.12], .arrow, tip: (0, 0))
    // Not shapes: none may be recognized
    add("V 字（两笔一样长）", [(0, 0), (60, 80), (120, 0)], [0.2, 0.2], nil)
    add("折线 Z", [(0, 0), (120, 0), (0, 100), (120, 100)], [0.2, 0.25, 0.2], nil)
    add("直线来回", [(0, 0), (200, 0), (0, 0), (200, 0), (0, 0)], [0.2, 0.2, 0.2, 0.2], nil)
    add("三角形", [(0, 0), (120, 0), (60, -100), (0, 0)], [0.2, 0.2, 0.2], nil)
    add("L 形", [(0, 0), (0, 120), (120, 120)], [0.2, 0.2], nil)
    // Wiggling to point, then flinging away (to click the menu bar, another window): the wiggles are tiny and the fling is long; together they mustn't look like a check mark ("a short stroke down, a long stroke up-right"),
    // nor like "a long stroke plus an arrowhead"
    for (dx, dy) in [(700.0, -450.0), (900.0, 0.0), (-600.0, -400.0), (0.0, -480.0)] {
        shapes.append(Shape(name: String(format: "晃 ±20pt 后甩向 (%.0f,%.0f)", dx, dy), f: { t in
            if t < 1.2 { return CGPoint(x: o.x + 20 * sin(2 * .pi * 3 * t), y: o.y + 12 * sin(2 * .pi * 3 * t)) }
            let k: Double = bell((t - 1.2) / 0.3)
            return CGPoint(x: o.x + dx * k, y: o.y + dy * k) }, seconds: 1.6, expect: nil, tip: nil))
        shapes.append(Shape(name: String(format: "往下晃两下后甩向 (%.0f,%.0f)", dx, dy), f: { t in
            if t < 0.6 { return CGPoint(x: o.x + 4 * sin(2 * .pi * 3 * t), y: o.y + 30 * abs(sin(2 * .pi * 2.5 * t))) }
            let k: Double = bell((t - 0.6) / 0.3)
            return CGPoint(x: o.x + dx * k, y: o.y + dy * k) }, seconds: 1.0, expect: nil, tip: nil))
    }
    for (name, f) in [("左右晃 25pt 2.5Hz", { (t: Double) in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * t), y: o.y) }),
                      ("上下晃 30pt 3Hz", { (t: Double) in CGPoint(x: o.x, y: o.y + 30 * sin(2 * .pi * 3 * t)) }),
                      ("斜着晃 40pt 3Hz", { (t: Double) in CGPoint(x: o.x + 28 * sin(2 * .pi * 3 * t), y: o.y + 28 * sin(2 * .pi * 3 * t)) }),
                      ("绕圈 r40 1.5圈/秒", { (t: Double) in CGPoint(x: o.x + 40 * cos(2 * .pi * 1.5 * t), y: o.y + 40 * sin(2 * .pi * 1.5 * t)) }),
                      ("半圈 r60", { (t: Double) in CGPoint(x: o.x + 60 * cos(.pi * min(t, 0.6) / 0.6), y: o.y + 60 * sin(.pi * min(t, 0.6) / 0.6)) }),
                      ("大幅乱晃", { (t: Double) in
                          let w: Double = 2 * Double.pi
                          let dx: Double = 220 * sin(w * 2.6 * t) + 90 * sin(w * 4.1 * t + 1)
                          let dy: Double = 120 * cos(w * 3.1 * t) + 60 * sin(w * 1.7 * t)
                          return CGPoint(x: o.x + CGFloat(dx), y: o.y + CGFloat(dy)) }),
                      ("在一处游走", { (t: Double) in
                          let w: Double = 2 * Double.pi
                          let dx: Double = 60 * sin(w * 0.7 * t) + 25 * sin(w * 1.9 * t)
                          let dy: Double = 40 * cos(w * 0.9 * t) + 15 * sin(w * 2.3 * t)
                          return CGPoint(x: o.x + CGFloat(dx), y: o.y + CGFloat(dy)) })] {
        shapes.append(Shape(name: name, f: f, seconds: 2, expect: nil, tip: nil))
    }
    var failed = 0
    print("\n画勾、叉、箭头（认形状：直接认画的轨迹；亮不亮：灵敏度 0.5 / 1 各记几次，记下的带了什么形状）")
    let levels = [0.5, 1.0]
    for s in shapes {
        var pts: [CGPoint] = []
        var t = 0.0
        while t <= s.seconds { pts.append(s.f(t)); t += 1.0 / 120 }
        // Classify directly: start where it starts moving (drop the stationary part at the beginning)
        let moving = Array(pts.drop { hypot($0.x - pts[0].x, $0.y - pts[0].y) < 2 })
        let m = GestureShape.classify(moving)
        var problems: [String] = []
        if m?.shape != s.expect { problems.append("应认成 " + (s.expect?.rawValue ?? "nil") + "，认成了 " + (m?.shape.rawValue ?? "nil")) }
        if let tip = s.tip, let a = m?.anchor, hypot(a.x - tip.x, a.y - tip.y) > 15 {
            problems.append(String(format: "箭尖偏 %.0fpt", hypot(a.x - tip.x, a.y - tip.y)))
        }
        // Wiggle detection: how many it recorded at each level and with what shape (a recorded shape mustn't differ from the drawn one; no shape drawn means no shape recorded)
        var cols: [String] = []
        for sens in levels {
            let tr = PointingTracker()
            tr.sensitivity = sens
            var got: [PointingTracker.Gesture] = []
            tr.onPoint = { got.append($0) }
            var t = 0.0
            while t <= s.seconds + 0.8 { tr.step(s.f(min(t, s.seconds)), t: t); t += 1.0 / 120 }
            tr.reset(final: true)
            for g in got where g.shape != nil && g.shape != s.expect {
                problems.append(String(format: "灵敏度 %.2f 记成了 %@", sens, g.shape!.rawValue))
            }
            if let tip = s.tip, let g = got.first(where: { $0.shape == .arrow }), hypot(g.at.x - tip.x, g.at.y - tip.y) > 20 {
                problems.append(String(format: "灵敏度 %.2f 记下的位置离箭尖 %.0fpt", sens, hypot(g.at.x - tip.x, g.at.y - tip.y)))
            }
            cols.append("\(got.count)" + (got.contains { $0.shape != nil } ? "(" + got.compactMap { $0.shape?.rawValue.prefix(2) }.joined() + ")" : ""))
        }
        if !problems.isEmpty { failed += 1 }
        print((problems.isEmpty ? "  ✓ " : "  ✗ ") + s.name + "  认成 " + (m?.shape.rawValue ?? "—") + "  检测 " + cols.joined(separator: " ")
              + (problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")))
    }
    // The line written into the result: a recognized shape writes "Check mark ..."; unrecognized (or a shape added later that this version doesn't know) still writes "point"
    var ev = InputEvent(kind: .point, t: 0, x: 0.5, y: 0.5)
    let el = "按钮「提交」"
    var lines: [(String, String)] = []
    for s in ["check", "cross", "arrow"] {
        ev.shape = s; ev.element = el
        lines.append((SessionWriter.describe(ev, frame: nil), L.t("act." + s, el)))
        ev.element = nil
        lines.append((SessionWriter.describe(ev, frame: nil), L.t("act." + s + "Plain")))
    }
    ev.shape = "spiral"; ev.element = el
    lines.append((SessionWriter.describe(ev, frame: nil), L.t("act.point", el)))
    ev.shape = nil
    lines.append((SessionWriter.describe(ev, frame: nil), L.t("act.point", el)))
    let bad = lines.filter { $0.0 != $0.1 || $0.0.hasPrefix("act.") }
    if !bad.isEmpty { failed += 1 }
    print((bad.isEmpty ? "  ✓ " : "  ✗ ") + "结果里的那一行：" + lines.map(\.0).joined(separator: " / "))
    return failed
}

/// Part of --pointing-sim: the screenshot crop covers the whole path the laser traveled while lit (PostProcessor.cropRect / litPath / laserPath). Returns the number of failing cases.
/// Product requirement: "wherever the path's points reached, the screenshot should cover, and extend a bit further out"; the movement before it lit doesn't count
func pointingCropSim() -> Int {
    let W = 1920.0, H = 1080.0
    func n(_ t: Double, _ x: Double, _ y: Double) -> [Double] { [t, x / W, y / H] }
    struct Case { var name: String; var ev: InputEvent; var mustCover: [[Double]]; var mustNot: [[Double]] }
    var cases: [Case] = []
    // 1. Arrow: moved in from the left (0.5-1.0 seconds, before lighting), then after lighting drew a 400px shaft and an arrowhead. Computed from laserPath, the shaft was dropped as the "leading straight line" and the crop only covered the arrowhead
    var path: [[Double]] = []
    for i in 0...10 { let k = Double(i) / 10; path.append(n(0.5 + 0.5 * k, 200 + 400 * k, 600)) }            // Moving in: 200 → 600
    for i in 1...16 { let k = Double(i) / 16; path.append(n(1.0 + 0.8 * k, 600 + 400 * k, 600 - 100 * k)) }  // Shaft: 600 → 1000
    for (i, q) in [(1000.0, 500.0), (960, 480), (1000, 500), (975, 535), (1000, 500), (1000, 500)].enumerated() {
        path.append(n(1.85 + 0.05 * Double(i), q.0, q.1))
    }
    var arrow = InputEvent(kind: .point, t: 1.0, x: 980 / W, y: 505 / H)
    arrow.endT = 2.1; arrow.path = path
    cases.append(Case(name: "亮起后画箭杆和箭头（没认出形状）", ev: arrow, mustCover: path.filter { $0[0] >= 1.0 }, mustNot: [n(0, 200, 600)]))
    // 2. Recognized as an arrow: the position is the tip, and the whole shape must be in the crop
    // (for recognizable shapes the recorded path is exactly that shape: with a moving-in segment in front, the whole thing wouldn't be recognized)
    var shaped = arrow
    shaped.shape = "arrow"; shaped.x = 1000 / W; shaped.y = 500 / H; shaped.t = 1.6
    shaped.path = path.filter { $0[0] >= 1.0 }
    cases.append(Case(name: "认出是箭头（亮起前画的箭杆也算）", ev: shaped, mustCover: shaped.path!, mustNot: []))
    // 3. Wiggled for 3 seconds (longer than the 2.5 seconds laserPath draws): the first few wiggles must be in the crop too
    var long: [[Double]] = []
    for i in 0...60 { let t = Double(i) * 0.05; long.append(n(t, 900 + 30 * sin(2 * .pi * 2.5 * t) + 60 * t, 500 + 10 * sin(2 * .pi * 1.3 * t))) }
    var wiggle = InputEvent(kind: .point, t: 0, x: 990 / W, y: 500 / H)
    wiggle.endT = 3.0; wiggle.path = long
    cases.append(Case(name: "边晃边挪 3 秒", ev: wiggle, mustCover: long, mustNot: []))
    // 4. Points after the moment of the screenshot (moved away after it was taken): don't extend to them
    var late = wiggle
    late.endT = 3.0
    late.path = long + (1...6).map { n(3.0 + 0.05 * Double($0), 1080 + 120 * Double($0), 500) }
    cases.append(Case(name: "截图之后移走的点不算", ev: late, mustCover: long, mustNot: [late.path!.last!]))

    var failed = 0
    print("\n截图范围：盖住这次指示的整段轨迹（只去掉开头直线移过来的那段），四周再留 max(60px, 轨迹大小的 1/5)")
    for c in cases {
        let r = PostProcessor.cropRect(for: c.ev, width: Int(W), height: Int(H))
        let pts = c.mustCover.map { CGPoint(x: $0[1] * W, y: $0[2] * H) }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let pad = max(60, 0.2 * max(xs.max()! - xs.min()!, ys.max()! - ys.min()!)) - 1   // Off by 1px from rounding
        var problems: [String] = []
        let outside = pts.filter { !r.insetBy(dx: pad, dy: pad).contains($0) }
        if !outside.isEmpty { problems.append(String(format: "%d 个点没盖住（或离边不到 %.0fpx），比如 (%.0f,%.0f)", outside.count, pad, outside[0].x, outside[0].y)) }
        for q in c.mustNot where r.contains(CGPoint(x: q[1] * W, y: q[2] * H)) {
            problems.append(String(format: "不该盖住 (%.0f,%.0f)", q[1] * W, q[2] * H))
        }
        if !problems.isEmpty { failed += 1 }
        print((problems.isEmpty ? "  ✓ " : "  ✗ ") + c.name + String(format: "  截 (%.0f,%.0f) %.0f×%.0f", r.minX, r.minY, r.width, r.height)
              + (problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")))
    }
    // 5. Run the real tracker drawing circles (screen 1920×1080pt, treated as screen-video pixels): circles often need most of a turn before the laser lights, and the part drawn before lighting must be in the crop and drawn too
    //    (review: cropping only after lighting, r300 at one and a half turns missed 108px horizontally and 231px vertically, leaving half a circle in the image)
    for (r, rps) in [(120.0, 1.2), (180.0, 1.0), (250.0, 0.8), (300.0, 0.7)] {
        for turns in [1.0, 1.5] {
            let secs = 0.3 + turns / rps
            let tr = PointingTracker()
            tr.sensitivity = 0.5
            var got: [PointingTracker.Gesture] = []
            tr.onPoint = { got.append($0) }
            var t = 0.0
            while t <= secs + 0.8 {
                let a = min(max(0, t - 0.3) * rps, turns) * 2 * .pi
                tr.step(CGPoint(x: 960 + r * cos(a), y: 540 + r * sin(a)), t: t)
                t += 1.0 / 120
            }
            tr.reset(final: true)
            let name = String(format: "画圈 r%.0f %.1f 圈/秒 %.1f 圈", r, rps, turns)
            guard let g = got.first else { print("  · " + name + "  没亮（只报数）"); continue }
            var ev = InputEvent(kind: .point, t: g.start, x: g.at.x / W, y: g.at.y / H)
            ev.endT = g.end
            ev.path = g.path.map { [$0[0], $0[1] / W, $0[2] / H] }
            let c = PostProcessor.cropRect(for: ev, width: Int(W), height: Int(H))
            // Every point actually drawn on the circle (up to the moment of the screenshot) must be covered
            let drawnTo = min(turns, max(0, g.end - 0.3) * rps) * 2 * .pi
            let pts = stride(from: 0.0, through: drawnTo, by: 0.05).map { CGPoint(x: 960 + r * cos($0), y: 540 + r * sin($0)) }
            let miss = pts.filter { !c.contains($0) }
            let drawn = PostProcessor.laserPath(ev, W: W, H: H)
            var problems: [String] = []
            if !miss.isEmpty { problems.append("\(miss.count) 个圈上的点没截进来") }
            if drawn.count < 6 { problems.append("图上的轨迹只有 \(drawn.count) 个点") }
            if !problems.isEmpty { failed += 1 }
            print((problems.isEmpty ? "  ✓ " : "  ✗ ") + name + String(format: "  亮起 %.2f 秒（开始画 0.30）  截 (%.0f,%.0f) %.0f×%.0f  画 %d 个点",
                                                                            g.start, c.minX, c.minY, c.width, c.height, drawn.count)
                  + (problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")))
        }
    }
    // 6. The point was cut off before lighting (path ends before lighting): the image must still show the path (the user saw the laser)
    var cut = InputEvent(kind: .point, t: 1.5, x: 0.5, y: 0.5)
    cut.endT = 1.5
    cut.path = (0...20).map { i in let t = 0.4 + 0.05 * Double(i); return n(t, 960 + 30 * sin(2 * .pi * 3 * t), 540) }
    let cutDrawn = PostProcessor.laserPath(cut, W: W, H: H)
    if cutDrawn.count < 6 { failed += 1 }
    print((cutDrawn.count >= 6 ? "  ✓ " : "  ✗ ") + "轨迹在亮起之前就结束了：图上照样画出 \(cutDrawn.count) 个点")
    return failed
}

/// Real user trajectories (the times a fling was recorded as a point): [(seconds, x, y)], global coordinates in points. Add them here once we have them; lit is the expectation, runEnd when the fling ends
func approachReplayCases() -> [(name: String, keys: [(Double, Double, Double)], lit: Bool, runEnd: Double)] {
    var out: [(name: String, keys: [(Double, Double, Double)], lit: Bool, runEnd: Double)] = []
    // ndt3 (recorded on this Mac 2026-11-26, the path of the recorded point event, screen-video pixels ÷ 1.27 ≈ points): a horizontal fling of about 500pt, overshooting 45pt, pulling back 22pt and stopping.
    // At recording time (0.6.1) it was recorded as a point; since 262d2ee the hand has already stopped by the time the threshold is reached, so no laser, no point; with "fling in" recognition it doesn't even reach the threshold
    let ndt3: [(Double, Double, Double)] = [
        (0.138, 424, 572), (0.238, 433, 574), (0.337, 594, 609), (0.438, 732, 617), (0.541, 809, 618), (0.638, 900, 618),
        (0.708, 935, 618), (0.761, 944, 620), (0.825, 956, 628), (0.875, 972, 642), (0.925, 977, 647), (0.977, 980, 650),
        (1.042, 980, 650), (1.099, 977, 648), (1.158, 963, 641), (1.208, 959, 639), (1.277, 957, 636), (1.342, 957, 635),
        (1.394, 957, 635), (1.458, 957, 635), (1.525, 957, 635), (1.577, 957, 633), (1.627, 955, 630), (1.694, 952, 625), (1.760, 951, 624),
    ]
    out.append(("ndt3 横甩 500pt 冲过头拉回（录制）", ndt3, false, 0.98))
    return out
}

/// Debug: rerun wiggle detection on all recordings on this Mac (~/.sayhere/*/.raw-events.json, read-only) along their recorded cursor paths, once with and once without "fling in" recognition,
/// listing the points recorded at recording time, how many each verdict recorded, and the ones recorded only without "fling in" recognition (how far and how fast it moved before the fling).
/// Paths as in --pointing-replay: the cursor position every 0.1 seconds plus a point every 0.05 seconds for points and drags, linearly interpolated at 120 Hz
/// Recordings sent by interviewed users (a session dir, or a folder holding several) can be run the same way: give the path as the second argument
///   SayHere --pointing-corpus [sensitivity, default 0.5] [directory, default ~/.sayhere]
func pointingCorpus(sens: Double, root given: String? = nil) {
    let root = given.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sayhere")
    let single = FileManager.default.fileExists(atPath: root.appendingPathComponent(".raw-events.json").path)
    let dirs = single ? [root] : ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
    var recorded = 0, oldTotal = 0, newTotal = 0, sessions = 0, withPoints = 0
    var gone: [String] = [], added: [String] = [], shapes: [String] = []
    for dir in dirs {
        guard let events = try? JSONDecoder().decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json"))) else { continue }
        sessions += 1
        let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(".meta.json")))) as? [String: Any] ?? [:]
        let name = meta["displayName"] as? String
        let video = CGSize(width: meta["videoWidth"] as? Double ?? 1920, height: meta["videoHeight"] as? Double ?? 1080)
        let size = NSScreen.screens.first { $0.localizedName == name }?.frame.size ?? video
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
        var keys: [(t: Double, p: CGPoint)] = []
        var resets: [(range: ClosedRange<Double>, press: Bool)] = []
        for e in events {
            switch e.kind {
            case .move: keys.append((e.t, pt(e.x, e.y)))
            case .point, .drag:
                for q in e.path ?? [] where q.count >= 3 { keys.append((q[0], pt(q[1], q[2]))) }
                if e.kind == .drag { resets.append((e.t...max(e.t, e.endT ?? e.t), true)) }
            case .click: resets.append((e.t...e.t, true)); keys.append((e.t, pt(e.x, e.y)))
            case .scroll: resets.append((e.t...max(e.t, e.endT ?? e.t), false)); keys.append((e.t, pt(e.x, e.y)))
            default: break
            }
        }
        keys.sort { $0.t < $1.t }
        guard let first = keys.first else { continue }
        let points = events.filter { $0.kind == .point }
        recorded += points.count
        if !points.isEmpty { withPoints += 1 }
        let duration = (events.map { $0.endT ?? $0.t }.max() ?? 0) + 1
        func run(_ guarded: Bool) -> [(s: Double, e: Double, c: CGPoint)] {
            PointingTracker.approachGuard = guarded
            defer { PointingTracker.approachGuard = true }
            let tr = PointingTracker()
            tr.sensitivity = sens
            var got: [(s: Double, e: Double, c: CGPoint)] = []
            tr.onGesture = { s, e, c, _ in got.append((s, e, c)) }
            tr.onPoint = { g in if guarded, let sh = g.shape { shapes.append(String(format: "%@ 重跑 %.2f 认成了 %@", dir.lastPathComponent, g.start, sh.rawValue)) } }
            var k = 0, t = first.t
            while t <= duration {
                while k + 1 < keys.count, keys[k + 1].t <= t { k += 1 }
                let a = keys[k], b = keys[min(k + 1, keys.count - 1)]
                let f = b.t > a.t ? max(0, min(1, (t - a.t) / (b.t - a.t))) : 0
                let p = CGPoint(x: a.p.x + (b.p.x - a.p.x) * f, y: a.p.y + (b.p.y - a.p.y) * f)
                if let r = resets.first(where: { $0.range.lowerBound - 1e-9 <= t && t <= $0.range.upperBound + 1.0 / 120 }) { tr.reset(final: r.press) }
                tr.step(p, t: t)
                t += 1.0 / 120
            }
            tr.reset(final: true)
            return got
        }
        let old = run(false), new = run(true)
        // Whether the paths of the points recorded at recording time are recognized as shapes (all wiggles and circles; none should be)
        for e in points {
            let pts = (e.path ?? []).filter { $0.count >= 3 }.map { pt($0[1], $0[2]) }
            if let m = GestureShape.classify(pts) { shapes.append(String(format: "%@ %.2f 认成了 %@", dir.lastPathComponent, e.t, m.shape.rawValue)) }
        }
        oldTotal += old.count; newTotal += new.count
        /// The longest "fling" in the 1.5 seconds before this point lit (how far it moved in a straight line within 0.5 seconds)
        func runBefore(_ s: Double) -> String {
            var best: CGFloat = 0, bestEnd = 0.0
            let w = keys.filter { $0.t >= s - 1.5 && $0.t <= s + 0.1 }
            for i in w.indices {
                var len: CGFloat = 0
                for j in (i + 1)..<max(i + 1, w.count) {
                    if w[j].t - w[i].t > 0.5 { break }
                    len += hypot(w[j].p.x - w[j - 1].p.x, w[j].p.y - w[j - 1].p.y)
                    let net = hypot(w[j].p.x - w[i].p.x, w[j].p.y - w[i].p.y)
                    if net >= 0.9 * len, net > best { best = net; bestEnd = w[j].t }
                }
            }
            return best > 0 ? String(format: "之前甩了 %.0fpt（%.2f 秒前停下）", best, s - bestEnd) : "之前没甩"
        }
        func overlaps(_ a: (s: Double, e: Double, c: CGPoint), _ list: [(s: Double, e: Double, c: CGPoint)]) -> Bool {
            list.contains { $0.s <= a.e + 0.2 && a.s <= $0.e + 0.2 }
        }
        for g in old where !overlaps(g, new) {
            gone.append(String(format: "%@ %.2f-%.2f (%.0f,%.0f) %@", dir.lastPathComponent, g.s, g.e, g.c.x, g.c.y, runBefore(g.s)))
        }
        for g in new where !overlaps(g, old) {
            added.append(String(format: "%@ %.2f-%.2f (%.0f,%.0f)", dir.lastPathComponent, g.s, g.e, g.c.x, g.c.y))
        }
        if !points.isEmpty || !old.isEmpty || !new.isEmpty {
            print(String(format: "%@  录制时 %d 次  重跑：不认甩过来 %d 次，认 %d 次", dir.lastPathComponent, points.count, old.count, new.count))
        }
    }
    print(String(format: "\n%d 段录制（%d 段录到过指向），录制时记了 %d 次；按灵敏度 %.2f 重跑：不认“甩过来” %d 次，认 %d 次", sessions, withPoints, recorded, sens, oldTotal, newTotal))
    print("只在不认“甩过来”时记的（\(gone.count)）：")
    gone.forEach { print("  " + $0) }
    print("只在认“甩过来”时记的（\(added.count)）：")
    added.forEach { print("  " + $0) }
    print("认成了勾、叉、箭头的（录制时记的和重跑记的；\(shapes.count)）：")
    shapes.forEach { print("  " + $0) }
}

/// [(seconds, x, y)] linearly interpolated over time
func replayKeys(_ k: [(Double, Double, Double)]) -> (Double) -> CGPoint {
    { t in
        guard let i = k.firstIndex(where: { $0.0 >= t }) else { return CGPoint(x: k.last!.1, y: k.last!.2) }
        if i == 0 { return CGPoint(x: k[0].1, y: k[0].2) }
        let a = k[i - 1], b = k[i], f = (t - a.0) / (b.0 - a.0)
        return CGPoint(x: a.1 + (b.1 - a.1) * f, y: a.2 + (b.2 - a.2) * f)
    }
}

/// Self-check: Settings → the hold-to-record decision among the three ways of recording pointing (PointerMode): holding alone for 0.2 seconds starts it, combos don't count,
/// pressing it together with the talk key still counts, clashing with the talk key needs a warning; clicks are recorded only while held; the point recorded on release (center, shape, arrow tip). Uses only made-up key events, never the real keyboard
///   SayHere --pointer-mode-check
func pointerModeCheck() -> Bool {
    var failed = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failed += 1 }
        print((ok ? "  ✓ " : "  ✗ ") + name + (detail.isEmpty ? "" : "  " + detail))
    }
    let ctrl = NSEvent.ModifierFlags.control.rawValue | 0x01
    let shift = NSEvent.ModifierFlags.shift.rawValue | 0x02
    let fnFlag = NSEvent.ModifierFlags.function.rawValue
    let opt = NSEvent.ModifierFlags.option.rawValue
    let cmd = NSEvent.ModifierFlags.command.rawValue
    /// A series of key events: ("f", modifier bits, time) / ("k", 0, time) a regular key / a tick every 0.01 seconds. Returns the (start, end, cancelled) times
    func run(_ key: PointerHoldKey, talk: Shortcut = .fn, _ evs: [(String, UInt, Double)], until: Double = 1.5,
             physical: ((Double) -> UInt)? = nil) -> (starts: [Double], ends: [Double], cancels: [Double]) {
        let h = HoldKeyDetector(key: key, talk: talk)
        var now = 0.0
        h.physicalFlags = physical.map { f in { f(now) } }   // Don't check against the real keyboard normally (made-up key events)
        var r: (starts: [Double], ends: [Double], cancels: [Double]) = ([], [], [])
        h.onStart = { r.starts.append($0) }; h.onEnd = { r.ends.append($0) }; h.onCancel = { r.cancels.append($0) }
        var i = 0, t = 0.0
        while t <= until + 1e-9 {
            while i < evs.count, evs[i].2 <= t + 1e-9 {
                if evs[i].0 == "f" { h.flagsChanged(raw: evs[i].1, t: evs[i].2) } else { h.keyDown(keyCode: UInt16(evs[i].1), t: evs[i].2) }
                i += 1
            }
            now = t
            h.tick(t: t)
            t += 0.01
        }
        return r
    }
    func near(_ a: [Double], _ b: [Double]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.015 } }
    print("按住键时才记：认“单独按住了那个键”")
    var r = run(.control, [("f", ctrl, 0), ("f", 0, 0.6)])
    check("单独按住 ⌃ 0.6 秒：0.2 秒时开始、松手结束", near(r.starts, [0.2]) && near(r.ends, [0.6]) && r.cancels.isEmpty, "\(r)")
    r = run(.control, [("f", ctrl, 0), ("k", 0, 0.05), ("f", 0, 0.4)])
    check("⌃C（0.2 秒内按了别的键）：不开始", r.starts.isEmpty && r.ends.isEmpty, "\(r)")
    r = run(.control, [("f", ctrl, 0), ("f", ctrl | shift, 0.1), ("f", 0, 0.5)])
    check("⌃⇧ 一起按：不开始", r.starts.isEmpty, "\(r)")
    r = run(.control, [("f", ctrl, 0), ("f", 0, 0.15)])
    check("按了不到 0.2 秒就松开：不开始", r.starts.isEmpty, "\(r)")
    r = run(.control, [("f", ctrl, 0), ("k", 0, 0.5), ("f", 0, 0.8)])
    check("按住开始后又按了别的键（变成组合键）：作废，不记", near(r.starts, [0.2]) && r.ends.isEmpty && near(r.cancels, [0.5]), "\(r)")
    r = run(.control, [("f", fnFlag, 0), ("f", fnFlag | ctrl, 0.3), ("f", fnFlag, 0.9)])
    check("按住 fn 说话的同时按住 ⌃：照样算", near(r.starts, [0.5]) && near(r.ends, [0.9]), "\(r)")
    let talkROpt = Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, side: 61)
    r = run(.control, talk: talkROpt, [("f", opt | 0x40, 0), ("f", opt | 0x40 | ctrl, 0.3), ("f", opt | 0x40, 0.9)])
    check("说话键是右 ⌥、按住它的同时按住 ⌃：照样算", near(r.starts, [0.5]) && near(r.ends, [0.9]), "\(r)")
    r = run(.control, talk: talkROpt, [("f", NSEvent.ModifierFlags.control.rawValue | 0x2000, 0), ("f", 0, 0.5)])
    check("右 ⌃ 也算 ⌃", near(r.starts, [0.2]) && near(r.ends, [0.5]), "\(r)")
    r = run(.rightOption, [("f", opt | 0x20, 0), ("f", 0, 0.6)])
    check("选了右 ⌥：按左 ⌥ 不算", r.starts.isEmpty, "\(r)")
    r = run(.rightOption, [("f", opt | 0x40, 0), ("f", 0, 0.6)])
    check("选了右 ⌥：按右 ⌥ 算", near(r.starts, [0.2]) && near(r.ends, [0.6]), "\(r)")
    r = run(.rightOption, [("f", opt | 0x40 | 0x20, 0), ("f", 0, 0.6)])
    check("选了右 ⌥：左右 ⌥ 一起按不算", r.starts.isEmpty, "\(r)")
    r = run(.rightCommand, [("f", cmd | 0x10, 0), ("k", 0, 0.1), ("f", 0, 0.6)])
    check("选了右 ⌘：右 ⌘C 不算", r.starts.isEmpty, "\(r)")
    r = run(.control, [("f", ctrl, 0), ("f", 0, 0.5), ("f", ctrl, 0.7), ("f", 0, 1.2)])
    check("按两次：记两次", near(r.starts, [0.2, 0.9]) && near(r.ends, [0.5, 1.2]), "\(r)")
    r = run(.option, [("f", opt | 0x20, 0), ("f", 0, 0.6), ("f", opt | 0x40, 0.8), ("f", 0, 1.3)])
    check("默认的 ⌥：左 ⌥、右 ⌥ 都算", near(r.starts, [0.2, 1.0]) && near(r.ends, [0.6, 1.3]), "\(r)")
    r = run(.option, [("f", opt | 0x20, 0), ("k", 8, 0.1), ("f", 0, 0.6)])
    check("⌥C 不算", r.starts.isEmpty, "\(r)")
    let optSpace = Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, keyCode: 49)
    r = run(.control, talk: optSpace, [("f", opt | 0x20, 0), ("k", 49, 0.02), ("f", opt | 0x20 | ctrl, 0.3), ("k", 49, 0.4), ("f", opt | 0x20, 0.9)])
    check("说话键 ⌥Space、按住说话的同时按住 ⌃：照样算（Space 的自动重复也不算别的键）", near(r.starts, [0.5]) && near(r.ends, [0.9]), "\(r)")
    r = run(.control, [("f", ctrl, 0)], until: 1.2, physical: { t in t < 0.7 ? ctrl : 0 })
    check("松手的事件丢了：按真键盘的状态当松手（激光笔不会一直亮）", near(r.starts, [0.2]) && near(r.ends, [0.7]), "\(r)")
    r = run(.control, [("f", ctrl, 0), ("f", 0, 0.6)], physical: { t in t < 0.6 ? ctrl : 0 })
    check("核对真键盘时按住照常", near(r.starts, [0.2]) && near(r.ends, [0.6]), "\(r)")

    print("默认键：⌥；说话键用着 ⌥ 时右 ⌘")
    check("说话键 fn：默认 ⌥", PointerHoldKey.defaultKey(talk: .fn) == .option)
    check("说话键右 ⌥：默认右 ⌘", PointerHoldKey.defaultKey(talk: Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, side: 61)) == .rightCommand)
    check("说话键 ⌥Space：默认右 ⌘", PointerHoldKey.defaultKey(talk: optSpace) == .rightCommand)
    print("按住时点击会变成什么：每个键都有一句提示")
    for k in PointerHoldKey.allCases {
        let h = k.clickHint
        check("\(k.rawValue) 的提示", !h.hasPrefix("ptrmode.") && (k == .control || h.contains(k.display)), h)
    }
    print("和说话快捷键撞没撞")
    check("说话键 fn：⌃ 不撞", !PointerHoldKey.control.conflicts(with: .fn))
    check("说话键右 ⌃：⌃ 撞了", PointerHoldKey.control.conflicts(with: Shortcut(modifiers: NSEvent.ModifierFlags.control.rawValue, side: 62)))
    check("说话键左 ⌥：右 ⌥ 不撞", !PointerHoldKey.rightOption.conflicts(with: Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, side: 58)))
    check("说话键 ⌃⌥：⌃、右 ⌥ 都撞", PointerHoldKey.control.conflicts(with: Shortcut(modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue))
          && PointerHoldKey.rightOption.conflicts(with: Shortcut(modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)))
    check("说话键 ⌥Space：⌥ 撞了（按住说话时会被当成在指），⌃ 不撞", PointerHoldKey.option.conflicts(with: optSpace) && !PointerHoldKey.control.conflicts(with: optSpace))

    print("点击、划选记不记")
    check("自动、关：照记", InputTracker.recordsPress(mode: .auto, holding: false) && InputTracker.recordsPress(mode: .off, holding: false))
    check("按住键时才记：没按住不记、按住记", !InputTracker.recordsPress(mode: .hold, holding: false) && InputTracker.recordsPress(mode: .hold, holding: true))

    print("松手记成的指向")
    func polyline(_ v: [(Double, Double)], from t0: Double, seconds: Double) -> [(t: Double, p: CGPoint)] {
        var out: [(t: Double, p: CGPoint)] = []
        var lens: [Double] = [0]
        for (a, b) in zip(v, v.dropFirst()) { lens.append(lens.last! + hypot(b.0 - a.0, b.1 - a.1)) }
        var t = 0.0
        while t <= seconds + 1e-9 {
            let d = lens.last! * t / seconds
            let i = max(1, lens.firstIndex { $0 >= d } ?? lens.count - 1)
            let f = lens[i] > lens[i - 1] ? (d - lens[i - 1]) / (lens[i] - lens[i - 1]) : 0
            out.append((t0 + t, CGPoint(x: 800 + v[i - 1].0 + (v[i].0 - v[i - 1].0) * f, y: 500 + v[i - 1].1 + (v[i].1 - v[i - 1].1) * f)))
            t += 1.0 / 120
        }
        return out
    }
    let tick = polyline([(0, 0), (25, 30), (85, -50)], from: 1, seconds: 0.45)
    let g1 = HoldPointer.gesture(tick, start: 1, end: 1.45)
    check("按住画了个勾：记成勾", g1?.shape == .check && g1?.start == 1 && g1?.end == 1.45, "\(String(describing: g1?.shape))")
    let arrow = polyline([(0, 0), (220, 0), (190, -30), (220, 0), (190, 30)], from: 2, seconds: 0.7)
    let g2 = HoldPointer.gesture(arrow, start: 2, end: 2.7)
    check("按住画了个箭头：记成箭头，位置是箭尖", g2?.shape == .arrow && g2.map { hypot($0.at.x - 1020, $0.at.y - 500) < 15 } == true,
          g2.map { String(format: "(%.0f,%.0f)", $0.at.x, $0.at.y) } ?? "nil")
    let still = (0..<60).map { (t: 3 + Double($0) / 120, p: CGPoint(x: 640, y: 360)) }
    let g3 = HoldPointer.gesture(still, start: 3, end: 3.5)
    check("按住不动：记在光标那里，没有形状", g3?.shape == nil && g3.map { $0.at == CGPoint(x: 640, y: 360) } == true)
    let circle = (0..<120).map { i -> (t: Double, p: CGPoint) in
        let a = Double(i) / 120 * 2 * .pi
        return (4 + Double(i) / 120, CGPoint(x: 900 + 60 * cos(a), y: 400 + 60 * sin(a)))
    }
    let g4 = HoldPointer.gesture(circle, start: 4, end: 5)
    check("按住画了个圈：中心在圈里，没有形状", g4?.shape == nil && g4.map { hypot($0.center.x - 900, $0.center.y - 400) < 10 } == true)
    print(failed == 0 ? "全部通过" : "\(failed) 项不对")
    return failed == 0
}

if args.count >= 2, args[1] == "--pointer-mode-check" {
    exit(pointerModeCheck() ? 0 : 1)
}

/// Self-check: multiple screens (MultiScreen.swift): other screens' screenshot sizes, names of screens with the same name, screenshot file names,
/// actions on different screens don't count as "nearby", events.jsonl coordinates converted for that screen (the screen field still included), the result line has no screen name (old lines with a screen name are still recognized), cropping and marking with the separately taken shot after a recording,
/// no frames taken from the screen video for other screens while recording. Takes no real screenshots (no Screen Recording permission needed)
///   SayHere --multi-screen-check
func multiScreenCheck() -> Bool {
    var failed = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failed += 1 }
        print((ok ? "  ✓ " : "  ✗ ") + name + (detail.isEmpty ? "" : "  " + detail))
    }
    print("截图尺寸、名字")
    let a = OtherScreen.pixelSize(for: CGRect(x: 1512, y: 0, width: 2560, height: 1440), scale: 2)
    check("2560×1440pt 视网膜屏：长边限 1920", a == CGSize(width: 1920, height: 1080), "\(a)")
    let b = OtherScreen.pixelSize(for: CGRect(x: -1920, y: 0, width: 1920, height: 1200), scale: 1)
    check("1920×1200pt 普通屏：原样", b == CGSize(width: 1920, height: 1200), "\(b)")
    let c = OtherScreen.pixelSize(for: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
    check("1512×982pt：按比例、偶数", c.width == 1920 && Int(c.height) % 2 == 0 && abs(c.height - 1247) <= 1, "\(c)")
    let named = OtherScreen.uniqueNames([
        OtherScreen(id: 3, bounds: CGRect(x: 3000, y: 0, width: 1920, height: 1080), name: "DELL U2720Q", pixelSize: b),
        OtherScreen(id: 2, bounds: CGRect(x: 1080, y: 0, width: 1920, height: 1080), name: "DELL U2720Q", pixelSize: b),
        OtherScreen(id: 4, bounds: CGRect(x: -1000, y: 0, width: 1000, height: 800), name: "LG", pixelSize: b),
    ])
    check("两块同名的屏幕：从左到右加编号", named.map(\.name) == ["LG", "DELL U2720Q 1", "DELL U2720Q 2"] && named[1].id == 2, "\(named.map(\.name))")
    var click = InputEvent(kind: .click, t: 1.2345, x: 0.5, y: 0.5, button: "left", clickCount: 1)
    click.screen = "LG"; click.screenSize = [1000, 800]
    var drag = InputEvent(kind: .drag, t: 2.0, x: 0.1, y: 0.1); drag.screen = "LG"
    var point = InputEvent(kind: .point, t: 3.5, x: 0.2, y: 0.2); point.screen = "LG"
    check("截图文件名：点击用按下那一刻", ScreenShots.name(click) == "press-1235" && ScreenShots.name(kind: "press", t: 1.2345) == "press-1235")
    check("截图文件名：划选、指向", ScreenShots.name(drag) == "drag-2000" && ScreenShots.name(point) == "point-3500")

    print("列不列、坐标")
    var pt = InputEvent(kind: .point, t: 1, x: 0.5, y: 0.5); pt.endT = 2
    var near = InputEvent(kind: .click, t: 2.3, x: 0.5, y: 0.5, button: "left", clickCount: 1)
    let same = PostProcessor.importantEvents([pt, near], W: 1920, H: 1080).map { [pt, near][$0].kind.rawValue }
    near.screen = "LG"
    let apart = PostProcessor.importantEvents([pt, near], W: 1920, H: 1080).map { [pt, near][$0].kind.rawValue }
    check("指完在同一块屏幕的同一处点击：只列点击（原来的规则）", same == ["click"], "\(same)")
    check("另一块屏幕上同样的相对位置点击：两个都列", apart == ["point", "click"], "\(apart)")
    var px = click
    px.path = [[1.0, 0.25, 0.5]]
    let conv = PostProcessor.pixelEvent(px, W: 1920, H: 1080)
    check("events.jsonl：别的屏幕上的坐标按那块屏幕的截图换算", conv.x == 500 && conv.y == 400 && conv.path?.first?[1] == 250 && conv.path?.first?[2] == 400,
          "(\(conv.x), \(conv.y))")
    let mainConv = PostProcessor.pixelEvent(InputEvent(kind: .click, t: 1, x: 0.5, y: 0.5), W: 1920, H: 1080)
    check("录屏那块屏幕上的照旧按视频换算", mainConv.x == 960 && mainConv.y == 540)
    check("events.jsonl 里照旧带 screen、screenSize（只是不写进操作行）", conv.screen == "LG" && conv.screenSize == [1000, 800],
          "\(String(describing: conv.screen)) \(String(describing: conv.screenSize))")

    print("结果那一行不写屏幕名（截图已经说明了是哪块屏幕）；录完用单独截的图")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("sayhere-multiscreen-check-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir.appendingPathComponent(ScreenShots.folder), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    // A 1000×800 "other screen" shot: a dark patch in the top-left corner, white elsewhere
    let ctx = CGContext(data: nil, width: 1000, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 800))
    ctx.setFillColor(CGColor(gray: 0.1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 600, width: 200, height: 200))
    PostProcessor.writeJPEG(ctx.makeImage()!, to: ScreenShots.url(in: dir, ScreenShots.name(click)))
    var ev = click
    ev.app = "Safari"
    let frame = KeyFrame(eventIndex: 0, file: dir.appendingPathComponent("1.jpg"))
    let md = SessionWriter.markdown(dir: dir, events: [ev], keep: [0], frames: [0: frame],
                                    transcript: TranscriptOutput(language: nil, model: "local", prompt: nil, segments: []), transcriptError: nil)
    let firstLine = md.components(separatedBy: "\n").first ?? ""
    check("结果那一行不写屏幕名", !md.contains("LG") && firstLine.contains("Safari") && firstLine.contains("1.jpg"), firstLine)
    let mdMain = SessionWriter.markdown(dir: dir, events: [InputEvent(kind: .click, t: 1.2345, x: 0.5, y: 0.5, button: "left", clickCount: 1)], keep: [0],
                                        frames: [0: frame], transcript: TranscriptOutput(language: nil, model: "local", prompt: nil, segments: []), transcriptError: nil)
    check("别的屏幕上的和录屏那块上的写法一样（只差应用名）", (mdMain.components(separatedBy: "\n").first ?? "") == firstLine.replacingOccurrences(of: ", Safari", with: ""),
          mdMain.components(separatedBy: "\n").first ?? "")
    // 0.7.2 lines with a screen name ("(00:01, Safari, 屏幕「LG」, 截图：`…/1.jpg`)"): paste, the result card and "Help improve Say Here" still recognize them; the screen name stays in the human-readable text, "截图" (screenshot) is dropped
    let shotWord = L.t("act.shot", "").trimmingCharacters(in: .whitespaces)
    for old in ["屏幕「LG」", "screen “LG”"] {
        let screenLine = firstLine.replacingOccurrences(of: ", Safari, ", with: ", Safari, " + old + ", ")
        let parsedLine = Clipboard.parse(screenLine).first?.first
        check("旧版带屏幕名的行：解析得出截图、屏幕名留着、“截图”去掉，“帮助改进”认得出",
              screenLine.contains(old) && parsedLine?.image?.lastPathComponent == "1.jpg" && parsedLine?.text.contains(old) == true
              && parsedLine?.text.contains(shotWord) == false && Contribute.actionKey(screenLine).shot == 1, parsedLine?.text ?? "nil")
    }
    let asset = AVURLAsset(url: dir.appendingPathComponent("rec.mp4"))   // Doesn't exist: points on other screens shouldn't take frames from the video
    let gen = AVAssetImageGenerator(asset: asset)
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var got: (PostProcessor.Shot?, PostProcessor.Shot?) = (nil, nil)
    Task {
        got.0 = await PostProcessor.shot(0, event: ev, dir: dir, gen: gen, duration: 10, W: 1920, H: 1080, live: nil)
        var missing = ev; missing.t = 9.9
        got.1 = await PostProcessor.shot(1, event: missing, dir: dir, gen: gen, duration: 10, W: 1920, H: 1080, live: nil)
        sem.signal()
    }
    sem.wait()
    func size(_ u: URL?) -> CGSize? {
        guard let u, let src = CGImageSourceCreateWithURL(u as CFURL, nil), let i = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return CGSize(width: i.width, height: i.height)
    }
    let full = size(got.0?.full), crop = size(got.0?.crop)
    check("用单独截的那张：整屏图是那块屏幕的尺寸", full == CGSize(width: 1000, height: 800), "\(String(describing: full))")
    check("局部图按那张图裁（宽高约 1/3）", crop.map { abs($0.width - 333) <= 2 && abs($0.height - 267) <= 2 } == true, "\(String(describing: crop))")
    check("没截到的：没有截图（不去录屏里取）", got.1 == nil)

    print("录制时不从录屏里给别的屏幕取画面")
    let live = LiveShots()
    var grabs = 0
    live.poll(events: [ev], now: 1.3) { grabs += 1; return ctx.makeImage() }
    var mainEv = ev; mainEv.screen = nil; mainEv.screenSize = nil; mainEv.kind = .point; mainEv.endT = 1.25
    live.poll(events: [mainEv], now: 1.3) { grabs += 1; return ctx.makeImage() }
    check("别的屏幕上的点击不取、录屏那块的照取", grabs == 1, "取了 \(grabs) 次")
    let fake = OtherScreen(id: 999_999, bounds: CGRect(x: 5000, y: 0, width: 1000, height: 800), name: "X", pixelSize: CGSize(width: 1000, height: 800))
    let spares: [(t: Double, name: String)] = [(1.0, "lit-1000"), (1.2, "lit-1200")]
    check("指完用结束之前最近的那张备用图", ScreenShots.pickSpare(spares, end: 1.1) == "lit-1000" && ScreenShots.pickSpare(spares, end: 1.3) == "lit-1200")
    check("结束之前没有备用图：外面补截", ScreenShots.pickSpare(spares, end: 0.5) == nil)
    var many = (0..<15).map { (t: 10 + 0.2 * Double($0), name: "lit-\($0)") }
    let gone = ScreenShots.evict(&many)
    check("备用图最多留最近 \(ScreenShots.maxSpares) 张：最早的那几张删掉", many.count == ScreenShots.maxSpares && gone == ["lit-0", "lit-1", "lit-2", "lit-3", "lit-4"]
          && many.first?.name == "lit-5")
    // Backup shot for a failed capture (this "screen" doesn't exist, can't be captured): the point no longer waits for it; captured separately outside
    let failing = ScreenShots(dir: dir, screens: [])
    failing.captureLit(screen: fake, t: 20)
    let sem3 = DispatchSemaphore(value: 0)
    Task { try? await Task.sleep(nanoseconds: 300_000_000); sem3.signal() }
    sem3.wait()
    check("备用图截失败了：指向补截", !failing.adoptLit("point-20000", screen: fake, end: 20.1))
    let spare = ScreenShots.url(in: dir, "lit-123")
    try? Data([0xFF]).write(to: spare)
    try? Data([0xFF]).write(to: ScreenShots.url(in: dir, "point-123"))
    ScreenShots(dir: dir, screens: []).cancel()
    check("取消录制：备用图删掉，别的不动", !fm.fileExists(atPath: spare.path) && fm.fileExists(atPath: ScreenShots.url(in: dir, "point-123").path))
    let shots = ScreenShots(dir: dir, screens: [])
    let t0 = Date()
    let sem2 = DispatchSemaphore(value: 0)
    Task { await shots.finish(timeout: 3); sem2.signal() }
    sem2.wait()
    check("没有在截的：结束时不等", Date().timeIntervalSince(t0) < 0.5)
    print(failed == 0 ? "全部通过" : "\(failed) 项不对")
    return failed == 0
}

if args.count >= 2, args[1] == "--multi-screen-check" {
    exit(multiScreenCheck() ? 0 : 1)
}

// Debug: rerun all recordings on this Mac along their recorded cursor paths, comparing with and without "fling in" recognition (read-only)
//   SayHere --pointing-corpus [sensitivity] [directory]
if args.count >= 2, args[1] == "--pointing-corpus" {
    pointingCorpus(sens: args.count >= 3 ? Double(args[2]) ?? 0.5 : 0.5, root: args.count >= 4 ? args[3] : nil)
    exit(0)
}
// Debug: list each overshoot-and-correction combination and which ones lit (--pointing-sim only reports counts)
//   SayHere --pointing-fling-grid
if args.count >= 2, args[1] == "--pointing-fling-grid" {
    exit(Int32(flingGrid(verbose: true, full: true)))
}

// Debug: test wiggle detection with synthetic mouse paths (one run per slider position)
//   SayHere --pointing-sim
if args.count >= 2, args[1] == "--pointing-sim" {
    let o = CGPoint(x: 800, y: 500)
    // One statement per case: written as one big array literal, the Xcode 16 compiler can't infer it ("unable to type-check this expression in reasonable time")
    var cases: [(String, Double, (Double) -> CGPoint)] = []
    func add(_ name: String, _ seconds: Double, _ f: @escaping (Double) -> CGPoint) { cases.append((name, seconds, f)) }
    add("直线移动 600pt", 0.5, { t in CGPoint(x: o.x + 1200 * t, y: o.y) })
    add("弧线移动", 0.6, { t in let a = t / 0.6 * .pi / 2; return CGPoint(x: o.x + 400 * sin(a), y: o.y + 400 * (1 - cos(a))) })
    add("移过头再拉回", 0.55, { t in CGPoint(x: o.x + (t < 0.4 ? 1000 * t : 400 - 260 * (t - 0.4)), y: o.y) })
    add("手抖 ±3pt", 2, { t in CGPoint(x: o.x + 3 * sin(t * 37), y: o.y + 3 * cos(t * 23)) })
    add("边读边移", 2, { t in CGPoint(x: o.x + 150 * t, y: o.y + 8 * sin(2 * .pi * 2 * t)) })
    add("逐行扫读 300pt/行", 4, { t in let k = t.truncatingRemainder(dividingBy: 1.0); return CGPoint(x: o.x + (k < 0.85 ? 350 * k : 300 * (1 - (k - 0.85) / 0.15)), y: o.y + 24 * floor(t)) })
    add("随手大范围乱移", 4, { t in CGPoint(x: o.x + 180 * sin(t * 1.3) + 90 * sin(t * 2.9), y: o.y + 120 * cos(t * 1.7) + 50 * sin(t * 3.7)) })
    add("单次划线来回 200pt", 1.2, { t in CGPoint(x: o.x + (t < 0.6 ? 333 * t : 200 - 333 * (t - 0.6)), y: o.y) })
    add("轻轻晃 15pt 2Hz", 2, { t in CGPoint(x: o.x + 15 * sin(2 * .pi * 2 * t), y: o.y) })
    add("慢慢来回 60pt 1Hz", 2.5, { t in CGPoint(x: o.x + 60 * sin(2 * .pi * 1 * t), y: o.y) })
    add("在一处随意游走", 3, { t in
        let w: Double = 2 * Double.pi
        let dx: Double = 60 * sin(w * 0.7 * t) + 25 * sin(w * 1.9 * t)
        let dy: Double = 40 * cos(w * 0.9 * t) + 15 * sin(w * 2.3 * t)
        return CGPoint(x: o.x + CGFloat(dx), y: o.y + CGFloat(dy)) })
    add("左右晃 25pt 2.5Hz", 1.5, { t in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * t), y: o.y) })
    add("左右晃 40pt 3Hz", 1.5, { t in CGPoint(x: o.x + 40 * sin(2 * .pi * 3 * t), y: o.y) })
    add("绕圈 r40 1.5圈/秒", 1.5, { t in CGPoint(x: o.x + 40 * cos(2 * .pi * 1.5 * t), y: o.y + 40 * sin(2 * .pi * 1.5 * t)) })
    add("慢慢绕圈 r60 0.8圈/秒", 2.5, { t in CGPoint(x: o.x + 60 * cos(2 * .pi * 0.8 * t), y: o.y + 60 * sin(2 * .pi * 0.8 * t)) })
    // A real recorded vigorous wiggle (the 2026-11-17 22:45 one): range 600×350pt, 200-300pt every 0.1 seconds
    add("用力大幅乱晃 600pt", 4, { t in
        let w: Double = 2 * Double.pi
        let dx: Double = 220 * sin(w * 2.6 * t) + 90 * sin(w * 4.1 * t + 1)
        let dy: Double = 120 * cos(w * 3.1 * t) + 60 * sin(w * 1.7 * t)
        return CGPoint(x: o.x + CGFloat(dx), y: o.y + CGFloat(dy)) })
    add("快速绕大圈 r200 2圈/秒", 2, { t in CGPoint(x: o.x + 200 * cos(2 * .pi * 2 * t), y: o.y + 200 * sin(2 * .pi * 2 * t)) })
    add("大幅左右来回 500pt 2Hz", 2, { t in CGPoint(x: o.x + 250 * sin(2 * .pi * 2 * t), y: o.y + 20 * sin(2 * .pi * 1.3 * t)) })
    // A real recorded one (the 2026-11-17 23:05 one): wide horizontal sweeps back and forth over 560pt, about 0.6 seconds per pass, pausing briefly at each end
    add("大幅慢慢来回扫 560pt", 4, { t in CGPoint(x: o.x + 280 * max(-1, min(1, 1.4 * sin(2 * .pi * 0.8 * t))), y: o.y + 5 * sin(2 * .pi * 3 * t)) })
    add("慢慢画大椭圆 360×120", 4, { t in CGPoint(x: o.x + 180 * cos(2 * .pi * 0.75 * t), y: o.y + 60 * sin(2 * .pi * 0.75 * t)) })
    add("晃 1.5 秒后移去顶栏", 2.2, { t in t < 1.5 ? CGPoint(x: o.x + 60 * sin(2 * .pi * 3 * t), y: o.y)
                                     : CGPoint(x: o.x, y: o.y - 700 * min(1, (t - 1.5) / 0.6)) })
    add("晃 1 秒、停 0.5 秒、再晃", 2.6, { t in t > 1 && t < 1.5 ? CGPoint(x: o.x, y: o.y) : CGPoint(x: o.x + 40 * sin(2 * .pi * 3 * t), y: o.y) })
    /// Pad with spaces by display width (Chinese takes two columns; padding(toLength:) counts characters and also truncates long names)
    func pad(_ s: String, _ width: Int) -> String {
        let w = s.unicodeScalars.reduce(0) { $0 + ($1.value < 0x1100 ? 1 : 2) }
        return s + String(repeating: " ", count: max(1, width - w))
    }
    // Slider values: 0, 1/3 (old default), 0.5 (default), 2/3 (old maximum), 5/6, 1 (maximum)
    let levels = [0, 1.0 / 3, 0.5, 2.0 / 3, 5.0 / 6, 1.0]
    print(pad("滑杆值", 30), levels.map { String(format: "%-16.2f", $0) }.joined())
    for (name, seconds, f) in cases {
        var cols: [String] = []
        for sens in levels {
            let tr = PointingTracker()
            tr.sensitivity = sens
            var onset: Double?, gestures = 0, lastEnd = 0.0
            tr.onGesture = { _, e, _, _ in gestures += 1; lastEnd = e; if onset == nil { onset = tr.lastOnsetT } }
            var peak = 0.0, t = 0.0
            while t <= seconds + 1.5 {
                tr.step(f(min(t, seconds)), t: t)
                peak = max(peak, tr.level)
                t += 1.0 / 120
            }
            cols.append((String(format: "%.2f", peak) + (onset.map { String(format: " ✓%.1fs", $0) } ?? "") + (gestures > 1 ? "×\(gestures)" : "") + (name.contains("顶栏") && gestures > 0 ? String(format: "→%.1f", lastEnd) : ""))
                .padding(toLength: 16, withPad: " ", startingAt: 0))
        }
        print(pad(name, 30) + cols.joined())
    }

    // Resting nearby after pointing: the center and end time must fall on the drawn part, not get dragged toward the resting part
    // h2s7 (2026-11-19): circled a paragraph in Claude (1.69-2.32 seconds), then the cursor rested on the toolbar below, drifting slowly until 3.15 seconds;
    // the center used to be (1400,864), on the "mark as chapter" button, and the screenshot was taken after the button's tooltip appeared. Expected: center ≈ (1417,837), end ≈ 2.3-2.5 seconds
    let h2s7: [(Double, Double, Double)] = [
        (0.32, 1420, 1021), (0.62, 1398, 1027), (1.52, 1398, 1027), (1.62, 1469, 898),
        (1.69, 1499, 787), (1.74, 1460, 774), (1.8, 1381, 802), (1.85, 1361, 824), (1.92, 1374, 844), (1.97, 1431, 864),
        (2.02, 1470, 868), (2.09, 1478, 861), (2.15, 1463, 855), (2.2, 1412, 856), (2.25, 1372, 877), (2.32, 1365, 888),
        (2.39, 1368, 889), (2.44, 1371, 888), (2.49, 1371, 887), (2.55, 1371, 885), (2.62, 1372, 884), (2.67, 1372, 884),
        (2.74, 1373, 883), (2.8, 1377, 883), (2.87, 1384, 883), (2.94, 1388, 883), (3.0, 1390, 883), (3.07, 1396, 883), (3.14, 1396, 883),
    ]
    func replay(_ k: [(Double, Double, Double)]) -> (Double) -> CGPoint {
        { t in
            guard let i = k.firstIndex(where: { $0.0 >= t }) else { return CGPoint(x: k.last!.1, y: k.last!.2) }
            if i == 0 { return CGPoint(x: k[0].1, y: k[0].2) }
            let a = k[i - 1], b = k[i], f = (t - a.0) / (b.0 - a.0)
            return CGPoint(x: a.1 + (b.1 - a.1) * f, y: a.2 + (b.2 - a.2) * f)
        }
    }
    /// Jitter of a hand resting on the mouse: three 2-11 Hz sines summed, at most about ±a pt
    func jitter(_ t: Double, _ a: Double) -> Double {
        let w: Double = 2 * Double.pi
        let s1: Double = 0.5 * sin(w * 2.3 * t)
        let s2: Double = 0.3 * sin(w * 5.1 * t + 1)
        let s3: Double = 0.2 * sin(w * 10.7 * t + 2)
        return a * (s1 + s2 + s3)
    }
    // Cases run only in the checks below (not in the table above, which is ordered by slider value)
    var extra: [(String, Double, (Double) -> CGPoint)] = []
    func addExtra(_ name: String, _ seconds: Double, _ f: @escaping (Double) -> CGPoint) { extra.append((name, seconds, f)) }
    addExtra("h2s7 圈正文后停在按钮上", 3.15, replay(h2s7))
    addExtra("绕圈 r50 1 秒后下移 50pt 慢慢挪", 2.5, { t in
        t < 1 ? CGPoint(x: o.x + 50 * cos(2 * .pi * 2 * t), y: o.y + 50 * sin(2 * .pi * 2 * t))
              : t < 1.1 ? CGPoint(x: o.x + 50, y: o.y + 500 * (t - 1)) : CGPoint(x: o.x + 50 + 40 * (t - 1.1), y: o.y + 50) })
    // Hand resting after the circle, with tremor (three 2-11 Hz sines summed, amplitude 2pt): the tremor covers quite some distance, but back and forth by only a few pt; mustn't count as "still wiggling gently"
    addExtra("h2s7 圈完搁着手抖 2pt", 3.8, { t in
        let p = replay(h2s7)(t)
        return t < 2.32 ? p : CGPoint(x: p.x + CGFloat(jitter(t, 2)), y: p.y + CGFloat(jitter(t + 0.37, 2))) })
    addExtra("绕圈后慢挪 50pt/s 手抖 3pt", 2.5, { t in
        if t < 1 { return CGPoint(x: o.x + 50 * cos(2 * .pi * 2 * t), y: o.y + 50 * sin(2 * .pi * 2 * t)) }
        let dx: Double = 50 + 50 * (t - 1) + jitter(t, 3)
        return CGPoint(x: o.x + CGFloat(dx), y: o.y + CGFloat(jitter(t + 0.37, 3))) })
    // Vigorous wiggle turning into a gentle one (about 96pt/s, slower than the "slowing down" threshold): still going back and forth, so it should be one single point, lit until about 3 seconds
    addExtra("用力晃 1 秒后轻轻晃 12pt", 3, { t in
        t < 1 ? CGPoint(x: o.x + 60 * sin(2 * .pi * 3 * t), y: o.y) : CGPoint(x: o.x + 12 * sin(2 * .pi * 2 * (t - 1)), y: o.y) })
    // Moving away fast after the wiggle: the short stretch before "moved away" is decided is fast and long, and weighting by distance drags the center over (the 2026-11-20 review measured 116pt off on a horizontal move)
    for (amp, hz) in [(15.0, 2.0), (25.0, 2.5), (40.0, 3.0), (60.0, 3.0)] {
        addExtra(String(format: "晃 ±%.0fpt %.1fHz 后横移 1200pt", amp, hz), 2.0, { t in
            t < 1.5 ? CGPoint(x: o.x + amp * sin(2 * .pi * hz * t), y: o.y) : CGPoint(x: o.x + 1200 * min(1, (t - 1.5) / 0.5), y: o.y) })
        addExtra(String(format: "晃 ±%.0fpt %.1fHz 后右下 300pt", amp, hz), 1.8, { t in
            let k: Double = t < 1.5 ? 0 : min(1, (t - 1.5) / 0.3)
            return CGPoint(x: o.x + amp * sin(2 * .pi * hz * min(t, 1.5)) + 210 * k, y: o.y + 210 * k) })
    }
    // Small wiggle, fast fling: the fling away accelerates then decelerates (bell-shaped speed), perpendicular to the wiggle. Searching back for "the moving-away part" mustn't cross the turning point into the wiggle
    // (second review round, 2026-11-20, measured: the end time moved up to about 0.2 seconds, or it ate all the way to the start and cut nothing, with the center 500pt off)
    for (amp, hz) in [(8.0, 3.0), (10.0, 2.5), (15.0, 2.0)] {
        addExtra(String(format: "晃 ±%.0fpt %.1fHz 后甩上去 1400pt", amp, hz), 1.7, { t in
            if t < 1.5 { return CGPoint(x: o.x + amp * sin(2 * .pi * hz * t), y: o.y) }
            let u: Double = min(1, (t - 1.5) / 0.2)
            let k: Double = 10 * pow(u, 3) - 15 * pow(u, 4) + 6 * pow(u, 5)
            return CGPoint(x: o.x + amp * sin(2 * .pi * hz * 1.5), y: o.y - 1400 * k) })
    }
    addExtra("晃 ±8pt 3.0Hz 后横移 8000pt/s", 1.7, { t in
        t < 1.5 ? CGPoint(x: o.x + 8 * sin(2 * .pi * 3 * t), y: o.y) : CGPoint(x: o.x + 8000 * min(0.15, t - 1.5), y: o.y) })
    // Cases measured in the third review round (2026-11-20): finding the moving-away part by "straightness" used to stop halfway on all of these and cut nothing
    func bell(_ u: Double) -> Double { let v = max(0, min(1, u)); return 10 * pow(v, 3) - 15 * pow(v, 4) + 6 * pow(v, 5) }
    // Flung up and right at an angle, hitting the top edge of the screen (y = 0) and sliding along it: going to click the right side of the menu bar
    for deg in [45.0, 60.0, 75.0] {
        addExtra(String(format: "晃 ±10pt 后斜甩 %.0f° 撞上沿", deg), 1.8, { t in
            let x0: Double = o.x + 10 * sin(2 * .pi * 2.5 * min(t, 1.5))
            if t < 1.5 { return CGPoint(x: x0, y: o.y) }
            let d: Double = 1400 * bell((t - 1.5) / 0.3), a: Double = deg * .pi / 180
            return CGPoint(x: x0 + d * cos(a), y: max(0, o.y - d * sin(a))) })
    }
    addExtra("晃 ±15pt 后上移 500pt/s 带手抖 3pt", 2.3, { t in
        let x0: Double = o.x + 15 * sin(2 * .pi * 2 * min(t, 1.5))
        if t < 1.5 { return CGPoint(x: x0, y: o.y) }
        return CGPoint(x: x0 + 3 * sin(2 * .pi * 10 * (t - 1.5)), y: o.y - 500 * (t - 1.5)) })
    addExtra("晃 ±15pt 后右上移 150pt 停（坐标取整）", 2.4, { t in
        let x0: Double = o.x + 15 * sin(2 * .pi * 2 * min(t, 1.5))
        let k: Double = t < 1.5 ? 0 : bell((t - 1.5) / 0.4)
        return CGPoint(x: (x0 + 120 * k).rounded(), y: (o.y - 90 * k).rounded()) })
    addExtra("短促晃 0.3 秒后上甩 3000pt/s", 0.6, { t in
        let x0: Double = o.x + 60 * sin(2 * .pi * 3 * min(t, 0.3))
        return CGPoint(x: x0, y: max(0, o.y - 3000 * max(0, t - 0.3))) })
    addExtra("绕小圈 r30 后沿切线移走", 2.25, { t in
        let a: Double = 2 * .pi * 2 * min(t, 1.5)
        if t < 1.5 { return CGPoint(x: o.x + 30 * cos(a), y: o.y + 30 * sin(a)) }
        return CGPoint(x: o.x + 30, y: o.y + 800 * (t - 1.5)) })
    // Fourth review round: still pointing while drifting further from the center mustn't be cut off as moving away
    addExtra("两团：晃 1.2 秒、慢移 200pt、再上下晃", 2.4, { t in
        if t < 1.2 { return CGPoint(x: o.x + 15 * sin(2 * .pi * 2.5 * t), y: o.y) }
        if t < 1.8 { return CGPoint(x: o.x + 200 * bell((t - 1.2) / 0.6), y: o.y) }
        return CGPoint(x: o.x + 200, y: o.y + 15 * sin(2 * .pi * 2.5 * (t - 1.8))) })
    addExtra("晃 1 秒后边左右晃边右挪 200pt", 2.0, { t in
        CGPoint(x: o.x + 200 * max(0, t - 1) + 15 * sin(2 * .pi * 2.5 * t), y: o.y) })
    addExtra("晃 1 秒后边上下晃边右挪 200pt", 2.0, { t in
        CGPoint(x: o.x + 200 * max(0, t - 1), y: o.y + 15 * sin(2 * .pi * 2.5 * t)) })
    // Drawing a big circle from rest: the opening arc gets removed as "moving in", and the closing arc mustn't also be removed as "moving away"
    for loops in [0.75, 1.0, 2.0] {
        addExtra(String(format: "从静止画大圈 r150 %g 圈", loops), 0.5 + loops, { t in
            let a: Double = 2 * Double.pi * max(0, min(loops, t - 0.5))
            return CGPoint(x: o.x + 150 * cos(a), y: o.y + 150 * sin(a)) })
    }

    // Checks (sensitivity 0.5): how many were recorded, how far each center is from where it should point, whether the end time is in range.
    // After each case the cursor rests 0.6 seconds before the recording ends. Failures are marked ✗; with any ✗ the exit code is 1
    struct Expect { var ends: [ClosedRange<Double>]; var center: CGPoint?; var tol: CGFloat }
    var expects: [String: Expect] = [:]
    /// ends: the end-time range of each point (n ranges = should record n times, empty = should record none); center nil means don't check the center
    func expect(_ name: String, _ ends: [ClosedRange<Double>], center: CGPoint? = CGPoint(x: 800, y: 500), tol: CGFloat = 20) {
        expects[name] = Expect(ends: ends, center: center, tol: tol)
    }
    for n in ["直线移动 600pt", "弧线移动", "移过头再拉回", "手抖 ±3pt", "边读边移", "逐行扫读 300pt/行", "单次划线来回 200pt"] { expect(n, []) }
    expect("随手大范围乱移", [0.5...4.0], center: nil)   // Shouldn't count as pointing anyway, it just lights at sensitivity 0.5; don't check the center
    // Wiggling to the end and then stopping: ends around when the hand stops (speed is computed over the previous 0.1 seconds, so the first frames after stopping still count as moving, at most 0.15 seconds late)
    for (name, seconds, _) in cases where expects[name] == nil { expect(name, [(seconds - 0.2)...(seconds + 0.15)]) }
    expect("晃 1.5 秒后移去顶栏", [1.2...1.8], tol: 10)
    expect("晃 1 秒、停 0.5 秒、再晃", [0.95...1.3, 2.4...2.75], tol: 10)
    expect("h2s7 圈正文后停在按钮上", [2.25...2.5], center: CGPoint(x: 1420, y: 835), tol: 20)   // The circled paragraph; it used to be (1400,864), on the button
    expect("h2s7 圈完搁着手抖 2pt", [2.25...2.5], center: CGPoint(x: 1420, y: 835), tol: 20)
    expect("绕圈 r50 1 秒后下移 50pt 慢慢挪", [0.95...1.3])
    expect("绕圈后慢挪 50pt/s 手抖 3pt", [0.95...1.5])
    expect("用力晃 1 秒后轻轻晃 12pt", [2.8...3.15], tol: 10)
    for (name, _, _) in extra where name.contains("后横移") || name.contains("后右下") || name.contains("后甩上去") || name.contains("撞上沿")
        || name.contains("带手抖") || name.contains("切线") || name.contains("坐标取整") { expect(name, [1.3...1.6], tol: 10) }
    expect("短促晃 0.3 秒后上甩 3000pt/s", [0.2...0.4], tol: 20)
    expect("两团：晃 1.2 秒、慢移 200pt、再上下晃", [2.2...2.55], center: nil)   // Don't check the center (between the two clusters), only that nothing was cut off
    expect("晃 1 秒后边左右晃边右挪 200pt", [1.8...2.15], center: nil)
    // Moving sideways with small up-and-down wiggles is the same kind as "边读边移" (moving while reading; not pointing anyway): the tracker decides the end itself at about 1.3 seconds, and cutting the moving part or not is both fine
    expect("晃 1 秒后边上下晃边右挪 200pt", [0.95...1.35], center: nil)
    expect("从静止画大圈 r150 0.75 圈", [1.2...1.4], tol: 100)   // An incomplete circle: the opening part is removed, 96pt off (main is about the same); the closing arc mustn't also be treated as moving away
    expect("从静止画大圈 r150 1 圈", [1.4...1.6], tol: 45)   // With just one circle, the opening part is removed, about 40pt off (main 55pt)
    expect("从静止画大圈 r150 2 圈", [2.4...2.6], tol: 15)

    print("\n检查（灵敏度 0.5）：每次指示的 开始-结束 秒、中心")
    var failed = 0
    for (name, seconds, f) in cases + extra {
        let tr = PointingTracker()
        tr.sensitivity = 0.5
        var got: [(s: Double, e: Double, c: CGPoint)] = []
        tr.onGesture = { s, e, c, _ in got.append((s, e, c)) }
        var t = 0.0
        while t <= seconds + 0.6 {
            tr.step(f(min(t, seconds)), t: t)
            t += 1.0 / 120
        }
        tr.reset(final: true)   // Recording ends
        var problems: [String] = []
        if let x = expects[name] {
            if got.count != x.ends.count { problems.append("应记 \(x.ends.count) 次") }
            for (g, r) in zip(got, x.ends) {
                if !r.contains(g.e) { problems.append(String(format: "结束应在 %.2f~%.2f", r.lowerBound, r.upperBound)) }
                if let c = x.center {
                    let d = hypot(g.c.x - c.x, g.c.y - c.y)
                    if d > x.tol { problems.append(String(format: "中心偏 %.0fpt（限 %.0f）", d, x.tol)) }
                }
            }
        } else {
            problems.append("没写期望")
        }
        if !problems.isEmpty { failed += 1 }
        let shown = got.isEmpty ? "（没有）" : got.map { String(format: "%.2f-%.2f (%.0f,%.0f)", $0.s, $0.e, $0.c.x, $0.c.y) }.joined(separator: "  ")
        print((problems.isEmpty ? "  ✓ " : "  ✗ ") + pad(name, 40) + shown + (problems.isEmpty ? "" : "   ← " + problems.joined(separator: "；")))
    }
    // Hand resting still on the mouse, only tremor: a resting cursor is no longer recorded (only wiggles, clicks, selections and scrolls get screenshots), so wiggle detection is the only way an almost-still mouse
    // gets a screenshot; no slider level (the highest included) should count it as pointing. Tremor = three 2-11 Hz sines summed, plus random jitter of ±half the amplitude per frame (fixed seed, same every time).
    // Within 3pt, back and forth never reaches 10pt and every reversal is filtered out by the hysteresis (the 10pt in Pointing.countReversals); these lines guard that hysteresis. The real margin is in the table below
    print("\n检查（每一档灵敏度）：手搁着不动、只有手抖 6 秒，不该算指")
    var seed: UInt64 = 0x5DEECE66D
    func noise() -> Double {   // -1…1
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double(seed >> 11) / Double(1 << 53) * 2 - 1
    }
    for amp in [0.5, 1.0, 2.0, 3.0] {
        var cols: [String] = []
        for sens in levels {
            let tr = PointingTracker()
            tr.sensitivity = sens
            var gestures = 0
            tr.onGesture = { _, _, _, _ in gestures += 1 }
            var t = 0.0
            while t <= 6.6 {
                let p = CGPoint(x: o.x + CGFloat(jitter(t, amp) + noise() * amp / 2), y: o.y + CGFloat(jitter(t + 0.37, amp) + noise() * amp / 2))
                tr.step(p, t: t)
                t += 1.0 / 120
            }
            tr.reset(final: true)
            if gestures > 0 { failed += 1 }
            cols.append((gestures == 0 ? "✓" : "✗×\(gestures)").padding(toLength: 16, withPad: " ", startingAt: 0))
        }
        print("  " + pad(String(format: "手抖 %.1fpt", amp), 28) + cols.joined())
    }
    // Margin (count only, not pass/fail): slightly bigger tremor than above, a resting hand drifting slowly, small back-and-forth nudges; 6 seconds at each sensitivity level, how many recorded and the highest intensity reached.
    // Now that a resting cursor isn't recorded, this is the only way an almost-still mouse gets a screenshot; we need to know from which level and how big a movement it counts as pointing
    seed = 0x2545F4914F6CDD1D   // This table's own random numbers, independent of the cases above
    print("\n余量（只报数）：每一档灵敏度 记了几次 / 最高亮度（— = 没记）")
    print(pad("", 30) + levels.map { String(format: "%-16.2f", $0) }.joined())
    var margin: [(String, (Double) -> CGPoint)] = []
    // Tremor: the kind above (2-11 Hz sines summed + random jitter of half the amplitude per frame; the random part at 120 per second jumps harder than a real tremor, so it's on the safe side), sines only, per-frame random only
    for amp in [4.0, 5.0, 6.0] {
        margin.append((String(format: "手抖 %.0fpt（正弦+随机）", amp), { t in
            CGPoint(x: o.x + CGFloat(jitter(t, amp) + noise() * amp / 2), y: o.y + CGFloat(jitter(t + 0.37, amp) + noise() * amp / 2)) }))
    }
    for amp in [4.0, 5.0, 6.0, 8.0] {
        margin.append((String(format: "手抖 %.0fpt（只有正弦）", amp), { t in
            CGPoint(x: o.x + CGFloat(jitter(t, amp)), y: o.y + CGFloat(jitter(t + 0.37, amp))) }))
    }
    for amp in [1.0, 2.0, 3.0] {
        margin.append((String(format: "每帧随机抖 ±%.0fpt", amp), { _ in CGPoint(x: o.x + CGFloat(noise() * amp), y: o.y + CGFloat(noise() * amp)) }))
    }
    for (speed, amp) in [(3.0, 2.0), (8.0, 3.0), (15.0, 3.0)] {
        margin.append((String(format: "慢慢挪 %.0fpt/s + 手抖 %.0fpt", speed, amp), { t in
            CGPoint(x: o.x + CGFloat(speed * t + jitter(t, amp) + noise() * amp / 2), y: o.y + CGFloat(jitter(t + 0.37, amp) + noise() * amp / 2)) }))
    }
    for (span, hz) in [(5.0, 2.0), (7.5, 2.0), (10.0, 2.0), (10.0, 3.0), (12.5, 2.5), (15.0, 1.5), (15.0, 2.5), (20.0, 2.5)] {
        margin.append((String(format: "来回拨 %.1fpt %.1fHz", span, hz), { t in
            CGPoint(x: o.x + CGFloat(span / 2 * sin(2 * .pi * hz * t) + noise() * 0.5), y: o.y + CGFloat(noise() * 0.5)) }))
    }
    for (name, f) in margin {
        var cols: [String] = []
        for sens in levels {
            let tr = PointingTracker()
            tr.sensitivity = sens
            var gestures = 0
            tr.onGesture = { _, _, _, _ in gestures += 1 }
            var t = 0.0, peak = 0.0
            while t <= 6.6 {
                tr.step(f(min(t, 6)), t: t)
                peak = max(peak, tr.level)
                t += 1.0 / 120
            }
            tr.reset(final: true)
            cols.append(((gestures == 0 ? "—" : "×\(gestures)") + String(format: " %.2f", peak)).padding(toLength: 16, withPad: " ", startingAt: 0))
        }
        print(pad(name, 30) + cols.joined())
    }
    // Screenshots match the laser (make sure the laser the user sees matches what is actually captured, so users know exactly when a screenshot is taken).
    // After each frame's step, read laserOn (the hint layer draws by it while recording), record every stretch where the laser is lit, then look at the recorded points:
    // - each point starts at the moment the laser lit (if another one starts within the same lit stretch, at the moment it lit itself) and is still lit when it ends (the moment of the screenshot);
    // - every lit stretch was recorded (the point in progress when it lit), except those that hadn't been lit for minShownAtEnd when the recording ended
    struct LaserRun {
        var gestures: [(s: Double, e: Double, at: Double, c: CGPoint)] = []
        var lit: [ClosedRange<Double>] = []      // Frames with the laser lit: first frame...last frame
        var showing: [ClosedRange<Double>] = []  // By isShowing only (not counting the minimum minShown after lighting): how the laser used to be lit
        var unshown: [(s: Double, e: Double, at: Double)] = []   // Reached the threshold but the laser never lit: this movement's start, end, and when it reached the threshold
        var onset: Double?
        var last = 0.0
        var cuts: [Double] = []   // When the laser went out immediately (mouse pressed, recording ended)
        var ends: [Double] = []   // When the point ended on its own (hand stopped, moved away...; not a mouse press, scroll or recording end)
    }
    let frame = 1.0 / 120
    /// presses: the mouse was pressed at these times (as while recording: the point ends there and the laser goes out immediately); scrolls: a scroll at these times (the point ends, the laser stays lit to the end)
    func laserRun(_ f: (Double) -> CGPoint, until: Double, sens: Double = 0.5, presses: [Double] = [], scrolls: [Double] = []) -> LaserRun {
        let tr = PointingTracker()
        tr.sensitivity = sens
        var r = LaserRun()
        var now = 0.0
        tr.onGesture = { s, e, c, _ in r.gestures.append((s, e, now, c)) }
        tr.onUnshown = { s, e in r.unshown.append((s, e, now)) }
        var pending = (presses.map { ($0, true) } + scrolls.map { ($0, false) }).sorted { $0.0 < $1.0 }
        var wasOn = false, wasShowing = false, wasPointing = false
        var t = 0.0
        func extend(_ list: inout [ClosedRange<Double>], _ on: Bool, _ was: Bool) {
            guard on else { return }
            if was, let l = list.last { list[list.count - 1] = l.lowerBound...t } else { list.append(t...t) }
        }
        while t <= until {
            now = t
            if let k = pending.first, t >= k.0 { tr.reset(final: k.1); if k.1 { r.cuts.append(t) }; pending.removeFirst(); wasPointing = false }
            tr.step(f(t), t: t)
            if wasPointing, !tr.isPointing { r.ends.append(t) }
            wasPointing = tr.isPointing
            if r.onset == nil { r.onset = tr.lastOnsetT }
            extend(&r.lit, tr.laserOn, wasOn)
            extend(&r.showing, tr.isShowing, wasShowing)
            wasOn = tr.laserOn; wasShowing = tr.isShowing
            r.last = t
            t += frame
        }
        tr.reset(final: true)   // Recording ends
        r.cuts.append(t)
        return r
    }
    func laserMismatch(_ r: LaserRun) -> String? {
        /// Which lit stretch it falls in (each stretch lit from its first frame until just before the frame after its last)
        func seg(_ x: Double) -> Int? { r.lit.firstIndex { $0.lowerBound - 1e-9 <= x && x < $0.upperBound + frame } }
        var started = Set<Int>()
        for g in r.gestures {
            guard let i = seg(g.s) else { return String(format: "%.2f 记了一次，这时激光笔没亮", g.s) }
            if !started.contains(i), abs(r.lit[i].lowerBound - g.s) > 1e-9 {
                return String(format: "记的开始 %.2f 不是激光笔亮起的那一刻 %.2f", g.s, r.lit[i].lowerBound)
            }
            started.insert(i)
            if g.e < g.s || seg(g.e) == nil { return String(format: "截图的那一刻 %.2f 激光笔没亮着", g.e) }
        }
        for l in r.lit where !r.gestures.contains(where: { $0.s <= l.lowerBound + 1e-9 && l.lowerBound <= $0.at + 1e-9 }) {
            // When the laser goes out immediately (mouse pressed, recording ended) before it was lit for minShownAtEnd, it's not recorded
            let cut = r.cuts.contains { $0 > l.upperBound - 1e-9 && $0 <= l.upperBound + frame + 1e-9 }
            if cut, l.upperBound - l.lowerBound < PointingTracker.minShownAtEnd { continue }
            return String(format: "激光笔亮了 %.2f-%.2f，没记", l.lowerBound, l.upperBound)
        }
        return nil
    }

    // Wide slow sweeps that really stop at each end for 0.3-0.4 seconds (review: does clearing and starting over when "the hand isn't moving" at the start throw away the history of such sweeps so it never lights).
    // Compared with before the change on 2026-11-26: the same counts at every level (at sensitivity 0.5 and below it didn't light anyway)
    var sweeps: [(String, Double, (Double) -> CGPoint)] = []
    for (span, pass, dwell) in [(400.0, 0.7, 0.3), (400.0, 0.6, 0.4), (500.0, 0.8, 0.3), (300.0, 0.7, 0.3), (400.0, 1.0, 0.3)] {
        sweeps.append((String(format: "慢扫 %.0fpt 每趟 %.1f 秒 两头停 %.1f 秒", span, pass, dwell), 6.0, { t in
            let period = 2 * (pass + dwell)
            let k = t.truncatingRemainder(dividingBy: period)
            let x: Double
            if k < pass { x = span * bell(k / pass) } else if k < pass + dwell { x = span }
            else if k < 2 * pass + dwell { x = span * (1 - bell((k - pass - dwell) / pass)) } else { x = 0 }
            return CGPoint(x: o.x - span / 2 + CGFloat(x), y: o.y)
        }))
    }

    // How many each case recorded at each level before "record only after the laser lit" (the commit before 262d2ee): sensitivity 0 / 1/3 / 0.5 / 2/3 / 5/6 / 1.
    // It mustn't record more than this afterwards (the laser change can only record fewer: not lit for a single frame, or reaching the threshold after the hand stopped, isn't recorded); update this table when the rules change on purpose
    let baseline: [String: String] = [
        "直线移动 600pt": "000000",
        "弧线移动": "000000",
        "移过头再拉回": "000000",
        "手抖 ±3pt": "000000",
        "边读边移": "000000",
        "逐行扫读 300pt/行": "000000",
        "随手大范围乱移": "001222",
        "单次划线来回 200pt": "000111",
        "轻轻晃 15pt 2Hz": "011111",
        "慢慢来回 60pt 1Hz": "011111",
        "在一处随意游走": "111111",
        "左右晃 25pt 2.5Hz": "111111",
        "左右晃 40pt 3Hz": "111111",
        "绕圈 r40 1.5圈/秒": "111111",
        "慢慢绕圈 r60 0.8圈/秒": "111111",
        "用力大幅乱晃 600pt": "111111",
        "快速绕大圈 r200 2圈/秒": "111111",
        "大幅左右来回 500pt 2Hz": "111111",
        "大幅慢慢来回扫 560pt": "011122",
        "慢慢画大椭圆 360×120": "111111",
        "晃 1.5 秒后移去顶栏": "111111",
        "晃 1 秒、停 0.5 秒、再晃": "222222",
        "h2s7 圈正文后停在按钮上": "111111",
        "绕圈 r50 1 秒后下移 50pt 慢慢挪": "111111",
        "h2s7 圈完搁着手抖 2pt": "111111",
        "绕圈后慢挪 50pt/s 手抖 3pt": "111111",
        "用力晃 1 秒后轻轻晃 12pt": "111111",
        "晃 ±15pt 2.0Hz 后横移 1200pt": "011111",
        "晃 ±15pt 2.0Hz 后右下 300pt": "011111",
        "晃 ±25pt 2.5Hz 后横移 1200pt": "111111",
        "晃 ±25pt 2.5Hz 后右下 300pt": "111111",
        "晃 ±40pt 3.0Hz 后横移 1200pt": "111111",
        "晃 ±40pt 3.0Hz 后右下 300pt": "111111",
        "晃 ±60pt 3.0Hz 后横移 1200pt": "111111",
        "晃 ±60pt 3.0Hz 后右下 300pt": "111111",
        "晃 ±8pt 3.0Hz 后甩上去 1400pt": "001111",
        "晃 ±10pt 2.5Hz 后甩上去 1400pt": "011111",
        "晃 ±15pt 2.0Hz 后甩上去 1400pt": "011111",
        "晃 ±8pt 3.0Hz 后横移 8000pt/s": "001111",
        "晃 ±10pt 后斜甩 45° 撞上沿": "011111",
        "晃 ±10pt 后斜甩 60° 撞上沿": "011111",
        "晃 ±10pt 后斜甩 75° 撞上沿": "011111",
        "晃 ±15pt 后上移 500pt/s 带手抖 3pt": "011111",
        "晃 ±15pt 后右上移 150pt 停（坐标取整）": "011111",
        "短促晃 0.3 秒后上甩 3000pt/s": "001111",
        "绕小圈 r30 后沿切线移走": "111111",
        "两团：晃 1.2 秒、慢移 200pt、再上下晃": "011111",
        "晃 1 秒后边左右晃边右挪 200pt": "011111",
        "晃 1 秒后边上下晃边右挪 200pt": "011111",
        "从静止画大圈 r150 0.75 圈": "011111",
        "从静止画大圈 r150 1 圈": "111111",
        "从静止画大圈 r150 2 圈": "111111",
        "慢扫 400pt 每趟 0.7 秒 两头停 0.3 秒": "000233",
        "慢扫 400pt 每趟 0.6 秒 两头停 0.4 秒": "000233",
        "慢扫 500pt 每趟 0.8 秒 两头停 0.3 秒": "000023",
        "慢扫 300pt 每趟 0.7 秒 两头停 0.3 秒": "000233",
        "慢扫 400pt 每趟 1.0 秒 两头停 0.3 秒": "000024",
    ]
    print("\n检查（每一档灵敏度、上面所有用例和下面的慢扫）：记下的指示和激光笔一一对应；记的次数不比改动前多")
    var invariantBad = 0, unshownTotal = 0, shortLit: [Double] = [], gained: [String] = [], fewer = 0
    for (name, seconds, f) in cases + extra + sweeps {
        for sens in levels {
            let r = laserRun({ f(min($0, seconds)) }, until: seconds + 0.6, sens: sens)
            unshownTotal += r.unshown.count
            if let b = baseline[name], let k = levels.firstIndex(of: sens) {
                let was = Int(String(Array(b)[k])) ?? 0
                if r.gestures.count > was { gained.append(String(format: "%@（灵敏度 %.2f）%d → %d", name, sens, was, r.gestures.count)) }
                if r.gestures.count < was { fewer += 1 }
            } else {
                gained.append(name + "：表里没有")
            }
            // How long the laser used to be lit (drawn by isShowing only): how short they were, before the minimum minShown after lighting
            for g in r.gestures { if let l = r.showing.first(where: { $0.contains(g.s) }) { shortLit.append(l.upperBound - l.lowerBound) } }
            if let bad = laserMismatch(r) {
                invariantBad += 1
                print("  ✗ " + pad(name, 40) + String(format: "灵敏度 %.2f：", sens) + bad)
            }
        }
    }
    failed += invariantBad + gained.count
    for g in gained { print("  ✗ 比改动前多记：" + g) }
    print(gained.isEmpty ? "  ✓ 每一档都不比改动前多记（少记 \(fewer) 处）" : "  \(gained.count) 处比改动前多记")
    let shortest = shortLit.min() ?? 0
    print(invariantBad == 0 ? "  ✓ \((cases + extra + sweeps).count) 个用例 × \(levels.count) 档全部对得上" : "  \(invariantBad) 处对不上")
    print("  （只报数）慢扫每一档记了几次：")
    for (name, seconds, f) in sweeps {
        let counts = levels.map { laserRun({ f(min($0, seconds)) }, until: seconds + 0.6, sens: $0).gestures.count }
        print("    " + pad(name, 36) + counts.map { String(format: "%-6d", $0) }.joined())
    }
    print(String(format: "  （只报数）越过阈值、激光笔却没亮、不记的：%d 次；以前激光笔只按 isShowing 亮，最短的一次亮了 %.2f 秒、不到 %.1f 秒的 %d 次（现在都至少亮 %.1f 秒）",
                 unshownTotal, shortest, PointingTracker.minShown, shortLit.filter { $0 < PointingTracker.minShown - 1e-9 }.count, PointingTracker.minShown))

    print("\n检查：激光笔没亮 → 不记；亮了 → 记，时间一样")
    func verdict(_ name: String, _ ok: Bool, _ detail: String) {
        if !ok { failed += 1 }
        print((ok ? "  ✓ " : "  ✗ ") + pad(name, 52) + detail)
    }
    func gestureText(_ r: LaserRun) -> String {
        r.gestures.isEmpty ? "没记" : r.gestures.map { String(format: "记 %.2f-%.2f", $0.s, $0.e) }.joined(separator: "、")
    }
    func unshownText(_ r: LaserRun) -> String {
        r.unshown.map { String(format: "%.2f 秒够上阈值、激光笔没亮（动作 %.2f-%.2f）→ ", $0.at, $0.s, $0.e) }.joined()
    }
    func litText(_ r: LaserRun) -> String {
        r.lit.isEmpty ? "激光笔一帧都没亮" : "激光笔亮 " + r.lit.map { String(format: "%.2f-%.2f", $0.lowerBound, $0.upperBound) }.joined(separator: "、")
    }
    // (a) Crossed the threshold but the laser didn't light: ndt3 (2026-11-26, 0.6.1) moved quickly into Chrome, wiggled gently once and stopped (range 56×41pt).
    // The moving-in part slides out of the 1.2-second window around 1.9 seconds, and the remaining gentle wiggle looks "concentrated in one place", so only then is the intensity enough; but by then the hand had stopped for over 0.1 seconds,
    // so the same frame decided it stopped and ended it, the laser wasn't drawn for a single frame, and it was still recorded as "point 00:01-00:02" (0.71-1.79, counted from the start of movement) with a screenshot.
    // The path is what the recording kept: before 0.71 seconds the cursor position every 0.1 seconds, after that this point's samples every 0.05 seconds (pixels = pt, a 1920×1080 external display)
    let ndt3: [(Double, Double, Double)] = [
        (0.00, 538, 727), (0.14, 538, 727), (0.24, 550, 729), (0.34, 754, 773), (0.44, 930, 784), (0.54, 1027, 785), (0.64, 1143, 785),
        (0.71, 1188, 785), (0.76, 1199, 788), (0.82, 1213, 797), (0.88, 1234, 815), (0.93, 1241, 822), (0.98, 1244, 826), (1.04, 1244, 826),
        (1.10, 1241, 823), (1.16, 1223, 814), (1.21, 1218, 811), (1.28, 1216, 808), (1.34, 1216, 807), (1.39, 1216, 807), (1.46, 1216, 807),
        (1.52, 1216, 806), (1.58, 1216, 804), (1.63, 1213, 800), (1.69, 1209, 794), (1.76, 1208, 792),
    ]
    for sens in [0.5236, 0.5] {   // The user's sensitivity at the time, and the default
        // This checks "the hand had already stopped when the threshold was reached: no light, not recorded", run without "fling in" recognition (with it, the pull-back after the fling doesn't reach the threshold at all,
        // see ndt3 in pointingApproachSim)
        PointingTracker.approachGuard = false
        defer { PointingTracker.approachGuard = true }
        let r = laserRun(replay(ndt3), until: 9.4, sens: sens)
        verdict(String(format: "ndt3 移过来轻轻晃一下（灵敏度 %.2f）", sens), r.gestures.isEmpty && r.lit.isEmpty && !r.unshown.isEmpty,
                "录制时记了 0.71-1.79；" + unshownText(r) + "现在" + gestureText(r) + "，" + litText(r))
    }
    // (a) Synthetic: wiggling left and right 25pt at 2.5 Hz, stopping just as the laser is about to light (the intensity is smoothed, so it reaches the threshold a bit later than the path).
    // Reached after stopping: no light, not recorded; reached while still wiggling: lit, recorded. Tries a stop time every 0.02 seconds
    var stoppedBeforeLit = 0
    for k in 0...10 {
        let stop = 0.4 + 0.02 * Double(k)
        let r = laserRun({ t in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * min(t, stop)), y: o.y) }, until: stop + 1.5)
        if r.lit.isEmpty, !r.unshown.isEmpty { stoppedBeforeLit += 1 }
        let ok = laserMismatch(r) == nil && r.gestures.isEmpty == r.lit.isEmpty && r.unshown.allSatisfy { $0.at > stop }
        verdict(String(format: "左右晃 25pt 晃到 %.2f 秒停手", stop), ok, unshownText(r) + gestureText(r) + "，" + litText(r))
    }
    verdict("  其中停手后才够上阈值的（激光笔没亮、没记）", stoppedBeforeLit > 0, "\(stoppedBeforeLit) 次")
    // (b) Lit: recorded once, start = the moment it lit, still lit at the moment of the screenshot
    let wag: (Double) -> CGPoint = { t in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * min(t, 1.5)), y: o.y) }
    let full = laserRun(wag, until: 2.1)
    let firstLit = full.lit.first?.lowerBound ?? -1
    verdict("左右晃 25pt 1.5 秒", full.gestures.count == 1 && full.gestures[0].s == firstLit && laserMismatch(full) == nil,
            gestureText(full) + "，" + litText(full))
    // Mouse pressed right after it lit: the laser goes out immediately; a mere flash isn't recorded, one lit long enough still is, and it's still lit at the moment of the screenshot
    let onset = full.onset ?? 0.5
    func stopAt(_ k: Double) -> (Double) -> CGPoint { { t in wag(min(t, k)) } }
    let clicked = laserRun(stopAt(onset + 0.05), until: onset + 1.5, presses: [onset + 0.05])
    let clickedLit = clicked.lit.first.map { $0.upperBound - $0.lowerBound } ?? 0
    verdict("亮起 0.05 秒就按下鼠标", clicked.gestures.isEmpty && clickedLit < 0.1 && laserMismatch(clicked) == nil, gestureText(clicked) + "，" + litText(clicked))
    let clicked2 = laserRun(stopAt(onset + 0.3), until: onset + 1.5, presses: [onset + 0.3])
    let clicked2Lit = clicked2.lit.first.map { $0.upperBound - $0.lowerBound } ?? 0
    verdict("亮起 0.3 秒后按下鼠标", clicked2.gestures.count == 1 && clicked2Lit < 0.35 && laserMismatch(clicked2) == nil, gestureText(clicked2) + "，" + litText(clicked2))
    // A scroll right after it lit (the point ends there): the laser stays lit for minShown, still recorded
    let scrolled = laserRun(stopAt(onset + 0.05), until: onset + 1.5, scrolls: [onset + 0.05])
    let litFor = scrolled.lit.first.map { $0.upperBound - $0.lowerBound } ?? 0
    verdict("亮起 0.05 秒就滚动了一下", scrolled.gestures.count == 1 && litFor >= PointingTracker.minShown - frame && laserMismatch(scrolled) == nil,
            gestureText(scrolled) + "，" + litText(scrolled))
    // Recording ends: if recording stops before the laser was lit for minShownAtEnd, it isn't recorded; lit long enough, it is
    let early = laserRun(wag, until: onset + 0.05)
    verdict(String(format: "亮起 0.05 秒就停止录制"), early.gestures.isEmpty && laserMismatch(early) == nil, gestureText(early) + "，" + litText(early))
    // The point ends on its own (the hand stopped) when the laser has been lit only a few frames, and right after that the mouse is pressed / recording stops: the laser goes out immediately, lit for less than minShownAtEnd, not recorded.
    // Stop the wiggle at different times, find the ones where "the laser was lit for less than minShownAtEnd when it ended on its own", and press the mouse on the frame after the end
    var shortFinish = 0
    for k in 0...20 {
        let stop = 0.4 + 0.01 * Double(k)
        let move: (Double) -> CGPoint = { t in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * min(t, stop)), y: o.y) }
        let free = laserRun(move, until: stop + 1.5)
        guard let since = free.lit.first?.lowerBound, let end = free.ends.first, end - since < PointingTracker.minShownAtEnd - 1e-9 else { continue }
        shortFinish += 1
        for (label, run) in [("按下鼠标", laserRun(move, until: stop + 1.5, presses: [end + frame])), ("停止录制", laserRun(move, until: end + frame))] {
            let lit = run.lit.first.map { $0.upperBound - $0.lowerBound } ?? 0
            verdict(String(format: "晃到 %.2f 秒停手、%.2f 亮起、%.2f 自己结束，下一帧%@", stop, since, end, label),
                    run.gestures.isEmpty && lit < PointingTracker.minShownAtEnd && laserMismatch(run) == nil, gestureText(run) + "，" + litText(run))
        }
        verdict(String(format: "  同一次没按鼠标：亮够了照记"), free.gestures.count == 1 && laserMismatch(free) == nil, gestureText(free) + "，" + litText(free))
    }
    verdict("  其中自己结束时激光笔才亮了不到 0.15 秒的", shortFinish > 0, "\(shortFinish) 次")
    let late = laserRun(wag, until: onset + 0.3)
    verdict(String(format: "亮起 0.3 秒后停止录制"), late.gestures.count == 1 && late.gestures[0].s == late.lit.first?.lowerBound && laserMismatch(late) == nil,
            gestureText(late) + "，" + litText(late))

    // The laser shouldn't be too sensitive (lighting means a screenshot). Long fast moves, slowly drawing a long arc, a mouse resting still:
    // at the default sensitivity and below, not a single frame should light and nothing is recorded. The first five are real paths from recordings (cursor position every 0.1 seconds, as dense as recordings get; pt):
    // fd5x crosses diagonally from top right to bottom left, about 1500pt (0.9 seconds, this Mac's built-in display 1496×967pt, 14 points); rxv2 moves diagonally about 550pt, slowing down (same built-in display, 8 points);
    // hbbx flings up from the bottom left about 1060pt (0.3 seconds), asqr first drifts slowly down then flings down about 700pt (14 points): these two were recorded on another Mac's built-in display (1920×1240, screen-video pixels taken as pt);
    // xbps moves diagonally about 900pt (0.5 seconds): recorded on an external display (1920×1080, y reaches 1009, beyond the built-in display's 967). hbbx has only 6 points and xbps 7, rather sparse, so there are synthetic ones too.
    // None of these lit in the recordings either (checked with --pointing-replay)
    print("\n检查（默认灵敏度及以下）：长距离快移、长弧线、鼠标不动，激光笔一帧都不亮、不记")
    let fd5x: [(Double, Double, Double)] = [
        (0.00, 1443, 129), (0.10, 1256, 288), (0.20, 989, 521), (0.30, 749, 650), (0.40, 579, 717), (0.50, 406, 747), (0.60, 299, 781),
        (0.70, 226, 801), (0.80, 162, 812), (0.90, 131, 817), (1.00, 128, 846), (1.10, 128, 871), (1.20, 131, 877), (1.60, 131, 877),
    ]
    let hbbx: [(Double, Double, Double)] = [(0.00, 4, 993), (0.20, 6, 990), (0.30, 8, 986), (0.41, 68, 879), (0.50, 326, 486), (0.60, 545, 78)]
    let xbps: [(Double, Double, Double)] = [
        (0.00, 1459, 643), (0.40, 1433, 651), (0.50, 1331, 696), (0.60, 1229, 749), (0.70, 1070, 846), (0.80, 733, 997), (0.90, 656, 1009),
    ]
    let rxv2: [(Double, Double, Double)] = [
        (0.00, 522, 559), (0.10, 795, 580), (0.20, 924, 608), (0.30, 1003, 670), (0.40, 1039, 690), (0.50, 1052, 695), (0.60, 1052, 696), (0.70, 1052, 697),
    ]
    let asqr: [(Double, Double, Double)] = [
        (0.00, 263, 278), (0.10, 271, 295), (0.20, 271, 300), (0.30, 271, 306), (0.40, 271, 317), (0.50, 271, 320), (0.60, 271, 494),
        (0.70, 279, 685), (0.80, 268, 863), (0.90, 260, 976), (1.00, 258, 979), (1.10, 257, 985), (1.20, 257, 991), (1.30, 257, 992),
    ]
    var calm: [(String, Double, (Double) -> CGPoint)] = []
    calm.append(("fd5x 斜穿屏幕约 1500pt（录制）", 1.6, replay(fd5x)))
    calm.append(("hbbx 往上甩约 1060pt（录制）", 0.6, replay(hbbx)))
    calm.append(("xbps 斜移约 900pt（录制）", 0.9, replay(xbps)))
    calm.append(("rxv2 斜移约 550pt 越来越慢（录制）", 0.7, replay(rxv2)))
    calm.append(("asqr 慢挪后往下甩约 700pt（录制）", 1.3, replay(asqr)))
    calm.append(("横穿屏幕 2400pt 0.5 秒（先快后慢）", 0.5, { t in CGPoint(x: 100 + 2400 * bell(t / 0.5), y: o.y) }))
    calm.append(("横穿屏幕 1800pt 匀速 0.3 秒", 0.3, { t in CGPoint(x: 100 + 6000 * t, y: o.y) }))
    calm.append(("斜穿屏幕 2000pt 0.6 秒、带手抖 2pt", 0.6, { t in
        let k: Double = bell(t / 0.6)
        return CGPoint(x: 100 + 1600 * k + CGFloat(jitter(t, 2)), y: 100 + 1200 * k + CGFloat(jitter(t + 0.37, 2))) }))
    calm.append(("长弧线 r900 90° 1.2 秒", 1.2, { t in
        let a: Double = .pi / 2 * bell(t / 1.2)
        return CGPoint(x: 200 + 900 * sin(a), y: 1100 - 900 * (1 - cos(a))) }))
    calm.append(("长弧线 r600 120° 慢慢划 2 秒", 2.0, { t in
        let a: Double = 2 * .pi / 3 * (t / 2.0)
        return CGPoint(x: o.x + 600 * cos(a + .pi / 2), y: o.y + 600 * sin(a + .pi / 2) - 300) }))
    calm.append(("长弧线 1200pt 先快后慢 1 秒", 1.0, { t in
        let k: Double = bell(t / 1.0)
        return CGPoint(x: 200 + 1200 * k, y: 900 - 500 * sin(.pi * k)) }))
    calm.append(("鼠标不动 8 秒", 8, { _ in o }))
    calm.append(("鼠标不动 8 秒、中间被碰了一下 6pt", 8, { t in t > 3 && t < 3.1 ? CGPoint(x: o.x + 6, y: o.y + 3) : o }))
    // A hand resting on the mouse with constant tremor (2-11 Hz sines summed, 8 seconds): the "tremor" table above only checks whether it recorded; here the laser mustn't light for even one frame
    for amp in [1.0, 2.0, 3.0] {
        calm.append((String(format: "手搁着、手抖 %.0fpt 8 秒", amp), 8, { t in
            CGPoint(x: o.x + CGFloat(jitter(t, amp)), y: o.y + CGFloat(jitter(t + 0.37, amp))) }))
    }
    for (name, seconds, f) in calm {
        var bad: [String] = []
        for sens in levels where sens <= 0.5 + 1e-9 {
            let r = laserRun({ f(min($0, seconds)) }, until: seconds + 1.0, sens: sens)
            if !r.lit.isEmpty || !r.gestures.isEmpty { bad.append(String(format: "灵敏度 %.2f：", sens) + gestureText(r) + "，" + litText(r)) }
        }
        let higher = levels.filter { $0 > 0.5 + 1e-9 }.map { sens in laserRun({ f(min($0, seconds)) }, until: seconds + 1.0, sens: sens).gestures.count }
        verdict(name, bad.isEmpty, bad.isEmpty ? "一帧都不亮（更高几档记了 \(higher.map(String.init).joined(separator: "/")) 次，只报数）" : bad.joined(separator: "；"))
    }

    failed += pointingApproachSim()
    failed += pointingShapeSim()
    failed += pointingCropSim()
    print(failed == 0 ? "\n全部通过" : "\n\(failed) 个用例不对")
    exit(failed == 0 ? 0 : 1)
}

// Debug: rerun wiggle detection along the cursor positions saved in a recording, to see which stretches the laser lit, which points were recorded, and which crossed the threshold without lighting (not recorded).
// The path is the cursor position saved every 0.1 seconds while recording, plus a point every 0.05 seconds for recorded points and drags, linearly interpolated at 120 Hz: not exactly the per-frame positions
// while recording, so results near the threshold may differ slightly. During clicks, drags and scrolls the path is cleared as while recording (a mouse press puts the laser out immediately). Sensitivity defaults to the current setting
//   SayHere --pointing-replay <session dir> [sensitivity]
if args.count >= 3, args[1] == "--pointing-replay" {
    let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)
    guard let events = try? JSONDecoder().decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json"))) else {
        print("读不到 \(dir.path)/.raw-events.json"); exit(1)
    }
    let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(".meta.json")))) as? [String: Any] ?? [:]
    let diag = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(".diag.json")))) as? [String: Any] ?? [:]
    // Coordinates are normalized to the screen video's width and height; detection works in screen points. The screen video's longest side is capped at 1920 pixels, not necessarily equal to points: find the screen on this Mac by display name
    let name = meta["displayName"] as? String
    let video = CGSize(width: meta["videoWidth"] as? Double ?? 1920, height: meta["videoHeight"] as? Double ?? 1080)
    let screen = NSScreen.screens.first { $0.localizedName == name }?.frame.size
    let size = screen ?? video
    print("屏幕 \(name ?? "?")：\(Int(size.width))×\(Int(size.height))pt" + (screen == nil ? "（这台 Mac 上没找到这块屏，按录屏像素当 point 算）" : ""))
    var keys: [(t: Double, p: CGPoint)] = []
    // press: the mouse was pressed (the laser goes out immediately); a scroll isn't. Only recordings from older versions have scroll events: scrolls aren't recorded now, but a scroll while recording still ends the point,
    // and when rerunning a newer recording this doesn't know about that scroll (it may keep counting that point on)
    var resets: [(range: ClosedRange<Double>, press: Bool)] = []
    func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
    for e in events {
        switch e.kind {
        case .move: keys.append((e.t, pt(e.x, e.y)))
        case .point, .drag:
            for q in e.path ?? [] where q.count >= 3 { keys.append((q[0], pt(q[1], q[2]))) }
            if e.kind == .drag { resets.append((e.t...max(e.t, e.endT ?? e.t), true)) }
        case .click: resets.append((e.t...e.t, true)); keys.append((e.t, pt(e.x, e.y)))
        case .scroll: resets.append((e.t...max(e.t, e.endT ?? e.t), false)); keys.append((e.t, pt(e.x, e.y)))
        default: break
        }
    }
    keys.sort { $0.t < $1.t }
    guard let first = keys.first else { print("没有光标轨迹"); exit(1) }
    let duration = diag["duration_s"] as? Double ?? ((events.map { $0.endT ?? $0.t }.max() ?? 0) + 1)
    let sens = args.count >= 4 ? Double(args[3]) ?? PointerSensitivity.value : PointerSensitivity.value
    print(String(format: "灵敏度 %.2f，%.1f 秒，%d 个轨迹点", sens, duration, keys.count))
    for e in events where e.kind == .point {
        print(String(format: "录制时记的指向：%.2f-%.2f (%.0f,%.0f)", e.t, e.endT ?? e.t, e.x * size.width, e.y * size.height))
    }
    let tr = PointingTracker()
    tr.sensitivity = sens
    var now = 0.0
    tr.onGesture = { s, e, c, _ in print(String(format: "  记一次指向 %.2f-%.2f (%.0f,%.0f)", s, e, c.x, c.y)) }
    tr.onUnshown = { s, e in print(String(format: "  %.2f 秒越过阈值，激光笔没亮（手已经停了、判定开始的同一帧就结束、或者录制结束时还没亮够），不记（这次动作 %.2f-%.2f）", now, s, e)) }
    var k = 0, litSince: Double?, t = first.t
    print("重跑：")
    while t <= duration {
        now = t
        while k + 1 < keys.count, keys[k + 1].t <= t { k += 1 }
        let a = keys[k], b = keys[min(k + 1, keys.count - 1)]
        let f = b.t > a.t ? max(0, min(1, (t - a.t) / (b.t - a.t))) : 0
        let p = CGPoint(x: a.p.x + (b.p.x - a.p.x) * f, y: a.p.y + (b.p.y - a.p.y) * f)
        if let r = resets.first(where: { $0.range.lowerBound - 1e-9 <= t && t <= $0.range.upperBound + 1.0 / 120 }) { tr.reset(final: r.press) }
        tr.step(p, t: t)
        if tr.laserOn, litSince == nil { litSince = t }
        if !tr.laserOn, let s = litSince { print(String(format: "  激光笔亮 %.2f-%.2f", s, t)); litSince = nil }
        t += 1.0 / 120
    }
    if let s = litSince { print(String(format: "  激光笔亮 %.2f-%.2f（到录制结束）", s, t)) }
    now = t
    tr.reset(final: true)
    exit(0)
}

// Debug: feed a recording to cloud real-time transcription at real-time pace (or faster): measure how long after stopping the result arrives and how many seconds were actually uploaded (speech only); prints the sentences and timestamps
//   SayHere --cloud-stream <audio/video file> [speed, default 1]
// Debug: resend the whole thing (the fallback when the real-time connection fails); prints the time taken and the result
//   SayHere --replay <audio/video file>
if args.count >= 3, args[1] == "--replay" {
    let sem = DispatchSemaphore(value: 0)
    Task {
        defer { sem.signal() }
        let t = CACurrentMediaTime()
        do {
            let out = try await CloudTranscriber.replay(audioURL: URL(fileURLWithPath: args[2]))
            print(String(format: "重推完成，耗时 %.1f 秒，%d 句", CACurrentMediaTime() - t, out.segments.count))
            for s in out.segments { print(String(format: "  %6.2f-%6.2f  %@", s.start, s.end, s.text)) }
        } catch { print(String(format: "重推失败（%.1f 秒）：", CACurrentMediaTime() - t), error.localizedDescription) }
    }
    sem.wait()
    exit(0)
}

//   Options for evals: --json <output file> writes the result as JSON; --provider soniox|elevenlabs uses only that one; --soniox '<json>' is merged into Soniox's session config (context,
//   language_hints, enable_endpoint_detection ...; a null value removes the default); --screen-text <file> is used as the screen text read when the shortcut was pressed
//   (split into terms and put into context.terms as the app does, with the pinyin backstop after transcription; the JSON gains screenTerms / backstopSwaps / backstopSegments)
//   Vocabulary: empty by default (debug commands never read the debug build's own vocabulary, see useScratchVocabulary); to send the debug build's vocabulary to recognition as hints, add --use-vocabulary
if args.count >= 3, args[1] == "--cloud-stream" {
    FileHandle.standardError.write(Data((useDebugVocabulary ? "词表：调试版自己的（\(Vocabulary.termsForRecognition.count) 个词，--use-vocabulary）\n"
                                         : "词表：空（调试命令默认不带；要带调试版的词表加 --use-vocabulary）\n").utf8))
    let url = URL(fileURLWithPath: args[2])
    let speed = args.count >= 4 ? Double(args[3]) ?? 1 : 1
    let jsonOut = args.firstIndex(of: "--json").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    if let i = args.firstIndex(of: "--soniox"), i + 1 < args.count {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(args[i + 1].utf8)) as? [String: Any] else {
            print("--soniox 后面要跟一个 JSON 对象"); exit(1)
        }
        CloudTranscriber.debugSonioxConfig = obj
    }
    CloudTranscriber.keepDebugTokens = args.contains("--tokens")
    // --provider soniox|elevenlabs: use only that one (elevenlabs needs the ELEVENLABS_API_KEY environment variable)
    if let i = args.firstIndex(of: "--provider"), i + 1 < args.count {
        guard let p = CloudTranscriber.Provider(rawValue: args[i + 1]) else { print("--provider 只能是 soniox 或 elevenlabs"); exit(1) }
        CloudTranscriber.debugProvider = p
    }
    let sem = DispatchSemaphore(value: 0)
    Task {
        defer { sem.signal() }
        do {
            let samples = try await AudioLoader.loadSamples(from: url)
            var pcm = samples.map { Int16(max(-1, min(1, $0)) * 32_767) }
            let data = Data(bytes: &pcm, count: pcm.count * 2)
            let c = CloudTranscriber(t0: 0)
            // --screen-text <file>: used as the screen text read when the shortcut was pressed; split into terms and put into the stream config as the app does, then the pinyin backstop after transcription
            var screenRead: ScreenContext.Read?
            if let i = args.firstIndex(of: "--screen-text"), i + 1 < args.count {
                let text = (try? String(contentsOfFile: args[i + 1], encoding: .utf8)) ?? ""
                let r = ScreenContext.Read(source: "file", column: [text]).finished()
                screenRead = r
                c.screenContext = ScreenContextRead(ready: r)
                FileHandle.standardError.write(Data("屏幕词（\(r.terms.count) 个）：\(r.terms.joined(separator: " "))\n".utf8))
            }
            c.start()
            var i = 0
            while i < data.count {
                let n = min(3_200, data.count - i)
                c.appendPCM16(data.subdata(in: i..<(i + n)), at: Double(i / 2) / 16_000)
                i += n
                try await Task.sleep(nanoseconds: UInt64(0.1 / speed * 1e9))
            }
            let stop = CACurrentMediaTime()
            let out = await c.finish()
            let latency = CACurrentMediaTime() - stop
            print(String(format: "音频 %.1f 秒，实际上传 %.1f 秒，%.1f 倍速；停止后 %.2f 秒拿到结果%@",
                         Double(samples.count) / 16_000, c.uploadedSeconds, speed, latency,
                         out == nil ? "（失败：\(c.error?.localizedDescription ?? "?")）" : ""))
            for s in out?.segments ?? [] { print(String(format: "  %6.2f-%6.2f  %@", s.start, s.end, s.text)) }
            print("语言:", out?.language ?? "-", "模型:", out?.model ?? "-")
            var backstop: [String: Any] = [:]
            if let screenRead, let out {
                let (fixed, swaps) = PinyinBackstop.apply(out, screenWords: screenRead.backstopWords)
                if !swaps.isEmpty { print("拼音兜底:", swaps.map { "\($0.from)→\($0.to)" }.joined(separator: " ")) }
                backstop = ["screenTerms": screenRead.terms, "screenTermsSent": c.screenStats.sent,
                            "backstopSwaps": swaps.map { ["from": $0.from, "to": $0.to] },
                            "backstopSegments": fixed.segments.map { ["text": $0.text, "start": $0.start, "end": $0.end] }]
            }
            if let jsonOut {
                var obj: [String: Any] = [
                    "ok": out != nil, "error": out == nil ? (c.error?.localizedDescription ?? "?") : NSNull(),
                    "latency": latency, "audioSeconds": Double(samples.count) / 16_000, "speed": speed, "uploadedSeconds": c.uploadedSeconds,
                    "language": out?.language ?? NSNull(), "model": out?.model ?? NSNull(),
                    "segments": (out?.segments ?? []).map { seg -> [String: Any] in
                        var d: [String: Any] = ["text": seg.text, "start": seg.start, "end": seg.end]
                        if let u = seg.unsure { d["unsure"] = u }   // Positions of characters the recognizer wasn't sure about (the pinyin backstop only swaps these)
                        return d
                    }]
                obj.merge(backstop) { a, _ in a }
                if args.contains("--tokens") { obj["tokens"] = c.finalTokens }   // Soniox's final tokens as is (to look at punctuation at pauses, <end>)
                try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]).write(to: URL(fileURLWithPath: jsonOut))
            }
        } catch { print("失败:", error.localizedDescription) }
    }
    sem.wait()
    exit(0)
}

// Debug: local transcription while recording: feed audio to LocalStreamTranscriber at real-time speed and measure how long after stopping the result arrives (the model is loaded first, not timed)
//   SayHere --local-stream <audio/video file> [speed, default 1] [--json <output file>]
if args.count >= 3, args[1] == "--local-stream" {
    let url = URL(fileURLWithPath: args[2])
    let speed = args.count >= 4 ? Double(args[3]) ?? 1 : 1
    let jsonOut = args.firstIndex(of: "--json").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    let sem = DispatchSemaphore(value: 0)
    Task {
        defer { sem.signal() }
        do {
            let samples = try await AudioLoader.loadSamples(from: url)
            let L0 = CACurrentMediaTime()
            _ = try await WhisperHost.shared.get()
            print(String(format: "模型加载 %.1f 秒", CACurrentMediaTime() - L0))
            let c = LocalStreamTranscriber(t0: 0)
            var i = 0
            while i < samples.count {
                let n = min(1_600, samples.count - i)
                c.appendSamples(Array(samples[i..<(i + n)]), at: Double(i) / 16_000)
                i += n
                try await Task.sleep(nanoseconds: UInt64(0.1 / speed * 1e9))
            }
            let stop = CACurrentMediaTime()
            let out = await c.finish { print("…", $0) }
            let latency = CACurrentMediaTime() - stop
            print(String(format: "音频 %.1f 秒，%.1f 倍速；停止后 %.2f 秒拿到结果%@", Double(samples.count) / 16_000, speed, latency,
                         out == nil ? "（失败）" : ""))
            for s in out?.segments ?? [] { print(String(format: "  %6.2f-%6.2f  %@", s.start, s.end, s.text)) }
            print("语言:", out?.language ?? "-")
            if let jsonOut, let out {
                let obj: [String: Any] = ["latency": latency, "language": out.language ?? NSNull(),
                                          "segments": out.segments.map { ["text": $0.text, "start": $0.start, "end": $0.end] }]
                try JSONSerialization.data(withJSONObject: obj).write(to: URL(fileURLWithPath: jsonOut))
            }
        } catch { print("失败:", error.localizedDescription) }
    }
    sem.wait()
    exit(0)
}

// For evals: print what one recording sends to cleanup (JSON): each sentence's time, the raw transcript, the cleaned-up text, and the screen vocabulary (built as the app does)
//   SayHere --polish-input <session dir>
if args.count >= 3, args[1] == "--polish-input" {
    let dir = URL(fileURLWithPath: args[2])
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")),
          let tr = try? JSONDecoder().decode(TranscriptOutput.self, from: data) else { print("读不到 transcript.json"); exit(1) }
    let events = (try? JSONDecoder().decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json")))) ?? []
    let ocr = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
        .compactMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
    let parts = TranscriptPolisher.screenParts(events: events, ocrTexts: ocr, transcript: tr.segments.map { $0.raw ?? $0.text })
    let obj: [String: Any] = [
        "language": tr.language ?? NSNull(), "model": tr.model ?? NSNull(), "polishModel": tr.polishModel ?? NSNull(),
        // Like the app, keep only the relevant screenshot text; screenFull is unfiltered (the old approach), for eval comparisons
        "screen": parts.text, "screenFull": TranscriptPolisher.capped(parts.structLines + parts.ocrLines, limit: 2500),
        "segments": tr.segments.map { ["start": $0.start, "end": $0.end, "raw": $0.raw ?? $0.text, "text": $0.text] }]
    let out = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    FileHandle.standardOutput.write(out)
    exit(0)
}

// Debug: the screen text sent with cleanup keeps only the screenshot-text lines related to what was said (ScreenFilter). First runs a set of built-in examples (no network, no recordings read);
// given reference results (JSON written by the eval script), also compares line by line against the real recordings in the eval set:
// the structured lines and screenshot-text lines rebuilt the app's way, the lines kept after filtering, and the final text sent must all match the reference implementation exactly
//   SayHere --screen-filter-check [reference.json]
// Debug: wait a few seconds (switch to the app to look at, click into the input field), then read the screen text that pressing the shortcut would read; prints where it read from, how long it took and the terms extracted (printed locally only)
//   SayHere --screen-read [seconds to wait, default 3] [--pid <pid>: read this app whether or not it's frontmost (for timing; a background app's focus may be off)]
if args.count >= 2, args[1] == "--screen-read" {
    let delay = args.count >= 3 ? Double(args[2]) ?? 3 : 3
    Thread.sleep(forTimeInterval: delay)
    let pidArg = args.firstIndex(of: "--pid").flatMap { $0 + 1 < args.count ? pid_t(args[$0 + 1]) : nil }
    let front = pidArg.flatMap { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
    // --survey: walk this app's main-window accessibility tree the way the screen read asks (ScreenContext.node) (at most 3,000 elements, 3 seconds), counting how many weren't answered (failed),
    // how many were incomplete (partial), and with which errors. --enable: turn the web tree on first if it was off (as while recording), walk it at 0, 0.5, 1 and 2 seconds, and turn it back off afterwards
    if args.contains("--survey"), let pid = front?.processIdentifier {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var turnedOn = false
        if args.contains("--enable") {
            var cur: AnyObject?
            AXUIElementCopyAttributeValue(app, "AXManualAccessibility" as CFString, &cur)
            if (cur as? Bool) != true { turnedOn = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success }
        }
        let start = CACurrentMediaTime()
        for at in (args.contains("--enable") ? [0.0, 0.5, 1.0, 2.0] : [0.0]) {
            while CACurrentMediaTime() - start < at { Thread.sleep(forTimeInterval: 0.02) }
            var win: AnyObject?
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win)
            if win == nil { AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &win) }
            guard let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() else { print(String(format: "%.1fs 没有窗口", at)); continue }
            var queue = [w as! AXUIElement], seen = 0, failed = 0, partial = 0, secure = 0
            var codes: [Int32: Int] = [:], protectedCodes: [Int32: Int] = [:]
            let t = CACurrentMediaTime()
            while !queue.isEmpty, seen < 3_000, CACurrentMediaTime() - t < 3 {
                let n = ScreenContext.node(queue.removeFirst())
                seen += 1
                if n.failed { failed += 1 }
                if n.partial { partial += 1 }
                if n.secure { secure += 1 }
                if let e = n.error { codes[e.rawValue, default: 0] += 1 }
                if let e = n.protectedAnswer { protectedCodes[e.rawValue, default: 0] += 1 }
                if !n.failed { queue += n.kids }
            }
            print(String(format: "%.1fs: %d 个节点 %.0f ms，没问清 %d，不全 %d，密码框 %d，错误 %@；AXProtectedContent 答 %@", at, seen,
                         (CACurrentMediaTime() - t) * 1000, failed, partial, secure,
                         codes.isEmpty ? "无" : codes.map { "\($0.key)×\($0.value)" }.joined(separator: " "),
                         protectedCodes.isEmpty ? "值" : protectedCodes.map { "\($0.key)×\($0.value)" }.joined(separator: " ")))
        }
        // exit skips defer: turn it back off here
        if turnedOn { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse) }
        var after: AnyObject?
        AXUIElementCopyAttributeValue(app, "AXManualAccessibility" as CFString, &after)
        print("开过网页树：\(turnedOn)；现在 AXManualAccessibility = \(after.map { "\($0)" } ?? "nil")")
        exit(0)
    }
    // --times N: read N times in a row in the same process (the first loads the system's text-recognition model; after one recording in the app, it runs at the later speed)
    let times = args.firstIndex(of: "--times").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 1
    for _ in 1..<max(1, times) { print("  预读", ScreenContext.read(front: front, started: CACurrentMediaTime()).readMs, "ms") }
    let r = ScreenContext.read(front: front, started: CACurrentMediaTime())
    print("App:", front?.bundleIdentifier ?? "-", " 来源:", r.source, r.reason.map { "（\($0)）" } ?? "", " 读了", r.readMs, "ms")
    print("  窗口标题 \(r.title?.count ?? 0) 字，选中 \(r.selected?.count ?? 0) 字，光标前后 \(r.caret?.count ?? 0) 字，上方那一栏 \(r.column.joined().count) 字，截图识别 \(r.ocr.joined().count) 字")
    print("  词（\(r.terms.count) 个）：", r.terms.joined(separator: " "))
    exit(0)
}

// Self-check: screen read when the shortcut is pressed → term extraction, merging into the stream config, the fallback when waiting, the pinyin backstop after stopping (no network, no screen read, doesn't touch the vocabulary)
if args.count >= 2, args[1] == "--screen-context-check" {
    var failed = 0, total = 0
    func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        total += 1
        if !ok { failed += 1 }
        print(ok ? "✓" : "✗", name, ok ? "" : detail())
    }
    func terms(_ s: String...) -> [String] { ScreenContext.terms(from: s) }

    // Term extraction: a message the user is replying to, written after five real error cases, must yield the right words
    var t = terms("你先发邮件问一下也可以")
    check(t.contains("问一下") && t.contains("邮件"), "cb47：问|一下 拼回“问一下”（不然会听成“炖一下”）", "\(t)")
    t = terms("转写改用本机，结果先存一份草稿")
    check(t.contains("本机") && t.contains("转写"), "fa3g / zbqu：有“本机”（不然听成“本期”“本金”）", "\(t)")
    t = terms("部署前记得在 Vercel 里加 Groq 密钥")
    check(t.contains("密钥") && t.contains("Vercel") && t.contains("Groq"), "n7uw：有“密钥”和英文名字", "\(t)")
    t = terms("0.6 版本先给内测用户试一下，稳定后再全量。")
    check(t.contains("内测") && t.contains("全量"), "356r：有“内测”", "\(t)")
    check(!t.contains("一下") && !t.contains("0.6") && !t.contains("的"), "虚词、数字不放", "\(t)")
    t = terms("问题是否解决了", "现在在临时数据库里")
    check(!t.contains("了是否") && !t.contains("在临时") && t.contains("临时"), "虚字打头的单字不和后面的词拼", "\(t)")
    t = terms("试着划选这句话里的几个字就行")
    check(t.contains("划选") && !t.contains("里的") && !t.contains("个字") && !t.contains("试着"), "整句拆成单字时，带虚字的两个字不拼", "\(t)")
    // Japanese, deduplication, most frequent first
    t = terms("明日の会議資料を確認してください", "会議は午後です")
    check(t.first == "会議" && t.contains("資料"), "日文按日文分词；出现两次的“会議”排第一", "\(t)")
    t = terms("Supabase supabase SUPABASE Postgres")
    check(t == ["Supabase", "Postgres"], "不分大小写去重，留第一次的写法", "\(t)")
    // No keys, IDs, long numbers, URLs, emails or paths
    t = terms("token sk-proj-a8F3kd92LmQ7x 验证码 482913 订单 PROJ-12345 电话 13800138000 https://example.com/a?b=1 me@example.com ~/Documents/plan.md 密码 P4ssw0rd 2026 年")
    let leaked = ["a8F3kd92LmQ7x", "482913", "12345", "13800138000", "example", "me@example.com", "Documents", "P4ssw0rd", "2026"]
        .filter { bad in t.contains { $0.contains(bad) } }
    check(leaked.isEmpty && t.contains("验证码"), "像密钥、编号、长数字、网址、邮箱、路径的都不放", "漏了 \(leaked)，\(t)")
    // Keys and passwords without digits: the whole string is removed before word splitting (splitting cuts at / + - _, and the pieces alone don't look like one)
    t = terms("恢复码 abcd-efgh-ijkl-mnop 密钥 sk-proj-AbCdEfGhIjKlMnOpQrSt 密码 kXpQrTzWmB 令牌 dGhpcyBpcyBzZWNyZXQ= 还有 Gh_AbcdEfghIjklMnopQrst")
    let fragments = ["abcd", "efgh", "ijkl", "mnop", "AbCdEfGhIjKlMnOpQrSt", "kXpQrTzWmB", "dGhpcyBpcyBzZWNyZXQ", "proj", "AbcdEfghIjklMnopQrst"]
        .filter { bad in t.contains { $0.lowercased().contains(bad.lowercased()) } }
    check(fragments.isEmpty && t.contains("恢复") && t.contains("密钥"), "不带数字的密钥、恢复码、大小写乱跳的密码：整串连碎片都不放", "漏了 \(fragments)，\(t)")
    t = terms("GitHub iPhone OpenAI macOS YouTube McDonald ScreenContext")
    check(["GitHub", "iPhone", "OpenAI", "YouTube", "McDonald", "ScreenContext"].allSatisfy(t.contains), "驼峰写的产品名照留", "\(t)")
    // Length: 2-6 Chinese characters, Latin ≤30
    t = terms("中华人民共和国国务院 \(String(repeating: "x", count: 31)) ab")
    check(!t.contains("中华人民共和国国务院") && !t.contains(where: { $0.count > 30 }) && t.contains("ab"), "太长的不放", "\(t)")
    // Cap
    t = ScreenContext.terms(from: [(0..<300).map { "Word\(String(UnicodeScalar(65 + $0 % 26)!))\(String(UnicodeScalar(97 + $0 / 26 % 26)!))x" }.joined(separator: " ")])
    check(t.count == 100, "最多 100 个", "\(t.count)")

    // Merged into the stream config: with no screen terms, exactly as before; vocabulary first, screen terms after, deduplicated case-insensitively
    func ctxTerms(_ c: [String: Any]) -> [String]? { (c["context"] as? [String: Any])?["terms"] as? [String] }
    var c = CloudTranscriber.sonioxConfig(model: "stt-rt-v6", vocabulary: [], screen: [])
    check(c["context"] == nil && c.count == 5, "没词表、没屏幕词：没有 context（和以前一样）", "\(c)")
    c = CloudTranscriber.sonioxConfig(model: "stt-rt-v6", vocabulary: ["Say Here", "Soniox"], screen: [])
    check(ctxTerms(c) == ["Say Here", "Soniox"], "只有词表：和以前一样", "\(c)")
    c = CloudTranscriber.sonioxConfig(model: "stt-rt-v6", vocabulary: ["Soniox"], screen: ["soniox", "内测", "本机"])
    check(ctxTerms(c) == ["Soniox", "内测", "本机"], "词表在前，屏幕词接在后面、去重", "\(c)")

    let longVocab = (0..<400).map { "术语\($0)号很长的一个词条名字" }
    let capped = ScreenContext.merged(vocabulary: longVocab, screen: ["内测"])
    check(capped.count == longVocab.count, "词表已经很长：屏幕词不加，免得超过 Soniox 的 context 上限", "\(capped.count)")

    // The fallback when waiting: if the read is slow, don't wait (returns nil when time's up and the config is sent as is); if it's fast, use it
    let slow = ScreenContextRead(keyDown: CACurrentMediaTime()) { Thread.sleep(forTimeInterval: 1.2); return ScreenContext.Read(source: "ax", terms: ["慢"]) }
    var t0 = CACurrentMediaTime()
    let late = slow.wait(until: slow.keyDown + 0.3)
    var waited = CACurrentMediaTime() - t0
    check(late == nil && waited < 0.6, "读得慢：到点就不等了（等了 \(Int(waited * 1000)) ms）", "\(String(describing: late))")
    let afterwards = slow.wait(until: CACurrentMediaTime() + 2)
    check(afterwards?.terms == ["慢"], "晚到的结果停止后还拿得到（拼音兜底用）", "\(String(describing: afterwards))")
    let fast = ScreenContextRead(keyDown: CACurrentMediaTime()) { ScreenContext.Read(source: "ax", terms: ["快"]) }
    t0 = CACurrentMediaTime()
    let got = fast.wait(until: fast.keyDown + ScreenContext.configDeadline)
    waited = CACurrentMediaTime() - t0
    check(got?.terms == ["快"] && waited < 0.4, "读得快：读完就用", "\(String(describing: got))")
    // The wait the stream config goes through (CloudTranscriber.awaitScreen): no screen read calls back nil at once; a slow read calls back nil when time's up; a fast read calls back with the result
    func awaited(_ ctx: ScreenContextRead?) -> (ScreenContext.Read?, Double) {
        let sem = DispatchSemaphore(value: 0), box = NSLock()
        var r: ScreenContext.Read?
        let s0 = CACurrentMediaTime()
        CloudTranscriber.awaitScreen(ctx) { v in box.withLock { r = v }; sem.signal() }
        _ = sem.wait(timeout: .now() + 3)
        return (box.withLock { r }, CACurrentMediaTime() - s0)
    }
    var (aw, secs) = awaited(nil)
    check(aw == nil && secs < 0.05, "开流：没有读屏（本机转写、读不了）当场发配置", "\(secs)")
    (aw, secs) = awaited(ScreenContextRead(keyDown: CACurrentMediaTime()) { Thread.sleep(forTimeInterval: 2); return ScreenContext.Read(source: "ax", terms: ["慢"]) })
    check(aw == nil && secs >= ScreenContext.configDeadline - 0.05 && secs < ScreenContext.configDeadline + 0.3,
          "开流：读得慢，等到按下后 0.7 秒就发（不带屏幕词）", "\(secs) \(String(describing: aw))")
    (aw, secs) = awaited(ScreenContextRead(keyDown: CACurrentMediaTime()) { Thread.sleep(forTimeInterval: 0.1); return ScreenContext.Read(source: "ax", terms: ["快"]) })
    check(aw?.terms == ["快"] && secs < 0.5, "开流：读完就发（带屏幕词）", "\(secs)")
    // Nothing read → same as before: with source none, no terms are added
    let none = ScreenContext.Read.none("search")
    check(none.pieces.isEmpty && none.terms.isEmpty, "读不到（搜索框等）：没有词、没有文字给兜底")

    // Places not read
    check(ScreenContext.isSearchField(role: "AXTextField", subrole: "AXSearchField", labels: []), "子角色是搜索框")
    check(ScreenContext.isSearchField(role: "AXTextField", subrole: nil, labels: ["搜索 (⌘K)"]), "占位字写着“搜索”")
    check(!ScreenContext.isSearchField(role: "AXTextArea", subrole: nil, labels: ["Message #general", "Reply…"]), "聊天输入框不算搜索框")
    check(ScreenContext.isSecure(role: "AXTextField", subrole: "AXSecureTextField", protected: false)
          && ScreenContext.isSecure(role: "AXTextArea", subrole: nil, protected: true), "密码框、受保护内容")
    check(ScreenContext.isPasswordManager("com.1password.1password") && ScreenContext.isPasswordManager("com.bitwarden.desktop")
          && ScreenContext.isPasswordManager("com.apple.Passwords") && !ScreenContext.isPasswordManager("com.tinyspeck.slackmacgap"),
          "密码管理器按 bundle ID 认")
    check(ScreenContext.isRemoteScreen("com.parallels.desktop.console") && ScreenContext.isRemoteScreen("com.microsoft.rdc.macos")
          && !ScreenContext.isRemoteScreen("com.tencent.xinWeChat"), "虚拟机、远程桌面不截图")
    check(ScreenContext.looksLikeSignIn("微信登录") && ScreenContext.looksLikeSignIn("Sign in to Slack") && !ScreenContext.looksLikeSignIn("Weixin"),
          "像登录窗口的标题不截图")
    // When to take a screenshot: the input field's position is known, the walk up completed, no password field or other input field seen, the title doesn't look like a sign-in page
    check(ScreenContext.ocrAllowed(inputKnown: true, walkComplete: true, sawSecure: false, signInTitle: false), "都满足：可以截图")
    check(!ScreenContext.ocrAllowed(inputKnown: true, walkComplete: true, sawSecure: true, signInTitle: false), "看到密码框 / 别的输入框：不截")
    check(!ScreenContext.ocrAllowed(inputKnown: true, walkComplete: false, sawSecure: false, signInTitle: false), "没走完（超时、节点太多）：不截")
    check(!ScreenContext.ocrAllowed(inputKnown: false, walkComplete: true, sawSecure: false, signInTitle: false), "不知道输入框在哪：不截")
    check(!ScreenContext.ocrAllowed(inputKnown: true, walkComplete: true, sawSecure: false, signInTitle: true), "登录页：不截")
    // With no focused element: only apps on the list (WeChat) get a screenshot; Chromium / Electron never do
    check(ScreenContext.noFocusOCRAllowed(bundleID: "com.tencent.xinWeChat", chromium: false), "微信：没有焦点也猜聊天那一栏截")
    check(!ScreenContext.noFocusOCRAllowed(bundleID: "com.tencent.xinWeChat", chromium: true), "Chromium 内核的不截（网页版密码库、远程桌面）")
    check(!ScreenContext.noFocusOCRAllowed(bundleID: "com.google.Chrome", chromium: true)
          && !ScreenContext.noFocusOCRAllowed(bundleID: "com.example.unknown", chromium: false), "别的 App 没有焦点：不截")

    // Which region to capture
    let win = CGRect(x: 0, y: 0, width: 1200, height: 900)
    var reg = ScreenContext.ocrRegion(input: CGRect(x: 400, y: 800, width: 600, height: 40), window: win)
    check(reg == CGRect(x: 360, y: 200, width: 680, height: 600), "聊天：输入框上方那一栏，往上 600pt", "\(String(describing: reg))")
    reg = ScreenContext.ocrRegion(input: CGRect(x: 100, y: 100, width: 800, height: 700), window: win)
    check(reg == CGRect(x: 100, y: 100, width: 800, height: 700), "文档：输入框本身", "\(String(describing: reg))")
    reg = ScreenContext.ocrRegion(input: nil, window: win)
    check(reg != nil && reg!.minX > 300 && reg!.maxY < 700, "没有输入框位置（微信）：右边那一栏、输入框之上", "\(String(describing: reg))")
    check(ScreenContext.ocrRegion(input: CGRect(x: 400, y: 20, width: 600, height: 30), window: win) == nil, "输入框在最上面：上方没东西可截")
    check(ScreenContext.isAbove(CGRect(x: 420, y: 700, width: 300, height: 20), input: CGRect(x: 400, y: 800, width: 600, height: 40), window: win)
          && !ScreenContext.isAbove(CGRect(x: 0, y: 700, width: 200, height: 20), input: CGRect(x: 400, y: 800, width: 600, height: 40), window: win),
          "上方那一栏：同一栏的算，侧栏的不算")

    // Pinyin backstop (only swaps characters the recognizer wasn't sure about: unsure)
    // unsure: the characters the recognizer wasn't sure about (the position of their first occurrence in text); when testing a "don't swap" rule, mark the word under test, to confirm it's the rule that blocks it, not the confidence
    func positions(_ text: String, _ part: String) -> [Int] {
        guard let r = text.range(of: part) else { return [] }
        let from = text.distance(from: text.startIndex, to: r.lowerBound)
        return Array(from..<(from + part.count))
    }
    func fixed(_ text: String, unsure: String, _ screen: String...) -> String {
        PinyinBackstop.fix(text, unsure: positions(text, unsure), index: PinyinBackstop.index(ScreenContext.backstopWords(from: screen))).0
    }
    var f = fixed("我记得上周是不是已经发过你迷药？", unsure: "迷", "部署前记得在 Vercel 里加 Groq 密钥")
    check(f.contains("密钥") && !f.contains("迷药"), "n7uw：迷药 → 密钥（“迷”置信度低）", f)
    f = fixed("我记得上周是不是已经发过你迷药？", unsure: "记", "部署前记得在 Vercel 里加 Groq 密钥")
    check(f.contains("迷药"), "识别器对那几个字有把握：不换", f)
    f = PinyinBackstop.fix("给过你迷药", unsure: nil, index: PinyinBackstop.index(["密钥"])).0
    check(f == "给过你迷药", "没有置信度（本机转写）：不换", f)
    f = fixed("那个按钮在哪", unsure: "那个", "哪个按钮")
    check(f == "那个按钮在哪", "常用词不换（那个 / 哪个）", f)
    f = fixed("一次点完", unsure: "一次", "依次点击")
    check(f == "一次点完", "常用词不换（一次 / 依次）", f)
    f = fixed("我们先看本期的数据", unsure: "本期", "本期报告和本期数据")
    check(f == "我们先看本期的数据", "转写里的词屏幕上也有：不换", f)
    f = fixed("今天天气不错", unsure: "天气", "部署前记得在 Vercel 里加 Groq 密钥")
    check(f == "今天天气不错", "无关的屏幕文字：一字不改", f)
    let ambiguous = PinyinBackstop.index(["时代", "实代", "试代"])
    var pyk = PinyinBackstop.Pinyin(); check(ambiguous.byKey[pyk.key("时代")] == nil, "同一个读音屏幕上有两种写法：不换", "\(ambiguous.byKey)")
    f = fixed("这是我们的方案", unsure: "这是", "这时候再看")
    check(f == "这是我们的方案", "单字虚字不拼（这|是 不会变成“这时”）", f)
    f = fixed("他说是硕士吗", unsure: "说是", "硕士论文")
    check(f == "他说是硕士吗", "说是 不会变成“硕士”", f)
    f = fixed("鍵をください", unsure: "鍵", "密钥")
    check(f == "鍵をください", "日文不做拼音兜底", f)
    // Traditional Chinese and Japanese on screen
    f = fixed("把资料和设计发我", unsure: "资料", "請把資料和設計發給我")
    check(f == "把资料和设计发我", "屏幕是繁体、转写是简体的同一个词：不换成繁体", f)
    check(ScreenContext.backstopWords(from: ["請把資料發給我"]).contains("资料"), "繁体屏幕词折成简体")
    check(ScreenContext.backstopWords(from: ["明日の会議資料を確認してください"]).isEmpty, "带假名的屏幕行（日文）不进兜底")
    f = fixed("請把資料發給我", unsure: "資料", "资料")
    check(f == "請把資料發給我", "转写是繁体：整句不做", f)
    // Polyphonic characters, common phrases
    f = fixed("我们回到中心", unsure: "中心", "重新开始")
    check(f == "我们回到中心", "多音字（重新 按单字读音和 中心 一样）：不换", f)
    f = fixed("这个很重要", unsure: "重要", "中药")
    check(f == "这个很重要", "常用词组（重要 / 中药）：不换", f)
    f = fixed("这个设计不错", unsure: "设计", "涉及")
    check(f == "这个设计不错", "常用词组（设计 / 涉及）：不换", f)
    f = fixed("迷路了，给过你迷药", unsure: "迷路", "加 Groq 密钥")
    check(f == "迷路了，给过你迷药", "没把握的字要在被换的那个词里（“迷路”的迷没把握，不换后面的“迷药”）", f)
    check(PinyinBackstop.fix("迷路了，给过你迷药", unsure: [7], index: PinyinBackstop.index(["密钥"])).0 == "迷路了，给过你密钥",
          "按位置：只换含没把握的那个字的词")
    // Screen words that are already Simplified are swapped in as is (显著 doesn't become 显着)
    check(ScreenContext.backstopWords(from: ["效果显著"]).contains("显著") && PinyinBackstop.spelling("資料") == "资料" && PinyinBackstop.spelling("显著") == "显著",
          "屏幕词的写法：繁体折成简体，简体照原样", "\(ScreenContext.backstopWords(from: ["效果显著"]))")
    var tr = TranscriptOutput(language: "zh", model: "test", prompt: nil,
                              segments: [SpeechSegment(start: 0, end: 1, text: "给过你迷药", unsure: [3]), SpeechSegment(start: 1, end: 2, text: "你看看有没有加过")])
    let (out, swaps) = PinyinBackstop.apply(tr, screenWords: ScreenContext.backstopWords(from: ["加 Groq 密钥"]))
    check(out.segments[0].text == "给过你密钥" && out.segments[1].text == "你看看有没有加过" && swaps == [.init(from: "迷药", to: "密钥")],
          "整段：只改对的那句，记下换了什么", "\(out.segments.map(\.text)) \(swaps)")
    check(out.segments[0].raw == "给过你迷药" && out.segments[1].raw == nil, "换过字的句子记着识别原文（raw），没换的不动", "\(out.segments.map(\.raw))")
    tr.segments = []
    check(PinyinBackstop.apply(tr, screenWords: []).0.segments.isEmpty, "没有屏幕文字：不动")
    // Soniox tokens → positions of the "unsure characters" in the sentence (if the field names or the threshold change, the backstop silently stops working; this must catch that)
    func tok(_ t: String, _ c: Double?, _ ms: Double) -> [String: Any] {
        var d: [String: Any] = ["text": t, "start_ms": ms, "end_ms": ms + 100, "is_final": true]
        if let c { d["confidence"] = c }
        return d
    }
    var segs = CloudTranscriber.segmentsForCheck([tok("我", 0.99, 0), tok("记", 0.98, 100), tok("得", 0.97, 200), tok("给", 0.99, 300), tok("过", 0.99, 400),
                                                  tok("你", 0.99, 500), tok("迷", 0.47, 600), tok("药", 0.92, 700), tok("？", 0.99, 800)])
    check(segs.count == 1 && segs[0].text == "我记得给过你迷药？" && segs[0].unsure == [6], "低置信度的“迷”记成第 7 个字（位置 6）",
          "\(segs.map { ($0.text, $0.unsure as Any) })")
    let fixedSeg = PinyinBackstop.apply(TranscriptOutput(language: "zh", model: "t", prompt: nil, segments: segs),
                                        screenWords: ScreenContext.backstopWords(from: ["加 Groq 密钥"])).0.segments.first?.text
    check(fixedSeg == "我记得给过你密钥？", "从 token 一路到兜底：迷药 → 密钥", fixedSeg ?? "-")
    segs = CloudTranscriber.segmentsForCheck([tok("Hello", 0.99, 0), tok(" wor", 0.5, 100), tok("ld", 0.99, 200), tok("。", 0.99, 300),
                                              tok("然后", 0.99, 1500), tok("本", 0.6, 1600), tok("期", 0.99, 1700)])
    check(segs.count == 2 && segs[0].unsure == [6, 7, 8] && segs[1].text == "然后本期" && segs[1].unsure == [2],
          "英文 token 拼进词、两句分开：位置各按自己那一句算", "\(segs.map { ($0.text, $0.unsure as Any) })")
    segs = CloudTranscriber.segmentsForCheck([tok("给", nil, 0), tok("过", nil, 100), tok("迷", nil, 200), tok("药", nil, 300)])
    check(segs.first?.unsure == nil, "token 没有置信度：不标（兜底不做）", "\(segs.map { $0.unsure as Any })")
    // Old transcript.json: unsure in a different format still reads fine
    let oldJSON = #"{"start":0,"end":1,"text":"给过你迷药","unsure":"迷"}"#
    let decoded = try? JSONDecoder().decode(SpeechSegment.self, from: Data(oldJSON.utf8))
    check(decoded?.text == "给过你迷药" && decoded?.unsure == nil, "旧格式的 unsure 读不出来就当没有，整句照样读出来")
    let roundTrip = try? JSONDecoder().decode(SpeechSegment.self, from: JSONEncoder().encode(SpeechSegment(start: 0, end: 1, text: "迷药", raw: "x", unsure: [0])))
    check(roundTrip?.unsure == [0] && roundTrip?.raw == "x", "unsure、raw 存了能读回来")
    // Traditional to Simplified: words that use "著" in Simplified Chinese stay, and the Traditional particle "著" is still converted
    check(Transcriber.simplified("效果显著") == "效果显著" && Transcriber.simplified("他是著名作家") == "他是著名作家",
          "繁转简：显著、著名 不变成 显着、着名", Transcriber.simplified("效果显著"))
    check(Transcriber.simplified("我看著他說話") == "我看着他说话" && Transcriber.simplified("效果顯著") == "效果显著",
          "繁转简：看著 → 看着，顯著 → 显著", Transcriber.simplified("我看著他說話") + " " + Transcriber.simplified("效果顯著"))
    // "著": kept when it's part of a word; converted to "着" after verbs that usually take "着" and across word boundaries (same in Traditional and Simplified sentences)
    func zhuCheck(_ pairs: [(String, String)], _ name: String) {
        let got = pairs.map { Transcriber.simplified($0.0) }
        let bad = zip(pairs, got).filter { $0.0.1 != $0.1 }.map { "\($0.0.0)→\($0.1)（应为 \($0.0.1)）" }
        check(bad.isEmpty, name, bad.joined(separator: "，"))
    }
    zhuCheck([("這位著名作家", "这位著名作家"), ("這部著作很重要", "这部著作很重要"), ("台灣著名歌手", "台湾著名歌手"), ("這是一部名著", "这是一部名著"),
              ("兩人合著的書", "两人合著的书"), ("他著有三本書", "他著有三本书"), ("效果顯著", "效果显著"), ("魯迅所著的小說", "鲁迅所著的小说")],
             "繁体：著名、著作、名著、合著、著有、所著、顯著 留着“著”")
    zhuCheck([("这位著名作家", "这位著名作家"), ("这部著作很重要", "这部著作很重要"), ("台湾著名歌手", "台湾著名歌手"), ("这是一部名著", "这是一部名著"),
              ("两人合著的书", "两人合著的书"), ("他著有三本书", "他著有三本书"), ("效果显著", "效果显著"), ("鲁迅所著的小说", "鲁迅所著的小说"),
              ("世界名著", "世界名著"), ("他的新著", "他的新著")],
             "简体：同样的词留着“著”（效果显著 不变成 显着）")
    zhuCheck([("寫著名字", "写着名字"), ("看著作業", "看着作业"), ("配合著音樂", "配合着音乐"), ("上面寫著名字", "上面写着名字"),
              ("重新著手處理", "重新着手处理"), ("莫名著急起來", "莫名着急起来"), ("看著有點累", "看着有点累"), ("我一直看著他們", "我一直看着他们"),
              ("睡著了沒", "睡着了没"), ("飛機著陸了", "飞机着陆了")],
             "繁体：动作动词后面、跨词、不成词的“著”是助词，转成“着”")
    zhuCheck([("等著名景點", "等著名景点"), ("擁有著作權", "拥有著作权"), ("向著名作家學習", "向著名作家学习"),
              ("對著作品說話", "对著作品说话"), ("跟著有人來", "跟著有人来")],
             "繁体：有、等、向、對、跟 后面的 著名 / 著作 / 著有 留着“著”（對著作品、跟著有人 这种少见的跨词也留着）")
    zhuCheck([("故宫长城等著名景点", "故宫长城等著名景点"), ("中国有著名的长城", "中国有著名的长城"), ("拥有著作权", "拥有著作权"),
              ("有著作权", "有著作权"), ("向著名作家学习", "向著名作家学习"), ("对著名品牌", "对著名品牌"), ("为著名歌手", "为著名歌手"),
              ("跟著名导演合作", "跟著名导演合作")],
             "简体：成词的 著名 / 著作 留着“著”，不看前面的动词")
    zhuCheck([("睡著了", "睡着了"), ("看著他", "看着他"), ("我一直看著", "我一直看着"), ("著急死了", "着急死了"), ("重新著手", "重新着手"),
              ("著陆", "着陆"), ("配合著音乐", "配合着音乐"), ("莫名著急", "莫名着急")],
             "只有“著”是繁体的短句（本机 Whisper 常给）：不成词的“著”转成“着”")
    // Known trade-off: when only "著" is Traditional and an action verb in front happens to form 著名 / 著作 with it, we can't tell whether it's the particle, so "著" stays
    zhuCheck([("我拿著名片", "我拿著名片"), ("她穿著名牌", "她穿著名牌"), ("我看著作业", "我看著作业"), ("写著名字", "写著名字")],
             "已知的取舍：我拿著名片、她穿著名牌、我看著作业 留着“著”")
    check(PinyinBackstop.fold("著手") == "着手" && PinyinBackstop.fold("显著") == "显著", "兜底折字和转写用同一套：著手 → 着手，显著 不变")
    zhuCheck([("《呐喊》鲁迅著", "《呐喊》鲁迅著"), ("鲁迅 著", "鲁迅 著"), ("《吶喊》魯迅著", "《呐喊》鲁迅著"), ("魯迅 著", "鲁迅 著"),
              ("效果顯著，大家都看著", "效果显著，大家都看着")],
             "署名“鲁迅著”留着（繁体、简体），繁体句末的“看著”照样转")
    // A Simplified sentence containing "显著": still treated as Simplified, and the unsure characters still get the backstop
    f = fixed("这个迷药效果显著", unsure: "迷", "加 Groq 密钥")
    check(f == "这个密钥效果显著", "句子里有“显著”（折繁转简后不变）：照样换", f)

    // Saving and loading .screen-context.json
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-screen-check-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let saved = ScreenContext.Read(source: "ax", title: "和小王的对话", selected: "选中的一段话", caret: "光标前后的字",
                                   column: ["部署前记得在 Vercel 里加 Groq 密钥"]).finished()
    saved.save(in: dir)
    let loaded = ScreenContext.Read.load(in: dir)
    let file = (try? String(contentsOf: dir.appendingPathComponent(ScreenContext.Read.fileName), encoding: .utf8)) ?? ""
    check(loaded?.terms == saved.terms && loaded?.backstopWords == saved.backstopWords && !saved.terms.isEmpty,
          "录制文件夹里存一份筛过的词，重新转写时读回来")
    check(!file.contains("部署前记得在") && !file.contains("小王的对话") && !file.contains("选中的一段话") && loaded?.pieces.isEmpty == true,
          "存下来的只有词，没有原文（标题、选中的、光标前后、上方那一栏）", file)
    try? FileManager.default.removeItem(at: dir)

    print("\(total - failed)/\(total) 通过")
    exit(failed == 0 ? 0 : 1)
}

if args.count >= 2, args[1] == "--screen-filter-check" {
    var failed = 0, total = 0
    func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        total += 1
        if !ok { failed += 1 }
        print(ok ? "✓" : "✗", name, ok ? "" : detail())
    }
    func kept(_ ocr: [String], _ transcript: String) -> [String] { ScreenFilter.filter(ocr, transcript: transcript).keptLines }
    func event(window: String? = nil, element: String? = nil, selected: String? = nil) -> InputEvent {
        var e = InputEvent(kind: .click, t: 0, x: 0.5, y: 0.5)
        e.window = window; e.element = element; e.selectedText = selected
        return e
    }
    // Latin-script words
    var k = kept(["GLM-4 model card", "GLM pricing", "Settings"], "我们看一下 GLM 的结果")
    check(k == ["GLM-4 model card"], "一样的词只留第一行（够看出写法），无关的行去掉", "\(k)")
    k = kept(["Wispr Flow", "Open Wispr", "Wispr settings", "Quit Wispr", "Help"], "用 Whisper 做对比")
    check(k == ["Wispr Flow", "Open Wispr", "Wispr settings"], "去掉元音一样（Wispr / Whisper）算相近，相近的最多留 3 行", "\(k)")
    k = kept(["Superbase docs", "Supabase", "Postgres"], "把数据放到 super base 里")
    check(k == ["Superbase docs", "Supabase"], "相邻两个词连起来也算（super base → Superbase），拼写差两个以内的长词算相近（Supabase）", "\(k)")
    k = kept(["Cursr", "Cursor IDE"], "在 Cursor 里打开")
    check(k == ["Cursr", "Cursor IDE"], "五个字母差一个算相近（Cursr），一样的照留", "\(k)")
    k = kept(["the and for", "abc"], "the abc and for")
    check(k == ["the and for", "abc"], "三个字的词也比（只要一样）", "\(k)")
    k = kept(["Aiden", "Aidan"], "问一下 Adam")
    check(k.isEmpty, "四个字母的词不按拼写相近算（Adam / Aidan 都不留）", "\(k)")
    // Chinese characters
    k = kept(["顶栏设置", "顶栏图标", "菜单"], "顶栏的按钮点不动")
    check(k == ["顶栏设置"], "两个字一样：只留第一行", "\(k)")
    k = kept(["顶栏设置", "顶栏图标", "顶栏颜色", "顶栏大小"], "顶蓝的按钮点不动")
    check(k == ["顶栏设置", "顶栏图标", "顶栏颜色"], "读音一样、字不一样（顶蓝 / 顶栏）算相近，最多 3 行", "\(k)")
    k = kept(["剪贴板历史", "粘贴"], "先放到剪切版里")
    check(k == ["剪贴板历史"], "三个字头尾读音一样（剪切版 / 剪贴板）算相近", "\(k)")
    k = kept(["我们的产品", "可以试试"], "我们觉得可以")
    check(k.isEmpty, "常用词（我们、可以）、带虚字的两个字不算", "\(k)")
    // Two-character near-homophones (2026-11-25, 6 eval cases, sentences reworded): one line of screenshot text, no structured lines
    for (said, line, keep, why) in [
        ("要是本期的模型还没下载完怎么办？", "转写改用本机，结果先存一份草稿", true, "本期 / 本机：第一个字一样，第二个字韵母一样（i）"),
        ("失败的话会退回到本金的方案吗？", "转写改用本机，结果先存一份草稿", true, "本金 / 本机：声母一样（j）"),
        ("我记得上周是不是已经发过你迷药？", "部署前记得在 Vercel 里加 Groq 密钥", true, "迷药 / 密钥：拼音一样（原来的规则）"),
        ("那就炖一下。", "你先发邮件问一下也可以", false, "炖 / 问不同音、“一”是虚字：筛选管不到"),
        ("这个功能的名字帮我改成英文的", "这个功能是用 TypeLess 做的，你看一下", false, "“能”是虚字，虚字表不改"),
        ("今天先这样吧。", "本期更新内容", false, "转写里没有“本”字：两字近音不能误触发"),
    ] {
        let k = kept([line], said)
        check(k == (keep ? [line] : []), "两字近音 \(keep ? "留" : "丢")：\(why)", "\(k)")
    }
    check(ScreenFilter.shareSound("qi", "ji") && ScreenFilter.shareSound("jin", "ji") && ScreenFilter.shareSound("zhi", "zhu")
          && !ScreenFilter.shareSound("zhi", "zu") && ScreenFilter.shareSound("yi", "ya") && !ScreenFilter.shareSound("", "ji"),
          "声母 / 韵母：qi-ji 韵母一样，jin-ji 声母一样，zhi-zu 都不一样（zh 先认，不当成 z），y 算声母")

    // Put together
    let events = [event(window: "Slack — 产品群"), event(element: "按钮「发送」", selected: "选中的那句话")]
    let ocr = ["Slack — 产品群\n顶栏设置\n完全无关的一行字", "另一张截图上的字"]
    let parts = TranscriptPolisher.screenParts(events: events, ocrTexts: ocr, transcript: ["顶栏的按钮点不动"])
    check(parts.structLines == ["Slack — 产品群", "发送", "选中的那句话"] && parts.ocrLines == ["顶栏设置", "完全无关的一行字", "另一张截图上的字"],
          "结构化的行在前、截图文字里和它们重复的行去掉", "\(parts.structLines) \(parts.ocrLines)")
    check(parts.text == "Slack — 产品群\n发送\n选中的那句话\n顶栏设置", "窗口标题、元素名、选中的文字全留，截图文字只留有关的", parts.text)
    check(parts.filter.dropped == ["完全无关的一行字", "另一张截图上的字"], "去掉的行按原来的顺序记下", "\(parts.filter.dropped)")
    let empty = TranscriptPolisher.screenContext(events: events, ocrTexts: ocr, transcript: [])
    check(empty == "Slack — 产品群\n发送\n选中的那句话", "转写是空的：只发窗口标题、元素名、选中的文字", empty)
    let noOCR = TranscriptPolisher.screenContext(events: events, ocrTexts: [], transcript: ["顶栏的按钮点不动"])
    check(noOCR == TranscriptPolisher.capped(parts.structLines, limit: 2500), "没有截图文字：和以前一样", noOCR)
    let many = (1...40).map { "GLM\($0) " + String(repeating: "x", count: 100) }
    let capped = TranscriptPolisher.screenContext(events: [], ocrTexts: [many.joined(separator: "\n")], transcript: (1...40).map { "说 GLM\($0)" })
    check(capped.count <= 2500 && capped.hasPrefix("GLM1 ") && !capped.hasSuffix("\n"), "筛完照旧最多 2,500 字（放不下的整行不要）", "\(capped.count)")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-screen-filter-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    parts.write(to: dir)
    let record = (try? Data(contentsOf: dir.appendingPathComponent(".screen-filter.json")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    check(record?["kept_lines"] as? Int == 1 && record?["dropped_lines"] as? Int == 2 && (record?["dropped"] as? [String])?.count == 2
          && ((record?["kept"] as? [[String: Any]])?.first?["terms"] as? [String]) == ["=顶栏"],
          ".screen-filter.json：数目、留下的行和命中的词、去掉的行", "\(record ?? [:])")
    try? FileManager.default.removeItem(at: dir)

    // Speech with kana or Hangul: one character per word never reaches 3 characters, so filtering would leave almost nothing; don't filter for now, same as before
    let ja = ScreenFilter.filter(["カーソル エディタ", "メニュー"], transcript: "カーソル")
    check(ja.unfiltered == "kana_hangul" && ja.keptLines == ["カーソル エディタ", "メニュー"], "说的是日文（カーソル）：不筛，截图文字全留",
          "\(ja.unfiltered ?? "筛了") \(ja.keptLines)")
    let ko = ScreenFilter.filter(["커서 편집기"], transcript: "커서 열어 줘")
    check(ko.unfiltered == "kana_hangul" && ko.keptLines == ["커서 편집기"], "说的是韩文：不筛", "\(ko.unfiltered ?? "筛了")")
    // Latin-script languages: compare ignoring accents (recognition often writes Müller as Muller, İstanbul as Istanbul)
    for (said, line, keep, why) in [
        ("frag Herrn Muller", "Café Müller GmbH", true, "德语 ü：Müller / Muller"),
        ("dile al senor martinez", "Señor Martínez llamó", true, "西班牙语 ñ、í"),
        ("ça marche au cafe du coin", "Réservation Café", true, "法语 é"),
        ("gui cho Nguyen nhe", "Nguyễn Văn An", true, "越南文 ễ（叠了两个附加符号）"),
        ("istanbul toplantisi", "İstanbul ofisi", true, "土耳其文 İ（小写后是 i 加一点）"),
        ("kirmizi dugmeye bas", "Kırmızı düğme", true, "土耳其文 ı（没有点的 i）、ü、ğ"),
        ("die strasse ist gesperrt", "Hauptstraße 5", false, "ß → ss 之后是 hauptstrasse，和 strasse 不是同一个词，也不算相近"),
        ("send the summary", "Résumé template", false, "去掉重音不会造出不相干的匹配"),
    ] {
        let k = kept([line], said)
        check(k == (keep ? [line] : []), "重音 \(keep ? "留" : "丢")：\(why)", "\(k)")
    }
    check(ScreenFilter.foldAccents("Straße İstanbul Kırmızı Nguyễn Łódź Øre Đà") == "Strasse Istanbul Kirmizi Nguyen lodz ore da",
          "foldAccents：ß → ss、İ → I、ı → i、ễ → e、Ł → l、Ø → o、Đ → d（换掉的几个都给小写，后面本来就转小写）", ScreenFilter.foldAccents("Straße İstanbul Kırmızı Nguyễn Łódź Øre Đà"))
    // Speech in scripts other than Chinese and Latin: don't filter for now (the rules weren't tested on these languages; Thai and other languages without spaces between words would turn a whole sentence into one word)
    for (said, script) in [("Открой настройки", "cyrillic"), ("Άνοιξε τις ρυθμίσεις", "greek"), ("افتح الإعدادات", "arabic"),
                           ("פתח את ההגדרות", "hebrew"), ("सेटिंग्स खोलो", "devanagari"), ("เปิดการตั้งค่า", "thai"),
                           ("打开设置，然后 нажми кнопку", "cyrillic")] {
        let r = ScreenFilter.filter(["Settings", "完全无关的一行"], transcript: said)
        check(r.unfiltered == script && r.keptLines == ["Settings", "完全无关的一行"], "说的是 \(script)：不筛，记下文字（\(said)）",
              "\(r.unfiltered ?? "筛了")")
    }
    for said in ["打开 Settings 页面", "Öffne die Einstellungen", "Mở cài đặt", "Ayarları aç", "价格 3.5 元，¥20"] {
        let r = ScreenFilter.filter(["Settings"], transcript: said)
        check(r.unfiltered == nil, "说的是中文 / 拉丁字母（\(said)）：照常筛", "\(r.unfiltered ?? "筛了")")
    }

    // Time: a very long transcript with a lot of screenshot text takes at most budget seconds; past that, don't filter (keep everything)
    var seed: UInt64 = 42
    func word() -> String {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let n = 4 + Int((seed >> 33) % 6)
        return String((0..<n).map { k in Character(Unicode.Scalar(UInt8(97 + Int((seed >> UInt64(8 + k * 5)) % 26)))) })
    }
    for (lineCount, wordCount) in [(2000, 1500), (5000, 3000)] {
        let said = (0..<wordCount).map { _ in word() }.joined(separator: " ")
        let screen = (0..<lineCount).map { _ in (0..<8).map { _ in word() }.joined(separator: " ") }
        let t0 = CACurrentMediaTime()
        let r = ScreenFilter.filter(screen, transcript: said)
        let ms = (CACurrentMediaTime() - t0) * 1000
        check(ms < (ScreenFilter.budget + 0.25) * 1000 && (r.unfiltered == nil || (r.unfiltered == "time_budget" && r.keptLines == screen)),
              "\(lineCount) 行截图文字 × \(wordCount) 个不同的词：\(Int(ms)) 毫秒，\(r.unfiltered == nil ? "筛完了（留 \(r.kept.count) 行）" : "超时，不筛")",
              "\(Int(ms)) 毫秒 \(r.unfiltered ?? "筛了")")
    }
    // Worst case for Chinese characters: thousands of lines of screenshot text of shuffled common characters, with a long Chinese transcript (every unmatched pair of characters goes through the two-character near-homophone check)
    let hanPool = Array("的一是在不了有和人这中大为上个国我以要他时来用们生到作地于出就分对成会可主发年动同工也能下过子说产种面而方后多定行学法所民得经十三之进着等部度家电力里如水化高自二理起小物现实加量都两体制机当使点从业本去把性好应开它合还因由其些然前外天政四日那社义事平形相全表间样与关各重新线内数正心反你明看原又么利比或但质气第向道命此变条只没结解问意建月公无系军很情者最立代想已通并提直题党程展五果料象员革位入常文总次品式活设及管特件长求老头基资边流路级少图山统接知较将组见计别她手角期根论运农指几九区强放决西被干做必战先回则任取据处府研需")
    var hanSeed: UInt64 = 7
    func hanText(_ n: Int) -> String {
        String((0..<n).map { _ in
            hanSeed = hanSeed &* 6364136223846793005 &+ 1442695040888963407
            return hanPool[Int((hanSeed >> 33) % UInt64(hanPool.count))]
        })
    }
    let hanSaid = hanText(3000), hanScreen = (0..<5000).map { _ in hanText(30) }
    let hanStart = CACurrentMediaTime()
    let hanResult = ScreenFilter.filter(hanScreen, transcript: hanSaid)
    let hanMs = (CACurrentMediaTime() - hanStart) * 1000
    check(hanMs < (ScreenFilter.budget + 0.25) * 1000, "5000 行汉字截图文字 × 3000 字的转写：\(Int(hanMs)) 毫秒，\(hanResult.unfiltered == nil ? "筛完了（留 \(hanResult.kept.count) 行）" : "超时，不筛")",
          "\(Int(hanMs)) 毫秒")
    let slow = ScreenFilter.filter(["GLM pricing", "Settings"], transcript: "看一下 GLM", budget: 0)
    check(slow.unfiltered == "time_budget" && slow.keptLines == ["GLM pricing", "Settings"], "超过时间：全留，记下原因", "\(slow.unfiltered ?? "筛了")")
    let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-screen-record-\(getpid())")
    try? FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
    TranscriptPolisher.ScreenParts.record(TranscriptPolisher.screenParts(events: [], ocrTexts: ["カーソル エディタ"], transcript: ["カーソル"]), in: recDir)
    let jaRecord = (try? Data(contentsOf: recDir.appendingPathComponent(".screen-filter.json")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    check(jaRecord?["unfiltered"] as? String == "kana_hangul" && jaRecord?["kept_lines"] as? Int == 1, ".screen-filter.json 记下没筛的原因",
          "\(jaRecord ?? [:])")
    TranscriptPolisher.ScreenParts.record(TranscriptPolisher.screenParts(events: [], ocrTexts: [], transcript: ["说了话"]), in: recDir)
    check(!FileManager.default.fileExists(atPath: recDir.appendingPathComponent(".screen-filter.json").path), "这次没有截图文字：旧的 .screen-filter.json 删掉")
    try? FileManager.default.removeItem(at: recDir)

    // Against the reference implementation: compare line by line on the real recordings in the eval set (this compares the rules, no time limit)
    let refPath = args.count >= 3 ? args[2] : "eval/runs/screen-filter-ref.json"
    if let data = try? Data(contentsOf: URL(fileURLWithPath: refPath)), let cases = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
        var lines = 0, keptLines = 0, fullChars = 0, sentChars = 0, slowest = 0.0
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let dir = URL(fileURLWithPath: ((c["dir"] as? String) ?? "").replacingOccurrences(of: "~", with: NSHomeDirectory(), options: .anchored))
            let events = (try? JSONDecoder().decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json")))) ?? []
            let ocr = ((c["ocrFiles"] as? [String]) ?? []).compactMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
            let p = TranscriptPolisher.screenParts(events: events, ocrTexts: ocr, transcript: (c["sentences"] as? [String]) ?? [], budget: .infinity)
            let want = (c["kept"] as? [String]) ?? []
            func firstDiff(_ a: [String], _ b: [String]) -> String {
                let i = Array(zip(a, b)).firstIndex { $0 != $1 } ?? min(a.count, b.count)
                return "第 \(i + 1) 行：App「\(i < a.count ? a[i] : "（没有）")」 参考「\(i < b.count ? b[i] : "（没有）")」"
            }
            check(p.structLines == (c["struct"] as? [String]) ?? [] && p.ocrLines == (c["ocr"] as? [String]) ?? [],
                  "\(id) 拼出来的行（结构化 \(p.structLines.count)、截图文字 \(p.ocrLines.count)）一样",
                  firstDiff(p.structLines + p.ocrLines, ((c["struct"] as? [String]) ?? []) + ((c["ocr"] as? [String]) ?? [])))
            check(p.filter.keptLines == want, "\(id) 留下的截图文字 \(p.filter.kept.count)/\(p.ocrLines.count) 行一样", firstDiff(p.filter.keptLines, want))
            check(p.text == c["relevant"] as? String && TranscriptPolisher.capped(p.structLines + p.ocrLines, limit: 2500) == c["full"] as? String,
                  "\(id) 发出去的文字一样（\(p.unfilteredChars) → \(p.text.count) 字）")
            lines += p.ocrLines.count; keptLines += p.filter.kept.count; fullChars += p.unfilteredChars; sentChars += p.text.count
            slowest = max(slowest, p.filter.ms)
        }
        print("参考结果 \(cases.count) 条录音：截图文字 \(lines) 行留下 \(keptLines) 行，屏幕文字 \(fullChars) → \(sentChars) 字；筛一条最长 \(String(format: "%.1f", slowest)) 毫秒")
    } else {
        print("（没有参考结果 \(refPath)：先跑 node eval/screen-filter-ref.mjs，只跑了内置的例子）")
    }
    print(failed == 0 ? "全部符合预期（\(total) 个）" : "\(failed) 个不符合预期")
    exit(failed == 0 ? 0 : 1)
}

// For evals: judge cleanup results with the app's mechanical checks. The input file is [{"raw": original, "new": cleaned-up result, "note"?: present when "Your own rule" was given,
// "next"?: the next sentence's original}],
// prints [{"ok": usable or not, "why": why it's not usable}]
//   SayHere --polish-check <JSON file>
if args.count >= 3, args[1] == "--polish-check" {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[2])),
          let pairs = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { print("读不到", args[2]); exit(1) }
    let out: [[String: Any]] = pairs.map { p in
        let raw = p["raw"] ?? "", new = p["new"] ?? ""
        if TranscriptPolisher.checked(new, raw: raw, withNote: p["note"] != nil, next: p["next"]) != nil { return ["ok": true] }
        let why = new.isEmpty ? "emptied" : TranscriptPolisher.translated(new, raw: raw) ? "translated"
            : TranscriptPolisher.rewritten(new, raw: raw) ? "rewritten" : "length_or_tags"
        return ["ok": false, "why": why]
    }
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: out))
    exit(0)
}

// Debug: redo the cleanup of an existing recording (from the raw transcript in transcript.json); prints a before/after comparison and the time taken
//   SayHere --polish <session dir> [model]
// Debug: compare the speed of several models (each run N times; prints every run's time and the median)
//   SayHere --polish-bench <session dir> <runs> <model1> [model2 ...]
// Goes through the backend by default; with the OPENROUTER_API_KEY environment variable set, calls OpenRouter directly (for comparing model speeds)
if args.count >= 3, args[1] == "--polish" || args[1] == "--polish-bench" {
    let dir = URL(fileURLWithPath: args[2])
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")),
          let tr = try? JSONDecoder().decode(TranscriptOutput.self, from: data) else { print("读不到 transcript.json"); exit(1) }
    let sentences = tr.segments.map { $0.raw ?? $0.text }
    let events = (try? JSONDecoder().decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json")))) ?? []
    let ocr = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
        .compactMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
    let screen = TranscriptPolisher.screenContext(events: events, ocrTexts: ocr, transcript: sentences)
    let sem = DispatchSemaphore(value: 0)
    Task {
        if args[1] == "--polish" {
            let model = args.count >= 4 ? args[3] : TranscriptPolisher.model
            do {
                let r = try await TranscriptPolisher.polish(sentences, screen: screen, model: model)
                let u = r.usage ?? [:]
                print(String(format: "模型 %@（%@），耗时 %.2fs，输入 %@ / 输出 %@ token，费用 $%@", r.model, r.provider ?? "?", r.seconds,
                             "\(u["prompt_tokens"] ?? "-")", "\(u["completion_tokens"] ?? "-")", "\(u["cost"] ?? "-")"))
                for (a, b) in zip(sentences, r.texts) {
                    let c = TranscriptPolisher.checked(b, raw: a)
                    let mark = b == "\u{0}" ? "（缺，用原文）" : c == nil ? "（未通过检查，用原文）" : c != b ? "（检查后：\(c!)）" : ""
                    print("  原：\(a)\n  新：\(b == "\u{0}" ? "" : b)\(mark)\n")
                }
            } catch { print("失败:", error.localizedDescription) }
        } else {
            // A model name may be followed by @latency / @throughput / @price to choose how the provider is picked
            let n = Int(args[3]) ?? 3
            for spec in args.dropFirst(4) {
                let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
                let model = parts[0], sort = parts.count > 1 ? parts[1] : nil
                var times: [Double] = [], fails = 0, providers: [String] = []
                for _ in 0..<n {
                    do {
                        // "auto": what the app actually uses (main model + hedging with a backup model after 1.2 seconds)
                        let r = model == "auto" ? try await TranscriptPolisher.polishHedged(sentences, screen: screen)
                            : try await TranscriptPolisher.polish(sentences, screen: screen, model: model, sort: sort)
                        times.append(r.seconds)
                        providers.append((r.model == model ? "" : r.model + " ") + (r.provider ?? "?"))
                    } catch { fails += 1; print("  \(spec) 失败:", error.localizedDescription.prefix(160)) }
                }
                let sorted = times.sorted()
                let med = sorted.isEmpty ? .nan : sorted[sorted.count / 2]
                let p90 = sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
                print(String(format: "%-44@ 中位 %.2fs  p90 %.2fs  各次 %@  失败 %d  服务商 %@", spec as NSString, med, p90,
                             times.map { String(format: "%.2f", $0) }.joined(separator: " "), fails,
                             Dictionary(grouping: providers, by: { $0 }).map { "\($0.key)×\($0.value.count)" }.joined(separator: ", ")))
            }
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

/// Fake account for screenshots (no network): environment variable SAYHERE_PREVIEW_PLAN = signedout / trial / trialnew / trialdays / nearend / endedwords / endedtime /
///   free / pro / canceled / referral / failed / update
@MainActor func loadPreviewPlan() {
    guard let preset = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_PLAN"] else { return }
    Account.previewing = true
    let user = Account.User(id: "u_preview", email: "alex@example.com", name: "Alex Chen", avatarURL: nil, provider: "google")
    let day = 86_400.0, now = Date()
    // referral: 2 successful invites, $15 credit left on the account (earned $30, half used)
    let ref = preset == "referral"
        ? Account.Plan.Referral(code: "k7Qm2xPa", link: "https://say.here/r/k7Qm2xPa", friends: 2, creditCents: 3000, creditLeftCents: 1500)
        : Account.Plan.Referral(code: "k7Qm2xPa", link: "https://say.here/r/k7Qm2xPa")
    func plan(_ name: String, trial: Double = -3, pro: Double? = nil, renews: Bool? = nil, interval: String? = nil, failed: Bool = false,
              used: Int? = nil, ended: String? = nil) -> Account.Plan {
        Account.Plan(name: name, cloud: name != "free", trialEndsAt: now.addingTimeInterval(trial * day), proUntil: pro.map { now.addingTimeInterval($0 * day) },
                     renews: renews, interval: interval, paymentFailed: failed, referral: ref,
                     trialWordsUsed: used, trialWordsLimit: used == nil ? nil : 5000, trialEnded: ended)
    }
    switch preset {
    case "signedout": Account.shared.debugLoad(user: nil, plan: nil)
    case "trialnew": Account.shared.debugLoad(user: user, plan: plan("trial", trial: 14))
    case "free": Account.shared.debugLoad(user: user, plan: plan("free"))
    case "pro": Account.shared.debugLoad(user: user, plan: plan("pro", pro: 365, renews: true, interval: "year"))
    case "canceled": Account.shared.debugLoad(user: user, plan: plan("pro", pro: 20, renews: false, interval: "month"))
    case "referral": Account.shared.debugLoad(user: user, plan: plan("trial", trial: 9.5, used: 2400))
    case "failed": Account.shared.debugLoad(user: user, plan: plan("pro", trial: -40, pro: 5, renews: true, interval: "month", failed: true))
    case "update": Account.shared.debugLoad(user: user, plan: plan("trial", trial: 9), updateRequired: true)
    case "nearend": Account.shared.debugLoad(user: user, plan: plan("trial", trial: 9.5, used: 4200))
    case "endedwords": Account.shared.debugLoad(user: user, plan: plan("free", trial: 5.5, used: 5000, ended: "words"))
    case "endedtime": Account.shared.debugLoad(user: user, plan: plan("free", trial: -1, used: 3120, ended: "time"))
    case "trialdays": Account.shared.debugLoad(user: user, plan: plan("trial", trial: 9.5))   // Old backend: no word count
    case "edu", "educator":   // Student / teacher verified (in trial)
        var p = plan("trial", trial: 9.5, used: 1800)
        p.discount = preset == "edu" ? "student" : "educator"
        p.edu = Account.Plan.Edu(email: "alex@example.edu", until: now.addingTimeInterval(300 * day))
        Account.shared.debugLoad(user: user, plan: p)
    case "edupro", "edupriceended":   // Subscribed at the student price: expires in 10 days / already ended
        var p = plan("pro", pro: 165, renews: true, interval: "year")
        p.discount = "student"
        p.edu = Account.Plan.Edu(email: "alex@example.edu", until: now.addingTimeInterval(165 * day),
                                 priceUntil: now.addingTimeInterval((preset == "edupro" ? 10 : -5) * day))
        Account.shared.debugLoad(user: user, plan: p)
    case "eduexpired":   // Verification expired (the trial ended too)
        var p = plan("free", trial: -1, used: 3120, ended: "time")
        p.edu = Account.Plan.Edu(email: "alex@example.edu", until: now.addingTimeInterval(-3 * day))
        Account.shared.debugLoad(user: user, plan: p)
    default: Account.shared.debugLoad(user: user, plan: plan("trial", trial: 9.5, used: 1800))
    }
    // SAYHERE_PREVIEW_CONTRIB=on / off: whether the "Help improve Say Here" switch starts on (regions where it's on by default) or off.
    // Drawn with separate settings (doesn't touch the choice saved on this Mac), cleared first every time
    if let c = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_CONTRIB"] {
        let suite = "sayhere-preview-contribute"
        UserDefaults().removePersistentDomain(forName: suite)
        if let d = UserDefaults(suiteName: suite) {
            Contribute.useForTesting(settings: d, queueFile: FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-preview-queue.json"))
            Contribute.featureOverride = true
            Contribute.regionOverride = "US"
            Contribute.accountChanged(to: Account.shared.user?.id)
            Contribute.serverDefaultChanged(c == "on" ? "on" : "ask")
        }
    }
    // Screenshots of the plan simulator page: SAYHERE_PREVIEW_SIM=trialLastWord etc. (Account.Simulation)
    if let sim = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_SIM"].flatMap(Account.Simulation.init(rawValue:)) {
        Account.shared.showWindows = false
        Account.shared.simulate(sim)
    }
}

// Debug: render the "switching to on-device transcription" notice cards (words used up / 14 days reached / the reminder a few days before) and the result card on the free plan as images
//   SAYHERE_PREVIEW_PLAN=endedwords SayHere --downgrade-preview <output dir> [dark] -featureAccount YES
if args.count >= 3, args[1] == "--downgrade-preview" {
    MainActor.assumeIsolated {
        let out = URL(fileURLWithPath: args[2])
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        loadPreviewPlan()
        let dark = args.contains("dark")
        if dark { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
        @MainActor func save(_ v: some View, _ name: String) {
            let r = ImageRenderer(content: v.environment(\.colorScheme, dark ? .dark : .light).background(dark ? Color.black : Color(white: 0.93)))
            r.scale = 2
            if let img = r.cgImage, let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                try? data.write(to: out.appendingPathComponent(name + (dark ? "-dark" : "") + ".png"))
            }
        }
        let p = Account.shared.plan
        save(DowngradeCard(kind: .switched, plan: p, upgrade: {}, dismiss: {}), "notice-switched")
        save(DowngradeCard(kind: .reminder, plan: p, upgrade: {}, dismiss: {}), "notice-reminder")
        save(DowngradeCard(kind: .recordingLimit(limit: 180, pro: 3600, upsell: true), plan: p, upgrade: {}, dismiss: {}), "notice-limit")
        save(DowngradeCard(kind: .recordingLimit(limit: 180, pro: 3600, upsell: false), plan: p, upgrade: {}, dismiss: {}), "notice-limit-plain")
        // Result card: one sentence + the free-plan line
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-preview-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let draft = ResultDraft(session: L.code.hasPrefix("zh") ? "这个保存按钮点了没反应，帮我看一下。\n" : "This save button doesn't do anything when I click it. Can you take a look?\n", dir: dir)
        save(ResultEditor(draft: draft, interactive: false, onClose: {}), "result-card-free")
        try? FileManager.default.removeItem(at: dir)
        print("ok")
    }
    exit(0)
}

// Debug: render each step of the setup assistant as an image (system controls such as switches and pop-up menus may not show in offscreen rendering)
//   SayHere --onboarding-preview <output dir> [dark] [--window] [--steps learn,tryIt] [--pressed]
//   --window: draw inside an offscreen window (not brought to front, invisible), so AppKit controls like system text views render too (offscreen rendering draws them as a yellow no-entry sign);
//   --steps: draw only these steps; --pressed: draw the "Try it once" sample page as if the mouse was just pressed (showing the "Don't hold the mouse button" hint), with the animation paused mid-wiggle;
//   --learn-task point|select|done: draw "Talk & point" at that exercise (--learn-pressed: draw the hint for wiggling with the mouse held down;
//   --learn-drag-hint: the "drag to select" hint shown after a double-click selection);
//   the paste demo shows the previous exercise as just recognized (select: wiggled once; done: selected --learn-selected <text>).
//   --service-down: draw the sign-in step as when the sign-in service can't be reached. Signed in: SAYHERE_PREVIEW_PLAN=trialnew (free plan: free);
//   whether the "Help improve Say Here" row at the bottom starts on or off: SAYHERE_PREVIEW_CONTRIB=on / off (see loadPreviewPlan)
if args.count >= 3, args[1] == "--onboarding-preview" {
    let out = URL(fileURLWithPath: args[2])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let dark = args.contains("dark")
    let only = args.firstIndex(of: "--steps").flatMap { i in i + 1 < args.count ? Set(args[i + 1].split(separator: ",").map(String.init)) : nil }
    MainActor.assumeIsolated {
        OnboardingPreview.pressed = args.contains("--pressed")
        if args.contains("--service-down") { Account.shared.debugServiceDown(true) }   // Sign-in step: how it looks when the sign-in service can't be reached
        OnboardingPreview.frozenTime = 0.5
    }
    let steps = OnboardingModel.Step.allCases.filter { only?.contains("\($0)") ?? true }
    // "Learn more" on the "Help improve Say Here" row below the sign-in step (the popover can't be captured in a screenshot): drawn separately as improve-details.png
    if only?.contains("signIn") ?? true {
        MainActor.assumeIsolated {
            if dark { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
            let r = ImageRenderer(content: ImproveDetails(scroll: false).frame(width: 400).background(Palette.bg)
                .environment(\.colorScheme, dark ? .dark : .light))
            r.scale = 2
            if let img = r.cgImage, let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                try? data.write(to: out.appendingPathComponent("improve-details.png"))
            }
        }
    }
    @MainActor func prepare(_ m: OnboardingModel, _ step: OnboardingModel.Step) {
        m.step = step
        m.mic = step.rawValue > OnboardingModel.Step.microphone.rawValue; m.level = 0.6; m.micName = "MacBook Pro Microphone"
        m.screenAsked = true; m.holdDone = true; m.ax = true; m.fnHint = nil
        m.promptElsewhere = args.contains("--elsewhere")   // Draw the "the system prompt may be on another screen" hint
        // Which exercise "Talk & point" is at: --learn-task point / select / done
        if let i = args.firstIndex(of: "--learn-task"), i + 1 < args.count,
           let t = OnboardingModel.LearnTask.allCases.first(where: { "\($0)" == args[i + 1] }) {
            m.learnTask = t
            // The paste demo follows the most recently recognized exercise: while practicing selection, the latest recognized is the wiggle; when done, it's the selection
            // (the selected text: --learn-selected, by default the middle part of the done line "You've tried both")
            let line = L.t("onb.learn.allDone")
            let words = line.split(separator: " ")
            let mid = words.count >= 3 ? words[1...min(3, words.count - 2)].joined(separator: " ")
                : String(line.dropFirst(line.count / 3).prefix(max(2, line.count / 3)))
            let selected = args.firstIndex(of: "--learn-selected").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? mid
            switch t {
            case .point, .select: m.learnSeen = .point
            case .done: m.learnSeen = .select(selected)
            }
        }
        if args.contains("--learn-pressed") { m.learnPressedHint = true }   // Draw the hint for wiggling with the mouse held down
        if args.contains("--learn-drag-hint") { m.learnDragHint = true }   // Draw it as selected by double-click, with the hint to press and drag
        // Which tab the paste demo shows: --demo-tab ai / chat / doc
        if let i = args.firstIndex(of: "--demo-tab"), i + 1 < args.count {
            OnboardingPreview.demoTab = ["ai": .ai, "chat": .chat, "doc": .doc][args[i + 1]]
        }
    }
    if args.contains("--window") {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MainActor.assumeIsolated {
            loadPreviewPlan()
            let m = OnboardingModel()
            let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 800, height: 560), styleMask: [.borderless],
                               backing: .buffered, defer: false)
            if dark { win.appearance = NSAppearance(named: .darkAqua) }
            @MainActor func render(_ i: Int) {
                guard i < steps.count else {
                    UserDefaults.standard.removeObject(forKey: "onboardingStep")
                    print("ok")
                    exit(0)
                }
                prepare(m, steps[i])
                let host = NSHostingView(rootView: OnboardingView(model: m))
                win.contentView = host
                win.setContentSize(NSSize(width: 800, height: 560))
                win.orderFrontRegardless()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    MainActor.assumeIsolated {
                        host.layoutSubtreeIfNeeded()
                        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                            host.cacheDisplay(in: host.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: out.appendingPathComponent("\(steps[i].rawValue)-\(steps[i]).png"))
                        }
                        render(i + 1)
                    }
                }
            }
            render(0)
        }
        app.run()
    }
    MainActor.assumeIsolated {
        loadPreviewPlan()
        let m = OnboardingModel()
        for step in steps {
            prepare(m, step)
            if dark { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
            let r = ImageRenderer(content: OnboardingView(model: m).environment(\.colorScheme, dark ? .dark : .light))
            r.scale = 1.5
            if let img = r.cgImage, let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                try? data.write(to: out.appendingPathComponent("\(step.rawValue)-\(step).png"))
            }
        }
        UserDefaults.standard.removeObject(forKey: "onboardingStep")
        print("ok")
    }
    exit(0)
}

// Self-check: "Talk & point" practices one thing at a time (wiggle → select text; clicks are neither recorded nor practiced): what isn't the current exercise doesn't count; once recognized it gets
// a check mark, pauses briefly (learnBeat), then moves to the next; both done is done. Checks only the model, opens no window (about 3 seconds). Exit code 0 when all pass
//   SayHere --learn-task-check
if args.count >= 2, args[1] == "--learn-task-check" {
    MainActor.assumeIsolated {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        let keys = ["onboardingStep", "onboardingStepV2", "onboardingStepV3", "onboardingStepV4", "onboardingStepV5", "onboardingStepV6"]
        let keep = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let m = OnboardingModel()
        let beat = OnboardingModel.learnBeat + 0.25
        check(m.learnTask == .point && !m.learnJustDone, "一开始：晃一晃")
        // The try area counts how far a press-and-drag went and how many times it changed direction (only presses inside the try area count): reports once when dragged far enough (wiggle false), again when wiggled enough (wiggle true)
        let tryModel = PointerTryModel()
        var reports: [Bool] = []
        tryModel.onPressedDrag = { wiggle, _ in reports.append(wiggle) }
        tryModel.pressedDrag(dx: 300, dy: 0)
        wait(0.1)
        check(reports.isEmpty, "不是在试验区里按下的拖动：不报")
        tryModel.pressedDownInsideForTesting()
        tryModel.pressedDrag(dx: 60, dy: 0); tryModel.pressedDrag(dx: 50, dy: 0)
        wait(0.1)
        check(reports.isEmpty, "按住拖了一点（不到 \(Int(PointerTryModel.pressedWiggleDistance))pt）：不报")
        tryModel.pressedDrag(dx: 40, dy: 0)
        wait(0.1)
        check(reports == [false] && tryModel.reversals == 0, "按住一直往一个方向拖够了：只报拖够了（不是来回晃，\(tryModel.reversals) 次转向）")
        for d in [-40, 40, -40, 40] as [CGFloat] { tryModel.pressedDrag(dx: d, dy: 1) }
        wait(0.1)
        check(reports == [false, true] && tryModel.reversals >= PointerTryModel.pressedWiggleReversals, "接着来回晃：再报一次来回晃（\(tryModel.reversals) 次转向）")
        tryModel.pressedDrag(dx: -200, dy: 0)
        wait(0.1)
        check(reports == [false, true], "同一次按住：不再报")
        tryModel.pressedDownInsideForTesting()
        for _ in 0..<12 { tryModel.pressedDrag(dx: 2, dy: 1); tryModel.pressedDrag(dx: -2, dy: -1) }   // Tremor: each reversal under 6pt
        tryModel.pressedDrag(dx: 130, dy: 0)
        wait(0.1)
        check(reports == [false, true, false] && tryModel.reversals == 0, "新的一次按住、拖动里的手抖不算转向：只报拖够了")
        // Setup assistant: whether to show a hint when the mouse is held down and wiggled in either exercise (OnboardingModel.learnPressedDrag)
        check(OnboardingModel.LearnTask.allCases == [.point, .select, .done], "只练晃一晃、划选文字（没有点一下）")
        m.learnPressedDrag(wiggle: false, selected: false)
        check(m.learnPressedHint && m.learnTask == .point && !m.learnJustDone, "晃一晃：按住拖够了就提示“不用按住鼠标”，不算晃过")
        m.learnDid(.select)
        check(m.learnTask == .point && !m.learnJustDone, "先划选（不是当前这一样）：不算")
        m.learnClickSelected()
        check(!m.learnDragHint, "晃一晃那一样：双击选中不提示（那时练习区里没有字）")
        // How a selection in the practice line counts (as in recording: whether the press dragged, not the click count; InputTracker.isDrag:
        // the farthest the pointer got from the press point, not where it was released). Each path: x offsets from the press point, release last
        typealias G = OnboardingModel.SelectGesture
        func path(_ xs: [CGFloat]) -> [CGPoint] { xs.map { CGPoint(x: 200 + $0, y: 40) } }
        let gestures: [(String, NSEvent.EventType?, Int, [CGPoint], G)] = [
            ("拖着划选、松开", .leftMouseUp, 1, path([0, 20, 40]), .drag),
            ("双击后不松手接着拖（连击数 2）", .leftMouseUp, 2, path([0, 40]), .drag),
            ("拖出去又拖回起点、松开", .leftMouseUp, 1, path([0, 20, 40, 10, 1]), .drag),
            ("双击后拖出去又拖回起点、松开", .leftMouseUp, 2, path([0, 30, 2, 0]), .drag),
            ("双击选词、松开", .leftMouseUp, 2, path([0, 0]), .clickSelect),
            ("三击选行、松开（手抖 3pt）", .leftMouseUp, 3, path([0, -2, 3]), .clickSelect),
            ("双击按下那一刻", .leftMouseDown, 2, path([0]), .other),
            ("单击 / ⇧ 点击", .leftMouseUp, 1, path([0, 2]), .other),
            ("单击、手抖 5pt", .leftMouseUp, 1, path([0, 5, -5, 3]), .other),
            ("键盘选", .keyDown, 0, [], .other),
            ("没有事件（代码改的）", nil, 0, [], .other),
        ]
        for (what, type, count, pts, want) in gestures {
            let got = OnboardingModel.selectGesture(type, clickCount: count, path: pts)
            check(got == want, "选中怎么算：\(what) → \(want)（得到 \(got)）")
        }
        // Recording and the practice line use the same rule (InputTracker.isDrag, dragThreshold)
        check(InputTracker.dragThreshold == 6 && InputTracker.isDrag(from: .zero, through: [CGPoint(x: 40, y: 0), CGPoint(x: 1, y: 0)])
              && !InputTracker.isDrag(from: .zero, through: [CGPoint(x: 6, y: 0), CGPoint(x: 0, y: -6)]),
              "录制和练习区同一条规则：离按下点最远超过 6pt 才算拖（拖回起点也算，正好 6pt 不算）")
        m.learnPointRecognized()
        check(m.learnTask == .point && m.learnJustDone && !m.learnPressedHint, "松开晃对了：先打勾，提示收起")
        m.learnPointRecognized()
        wait(beat)
        check(m.learnTask == .select && !m.learnJustDone, "停一下：换到划选文字（停的时候又晃了也只换一次）")
        m.learnPressedDrag(wiggle: false, selected: true)
        m.learnPressedDrag(wiggle: true, selected: true)
        check(!m.learnPressedHint, "划选文字：按住拖着划选出了文字（哪怕来回拖）：是对的，不提示")
        m.learnPressedDrag(wiggle: false, selected: false)
        check(!m.learnPressedHint, "划选文字：按住一直拖、没选出文字（不是来回晃）：不提示")
        m.learnPressedDrag(wiggle: true, selected: false)
        check(m.learnPressedHint && m.learnTask == .select && !m.learnJustDone, "划选文字：按住来回晃、没选出文字：提示，不算划选过")
        m.learnClickSelected()
        check(m.learnDragHint && !m.learnPressedHint && m.learnTask == .select && !m.learnJustDone, "划选文字：双击选中了：提示要按住拖动（换掉“不用按住”），不打勾")
        m.learnPressedDrag(wiggle: true, selected: false)
        check(m.learnPressedHint && !m.learnDragHint, "划选文字：接着按住来回晃了：换成“不用按住鼠标”，一次只一个提示")
        m.learnClickSelected()
        m.learnTextSelected()
        wait(beat)
        check(m.learnTask == .done && !m.learnJustDone && !m.learnPressedHint && !m.learnDragHint, "划选了：两样都做过了，提示收起")
        m.learnClickSelected()
        check(m.learnDragHint && m.learnTask == .done, "做完以后：双击选中了：也提示要按住拖动")
        m.learnPointRecognized()
        check(!m.learnDragHint, "做完以后：晃了一下：提示收起")
        m.learnDid(.select); m.learnPointRecognized(); m.learnTextSelected()
        check(m.learnTask == .done && !m.learnJustDone && !m.learnPressedHint, "做完以后再晃、再划选：还是做完了，不提示")
        // After finishing, the practice area still works: same rules as the select-text exercise
        m.learnPressedDrag(wiggle: false, selected: false)
        check(!m.learnPressedHint, "做完以后：按住一直拖（不是来回晃）：不提示")
        m.learnPressedDrag(wiggle: true, selected: true)
        check(!m.learnPressedHint, "做完以后：按住拖着划选出了文字：不提示")
        m.learnPressedDrag(wiggle: true, selected: false)
        check(m.learnPressedHint && m.learnTask == .done && !m.learnJustDone, "做完以后：按住来回晃、没选出文字：提示“不用按住鼠标”，还是做完了")
        m.learnPointRecognized()
        check(!m.learnPressedHint && m.learnTask == .done, "做完以后：松开晃了一下：提示收起")
        m.learnPressedDrag(wiggle: true, selected: false)
        m.learnTextSelected()
        check(!m.learnPressedHint && m.learnTask == .done && !m.learnJustDone, "做完以后：划选出了文字：提示收起，还是做完了")
        // The paste demo follows the most recently recognized exercise (learnSeen)
        m.learnPointRecognized()
        check(m.learnSeen == .point, "演示：晃了一下 → 指着")
        m.learnTextSelected(" 几个字 ")
        check(m.learnSeen == .select("几个字"), "演示：划选 → 带上选中的字")
        m.learnTextSelected("")
        check(m.learnSeen == .select("几个字"), "演示：没带字的划选不改")
        m.learnPointRecognized()
        check(m.learnSeen == .point, "演示：划选以后又晃了一下 → 指着")
        for (k, v) in keep { if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) } }
        print(failed == 0 ? "全部通过" : "有失败")
        exit(failed == 0 ? 0 : 1)
    }
}

// Self-check: when the "Help improve Say Here" row, attached to the real UI, records that the user was informed (ImproveRow on the sign-in step of the setup assistant, the row in Settings → Data and Privacy; the Account page only has a link).
// The UI is drawn in an offscreen window (not brought to front, invisible): the window really isn't on screen, which is just right for testing "not recorded before it's visible"; "visible" is faked with Contribute.onScreenOverride
// (only this test window counts as visible: old views that were swapped out are no longer in the window and don't count), then the window occlusion change notification is posted once more (as when it really becomes visible).
// Uses separate settings, doesn't touch the choice saved on this Mac; no network. Exit code 0 when all pass
//   SayHere --contrib-row-check
if args.count >= 2, args[1] == "--contrib-row-check" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        Account.previewing = true   // Don't check with the backend
        // Settings live only in memory (MemoryDefaults: no defaults domain, no file left in ~/Library/Preferences), and the queue file name includes the pid and a UUID:
        // several sessions running the full self-check suite at once don't change each other's state or touch the real settings (which setup step it's on is kept in this copy too)
        let queueFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayhere-row-check-queue-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString).json")
        let d = MemoryDefaults()
        OnboardingModel.stepDefaults = d
        Contribute.useForTesting(settings: d, queueFile: queueFile)
        Contribute.featureOverride = true
        Contribute.regionOverride = "US"
        _ = Account.shared   // Initializing records "the account signed in before the update" once: let that run first, then record again below
        d.removeObject(forKey: "contributeExistingChecked")
        Contribute.markExistingAccount("u_old")
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 800), styleMask: [.borderless],
                           backing: .buffered, defer: false)
        @MainActor func host(_ v: some View, height: CGFloat = 800) {
            win.setContentSize(NSSize(width: 1000, height: height))
            win.contentView = NSHostingView(rootView: v); win.orderFrontRegardless(); wait(1.2)
        }
        /// Scroll the window's tallest scroll area to the bottom ("Privacy" on the "Data and Privacy" page is at the bottom)
        @MainActor func scrollToBottom() {
            func all(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(all) }
            guard let root = win.contentView,
                  let sv = all(root).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                  let doc = sv.documentView else { return }
            doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 1 : 0, width: 1, height: 1))
            wait(0.5)
        }
        @MainActor func reveal() {
            Contribute.onScreenOverride = { $0 === win }
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
            wait(0.5)
        }
        @MainActor func signIn(_ id: String, serverDefault: String = "on") {
            Contribute.onScreenOverride = nil
            win.contentView = nil
            wait(0.2)
            Account.shared.debugLoad(user: Account.User(id: id, email: "\(id)@example.com", name: nil, avatarURL: nil, provider: "google"), plan: nil)
            Contribute.accountChanged(to: id)
            Contribute.serverDefaultChanged(serverDefault)
        }
        // 0. A row not laid out yet (height 0): its position is unknown, so it doesn't count as seen; only once laid out (has a size, is in the window) does it count
        do {
            Contribute.onScreenOverride = { $0 === win }
            let probe = NSView(frame: .zero)
            win.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
            win.contentView?.addSubview(probe)
            check(!Contribute.onScreen(probe), "还没排版（高度 0）：不算看到")
            probe.frame = NSRect(x: 20, y: 20, width: 600, height: 40)
            check(Contribute.onScreen(probe), "排好了、在窗口里：算看到")
            probe.frame = NSRect(x: 20, y: -200, width: 600, height: 40)
            check(!Contribute.onScreen(probe), "排在窗口外面：不算看到")
            Contribute.onScreenOverride = nil
            win.contentView = nil
        }
        // 1. The sign-in step of the setup assistant (new users and opening just to sign in both land on this step)
        signIn("u_new")
        check(!Contribute.enabled && Contribute.needsNotice, "更新后才登录的账号：没看到那一行之前不传")
        let m = OnboardingModel()
        m.step = .signIn
        host(OnboardingView(model: m))
        check(Contribute.notice == nil && !Contribute.enabled, "引导登录那一步：窗口不在屏幕上（在后面、被挡住）：不记、不传")
        reveal()
        check(Contribute.notice?.kind == "row" && Contribute.enabled, "窗口露出来：记下告知（row），开始按默认开传")
        // 2. Signing in from Settings → Account (setup assistant not open, the Account page opens after sign-in): for accounts that still need to be informed, the "Help improve Say Here" row sits on the Account page and is recorded once visible (account)
        signIn("u_account")
        host(AccountPage(nav: MainNav()))
        check(Contribute.notice == nil && !Contribute.enabled, "账户页：窗口不在屏幕上：不记、不传")
        reveal()
        check(Contribute.notice?.kind == "account" && Contribute.enabled, "账户页：还要告知的账号，那一行露出来就记下告知（account），开始传")
        //    The row on the "Data and Privacy" page becoming visible counts too (settings); "Privacy" is at the bottom of that page and only counts once scrolled into view
        signIn("u_privacy")
        host(PrivacyPage(), height: 560)
        check(Contribute.notice == nil && !Contribute.enabled, "数据与隐私：窗口不在屏幕上：不记、不传")
        reveal()
        check(Contribute.notice == nil && !Contribute.enabled, "数据与隐私：窗口露出来了，但那一行在下面没滚到：不记、不传")
        scrollToBottom()
        check(Contribute.notice?.kind == "settings" && Contribute.enabled, "数据与隐私：滚到那一行露出来，记下告知（settings），开始按默认开传")
        //    Window made taller so the row appears from below (no scrolling): must check again and record it
        signIn("u_resize")
        host(PrivacyPage(), height: 560)
        reveal()
        check(Contribute.notice == nil, "数据与隐私：窗口矮、那一行在下面：不记")
        win.setContentSize(NSSize(width: 1000, height: 1600))
        wait(0.8)
        check(Contribute.notice?.kind == "settings" && Contribute.enabled, "把窗口拉高、那一行露出来：记下告知（settings）")
        // 3. Existing users signed in before the update: uploads on by default without being informed; the row doesn't appear on the Account page (not recorded); seeing it on the Data and Privacy page is still noted
        signIn("u_old")
        check(Contribute.notice == nil && Contribute.enabled, "老用户：不用告知，直接按默认开传")
        host(AccountPage(nav: MainNav()))
        reveal()
        check(Contribute.notice == nil, "老用户的账户页：没有那一行，不记")
        Contribute.onScreenOverride = nil
        host(PrivacyPage(), height: 560)
        reveal()
        scrollToBottom()
        check(Contribute.notice?.kind == "settings" && Contribute.enabled, "老用户在数据与隐私那一页看到了：记一笔告知，照样传")
        // 4. Where it isn't on by default: the row is off; becoming visible records nothing and uploads nothing
        signIn("u_ask", serverDefault: "ask")
        host(OnboardingView(model: m))
        reveal()
        check(Contribute.notice == nil && !Contribute.enabled, "引导那一行关着：露出来也不记、不传")
        host(PrivacyPage(), height: 560)
        reveal()
        scrollToBottom()
        check(Contribute.notice == nil && !Contribute.enabled, "数据与隐私（不是默认开）：滚到了也不记、不传")
        win.contentView = nil
        Contribute.onScreenOverride = nil
        try? FileManager.default.removeItem(at: queueFile)
        print(failed == 0 ? "全部通过" : "有失败")
        exit(failed == 0 ? 0 : 1)
    }
    app.run()
}

// Self-check: when hints on the pill go away (shows no window, only looks at the pill's state; really runs the timers, about 40 seconds). "Recording cancelled · Restore" goes through the same entry point as cancelling after a recording
// (CancelledRecording.showNotice): stays only 6 seconds, longer while the mouse hovers over it (at most 10 more seconds), goes away when a new recording starts, doesn't pop up again after it;
// clicking "Restore" doesn't lose the next queued notice; a regular notice pushed out by a recording goes back in the queue and shows after the recording. Exit code 0 when all pass
//   SayHere --pill-notice-check
if args.count >= 2, args[1] == "--pill-notice-check" {
    MainActor.assumeIsolated {
        let pill = PillController.shared
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func showing() -> String {
            if case .notice(let t) = pill.model.phase { return "显示着“\(t)”" }
            return "\(pill.model.phase)"
        }
        check(CancelledRecording.noticeSeconds <= 8 && CancelledRecording.noticeSeconds < CancelledRecording.window,
              "取消录制的提示只留几秒（\(Int(CancelledRecording.noticeSeconds)) 秒），菜单里还能恢复 \(Int(CancelledRecording.window)) 秒")
        // 1) Nobody touches it: goes away by itself after 6 seconds
        CancelledRecording.showNotice(tag: 990_001) {}
        check(pill.isShowing(tag: 990_001), "取消录制后：胶囊上显示“已取消录制 · 恢复”")
        wait(3)
        check(pill.isShowing(tag: 990_001), "3 秒时还在（\(showing())）")
        wait(3.6)
        check(!pill.hasNotice(tag: 990_001) && pill.model.phase == .idle, "6.6 秒时已经收起（\(showing())）")
        // 2) Mouse hovering over it: doesn't go away after 6 seconds yet; goes away within 1.5 seconds after the mouse leaves
        CancelledRecording.showNotice(tag: 990_002) {}
        pill.model.hovering = true
        wait(7.5)
        check(pill.isShowing(tag: 990_002), "鼠标停在上面：7.5 秒时还在（\(showing())）")
        pill.model.hovering = false
        wait(2.5)   // After the mouse leaves it waits up to 1.5 seconds before checking (endNotice); leave some slack so a busy machine doesn't cause a false failure
        check(!pill.hasNotice(tag: 990_002), "鼠标移开：2.5 秒内收起（\(showing())）")
        // 3) Mouse hovering the whole time: stays at most 10 seconds longer (16 seconds in all)
        CancelledRecording.showNotice(tag: 990_003) {}
        pill.model.hovering = true
        wait(15)
        check(pill.isShowing(tag: 990_003), "鼠标一直停着：15 秒时还在")
        wait(1.8)
        check(!pill.hasNotice(tag: 990_003), "鼠标一直停着：16.8 秒时也收起了，不会一直挂着（\(showing())）")
        pill.model.hovering = false
        // 4) A new recording starts: goes away, isn't requeued, doesn't pop up after the recording; regular notices still go back in the queue
        CancelledRecording.showNotice(tag: 990_004) {}
        pill.set(.starting)
        check(!pill.hasNotice(tag: 990_004), "开始新的一段：取消的提示收起，也不排回队列")
        pill.set(.recording)
        pill.set(.idle)
        check(!pill.hasNotice(tag: 990_004) && pill.model.phase == .idle, "录完回到平时：不再弹出来")
        pill.notice("普通提示", tag: 990_010, action: "", seconds: 6) {}
        pill.set(.starting)
        check(pill.hasNotice(tag: 990_010) && !pill.isShowing(tag: 990_010), "开始录制：普通提示排回队列")
        pill.set(.recording)
        pill.set(.idle)
        check(pill.isShowing(tag: 990_010), "录完：普通提示接着显示")
        pill.cancelNotice(tag: 990_010)
        // Recording starts while the cancel notice is queued behind a regular one: also removed (the cancellation goes with this notice, not by tag: a later regular notice with the same tag is still requeued)
        pill.notice("普通提示", tag: 990_011, action: "", seconds: 6) {}
        CancelledRecording.showNotice(tag: 990_012) {}
        pill.set(.starting)
        check(!pill.hasNotice(tag: 990_012) && pill.hasNotice(tag: 990_011), "开始录制：排着的取消提示拿掉、普通提示留着")
        pill.dismissNotices()
        pill.notice("同一个编号的普通提示", tag: 990_012, action: "", seconds: 6) {}
        pill.set(.starting)
        check(pill.hasNotice(tag: 990_012), "用过的编号再来一条普通提示：开始录制时照旧排回去")
        pill.dismissNotices()
        // 5) Clicking "Restore" (restoring first dismisses this notice itself, see AppDelegate.restoreCancelled): the next queued notice isn't lost and shows after "Restoring…"
        CancelledRecording.showNotice(tag: 990_020) { pill.cancelNotice(tag: 990_020) }
        pill.notice("排在后面的提示", tag: 990_021, action: "", seconds: 6) {}
        check(pill.isShowing(tag: 990_020) && pill.hasNotice(tag: 990_021), "取消的提示显示着、另一条排在后面")
        pill.model.onNoticeAction()
        check(pill.model.phase == .done(L.t("cancel.restoring")) && pill.hasNotice(tag: 990_021),
              "点“恢复”：显示“\(L.t("cancel.restoring"))”，排着的那条还在（\(showing())）")
        wait(1.8)
        check(pill.isShowing(tag: 990_021), "说完：排着的那条接着显示（\(showing())）")
        pill.dismissNotices()
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }
}

// Debug: render the bottom pill's states and the result card as one image (the result card uses the content of a recording)
//   SayHere --pill-preview <output.png> [session dir]
if args.count >= 3, args[1] == "--pill-preview" {
    MainActor.assumeIsolated {
        func pill(_ phase: PillModel.Phase, hover: Bool = false, dock: PillDock = .bottom, remaining: Int? = nil,
                  action: String = L.t("learn.undo"), prominent: Bool = false) -> some View {
            let m = PillModel()
            m.phase = phase; m.hovering = hover; m.hint = L.t("pill.hint.fn", Shortcuts.talk.display); m.elapsed = 73
            m.remaining = remaining   // The countdown when nearing the per-recording limit
            m.levels = (0..<15).map { i in 0.25 + 0.6 * abs(sin(Double(i) * 0.9)) }
            m.dock = dock
            m.noticeAction = action
            m.noticeProminent = prominent
            return PillView(model: m).frame(width: dock == .bottom ? 600 : 380, height: dock == .bottom ? 100 : 320)
        }
        var draft = ResultDraft(session: "（没有指定会话目录）", dir: FileManager.default.temporaryDirectory)
        if args.count >= 4, let text = try? String(contentsOf: URL(fileURLWithPath: args[3]).appendingPathComponent("session.md"), encoding: .utf8) {
            draft = ResultDraft(session: text, dir: URL(fileURLWithPath: args[3]))
        }
        let view = HStack(alignment: .bottom, spacing: 24) {
            VStack(spacing: 0) {
                pill(.idle); pill(.idle, hover: true); pill(.starting); pill(.recording, hover: true); pill(.recording, remaining: 28)
                pill(.processing(L.t("progress.firstLoadModel"))); pill(.done(L.t("status.pasted")))
                pill(.notice(L.t("learn.added", "GLM")))   // Corrected a word: added to the vocabulary, with "Undo"
                pill(.notice(L.t("learn.ask", "GLM")), action: L.t("learn.add"), prominent: true)   // A word that was undone got corrected again: ask (the white "Add")
                pill(.notice(L.t("cancel.notice")), action: L.t("cancel.restore"))   // Recording cancelled: can be restored within a few seconds
                pill(.notice(L.t("account.signInLater")), action: L.t("account.signIn"))   // Not signed in, sign-in service temporarily unreachable: clicking "Sign In" opens the sign-in page
            }
            ResultEditor(draft: draft, interactive: false, onClose: {})
            // Docked on the right: idle, hover, recording, processing
            HStack(spacing: 0) {
                pill(.idle, dock: .right); pill(.idle, hover: true, dock: .right)
                pill(.recording, hover: true, dock: .right); pill(.processing(L.t("progress.polish")), dock: .right)
                pill(.notice(L.t("learn.added", "GLM")), dock: .right)
            }
            .background(Color.black.opacity(0.05))
        }
        .padding(20)
        .background(LinearGradient(colors: [Color(white: 0.93), Color(white: 0.78)], startPoint: .top, endPoint: .bottom))
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.cgImage {
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[2]))
            print("ok", img.width, img.height)
        }
    }
    exit(0)
}

/// Word-learning debug commands use a throwaway temporary vocabulary (VocabularyStore.temporary) and never touch the app's real one: if a test is killed halfway or crashes, the user's words aren't lost.
/// The "Learn from my corrections" switch still lives in the app's settings: note it here and reset it to the default (on); the returned function restores it after testing
func useTestVocabulary() -> () -> Void {
    // The switch also moves to in-memory settings: doesn't touch the app's own settings, two sessions running self-tests at the same time don't change each other's, and nothing is left in the Preferences folder
    let d = MemoryDefaults()
    let (oldSettings, oldStore) = (Vocabulary.settings, Vocabulary.store)
    Vocabulary.useSettingsForTesting(d)
    Vocabulary.useStoreForTesting(.temporary())
    // Self-tests never really ask the backend model: cases that test that path turn it on themselves and swap in a stub (CorrectionLearner.learnWordsCall)
    CorrectionLearner.modelAvailableOverride = false
    CorrectionLearner.modelBackoffUntil = .distantPast
    CorrectionLearner.learnWordsCall = nil
    CorrectionLearner.recordsOverride = false   // Independent of whether "Help improve Say Here" is on: cases that test that path turn it on themselves
    let mine = Vocabulary.store
    return {
        // Switch back to the previous one (the throwaway vocabulary swapped in at the start of debug commands); delete this run's temporary vocabulary and defaults domain
        Vocabulary.useSettingsForTesting(oldSettings)
        Vocabulary.useStoreForTesting(oldStore)
        mine.removeScratch()
    }
}

// Debug: the rules for learning words from edits (CorrectionRules): prints which words would be learned, doesn't change the vocabulary
//   SayHere --learn-check <original text> <edited text>     look at this pair
//   SayHere --learn-check                                   run a set of built-in examples, each checked against its expectation
if args.count >= 2, args[1] == "--learn-check" {
    func run(_ a: String, _ b: String) -> (learn: [String], pending: [String]) {
        let o = CorrectionRules.corrections(baseline: a, final: b, speech: a.components(separatedBy: "\n"))
        return (o.learn, o.pending.map { "\($0.from)→\($0.to)" })
    }
    if args.count >= 4 {
        let r = run(args[2], args[3])
        print("学:", r.learn, " 再见到一次才学:", r.pending)
        // When the model can be asked: the uncertain words (at most maxLearnedPerEdit per edit, counting the directly learned ones first) and the spots that would be sent to the model; "model only" words are learned only if the model says so
        let o = CorrectionRules.corrections(baseline: args[2], final: args[3], speech: args[2].components(separatedBy: "\n"))
        // (an English name changed to another common spelling doesn't ask the model and is learned only when the same pair comes a second time: see Outcome.noModel)
        let uncertain = o.pending.map(\.to).filter { !o.noModel.contains($0) }.prefix(max(0, CorrectionRules.maxLearnedPerEdit - o.learn.count))
        let pairs = CorrectionRules.modelPairs(baseline: args[2], final: args[3], speech: args[2].components(separatedBy: "\n"), terms: Set(uncertain))
        print("问模型的词:", Array(uncertain), " 只认模型:", o.modelOnly.sorted())
        print("发给模型:", pairs.map { "\($0.from) → \($0.to)" })
        exit(0)
    }
    // (original, edited, words that should be learned, words that should be noted first). Results depend on this Mac's spelling dictionary and system language
    let cases: [(String, String, [String], [String])] = [
        // Two sentences from a real recording
        ("去看一下 JRM 的存档，看看 JRM 还有没有在替用户做决定", "去看一下 GLM 的存档，看看 GLM 还有没有在替用户做决定", ["GLM"], []),
        ("看一下 AWS 的工单，然后再看一下 JRM 的账单", "看一下 AWS 的工单，然后再看一下 GLM 的账单", ["GLM"], []),
        ("让 JLM 再跑一遍", "让 GLM 再跑一遍", ["GLM"], []),
        ("让 glm 再跑一遍", "让 GLM 再跑一遍", ["GLM"], []),
        // A character added next to the word while correcting it
        ("去看一下 JRM 存档", "去看一下 GLM 的存档", ["GLM"], []),
        // Words the spell checker doesn't know, words with capitals inside, several words joined into one
        ("我们用 Whisper Flow 来做对比", "我们用 Wispr Flow 来做对比", ["Wispr"], []),
        ("数据库用的是 post gress", "数据库用的是 PostgreSQL", ["PostgreSQL"], []),
        ("把代码推到 github 上", "把代码推到 GitHub 上", ["GitHub"], []),
        ("I asked cloud code to fix it", "I asked Claude Code to fix it", ["Claude Code"], []),
        ("部署到 versel 上面", "部署到 Vercel 上面", ["Vercel"], []),
        ("用 k 8 s 部署", "用 k8s 部署", ["k8s"], []),
        // In a Chinese sentence, a capitalized word that isn't a common English word (Claude, Sirven, Typeless): counts as a proper noun
        ("cloud 帮我看一下这个问题", "Claude 帮我看一下这个问题", ["Claude"], []),
        ("好的。cloud 帮我看一下", "好的。Claude 帮我看一下", ["Claude"], []),
        ("让 claude 看一下", "让 Claude 看一下", ["Claude"], []),
        // Chinese: person names (even when only one character changes, the whole name is learned) are learned right away; two characters swapped at once that the system's word segmentation doesn't know (maybe a proper noun, maybe fragments of two adjacent words) are noted first
        ("把这个发给张伟看一下", "把这个发给章伟看一下", ["章伟"], []),
        ("把这个发给张伟看一下", "把这个发给章玮看一下", ["章玮"], []),
        ("去看一下质朴的存档", "去看一下智谱的存档", [], ["质 朴→智谱"]),
        ("发到非输上", "发到飞书上", [], ["非 输→飞书"]),
        ("你再趣勘一下", "你再去看一下", [], ["趣 勘→去看"]),
        ("打开优道词典查一下", "打开有道词典查一下", [], []),   // "有道" is a word the system's segmentation knows
        // Letters quite different but sounding alike (a real one: Typeless recognized as Tablets)
        ("我来看一下它有没有把词表的 UI 做出来，仿照 Tablets。", "我来看一下它有没有把词表的 UI 做出来，仿照 Typeless。", ["Typeless"], []),
        ("让 Shorvane 看一下这个问题", "让 Sirven 看一下这个问题", ["Sirven"], []),
        ("pls 帮我看一下", "PLEASE 帮我看一下", [], ["pls→PLEASE"]),
        ("周六去 Boston 出差", "周六去 Austin 出差", [], ["Boston→Austin"]),
        // Changing one's mind to a different proper noun that sounds quite different: noted first, learned when seen again
        ("今天先看 Claude 的结果", "今天先看 Codex 的结果", [], ["Claude→Codex"]),
        ("看一下 AWS 的工单", "看一下 GCP 的工单", [], ["AWS→GCP"]),
        ("导出成 PDF 发我", "导出成 PNG 发我", [], ["PDF→PNG"]),
        ("这个 UI 要改", "这个 UX 要改", [], ["UI→UX"]),
        ("周会改到 Monday", "周会改到 Tuesday", [], []),
        ("这个很重要", "这个 VERY 重要", [], ["很→VERY"]),
        ("用 k eight s 部署", "用 k8s 部署", [], ["k eight s→k8s"]),
        ("部署到 versel 上面", "部署到 vercel 上面", [], ["versel→vercel"]),
        // A model name with digits, the number unchanged and the letters misrecognized: learn; an abbreviation missing its first letter: learn
        ("用 JRM-4 跑一遍", "用 GLM-4 跑一遍", ["GLM-4"], []),
        ("用 GBT-4 跑一遍", "用 GPT-4 跑一遍", ["GPT-4"], []),
        ("换成 Kwen3 试试", "换成 Qwen3 试试", ["Qwen3"], []),
        ("我现在在手里面这个 LM", "我现在在手里面这个 GLM", ["GLM"], []),
        // Only spaces / case changed and the result is a name the spell checker doesn't know: learn; a regular word changed to uppercase in the middle of a Chinese sentence: noted first
        ("用 fig ma 画一下", "用 Figma 画一下", ["Figma"], []),
        ("部署到 super base 上", "部署到 Supabase 上", ["Supabase"], []),
        ("用 cursor 改一下", "用 Cursor 改一下", [], ["cursor→Cursor"]),
        // Four kinds found in review that would be learned wrongly: now either not learned or noted first
        ("会议改到 10am", "会议改到 10pm", [], []),
        ("文件有 20MB", "文件有 20GB", [], []),
        ("超时设成 100ms", "超时设成 100s", [], []),
        ("这是 B2B 的业务", "这是 B2C 的业务", [], []),
        ("把 ID 发我", "把 IP 发我", [], ["ID→IP"]),
        ("硬盘有 500 个 GB", "硬盘有 500 个 TB", [], ["GB→TB"]),
        ("接口走 HTTP", "接口走 HTTPS", [], []),
        ("改一下 Config", "改一下 Configs", [], []),
        ("这是 Webhook 的事", "这是 Webhooks 的事", [], []),
        ("这是 MVP 的范围", "这是 MVC 的范围", [], ["MVP→MVC"]),
        ("看 P99", "看 P95", [], []),
        ("换一块 CPU", "换一块 GPU", [], ["CPU→GPU"]),
        ("问一下 CEO", "问一下 CTO", [], ["CEO→CTO"]),
        ("周会改到 Sunday", "周会改到 Monday", [], []),
        ("这个 Model 不太对", "这个 Modal 不太对", [], ["Model→Modal"]),
        ("点一下 Review", "点一下 Preview", [], ["Review→Preview"]),
        ("用 Boat 号回复他", "用 Bot 号回复他", [], ["Boat→Bot"]),
        ("换成 USB-A 的线", "换成 USB-C 的线", [], []),
        ("Their going home now", "Theyre going home now", [], ["Their→Theyre"]),
        // Similar-sounding but not identical Chinese (the recognizer turned a name it had never heard into similar-sounding characters, plus an extra / swallowed syllable):
        // what looks like a new word is uncertain, asked of the model / learned on the same pair's second time; names aren't learned right away either; regular words, cross-word fragments and ones with function words at both ends aren't learned
        ("这目前怎么今天没来呀？", "铮沐剑一怎么今天没来呀？", [], ["这 目 前→铮沐剑一"]),
        ("我昨天碰到牛见过了", "我昨天碰到刘建国了", [], ["牛 见 过→刘建国"]),   // The system takes it for a person name: still only uncertain (the previous version learned it right away)
        ("我们现在已闻市场比日语市场小好多", "我们现在英文市场比日语市场小好多", [], []),   // The previous version learned "英文市场" right away (taken for a place name)
        ("我们有已根方案", "我们有一个方案", [], []),         // A regular word (previous version: uncertain)
        ("我部吃道他来不来", "我不知道他来不来", [], []),     // Splits "知道" (previous version: uncertain)
        ("我觉得认真最重要", "我觉得人生最重要", [], []),     // ren zhen ≈ ren sheng, but "人生" is a regular word
        ("然后它改一改吧，跟其他同学学习一下", "让他改一改吧，跟其他同学学习一下", [], []),   // A real one: just one syllable missing, the rest the same
        ("他说一钱水过这个", "他以前说过这个", [], []),       // shui / shuo aren't alike; "以" is a function word
        ("你刚译家这个文章", "你看一下这个文章", [], []),     // A regular character plus a regular word (看|一下; previous version: uncertain)
        ("我们没以跟模板都要改", "我们每一个模板都要改", [], []),   // 每|一个 (previous version: uncertain)
        ("你让 AI 写个草稿，现往之后给我看", "你让 AI 写个草稿，写完之后给我看", [], []),   // Ends in a complement (previous version: uncertain)
        ("还是博主主动伴套我们了呀", "还是博主主动帮到我们了呀", [], []),
        ("我昨天碰到牛之城了", "我昨天碰到刘志成了", [], ["牛 之 城→刘志成"]),   // Names ending in "成" are still uncertain (成 doesn't count as a complement)
        // English inflections, spoken contractions: not new words (a capitalized one in a Chinese sentence used to be noted as "not enough evidence" and asked of the model,
        // contractions the spell checker didn't know were asked of the model too, and capitalized contractions were learned right away)
        ("Ran 得很快", "Run 得很快", [], []),
        ("Children 先走", "Child 先走", [], []),
        ("Stopped 了再说", "Stop 了再说", [], []),
        ("Running 状态不对", "Run 状态不对", [], []),
        ("Use 场景不多", "Using 场景不多", [], []),
        ("let me 看一下", "Lemme 看一下", [], []),   // Used to learn Lemme right away
        ("got to 走了", "Gotta 走了", [], []),       // Used to learn Gotta right away
        ("going to 去吧", "Gonna 去吧", [], []),
        ("want to 去吧", "Wanna 去吧", [], []),
        ("I have to go", "I hafta go", [], []),
        // Deliberately written as a proper noun (all caps, capitalized mid-sentence): not checked as irregular inflections or spoken contractions; same as before
        ("Turn on the lead light", "Turn on the LED light", [], []),   // A regular word changed to a common abbreviation: neither learned nor asked (used to be noted and asked of the model)
        ("I think the feed will cut rates", "I think the Fed will cut rates", ["Fed"], []),
        ("我昨天和 Run 聊了", "我昨天和 Ran 聊了", [], ["Run→Ran"]),
        ("这个 cause 不错", "这个 COS 不错", [], ["cause→COS"]),
        ("他 Ran 很快", "他 Run 很快", [], ["Ran→Run"]),
        // A trailing possessive 's isn't part of the word (used to note JRM's→GLM's)
        ("Ask JRM's team", "Ask GLM's team", ["GLM"], []),
        ("看一下 JRM’s 存档", "看一下 GLM’s 存档", ["GLM"], []),
        // Only adding / removing 's, or 's replacing a neighboring "的": the word didn't change, not learned (the previous version learned CEO, Claude, iPhone right away and asked the model about Apple, Monday)
        ("use the CEO plan", "use the CEO's plan", [], []),
        ("use the CEO's plan", "use the CEO plan", [], []),
        ("用 Claude's 模型", "用 Claude 模型", [], []),
        ("我喜欢 Apple 产品", "我喜欢 Apple's 产品", [], []),
        ("我们 Monday 开会", "我们 Monday's 开会", [], []),
        ("Ask the GLM team", "Ask the GLM's team", [], []),
        // A regular word changed to a common abbreviation or its plural (eval set): neither learned nor asked (CEO, LEDs used to be learned right away)
        ("Ask the ceo", "Ask the CEO", ["CEO"], []),   // Only the case changed: still learned (the user is teaching the recognizer to write the abbreviation in capitals)
        ("用 Sso 登录", "用 SSO 登录", ["SSO"], []),
        ("看一下 okr", "看一下 OKR", ["OKR"], []),
        ("用 Cpu 跑", "用 GPU 跑", [], ["Cpu→GPU"]),   // The original is an abbreviation written in lowercase, not a regular word: still noted first
        ("she leads", "she LEDs", [], []),            // An English regular word changed to a common abbreviation spelled with other letters: neither learned nor asked
        ("Leads are bright", "LEDs are bright", [], []),
        ("用 Lead 灯", "用 LED 灯", [], []),
        // An English name changed to another common spelling (eval set): both are dictionary names, and one edit doesn't tell which one this person uses: not learned right away, the model isn't asked,
        // learned when the same pair comes a second time; the same anywhere in the sentence (it used to need the system to recognize a person name, which failed in other positions)
        ("Steven said it's fine", "Stephen said it's fine", [], ["Steven→Stephen"]),
        ("Ask Sara", "Ask Sarah", [], ["Sara→Sarah"]),
        ("Ask Sara now", "Ask Sarah now", [], ["Sara→Sarah"]),
        ("Brian is here", "Bryan is here", [], ["Brian→Bryan"]),
        ("Ask Zoe", "Ask Zoey", [], ["Zoe→Zoey"]),
        ("Aiden is here", "Aidan is here", [], ["Aiden→Aidan"]),
        ("Ask Ann", "Ask Anne", [], ["Ann→Anne"]),
        ("Sophie said hi", "Sofie said hi", [], ["Sophie→Sofie"]),
        ("Thanks John, talk soon", "Thanks Jon, talk soon", ["Jon"], []),   // Lowercase "john" is also a word: doesn't go this way, same as before (the system recognizes a person name and learns it right away)
        ("Please forward this to Katherine in finance.", "Please forward this to Kathryn in finance.", [], ["Katherine→Kathryn"]),
        // The original is a regular word (Cloud, Mark): the name was heard as a regular word, doesn't go this way, same as before
        ("Ask Cloud to review it", "Ask Claude to review it", ["Claude"], []),
        ("Sofia said hi", "Sophia said hi", [], ["Sofia→Sophia"]),
        ("Ask Sofia", "Ask Sophia", [], ["Sofia→Sophia"]),
        ("Ask Will", "Ask Bill", [], []),          // Pronounced differently, and Bill is also a regular word: not a spelling variant
        ("Hi Rose", "Hi Roz", [], ["Rose→Roz"]),  // Roz isn't in the dictionary: still uncertain, asked of the model
        // Not English name spellings (review): German nouns, apostrophe contractions, too short, weekdays / months / holidays, misspelled place names
        ("Mein Fater ist heute nicht hier im Haus", "Mein Vater ist heute nicht hier im Haus", [], []),
        ("Ich trinke gern Kafe am Morgen mit Milch", "Ich trinke gern Kaffee am Morgen mit Milch", [], []),
        ("Ich habe heute einen Wahl im Meer gesehen", "Ich habe heute einen Wal im Meer gesehen", [], []),
        ("Das Hause ist sehr gross und schön heute", "Das Haus ist sehr gross und schön heute", [], []),
        ("I'm going home now", "Im going home now", [], []),
        ("I've seen it", "Ive seen it", [], []),
        ("Cc me on it", "Ck me on it", [], []),
        ("Sundae works for me", "Sunday works for me", [], []),
        ("Mundy is fine", "Monday is fine", [], []),
        ("Jully is hot", "July is hot", [], []),
        ("Christmass is coming", "Christmas is coming", [], []),
        ("I flew to Pariss", "I flew to Paris", [], []),
        ("我们看 iPhone 的屏幕", "我们看 iPhone's 屏幕", [], []),
        ("这样会造成伤害", "这样会造成上海", [], []),
        ("明天去中官村", "明天去中关村", ["中关村"], []),
        ("这个是他作的不好", "这个是他做得不好", [], []),
        ("我以为是这样", "我一位是这样", [], []),
        ("他门再做了", "他们在做了", [], []),
        // Shouldn't be learned: ordinary homophones, common words, typos, only digits changed, case, punctuation, stretched characters, rewrites, characters the user added
        ("这次改动设计到三个模块", "这次改动涉及到三个模块", [], []),
        ("这个页面的涉及不太好看", "这个页面的设计不太好看", [], []),
        ("明天下午的回忆改到三点", "明天下午的会议改到三点", [], []),
        ("歧视这个问题不大", "其实这个问题不大", [], []),
        ("阿里把把的财报", "阿里巴巴的财报", [], []),
        ("这个 model 不太对", "这个 modal 不太对", [], []),
        ("他门已经在做了", "他们已经在做了", [], []),
        ("我在看一下", "我再看一下", [], []),
        ("这个放到 Q3 再做", "这个放到 Q4 再做", [], []),
        ("升级到 v1.2 再说", "升级到 v1.3 再说", [], []),
        ("超时设成 100ms", "超时设成 200ms", [], []),
        ("用 gpt-4 跑一遍", "用 gpt-5 跑一遍", [], []),
        ("一共有 15 个", "一共有 50 个", [], []),
        ("the plan is ready", "The plan is ready", [], []),
        ("this is not ok", "this is NOT ok", [], []),
        ("this is so cool", "this is so coool", [], []),
        ("Ich habe einem Hund und ein Haus", "Ich habe einen Hund und ein Haus", [], []),
        ("看一下存档", "看一下账单", [], []),
        ("好的，就这样", "好的。就这样", [], []),
        ("去看一下 JRM 的存档", "帮我把 GLM 上个月的账单导出来发给财务", [], []),
        ("去看一下 JRM 的存档", "去看一下 JRM 的存档，顺便看看 GLM", [], []),
        ("去看一下 JRM 的存档", "去看一下 JRM 的存档", [], []),
        // Things that look like passwords, keys, IDs: neither learned nor noted (all six of these used to go on the "learn when seen again" list, stored in plain text in settings)
        ("我的密码是 hunter two", "我的密码是 P4ssw0rd99", [], []),
        ("看一下 ticket ABC 的进度", "看一下 ticket ABC-4821 的进度", [], []),
        ("把 key 设成 test key", "把 key 设成 sk9fJ2kd83jFx", [], []),
        ("提交号是 abc", "提交号是 3f9a2b7c", [], []),
        ("暗号是 tiger", "暗号是 Tiger2024x", [], []),
        // Uncertain, handed to the model (eval prototype 2): several lowercase words joined into one unknown word, one character changed in a proper noun, names from code; at most 3 at a time
        ("用 red is 做缓存", "用 redis 做缓存", [], ["red is→redis"]),
        ("模型是越之暗面的", "模型是月之暗面的", [], ["越→月"]),
        ("调用 get user by id 拿数据", "调用 getUserById 拿数据", [], ["get user by id→getUserById"]),
        ("把 JRM、Gira 和 Whisper Flow 都换掉", "把 GLM、Jira 和 Wispr Flow 都换掉", ["GLM", "Jira", "Wispr"], []),
        ("用 iphone 测", "用 iPhone 测", ["iPhone"], []),
        ("编号 x y z", "编号 ab12-cd34", [], []),
        // Model names with a version number or parameter count are learned as usual
        ("用 lama 3.1 70B 跑", "用 Llama-3.1-70B 跑", ["Llama-3.1-70B"], []),
        ("升级到 IOS 17 之后", "升级到 iOS17 之后", ["iOS17"], []),
        ("换成 GPT 5 试试", "换成 GPT-5 试试", ["GPT-5"], []),
    ]
    var failed = 0
    for (a, b, learn, pending) in cases {
        let r = run(a, b)
        let ok = r.learn == learn && r.pending == pending
        if !ok { failed += 1 }
        print(ok ? "✓" : "✗", a, "→", b, "  学:", r.learn, r.pending.isEmpty ? "" : "记着: \(r.pending)", ok ? "" : "  （预期 学: \(learn) 记着: \(pending)）")
    }
    // Look for edits only in the pasted text: edits elsewhere in the input field are ignored; when an identical sentence already comes earlier, take the later one
    let o1 = CorrectionRules.corrections(baseline: "之前写的 JRM 不要动。\n去看一下 JRM 的存档", final: "之前写的 XYZ 不要动了。\n去看一下 GLM 的存档",
                                         speech: ["去看一下 JRM 的存档"])
    let o2 = CorrectionRules.corrections(baseline: "去看一下 JRM 的存档\n去看一下 JRM 的存档", final: "去看一下 JRM 的存档\n去看一下 GLM 的存档",
                                         speech: ["去看一下 JRM 的存档"])
    let o3 = CorrectionRules.corrections(baseline: "去看一下 JRM 的存档\n去看一下 JRM 的存档", final: "去看一下 GLM 的存档\n去看一下 JRM 的存档",
                                         speech: ["去看一下 JRM 的存档"])
    for (name, got, want) in [("别处的改动不看", o1.learn + o1.pending.map(\.to), ["GLM"]), ("改后面那句", o2.learn, ["GLM"]), ("改前面那句（不是这次贴的）", o3.learn, [])] {
        let ok = got == want
        if !ok { failed += 1 }
        print(ok ? "✓" : "✗", name, got)
    }
    // Learning while editing: several evaluations within the same tracking (stop after editing, edit again, revert, click Undo, final settlement), and how the vocabulary and the pill's notice should change.
    // Uses a throwaway temporary vocabulary (see useTestVocabulary), doesn't touch the app's vocabulary
    var steps = 0
    MainActor.assumeIsolated {
        let endTestVocabulary = useTestVocabulary()
        let learner = CorrectionLearner.shared, pill = PillController.shared
        let listSep = L.t("clip.listSep")
        /// What the pill should say: "Added to dictionary: ..." (with Undo), "Add ... to your dictionary?" (words undone / deleted before)
        func added(_ t: [String]) -> String { L.t("learn.added", t.joined(separator: listSep)) }
        func asks(_ t: [String]) -> String { L.t("learn.ask", t.joined(separator: listSep)) }
        func short(_ t: [String]) -> String { t.count > 6 ? "\(t.count) 个，最后是 \(t.suffix(2))" : "\(t)" }
        /// Compare: which words are in the vocabulary, what the pill's notice says (nil = no notice)
        @MainActor func check(_ name: String, terms want: [String], says: String?) {
            steps += 1
            var shown: String?
            if case .notice(let m) = pill.model.phase { shown = CorrectionLearner.plainWording(m) }   // "Added to dictionary: GLM (was heard as JRM)" is compared as "Added to dictionary: GLM" (the original wording is compared directly at the end of --learn-track-check and in --learn-wording-check)
            let ok = Vocabulary.terms == want && shown == says
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, " 词表:", short(Vocabulary.terms), " 提示:", shown ?? "无", ok ? "" : "  （预期 词表: \(short(want)) 提示: \(says ?? "无")）")
        }
        /// Evaluate once, then compare
        @MainActor func step(_ name: String, id: Int, _ base: String, _ text: String, last: Bool = false, confirmed: Bool = true,
                  terms want: [String], says: String?) {
            learner.evaluate(id: id, baseline: base, final: text, speech: [base], last: last, confirmed: confirmed)
            check(name, terms: want, says: says)
        }
        /// Click the notice's button (Undo / Add), compare the vocabulary and what the pill says after the click (nil = says nothing, straight back to idle)
        @MainActor func click(_ name: String, terms want: [String], says: String?, rejected: [String] = [], notRejected: [String] = []) {
            pill.model.onNoticeAction()
            steps += 1
            let phaseOK: Bool
            if let says {   // Wording that includes "what it was corrected from" is compared against the original wording
                if case .done(let m) = pill.model.phase { phaseOK = CorrectionLearner.plainWording(m) == says } else { phaseOK = false }
            } else { phaseOK = pill.model.phase == .idle }
            let ok = Vocabulary.terms == want && phaseOK && rejected.allSatisfy(Vocabulary.wasRejected)
                && !notRejected.contains(where: Vocabulary.wasRejected)
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, " 词表:", short(Vocabulary.terms), " 胶囊:", pill.model.phase, ok ? "" : "  （预期 词表: \(short(want)) 说: \(says ?? "无")）")
            pill.set(.idle)
        }
        @MainActor func expect(_ name: String, _ ok: Bool, _ detail: String = "") {
            steps += 1
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, detail)
        }
        @MainActor func clear() {
            pill.dismissNotices()
            learner.forgetForTesting()   // Tracking left unsettled by the previous test (called evaluate directly, never reached last) isn't carried into the next
            Vocabulary.replaceForTesting(.init())
            Vocabulary.settings.removeObject(forKey: "vocabularyAutoLearn")
        }

        let base = "去看一下 ZJRM 的存档", good = "去看一下 ZGLM 的存档"
        step("改完停手：马上加进词表，说“已加入”", id: 1, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        expect("加的词标成学到的", Vocabulary.isAuto("ZGLM"))
        step("同一版再算一次：不变", id: 1, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        step("接着改成另一个词：ZGLM 拿掉、换成 ZGLN，提示就地换掉", id: 1, base, "去看一下 ZGLN 的存档", terms: ["ZGLN"], says: added(["ZGLN"]))
        step("改回原样：拿掉，提示收起", id: 1, base, base, terms: [], says: nil)
        step("又改对了：再加", id: 1, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        click("点“撤销”：从词表拿掉，记成撤销过的", terms: [], says: L.t("learn.removed", "ZGLM"), rejected: ["ZGLM"])
        step("撤销之后同一版再算（发出去）：这次跟踪里不再管它，不加也不问", id: 1, base, good, last: true, terms: [], says: nil)
        step("另一次跟踪里又改对撤销过的词：不自动加，改成问", id: 2, base, good, terms: [], says: asks(["ZGLM"]))
        click("点“加入”：加进词表，不再算撤销过", terms: ["ZGLM"], says: added(["ZGLM"]), notRejected: ["ZGLM"])
        step("点了“加入”之后又改回去：词还在（是用户自己点的）", id: 2, base, base, terms: ["ZGLM"], says: nil)
        step("发出去（最后结算）", id: 2, base, good, last: true, terms: ["ZGLM"], says: nil)
        step("另一次跟踪里同样的修改：词表里有了，不动", id: 3, base, good, last: true, terms: ["ZGLM"], says: nil)
        let beforeDelete = Vocabulary.terms
        Vocabulary.terms = []
        Vocabulary.edited(before: beforeDelete)
        expect("在词表页面删掉学到的词：记成删过的", Vocabulary.wasRejected("ZGLM"))
        step("删掉之后又改对：改成问", id: 4, base, good, terms: [], says: asks(["ZGLM"]))
        step("问着的时候改回去：收回", id: 4, base, base, terms: [], says: nil)
        step("又改对：再问", id: 4, base, good, terms: [], says: asks(["ZGLM"]))
        pill.dismissNotices()   // Not clicked, the notice went away by itself
        step("问了没点、提示收起之后发出去：不加，也不问第二遍", id: 4, base, good, last: true, terms: [], says: nil)
        Vocabulary.addManual(["ZGLM"])
        expect("手动加回去：不再算删过", !Vocabulary.wasRejected("ZGLM") && !Vocabulary.isAuto("ZGLM"))
        let manualBefore = Vocabulary.terms
        Vocabulary.terms = []
        Vocabulary.edited(before: manualBefore)
        expect("删掉手动加的词：不算删过学到的词（下次改对照常自动加）", !Vocabulary.wasRejected("ZGLM"))
        clear()
        step("没法确定这一版是改完了的：不加", id: 5, base, good, last: true, confirmed: false, terms: [], says: nil)
        step("加了之后", id: 6, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        step("结算时没法确定最后一版，但词还成立：留着", id: 6, base, good, last: true, confirmed: false, terms: ["ZGLM"], says: added(["ZGLM"]))
        clear()

        // Two words corrected at once: added together, one notice; Undo removes both
        let two = "让 ZJRM 和 Whisper Flow 对比一下", twoGood = "让 ZGLM 和 Wispr Flow 对比一下"
        let oneGood = "让 ZGLM 和 Whisper Flow 对比一下", otherGood = "让 ZJRM 和 Wispr Flow 对比一下"
        step("一次改对两个词：一起加，一条提示", id: 20, two, twoGood, terms: ["ZGLM", "Wispr"], says: added(["ZGLM", "Wispr"]))
        click("点“撤销”：两个都拿掉", terms: [], says: L.t("learn.removed", "ZGLM" + listSep + "Wispr"), rejected: ["ZGLM", "Wispr"])
        clear()
        // After the notice has gone away: removal is silent, re-adding when it holds again is silent too; only newly appearing words get another notice
        step("先改对一个：加", id: 21, two, oneGood, terms: ["ZGLM"], says: added(["ZGLM"]))
        pill.dismissNotices()   // Went away when time was up
        step("提示收起后又改对另一个：只说新的那个", id: 21, two, twoGood, terms: ["ZGLM", "Wispr"], says: added(["Wispr"]))
        click("点“撤销”：只拿掉提示上说的 Wispr", terms: ["ZGLM"], says: L.t("learn.removed", "Wispr"), rejected: ["Wispr"], notRejected: ["ZGLM"])
        step("提示收起之后把 ZGLM 改回去：不声不响地拿掉，不弹提示", id: 21, two, otherGood, terms: [], says: nil)
        step("又改对 ZGLM：不声不响地加回去（刚才说过了）；撤销过的 Wispr 不再管", id: 21, two, twoGood, terms: ["ZGLM"], says: nil)
        step("发出去：不变", id: 21, two, twoGood, last: true, terms: ["ZGLM"], says: nil)
        clear()
        step("一起加两个", id: 22, two, twoGood, terms: ["ZGLM", "Wispr"], says: added(["ZGLM", "Wispr"]))
        step("把其中一个改回去（提示还在）：拿掉它，提示就地换成剩下的", id: 22, two, oneGood, terms: ["ZGLM"], says: added(["ZGLM"]))
        click("这时点“撤销”：拿掉剩下的那个", terms: [], says: L.t("learn.removed", "ZGLM"), rejected: ["ZGLM"])
        clear()

        // Undo must restore exactly: old words pushed out for new ones when the vocabulary was full go back in place; when manually added words fill it, nothing can be added, and we say so
        func manual(_ n: Int) -> [String] { (1...n).map { "手动词\($0)" } }
        Vocabulary.terms = manual(298)
        Vocabulary.addLearned(["旧词甲", "旧词乙"])
        step("词表满了，其中两个是以前学到的：挤掉它们，这一次的两个都加进去", id: 30, two, twoGood,
             terms: manual(298) + ["ZGLM", "Wispr"], says: added(["ZGLM", "Wispr"]))
        click("点“撤销”：拿掉这两个，挤掉的旧词原样放回", terms: manual(298) + ["旧词甲", "旧词乙"], says: L.t("learn.removed", "ZGLM" + listSep + "Wispr"))
        expect("放回的旧词还标成学到的", Vocabulary.isAuto("旧词甲") && Vocabulary.isAuto("旧词乙"))
        clear()
        Vocabulary.terms = manual(10)
        Vocabulary.addLearned(["旧词甲"])
        Vocabulary.terms = Array(Vocabulary.terms.suffix(1)) + manual(299)   // Old word "旧词甲" is first
        step("词表满了，只有一个是以前学到的，一次改对两个：挤掉它，只放得下一个", id: 31, two, twoGood,
             terms: manual(299) + ["ZGLM"], says: added(["ZGLM"]))
        step("改回去：拿掉 ZGLM，旧词甲放回最前面（排在后面的“没能加入 Wispr”接着显示）", id: 31, two, two, terms: ["旧词甲"] + manual(299),
             says: L.t("learn.notAdded", "Wispr"))
        clear()
        Vocabulary.terms = manual(300)
        step("词表被 300 个手动加的词占满：加不进，说一声", id: 32, base, good, terms: manual(300), says: L.t("learn.notAdded", "ZGLM"))
        pill.dismissNotices()
        step("同一次跟踪里再算：不再说", id: 32, base, good, last: true, terms: manual(300), says: nil)
        clear()
        step("加了 ZGLM", id: 33, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        Vocabulary.addManual(["ZGLM"])
        click("提示还在时用户在词表里手动加了它，再点“撤销”：手动的词不拿，什么也不说", terms: ["ZGLM"], says: nil, notRejected: ["ZGLM"])
        clear()

        // "Learn when seen again" words are recorded only at the final settlement: no matter how many evaluations while editing, nothing is recorded
        let b2 = "今天先看 Claude 的结果", e2 = "今天先看 Codex 的结果"
        step("改主意的词，边改边学时算一次：不加也不记", id: 8, b2, e2, terms: [], says: nil)
        step("同上再算一次", id: 8, b2, e2, terms: [], says: nil)
        step("第一次结算：只记下来", id: 8, b2, e2, last: true, terms: [], says: nil)
        step("另一次跟踪里又改了同一对：一改完就加（不用等结算）", id: 9, b2, e2, terms: ["Codex"], says: added(["Codex"]))
        step("改回去：拿掉", id: 9, b2, b2, terms: [], says: nil)
        step("又改成它：照样一改就加（“见过一次”的记录在拿掉时放回去了）", id: 9, b2, e2, last: true, terms: ["Codex"], says: added(["Codex"]))
        clear()

        // A lowercase word the spell checker doesn't know (ServerBrush → cerebras): learned the second time, and what's learned is how the user typed it, lowercase stays lowercase
        let b4 = "我们试一下 ServerBrush 的接口", e4 = "我们试一下 cerebras 的接口"
        step("ServerBrush → cerebras 第一次：只记着", id: 44, b4, e4, last: true, terms: [], says: nil)
        step("又一次：加进去的是用户打的 cerebras", id: 45, b4, e4, terms: ["cerebras"], says: added(["cerebras"]))
        clear()

        // A word added while half typed: completed later, but the final version can't be determined at settlement (cleared right after editing); half a word mustn't stay in the vocabulary
        let b3 = "我们用 Whisper Flow 来做对比", wisp = "我们用 Wisp Flow 来做对比", wispr = "我们用 Wispr Flow 来做对比"
        step("打到 Wisp 停了一会儿：加 Wisp", id: 10, b3, wisp, terms: ["Wisp"], says: added(["Wisp"]))
        step("补成 Wispr 后马上清空，最后一版没法确定：Wisp 拿掉，Wispr 也不加，提示收起", id: 10, b3, wispr, last: true, confirmed: false, terms: [], says: nil)
        step("（另一次）打到 Wisp 停了一会儿：加 Wisp", id: 11, b3, wisp, terms: ["Wisp"], says: added(["Wisp"]))
        step("补成 Wispr 后清空，最后一版能确定：换成 Wispr，提示就地换掉", id: 11, b3, wispr, last: true, terms: ["Wispr"], says: added(["Wispr"]))
        clear()

        // Chinese proper nouns (not person names): only noted the first time, learned when corrected to it a second time
        step("质朴 → 智谱 第一次：只记着", id: 12, "去看一下质朴的存档", "去看一下智谱的存档", last: true, terms: [], says: nil)
        step("知普 → 智谱 又一次：改完就加", id: 13, "用知普的模型跑", "用智谱的模型跑", terms: ["智谱"], says: added(["智谱"]))
        clear()
        // Similar-sounding Chinese names (这目前 → 铮沐剑一): same when the model can't be asked; only noted the first time, learned when corrected to it a second time
        let mk = "这目前怎么今天没来呀？", mkFixed = "铮沐剑一怎么今天没来呀？"
        // Noted per (original, edited) pair: correcting a different misreading to the same word doesn't count as the second time; it's learned when the same recognition error happens again
        step("这目前 → 铮沐剑一 第一次（问不了模型）：只记着", id: 18, mk, mkFixed, last: true, terms: [], says: nil)
        expect("读音相近的按这一对记“见过一次”，不按词记", Vocabulary.seenBefore("这 目 前\u{1F}铮沐剑一") && !Vocabulary.seenBefore("铮沐剑一"))
        step("从别的读音（郑目前）改成铮沐剑一：不算第二次，只记着", id: 19, "郑目前说他晚点到", "铮沐剑一说他晚点到", last: true, terms: [], says: nil)
        step("又一次 这目前 → 铮沐剑一：改完就加", id: 24, mk, mkFixed, terms: ["铮沐剑一"], says: added(["铮沐剑一"]))
        clear()
        // The per-pair "seen once": cleared when the word is learned into the vocabulary (doesn't take one of the 200 slots, so when the word is later pushed out the same pair isn't learned straight back); restored on undo / removal
        let pairKey = "这 目 前\u{1F}铮沐剑一"
        Vocabulary.noteSeen(pairKey)
        let pairAdd = Vocabulary.addLearnedTracked(["铮沐剑一"])
        expect("学进词表：按对记的“见过一次”一起清掉", !Vocabulary.seenBefore(pairKey) && pairAdd.added.first?.seenPairs == [pairKey])
        Vocabulary.removeLearned(pairAdd.added)
        expect("拿掉：按对记的“见过一次”放回去", Vocabulary.seenBefore(pairKey) && !Vocabulary.has("铮沐剑一"))
        clear()
        // A similar-sounding edit the system takes for a person name (刘建国): not learned right away either, only noted the first time
        step("牛见过 → 刘建国 第一次：不当场学", id: 25, "我昨天碰到牛见过了", "我昨天碰到刘建国了", last: true, terms: [], says: nil)
        clear()
        expect("nearSound：zhe mu qian ≈ zheng mu jian (+yi)；读音一样的、不像的、只有一个音节对上的不算",
               CorrectionRules.nearSound("这目前", "铮沐剑一") && CorrectionRules.nearSound("公司", "工资")
               && !CorrectionRules.nearSound("涉及", "设计") && !CorrectionRules.nearSound("存档", "账单")
               && !CorrectionRules.nearSound("张三", "李四") && !CorrectionRules.nearSound("方案", "计划")
               && !CorrectionRules.nearSound("急", "及时") && !CorrectionRules.nearSound("这目前", "铮沐剑一郎君")
               && !CorrectionRules.nearSound("然后它", "让他")
               // Two the same and one completely different (tou / qian, shui / shuo) doesn't count; none similar at all doesn't count either
               && !CorrectionRules.nearSound("这木头", "这目前") && !CorrectionRules.nearSound("一钱水", "以前说")
               && !CorrectionRules.nearSound("事件", "实践"))
        expect("isInflection：词尾、双写辅音、去 e、y 变 i、不规则的；别的词不算",
               CorrectionRules.isInflection("config", "configs") && CorrectionRules.isInflection("stopped", "stop")
               && CorrectionRules.isInflection("run", "running") && CorrectionRules.isInflection("ran", "run")
               && CorrectionRules.isInflection("went", "go") && CorrectionRules.isInflection("children", "child")
               && CorrectionRules.isInflection("making", "make") && CorrectionRules.isInflection("used", "use")
               && CorrectionRules.isInflection("cities", "city") && CorrectionRules.isInflection("tried", "try")
               && !CorrectionRules.isInflection("whisper", "wispr") && !CorrectionRules.isInflection("model", "modal")
               && !CorrectionRules.isInflection("ran", "go") && !CorrectionRules.isInflection("run", "run")
               // Doubling only for "consonant + vowel + consonant" endings; irregular: false (written to look like a proper noun) only accepts s es ed ing
               && !CorrectionRules.isInflection("seem", "seemmed") && CorrectionRules.isInflection("lead", "led")
               && !CorrectionRules.isInflection("lead", "led", irregular: false) && !CorrectionRules.isInflection("run", "running", irregular: false)
               && CorrectionRules.isInflection("http", "https", irregular: false))
        expect("nameKey：拼法不同的同一个名字一样，念起来不同的不一样；isCommonAcronym 认复数",
               [("Steven", "Stephen"), ("Sara", "Sarah"), ("Mark", "Marc"), ("Rob", "Robb"), ("Aiden", "Aidan"), ("Sofia", "Sophia")]
                .allSatisfy { CorrectionRules.nameKey($0.0) == CorrectionRules.nameKey($0.1) }
               && CorrectionRules.nameKey("Will") != CorrectionRules.nameKey("Bill") && CorrectionRules.nameKey("Mark") != CorrectionRules.nameKey("Max")
               && CorrectionRules.isCommonAcronym("LEDs") && CorrectionRules.isCommonAcronym("CEO") && !CorrectionRules.isCommonAcronym("GLM")
               && !CorrectionRules.isCommonAcronym("Leds"))

        // Whatever it was misrecognized as before, correcting to the same word a second time learns it
        step("curser → Cursor 第一次：只记着", id: 14, "用 curser 改一下", "用 Cursor 改一下", last: true, terms: [], says: nil)
        step("cursor → Cursor 又一次：加", id: 15, "让 cursor 看一下", "让 Cursor 看一下", last: true, terms: ["Cursor"], says: added(["Cursor"]))
        clear()

        // Edits in the result card: added first just the same, with Undo; a word undone before asks when corrected again
        CorrectionLearner.learn(baseline: base, final: good, speech: [base])
        check("结果卡片里改对：加进词表，说“已加入”", terms: ["ZGLM"], says: added(["ZGLM"]))
        click("点“撤销”", terms: [], says: L.t("learn.removed", "ZGLM"), rejected: ["ZGLM"])
        CorrectionLearner.learn(baseline: base, final: good, speech: [base])
        check("结果卡片里又改对撤销过的词：改成问", terms: [], says: asks(["ZGLM"]))
        clear()

        // A word the user was already told was added: not removed when the whole sentence is later reworded (the rules count it as a rewrite and give no words); removed only when its own spot is changed back
        let en = "Ask JRM about the invoice today", enFixed = "Ask GLM about the invoice today"
        let enRephrased = "Ask GLM about that bill now", enReverted = "Ask JRM about that bill now"
        step("JRM → GLM：加", id: 50, en, enFixed, terms: ["GLM"], says: added(["GLM"]))
        step("接着整句换了说法（规则那边算重写）：GLM 还在，提示不变", id: 50, en, enRephrased, terms: ["GLM"], says: added(["GLM"]))
        pill.dismissNotices()
        step("提示收起后又改了几处：还在", id: 50, en, enRephrased + " please", terms: ["GLM"], says: nil)
        step("把 GLM 改回 JRM：拿掉（提示已经收起，不再弹）", id: 50, en, enReverted, terms: [], says: nil)
        clear()

        // When "that edit is still there": go by the edit's position, not by counting; a word followed by ' - . still counts; kept if the whole sentence is deleted after "Added" was seen
        let other = "GLM 的文档在这里。去看一下 JRM 的存档", otherFixed = "GLM 的文档在这里。去看一下 GLM 的存档"
        step("别处本来就有 GLM，这里 JRM → GLM：加", id: 60, other, otherFixed, terms: ["GLM"], says: added(["GLM"]))
        step("把别处本来就有的那个 GLM 连句删了：这里改对的还在，不拿掉", id: 60, other, "去看一下 GLM 的存档", terms: ["GLM"], says: added(["GLM"]))
        clear()
        step("JRM → GLM：加", id: 61, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        step("接着写成 ZGLM-4：还算在（后面接着连字符）", id: 61, base, "去看一下 ZGLM-4 的存档", terms: ["ZGLM"], says: added(["ZGLM"]))
        step("写成 ZGLM's：也算在", id: 61, base, "去看一下 ZGLM's 的存档", terms: ["ZGLM"], says: added(["ZGLM"]))
        clear()
        let two2 = "第一句话不用改。去看一下 ZJRM 的存档", two2Fixed = "第一句话不用改。去看一下 ZGLM 的存档"
        step("改对：加（提示显示出来了）", id: 62, two2, two2Fixed, terms: ["ZGLM"], says: added(["ZGLM"]))
        step("把改对的那句整句删了：用户看到了“已加入”没撤销，留着", id: 62, two2, "第一句话不用改。", terms: ["ZGLM"], says: added(["ZGLM"]))
        clear()
        PillController.shared.finish("已粘贴", seconds: 30)   // The pill is showing something else: "Added" is queued, not shown yet
        step("改对：加，提示还排着队", id: 63, two2, two2Fixed, terms: ["ZGLM"], says: nil)
        step("提示还没显示就把那句删了：拿掉（用户没看到过）", id: 63, two2, "第一句话不用改。", terms: [], says: nil)
        clear()

        // A half-typed word: typing continued without pausing and the whole sentence was rewritten (the rules give nothing): the half word is removed, the longer one is learned from the sentence at that time
        step("打到 Wisp 停了一会儿：加 Wisp（提示显示了）", id: 70, b3, wisp, terms: ["Wisp"], says: added(["Wisp"]))
        step("补成 Wispr 并改写整句：Wisp 拿掉，Wispr 照当时那句话学上", id: 70, b3, "我们改用 Wispr 这个工具做一次完整的评测",
             terms: ["Wispr"], says: added(["Wispr"]))
        clear()
        // Recording started after "Added" was seen (the notice goes back in the queue), and the sentence was deleted by settlement: it was seen, so it stays
        step("改对：加，提示显示了", id: 71, two2, two2Fixed, terms: ["ZGLM"], says: added(["ZGLM"]))
        pill.set(.recording)
        step("开始录制、提示退回队列，结算时那句已经删了：用户看到过，留着", id: 71, two2, "第一句话不用改。", last: true, confirmed: false,
             terms: ["ZGLM"], says: nil)
        pill.set(.idle)
        clear()
        // "Replaced by another word" must be at the original position: that sentence deleted and another spot changed to ZGLMX doesn't count as replacing ZGLM
        let pos = "看 ZJRM。顺便问一下 ZJRMX 的价格"
        step("改对 ZJRM：加", id: 72, pos, "看 ZGLM。顺便问一下 ZJRMX 的价格", terms: ["ZGLM"], says: added(["ZGLM"]))
        step("那句删了、另一处改成 ZGLMX：ZGLM 留着，ZGLMX 加上", id: 72, pos, "顺便问一下 ZGLMX 的价格",
             terms: ["ZGLM", "ZGLMX"], says: added(["ZGLM", "ZGLMX"]))
        clear()

        // With a suffix added (GLM → GLMs) it counts as still there: the user saw "Added to dictionary: GLM" and then wrote the plural, so it isn't removed; only the word at its original position is looked at
        let inf = "Ask JRM about it"
        step("JRM → GLM：加", id: 64, inf, "Ask GLM about it", terms: ["GLM"], says: added(["GLM"]))
        step("接着写成 GLMs：GLM 还在", id: 64, inf, "Ask GLMs about it", terms: ["GLM"], says: added(["GLM"]))
        clear()
        let al = CorrectionRules.replacement(at: 4, term: "ZGLM", then: "去看一下 ZGLM 的存档", now: "去看一下我的存档和 ZGLMX")
        expect("extends 不算词尾；replacement 只给对着原来位置的那个词",
               !CorrectionRules.extends("GLMs", "GLM") && !CorrectionRules.extends("GLMing", "GLM") && CorrectionRules.extends("Wispr", "Wisp")
               && al?.aligned != "ZGLMX", "\(String(describing: al))")
        // A notice queued behind a recording, shown only after this tracking was settled: no "was shown" record is left anymore
        PillController.shared.finish("录制中", seconds: 30)
        step("加了，提示排着队", id: 65, base, good, terms: ["ZGLM"], says: nil)
        step("结算", id: 65, base, good, last: true, terms: ["ZGLM"], says: nil)
        pill.set(.idle)
        expect("结算完才显示的提示：不留下记录", learner.shownSessionsForTesting == 0, "\(learner.shownSessionsForTesting)")
        clear()

        // Words added before tracking ends aren't handed to recognition yet; they're confirmed at settlement if they still hold
        step("边改边学加了 ZGLM", id: 51, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        expect("还在跟踪：词表里有，但不交给识别", Vocabulary.termsForRecognition.isEmpty && Vocabulary.tentative == ["ZGLM"],
               "\(Vocabulary.termsForRecognition) \(Vocabulary.tentative)")
        step("结算（发出去）", id: 51, base, good, last: true, terms: ["ZGLM"], says: added(["ZGLM"]))
        expect("结算后定下来：交给识别", Vocabulary.termsForRecognition == ["ZGLM"] && Vocabulary.tentative.isEmpty)
        clear()
        step("边改边学加了 ZGLM", id: 52, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        Vocabulary.autoLearn = false
        step("功能中途关掉、结算时已经改回去了：拿掉（不是留着）", id: 52, base, base, last: true, confirmed: false, terms: [], says: nil)
        Vocabulary.settings.removeObject(forKey: "vocabularyAutoLearn")
        step("边改边学加了 ZGLM", id: 53, base, good, terms: ["ZGLM"], says: added(["ZGLM"]))
        Vocabulary.autoLearn = false
        step("功能中途关掉、结算时还成立：留着，定下来", id: 53, base, good, last: true, confirmed: false, terms: ["ZGLM"], says: added(["ZGLM"]))
        expect("定下来了", Vocabulary.tentative.isEmpty && Vocabulary.termsForRecognition == ["ZGLM"])
        clear()
        step("边改边学加了 Wisp（打到一半）", id: 54, b3, wisp, terms: ["Wisp"], says: added(["Wisp"]))
        learner.settleNow()
        expect("App 退出时：最后算过的那一版里 Wisp 还成立，定下来", Vocabulary.terms == ["Wisp"] && Vocabulary.tentative.isEmpty, "\(Vocabulary.terms)")
        clear()

        // When the vocabulary is nearly full: words learned later in the same tracking mustn't push out the ones learned earlier
        Vocabulary.terms = manual(299)
        Vocabulary.addLearned(["旧词甲"])
        step("词表满了（299 个手动 + 1 个旧的学到的），先改对 ZGLM：挤掉旧词甲", id: 55, two, oneGood, terms: manual(299) + ["ZGLM"], says: added(["ZGLM"]))
        step("同一次又改对 Wispr：放不下也不挤掉刚加的 ZGLM", id: 55, two, twoGood, terms: manual(299) + ["ZGLM"], says: added(["ZGLM"]))
        clear()

        // The vocabulary changed during recording (a word was learned): the small pill's waveform and countdown mustn't be cleared
        pill.set(.recording)
        pill.model.levels = Array(repeating: 0.5, count: pill.model.levels.count)
        pill.model.remaining = 30
        Prefs.shared.changed()
        pill.set(.recording)
        expect("录音中再设一次“录音中”：声波、倒计时不动", pill.model.levels.allSatisfy { $0 == 0.5 } && pill.model.remaining == 30)
        pill.set(.idle)
        clear()

        // This Mac knows only one character / several lowercase words joined into one unknown word: when the model can't be asked, not learned as before (doesn't go to "learn when seen again")
        let mo = CorrectionRules.corrections(baseline: "用 red is 做缓存", final: "用 redis 做缓存", speech: ["用 red is 做缓存"])
        let mh = CorrectionRules.corrections(baseline: "模型是越之暗面的", final: "模型是月之暗面的", speech: ["模型是越之暗面的"])
        let mc = CorrectionRules.corrections(baseline: "调用 get user by id 拿数据", final: "调用 getUserById 拿数据", speech: ["调用 get user by id 拿数据"])
        expect("redis、月 只给模型；getUserById 问不了模型时照旧“再见到一次才学”",
               mo.modelOnly == ["redis"] && mh.modelOnly == ["月"] && mc.modelOnly.isEmpty)
        Vocabulary.noteSeen("redis")
        step("问不了模型、redis 以前见过：也不学", id: 90, "用 red is 做缓存", "用 redis 做缓存", last: true, terms: [], says: nil)
        clear()
        // What's sent to the model: only the "original → edited" spots containing uncertain words, with at most 3 unchanged characters on each side for Chinese; at most 4 spots; nothing that looks like a password
        let mp = CorrectionRules.modelPairs(baseline: "明天和质朴开会", final: "明天和智谱开会", speech: ["明天和质朴开会"], terms: ["智谱"])
        let many = CorrectionRules.modelPairs(baseline: "Aa1 bb cc dd ee ff gg hh ii jj", final: "Ax1 bx cx dx ex ff gg hh ii jj",
                                              speech: ["Aa1 bb cc dd ee ff gg hh ii jj"], terms: ["bx"])
        let pwPairs = CorrectionRules.modelPairs(baseline: "我的密码是 hunter two", final: "我的密码是 P4ssw0rd99", speech: ["我的密码是 hunter two"],
                                                 terms: ["P4ssw0rd99"])
        expect("modelPairs：汉字带上前后的字、一处超过 4 个英文词就不发、像密码的不发",
               mp.map { "\($0.from)→\($0.to)" } == ["明天和质朴开会→明天和智谱开会"] && many.isEmpty && pwPairs.isEmpty,
               "\(mp) \(many) \(pwPairs)")
        let five = CorrectionRules.modelPairs(baseline: "aaa 一 bbb 一 ccc 一 ddd 一 eee", final: "xxx 一 yyy 一 zzz 一 www 一 vvv",
                                              speech: ["aaa 一 bbb 一 ccc 一 ddd 一 eee"], terms: ["xxx", "yyy", "zzz", "www", "vvv"])
        expect("modelPairs：多于 4 处只发前 4 处", five.count == 4 && five.first?.from == "aaa", "\(five)")
        // Other spots changed in the same edit (a phone number, other words) aren't sent, only the spot with the uncertain word
        let only = CorrectionRules.modelPairs(baseline: "电话 555 0100，找 ServerBrush 的 model 组", final: "电话 555 0199，找 cerebras 的 modal 组",
                                              speech: ["电话 555 0100，找 ServerBrush 的 model 组"], terms: ["cerebras"])
        expect("modelPairs：只发拿不准的词那一处（改号码、model → modal 不发）", only.map { "\($0.from)→\($0.to)" } == ["ServerBrush→cerebras"], "\(only)")
        let digits = CorrectionRules.modelPairs(baseline: "号码 555 0100", final: "号码 555 0199", speech: ["号码 555 0100"], terms: ["0199"])
        let card = CorrectionRules.modelPairs(baseline: "找 Gira 1234 5678 的单子", final: "找 Jira 4111 1111 的单子",
                                              speech: ["找 Gira 1234 5678 的单子"], terms: ["Jira"])
        expect("modelPairs：一边有 4 位以上的数（卡号、电话）整处不发", card.isEmpty && CorrectionRules.isDigitRun("4111-1111")
               && !CorrectionRules.isDigitRun("RTX4090") && !CorrectionRules.isDigitRun("123"), "\(card)")
        expect("modelPairs：只有数字的、邮箱、网址不发",
               digits.isEmpty && CorrectionRules.privateLooking("bob@example.com") && CorrectionRules.privateLooking("https://x.y")
               && CorrectionRules.privateLooking("github.com/say") && CorrectionRules.privateLooking("看 example.com")
               && !CorrectionRules.privateLooking("Node.js") && !CorrectionRules.privateLooking("say.here") && !CorrectionRules.privateLooking("cerebras"),
               "\(digits)")
        // Context characters for Chinese are taken only from the pasted text: the "明天和" the user typed before it isn't included
        let clip = CorrectionRules.modelPairs(baseline: "明天和质朴开会", final: "明天和智谱开会", speech: ["质朴开会"], terms: ["智谱"])
        expect("modelPairs：汉字两边带的字不出贴进去的那段话", clip.map { "\($0.from)→\($0.to)" } == ["质朴开会→智谱开会"], "\(clip)")
        // 3 characters changed mid-sentence: taking 3 on each side used to exceed 8 characters and the whole spot was dropped (the word in question never got sent and could never be learned); now fewer are taken; where it fits, still 3 on each side
        let mid3 = CorrectionRules.modelPairs(baseline: "今天下午和斗暴鞋作的团队开会", final: "今天下午和豆包写作的团队开会",
                                              speech: ["今天下午和斗暴鞋作的团队开会"], terms: ["豆包写"])
        let mid2 = CorrectionRules.modelPairs(baseline: "今天下午和质朴的同事开会", final: "今天下午和智谱的同事开会",
                                              speech: ["今天下午和质朴的同事开会"], terms: ["智谱"])
        expect("modelPairs：中文句子中间改 3 个字也发（少带几个字），改 2 个的照旧两边各带 3 个",
               mid3.map { "\($0.from)→\($0.to)" } == ["下午和斗暴鞋作的→下午和豆包写作的"]
               && mid2.map { "\($0.from)→\($0.to)" } == ["下午和质朴的同事→下午和智谱的同事"], "\(mid3) \(mid2)")
        // Counted the backend's way: gpt-5 counts as two words, 80 is the UTF-16 length
        expect("fitsServer：和后台一样数词、数长度",
               !CorrectionRules.fitsServer("GPT-5 Llama-3.1 Qwen2.5-72B") && CorrectionRules.fitsServer("GPT-5 Llama")
               && !CorrectionRules.fitsServer(String(repeating: "😀", count: 41)) && CorrectionRules.fitsServer(String(repeating: "😀", count: 40))
               && CorrectionRules.fitsServer("月之暗面的模型") && !CorrectionRules.fitsServer(String(repeating: "字", count: 15)))
        // A word from the model: must be a whole word in that spot's edited text, not in the original, no longer than the vocabulary limit, and cover the uncertain word
        expect("acceptsModelTerm：只收拿不准的词、整词、不在原来的里",
               CorrectionRules.acceptsModelTerm("cerebras", from: "ServerBrush", to: "cerebras", asked: ["cerebras"])
               && !CorrectionRules.acceptsModelTerm("cere", from: "ServerBrush", to: "cerebras", asked: ["cerebras"])
               && !CorrectionRules.acceptsModelTerm("modal", from: "model", to: "modal", asked: ["cerebras"])
               && CorrectionRules.acceptsModelTerm("月之暗面", from: "越之暗面", to: "月之暗面", asked: ["月"])
               && !CorrectionRules.acceptsModelTerm("暗面", from: "越之暗面", to: "月之暗面", asked: ["月"])
               && !CorrectionRules.acceptsModelTerm(String(repeating: "a", count: 61), from: "x", to: String(repeating: "a", count: 61),
                                                    asked: [String(repeating: "a", count: 61)]))
        // Brand spellings don't count as names from code
        expect("isCodeIdentifier：iPadOS、jQueryUI 不算，getUserById 算",
               !CorrectionRules.isCodeIdentifier("iPadOS") && !CorrectionRules.isCodeIdentifier("jQueryUI")
               && !CorrectionRules.isCodeIdentifier("iPhoneSE") && CorrectionRules.isCodeIdentifier("getUserById"))
        // Cloud features all off (on-device transcription, no cleanup): don't ask the model
        expect("云端转写和整理都关了：不问模型",
               !CorrectionLearner.cloudFeatureOn(mode: "local", cleanup: false) && CorrectionLearner.cloudFeatureOn(mode: "local", cleanup: true)
               && CorrectionLearner.cloudFeatureOn(mode: "cloud", cleanup: false))
        // Edits in the result card: ones only a model could judge (越 → 月, a lot → alot) aren't learned or noted as "seen", not even after two edits
        for _ in 0..<2 {
            CorrectionLearner.learn(baseline: "去看一下越之暗面的模型", final: "去看一下月之暗面的模型", speech: ["去看一下越之暗面的模型"])
            CorrectionLearner.learn(baseline: "I like it a lot", final: "I like it alot", speech: ["I like it a lot"])
        }
        expect("结果卡片：只给模型的词改两次也不学、不记", !Vocabulary.has("月") && !Vocabulary.has("alot")
               && !Vocabulary.seenBefore("月") && !Vocabulary.seenBefore("alot"), "\(Vocabulary.terms)")
        clear()

        // Asking the model (a stub instead of /api/learn-words)
        final class Stub: @unchecked Sendable {
            let lock = NSLock()
            var calls: [[(from: String, to: String)]] = []
            var reply: (@Sendable ([(from: String, to: String)]) async throws -> Backend.LearnWordsAnswer) = { p in
                Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: true)
            }
        }
        let stub = Stub()
        CorrectionLearner.learnWordsCall = { pairs in
            stub.lock.withLock { stub.calls.append(pairs) }
            return try await stub.reply(pairs)
        }
        CorrectionLearner.modelAvailableOverride = true
        func pump(_ t: Double = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        func calls() -> Int { stub.lock.withLock { stub.calls.count } }
        let sb = "我们试一下 ServerBrush 的接口", sf = "我们试一下 cerebras 的接口"
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to == "cerebras" ? (true, "cerebras") : (false, nil) }, decided: true) }
        step("拿不准的改动：先不加，问模型", id: 91, sb, sf, terms: [], says: nil)
        pump()
        let sent = stub.lock.withLock { stub.calls.last?.map { "\($0.from)→\($0.to)" } }
        check("模型说要学：加进词表、提示能撤销（和确定的词一样）", terms: ["cerebras"], says: added(["cerebras"]))
        expect("发出去的只有那一处：ServerBrush → cerebras", sent == ["ServerBrush→cerebras"], "\(sent ?? [])")
        expect("模型加的词跟踪结束前也先不交给识别", Vocabulary.termsForRecognition.isEmpty && Vocabulary.tentative == ["cerebras"])
        click("模型加的词点“撤销”：拿掉，记成撤销过的", terms: [], says: L.t("learn.removed", "cerebras"), rejected: ["cerebras"])
        step("同一版再算：不再问（问过了）", id: 91, sb, sf, last: true, terms: [], says: nil)
        expect("同样的几处不重复问", calls() == 1, "\(calls())")
        clear()
        // Similar-sounding Chinese names: ask the model on the first edit, sending only that small spot (with at most 3 unchanged characters before and after); learn right away if the model says so
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to.contains("铮沐剑一") ? (true, "铮沐剑一") : (false, nil) }, decided: true) }
        let mkb = "这目前怎么今天没来呀？", mkf = "铮沐剑一怎么今天没来呀？"
        step("这目前 → 铮沐剑一：先不加，问模型", id: 104, mkb, mkf, terms: [], says: nil)
        pump()
        let mkSent = stub.lock.withLock { stub.calls.last?.map { "\($0.from)→\($0.to)" } }
        check("模型说要学：第一次改就加", terms: ["铮沐剑一"], says: added(["铮沐剑一"]))
        expect("发出去的只有那一小处：这目前怎么今 → 铮沐剑一怎么今", mkSent == ["这目前怎么今→铮沐剑一怎么今"], "\(mkSent ?? [])")
        clear()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: false) }
        step("这目前 → 铮沐剑一，模型没回答：先不加", id: 105, mkb, mkf, terms: [], says: nil)
        pump()
        step("结算：退回本机，第一次见只记下来", id: 105, mkb, mkf, last: true, terms: [], says: nil)
        expect("模型没回答：记下“见过一次”（同一对第二次才学）", Vocabulary.seenBefore("这 目 前\u{1F}铮沐剑一"))
        clear()
        // An English name changed to another common spelling (Steven → Stephen): not asked even when the model is available; learned when the same pair comes a second time, a different original spelling doesn't count
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { (true, $0.to) }, decided: true) }
        let beforeNames = calls()
        step("Steven → Stephen 第一次（能问模型）：不问、不学，只记着", id: 106, "Steven said it's fine", "Stephen said it's fine", last: true,
             terms: [], says: nil)
        pump()
        expect("名字的另一种拼法：不问模型，按这一对记“见过一次”", calls() == beforeNames && Vocabulary.seenBefore("steven\u{1F}stephen"),
               "\(calls() - beforeNames)")
        step("Ask Stephan → Stephen：换了原来的拼法，不算第二次", id: 107, "Ask Stephan today", "Ask Stephen today", last: true, terms: [], says: nil)
        step("又一次 Steven → Stephen：学", id: 108, "Ask Steven now", "Ask Stephen now", terms: ["Stephen"], says: added(["Stephen"]))
        pump()
        expect("名字的另一种拼法：从头到尾没问过模型", calls() == beforeNames, "\(calls() - beforeNames)")
        clear()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: true) }
        step("模型说不学", id: 92, sb, sf, terms: [], says: nil)
        pump()
        step("结算：不加，也不记“见过一次”", id: 92, sb, sf, last: true, terms: [], says: nil)
        expect("模型说不学：不记“见过一次”", !Vocabulary.seenBefore("cerebras"))
        clear()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: false) }
        step("没有模型回答（decided: false）", id: 93, sb, sf, terms: [], says: nil)
        pump()
        step("结算：按本机的老办法，第一次见只记下来", id: 93, sb, sf, last: true, terms: [], says: nil)
        expect("decided: false 退回本机：记下“见过一次”", Vocabulary.seenBefore("cerebras"))
        clear()
        stub.reply = { _ in throw Backend.Failure.http(429, #"{"error":"rate_limited"}"#) }
        let before429 = calls()
        step("后台限流（429）", id: 94, sb, sf, terms: [], says: nil)
        pump()
        step("改了另一处再停手：这次跟踪里不再问", id: 94, sb, "我们试一下 cerebras 的新接口", terms: [], says: nil)
        step("结算：不学、不记", id: 94, sb, sf, last: true, terms: [], says: nil)
        expect("429：不学、不重试、不记“见过一次”", calls() == before429 + 1 && !Vocabulary.seenBefore("cerebras"), "\(calls() - before429)")
        clear()
        // For 10 minutes after a 429, don't ask for any input field (the same across trackings)
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (true, "cerebras") }, decided: true) }
        step("429 之后另一次跟踪：先不问", id: 99, sb, sf, terms: [], says: nil)
        pump()
        expect("429 之后 10 分钟内不问", calls() == before429 + 1 && !CorrectionLearner.modelAvailable
               && CorrectionLearner.modelBackoffUntil.timeIntervalSinceNow > 590, "\(calls() - before429)")
        CorrectionLearner.modelBackoffUntil = .distantPast
        clear()
        // 413 (the backend won't accept what was sent): those spots aren't learned, but this tracking doesn't count as refused, so edits elsewhere can still be asked about
        let before413 = calls()
        stub.reply = { _ in throw Backend.Failure.http(413, #"{"error":"too_large"}"#) }
        step("后台说太长（413）", id: 100, sb, sf, terms: [], says: nil)
        pump()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to.contains("Zorblax") ? (true, "Zorblax") : (false, nil) }, decided: true) }
        step("改成别的词再停手：还能问", id: 100, sb, "我们试一下 Zorblax 的接口", terms: [], says: nil)
        pump()
        check("413 之后另一处照样问、照样学", terms: ["Zorblax"], says: added(["Zorblax"]))
        expect("413 不结束这次跟踪的提问", calls() == before413 + 2, "\(calls() - before413)")
        clear()
        // At most 3 asks per tracking
        let beforeBudget = calls()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: true) }
        for (n, w) in ["cerebrax", "cerebrao", "cerebrau", "cerebrai", "cerebray"].enumerated() {
            step("改成 \(w)（第 \(n + 1) 版）", id: 101, sb, "我们试一下 \(w) 的接口", terms: [], says: nil)
            pump()
        }
        expect("一次跟踪最多问 3 次", calls() == beforeBudget + 3, "\(calls() - beforeBudget)")
        clear()
        // Words the rules deliberately don't learn even if the model says to (model → modal), or other edits in the same sentence: not learned and not sent
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { (true, $0.to) }, decided: true) }
        let mb = "我们用这个 model 跑一下 ServerBrush", mf = "我们用这个 modal 跑一下 cerebras"
        let beforeOnly = calls()
        step("拿不准的和规则不学的混在一句里", id: 102, mb, mf, terms: [], says: nil)
        pump()
        let sentOnly = stub.lock.withLock { stub.calls.last?.map { "\($0.from)→\($0.to)" } }
        check("只学拿不准的那个（cerebras），modal 不学", terms: ["cerebras"], says: added(["cerebras"]))
        expect("只发拿不准的那一处", calls() == beforeOnly + 1 && sentOnly == ["ServerBrush→cerebras"], "\(sentOnly ?? [])")
        clear()
        // A word from the model that isn't among the uncertain ones (it gave "接口"): rejected
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in (true, "接口") }, decided: true) }
        step("模型给了别的词", id: 103, sb, sf, terms: [], says: nil)
        pump()
        step("结算", id: 103, sb, sf, last: true, terms: [], says: nil)
        expect("模型给的词不是拿不准的那个：不加，也不退回本机记“见过”", Vocabulary.terms.isEmpty && !Vocabulary.seenBefore("cerebras"), "\(Vocabulary.terms)")
        clear()
        CorrectionLearner.modelTimeout = 0.2
        stub.reply = { p in try await Task.sleep(nanoseconds: 1_000_000_000); return Backend.LearnWordsAnswer(results: p.map { _ in (true, "cerebras") }, decided: true) }
        step("模型一直不回", id: 95, sb, sf, terms: [], says: nil)
        pump(0.6)
        step("超时：按本机的老办法", id: 95, sb, sf, last: true, terms: [], says: nil)
        expect("超时：不学，退回本机记下“见过一次”", Vocabulary.seenBefore("cerebras") && Vocabulary.terms.isEmpty)
        CorrectionLearner.modelTimeout = 30
        clear()
        stub.reply = { p in try await Task.sleep(nanoseconds: 400_000_000)
            return Backend.LearnWordsAnswer(results: p.map { $0.to == "cerebras" ? (true, "cerebras") : (false, nil) }, decided: true) }
        step("问了模型，回答还没回来", id: 96, sb, sf, terms: [], says: nil)
        step("回答回来之前又改了那一处（cerebras → Cerebro）", id: 96, sb, "我们试一下 Cerebro 的接口", terms: [], says: nil)
        pump(1.2)
        expect("回答回来时 cerebras 已经不在了：不加", !Vocabulary.has("cerebras"), "\(Vocabulary.terms)")
        clear()
        stub.reply = { p in try await Task.sleep(nanoseconds: 300_000_000)
            return Backend.LearnWordsAnswer(results: p.map { $0.to == "cerebras" ? (true, "cerebras") : (false, nil) }, decided: true) }
        step("改完就发出去了：结算时还在等回答", id: 97, sb, sf, last: true, terms: [], says: nil)
        pump(0.8)
        expect("回答回来再结算：加上并定下来（交给识别）", Vocabulary.terms == ["cerebras"] && Vocabulary.tentative.isEmpty
               && Vocabulary.termsForRecognition == ["cerebras"], "\(Vocabulary.terms) \(Vocabulary.tentative)")
        clear()
        // Japanese, Korean: 24 eval cases and 32 newly written ones, followed by a few raised in code review.
        // What this Mac can't judge by pronunciation goes only to the model (here the stub answers for it); only particles swapped, spaces added, characters deleted only, or spacing habits changed isn't sent; Chinese sentences as before
        // (the same with の ー ・ ツ in the sentence, or katakana brand names). What's sent to the model and the learned words are hard-coded, not computed with the rules' own functions.
        // (before, after, the model's word: nil means don't learn, the spots sent to the model: empty means not asked, the learned words)
        let jako: [(String, String, String?, [String], [String])] = [
            ("クラウドに聞いてみて", "クロードに聞いてみて", "クロード", ["クラウドに聞い→クロードに聞い"], ["クロード"]),
            ("ピグマで画面を作った", "フィグマで画面を作った", "フィグマ", ["ピグマで画面→フィグマで画面"], ["フィグマ"]),
            ("スラッグに送っておいて", "スラックに送っておいて", "スラック", ["スラッグに送っ→スラックに送っ"], ["スラック"]),
            ("ノションにまとめた", "ノーションにまとめた", "ノーション", ["ノションにまと→ノーションにまと"], ["ノーション"]),
            ("コンピュータを再起動して", "コンピューターを再起動して", nil, ["コンピュータを再起→コンピューターを再起"], []),
            ("メールで送って", "メッセージで送って", nil, ["メールで送っ→メッセージで送っ"], []),
            ("企画書を構成してください", "企画書を校正してください", nil, ["画書を構成してく→画書を校正してく"], []),
            ("以外と簡単だった", "意外と簡単だった", nil, ["以外と簡→意外と簡"], []),
            ("斉藤さんに確認して", "斎藤さんに確認して", "斎藤さん", ["斉藤さん→斎藤さん"], ["斎藤"]),
            ("日系新聞の記事を読んだ", "日経新聞の記事を読んだ", "日経新聞", ["日系新聞の→日経新聞の"], ["日経新聞"]),
            ("東京で会おう", "大阪で会おう", nil, ["東京で会お→大阪で会お"], []),
            ("資料をおくって", "資料を送って", nil, ["資料をおくって→資料を送って"], []),
            ("会議を行なう予定", "会議を行う予定", nil, [], []),
            ("ちーかわのグッズを買った", "ちいかわのグッズを買った", "ちいかわ", ["ちーかわの→ちいかわの"], ["ちいかわ"]),
            ("本当にありがとう", "本当に有難う", nil, ["本当にありがとう→本当に有難う"], []),
            ("내일 할수있어요", "내일 할 수 있어요", nil, [], []),
            ("회의실예약 해줘", "회의실 예약 해줘", nil, [], []),
            ("카카오 톡으로 보내", "카카오톡으로 보내", "카카오톡", ["카카오 톡으로 보내→카카오톡으로 보내"], ["카카오톡"]),
            ("자료를 봤어요", "자료도 봤어요", nil, [], []),
            ("네이브에서 검색해 봐", "네이버에서 검색해 봐", "네이버", ["네이브에서 검색해→네이버에서 검색해"], ["네이버"]),
            ("구팡에서 샀어", "쿠팡에서 샀어", "쿠팡", ["구팡에서 샀어→쿠팡에서 샀어"], ["쿠팡"]),
            ("토수로 보내 줘", "토스로 보내 줘", "토스", ["토수로 보내 줘→토스로 보내 줘"], ["토스"]),
            ("상처가 낳았어", "상처가 나았어", nil, ["상처가 낳았어→상처가 나았어"], []),
            ("월요일에 만나요", "화요일에 만나요", nil, ["월요일에 만나요→화요일에 만나요"], []),
            ("我们在讲王招君的故事", "我们在讲王昭君的故事", nil, [], ["王昭君"]),
            ("这篇文章是李军写的", "这篇文章是李君写的", nil, [], ["李君"]),
            ("画面の模用が変わった", "画面の模様が変わった", nil, ["面の模用が変わ→面の模様が変わ"], []),
            ("使用を確認してから進めて", "仕様を確認してから進めて", nil, ["使用を確認→仕様を確認"], []),
            ("산생님께 여쭤봐", "선생님께 여쭤봐", nil, ["산생님께 여쭤봐→선생님께 여쭤봐"], []),
            ("億さんに聞いてみる", "奥さんに聞いてみる", nil, ["億さんに→奥さんに"], []),
            ("お戸さんが言ってた", "お父さんが言ってた", nil, ["お戸さんが→お父さんが"], []),
            ("赤ちゅんが寝た", "赤ちゃんが寝た", nil, ["赤ちゅんが寝→赤ちゃんが寝"], []),
            ("김민소 씨에게 보내 줘", "김민수 씨에게 보내 줘", "김민수 씨", ["김민소 씨에게→김민수 씨에게"], ["김민수"]),
            ("아저시가 왔어", "아저씨가 왔어", nil, ["아저시가 왔어→아저씨가 왔어"], []),
            ("高梁さんに伝えて", "高橋さんに伝えて", "高橋さん", ["高梁さんに→高橋さんに"], ["高橋"]),
            ("左藤様にご連絡します", "佐藤様にご連絡します", "佐藤様", ["左藤様に→佐藤様に"], ["佐藤"]),
            ("박지송 님께 전달해", "박지성 님께 전달해", "박지성 님", ["박지송 님께 전→박지성 님께 전"], ["박지성"]),
            ("資料が送った", "資料を送った", nil, [], []),
            ("배달이민족으로 시켜", "배달의민족으로 시켜", "배달의민족", ["배달이민족으로 시켜→배달의민족으로 시켜"], ["배달의민족"]),
            ("花丸うどんに行こう", "はなまるうどんに行こう", "はなまるうどん", ["花丸うどん→はなまるうどん"], ["はなまるうどん"]),
            ("회의는 내일이야", "회의가 내일이야", nil, [], []),
            ("这个の用法我不懂，智普的模型挺好", "这个の用法我不懂，智谱的模型挺好", "智谱", ["智普的模型→智谱的模型"], ["智谱"]),
            ("卡哇伊ー的风格，阿里吧吧也在用", "卡哇伊ー的风格，阿里巴巴也在用", nil, [], []),
            ("约了克里斯・哥论布导演", "约了克里斯・哥伦布导演", nil, [], []),
            ("在ユニクロ买的，牌子叫无印两品", "在ユニクロ买的，牌子叫无印良品", nil, [], []),
            ("삼성 전자 서비스 센터에 갔어", "삼성전자서비스 센터에 갔어", "삼성전자서비스", ["삼성 전자 서비스 센터에→삼성전자서비스 센터에"], ["삼성전자서비스"]),
            ("네이버 웹 툰 봤어", "네이버웹툰 봤어", "네이버웹툰", ["네이버 웹 툰 봤어→네이버웹툰 봤어"], ["네이버웹툰"]),
            ("토스 뱅크 앱으로 보내", "토스뱅크 앱으로 보내", "토스뱅크", ["토스 뱅크 앱으로→토스뱅크 앱으로"], ["토스뱅크"]),
            ("ワイスパで書き起こす", "ウィスパーで書き起こす", "ウィスパー", ["ワイスパで書き→ウィスパーで書き"], ["ウィスパー"]),
            ("デズニーに行った", "ディズニーに行った", "ディズニー", ["デズニーに行っ→ディズニーに行っ"], ["ディズニー"]),
            ("コンピュタを買った", "コンピューターを買った", nil, ["コンピュタを買っ→コンピューターを買っ"], []),
            ("ゆにくろで買った", "ユニクロで買った", "ユニクロ", ["ゆにくろで買っ→ユニクロで買っ"], ["ユニクロ"]),
            ("金曜日に会おう", "土曜日に会おう", nil, ["金曜日に→土曜日に"], []),
            ("베민에서 시켜 먹자", "배민에서 시켜 먹자", "배민", ["베민에서 시켜 먹→배민에서 시켜 먹"], ["배민"]),
            ("그렇게 하면 안 되요", "그렇게 하면 안 돼요", nil, ["하면 안 되요→하면 안 돼요"], []),
            ("ちゃっとじーぴーてぃーで聞いた", "ChatGPTで聞いた", "ChatGPT", ["ちゃっとじーぴーてぃーで→ChatGPTで"], ["ChatGPT"]),
            ("슬랙 에 올려 줘", "슬랙에 올려 줘", nil, [], []),
            ("파일 보내 줘", "파일 보내줘", nil, [], []),
            ("카카오 독으로 보내", "카카오톡으로 보내", "카카오톡", ["카카오 독으로 보내→카카오톡으로 보내"], ["카카오톡"]),
            ("정이선 회장", "정의선 회장", "정의선", ["정이선 회장→정의선 회장"], ["정의선"]),
            ("학교 가요", "학교에 가요", nil, [], []),
            ("資料送って", "資料を送って", nil, [], []),
            ("내일 회의 가요", "내일 회의 꼭 가요", nil, [], []),
            ("학교에서 만나", "학교에게 만나", nil, [], []),
            ("ちいがわのグッズ", "ちいかわのグッズ", "ちいかわ", ["ちいがわのグ→ちいかわのグ"], ["ちいかわ"]),
            ("克里斯哥伦布导演", "克里斯・哥伦布导演", nil, [], []),
            ("今日はワイズパーで書いた", "今日はウィスパーで書いた", "ウィスパー", ["今日はワイズパーで書い→今日はウィスパーで書い"], ["ウィスパー"]),
            ("정말 너무 좋아", "정말 진짜 너무 좋아", nil, [], []),
            // Eval §9.3 F16: the model included the following word too (라인프렌즈 스토어): rejected; giving only the joined word: accepted
            ("라인 프렌즈 스토어 갔어", "라인프렌즈 스토어 갔어", "라인프렌즈 스토어", ["라인 프렌즈 스토어→라인프렌즈 스토어"], []),
            ("라인 프렌즈 스토어 갔어", "라인프렌즈 스토어 갔어", "라인프렌즈", ["라인 프렌즈 스토어→라인프렌즈 스토어"], ["라인프렌즈"]),
            // Second code review: switching the whole sentence to English is a rewrite; nothing is sent
            ("오늘 회의 취소", "Cancel", "Cancel", [], []), ("明日の会議は中止です", "Meeting cancelled", "Meeting", [], []),
            // With context characters added it must still fit by the backend's count (at most 4 space-separated Korean words)
            ("나 구팡 앱 좀 봐", "나 쿠팡 앱 좀 봐", "쿠팡", ["나 구팡 앱 좀→나 쿠팡 앱 좀"], ["쿠팡"]),
            ("네이버 웹 툰 앱 봤어", "네이버웹툰 앱 봤어", "네이버웹툰", ["네이버 웹 툰 앱→네이버웹툰 앱"], ["네이버웹툰"]),
            // English edited right next to kana: English still learned right away, the kana one asked of the model (not merged into one spot)
            ("JRMのクラウドに聞いて", "GLMのクロードに聞いて", "クロード", ["のクラウドに聞い→のクロードに聞い"], ["GLM", "クロード"]),
            ("JRM的クラウド", "GLM的クロード", "クロード", ["的クラウド→的クロード"], ["GLM", "クロード"]),
            // Only an honorific added, or a word inserted between words (Japanese word boundaries can't be told): not sent
            ("斎藤に確認して", "斎藤さんに確認して", "斎藤さん", [], []), ("김민수에게 보내", "김민수 씨에게 보내", "김민수 씨", [], []),
            ("明日会議に行きます", "明日すぐ会議に行きます", nil, [], []), ("東京に行く", "東京には行く", nil, [], []),
            // Korean spacing changes: not asked for particles, dependent nouns, counters, auxiliary verbs, 하다, 이다; names are still asked (요기요); main verbs (밥 먹자) are asked and the model says don't learn
            ("요기 요 시켜", "요기요 시켜", "요기요", ["요기 요 시켜→요기요 시켜"], ["요기요"]), ("밥 먹자", "밥먹자", nil, ["밥 먹자→밥먹자"], []),
            ("영화 보자", "영화보자", nil, [], []), ("정리 하면 돼", "정리하면 돼", nil, [], []), ("운동 했는데", "운동했는데", nil, [], []),
            ("보내 드릴게요", "보내드릴게요", nil, [], []), ("하고 싶어", "하고싶어", nil, [], []), ("한 번 더", "한번 더", nil, [], []),
            ("세 개 줘", "세개 줘", nil, [], []), ("학생 입니다", "학생입니다", nil, [], []), ("삼다 수 마셔", "삼다수 마셔", nil, [], []),
            // Japanese is judged per clause: Japanese quoted in a Chinese sentence doesn't count; Japanese heavy in kanji does; 々 is a kanji
            ("她说了一句ありがとう，然后张伟走了", "她说了一句ありがとう，然后章伟走了", nil, ["然后张伟走了→然后章伟走了"], []),
            ("株式会社日系新聞社の記者", "株式会社日経新聞社の記者", "日経新聞社", ["会社日系新聞社→会社日経新聞社"], ["日経新聞社"]),
            ("佐佐木さんに", "佐々木さんに", "佐々木さん", ["佐佐木さん→佐々木さん"], ["佐々木"]),
            // Eval §9.4: a Korean spacing change still followed by a particle (제주 도에) is also a spacing change; with the whole sentence changed, the English word corrected is still learned right away
            ("제주 도에 갔어", "제주도에 갔어", "제주도", [], []), ("삼다 수를 샀어", "삼다수를 샀어", nil, [], []),
            ("카카오 페이로 보내", "카카오페이로 보내", "카카오페이", ["카카오 페이로 보내→카카오페이로 보내"], ["카카오페이"]),
            ("githubのれぽじとり", "GitHubのリポジトリ", "リポジトリ", [], ["GitHub"]),
            // Third code review: a whole clause of kana or Hangul replaced by one English word is a whole-sentence replacement; English plus kana too
            ("ありがとうございます", "Thanks", "Thanks", [], []), ("알겠습니다", "OK", "OK", [], []), ("감사합니다", "Thanks", "Thanks", [], []),
            ("明日の会議は", "Meetingが", "Meeting", [], []),
            // A clause of only kanji goes with the other clauses in the same sentence: Japanese
            ("斉藤部長、資料を送って", "斎藤部長、資料を送って", "斎藤", ["斉藤部長→斎藤部長"], ["斎藤"]),
            ("「日系新聞」を読んだ", "「日経新聞」を読んだ", "日経新聞", ["日系新聞→日経新聞"], ["日経新聞"]),
            // Chinese: a lone ね at the end doesn't make it Japanese; characters only Chinese uses (欢); 々 isn't taken as a context character
            ("好的ね，智普挺好", "好的ね，智谱挺好", "智谱", ["智普挺好→智谱挺好"], ["智谱"]),
            ("李明喜欢ちいかわ，智普也是", "李明喜欢ちいかわ，智谱也是", nil, [], []),
            ("大家常々说剪影好用", "大家常々说剪映好用", "剪映", ["说剪影好用→说剪映好用"], ["剪映"]),
            // Korean: honorific auxiliary verbs like 주시, 보시 are spacing changes
            ("보내 주시면 돼요", "보내주시면 돼요", nil, [], []), ("확인해 보시면 돼요", "확인해보시면 돼요", nil, [], []),
            // Chinese (eval §10): several edits in the same run of Chinese characters one or two characters apart are sent as one spot; half answers from the model (通义千, 一言) are rejected, whole ones accepted
            ("这个项目接的是同艺千闻的接口", "这个项目接的是通义千问的接口", "通义千", ["的是同艺千闻的接→的是通义千问的接"], []),
            ("这个项目接的是同艺千闻的接口", "这个项目接的是通义千问的接口", "通义千问", ["的是同艺千闻的接→的是通义千问的接"], ["通义千问"]),
            // 闻新 → 文心 was judged a regular word, not asked; only "言" is asked, but "闻新 → 文心" across the "一" is merged in and sent too (it used to send only the truncated "一颜 → 一言",
            // without the whole word): the model's half answer "一言" doesn't cover the "文心" edit, rejected; answering the whole "文心一言" is accepted
            ("我昨天用闻新一颜写了个方案", "我昨天用文心一言写了个方案", "一言", ["天用闻新一颜写了→天用文心一言写了"], []),
            ("我昨天用闻新一颜写了个方案", "我昨天用文心一言写了个方案", "文心一言", ["天用闻新一颜写了→天用文心一言写了"], ["文心一言"]),
            ("这个方案是闻新一颜写的", "这个方案是文心一言写的", "文心一言", ["案是闻新一颜写的→案是文心一言写的"], ["文心一言"]),
            // Second review: when what's asked is already a word of two or more characters, don't merge across "一" / "之"; also don't merge when "一" / "之" and that edit form a regular word (之后, 一齐).
            // The model answering the right word is still accepted
            ("去看质朴之前的存档", "去看智谱之后的存档", "智谱", ["去看质朴→去看智谱"], ["智谱"]),
            ("今天和质朴一起开会", "今天和智谱一齐开会", "智谱", ["今天和质朴→今天和智谱"], ["智谱"]),
            ("质朴之类的公司", "智谱之流的公司", "智谱", ["质朴之→智谱之"], ["智谱"]),
            ("质朴之类的公司", "智谱之流的公司", "智谱之流", ["质朴之→智谱之"], []),
            ("牛见过一家都来了", "刘建国一伙都来了", "刘建国", ["牛见过一→刘建国一"], ["刘建国"]),
            // The neighboring edit is an ordinary typo (模版 → 模板), one character apart: still accepted
            ("把剪影模版发给我", "把剪映模板发给我", "剪映", ["把剪影→把剪映"], ["剪映"]),
            // A name next to a fixed typo, name + verb + a second word (fifth code review, eval §10.5): the name is still learned right away, the second word still asked;
            // a name joined with an adjacent homophone function word into one spot (刘洋再 → 刘阳在) is split, and the name learned right away; two adjacent brand names (剪映抖音) are asked separately
            ("章伟再开会", "张伟在开会", nil, [], ["张伟"]), ("章伟所明天到", "张伟说明天到", nil, ["伟所明天到→伟说明天到"], ["张伟"]),
            ("李名说越之暗面不错", "李明说月之暗面不错", "月之暗面", ["说越之暗面→说月之暗面"], ["李明", "月之暗面"]),
            ("刘洋再会议室等我们", "刘阳在会议室等我们", nil, [], ["刘阳"]), ("周杰做业交了吗", "周洁作业交了吗", nil, [], ["周洁"]),
            ("孙丽所明天不来了", "孙莉说明天不来了", nil, ["所明天不→说明天不"], ["孙莉"]),
            ("我常用剪影抖印剪视频", "我常用剪映抖音剪视频", "剪映", ["常用剪影→常用剪映"], ["剪映"]),
            // Sixth code review: right next to an ordinary edit (模型, 平台, 团队) it's still accepted; rejected only when the character on this end is "一" / "之" (一言);
            // a homophone function word at the start isn't split off (的悟 → 得物 is a brand name misheard as a whole, still sent whole)
            ("我们在用越之暗面磨型", "我们在用月之暗面模型", "月之暗面", ["们在用越之暗面→们在用月之暗面"], ["月之暗面"]),
            ("我们在用越之暗面平抬", "我们在用月之暗面平台", "月之暗面", ["们在用越之暗面→们在用月之暗面"], ["月之暗面"]),
            ("越之暗面团对很强", "月之暗面团队很强", "月之暗面", ["越之暗面→月之暗面", "暗面团对很强→暗面团队很强"], ["月之暗面"]),
            ("我在的悟上买的鞋", "我在得物上买的鞋", "得物", ["我在的悟上买的→我在得物上买的"], ["得物"]),
            // R5–R8 of eval §10.9: when the character after a name forms one word with the next edit (小红|书店), "小红" isn't learned right away; when one spot changed across two words
            // (百度|假期), the model's word only needs to cover the changed part of its own word. The system's segmentation doesn't know 小红书 (it splits it as 小红|书店), so R7 still can't be learned
            ("她在小洪书电铺里卖衣服", "她在小红书店铺里卖衣服", nil, [], []),
            ("这条路线是柏度价期推荐的", "这条路线是百度假期推荐的", nil, [], []),
            ("她在晓鸿舒电铺里卖衣服", "她在小红书店铺里卖衣服", "小红书", ["她在晓鸿舒电铺里→她在小红书店铺里"], []),
            ("这条路线是白杜价期推荐的", "这条路线是百度假期推荐的", "百度", ["路线是白杜价期推→路线是百度假期推"], ["百度"]),
            // Eighth code review: a name starting with a common surname followed by words like 今天, 下午 is still learned right away; for a spot misheard as a whole (痛意前文), the answer "通义" is rejected
            ("章伟今添来", "张伟今天来", nil, [], ["张伟"]), ("王滔下五开会", "王涛下午开会", nil, [], ["王涛"]),
            ("赵敏上五开会", "赵民上午开会", nil, [], ["赵民"]), ("孙洁昨添来了", "孙杰昨天来了", nil, [], ["孙杰"]),
            ("陈辰后添到", "陈晨后天到", nil, [], ["陈晨"]),
            ("我们接了痛意前文的接口", "我们接了通义千问的接口", "通义", ["接了痛意前文的接→接了通义千问的接"], []),
            ("我们接了痛意前文的接口", "我们接了通义千问的接口", "通义千问", ["接了痛意前文的接→接了通义千问的接"], ["通义千问"]),
            // R1–R4 of eval §10.6: context characters aren't taken from the word of an adjacent other edit (the "平" in 质朴平抬 belongs to 平台; the "面" in 越之暗面磨型 doesn't belong to 模型)
            ("这个项目用的是越之暗面磨型", "这个项目用的是月之暗面模型", "月之暗面", ["用的是越之暗面→用的是月之暗面"], ["月之暗面"]),
            ("我在的悟上买了一双球鞋", "我在得物上买了一双球鞋", "得物", ["我在的悟上买了→我在得物上买了"], ["得物"]),
            ("下午我们和越之暗面团对开了会", "下午我们和月之暗面团队开了会", "月之暗面", ["我们和越之暗面→我们和月之暗面", "暗面团对开了会→暗面团队开了会"], ["月之暗面"]),
            ("这个功能上线到了质朴平抬", "这个功能上线到了智谱平台", "智谱平", ["线到了质朴→线到了智谱"], []),
            ("这个功能上线到了质朴平抬", "这个功能上线到了智谱平台", "智谱", ["线到了质朴→线到了智谱"], ["智谱"]),
            // N18–N23 of eval §10.5 (all lost on 50038e2): the name is learned right away, the second word still asked
            ("章敏再写报告", "张敏在写报告", nil, [], ["张敏"]), ("汪涛所下午有空", "王涛说下午有空", nil, ["涛所下午有→涛说下午有"], ["王涛"]),
            ("黎强以经走了", "李强已经走了", nil, [], ["李强"]),
            ("王丽说质朴的模型好用", "王莉说智谱的模型好用", "智谱", ["说质朴的模型→说智谱的模型"], ["王莉", "智谱"]),
            ("赵强找越之暗面的人聊了", "赵蔷找月之暗面的人聊了", "月之暗面", ["找越之暗面→找月之暗面"], ["赵蔷", "月之暗面"]),
            ("孙杰问质朴要了数据", "孙洁问智谱要了数据", "智谱", ["问质朴要了数→问智谱要了数"], ["孙洁", "智谱"]),
            // Two edits to ask about separated by "一" are merged into one spot (names often contain "一"); a kanji-only Japanese spot is accepted the Japanese way (斎藤 accepted)
            ("最近在玩铃一伸这个游戏", "最近在玩灵一神这个游戏", "灵一神", ["近在玩铃一伸这个→近在玩灵一神这个"], ["灵一神"]),
            ("斉藤部町、資料を送って", "斎藤部長、資料を送って", "斎藤", ["斉藤部町→斎藤部長"], ["斎藤"]),
            ("明天上午我们和越之按面的团队开个会", "明天上午我们和月之暗面的团队开个会", "月之暗面", ["我们和越之按面的→我们和月之暗面的"], ["月之暗面"]),
            // Fourth code review: edits not asked about (门 → 们) aren't merged in; two spots separated by a function word (和) are two words, sent separately
            ("他门在用越之暗面", "他们在用月之暗面", "月之暗面", ["在用越之暗面→在用月之暗面"], ["月之暗面"]),
            // Japanese and Korean edits that include a particle: still accepted the old way (not required to cover the whole changed stretch)
            ("スラッグに送って", "スラックで送って", "スラック", ["スラッグに送って→スラックで送って"], ["スラック"]),
            ("쿠파를 샀어", "쿠팡을 샀어", "쿠팡", ["쿠파를 샀어→쿠팡을 샀어"], ["쿠팡"]),
            ("깃허브를 열어", "깃헙을 열어", "깃헙", ["깃허브를 열어→깃헙을 열어"], ["깃헙"]),
            ("ちゃっとじーぴーてぃーに聞いた", "ChatGPTで聞いた", "ChatGPT", [], []),
        ]
        for (n, c) in jako.enumerated() {
            clear()
            let answer = c.2
            stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { _ in answer.map { (true, $0) } ?? (false, nil) }, decided: true) }
            let before = calls()
            // A line the user typed earlier in the input field: only the pasted sentence counts
            learner.evaluate(id: 300 + n, baseline: "Notes:\n" + c.0, final: "Notes:\n" + c.1, speech: [c.0], last: false)
            pump()
            // What this example asked first (after the model answers, it may ask about the rest)
            let sent = calls() > before ? stub.lock.withLock { stub.calls[before].map { "\($0.from)→\($0.to)" } } : []
            expect("日语韩语：\(c.0) → \(c.1)：发 \(c.3)，词表 \(c.4)", sent == c.3 && Vocabulary.terms == c.4,
                   "发了 \(sent)，词表 \(Vocabulary.terms)")
            learner.forgetForTesting()
        }
        clear()
        // Only the pasted sentence counts: the 메모 앱 the user typed and the ノション edited in the previous sentence aren't sent
        let spanPairs = CorrectionRules.modelPairs(baseline: "메모 앱 보고 카카오 톡으로 보내", final: "메모앱 보고 카카오톡으로 보내",
                                                  speech: ["카카오 톡으로 보내"], terms: ["카카오톡으로", "메모앱"])
        let spanCard = CorrectionRules.corrections(baseline: "ノションに書いた。ノションにまとめた", final: "ノーションに書いた。ノションにまとめた",
                                                   speech: ["ノションにまとめた"])
        expect("日语韩语：只看贴进去的那句（去掉的空格、插进来的字都是）",
               spanPairs.map { "\($0.from)→\($0.to)" } == ["카카오 톡으로 보내→카카오톡으로 보내"] && spanCard.pending.isEmpty && spanCard.learn.isEmpty,
               "\(spanPairs) \(spanCard.pending)")
        // Spacing habits and particles don't use up asks: removing 5 spaces in the same sentence (like 보내 줘) doesn't count as too many edits
        let habit = CorrectionRules.corrections(baseline: "토스 뱅크 앱 열어서 보내 줘", final: "토스뱅크 앱 열어서 보내줘", speech: ["토스 뱅크 앱 열어서 보내 줘"])
        expect("韩文：토스 뱅크 问，보내 줘 不问", habit.pending.map(\.to) == ["토스뱅크"], "\(habit.pending)")
        // Honorifics on the model's word: trimmed only in Japanese and Korean, rules in trimHonorific; the Chinese "君" isn't trimmed (hard-coded, not computed with trimHonorific itself)
        for (term, from, to, want) in [("斎藤さん", "斉藤さんに", "斎藤さんに", "斎藤"), ("邓丽君", "邓力君的歌", "邓丽君的歌", "邓丽君"),
                                       ("张君", "章君写的", "张君写的", "张君"), ("卓文君", "卓文军当垆", "卓文君当垆", "卓文君"),
                                       ("王昭君", "王招君的", "王昭君的", "王昭君"),
                                       // An honorific the user newly added: returns the name itself (in from, rejected when accepting words); kept as is when the name changed too
                                       ("斎藤さん", "斎藤に", "斎藤さんに", "斎藤"), ("김민수 씨", "김민수에게", "김민수 씨에게", "김민수"),
                                       ("斎藤さん", "斉藤に", "斎藤さんに", "斎藤さん"), ("クレヨンしんちゃん", "クレヨンしんじゃん", "クレヨンしんちゃん", "クレヨンしん"),
                                       ("赤ちゃん", "赤ちゅんが", "赤ちゃんが", "赤"), ("模様", "模用が", "模様が", "模"), ("아저씨", "아저시가", "아저씨가", "아저"),
                                       // Korean: only an honorific separated by a space is one after a name; written together it's a word
                                       ("김민수 씨", "김민소 씨에게", "김민수 씨에게", "김민수"), ("박지성 님", "박지송 님께", "박지성 님께", "박지성"),
                                       ("선생님", "산생님께", "선생님께", "선생님"), ("고객님", "고갱님께", "고객님께", "고객님"),
                                       // Japanese: trimmed only with two or more characters, containing kanji or katakana, not starting with お / ご (one-character surnames, hiragana-only names, character names that carry it follow this rule)
                                       ("佐藤様", "左藤様に", "佐藤様に", "佐藤"), ("田中君", "田仲君と", "田中君と", "田中君"), ("お父さん", "お戸さんが", "お父さんが", "お父さん"),
                                       ("王昭君", "王招君の", "王昭君の", "王昭君"), ("トム君", "トモ君と", "トム君と", "トム"),
                                       ("森さん", "盛さんに", "森さんに", "森さん"), ("たけし君", "たけち君と", "たけし君と", "たけし君"),
                                       ("くまのプーさん", "くまのぷーさんが", "くまのプーさんが", "くまのプー"), ("ちびまる子ちゃん", "ちびまるこちゃん", "ちびまる子ちゃん", "ちびまる子")] {
            let got = CorrectionRules.trimHonorific(term, from: from, to: to)
            expect("敬称：\(term)（\(from) → \(to)）存成 \(want)", got == want, got)
        }
        // Two edits to ask about separated by a function word: sent separately, each answered with its own word, both learned (they used to be merged into one spot, only one could be answered, and both were lost)
        clear()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to.contains("剪映") ? (true, "剪映") : $0.to.contains("月之") ? (true, "月之暗面") : (false, nil) },
                                                     decided: true) }
        learner.evaluate(id: 395, baseline: "Notes:\n用剪影和越之暗面", final: "Notes:\n用剪映和月之暗面", speech: ["用剪影和越之暗面"], last: false)
        pump()
        let twoSent = stub.lock.withLock { (stub.calls.last ?? []).map { "\($0.from)→\($0.to)" } }
        expect("隔着“和”的两处：分开发，剪映、月之暗面都学到", twoSent == ["用剪影和→用剪映和", "和越之暗面→和月之暗面"]
               && Set(Vocabulary.terms) == ["剪映", "月之暗面"], "\(twoSent) \(Vocabulary.terms)")
        learner.forgetForTesting()
        clear()
        // A name this Mac recognized right next to another edit to ask about (the "文心" in 同艺千闻和闻新一颜, with "言" after the "一"): not learned right away, handed to the model;
        // the model answering "文心" is rejected too (doesn't cover the adjacent "言"), answering "通义千问" is accepted
        let c7 = CorrectionRules.corrections(baseline: "同艺千闻和闻新一颜都试了", final: "通义千问和文心一言都试了", speech: ["同艺千闻和闻新一颜都试了"])
        let names = CorrectionRules.corrections(baseline: "这篇文章是章伟和李名写的", final: "这篇文章是张伟和李明写的", speech: ["这篇文章是章伟和李名写的"])
        expect("名字紧挨着另一处要问的改动：不当场学（文心）；隔着“和”的两个名字照旧当场学（张伟、李明）",
               !c7.learn.contains("文心") && c7.modelOnly.contains("文心") && names.learn == ["张伟", "李明"], "\(c7.learn) \(c7.modelOnly) \(names.learn)")
        clear()
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to.contains("通义千问") ? (true, "通义千问") : $0.to.contains("文心") ? (true, "文心") : (false, nil) },
                                                     decided: true) }
        learner.evaluate(id: 396, baseline: "Notes:\n同艺千闻和闻新一颜都试了", final: "Notes:\n通义千问和文心一言都试了", speech: ["同艺千闻和闻新一颜都试了"], last: false)
        pump()
        expect("同艺千闻和闻新一颜：通义千问 学到，文心 不学（本机不学，模型回的也不收）", Vocabulary.terms == ["通义千问"], "\(Vocabulary.terms)")
        learner.forgetForTesting()
        clear()
        // Doesn't fit after merging (more than 8 Chinese characters on a side): not merged, still sent spot by spot
        let tooBig = CorrectionRules.modelPairs(baseline: "今天和甲乙丙丁之戊己庚辛开会", final: "今天和子丑寅卯之辰巳午未开会",
                                                speech: ["今天和甲乙丙丁之戊己庚辛开会"], terms: ["子丑寅卯", "辰巳午未"])
        expect("并完超过 8 个字：退回一处一处发", tooBig.count == 2 && tooBig.allSatisfy { !$0.to.contains("卯之辰") }, "\(tooBig)")
        // Edits right outside either end: rejected if not covered; ones separated by a conjunction (和) don't matter
        let leftNext = CorrectionRules.PairEdges(left: .init(gap: 0, counts: false), right: nil)
        let nextGap1 = CorrectionRules.PairEdges(left: nil, right: .init(gap: 0, counts: true))
        expect("模型给的词：紧挨着普通改动、这头不是“一”“之”的照收（月之暗面 + 模型）",
               CorrectionRules.acceptsModelTerm("月之暗面", from: "们在用越之暗面", to: "们在用月之暗面", asked: ["月"],
                                                edges: CorrectionRules.PairEdges(left: nil, right: .init(gap: 0, counts: false))))
        expect("模型给的词：紧挨着别的改动的不收（一言、文心），隔着“和”的照收（剪映）",
               !CorrectionRules.acceptsModelTerm("一言", from: "一颜写了个", to: "一言写了个", asked: ["言"], edges: leftNext)
               && !CorrectionRules.acceptsModelTerm("文心", from: "和闻新一", to: "和文心一", asked: ["文心"], edges: nextGap1)
               && CorrectionRules.acceptsModelTerm("剪映", from: "用剪影和", to: "用剪映和", asked: ["映"], edges: nextGap1)
               && CorrectionRules.acceptsModelTerm("月之暗面", from: "在用越之暗面", to: "在用月之暗面", asked: ["月"], edges: leftNext))
        // One spot changed across two words: accepted if the changed parts of the words it touches are all covered (百度); merged spots still need the whole stretch covered (通义 rejected)
        expect("模型给的词：一处跨两个词时只要盖住自己那个词（百度），几处并起来的照旧要整段（通义 不收）",
               CorrectionRules.acceptsModelTerm("百度", from: "路线是白杜价期推", to: "路线是百度假期推", asked: ["百度假"], breaks: [5])
               && !CorrectionRules.acceptsModelTerm("百度", from: "路线是白杜价期推", to: "路线是百度假期推", asked: ["百度假"])
               && !CorrectionRules.acceptsModelTerm("通义", from: "的是同艺千闻的接", to: "的是通义千问的接", asked: ["通义", "问"], breaks: [4]))
        // The model's word must cover the whole changed stretch of this spot: half words are rejected
        expect("模型给的词：通义千、一言 这样的半截不收，通义千问、文心一言 收",
               !CorrectionRules.acceptsModelTerm("通义千", from: "的是同艺千闻的接", to: "的是通义千问的接", asked: ["通义", "问"])
               && !CorrectionRules.acceptsModelTerm("千问", from: "的是同艺千闻的接", to: "的是通义千问的接", asked: ["通义", "问"])
               && CorrectionRules.acceptsModelTerm("通义千问", from: "的是同艺千闻的接", to: "的是通义千问的接", asked: ["通义", "问"])
               && !CorrectionRules.acceptsModelTerm("一言", from: "天用闻新一颜写了", to: "天用文心一言写了", asked: ["言"])
               && CorrectionRules.acceptsModelTerm("文心一言", from: "天用闻新一颜写了", to: "天用文心一言写了", asked: ["言"]))
        // The model's word: an extra whole space-separated Korean word is rejected; English as before (Wispr → Wispr Flow)
        expect("模型给的词：라인프렌즈 스토어 不收、라인프렌즈 收、Wispr Flow 照收",
               !CorrectionRules.acceptsModelTerm("라인프렌즈 스토어", from: "라인 프렌즈 스토어", to: "라인프렌즈 스토어", asked: ["라인프렌즈"])
               && CorrectionRules.acceptsModelTerm("라인프렌즈", from: "라인 프렌즈 스토어", to: "라인프렌즈 스토어", asked: ["라인프렌즈"])
               && CorrectionRules.acceptsModelTerm("카카오톡", from: "카카오 톡으로 보내", to: "카카오톡으로 보내", asked: ["카카오톡으로"])
               && CorrectionRules.acceptsModelTerm("Wispr Flow", from: "whisper flow", to: "Wispr Flow", asked: ["Wispr"]))
        // Crash (code review): only one word to look at (GLM), with the space between Korean words removed elsewhere
        expect("一个词的、别处去掉了空格：不闪退", CorrectionRules.changedSpot("GLM", baseline: "JRM 모델 써 봐", final: "JRM 모델 써봐") == nil)
        stub.reply = { p in Backend.LearnWordsAnswer(results: p.map { $0.to.contains("GLM") ? (true, "GLM") : (false, nil) }, decided: true) }
        let crashBase = "JRM 모델 써 봐"
        for (k, text) in ["GLM 모델 써 봐", "GLM 모델 써봐", "JRM 모델 써봐", "모델 써봐"].enumerated() {
            learner.evaluate(id: 380, baseline: crashBase, final: text, speech: [crashBase], last: k == 3)
            pump()
        }
        expect("学了 GLM、去掉空格、改回去、删掉：不闪退，最后不留 GLM", !Vocabulary.has("GLM"), "\(Vocabulary.terms)")
        learner.forgetForTesting()
        clear()
        // Cloud unavailable: Japanese and Korean go only by the model, so nothing is learned and nothing noted as "seen once"
        CorrectionLearner.modelAvailableOverride = false
        learner.evaluate(id: 381, baseline: "クラウドに聞いてみて", final: "クロードに聞いてみて", speech: ["クラウドに聞いてみて"], last: true)
        pump()
        expect("云端用不了：日语、韩语的不学、不记“见过一次”", Vocabulary.terms.isEmpty && !Vocabulary.seenBefore("クロード"), "\(Vocabulary.terms)")
        CorrectionLearner.modelAvailableOverride = true
        learner.forgetForTesting()
        clear()
        CorrectionLearner.modelAvailableOverride = false
        step("云端用不了（没登录 / 套餐）：不问模型，照旧先记着", id: 98, sb, sf, last: true, terms: [], says: nil)
        expect("云端用不了：不问，第一次见记下来", Vocabulary.seenBefore("cerebras") && calls() == stub.lock.withLock { stub.calls.count })
        CorrectionLearner.learnWordsCall = nil
        clear()

        // At settlement, record what was changed in .corrections.json (only the pasted text; nothing that looks like a password; nothing if unchanged)
        let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-corrections-\(getpid())")
        try? FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        func readRecord() -> [String: Any]? {
            (try? Data(contentsOf: recDir.appendingPathComponent(CorrectionRecord.fileName)))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        let info = CorrectionRecord.Info(dir: recDir, pastedAt: Date(), settledBy: "cleared")
        learner.evaluate(id: 80, baseline: base, final: good, speech: [base], last: true, record: info)
        var rec = readRecord(), change = (rec?["changes"] as? [[String: Any]])?.first
        expect(".corrections.json：改前改后、改动、规则的判断（学了）、怎么结算的",
               rec?["before"] as? String == base && rec?["after"] as? String == good && change?["before"] as? String == "ZJRM"
               && change?["after"] as? String == "ZGLM" && change?["decision"] as? String == "learned" && (change?["terms"] as? [String]) == ["ZGLM"]
               && change?["context_before"] as? String == "去看一下" && rec?["settled_by"] as? String == "cleared" && rec?["confirmed"] as? Bool == true,
               "\(rec ?? [:])")
        clear()
        learner.evaluate(id: 81, baseline: base, final: base, speech: [base], last: true, record: info)
        expect(".corrections.json：没改过就不写（旧的删掉）", readRecord() == nil)
        let mine = "前面是我自己写的。去看一下 ZJRM 的存档", mineFixed = "前面是我自己改过的。去看一下 ZGLM 的存档"
        learner.evaluate(id: 82, baseline: mine, final: mineFixed, speech: [base], last: true, record: info)
        rec = readRecord()
        expect(".corrections.json：只记贴进去的那段话，前面用户自己写、自己改的不记",
               rec?["before"] as? String == base && rec?["after"] as? String == good && (rec?["changes"] as? [[String: Any]])?.count == 1, "\(rec ?? [:])")
        clear()
        let pw = "我的密码是 hunter two", pwNew = "我的密码是 P4ssw0rd99"
        learner.evaluate(id: 83, baseline: pw, final: pwNew, speech: [pw], last: true, record: info)
        let raw = (try? String(contentsOf: recDir.appendingPathComponent(CorrectionRecord.fileName), encoding: .utf8)) ?? ""
        expect(".corrections.json：像密码的词换成 [redacted]，不写进文件", raw.contains("[redacted]") && !raw.contains("P4ssw0rd99"), raw)
        clear()
        learner.evaluate(id: 84, baseline: b2, final: e2, speech: [b2], last: true, record: info)
        change = (readRecord()?["changes"] as? [[String: Any]])?.first
        expect(".corrections.json：第一次见的改主意的词记成 pending", change?["decision"] as? String == "pending" && (change?["terms"] as? [String]) == ["Codex"],
               "\(change ?? [:])")
        clear()
        learner.evaluate(id: 85, baseline: b3, final: "我们用 Whisper 工具来做对比", speech: [b3], last: true, confirmed: false, record: info)
        change = (readRecord()?["changes"] as? [[String: Any]])?.first
        expect(".corrections.json：规则不学的改动记成 ignored，没法确认的最后一版 confirmed=false",
               change?["decision"] as? String == "ignored" && readRecord()?["confirmed"] as? Bool == false, "\(readRecord() ?? [:])")
        // When the model was asked: also record what was asked and what came back; words the model added are recorded as learned_model
        CorrectionLearner.modelAvailableOverride = true
        CorrectionLearner.learnWordsCall = { p in Backend.LearnWordsAnswer(results: p.map { $0.to == "cerebras" ? (true, "cerebras") : (false, nil) }, decided: true) }
        let sbr = "我们试一下 ServerBrush 的接口", sfr = "我们试一下 cerebras 的接口"
        learner.evaluate(id: 86, baseline: sbr, final: sfr, speech: [sbr], last: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        learner.evaluate(id: 86, baseline: sbr, final: sfr, speech: [sbr], last: true, record: info)
        rec = readRecord()
        let q = (rec?["model_queries"] as? [[String: Any]])?.first
        change = (rec?["changes"] as? [[String: Any]])?.first
        expect(".corrections.json：问了模型什么（只有改动的那几处）、回了什么，模型加的词记成 learned_model",
               (q?["pairs"] as? [[String: String]]) == [["from": "ServerBrush", "to": "cerebras"]] && q?["status"] as? String == "answered"
               && change?["decision"] as? String == "learned_model", "\(rec ?? [:])")
        clear()
        // Still waiting for the model's answer when the app quits: the record is still written, with that one recorded as pending_at_quit
        CorrectionLearner.learnWordsCall = { p in try await Task.sleep(nanoseconds: 2_000_000_000)
            return Backend.LearnWordsAnswer(results: p.map { _ in (false, nil) }, decided: true) }
        try? FileManager.default.removeItem(at: recDir.appendingPathComponent(CorrectionRecord.fileName))
        learner.evaluate(id: 87, baseline: sbr, final: sfr, speech: [sbr], last: true, record: info)
        expect(".corrections.json：结算时还在等回答，先不写", readRecord() == nil)
        learner.settleNow()
        rec = readRecord()
        let pq = (rec?["model_queries"] as? [[String: Any]])?.first
        expect(".corrections.json：退出时还在等回答的照写，记成 pending_at_quit",
               pq?["status"] as? String == "pending_at_quit" && (pq?["pairs"] as? [[String: String]]) == [["from": "ServerBrush", "to": "cerebras"]],
               "\(rec ?? [:])")
        CorrectionLearner.modelAvailableOverride = false
        CorrectionLearner.learnWordsCall = nil
        clear()
        // One edit spanning the start of this text (selected from the user's own earlier text to the first pasted character, typed over): only the part inside this text is recorded, not the user's own text that was overwritten
        let own = "notes secretword 去看一下 ZJRM 的存档", ownFixed = "notes 我要看一下 ZGLM 的存档"
        learner.evaluate(id: 88, baseline: own, final: ownFixed, speech: [base], last: true, record: info)
        let rawOwn = (try? String(contentsOf: recDir.appendingPathComponent(CorrectionRecord.fileName), encoding: .utf8)) ?? ""
        rec = readRecord()
        let firstChange = (rec?["changes"] as? [[String: Any]])?.first
        expect(".corrections.json：跨过开头的改动只记这段话里的部分",
               !rawOwn.isEmpty && !rawOwn.contains("secretword") && !rawOwn.contains("notes") && rec?["before"] as? String == base
               && firstChange?["before"] as? String == "去" && firstChange?["after"] as? String == "我要" && firstChange?["context_before"] as? String == "",
               rawOwn)
        try? FileManager.default.removeItem(at: recDir)
        clear()

        // Feature turned off: nothing is added
        Vocabulary.autoLearn = false
        step("功能关着：不加", id: 16, base, good, last: true, terms: [], says: nil)
        clear()
        endTestVocabulary()
    }
    print(failed == 0 ? "全部符合预期（\(cases.count + 3 + steps) 个）" : "\(failed) 个不符合预期")
    exit(failed == 0 ? 0 : 1)
}

// Debug: the timing of tracking the input field after pasting (CorrectionLearner): when to add, when not to, when to remove what was added, what happens after clicking "Undo".
// Runs on a simulated input field at real-time pace (about 2.5 minutes), no window, focus or Accessibility permission needed; uses a throwaway temporary vocabulary (see useTestVocabulary), doesn't touch the app's vocabulary
//   SayHere --learn-track-check
if args.count >= 2, args[1] == "--learn-track-check" {
    MainActor.assumeIsolated {
        let endTestVocabulary = useTestVocabulary()
        func clearWords() {
            CorrectionLearner.shared.forgetForTesting()
            Vocabulary.replaceForTesting(.init()); Vocabulary.settings.removeObject(forKey: "vocabularyAutoLearn")
        }
        let learner = CorrectionLearner.shared
        let fieldLock = NSLock()
        var field: String? = ""   // Simulated input field: nil = can't be read
        learner.testField = { fieldLock.lock(); defer { fieldLock.unlock() }; return field }
        if args.contains("-v") { learner.trace = { print("    ·", $0) } }
        func set(_ v: String?) { fieldLock.lock(); field = v; fieldLock.unlock() }
        func wait(_ t: Double) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        /// Like the user typing: the content changed and a key was pressed
        func type(_ v: String) { set(v); learner.keyDown(isReturn: false) }
        /// Paste, then wait for tracking to start
        func paste(_ line: String) { learner.willPaste(session: line + "\n"); set(line); wait(2.2) }
        var failed = 0
        let sep = L.t("clip.listSep")
        func added(_ t: String...) -> String { L.t("learn.added", t.joined(separator: sep)) }
        func asks(_ t: String) -> String { L.t("learn.ask", t) }
        /// Compare: what the pill's notice says (nil = no notice), which words are in the vocabulary (terms nil: don't check the vocabulary at this step)
        @MainActor func expect(_ name: String, says: String?, terms want: [String]? = []) {
            var shown: String?
            if case .notice(let m) = PillController.shared.model.phase { shown = CorrectionLearner.plainWording(m) }   // Wording with "what it was corrected from" is compared against the original wording
            let ok = (want == nil || Vocabulary.terms == want) && shown == says
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, " 提示:", shown ?? "无", " 词表:", Vocabulary.terms, ok ? "" : "  （预期 提示: \(says ?? "无") 词表: \(want.map { "\($0)" } ?? "不看")）")
        }
        /// The pill goes back to idle (clears notices still showing / queued)
        @MainActor func idlePill() { PillController.shared.dismissNotices() }
        @MainActor func reset() { set(""); learner.finish(); wait(0.3); clearWords(); idlePill() }
        @MainActor func doneText() -> String { if case .done(let m) = PillController.shared.model.phase { return CorrectionLearner.plainWording(m) }; return "" }
        let w = "我们用 Whisper Flow 来做对比", wisp = "我们用 Wisp Flow 来做对比", wispr = "我们用 Wispr Flow 来做对比"
        let g = "去看一下 ZJRM 的存档，看看 ZJRM 还有没有在替用户做决定"
        let fixed = g.replacingOccurrences(of: "ZJRM", with: "ZGLM")

        paste(w); type(wisp); wait(1.7)
        expect("打到一半 Wisp 停了 1.7 秒：先加了 Wisp", says: added("Wisp"), terms: ["Wisp"])
        type(wispr); wait(2.0)
        expect("接着补成 Wispr、停手：Wisp 拿掉、加 Wispr，提示就地换掉", says: added("Wispr"), terms: ["Wispr"])
        set(""); wait(2.4)
        expect("之后发出去：不变", says: added("Wispr"), terms: ["Wispr"])
        reset()

        paste(w); type(wisp); wait(1.7)
        type(wispr); wait(0.3); set(""); wait(2.4)
        expect("补成 Wispr，0.3 秒后清空（点了发送）：换成 Wispr，不留 Wisp", says: added("Wispr"), terms: ["Wispr"])
        reset()

        paste(w); type(wisp); wait(1.7); type(wispr); wait(0.3); set(nil); wait(2.4)
        expect("补成 Wispr，0.3 秒后读不到了（切走了）：Wisp 拿掉，Wispr 也不加，提示收起", says: nil, terms: [])
        reset()

        paste(w); type(wisp); wait(1.7); type(wispr); wait(0.05); set(""); wait(2.4)
        // The input field emptied within 0.05 seconds of the last character: this keystroke is treated as pressed after sending (can't tell; no one clicks Send that fast), and the added word stays
        expect("补成 Wispr，0.05 秒就清空（分不出这个键是发送前还是发送后按的）：还是 Wisp", says: added("Wisp"), terms: ["Wisp"])
        reset()

        // A just-added word mustn't be removed because a key was pressed right after sending
        paste(g); type(fixed); wait(2.6); set(""); wait(0.25); learner.keyDown(isReturn: false); wait(2.4)
        expect("加了之后清空，0.25 秒后按了一下键（开始打下一句）：还在", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        paste(g); type(fixed); wait(2.6); set(nil); learner.keyDown(isReturn: false); wait(2.4)
        expect("加了之后按 ⌘W 关了窗口（读不到了）：还在", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        paste(g); type(fixed); wait(2.6); type(fixed + "吗"); wait(0.05); learner.returnKeyDown(); set(""); wait(2.4)
        expect("加了之后又打了一个字，0.05 秒后回车：还在", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        paste(g); type(fixed); wait(0.3); set(""); wait(2.4)
        expect("改完 0.3 秒清空（鼠标点发送）：加", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        paste(g); type(fixed); wait(0.3); set("这是另一个页面上完全不相干的一段内容，和刚才贴的话没有关系"); wait(2.4)
        expect("改完 0.3 秒，输入框换成了不相干的内容（切到别处）：不加", says: nil, terms: [])
        reset()

        paste(g); type(fixed); wait(0.25); learner.returnKeyDown(); set(""); wait(2.4)
        expect("改完 0.25 秒按回车发送：加", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        paste(g); type(fixed); wait(0.05); learner.returnKeyDown(); set(""); wait(2.4)
        expect("改完 0.05 秒就按回车（最后一个字可能还没进输入框）：不加", says: nil, terms: [])
        reset()

        paste(g); type(fixed); wait(2.6)
        expect("改完停手 2.6 秒，还没发：已经加了", says: added("ZGLM"), terms: ["ZGLM"])
        type(g); wait(2.4)
        expect("又改回去：拿掉，提示收起", says: nil, terms: [])
        reset()

        // Words added while still tracking aren't handed to recognition yet; only after settlement (sending)
        paste(g); type(fixed); wait(2.6)
        let tentativeOK = Vocabulary.terms == ["ZGLM"] && Vocabulary.termsForRecognition.isEmpty
        set(""); wait(2.4)
        let settledOK = Vocabulary.termsForRecognition == ["ZGLM"] && Vocabulary.tentative.isEmpty
        if !(tentativeOK && settledOK) { failed += 1 }
        print(tentativeOK && settledOK ? "✓" : "✗", "跟踪中加的词先不交给识别，发出去后才交", " 识别用:", Vocabulary.termsForRecognition)
        reset()

        // A half-typed Wisp was added after a pause, then completed to Wispr without pausing and the whole sentence rewritten (the rules give nothing): Wisp removed, Wispr added
        paste(w); type(wisp); wait(1.7)
        expect("打到 Wisp 停了 1.7 秒：先加了 Wisp", says: added("Wisp"), terms: ["Wisp"])
        // Rewritten but still recognizable as this text (tracking keeps reading), though the rules count it as a rewrite and give nothing
        type("我们用 Wispr Flow 弄一个完整评测吧"); wait(2.4)
        expect("没停手就补成 Wispr 并改写整句：Wisp 拿掉，Wispr 加上（提示就地换）", says: added("Wispr"), terms: ["Wispr"])
        set(""); wait(2.4)
        let wisprSettled = Vocabulary.terms == ["Wispr"] && Vocabulary.termsForRecognition == ["Wispr"]
        if !wisprSettled { failed += 1 }
        print(wisprSettled ? "✓" : "✗", "发出去：Wispr 定下来、交给识别，Wisp 没留下", " 词表:", Vocabulary.terms)
        reset()

        // The whole sentence reworded (the rules count it as a rewrite): words already announced as added aren't removed
        let en = "Ask JRM about the invoice today"
        paste(en); type("Ask GLM about the invoice today"); wait(2.6)
        expect("英文句子里 JRM → GLM：加", says: added("GLM"), terms: ["GLM"])
        type("Ask GLM about that bill now"); wait(2.4)
        expect("接着整句换了说法：GLM 还在，提示不变", says: added("GLM"), terms: ["GLM"])
        wait(6.0); set(""); wait(2.4)
        expect("提示收起、发出去：GLM 定下来", says: nil, terms: ["GLM"])
        reset()

        // App quits: while still tracking, words that no longer hold in the last version read (a half-typed Wisp later completed to Wispr) are removed
        paste(w); type(wisp); wait(1.7); type(wispr); wait(0.3)
        learner.settleNow()
        expect("打到一半加了 Wisp，补成 Wispr 后马上退出 App：Wisp 拿掉（提示收起），Wispr 也不加", says: nil, terms: [])
        idlePill(); reset()

        // Undo not clicked: the notice goes away by itself when time's up and the word stays; sending afterwards doesn't announce it a second time
        paste(g); type(fixed); wait(2.6)
        expect("改完停手：加", says: added("ZGLM"), terms: ["ZGLM"])
        wait(6.0)
        expect("6 秒没点撤销：提示收起，词留着", says: nil, terms: ["ZGLM"])
        type(g); wait(2.4)
        expect("提示收起之后改回去：不声不响地拿掉，不弹提示", says: nil, terms: [])
        type(fixed); wait(2.6)
        expect("又改对：不声不响地加回去（刚才说过了）", says: nil, terms: ["ZGLM"])
        set(""); wait(2.4)
        expect("之后发出去：不再说第二遍", says: nil, terms: ["ZGLM"])
        reset()

        // After the notice has gone away, correcting another word: only the new one is announced
        let t2 = "让 ZJRM 和 Whisper Flow 对比一下"
        paste(t2); type(t2.replacingOccurrences(of: "ZJRM", with: "ZGLM")); wait(2.6)
        expect("两处认错的先改对一处：加", says: added("ZGLM"), terms: ["ZGLM"])
        wait(6.0)
        expect("6 秒后：提示收起", says: nil, terms: ["ZGLM"])
        type("让 ZGLM 和 Wispr Flow 对比一下"); wait(2.6)
        expect("接着改对另一处：只说新的", says: added("Wispr"), terms: ["ZGLM", "Wispr"])
        reset()

        // Mouse hovering over the notice: doesn't go away yet, but stays at most 10 seconds longer (no pill window installed here, so "mouse hovering" is set directly)
        paste(g); type(fixed); wait(2.6)
        PillController.shared.model.hovering = true
        wait(6.5)
        expect("鼠标停在提示上，过了 6 秒：还在", says: added("ZGLM"), terms: ["ZGLM"])
        wait(10.5)
        expect("鼠标一直停着，又过了 10 秒：收起了（不会一直挂着）", says: nil, terms: ["ZGLM"])
        PillController.shared.model.hovering = false
        reset()

        // Click "Undo"
        paste(g); type(fixed); wait(2.6); PillController.shared.model.onNoticeAction(); wait(0.2)
        let undid = Vocabulary.terms.isEmpty && Vocabulary.wasRejected("ZGLM") && doneText() == L.t("learn.removed", "ZGLM")
        if !undid { failed += 1 }
        print(undid ? "✓" : "✗", "点“撤销”：从词表拿掉，记成撤销过的，胶囊说“已从词表移除”", " 胶囊:", doneText(), " 词表:", Vocabulary.terms)
        idlePill()
        type(g); wait(2.4)
        type(fixed); wait(2.6)
        expect("撤销之后改回去又改对：这次跟踪里不再管它", says: nil, terms: [])
        set(""); learner.finish(); wait(0.3); idlePill()
        paste(g); type(fixed); wait(2.6)
        expect("下一次又改对撤销过的词：不自动加，改成问", says: asks("ZGLM"), terms: [])
        PillController.shared.model.onNoticeAction(); wait(0.2)
        let readded = Vocabulary.terms == ["ZGLM"] && !Vocabulary.wasRejected("ZGLM") && doneText() == added("ZGLM")
        if !readded { failed += 1 }
        print(readded ? "✓" : "✗", "点“加入”：加进词表，不再算撤销过", " 胶囊:", doneText(), " 词表:", Vocabulary.terms)
        idlePill()
        type(g); wait(2.4)
        expect("点了“加入”之后又把字改回去：词还在（是用户自己点的）", says: nil, terms: ["ZGLM"])
        reset()

        // Word learning off, "Help improve Say Here" on: still tracks and writes the correction record, adds no words, shows no notice
        let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-track-record-\(getpid())")
        try? FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        Vocabulary.autoLearn = false
        CorrectionLearner.recordsOverride = true
        learner.willPaste(session: g + "\n", dir: recDir); set(g); wait(2.2)
        type(fixed); wait(2.6); set(""); wait(2.4)
        let recFile = recDir.appendingPathComponent(CorrectionRecord.fileName)
        let rec = (try? Data(contentsOf: recFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let change = (rec?["changes"] as? [[String: Any]])?.first
        expect("学词关着、开着帮助改进：不加词、不提示", says: nil, terms: [])
        let recorded = rec?["after"] as? String == fixed && change?["decision"] as? String == "learning_off"
        if !recorded { failed += 1 }
        print(recorded ? "✓" : "✗", "学词关着、开着帮助改进：照样写修改记录（判断记成 learning_off）", " 记录:", rec ?? [:])
        try? FileManager.default.removeItem(at: recFile)
        CorrectionLearner.recordsOverride = false
        learner.willPaste(session: g + "\n", dir: recDir); set(g); wait(2.2)
        type(fixed); wait(2.6); set(""); wait(2.4)
        let none = !FileManager.default.fileExists(atPath: recFile.path) && !learner.isTracking
        if !none { failed += 1 }
        print(none ? "✓" : "✗", "学词和帮助改进都关着：不跟踪，也没有修改记录")
        try? FileManager.default.removeItem(at: recDir)
        reset()

        // Learned while "已粘贴" (Pasted) is showing: the word is added at once, and the notice waits until "已粘贴" is done (mustn't be lost)
        paste(g); PillController.shared.finish("已粘贴", seconds: 2.5); type(fixed); wait(1.6)
        expect("胶囊正显示“已粘贴”：先不说", says: nil, terms: nil)
        wait(1.6)
        expect("“已粘贴”显示完：接着说", says: added("ZGLM"), terms: ["ZGLM"])
        reset()

        // The notice's exact wording (the cases above change "was heard as X" back to the original wording before comparing; here it's compared character by character: which pair it names, whether it should include it)
        @MainActor func expectRaw(_ name: String, says: String?, terms want: [String]? = nil) {
            var shown: String?
            if case .notice(let m) = PillController.shared.model.phase { shown = m }
            let ok = (want == nil || Vocabulary.terms == want) && shown == says
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, " 提示原文:", shown ?? "无", " 词表:", Vocabulary.terms, ok ? "" : "  （预期 提示原文: \(says ?? "无")）")
        }
        paste(g); type(fixed); wait(2.6)
        expectRaw("原文：改对一个词，说加了哪个、刚才认成了什么", says: L.t("learn.addedFix", "ZJRM", "ZGLM"), terms: ["ZGLM"])
        PillController.shared.model.onNoticeAction()   // Undo
        set(""); learner.finish(); wait(0.3); idlePill()
        paste(g); type(fixed); wait(2.6)
        expectRaw("原文：撤销过的又改对，问的时候也说刚才认成了什么", says: L.t("learn.askFix", "ZJRM", "ZGLM"), terms: [])
        let askButton = PillController.shared.model.noticeAction == L.t("learn.add")
        if !askButton { failed += 1 }
        print(askButton ? "✓" : "✗", "原文：问的按钮还是“\(L.t("learn.add"))”", " 按钮:", PillController.shared.model.noticeAction)
        reset()
        let two = "让 ZJRM 和 Whisper Flow 对比一下", twoGood = "让 ZGLM 和 Wispr Flow 对比一下"
        paste(two); type(twoGood); wait(2.6)
        expectRaw("原文：一次加两个词，照原来的说法", says: L.t("learn.added", ["ZGLM", "Wispr"].joined(separator: sep)), terms: ["ZGLM", "Wispr"])
        reset()
        paste(w); type(wisp); wait(1.7)
        expectRaw("原文：打到一半的 Wisp", says: L.t("learn.addedFix", "Whisper", "Wisp"), terms: ["Wisp"])
        type(wispr); wait(2.0)
        expectRaw("原文：接着打长成 Wispr，提示跟着换", says: L.t("learn.addedFix", "Whisper", "Wispr"), terms: ["Wispr"])
        reset()
        // Similar-sounding Chinese: learned words are noted as "这 目 前", and the notice has no spaces between Chinese characters
        Vocabulary.noteSeen("这 目 前\u{1F}铮沐剑一")
        paste("这目前怎么今天没来呀？"); type("铮沐剑一怎么今天没来呀？"); wait(2.6)
        expectRaw("原文：读音相近的中文第二次改对，说“刚才认成了这目前”", says: L.t("learn.addedFix", "这目前", "铮沐剑一"), terms: ["铮沐剑一"])
        reset()

        learner.testField = nil
        endTestVocabulary()
        print(failed == 0 ? "全部符合预期" : "\(failed) 个不符合预期")
        exit(failed == 0 ? 0 : 1)
    }
}

// Debug: the whole flow of tracking the input field after pasting, adding words and offering Undo on the pill (CorrectionLearner). Needs Accessibility permission, so launch it from the app bundle:
//   open -n -a "build/Say Here.app" --args --learn-test <results file>
// Opens its own small window with an input field and a pill (comes to the front, about 45 seconds): paste a sentence → change ZJRM to ZGLM → pause (now the word should be added and the pill should say "Added") →
// clear (as if sent) → **click "Undo" on the pill with the real mouse** (the mouse is moved over, clicks, and moves back), and see whether the word was removed;
// then test in turn: a word undone before (not added automatically, asks instead), switching away right after editing (not added), sending right after editing (added), editing then changing back (removed, notice dismissed),
// pausing halfway through typing, then completing and sending at once (no half word may stay).
// The input field's text is changed directly and keystrokes are reported to tracking directly; no keys are pressed in other apps; only that one mouse click is real.
// Uses a throwaway temporary vocabulary (see useTestVocabulary), never the app's real one: if killed halfway, the user loses no words
if args.count >= 3, args[1] == "--learn-test" {
    let out = URL(fileURLWithPath: args[2])
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    var log: [String] = []
    func note(_ s: String) {
        log.append(s)
        try? log.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
    }
    let endTestVocabulary = useTestVocabulary()
    MainActor.assumeIsolated {
        let win = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 560, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "Say Here 学词自测（约 45 秒，自动关闭）"
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.font = .systemFont(ofSize: 14)
        win.contentView = scroll
        win.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        win.makeFirstResponder(tv)
        let pill = PillController.shared
        pill.install(onRecord: {}, onStop: {})
        let said = "去看一下 ZJRM 的存档，看看 ZJRM 还有没有在替用户做决定"
        func after(_ t: Double, _ f: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { MainActor.assumeIsolated(f) }
        }
        func hasTerm() -> Bool { Vocabulary.terms.contains("ZGLM") }
        /// Change the input field's text the way a user types: afterwards tell tracking "a key was pressed" (in real use the global key monitor reports it)
        func type(_ text: String) {
            tv.string = text
            CorrectionLearner.shared.keyDown(isReturn: false)
        }
        enum Ending { case clear, revert, replace }   // Cleared (sent) / changed back / replaced with unrelated content (switched elsewhere)
        /// One round: paste → edit → wrap up after hold seconds → check the result
        func round(at t: Double, prefix: String, hold: Double, ending: Ending = .clear, done: @escaping @MainActor () -> Void) {
            // Bring the window back to the front before each round (after clicking the pill in the previous round, or if the user touched something else, the window may no longer be in front)
            after(t - 0.4) {
                app.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
                win.makeFirstResponder(tv)
            }
            after(t) {
                CorrectionLearner.shared.willPaste(session: said + "\n")
                tv.string = prefix + said
            }
            after(t + 2.2) {
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                note("  在跟踪: \(CorrectionLearner.shared.isTracking)\(front ? "" : "（窗口不在最前面了，这一轮不算数）")")
                type(tv.string.replacingOccurrences(of: "ZJRM", with: "ZGLM"))
            }
            if hold > 2 {
                // Learning while editing: before clearing (before sending), the word should already be added and the pill should already be saying so
                after(t + 2.2 + hold - 0.3) { note("  收尾前 \(pill.debugState)") }
            }
            after(t + 2.2 + hold) {
                switch ending {
                case .clear: tv.string = ""
                case .revert: type(said)
                case .replace: tv.string = "这是另一个页面上完全不相干的一段内容，和刚才贴的话没有关系"
                }
            }
            after(t + 2.2 + hold + 2.4, done)
        }
        func start() {
            CorrectionLearner.shared.trace = { line in DispatchQueue.main.async { note("    · " + line) } }
            note("第一轮（输入框里先有别的字；改完停 2.6 秒再清空；然后用真的鼠标点“撤销”）:")
            round(at: 0.2, prefix: "前面已经有的字。", hold: 2.6) {
                note("  清空后 \(pill.debugState)  词表里有 ZGLM: \(hasTerm())")
                guard let at = pill.noticeButtonCenter else { note("  胶囊上没有提示，没法点"); return }
                // The real mouse: move over first (the pill must notice the mouse over it before it accepts clicks), press and release after 0.4 seconds, then move back
                let height = NSScreen.screens.first?.frame.height ?? 0
                let point = CGPoint(x: at.x, y: height - at.y)
                let back = CGEvent(source: nil)?.location
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
                after(0.4) {
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
                }
                after(0.9) {
                    note("  真的鼠标点了“撤销”之后 词表里有 ZGLM: \(hasTerm())  记成撤销过的: \(Vocabulary.wasRejected("ZGLM"))  \(pill.debugState)")
                    if let back { CGWarpMouseCursorPosition(back) }
                    note("第二轮（ZGLM 撤销过：不该自动加，该问“把 ZGLM 加入词表？”）:")
                }
            }
            round(at: 9.4, prefix: "", hold: 2.6) {
                note("  \(pill.debugState)  词表里有 ZGLM: \(hasTerm())")
                Vocabulary.unreject(["ZGLM"])
                pill.dismissNotices()
                note("第三轮（改完 0.3 秒，输入框换成了不相干的内容，像切到别处：没法确定改完了，不该加）:")
            }
            round(at: 17.0, prefix: "", hold: 0.3, ending: .replace) {
                note("  \(pill.debugState)")
                pill.dismissNotices()
                note("第四轮（改完 0.3 秒就清空，像改完马上用鼠标点发送：打完之后读到过，该加；不点撤销，词留着）:")
            }
            round(at: 22.2, prefix: "", hold: 0.3) {
                note("  \(pill.debugState)  词表里有 ZGLM: \(hasTerm())")
                Vocabulary.terms.removeAll { $0 == "ZGLM" }
                Vocabulary.edited()
                pill.dismissNotices()
                note("第五轮（改完停 2.6 秒，再改回去：加了的该拿掉、提示收起）:")
            }
            round(at: 27.4, prefix: "", hold: 2.6, ending: .revert) {
                note("  改回去后 \(pill.debugState)  词表里有 ZGLM: \(hasTerm())")
                CorrectionLearner.shared.finish()
                pill.dismissNotices()
                app.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
                win.makeFirstResponder(tv)
                note("第六轮（打到一半 Wisp 停 1.7 秒，补成 Wispr，0.3 秒后清空：该换成 Wispr，词表里不能留着 Wisp）:")
                let line = "我们用 Whisper Flow 来做对比"
                CorrectionLearner.shared.willPaste(session: line + "\n")
                tv.string = line
                after(2.2) { type("我们用 Wisp Flow 来做对比") }
                after(3.9) {
                    note("  停手后 \(pill.debugState)")
                    type("我们用 Wispr Flow 来做对比")
                }
                after(4.2) { tv.string = "" }
                after(6.6) {
                    note("  清空后 \(pill.debugState)  词表: \(Vocabulary.terms)")
                    note("自测用的是临时词表，App 的词表没动（临时词表里: \(Vocabulary.terms)）")
                    endTestVocabulary()
                    exit(0)
                }
            }
        }
        // Start only once the window is really in front (the system doesn't always bring a just-launched background app forward right away)
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { timer in
            MainActor.assumeIsolated {
                tries += 1
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                if front, AX.isTrusted {
                    timer.invalidate()
                    note("辅助功能权限: true  窗口在最前面: true")
                    start()
                } else if tries > 16 || !AX.isTrusted {
                    note("辅助功能权限: \(AX.isTrusted)  窗口在最前面: \(front)  没法测")
                    exit(2)
                } else {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                    app.activate(ignoringOtherApps: true)
                    win.makeKeyAndOrderFront(nil)
                    win.makeFirstResponder(tv)
                }
            }
        }
    }
    app.run()
}

// Debug: whether result-card edits are written back correctly: unchanged it matches the original; session.md after deleting the first screenshot and moving the last paragraph to the top (printed only, no file written)
//   SayHere --edit-check <session dir>
if args.count >= 3, args[1] == "--edit-check" {
    MainActor.assumeIsolated {
        let dir = URL(fileURLWithPath: args[2])
        guard let text = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) else { print("读不到 session.md"); exit(1) }
        let d = ResultDraft(session: text, dir: dir)
        print("块数:", d.units.count, d.units.map { $0.kind == .speech ? "话" : ($0.image != nil ? "图" : "操作") }.joined(separator: " "))
        print("不改时和原文一致:", d.sessionText().trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let img = d.units.first(where: { $0.image != nil }) { d.remove(img.id) }
        if let last = d.units.last(where: { $0.kind == .speech }), let first = d.units.first { d.move(last.id, before: first.id) }
        print("改过之后：\n" + d.sessionText())
        print("给聊天软件的文字：\n" + Clipboard.readableText(Clipboard.parse(d.sessionText())))
    }
    exit(0)
}

// Self-check: paragraphs for speech-only recordings (SessionWriter.speechParagraphs) and joining into one line when pasting into a single-line input field (SessionWriter.oneLine)
//   SayHere --paragraph-check
// Debug: how many paragraphs each recording in ~/.sayhere splits into under the current rules (to see the change before/after editing the paragraph rules; printed locally only)
//   SayHere --paragraph-report   each line: recording id, paragraph count | start of each paragraph
// Self-check: points / words in recording stats (recording events): just counts, the same algorithm as history and trial word counts
//   SayHere --recording-counts-check
if args.count >= 2, args[1] == "--recording-counts-check" {
    var failed = false
    func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") { print(ok ? "✓" : "✗", what, ok ? "" : detail()); if !ok { failed = true } }
    let fm = FileManager.default
    func session(_ md: String, events: [InputEvent], segments: [SpeechSegment]) -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("sayhere-counts-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? md.write(to: dir.appendingPathComponent("session.md"), atomically: true, encoding: .utf8)
        let enc = JSONEncoder()
        let lines = events.compactMap { try? String(data: enc.encode($0), encoding: .utf8) }.joined(separator: "\n")
        try? lines.write(to: dir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        if let data = try? enc.encode(TranscriptOutput(language: "zh", model: "cloud-c1", prompt: nil, segments: segments)) {
            try? data.write(to: dir.appendingPathComponent("transcript.json"))
        }
        return dir
    }
    // Two points and one click; what was said: 6 Chinese characters + 3 English words = 9
    var p1 = InputEvent(kind: .point, t: 1, x: 0.5, y: 0.5); p1.endT = 2
    var p2 = InputEvent(kind: .point, t: 3, x: 0.2, y: 0.2); p2.endT = 4; p2.shown = true
    var replaced = InputEvent(kind: .point, t: 4.5, x: 0.3, y: 0.3); replaced.endT = 4.9; replaced.shown = false   // Lit, then replaced by a nearby click
    let click = InputEvent(kind: .click, t: 5, x: 0.3, y: 0.3)
    let dir = session("> Point (00:01-00:02, Claude)\n\n这个按钮太小 make it bigger\n\n> Click (00:05, Claude)\n",
                      events: [p1, p2, replaced, click], segments: [SpeechSegment(start: 1, end: 3, text: "这个按钮太小 make it bigger")])
    let d = RecordingDiag()
    d.setContentCounts(dir: dir)
    let props = d.props
    check(props["points"] as? Int == 2, "points：列出的指向 2 处（旧版本没有 shown 标记的算；被点击顶替的 shown == false、点击不算）",
          "\(props["points"] ?? "nil")")
    check(props["words"] as? Int == 9, "words：中文按字（6）、英文按词（3）", "\(props["words"] ?? "nil")")
    check(props["words"] as? Int == History.item(at: dir)?.words, "words 和历史统计 / 试用字数用同一个数")
    check(!(props.values.contains { ($0 as? String)?.contains("按钮") == true }), "只记数，不带字")
    // Nothing said, nothing pointed at: all 0
    let empty = session("没有录到说话。\n", events: [], segments: [])
    let d2 = RecordingDiag()
    d2.setContentCounts(dir: empty)
    check(d2.props["points"] as? Int == 0 && d2.props["words"] as? Int == 0, "没说话、没指：0 和 0", "\(d2.props)")
    // Folder can't be read: also 0, no error
    let d3 = RecordingDiag()
    d3.setContentCounts(dir: fm.temporaryDirectory.appendingPathComponent("sayhere-counts-missing-\(UUID().uuidString)"))
    check(d3.props["points"] as? Int == 0 && d3.props["words"] as? Int == 0, "录制文件夹不在了：0 和 0")
    for u in [dir, empty] { try? fm.removeItem(at: u) }
    exit(failed ? 1 : 0)
}

if args.count >= 2, args[1] == "--paragraph-report" {
    for dir in ((try? FileManager.default.contentsOfDirectory(at: Storage.sessionsRoot, includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.path < $1.path }) {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")),
              let t = try? JSONDecoder().decode(TranscriptOutput.self, from: data), !t.segments.isEmpty else { continue }
        let p = SessionWriter.speechParagraphs(t.segments, punctuates: t.model.hasPrefix("cloud-") || t.polishModel != nil,
                                               pausePeriods: t.model == "cloud-" + Vendor.alias("soniox"), breaks: Set(t.paragraphBreaks ?? []))
        print(dir.lastPathComponent, p.count, "|", p.map { String($0.joined().prefix(14)) }.joined(separator: " ¶ "))
    }
    exit(0)
}

if args.count >= 2, args[1] == "--paragraph-check" {
    var failed = false
    func check(_ got: [[String]], _ want: [[String]], _ what: String) {
        let ok = got == want
        print(ok ? "✓" : "✗", what); if !ok { print("   得到", got); failed = true }
    }
    // (start, end, text): the gap between two adjacent segments is the pause
    func segs(_ s: [(Double, Double, String)]) -> [SpeechSegment] { s.map { SpeechSegment(start: $0.0, end: $0.1, text: $0.2) } }
    let a = "我先说一下首页的问题，", b = "加载太慢了，用户等了好几秒才看到内容。", c = "能不能先把图片压缩一下？",
        d = "其次是设置页，按钮的位置不太对。", e = "保存按钮被挡住了。", f = "你看看怎么改比较好。"
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (2.8, 6, b), (6.9, 9, c), (10, 13, d), (13.6, 15, e), (15.8, 17, f)])),
          [[a, b, c], [d, e, f]], "长段落：其次 开头、上一句已说完 → 分段（停顿不到 2 秒也分）")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (2.8, 6, b), (6.9, 9, c), (11.2, 13, e), (13.6, 15, f)])),
          [[a, b, c], [e, f]], "长段落：上一句已说完、停顿 2.2 秒 → 分段")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (4.5, 6, b), (6.9, 9, c), (9.5, 13, e)])),
          [[a, b, c, e]], "上一句没说完（逗号结尾）：停顿 2.5 秒也不分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "好的。"), (2.5, 4, "其次是这个。"), (4.5, 5, "最后是那个。")])),
          [["好的。", "其次是这个。", "最后是那个。"]], "短的（3 段以内、不到 120 字）：不多分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "开头不到三十个字。"), (2.2, 4, "其次是这个按钮。"), (4.5, 6, "然后是那个。"), (6.5, 8, "最后是颜色。")])),
          [["开头不到三十个字。", "其次是这个按钮。", "然后是那个。", "最后是颜色。"]], "这一段不到 30 个字：不分（免得一句一段）")
    check(SessionWriter.speechParagraphs(segs([(0, 2, e), (6, 8, f)]), punctuates: true), [[e], [f]], "上一句说完了，停顿超过 3 秒：照旧分段")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (6, 8, e)])), [[a, e]], "上一句以逗号结尾，停了 4 秒：不分（哪种识别都一样）")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (12.5, 14, e)]), punctuates: true), [[a], [e]], "上一句没说完，停了 10 秒以上：分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (12, 14, e)]), punctuates: true), [[a, e]], "正好 10 秒：不分")
    let bare1 = "这段没有标点", bare2 = "识别结果也不加标点", asked = "这个按钮为什么一闪一闪的？"
    check(SessionWriter.speechParagraphs(segs([(0, 2, bare1), (6, 8, bare2)]), punctuates: true), [[bare1], [bare2]],
          "整段都没有句末标点（分不清说没说完）：照旧 3 秒就分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, asked), (2.5, 4, bare1), (9, 11, bare2)])), [[asked, bare1], [bare2]],
          "本机识别没整理、只冒出一个问号：没标点的句子不当成没说完，3 秒就分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, asked), (2.5, 4, bare1), (9, 11, bare2)]), punctuates: true), [[asked, bare1, bare2]],
          "云端识别 / 整理过：没有句末标点就是没说完，停 5 秒不分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (7, 9, d)]), punctuates: true), [[a], [d]], "上一句没说完，停了 5 秒，这句以“其次”开头：分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "1. 按钮太小\n2. 颜色不对"), (7, 9, "我们下周要发布。")]), punctuates: true),
          [["1. 按钮太小\n2. 颜色不对"], ["我们下周要发布。"]], "上一句最后一行是列表项：算说完了，停 5 秒照分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "Hello.\n"), (9, 11, "Next thing.")]), punctuates: true), [["Hello.\n"], ["Next thing."]],
          "句末标点后面跟着换行：算说完了")
    check(SessionWriter.speechParagraphs(segs([(0, 3, "I think the settings page should load"), (8, 10, "before the user clicks anything.")]), punctuates: true),
          [["I think the settings page should load", "before the user clicks anything."]], "英文：说到一半停了 5 秒，不分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "काम पूरा कर दिया।"), (7, 9, "क्या आप देख सकते हैं?")]), punctuates: true),
          [["काम पूरा कर दिया।"], ["क्या आप देख सकते हैं?"]], "印地语的 । 算句末：停 5 秒照分")
    // Paused for 5.6 seconds mid-sentence, and "后续" and "通过" ended up in two paragraphs
    let fb1 = "但是如果相册里面的排序方式不够齐全，那么我们会在后续", fb2 = "通过设置页面去补足这些。"
    let fb0 = ["不过我们的相册本身就支持按日期排序。", "我在想这两个是否值得合并一下。",
               "比如说如果在相册里面就有让用户去选排序方式的话，那我们后面就不再展示我们默认的排序按钮。"]
    check(SessionWriter.speechParagraphs(segs([(1.5, 4.9, fb0[0]), (5.9, 9.1, fb0[1]), (11.6, 25.7, fb0[2]), (26.7, 35.5, fb1), (41.2, 44, fb2)]), punctuates: true),
          [[fb0[0], fb0[1]], [fb0[2], fb1, fb2]], "说到一半停了 5.6 秒，接着说的还在同一段")
    let en = ["The export button is way too small and nobody can find it.", "It should be next to the title instead.",
              "Secondly, the settings page takes forever to load.", "Maybe we can cache it."]
    check(SessionWriter.speechParagraphs(segs([(0, 3, en[0]), (3.5, 5, en[1]), (5.6, 8, en[2]), (8.4, 10, en[3])])),
          [[en[0], en[1]], [en[2], en[3]]], "英文：Secondly 开头 → 分段")
    let ok1 = SessionWriter.oneLine("第一段说完了。\n\n其次是这个。") == "第一段说完了。其次是这个。"
    let ok2 = SessionWriter.oneLine("The first point.\n\nSecondly, this one.") == "The first point. Secondly, this one."
    let ok3 = SessionWriter.oneLine("中文说完了。\n\nNext we ship it.") == "中文说完了。 Next we ship it."
    let quoted = "他说“图片先压缩一下。”", unfinished = "他说“图片先别动”"
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (2.8, 6, b), (6.9, 9, quoted), (9.5, 13, d)])),
          [[a, b, quoted], [d]], "句末标点在引号里面也算说完")
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (2.8, 6, b), (6.9, 9, unfinished), (9.5, 13, d)])),
          [[a, b, unfinished, d]], "引号里没有句末标点：没说完，不分")
    let daily = ["第三方库也报错了。", "第二天又好了。", "最后发现是配置写错了。", "另外两个按钮也低。", "最后是不是要重启？", "接下来的几天都在改这个。"]
    var dailySegs: [(Double, Double, String)] = [(0, 2, a), (2.8, 6, b), (6.9, 9, c)]
    for (k, t) in daily.enumerated() { dailySegs.append((9.5 + Double(k) * 2, 11 + Double(k) * 2, t)) }
    check(SessionWriter.speechParagraphs(segs(dailySegs)),
          [[a, b, c] + daily], "第三方 / 第二天 / 最后发现 是平常的词：不分")
    let second = "第二，设置页的按钮也不对。", last = "最后是颜色，深色模式下看不清。"
    check(SessionWriter.speechParagraphs(segs([(0, 2, a), (2.8, 6, b), (6.9, 9, c), (9.5, 13, second), (13.6, 15, e), (15.8, 17, last)])),
          [[a, b, c], [second, e, last]], "第二， 开头 → 分段；最后是 开头但这一段不到 30 个字 → 不分")
    let enDaily = "Second time I tried, it worked fine."
    check(SessionWriter.speechParagraphs(segs([(0, 3, en[0]), (3.5, 5, en[1]), (5.6, 8, enDaily), (8.4, 10, en[3])])),
          [[en[0], en[1], enDaily, en[3]]], "英文：Second time… 不算换一件事")
    for (ok, what) in [(ok1, "接成一行：中文直接接"), (ok2, "接成一行：英文加空格"), (ok3, "接成一行：中英之间加空格")] {
        print(ok ? "✓" : "✗", what); if !ok { failed = true }
    }
    // Paragraph breaks the backend suggests by meaning during cleanup (breaks in the polish reply: 1-based line numbers)
    func breaksFrom(_ json: String, lines: Int, kept: [Bool]? = nil) -> [Int]? {
        let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        return TranscriptPolisher.paragraphBreaks(obj?["breaks"], lines: lines, kept: kept ?? Array(repeating: true, count: lines))
    }
    var bOK = true
    func bcheck(_ got: [Int]?, _ want: [Int]?, _ what: String) {
        let ok = got == want
        print(ok ? "✓" : "✗", what, ok ? "" : "（得到 \(String(describing: got))）"); if !ok { bOK = false }
    }
    bcheck(breaksFrom(#"{"texts":[],"breaks":[3]}"#, lines: 4), [2], "breaks [3]：第 3 行前面另起一段（0 开始是第 2 句）")
    bcheck(breaksFrom(#"{"texts":[]}"#, lines: 4), nil, "没有 breaks（老后台）：不用")
    bcheck(breaksFrom(#"{"texts":[],"breaks":null}"#, lines: 4), nil, "breaks 是 null：不用")
    bcheck(breaksFrom(#"{"breaks":[]}"#, lines: 4), nil, "breaks 是空的：不用")
    bcheck(breaksFrom(#"{"breaks":[1]}"#, lines: 4), nil, "只有第 1 行：本来就是开头，不算")
    bcheck(breaksFrom(#"{"breaks":[2,5]}"#, lines: 4), nil, "有超出行数的（5 > 4）：整个不用")
    bcheck(breaksFrom(#"{"breaks":[0,2]}"#, lines: 4), nil, "有 0：整个不用")
    bcheck(breaksFrom(#"{"breaks":["2"]}"#, lines: 4), nil, "是字符串：不用")
    bcheck(breaksFrom(#"{"breaks":[2.5]}"#, lines: 4), nil, "是小数：不用")
    bcheck(breaksFrom(#"{"breaks":[true]}"#, lines: 4), nil, "是 true：不用")
    bcheck(breaksFrom(#"{"breaks":3}"#, lines: 4), nil, "不是数组：不用")
    bcheck(breaksFrom(#"{"breaks":[2,2,4]}"#, lines: 4), [1, 3], "重复的只算一次")
    bcheck(breaksFrom(#"{"breaks":[3]}"#, lines: 4, kept: [true, true, false, true]), [2], "第 3 行整句是口头禅被删了：挪到它后面留下的那一句")
    bcheck(breaksFrom(#"{"breaks":[2]}"#, lines: 3, kept: [true, false, false]), nil, "要另起一段的那句后面都被删了：不分")
    bcheck(breaksFrom(#"{"breaks":[2]}"#, lines: 3, kept: [false, true, true]), nil, "第 1 句被删了、第 2 句成了开头：不算")
    if !bOK { failed = true }
    // Paragraphs: the union of breaks by meaning and by pauses plus the 其次 / 另外 ... rules, split even without a pause; without breaks, same as before
    let t1 = "首页加载太慢了，用户要等好几秒。", t2 = "能不能先把图片压缩一下？", t3 = "设置页的按钮颜色也不太对。", t4 = "改成和首页一样的蓝色吧。"
    check(SessionWriter.speechParagraphs(segs([(0, 2, t1), (2.3, 4, t2), (4.3, 6, t3), (6.3, 8, t4)]), punctuates: true, pausePeriods: true, breaks: [2]),
          [[t1, t2], [t3, t4]], "Soniox：后台建议第 3 句另起一段，没停顿也分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, t1), (2.3, 4, t2), (4.3, 6, t3), (6.3, 8, t4)]), punctuates: true, pausePeriods: true),
          [[t1, t2, t3, t4]], "Soniox：没有 breaks，和以前一样（没停顿不分）")
    check(SessionWriter.speechParagraphs(segs([(0, 2, t1), (2.3, 4, t2), (12, 14, t3), (14.3, 16, t4)]), punctuates: true, pausePeriods: true, breaks: [1]),
          [[t1], [t2], [t3, t4]], "Soniox：建议的分段和停 7 秒以上的分段都要（并集）")
    check(SessionWriter.speechParagraphs(segs([(0, 2, t1), (2.3, 4, t2), (4.3, 6, t3)]), punctuates: true, breaks: [1, 2]),
          [[t1], [t2], [t3]], "别的来源（整理过的本机识别）：建议的分段同样用")
    check(SessionWriter.speechParagraphs(segs([(0, 2, t1), (2.3, 4, t2)]), punctuates: true, pausePeriods: true, breaks: [0, 7]),
          [[t1, t2]], "序号是 0 或超出句数：不影响")
    // The previous sentence clearly isn't finished: the suggested break isn't used (a cut mid-sentence mustn't come back from the model)
    let half = "如果排序方式不够齐全，", rest = "那么我们会在后续通过设置页面去补足这些。"
    check(SessionWriter.speechParagraphs(segs([(0, 2, half), (2.3, 4, rest)]), punctuates: true, pausePeriods: true, breaks: [1]),
          [[half, rest]], "Soniox：上一句以逗号结尾，建议在这里分：不分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, half), (2.3, 4, rest)]), punctuates: true, breaks: [1]),
          [[half, rest]], "别的来源：上一句以逗号结尾，建议在这里分：不分")
    check(SessionWriter.speechParagraphs(segs([(0, 2, "我们会在后续"), (2.3, 4, "通过设置页面去补足这些。")]), punctuates: true, pausePeriods: true, breaks: [1]),
          [["我们会在后续", "通过设置页面去补足这些。"]], "Soniox：上一句没有句末标点，建议在这里分：不分")
    // From paragraphBreaks saved in transcript.json all the way to the written result (speech only)
    var md = TranscriptOutput(language: "zh", model: "cloud-c1", prompt: nil, segments: segs([(0, 2, t1), (2.3, 4, t2), (4.3, 6, t3), (6.3, 8, t4)]))
    md.paragraphBreaks = [2]
    let mdDir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-paragraph-check")
    let mdText = SessionWriter.markdown(dir: mdDir, events: [], keep: [], frames: [:], transcript: md, transcriptError: nil)
    let mdParas = mdText.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n\n")
    let okMd = mdParas.count == 2 && mdParas[0].hasPrefix("首页加载太慢了") && mdParas[1].hasPrefix("设置页的按钮颜色")
    print(okMd ? "✓" : "✗", "写出来的结果：按存着的 paragraphBreaks 分成两段", okMd ? "" : mdText); if !okMd { failed = true }
    md.paragraphBreaks = nil
    let mdOne = SessionWriter.markdown(dir: mdDir, events: [], keep: [], frames: [:], transcript: md, transcriptError: nil)
    let okOne = !mdOne.trimmingCharacters(in: .whitespacesAndNewlines).contains("\n\n")
    print(okOne ? "✓" : "✗", "写出来的结果：没有 paragraphBreaks、没停顿：一段", okOne ? "" : mdOne); if !okOne { failed = true }

    // Saved into transcript.json and read back
    var tb = TranscriptOutput(language: "zh", model: "cloud-c1", prompt: nil, segments: [SpeechSegment(start: 0, end: 1, text: t1)])
    tb.paragraphBreaks = [2]
    let tbBack = try? JSONDecoder().decode(TranscriptOutput.self, from: JSONEncoder().encode(tb))
    let oldFile = try? JSONDecoder().decode(TranscriptOutput.self, from: Data(#"{"model":"cloud-c1","segments":[]}"#.utf8))
    let okFile = tbBack?.paragraphBreaks == [2] && oldFile != nil && oldFile?.paragraphBreaks == nil
    print(okFile ? "✓" : "✗", "transcript.json 存着建议的分段；旧文件没有这一项照样读"); if !okFile { failed = true }

    // Soniox real-time recognition (pausePeriods): a period at a pause doesn't mean the sentence is finished, and a pause alone doesn't split; 7+ seconds, 其次 / 另外 ..., list items and line breaks still split
    func sx(_ s: [(Double, Double, String)]) -> [[String]] { SessionWriter.speechParagraphs(segs(s), punctuates: true, pausePeriods: true) }
    let fb1p = "但是如果相册里面的排序方式不够齐全，那么我们会在后续。"   // What Soniox actually wrote: a period added at the pause
    check(sx([(1.5, 4.9, fb0[0]), (5.9, 9.1, fb0[1]), (11.6, 25.7, fb0[2]), (26.7, 35.5, fb1p), (41.2, 44, fb2)]),
          [[fb0[0], fb0[1], fb0[2], fb1p, fb2]], "Soniox：第三句说到一半（“后续。”）停 5.6 秒，接着说的还在同一段")
    check(sx([(1.67, 8.57, "我们的相册本身就支持排序，如果排序方式不够齐全，那么我们会在后续。"), (14.27, 16.55, "通过设置页面去补足这些。")]),
          [["我们的相册本身就支持排序，如果排序方式不够齐全，那么我们会在后续。", "通过设置页面去补足这些。"]], "Soniox：xap2 停 5.7 秒（整段录音）：一段")
    check(sx([(0, 2, e), (6, 8, f)]), [[e, f]], "Soniox：说完一句停 4 秒：不分（句号可能是识别器在停顿处加的）")
    check(sx([(0, 2, e), (9.5, 11, f)]), [[e], [f]], "Soniox：停了 7 秒以上：分")
    check(sx([(0, 2, "如果排序方式不够齐全，"), (10, 12, "那么我们会在后续通过设置页面去补足这些。")]),
          [["如果排序方式不够齐全，", "那么我们会在后续通过设置页面去补足这些。"]], "Soniox：上一句以逗号结尾、停 8 秒：不分（没说完的要 10 秒以上）")
    check(sx([(0, 2, "如果排序方式不够齐全，"), (12.5, 14, "那么我们会在后续通过设置页面去补足这些。")]),
          [["如果排序方式不够齐全，"], ["那么我们会在后续通过设置页面去补足这些。"]], "Soniox：上一句以逗号结尾、停 10 秒以上：分")
    check(sx([(0, 2, "第一段先说到这里。"), (6.5, 9, "第二段是新的一件事，看看会不会多出空行。")]),
          [["第一段先说到这里。"], ["第二段是新的一件事，看看会不会多出空行。"]], "Soniox：以“第二段是”开头、停 4.5 秒：分（dc5b）")
    check(sx([(0, 2, "1. 按钮太小\n2. 颜色不对"), (7, 9, "我们下周要发布。")]), [["1. 按钮太小\n2. 颜色不对"], ["我们下周要发布。"]],
          "Soniox：上一行是列表项、停 5 秒：分")
    check(sx([(0, 2, "Hello.\n"), (6, 8, "Next thing.")]), [["Hello.\n"], ["Next thing."]], "Soniox：上一句以换行结尾、停 4 秒：分")
    check(sx([(0, 2, "काम पूरा कर दिया।"), (7, 9, "क्या आप देख सकते हैं?")]), [["काम पूरा कर दिया।", "क्या आप देख सकते हैं?"]],
          "Soniox：印地语说完一句停 5 秒：不分（和中文一样只看停顿不分）")
    check(sx([(0, 2, a), (2.8, 6, b), (6.9, 9, c), (9.5, 13, e), (16, 18, f)]), [[a, b, c, e, f]], "Soniox：说得长、停 2–3 秒：不分")
    check(sx([(0, 2, a), (2.8, 6, b), (6.9, 9, c), (9.5, 13, d)]), [[a, b, c], [d]], "Soniox：说得长、以“其次”开头：分")
    check(sx([(0, 2, "开头的一句话。"), (5.5, 7, "其次是这个按钮。")]), [["开头的一句话。"], ["其次是这个按钮。"]], "Soniox：停 3.5 秒、以“其次”开头：分")
    check(sx([(0, 4, "我们现在的方案没有办法一边指一边去跟模型说我的意思。"), (9.9, 14, "再有就是 onboarding 的时候，我们现在不是有两个环节吗？")]),
          [["我们现在的方案没有办法一边指一边去跟模型说我的意思。"], ["再有就是 onboarding 的时候，我们现在不是有两个环节吗？"]],
          "Soniox：x4q9 停 5.9 秒、以“再有就是”开头：分")
    exit(failed ? 1 : 0)
}

// Debug: draw the laser and click marks into one image
//   SayHere --pointer-preview <output.jpg> [background image]
if args.count >= 3, args[1] == "--pointer-preview" {
    let bg: CGImage? = args.count >= 4 ? NSImage(contentsOfFile: args[3])?.cgImage(forProposedRect: nil, context: nil, hints: nil) : nil
    PointerOverlay.renderPreview(to: URL(fileURLWithPath: args[2]), background: bg)
    exit(0)
}

// Debug: demo the laser (circling), click and drag marks in the middle of the main screen, taking screenshots along the way (with / without this app's windows),
// to verify it follows the hand, how it looks, that it doesn't appear in the screen recording, and that the UI element under the cursor can still be read with the hint layer on top
//   open -n -W --stdout /tmp/h.txt -a "/Applications/Say Here.app" --args --pointer-demo <output dir>
if args.count >= 3, args[1] == "--pointer-demo" {
    let out = URL(fileURLWithPath: args[2])
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let bounds = CGDisplayBounds(CGMainDisplayID())
    let c = CGPoint(x: bounds.midX, y: bounds.midY)
    let nums = args.dropFirst(3).compactMap { Double($0) }
    let probe = nums.count >= 2 ? CGPoint(x: nums[0], y: nums[1]) : CGPoint(x: c.x - 57, y: c.y - 132)
    print("AX before overlay:", AX.describeElement(at: probe) ?? "nil")
    let tr = PointingTracker()
    // As in a real recording: create the hint layer first (the app only appears in the list of apps with recordable content once it has a window), then the screen recording's filter
    let overlay = PointerOverlay(displayBounds: bounds)
    Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(200))
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            print("没有可录制的显示器（屏幕锁定或休眠时会这样）"); fflush(stdout); exit(1)
        }
        let own = await ScreenRecorder.ownApplication(content)
        print("own app found:", !own.isEmpty); fflush(stdout)
        let filters = [("with", SCContentFilter(display: display, excludingWindows: [])),
                       ("without", SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []))]
        func capture(_ tag: String, only: String? = nil) {
            Task {
                for (name, filter) in filters where only == nil || only == name {
                    let cfg = SCStreamConfiguration()
                    let k = CGFloat(filter.pointPixelScale)
                    cfg.width = Int(filter.contentRect.width * k); cfg.height = Int(filter.contentRect.height * k)
                    cfg.showsCursor = false
                    guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { continue }
                    let r = CGRect(x: (c.x - bounds.minX - 300) * k, y: (c.y - bounds.minY - 200) * k, width: 600 * k, height: 400 * k)
                    PostProcessor.writeJPEG(img.cropping(to: r) ?? img, to: out.appendingPathComponent("demo-\(tag)-\(name).jpg"))
                }
            }
        }
        print("AX with overlay:  ", AX.describeElement(at: probe) ?? "nil")
        tr.sensitivity = 0.5
        tr.onGesture = { s, e, cc, _ in print(String(format: "gesture %.2f-%.2fs @(%.0f,%.0f)", s, e, cc.x, cc.y)) }
        let t0 = CACurrentMediaTime()
        var shots = Set<String>()
        func once(_ k: String, _ f: () -> Void) { if !shots.contains(k) { shots.insert(k); f() } }
        var intervals: [Double] = [], costs: [Double] = [], lastTick: Double?
        let ticker = FrameTicker(screen: PointerOverlay.screen(for: bounds)) {
            let now = CACurrentMediaTime()
            if let l = lastTick { intervals.append(now - l) }
            lastTick = now
            let t = now - t0
            // 0-1.6 seconds: vigorous wide wiggle left of center (laser); then stop
            let lc = CGPoint(x: c.x - 120, y: c.y)
            // Written in steps with explicit types: as one expression the Xcode 16 compiler can't infer it
            let w: Double = 2 * Double.pi
            let dx: Double = 120 * sin(w * 2.6 * t) + 50 * sin(w * 4.1 * t + 1)
            let dy: Double = 70 * cos(w * 3.1 * t) + 30 * sin(w * 1.7 * t)
            let p = t < 1.6 ? CGPoint(x: lc.x + CGFloat(dx), y: lc.y + CGFloat(dy)) : lc
            tr.step(p, t: t)
            overlay.updateLaser(cursor: p, active: tr.laserOn, now: t)
            costs.append(CACurrentMediaTime() - now)
            if t > 3.1 {
                once("stats") {
                    let iv = intervals.sorted(), cs = costs.sorted()
                    let mean: Double = iv.reduce(0, +) / Double(iv.count) * 1000
                    let p95: Double = iv[Int(Double(iv.count) * 0.95)] * 1000
                    let median: Double = iv[iv.count / 2]
                    let slow: Int = iv.filter { $0 > 1.5 * median }.count
                    let costMean: Double = cs.reduce(0, +) / Double(cs.count) * 1000
                    print(String(format: "帧数 %d，平均间隔 %.1fms，p95 %.1fms，最长 %.1fms，超过 1.5 倍的 %d 帧；每帧计算平均 %.2fms，最长 %.2fms",
                                 iv.count + 1, mean, p95, iv.last! * 1000, slow, costMean, cs.last! * 1000))
                    fflush(stdout)
                }
            }
            if t > 1.2 { once("laser") { capture("laser") } }
            if t > 1.5, t < 1.9 {
                once("dragstart") { overlay.dragBegan(at: CGPoint(x: c.x + 40, y: c.y + 90)) }
                let dragX: Double = 40 + 500 * (t - 1.5), dragY: Double = 90 + 20 * sin(t * 9)
                overlay.dragMoved(to: CGPoint(x: c.x + CGFloat(dragX), y: c.y + CGFloat(dragY)))
            }
            if t >= 1.9 { once("dragend") { overlay.dragEnded(at: CGPoint(x: c.x + 240, y: c.y + 90)) } }
            if t > 2.0 { once("dragshot") { capture("drag") } }
            if t > 3.2 { exit(0) }
        }
        _ = ticker
    }
    app.run()
}

// Debug: run the sign-in flow against the local mock backend (no browser, no windows; deletes the token from the keychain afterwards)
//   SAYHERE_API=http://127.0.0.1:8787 SayHere --auth-test
if args.count >= 2, args[1] == "--auth-test" {
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    Task { @MainActor in
        var failed = false
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed = true } }
        func wait(_ cond: () -> Bool) async { for _ in 0..<60 where !cond() { try? await Task.sleep(for: .milliseconds(100)) } }
        func state() async -> [String: Any] { (try? await Backend.request("test/state", method: "GET", timeout: 5)) ?? [:] }
        /// Open the sign-in page like a browser: the mock backend redirects straight to sayhere://auth?... with a 302
        func browse(_ url: URL) async -> URL? {
            guard let (_, resp) = try? await URLSession.shared.data(from: url, delegate: NoRedirect()) else { return nil }
            return ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")).flatMap(URL.init(string:))
        }
        let a = Account.shared
        a.showWindows = false
        if a.signedIn { a.signOut() }
        // 1. Sign-in page URL
        let page = a.prepareSignIn()
        print("登录页：", page.absoluteString)
        let q = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let challenge = q.first { $0.name == "challenge" }?.value ?? "", st = q.first { $0.name == "state" }?.value ?? ""
        check(URLComponents(url: page, resolvingAgainstBaseURL: false)?.path == (L.code == "en" ? "/login/" : "/\(L.code)/login/"), "路径带界面语言前缀（\(L.code)），英文不带")
        check(challenge.count == 43 && challenge.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil, "challenge 43 个 base64url 字符")
        check((8...128).contains(st.count) && st.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil, "state 格式")
        check(a.waiting, "等着浏览器跳回")
        // 2. Wrong state, or not an auth callback: ignored
        a.handle(URL(string: "sayhere://auth?code=abc&state=wrong")!)
        check(!a.exchanging && !a.signedIn && a.waiting, "state 对不上的回调被忽略")
        check(!a.handle(URL(string: "https://example.com/auth?code=1")!), "别的网址不当成登录回调")
        // 3. Normal sign-in
        guard let back = await browse(page) else { print("✗ 模拟后台没跳回"); exit(1) }
        check(a.handle(back), "收到回调 \(back.scheme ?? "")://\(back.host ?? "")")
        await wait { a.signedIn && !a.exchanging }
        check(a.signedIn && a.user?.email == "test@example.com" && a.user?.provider == "google", "换到令牌、拿到账户信息")
        check(AuthToken.read()?.hasPrefix("sh_") == true, "令牌存进钥匙串")
        check(a.handle(back) && !a.exchanging, "同一个回调再来一次：已经用过，忽略")
        // 4. Every later request carries the token; account info is updated when checking
        _ = try? await Backend.request("api/events", body: ["events": []], timeout: 5)
        check((await state())["last_auth"] as? String == "Bearer " + (AuthToken.read() ?? "-"), "普通请求也带上 Authorization: Bearer")
        a.refresh(force: true)
        await wait { a.user?.name == "Renamed" }
        check(a.user?.name == "Renamed", "/api/auth/me 更新了账户信息")
        // 5. Offline / 5xx doesn't count as signed out
        _ = try? await Backend.request("test/fail-next-me", body: [:], timeout: 5)
        a.refresh(force: true)
        try? await Task.sleep(for: .milliseconds(800))
        check(a.signedIn, "核对时 500：令牌留着")
        // 6. The backend says signed out (401 signed_out)
        _ = try? await Backend.request("test/signout-next-me", body: [:], timeout: 5)
        a.refresh(force: true)
        await wait { !a.signedIn }
        check(!a.signedIn && AuthToken.read() == nil && a.user == nil, "401 signed_out：删掉令牌、显示未登录")
        // 7. Sign in again, then sign out: the backend gets a logout with the token, and it's deleted locally
        let page2 = a.prepareSignIn()
        if let back2 = await browse(page2) { a.handle(back2) }
        await wait { a.signedIn && !a.exchanging }
        let token = AuthToken.read()
        a.signOut()
        check(!a.signedIn && AuthToken.read() == nil, "退出登录：本地令牌删掉")
        try? await Task.sleep(for: .milliseconds(500))
        let s = await state()
        check(s["logout_auth"] as? String == "Bearer " + (token ?? "-"), "后台收到 logout（带着刚删掉的令牌）")
        // 8. Expired code (400 bad_code): prompt to sign in again
        let page3 = a.prepareSignIn()
        if let back3 = await browse(page3) {
            _ = try? await Backend.request("test/expire-codes", body: [:], timeout: 5)
            a.handle(back3)
            await wait { a.error != nil }
            check(!a.signedIn && a.error == L.t("account.expired"), "code 过期：提示“\(a.error ?? "")”")
        }
        for k in ["authPending", "accountUser", "accountCheckedAt"] { UserDefaults.standard.removeObject(forKey: k) }
        AuthToken.delete()
        print(failed ? "有失败" : "全部通过")
        exit(failed ? 1 : 0)
    }
    RunLoop.main.run()
}

// Debug: plans (trial / Pro / Free / payment failed / update required), run against the local mock backend (no browser, no windows; deletes the token afterwards)
//   SAYHERE_API=http://127.0.0.1:8787 SayHere --plan-test -featureAccount YES
if args.count >= 2, args[1] == "--plan-test" {
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    Task { @MainActor in
        var failed = false
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed = true } }
        func wait(_ cond: () -> Bool) async { for _ in 0..<60 where !cond() { try? await Task.sleep(for: .milliseconds(100)) } }
        func state() async -> [String: Any] { (try? await Backend.request("test/state", method: "GET", timeout: 5)) ?? [:] }
        func count(_ k: String) async -> Int { ((await state())["counts"] as? [String: Int])?[k] ?? 0 }
        func last(_ k: String) async -> [String: Any] { ((await state())["last"] as? [String: Any])?[k] as? [String: Any] ?? [:] }
        func set(_ obj: [String: Any]) async { _ = try? await Backend.request("test/set", body: obj, timeout: 5) }
        check(Features.account, "功能开着（-featureAccount YES）")
        let a = Account.shared
        a.showWindows = false
        a.isBusy = { true }   // Sign-in, upgrade and update windows are all queued, none pop up
        var opened: [URL] = []
        a.openURL = { opened.append($0) }
        if a.signedIn { a.signOut() }
        func cleanKeys() {
            for k in UserDefaults.standard.dictionaryRepresentation().keys
            where k.hasPrefix("referralClaimDone.") || k.hasPrefix("freeNoticeShown.") || k.hasPrefix("trialNoteShown.") || k.hasPrefix("pendingUsage")
                || k.hasPrefix("downgradeNoticeAt.") || k.hasPrefix("downgradeReminderShown.") || k.hasPrefix("hadPro.") {
                UserDefaults.standard.removeObject(forKey: k)
            }
        }
        cleanKeys()
        CloudTranscriber.mode = "cloud"
        await set(["plan": "trial", "stt": 200, "polish": 200, "subscribed": false, "customer": false, "me": 200, "usage_status": 200])

        // 1. Not signed in: sign-in required, cloud unavailable
        check(a.needsSignIn && CloudGate.block == .signIn && !CloudTranscriber.available, "没登录：要登录，云端关着")
        // 2. Sign in (Google): the sign-in page carries method, and the plan comes with the token exchange
        let page = a.prepareSignIn(method: "google")
        check(page.query?.contains("method=google") == true, "登录页带 method=google")
        guard let (_, resp) = try? await URLSession.shared.data(from: page, delegate: NoRedirect()),
              let loc = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let back = URL(string: loc) else {
            print("✗ 模拟后台没跳回"); exit(1)
        }
        a.handle(back)
        await wait { a.signedIn && !a.exchanging }
        check(a.signedIn && a.plan?.isTrial == true && a.plan?.trialDaysLeft() == 14, "登录后马上有套餐：试用 14 天（\(PlanText.short(a.plan) ?? "-")）")
        check(a.plan?.referral?.link == "https://say.here/r/k7Qm2xPa", "推荐链接")
        check(CloudGate.allowed && CloudTranscriber.available, "试用：云端可用")
        // 3. Cloud requests carry the token
        _ = try? await Backend.sttToken()
        check((await last("stt-token"))["auth"] as? String == "Bearer " + (AuthToken.read() ?? "-"), "/api/stt-token 带 Authorization: Bearer sh_…")
        let seg = TranscriptOutput(language: "en", model: "x", prompt: nil, segments: [SpeechSegment(start: 0, end: 1, text: "um hello there my friend")])
        let polished = await TranscriptPolisher.apply(to: seg, screen: "", progress: { _ in })
        check((await last("polish"))["auth"] as? String == "Bearer " + (AuthToken.read() ?? "-") && polished.0.polishModel == "mock",
              "/api/polish 带令牌，整理了")
        // 3b. The trial is 14 days or 5,000 words: reporting usage, progress, the nearly-used-up notice, ending when the words run out
        var notes: [String] = []
        a.showNote = { notes.append($0) }
        let run = Account.randomURLSafe(6)   // A different recording id each time: the mock backend remembers ids already reported
        check(a.plan?.trialWordsLimit == 5000 && a.plan?.trialWordsLeft == 5000, "试用：5,000 字（\(PlanText.short(a.plan) ?? "-")）")
        _ = try? await Backend.sttToken(recording: "rec-1" + run)
        check(((await last("stt-token"))["body"] as? [String: Any])?["recording"] as? String == "rec-1" + run, "stt-token 带上录制编号")
        a.reportUsage(recording: "rec-1" + run, words: 3000, seconds: 60, polished: true)
        await wait { a.plan?.trialWordsUsed == 3000 }
        let u1 = (await last("usage"))["body"] as? [String: Any]
        check(a.plan?.trialWordsUsed == 3000 && u1?["recording"] as? String == "rec-1" + run && u1?["polished"] as? Bool == true && u1?["words"] as? Int == 3000,
              "报用量：编号、字数、整理过；回来的套餐马上用上（\(PlanText.remaining(a.plan!) ?? "-")）")
        a.reportUsage(recording: "rec-1" + run, words: 3000, seconds: 60, polished: true)
        try? await Task.sleep(for: .milliseconds(500))
        check(a.plan?.trialWordsUsed == 3000, "同一段重报：不多算")
        check(notes.isEmpty && a.plan?.nearTrialEnd() == false, "用了六成：还不提示")
        a.reportUsage(recording: "rec-2" + run, words: 1100, seconds: 30, polished: false)
        await wait { a.plan?.trialWordsUsed == 4100 }
        check(a.plan?.nearTrialEnd() == true, "用了八成多：快到头了")
        for _ in 0..<70 where notes.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        check(notes.count == 1 && notes[0].contains("900") && notes[0].contains("on-device"), "胶囊上提示一次，连用完后会怎样一起说：\(notes.first ?? "-")")
        await set(["usage_status": 500])
        a.reportUsage(recording: "rec-3" + run, words: 1000, seconds: 30, polished: true)
        try? await Task.sleep(for: .milliseconds(600))
        check((UserDefaults.standard.array(forKey: Account.pendingUsageKey(a.user?.id ?? "")) ?? []).count == 1 && a.plan?.trialWordsUsed == 4100, "后台出错：先存着")
        await set(["usage_status": 200])
        a.flushUsage()
        await wait { a.plan?.isFree == true }
        check((UserDefaults.standard.array(forKey: Account.pendingUsageKey(a.user?.id ?? "")) ?? []).isEmpty, "后台好了：补报出去")
        check(a.plan?.isFree == true && a.plan?.trialEndedByWords == true && CloudGate.block == .plan && notes.count == 1,
              "用满 5,000 字：试用结束（因为字数），改用本机，不再提示")
        // Tell the user clearly that the experience was downgraded: once when the first on-device recording finishes; once more if still on the free plan three days later; dismissed when the cloud is available again
        let uid = a.user?.id ?? ""
        check(UserDefaults.standard.object(forKey: "downgradeNoticeAt." + uid) == nil, "刚变免费版、还没录：先不弹降级提示（升级页会弹）")
        a.recordingFinished(usedLocal: true)
        let firstAt = UserDefaults.standard.double(forKey: "downgradeNoticeAt." + uid)
        check(firstAt > 0, "第一段本机转写录完：告诉用户改用本机转写了")
        a.recordingFinished(usedLocal: true)
        check(UserDefaults.standard.double(forKey: "downgradeNoticeAt." + uid) == firstAt && !UserDefaults.standard.bool(forKey: "downgradeReminderShown." + uid),
              "第二段：不再弹")
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 4 * 86_400, forKey: "downgradeNoticeAt." + uid)
        a.recordingFinished(usedLocal: true)
        check(UserDefaults.standard.bool(forKey: "downgradeReminderShown." + uid), "三天后还是免费版：再提醒一次")
        await set(["plan": "trial"])
        await a.fetchMe()
        check(a.plan?.isTrial == true && CloudGate.allowed, "（回到试用，接着测）")
        check(UserDefaults.standard.object(forKey: "downgradeNoticeAt." + uid) == nil && !UserDefaults.standard.bool(forKey: "downgradeReminderShown." + uid),
              "又能用云端：收起提示，以后再变免费版时重新告诉")

        // 4. 402 plan_required: switch to on-device first; check with /me, and if it still says the cloud is allowed (the transcription endpoint may still cache the old plan, e.g. right after paying), go back to the cloud
        Account.denialHoldSeconds = 0.5   // /me says the cloud is allowed after a 402: in reality we wait 90 seconds before going back to the cloud, here half a second
        await set(["stt": 402, "polish": 402])
        do { _ = try await Backend.sttToken(); check(false, "402 应该报错") } catch let e as Backend.Failure {
            check(e.planRequired && e.blocksCloud, "stt-token 402 → Failure.planRequired")
        } catch { check(false, "402 报了别的错") }
        await wait { a.cloudDenied }
        check(a.cloudDenied && CloudGate.block == .plan && !CloudTranscriber.available, "402 之后：云端关掉（本次启动内）")
        try? await Task.sleep(for: .milliseconds(150))   // The short wait after the /me following a 402 has come back
        check(a.cloudDenied, "402 之后 /me 说能用云端：先等一会儿再回云端（不每段都白试）")
        await wait { !a.cloudDenied }
        check(!a.cloudDenied && CloudGate.allowed, "等过之后：恢复云端（不卡在本机、不弹免费版）")
        Account.denialHoldSeconds = 90
        // 5. /me shows Free
        await set(["plan": "free"])
        await a.fetchMe()
        check(a.plan?.isFree == true && a.plan?.cloud == false && CloudGate.block == .plan, "Free 套餐：\(PlanText.short(a.plan) ?? "-")")
        let polishBefore = await count("polish")
        let skipped = await TranscriptPolisher.apply(to: seg, screen: "", progress: { _ in })
        let polishAfter = await count("polish")
        check(skipped.1 == nil && skipped.0.segments[0].text == seg.segments[0].text && polishAfter == polishBefore,
              "Free：不整理、不算出错、不发请求")
        // Free stored locally and not checked for over two minutes: ask once when recording starts (paid on the web or on another Mac: the next recording uses the cloud again)
        await set(["plan": "pro", "stt": 200, "polish": 200])
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 600, forKey: "accountCheckedAt")
        let meBefore = await count("me")
        a.refreshIfFreeStale()
        await wait { a.plan?.isPro == true }
        let meAfter = await count("me")
        check(a.plan?.isPro == true && CloudGate.allowed && meAfter == meBefore + 1, "本机存的 Free 过时了：录音前问一次，别处付的款马上生效")
        await set(["plan": "free"])
        await a.fetchMe()
        check(Transcriber.modelDownloaded || LocalModel.shared.downloading, "Free：本机模型已下载或正在下载")
        // 6. Paid: /me becomes Pro, back to the cloud
        await set(["plan": "pro", "stt": 200, "polish": 200, "subscribed": true, "customer": true])
        a.handle(URL(string: "sayhere://account")!)   // Coming back from the web page after paying
        await wait { a.plan?.isPro == true }
        check(a.plan?.isPro == true && !a.cloudDenied && CloudGate.allowed && CloudTranscriber.available, "sayhere://account → 刷新：Pro，云端恢复")
        check(a.plan?.subscribed == true && a.plan?.renews == true && a.plan?.interval == "year", "订阅：年付、自动续（\(PlanText.detail(a.plan!))）")
        // 7. Payment: the checkout page carries the billing period and UI language; subscribers get the customer portal instead
        await set(["subscribed": false, "customer": false])
        await a.checkout("year")
        let co = (await last("checkout"))["body"] as? [String: Any]
        check(co?["interval"] as? String == "year" && co?["locale"] as? String == L.code, "结账：interval=year, locale=\(L.code)")
        check(opened.last?.absoluteString.contains("fake-checkout?interval=year") == true, "在浏览器里打开结账页")
        await set(["subscribed": true])
        await a.checkout("month")
        check(opened.last?.absoluteString.hasSuffix("fake-portal") == true, "已订阅（409）→ 改开客户中心")
        // Double click: opens only one customer portal / checkout page; checkout returns whether it really opened (the setup assistant decides whether to close based on it)
        let portalsBefore = await count("portal")
        async let p1 = a.portal()
        async let p2 = a.portal()
        let (o1, o2) = await (p1, p2)
        let portalsAfter = await count("portal")
        check(o1 != o2 && portalsAfter == portalsBefore + 1, "客户中心连点两下：只请求一次")
        await set(["subscribed": false])
        async let c1 = a.checkout("year")
        async let c2 = a.checkout("year")
        let (r1, r2) = await (c1, c2)
        check(r1 != r2, "结账连点两下：一次打开（true），另一次没打开（false）")
        await set(["customer": false])
        let noPortal = await a.portal()
        check(!noPortal && a.billingError == L.t("plan.noBilling"), "没订阅过的开客户中心：没打开，提示 \(a.billingError ?? "-")")
        // 8. Payment failed
        await set(["plan": "payment_failed", "customer": true])
        await a.fetchMe()
        check(a.plan?.paymentFailed == true && a.plan?.subscribed == true && CloudGate.allowed, "扣款失败：提示换卡，宽限期内云端照常")
        check(a.plan?.referral?.canClaim == false && !a.canClaimReferral, "付过费（扣款失败的宽限期也算）：后台 can_claim false，不显示填邀请码")
        let paid = await a.claimReferral("Friend23")
        check(paid == L.t("referral.subscribed") && !a.canClaimReferral, "付过费还去填：后台 409 already_paid，提示付费账户不能填")
        UserDefaults.standard.removeObject(forKey: "referralClaimDone." + (a.user?.id ?? ""))
        // 9. Referral codes
        await set(["plan": "trial"])
        await a.fetchMe()
        check(a.canClaimReferral, "新账户可以填推荐码")
        let own = await a.claimReferral("k7Qm2xPa"); check(own == L.t("referral.ownCode"), "自己的码：own_code")
        let bad = await a.claimReferral("Nope1234"); check(bad == L.t("referral.badCode"), "不存在的码：bad_code")
        let short = await a.claimReferral("abc"); check(short == L.t("referral.badCode"), "格式不对：不发请求")
        let full = await a.claimReferral("FullCode"); check(full == L.t("referral.codeFull") && a.canClaimReferral, "码满了（1,000 人）：code_full，换个码还能填")
        let ok = await a.claimReferral("https://say.here/r/Friend23")
        check(ok == nil && a.plan?.trialDaysLeft() == 14, "朋友的码（整条链接也行）：绑上了，试用照常 14 天（不再变 30 天）")
        await set(["plan": "credit"])
        await a.fetchMe()
        let rr = a.plan?.referral
        check(rr?.rewardCents == 1500 && rr?.friends == 2 && rr?.creditCents == 3000 && rr?.creditLeftCents == 1500
              && PlanText.referralStatus(rr!).hasPrefix(L.t("referral.friends", 2)) && PlanText.referralStatus(rr!).hasSuffix(L.t("referral.creditLeft", "$15")),
              "邀请抵扣：成功 2 人、得 $30、还剩 $15（\(rr.map(PlanText.referralStatus) ?? "-")）")
        await set(["plan": "trial"])
        await a.fetchMe()
        check(a.plan?.referral.map(PlanText.referralStatus) == L.t("referral.none") && a.plan?.referral?.rewardCents == 1500, "还没邀请成功：一句“还没有”")
        check(!a.canClaimReferral, "填过了：不再显示")
        // 9a. Student / teacher verification: school email + verification code; once verified the plan has a discount and the upgrade page shows the discounted price
        await set(["plan": "trial", "edu_sent": NSNull(), "edu_status": 200])
        await a.fetchMe()
        check(a.plan?.eduDiscount == false && a.plan?.eduExpired == false, "没认证过：没有优惠，也不提示过期")
        let eduBefore = await count("edu-code")
        if case .failure(let f) = await a.eduSendCode(email: "not an email", role: "student") {
            let eduAfter = await count("edu-code")
            check(f.message == L.t("edu.err.badEmail") && eduAfter == eduBefore, "邮箱格式不对：不发请求")
        } else { check(false, "邮箱格式不对应该报错") }
        if case .failure(let f) = await a.eduSendCode(email: "alex@gmail.com", role: "student") {
            check(f.message == L.t("edu.err.notSchool"), "不是学校邮箱：not_school")
        } else { check(false, "不是学校邮箱应该报错") }
        if case .failure(let f) = await a.eduSendCode(email: "taken@example.edu", role: "educator") {
            check(f.message == L.t("edu.err.taken"), "已经认证在别的账户上：email_taken")
        } else { check(false, "email_taken 应该报错") }
        await set(["edu_status": 503])
        if case .failure(let f) = await a.eduSendCode(email: "alex@example.edu", role: "student") {
            check(f.message == L.t("edu.err.unavailable"), "还没配发信：503 → 暂时用不了")
        } else { check(false, "503 应该报错") }
        await set(["edu_status": 502])
        if case .failure(let f) = await a.eduSendCode(email: "alex@example.edu", role: "student") {
            check(f.message == L.t("edu.err.sendRetry"), "邮件没发出去：502 → 再试一次（不说检查网络）")
        } else { check(false, "502 应该报错") }
        await set(["edu_status": 200])
        if case .success(let sent) = await a.eduSendCode(email: " alex@example.edu ", role: "student") {
            let body = (await last("edu-code"))["body"] as? [String: Any]
            check(sent.email == "alex@example.edu" && sent.resendIn == 60 && sent.expiresIn == 600
                  && body?["role"] as? String == "student" && body?["email"] as? String == "alex@example.edu", "发验证码：带上身份和去掉空格的邮箱")
        } else { check(false, "发验证码应该成功") }
        if case .failure(let f) = await a.eduSendCode(email: "alex@example.edu", role: "student") {
            check(f.retryIn != nil && f.retryIn! > 0 && f.message == L.t("edu.err.tooSoon", f.retryIn!), "马上重发：too_soon，带秒数")
        } else { check(false, "马上重发应该 too_soon") }
        let shortCode = await a.eduVerify(code: "12 34"); check(shortCode?.message == L.t("edu.err.badCode"), "验证码不是 6 位：不发请求")
        let wrong = await a.eduVerify(code: "000000"); check(wrong?.message == L.t("edu.err.wrongCode", 4) && wrong?.restart == false, "填错：还能再试 4 次")
        let right = await a.eduVerify(code: "123 456")
        check(right == nil && a.plan?.discount == "student" && a.plan?.eduDiscount == true && a.plan?.edu?.email == "alex@example.edu"
              && a.plan?.edu?.until != nil, "填对：套餐里有学生优惠和认证邮箱、有效期")
        check(PlanText.price(PlanText.monthlyCents, percent: PlanText.eduPercent("student")) == "$7.50"
              && PlanText.price(PlanText.yearlyCents, percent: 50) == "$72" && PlanText.price(PlanText.yearlyPerMonthCents, percent: 60) == "$7.20"
              && PlanText.price(PlanText.monthlyCents) == PlanText.monthly, "折后价：学生 $7.50 / $72，教师年付合 $7.20/月")
        let gone = await a.eduVerify(code: "123456"); check(gone?.restart == true && gone?.message == L.t("edu.err.expired"), "用过的验证码：410，要重新发")
        // Per-recording limit: sent by the backend, 3 minutes on the free plan, 60 minutes on Pro; the plan simulator can shorten it temporarily
        await set(["plan": "free"])
        await a.fetchMe()
        check(a.plan?.freeRecordingSeconds == 180 && a.recordingLimitSeconds == 180 && RecordingLimit.text(180) == L.t("limit.minutes", 3),
              "免费版单次上限：后台下发 180 秒（3 分钟）")
        await set(["plan": ["name": "free", "cloud": false, "free_recording_seconds": 120, "referral": ["code": "k7Qm2xPa", "link": "https://say.here/r/k7Qm2xPa"]]])
        await a.fetchMe()
        check(a.recordingLimitSeconds == 120, "后台改成 2 分钟（A/B）：App 跟着变")
        await set(["plan": "trial"])
        await a.fetchMe()
        check(a.recordingLimitSeconds == 3600 && a.plan.map(RecordingLimit.proSeconds) == 3600, "试用按 Pro：60 分钟")
        // The limit follows only the plan (settings no longer have a "maximum recording length"): without a plan 60 minutes, at most 4 hours; the cloud also checks how long this connection can record
        check(RecordingLimit.cap(planLimit: a.recordingLimitSeconds, cloud: false, cloudMax: nil) == 3600
              && RecordingLimit.cap(planLimit: 180, cloud: true, cloudMax: 3600) == 180
              && RecordingLimit.cap(planLimit: nil, cloud: false, cloudMax: nil) == 3600
              && RecordingLimit.cap(planLimit: 99_999, cloud: false, cloudMax: nil) == 4 * 3600
              && RecordingLimit.cap(planLimit: 3600, cloud: true, cloudMax: 1800) == 1800
              && RecordingLimit.cap(planLimit: 7200, cloud: true, cloudMax: nil) == 3600,
              "录音上限：试用 60 分钟、免费版 180 秒、没有套餐 60 分钟、最长 4 小时；云端按连接上限，没说时 60 分钟")
        let tok = try? await Backend.sttToken()
        check(tok?.maxSeconds == 3600, "转写令牌带 max_seconds（这次连接最多能录多久）：\(tok?.maxSeconds.map(String.init) ?? "nil")")
        check(RecordingLimit.warnLead(cap: 180, free: true) == 30 && RecordingLimit.warnLead(cap: 3600, free: false) == 60
              && RecordingLimit.warnLead(cap: 20, free: true) == 6, "预警：免费版剩 30 秒，Pro 剩 1 分钟，很短的上限按三分之一")
        UserDefaults.standard.removeObject(forKey: "limitUpsellDay")
        let day = Date()
        check(RecordingLimit.takeUpsell(now: day) && !RecordingLimit.takeUpsell(now: day.addingTimeInterval(60))
              && RecordingLimit.takeUpsell(now: day.addingTimeInterval(86_400)), "升级按钮每天最多一次")
        UserDefaults.standard.removeObject(forKey: "limitUpsellDay")
        check(RecordingLimit.text(20) == L.t("limit.seconds", 20) && RecordingLimit.text(10_800) == L.t("limit.hours", 3)
              && RecordingLimit.text(3600) == L.t("limit.hourOne"), "时长写法：20 秒 / 3 小时 / 1 小时")
        RecordingLimit.simFreeOverride = 20
        if Features.planSimulator {   // The plan simulator exists only for admin accounts or in test builds
            a.simulate(.free)
            check(a.recordingLimitSeconds == 20, "套餐模拟免费版、上限临时改成 20 秒")
            a.endSimulation()
        }
        RecordingLimit.simFreeOverride = nil
        check(a.recordingLimitSeconds == 3600, "回到真实状态：不受临时上限影响")
        // The student price is only for 12 months: when price_until is near during a subscription, verifying again renews 12 months from that day
        await set(["plan": "edu_sub", "edu_sent": NSNull()])
        await a.fetchMe()
        let before = a.plan?.edu?.priceUntil
        check(a.plan?.eduPriceActive() == true && before.map { $0.timeIntervalSinceNow < 11 * 86_400 } == true, "订阅中的学生价：到期时间读得到（10 天后）")
        _ = await a.eduSendCode(email: "alex@example.edu", role: "student")
        let renewed = await a.eduVerify(code: "123456")
        check(renewed == nil && (a.plan?.edu?.priceUntil).map { $0.timeIntervalSinceNow > 360 * 86_400 } == true, "订阅中再认证：学生价从今天续 12 个月")
        await set(["plan": "edu_expired"])
        await a.fetchMe()
        check(a.plan?.eduExpired == true && a.plan?.eduDiscount == false && a.plan?.edu?.email == "alex@example.edu", "认证过期：edu 还在、discount 没了 → 提示重新认证")
        await set(["plan": "trial", "edu_sent": NSNull()])
        await a.fetchMe()
        // 9b. Plan simulator (test builds): only changes the plan seen locally; words recorded while simulating are counted locally; "back to the real state" switches back to the backend's
        if Features.planSimulator {
            let real = a.plan
            check(Account.simulatedPlan(.trialFull, real: real).referral?.canClaim == true
                  && Account.simulatedPlan(.trialTwoDays, real: real).referral?.canClaim == false
                  && Account.simulatedPlan(.proMonth, real: real).referral?.canClaim == false,
                  "模拟的新账户能填邀请码（按模拟的日子算，不照搬真账户），付费的不能")
            a.simulate(.trialLastWord)
            check(a.simulation == .trialLastWord && a.plan?.trialWordsLeft == 1 && CloudGate.allowed && SimRouting.cloudViaSite,
                  "模拟“还剩 1 个字”：云端照常，转写走 say.here")
            await a.fetchMe()
            check(a.plan?.trialWordsLeft == 1, "模拟中向后台核对：不覆盖模拟的套餐")
            let before = await count("usage")
            a.reportUsage(recording: "sim-" + run, words: 40, seconds: 10, polished: true)
            let after = await count("usage")
            check(a.plan?.isFree == true && a.plan?.trialEndedByWords == true && CloudGate.block == .plan && after == before,
                  "模拟中录完一段：字数在本机记，用满变成 Free（因为字数），不报给后台")
            a.recordingFinished(usedLocal: true)
            check(UserDefaults.standard.object(forKey: "downgradeNoticeAt." + (a.user?.id ?? "")) != nil, "下一段改用本机：降级提示")
            a.simulate(.paymentFailed)
            check(a.plan?.paymentFailed == true && CloudGate.allowed && UserDefaults.standard.object(forKey: "downgradeNoticeAt." + (a.user?.id ?? "")) == nil,
                  "换成“付款失败”：提示记号清掉，云端照常")
            a.simulate(.updateRequired)
            check(a.updateRequired && CloudGate.block == .update, "模拟 426：要更新，云端关掉")
            a.endSimulation()
            await wait { a.plan == real }
            check(a.simulation == nil && a.plan == real && !a.updateRequired && CloudGate.allowed && !SimRouting.cloudViaSite, "回到真实状态")
        }

        // 10. 426 update_required
        await set(["stt": 426])
        _ = try? await Backend.sttToken()
        await wait { a.updateRequired }
        check(a.updateRequired && CloudGate.block == .update && !CloudTranscriber.available, "426：要更新，云端关掉")
        // 11. 401 sign_in_required: token deleted, back to sign-in
        await set(["stt": 401])
        _ = try? await Backend.sttToken()
        await wait { !a.signedIn }
        check(!a.signedIn && AuthToken.read() == nil && a.plan == nil && a.needsSignIn, "401 sign_in_required：删掉令牌、要重新登录")
        // 12. The sign-in step of the setup assistant (no window opened, only the state checked)
        let onboardingKeys = ["onboardingDone", "onboardingStep", "onboardingStepV2", "onboardingStepV3", "onboardingStepV4", "onboardingStepV5",
                              "onboardingStepV6", "onboardingResume", "onboardingResumeV5", "onboardingResumeV6", "contributeNewUser"]
        let onboardingKeep = onboardingKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let m = OnboardingModel()
        m.step = .welcome
        m.next()
        check(m.step == .signIn, "欢迎的下一步是登录")
        m.goToSignIn(opening: true, onboardingDone: false)
        check(m.step == .signIn && !m.signInOnly && m.resume == nil, "新用户：停在登录")
        m.step = .welcome
        m.goToSignIn(opening: true, onboardingDone: false)
        check(m.step == .welcome, "还在欢迎页的新用户：先看欢迎")
        m.step = .dictate
        m.goToSignIn(opening: true, onboardingDone: false)
        check(m.step == .signIn && m.resume == .dictate && !m.signInOnly, "向导走到一半被叫回登录：记下说话打字那一步")
        m.next()
        check(m.step == .dictate && m.resume == nil, "登录好了回到说话打字那一步")
        // Steps changed (V5: the fn key step → Dictate, after language). Old numbers with "Sign In": fnKey 5 → language 5, language 6 → 5, Help improve 7 → 6, how to use 8 and Try it once 9 unchanged
        let v5 = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9].map(OnboardingModel.migrateV5)
        check(v5 == [0, 1, 2, 3, 4, 5, 5, 6, 8, 9], "V5 换算（有登录这一步）：\(v5)")
        // V6: removed the "Help improve Say Here" step (number 6 after V5). Whoever stopped on it continues from Dictate (the new 6), and the later ones move up by one
        let v6 = v5.map(OnboardingModel.migrateV6)
        check(v6 == [0, 1, 2, 3, 4, 5, 5, 6, 7, 8] && OnboardingModel.Step(rawValue: 5) == .languages && OnboardingModel.Step(rawValue: 6) == .dictate
              && OnboardingModel.Step(rawValue: 7) == .learn && OnboardingModel.Step(rawValue: 8) == .tryIt, "V6 换算：\(v6)")
        // onboardingResume: numbers saved by old versions are converted only once; newly written ones aren't converted
        let d = UserDefaults.standard
        d.removeObject(forKey: "onboardingResumeV5")
        d.removeObject(forKey: "onboardingResumeV6")
        d.set(7, forKey: "onboardingResume")   // "Help improve Say Here" under the old numbering
        check(m.resume == .dictate && m.resume == .dictate, "记着的那一步（旧编号 7 帮助改进，这一步去掉了）换算成说话打字，读两次也只换一次")
        m.resume = .languages
        check(m.resume == .languages, "新写的编号不再换算")
        m.resume = nil
        m.step = .tryIt
        m.goToSignIn(opening: true, onboardingDone: true)
        check(m.step == .signIn && m.signInOnly && m.resume == .tryIt, "老用户：只弹登录这一步")
        m.goToSignIn(opening: false, onboardingDone: true)
        check(m.step == .signIn && m.resume == .tryIt, "已经开着时再叫一次：不变")
        m.next()
        check(m.step == .tryIt && m.resume == nil, "老用户登录后点继续：关掉，向导停回原来那步")
        m.signInOnly = false
        // The last screen (free vs. Pro comparison): appears after "Try it once" during the Pro trial, "Back" returns to Try it once; not shown to paying users
        let keepDenied = a.cloudDenied, keepUpdate = a.updateRequired   // debugLoad changes these two; restore them after testing (13 below still checks 426)
        a.debugLoad(user: Account.User(id: "u_onb", email: "onb@example.com", name: nil, avatarURL: nil, provider: "google"),
                    plan: Account.Plan(name: "trial", cloud: true, trialEndsAt: Date().addingTimeInterval(10 * 86_400)))
        m.step = .tryIt
        m.afterTry()
        check(OnboardingModel.planStepApplies && m.step == .plan && Onboarding.done, "Pro 试用：试一次之后是免费版和 Pro 的对比，进来就算走完了")
        m.back()
        check(m.step == .tryIt, "对比页点上一步：回到试一次")
        a.debugLoad(user: Account.User(id: "u_onb", email: "onb@example.com", name: nil, avatarURL: nil, provider: "google"),
                    plan: Account.Plan(name: "pro", cloud: true, proUntil: Date().addingTimeInterval(300 * 86_400), renews: true, interval: "year"))
        m.next()
        check(!OnboardingModel.planStepApplies && m.step == .tryIt, "已付费：没有对比页（试一次就是最后一步）")
        // Stopped on the comparison page, which no longer appears now (paid): go back to "Try it once" instead of starting over from the welcome page
        for k in ["onboardingStepV2", "onboardingStepV3", "onboardingStepV4", "onboardingStepV5"] { UserDefaults.standard.set(true, forKey: k) }
        UserDefaults.standard.set(OnboardingModel.Step.plan.rawValue, forKey: "onboardingStep")
        check(OnboardingModel().step == .tryIt, "存的是对比页、已付费：回到试一次，不回欢迎页")
        a.debugLoad(user: nil, plan: nil, cloudDenied: keepDenied, updateRequired: keepUpdate)
        // Put things back afterwards (not deleted: when run on the installed app, deleting "setup done" would rerun the setup assistant next time, and "Help improve Say Here" would treat this account as a new user)
        for (k, v) in onboardingKeep { if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) } }

        // 13. Backend billing not turned on (/me has no plan): everything as before
        let page2 = a.prepareSignIn()
        await set(["plan": NSNull(), "stt": 200])
        if let (_, r2) = try? await URLSession.shared.data(from: page2, delegate: NoRedirect()),
           let l2 = (r2 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let b2 = URL(string: l2) { a.handle(b2) }
        await wait { a.signedIn && !a.exchanging }
        check(a.signedIn && a.plan == nil && CloudGate.block == .update, "没有 plan：不显示套餐（426 这次启动内还记着）")
        // Unreported usage is stored per account: dropped for this account on sign-out; the queue old versions shared is dropped
        let qKey = Account.pendingUsageKey(a.user?.id ?? "")
        UserDefaults.standard.set([["recording": "rec-left", "words": 5]], forKey: qKey)
        UserDefaults.standard.set([["recording": "rec-old", "words": 5]], forKey: Account.legacyPendingUsageKey)
        a.flushUsage()
        check(UserDefaults.standard.object(forKey: Account.legacyPendingUsageKey) == nil, "老版本共用的用量队列：丢掉（不知道是谁的）")
        if Features.planSimulator { a.simulate(.proMonth) }
        a.signOut()
        check(a.simulation == nil && !SimRouting.cloudViaSite && a.plan == nil, "套餐模拟中退出登录：模拟一起结束，不留到下一个账户")
        check(UserDefaults.standard.object(forKey: qKey) != nil && a.user == nil, "退出登录：这个账户没报出去的用量按账户留着（下次同一个人登录再报，不算到别人头上）")
        UserDefaults.standard.removeObject(forKey: qKey)
        // Sign-in service unreachable (endpoint not live yet with 404, offline): use on-device transcription even when not signed in, instead of getting stuck at sign-in
        await set(["auth_down": true])
        await a.probeSignInService()
        check(a.needsSignIn && a.signInServiceDown, "登录服务 404：先让用本机转写录")
        let page3 = a.prepareSignIn()
        if let (_, r3) = try? await URLSession.shared.data(from: page3, delegate: NoRedirect()),
           let l3 = (r3 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let b3 = URL(string: l3) { a.handle(b3) }
        await wait { !a.exchanging && a.error != nil }
        check(a.error == L.t("account.serviceDown2") && a.signInServiceDown && CloudGate.block != .signIn, "换令牌 404：说登录服务用不了（不说“链接过期”），也不因为没登录挡住云端")
        await set(["auth_down": false])
        await a.probeSignInService()
        check(!a.signInServiceDown, "登录服务回来了：照常要求登录")
        for k in ["authPending", "accountUser", "accountPlan", "accountCheckedAt", "transcriptionMode"] { UserDefaults.standard.removeObject(forKey: k) }
        cleanKeys()
        AuthToken.delete()
        if case .none = AuthToken.load() { check(true, "钥匙串里没有令牌：当没登录（找不到和读不出来分开算）") } else { check(false, "钥匙串读出了东西") }
        // Transcription failed (sign-in needed, update needed, local model not downloaded, timeout): doesn't count as "nothing recorded"; the recording is kept and can be transcribed again
        let fdir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-fail-" + run)
        try? FileManager.default.createDirectory(at: fdir, withIntermediateDirectories: true)
        try? "".write(to: fdir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        var failRec = TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])
        failRec.transcribeError = L.t("plan.err.signIn")
        try? JSONEncoder().encode(failRec).write(to: fdir.appendingPathComponent("transcript.json"))
        check(!PostProcessor.capturedNothing(dir: fdir) && PostProcessor.transcribeFailure(dir: fdir) == L.t("plan.err.signIn"),
              "转写失败：记录留着，说明原因")
        check(!PostProcessor.hasListedActions(dir: fdir), "转写失败、没有操作：不复制、不粘贴，胶囊提示“录音已保存”")
        try? #"{"kind":"click","shown":true}"#.write(to: fdir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        check(PostProcessor.hasListedActions(dir: fdir), "转写失败、但有截图和操作：照常复制、粘贴（文字那里写着可以稍后重新转写）")
        try? "".write(to: fdir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        failRec.transcribeError = nil
        try? JSONEncoder().encode(failRec).write(to: fdir.appendingPathComponent("transcript.json"))
        check(PostProcessor.capturedNothing(dir: fdir) && PostProcessor.transcribeFailure(dir: fdir) == nil, "真的什么都没说：还是“什么都没录到”")
        try? FileManager.default.removeItem(at: fdir)
        print(failed ? "有失败" : "全部通过")
        exit(failed ? 1 : 0)
    }
    RunLoop.main.run()
}

// Debug: check the signed-out half against the real backend (e.g. a preview deployment with sign-in and billing turned on): the sign-in page, expired codes, back to sign-in after an invalid token is stopped by 401.
// Uses a random fake token, no real account needed. The signed-in half (plans, payment) needs a real sign-in, see --plan-test (mock backend)
//   SAYHERE_API=<preview URL> SAYHERE_BYPASS=<bypass secret> SayHere --backend-check -featureAccount YES
if args.count >= 2, args[1] == "--backend-check" {
    Task { @MainActor in
        var failed = false
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed = true } }
        func wait(_ cond: () -> Bool) async { for _ in 0..<80 where !cond() { try? await Task.sleep(for: .milliseconds(100)) } }
        func fakeToken() -> String { "sh_" + Account.randomURLSafe(32) }
        print("后台：", Backend.base.absoluteString)
        AuthToken.save(fakeToken())   // Put it in before Account is first used: "signed in" from launch
        let a = Account.shared
        a.showWindows = false
        a.isBusy = { true }
        check(a.signedIn && CloudGate.allowed, "带着（无效的）令牌启动：先当作已登录")
        // Sign-in page
        let page = a.prepareSignIn(method: "email")
        var req = URLRequest(url: page)
        if let b = ProcessInfo.processInfo.environment["SAYHERE_BYPASS"] { req.setValue(b, forHTTPHeaderField: "x-vercel-protection-bypass") }
        let status = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        check(status == 200, "登录页打得开（\(page.path)，\(status)）")
        a.cancelSignIn()
        // stt-token: 401 sign_in_required → delete the token, require sign-in, turn the cloud off
        do { _ = try await Backend.sttToken(); check(false, "无效令牌拿到了 stt 令牌") } catch let e as Backend.Failure {
            check(e.status == 401 && e.code == "sign_in_required" && e.blocksCloud, "stt-token：401 sign_in_required")
        } catch { check(false, "stt-token 报了别的错：\(error.localizedDescription)") }
        await wait { !a.signedIn }
        check(!a.signedIn && AuthToken.read() == nil && a.needsSignIn && CloudGate.block == .signIn && !CloudTranscriber.available,
              "删掉令牌、回到登录、云端关掉")
        // polish: not sent at all when not signed in
        let seg = TranscriptOutput(language: "en", model: "x", prompt: nil, segments: [SpeechSegment(start: 0, end: 1, text: "hello there my friend")])
        let r = await TranscriptPolisher.apply(to: seg, screen: "", progress: { _ in })
        check(r.1 == nil && r.0.polishModel == nil, "没登录：不整理、不算出错")
        // polish with an invalid token: 401 as well
        AuthToken.save(fakeToken())
        do { _ = try await Backend.polish(sentences: ["hi"], screen: "", languages: []); check(false, "无效令牌整理成功了") } catch let e as Backend.Failure {
            check(e.status == 401 && e.code == "sign_in_required", "polish：401 sign_in_required")
        } catch { check(false, "polish 报了别的错") }
        AuthToken.delete()
        // Payment endpoint: 401 without a token
        await a.checkout("year")
        check(a.billingError == nil, "没登录点付款：交给登录处理，不显示付款出错")
        // /me: invalid token → signed_out
        AuthToken.save(fakeToken())
        a.debugLoad(user: Account.User(id: "u_check", email: nil, name: nil, avatarURL: nil, provider: nil), plan: nil)
        let me = await a.fetchMe()
        check(!me && AuthToken.read() == nil && !a.signedIn, "/me：401 signed_out → 删掉令牌、要登录")
        // Expired code
        await a.exchange(code: Account.randomURLSafe(32), verifier: Account.randomURLSafe(32))
        check(!a.signedIn && a.error == L.t("account.expired"), "过期 / 不存在的 code：提示“\(a.error ?? "")”")
        AuthToken.delete()
        for k in ["authPending", "accountUser", "accountPlan", "accountCheckedAt"] { UserDefaults.standard.removeObject(forKey: k) }
        print(failed ? "有失败" : "全部通过")
        exit(failed ? 1 : 0)
    }
    RunLoop.main.run()
}

// Debug: check against the real backend with the account already signed in on this Mac (doesn't delete the token, doesn't pay, doesn't enter someone else's referral code):
// the plan from /me, whether stt-token / polish are blocked, checkout / customer portal, entering your own code. Must run with the app's own identity (the token in the keychain):
//   SAYHERE_BYPASS=<bypass secret> "/path/Say Here Test.app/Contents/MacOS/SayHere" --account-check
if args.count >= 2, args[1] == "--account-check" {
    Task { @MainActor in
        let a = Account.shared
        a.showWindows = false
        a.isBusy = { true }
        var opened: [URL] = []
        a.openURL = { opened.append($0) }
        print("后台：", Backend.base.absoluteString, "已登录：", a.signedIn)
        guard a.signedIn else { exit(1) }
        let ok = await a.fetchMe()
        print("/me：", ok ? "ok" : "失败", "user id：", a.user?.id ?? "-", "登录方式：", a.user?.provider ?? "-")
        if let p = a.plan {
            print("套餐：", p.name, "云端：", p.cloud, "试用剩", p.trialDaysLeft(), "天", "订阅：", p.subscribed, "付款失败：", p.paymentFailed)
            print("试用字数：", p.trialWordsUsed.map(String.init) ?? "nil", "/", p.trialWordsLimit.map(String.init) ?? "nil", "结束：", p.trialEnded ?? "nil")
            print("推荐：", p.referral?.link ?? "-", "每人", p.referral?.rewardCents ?? 0, "美分", "成功", p.referral?.friends ?? 0, "人",
                  "抵扣", p.referral?.creditCents ?? 0, "剩", p.referral?.creditLeftCents ?? 0, "can_claim：", p.referral?.canClaim.map(String.init) ?? "-")
            print("界面：", PlanText.short(p) ?? "-", "|", PlanText.detail(p))
        } else { print("套餐：没有（后台没开收费）") }
        print("云端开关：", "\(CloudGate.block)")
        for (name, call) in [("stt-token", {
            let t = try await Backend.sttToken()
            print("转写令牌：", t.provider ?? "-", "max_seconds：", t.maxSeconds.map(String.init) ?? "nil")   // How long this connection can record at most
        }), ("polish", { _ = try await Backend.polish(sentences: ["hi"], screen: "", languages: []) })] as [(String, () async throws -> Void)] {
            do { try await call(); print(name, "：200（放行）") }
            catch let e as Backend.Failure { print(name, "：", e.status, e.code ?? "-", e.blocksCloud ? "（拦下）" : "（放行后出错，不是登录 / 套餐问题）") }
            catch { print(name, "：", error.localizedDescription) }
        }
        // The checkout page's mode: whether the URL has cs_test_ (test) or cs_live_ (live, charges real money). Doesn't print the whole URL or open it
        func mode(_ u: URL?) -> String {
            guard let s = u?.absoluteString else { return "没打开" }
            return (u?.host ?? "-") + (s.contains("cs_test_") ? "（cs_test_，测试模式）" : s.contains("cs_live_") ? "（cs_live_，正式模式！）"
                                       : s.contains("/test_") || s.contains("test") ? "（test）" : "（看不出模式）")
        }
        let interval = ProcessInfo.processInfo.environment["SAYHERE_CHECK_INTERVAL"] ?? "month"
        await a.checkout(interval)
        print("结账（\(interval)）：", mode(opened.last), "提示：", a.billingError ?? "-")
        if ProcessInfo.processInfo.environment["SAYHERE_CHECK_PORTAL"] == "1" {
            let before = opened.count
            await a.portal()
            print("客户中心：", opened.count > before ? (opened.last?.host ?? "-") : "没打开", "提示：", a.billingError ?? "-")
        }
        if let own = a.plan?.referral?.code {
            print("填自己的码：", await a.claimReferral(own) ?? "成功？")
            UserDefaults.standard.removeObject(forKey: "referralClaimDone." + (a.user?.id ?? ""))
        }
        // Usage reporting (SAYHERE_CHECK_USAGE=1): report a recording of 0 words (doesn't change the account's word count), then one missing recording, and see how the backend responds
        if ProcessInfo.processInfo.environment["SAYHERE_CHECK_USAGE"] == "1" {
            do {
                let obj = try await Backend.request("api/usage", body: ["recording": "check-" + UUID().uuidString.lowercased(), "words": 0,
                                                                         "seconds": 1.0, "polished": false], timeout: 15)
                let pl = obj["plan"] as? [String: Any]
                print("用量上报（0 字）：ok", "plan：", pl == nil ? "没有" : "有", "试用字数：", pl?["trial_words_used"] ?? "nil", "/", pl?["trial_words_limit"] ?? "nil")
            } catch let e as Backend.Failure { print("用量上报（0 字）：", e.status, e.code ?? "-") } catch { print("用量上报（0 字）：网络错误") }
            do {
                _ = try await Backend.request("api/usage", body: ["words": 1], timeout: 15)
                print("用量上报（缺 recording）：居然 ok")
            } catch let e as Backend.Failure { print("用量上报（缺 recording）：", e.status, e.code ?? "-") } catch { print("用量上报（缺 recording）：网络错误") }
        }
        // Student / teacher verification (SAYHERE_CHECK_EDU=1): only with an address that won't really get mail (example.com isn't a school email) and an arbitrary code, to see how the backend responds and what the app says
        if ProcessInfo.processInfo.environment["SAYHERE_CHECK_EDU"] == "1" {
            switch await a.eduSendCode(email: "probe@example.com", role: "student") {
            case .success: print("认证发码：成功？（不该发出去）")
            case .failure(let f): print("认证发码（非学校邮箱）：", f.message)
            }
            print("认证填码（000000）：", (await a.eduVerify(code: "000000"))?.message ?? "成功？")
            print("认证状态：", "discount", a.plan?.discount ?? "nil", "edu", a.plan?.edu == nil ? "nil" : "有")
        }
        print("云端开关（之后）：", "\(CloudGate.block)", "仍登录：", a.signedIn)
        exit(0)
    }
    RunLoop.main.run()
}

// Self-check: debug commands don't touch the command-line debug build's own vocabulary and leave nothing behind. Runs a few self-checks in order (subprocesses) and compares vocabulary.debug.enc / .key
// before and after; then checks that their throwaway defaults domains and temporary vocabularies were cleaned up
//   SayHere --vocab-isolation-check
if args.count >= 2, args[1] == "--vocab-isolation-check" {
    let fm = FileManager.default
    var failed = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
    let support = ProcessInfo.processInfo.environment["SAYHERE_VOCAB_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
    let debugFiles = ["vocabulary.debug.enc", "vocabulary.debug.key"].map { support.appendingPathComponent($0) }
    func fingerprint() -> [String] {
        debugFiles.map { u in
            guard let a = try? fm.attributesOfItem(atPath: u.path) else { return "\(u.lastPathComponent): 没有" }
            let data = (try? Data(contentsOf: u)) ?? Data()
            return "\(u.lastPathComponent): \(data.count) 字节 \(data.hashValue) \((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
    }
    // This process itself: switched to a throwaway vocabulary right at the start
    check(Vocabulary.store.file.path.hasPrefix(fm.temporaryDirectory.path) && !debugFiles.contains(Vocabulary.store.file),
          "调试命令用的是临时词表，不是 vocabulary.debug.enc")
    let before = fingerprint()
    // Cleaning up temp folders: don't delete those whose creating process is still running (even if untouched for a long time), delete those whose process is gone
    let deadPid: Int32 = {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try? p.run(); p.waitUntilExit(); return p.processIdentifier
    }()
    let liveDir = fm.temporaryDirectory.appendingPathComponent("SayHere-vocab-selftest-isolation-live-\(getpid())")
    let deadDir = fm.temporaryDirectory.appendingPathComponent("SayHere-vocab-selftest-isolation-dead-\(getpid())")
    VocabularyStore.claimScratch(liveDir)
    VocabularyStore.claimScratch(deadDir)
    try? "\(deadPid)".write(to: deadDir.appendingPathComponent("owner.pid"), atomically: true, encoding: .utf8)
    let old = Date().addingTimeInterval(-7200)
    for d in [liveDir, deadDir] { try? fm.setAttributes([.modificationDate: old], ofItemAtPath: d.path) }
    VocabularyStore.sweepStaleSelfTests()
    check(fm.fileExists(atPath: liveDir.path) && !fm.fileExists(atPath: deadDir.path), "收拾临时文件夹：进程还在的留着（两小时没动也留着），不在了的删掉")
    try? fm.removeItem(at: liveDir)
    let exe = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
    var pids: [Int32] = []
    for cmd in ["--learn-check", "--contrib-check", "--vocab-store-test"] {
        let p = Process()
        p.executableURL = exe
        p.arguments = [cmd]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { check(false, "\(cmd) 起不来：\(error)"); continue }
        pids.append(p.processIdentifier)
        let deadline = Date().addingTimeInterval(240)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning { p.terminate(); check(false, "\(cmd) 超过 4 分钟，停掉了"); continue }
        check(p.terminationStatus == 0, "\(cmd) 跑完（退出码 \(p.terminationStatus)）")
    }
    Thread.sleep(forTimeInterval: 3)   // The preferences service writes files a few seconds late: wait a bit before looking at what's left
    let after = fingerprint()
    check(before == after, "跑完自检，调试版的词表没变（\(after.joined(separator: "；"))）")
    // What's left behind: these subprocesses' defaults domains, the temporary vocabulary folders created during this time
    let prefs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
    let leftPrefs = ((try? fm.contentsOfDirectory(atPath: prefs.path)) ?? []).filter { name in
        VocabularyStore.selfTestPrefixes.contains { name.hasPrefix($0) } && pids.contains { name.contains(".\($0).") || name.hasSuffix(".\($0).plist") }
    }
    check(leftPrefs.isEmpty, "自检的偏好域都删了 \(leftPrefs)")
    // Only those created by these subprocesses (by owner.pid): self-checks running at the same time in other sessions don't count
    let tmp = fm.temporaryDirectory
    let leftDirs = ((try? fm.contentsOfDirectory(atPath: tmp.path)) ?? []).filter { name in
        VocabularyStore.scratchPrefixes.contains { name.hasPrefix($0) }
            && VocabularyStore.scratchOwner(tmp.appendingPathComponent(name)).map { pids.contains($0) } == true
    }
    check(leftDirs.isEmpty, "自检的临时词表文件夹都删了 \(leftDirs)")
    print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
    exit(failed == 0 ? 0 : 1)
}

// Self-check: "Help improve Say Here": requires sign-in and a token, consent recorded per account (with the wording version), a recording belongs to the account at recording start, a new id on account change,
// deletion (with the account and token at the moment of the click, continuing when not finished, retrying on 5xx, stopping on an account change midway, that id no longer uploads when offline), switching ids when the backend says it was deleted,
// re-uploading with the same session, stopping when no longer wanted midway and having the backend discard it (if that fails, discard again next time), events.jsonl uploading only listed actions,
// password managers recognized by bundle id, too-large audio not uploaded at all, temp file cleanup, queue files separated by bundle id.
// No network (requests to the backend, uploads, tokens and audio extraction are all stubs), settings only in memory, the queue in a temp folder; doesn't touch the app's own
//   SayHere --contrib-check
if args.count >= 2, args[1] == "--contrib-check" {
    final class Stub: @unchecked Sendable {
        let lock = NSLock()
        var calls: [(path: String, body: [String: Any], token: String?)] = []
        var answers: [String: [Result<[String: Any], Error>]] = [:]   // Each endpoint answers in order; when the answers run out, returns {}
        var puts: [(name: String, content: String)] = []
        var onPut: (@Sendable (Int) async -> Void)?   // When the n-th file starts uploading (counting from 0)
        var onCall: (@Sendable (String, Int) -> Void)?   // After each request is recorded (endpoint, which call to this endpoint)
        var token: String? = "tok-a"   // The token in the keychain (nil: can't be read)
        func answer(_ path: String, _ body: [String: Any], _ token: String?) throws -> [String: Any] {
            let (r, n, hook): (Result<[String: Any], Error>?, Int, (@Sendable (String, Int) -> Void)?) = lock.withLock {
                calls.append((path, body, token))
                let n = calls.filter { $0.path == path }.count - 1
                guard var list = answers[path], !list.isEmpty else { return (nil, n, onCall) }
                let r = list.removeFirst()
                answers[path] = list
                return (r, n, onCall)
            }
            hook?(path, n)
            return try r?.get() ?? [:]
        }
        func reset(_ a: [String: [Result<[String: Any], Error>]] = [:]) { lock.withLock { calls = []; answers = a; puts = []; onPut = nil; onCall = nil } }
        func sent(_ path: String) -> [[String: Any]] { lock.withLock { calls.filter { $0.path == path }.map(\.body) } }
        func tokens(_ path: String) -> [String?] { lock.withLock { calls.filter { $0.path == path }.map(\.token) } }
        var putCount: Int { lock.withLock { puts.count } }
    }
    Task {
        var fails = 0, total = 0
        func check(_ ok: Bool, _ what: String) { total += 1; if !ok { fails += 1; print("✗", what) } }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("sayhere-contrib-check-\(UUID().uuidString)")
        VocabularyStore.claimScratch(tmp)   // Record the pid: cleanups in other sessions don't delete it
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let d: UserDefaults = MemoryDefaults()   // In memory only: no preferences file written
        let queueFile = tmp.appendingPathComponent("queue.json")
        Contribute.useForTesting(settings: d, queueFile: queueFile)
        Contribute.tempDirOverride = tmp   // Temporary copies go here: when counting "anything left behind", other processes' aren't counted
        Contribute.featureOverride = true
        Contribute.accountRequiredOverride = true
        Contribute.deleteRetryDelay = 0.01
        Contribute.deleteSpacing = 0
        Contribute.abortDelayAfterCancel = 0.4
        let stub = Stub()
        Contribute.tokenOverride = { stub.lock.withLock { stub.token } }
        Contribute.call = { try stub.answer($0, $1, $2) }
        Contribute.put = { req, file in
            let n = stub.lock.withLock { () -> Int in
                stub.puts.append((req.url?.lastPathComponent ?? "", (try? String(contentsOf: file, encoding: .utf8)) ?? ""))
                return stub.puts.count - 1
            }
            if let f = stub.lock.withLock({ stub.onPut }) { await f(n) }
            try Task.checkCancellation()
            return 200
        }
        func pause(_ s: Double = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        /// Wait until cond holds (at most limit seconds): a fixed wait isn't enough when the machine is busy (several self-checks running together)
        func waitFor(_ limit: Double = 5, _ cond: () -> Bool) async {
            let end = Date().addingTimeInterval(limit)
            while !cond(), Date() < end { await pause(0.05) }
        }
        let past = Date().addingTimeInterval(-1000)
        // An uploadable recording (session.md, events.jsonl, diagnostics, metadata: 4 files)
        func session(_ name: String, events: String = "{\"t\":0,\"kind\":\"click\",\"app\":\"Notes\",\"bundle\":\"com.apple.Notes\",\"shown\":true}\n") -> URL {
            let dir = tmp.appendingPathComponent(name)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? "# \(name)\n".write(to: dir.appendingPathComponent("session.md"), atomically: true, encoding: .utf8)
            try? events.write(to: dir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
            try? "{}".write(to: dir.appendingPathComponent(".diag.json"), atomically: true, encoding: .utf8)
            try? "{}".write(to: dir.appendingPathComponent(".meta.json"), atomically: true, encoding: .utf8)
            return dir
        }
        /// Record one: note who it belongs to at the start, queue it after processing
        func record(_ dir: URL) { Contribute.recordingStarted(dir: dir); Contribute.recorded(dir: dir, now: past) }
        let accept: [String: Any] = ["accept": true, "uploads": ["session.md", "events.jsonl", "diag.json", "meta.json", "audio.m4a",
                                                                 "1.jpg", "1.heic", "1-full.jpg", "1-full.heic", "1.txt"].map {
            ["name": $0, "url": "https://example.invalid/\($0)", "path": "c/s/\($0)"] }]
        let a = session("a"), b = session("b"), c = session("c")
        func queued() -> [(dir: String, contributor: String?, session: String?)] { Contribute.queuedForTesting }
        func writeQueue(_ raw: [[String: Any]]) {
            try? JSONSerialization.data(withJSONObject: raw).write(to: queueFile)
            Contribute.useForTesting(settings: d, queueFile: queueFile)
        }

        // 1. Sign-in required; consent recorded per account with the wording version; choices made while signed out aren't recorded; leftovers from old versions are cleared
        check(!Contribute.signedIn && !Contribute.enabled && !Contribute.switchOn, "没登录：不传、开关关着")
        Contribute.choose(true)
        check(d.dictionary(forKey: "contributeConsent") == nil, "没登录时点了分享：不记（不能算到下一个登录的人头上）")
        Contribute.accountChanged(to: "user-a")
        check(Contribute.signedIn && Contribute.choice == nil && !Contribute.enabled && !Contribute.switchOn, "登录了、没选过（不是默认开的地区）：关着")
        d.set(true, forKey: "contributeData")
        let legacy = tmp.appendingPathComponent("legacy")
        try? fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try? "[]".write(to: legacy.appendingPathComponent("contribute-queue.json"), atomically: true, encoding: .utf8)
        Contribute.migrateLegacy(in: legacy)
        check(d.object(forKey: "contributeData") == nil && !fm.fileExists(atPath: legacy.appendingPathComponent("contribute-queue.json").path),
              "启动时：以前的“开没开”和共用的队列文件清掉")
        d.set(["user-a": ["share": true, "version": Contribute.oldestConsent - 1]], forKey: "contributeConsent")
        check(Contribute.choice == nil && !Contribute.enabled && !Contribute.switchOn, "比 oldestConsent 旧的同意不算：关着")
        d.set(["user-a": ["share": true, "version": 2, "at": 1_764_000_000.0]], forKey: "contributeConsent")
        check(Contribute.choice == true && Contribute.terms == "consent:2" && Contribute.consentRecord?.version == 2,
              "以前的同意窗口里同意的（全文 + 按钮，版本 2）照样算，凭据记的是当时的版本")
        Contribute.choose(true)
        check(Contribute.choice == true && Contribute.enabled && Contribute.switchOn && Contribute.consentVersion == 5 && Contribute.noticeVersion == 4
              && Contribute.consentRecord?.version == 5 && Contribute.terms == "consent:5", "自己打开（引导那一行、账户页、设置里）：按这一版文案（5）记同意")
        // Notice version 3: notice records from the previous version (2) don't count, this sentence must be seen again
        var oldNotice = d.dictionary(forKey: "contributeNotice") ?? [:]
        oldNotice["user-v2-notice"] = ["version": 2, "at": 1_764_000_000.0, "kind": "row"]
        d.set(oldNotice, forKey: "contributeNotice")
        Contribute.accountChanged(to: "user-v2-notice")
        Contribute.regionOverride = "US"
        Contribute.serverDefaultChanged("on")
        check(Contribute.needsNotice && !Contribute.enabled, "看过以前那一版（2）的：要再看这一句才按默认开传")
        Contribute.rowShown()
        check(Contribute.notice?.version == Contribute.noticeVersion && Contribute.enabled, "看了这一句：记成这一版，开始传")
        Contribute.regionOverride = nil
        Contribute.accountChanged(to: "user-a")
        Contribute.featureOverride = false
        check(!Contribute.enabled, "功能没开：选过也不传")
        Contribute.featureOverride = true
        Contribute.accountChanged(to: "user-b")
        check(Contribute.choice == nil && !Contribute.enabled && !Contribute.switchOn, "换成没选过的账号：不传（A 的同意不算 B 的）")
        Contribute.choose(true)   // B shares too (the "account change" cases below need it on)
        Contribute.accountChanged(to: nil)
        check(!Contribute.enabled && !Contribute.switchOn, "退出登录：不传")
        Contribute.accountChanged(to: "user-a")
        check(Contribute.enabled, "换回 A：A 自己的同意还在")

        // 2. Account change, sign-out: new id, queue cleared
        let id0 = Contribute.contributorID
        record(a)
        check(queued().map(\.contributor) == [id0], "排队记下当时的编号")
        Contribute.accountChanged(to: "user-a")
        check(Contribute.contributorID == id0 && queued().count == 1, "同一个账号（核对账户）：编号不换、队列留着")
        Contribute.accountChanged(to: "user-b")
        let id1 = Contribute.contributorID
        check(id1 != id0 && queued().isEmpty, "换账号：新编号、上一个账号没传的不传了")
        Contribute.accountChanged(to: nil)
        check(Contribute.contributorID != id1 && queued().isEmpty, "退出登录：新编号")
        check(Contribute.contributorID.range(of: #"^c_[0-9a-f]{32}$"#, options: .regularExpression) != nil, "编号格式 c_ + 32 位十六进制")
        Contribute.accountChanged(to: "user-a")

        // 3. A recording belongs to the account at recording start: if someone else signed in during processing, delete was clicked, or it wasn't on at the time, nothing is queued
        Contribute.recordingStarted(dir: a)
        Contribute.accountChanged(to: "user-b")
        Contribute.recorded(dir: a, now: past)
        check(queued().isEmpty, "A 开始录、处理期间换成了 B（B 也开着分享）：不排队，不记到 B 名下")
        Contribute.accountChanged(to: "user-a")
        Contribute.choose(false)
        Contribute.recordingStarted(dir: a)
        Contribute.choose(true)
        Contribute.recorded(dir: a, now: past)
        check(queued().isEmpty, "开始录时没开分享、处理期间打开了：这段不排队")
        Contribute.recordingStarted(dir: a)
        stub.reset(["api/contrib/delete": [.success(["deleted": 0, "done": true])]])
        _ = try? await Contribute.deleteShared()
        Contribute.recorded(dir: a, now: past)
        check(queued().isEmpty, "处理期间点了删除（编号换了）：这段不排队")
        record(a)
        check(queued().count == 1, "开始和处理完都一样：排队")
        Contribute.choose(false); Contribute.choose(true)

        // 4. Token: when the keychain can't be read it still counts as signed in, but nothing is uploaded or deleted; uploads carry it explicitly
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        stub.lock.withLock { stub.token = nil }
        await Contribute.flush()
        check(stub.sent("api/contrib/start").isEmpty && queued().count == 1, "读不出令牌：不传，排着的留着")
        var signedOutError = false
        do { _ = try await Contribute.deleteShared() } catch Contribute.DeleteError.signedOut { signedOutError = true } catch {}
        check(signedOutError && stub.sent("api/contrib/delete").isEmpty, "读不出令牌：不删，说要登录")
        stub.lock.withLock { stub.token = "tok-a" }
        await Contribute.flush()
        let fin0 = stub.sent("api/contrib/finish").first
        let meta0 = fin0?["meta"] as? [String: Any]
        check(stub.tokens("api/contrib/start") == ["tok-a"] && stub.tokens("api/contrib/finish") == ["tok-a"] && stub.putCount == 4
              && (fin0?["files"] as? [String])?.count == 4 && queued().isEmpty, "读得到令牌：传完，start / finish 都带着令牌")
        check(meta0?["consent_version"] as? Int == Contribute.consentVersion && (meta0?["consented_at"] as? String)?.hasPrefix("20") == true,
              "结束时带上同意的是哪一版文案、什么时候")

        // 5. Deletion: with the token at the moment of the click; if not finished (done: false), continue deleting with the same id; once done, switch ids
        let id3 = Contribute.contributorID
        record(a); record(b)
        stub.reset(["api/contrib/delete": [.success(["ok": true, "deleted": 200, "done": false]), .success(["ok": true, "deleted": 200, "done": false]),
                                           .success(["ok": true, "deleted": 3, "done": true])]])
        stub.lock.withLock { stub.onCall = { path, n in if path == "api/contrib/delete", n == 0 { stub.lock.withLock { stub.token = "tok-x" } } } }
        final class Progress: @unchecked Sendable { var seen: [Int] = []; let lock = NSLock() }
        let progress = Progress()
        let r1 = try? await Contribute.deleteShared { n in progress.lock.withLock { progress.seen.append(n) } }
        let del1 = stub.sent("api/contrib/delete")
        check(r1 == .done(deleted: 403, everywhere: true) && del1.count == 3 && del1.allSatisfy { $0["contributor"] as? String == id3 }
              && progress.lock.withLock { progress.seen } == [200, 400, 403],
              "没删完接着删，三次都是同一个编号，进度 200 → 400 → 403（\(del1.count) 次，\(String(describing: r1))）")
        check(stub.tokens("api/contrib/delete") == ["tok-a", "tok-a", "tok-a"], "三次都带点的那一刻的令牌（半路钥匙串里换了也不重读）")
        stub.lock.withLock { stub.token = "tok-a" }
        check(Contribute.contributorID != id3 && queued().isEmpty && Contribute.deleting.isEmpty, "删完：换编号、这个编号排着的不传了")
        // The backend didn't recognize the token: only this Mac's id was deleted, so we can't say everything was deleted
        stub.reset(["api/contrib/delete": [.success(["deleted": 1, "done": true, "account": false])]])
        let r1b = try? await Contribute.deleteShared()
        check(r1b == .done(deleted: 1, everywhere: false), "后台说没删到账号在别处的：不说“全删了”（\(String(describing: r1b))）")
        // 502 (backend error looking up the account): retry, continuing with the same id
        let id4 = Contribute.contributorID
        stub.reset(["api/contrib/delete": [.failure(Backend.Failure.http(502, #"{"error":"upstream"}"#)), .success(["deleted": 1, "done": true])]])
        let r2 = try? await Contribute.deleteShared()
        let del2 = stub.sent("api/contrib/delete")
        check(r2 == .done(deleted: 1, everywhere: true) && del2.count == 2 && del2.allSatisfy { $0["contributor"] as? String == id4 } && Contribute.deleting.isEmpty,
              "502：同一个编号再试，删完才换（\(del2.count) 次）")
        // Offline on the first try: report an error; that id is marked "deleting", a new id is used, and its queued items are removed, not uploaded
        let id5 = Contribute.contributorID
        record(a)
        stub.reset(["api/contrib/delete": [.failure(URLError(.notConnectedToInternet))]])
        var threw = false
        do { _ = try await Contribute.deleteShared() } catch { threw = true }
        check(threw && Contribute.deleting == [id5] && Contribute.contributorID != id5 && queued().isEmpty,
              "断网：报错，这个编号记成在删、换新编号、排着的不传了")
        // An id being deleted: its queued items (e.g. queued earlier) aren't uploaded
        writeQueue([["dir": c.path, "at": 0, "contributor": id5, "account": "user-a", "terms": Contribute.terms ?? ""]])
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").isEmpty && queued().isEmpty, "在删的编号排着的：不传、拿掉")
        // Account changed: B doesn't see what A left unfinished, and B clicking delete doesn't continue deleting A's
        Contribute.accountChanged(to: "user-b")
        check(Contribute.deleting.isEmpty, "B 看不到 A 没删完的编号")
        let idB = Contribute.contributorID
        stub.reset(["api/contrib/delete": [.success(["deleted": 0, "done": true])]])
        _ = try? await Contribute.deleteShared()
        check(stub.sent("api/contrib/delete").compactMap { $0["contributor"] as? String } == [idB], "B 点删除：只删 B 的编号，不碰 A 没删完的")
        Contribute.accountChanged(to: "user-a")
        check(Contribute.deleting == [id5], "换回 A：A 没删完的还记着")
        // Click again: continue deleting what wasn't finished, then delete the current one
        let id6 = Contribute.contributorID
        stub.reset(["api/contrib/delete": [.success(["deleted": 2, "done": true]), .success(["deleted": 0, "done": true])]])
        let r3 = try? await Contribute.deleteShared()
        check(r3 == .done(deleted: 2, everywhere: true) && stub.sent("api/contrib/delete").compactMap { $0["contributor"] as? String } == [id5, id6]
              && Contribute.deleting.isEmpty, "再点：先接着删上次没删完的编号，再删现在的")
        // Account changed midway through deleting: stop (don't delete with B's token), and A's id is kept
        let id7 = Contribute.contributorID
        stub.reset(["api/contrib/delete": [.success(["deleted": 5, "done": false]), .success(["deleted": 5, "done": true])]])
        stub.lock.withLock { stub.onCall = { path, n in if path == "api/contrib/delete", n == 0 { Contribute.accountChanged(to: "user-b") } } }
        let r4 = try? await Contribute.deleteShared()
        check(r4 == .unfinished(deleted: 5) && stub.sent("api/contrib/delete").count == 1, "删到一半换了账号：停，不接着用别的账号删（\(String(describing: r4))）")
        check(Contribute.deleting.isEmpty, "B 那边没有在删的")
        Contribute.accountChanged(to: "user-a")
        check(Contribute.deleting == [id7], "A 的编号记着，A 下次点接着删")
        // 5xx keeps failing: report an error after two retries, id kept
        stub.reset(["api/contrib/delete": Array(repeating: .failure(Backend.Failure.http(502, "{}")), count: 3)])
        threw = false
        do { _ = try await Contribute.deleteShared() } catch { threw = true }
        check(threw && stub.sent("api/contrib/delete").count == 3 && Contribute.deleting.first == id7, "5xx 一直出错：再试两次后报错，编号记着")
        // Rate limited (429): not finished, id kept; clicking again doesn't create an extra unused id
        stub.reset(["api/contrib/delete": [.failure(Backend.Failure.http(429, #"{"error":"rate_limited"}"#))]])
        let before429 = Contribute.deleting
        let r5 = try? await Contribute.deleteShared()
        check(r5 == .unfinished(deleted: 0) && Contribute.deleting == before429 && d.string(forKey: "contributorID") == nil,
              "429：还没删完，编号记着，不多建新编号（\(Contribute.deleting.count) 个）")
        // done: false every time: at most maxDeleteCalls calls, still not finished
        Contribute.maxDeleteCalls = 3
        stub.reset(["api/contrib/delete": Array(repeating: .success(["deleted": 1, "done": false]), count: 6)])
        let r6 = try? await Contribute.deleteShared()
        check(r6 == .unfinished(deleted: 3) && stub.sent("api/contrib/delete").count == 3, "一直没删完：最多 3 次（\(String(describing: r6))）")
        Contribute.maxDeleteCalls = 20
        // Old backend doesn't return done: one call counts as finished; with no id to delete, delete with a throwaway one (an account's data elsewhere is still deleted), leaving no new id
        stub.reset()
        _ = try? await Contribute.deleteShared()
        check(Contribute.deleting.isEmpty, "老后台（没有 done）：删完")
        stub.reset()
        let r7 = try? await Contribute.deleteShared()
        check(r7 == .done(deleted: 0, everywhere: true) && stub.sent("api/contrib/delete").count == 1 && d.string(forKey: "contributorID") == nil,
              "这台 Mac 上没有编号：拿一次性的编号去删，不留下新编号")
        // Not signed in: no deletion
        Contribute.accountChanged(to: nil)
        stub.reset()
        signedOutError = false
        do { _ = try await Contribute.deleteShared() } catch Contribute.DeleteError.signedOut { signedOutError = true } catch {}
        check(signedOutError && stub.sent("api/contrib/delete").isEmpty, "没登录：不删，说要登录")
        Contribute.accountChanged(to: "user-a")

        // 6. Upload: dropped when the backend doesn't want it (sampling, cap) or on 4xx; kept when offline (re-uploading uses the same session); uses the id from when it was queued
        let id8 = Contribute.contributorID
        record(a); record(b); record(c)
        stub.reset(["api/contrib/start": [.success(["accept": false, "reason": "sampled"]), .failure(URLError(.timedOut)),
                                          .failure(Backend.Failure.http(404, #"{"error":"not_found"}"#))]])
        await Contribute.flush()
        let starts = stub.sent("api/contrib/start")
        check(starts.count == 3 && starts.allSatisfy { $0["contributor"] as? String == id8 }, "三段都用排队时的编号问了后台")
        check(queued().map(\.dir) == [b.path], "后台不要的、4xx 的拿掉，断网的留着（\(queued().map { URL(fileURLWithPath: $0.dir).lastPathComponent })）")
        let firstSession = queued().first?.session
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(firstSession != nil && stub.sent("api/contrib/start").first?["session"] as? String == firstSession && queued().isEmpty,
              "断网后再传：用同一个 session（后台接着收）")
        // The backend says this id was deleted (delete was clicked on another Mac): switch ids, and nothing queued under this id is uploaded
        record(a); record(c)
        stub.reset(["api/contrib/start": [.success(["accept": false, "reason": "deleted"])]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").count == 1 && queued().isEmpty && Contribute.contributorID != id8,
              "编号删过了：换编号，排着的不再问（问了 \(stub.sent("api/contrib/start").count) 次）")
        // Queued items that had already started (have a session) are removed: added to the to-discard list so the backend discards them; ones that couldn't be discarded while offline are discarded next time
        record(a)
        stub.reset(["api/contrib/start": [.failure(URLError(.timedOut))]])
        await Contribute.flush()
        let started = queued().first?.session
        // Have a few extra offline answers ready: on a busy machine the "discard pass" queued by earlier steps may arrive late and run again after this one
        stub.reset(["api/contrib/finish": Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 4)])
        Contribute.choose(false)
        await waitFor { !stub.sent("api/contrib/finish").isEmpty }
        await pause(0.2)
        check(started != nil && Contribute.abortsForTesting.count == 1 && stub.sent("api/contrib/finish").first?["session"] as? String == started
              && stub.sent("api/contrib/finish").first?["abort"] as? Bool == true,
              "关掉：开始过的那段让后台丢掉；断网没丢成，单子上留着（session \(started ?? "nil")，单子 \(Contribute.abortsForTesting)，finish \(stub.sent("api/contrib/finish"))，start \(stub.sent("api/contrib/start").count)）")
        stub.reset()
        await Contribute.processAborts()
        check(Contribute.abortsForTesting.isEmpty && stub.sent("api/contrib/finish").count == 1, "下次接着丢，丢成了划掉")
        Contribute.choose(true)
        // events.jsonl uploads only listed actions: filtered ones (shown: false) aren't uploaded, nor their window titles, element names or selected text
        let hidden = session("hidden", events: "{\"t\":0,\"kind\":\"click\",\"app\":\"Notes\",\"window\":\"Visible\",\"shown\":true}\n"
                             + "{\"t\":1,\"kind\":\"hover\",\"app\":\"Lark\",\"window\":\"SecretChat\",\"element\":\"按钮「SecretButton」\",\"selectedText\":\"SecretText\",\"shown\":false}\n")
        record(hidden)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let events = stub.lock.withLock { stub.puts.first { $0.name == "events.jsonl" }?.content } ?? ""
        let local = (try? String(contentsOf: hidden.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
        check(events.contains("Visible") && !events.contains("SecretChat") && !events.contains("SecretButton") && !events.contains("SecretText")
              && local.contains("SecretChat"), "events.jsonl：只传列出来的操作（窗口、元素、选中的字都不传），本机的照旧全留着")
        // Signing out midway through an upload: the file being uploaded stops (without waiting for it to finish), and the backend is asked to discard it a moment later
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        stub.lock.withLock { stub.onPut = { n in
            guard n == 0 else { return }
            Contribute.accountChanged(to: nil)
            try? await Task.sleep(nanoseconds: 3_000_000_000)   // A very slow file: cancelled on sign-out
        } }
        var t0 = Date()
        await Contribute.flush()
        let tookSignOut = Date().timeIntervalSince(t0)
        let abortedEarly = stub.sent("api/contrib/finish").count
        await pause(0.8)
        let aborted = stub.sent("api/contrib/finish")
        check(tookSignOut < 2.5 && stub.putCount == 1 && abortedEarly == 0 && aborted.count == 1 && aborted.first?["abort"] as? Bool == true && queued().isEmpty,
              "传到一半退出登录：正在传的文件取消（\(String(format: "%.1f", tookSignOut)) 秒），等一会儿再让后台丢掉（马上发了 \(abortedEarly) 次，之后 \(aborted.count) 次）")
        Contribute.accountChanged(to: "user-a")
        // Turned off midway through an upload: the same
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        stub.lock.withLock { stub.onPut = { n in
            guard n == 0 else { return }
            DispatchQueue.global().async { Contribute.choose(false) }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        } }
        t0 = Date()
        await Contribute.flush()
        let tookOff = Date().timeIntervalSince(t0)
        await pause(0.8)
        check(tookOff < 2.5 && stub.putCount == 1 && stub.sent("api/contrib/finish").first?["abort"] as? Bool == true && queued().isEmpty,
              "传到一半关掉：正在传的文件取消、后台丢掉（\(String(format: "%.1f", tookOff)) 秒）")
        Contribute.choose(true)
        // Delete clicked midway through an upload: the upload in progress stops, and it isn't discarded recording by recording (the whole id is being deleted)
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)], "api/contrib/delete": [.success(["deleted": 1, "done": true])]])
        stub.lock.withLock { stub.onPut = { n in
            guard n == 0 else { return }
            Task.detached { _ = try? await Contribute.deleteShared() }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        } }
        t0 = Date()
        await Contribute.flush()
        let tookDelete = Date().timeIntervalSince(t0)
        await pause(0.8)
        let abortsAfterDelete = stub.sent("api/contrib/finish")
        check(tookDelete < 2.5 && stub.putCount == 1 && abortsAfterDelete.count == 1 && abortsAfterDelete.first?["abort"] as? Bool == true
              && queued().isEmpty && stub.sent("api/contrib/delete").count == 1,
              "传到一半点删除：正在传的取消，过一会儿照样让后台丢掉那一段（删除之后才落地的文件没有记录）（\(String(format: "%.1f", tookDelete)) 秒）")
        // Queued by another account (account doesn't match) or under old wording: not uploaded, removed
        let idNow = Contribute.contributorID
        writeQueue([["dir": a.path, "at": 0, "contributor": idNow, "account": "user-b", "terms": Contribute.terms ?? ""]])
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").isEmpty && queued().isEmpty, "排队时的账号不是现在的：不传、拿掉")
        writeQueue([["dir": a.path, "at": 0, "contributor": idNow, "account": "user-a", "terms": "consent:\(Contribute.consentVersion - 1)"],
                    ["dir": b.path, "at": 0, "contributor": idNow, "account": "user-a", "consent": Contribute.consentVersion],
                    ["dir": c.path, "at": 0, "contributor": idNow, "account": "user-a", "terms": Contribute.terms ?? ""]])
        check(queued().map(\.dir) == [a.path, c.path], "以前的版本排的（没记凭据）：读的时候就不要")
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").count == 1 && queued().isEmpty, "按旧文案排的：传之前拿掉，只传现在这一版的")
        Contribute.choose(false); Contribute.choose(true)
        // Audio over the per-file limit: the whole recording isn't uploaded
        let big = session("big")
        try? Data(count: 10).write(to: big.appendingPathComponent("rec.mp4"))
        let audio = tmp.appendingPathComponent("audio-big.m4a")
        Contribute.extractOverride = { _ in try? Data(count: 2000).write(to: audio); return audio }
        Contribute.maxFileBytes = 1000
        record(big)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").isEmpty && queued().isEmpty && !fm.fileExists(atPath: audio.path), "录音太大：整段不传，抽出来的录音删掉")
        Contribute.maxFileBytes = 30_000_000
        // After confirming it should still upload and before asking the backend, this recording was removed (sharing turned off on the main thread): don't ask the backend anymore
        let raced = session("raced")
        try? Data(count: 10).write(to: raced.appendingPathComponent("rec.mp4"))
        Contribute.extractOverride = { _ in writeQueue([]); return nil }   // While extracting the audio, this recording disappeared from the queue
        record(raced)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").isEmpty && queued().isEmpty, "抽录音时这一段被拿掉：不问后台")
        // Between the last check and asking the backend (no await in between, so it can only have been removed on the main thread at the same time): if noteSession says it's gone, don't ask
        record(b)
        let noted = Contribute.noteSession(b.path, "s-note"), notedSession = queued().first?.session
        writeQueue([])
        check(noted && notedSession == "s-note" && !Contribute.noteSession(b.path, "s-note2"), "noteSession：在队列里才记下 session，不在了返回 false（upload 就不问后台）")
        Contribute.extractOverride = nil
        // A recording whose finish was sent (the answer lost on the way), when re-uploaded, was auto-cleaned (skipped) or the backend says it's invalid (4xx): remove it ourselves, don't have the backend discard it
        // (discarding would delete what the user shared); ones whose finish was never sent are discarded as before
        let finTerms = Contribute.terms ?? "", finID = Contribute.contributorID, finWho = Contribute.account
        writeQueue([["dir": tmp.appendingPathComponent("gone-1").path, "at": 0, "contributor": finID, "account": finWho, "terms": finTerms,
                     "session": "s-fin-skip", "finishing": true],
                    ["dir": a.path, "at": 0, "contributor": finID, "account": finWho, "terms": finTerms, "session": "s-fin-404", "finishing": true],
                    ["dir": tmp.appendingPathComponent("gone-2").path, "at": 0, "contributor": finID, "account": finWho, "terms": finTerms,
                     "session": "s-plain-skip"]])
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(404, #"{"error":"unknown_session"}"#))]])
        await Contribute.flush()
        await waitFor { stub.sent("api/contrib/finish").contains { $0["session"] as? String == "s-plain-skip" } }
        let finAborts = Set(stub.sent("api/contrib/finish").filter { $0["abort"] as? Bool == true }.compactMap { $0["session"] as? String })
        check(queued().isEmpty && finAborts == ["s-plain-skip"] && !Contribute.abortsForTesting.contains { ($0["session"] as? String)?.hasPrefix("s-fin") == true },
              "发过 finish 的：自己拿掉时不丢；没发过的照旧丢（丢了 \(finAborts)）")
        // Password managers: recognized by bundle id; old recordings have no bundle id, so by app name in each language
        func pm(_ events: String) -> Bool { Contribute.inExcludedApp(session("pm-\(UUID().uuidString.prefix(6))", events: events)) }
        check(pm("{\"app\":\"1Password\",\"bundle\":\"com.1password.1password\"}\n") && pm("{\"app\":\"Schlüsselbundverwaltung\"}\n")
              && pm("{\"app\":\"X\",\"bundle\":\"com.apple.keychainaccess\"}\n") && pm("{\"app\":\"キーチェーンアクセス\"}\n")
              && !pm("{\"app\":\"Notes\",\"bundle\":\"com.apple.Notes\"}\n"), "密码管理器：bundle id、各语言的 App 名都认得，别的 App 不算")
        check(pm("{\"app\":\"System Settings\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"Passwords\"}\n")
              && pm("{\"app\":\"Safari\",\"bundle\":\"com.apple.Safari\",\"window\":\"密码\"}\n")
              && !pm("{\"app\":\"System Settings\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"Wi-Fi\"}\n")
              && pm("{\"app\":\"Strongbox\",\"bundle\":\"com.markmcguill.strongbox.mac\"}\n")
              && pm("{\"app\":\"MacPass\",\"bundle\":\"com.hicknhacksoftware.MacPass\"}\n"),
              "密码管理器：系统设置、Safari 设置里的“密码”那一页（macOS 14 没有“密码” App），Strongbox、MacPass")
        // The system's own spellings: Turkish, Portuguese with a non-breaking hyphen, Arabic "Wallet & Apple Pay" with direction marks and non-breaking spaces; Safari Technology Preview;
        // "Wallet" only counts in System Settings
        check(pm("{\"app\":\"Sistem Ayarları\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"Parolalar\"}\n")
              && pm("{\"app\":\"Definições\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"Palavras\u{2011}passe\"}\n")
              && pm("{\"app\":\"x\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"\u{200F}المحفظة و Apple\u{00A0}Pay\"}\n")
              && pm("{\"app\":\"System Settings\",\"bundle\":\"com.apple.systempreferences\",\"window\":\"Wallet & Apple Pay\"}\n")
              && pm("{\"app\":\"Safari Technology Preview\",\"bundle\":\"com.apple.SafariTechnologyPreview\",\"window\":\"Passwords\"}\n")
              && !pm("{\"app\":\"Safari\",\"bundle\":\"com.apple.Safari\",\"window\":\"Wallet & Apple Pay\"}\n"),
              "密码、钱包那一页：系统各语言的写法（不换行空格、连字符、方向符）、Safari 技术预览版都认得")
        // Ownership stamps: deleted when processing finished without reaching recorded(); at launch, those left over 1 day ago are deleted, new ones left alone
        let st = session("stamp-\(UUID().uuidString.prefix(6))")
        Contribute.recordingStarted(dir: st)
        let hadStamp = fm.fileExists(atPath: st.appendingPathComponent(Contribute.stampFile).path)
        Contribute.discardStamp(st)
        let stOld = session("stamp-old"), stNew = session("stamp-new")
        Contribute.recordingStarted(dir: stOld); Contribute.recordingStarted(dir: stNew)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: stOld.appendingPathComponent(Contribute.stampFile).path)
        Contribute.sweepStamps(in: tmp)
        check(hadStamp && !fm.fileExists(atPath: st.appendingPathComponent(Contribute.stampFile).path)
              && !fm.fileExists(atPath: stOld.appendingPathComponent(Contribute.stampFile).path)
              && fm.fileExists(atPath: stNew.appendingPathComponent(Contribute.stampFile).path),
              "归属记录：出错没走到 recorded() 的删掉，启动时删 1 天以前留下的，新的不动")
        Contribute.discardStamp(stNew)
        // Temp files: "Help improve Say Here" temp files (extracted audio) older than an hour are cleaned up at launch; just-written ones are left alone
        let oldTemp = fm.temporaryDirectory.appendingPathComponent("sayhere-contrib-selfcheck-\(UUID().uuidString).m4a")
        let newTemp = fm.temporaryDirectory.appendingPathComponent("sayhere-contrib-selfcheck-\(UUID().uuidString).m4a")
        try? Data(count: 10).write(to: oldTemp); try? Data(count: 10).write(to: newTemp)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: oldTemp.path)
        TranscriptOutput.removeLeftoverShareableCopies()
        check(!fm.fileExists(atPath: oldTemp.path) && fm.fileExists(atPath: newTemp.path), "临时文件：一小时以前的清掉，刚写的不动")
        try? fm.removeItem(at: newTemp)
        // Queue files separated by bundle id
        check(Contribute.queueFileName(bundleID: "here.say.mac") == "contribute-queue.here.say.mac.json"
              && Contribute.queueFileName(bundleID: "here.say.mac.test") == "contribute-queue.here.say.mac.test.json"
              && Contribute.queueFileName(bundleID: nil) == "contribute-queue.debug.json", "队列文件按 bundle id 分开")
        // Recordings transcribed on device aren't uploaded (the audio doesn't leave this Mac)
        Contribute.recordingStarted(dir: a, local: true)
        let stamp = (try? Data(contentsOf: a.appendingPathComponent(Contribute.stampFile)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        Contribute.recorded(dir: a, now: past)
        check(stamp?["local"] as? Bool == true && queued().isEmpty, "本机转写的录制：记录里写着本机转写，不排队")
        record(a)
        check(!fm.fileExists(atPath: a.appendingPathComponent(Contribute.stampFile).path) && queued().count == 1,
              "开始录制时的记录（里面有账号 ID）排完队就删掉")
        Contribute.choose(false); Contribute.choose(true)
        // On by default (allowed regions): the backend says on and the system region is the US. The switch in onboarding and in settings starts on;
        // existing users (the account signed in at the first launch after updating to this version, markExistingAccount) aren't informed and upload on by default.
        // Only the first time counts: accounts signed in later are never existing users
        d.removeObject(forKey: "contributeExistingChecked")
        d.removeObject(forKey: "contributeExisting")
        Contribute.markExistingAccount("user-us")
        Contribute.markExistingAccount("user-later")
        Contribute.accountChanged(to: "user-later")
        check(!Contribute.isExistingAccount, "更新后第一次启动之后才记的账号：不算老用户（只记第一次）")
        Contribute.accountChanged(to: "user-us")
        Contribute.regionOverride = "US"
        Contribute.serverDefaultChanged("on")
        check(Contribute.isExistingAccount && Contribute.defaultOn && Contribute.switchOn && !Contribute.needsNotice && Contribute.enabled
              && Contribute.terms == "default_on:\(Contribute.noticeVersion)", "默认开的老用户：开关开着、不用告知、直接传")
        for r in ["JP", "HK", "NZ"] {
            Contribute.regionOverride = r
            check(Contribute.defaultOn && Contribute.switchOn && Contribute.enabled, "后台说 on、系统地区 \(r)（默认开的地方）：开着")
        }
        for r in ["SG", "DE", "GB", "CN", "CA", "CH", ""] {
            Contribute.regionOverride = r
            check(!Contribute.defaultOn && !Contribute.switchOn && !Contribute.enabled,
                  "后台说 on、但系统地区是 \(r.isEmpty ? "（读不出）" : r)：开关关着、不传（新加坡先按关）")
        }
        Contribute.regionOverride = "US"
        Contribute.serverDefaultChanged(nil)
        check(!Contribute.defaultOn && !Contribute.switchOn && !Contribute.enabled, "后台没给 contrib_default：开关关着、不传")
        Contribute.serverDefaultChanged("on")
        // An existing user still holding the old notice version seen in a test build: uploads don't carry the notice fields (we can't say they saw this version), basis still default_on
        var staleNotice = d.dictionary(forKey: "contributeNotice") ?? [:]
        staleNotice["user-us"] = ["version": Contribute.noticeVersion - 1, "at": 1_764_000_000.0, "kind": "row"]
        d.set(staleNotice, forKey: "contributeNotice")
        record(c)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let metaOld0 = stub.sent("api/contrib/finish").first?["meta"] as? [String: Any]
        check(metaOld0?["basis"] as? String == "default_on" && metaOld0?["notice_version"] == nil && metaOld0?["notice_at"] == nil
              && metaOld0?["notice_source"] == nil, "老用户、只有旧一版的告知：meta 不带告知字段（\(metaOld0 ?? [:])）")
        // The row below the sign-in step of the setup assistant appears switched on (Contribute.rowShown): record right away that the user was informed, at the time it appeared; clicking "Continue" or just closing the window afterwards both count
        Contribute.accountChanged(to: "user-us-row")
        Contribute.serverDefaultChanged("on")
        check(!Contribute.isExistingAccount && Contribute.needsNotice && !Contribute.enabled && Contribute.switchOn,
              "更新后才登录的账号：开关开着，但没看到那一行之前不传")
        let shownAt = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 30).rounded())
        Contribute.rowShown(at: shownAt)
        check(Contribute.notice?.kind == "row" && Contribute.notice?.at == shownAt.timeIntervalSince1970 && Contribute.choice == nil,
              "引导里那一行开着出现：记告知过（时间是出现的时候），不算同意")
        check(Contribute.enabled && !Contribute.needsNotice && Contribute.terms == "default_on:\(Contribute.noticeVersion)", "看到之后：按默认开传")
        Contribute.rowShown()
        Contribute.noticeShown(kind: "new")
        check(Contribute.notice?.at == shownAt.timeIntervalSince1970 && Contribute.notice?.kind == "row", "告知的时间只记第一次")
        record(c)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let metaOn = stub.sent("api/contrib/finish").first?["meta"] as? [String: Any]
        check(metaOn?["basis"] as? String == "default_on" && metaOn?["notice_version"] as? Int == Contribute.noticeVersion
              && (metaOn?["notice_at"] as? String)?.hasPrefix("20") == true && metaOn?["notice_source"] as? String == "row"
              && metaOn?["consent_version"] == nil,
              "默认开的上传：带 basis default_on 和告知的版本、时间、在哪儿看到的，不带同意记录（\(metaOn ?? [:])）")
        // Signing in only after finishing setup (a window opened just to sign in), seeing the row and closing without clicking Continue: still recorded as informed, uploads carry the notice time (review)
        Contribute.accountChanged(to: "user-us-signin-only")
        Contribute.serverDefaultChanged("on")
        Contribute.rowShown()
        check(!Contribute.isExistingAccount && Contribute.notice?.kind == "row" && Contribute.enabled, "只为登录打开的窗口里看到那一行：记下告知")
        record(c)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let metaOld = stub.sent("api/contrib/finish").first?["meta"] as? [String: Any]
        check(metaOld?["basis"] as? String == "default_on" && (metaOld?["notice_at"] as? String)?.hasPrefix("20") == true
              && metaOld?["notice_source"] as? String == "row", "这样的老用户的上传：带告知时间（\(metaOld ?? [:])）")
        // Account changed: what the previous account saw doesn't count for this one; recorded when this account sees it
        Contribute.accountChanged(to: "user-us-switched")
        Contribute.serverDefaultChanged("on")
        check(Contribute.notice == nil, "换成另一个账号：没有告知记录（上一个账号的不算）")
        Contribute.rowShown()
        check(Contribute.notice?.kind == "row", "换了账号后那一行再出现：按这个账号记")
        // After it appeared switched on and before leaving the step: the system region moves off the list and the backend switches to asking first: the switch turns off, nothing uploads; the notice record stays (it was seen); back to normal once both revert
        Contribute.regionOverride = "DE"
        check(!Contribute.switchOn && !Contribute.enabled, "看到之后系统地区换出名单：关着、不传")
        Contribute.regionOverride = "US"
        Contribute.serverDefaultChanged("ask")
        check(!Contribute.switchOn && !Contribute.enabled, "看到之后后台改成先问：关着、不传")
        Contribute.serverDefaultChanged("on")
        check(Contribute.switchOn && Contribute.enabled && Contribute.notice?.kind == "row", "都变回来：照常按默认开传（用的还是那次告知）")
        // Appeared switched on, then turned off by the user: nothing uploads
        Contribute.accountChanged(to: "user-us-row-off")
        Contribute.serverDefaultChanged("on")
        Contribute.rowShown()
        Contribute.choose(false, source: "row")
        check(Contribute.choice == false && !Contribute.enabled && !Contribute.switchOn && !Contribute.needsNotice, "引导里把那一行关掉：不传")
        // The row was off when it appeared (not on by default): nothing is recorded
        Contribute.accountChanged(to: "user-ask-row")
        Contribute.serverDefaultChanged("ask")
        Contribute.rowShown()
        check(Contribute.notice == nil && Contribute.choice == nil && !Contribute.enabled, "关着的那一行出现：什么都不记，不传")
        // Step numbers saved after the "Help improve Say Here" step was removed (V6; also in --plan-test, which needs the mock backend)
        let (v6, v6Names) = await MainActor.run {
            ([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10].map(OnboardingModel.migrateV6),
             [6, 7, 9].map { OnboardingModel.Step(rawValue: $0).map { "\($0)" } ?? "-" })
        }
        check(v6 == [0, 1, 2, 3, 4, 5, 6, 6, 7, 8, 9] && v6Names == ["dictate", "learn", "plan"],
              "V6 换算：停在帮助改进（6）的从说话打字接着走，后面的往前挪一位（\(v6)，\(v6Names)）")
        Contribute.accountChanged(to: "user-us-row")
        Contribute.choose(false)
        check(!Contribute.enabled && !Contribute.switchOn && !Contribute.needsNotice, "默认开的账号自己关掉：不传")
        var noRec = d.dictionary(forKey: "contributeConsent") ?? [:]
        noRec["user-us-row"] = ["share": false, "version": Contribute.oldestConsent - 1, "at": 0]
        d.set(noRec, forKey: "contributeConsent")
        check(Contribute.choice == false && !Contribute.enabled, "说过“不”的：文案改了版本也还是“不”（不会变回默认开）")
        Contribute.choose(true, source: "settings")
        check(Contribute.terms == "consent:\(Contribute.consentVersion)" && Contribute.consentRecord?.source == "settings",
              "关掉再在设置里打开：按同意记，记下是在设置里（看到的是设置里那段长说明）")
        // A new account: not on by default when the row appeared, on by default only later: Home shows the row, and nothing uploads before it's seen
        Contribute.accountChanged(to: "user-us-new2")
        Contribute.serverDefaultChanged("ask")
        Contribute.rowShown()
        Contribute.serverDefaultChanged("on")
        check(Contribute.notice == nil && Contribute.needsNotice && !Contribute.enabled && Contribute.switchOn,
              "后来才变成默认开的账号：首页出那一行，看到之前不传")
        Contribute.noticeShown(kind: "new")
        check(Contribute.enabled && !Contribute.needsNotice, "看到首页那一行就开始传")
        // One-row switch: when no notice is required, new accounts that are on by default upload right away
        Contribute.accountChanged(to: "user-us-nonotice")
        Contribute.serverDefaultChanged("on")
        Contribute.noticeRequired = false
        check(Contribute.enabled && !Contribute.needsNotice, "不要求告知（一行开关）：默认开的新账号直接传")
        Contribute.noticeRequired = true
        check(!Contribute.enabled && Contribute.needsNotice, "要求告知（现在）：新账号没告知过不传")
        // The backend says it can't be on by default here (reason consent): this account switches to asking first; this recording isn't uploaded and isn't retried
        Contribute.noticeShown(kind: "row")
        record(a)
        stub.reset(["api/contrib/start": [.success(["accept": false, "reason": "consent"])]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").count == 1 && stub.sent("api/contrib/start").first?["consent_version"] == nil && queued().isEmpty
              && !Contribute.defaultOn && !Contribute.switchOn, "后台说要先问：这一段不传，账号改成先问（开关显示成关着）")
        // Turned on by the user: start carries the consented wording version; finish's meta carries where it was turned on (the onboarding row / settings)
        Contribute.choose(true, source: "row")
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let metaRow = stub.sent("api/contrib/finish").first?["meta"] as? [String: Any]
        check(stub.sent("api/contrib/start").first?["consent_version"] as? Int == Contribute.consentVersion
              && metaRow?["basis"] as? String == "consent" && metaRow?["consent_source"] as? String == "row" && metaRow?["notice_source"] == nil,
              "引导那一行里自己打开的：start 带同意的文案版本，meta 带 consent_source row（\(metaRow ?? [:])）")
        // Consented earlier in the consent window (version 2): start carries the version from then
        var v2 = d.dictionary(forKey: "contributeConsent") ?? [:]
        v2["user-us-nonotice"] = ["share": true, "version": 2, "at": 1_764_000_000.0]
        d.set(v2, forKey: "contributeConsent")
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").first?["consent_version"] as? Int == 2, "版本 2 的同意：start 带 2")
        Contribute.regionOverride = nil
        Contribute.accountChanged(to: "user-a")
        // 401 (token no longer accepted): kept until signing in again; 403 (another account's): removed, not discarded (discarding would delete someone else's)
        record(a)
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(401, #"{"error":"sign_in_required"}"#))]])
        await Contribute.flush()
        check(queued().count == 1 && Contribute.abortsForTesting.isEmpty, "start 401：这一段留着")
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(403, #"{"error":"other_account"}"#))]])
        await Contribute.flush()
        await pause(0.4)
        check(queued().isEmpty && stub.sent("api/contrib/finish").isEmpty && Contribute.abortsForTesting.isEmpty, "start 403：拿掉，不让后台丢")
        // Uploaded once before (has a session), but didn't start this time (e.g. a password manager was used in this recording): the backend's part is discarded
        let pmDir = session("pm-later")
        record(pmDir)
        stub.reset(["api/contrib/start": [.failure(URLError(.timedOut))]])
        await Contribute.flush()
        let triedSession = queued().first?.session
        try? "{\"app\":\"1Password\",\"bundle\":\"com.1password.1password\",\"shown\":true}\n".write(to: pmDir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        stub.reset()
        await Contribute.flush()
        await pause(0.4)
        check(triedSession != nil && stub.sent("api/contrib/start").isEmpty && stub.sent("api/contrib/finish").first?["session"] as? String == triedSession
              && stub.sent("api/contrib/finish").first?["abort"] as? Bool == true, "以前传过一次、这次不传了：后台那一部分丢掉")
        // Account changed before retrying a 5xx during deletion: don't retry with the old token
        stub.reset(["api/contrib/delete": [.failure(Backend.Failure.http(502, "{}")), .success(["done": true])]])
        Contribute.deleteRetryDelay = 0.3
        let retryTask = Task { try? await Contribute.deleteShared() }
        await pause(0.1)
        Contribute.accountChanged(to: "user-b")
        let rRetry = await retryTask.value
        check(rRetry == .unfinished(deleted: 0) && stub.sent("api/contrib/delete").count == 1, "删除时 5xx、等着再试时换了账号：不用旧令牌再试")
        Contribute.deleteRetryDelay = 0.01
        Contribute.accountChanged(to: "user-a")
        // The to-discard list: items added while others are being discarded aren't overwritten
        record(a); record(b)
        stub.reset(["api/contrib/start": [.failure(URLError(.timedOut)), .failure(URLError(.timedOut))]])
        await Contribute.flush()
        stub.reset()
        Contribute.call = { path, body, token in
            if path == "api/contrib/finish" { Thread.sleep(forTimeInterval: 0.2) }   // Discard a bit slowly: make "add" and "modify" collide
            return try stub.answer(path, body, token)
        }
        let firstAbort = Task { Contribute.choose(false) }   // Both recordings had started: both go on the list and discarding starts
        _ = await firstAbort.value
        await pause(0.25)
        Contribute.choose(true)
        record(c)
        stub.reset(["api/contrib/start": [.failure(URLError(.timedOut))]])
        await Contribute.flush()
        let cSession = queued().first?.session
        Contribute.choose(false)   // The third: added while the first two are still being discarded
        await pause(1.2)
        Contribute.call = { try stub.answer($0, $1, $2) }
        let abortedSessions = Set(stub.sent("api/contrib/finish").compactMap { $0["session"] as? String })
        check(cSession != nil && abortedSessions.contains(cSession!) && abortedSessions.count == 3 && Contribute.abortsForTesting.isEmpty,
              "一边丢一边加：三段都丢了，单子清空（丢了 \(abortedSessions.count) 段，单子上还有 \(Contribute.abortsForTesting.count) 段）")
        Contribute.choose(true)
        // Screenshots: upload re-encoded copies (HEIC 0.5, JPEG 0.6 when HEIC can't be encoded), leaving the local originals alone; meta records how they were encoded
        let shots = session("shots")
        func writeShot(_ name: String, _ w: Int, _ h: Int, in dir: URL? = nil) {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for k in 0..<40 { ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 10 + k * 7, y: 20 + (k % 5) * 9, width: 4, height: 6)) }
            PostProcessor.writeJPEG(ctx.makeImage()!, to: (dir ?? shots).appendingPathComponent(name))
        }
        func copiesLeft() -> [String] {
            ((try? fm.contentsOfDirectory(atPath: tmp.path)) ?? []).filter { $0.hasPrefix("sayhere-contrib-") }
        }
        writeShot("1.jpg", 320, 200); writeShot("1-full.jpg", 1280, 800)
        try? "OK 提交".write(to: shots.appendingPathComponent("1.txt"), atomically: true, encoding: .utf8)
        let origBefore = try? Data(contentsOf: shots.appendingPathComponent("1-full.jpg"))
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let sentNames = (stub.sent("api/contrib/start").first?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        let sentTypes = (stub.sent("api/contrib/start").first?["files"] as? [[String: Any]])?.compactMap { $0["type"] as? String } ?? []
        let shotMeta = (stub.sent("api/contrib/finish").first?["meta"] as? [String: Any])?["screenshot_encoding"] as? String
        check(Contribute.canEncodeHEIC && sentNames.contains("1.heic") && sentNames.contains("1-full.heic") && sentNames.contains("1.txt")
              && !sentNames.contains("1.jpg") && sentTypes.contains("image/heic") && shotMeta == "heic-0.5"
              && origBefore != nil && (try? Data(contentsOf: shots.appendingPathComponent("1-full.jpg"))) == origBefore && copiesLeft().isEmpty,
              "截图传 HEIC 0.5 的副本，meta 记 heic-0.5，原图一个字节都不变，临时副本删掉（\(sentNames)，\(shotMeta ?? "nil")，留下 \(copiesLeft())）")
        // Copies keep the original's DPI (Retina 144)
        let hiDPI = tmp.appendingPathComponent("dpi144.jpg")
        if let dest = CGImageDestinationCreateWithURL(hiDPI as CFURL, "public.jpeg" as CFString, 1, nil) {
            let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        let dpiCopies = [true, false].compactMap { Contribute.reencode(hiDPI, heic: $0) }
        check(Contribute.dpi(hiDPI) == 144 && dpiCopies.count == 2 && dpiCopies.allSatisfy { Contribute.dpi($0.url) == 144 },
              "副本带上原图的 DPI（\(dpiCopies.map { "\($0.ext) \(Contribute.dpi($0.url) ?? 0)" })）")
        for c in dpiCopies { try? fm.removeItem(at: c.url) }
        // One broken image: upload the original, meta records what was actually uploaded (heic-0.5,original)
        try? Data("not a jpeg".utf8).write(to: shots.appendingPathComponent("2.jpg"))
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let brokenNames = (stub.sent("api/contrib/start").first?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(brokenNames.contains("2.jpg") && brokenNames.contains("1.heic")
              && (stub.sent("api/contrib/finish").first?["meta"] as? [String: Any])?["screenshot_encoding"] as? String == "heic-0.5,original",
              "坏图传原图，meta 记 heic-0.5,original（\(brokenNames)）")
        // While recording or cleaning up: don't encode screenshots or start uploading, keep the queue; once idle, upload again by itself a bit later
        Contribute.busyRetry = 0.3
        nonisolated(unsafe) var busyNow = true
        Contribute.busyOverride = { busyNow }
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let heldWhileBusy = stub.sent("api/contrib/start").isEmpty && queued().count == 1 && copiesLeft().isEmpty
        busyNow = false
        await waitFor { stub.sent("api/contrib/finish").count == 1 && queued().isEmpty }
        Contribute.busyRetry = 1000   // Change it back right away: don't let a late retry eat the answers prepared for the next items
        check(heldWhileBusy && stub.sent("api/contrib/start").count == 1 && queued().isEmpty,
              "录制中不传、留着；空闲了自己再传（\(stub.sent("api/contrib/start").count) 次，还排着 \(queued().count) 段）")
        // Recording starts midway through encoding: stop (upload not started yet), delete the copies, keep the item; upload as usual afterwards
        nonisolated(unsafe) var asked = 0
        Contribute.busyOverride = { asked += 1; return asked >= 3 }   // The 1st time is before the upload starts, the 2nd before the first image, and by the 3rd (before the second image) recording has started
        Contribute.busyRetry = 1000
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let midHeld = stub.sent("api/contrib/start").isEmpty && queued().count == 1 && queued().first?.session == nil
            && copiesLeft().isEmpty && asked == 3
        Contribute.busyOverride = nil
        await Contribute.flush()
        check(midHeld && stub.sent("api/contrib/start").count == 1 && queued().isEmpty,
              "编截图时开始录制：停下、副本删掉、留着（还没问过后台，不记 session），之后照常传（问了 \(asked) 次）")
        Contribute.busyRetry = 60
        try? fm.removeItem(at: shots.appendingPathComponent("2.jpg"))
        // HEIC can't be encoded: JPEG 0.6
        Contribute.heicOverride = false
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let jpegNames = (stub.sent("api/contrib/start").first?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(jpegNames.contains("1.jpg") && jpegNames.contains("1-full.jpg")
              && (stub.sent("api/contrib/finish").first?["meta"] as? [String: Any])?["screenshot_encoding"] as? String == "jpeg-0.6",
              "编不了 HEIC：传 JPEG 0.6 的副本")
        Contribute.heicOverride = nil
        // The backend doesn't know .heic yet (bad_files): retry once as JPEG 0.6
        record(shots)
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(400, #"{"error":"bad_files"}"#)), .success(accept)]])
        await Contribute.flush()
        let retryNames = (stub.sent("api/contrib/start").last?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(stub.sent("api/contrib/start").count == 2 && retryNames.contains("1.jpg") && !retryNames.contains("1.heic")
              && (stub.sent("api/contrib/finish").first?["meta"] as? [String: Any])?["screenshot_encoding"] as? String == "jpeg-0.6"
              && Contribute.heicRejected,
              "后台不收 .heic：换成 JPEG 再试（\(retryNames)）")
        // Later in this run: encode JPEG directly instead of HEIC first and getting rejected
        record(shots)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        let afterReject = (stub.sent("api/contrib/start").first?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(stub.sent("api/contrib/start").count == 1 && afterReject.contains("1.jpg") && !afterReject.contains("1.heic"),
              "后台拒过 .heic：之后直接传 JPEG（\(afterReject)）")
        Contribute.heicRejected = false
        // Neither .heic nor the newly added files are accepted (only after switching to JPEG and dropping the new files): also note that .heic isn't accepted, so later recordings don't need three tries each
        record(shots)
        try? "{}".write(to: shots.appendingPathComponent(".screen-filter.json"), atomically: true, encoding: .utf8)
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(400, #"{"error":"bad_files"}"#)),
                                          .failure(Backend.Failure.http(400, #"{"error":"bad_files"}"#)), .success(accept)]])
        await Contribute.flush()
        check(stub.sent("api/contrib/start").count == 3 && Contribute.heicRejected, "两样都不收：也记下不收 .heic（问了 \(stub.sent("api/contrib/start").count) 次）")
        try? fm.removeItem(at: shots.appendingPathComponent(".screen-filter.json"))
        Contribute.heicRejected = false
        // A broken image mixed in when retrying as JPEG: the broken one is still recorded as original (the label doesn't change because of the retry), converted ones as jpeg-0.6, no .heic left behind
        try? Data("not a jpeg".utf8).write(to: shots.appendingPathComponent("2.jpg"))
        record(shots)
        stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(400, #"{"error":"bad_files"}"#)), .success(accept)]])
        await Contribute.flush()
        let mixedNames = (stub.sent("api/contrib/start").last?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(!mixedNames.contains(where: { $0.hasSuffix(".heic") }) && mixedNames.contains("2.jpg")
              && (stub.sent("api/contrib/finish").first?["meta"] as? [String: Any])?["screenshot_encoding"] as? String == "jpeg-0.6,original"
              && copiesLeft().isEmpty,
              "换 JPEG 重试：坏图仍记 original，换过的记 jpeg-0.6（\(mixedNames)）")
        Contribute.heicRejected = false
        try? fm.removeItem(at: shots.appendingPathComponent("2.jpg"))
        // "removed":"field" in the timeline is inferred from corrections.json: included only when that file was really uploaded this time (dropped as unknown to the backend, or squeezed out by 60 more screenshots: not included)
        do {
            let fieldDir = session("field", events: #"{"id":3,"kind":"click","shown":true,"t":5.1,"x":1,"y":1}"# + "\n")
            CorrectionRecord.write(["version": 1, "confirmed": true, "before": "这里改一下\n\n> 点击 (00:05, Safari)\n\n发给 Agent",
                                    "after": "这里改一下\n\n发给 Agent", "changes": [[String: Any]]()], to: fieldDir)
            func sentEvents() -> String { stub.lock.withLock { stub.puts.last { $0.name == "events.jsonl" }?.content ?? "" } }
            func startNames() -> [String] { (stub.sent("api/contrib/start").last?["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? [] }
            record(fieldDir)
            stub.reset(["api/contrib/start": [.success(accept)]])
            await Contribute.flush()
            check(startNames().contains(CorrectionRecord.uploadName) && sentEvents().contains(#""removed":"field""#),
                  "corrections.json 一起传：时间线里带 removed field")
            record(fieldDir)
            stub.reset(["api/contrib/start": [.failure(Backend.Failure.http(400, #"{"error":"bad_files"}"#)), .success(accept)]])
            await Contribute.flush()
            check(!startNames().contains(CorrectionRecord.uploadName) && !sentEvents().isEmpty && !sentEvents().contains("removed"),
                  "后台不认得 corrections.json（去掉了重试）：时间线里也不带 field（\(startNames())）")
            for i in 1...20 {
                for n in ["\(i).jpg", "\(i)-full.jpg"] { try? Data("not a jpeg".utf8).write(to: fieldDir.appendingPathComponent(n)) }
                try? "ocr".write(to: fieldDir.appendingPathComponent("\(i).txt"), atomically: true, encoding: .utf8)
            }
            record(fieldDir)
            stub.reset(["api/contrib/start": [.success(accept)]])
            await Contribute.flush()
            check(startNames().count == 60 && !startNames().contains(CorrectionRecord.uploadName) && !sentEvents().contains("removed"),
                  "截图多、corrections.json 被挤出 60 个：时间线里也不带 field（传了 \(startNames().count) 个）")
            Contribute.heicRejected = false
        }
        // A recording whose finish was sent (answer lost on the way) gets discarded: its "to discard" never expires (the backend may already have it all, and the cleanup job won't delete it);
        // ones whose finish was never sent are dropped after 3 days
        Contribute.call = { _, _, _ in throw URLError(.notConnectedToInternet) }
        let fourDays = Date().timeIntervalSince1970 - 4 * 86_400
        d.set([["contributor": "c-old", "session": "s-old", "after": fourDays],
               ["contributor": "c-keep", "session": "s-keep", "after": fourDays, "keep": true]], forKey: "contributeAborts")
        writeQueue([["dir": a.path, "at": 0, "contributor": "c-fin", "account": "x", "terms": Contribute.terms ?? "", "session": "s-fin", "finishing": true]])
        Contribute.choose(false)
        await waitFor { Contribute.abortsForTesting.contains { $0["session"] as? String == "s-fin" } }
        await pause(0.2)   // The discard pass (which will fail) has finished
        let keptAborts = Contribute.abortsForTesting
        check(Set(keptAborts.compactMap { $0["session"] as? String }) == ["s-keep", "s-fin"]
              && keptAborts.first { $0["session"] as? String == "s-fin" }?["keep"] as? Bool == true,
              "发过 finish 的那一段：丢不成就一直留着；没发过的 3 天后不要了（\(keptAborts.compactMap { $0["session"] as? String })）")
        d.removeObject(forKey: "contributeAborts")
        Contribute.call = { try stub.answer($0, $1, $2) }
        Contribute.choose(true)
        // Mark finishing in the queue before sending finish
        nonisolated(unsafe) var finishingSeen = false
        Contribute.call = { path, body, token in
            if path == "api/contrib/finish" { finishingSeen = (try? Data(contentsOf: queueFile)).flatMap { String(data: $0, encoding: .utf8) }?.contains("finishing") == true }
            return try stub.answer(path, body, token)
        }
        record(a)
        stub.reset(["api/contrib/start": [.success(accept)]])
        await Contribute.flush()
        check(finishingSeen && queued().isEmpty, "发 finish 之前，队列里这一段记着 finishing")
        Contribute.call = { try stub.answer($0, $1, $2) }
        // Queue full (50 recordings): the oldest is removed, and if it had started uploading the backend is asked to discard it
        let capEntries: [[String: Any]] = (0..<50).map { i in
            var e: [String: Any] = ["dir": "/nonexistent/cap-\(i)", "at": Date().timeIntervalSince1970 + 9_999, "contributor": Contribute.contributorID,
                                    "account": "x", "terms": Contribute.terms ?? ""]
            if i == 0 { e["session"] = "s-cap" }
            return e
        }
        writeQueue(capEntries)
        stub.reset()
        record(a)
        await waitFor { stub.sent("api/contrib/finish").contains { $0["session"] as? String == "s-cap" } }
        check(stub.sent("api/contrib/finish").contains { $0["session"] as? String == "s-cap" && $0["abort"] as? Bool == true }
              && queued().count == 50 && !queued().contains { $0.dir == "/nonexistent/cap-0" } && queued().contains { $0.dir == a.path },
              "排满了：最早的拿掉，开始传过的让后台丢掉（还排着 \(queued().count) 段）")
        writeQueue([])
        // Chose not to share: queue cleared, no more asking
        record(a)
        Contribute.choose(false)
        check(queued().isEmpty && Contribute.choice == false && !Contribute.switchOn, "选了不分享：关着、队列清掉")
        // The "You're all set" card on Home (with the "Help improve Say Here" row for new users): goes away by itself after 3 recordings or 3 days
        let now = Date()
        func use(_ ago: Double, _ words: Int = 12) -> UsageEntry {
            UsageEntry(key: "k\(ago)", date: now.addingTimeInterval(-ago), words: words, typingSeconds: 10, duration: 3, shots: 0, points: 0)
        }
        let since = now.addingTimeInterval(-3600).timeIntervalSince1970
        check(!HomeWelcome.expired(usage: [use(60), use(120)], since: since, now: now), "准备好了：出现后说成 2 段、不到 3 天，还在")
        check(HomeWelcome.expired(usage: [use(60), use(120), use(180)], since: since, now: now), "准备好了：出现后说成 3 段，收起")
        check(!HomeWelcome.expired(usage: [use(60), use(120), use(180, 0), use(7200), use(9000)], since: since, now: now),
              "准备好了：没认出字的、出现之前说的都不算")
        check(HomeWelcome.expired(usage: [], since: now.addingTimeInterval(-3 * 86_400 - 1).timeIntervalSince1970, now: now), "准备好了：出现 3 天了，收起")
        check(HomeWelcome.expired(usage: [use(9e5), use(8e5), use(7e5)], since: nil, now: now), "准备好了：这一版之前出现的、早就说成过 3 段的老用户，马上收起")
        check(!HomeWelcome.expired(usage: [use(9e5)], since: nil, now: now), "准备好了：这一版之前出现的、还没怎么用过，从现在起算")

        try? fm.removeItem(at: tmp)
        print(fails == 0 ? "全部通过（\(total) 项）" : "\(fails)/\(total) 项没通过")
        exit(fails == 0 ? 0 : 1)
    }
    RunLoop.main.run()
}

// Debug: copy the audio out of the screen recording as is (the audio.m4a "Help improve Say Here" uploads): size, duration, bitrate, codec
//   SayHere --contrib-audio-check <rec.mp4>
if args.count >= 3, args[1] == "--contrib-audio-check" {
    Task {
        let src = URL(fileURLWithPath: args[2])
        guard let out = await Contribute.extractAudio(from: src) else { print("没拷出来"); exit(1) }
        let asset = AVURLAsset(url: out)
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        let secs = ((try? await asset.load(.duration)) ?? .zero).seconds
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var codec = "?"
        if let t = tracks.first, let f = try? await t.load(.formatDescriptions).first {
            let id = CMFormatDescriptionGetMediaSubType(f)
            codec = String(bytes: [24, 16, 8, 0].map { UInt8((id >> $0) & 0xFF) }, encoding: .ascii) ?? "\(id)"
        }
        let srcSize = (try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 0
        print("rec.mp4 \(srcSize / 1024) KB → audio.m4a \(size / 1024) KB，\(String(format: "%.1f", secs)) 秒，",
              "\(secs > 0 ? Int(Double(size) * 8 / secs / 1000) : 0) kbps，音轨 \(tracks.count) 条，编码 \(codec)")
        try? FileManager.default.removeItem(at: out)
        exit(0)
    }
    RunLoop.main.run()
}

// Debug: "Help improve Say Here" uploads one recording (against the local mock backend; ignores the switch and the 3-minute delay)
//   SAYHERE_API=http://127.0.0.1:8787 SayHere --contrib-test <session dir>
if args.count >= 3, args[1] == "--contrib-test" {
    Task {
        do {
            let ok = try await Contribute.upload(dir: URL(fileURLWithPath: args[2]))
            print("upload:", ok)
            exit(0)
        } catch {
            print("error:", error.localizedDescription)
            exit(1)
        }
    }
    RunLoop.main.run()
}

// Debug: render one page of the main window at a given window size as an image (to check layout: overflowing or clipped content)
//   SayHere --main-preview <page, e.g. general / home> <output.png> [width height] [dark]
if args.count >= 4, args[1] == "--main-preview" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
        loadPreviewPlan()
        let nav = MainNav()
        nav.page = MainPage(rawValue: args[2]) ?? .general
        let w = args.count >= 6 ? Double(args[4]) ?? 1198 : 1198
        let h = args.count >= 6 ? Double(args[5]) ?? 793 : 793
        // SAYHERE_PREVIEW_1X=1: render at 1x pixels (to check sharpness on regular external displays). The borderless window sits off the left edge of the 1x screen, showing only 2pt;
        // windows with a title bar get moved back onto the screen by the system, hence borderless
        let oneX = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_1X"] == "1" ? NSScreen.screens.first { $0.backingScaleFactor == 1 } : nil
        let win = NSWindow(contentRect: oneX.map { NSRect(x: $0.frame.minX - w + 2, y: $0.frame.minY + 40, width: w, height: h) }
                               ?? NSRect(x: -20000, y: -20000, width: w, height: h),
                           styleMask: oneX != nil ? [.borderless] : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        if args.contains("dark") { win.appearance = NSAppearance(named: .darkAqua) }
        // Page fields: all input field states (idle / hover / focus, Fields.swift); icons: all icons (Icons.swift);
        // share: the share panel on the stats page; cards: a few share cards (InsightsShare.swift); menu: the avatar menu and invite card (AccountMenu.swift; popovers can't be captured)
        let host = NSHostingView(rootView: args[2] == "fields" ? AnyView(FieldGallery())
                                 : args[2] == "icons" ? AnyView(IconGallery())
                                 : args[2] == "share" ? AnyView(SharePreview()) : args[2] == "cards" ? AnyView(SharePreview(cards: true))
                                 : args[2] == "menu" ? AnyView(AccountMenuPreview(nav: nav))
                                 // SAYHERE_PREVIEW_SCROLL=1 / bottom: the page sits in its scroll area as usual (pages taller than the window, like "Data and Privacy", are drawn from the top / bottom; see -shot.png)
                                 : AnyView(MainView(nav: nav).environment(\.staticPreview, ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_SCROLL"] == nil)))
        win.contentView = host
        win.setContentSize(NSSize(width: w, height: h))
        win.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            host.layoutSubtreeIfNeeded()
            // SAYHERE_PREVIEW_SCROLL=bottom: scroll the page to the bottom before capturing (see -shot.png)
            if ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_SCROLL"] == "bottom" {
                func all(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(all) }
                if let sv = all(host).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }), let doc = sv.documentView {
                    doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 1 : 0, width: 1, height: 1))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                }
            }
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[3]))
                print("ok", rep.pixelsWide, rep.pixelsHigh, "fitting", host.fittingSize)
            }
            // cacheDisplay can't draw content inside a scroll area: also capture this window with the system screenshot tool (-shot.png)
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l\(win.windowNumber)", args[3].replacingOccurrences(of: ".png", with: "-shot.png")]
            try? shot.run(); shot.waitUntilExit()
            exit(0)
        }
    }
    app.run()
}

// Self-check: actions noted on the pill while recording (camera + count, a line above): counted with the same filter as after recording, new ones replace old ones, waiting for names, going away on time,
// ignoring everything after stopping, a new recording counting from zero; the pill doesn't take focus and isn't in the screen recording (its level is above regular windows, and the recording keeps only Say Here's regular windows)
//   SayHere --capture-feedback-check
if args.count >= 2, args[1] == "--capture-feedback-check" {
    MainActor.assumeIsolated {
        let pill = PillController.shared, m = pill.model
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        func ev(_ kind: InputEvent.Kind, _ id: Int, t: Double, end: Double? = nil, x: Double = 0.4, y: Double = 0.5,
                element: String? = nil, selected: String? = nil, clicks: Int = 1) -> InputEvent {
            var e = InputEvent(kind: kind, t: t, x: x, y: y)
            e.id = id; e.endT = end; e.element = element; e.selectedText = selected
            if kind == .click { e.button = "left"; e.clickCount = clicks }
            if kind == .drag { e.endX = x + 0.1; e.endY = y }
            return e
        }
        let zh = L.code == "zh-Hans"
        func caption() -> String { m.captureCaption ?? "无" }

        check(PillController.windowLevel.rawValue > NSWindow.Level.normal.rawValue,
              "胶囊的层级（\(PillController.windowLevel.rawValue)）比普通窗口高：录屏按 App 排除、只留普通窗口（ScreenRecorder），录不进去")
        let probe = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        check(!probe.canBecomeKey && !probe.canBecomeMain && probe.styleMask.contains(.nonactivatingPanel), "胶囊窗口不抢焦点（不成为键盘窗口、不激活）")

        pill.set(.recording)
        check(m.captures == 0 && m.captureCaption == nil, "开始录制：没有相机、没有那一句")
        // 1) Pointing at "Invalid email": counts to 1, bounces once, says it right away (name not read yet: only the action word), and fills in the name in place once it's read
        var list = [ev(.point, 1, t: 1, end: 2)]
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 1 && m.capturePulse == 1, "指向：相机出现，数到 1，跳一下")
        check(m.captureCaption == L.t("act.pointPlain"), "一记下就说，不等名字：“\(caption())”")
        list[0].element = "文本「Invalid email」"
        pill.captured(list, since: -.infinity, display: display)
        check(m.captureCaption == PillController.captionText(list[0]) && m.capturePulse == 1, "读出名字：原地补上“\(caption())”，不再跳")
        if zh { check(m.captureCaption == "指着「Invalid email」", "中文：“指着「Invalid email」”（前面是相机图标，不写“已记下”；引号前不留空格）") }
        // The same one again (nothing new): no bounce, not said again
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 1 && m.capturePulse == 1, "同一个操作再通知一次：不重复数、不再跳")
        // 2) A click nearby 0.5 seconds after pointing: after recording only the click is listed (not the point), so the count stays 1, it bounces once, and right away says "Click" in place
        list.append(ev(.click, 2, t: 2.5, element: "按钮「提交」"))
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 1 && m.capturePulse == 2, "紧接着在旁边点击：顶掉指向，数还是 1（录完也只列点击），跳一下")
        check(m.captureCaption == PillController.captionText(list[1]), "马上原地换成“\(caption())”，不叠两句")
        if zh { check(m.captureCaption == "点击「提交」", "中文：“点击「提交」”") }
        // 3) Goes away after 1.5 seconds
        wait(1.3)
        check(m.captureCaption != nil, "1.3 秒时还在")
        wait(0.4)
        check(m.captureCaption == nil, "约 1.5 秒后收起（\(caption())）")
        // A name read late (just before going away): stays at least 1 more second after it's filled in
        list.append(ev(.click, 7, t: 4, x: 0.9, y: 0.1))
        pill.captured(list, since: -.infinity, display: display)
        wait(1.2)
        list[list.count - 1].element = "按钮「晚到」"
        pill.captured(list, since: -.infinity, display: display)
        wait(0.6)
        check(m.captureCaption == PillController.captionText(list[list.count - 1]), "名字快收起时才读出来：补上后再留一会儿（1.8 秒时还在：\(caption())）")
        wait(0.6)
        check(m.captureCaption == nil, "补上后约 1 秒收起")
        list[list.count - 1].element = "按钮「更晚」"
        pill.captured(list, since: -.infinity, display: display)
        check(m.captureCaption == nil, "收起之后才读出来的：不再弹出来")
        // 4) Selecting a very long text with line breaks far away: counts to 2, the line is one line, truncated
        let long = "第一行很长很长的一段文字，用来看截断是不是正常\n第二行"
        list.append(ev(.drag, 3, t: 6, end: 7, x: 0.1, y: 0.4, selected: long))
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 3 && m.capturePulse == 4, "远处划选：数到 3")
        check(!(m.captureCaption ?? "\n").contains("\n") && (m.captureCaption ?? "").contains("…"), "划选很长的字：一行、截断（\(caption())）")
        // 5) Name unknown: only the action word ("Pointing here"); a drag with no selected text: "Drag"
        check(PillController.captionText(ev(.point, 9, t: 1)) == L.t("act.pointPlain"), "不知道指着什么：只有动作词“\(L.t("act.pointPlain"))”")
        check(PillController.captionText(ev(.drag, 9, t: 1, selected: "")) == L.t("act.drag"), "拖动、没选中字：“\(L.t("act.drag"))”")
        // 6) A new one replaced right away: switches in place to the last one
        list.append(ev(.click, 4, t: 9, x: 0.8, y: 0.8, element: "按钮「A」"))
        pill.captured(list, since: -.infinity, display: display)
        list.append(ev(.drag, 5, t: 9.6, end: 10, x: 0.8, y: 0.8, selected: "选中的字"))
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 4 && m.captureCaption == PillController.captionText(list.last!), "单击后马上在原处划选：只数划选（4 个），马上换成“\(caption())”")
        // 7) Stopped: the line goes away, anything after that is ignored; a new recording counts from zero
        pill.set(.processing("…"))
        check(m.captureCaption == nil, "停止录制：上方那一句收起")
        list.append(ev(.click, 6, t: 12, x: 0.2, y: 0.9))
        pill.captured(list, since: -.infinity, display: display)
        check(m.captures == 4, "停了之后读出来的、补记的：不再数")
        pill.set(.idle)
        pill.set(.starting)
        pill.set(.recording)
        check(m.captures == 0 && m.captureCaption == nil, "新的一段：从零数")
        // 8) Only the last few seconds are passed in (InputTracker.recentActions): what's outside those seconds is settled by its last result, and counting continues
        let a = ev(.click, 11, t: 1, x: 0.1, y: 0.1), b = ev(.click, 12, t: 20, x: 0.9, y: 0.9)
        pill.captured([a], since: -9, display: display)
        pill.captured([b], since: 10, display: display)
        check(m.captures == 2, "前一个出了那几秒（没再传）：定下来算 1 个，加上新的一共 2 个（\(m.captures)）")
        var p1 = ev(.point, 13, t: 30, end: 31, x: 0.5, y: 0.5); p1.element = nil
        pill.captured([p1], since: 21, display: display)
        pill.captured([p1, ev(.click, 14, t: 31.5, x: 0.5, y: 0.5)], since: 21.5, display: display)
        let k14 = ev(.click, 14, t: 31.5, x: 0.5, y: 0.5)
        pill.captured([k14], since: 30.5, display: display)
        check(m.captures == 3, "被顶掉的指向出了那几秒：不算（3 个：\(m.captures)）")
        // Double and triple clicks: the preceding single click is replaced (InputTracker.addClick deletes it); one that vanished within those seconds was removed and doesn't count
        let c1 = ev(.click, 15, t: 40, x: 0.3, y: 0.3)
        var c2 = ev(.click, 16, t: 40.3, x: 0.3, y: 0.3, clicks: 2), c3 = ev(.click, 17, t: 40.6, x: 0.3, y: 0.3, clicks: 3)
        c2.selectedText = "word"; c3.selectedText = "a line"
        pill.captured([k14, c1], since: 30, display: display)
        check(m.captures == 4, "单击：4 个（\(m.captures)）")
        pill.captured([k14, c2], since: 30.3, display: display)
        check(m.captures == 4, "双击换掉了这次单击：还是 4 个（\(m.captures)）")
        pill.captured([k14, c3], since: 30.6, display: display)
        check(m.captures == 4, "再三击：还是 4 个（\(m.captures)）")
        pill.captured([c3], since: 60, display: display)
        pill.captured([ev(.click, 18, t: 70, x: 0.8, y: 0.1)], since: 60, display: display)
        check(m.captures == 5, "三击出了那几秒定下来算 1 个，再一个单击：5 个（\(m.captures)）")
        pill.set(.idle)
        // Taken from newest to oldest: stops at a cursor move older than those seconds; a click held for a long time before release (starts early, recorded late) still counts
        var trail: [InputEvent] = (0..<50).map { InputEvent(kind: .move, t: Double($0) / 10, x: 0, y: 0) }
        trail.append(ev(.click, 21, t: 4.9))   // Settled long ago (the cursor moved for 15 seconds after it was recorded)
        trail += (50..<200).map { InputEvent(kind: .move, t: Double($0) / 10, x: 0, y: 0) }
        trail.append(ev(.click, 22, t: 2))   // Held 18 seconds before release
        trail.append(ev(.point, 23, t: 19, end: 19.8))
        let ax: [Int: (text: String?, element: String?, stale: Bool)] = [22: (nil, "按钮「提交」", false), 23: ("", "按钮「好」", false)]
        let recent = InputTracker.recentActions(trail, ax: ax, now: 19.9, pressedAt: nil, axTrusted: true)
        check(recent.events.map { $0.id ?? 0 } == [22, 23] && recent.events.last?.element == "按钮「好」" && recent.since == 9,
              "最近几秒：从最新那个开始往前 10 秒，只取 \(recent.events.map { $0.id ?? 0 })（不含早就定了的、不含移动），带上读出的名字")
        let pressed = InputTracker.recentActions(trail, ax: ax, now: 19.9, pressedAt: 3, axTrusted: true)
        check(pressed.events.map { $0.id ?? 0 } == [21, 22, 23], "正按着鼠标（按下在 3 秒）：从按下的时刻往前留，\(pressed.events.map { $0.id ?? 0 })")
        let reading = InputTracker.recentActions(trail, ax: [23: ("", "按钮「好」", false)], now: 19.9, pressedAt: nil, axTrusted: true)
        check(reading.events.map { $0.id ?? 0 } == [21, 22, 23], "还在读选中的字（22 号）：从它开始的时刻往前留，\(reading.events.map { $0.id ?? 0 })")

        // Accessibility stuck for a long time (a click every 8 seconds, names never read): after it has moved forward several times, the returned since must be the one actually used;
        // otherwise a single click in between whose name was read long ago would be dropped as "replaced by a double click", and the pill would be 1 short for a while
        do {
            let video = PillController.videoSize(display)
            pill.set(.idle); pill.set(.starting); pill.set(.recording)
            var evs: [InputEvent] = [], axr: [Int: (text: String?, element: String?, stale: Bool)] = [:]
            var dips: [String] = []
            @MainActor func note(_ id: Int, _ now: Double) {
                let r = InputTracker.recentActions(evs, ax: axr, now: now, pressedAt: nil, touched: evs.last { $0.id == id }?.t, axTrusted: true)
                pill.captured(r.events, since: r.since, display: display)
                var cur = evs.filter { $0.kind != .move }
                for i in cur.indices { if let k = cur[i].id, let a = axr[k] { cur[i].selectedText = a.text; cur[i].element = a.element } }
                let truth = PostProcessor.importantEvents(cur, W: video.width, H: video.height).count
                if truth != m.captures { dips.append(String(format: "t=%.1f 胶囊 %d 应为 %d", now, m.captures, truth)) }
            }
            func moves(_ a: Double, _ b: Double) { for t in stride(from: a, to: b, by: 0.1) { evs.append(InputEvent(kind: .move, t: t, x: (t * 0.37).truncatingRemainder(dividingBy: 1), y: 0.5)) } }
            moves(30, 33)
            evs.append(ev(.click, 1, t: 33, x: 0.05, y: 0.9)); note(1, 33.05)
            axr[1] = (nil, "按钮「X」", false); note(1, 33.1)
            for k in 0..<5 {
                let t = 40 + Double(k) * 8
                moves(t - 6.9, t)
                evs.append(ev(.click, k + 2, t: t, x: 0.15 + Double(k) * 0.15, y: 0.2)); note(k + 2, t + 0.05)
            }
            moves(72.1, 80)
            for k in 0..<5 { axr[k + 2] = (nil, "按钮「D\(k)」", false); note(k + 2, 80) }
            check(dips.isEmpty && m.captures == 6, "辅助功能卡住 40 秒、中间夹着早就读完的单击：一直和录完一样，最后 6 个（\(m.captures)）\(dips)")
            pill.set(.idle)
        }

        // 9) Cross-check: a random recording (cursor moves, points, single / double / triple clicks / long presses (none recorded), selections, long drags, names and selected text arriving late),
        //    telling the pill about each recorded event and each name read, as InputTracker does; afterwards the pill's count == the number listed after recording
        struct Rand { var s: UInt64; mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) } }
        let video = PillController.videoSize(display)
        let runs = args.count >= 3 ? Int(args[2]) ?? 3000 : 3000
        let trace = args.count >= 4 && args[3] == "-trace" ? runs : -1   // Debug: --capture-feedback-check <seed> -trace prints it step by step
        var mismatches = 0, totalActions = 0
        for seed in 1...runs {
            var r = Rand(s: UInt64(seed) &* 0x9E3779B97F4A7C15)
            pill.set(.idle); pill.set(.starting); pill.set(.recording)
            var events: [InputEvent] = [], axr: [Int: (text: String?, element: String?, stale: Bool)] = [:]
            var pending: [(at: Double, id: Int, text: String?, el: String?)] = []
            var nid = 0, t = 0.0
            var down: (t: Double, x: Double, y: Double, drag: Bool, until: Double)?
            let spots: [(Double, Double)] = [(0.2, 0.2), (0.205, 0.2), (0.6, 0.5), (0.62, 0.52), (0.9, 0.9)]
            let names = ["提交", "A", "Invalid email"]
            var spot = spots[0]
            func pick() -> String { names[Int(r.next() * Double(names.count)) % names.count] }
            @MainActor func notify(_ id: Int) {
                let touched = events.last { $0.id == id }?.t
                let rr = InputTracker.recentActions(events, ax: axr, now: t, pressedAt: down?.t, touched: touched, axTrusted: true)
                pill.captured(rr.events, since: rr.since, display: display)
                if trace == seed {
                    var all = events.filter { $0.kind != .move }
                    for i in all.indices { if let id = all[i].id, let a = axr[id] { all[i].selectedText = a.text; all[i].element = a.element } }
                    let truth = PostProcessor.importantEvents(all, W: video.width, H: video.height).map { all[$0].id ?? 0 }
                    print(String(format: "  t=%.1f since=%.1f", t, rr.since), "胶囊", m.captures, "现在该是", truth.count, "窗口:", rr.events.map { "\($0.id ?? 0)\($0.kind.rawValue)@\(String(format: "%.1f", $0.t))" }, "列:", truth.suffix(6))
                }
            }
            @MainActor func add(_ e: inout InputEvent) { nid += 1; e.id = nid; events.append(e); notify(nid) }
            let end = 20 + r.next() * 100
            while t < end {
                t += 0.1
                events.append(InputEvent(kind: .move, t: t, x: r.next(), y: r.next()))
                let due = pending.filter { $0.at <= t }
                pending.removeAll { $0.at <= t }
                for p in due { axr[p.id] = (p.text, p.el, false); notify(p.id) }
                if let d = down, t >= d.until {
                    down = nil
                    if d.drag {
                        var e = InputEvent(kind: .drag, t: d.t, x: d.x, y: d.y); e.endT = t; e.endX = d.x + 0.05; e.endY = d.y
                        add(&e)
                        pending.append((t + 0.2 + r.next() * 3.4, nid, r.next() < 0.7 ? pick() : "", nil))
                    }
                    // Released without dragging (single, double, triple click, long press): not recorded, as in InputTracker (only selections and wiggles are recorded)
                } else if down == nil {
                    let x = r.next()
                    if x < 0.02 {
                        spot = spots[Int(r.next() * 5) % 5]
                        var e = InputEvent(kind: .point, t: t - 0.5 - r.next() * 1.5, x: spot.0, y: spot.1); e.endT = t
                        add(&e)
                        pending.append((t + r.next() * 0.3, nid, nil, "文本「\(pick())」"))
                    } else if x < 0.07 {
                        if r.next() > 0.5 { spot = spots[Int(r.next() * 5) % 5] }
                        let drag = x >= 0.055
                        // Pressing right after pointing and talking (PointingTracker records the point at the press)
                        if r.next() < 0.3 { var e = InputEvent(kind: .point, t: t - 1, x: spot.0, y: spot.1); e.endT = t; add(&e); pending.append((t + 0.1, nid, nil, nil)) }
                        let hold = drag ? 0.3 + (r.next() < 0.2 ? 6 + r.next() * 6 : r.next() * 2) : (r.next() < 0.05 ? 6 + r.next() * 4 : 0.05 + r.next() * 0.2)
                        down = (t, spot.0, spot.1, drag, t + hold)
                    }
                }
            }
            down = nil
            for p in pending.sorted(by: { $0.at < $1.at }) { t = max(t, p.at); axr[p.id] = (p.text, p.el, false); notify(p.id) }
            var final = events.filter { $0.kind != .move }
            for i in final.indices { if let id = final[i].id, let a = axr[id] { final[i].selectedText = a.text; final[i].element = a.element } }
            let want = PostProcessor.importantEvents(final, W: video.width, H: video.height).count
            totalActions += want
            if m.captures != want {
                mismatches += 1
                if mismatches <= 5 { print("  ✗ 对拍不一致：seed \(seed) 胶囊 \(m.captures) 录完 \(want)：", final.map { "\($0.kind.rawValue)\($0.clickCount.map { "×\($0)" } ?? "")@\(String(format: "%.1f", $0.t))" }.joined(separator: " ")) }
            }
        }
        check(mismatches == 0, "对拍 \(runs) 段随机录制（录完一共列出 \(totalActions) 个操作）：胶囊上的数和录完列出的数都一样（不一样的 \(mismatches) 段）")
        pill.set(.idle)
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }
}

// Benchmark: after recording for a long time (an hour: about 36,000 cursor moves at 10 Hz, over a thousand actions), how long telling the pill about each recorded action takes (on the main thread).
// Before: a pass over all events + comparing all actions pairwise (importantEvents); now: only the last captureWindow seconds
//   SayHere --capture-bench
if args.count >= 2, args[1] == "--capture-bench" {
    MainActor.assumeIsolated {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        for actions in [100, 300, 1000] {
            var events: [InputEvent] = []
            let minutes = 60.0, step = minutes * 60 / Double(actions)
            var id = 0
            for k in 0..<Int(minutes * 600) {   // Cursor moves at 10 Hz
                let t = Double(k) / 10
                events.append(InputEvent(kind: .move, t: t, x: Double(k % 97) / 97, y: Double(k % 89) / 89))
                if id < actions, t >= (Double(id) + 0.5) * step {
                    id += 1
                    var e = InputEvent(kind: id % 3 == 0 ? .point : .click, t: t, x: Double(id % 17) / 17, y: Double(id % 11) / 11)
                    e.id = id; e.button = "left"; e.clickCount = 1; e.element = "按钮「提交\(id)」"
                    if e.kind == .point { e.endT = t }
                    events.append(e)
                }
            }
            let now = events.last!.t
            // The old way (about two notifications per action)
            var c = CACurrentMediaTime()
            let runs = 5
            for _ in 0..<runs {
                let list = events.filter { $0.kind != .move }
                _ = PostProcessor.importantEvents(list, W: 1920, H: 1247)
            }
            let old = (CACurrentMediaTime() - c) / Double(runs) * 1000
            // Now
            PillController.shared.set(.recording)
            PillController.shared.captured([], since: 0, display: display)   // Warm up first (the first screen lookup)
            c = CACurrentMediaTime()
            for _ in 0..<runs {
                let recent = InputTracker.recentActions(events, ax: [:], now: now, pressedAt: nil, axTrusted: false)
                PillController.shared.captured(recent.events, since: recent.since, display: display)
            }
            let new = (CACurrentMediaTime() - c) / Double(runs) * 1000
            PillController.shared.set(.idle)
            print(String(format: "%d 个操作、%d 条事件：以前每次 %.2f ms（每个操作约两次），现在每次 %.3f ms", actions, events.count, old, new))
        }
    }
    exit(0)
}

// Debug: render a few looks of the pill noting actions while recording into one image (bottom, docked left / right)
//   SayHere --capture-preview <output.png>
if args.count >= 3, args[1] == "--capture-preview" {
    MainActor.assumeIsolated {
        func pill(_ captures: Int, caption: String? = nil, dock: PillDock = .bottom) -> some View {
            let m = PillModel()
            m.phase = .recording; m.elapsed = 14; m.dock = dock
            m.levels = (0..<15).map { i in 0.25 + 0.6 * abs(sin(Double(i) * 0.9)) }
            m.captures = captures
            m.captureCaption = caption
            return PillView(model: m).frame(width: dock == .bottom ? 600 : 380, height: dock == .bottom ? 100 : 320)
        }
        var point = InputEvent(kind: .point, t: 1, x: 0.4, y: 0.4); point.element = "文本「Invalid email」"
        var select = InputEvent(kind: .drag, t: 3, x: 0.4, y: 0.4); select.selectedText = "把价格改成每月 15 美元，含税"
        var click = InputEvent(kind: .click, t: 5, x: 0.4, y: 0.4); click.button = "left"; click.clickCount = 1
        let view = HStack(alignment: .center, spacing: 24) {
            VStack(spacing: 0) {
                pill(0)
                pill(1, caption: PillController.captionText(point))
                pill(3, caption: PillController.captionText(select))
                pill(12, caption: PillController.captionText(click))
                pill(2)
            }
            HStack(spacing: 0) {
                pill(2, caption: PillController.captionText(point), dock: .left)
                // A very long line (a German triple-click selection): the side window is only 380 wide, so the end becomes "…" rather than being cut off
                pill(1, caption: "Dreifachklick zum Auswählen von „Bitte geben Sie eine gültige E-Mail-Adresse ein, damit wir…“", dock: .right)
            }
            .background(Color.black.opacity(0.05))
        }
        .padding(20)
        .background(LinearGradient(colors: [Color(white: 0.93), Color(white: 0.78)], startPoint: .top, endPoint: .bottom))
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.cgImage {
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[2]))
            print("ok", img.width, img.height)
        }
    }
    exit(0)
}

// Self-check: the word-learning notices say why they ask: "You changed JRM to GLM. Add GLM to your dictionary?" / "Added to dictionary: GLM (was heard as JRM)";
// when it's unclear what it was corrected from (several words, original unknown) the old wording stays; the text in all 32 languages fits both words; one pass of editing in the result card (temporary vocabulary)
//   SayHere --learn-wording-check
if args.count >= 2, args[1] == "--learn-wording-check" {
    MainActor.assumeIsolated {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        // 1) Every language: both sentences contain %1$@ and %2$@ and can be filled in; the "quote" one has one %@; the "noted" key is no longer used
        let dir = URL(fileURLWithPath: "Resources/i18n")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        var bad: [String] = []
        for f in files {
            guard let d = try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(f))) as? [String: String] else { bad.append(f); continue }
            for k in ["learn.askFix", "learn.addedFix"] {
                guard let v = d[k], v.contains("%1$@"), v.contains("%2$@"), !v.replacingOccurrences(of: "%1$@", with: "").replacingOccurrences(of: "%2$@", with: "").contains("%"),
                      String(format: v, "Sofia", "Sophia").contains("Sophia") else { bad.append("\(f) \(k)"); continue }
            }
            for k in ["capture.quote"] where d[k]?.components(separatedBy: "%@").count != 2 { bad.append("\(f) \(k)") }
            if d["capture.noted"] != nil { bad.append("\(f) capture.noted 不用了") }
            for k in ["capture.help"] where (d[k] ?? "").isEmpty { bad.append("\(f) \(k)") }
            if d["learn.remember"] != nil { bad.append("\(f) learn.remember 不用了") }
        }
        check(files.count == 32 && bad.isEmpty, "\(files.count) 种语言的新文案都在、占位符对 \(bad)")
        // 2) When to say "what it was corrected from"
        let one = CorrectionLearner.fixPair(["Sophia"], from: ["Sophia": "Sofia"])
        check(one?.from == "Sofia" && one?.to == "Sophia", "一个词、知道原来是 Sofia：说改过来的")
        check(CorrectionLearner.fixPair(["Sophia", "GLM"], from: ["Sophia": "Sofia", "GLM": "JRM"]) == nil, "两个词：照旧（“把 Sophia、GLM 加入词表？”）")
        check(CorrectionLearner.fixPair(["Sophia"], from: [:]) == nil, "不知道原来是什么：照旧")
        check(CorrectionLearner.fixPair(["Sophia"], from: ["Sophia": "Sophia"]) == nil, "原来的和改成的一样：照旧")
        check(CorrectionLearner.fixPair(["GLM"], from: ["GLM": "这一整句话都被改写成了别的样子，所以原来的那一段很长很长"]) == nil, "原来的很长（整句改写）：照旧")
        check(CorrectionLearner.fixPair(["GLM"], from: ["GLM": "J\nRM"]) == nil, "原来的跨行：照旧")
        let ask = CorrectionLearner.askText(["Sophia"], from: ["Sophia": "Sofia"]), added = CorrectionLearner.addedText(["Sophia"], from: ["Sophia": "Sofia"])
        check(ask == L.t("learn.askFix", "Sofia", "Sophia") && added == L.t("learn.addedFix", "Sofia", "Sophia"), "问：“\(ask)” 加了：“\(added)”")
        if L.code == "zh-Hans" {
            check(ask == "把 Sofia 改成了 Sophia，加进词表？" && added == "已加入词表：Sophia（刚才认成了 Sofia）", "中文：如实说（只是加进词表，不是替换规则）")
        }
        // Originals of Chinese characters joined per character (the learning key "这 目 前" stays as is): shown without spaces; Latin-script words keep their spaces
        check(CorrectionLearner.fixPair(["铮沐剑一"], from: ["铮沐剑一": "这 目 前"])?.from == "这目前", "读音相近的中文：显示“这目前”，不是“这 目 前”")
        check(CorrectionLearner.fixPair(["智谱"], from: ["智谱": "知 普"])?.from == "知普", "知 普 → 显示“知普”")
        check(CorrectionLearner.fixPair(["OpenAI"], from: ["OpenAI": "Open AI"])?.from == "Open AI", "拉丁字母的词之间照留空格（Open AI）")
        check(CorrectionLearner.displayText("用 GLM 跑 一 下") == "用GLM跑一下" && CorrectionLearner.displayText("김 민수") == "김 민수", "汉字旁边的空格去掉、韩文词之间的照留")
        check(CorrectionLearner.askText(["A", "B"], from: [:]) == L.t("learn.ask", ["A", "B"].joined(separator: L.t("clip.listSep"))), "照旧的说法不变")
        check(CorrectionLearner.plainWording(added) == L.t("learn.added", "Sophia") && CorrectionLearner.plainWording(ask) == L.t("learn.ask", "Sophia")
              && CorrectionLearner.plainWording("别的提示") == "别的提示", "自测用的换回原来的说法：对得上")
        // 3) Changing JRM to GLM in the result card: added automatically, saying "Added to dictionary: GLM (was heard as JRM)"; editing again after Undo asks "You changed JRM to GLM. Add GLM to your dictionary?" + "Add"
        let endTestVocabulary = useTestVocabulary()
        let pill = PillController.shared
        pill.dismissNotices()
        @MainActor func shown() -> String { if case .notice(let t) = pill.model.phase { return t }; return "无" }
        let before = "去看一下 JRM 的存档", after = "去看一下 GLM 的存档"
        CorrectionLearner.learn(baseline: before, final: after, speech: [before])
        check(Vocabulary.terms == ["GLM"] && shown() == L.t("learn.addedFix", "JRM", "GLM"), "改对了：加进词表，说“\(shown())”")
        pill.model.onNoticeAction()   // Undo
        check(Vocabulary.terms.isEmpty && Vocabulary.wasRejected("GLM"), "点撤销：拿掉，记成撤销过的")
        pill.dismissNotices()
        CorrectionLearner.learn(baseline: before, final: after, speech: [before])
        check(shown() == L.t("learn.askFix", "JRM", "GLM") && pill.model.noticeAction == L.t("learn.add") && pill.model.noticeProminent,
              "撤销过的又改对：问“\(shown())”+“\(pill.model.noticeAction)”")
        pill.model.onNoticeAction()   // Add
        var done = ""
        if case .done(let t) = pill.model.phase { done = t }
        check(Vocabulary.terms == ["GLM"] && done == L.t("learn.addedFix", "JRM", "GLM"), "点了：加进词表，说“\(done)”")
        pill.dismissNotices()
        endTestVocabulary()
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }
}

// Self-check: how action lines are written (SessionWriter.actionDetail: "> Pointing at ... (00:07, Safari, screenshot `/…/1.jpg`)"): the "screenshot" label in all 32 languages yields the path when parsed
// and strips cleanly; the two old formats from 0.7.1 and earlier are still recognized; the result card, the human-readable version and the "Help improve Say Here" line matching never include the word "screenshot";
// a one-time tip the first time action lines are pasted into an agent (ActionLineTip)
//   SayHere --action-line-check
if args.count >= 2, args[1] == "--action-line-check" {
    MainActor.assumeIsolated {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "✓" : "✗", what); if !ok { failed += 1 } }
        let path = "/Users/John (Work)/.sayhere/x7w4/1.jpg"
        // 1) The "screenshot" label in every language: no commas, parentheses, backticks or slashes, not too long; lines written with it parse back to the path and strip cleanly
        let dir = URL(fileURLWithPath: "Resources/i18n")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        // Screen names written in 0.7.2 action lines (each language's act.screen; only 0.7.2 wrote them, this version doesn't and the key is gone): lines already recorded must still be recognized. Languages not in the table (added later) are only checked without a screen name
        let oldScreenLabels: [String: String] = [
            "ar.json": "الشاشة «%@»",
            "ca.json": "pantalla «%@»",
            "cs.json": "obrazovka „%@“",
            "da.json": "skærm “%@”",
            "de.json": "Bildschirm „%@“",
            "el.json": "οθόνη «%@»",
            "en.json": "screen “%@”",
            "es.json": "pantalla «%@»",
            "fi.json": "näyttö ”%@”",
            "fr.json": "écran « %@ »",
            "he.json": "מסך „%@”",
            "hi.json": "स्क्रीन “%@”",
            "hu.json": "képernyő: „%@”",
            "id.json": "layar “%@”",
            "it.json": "schermo «%@»",
            "ja.json": "画面「%@」",
            "ko.json": "화면 ‘%@’",
            "ms.json": "skrin “%@”",
            "nb.json": "skjerm «%@»",
            "nl.json": "scherm ‘%@’",
            "pl.json": "ekran „%@”",
            "pt-BR.json": "tela “%@”",
            "pt-PT.json": "ecrã «%@»",
            "ro.json": "ecranul „%@”",
            "ru.json": "экран «%@»",
            "sv.json": "skärm ”%@”",
            "th.json": "หน้าจอ “%@”",
            "tr.json": "“%@” ekranı",
            "uk.json": "екран «%@»",
            "vi.json": "màn hình “%@”",
            "zh-Hans.json": "屏幕「%@」",
            "zh-Hant.json": "螢幕「%@」"
        ]
        var bad: [String] = []
        for f in files {
            guard let d = try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(f))) as? [String: String],
                  let shot = d["act.shot"], let point = d["act.point"], let plain = d["act.pointPlain"] else { bad.append(f); continue }
            let label = shot.replacingOccurrences(of: "%@", with: "")
            if shot.components(separatedBy: "%@").count != 2 || !(shot.hasSuffix(": %@") || shot.hasSuffix("：%@"))
                || label.contains(where: { ",()（）`/".contains($0) }) || label.count > 30 {
                bad.append("\(f) act.shot"); continue
            }
            let screen = oldScreenLabels[f].map { String(format: $0, "DELL U2720Q (2)") }
            for action in [String(format: point, "button「Foo, Bar (beta)」"), plain] {
                // Both without a screen name (this version) and 0.7.2's with a screen name (actions on another screen, multi-screen recording) are recognized
                for extra in [""] + (screen.map { [$0 + ", "] } ?? []) {
                let line = "> " + action + " (00:07-00:09, Foo (Beta), " + extra + String(format: shot, "`" + path + "`") + ")"
                let l = Clipboard.parse(line).first?.first
                let key = Contribute.actionKey(line)
                if l?.image?.path != path || l?.isAction != true || l?.text.contains(label.trimmingCharacters(in: .whitespaces)) == true
                    || l?.text.contains("`") == true || key.shot != 1 || (!extra.isEmpty && l?.text.contains(screen ?? "") != true) {
                    bad.append("\(f): \(l?.text ?? "nil") \(key)")
                }
                }
            }
        }
        check(files.count == 32 && bad.isEmpty, "32 种语言写出来的操作行（和 0.7.2 带屏幕名的）：解析得出截图路径（路径里有括号、空格），“截图”两个字去干净、屏幕名留着，“帮助改进”认得出 \(bad)")
        // 2) How this version writes it
        var ev = InputEvent(kind: .point, t: 7, x: 0.5, y: 0.5); ev.endT = 9; ev.app = "Safari"; ev.element = "文本「Invalid email」"
        let frame = KeyFrame(eventIndex: 0, file: URL(fileURLWithPath: path), selectedText: nil, selectionFromOCR: false)
        let md = SessionWriter.markdown(dir: URL(fileURLWithPath: "/tmp/x7w4"), events: [ev], keep: [0], frames: [0: frame],
                                        transcript: TranscriptOutput(language: nil, model: "test", prompt: nil,
                                                                     segments: [.init(start: 7, end: 9, text: "这个报错不对。")]),
                                        transcriptError: nil)
        let want = "> " + L.t("act.point", "文本「Invalid email」") + " (00:07-00:09, Safari, " + L.t("act.shot", "`" + path + "`") + ")"
        check(md.hasPrefix(want + "\n\n"), "写出来：\(md.components(separatedBy: "\n").first ?? "")")
        if L.code == "zh-Hans" { check(want == "> 指着 文本「Invalid email」 (00:07-00:09, Safari, 截图：`\(path)`)", "中文：指着 …（…, 截图：`路径`）") }
        if L.code == "en" { check(want == "> Pointing at 文本「Invalid email」 (00:07-00:09, Safari, screenshot: `\(path)`)", "英文：Pointing at …, screenshot: `path`（元素名照系统给的写）") }
        // 3) Old formats still recognized (0.7.1 and earlier: path in backticks, no "screenshot"; earlier still: no backticks; in test builds no colon after "screenshot")
        for old in ["> 指着 文本「Invalid email」 (00:07, Safari, 截图 `\(path)`)", "> Pointing at text「Invalid email」 (00:07, Safari, screenshot `\(path)`)",
                    "> 指向 文本「Invalid email」 (00:07, Safari, `\(path)`)", "> 指向 文本「Invalid email」 (00:07, Safari, \(path))",
                    "> Point at text「Invalid email」 (00:07-00:09, Safari, `\(path)`)"] {
            let l = Clipboard.parse(old).first?.first
            check(l?.image?.path == path && l?.text.hasSuffix("(Safari)") == true && Contribute.actionKey(old).shot == 1, "旧写法：\(l?.text ?? "nil")")
        }
        // 4) The description on the result card and the human-readable version: no word "screenshot", no path
        let label = L.t("act.shot", "").trimmingCharacters(in: .whitespaces)
        let draft = ResultDraft(session: md, dir: URL(fileURLWithPath: "/tmp/x7w4"))
        let caption = draft.units.first { $0.kind == .action }?.caption ?? ""
        check(!caption.isEmpty && !caption.contains(label) && !caption.contains("/") && draft.units.first { $0.kind == .action }?.image?.path == path,
              "结果卡片上的说明：“\(caption)”")
        let human = Clipboard.readableText(Clipboard.parse(md)), numbered = Clipboard.numberedText(Clipboard.parse(md))
        check(!human.contains(label) && !numbered.contains(label) && !numbered.contains("`"), "给人看的版本：\(human) / 标图号的：\(numbered)")
        // 5) The first time action lines are pasted into an agent: a one-time tip
        let mem = MemoryDefaults()
        ActionLineTip.settings = mem
        let pill = PillController.shared
        pill.dismissNotices()
        check(ActionLineTip.hasActionLines(md) && ActionLineTip.hasActionLines("> 点击 (00:04, Safari)")
              && !ActionLineTip.hasActionLines("就一句话\n\n> 这是引用，不是操作"), "认得出哪些文字带操作行")
        ActionLineTip.pasted(md, agentVersion: false)
        check(!pill.hasNotice(tag: ActionLineTip.tag), "贴的不是给 Agent 的版本（飞书、微信……没有操作行）：不提示")
        ActionLineTip.pasted("就一句话", agentVersion: true)
        check(!pill.hasNotice(tag: ActionLineTip.tag), "给 Agent 的、但只有说的话：不提示")
        ActionLineTip.pasted(md, agentVersion: true)
        var shown = ""
        if case .notice(let t) = pill.model.phase { shown = t }
        check(shown == L.t("tip.actionLine") && pill.model.noticeAction == L.t("tip.gotIt") && mem.bool(forKey: ActionLineTip.key),
              "第一次往 Agent 里粘出操作行：胶囊上“\(shown)”+“\(pill.model.noticeAction)”，记下说过了")
        check(pill.model.noticeWrap && pill.noticeWidthForTesting <= PillController.wrapWidth + 200,
              "这条提示可以折成两行（不截断），胶囊不超过 \(Int(PillController.wrapWidth)) + 按钮宽")
        check(["text", "changed", "read", "terminal", "sent"].allSatisfy(ActionLineTip.shownVerdicts.contains)
              && !["missed", "missed_blind", "unreadable", "focus_moved", "app_switched"].contains(where: ActionLineTip.shownVerdicts.contains),
              "只在确定贴进去了（核对出来、终端里、按了回车）才说；没贴进去、说不准的不说")
        pill.model.onNoticeAction()
        check(pill.model.phase == .idle, "点“了解”：收起，什么都不说")
        ActionLineTip.pasted(md, agentVersion: true)
        check(!pill.hasNotice(tag: ActionLineTip.tag), "第二次：不再提示")
        pill.dismissNotices()
        ActionLineTip.settings = .standard
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }
}

// Timing: how far the line above the pill lags behind the on-screen action while recording: for a wiggle (simulated 120 Hz cursor, resting still after stopping), milliseconds from stopping to being recorded (onGesture)
// and from being recorded to the line appearing (set synchronously in PillController.captured). The detection logic is untouched, only measured
//   SayHere --capture-timeline
if args.count >= 2, args[1] == "--capture-timeline" {
    MainActor.assumeIsolated {
        let o = CGPoint(x: 800, y: 500)
        let styles: [(String, Double, (Double) -> CGPoint)] = [
            ("左右晃 25pt 2.5Hz", 1.5, { t in CGPoint(x: o.x + 25 * sin(2 * .pi * 2.5 * t), y: o.y) }),
            ("左右晃 40pt 3Hz", 1.5, { t in CGPoint(x: o.x + 40 * sin(2 * .pi * 3 * t), y: o.y) }),
            ("绕圈 r40 1.5圈/秒", 1.5, { t in CGPoint(x: o.x + 40 * cos(2 * .pi * 1.5 * t), y: o.y + 40 * sin(2 * .pi * 1.5 * t)) }),
            ("慢慢来回 60pt 1Hz", 2.5, { t in CGPoint(x: o.x + 60 * sin(2 * .pi * 1 * t), y: o.y) }),
            ("大幅来回 500pt 2Hz", 2, { t in CGPoint(x: o.x + 250 * sin(2 * .pi * 2 * t), y: o.y + 20 * sin(2 * .pi * 1.3 * t)) }),
        ]
        let pill = PillController.shared, display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        print("样式 | 亮起（从开始晃） | 停手 → 记下 | 记下 → 那一句出现 | 停手 → 那一句出现（再加淡入 200ms）")
        for (name, seconds, f) in styles {
            let tr = PointingTracker()
            tr.sensitivity = PointerSensitivity.defaultValue
            tr.reset(hard: true)
            var gestureAt: Double?, litAt: Double?, captionAt: Double?
            var curT = 0.0
            pill.set(.idle); pill.set(.starting); pill.set(.recording)
            tr.onGesture = { start, end, center, _ in
                guard gestureAt == nil else { return }
                gestureAt = curT
                var e = InputEvent(kind: .point, t: start, x: Double(center.x / 1512), y: Double(center.y / 982)); e.endT = end; e.id = 1
                let c0 = CACurrentMediaTime()
                pill.captured([e], since: -.infinity, display: display)
                if pill.model.captureCaption != nil { captionAt = (CACurrentMediaTime() - c0) * 1000 }
            }
            // Wiggle for `seconds` seconds, easing off over the last 0.15 seconds (a real hand doesn't stop dead), then rest still (tremor ±0.5pt) for 1.5 seconds
            let stop = seconds
            var t = 0.0
            let end = f(stop)
            while t < stop + 1.5, gestureAt == nil {
                let p: CGPoint
                if t < stop - 0.15 { p = f(t) }
                else if t < stop { let k = (t - (stop - 0.15)) / 0.15; let a = f(t); p = CGPoint(x: a.x + (end.x - a.x) * k, y: a.y + (end.y - a.y) * k) }
                else { p = CGPoint(x: end.x + 0.5 * sin(t * 40), y: end.y + 0.5 * cos(t * 33)) }
                curT = t
                tr.step(p, t: t)
                if litAt == nil, tr.laserOn { litAt = t }
                t += 1.0 / 120
            }
            func ms(_ x: Double?) -> String { x.map { String(format: "%.0f ms", $0 * 1000) } ?? "—" }
            print("\(name) | \(ms(litAt)) | \(ms(gestureAt.map { $0 - stop })) | \(captionAt.map { String(format: "%.1f ms", $0) } ?? "—") | \(ms(gestureAt.map { $0 - stop }))")
        }
        pill.set(.idle)
    }
    exit(0)
}

// Debug: mockups: the pill's one-time tip (bottom, docked right), and old vs. new text pasted into Claude
//   SayHere --action-line-preview <output dir>
if args.count >= 3, args[1] == "--action-line-preview" {
    MainActor.assumeIsolated {
        let out = URL(fileURLWithPath: args[2])
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        @MainActor func save(_ v: some View, _ name: String) {
            let r = ImageRenderer(content: v)
            r.scale = 2
            if let img = r.cgImage { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name)) }
        }
        @MainActor func pill(_ dock: PillDock) -> some View {
            let m = PillModel()
            m.phase = .notice(L.t("tip.actionLine")); m.noticeAction = L.t("tip.gotIt"); m.noticeIcon = "camera.fill"; m.dock = dock
            m.noticeWrap = true
            return PillView(model: m).frame(width: dock == .bottom ? 600 : 380, height: dock == .bottom ? 100 : 320)
        }
        save(HStack(spacing: 20) { pill(.bottom); pill(.right).background(Color.black.opacity(0.05)) }.padding(20)
            .background(LinearGradient(colors: [Color(white: 0.93), Color(white: 0.78)], startPoint: .top, endPoint: .bottom)), "tip-\(L.code).png")
        // Text pasted into Claude: the same recording, old format and new format
        let p = "/Users/you/.sayhere/2026-12-01-1030-x7w4"
        let zh = L.code.hasPrefix("zh")
        let old = zh ? "> 指向 文本「Invalid email」 (00:07-00:09, Safari, `\(p)/1.jpg`)\n\n这个报错提示写错了，应该说邮箱格式不对。\n\n> 点击 按钮「提交」 (00:14, Safari, `\(p)/2.jpg`)"
            : "> Point at text「Invalid email」 (00:07-00:09, Safari, `\(p)/1.jpg`)\n\nThis error message is wrong, it should say the email format is invalid.\n\n> Click button「Submit」 (00:14, Safari, `\(p)/2.jpg`)"
        let speech = zh ? "这个报错提示写错了，应该说邮箱格式不对。" : "This error message is wrong, it should say the email format is invalid."
        let new = "> " + L.t("act.point", zh ? "文本「Invalid email」" : "text「Invalid email」")
            + SessionWriter.actionDetail(time: "00:07-00:09", app: "Safari", shot: p + "/1.jpg")
            + "\n\n" + speech + "\n\n> " + L.t("act.click") + (zh ? " 按钮「提交」" : " button「Submit」")
            + SessionWriter.actionDetail(time: "00:14", app: "Safari", shot: p + "/2.jpg")
        @MainActor func box(_ title: String, _ text: String) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(white: 0.4))
                Text(text).font(.system(size: 13)).foregroundStyle(Color(white: 0.12)).fixedSize(horizontal: false, vertical: true)
                    .padding(14).frame(width: 520, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.white))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color(white: 0.85), lineWidth: 1))
            }
        }
        save(VStack(alignment: .leading, spacing: 18) {
            box(zh ? "以前（0.7.1）粘进 Claude 的文字" : "Before (0.7.1), pasted into Claude", old)
            box(zh ? "现在" : "Now", new)
        }.padding(24).background(Color(red: 0.96, green: 0.95, blue: 0.93)), "claude-\(L.code).png")
        try? (old + "\n\n----\n\n" + new + "\n").write(to: out.appendingPathComponent("claude-\(L.code).txt"), atomically: true, encoding: .utf8)
        print("ok")
    }
    exit(0)
}

// Self-check: in the timeline uploaded by "Help improve Say Here", actions deleted in the result card carry "removed": true (see Contribute.removedActions)
//   SayHere --contrib-removed-check
if args.count >= 2, args[1] == "--contrib-removed-check" {
    exit(Contribute.removedSelfCheck() ? 0 : 1)
}

// Debug: vocabulary import (--vocab-import-scan / -file / -preview, see the end of VocabularyImportSheet.swift)
VocabImportDebug.run(args)
// Debug: whether the fn interception is first in line (--fn-priority-check, see the end of FnKey.swift)
FnKeyDebug.run(args)
// Self-check: tone's app categories, examples, the period at sentence end (--tone-check, see the end of Tone.swift)
ToneDebug.run(args)

// Reaching here means launching the app normally (installing the fn key interception, the small pill...). If the command line still has an unknown --argument, most likely a debug command was mistyped,
// or it's an old build that doesn't have this command yet (when compilation failed, the previously built binary ran). Report an error and exit; this mustn't be treated as a normal launch:
// it happened on 2026-11-24, when an old debug build got --screen-filter-check, started the whole app and put its fn interception first in line, so the user's fn presses stopped starting recordings
// Look at the raw arguments with --use-vocabulary still in: given only that, with no other debug command, don't launch the app either
if let unknown = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") && $0 != AppInstall.relaunchArgument && $0 != AppInstall.ejectArgument }) {
    FileHandle.standardError.write(Data("SayHere: 不认识的参数 \(unknown)，不启动 App（调试命令要在这之前处理完并退出）\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }   // The program entry point is on the main thread anyway
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
