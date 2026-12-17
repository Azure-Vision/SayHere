import AVFoundation
import Foundation

/// "Re-transcribe" (the main window's recording details, the result card): re-transcribe and clean up from the session folder's screen recording
/// rec.mp4, replacing the speech in session.md.
/// Screenshots stay: reuse last time's 1.jpg, 2.jpg…, no new captures (shots taken live while recording are sharper than frames from the video,
/// and recapturing could change the numbering).
/// Actions stay (listed ones stay listed, numbers unchanged); only pointer pauses (hover) and scrolls recorded by older versions are dropped this
/// time: they're no longer listed (see PostProcessor.importantEvents);
/// the dropped screenshot files are kept (older session.md files still reference them; "Help improve" and feedback attachments leave them out,
/// see PostProcessor.shownShots),
/// shown in events.jsonl is updated to match and shot records the number.
/// For another try when transcription went wrong, cleanup came out badly, or the network dropped during recording and only half was transcribed.
/// Needs the screen recording and the raw events saved while recording (.raw-events.json, .meta.json);
/// screen recordings are cleaned up after 1 day (Storage.cleanup), after which it can't re-transcribe
enum Retranscribe {
    enum Failure: LocalizedError {
        case missing                 // the screen recording or raw events are gone
        case mismatch                // last time's screenshots and actions don't match (leave it alone so screenshots aren't paired with the wrong actions)
        case transcribe(String)      // transcription failed (the original text is untouched)
        case timeout
        case busy                    // this recording is already being re-transcribed

        var errorDescription: String? {
            switch self {
            case .missing: return L.t("retx.error.missing")
            case .mismatch: return L.t("retx.error.mismatch")
            case .transcribe(let e): return L.t("retx.error.transcribe", e)
            case .timeout: return L.t("retx.error.timeout")
            case .busy: return L.t("retx.running")
            }
        }
    }

    /// Whether this recording can be re-transcribed: the screen recording, raw events and last time's event list are all still there
    static func canRun(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: Storage.videoURL(in: dir).path)
            && [".raw-events.json", ".meta.json", "events.jsonl", "session.md"].allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// The text of this recording was edited (editing in the result card first saves the original as session.orig.md): ask before re-transcribing
    static func edited(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.orig.md").path)
    }

    /// Folders being re-transcribed and that run's token: the same folder never runs twice at once; on timeout the token is voided,
    /// so even if that transcription finishes in the background, it won't write into the folder (it checks the token is still valid before writing)
    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [URL: UUID] = [:]
        func begin(_ dir: URL) -> UUID? {
            lock.withLock {
                guard tokens[dir] == nil else { return nil }
                let t = UUID()
                tokens[dir] = t
                return t
            }
        }
        func isCurrent(_ dir: URL, _ t: UUID) -> Bool { lock.withLock { tokens[dir] == t } }
        func end(_ dir: URL, _ t: UUID) { lock.withLock { if tokens[dir] == t { tokens[dir] = nil } } }
    }
    private static let runs = Runs()

    /// Re-transcribe; on success returns the full new session.md. On failure or timeout the original files are untouched.
    /// The original session.md (and session.orig.md if edited) is saved as a timestamped copy, not deleted
    @MainActor
    static func run(dir: URL) async throws -> String {
        guard let token = runs.begin(dir) else { throw Failure.busy }
        defer { runs.end(dir, token) }
        let duration = (try? await AVURLAsset(url: Storage.videoURL(in: dir)).load(.duration).seconds) ?? 60
        // How long to wait at most: transcription gets time by recording length (cloud resend runs at about 8× speed,
        // the local model's first load compiles for 1–2 minutes), plus cleanup
        let limit = 180 + duration * 1.5
        let result: Result<String, Error>? = await withDeadline(limit) {
            do { return .success(try await work(dir: dir, token: token)) } catch { return .failure(error) }
        }
        guard let result else { throw Failure.timeout }   // the token is voided in defer: a run that got lost won't write afterwards
        return try result.get()
    }

    private static func work(dir: URL, token: UUID) async throws -> String {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard canRun(dir),
              let raw = try? dec.decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json"))),
              let list = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { throw Failure.missing }
        let events = PostProcessor.markStaleSelections(raw)

        // Which actions were listed last time and what number each screenshot has (if they don't match,
        // leave it alone so screenshots aren't paired with the wrong actions)
        let lineDec = JSONDecoder()
        let lines = list.split(separator: "\n")
        let listed = lines.map { try? lineDec.decode(InputEvent.self, from: Data($0.utf8)) }
        let indices = events.indices.filter { events[$0].kind != .move }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let jpgs = Set(names.compactMap { n -> Int? in
            n.range(of: #"^\d+\.jpg$"#, options: .regularExpression) == nil ? nil : Int(n.dropLast(4))
        })
        let (shown, shot) = try screenshots(indices: indices, listed: listed, jpgs: jpgs)

        // Transcribe: the live connection from recording time is long gone, so re-transcribe from the screen recording's audio (resend to the cloud,
        // or the local model)
        let videoURL = Storage.videoURL(in: dir)
        let (rawTranscript, transcriptError) = await PostProcessor.transcribe(asset: AVURLAsset(url: videoURL), videoURL: videoURL,
                                                                             events: events, progress: { _ in })
        Task { await WhisperHost.shared.release() }
        if let transcriptError, rawTranscript.segments.isEmpty { throw Failure.transcribe(transcriptError) }

        // Drop pauses and scrolls listed by older versions
        let keep = relist(shown: shown, events: events)
        var frames: [Int: KeyFrame] = [:]
        for i in keep {
            if let n = shot[i] { frames[i] = KeyFrame(eventIndex: i, file: dir.appendingPathComponent("\(n).jpg"), selectedText: events[i].selectedText) }
        }

        // Cleanup (text recognized on screen serves as vocabulary, same as after recording); wait at most 45 seconds, otherwise use the original text
        let ocr = keep.compactMap { shot[$0] }.compactMap { try? String(contentsOf: dir.appendingPathComponent("\($0).txt"), encoding: .utf8) }
        // Filter again for the new transcription (no filtering when cleanup won't run); .screen-filter.json is only recorded once this run's result is
        // really written (see below)
        let parts = TranscriptPolisher.willRun(cloudAtStart: false)
            ? TranscriptPolisher.screenParts(events: events, ocrTexts: ocr, transcript: rawTranscript.segments.map { $0.raw ?? $0.text })
            : nil
        let screen = parts?.text ?? ""
        // Pinyin backstop: only if screen text was read when the shortcut was pressed during recording (see PinyinBackstop), same as after recording
        let base = ScreenContext.Read.load(in: dir).flatMap { $0.source == "none" ? nil : $0 }
            .map { PinyinBackstop.apply(rawTranscript, screenWords: $0.backstopWords + ScreenContext.backstopWords(from: ocr)).0 } ?? rawTranscript
        var transcript = base
        // Pass the recording ID: the server meters trial words and clean-ups per recording, so re-transcribing doesn't count as a new recording
        let recording = PostProcessor.recordingID(in: dir)
        // Tone and that kind of instruction come from what was saved after recording (the frontmost app now is the main window,
        // not the paste target back then); older recordings didn't save it, so leave it out
        let before = (try? Data(contentsOf: dir.appendingPathComponent("transcript.json")))
            .flatMap { try? JSONDecoder().decode(TranscriptOutput.self, from: $0) }
        let tone = before?.tone.flatMap(Tone.init(rawValue:)), note = before?.toneNote.flatMap(ToneCategory.cleanNote)   // hand-edited ones are also cleaned against the limits
        if let r = await withDeadline(45, { await TranscriptPolisher.apply(to: base, screen: screen, recording: recording,
                                                                         tone: tone, note: note, progress: { _ in }) }) {
            transcript = r.0
            transcript.polishError = r.1
        } else {
            transcript.polishError = "timeout"
        }
        transcript.tone = tone?.rawValue
        transcript.toneNote = note

        Storage.installGuideIfNeeded()
        let md = SessionWriter.markdown(dir: dir, events: events, keep: keep, frames: frames, transcript: transcript, transcriptError: transcriptError)
        // Check once more before writing: if it timed out (token voided) or was cancelled, write nothing
        guard runs.isCurrent(dir, token), !Task.isCancelled else { throw Failure.timeout }
        // Save the original version as a timestamped copy (not deleted): session.md → session.before-<time>.md; if edited, session.orig.md → session.orig-<time>.md
        let fm = FileManager.default
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        var stamp = f.string(from: Date())
        var n = 1
        while fm.fileExists(atPath: dir.appendingPathComponent("session.before-\(stamp).md").path) { n += 1; stamp = f.string(from: Date()) + "-\(n)" }
        let mdURL = dir.appendingPathComponent("session.md"), orig = dir.appendingPathComponent("session.orig.md")
        try fm.copyItem(at: mdURL, to: dir.appendingPathComponent("session.before-\(stamp).md"))
        if fm.fileExists(atPath: orig.path) { try fm.moveItem(at: orig, to: dir.appendingPathComponent("session.orig-\(stamp).md")) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let transcriptURL = dir.appendingPathComponent("transcript.json")
        if fm.fileExists(atPath: transcriptURL.path) { try? fm.copyItem(at: transcriptURL, to: dir.appendingPathComponent("transcript.before-\(stamp).json")) }
        try enc.encode(transcript).write(to: transcriptURL)
        TranscriptPolisher.ScreenParts.record(parts, in: dir)   // matches this run's transcript.json; if there's no screen text this time, delete the old one
        // events.jsonl: replace shown with this run's list, record screenshot numbers (older versions didn't, so fill in what was matched above);
        // lines that can't be decoded stay as they are
        let lineEnc = JSONEncoder()
        lineEnc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let listedNow = Set(keep)
        var jsonl = ""
        for (k, line) in lines.enumerated() {
            if var e = listed[k] {
                e.shown = listedNow.contains(indices[k])
                e.shot = shot[indices[k]]
                if let d = try? lineEnc.encode(e), let s = String(data: d, encoding: .utf8) { jsonl += s + "\n"; continue }
            }
            jsonl += line + "\n"
        }
        try jsonl.write(to: dir.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        try md.write(to: mdURL, atomically: true, encoding: .utf8)
        return md
    }

    /// Which actions were listed last time (shown) and each action's screenshot number. indices: events other than pointer moves,
    /// one per line of events.jsonl in the same order;
    /// listed: what each line of events.jsonl decodes to; jpgs: the N.jpg files in the folder.
    /// Newer versions record shot; older ones didn't, so number them in listed order (actions without a screenshot take no number),
    /// which only pairs up one-to-one if the counts match
    static func screenshots(indices: [Int], listed: [InputEvent?], jpgs: Set<Int>) throws -> (shown: [Int], shot: [Int: Int]) {
        guard indices.count == listed.count else { throw Failure.mismatch }
        let shown = zip(indices, listed).filter { $0.1?.shown == true }.map(\.0)
        var shot: [Int: Int] = [:]
        if listed.contains(where: { $0?.shot != nil }) {
            for (i, e) in zip(indices, listed) { if let n = e?.shot, jpgs.contains(n) { shot[i] = n } }
        } else if jpgs.count == shown.count {
            for (n, i) in shown.enumerated() { shot[i] = n + 1 }
        } else if !jpgs.isEmpty {
            throw Failure.mismatch
        }
        return (shown, shot)
    }

    /// What to list this time: other actions as last time; pauses (hover) and scrolls listed by older versions are dropped this time
    /// (pauses and scrolls are never listed, see PostProcessor.importantEvents)
    static func relist(shown: [Int], events: [InputEvent]) -> [Int] {
        shown.filter { events[$0].kind != .hover && events[$0].kind != .scroll }
    }

    /// Self-check (run in --scroll-check): how screenshot numbers are matched, and pauses and scrolls dropped on re-transcription
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        // Click (0), a scroll in Claude (1, recorded by an older version), a pointer move (2, not in events.jsonl), click (3)
        var click = InputEvent(kind: .click, t: 0.5, x: 0.2, y: 0.2, button: "left", clickCount: 1); click.windowID = 2
        var scroll = InputEvent(kind: .scroll, t: 5, x: 0.5, y: 0.5); scroll.endT = 6; scroll.scrollDY = -300; scroll.windowID = 1
        let move = InputEvent(kind: .move, t: 7, x: 0.1, y: 0.1)
        var click2 = click; click2.t = 12
        let events = [click, scroll, move, click2]
        let indices = [0, 1, 3]
        func line(_ e: InputEvent, shown: Bool, shot: Int? = nil) -> InputEvent { var e = e; e.shown = shown; e.shot = shot; return e }

        // Older version: no shot recorded, all three listed, three screenshots
        let legacy = [line(click, shown: true), line(scroll, shown: true), line(click2, shown: true)]
        if let r = try? screenshots(indices: indices, listed: legacy, jpgs: [1, 2, 3]) {
            let (shown, shot) = r
            check("旧版（没记截图编号）：按顺序对上截图", indices.map { shot[$0] ?? 0 }, [1, 2, 3])
            let keep = relist(shown: shown, events: events)
            check("旧版：滚动这次去掉，后面的点击还是 3.jpg", keep.map { shot[$0] ?? 0 }, [1, 3])
        } else { check("旧版：对得上截图", false, true) }
        check("旧版：截图数量对不上就不动", (try? screenshots(indices: indices, listed: legacy, jpgs: [1, 2])) == nil, true)

        // Newer version (re-transcribed once): scroll shown = false, shot still records 2: don't bring it back
        let rewritten = [line(click, shown: true, shot: 1), line(scroll, shown: false, shot: 2), line(click2, shown: true, shot: 3)]
        if let r = try? screenshots(indices: indices, listed: rewritten, jpgs: [1, 2, 3]) {
            let (shown, shot) = r
            check("新版：按 shot 对截图", indices.map { shot[$0] ?? 0 }, [1, 2, 3])
            check("新版：去掉过的滚动不放回来", relist(shown: shown, events: events), [0, 3])
        } else { check("新版：对得上截图", false, true) }

        // 3gei recorded by an older version (dictating into Lark; the pauses and scrolls in the Lark window were all listed, each with a screenshot):
        // all dropped on re-transcription, only the speech remains
        var hover = InputEvent(kind: .hover, t: 2.42, x: 0.6, y: 0.4); hover.windowID = 214; hover.window = "Lark"
        var larkScroll = InputEvent(kind: .scroll, t: 2.54, x: 0.6, y: 0.4); larkScroll.endT = 2.82; larkScroll.scrollDY = 362
        larkScroll.windowID = 214; larkScroll.window = "Lark"
        let old = [line(hover, shown: true, shot: 1), line(larkScroll, shown: true, shot: 2)]
        if let r = try? screenshots(indices: [0, 1], listed: old, jpgs: [1, 2]) {
            check("3gei：重新转写时停住、滚动都不列", relist(shown: r.shown, events: [hover, larkScroll]), [Int]())
        } else { check("3gei：对得上截图", false, true) }

        // "Help improve" and feedback attachments only carry screenshots of listed actions (PostProcessor.shownShots)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("relist-check-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        func write(_ lines: [InputEvent]) {
            let text = lines.compactMap { try? enc.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }.joined(separator: "\n") + "\n"
            try? text.write(to: tmp.appendingPathComponent("events.jsonl"), atomically: true, encoding: .utf8)
        }
        write([line(click, shown: true, shot: 1), line(hover, shown: false, shot: 2), line(larkScroll, shown: true, shot: 3)])
        check("上传：只带列出来的截图，以前的版本列出来的滚动也不带", PostProcessor.shownShots(in: tmp), Set([1]))
        if let copy = Contribute.shownEventsCopy(tmp), let text = try? String(contentsOf: copy, encoding: .utf8) {
            let kinds = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(InputEvent.self, from: Data($0.utf8)).kind.rawValue }
            check("上传的 events.jsonl：不带滚动、去掉的停住", kinds, ["click"])
            try? FileManager.default.removeItem(at: copy)
        } else { check("上传的 events.jsonl：写得出来", false, true) }
        write([line(click, shown: true), line(hover, shown: true)])
        check("上传：旧版没记截图编号，照旧都带", PostProcessor.shownShots(in: tmp) == nil, true)
        try? FileManager.default.removeItem(at: tmp)
        return ok
    }
}
