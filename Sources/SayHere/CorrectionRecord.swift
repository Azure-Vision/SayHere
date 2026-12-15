import Foundation

/// 用户改了贴进去的那段话：改了什么、规则怎么判的，在这次跟踪结算时（发出去了、焦点离开、开始下一次录制、3 分钟到了、App 退出）
/// 记在录制文件夹的 .corrections.json 里。一直只在本机；打开了“帮助改进”才随录制上传（Contribute，名字是 corrections.json）。
/// 用来复查学词规则、做评测：哪些改动该学没学、哪些不该学学了。
/// - 只记贴进去的那几句话那一段：按词对齐（CorrectionRules.hunks）找回它们现在变成了什么。用户在这段话中间自己打的字分不出来，
///   会一起记进去（隐私说明里要写明）；输入框里这段话前后的字不记，每处改动只带前后几个词当上下文。
///   一处改动跨过了这段话的开头或结尾（从自己前面写的字一直选到贴进去的第一个词，打字盖掉）：只记落在这段话里的那部分，
///   盖掉的用户自己的字不记。
/// - 像密码、密钥、编号的词（CorrectionRules.looksLikeSecret）换成 [redacted]，不写进文件。
/// - 每段文字最多 4,000 字，改动最多 50 处。这段话没改过就不写（旧的也不留）。
/// 终端、密码框、读不到内容的输入框、两万字以上的内容本来就不跟踪，也就没有这个文件。
enum CorrectionRecord {
    static let fileName = ".corrections.json"
    static let uploadName = "corrections.json"
    static let maxChars = 4000
    static let maxChanges = 50
    static let context = 4   // 每处改动前后各带几个词

    /// 这次跟踪的来历：哪个录制文件夹、什么时候贴的、因为什么结算的
    struct Info {
        var dir: URL
        var pastedAt: Date
        /// cleared（清空了，多半是发出去了）/ unreadable（读不到了：焦点离开、窗口关了）/ next_recording / next_paste /
        /// timeout（3 分钟）/ turned_off（关掉了学词）/ quit（App 退出）
        var settledBy: String
    }

    /// 生成要写的内容；这段话没改过返回 nil。decide：一个词这次怎么判的（learned 规则确定 / learned_model 模型说学 / model_no 模型说不学 /
    /// pending 本机先记着 / asked / undone / in_dictionary / ignored）；
    /// terms：这次规则认出来、或者这次跟踪里加过 / 问过的词（拿它们在每处改动里找）
    static func make(baseline: String, final: String, speech: [String], info: Info, confirmed: Bool, settledAt: Date = Date(),
                     terms: [String], decide: (String) -> String) -> [String: Any]? {
        let a = CorrectionRules.tokens(baseline), b = CorrectionRules.tokens(final)
        guard let span = speechSpan(baseline: baseline, speech: speech) else { return nil }
        guard let aLo = a.firstIndex(where: { $0.range.lowerBound >= span.lowerBound }),
              let aLast = a.lastIndex(where: { $0.range.upperBound <= span.upperBound }), aLo <= aLast else { return nil }
        let aHi = aLast + 1
        guard let hs = CorrectionRules.hunks(a.map(\.text), b.map(\.text)) else { return nil }
        // 落在这段话里的改动（插进来的也算：在这段话中间插的）
        let inside = hs.filter { ra, _ in
            ra.isEmpty ? (ra.lowerBound > aLo && ra.lowerBound < aHi) : (ra.lowerBound < aHi && ra.upperBound > aLo)
        }
        guard !inside.isEmpty else { return nil }

        func text(_ toks: [CorrectionRules.Token], _ r: Range<Int>, in s: String) -> String {
            guard !r.isEmpty, r.lowerBound >= 0, r.upperBound <= toks.count else { return "" }
            return clip(redact(String(s[toks[r.lowerBound].range.lowerBound..<toks[r.upperBound - 1].range.upperBound])))
        }
        // 这段话的开头、结尾在改后的文字里是第几个词：之前的改动整体挪位置；正好盖住开头 / 结尾的改动，换上去的算在这段话里；
        // 正好插在开头前、结尾后的不算（多半是用户在这段话前后自己打的）
        func map(_ i: Int, end: Bool) -> Int {
            var shift = 0
            for (ra, rb) in hs {
                if ra.isEmpty {
                    // 插进来的：在这个位置之前的整体挪；正好插在开头的算在这段话前面（挪过去），正好插在结尾的算在后面（不挪）
                    if ra.lowerBound < i || (ra.lowerBound == i && !end) { shift += rb.count }
                    continue
                }
                if ra.upperBound <= i { shift += rb.count - ra.count; continue }
                if ra.lowerBound < i || (!end && ra.lowerBound == i) { return end ? rb.upperBound : rb.lowerBound }
            }
            return i + shift
        }
        let bLo = map(aLo, end: false), bHi = max(bLo, map(aHi, end: true))
        let wanted = terms.map { t in (t, CorrectionRules.tokens(t).map(\.text)) }.filter { !$0.1.isEmpty }
        var changes: [[String: Any]] = []
        // 一处改动只取落在这段话里的部分（跨过开头、结尾的，外面那截是用户自己的字）
        func clipped(_ r: Range<Int>, _ lo: Int, _ hi: Int) -> Range<Int> {
            r.isEmpty ? r : min(max(r.lowerBound, lo), hi)..<max(min(r.upperBound, hi), lo)
        }
        for (fullA, fullB) in inside.prefix(maxChanges) {
            let ra = clipped(fullA, aLo, aHi), rb = clipped(fullB, bLo, bHi)
            let after = b[rb].map(\.text)
            // 这处改动里有哪些词（按词对齐找；后面带连接符的也算：GLM-4）
            let found = wanted.filter { _, t in
                guard after.count >= t.count else { return false }
                return (0...(after.count - t.count)).contains { i in
                    (0..<t.count).allSatisfy { k in after[i + k] == t[k] || (k == t.count - 1 && after[i + k].hasPrefix(t[k] + "-")) }
                }
            }.map(\.0)
            var change: [String: Any] = [
                "before": text(a, ra, in: baseline), "after": text(b, rb, in: final),
                "context_before": text(a, max(aLo, ra.lowerBound - context)..<ra.lowerBound, in: baseline),
                "context_after": text(a, ra.upperBound..<min(aHi, ra.upperBound + context), in: baseline),
                "decision": found.isEmpty ? "ignored" : decide(found[0]),
            ]
            if !found.isEmpty {
                change["terms"] = found.map(redact)
                if found.count > 1 { change["decisions"] = found.map(decide) }
            }
            changes.append(change)
        }
        let iso = ISO8601DateFormatter()
        return [
            "version": 1,
            "pasted_at": iso.string(from: info.pastedAt), "settled_at": iso.string(from: settledAt),
            "settled_by": info.settledBy,
            // false：结算时没法确定最后一版是改完了的（打到一半就切走了），after 可能是半截
            "confirmed": confirmed,
            "before": text(a, aLo..<aHi, in: baseline),
            "after": bHi > bLo ? text(b, bLo..<bHi, in: final) : "",
            "changes": changes,
        ]
    }

    /// 写进录制文件夹；这段话没改过（obj 是 nil）就把旧的删掉
    static func write(_ obj: [String: Any]?, to dir: URL) {
        let url = dir.appendingPathComponent(fileName)
        guard let obj, let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? data.write(to: url)
    }

    /// 贴进去的那几句话在 baseline 里的范围（同 CorrectionRules.dictatedSpan）
    static func speechSpan(baseline: String, speech: [String]) -> Range<String.Index>? {
        CorrectionRules.dictatedSpan(baseline: baseline, speech: speech)
    }

    /// 像密码、密钥、编号的词换成 [redacted]
    static func redact(_ s: String) -> String {
        let toks = CorrectionRules.tokens(s).filter { $0.kind == .word && CorrectionRules.looksLikeSecret($0.text) }
        guard !toks.isEmpty else { return s }
        var out = s
        for t in toks.reversed() { out.replaceSubrange(t.range, with: "[redacted]") }
        return out
    }

    private static func clip(_ s: String) -> String { s.count > maxChars ? String(s.prefix(maxChars)) + "…" : s }
}
