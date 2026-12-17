import Foundation

/// Generates the session.md an agent reads: what the user said is the main thread, and above each passage are the mouse actions made while saying it
/// (first see what was selected or pointed at, then read what was said; 0.4.7 and earlier wrote them below).
/// The format is explained in ~/.sayhere/GUIDE.md (an agent only needs to read it once per conversation).
///
///     > Select "tccutil reset ScreenCapture" (00:03-00:04, Claude, screenshot: `/Users/x/.sayhere/x7w4/2.jpg`)
///
///     OK, let me try this and see if it works.
///
///     > Click (00:09, Claude, screenshot: `/Users/x/.sayhere/x7w4/1.jpg`)
///
/// Recordings from 0.7.1 and earlier have no "screenshot" label in the parentheses (`(00:09, Claude, `/…/1.jpg`)`), and even older ones have no backticks around the path: Clipboard.parse reads them all
enum SessionWriter {
    /// An action within this many seconds of a sentence's start or end counts as part of that sentence
    static let attachWindow = 1.0

    /// The parentheses after an action line: ` (00:07, Safari, screenshot: `/…/1.jpg`)`. The time comes first: an anchor that's the same in every language (Clipboard.parse and Contribute.actionKey
    /// recognize the line by "space + ( + time"), so parentheses and commas in app names and paths are still recognized; the path is preceded by "screenshot" (each language's word, act.shot), so people and AI
    /// can tell at a glance what it is (followed by a colon: full-width "：" in Chinese/Japanese, " : " in French, ": " elsewhere; "screenshot path" without one reads as one run, so they need separating); the path is in backticks: Claude and other apps show it as a clickable path, and its start and end are clear (paths may contain spaces).
    /// ASCII parentheses and commas: all 32 languages use the same form, so parsing only needs to recognize one (full-width ones look a bit nicer in Chinese, but parsing and the old format would need a second set)
    /// Actions on another screen (multi-screen recording) don't name the screen either: the screenshot is of that screen, which already says so.
    /// The screen name stays only in screen in events.jsonl. 0.7.2 wrote ` (00:07, Safari, screen “DELL U2720Q”, screenshot: `/…/1.jpg`)`: parsing still accepts it (the screen name is kept as an ordinary note)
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

    /// Compress multi-line text into a one-line quote: each paragraph break leaves just one separator —
    /// when the next line starts with a list marker (• ◦ - 1. etc.), just a space, since the marker itself marks a new item; other breaks use " ⏎ ".
    /// A ⏎ already in the text is treated as a line break, and consecutive blank lines are merged, to avoid "⏎  ⏎".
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
        // "1. " "2、" are list numbers; decimals like "1.5 倍" (1.5×) and "2.0 版本" (version 2.0) aren't
        line.range(of: #"^([•◦▪‣·*\-]\s|\d{1,3}[.)、．](?!\d))"#, options: .regularExpression) != nil
    }

    static func markdown(dir: URL, events: [InputEvent], keep: [Int], frames: [Int: KeyFrame],
                         transcript: TranscriptOutput, transcriptError: String?) -> String {
        let segs = transcript.segments

        // Speech only: when there are no screen actions to list, give just the transcribed text (no times, screenshots or video path), with paragraphs from speechParagraphs
        if keep.isEmpty, !segs.isEmpty, transcriptError == nil {
            let paragraphs = speechParagraphs(segs, punctuates: transcript.model.hasPrefix("cloud-") || transcript.polishModel != nil,
                                              pausePeriods: transcript.model == "cloud-" + Vendor.alias("soniox"),
                                              breaks: Set(transcript.paragraphBreaks ?? []))
            let text = applyTone(paragraphs.map(joinSentences), paragraphs: paragraphs,
                                 tone: transcript.tone.flatMap(Tone.init(rawValue:)), drop: dropFinalPeriod)
            return text.joined(separator: "\n\n") + "\n"
        }

        // Attach each action to the nearest sentence; actions far from all speech get their own line
        var attached: [Int: [Int]] = [:]
        var standalone: [Int] = []
        for i in keep {
            // Use the action's whole span [start, end]: e.g. selecting first, then saying "these…" right after releasing
            let a = events[i].t, b = max(a, events[i].endT ?? a)
            var best: (seg: Int, dist: Double)? = nil
            for (k, s) in segs.enumerated() {
                let d = b < s.start ? s.start - b : (a > s.end ? a - s.end : 0)
                if d <= attachWindow, best == nil || d < best!.dist { best = (k, d) }
            }
            if let b = best { attached[b.seg, default: []].append(i) } else { standalone.append(i) }
        }

        // The parentheses after an action: (this action's time, start–end for drags / wiggle pointing), the app name, "screenshot path" (no screen name for other screens either, see actionDetail)
        func detail(_ i: Int) -> String {
            let ev = events[i]
            var time = mmss(ev.t)
            if let e = ev.endT, e - ev.t >= 0.5, mmss(e) != time { time += "-" + mmss(e) }
            return actionDetail(time: time, app: ev.app, shot: frames[i]?.file.path)
        }

        // Merge consecutive sentences into a paragraph until a sentence carries actions (the paragraph's actions go above the whole paragraph).
        // Don't merge across an action on its own line, to keep chronological order.
        struct Para { var start: Double; var end: Double; var texts: [String]; var actions: [Int] }
        var paras: [Para] = []
        for (k, s) in segs.enumerated() {
            let acts = (attached[k] ?? []).sorted { events[$0].t < events[$1].t }
            // Speech right after an action (pause under 3 s) that carries no actions of its own is still about that action:
            // merge it into the previous paragraph (e.g. several sentences after selecting some text) instead of grouping it with the next action much later
            if acts.isEmpty, var last = paras.last, !last.actions.isEmpty, s.start - last.end <= 3,
               !standalone.contains(where: { events[$0].t > last.end && events[$0].t < s.start }) {
                last.texts.append(s.text); last.end = s.end
                paras[paras.count - 1] = last
                continue
            }
            // Merging into the previous paragraph without actions: not when the pause is over 3 s, or when this sentence's action happened during the pause (select, pause, then talk about it) —
            // that's a new point (e.g. "这个你直接打开 Chrome" (just open Chrome for this), said after a selection, was merged into the paragraph before it)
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

        // Speech has no times; each action is on its own line starting with "> ", with its time and screenshot in the parentheses after it.
        // Actions go above the paragraph they belong to (marks and screenshots above, speech below reads more smoothly).
        // Sorted by the earliest moment in the paragraph: actions may happen in the pause before speaking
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
        if let err = transcriptError { out.append(L.t("out.transcribeFailedRetry", err)) }   // say it can be re-transcribed later from Home
        out += blocks.map(\.text)
        if blocks.isEmpty { out.append(L.t("out.nothing")) }
        // With screenshots, don't write the video path: the video is in the same folder as the screenshots (the reading guide says so), which saves characters; only write it when there are no screenshots at all
        if frames.isEmpty {
            out.append(Storage.footer(video: "`" + Storage.videoURL(in: dir).path + "`"))
        } else {
            out.append(Storage.footer())
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// Speech-only paragraphs: break at pauses over 3 s. When the speech is long (over 3 paragraphs or 120 characters), break in a few more places to avoid one big block (per feedback):
    /// where the previous sentence is finished (ends with 。！？.!?), this paragraph already has 30+ characters, and the pause is over 2 s or this sentence starts with 其次 / 另外 / 第二 /
    /// 最后 / 对了 … (secondly / also / second / finally / oh right: moving on to another point). Not mid-sentence (the previous sentence ends with a comma or has no punctuation).
    /// Pausing to think mid-sentence (the previous sentence isn't finished; e.g. "…那么我们会在后续" paused 5.6 s before continuing with "通过…去补足这些。"): no break for pauses up to 10 s.
    /// "Unfinished" only counts when it can be trusted: the previous sentence ends with a comma, enumeration comma, semicolon or colon; or it has no sentence-ending punctuation while this transcript comes from a
    /// source that adds punctuation (punctuates: cloud recognition, or cleaned up) and does contain sentence-ending punctuation. Uncleaned on-device recognition often leaves whole passages unpunctuated with the odd question mark,
    /// and the same goes for scripts without periods (Thai): we can't tell whether it's finished, so break at 3 s as before (otherwise several sentences run together into one long string).
    /// Pause over 3 s and this sentence starts with 其次 / 另外 …: break even if the previous sentence is unfinished. A previous sentence whose last line is a list item ("2. 颜色不对") counts as finished
    ///
    /// pausePeriods (Soniox realtime): it almost always adds a period at a pause, even after a 1 s pause mid-sentence (我们会在后续。), so a period doesn't mean the speech is finished;
    /// its <end> marker, the period's confidence and the period's timing can't tell the two apart either (measured). So pauses alone don't break; only these do:
    /// a pause of 7 s or more (10 s or more, as before, when the previous sentence is clearly unfinished: ends with a comma, no sentence-ending punctuation) (50 real 3–20 s pauses on-device: of 19 at 3–5 s, 2 changed topic; of 15 at 5–7 s, about 6; of 10 at 7–10 s, 7;
    /// all 4 mid-sentence pauses were 3.5–6.5 s); a pause over 3 s with this sentence starting with 其次 / 另外 / 第二段是 …; the previous line is a list item or ends with a line break
    static let pausePeriodBreak: Double = 7

    /// breaks: the sentences (0-based indexes into segs) the backend suggested starting a new paragraph at, by meaning, during cleanup: unioned with the rules above,
    /// breaking even without a pause;
    /// not used when the previous sentence is clearly unfinished (ends with a comma, no sentence-ending punctuation). Only used for speech-only results (when the markdown has no actions to list)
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
                // Previous sentence clearly unfinished (ends with a comma, no sentence-ending punctuation): as with other sources, break only after 10 s or more
                let longPause = !prev.isEmpty && unfinished(prev) && !startsNewPoint(s.text) ? 10 : pausePeriodBreak
                // Paragraph breaks the backend suggested by meaning: not used when the previous sentence is clearly unfinished (ends with a comma, no sentence-ending punctuation), or the mid-sentence cut would come back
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

    /// Ends with 。！？.!? (Hindi । ॥, Arabic ؟ and Urdu ۔ count too), optionally followed by quotes, brackets or line breaks
    /// (ellipses like "..." "…" don't count: they mean the speech isn't over)
    static func endsSentence(_ s: String) -> Bool {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let l = t.last, "”’」』）)\"'".contains(l) { t.removeLast() }
        guard let last = t.last else { return false }
        if "。！？!?।॥؟۔".contains(last) { return true }
        return last == "." && !t.hasSuffix("..")
    }

    /// This sentence's opening signals moving on to another point: 其次 / 另外 / 第二 / 最后 / 对了 / Secondly / Finally …
    static func startsNewPoint(_ s: String) -> Bool {
        // Ordinals and "最后" (finally) only count when followed by "是" or a comma ("第二，" "第二点是" "最后，"); "第三方" (third-party), "第二天" (the next day), "最后发现" (eventually found) are ordinary words;
        // same for English: Secondly or "Second," "Finally,"; "Second time…" "Finally we found…" don't count
        s.trimmingCharacters(in: .whitespaces).range(of: #"^(首先|其次|另外(?![一二两三四五六七八九十几个的些半那这])|此外|再者|再一个|还有一个|再有就是|还有就是|另一个|另外一个|(第[二三四五六七八九十][点个条段]?|最后)(就是|是(?!不是|否)|[，,、：:])|接下来(?!的)|除此之外|对了|(First|Second|Third)ly\b|(First|Second|Third|Finally|Lastly)\s*,|Another thing\b|One more thing\b|In addition\b|Besides\b|By the way\b)"#,
                                                         options: .regularExpression) != nil
    }

    /// Join paragraphs into one line (for pasting into single-line input boxes: line breaks get swallowed, so English sentences would run together):
    /// CJK text after CJK text or punctuation is joined directly; otherwise a space is added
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

    /// Join sentences into one paragraph: "，" between Chinese, ", " between English, nothing added where there's already punctuation;
    /// list items (cleanup may write them as "1. …") start a new line. A leading "- " becomes "• " so it isn't confused with the action lines below
    /// When a speech-only result is just one short sentence, no period at the end (can be turned off in the "Auto Cleanup" menu)
    /// One short sentence: no sentence-ending punctuation (。！？.!?) inside once the trailing punctuation is removed, and at most 30 characters
    /// At most 30 characters, with no sentence-ending punctuation inside. An English . ! ? only ends a sentence when followed by a space or CJK text: the dots in "Next.js" "v0.4.6" "README.md" don't count,
    /// the one in "好的.我知道了" does
    static func isShortSentence(_ s: String) -> Bool {
        let body = Array(s.trimmingCharacters(in: .whitespacesAndNewlines).dropLast())
        guard body.count <= 30 else { return false }
        for (i, c) in body.enumerated() {
            if "。！？".contains(c) { return false }
            if ".!?".contains(c), i + 1 < body.count, body[i + 1].isWhitespace || body[i + 1].unicodeScalars.first.map(History.isCJK) == true { return false }
        }
        return true
    }

    /// Speech-only results: final periods and capitalization follow the tone (Tone) of the paste target's category:
    /// - Formal: periods are kept, never removed. Not added by the app either: the cleanup model adds periods to finished sentences (the backend's formal-tone line); a stop mid-sentence,
    ///   an ending that's a file name / version number (README, v2), scripts without periods like Thai: the app can't tell these apart, and adding one would be wrong;
    /// - Very casual: the period at the end of the last paragraph is always removed, and English sentences start lowercase (the backend's cleanup leaves very casual alone, see Tone);
    /// - The rest (Casual, Excited, Bullet points, and old recordings with no tone) as before: like a chat message, the final period is dropped only for one short sentence
    ///   (the drop switch, i.e. dropFinalPeriod). Question marks, exclamation marks and ellipses stay. With two or more sentences (already a period or question mark inside) or longer text,
    ///   the period stays (two sentences ended without a period)
    /// With "Your own rule" written, this still applies: the final period and lowercase English sentence starts follow the tone (the settings page says so). Handing these rules to the model to apply along with the rule
    /// was tried; the models almost never followed them (eval, 2026-11-24)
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

    /// Remove one final period ("。" "." "．"); ellipses like "..." "…" are left alone
    static func withoutFinalPeriod(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last, "。.．".contains(last), !t.hasSuffix(".."), !t.hasSuffix("。。") else { return t }
        return String(t.dropLast())
    }

    /// Join the transcript's pieces into one passage. Transcription cuts at pauses, so a sentence is often split into several pieces ("无论是" "Webnovel，就是网文，还是"):
    /// if the previous piece ends with punctuation, join as usual; no punctuation means it was cut mid-sentence (or cleanup deliberately removed the punctuation), so join directly —
    /// nothing between CJK characters, a space next to Latin script. It used to always add "，", bringing back commas cleanup had removed, so it read as nothing but commas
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
            // Cleanup put line breaks before or after sentences: join right at the line break, without extra spaces around it ("Hello.\n How are you?")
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

    /// The text description of an action, e.g. `Click button「Submit」`, `Select "…"`, `Pointing at link「Pricing」`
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
            // A check mark, cross or arrow drawn while the laser was lit (GestureShape, recognized very conservatively): written as "Check mark …"; an arrow's position is its tip
            if ev.kind == .point, let s = ev.shape.flatMap(GestureShape.init(rawValue:)) {
                return ev.element.map { L.t("act." + s.rawValue, $0) } ?? L.t("act." + s.rawValue + "Plain")
            }
            return ev.element.map { L.t("act.point", $0) } ?? L.t("act.pointPlain")
        case .scroll:   // recorded by older versions (no longer recorded or listed); kept so old recordings still read
            let dy = ev.scrollDY ?? 0, dx = ev.scrollDX ?? 0
            if abs(dy) >= abs(dx) { return L.t(dy < 0 ? "act.scrollDown" : "act.scrollUp") }
            return L.t(dx < 0 ? "act.scrollRight" : "act.scrollLeft")
        case .move:
            return ""
        }
    }
}
