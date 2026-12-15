import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// 录制会话的元数据（停止录制后写入 meta.json，后处理也可以单独据此重跑）。
struct SessionMeta: Codable {
    var startedAt: Date
    var videoWidth: Int
    var videoHeight: Int
    var displayName: String? = nil
}

/// 关键帧：对应一个事件的局部截图与选中文字。
struct KeyFrame {
    var eventIndex: Int
    var file: URL                       // 局部截图 N.jpg
    var selectedText: String? = nil     // 选中的原文（辅助功能优先，否则 OCR）
    var selectionFromOCR = false
}

/// 停止录制后的处理：筛掉不重要的事件 → 转写与截图/OCR 同时进行 → 写出 session.md 等文件。
enum PostProcessor {
    /// 这段录制的编号（开始录制时写进 .recording-id；“帮助改进”不上传它，免得和账户对上）
    static func recordingID(in dir: URL) -> String? {
        (try? String(contentsOf: dir.appendingPathComponent(".recording-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 这次录制什么都没录到：没有说话、也没有要列出的鼠标操作（看 run 写下的 transcript.json 和 events.jsonl）
    static func capturedNothing(dir: URL) -> Bool {
        let transcript = (try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))))
        guard transcript?.segments.isEmpty ?? true, transcript?.transcribeError == nil else { return false }   // 转写失败不算没录到
        return !hasListedActions(dir: dir)
    }

    /// 这次录制有没有要列出的操作（点击、指向……，带截图）：转写失败时有这些也照常复制、粘贴
    static func hasListedActions(dir: URL) -> Bool {
        let events = (try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
        return events.contains("\"shown\":true")
    }

    /// 转写没成功（没有一句话、但有失败原因）：返回原因。录音、截图都在，记录留着，之后可以重新转写
    static func transcribeFailure(dir: URL) -> String? {
        guard let t = try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))),
              t.segments.isEmpty else { return nil }
        return t.transcribeError
    }

    /// cloud / local：录制时已经在边录边转的云端连接 / 本地转写（停止后取结果）；都没有的话按设置用云端重推或本地整段转写
    /// target：要粘贴进去的地方是哪一类（录完一开始就在后台读的，见 ToneTarget.category）：语气按它。nil（命令行重跑）= 不带语气
    static func run(dir: URL, events allEvents: [InputEvent], meta: SessionMeta, cloud: CloudTranscriber? = nil,
                    local: LocalStreamTranscriber? = nil, live: LiveShots? = nil, reuse: TranscriptOutput? = nil,
                    target targetTask: Task<ToneCategory?, Never>? = nil, screenContext: ScreenContextRead? = nil,
                    progress: @escaping (String) -> Void) async throws -> URL {
        let videoURL = Storage.videoURL(in: dir)
        let asset = AVURLAsset(url: videoURL)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let W = Double(meta.videoWidth), H = Double(meta.videoHeight)
        let allEvents = markStaleSelections(allEvents)   // 旧版本录的没有“旧选区”标记：在这里补上（截图、写结果都用这份）

        // 1) 去掉不重要的事件（瞄准、导航、重复）
        let candidates = importantEvents(allEvents, W: W, H: H)

        // 2) 转写的同时，给列出的操作（点击、拖拽、激光笔亮过的指向）截图、识别屏幕文字（OCR，每张约 0.7 秒，是处理时间的大头）。
        //    列哪些不看说的话（滚动不再录，见 InputTracker），所以都不用等转写
        progress(L.t("progress.transcribe"))
        // 筛屏幕文字时要转拼音，第一次要加载系统的转换表：趁转写的时候先在后台加载好
        if reuse == nil, TranscriptPolisher.willRun(cloudAtStart: cloud != nil) { Task.detached(priority: .utility) { ScreenFilter.warmUp() } }
        // reuse：调试时沿用已有的转写（不再转写、整理），只重新生成时间线
        // 转写最多等这么久（测试用户遇到过一直停在“转写中”）：按录音长度留时间（云端重推约 8 倍速、本地模型第一次加载要编译
        // 1～2 分钟），超时就当转写失败——截图、操作照常写出来，结果里写明转写失败，之后可以在主窗口里“重新转写”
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
        // 用完的本地模型放掉，不等：它要是还在加载（启动时预加载，新版本第一次要编译 1～2 分钟），等着会一直停在“转写中”
        Task { await WhisperHost.shared.release() }
        var transcript = rawTranscript

        // 3) 列出来的就是上面挑出来的：激光笔亮过的晃动 / 绕圈指示一律列出、截图（激光笔亮了就要截图，不管前后有没有在说话），
        // 只有“亮完 1 秒内在附近点击”这一种不列（点击的截图已经说明了位置）；光标停住、滚动（以前的版本录的）不列（见 importantEvents）
        progress(L.t("progress.timeline"))
        let keep = candidates
        RecordingDiag.current?.mark("shots")

        // 3.5) 整理文字：改正识别错字、删掉口头禅，屏幕上的文字当词表（没设置 key / 关掉时跳过，失败时用原文）
        if reuse == nil {
            let ocrTexts = keep.compactMap { shots[$0]?.ocr.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
            // 按下快捷键时读到的屏幕文字（见 ScreenContext）：一般早就读完了；很短的录音最多再等到按下后 1.6 秒。
            // 存进录制文件夹（重新转写、恢复取消的录制时用），开流时放了几个词、等了多久记进诊断（只记数字）
            let diagNow = RecordingDiag.current   // 下面要等一会儿：先拿住这一段的诊断记录
            var keyDown: ScreenContext.Read?
            if screenContext != nil, cloud?.usesScreenContext == false {
                // 这次连的是 ElevenLabs（Soniox 出错时的备用）：它不收屏幕词，也没有置信度给兜底用，读到的不存
                diagNow?.set("screen_ctx_source", "unused")
            } else if let screenContext {
                keyDown = await screenContext.value(until: screenContext.keyDown + ScreenContext.stopWait)
                if let keyDown, keyDown.source != "none" { keyDown.save(in: dir) }   // 只存筛过的词（见 ScreenContext.Read）
                Self.recordScreenContext(keyDown, cloud: cloud, diag: diagNow)
            } else {
                keyDown = ScreenContext.Read.load(in: dir)
            }
            // 拼音兜底：转写里和屏幕上某个词同音不同字、识别器又没把握的，换成屏幕上的写法（迷药 → 密钥；见 PinyinBackstop）。
            // 按下时读到了屏幕文字才做（读不到、没读的和以前一模一样），再加上录制中截图识别出的文字
            let usable = keyDown.flatMap { $0.source == "none" ? nil : $0 }
            let (backstopped, swaps) = usable.map {
                PinyinBackstop.apply(rawTranscript, screenWords: $0.backstopWords + ScreenContext.backstopWords(from: ocrTexts))
            } ?? (rawTranscript, [])
            if usable != nil { diagNow?.set("backstop_swaps", swaps.count) }
            if Transcriber.debug, !swaps.isEmpty { print("[backstop]", swaps.map { "\($0.from)→\($0.to)" }.joined(separator: " ")) }
            // 整理最多等 45 秒（每个请求只有“多久没收到数据”的超时，没有总的期限），不行就用原文。
            // 带上录制编号（试用字数按录制算）和开始时是不是云端（Free 用户不调整理）
            let recording = Self.recordingID(in: dir), cloudAtStart = cloud != nil
            // 截图文字只留和说的话有关的行；留了哪些、去掉了哪些记在 .screen-filter.json（本机）。
            // 这一段不会整理（整理关着、Free、没登录）就不拼也不筛：这一步在按结束到粘贴之间
            let parts = TranscriptPolisher.willRun(cloudAtStart: cloudAtStart)
                ? TranscriptPolisher.screenParts(events: allEvents, ocrTexts: ocrTexts, transcript: rawTranscript.segments.map { $0.raw ?? $0.text })
                : nil
            TranscriptPolisher.ScreenParts.record(parts, in: dir)
            let screen = parts?.text ?? ""
            let raw = backstopped
            let diag = RecordingDiag.current   // 这一段的诊断记录：整理请求的耗时记在它上面，回复来得晚也不会记到别的录制上
            // 语气按粘贴目标那一类：整理时发给后台，句末句号、很随意的小写也按它（整理关着时也算）。
            // 粘贴目标是 Say Here 自己（向导练习、主窗口）、或者没读出来时没有语气，和以前一样；命令行重跑也不带。
            // 那一类用户写的一句要求（ToneCategory.note）也一起发。
            // 一般早就读好了（几十毫秒，和转写、截图同时读的）；对方 App 卡着、网址读不动时最多再等 1 秒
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

        // 4) 截图按顺序编号为 1.jpg、2.jpg…（先清掉上次处理留下的编号文件）
        let fm = FileManager.default
        removeNumberedFiles(in: dir)
        var frames: [Int: KeyFrame] = [:]
        var numbers: [Int: Int] = [:]   // 事件 → 截图编号，写进 events.jsonl（重新转写时按它找回截图）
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

        // 5) 写文件。转写失败的（没有一句话，但不是因为录音里没声音）记下原因：不当成“什么都没录到”，记录留着可以重新转写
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
        ScreenShots.removeSpares(in: dir)   // 别的屏幕上的备用图（取消后恢复的录制里可能还留着）：用不上了

        Storage.installGuideIfNeeded()   // 结果最后一行会引用它，确保存在
        let md = SessionWriter.markdown(dir: dir, events: allEvents, keep: keep, frames: frames,
                                        transcript: transcript, transcriptError: transcriptError)
        let mdURL = dir.appendingPathComponent("session.md")
        try md.write(to: mdURL, atomically: true, encoding: .utf8)
        return mdURL
    }

    /// events.jsonl 里的样子：坐标换算成视频像素（别的屏幕上的换算成那块屏幕截图的像素，screenSize），时间留两位小数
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

    /// 列出来的操作的截图编号（events.jsonl 里 shown 是 true、记着 shot 的；以前的版本录的滚动不算）。重新转写时去掉的操作的截图文件
    /// 还留在文件夹里，“帮助改进”、反馈附件只带列出来的这些。旧版没记 shot：返回 nil（那时文件夹里的编号截图都是列出来的）
    static func shownShots(in dir: URL) -> Set<Int>? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return nil }
        let dec = JSONDecoder()
        let events = text.split(separator: "\n").compactMap { try? dec.decode(InputEvent.self, from: Data($0.utf8)) }
        guard events.contains(where: { $0.shot != nil }) else { return nil }
        return Set(events.compactMap { $0.shown == true && $0.kind != .scroll ? $0.shot : nil })   // 以前的版本列出来的滚动也不带
    }

    // MARK: - 筛选事件

    /// 只留下表达意图的事件，去掉“为了做下一个动作”的准备动作：
    /// - 光标停住（悬停，以前的版本才记）：一律不列。停住只是光标搁着，不管说了什么（“这个”……）都不算在指；
    ///   要指就晃一晃（只有晃鼠标、点击、滑动的时候才截图）
    /// - 滚动（以前的版本才记）：一律不列（录制时屏幕上没有提示的动作不该被截进来）
    /// - 晃动指示结束后 1 秒内（含正好 1 秒）在附近（120 像素内）点击 / 拖拽：点击、划选的截图已经说明了位置。
    ///   除了这一种，激光笔亮过的指向都列出（不看说话）
    /// - 单击后 2 秒内在附近（150 像素内）开始划选/双击/三击：单击只是在定位、聚焦
    /// - 单击的元素文字就是 5 秒内随后划选的文字：只留划选
    static func importantEvents(_ events: [InputEvent], W: Double, H: Double) -> [Int] {
        let idx = events.indices.filter { events[$0].kind != .move }
        // 不在同一块屏幕上的（别的屏幕上的坐标是相对那块屏幕的）：不算“附近”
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

    /// 自检（--scroll-check，名字沿用）：哪些操作列出来、截图。滚动一律不列（不再录；以前的版本录的、列出来过的也不列），
    /// 光标停住一律不列；激光笔亮过的晃动指示照列（只有亮完 1 秒内在附近点击 / 划选时只列点击、划选）；点击、划选照列。
    /// 重新转写时一样（Retranscribe.relist），上传也不带滚动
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

        // 滚动：不再录（录制时屏幕上没有提示的动作不该被截进来）。以前的版本录的滚动哪里都不列、不截图
        let chromeScroll = at(.scroll, 2.4, end: 2.9, app: "Google Chrome", window: 3, title: "Pricing")
        check("滚动（以前的版本录的）：在浏览器里演示网页也不列", shown([chromeScroll]), [String]())
        check("滚动：在飞书、Claude 里翻也不列", shown([lark(.scroll, 2.54, end: 2.82), at(.scroll, 5, end: 6, app: "Claude", window: 1, title: "Claude")]), [String]())
        // 用户反馈（录制 wcj7）：往微信里口述，没有激光笔，在会话列表里往上翻了一下，以前列成“向上滚动”、截了图
        var wcj7 = at(.scroll, 1.31, end: 1.84, x: 0.15, app: "WeChat", window: 526, title: "Weixin"); wcj7.scrollDX = 827; wcj7.scrollDY = 2768
        check("反馈（wcj7）：微信里翻会话列表：不列", shown([wcj7]), [String]())
        // 网站上的例子（指着标题、再往下滚）：只剩指向
        var point = InputEvent(kind: .point, t: 2, x: 0.5, y: 0.2); point.endT = 4; point.app = "Safari"; point.windowID = 2
        check("指着标题、再往下滚：只列指向", shown([point, at(.scroll, 5, end: 5.4, app: "Safari", window: 2, title: "Pricing")]), ["point"])
        check("滚动、再点击：只列点击", shown([chromeScroll, at(.click, 4, app: "Google Chrome", window: 3, title: "Pricing")]), ["click"])
        // 用户反馈（3gei、igz9，0.6.1）：往飞书里口述，停住、滚动都列了截图。现在停住、滚动都不列
        check("反馈（3gei）：飞书里停住、往上翻：什么都不列", shown([lark(.hover, 2.42), lark(.scroll, 2.54, end: 2.82)]), [String]())
        check("反馈（igz9）：飞书里停住、往下翻：什么都不列",
              shown([lark(.hover, 0.8), at(.scroll, 3.62, end: 4.69, x: 0.665, app: "Lark", window: 214, title: "Lark")]), [String]())

        // 光标停住（悬停，以前的版本才记）：哪里都不列、不截图，不管说了什么
        let chromeHover = at(.hover, 2.42, app: "Google Chrome", window: 3, title: "Pricing")
        check("停住（在飞书里）：不列", shown([lark(.hover, 2.42)]), [String]())
        check("停住（在浏览器里）：不列", shown([chromeHover]), [String]())
        check("停住（在 Claude 的回答上）：不列", shown([at(.hover, 2.42, app: "Claude", window: 1, title: "Claude")]), [String]())
        // 用户反馈（录制 c57m，0.6.1）：往 Claude 桌面版的输入框里口述，光标停在 Claude 窗口里两次：以前列成两条“指向”，现在只剩说的话
        var usage = at(.hover, 4.51, app: "Claude", window: 159, title: "Claude"); usage.element = "pop up button「Usage: Weekly · all models: 65%」"
        check("反馈（c57m）：在 Claude 里停住两次：什么都不列", shown([usage, at(.hover, 6.71, x: 0.557, app: "Claude", window: 159, title: "Claude")]), [String]())

        // 有意的照列：晃动（激光笔亮过）、划选、点击
        check("晃动（指向）在浏览器里：照列", shown([at(.point, 2.4, end: 3.2, app: "Google Chrome", window: 3, title: "Pricing")]), ["point"])
        check("在飞书里晃动：照列（明确在指）", shown([lark(.point, 2.4, end: 3.2)]), ["point"])
        var lateLit = at(.point, 2.8, end: 3.3, app: "Google Chrome", window: 3, title: "Pricing")
        lateLit.path = [[1.7, 0.63, 0.44], [2.8, 0.64, 0.44], [3.3, 0.64, 0.45]]
        check("说完才晃、激光笔晚亮：照列", shown([lateLit]), ["point"])
        var noPath = lateLit; noPath.path = nil
        check("没有轨迹的指向：激光笔亮过就列", shown([noPath]), ["point"])
        // 例外 ①：亮完 1 秒内在附近点了一下：只留点击（点击的截图已经说明了位置）；离得远、隔得久的两个都留
        let quiet = at(.point, 12.0, end: 12.8, app: "Google Chrome", window: 3, title: "Pricing")
        var clickNear = at(.click, 13.3, x: 0.64, app: "Google Chrome", window: 3, title: "Pricing"); clickNear.y = 0.445
        check("激光笔亮完 0.5 秒在附近点击：只列点击", shown([quiet, clickNear]), ["click"])
        var clickLate = clickNear; clickLate.t = 14.5
        check("激光笔亮完 1.7 秒才点击：两个都列", shown([quiet, clickLate]), ["point", "click"])
        var clickFar = clickNear; clickFar.x = 0.9
        check("激光笔亮完 0.5 秒在远处点击：两个都列", shown([quiet, clickFar]), ["point", "click"])
        // 正好 1 秒（边界算在内）：只列点击；过了一点：两个都列。用二进制能精确表示的时刻，免得浮点误差落在边界两边
        let edge = at(.point, 12.0, end: 12.5, app: "Google Chrome", window: 3, title: "Pricing")
        var clickAt1 = clickNear; clickAt1.t = 13.5
        check("激光笔亮完正好 1 秒在附近点击：只列点击", shown([edge, clickAt1]), ["click"])
        var clickAfter1 = clickNear; clickAfter1.t = 13.5625
        check("激光笔亮完 1.06 秒在附近点击：两个都列", shown([edge, clickAfter1]), ["point", "click"])
        var dragNear = at(.drag, 13.0, end: 13.4, app: "Google Chrome", window: 3, title: "Pricing"); dragNear.x = 0.64
        check("激光笔亮完 0.5 秒在附近划选：只列划选", shown([edge, dragNear]), ["drag"])
        check("在飞书里划选：照列", shown([lark(.drag, 2.4, end: 2.9)]), ["drag"])
        check("在浏览器里点击：照列", shown([at(.click, 2.4, app: "Google Chrome", window: 3, title: "Pricing")]), ["click"])

        // 以前的版本录的停住：停在哪的窗口标题、元素名不当整理的词表
        var oldHover = lark(.hover, 2.42); oldHover.window = "Privacy Settings"; oldHover.element = "按钮「隐私合规」"
        var clickEv = at(.click, 3, app: "Safari", window: 2, title: "Pricing"); clickEv.element = "按钮「订阅」"
        let parts = TranscriptPolisher.screenParts(events: [oldHover, clickEv], ocrTexts: [], transcript: ["这个阶段"])
        check("整理的词表：停住的窗口标题、元素名不算，点击的照算", parts.structLines, ["Pricing", "订阅"])

        // 重新转写（截图编号对得上、滚动和停住不再列）、上传只带列出来的截图（不带滚动）
        ok = Retranscribe.selfCheck() && ok
        return ok
    }

    /// `按钮「提交」` → `提交`
    static func elementName(_ element: String?) -> String? {
        guard let e = element, let a = e.firstIndex(of: "「"), let b = e.lastIndex(of: "」"), a < b else { return nil }
        let name = String(e[e.index(after: a)..<b]).trimmingCharacters(in: .whitespaces)
        return name.hasSuffix("…") ? String(name.dropLast()) : name
    }

    // MARK: - 转写

    /// 转写：云端实时（录制时边录边转，停止后约 0.2 秒）→ 失败时把录音重推一遍 → 再不行用本地 Whisper。
    /// 选了本地，或者是 Free 套餐（见 Account）：录制时边录边转（停止后约 1 秒）→ 出问题时整段重新转
    static func transcribe(asset: AVURLAsset, videoURL: URL, events: [InputEvent], cloud: CloudTranscriber? = nil,
                           local: LocalStreamTranscriber? = nil,
                           progress: @escaping (String) -> Void) async -> (TranscriptOutput, String?) {
        let empty = TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])
        guard ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false else {
            cloud?.cancel(); local?.cancel()   // 不然云端连接一直开着（按连接时长计费）
            return (empty, L.t("out.noAudio"))
        }
        if let cloud, let out = await cloud.finish() {
            RecordingDiag.current?.set("transcriber", cloud.providerName)
            // Soniox 的 token 里有几个带置信度、几个字标成没把握（拼音兜底靠它；字段改名的话这里会变成 0）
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
        // 后台拦下了云端（402 Free、401 要登录、426 要更新）：不重推，重推也是一样的结果。
        // Free 改用本机转写，模型没下载就现在下载（胶囊上显示百分比）；要登录、要更新时只在模型已经下好时用本机
        let block: CloudGate.Block = (cloud?.error as? Backend.Failure)?.gate
            ?? (CloudTranscriber.mode == "cloud" ? CloudGate.block : .none)
        if block != .none { RecordingDiag.current?.set("cloud_block", "\(block)") }
        if block == .signIn || block == .update, !Transcriber.modelDownloaded {
            return (empty, L.t(block == .update ? "plan.err.update" : "plan.err.signIn"))
        }
        if block == .none, CloudTranscriber.available {
            var cloudError: Error? = cloud?.error
            if (cloudError as? Backend.Failure)?.rateLimited != true {   // 被限流了就不重推（再要令牌也是 429）
                do {
                    RecordingDiag.current?.set("transcriber", "replay")
                    // 带上录制编号：重推、之后的重新转写都算同一段录制（后台按录制算试用字数）
                    return (try await CloudTranscriber.replay(audioURL: videoURL, recording: Self.recordingID(in: videoURL.deletingLastPathComponent())), nil)
                }
                catch { cloudError = error; if Transcriber.debug { print("[cloud] replay failed:", error.localizedDescription) } }
            }
            // 云端不行时，只有本地模型已经下载好才用本地转写；没下载就报错（录像和操作照常保存）。
            // 本地模型约 0.6GB，只在用户自己选了本地转写时才下载，不在出错时悄悄下
            guard Transcriber.modelDownloaded else { return (empty, cloudError?.localizedDescription ?? "cloud") }
        }
        do {
            var keywords: [String] = []
            // 以前的版本录的光标停住不算（停住不是操作，停在哪的元素名不当词表）
            for ev in events where ev.kind != .hover { keywords += [ev.app, ev.window, ev.element, ev.selectedText].compactMap { $0 } }
            RecordingDiag.current?.set("transcriber", "local")
            return (try await Transcriber.transcribe(audioURL: videoURL, keywords: keywords, progress: progress), nil)
        } catch {
            // 本机模型的原始报错里带模型名：只记进诊断，给用户看通用的一句（这句会写进记录、首页能看到）
            RecordingDiag.current?.error("local_error", error.localizedDescription)
            return (empty, L.t("out.localFailedShort"))
        }
    }

    // MARK: - 截图

    /// 一个事件的截图结果（先写成临时文件，筛选完再按顺序编号）
    struct Shot {
        var crop: URL?
        var full: URL?
        var ocr: URL?
        var selectedText: String?
        var selectionFromOCR = false
    }

    /// N.jpg 为操作周围的局部（宽高各 1/3），N-full.jpg 为整屏，N.txt 为整屏 OCR。每次最多并行处理 4 张。
    static func captureFrames(dir: URL, asset: AVURLAsset, duration: Double, events: [InputEvent],
                              indices: [Int], W: Double, H: Double, live: LiveShots? = nil) async -> [Int: Shot] {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.07, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.07, preferredTimescale: 600)

        // 同时最多 4 张：一张做完就接着下一张（不按批等最慢的那张）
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

    /// 一个操作该截哪一刻的画面
    static func captureTime(_ ev: InputEvent) -> Double {
        switch ev.kind {
        case .drag: return (ev.endT ?? ev.t) + 0.15   // 松手后，能看到选中的高亮
        case .point: return ev.endT ?? ev.t           // 晃动停下时的画面
        default: return ev.t                          // 点击那一刻
        }
    }

    static func shot(_ i: Int, event ev: InputEvent, dir: URL, gen: AVAssetImageGenerator,
                     duration: Double, W: Double, H: Double, live: LiveShots?) async -> Shot? {
        // 录制时已经截好、OCR 过的就直接用（LiveShots）；没有的从录屏里取
        let img: CGImage
        var liveOCR: [OCRLine]?
        var W = W, H = H
        if ev.screen != nil {
            // 别的屏幕上的操作：视频里没有那块屏幕，用录制时单独截的那张（MultiScreen.swift）；没截到就没有截图（照样列出）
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

        let ocr = liveOCR ?? recognizeText(img)          // 在未标注的原图上 OCR（录制时做过就不再做）
        if !ocr.isEmpty {
            let url = dir.appendingPathComponent(".tmp-\(i).txt")
            try? ocr.map(\.text).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            s.ocr = url
        }
        let dragLines = ev.kind == .drag ? selectedLines(ocr, event: ev, W: W, H: H) : []
        // 以用户实际选中的原文（辅助功能读到的）为准，不拿截图识别去否定它（以前会因为识别范围拼错而丢掉正确的原文）。
        // 只有读不到，或者重读几次还是上一次的旧选区（Claude 等 Electron App 偶尔这样，见 InputTracker）时，才用截图识别近似
        if ev.selectionStale == true, dragLines.isEmpty {
            // 确认是旧选区、截图上又认不出字：宁可不写原文（截图里能看到选了什么），也不把上一次的内容当成这次的
            s.selectedText = nil
        } else if let ax = ev.selectedText, ev.selectionStale != true {
            // Chrome/Electron 给的段落之间没有换行，用截图版面补回来
            s.selectedText = ax.isEmpty ? nil : (ev.kind == .drag ? restoreLineBreaks(ax, lines: dragLines) : ax)
        } else if ev.kind == .drag {
            // 读不到原文，或者确认是旧选区：用截图识别近似被划选的文字
            let text = dragLines.map(\.text).joined(separator: "\n")
            s.selectedText = text.isEmpty ? nil : String(text.prefix(600))
            s.selectionFromOCR = s.selectedText != nil
        }
        return s
    }

    /// 删除会话目录里的 N.jpg / N-full.jpg / N.txt / 临时文件（重新处理时避免残留旧编号）
    static func removeNumberedFiles(in dir: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.range(of: #"^\d+(-full)?\.(jpg|txt)$"#, options: .regularExpression) != nil {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// 局部截图范围：以操作位置为中心、宽高各 1/3 屏（1920×1080 上为 640×360，约 300 token）；拖拽 / 晃动范围更大时扩大到覆盖整段，
    /// 四周再留出轨迹大小的 1/5（至少 60 像素）：圈住的东西旁边的标题、标签也要截进来（原来只留 50 像素，基本是贴着轨迹截的）。
    /// 晃动指示按这次指示的整段轨迹（pointPath：只去掉开头直线移过来的那段）算，不按截图里画的那段（laserPath 只画最后 2.5 秒、
    /// 去掉头尾直线、只留最后一圈）：产品：“轨迹的点有覆盖到的位置，截图都应该覆盖到，而且还要再往外扩一些”——箭头的杆、
    /// 勾的长笔、亮起之前就画了大半圈的大圈，以前可能被截在外面。认出是勾、叉、箭头的，整个形状都要截进来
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

    // MARK: - 标注

    static func annotate(_ img: CGImage, event ev: InputEvent, W: Double, H: Double) -> CGImage {
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return img }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        // CG 坐标原点在左下，事件坐标原点在左上
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * Double(w), y: Double(h) - y * Double(h)) }
        // 点击、拖拽、晃动指示用用户选的颜色（默认红色）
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
            // 和录制时看到的激光笔一样：一条越往后越亮的光迹，停下的位置是一个亮点
            let path = laserPath(ev, W: Double(w), H: Double(h))
            guard path.count >= 2 else { break }
            let laser = PointerOverlay.laser.cgColor
            // 和录制时同样的画法，越新越粗；视频像素比屏幕 point 略小，线宽放大一点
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
            ctx.setStrokeColor(red.copy(alpha: 0.55)!)   // 半透明，不遮挡被选中的文字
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

    /// 激光笔亮着时光标走过的那段：从亮起（ev.t）到截图的那一刻（endT）。轨迹从开始动的地方记起（亮起之前可能有一段移过来的路），
    /// 亮起那一刻的位置按前后两个点插出来。以前的版本录的（t 是开始动的时刻）就是整段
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
        // 亮起之后没有点了（亮起时手已经停下）：取亮起前最后一个点
        if out.isEmpty, let last = path.last(where: { $0[0] <= ev.t }) ?? path.last { out = [last] }
        return out
    }

    /// 这次指示的轨迹：亮起之前的也算（画圈常常要画大半圈激光笔才亮），只去掉开头直线移过来的那段
    /// （同 PointingTracker.finishGesture 的 lead：从头起一路基本直线、走了 120 以上的那段；激光笔亮着时走的照留），到截图那一刻为止。
    /// 亮起之后的部分（litPath）总是在里面：指示在亮起之前就被剪断了的，至少还有亮起前那段轨迹可画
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

    /// 晃动指示在截图里画的那一段。以前直接画最后 1.5 秒，重复转的圈、移开时拖出的直线都画进去，很乱。现在：
    /// 1. 取最后 2.5 秒；2. 去掉头尾基本笔直的一段（靠近目标、转完移开）；
    /// 3. 有闭合的圈：只留最后一圈（太小的圈——手抖打的结、末尾的小卷——不算，要占整段范围的四分之一以上；
    ///    转了好几圈才闭合的也不算，只要转一圈左右的）。来回晃、没有圈的保持原样。
    /// W、H：画面像素尺寸（路径是 0~1 的比例坐标，算距离和角度要换成像素）
    static func laserPath(_ ev: InputEvent, W: Double, H: Double) -> [[Double]] {
        // 认出是勾、叉、箭头的：整个形状照画（去掉“头尾的直线”会把箭杆、勾的长笔去掉）
        if ev.shape != nil, let path = ev.path, path.count >= 2 { return path }
        // 亮起之前直线移过来的那段不画（不是在指）；亮起之前已经在画的圈、在晃的那几下照画
        let path = pointPath(ev, W: W, H: H)
        guard let lastT = path.last?.first else { return [] }
        var pts = path.filter { $0[0] >= lastT - 2.5 }
        guard pts.count >= 6, W > 0, H > 0 else { return pts }
        func pt(_ p: [Double]) -> CGPoint { CGPoint(x: p[1] * W, y: p[2] * H) }

        // 头尾的直线段：从一端往里走，方向一直和最外面那一小段差不到 35° 的部分；够长（50 像素以上）才去掉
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

        // 最后一个够大的闭合圈：从后往前找和更早的线段相交的线段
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
        // 一个圈转了多少（带正负的转向角之和，单位：圈）。折返（来回晃的掉头）不算；太短的线段跳过（手抖）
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
                    // 只要转了一圈左右的：太小的（手抖、末尾的小卷）不算；往前找到更远的交叉点、把好几圈一起框进来的也不算
                    guard area(loop) >= 0.25 * whole else { continue }
                    let rev = revolutions(loop)
                    guard rev >= 0.7, rev <= 1.35 else { continue }
                    // 圈的起点、终点都放在交叉点上（时间取相邻点的）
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

    /// 诊断（.diag.json，只记数字和种类，不记字）：按下时的屏幕文字从哪读的、为什么没读、几个词、读了多久；开流时放了几个词、配置等了多久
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

    struct OCRLine { var text: String; var rect: CGRect }   // rect：像素坐标，左上原点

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
        // 阅读顺序：先按行（y），再按 x
        return lines.sorted { abs($0.rect.midY - $1.rect.midY) > 8 ? $0.rect.midY < $1.rect.midY : $0.rect.minX < $1.rect.minX }
    }

    /// 辅助功能读到的选中文字和拖过的那几行 OCR 文字是不是同一段：OCR 文字里的相邻两字（去掉空白和标点）
    /// 至少三成也出现在选中文字里。OCR 行会多带首末行没选到的部分、个别字认错，所以不要求全中
    /// 旧版本录的（没有 selectionStale 标记）：划选读到的原文和上一次划选一模一样，就当是 App 还给着的旧选区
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

    /// 拖拽划选：起点到终点之间（按阅读顺序）的 OCR 文字行，近似为被选中的部分
    static func selectedLines(_ lines: [OCRLine], event ev: InputEvent, W: Double, H: Double) -> [OCRLine] {
        guard let ex = ev.endX, let ey = ev.endY else { return [] }
        var a = CGPoint(x: ev.x * W, y: ev.y * H), b = CGPoint(x: ex * W, y: ey * H)
        if b.y < a.y || (abs(b.y - a.y) < 8 && b.x < a.x) { swap(&a, &b) }
        // 只算和拖动范围左右有重叠的行：同一高度上别的栏（侧边栏、旁边的终端）的文字不算。
        // 以前没管左右，松手时鼠标往下滑了一点（被当成两行），就把左右两栏同高度的字都拼了进来，
        // 和辅助功能读到的原文对不上，反而丢掉了正确的原文（用户遇到过）
        let xs = (ev.path ?? []).map { $0[1] * W } + [a.x, b.x]
        let left = (xs.min() ?? a.x) - 8, right = (xs.max() ?? b.x) + 8
        return lines.filter { l in
            let r = l.rect
            if r.maxX < left || r.minX > right { return false }            // 不在拖过的左右范围（别的栏）
            if r.maxY < a.y - 4 || r.minY > b.y + 4 { return false }      // 不在纵向范围
            let single = abs(b.y - a.y) < max(r.height, 12)                 // 单行选择
            if single { return r.maxX >= min(a.x, b.x) && r.minX <= max(a.x, b.x) }
            if r.contains(CGPoint(x: r.midX, y: a.y)) { return r.maxX >= a.x }  // 首行：起点右侧
            if r.contains(CGPoint(x: r.midX, y: b.y)) { return r.minX <= b.x }  // 末行：终点左侧
            return true
        }
    }

    /// 给没有换行的划选原文补回段落边界：
    /// 只看能在原文里找到的 OCR 行（排除同一高度上其他栏的文字），
    /// 某一行明显没写到这一栏的最右边（差 3 个字以上）就是段落末尾，在原文对应位置插入换行；列表符号 • ◦ 前也换行。
    static func restoreLineBreaks(_ text: String, lines: [OCRLine]) -> String {
        guard !text.contains("\n") else { return text }
        var chars = Array(text)
        // 每行用行尾几个字在原文里定位（OCR 可能认错个别字，找不到的行跳过）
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

    /// 在 chars[from...] 中找 needle，返回匹配结束位置（不含）
    private static func find(_ needle: [Character], in chars: [Character], from: Int) -> Int? {
        guard needle.count <= chars.count - from, from >= 0 else { return nil }
        for i in from...(chars.count - needle.count) where Array(chars[i..<(i + needle.count)]) == needle {
            return i + needle.count
        }
        return nil
    }
}
