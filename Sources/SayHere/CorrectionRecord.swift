import Foundation

/// The user edited the text that was pasted in: what changed and how the rules judged it, recorded when this tracking settles (sent, focus left, next recording
/// started, 3 minutes up, app quit) in the recording folder's .corrections.json. Always stays on this Mac;
/// uploaded with the recording only when "Help improve Say Here"
/// is on (Contribute, named corrections.json). Used to review the word-learning rules and for evaluation:
/// which edits should have been learned and weren't, which were learned and shouldn't have been.
/// - Only the stretch with the pasted sentences is recorded: word alignment (CorrectionRules.hunks) finds what they've become now. Text the user
///   typed in the middle of it can't be told apart
///   and is recorded too (the privacy notice must say so); text before and after it in the field isn't recorded,
///   each edit carries only a few words on each side as context.
///   An edit that crosses the start or end of the stretch (selecting from the user's own earlier text through the first pasted word and typing over
///   it): only the part inside the stretch is recorded,
///   not the user's own text that was overwritten.
/// - Words that look like passwords, keys or IDs (CorrectionRules.looksLikeSecret) become [redacted] and aren't written to the file.
/// - Each text at most 4,000 characters, at most 50 edits. Nothing is written if the stretch wasn't edited (and no old file is kept).
/// Terminals, password fields, fields whose content can't be read, and content over 20,000 characters aren't tracked in the first place,
/// so they have no such file.
enum CorrectionRecord {
    static let fileName = ".corrections.json"
    static let uploadName = "corrections.json"
    static let maxChars = 4000
    static let maxChanges = 50
    static let context = 4   // words of context on each side of an edit

    /// Where this tracking came from: which recording folder, when it was pasted, what settled it
    struct Info {
        var dir: URL
        var pastedAt: Date
        /// cleared (emptied, most likely sent) / unreadable (can't be read anymore: focus left, window closed) / next_recording / next_paste /
        /// timeout (3 minutes) / turned_off (word learning turned off) / quit (app quit)
        var settledBy: String
    }

    /// Builds the content to write; returns nil if the stretch wasn't edited. decide: how a word was judged this time (learned:
    /// rules certain / learned_model: model says learn / model_no: model says don't /
    /// pending: kept on this Mac for now / asked / undone / in_dictionary / ignored);
    /// terms: words the rules recognized this time, or added / asked about during this tracking (looked for in each edit)
    static func make(baseline: String, final: String, speech: [String], info: Info, confirmed: Bool, settledAt: Date = Date(),
                     terms: [String], decide: (String) -> String) -> [String: Any]? {
        let a = CorrectionRules.tokens(baseline), b = CorrectionRules.tokens(final)
        guard let span = speechSpan(baseline: baseline, speech: speech) else { return nil }
        guard let aLo = a.firstIndex(where: { $0.range.lowerBound >= span.lowerBound }),
              let aLast = a.lastIndex(where: { $0.range.upperBound <= span.upperBound }), aLo <= aLast else { return nil }
        let aHi = aLast + 1
        guard let hs = CorrectionRules.hunks(a.map(\.text), b.map(\.text)) else { return nil }
        // Edits inside the stretch (insertions count too: inserted in the middle of it)
        let inside = hs.filter { ra, _ in
            ra.isEmpty ? (ra.lowerBound > aLo && ra.lowerBound < aHi) : (ra.lowerBound < aHi && ra.upperBound > aLo)
        }
        guard !inside.isEmpty else { return nil }

        func text(_ toks: [CorrectionRules.Token], _ r: Range<Int>, in s: String) -> String {
            guard !r.isEmpty, r.lowerBound >= 0, r.upperBound <= toks.count else { return "" }
            return clip(redact(String(s[toks[r.lowerBound].range.lowerBound..<toks[r.upperBound - 1].range.upperBound])))
        }
        // Which word the stretch starts and ends at in the edited text: earlier edits shift everything;
        // an edit covering exactly the start / end puts its replacement inside the stretch;
        // insertions exactly before the start or after the end don't count (most likely the user's own typing around it)
        func map(_ i: Int, end: Bool) -> Int {
            var shift = 0
            for (ra, rb) in hs {
                if ra.isEmpty {
                    // Insertions: those before this position shift everything; one exactly at the start counts as before the stretch (shift),
                    // one exactly at the end as after it (no shift)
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
        // Take only the part of an edit inside the stretch (for one crossing the start or end, the part outside is the user's own text)
        func clipped(_ r: Range<Int>, _ lo: Int, _ hi: Int) -> Range<Int> {
            r.isEmpty ? r : min(max(r.lowerBound, lo), hi)..<max(min(r.upperBound, hi), lo)
        }
        for (fullA, fullB) in inside.prefix(maxChanges) {
            let ra = clipped(fullA, aLo, aHi), rb = clipped(fullB, bLo, bHi)
            let after = b[rb].map(\.text)
            // Which words are in this edit (found by word alignment; one followed by a hyphenated part counts too: GLM-4)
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
            // false: at settle time it couldn't be confirmed that the last version was finished (switched away mid-typing), so after may be partial
            "confirmed": confirmed,
            "before": text(a, aLo..<aHi, in: baseline),
            "after": bHi > bLo ? text(b, bLo..<bHi, in: final) : "",
            "changes": changes,
        ]
    }

    /// Write into the recording folder; if the stretch wasn't edited (obj is nil), delete the old one
    static func write(_ obj: [String: Any]?, to dir: URL) {
        let url = dir.appendingPathComponent(fileName)
        guard let obj, let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? data.write(to: url)
    }

    /// Range of the pasted sentences within baseline (same as CorrectionRules.dictatedSpan)
    static func speechSpan(baseline: String, speech: [String]) -> Range<String.Index>? {
        CorrectionRules.dictatedSpan(baseline: baseline, speech: speech)
    }

    /// Replace words that look like passwords, keys or IDs with [redacted]
    static func redact(_ s: String) -> String {
        let toks = CorrectionRules.tokens(s).filter { $0.kind == .word && CorrectionRules.looksLikeSecret($0.text) }
        guard !toks.isEmpty else { return s }
        var out = s
        for t in toks.reversed() { out.replaceSubrange(t.range, with: "[redacted]") }
        return out
    }

    private static func clip(_ s: String) -> String { s.count > maxChars ? String(s.prefix(maxChars)) + "…" : s }
}
