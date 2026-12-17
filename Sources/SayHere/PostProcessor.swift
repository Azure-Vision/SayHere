import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Recording session metadata (written to meta.json when recording stops; post-processing can also be rerun from it alone).
struct SessionMeta: Codable {
    var startedAt: Date
    var videoWidth: Int
    var videoHeight: Int
    var displayName: String? = nil
}

/// Key frame: the cropped screenshot and selected text for one event.
struct KeyFrame {
    var eventIndex: Int
    var file: URL                       // cropped screenshot N.jpg
    var selectedText: String? = nil     // the selected source text (Accessibility first, otherwise OCR)
    var selectionFromOCR = false
}

/// Processing after recording stops: drop unimportant events → transcribe while taking screenshots / OCR → write session.md and the other files.
enum PostProcessor {
    /// This recording's ID (written to .recording-id when recording starts; "Help improve" doesn't upload it, so it can't be tied to an account)
    static func recordingID(in dir: URL) -> String? {
        (try? String(contentsOf: dir.appendingPathComponent(".recording-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// This recording captured nothing: no speech and no mouse actions to list (going by the transcript.json and events.jsonl that run wrote)
    static func capturedNothing(dir: URL) -> Bool {
        let transcript = (try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))))
        guard transcript?.segments.isEmpty ?? true, transcript?.transcribeError == nil else { return false }   // a failed transcription doesn't count as capturing nothing
        return !hasListedActions(dir: dir)
    }

    /// Whether this recording has actions to list (clicks, pointing…, with screenshots): if so, copy and paste as usual even when transcription failed
    static func hasListedActions(dir: URL) -> Bool {
        let events = (try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
        return events.contains("\"shown\":true")
    }

    /// Transcription didn't succeed (no sentences, but a failure reason): returns the reason. The audio and screenshots are all there; the record stays and can be re-transcribed later
    static func transcribeFailure(dir: URL) -> String? {
        guard let t = try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))),
              t.segments.isEmpty else { return nil }
        return t.transcribeError
    }

    /// cloud / local: the cloud connection / local transcriber already transcribing during recording (results are taken after stop); with neither, per the settings,
    /// replay the audio to the cloud or transcribe the whole recording locally
    /// target: what kind of place the result will be pasted into (read in the background right after recording ends, see ToneTarget.category): the tone follows it. nil (command-line rerun) = no tone
    static func run(dir: URL, events allEvents: [InputEvent], meta: SessionMeta, cloud: CloudTranscriber? = nil,
                    local: LocalStreamTranscriber? = nil, live: LiveShots? = nil, reuse: TranscriptOutput? = nil,
                    target targetTask: Task<ToneCategory?, Never>? = nil, screenContext: ScreenContextRead? = nil,
                    progress: @escaping (String) -> Void) async throws -> URL {
        let videoURL = Storage.videoURL(in: dir)
        let asset = AVURLAsset(url: videoURL)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let W = Double(meta.videoWidth), H = Double(meta.videoHeight)
        let allEvents = markStaleSelections(allEvents)   // recordings from older versions have no "stale selection" marker: add it here (screenshots and output both use this copy)

        // 1) Drop unimportant events (aiming, navigation, repeats)
        let candidates = importantEvents(allEvents, W: W, H: H)

        // 2) While transcribing, take screenshots of the listed actions (clicks, drags, pointing while the laser was lit) and recognize screen text (OCR, ~0.7 s per image, the bulk of processing time).
        //    Which ones get listed doesn't depend on what was said (scrolling is no longer recorded, see InputTracker), so none of this waits for the transcript
        progress(L.t("progress.transcribe"))
        // Filtering screen text needs pinyin, and the first conversion loads the system's tables: load them in the background while transcribing
        if reuse == nil, TranscriptPolisher.willRun(cloudAtStart: cloud != nil) { Task.detached(priority: .utility) { ScreenFilter.warmUp() } }
        // reuse: when debugging, keep the existing transcript (no transcribing or cleanup), only regenerate the timeline
        // Wait at most this long for transcription (a test user got stuck on "Transcribing…"): scaled to the recording's length (cloud replay runs at ~8× speed; the local
        // model's first load compiles for 1–2 minutes); on timeout, treat it as a failed transcription: screenshots and actions are written as usual, the result says
        // transcription failed, and it can be re-transcribed later from the main window ("Re-transcribe")
        func transcribeOrReuse() async -> (TranscriptOutput, String?) {
            if let reuse { return (reuse, nil) }
            let limit = 150 + duration * 1.5
            if let r = await withDeadline(limit, { await transcribe(asset: asset, videoURL: videoURL, events: allEvents, cloud: cloud,
                                                                    local: local, progress: progress) }) { return r }
            cloud?.cancel(); local?.cancel()
            RecordingDiag.current?.error("transcribe_error", "timeout")
            return (TranscriptOutput(language: nil, model: "local", prompt: nil, segments: []), L.t("out.transcribeTimeout"))
        }
        let clock = CACurrentMediaTime()
        async let transcribed = transcribeOrReuse()
        let shots = await captureFrames(dir: dir, asset: asset, duration: duration, events: allEvents,
                                        indices: candidates, W: W, H: H, live: live)
        if Transcriber.debug { print(String(format: "[time] %.2fs screenshots + OCR (%d)", CACurrentMediaTime() - clock, candidates.count)) }
        let (rawTranscript, transcriptError) = await transcribed
        if Transcriber.debug { print(String(format: "[time] %.2fs transcript ready", CACurrentMediaTime() - clock)) }
        RecordingDiag.current?.mark("transcribe")
        RecordingDiag.current?.set("duration_s", (duration * 10).rounded() / 10)
        if let transcriptError { RecordingDiag.current?.error("transcribe_error", transcriptError) }
        // Let go of the local model when done, without waiting: if it's still loading (preloaded at launch; a new version's first load compiles for 1–2 minutes), waiting would leave us stuck on "Transcribing…"
        Task { await WhisperHost.shared.release() }
        var transcript = rawTranscript

        // 3) What gets listed is what was picked above: wiggle / circle pointing while the laser was lit is always listed with a screenshot (once the
        // laser lights up, take a screenshot, whether or not there's talking around it); the one exception is a click nearby within 1 s after the laser goes off (the click's
        // screenshot already shows the location); hovers and scrolls (recorded by older versions) are not listed (see importantEvents)
        progress(L.t("progress.timeline"))
        let keep = candidates
        RecordingDiag.current?.mark("shots")

        // 3.5) Clean up the text: fix recognition errors, remove filler words, use the text on screen as vocabulary (skipped with no key set / when turned off; the original is used on failure)
        if reuse == nil {
            let ocrTexts = keep.compactMap { shots[$0]?.ocr.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
            // Screen text read when the shortcut was pressed (see ScreenContext): usually done long ago; for very short recordings, wait up to 1.6 s after the press.
            // Saved into the recording folder (used when re-transcribing and when restoring a cancelled recording); how many terms went into the stream config and how long it waited go into diagnostics (numbers only)
            let diagNow = RecordingDiag.current   // there's a wait below: hold on to this recording's diagnostics record first
            var keyDown: ScreenContext.Read?
            if screenContext != nil, cloud?.usesScreenContext == false {
                // This connection was ElevenLabs (the fallback when Soniox errors): it takes no screen terms and has no confidence for the backstop, so what was read isn't saved
                diagNow?.set("screen_ctx_source", "unused")
            } else if let screenContext {
                keyDown = await screenContext.value(until: screenContext.keyDown + ScreenContext.stopWait)
                if let keyDown, keyDown.source != "none" { keyDown.save(in: dir) }   // only the filtered words are saved (see ScreenContext.Read)
                Self.recordScreenContext(keyDown, cloud: cloud, diag: diagNow)
            } else {
                keyDown = ScreenContext.Read.load(in: dir)
            }
            // Pinyin backstop: where a transcript word sounds the same as an on-screen word but is written differently, and the recognizer wasn't sure, use the on-screen
            // spelling (迷药 → 密钥; see PinyinBackstop). Only done when screen text was read at key press (not read / unreadable = exactly as before), plus the text OCR'd from screenshots during recording
            let usable = keyDown.flatMap { $0.source == "none" ? nil : $0 }
            let (backstopped, swaps) = usable.map {
                PinyinBackstop.apply(rawTranscript, screenWords: $0.backstopWords + ScreenContext.backstopWords(from: ocrTexts))
            } ?? (rawTranscript, [])
            if usable != nil { diagNow?.set("backstop_swaps", swaps.count) }
            if Transcriber.debug, !swaps.isEmpty { print("[backstop]", swaps.map { "\($0.from)→\($0.to)" }.joined(separator: " ")) }
            // Wait at most 45 s for cleanup (each request only has a "no data for this long" timeout, no overall deadline); otherwise use the original.
            // Pass the recording ID (trial words are counted per recording) and whether the cloud was available at the start (Free users don't get cleanup)
            let recording = Self.recordingID(in: dir), cloudAtStart = cloud != nil
            // Keep only the screenshot-text lines related to what was said; which were kept and which dropped goes into .screen-filter.json (on this Mac).
            // If this recording won't be cleaned up (cleanup off, Free, signed out), neither assemble nor filter: this step sits between ending the recording and pasting
            let parts = TranscriptPolisher.willRun(cloudAtStart: cloudAtStart)
                ? TranscriptPolisher.screenParts(events: allEvents, ocrTexts: ocrTexts, transcript: rawTranscript.segments.map { $0.raw ?? $0.text })
                : nil
            TranscriptPolisher.ScreenParts.record(parts, in: dir)
            let screen = parts?.text ?? ""
            let raw = backstopped
            let diag = RecordingDiag.current   // this recording's diagnostics record: the cleanup request's timing goes on it, so a late reply isn't logged against another recording
            // The tone follows the paste target's category: sent to the backend for cleanup; the final period and very casual lowercase follow it too (also when cleanup is off).
            // When the paste target is Say Here itself (onboarding practice, main window) or couldn't be read, there's no tone, as before; command-line reruns don't use one either.
            // The one-line instruction the user wrote for that category (ToneCategory.note) is sent along too.
            // Usually read long ago (tens of ms, read alongside transcription and screenshots); if the other app is hung or its URL can't be read, wait up to 1 more second
            var category: ToneCategory?
            if let targetTask, let r = await withDeadline(1, { await targetTask.value }) { category = r }
            let tone = category?.tone, note = category?.note
            let r = await withDeadline(45, {
                await TranscriptPolisher.apply(to: raw, screen: screen, recording: recording, cloudAtStart: cloudAtStart, tone: tone, note: note,
                                               diag: diag, progress: progress)
            }) ?? (raw, "timeout")
            transcript = r.0
            transcript.polishError = r.1
            transcript.tone = tone?.rawValue
            transcript.toneNote = note
            RecordingDiag.current?.set("polish", r.0.polishModel ?? (r.1 == nil ? "skipped" : "failed"))
            if let e = r.1 { RecordingDiag.current?.error("polish_error", e) }
        }
        RecordingDiag.current?.mark("polish")
        if Transcriber.debug { print(String(format: "[time] %.2fs polished", CACurrentMediaTime() - clock)) }

        // 4) Number the screenshots in order as 1.jpg, 2.jpg… (first clear numbered files left over from the last run)
        let fm = FileManager.default
        removeNumberedFiles(in: dir)
        var frames: [Int: KeyFrame] = [:]
        var numbers: [Int: Int] = [:]   // event → screenshot number, written into events.jsonl (re-transcribing uses it to find the screenshots again)
        var n = 0
        for i in keep {
            guard let shot = shots[i] else { continue }
            n += 1
            numbers[i] = n
            for (tmp, final) in [(shot.crop, "\(n).jpg"), (shot.full, "\(n)-full.jpg"), (shot.ocr, "\(n).txt")] {
                guard let tmp else { continue }
                try? fm.moveItem(at: tmp, to: dir.appendingPathComponent(final))
            }
            frames[i] = KeyFrame(eventIndex: i, file: dir.appendingPathComponent("\(n).jpg"),
                                 selectedText: shot.selectedText, selectionFromOCR: shot.selectionFromOCR)
        }
        for (i, shot) in shots where frames[i] == nil {
            for f in [shot.crop, shot.full, shot.ocr].compactMap({ $0 }) { try? fm.removeItem(at: f) }
        }

        // 5) Write the files. If transcription failed (no sentences, but not because the audio was silent), record the reason: it doesn't count as "captured nothing", and the record stays so it can be re-transcribed
        if transcript.segments.isEmpty, let e = transcriptError, e != L.t("out.noAudio") { transcript.transcribeError = e }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(transcript).write(to: dir.appendingPathComponent("transcript.json"))

        let lineEnc = JSONEncoder()
        lineEnc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var jsonl = ""
        for (i, ev) in allEvents.enumerated() where ev.kind != .move {
            var px = pixelEvent(ev, W: W, H: H)
            px.shown = keep.contains(i)
            px.shot = numbers[i]
            if let d = try? lineEnc.encode(px), let s = String(data: d, encoding: .utf8) { jsonl += s + "\n" }
        }
        try jsonl.write(to: dir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        ScreenShots.removeSpares(in: dir)   // spare shots from other screens (may remain in a recording restored after cancel): no longer needed

        Storage.installGuideIfNeeded()   // the result's last line refers to it; make sure it exists
        let md = SessionWriter.markdown(dir: dir, events: allEvents, keep: keep, frames: frames,
                                        transcript: transcript, transcriptError: transcriptError)
        let mdURL = dir.appendingPathComponent("session.md")
        try md.write(to: mdURL, atomically: true, encoding: .utf8)
        return mdURL
    }

    /// As written to events.jsonl: coordinates converted to video pixels (on other screens, to that screen's screenshot pixels, screenSize), times rounded to two decimals
    static func pixelEvent(_ ev: InputEvent, W: Double, H: Double) -> InputEvent {
        var px = ev
        let (W, H) = ev.screenSize.flatMap { $0.count == 2 ? ($0[0], $0[1]) : nil } ?? (W, H)
        px.x = (ev.x * W).rounded(); px.y = (ev.y * H).rounded()
        if let ex = ev.endX { px.endX = (ex * W).rounded() }
        if let ey = ev.endY { px.endY = (ey * H).rounded() }
        px.path = ev.path?.map { [($0[0] * 100).rounded() / 100, ($0[1] * W).rounded(), ($0[2] * H).rounded()] }
        px.t = (ev.t * 100).rounded() / 100
        if let e = ev.endT { px.endT = (e * 100).rounded() / 100 }
        return px
    }

    /// Screenshot numbers of the listed actions (shown is true in events.jsonl and shot is set; scrolls recorded by older versions don't count). After re-transcribing, the screenshot
    /// files of dropped actions are still in the folder; "Help improve" and feedback attachments only take the listed ones. Older versions didn't record shot: returns nil (back then every numbered screenshot in the folder was listed)
    static func shownShots(in dir: URL) -> Set<Int>? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return nil }
        let dec = JSONDecoder()
        let events = text.split(separator: "\n").compactMap { try? dec.decode(InputEvent.self, from: Data($0.utf8)) }
        guard events.contains(where: { $0.shot != nil }) else { return nil }
        return Set(events.compactMap { $0.shown == true && $0.kind != .scroll ? $0.shot : nil })   // scrolls listed by older versions aren't included either
    }

    // MARK: - Filtering events

    /// Keep only events that express intent; drop the preparatory moves made "in order to do the next thing":
    /// - Hovers (only recorded by older versions): never listed. A resting cursor is just parked; whatever was said ("this"…), it doesn't count as pointing;
    ///   to point, wiggle (screenshots only for wiggling the mouse, clicking and swiping)
    /// - Scrolls (only recorded by older versions): never listed (actions with no visible cue while recording shouldn't end up in screenshots)
    /// - A click / drag nearby (within 120 px) within 1 s (inclusive) after a wiggle pointing ends: the click's or selection's screenshot already shows the location.
    ///   Apart from this one case, all pointing while the laser was lit is listed (regardless of speech)
    /// - A selection / double-click / triple-click starting nearby (within 150 px) within 2 s after a single click: the click was just positioning or focusing
    /// - The clicked element's text is the text selected within the next 5 s: keep only the selection
    static func importantEvents(_ events: [InputEvent], W: Double, H: Double) -> [Int] {
        let idx = events.indices.filter { events[$0].kind != .move }
        // Not on the same screen (coordinates on other screens are relative to that screen): doesn't count as "nearby"
        func dist(_ a: InputEvent, _ b: InputEvent) -> Double {
            a.screen == b.screen ? hypot((a.x - b.x) * W, (a.y - b.y) * H) : .infinity
        }
        func isSelection(_ e: InputEvent) -> Bool { e.kind == .drag || (e.kind == .click && (e.clickCount ?? 1) >= 2) }
        return idx.filter { i in
            let ev = events[i]
            let after = idx.lazy.filter { $0 != i && events[$0].t >= ev.t }.map { events[$0] }
            switch ev.kind {
            case .hover, .scroll:
                return false
            case .point:
                let end = ev.endT ?? ev.t
                return !after.contains { ($0.kind == .click || $0.kind == .drag) && $0.t >= end - 0.1 && $0.t - end <= 1.0 && dist($0, ev) < 120 }
            case .click where (ev.clickCount ?? 1) == 1 && (ev.button ?? "left") == "left":
                if after.contains(where: { isSelection($0) && $0.t - ev.t <= 2 && dist($0, ev) < 150 }) { return false }
                if let name = elementName(ev.element), name.count >= 2,
                   after.contains(where: { o in
                       guard isSelection(o), o.t - ev.t <= 5, let sel = o.selectedText, !sel.isEmpty else { return false }
                       return sel.contains(name) || name.contains(sel)
                   }) { return false }
                return true
            default:
                return true
            }
        }
    }

    /// Self-check (--scroll-check, name kept): which actions are listed and screenshotted. Scrolls are never listed (no longer recorded; ones recorded and listed by older versions aren't either),
    /// hovers are never listed; wiggle pointing while the laser was lit is listed (only the click / selection is listed when one follows nearby within 1 s after the laser goes off); clicks and selections are listed.
    /// Re-transcribing behaves the same (Retranscribe.relist), and uploads don't include scrolls either
    static func listingSelfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        func shown(_ events: [InputEvent]) -> [String] { importantEvents(events, W: 1920, H: 1240).map { events[$0].kind.rawValue } }
        func at(_ kind: InputEvent.Kind, _ t: Double, end: Double? = nil, x: Double = 0.637, app: String, window: Int?, title: String) -> InputEvent {
            var e = InputEvent(kind: kind, t: t, x: x, y: 0.44)
            e.endT = end; e.app = app; e.windowID = window; e.window = title
            if kind == .scroll { e.scrollDX = 5; e.scrollDY = 362 }
            if kind == .drag { e.endX = x + 0.06; e.endY = 0.44; e.selectedText = "playtest 的 MCP" }
            if kind == .click { e.button = "left"; e.clickCount = 1 }
            return e
        }
        func lark(_ kind: InputEvent.Kind, _ t: Double, end: Double? = nil, x: Double = 0.637) -> InputEvent {
            at(kind, t, end: end, x: x, app: "Lark", window: 214, title: "Lark")
        }

        // Scrolling: no longer recorded (actions with no visible cue while recording shouldn't end up in screenshots). Scrolls recorded by older versions are never listed or screenshotted anywhere
        let chromeScroll = at(.scroll, 2.4, end: 2.9, app: "Google Chrome", window: 3, title: "Pricing")
        check("滚动（以前的版本录的）：在浏览器里演示网页也不列", shown([chromeScroll]), [String]())
        check("滚动：在飞书、Claude 里翻也不列", shown([lark(.scroll, 2.54, end: 2.82), at(.scroll, 5, end: 6, app: "Claude", window: 1, title: "Claude")]), [String]())
        // Feedback (recording wcj7): dictating into WeChat without the laser, scrolled up once in the chat list; this used to be listed as "Scroll up" with a screenshot
        var wcj7 = at(.scroll, 1.31, end: 1.84, x: 0.15, app: "WeChat", window: 526, title: "Weixin"); wcj7.scrollDX = 827; wcj7.scrollDY = 2768
        check("反馈（wcj7）：微信里翻会话列表：不列", shown([wcj7]), [String]())
        // The example on the website (pointing at a heading, then scrolling down): only the pointing remains
        var point = InputEvent(kind: .point, t: 2, x: 0.5, y: 0.2); point.endT = 4; point.app = "Safari"; point.windowID = 2
        check("指着标题、再往下滚：只列指向", shown([point, at(.scroll, 5, end: 5.4, app: "Safari", window: 2, title: "Pricing")]), ["point"])
        check("滚动、再点击：只列点击", shown([chromeScroll, at(.click, 4, app: "Google Chrome", window: 3, title: "Pricing")]), ["click"])
        // Feedback (3gei, igz9, 0.6.1): dictating into Lark (飞书), hovers and scrolls were both listed with screenshots. Now neither is listed
        check("反馈（3gei）：飞书里停住、往上翻：什么都不列", shown([lark(.hover, 2.42), lark(.scroll, 2.54, end: 2.82)]), [String]())
        check("反馈（igz9）：飞书里停住、往下翻：什么都不列",
              shown([lark(.hover, 0.8), at(.scroll, 3.62, end: 4.69, x: 0.665, app: "Lark", window: 214, title: "Lark")]), [String]())

        // Hovers (only recorded by older versions): never listed or screenshotted anywhere, whatever was said
        let chromeHover = at(.hover, 2.42, app: "Google Chrome", window: 3, title: "Pricing")
        check("停住（在飞书里）：不列", shown([lark(.hover, 2.42)]), [String]())
        check("停住（在浏览器里）：不列", shown([chromeHover]), [String]())
        check("停住（在 Claude 的回答上）：不列", shown([at(.hover, 2.42, app: "Claude", window: 1, title: "Claude")]), [String]())
        // Feedback (recording c57m, 0.6.1): dictating into the Claude desktop app's input box, the cursor rested in the Claude window twice: this used to be listed as two "pointing" entries, now only the speech remains
        var usage = at(.hover, 4.51, app: "Claude", window: 159, title: "Claude"); usage.element = "pop up button「Usage: Weekly · all models: 65%」"
        check("反馈（c57m）：在 Claude 里停住两次：什么都不列", shown([usage, at(.hover, 6.71, x: 0.557, app: "Claude", window: 159, title: "Claude")]), [String]())

        // Deliberate ones are listed: wiggles (laser lit), selections, clicks
        check("晃动（指向）在浏览器里：照列", shown([at(.point, 2.4, end: 3.2, app: "Google Chrome", window: 3, title: "Pricing")]), ["point"])
        check("在飞书里晃动：照列（明确在指）", shown([lark(.point, 2.4, end: 3.2)]), ["point"])
        var lateLit = at(.point, 2.8, end: 3.3, app: "Google Chrome", window: 3, title: "Pricing")
        lateLit.path = [[1.7, 0.63, 0.44], [2.8, 0.64, 0.44], [3.3, 0.64, 0.45]]
        check("说完才晃、激光笔晚亮：照列", shown([lateLit]), ["point"])
        var noPath = lateLit; noPath.path = nil
        check("没有轨迹的指向：激光笔亮过就列", shown([noPath]), ["point"])
        // Exception ①: a click nearby within 1 s after the laser goes off: keep only the click (its screenshot already shows the location); far apart or long after: keep both
        let quiet = at(.point, 12.0, end: 12.8, app: "Google Chrome", window: 3, title: "Pricing")
        var clickNear = at(.click, 13.3, x: 0.64, app: "Google Chrome", window: 3, title: "Pricing"); clickNear.y = 0.445
        check("激光笔亮完 0.5 秒在附近点击：只列点击", shown([quiet, clickNear]), ["click"])
        var clickLate = clickNear; clickLate.t = 14.5
        check("激光笔亮完 1.7 秒才点击：两个都列", shown([quiet, clickLate]), ["point", "click"])
        var clickFar = clickNear; clickFar.x = 0.9
        check("激光笔亮完 0.5 秒在远处点击：两个都列", shown([quiet, clickFar]), ["point", "click"])
        // Exactly 1 s (the boundary counts): only the click is listed; slightly over: both are listed. Uses times exactly representable in binary so floating-point error can't land on either side of the boundary
        let edge = at(.point, 12.0, end: 12.5, app: "Google Chrome", window: 3, title: "Pricing")
        var clickAt1 = clickNear; clickAt1.t = 13.5
        check("激光笔亮完正好 1 秒在附近点击：只列点击", shown([edge, clickAt1]), ["click"])
        var clickAfter1 = clickNear; clickAfter1.t = 13.5625
        check("激光笔亮完 1.06 秒在附近点击：两个都列", shown([edge, clickAfter1]), ["point", "click"])
        var dragNear = at(.drag, 13.0, end: 13.4, app: "Google Chrome", window: 3, title: "Pricing"); dragNear.x = 0.64
        check("激光笔亮完 0.5 秒在附近划选：只列划选", shown([edge, dragNear]), ["drag"])
        check("在飞书里划选：照列", shown([lark(.drag, 2.4, end: 2.9)]), ["drag"])
        check("在浏览器里点击：照列", shown([at(.click, 2.4, app: "Google Chrome", window: 3, title: "Pricing")]), ["click"])

        // Hovers recorded by older versions: the window title and element name where the cursor rested aren't used as cleanup vocabulary
        var oldHover = lark(.hover, 2.42); oldHover.window = "Privacy Settings"; oldHover.element = "按钮「隐私合规」"
        var clickEv = at(.click, 3, app: "Safari", window: 2, title: "Pricing"); clickEv.element = "按钮「订阅」"
        let parts = TranscriptPolisher.screenParts(events: [oldHover, clickEv], ocrTexts: [], transcript: ["这个阶段"])
        check("整理的词表：停住的窗口标题、元素名不算，点击的照算", parts.structLines, ["Pricing", "订阅"])

        // Re-transcribing (screenshot numbers line up, scrolls and hovers no longer listed); uploads only include the listed screenshots (no scrolls)
        ok = Retranscribe.selfCheck() && ok
        return ok
    }

    /// `按钮「提交」` → `提交` (role「name」 → name)
    static func elementName(_ element: String?) -> String? {
        guard let e = element, let a = e.firstIndex(of: "「"), let b = e.lastIndex(of: "」"), a < b else { return nil }
        let name = String(e[e.index(after: a)..<b]).trimmingCharacters(in: .whitespaces)
        return name.hasSuffix("…") ? String(name.dropLast()) : name
    }

    // MARK: - Transcription

    /// Transcription: cloud realtime (transcribed while recording, ~0.2 s after stop) → on failure, replay the recording once → failing that, local Whisper.
    /// With local selected, or on the Free plan (see Account): transcribed while recording (~1 s after stop) → on problems, transcribe the whole recording again
    static func transcribe(asset: AVURLAsset, videoURL: URL, events: [InputEvent], cloud: CloudTranscriber? = nil,
                           local: LocalStreamTranscriber? = nil,
                           progress: @escaping (String) -> Void) async -> (TranscriptOutput, String?) {
        let empty = TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])
        guard ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false else {
            cloud?.cancel(); local?.cancel()   // otherwise the cloud connection stays open (billed by connection time)
            return (empty, L.t("out.noAudio"))
        }
        if let cloud, let out = await cloud.finish() {
            RecordingDiag.current?.set("transcriber", cloud.providerName)
            // How many of Soniox's tokens carry a confidence and how many characters are marked unsure (the pinyin backstop relies on it; if the field is renamed this becomes 0)
            let c = cloud.confidenceStats
            if c.tokens > 0 {
                RecordingDiag.current?.set("stt_tokens", c.tokens)
                RecordingDiag.current?.set("stt_conf_tokens", c.withConfidence)
                RecordingDiag.current?.set("stt_unsure_chars", c.unsureChars)
            }
            return (out, nil)
        }
        if let cloud, let e = cloud.error { RecordingDiag.current?.error("cloud_error", e.localizedDescription) }
        if let local, let out = await local.finish(progress: progress) { RecordingDiag.current?.set("transcriber", "local"); return (out, nil) }
        // The backend blocked the cloud (402 Free, 401 sign-in needed, 426 update needed): don't replay, it would give the same result.
        // Free switches to on-device transcription, downloading the model now if it isn't there (the pill shows a percentage); for sign-in / update, use on-device only if the model is already downloaded
        let block: CloudGate.Block = (cloud?.error as? Backend.Failure)?.gate
            ?? (CloudTranscriber.mode == "cloud" ? CloudGate.block : .none)
        if block != .none { RecordingDiag.current?.set("cloud_block", "\(block)") }
        if block == .signIn || block == .update, !Transcriber.modelDownloaded {
            return (empty, L.t(block == .update ? "plan.err.update" : "plan.err.signIn"))
        }
        if block == .none, CloudTranscriber.available {
            var cloudError: Error? = cloud?.error
            if (cloudError as? Backend.Failure)?.rateLimited != true {   // rate limited: don't replay (asking for another token would also get 429)
                do {
                    RecordingDiag.current?.set("transcriber", "replay")
                    // Pass the recording ID: the replay and later re-transcriptions count as the same recording (the backend counts trial words per recording)
                    return (try await CloudTranscriber.replay(audioURL: videoURL, recording: Self.recordingID(in: videoURL.deletingLastPathComponent())), nil)
                }
                catch { cloudError = error; if Transcriber.debug { print("[cloud] replay failed:", error.localizedDescription) } }
            }
            // When the cloud fails, transcribe locally only if the local model is already downloaded; otherwise report an error (the video and actions are saved as usual).
            // The local model is about 0.6GB and is only downloaded when the user chose local transcription, never silently on errors
            guard Transcriber.modelDownloaded else { return (empty, cloudError?.localizedDescription ?? "cloud") }
        }
        do {
            var keywords: [String] = []
            // Hovers recorded by older versions don't count (a hover isn't an action; the element name where it rested isn't vocabulary)
            for ev in events where ev.kind != .hover { keywords += [ev.app, ev.window, ev.element, ev.selectedText].compactMap { $0 } }
            RecordingDiag.current?.set("transcriber", "local")
            return (try await Transcriber.transcribe(audioURL: videoURL, keywords: keywords, progress: progress), nil)
        } catch {
            // The on-device model's raw error includes the model name: it only goes into diagnostics; the user sees a generic sentence (written into the record and visible on Home)
            RecordingDiag.current?.error("local_error", error.localizedDescription)
            return (empty, L.t("out.localFailedShort"))
        }
    }

    // MARK: - Screenshots

    /// One event's screenshot result (written as temp files first, numbered in order after filtering)
    struct Shot {
        var crop: URL?
        var full: URL?
        var ocr: URL?
        var selectedText: String?
        var selectionFromOCR = false
    }

    /// N.jpg is the area around the action (1/3 of the width and height), N-full.jpg the full screen, N.txt the full-screen OCR. At most 4 processed in parallel.
    static func captureFrames(dir: URL, asset: AVURLAsset, duration: Double, events: [InputEvent],
                              indices: [Int], W: Double, H: Double, live: LiveShots? = nil) async -> [Int: Shot] {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.07, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.07, preferredTimescale: 600)

        // At most 4 at a time: the next one starts as soon as one finishes (no batches waiting on the slowest)
        var shots: [Int: Shot] = [:]
        await withTaskGroup(of: (Int, Shot?).self) { group in
            var next = indices.makeIterator()
            func add() {
                guard let i = next.next() else { return }
                group.addTask { (i, await shot(i, event: events[i], dir: dir, gen: gen, duration: duration, W: W, H: H, live: live)) }
            }
            for _ in 0..<4 { add() }
            for await (i, s) in group {
                if let s { shots[i] = s }
                add()
            }
        }
        return shots
    }

    /// Which moment of the video to capture for an action
    static func captureTime(_ ev: InputEvent) -> Double {
        switch ev.kind {
        case .drag: return (ev.endT ?? ev.t) + 0.15   // after release, with the selection highlight visible
        case .point: return ev.endT ?? ev.t           // the frame where the wiggle stops
        default: return ev.t                          // the moment of the click (recorded by older versions)
        }
    }

    static func shot(_ i: Int, event ev: InputEvent, dir: URL, gen: AVAssetImageGenerator,
                     duration: Double, W: Double, H: Double, live: LiveShots?) async -> Shot? {
        // Use shots already taken and OCR'd during recording (LiveShots); otherwise grab the frame from the screen recording
        let img: CGImage
        var liveOCR: [OCRLine]?
        var W = W, H = H
        if ev.screen != nil {
            // Action on another screen: the video doesn't include that screen, so use the shot taken separately during recording (MultiScreen.swift); if none, no screenshot (still listed)
            let url = ScreenShots.url(in: dir, ScreenShots.name(ev))
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let g = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            img = g
            W = Double(g.width); H = Double(g.height)
        } else if let l = live?.take(ev) {
            img = l.0; liveOCR = l.1
        } else {
            let ct = CMTime(seconds: max(0, min(captureTime(ev), duration - 0.1)), preferredTimescale: 600)
            guard let g = try? await gen.image(at: ct).image else { return nil }
            img = g
        }
        let annotated = annotate(img, event: ev, W: W, H: H)
        let crop = annotated.cropping(to: cropRect(for: ev, width: annotated.width, height: annotated.height)) ?? annotated
        var s = Shot()
        s.crop = dir.appendingPathComponent(".tmp-\(i).jpg")
        s.full = dir.appendingPathComponent(".tmp-\(i)-full.jpg")
        writeJPEG(crop, to: s.crop!)
        writeJPEG(annotated, to: s.full!)

        let ocr = liveOCR ?? recognizeText(img)          // OCR on the unannotated original (skipped if already done during recording)
        if !ocr.isEmpty {
            let url = dir.appendingPathComponent(".tmp-\(i).txt")
            try? ocr.map(\.text).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            s.ocr = url
        }
        let dragLines = ev.kind == .drag ? selectedLines(ocr, event: ev, W: W, H: H) : []
        // The source text the user actually selected (read via Accessibility) wins; screenshot OCR never overrides it (it used to drop the correct text because of a misjudged recognition area).
        // Only when it can't be read, or rereading still gives the previous stale selection (Claude and other Electron apps sometimes do this, see InputTracker), approximate it with OCR
        if ev.selectionStale == true, dragLines.isEmpty {
            // Confirmed stale selection and no text recognizable on the screenshot: better to write no source text (the screenshot shows what was selected) than pass off the previous one as this one
            s.selectedText = nil
        } else if let ax = ev.selectedText, ev.selectionStale != true {
            // Chrome/Electron give no line breaks between paragraphs: restore them from the screenshot layout
            s.selectedText = ax.isEmpty ? nil : (ev.kind == .drag ? restoreLineBreaks(ax, lines: dragLines) : ax)
        } else if ev.kind == .drag {
            // Source text unreadable, or confirmed stale selection: approximate the selected text with screenshot OCR
            let text = dragLines.map(\.text).joined(separator: "\n")
            s.selectedText = text.isEmpty ? nil : String(text.prefix(600))
            s.selectionFromOCR = s.selectedText != nil
        }
        return s
    }

    /// Delete N.jpg / N-full.jpg / N.txt / temp files in the session folder (so reprocessing leaves no old numbers behind)
    static func removeNumberedFiles(in dir: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.range(of: #"^\d+(-full)?\.(jpg|txt)$"#, options: .regularExpression) != nil {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// Crop area: centered on the action, 1/3 of the screen in width and height (640×360 on 1920×1080, ~300 tokens); grown to cover a larger drag / wiggle,
    /// plus 1/5 of the path's size on every side (at least 60 px): titles and labels next to a circled item belong in the shot too (it used to leave only 50 px, cropping right along the path).
    /// Wiggle pointing uses this pointing's whole path (pointPath: only the straight approach at the start is removed), not the part drawn in the screenshot (laserPath draws only the last 2.5 s,
    /// with the straight ends removed and only the last loop): product requirement: "wherever the path's points reach, the screenshot should cover, and extend a bit further"; an arrow's shaft,
    /// a check mark's long stroke, a big circle mostly drawn before the laser lit could be cut off before. For a recognized check mark, cross or arrow, the whole shape goes in
    static func cropRect(for ev: InputEvent, width: Int, height: Int) -> CGRect {
        let w = Double(width), h = Double(height)
        var xs = [ev.x * w], ys = [ev.y * h]
        if ev.kind == .drag || ev.kind == .point {
            let pts = ev.kind == .point ? pointPath(ev, W: w, H: h) + (ev.shape != nil ? ev.path ?? [] : []) : ev.path ?? []
            for p in pts where p.count >= 3 { xs.append(p[1] * w); ys.append(p[2] * h) }
            if let ex = ev.endX, let ey = ev.endY { xs.append(ex * w); ys.append(ey * h) }
        }
        let pad = max(60, 0.2 * max(xs.max()! - xs.min()!, ys.max()! - ys.min()!))
        let x0 = xs.min()! - pad, x1 = xs.max()! + pad, y0 = ys.min()! - pad, y1 = ys.max()! + pad
        let cw = min(w, max(w / 3, x1 - x0)), ch = min(h, max(h / 3, y1 - y0))
        let left = min(max(0, (x0 + x1) / 2 - cw / 2), w - cw)
        let top = min(max(0, (y0 + y1) / 2 - ch / 2), h - ch)
        return CGRect(x: left.rounded(), y: top.rounded(), width: cw.rounded(), height: ch.rounded())
    }

    // MARK: - Annotation

    static func annotate(_ img: CGImage, event ev: InputEvent, W: Double, H: Double) -> CGImage {
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return img }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        // CG coordinates have their origin at the bottom left, event coordinates at the top left
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * Double(w), y: Double(h) - y * Double(h)) }
        // Clicks, drags and wiggle pointing use the color the user picked (red by default)
        let red = PointerOverlay.mark.cgColor
        let r: CGFloat = 22
        ctx.setLineWidth(4)

        switch ev.kind {
        case .click:
            let c = pt(ev.x, ev.y)
            ctx.setStrokeColor(red)
            ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            ctx.setFillColor(red)
            ctx.fillEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
        case .point:
            // Same as the laser seen while recording: a trail that gets brighter toward the end, with a bright dot where it stopped
            let path = laserPath(ev, W: Double(w), H: Double(h))
            guard path.count >= 2 else { break }
            let laser = PointerOverlay.laser.cgColor
            // Drawn the same way as during recording, newer = thicker; video pixels are slightly smaller than screen points, so the line width is scaled up a little
            let pts = path.enumerated().map { (pt($0.element[1], $0.element[2]), 0.25 + 0.75 * Double($0.offset) / Double(path.count - 1)) }
            PointerOverlay.strokeTrail(ctx, pts, scale: 1.8)
            let e = pt(path.last![1], path.last![2])
            ctx.setFillColor(laser.copy(alpha: 0.3)!)
            ctx.fillEllipse(in: CGRect(x: e.x - 11, y: e.y - 11, width: 22, height: 22))
            ctx.setFillColor(laser)
            ctx.fillEllipse(in: CGRect(x: e.x - 6, y: e.y - 6, width: 12, height: 12))
            ctx.setFillColor(PointerOverlay.laserCore.cgColor)
            ctx.fillEllipse(in: CGRect(x: e.x - 2.5, y: e.y - 2.5, width: 5, height: 5))
        case .drag:
            guard let path = ev.path, path.count >= 2 else { break }
            ctx.setStrokeColor(red.copy(alpha: 0.55)!)   // translucent, so the selected text stays readable
            ctx.setLineWidth(3)
            ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: pt(path[0][1], path[0][2]))
            for p in path.dropFirst() { ctx.addLine(to: pt(p[1], p[2])) }
            ctx.strokePath()
            let s = pt(path[0][1], path[0][2]), e = pt(path.last![1], path.last![2])
            ctx.setStrokeColor(red)
            ctx.setFillColor(red)
            ctx.fillEllipse(in: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
            ctx.strokeEllipse(in: CGRect(x: e.x - 12, y: e.y - 12, width: 24, height: 24))
        default:
            break
        }
        return ctx.makeImage() ?? img
    }

    /// The part the cursor traveled while the laser was lit: from lighting up (ev.t) to the moment of the screenshot (endT). The path is recorded from where the movement started (there
    /// may be an approach before it lit), and the position at the moment it lit is interpolated from the points on either side. For older versions' recordings (t is when movement started) it's the whole path
    static func litPath(_ ev: InputEvent) -> [[Double]] {
        guard let path = ev.path?.filter({ $0.count >= 3 }), let first = path.first else { return [] }
        let end = max(ev.endT ?? path.last![0], ev.t)
        var out: [[Double]] = []
        if first[0] < ev.t, let i = path.firstIndex(where: { $0[0] >= ev.t }) {
            let a = path[i - 1], b = path[i]
            let f = b[0] > a[0] ? (ev.t - a[0]) / (b[0] - a[0]) : 1
            if f < 1 - 1e-9 { out.append([ev.t, a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f]) }
        }
        out += path.filter { $0[0] >= ev.t && $0[0] <= end + 1e-6 }
        // No points after lighting up (the hand had already stopped when it lit): take the last point before it lit
        if out.isEmpty, let last = path.last(where: { $0[0] <= ev.t }) ?? path.last { out = [last] }
        return out
    }

    /// This pointing's path: the part before the laser lit counts too (circling often needs most of a loop before the laser lights up); only the straight approach at the start is removed
    /// (like the lead in PointingTracker.finishGesture: a basically straight stretch from the start that traveled over 120; anything traveled while the laser was lit stays), up to the moment of the screenshot.
    /// The part after lighting up (litPath) is always included: if the pointing was cut short before lighting up, there's at least the path before it to draw
    static func pointPath(_ ev: InputEvent, W: Double, H: Double) -> [[Double]] {
        guard let path = ev.path?.filter({ $0.count >= 3 }), !path.isEmpty else { return [] }
        var lead = 0, run = 0.0
        for k in path.indices.dropFirst() {
            run += hypot((path[k][1] - path[k - 1][1]) * W, (path[k][2] - path[k - 1][2]) * H)
            let net = hypot((path[k][1] - path[0][1]) * W, (path[k][2] - path[0][2]) * H)
            if net < 0.9 * run { break }
            if run >= 120 { lead = k }
        }
        let from = min(path[lead][0], ev.t), end = max(ev.endT ?? path.last![0], ev.t)
        var out = path.filter { $0[0] >= from - 1e-9 && $0[0] <= end + 1e-6 }
        for q in litPath(ev) where !out.contains(where: { abs($0[0] - q[0]) < 1e-9 }) { out.append(q) }
        out.sort { $0[0] < $1[0] }
        return out
    }

    /// The part of a wiggle pointing drawn in the screenshot. It used to draw the last 1.5 s as is, repeated loops and the straight tail when moving away included, which was messy. Now:
    /// 1. take the last 2.5 s; 2. remove basically straight stretches at both ends (approaching the target, moving away after circling);
    /// 3. if there's a closed loop, keep only the last loop (loops that are too small, e.g. jitter knots and little curls at the end, don't count: a loop must span over a quarter
    ///    of the whole range; loops that only close after several turns don't count either, only about one turn). Back-and-forth wiggles without a loop stay as they are.
    /// W, H: frame size in pixels (the path uses 0–1 fractional coordinates; distances and angles need pixels)
    static func laserPath(_ ev: InputEvent, W: Double, H: Double) -> [[Double]] {
        // Recognized check mark, cross or arrow: draw the whole shape (removing the "straight ends" would remove the arrow's shaft and the check mark's long stroke)
        if ev.shape != nil, let path = ev.path, path.count >= 2 { return path }
        // The straight approach before the laser lit isn't drawn (it isn't pointing); loops already being drawn and wiggles before it lit are drawn
        let path = pointPath(ev, W: W, H: H)
        guard let lastT = path.last?.first else { return [] }
        var pts = path.filter { $0[0] >= lastT - 2.5 }
        guard pts.count >= 6, W > 0, H > 0 else { return pts }
        func pt(_ p: [Double]) -> CGPoint { CGPoint(x: p[1] * W, y: p[2] * H) }

        // Straight stretches at either end: from one end inward, the part whose direction stays within 35° of the outermost short segment; removed only if long enough (50 px or more)
        func straightRun(_ a: [[Double]]) -> Int {
            guard a.count >= 3 else { return 0 }
            let p0 = pt(a[a.count - 1])
            var k = a.count - 2
            while k > 0, hypot(pt(a[k]).x - p0.x, pt(a[k]).y - p0.y) < 4 { k -= 1 }
            let base = atan2(p0.y - pt(a[k]).y, p0.x - pt(a[k]).x)
            var length = 0.0, idx = a.count - 1
            while idx > 0 {
                let p = pt(a[idx]), q = pt(a[idx - 1])
                let seg = hypot(p.x - q.x, p.y - q.y)
                if seg > 0.5 {
                    var d = atan2(p.y - q.y, p.x - q.x) - base
                    while d > .pi { d -= 2 * .pi }
                    while d < -.pi { d += 2 * .pi }
                    if abs(d) > .pi * 35 / 180 { break }
                }
                length += seg
                idx -= 1
            }
            return length >= 50 ? a.count - 1 - idx : 0
        }
        let tail = straightRun(pts)
        if tail > 0, pts.count - tail >= 6 { pts.removeLast(tail) }
        let head = straightRun(pts.reversed())
        if head > 0, pts.count - head >= 6 { pts.removeFirst(head) }

        // The last big-enough closed loop: search from the end for a segment that crosses an earlier segment
        func area(_ a: [CGPoint]) -> Double {
            guard let x0 = a.map(\.x).min(), let x1 = a.map(\.x).max(), let y0 = a.map(\.y).min(), let y1 = a.map(\.y).max() else { return 0 }
            return Double((x1 - x0) * (y1 - y0))
        }
        func cross(_ p: CGPoint, _ p2: CGPoint, _ q: CGPoint, _ q2: CGPoint) -> CGPoint? {
            let r = CGPoint(x: p2.x - p.x, y: p2.y - p.y), s = CGPoint(x: q2.x - q.x, y: q2.y - q.y)
            let den = r.x * s.y - r.y * s.x
            guard abs(den) > 1e-9 else { return nil }
            let t = ((q.x - p.x) * s.y - (q.y - p.y) * s.x) / den
            let u = ((q.x - p.x) * r.y - (q.y - p.y) * r.x) / den
            guard t >= 0, t <= 1, u >= 0, u <= 1 else { return nil }
            return CGPoint(x: p.x + t * r.x, y: p.y + t * r.y)
        }
        // How far a loop turns (sum of signed turning angles, in turns). Reversals (the turnaround in a back-and-forth wiggle) don't count; segments that are too short are skipped (jitter)
        func revolutions(_ a: [CGPoint]) -> Double {
            var q: [CGPoint] = []
            for p in a where q.last.map({ hypot(p.x - $0.x, p.y - $0.y) >= 3 }) ?? true { q.append(p) }
            guard q.count >= 3 else { return 0 }
            var sum = 0.0, prev = atan2(q[1].y - q[0].y, q[1].x - q[0].x)
            for k in 2..<q.count {
                let d0 = atan2(q[k].y - q[k - 1].y, q[k].x - q[k - 1].x)
                var d = d0 - prev
                while d > .pi { d -= 2 * .pi }
                while d < -.pi { d += 2 * .pi }
                if abs(d) <= 2.6 { sum += d }
                prev = d0
            }
            return abs(sum) / (2 * .pi)
        }
        let px = pts.map(pt)
        let whole = area(px)
        if whole > 0, px.count >= 6 {
            for j in stride(from: px.count - 2, through: 2, by: -1) {
                for i in stride(from: j - 2, through: 0, by: -1) {
                    guard let x = cross(px[i], px[i + 1], px[j], px[j + 1]) else { continue }
                    let loop = [x] + px[(i + 1)...j] + [x]
                    // Only loops of about one turn: too small ones (jitter, little curls at the end) don't count; neither do ones that reach back to a farther crossing and frame several loops together
                    guard area(loop) >= 0.25 * whole else { continue }
                    let rev = revolutions(loop)
                    guard rev >= 0.7, rev <= 1.35 else { continue }
                    // The loop starts and ends at the crossing point (time taken from the neighboring point)
                    let tx = [pts[i][0], Double(x.x) / W, Double(x.y) / H]
                    let ty = [pts[j][0], Double(x.x) / W, Double(x.y) / H]
                    return [tx] + Array(pts[(i + 1)...j]) + [ty]
                }
            }
        }
        return pts
    }

    static func jpegData(_ img: CGImage, quality: Double = 0.92) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func writeJPEG(_ img: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    /// Diagnostics (.diag.json, only numbers and kinds, no text): where the screen text at key press was read from, why it wasn't read, how many terms, how long it took; how many terms went into the stream config, how long the config waited
    static func recordScreenContext(_ read: ScreenContext.Read?, cloud: CloudTranscriber?, diag: RecordingDiag?) {
        guard let diag else { return }
        diag.set("screen_ctx_source", read?.source ?? "late")
        if let reason = read?.reason { diag.set("screen_ctx_reason", reason) }
        diag.set("screen_ctx_terms", read?.terms.count ?? 0)
        if let ms = read?.readMs { diag.set("screen_ctx_read_ms", ms) }
        if let cloud {
            let s = cloud.screenStats
            diag.set("screen_ctx_sent", s.sent)
            if let w = s.configWaitMs { diag.set("config_wait_ms", w) }
        }
    }

    // MARK: - OCR

    struct OCRLine { var text: String; var rect: CGRect }   // rect: pixel coordinates, origin at the top left

    static func recognizeText(_ img: CGImage) -> [OCRLine] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: img)
        try? handler.perform([req])
        let w = Double(img.width), h = Double(img.height)
        let lines = (req.results ?? []).compactMap { o -> OCRLine? in
            guard let t = o.topCandidates(1).first?.string, !t.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let b = o.boundingBox
            return OCRLine(text: t, rect: CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h))
        }
        // Reading order: by line (y) first, then by x
        return lines.sorted { abs($0.rect.midY - $1.rect.midY) > 8 ? $0.rect.midY < $1.rect.midY : $0.rect.minX < $1.rect.minX }
    }

    /// Whether the selected text read via Accessibility and the OCR text of the dragged-over lines are the same passage: at least 30% of the adjacent character pairs in the OCR text
    /// (whitespace and punctuation removed) also appear in the selected text. OCR lines carry unselected parts of the first and last lines plus the odd misread character, so a full match isn't required
    /// Recorded by older versions (no selectionStale marker): when a selection's text is exactly the same as the previous selection's, treat it as the stale selection the app is still reporting
    static func markStaleSelections(_ events: [InputEvent]) -> [InputEvent] {
        var out = events
        var last: String?
        for i in out.indices where out[i].kind == .drag || (out[i].kind == .click && (out[i].clickCount ?? 1) >= 2) {
            guard let t = out[i].selectedText, !t.isEmpty else { continue }
            if out[i].selectionStale == nil, t == last { out[i].selectionStale = true }
            last = t
        }
        return out
    }

    /// Drag selection: the OCR text lines between the start and end points (in reading order), approximating the selected part
    static func selectedLines(_ lines: [OCRLine], event ev: InputEvent, W: Double, H: Double) -> [OCRLine] {
        guard let ex = ev.endX, let ey = ev.endY else { return [] }
        var a = CGPoint(x: ev.x * W, y: ev.y * H), b = CGPoint(x: ex * W, y: ey * H)
        if b.y < a.y || (abs(b.y - a.y) < 8 && b.x < a.x) { swap(&a, &b) }
        // Only lines that overlap the drag horizontally count: text at the same height in other columns (sidebar, a terminal next to it) doesn't.
        // It used to ignore the horizontal range: if the mouse slid down a little on release (read as two lines), text from both columns at that height got pulled in,
        // didn't match the text read via Accessibility, and the correct source text was dropped instead (a user ran into this)
        let xs = (ev.path ?? []).map { $0[1] * W } + [a.x, b.x]
        let left = (xs.min() ?? a.x) - 8, right = (xs.max() ?? b.x) + 8
        return lines.filter { l in
            let r = l.rect
            if r.maxX < left || r.minX > right { return false }            // outside the dragged horizontal range (another column)
            if r.maxY < a.y - 4 || r.minY > b.y + 4 { return false }      // outside the vertical range
            let single = abs(b.y - a.y) < max(r.height, 12)                 // single-line selection
            if single { return r.maxX >= min(a.x, b.x) && r.minX <= max(a.x, b.x) }
            if r.contains(CGPoint(x: r.midX, y: a.y)) { return r.maxX >= a.x }  // first line: right of the start point
            if r.contains(CGPoint(x: r.midX, y: b.y)) { return r.minX <= b.x }  // last line: left of the end point
            return true
        }
    }

    /// Restore paragraph breaks in selected text that has no line breaks:
    /// only OCR lines found in the text are considered (excluding text from other columns at the same height);
    /// a line that clearly stops short of the column's right edge (by 3 or more characters) ends a paragraph, so insert a line break at that spot in the text; also break before the list bullets • ◦.
    static func restoreLineBreaks(_ text: String, lines: [OCRLine]) -> String {
        guard !text.contains("\n") else { return text }
        var chars = Array(text)
        // Locate each line in the text by its last few characters (OCR may misread a character; lines that can't be found are skipped)
        func locate(_ l: OCRLine, from: Int) -> Int? {
            let t = Array(l.text.trimmingCharacters(in: .whitespaces))
            guard t.count >= 3 else { return nil }
            for k in stride(from: min(6, t.count), through: 3, by: -1) {
                if let end = find(Array(t.suffix(k)), in: chars, from: from) { return end }
            }
            return nil
        }
        let column = lines.filter { locate($0, from: 0) != nil }
        var breaks = Set<Int>()
        if column.count >= 2, let right = column.map(\.rect.maxX).max() {
            var cursor = 0
            for l in column.dropLast() {
                guard let end = locate(l, from: cursor) else { continue }
                cursor = end
                let charW = l.rect.width / Double(max(1, l.text.count))
                if right - l.rect.maxX > charW * 3 { breaks.insert(end) }
            }
        }
        for (i, c) in chars.enumerated() where i > 0 && (c == "•" || c == "◦") { breaks.insert(i) }
        for i in breaks.sorted(by: >) where i > 0 && i < chars.count {
            if chars[i - 1] != "\n" && chars[i] != "\n" { chars.insert("\n", at: i) }
        }
        return String(chars)
    }

    /// Find needle in chars[from...]; returns the end position of the match (exclusive)
    private static func find(_ needle: [Character], in chars: [Character], from: Int) -> Int? {
        guard needle.count <= chars.count - from, from >= 0 else { return nil }
        for i in from...(chars.count - needle.count) where Array(chars[i..<(i + needle.count)]) == needle {
            return i + needle.count
        }
        return nil
    }
}
