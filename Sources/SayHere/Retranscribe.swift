import AVFoundation
import Foundation

/// “重新转写”（主窗口的录制详情、结果卡片）：用会话文件夹里的录屏 rec.mp4 重新转写、整理，换掉 session.md 里说的话。
/// 截图照旧：用上次的 1.jpg、2.jpg…，不重新截（录制时实时截的图比从录屏里取的清楚，重截还可能换掉编号）。
/// 操作照旧（列出来的还列、编号不变），只有以前的版本录的光标停住（悬停）、滚动这次去掉：都不再列（见 PostProcessor.importantEvents）；
/// 去掉的截图文件留着（旧版 session.md 还引用着它；“帮助改进”、反馈附件不带，见 PostProcessor.shownShots），
/// events.jsonl 里 shown 跟着改、shot 记着编号。
/// 转写出错、整理得不好、录制时网络断了只转出一半时，可以再来一次。
/// 要有录屏和录制时存下的原始事件（.raw-events.json、.meta.json）；录屏过 1 天会被清理（Storage.cleanup），之后就不能重新转写了
enum Retranscribe {
    enum Failure: LocalizedError {
        case missing                 // 录屏或原始事件没了
        case mismatch                // 上次的截图和操作对不上（不动，免得截图配错操作）
        case transcribe(String)      // 转写失败（原来的文字不动）
        case timeout
        case busy                    // 这个录制正在重新转写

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

    /// 这个录制能不能重新转写：录屏、原始事件、上次的事件清单都还在
    static func canRun(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: Storage.videoURL(in: dir).path)
            && [".raw-events.json", ".meta.json", "events.jsonl", "session.md"].allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// 这个录制里的文字改过（结果卡片里改字时会先把原样存成 session.orig.md）：重新转写前要问一下
    static func edited(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.orig.md").path)
    }

    /// 正在重新转写的文件夹和那一次的编号：同一个不同时跑两次；超时了就作废这个编号，
    /// 那次转写就算还在后台跑完，也不会再往文件夹里写（写之前要核对编号还算不算数）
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

    /// 重新转写，成功返回新的 session.md 全文。失败、超时时原来的文件都不动。
    /// 原来的 session.md（改过的话还有 session.orig.md）带时间戳另存一份，不删
    @MainActor
    static func run(dir: URL) async throws -> String {
        guard let token = runs.begin(dir) else { throw Failure.busy }
        defer { runs.end(dir, token) }
        let duration = (try? await AVURLAsset(url: Storage.videoURL(in: dir)).load(.duration).seconds) ?? 60
        // 最多等多久：转写按录音长度留时间（重推云端约 8 倍速、本地模型第一次加载要编译 1～2 分钟），再加整理
        let limit = 180 + duration * 1.5
        let result: Result<String, Error>? = await withDeadline(limit) {
            do { return .success(try await work(dir: dir, token: token)) } catch { return .failure(error) }
        }
        guard let result else { throw Failure.timeout }   // defer 里作废编号：跑丢的那次之后不会再写
        return try result.get()
    }

    private static func work(dir: URL, token: UUID) async throws -> String {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard canRun(dir),
              let raw = try? dec.decode([InputEvent].self, from: Data(contentsOf: dir.appendingPathComponent(".raw-events.json"))),
              let list = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { throw Failure.missing }
        let events = PostProcessor.markStaleSelections(raw)

        // 上次列出了哪些操作、截图是几号（对不上就不动，免得截图配错操作）
        let lineDec = JSONDecoder()
        let lines = list.split(separator: "\n")
        let listed = lines.map { try? lineDec.decode(InputEvent.self, from: Data($0.utf8)) }
        let indices = events.indices.filter { events[$0].kind != .move }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let jpgs = Set(names.compactMap { n -> Int? in
            n.range(of: #"^\d+\.jpg$"#, options: .regularExpression) == nil ? nil : Int(n.dropLast(4))
        })
        let (shown, shot) = try screenshots(indices: indices, listed: listed, jpgs: jpgs)

        // 转写：录制时的实时连接早就断了，从录屏里的声音重新转（云端重推，或本地模型）
        let videoURL = Storage.videoURL(in: dir)
        let (rawTranscript, transcriptError) = await PostProcessor.transcribe(asset: AVURLAsset(url: videoURL), videoURL: videoURL,
                                                                             events: events, progress: { _ in })
        Task { await WhisperHost.shared.release() }
        if let transcriptError, rawTranscript.segments.isEmpty { throw Failure.transcribe(transcriptError) }

        // 以前的版本列出的停住、滚动去掉
        let keep = relist(shown: shown, events: events)
        var frames: [Int: KeyFrame] = [:]
        for i in keep {
            if let n = shot[i] { frames[i] = KeyFrame(eventIndex: i, file: dir.appendingPathComponent("\(n).jpg"), selectedText: events[i].selectedText) }
        }

        // 整理（屏幕上认出来的字当词表，和录完时一样）；最多等 45 秒，不行就用原文
        let ocr = keep.compactMap { shot[$0] }.compactMap { try? String(contentsOf: dir.appendingPathComponent("\($0).txt"), encoding: .utf8) }
        // 按新的转写重新筛（不会整理时不筛）；.screen-filter.json 等这次的结果真的写下去时再记（见下面）
        let parts = TranscriptPolisher.willRun(cloudAtStart: false)
            ? TranscriptPolisher.screenParts(events: events, ocrTexts: ocr, transcript: rawTranscript.segments.map { $0.raw ?? $0.text })
            : nil
        let screen = parts?.text ?? ""
        // 拼音兜底：录制时按下快捷键读到了屏幕文字才做（见 PinyinBackstop），和录完时一样
        let base = ScreenContext.Read.load(in: dir).flatMap { $0.source == "none" ? nil : $0 }
            .map { PinyinBackstop.apply(rawTranscript, screenWords: $0.backstopWords + ScreenContext.backstopWords(from: ocr)).0 } ?? rawTranscript
        var transcript = base
        // 带上录制编号：后台按录制算试用字数，重新转写不会把同一段再算一次
        let recording = PostProcessor.recordingID(in: dir)
        // 语气、那一类的要求用录完时记下的（现在最前面的是主窗口，不是当时的粘贴目标）；旧录制没记，就不带
        let before = (try? Data(contentsOf: dir.appendingPathComponent("transcript.json")))
            .flatMap { try? JSONDecoder().decode(TranscriptOutput.self, from: $0) }
        let tone = before?.tone.flatMap(Tone.init(rawValue:)), note = before?.toneNote.flatMap(ToneCategory.cleanNote)   // 手改过的也按上限清一遍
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
        // 写之前再核对一次：超时了（编号作废）或者被取消了，就什么都不写
        guard runs.isCurrent(dir, token), !Task.isCancelled else { throw Failure.timeout }
        // 原来的版本带时间戳另存（不删）：session.md → session.before-<时间>.md；改过的话 session.orig.md → session.orig-<时间>.md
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
        TranscriptPolisher.ScreenParts.record(parts, in: dir)   // 和这次的 transcript.json 对得上；这次没有截图文字就删掉旧的
        // events.jsonl：shown 换成这次列出的，记上截图编号（旧版没记，按上面对出来的补上）；解不出来的行原样留着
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

    /// 上次列出了哪些操作（shown）、每个操作的截图是几号。indices：除光标移动以外的事件，和 events.jsonl 一行一个、顺序一样；
    /// listed：events.jsonl 每行解出来的；jpgs：文件夹里有的 N.jpg。
    /// 新版记着 shot；旧版没记，按列出的顺序编号（没截到图的操作不占号），数量对得上才能一一对应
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

    /// 这次列出哪些：别的操作照上次；以前的版本列出的停住（悬停）、滚动这次去掉（停住、滚动一律不列，见 PostProcessor.importantEvents）
    static func relist(shown: [Int], events: [InputEvent]) -> [Int] {
        shown.filter { events[$0].kind != .hover && events[$0].kind != .scroll }
    }

    /// 自检（--scroll-check 里跑）：截图编号怎么对、重新转写时停住和滚动去掉
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        // 点击（0）、Claude 里的滚动（1，以前的版本录的）、光标移动（2，events.jsonl 里没有）、点击（3）
        var click = InputEvent(kind: .click, t: 0.5, x: 0.2, y: 0.2, button: "left", clickCount: 1); click.windowID = 2
        var scroll = InputEvent(kind: .scroll, t: 5, x: 0.5, y: 0.5); scroll.endT = 6; scroll.scrollDY = -300; scroll.windowID = 1
        let move = InputEvent(kind: .move, t: 7, x: 0.1, y: 0.1)
        var click2 = click; click2.t = 12
        let events = [click, scroll, move, click2]
        let indices = [0, 1, 3]
        func line(_ e: InputEvent, shown: Bool, shot: Int? = nil) -> InputEvent { var e = e; e.shown = shown; e.shot = shot; return e }

        // 旧版：没记 shot，三个都列了、有三张图
        let legacy = [line(click, shown: true), line(scroll, shown: true), line(click2, shown: true)]
        if let r = try? screenshots(indices: indices, listed: legacy, jpgs: [1, 2, 3]) {
            let (shown, shot) = r
            check("旧版（没记截图编号）：按顺序对上截图", indices.map { shot[$0] ?? 0 }, [1, 2, 3])
            let keep = relist(shown: shown, events: events)
            check("旧版：滚动这次去掉，后面的点击还是 3.jpg", keep.map { shot[$0] ?? 0 }, [1, 3])
        } else { check("旧版：对得上截图", false, true) }
        check("旧版：截图数量对不上就不动", (try? screenshots(indices: indices, listed: legacy, jpgs: [1, 2])) == nil, true)

        // 新版（重新转写过一次）：滚动 shown = false、shot 还记着 2：不放回来
        let rewritten = [line(click, shown: true, shot: 1), line(scroll, shown: false, shot: 2), line(click2, shown: true, shot: 3)]
        if let r = try? screenshots(indices: indices, listed: rewritten, jpgs: [1, 2, 3]) {
            let (shown, shot) = r
            check("新版：按 shot 对截图", indices.map { shot[$0] ?? 0 }, [1, 2, 3])
            check("新版：去掉过的滚动不放回来", relist(shown: shown, events: events), [0, 3])
        } else { check("新版：对得上截图", false, true) }

        // 以前的版本录的 3gei（往飞书里口述，飞书窗口里的停住、滚动都列了、各有一张截图）：重新转写时都去掉，只剩说的话
        var hover = InputEvent(kind: .hover, t: 2.42, x: 0.6, y: 0.4); hover.windowID = 214; hover.window = "Lark"
        var larkScroll = InputEvent(kind: .scroll, t: 2.54, x: 0.6, y: 0.4); larkScroll.endT = 2.82; larkScroll.scrollDY = 362
        larkScroll.windowID = 214; larkScroll.window = "Lark"
        let old = [line(hover, shown: true, shot: 1), line(larkScroll, shown: true, shot: 2)]
        if let r = try? screenshots(indices: [0, 1], listed: old, jpgs: [1, 2]) {
            check("3gei：重新转写时停住、滚动都不列", relist(shown: r.shown, events: [hover, larkScroll]), [Int]())
        } else { check("3gei：对得上截图", false, true) }

        // “帮助改进”、反馈附件只带列出来的操作的截图（PostProcessor.shownShots）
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
