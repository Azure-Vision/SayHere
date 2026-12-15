import Foundation

/// 生成给 Agent 读的 session.md：以用户说的话为主线，每段话上面写着说这段话时做的鼠标操作
/// （先看到划的、指的是什么，再读说的话；0.4.7 及以前写在下面）。
/// 格式说明见 ~/.sayhere/GUIDE.md（Agent 每个对话只需读一次）。
///
///     > 划选 "tccutil reset ScreenCapture" (00:03-00:04, Claude, 截图：`/Users/x/.sayhere/x7w4/2.jpg`)
///
///     OK 让我试一下这个东西能不能用。
///
///     > 点击 (00:09, Claude, 截图：`/Users/x/.sayhere/x7w4/1.jpg`)
///
/// 0.7.1 及以前的录制括号里没有“截图”两个字（`(00:09, Claude, `/…/1.jpg`)`），更早的路径不带反引号：Clipboard.parse 都认得
enum SessionWriter {
    /// 操作离某句话的起止时间不超过这么多秒，就算作这句话的一部分
    static let attachWindow = 1.0

    /// 操作行后面的括号：` (00:07, Safari, 截图：`/…/1.jpg`)`。时间打头：各种语言都一样的锚点（Clipboard.parse、Contribute.actionKey
    /// 按“空格 + ( + 时间”认这一行），App 名、路径里有括号、逗号也认得出；路径前写上“截图”（各语言的说法，act.shot），人和 AI 一看就知道
    /// 这是什么（后面跟冒号：中日文全角“：”，法语“ : ”，其余“: ”——“截图 路径”读起来连在一起，要隔开）；路径加反引号：Claude 等 App 把它显示成可点开的路径，也看得出路径的起止（路径里可能有空格）。
    /// 半角括号、逗号：32 种语言用同一种写法，解析只要认一种（全角的在中文里好看一点，但解析和旧格式都要多认一套）
    /// 做在别的屏幕上（多屏幕录制）的也不写屏幕名：截图就是那块屏幕的，已经说明了。
    /// 屏幕名只留在 events.jsonl 的 screen 里。0.7.2 写过 ` (00:07, Safari, 屏幕「DELL U2720Q」, 截图：`/…/1.jpg`)`：解析照样认（屏幕名当普通说明留着）
    static func actionDetail(time: String, app: String?, shot: String?) -> String {
        var parts = [time]
        if let app { parts.append(app) }
        if let shot { parts.append(L.t("act.shot", "`" + shot + "`")) }
        return " (" + parts.joined(separator: ", ") + ")"
    }

    static func mmss(_ t: Double) -> String {
        let s = max(0, Int(t.rounded()))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 把多行文字压成一行引用：每处分段只留一个分隔——
    /// 下一行以列表符号（• ◦ - 1. 等）开头时只用空格，符号本身就表示新的一项；其余分段用 “ ⏎ ”。
    /// 原文里自带的 ⏎ 当作换行处理，连续空行合并，避免出现 “⏎  ⏎”。
    static func quote(_ s: String) -> String {
        let lines = s.replacingOccurrences(of: "⏎", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var one = ""
        for line in lines {
            if !one.isEmpty { one += startsWithListMarker(line) ? " " : " ⏎ " }
            one += line
        }
        return "\"" + (one.count > 200 ? String(one.prefix(200)) + "……" : one) + "\""
    }

    static func startsWithListMarker(_ line: String) -> Bool {
        // “1. ”“2、”是列表序号；“1.5 倍”“2.0 版本”这类小数不是
        line.range(of: #"^([•◦▪‣·*\-]\s|\d{1,3}[.)、．](?!\d))"#, options: .regularExpression) != nil
    }

    static func markdown(dir: URL, events: [InputEvent], keep: [Int], frames: [Int: KeyFrame],
                         transcript: TranscriptOutput, transcriptError: String?) -> String {
        let segs = transcript.segments

        // 纯语音：没有任何需要列出的屏幕操作时，只给转写出的文字（不带时间、截图、录屏路径），分段见 speechParagraphs
        if keep.isEmpty, !segs.isEmpty, transcriptError == nil {
            let paragraphs = speechParagraphs(segs, punctuates: transcript.model.hasPrefix("cloud-") || transcript.polishModel != nil,
                                              pausePeriods: transcript.model == "cloud-" + Vendor.alias("soniox"),
                                              breaks: Set(transcript.paragraphBreaks ?? []))
            let text = applyTone(paragraphs.map(joinSentences), paragraphs: paragraphs,
                                 tone: transcript.tone.flatMap(Tone.init(rawValue:)), drop: dropFinalPeriod)
            return text.joined(separator: "\n\n") + "\n"
        }

        // 每个操作挂到最近的一句话上；离所有话都远的单独成行
        var attached: [Int: [Int]] = [:]
        var standalone: [Int] = []
        for i in keep {
            // 用操作的整个时段 [开始, 结束] 来算：比如先划选、松手后马上开口说“这些…”
            let a = events[i].t, b = max(a, events[i].endT ?? a)
            var best: (seg: Int, dist: Double)? = nil
            for (k, s) in segs.enumerated() {
                let d = b < s.start ? s.start - b : (a > s.end ? a - s.end : 0)
                if d <= attachWindow, best == nil || d < best!.dist { best = (k, d) }
            }
            if let b = best { attached[b.seg, default: []].append(i) } else { standalone.append(i) }
        }

        // 操作后面的括号：（这个操作的时间，拖拽 / 晃动指示是起止时间）、应用名、“截图 路径”（别的屏幕上的也不写屏幕名，见 actionDetail）
        func detail(_ i: Int) -> String {
            let ev = events[i]
            var time = mmss(ev.t)
            if let e = ev.endT, e - ev.t >= 0.5, mmss(e) != time { time += "-" + mmss(e) }
            return actionDetail(time: time, app: ev.app, shot: frames[i]?.file.path)
        }

        // 连续的几句话合并成一段，直到某句话带着操作（这段话的操作写在整段上面）。
        // 中间夹着单独成行的操作时不合并，保证时间顺序。
        struct Para { var start: Double; var end: Double; var texts: [String]; var actions: [Int] }
        var paras: [Para] = []
        for (k, s) in segs.enumerated() {
            let acts = (attached[k] ?? []).sorted { events[$0].t < events[$1].t }
            // 操作之后紧接着（停顿不到 3 秒）说的、自己不带操作的话，是在接着说刚才那个操作：
            // 并进前一段（比如划选一段文字后连说几句），不要和后面隔了很久的下一个操作凑成一段
            if acts.isEmpty, var last = paras.last, !last.actions.isEmpty, s.start - last.end <= 3,
               !standalone.contains(where: { events[$0].t > last.end && events[$0].t < s.start }) {
                last.texts.append(s.text); last.end = s.end
                paras[paras.count - 1] = last
                continue
            }
            // 并进前面那段不带操作的话：停顿超过 3 秒、或者这句话带的操作就做在停顿里（先划选、停一下再开口说它）时不并——
            // 那是在说新的东西（和划选后说的“这个你直接打开 Chrome”被并成了一段）
            let opensNew = s.start - (paras.last?.end ?? s.start) > 3
                || acts.contains { (events[$0].endT ?? events[$0].t) <= s.start && events[$0].t >= (paras.last?.end ?? 0) }
            if var last = paras.last, last.actions.isEmpty, !opensNew,
               !standalone.contains(where: { events[$0].t > last.end && events[$0].t < s.start }) {
                last.texts.append(s.text); last.end = s.end; last.actions = acts
                paras[paras.count - 1] = last
            } else {
                paras.append(Para(start: s.start, end: s.end, texts: [s.text], actions: acts))
            }
        }

        // 说的话不带时间；每个操作单独一行、以 “> ” 开头，时间和截图放在操作后面的括号里。
        // 操作写在它所属的那段话上面（划线、截图在上，说的话在下，读起来更顺）。
        // 排序按这段里最早的时刻：操作可能做在开口之前的停顿里
        var blocks: [(t: Double, text: String)] = []
        for p in paras {
            let acts = p.actions.map { "> " + describe(events[$0], frame: frames[$0]) + detail($0) }
            let t = p.actions.map { events[$0].t }.min().map { min($0, p.start) } ?? p.start
            blocks.append((t, (acts + [joinSentences(p.texts)]).joined(separator: "\n\n")))
        }
        for i in standalone {
            blocks.append((events[i].t, "> " + describe(events[i], frame: frames[i]) + detail(i)))
        }
        blocks.sort { $0.t < $1.t }

        var out: [String] = []
        if let err = transcriptError { out.append(L.t("out.transcribeFailedRetry", err)) }   // 写明可以稍后在首页重新转写
        out += blocks.map(\.text)
        if blocks.isEmpty { out.append(L.t("out.nothing")) }
        // 有截图时不写录屏路径：录屏就在截图同一个文件夹（读法说明里写了），省得多占字；一张截图都没有时才写
        if frames.isEmpty {
            out.append(Storage.footer(video: "`" + Storage.videoURL(in: dir).path + "`"))
        } else {
            out.append(Storage.footer())
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// 纯语音分段：停顿超过 3 秒处分段。说得比较长（超过 3 段或 120 个字）时再多分几处，免得一大段（用户反馈）：
    /// 上一句已经说完（句末是 。！？.!?），这一段已经有 30 个字以上，而且停顿超过 2 秒、或者这句以 其次 / 另外 / 第二 /
    /// 最后 / 对了 … 开头（换了一件事说）。句子中间（上一句末尾是逗号或没有标点）不分。
    /// 话说到一半停下来想（上一句没说完，比如“…那么我们会在后续”停了 5.6 秒才接“通过…去补足这些。”）：停顿不超过 10 秒也不分。
    /// “没说完”要信得过才算：上一句以逗号、顿号、分号、冒号结尾；或者没有句末标点、而这段转写是会加标点的来源出的
    /// （punctuates：云端识别，或者整理过）并且里面确实有句末标点。本机识别不整理时常常整段不加标点、偶尔冒出一个问号，
    /// 不用句号的文字（泰文）也一样，分不清说没说完：照旧 3 秒就分（否则几句话会连成一长串）。
    /// 停顿超过 3 秒、这句又以 其次 / 另外 … 开头：上一句没说完也分。上一句最后一行是列表项（“2. 颜色不对”）算说完了
    ///
    /// pausePeriods（Soniox 实时识别）：它在停顿处几乎总会加句号，说到一半停 1 秒就加（我们会在后续。），句号说明不了话说完了；
    /// 它的 <end> 标记、句号置信度、句号的时间也分不开这两种（实测）。所以光凭停顿不分段，只在这些地方分：
    /// 停了 7 秒以上（上一句明显没说完——逗号结尾、没有句末标点——的照旧要 10 秒以上）（本机 50 处 3–20 秒的真实停顿：3–5 秒 19 处里换话题的 2 处，5–7 秒 15 处里约 6 处，7–10 秒 10 处里 7 处，
    /// 说到一半停下来的 4 处都在 3.5–6.5 秒）；停顿超过 3 秒、这句以 其次 / 另外 / 第二段是 … 开头；上一行是列表项或者以换行结尾
    static let pausePeriodBreak: Double = 7

    /// breaks：整理时后台按意思建议另起一段的句子（segs 里 0 开始的序号）：和上面的规则取并集，没停顿也分
    /// 上一句明显没说完（逗号结尾、没有句末标点）的不用。只用在纯语音的结果上（markdown 里没有要列出的操作时）
    static func speechParagraphs(_ segs: [SpeechSegment], punctuates: Bool = false, pausePeriods: Bool = false,
                                 breaks: Set<Int> = []) -> [[String]] {
        let long = segs.count > 3 || segs.reduce(0) { $0 + $1.text.count } > 120
        let punctuated = punctuates && segs.contains { endsSentence($0.text) }
        func unfinished(_ t: String) -> Bool {
            let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let last = t.last, !endsSentence(t) else { return false }
            if startsWithListMarker(t.components(separatedBy: .newlines).last ?? t) { return false }
            return "，,、；;：:".contains(last) || punctuated
        }
        var paragraphs: [[String]] = []
        var lastEnd = -Double.infinity
        if pausePeriods {
            for (i, s) in segs.enumerated() {
                let pause = s.start - lastEnd
                let current = paragraphs.last ?? []
                let prev = current.last ?? ""
                let lastLine = prev.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).last ?? prev
                let explicit = startsNewPoint(s.text) || startsWithListMarker(lastLine) || prev.hasSuffix("\n")
                // 上一句明显没说完（逗号结尾、没有句末标点）：和别的来源一样，停 10 秒以上才分
                let longPause = !prev.isEmpty && unfinished(prev) && !startsNewPoint(s.text) ? 10 : pausePeriodBreak
                // 后台按意思建议的分段：上一句明显没说完（逗号结尾、没有句末标点）时不用——不然说到一半的那一刀又回来了
                let meaningBreak = breaks.contains(i) && !prev.isEmpty && !unfinished(prev)
                let breakHere = paragraphs.isEmpty || meaningBreak || pause > longPause || (pause > 3 && explicit)
                    || (long && endsSentence(prev) && current.reduce(0) { $0 + $1.count } >= 30 && startsNewPoint(s.text))
                if breakHere { paragraphs.append([]) }
                paragraphs[paragraphs.count - 1].append(s.text)
                lastEnd = s.end
            }
            return paragraphs
        }
        for (i, s) in segs.enumerated() {
            let pause = s.start - lastEnd
            let current = paragraphs.last ?? []
            let midSentence = current.last.map(unfinished) == true && !startsNewPoint(s.text)
            let meaningBreak = breaks.contains(i) && current.last.map(unfinished) == false
            let breakHere = paragraphs.isEmpty || meaningBreak || pause > (midSentence ? 10 : 3)
                || (long && current.last.map(endsSentence) == true && current.reduce(0) { $0 + $1.count } >= 30
                    && (pause >= 2 || startsNewPoint(s.text)))
            if breakHere { paragraphs.append([]) }
            paragraphs[paragraphs.count - 1].append(s.text)
            lastEnd = s.end
        }
        return paragraphs
    }

    /// 句末是 。！？.!?（印地语的 । ॥、阿拉伯语的 ؟、乌尔都语的 ۔ 也算），后面可以跟着引号、括号、换行
    /// （“...”“…”这类省略号不算，说明话还没完）
    static func endsSentence(_ s: String) -> Bool {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let l = t.last, "”’」』）)\"'".contains(l) { t.removeLast() }
        guard let last = t.last else { return false }
        if "。！？!?।॥؟۔".contains(last) { return true }
        return last == "." && !t.hasSuffix("..")
    }

    /// 这句开头表示换了一件事说：其次 / 另外 / 第二 / 最后 / 对了 / Secondly / Finally …
    static func startsNewPoint(_ s: String) -> Bool {
        // 序数词和“最后”后面要跟着“是”或逗号才算（“第二，”“第二点是”“最后，”），“第三方”“第二天”“最后发现”是平常的词；
        // 英文同理：Secondly 或 “Second,” “Finally,”，“Second time…”“Finally we found…”不算
        s.trimmingCharacters(in: .whitespaces).range(of: #"^(首先|其次|另外(?![一二两三四五六七八九十几个的些半那这])|此外|再者|再一个|还有一个|再有就是|还有就是|另一个|另外一个|(第[二三四五六七八九十][点个条段]?|最后)(就是|是(?!不是|否)|[，,、：:])|接下来(?!的)|除此之外|对了|(First|Second|Third)ly\b|(First|Second|Third|Finally|Lastly)\s*,|Another thing\b|One more thing\b|In addition\b|Besides\b|By the way\b)"#,
                                                         options: .regularExpression) != nil
    }

    /// 几段话接成一行（贴进单行输入框时用：换行会被吞掉，英文句子就粘在一起）：
    /// 中日韩文字、标点后面接中日韩文字时直接接，别的加一个空格
    static func oneLine(_ s: String) -> String {
        func cjk(_ c: Character?) -> Bool { c?.unicodeScalars.first.map(History.isCJK) == true }
        var out = ""
        for line in s.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if !out.isEmpty, !(cjk(out.last) && cjk(t.first)) { out += " " }
            out += t
        }
        return out
    }

    /// 把几句话接成一段：中文之间补“，”，英文之间补“, ”，原本有标点的不再加；
    /// 列表项（整理文字时可能写成 “1. …”）另起一行。行首的 “- ” 换成 “• ”，免得和下面的操作行混淆
    /// 纯语音的结果只有一小段时，末尾不加句号（菜单“自动整理”里可以关掉）
    /// 一小句话：去掉结尾标点后中间没有句末标点（。！？.!?），而且不超过 30 个字
    /// 不超过 30 个字、中间没有句末标点。英文的 . ! ? 后面跟着空格或中日韩文字才算句末：“Next.js”“v0.4.6”“README.md”里的点不算，
    /// “好的.我知道了”里的点算
    static func isShortSentence(_ s: String) -> Bool {
        let body = Array(s.trimmingCharacters(in: .whitespacesAndNewlines).dropLast())
        guard body.count <= 30 else { return false }
        for (i, c) in body.enumerated() {
            if "。！？".contains(c) { return false }
            if ".!?".contains(c), i + 1 < body.count, body[i + 1].isWhitespace || body[i + 1].unicodeScalars.first.map(History.isCJK) == true { return false }
        }
        return true
    }

    /// 纯语音结果按粘贴目标那一类的语气（Tone）处理句末句号和大小写：
    /// - 正式：句号保留，不去掉。也不自己补：句子说完了的句号由整理的模型加（后台的正式那句），停在半句的、
    ///   结尾是文件名 / 版本号的（README、v2）、泰文这类不用句号的，App 这边分不清，补了反而错；
    /// - 很随意：最后一段结尾的句号总是去掉，英文句首小写（整理时后台不管很随意，见 Tone）；
    /// - 其余（随意、热情、分条，以及没记语气的旧录制）照旧：像聊天消息一样，只有一小句话时最后一个句号不要
    ///   （开关 drop，即 dropFinalPeriod）。问号、感叹号、省略号留着。两句以上（中间已经有句号、问号）或者比较长的，
    ///   句号照留（说了两句结尾却没有句号）
    /// 写了“我的要求”也照样做：结尾句号、英文句首小写按语气（设置页的说明写明了）。试过把这些规则写给模型、由模型和要求一起处理，
    /// 模型几乎都不照做（评测，2026-11-24）
    static func applyTone(_ text: [String], paragraphs: [[String]], tone: Tone?, drop: Bool) -> [String] {
        var text = text
        guard let last = text.indices.last else { return text }
        switch tone {
        case .formal?: break
        case .veryCasual?:
            text = text.map(Tone.lowercaseStarts)
            text[last] = withoutFinalPeriod(text[last])
        default:
            if drop, text.count == 1, paragraphs.first?.count == 1, isShortSentence(text[0]) { text[0] = withoutFinalPeriod(text[0]) }
        }
        return text
    }

    static var dropFinalPeriod: Bool {
        get { UserDefaults.standard.object(forKey: "dropFinalPeriod") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "dropFinalPeriod") }
    }

    /// 去掉末尾的一个句号（“。”“.”“．”）；“...”“…”这类省略号不动
    static func withoutFinalPeriod(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last, "。.．".contains(last), !t.hasSuffix(".."), !t.hasSuffix("。。") else { return t }
        return String(t.dropLast())
    }

    /// 把转写的一段段拼成一段话。转写在停顿处切段，一句话常被切成几段（“无论是”“Webnovel，就是网文，还是”）：
    /// 上一段末尾有标点就照常接上；没有标点说明是在句子中间断开的（或者整理时有意去掉了标点），直接接上——
    /// 中日韩文字之间什么都不加，和拉丁文字相邻时加一个空格。以前一律补“，”，整理删掉的逗号又被补回来，读着全是逗号
    static func joinSentences(_ parts: [String]) -> String {
        let parts = parts.map { p in
            p.components(separatedBy: "\n").map { $0.hasPrefix("- ") ? "• " + $0.dropFirst(2) : $0 }.joined(separator: "\n")
        }
        func isCJK(_ c: Unicode.Scalar) -> Bool {
            (0x3000...0x9FFF).contains(c.value) || (0xFF00...0xFFEF).contains(c.value)
        }
        let punct = CharacterSet(charactersIn: "。，！？；：、…,.!?;:")
        var out = ""
        for raw in parts {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard let first = t.unicodeScalars.first else { continue }
            guard let last = out.unicodeScalars.last else { out = t; continue }
            if startsWithListMarker(t) { out += "\n" + t; continue }
            // 整理时模型在句子前后加了换行：贴着换行接上，不在换行前后多出空格（“Hello.\n How are you?”）
            if CharacterSet.newlines.contains(last) || CharacterSet.newlines.contains(first) {
                while out.hasSuffix(" ") { out.removeLast() }
                out += t
                continue
            }
            if punct.contains(last) { out += isCJK(last) ? t : " " + t }
            else if isCJK(last) && isCJK(first) { out += t }
            else { out += " " + t }
        }
        return out
    }

    /// 一个操作的文字描述，如 `点击 按钮「提交」`、`划选 "…"`、`指向 链接「Pricing」`
    static func describe(_ ev: InputEvent, frame: KeyFrame?) -> String {
        switch ev.kind {
        case .click:
            let count = ev.clickCount ?? 1
            let verb: String
            switch ev.button ?? "left" {
            case "right": verb = L.t("act.rightClick")
            case "middle": verb = L.t("act.middleClick")
            default: verb = L.t(count >= 3 ? "act.tripleClick" : (count == 2 ? "act.doubleClick" : "act.click"))
            }
            if count >= 2, let sel = frame?.selectedText { return L.t("act.clickSelect", verb, quote(sel)) }
            if let el = ev.element { return "\(verb) \(el)" }
            return verb
        case .drag:
            if let f = frame, let sel = f.selectedText {
                return L.t(f.selectionFromOCR ? "act.selectOCR" : "act.select", quote(sel))
            }
            return L.t("act.drag")
        case .hover, .point:
            // 激光笔亮着时画的是勾、叉、箭头（GestureShape，认得很保守）：写成“画了个勾 …”；箭头的位置是箭尖
            if ev.kind == .point, let s = ev.shape.flatMap(GestureShape.init(rawValue:)) {
                return ev.element.map { L.t("act." + s.rawValue, $0) } ?? L.t("act." + s.rawValue + "Plain")
            }
            return ev.element.map { L.t("act.point", $0) } ?? L.t("act.pointPlain")
        case .scroll:   // 以前的版本录的（现在不录、不列），留着读得懂旧的
            let dy = ev.scrollDY ?? 0, dx = ev.scrollDX ?? 0
            if abs(dy) >= abs(dx) { return L.t(dy < 0 ? "act.scrollDown" : "act.scrollUp") }
            return L.t(dx < 0 ? "act.scrollRight" : "act.scrollLeft")
        case .move:
            return ""
        }
    }
}
