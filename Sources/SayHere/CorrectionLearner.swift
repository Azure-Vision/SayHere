import AppKit
import ApplicationServices
import NaturalLanguage

/// Learns words from the user's corrections: dictation misheard a proper noun (JRM) and the user fixed it
/// in the text field (GLM), so the fixed word goes into the dictionary (Vocabulary). The pill shows "Added to dictionary: GLM" with an
/// "Undo", and later transcriptions lean toward this spelling.
/// Undo removes it exactly as added (putting back the old word it pushed out if the dictionary was full) and marks it as "undone".
/// A word that was undone, or deleted from the dictionary, isn't added automatically when fixed again: the pill asks instead,
/// "Add GLM to your dictionary?", and adds it only on "Add". All decided on this Mac: no model calls, no uploads.
/// (0.6.0 and 0.6.1 asked about every word first and added it only on a click;
/// this later changed to add-first with undo.)
///
/// The dictionary is only a hint for recognition: one wrong word drags similar-sounding common words toward it. Words are now added
/// without asking, so the rules would rather miss a word than learn a wrong one.
///
/// Rules (CorrectionRules, pure functions; try them directly with `SayHere --learn-check`):
/// - Only changes inside the pasted sentences count; if more than half the text changed, it's a rewrite and nothing is learned.
/// - Only "one small piece replaced by another" counts, and the new word must look like a proper noun:
///   · Latin-script words: all-caps acronyms (GLM), inner capitals (GitHub), letters with digits (k8s), capitalized words the spell
///     checker doesn't know (Wispr), or capitalized words in a Chinese sentence (Claude). Common lowercase words (model → modal) and
///     digit-only changes (Q3 → Q4) aren't learned.
///   · Chinese: same-pronunciation replacements that are a person's name (章伟), or that replace two or more characters at once with
///     something that isn't an ordinary word (质朴 → 智谱).
///     Single-character swaps (在 → 再) and swaps to an ordinary homophone (涉及 → 设计) aren't learned.
///     Similar but not identical pronunciation (这目前 → 铮沐剑一: initials and finals a bit off, plus an extra syllable; see nearSound):
///     never learned on the spot (names included); only the stretch that looks like one new word is taken (doesn't split a system
///     segmenter word, isn't all ordinary words and function characters, no function character at either end); being unsure, it asks the
///     model, and if it can't, it's learned only when the same pair (original, fixed) shows up a second time. It only goes into the
///     dictionary; no "original → fixed" replacement is recorded.
///   · English inflections (ran → run, stopped → stop, children → child) and spoken contractions (wanna, gonna, lemme) aren't new words
///     and aren't learned; if the fix is written like a proper noun (LED, Fed mid-sentence), it's judged the old way. A trailing
///     possessive 's isn't part of the word (GLM's learns GLM).
///     An ordinary English word changed to a common acronym spelled with other letters (lead → LED, leads → LEDs) is neither learned
///     nor asked about (a case-only change, ceo → CEO, is still learned);
///     an English name changed to another common spelling (Steven → Stephen: same nameKey, both are names in the English dictionary)
///     isn't learned on the spot and the model isn't asked; it's learned when the same pair shows up a second time, wherever it is
///     in the sentence.
/// - The new word doesn't sound / look like the old one (Claude → Codex, PDF → PNG: most likely a change of mind), or it's just a
///   lowercase word the spell checker doesn't know (maybe a typo, ServerBrush → cerebras): remembered first, learned the second time
///   something is changed to the same word, using the spelling the user typed that second time (lowercase stays lowercase).
/// - Words already in the dictionary aren't learned.
///
/// Tracking the text field (CorrectionLearner): after an auto-paste, record the field's full text, then read it every 0.7 s and keep
/// the latest version.
/// - Learn while editing: once the user pauses about a second after an edit and
///   two reads in a row match, add right away and say so on the pill, without waiting for the message to be sent.
///   If the user then keeps editing (it was only half typed, or got changed back): words added during this tracking that no longer
///   hold are removed exactly as added. If the notice is still showing, it's updated in place to the current words (dismissed if
///   none are left); if it's already gone, they're removed silently with no new notice, so one tracking never flips back and forth
///   between "Added" and "Removed".
///   Why not wait until settling to add: in fields that never get cleared, like documents and notes, settling waits until the user
///   switches away or records again, and an "Added" shown then no longer lines up with the word just fixed. Added words aren't final
///   until settled (Vocabulary.tentative, not passed to recognition): in such fields that happens when the next recording starts, and
///   that recording has already connected to recognition, so the word takes effect from the recording after that.
///   Half a word (Wisp) added after a one-second pause is replaced once completed (Wispr); it only stays in the dictionary a little
///   longer if the user switches away mid-word and the last version before that can't be confirmed, and settling checks it again.
///   This step learns only the words the rules are sure about; the "learn when seen again" ones are recorded only at settling (so
///   half-typed pinyin from an input method isn't recorded).
/// - Settling: two regular reads in a row find the field cleared (sent) or can't read it, the next recording starts, Say Here pastes
///   again, learning is turned off, the app quits, or 3 minutes pass. Focus moving elsewhere doesn't end it: the original field is
///   still read while it can be (readField). The Return keypress (in FnKey's key interception) dispatches a read right away, reaching
///   the other app almost together with Return, so it usually reads the last version before sending and "edit, then hit Return at
///   once" is caught too. Only content known to be finished is learned from (see settle).
/// - All field reads run on a background queue: key interception and starting a recording are on the main thread, and a hung app
///   must not stall the keyboard or recording.
/// Fields whose content can't be read (微信, WeChat), password fields, terminals (including terminals built into editors) and very long
/// content aren't tracked; words that look like passwords, keys or ID numbers are never learned or recorded.
enum CorrectionRules {
    struct Token {
        enum Kind { case word, han, punct }
        let text: String
        let range: Range<String.Index>
        let kind: Kind
    }

    struct Outcome {
        /// Sure fixes of a proper noun: added to the dictionary on the spot
        var learn: [String] = []
        /// What each word was originally recognized as (for both learn and pending): needed to tell whether it was changed back or replaced
        /// by another word
        var sources: [String: String] = [:]
        /// Unsure, with nothing else to go on locally (several lowercase words joined into one unknown word, a single Han character swapped in
        /// a name): sent only when the backend model can be asked; otherwise not learned, as before (no "learn when seen again": locally we'd
        /// only have one character, and learning it would skew recognition)
        var modelOnly: Set<String> = []
        /// Looks like a proper noun but is far from the original: learned when the same pair (original, fixed) shows up a second time
        var pending: [(from: String, to: String)] = []
        /// Similar-sounding Chinese in pending (from judgeNearHan): when the model can't be asked, "learn the second time" is keyed by the
        /// pair (original, fixed), not just the fixed word: the same recognition error must happen twice, and
        /// two different spots that happen to be changed to the same common two characters don't count
        var pairKeyed: Set<String> = []

        /// Pending words not sent to the model (an English name changed to another common spelling: the model can't know which one this
        /// person uses either): only "learn when the same pair shows up a second time"
        var noModel: Set<String> = []

        /// When the model can't be asked: the key under which "changed to this once" is recorded in Vocabulary.seenOnce
        func seenKey(from: String, to: String) -> String { pairKeyed.contains(to) ? from + "\u{1F}" + to : to }
    }

    static let maxLearnedPerEdit = 3   // was 2: a third word couldn't even get in as "unsure"

    /// baseline: the field's full text after pasting (or the original text in the result card); final: the full text after editing;
    /// speech: each pasted sentence.
    /// Main thread only (uses the system spell checker)
    static func corrections(baseline: String, final: String, speech: [String]) -> Outcome {
        var out = Outcome()
        guard baseline != final else { return out }
        let a = tokens(baseline), b = tokens(final)
        guard !a.isEmpty, !b.isEmpty else { return out }

        // Which words belong to the pasted sentences (changes elsewhere are text the user typed into the field, ignored), and whether
        // their sentence is Japanese
        let marks = speechMarks(a, baseline: baseline, speech: speech)
        let inSpeech = marks.inSpeech
        let speechCount = inSpeech.filter { $0 }.count
        guard speechCount > 0, let rawHunks = hunks(a.map(\.text), b.map(\.text)) else { return out }
        let hunks = splitFunctionSwaps(rawHunks, a, b, japanese: marks.japanese)

        // Japanese and Korean changes (kanaGroups): pronunciation can't be judged locally, so they go only to the model; the hunks they use
        // aren't judged as Chinese or English any more.
        // Changes without kana or Hangul (Han characters or English changed in a Chinese sentence) work exactly as before
        let kana = kanaGroups(a, b, hunks, baseline: baseline, final: final, inSpeech: inSpeech, japanese: marks.japanese, clause: marks.clause)
        var changed = kana.joins   // removed spaces count as changes too (more than half changed means a rewrite)
        var changedOther = 0       // the part of it outside Japanese clauses and Korean (Chinese and English changes)
        var candidates: [(n: Int, ra: Range<Int>, rb: Range<Int>)] = []
        for (n, (ra, rb)) in hunks.enumerated() {
            let touched = ra.filter { inSpeech[$0] }.count
            // A word written in kana or Hangul replaced by one English word (ちゃっとじーぴーてぃー → ChatGPT): counts as one word.
            // A whole sentence replaced by English (오늘 회의 취소 → Cancel) still counts by the original length: a rewrite, nothing is sent
            // (if that word is the whole clause, e.g. ありがとうございます → Thanks, 알겠습니다 → OK, the whole sentence was replaced: counted by
            // length as before)
            let kanaToLatin = kana.claimed.contains(n) && rb.count == 1 && b[rb.lowerBound].kind == .word && isOneKanaWord(a, ra)
                && !wholeClause(a, ra, clause: marks.clause)
            let count = kanaToLatin ? 1 : touched
            changed += count
            let hangul = (Array(a[ra]) + Array(b[rb])).contains { $0.text.unicodeScalars.contains(where: isHangul) }
            let japaneseClause = ra.isEmpty ? (ra.lowerBound < a.count && marks.japanese[ra.lowerBound]) : marks.japanese[ra.lowerBound]
            if !(kana.claimed.contains(n) && (hangul || japaneseClause)) { changedOther += count }
            if !kana.claimed.contains(n), !ra.isEmpty, !rb.isEmpty, touched == ra.count { candidates.append((n, ra, rb)) }
        }
        // More than half of the Chinese / English changed: a rewrite, not a correction (nothing is learned, as before)
        guard changedOther <= max(3, speechCount / 2), candidates.count <= 6 else { return out }
        // Counting Japanese / Korean, more than half changed or too many changes: don't ask about the Japanese / Korean ones, still judge
        // Chinese and English (githubのれぽじとり → GitHubのリポジトリ: the whole sentence changed, GitHub is still learned on the spot)
        let kanaAsked = changed <= max(3, speechCount / 2) && candidates.count + kana.groups.count <= 6 ? kana.groups : []

        var seen = Set<String>()
        // In order of appearance: Chinese and English judged as before; Japanese and Korean only through the model
        var verdicts: [(at: Int, n: Int, verdict: Verdict)] = []
        var judged: [(hunk: Int, ra: Range<Int>, rb: Range<Int>, verdict: Verdict)] = []
        let lines = LineCache()
        for c in candidates {
            if let v = judge(a, c.ra, b, c.rb, in: final, baseline: baseline, lines: lines) { judged.append((c.n, c.ra, c.rb, v)) }
        }
        // A Chinese name recognized locally right next to another change in the same run of Han characters (see changeNextTo): most likely
        // half a name ("文心" in 同艺千闻和闻新一颜, followed after "一" by the "言" being asked about), so not learned on the spot; handed
        // to the model
        let changedAt = changedIndex(b.count, hunks)
        let worth = Set(judged.map(\.hunk)).union(kana.groups.flatMap { g in hunks.indices.filter { hunks[$0].1.overlaps(g.rb) } })
        // (Names only partly changed, e.g. 章伟 → 张伟 changed only "张", aren't downgraded: they couldn't be sent to the model either, so
        // downgrading would lose them)
        for k in judged.indices where judged[k].verdict.sure && isHan(judged[k].verdict.term) {
            let v = judged[k].verdict
            if let r = tokenRange(of: v.term, in: b, overlapping: judged[k].rb), judged[k].rb.count >= r.count,
               changeNextTo(b, r, changedAt: changedAt, own: judged[k].hunk, counts: { worth.contains($0) }) {
                judged[k].verdict = Verdict(term: v.term, from: v.from, sure: false, modelOnly: true)
            }
        }
        // The unchanged character after a locally recognized name forms one segmenter word with the next change (小洪书电铺 → 小红书店铺:
        // the "书" after "小红" and the changed "店" make "书店", bookstore): where the name ends is unclear (it's really 小红书), so it isn't
        // learned on the spot (it used to learn "小红"); handed to the model.
        // A name changed as a whole can be sent; one only partly changed can't (小红 only changed "红"), so it isn't learned.
        // Names starting with a common surname are exempt (章伟今添来 → 张伟今天来: "今" and the changed "天" make "今天", but 张伟 is a
        // person's name, still learned on the spot)
        for k in judged.indices where judged[k].verdict.sure && isHan(judged[k].verdict.term) {
            guard let first = judged[k].verdict.term.first, !commonSurnames.contains(first) else { continue }
            guard let r = tokenRange(of: judged[k].verdict.term, in: b, overlapping: judged[k].rb) else { continue }
            let g = r.upperBound, n = g + 1
            guard n < b.count, changedAt[g] == nil, changedAt[n] != nil, b[g].kind == .han, b[n].kind == .han, isHan(b[g].text), isHan(b[n].text),
                  !(b[n].text.first.map(functionChars.contains) ?? false),
                  b[g - 1].range.upperBound == b[g].range.lowerBound, b[g].range.upperBound == b[n].range.lowerBound else { continue }
            let words = segmenterWords(final, line: lineAround(b[g].range.lowerBound, in: final))
            if words.contains(where: { $0.contains(b[g].range.lowerBound) && $0.contains(b[n].range.lowerBound) }) {
                let v = judged[k].verdict
                judged[k].verdict = Verdict(term: v.term, from: v.from, sure: false, modelOnly: true)
            }
        }
        for j in judged { verdicts.append((j.ra.lowerBound, verdicts.count, j.verdict)) }
        for g in kanaAsked { verdicts.append((g.ra.lowerBound, verdicts.count, Verdict(term: g.term, from: g.from, sure: false, modelOnly: true))) }
        verdicts.sort { ($0.at, $0.n) < ($1.at, $1.n) }
        for verdict in verdicts.map(\.verdict) {
            let key = verdict.term.lowercased()
            guard seen.insert(key).inserted else { continue }
            if verdict.sure { out.learn.append(verdict.term) } else { out.pending.append((verdict.from, verdict.term)) }
            if verdict.modelOnly { out.modelOnly.insert(verdict.term) }
            if verdict.pairKeyed { out.pairKeyed.insert(verdict.term) }
            if verdict.noModel { out.noModel.insert(verdict.term) }
            out.sources[verdict.term] = verdict.from
        }
        out.learn = Array(out.learn.prefix(maxLearnedPerEdit))
        return out
    }

    // MARK: Tokenizing

    /// A run of Latin letters / digits is one word (- _ . ' inside and a trailing + # belong to the word: gpt-5, say.here, C++);
    /// each CJK character is one token; every other symbol is a punctuation token; whitespace only separates
    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        var start: String.Index?
        func flush(_ end: String.Index) {
            if let st = start { out.append(Token(text: String(s[st..<end]), range: st..<end, kind: .word)); start = nil }
        }
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i], next = s.index(after: i)
            if c.isWhitespace {
                flush(i)
            } else if isCompact(c) {
                flush(i)
                out.append(Token(text: String(c), range: i..<next, kind: .han))
            } else if c.isLetter || c.isNumber {
                if start == nil { start = i }
            } else if start != nil, "-_.'’".contains(c), next < s.endIndex, isWordChar(s[next]) {
                // Connector inside a word
            } else if start != nil, c == "+" || c == "#" {
                // C++, C#
            } else {
                flush(i)
                out.append(Token(text: String(c), range: i..<next, kind: .punct))
            }
            i = next
        }
        flush(s.endIndex)
        return out
    }

    private static func isWordChar(_ c: Character) -> Bool { (c.isLetter || c.isNumber) && !isCompact(c) }

    /// Whether term is still where it was changed: the new side of a baseline → final change has this word, either exactly or followed
    /// by ' - . _ (GLM's, GLM-4: the tokenizer keeps these in one word). It looks at where the change is, not at counts: deleting the same
    /// word somewhere else it already was doesn't affect the one fixed here.
    /// When there are too many changes to compare: by count, more than in baseline means yes
    static func stillChanged(_ term: String, baseline: String, final: String) -> Bool {
        changedSpot(term, baseline: baseline, final: final) != nil
    }

    /// Like stillChanged, but returns which word it is in final (an index into tokens), used later to match positions (see replacement)
    static func changedSpot(_ term: String, baseline: String, final: String) -> Int? {
        let t = tokens(term).map(\.text)
        guard !t.isEmpty else { return nil }
        let a = tokens(baseline).map(\.text), b = tokens(final).map(\.text)
        func matches(at i: Int) -> Bool {
            guard i + t.count <= b.count else { return false }
            for k in 0..<t.count where b[i + k] != t[k] {
                // The last word may continue with a connector (GLM → GLM's, GLM-4) or take an ending (GLM → GLMs: plural, tense)
                guard k == t.count - 1, b[i + k].hasPrefix(t[k]) else { return false }
                let rest = b[i + k].dropFirst(t[k].count)
                guard let next = rest.first, "-_.'’".contains(next) || inflections.contains(String(rest)) else { return false }
            }
            return true
        }
        guard let hs = hunks(a, b) else {
            let count = { (s: [String]) in (0..<s.count).filter { i in i + t.count <= s.count && Array(s[i..<(i + t.count)]) == t }.count }
            let found = (0..<b.count).filter(matches)
            if found.count > count(a) { return found.first }
            // A joined Korean word (카카오톡, was 카카오 톡 before the edit): both sides have the same number of tokens, so compare how often it's
            // written joined in the text
            if term.unicodeScalars.contains(where: isHangul), !term.contains(where: \.isWhitespace) {
                let n = { (s: String) in s.components(separatedBy: term).count - 1 }
                if n(final) > n(baseline), let r = final.range(of: term) {
                    return tokens(final).firstIndex { $0.range.lowerBound >= r.lowerBound }
                }
            }
            return nil
        }
        for (_, rb) in hs where !rb.isEmpty {
            for i in max(0, rb.lowerBound - t.count + 1)..<rb.upperBound where matches(at: i) { return i }
        }
        // A Korean word joined by removing a space (카카오 톡 → 카카오톡): the tokens are the same, so there's no changed stretch; check whether
        // the two joined characters are in this word (a one-character word can't cover two characters, so skip it: with t.count == 1 the range
        // here used to be (bj+1)...bj, which crashed)
        guard t.count >= 2 else { return nil }
        let at = tokens(baseline), bt = tokens(final)
        for (_, bj) in spaceJoins(at, bt, hs) {
            for i in max(0, bj + 2 - t.count)...bj where matches(at: i) { return i }
        }
        return nil
    }

    /// What term, starting at word number spot in then, has become now: the new-side words of the then → now change covering it (empty if
    /// deleted), and the one word among them aligned with its old position (matched by order within that change; nil if the whole change
    /// was deleted). nil if nothing changed there, or there were too many changes to compare
    static func replacement(at spot: Int, term: String, then: String, now: String) -> (words: [String], aligned: String?)? {
        let n = tokens(term).count
        let a = tokens(then).map(\.text), b = tokens(now).map(\.text)
        guard n > 0, let hs = hunks(a, b) else { return nil }
        let span = spot..<(spot + n)
        guard let (ra, rb) = hs.first(where: { $0.0.overlaps(span) }) else { return nil }
        let aligned = rb.isEmpty ? nil : b[rb.lowerBound + min(max(0, spot - ra.lowerBound), rb.count - 1)]
        return (Array(b[rb]), aligned)
    }

    /// word is term typed further (Wisp → Wispr). Not counted: continuing with a connector (GLM's, GLM-4) or adding an ending (GLMs,
    /// Wisped); those mean it's still there
    static func extends(_ word: String, _ term: String) -> Bool {
        guard word.count > term.count, word.hasPrefix(term), let next = word.dropFirst(term.count).first else { return false }
        return !"-_.'’".contains(next) && !inflections.contains(String(word.dropFirst(term.count)))
    }

    /// Word endings (the same as the "only added or removed an ending" rule in judgeLatin)
    static let inflections: Set<String> = ["s", "es", "ed", "ing"]

    // MARK: Unsure words go to the backend model (/api/learn-words)

    /// The "original → fixed" pairs sent to the model to judge (approach C from the evaluation):
    /// - Only the changes containing unsure words (terms: the ones the rules can't decide and ask the model about); other changes in the
    ///   same edit (digits, other characters) aren't sent;
    /// - Before and after are aligned word by word; only "replacements" (text on both sides) count, not pure insertions or deletions;
    ///   only changes inside the pasted sentences;
    /// - Punctuation at both ends is dropped; a Han change takes up to 3 unchanged Han characters on each side (only from the same run of
    ///   Han characters and inside the pasted text: with a one-character swap, "越 → 月" alone tells nobody anything; text the user typed
    ///   around it isn't included);
    /// - At most 4 English words or 8 Han characters per side, and it must also fit by the backend's count (fitsServer); pairs whose fixed
    ///   side is all function words are dropped; duplicates merged; at most 4 changes, in order of appearance;
    /// - Never sent: words that look like passwords, keys or ID numbers (looksLikeSecret); sides that are only digits and symbols, contain
    ///   @, or look like a URL (privateLooking); anything with control characters, line / paragraph separators or bidi control characters
    ///   (the backend would reject the whole request).
    /// Only these pieces are sent: never the whole sentence or anything else in the field
    static func modelPairs(baseline: String, final: String, speech: [String], terms: Set<String>, limit: Int = 4) -> [(from: String, to: String)] {
        modelPairsWithEdges(baseline: baseline, final: final, speech: speech, terms: terms, limit: limit).map { ($0.from, $0.to) }
    }

    /// One pair sent, plus the other changes right outside both ends of its "fixed" side (Chinese pairs only; see changeNextTo,
    /// acceptsModelTerm)
    /// chinese: a Chinese pair (not from kanaGroups): accepted the Chinese way (must cover the whole changed stretch, with no other change
    /// touching either end)
    /// breaks: the word indexes in the fixed side (to) where a new system-segmenter word starts (Chinese pairs only; see acceptsModelTerm)
    /// optional: stretches of to merged in across "一" / "之" ("一" / "之" plus that change, as word ranges): a model term that doesn't
    /// touch them is accepted too (see acceptsModelTerm)
    struct ModelPair { var from: String; var to: String; var edges: PairEdges?; var chinese: Bool; var breaks: Set<Int> = []; var optional: [Range<Int>] = [] }
    struct PairEdges: Equatable {
        struct Edge: Equatable { var gap: Int; var counts: Bool }   // unchanged characters in between (0 or 1), and whether that change is itself to be learned / asked about
        var left: Edge?, right: Edge?
    }

    /// candidates: words in this edit judged to be learned or asked about (corrections' learn and pending): whether a change one character
    /// outside either end is one of these decides whether it must be covered
    static func modelPairsWithEdges(baseline: String, final: String, speech: [String], terms: Set<String>, candidates: Set<String> = [],
                                    limit: Int = 4) -> [ModelPair] {
        let wanted = terms.map { tokens($0).map(\.text) }.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return [] }
        let a = tokens(baseline), b = tokens(final)
        guard let rawHs = hunks(a.map(\.text), b.map(\.text)) else { return [] }
        let marks = speechMarks(a, baseline: baseline, speech: speech)
        let hs = splitFunctionSwaps(rawHs, a, b, japanese: marks.japanese)
        let span = dictatedSpan(baseline: baseline, speech: speech)
        let inSpan = { (t: Token) in span.map { t.range.lowerBound >= $0.lowerBound && t.range.upperBound <= $0.upperBound } ?? true }
        var out: [ModelPair] = []
        let changedAt = changedIndex(b.count, hs)
        // Words from the system segmenter (on the edited version; when adding surrounding characters, tells which word a character belongs
        // to). Only segmented when a Chinese change really touches another change, and only that line, as Simplified or Traditional per that
        // line (not affected by other text in the field); segmented lines are cached
        var lineWords: [Range<String.Index>: [Range<String.Index>]] = [:]
        func wordsAround(_ i: String.Index) -> [Range<String.Index>] {
            let line = lineAround(i, in: final)
            if let w = lineWords[line] { return w }
            let w = segmenterWords(final, line: line)
            lineWords[line] = w
            return w
        }
        let candidateWords = candidates.map { tokens($0).map(\.text) }.filter { !$0.isEmpty }
        let countsHunk = { (h: Int) in candidateWords.contains { containsWords(b[hs[h].1].map(\.text), $0) } }
        // Japanese / Korean changes (computed as in corrections): sent only if their word is asked about; the hunks they use aren't sent the
        // Chinese / English way
        let kana = kanaGroups(a, b, hs, baseline: baseline, final: final, inSpeech: marks.inSpeech, japanese: marks.japanese, clause: marks.clause)
        // The changes to send (original word range, fixed word range, whether it's Japanese / Korean)
        var regions: [(i1: Int, i2: Int, j1: Int, j2: Int, kana: Bool, optional: [Range<Int>])] = []
        // A Chinese change can be merged in if it's also asked about (its fixed words include an unsure word; changes judged ordinary words or
        // function characters aren't merged: 门 → 们 in 他门在用越之暗面), it's a replacement with Han characters on both sides, at most 1
        // unchanged Han character lies between it and this one and that character isn't a function character (剪映和月之暗面 has "和" between:
        // two words; "一" is fine), it isn't ・ or 々, there's no space in between, and all of it is in the pasted text
        func hanTok(_ t: Token) -> Bool { t.kind == .han && isHan(t.text) && t.text != "々" }
        // (except "一": common in names, 汪一搏 → 王一博, 章一明 → 张一鸣)
        func gapTok(_ t: Token) -> Bool { hanTok(t) && !(t.text.first.map { $0 != "一" && functionChars.contains($0) } ?? false) }
        func touching(_ x: [Token], _ lo: Int, _ hi: Int) -> Bool {   // x[lo...hi] adjacent one after another
            lo >= hi || (lo..<hi).allSatisfy { x[$0].range.upperBound == x[$0 + 1].range.lowerBound }
        }
        // Another Han change across a single "一" / "之" is merged in even if it isn't asked about (闻新一颜 → 文心一言: when only "言" was
        // asked, only "一颜 → 一言" used to be sent; the whole word wasn't in it, so the model could only answer the half "一言"): text joined
        // by "一" / "之" is most likely one word (文心一言, 月之暗面).
        // Only merged when the asked change is a single character (颜 → 言, 越 → 月: one character alone tells nobody anything); when the
        // asked change is already a word of two or more characters (智谱, 刘建国) it isn't merged, as before (质朴之类 → 智谱之流,
        // 牛见过一家 → 刘建国一伙: merged in, the model might answer "智谱之流").
        // Also not merged: if that change's fixed side is all function characters (他们之 → …), or if "一" / "之" and that change form one
        // ordinary segmenter word (之前, 之后, 一起, 一齐: 质朴之前 → 智谱之后 is two separate changes). After merging, each side still stays
        // within 8 Han characters.
        // The merged-in stretch is recorded as optional: a model term covering only the asked part and not touching it is accepted too
        // (质朴之流 → 智谱之流 answering "智谱")
        func wantedHunk(_ h: (Range<Int>, Range<Int>)) -> Bool { wanted.contains { containsWords(b[h.1].map(\.text), $0) } }
        var singleAsked = false   // the asked part of this change is a single character (set below before merging each change)
        func mergeable(_ h: (Range<Int>, Range<Int>), joiner: Int?) -> Bool {
            guard !h.0.isEmpty, !h.1.isEmpty, h.0.allSatisfy({ hanTok(a[$0]) && inSpan(a[$0]) }), h.1.allSatisfy({ hanTok(b[$0]) }) else { return false }
            if wantedHunk(h) { return true }
            guard singleAsked, let g = joiner, joinerChars.contains(b[g].text), !h.1.allSatisfy({ b[$0].text.first.map(functionChars.contains) ?? false }) else { return false }
            let near = g < h.1.lowerBound ? h.1.lowerBound : h.1.upperBound - 1
            return !wordsAround(b[g].range.lowerBound).contains { $0.contains(b[g].range.lowerBound) && $0.contains(b[near].range.lowerBound) }
        }
        func mergeHan(_ h: (Range<Int>, Range<Int>), afterA i2: Int, afterB j2: Int) -> (upperA: Int, upperB: Int, optional: Bool)? {
            guard h.0.lowerBound >= i2, h.0.lowerBound - i2 <= 1, h.0.lowerBound - i2 == h.1.lowerBound - j2,
                  mergeable(h, joiner: h.1.lowerBound - j2 == 1 && joinerChars.contains(a[i2].text) ? j2 : nil),
                  (i2..<h.0.lowerBound).allSatisfy({ gapTok(a[$0]) && inSpan(a[$0]) }), (j2..<h.1.lowerBound).allSatisfy({ gapTok(b[$0]) }),
                  i2 > 0, j2 > 0, hanTok(a[i2 - 1]), hanTok(b[j2 - 1]),
                  touching(a, i2 - 1, h.0.upperBound - 1), touching(b, j2 - 1, h.1.upperBound - 1) else { return nil }
            return (h.0.upperBound, h.1.upperBound, !wantedHunk(h))
        }
        func mergeHan(_ h: (Range<Int>, Range<Int>), beforeA i1: Int, beforeB j1: Int) -> (lowerA: Int, lowerB: Int, optional: Bool)? {
            guard h.0.upperBound <= i1, i1 - h.0.upperBound <= 1, i1 - h.0.upperBound == j1 - h.1.upperBound,
                  mergeable(h, joiner: j1 - h.1.upperBound == 1 && joinerChars.contains(a[i1 - 1].text) ? j1 - 1 : nil),
                  (h.0.upperBound..<i1).allSatisfy({ gapTok(a[$0]) && inSpan(a[$0]) }), (h.1.upperBound..<j1).allSatisfy({ gapTok(b[$0]) }),
                  i1 < a.count, j1 < b.count, hanTok(a[i1]), hanTok(b[j1]),
                  touching(a, h.0.lowerBound, i1), touching(b, h.1.lowerBound, j1) else { return nil }
            return (h.0.lowerBound, h.1.lowerBound, !wantedHunk(h))
        }
        for (n, (ra, rb)) in hs.enumerated() where !ra.isEmpty && !rb.isEmpty && !kana.claimed.contains(n) {
            if !ra.allSatisfy({ inSpan(a[$0]) }) { continue }
            // Sent only if this change's fixed words include one of the unsure words
            let newWords = b[rb].map(\.text)
            guard wanted.contains(where: { containsWords(newWords, $0) }) else { continue }
            var i1 = ra.lowerBound, i2 = ra.upperBound, j1 = rb.lowerBound, j2 = rb.upperBound
            while i1 < i2, a[i1].kind == .punct { i1 += 1 }
            while i2 > i1, a[i2 - 1].kind == .punct { i2 -= 1 }
            while j1 < j2, b[j1].kind == .punct { j1 += 1 }
            while j2 > j1, b[j2 - 1].kind == .punct { j2 -= 1 }
            guard i1 < i2, j1 < j2 else { continue }
            // Another asked change in the same word is merged in and sent as one (同艺千闻 → 通义千问 used to go out as two, "同艺千 → 通义千" and
            // "千闻的 → 千问的", and the model's half answers were both accepted). If merging wouldn't fit (over 8 Han characters a side): not
            // merged, sent one by one as before
            let single = (i1, i2, j1, j2)
            singleAsked = j2 - j1 == 1 && b[j1].kind == .han
            var optional: [Range<Int>] = []   // word ranges in the fixed side ("一" / "之" plus the change merged in along with it)
            var m = n
            while m + 1 < hs.count, let r = mergeHan(hs[m + 1], afterA: i2, afterB: j2) {
                if r.optional { optional.append(j2..<r.upperB) }
                (i2, j2) = (r.upperA, r.upperB); m += 1
            }
            m = n
            while m > 0, let r = mergeHan(hs[m - 1], beforeA: i1, beforeB: j1) {
                if r.optional { optional.append(r.lowerB..<j1) }
                (i1, j1) = (r.lowerA, r.lowerB); m -= 1
            }
            if a[i1..<i2].filter({ $0.kind == .han }).count > 8 || b[j1..<j2].filter({ $0.kind == .han }).count > 8 {
                (i1, i2, j1, j2) = single
                optional = []
            }
            regions.append((i1, i2, j1, j2, false, optional))
        }
        for g in kana.groups where terms.contains(g.term) {
            regions.append((g.ra.lowerBound, g.ra.upperBound, g.rb.lowerBound, g.rb.upperBound, true, []))
        }
        regions = regions.enumerated().sorted { ($0.element.i1, $0.offset) < ($1.element.i1, $1.offset) }.map(\.element)
        for region in regions {
            var (i1, i2, j1, j2) = (region.i1, region.i2, region.j1, region.j2)
            if !region.kana {
                // Han changes take up to 3 unchanged characters on each side (from the same run of Han characters and inside the pasted text; not
                // across interpuncts like ・, or 々). The sides take turns, and each side must stay within 8 Han characters: if it fits, as many as
                // before; if not, fewer, instead of dropping the whole change
                // (it used to take 3 on each side first, so a change of 3+ characters mid-sentence, 3 + 3 + 3 = 9, could never be sent)
                let han = { (t: ArraySlice<Token>) in t.filter { $0.kind == .han }.count }
                // The character to add is in the same segmenter word as another change right outside: it's part of that word ("平" in
                // 质朴平抬 → 智谱平台, 平台), so it isn't taken, or the model would answer a half like "智谱平". Not in one word: taken as usual
                // ("面" in 越之暗面磨型 → 月之暗面模型)
                func partOfOtherChange(_ k: Int, _ step: Int) -> Bool {
                    let n = k + step
                    guard n >= 0, n < b.count, changedAt[n] != nil, b[n].kind == .han,
                          b[min(k, n)].range.upperBound == b[max(k, n)].range.lowerBound else { return false }
                    return wordsAround(b[k].range.lowerBound).contains { $0.contains(b[k].range.lowerBound) && $0.contains(b[n].range.lowerBound) }
                }
                var left = 0, right = 0, grew = true
                while grew {
                    grew = false
                    if left < 3, i1 > 0, j1 > 0, a[i1 - 1].kind == .han, b[j1 - 1].kind == .han, a[i1 - 1].text == b[j1 - 1].text,
                       !isDot(a[i1 - 1]), a[i1 - 1].text != "々", inSpan(a[i1 - 1]), a[i1].kind == .han || b[j1].kind == .han,
                       !partOfOtherChange(j1 - 1, -1), han(a[(i1 - 1)..<i2]) <= 8, han(b[(j1 - 1)..<j2]) <= 8 { i1 -= 1; j1 -= 1; left += 1; grew = true }
                    if right < 3, i2 < a.count, j2 < b.count, a[i2].kind == .han, b[j2].kind == .han, a[i2].text == b[j2].text,
                       !isDot(a[i2]), a[i2].text != "々", inSpan(a[i2]), a[i2 - 1].kind == .han || b[j2 - 1].kind == .han,
                       !partOfOtherChange(j2, 1), han(a[i1...i2]) <= 8, han(b[j1...j2]) <= 8 { i2 += 1; j2 += 1; right += 1; grew = true }
                }
            } else {
                // Japanese / Korean: the sides take turns taking up to 3 unchanged characters each (Han, kana, Hangul; not across punctuation or ・),
                // at most 12 per side in total: long changes take fewer instead of being dropped
                // With them added, both sides must fit: at most 12 characters per side, and accepted by the backend's count too (fitsServer: at most
                // 4 space-separated Korean words)
                func fits(_ i1: Int, _ i2: Int, _ j1: Int, _ j2: Int) -> Bool {
                    let o = a[i1..<i2], n = b[j1..<j2]
                    guard o.filter({ $0.kind == .han }).count <= kanaCap, n.filter({ $0.kind == .han }).count <= kanaCap else { return false }
                    let from = o.isEmpty ? "" : String(baseline[o.first!.range.lowerBound..<o.last!.range.upperBound])
                    let to = n.isEmpty ? "" : String(final[n.first!.range.lowerBound..<n.last!.range.upperBound])
                    return fitsServer(from) && fitsServer(to)
                }
                var left = 0, right = 0, grew = true
                while grew {
                    grew = false
                    if left < 3, i1 > 0, j1 > 0, isLetterToken(a[i1 - 1]), a[i1 - 1].text == b[j1 - 1].text, marks.inSpeech[i1 - 1],
                       fits(i1 - 1, i2, j1 - 1, j2) { i1 -= 1; j1 -= 1; left += 1; grew = true }
                    if right < 3, i2 < a.count, j2 < b.count, isLetterToken(a[i2]), a[i2].text == b[j2].text, marks.inSpeech[i2],
                       fits(i1, i2 + 1, j1, j2 + 1) { i2 += 1; j2 += 1; right += 1; grew = true }
                }
            }
            guard i1 < i2, j1 < j2 else { continue }   // insertions: if no character can be added on either side, it can't be judged
            let cap = region.kana ? kanaCap : 8
            let old = Array(a[i1..<i2]), new = Array(b[j1..<j2])
            guard old.filter({ $0.kind == .word }).count <= 4, new.filter({ $0.kind == .word }).count <= 4,
                  old.filter({ $0.kind == .han }).count <= cap, new.filter({ $0.kind == .han }).count <= cap else { continue }
            let content = new.filter { $0.kind != .punct }.map { $0.text.lowercased() }
            if content.allSatisfy({ stopWords.contains($0) }) { continue }
            if (old + new).contains(where: { $0.kind == .word && looksLikeSecret($0.text) }) { continue }
            // A run of 4+ digits on either side (card numbers, phone numbers, IDs: Gira 1234 5678 → Jira 4111 1111): the whole change isn't sent
            if (old + new).contains(where: { $0.kind == .word && isDigitRun($0.text) }) { continue }
            let from = String(baseline[old[0].range.lowerBound..<old[old.count - 1].range.upperBound])
            let to = String(final[new[0].range.lowerBound..<new[new.count - 1].range.upperBound])
            guard fitsServer(from), fitsServer(to), !privateLooking(from), !privateLooking(to),
                  !(from + to).unicodeScalars.contains(where: forbidden) else { continue }
            var edges: PairEdges?
            if !region.kana {
                func edge(_ at: Int, _ step: Int) -> PairEdges.Edge? {
                    neighbourChange(b, from: at, step: step, changedAt: changedAt, counts: countsHunk).map { .init(gap: $0.gap, counts: $0.gap == 1 || countsHunk($0.hunk)) }
                }
                edges = PairEdges(left: edge(j1, -1), right: edge(j2 - 1, 1))
            }
            // Chinese pairs: segmenter word boundaries inside the changed stretch (百度|假 期: an answer of "百度" need only cover the changed part
            // of the word "百度"). Only counts when the next word runs on into unchanged characters ("期" in 假期 is unchanged); not when it ends
            // with the changed stretch (痛意前文 → 通义千问 was misheard as a whole: 通义|千问 must be covered entirely, "通义" isn't accepted)
            var breaks = Set<Int>()
            let changedHere = (j1..<j2).filter { changedAt[$0] != nil }
            if !region.kana, changedHere.count >= 2, let last = changedHere.last {
                let words = wordsAround(b[j1].range.lowerBound)
                for j in (j1 + 1)..<j2 where words.contains(where: { $0.lowerBound == b[j].range.lowerBound && $0.upperBound > b[last].range.upperBound }) {
                    breaks.insert(j - j1)
                }
            }
            if !out.contains(where: { $0.from == from && $0.to == to }) {
                out.append(ModelPair(from: from, to: to, edges: edges, chinese: !region.kana, breaks: breaks,
                                     optional: region.optional.map { ($0.lowerBound - j1)..<($0.upperBound - j1) }))
            }
            if out.count >= limit { break }
        }
        return out
    }

    /// Whether words contains t as a consecutive run (the last word may continue with a connector or take an ending: GLM-4, GLMs, as in
    /// changedSpot)
    static func containsWords(_ words: [String], _ t: [String]) -> Bool {
        guard !t.isEmpty, words.count >= t.count else { return false }
        return (0...(words.count - t.count)).contains { i in
            (0..<t.count).allSatisfy { k in
                if words[i + k] == t[k] { return true }
                guard k == t.count - 1, words[i + k].hasPrefix(t[k]) else { return false }
                let rest = words[i + k].dropFirst(t[k].count)
                return rest.first.map { "-_.'’".contains($0) } == true || inflections.contains(String(rest))
            }
        }
    }

    /// Whether the backend (checkPairs) accepts this side: at most 80 UTF-16 units after trimming; with Han and kana
    /// replaced by spaces, at most 4 runs of letters / digits (gpt-5 counts as two: the backend splits on every non-alphanumeric); at most
    /// 14 Han and kana characters (including CJK punctuation).
    /// What counts as Han or kana here is a bit wider than on the backend (the extra is all symbols): it can only overcount, so whatever
    /// is sent gets accepted
    static func fitsServer(_ side: String) -> Bool {
        let t = side.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.utf16.count <= 80 else { return false }
        var words = 0, compact = 0, inWord = false
        for u in t.unicodeScalars {
            if serverCompact(u) { compact += 1; inWord = false; continue }
            let w: Bool
            switch u.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber: w = true
            default: w = false
            }
            if w, !inWord { words += 1 }
            inWord = w
        }
        return words <= 4 && compact <= 14
    }

    /// Characters the backend counts as Han, Hiragana or Katakana (Script_Extensions), taken widely: CJK radicals, symbols and punctuation,
    /// kana, strokes, circled and boxed characters, all Han blocks, halfwidth katakana, kana extensions
    private static func serverCompact(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x2E80...0x2FDF, 0x3000...0x30FF, 0x31C0...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF61...0xFF9F, 0x1AFF0...0x1B16F, 0x1F200...0x1F2FF, 0x20000...0x3FFFF: return true
        default: return false
        }
    }

    /// A word that is a number of 4+ digits (connectors allowed: 4111-1111, 2026.11.25) with no letters
    static func isDigitRun(_ w: String) -> Bool { !w.contains(where: \.isLetter) && w.filter(\.isNumber).count >= 4 }

    /// Changes never sent to the model: a side that's only digits and symbols (phone numbers, amounts, IDs), contains @ (email, account),
    /// or looks like a URL
    static func privateLooking(_ side: String) -> Bool {
        if side.contains("@") || !side.contains(where: \.isLetter) { return true }
        let l = side.lowercased()
        if l.contains("://") || l.hasPrefix("www.") || l.contains(" www.") { return true }
        // Domains (example.com; say.here doesn't count: the suffix must be a common one) and anything with a path (github.com/x)
        return l.range(of: #"[a-z0-9-]\.(com|net|org|io|ai|dev|app|co|cn|me|info|xyz|gov|edu|so|sh|ly|tv|us|uk|de|jp)(?![a-z0-9])"#,
                       options: .regularExpression) != nil
            || l.range(of: #"[a-z0-9-]\.[a-z]{2,}/[^\s]"#, options: .regularExpression) != nil
    }

    /// Whether a word the model says to learn can be accepted (the backend picks the same way; checked again here): whole words from that
    /// pair's "fixed" side (not half a word), not in "original", within the dictionary's length limit, and covering one of the words that
    /// were unsure when sent (asked): changes the rules deliberately don't learn can't sneak in through the model
    /// Which change each word of the fixed side belongs to (nil if unchanged)
    static func changedIndex(_ count: Int, _ hs: [(Range<Int>, Range<Int>)]) -> [Int?] {
        var out = [Int?](repeating: nil, count: count)
        for (n, h) in hs.enumerated() { for j in h.1 where j < count { out[j] = n } }
        return out
    }

    /// Common surnames (roughly the top hundred): a name starting with one is a person's name, still learned on the spot when followed by
    /// words like "今天" (today) or "下午" (afternoon)
    static let commonSurnames = Set<Character>("王李张刘陈杨黄赵吴周徐孙马朱胡郭何高林罗郑梁谢宋唐许韩冯邓曹彭曾肖田董袁潘于蒋蔡余杜叶程苏魏吕丁任沈姚卢姜崔钟谭陆汪范金石廖贾夏韦付方白邹孟熊秦邱江尹薛闫段雷侯龙史陶黎贺顾毛郝龚邵万钱严覃武戴莫孔向汤")

    /// The words the system segmenter splits this line of s into (as Simplified or Traditional per the line)
    static func segmenterWords(_ s: String, line: Range<String.Index>) -> [Range<String.Index>] {
        let tk = NLTokenizer(unit: .word)
        tk.string = s
        tk.setLanguage(NLLanguageRecognizer.dominantLanguage(for: String(s[line])) == .traditionalChinese ? .traditionalChinese : .simplifiedChinese)
        return tk.tokens(for: line)
    }

    /// Characters that link the parts of a word (文心一言, 月之暗面): two changes on either side of one may be the same word
    static let joinerChars: Set<String> = ["一", "之"]

    /// Looking from word number from of the fixed side in direction step, within the same run of Han characters (no spaces): is another
    /// change next to it? Right next to it (gap 0): only if that character isn't a function character (再 → 在 in 章伟再开会 fixes a typo,
    /// doesn't count); across a single "一" / "之" (gap 1): only if that change is itself to be learned / asked about (counts). Across other
    /// characters (说, 用, 找…) it's two words (李名说越之暗面). Returns the gap and which change it is.
    /// Whether an adjacent change is to be learned / asked about is up to the caller (see changeNextTo, acceptsModelTerm)
    static func neighbourChange(_ b: [Token], from at: Int, step: Int, changedAt: [Int?], counts: (Int) -> Bool) -> (gap: Int, hunk: Int)? {
        func han(_ k: Int) -> Bool { k >= 0 && k < b.count && b[k].kind == .han && isHan(b[k].text) && b[k].text != "々" }
        func touching(_ x: Int, _ y: Int) -> Bool { let (l, r) = x < y ? (x, y) : (y, x); return b[l].range.upperBound == b[r].range.lowerBound }
        func function(_ k: Int) -> Bool { b[k].text.first.map(functionChars.contains) ?? false }
        let k = at + step
        guard han(at), han(k), touching(at, k) else { return nil }
        if let h = changedAt[k] {
            guard changedAt[at] != h, !function(k) else { return nil }
            return (0, h)
        }   // (adjacent: counts if it's to be learned / asked; if not, an ordinary word like 模型 counts only when this end's character is "一" / "之": 一言 next to 文心)
        guard joinerChars.contains(b[k].text) else { return nil }
        let k2 = k + step
        guard han(k2), touching(k, k2), let h = changedAt[k2], !function(k2), counts(h) else { return nil }
        return (1, h)
    }

    /// Whether words r of the fixed side touch another change at either end (see neighbourChange): one character away, or right next to
    /// one to be learned / asked; right next to an ordinary change counts only when this end's character is "一" / "之" (一言 next to 文心
    /// counts; 月之暗面 next to the 模 of 模型 doesn't)
    static func changeNextTo(_ b: [Token], _ r: Range<Int>, changedAt: [Int?], own: Int, counts: (Int) -> Bool) -> Bool {
        guard !r.isEmpty else { return false }
        for (at, step) in [(r.lowerBound, -1), (r.upperBound - 1, 1)] {
            guard let n = neighbourChange(b, from: at, step: step, changedAt: changedAt, counts: counts), n.hunk != own else { continue }
            if n.gap == 1 || counts(n.hunk) || joinerChars.contains(b[at].text) { return true }
        }
        return false
    }

    /// Function characters swapped one for one (homophone typos): changed together with a name next to them (刘洋再 → 刘阳在), the diff
    /// makes one change, the asked word becomes "阳在", and a model answer of "刘阳" can't be accepted. Split on these (Chinese only:
    /// one-for-one replacements, Han on both sides, not in a Japanese clause).
    /// Only at the end of the change (a function character after a name: 刘阳在, 孙莉说, 吴潮已); not at the start (的悟 → 得物 is a brand
    /// name misheard as a whole)
    static let functionSwaps: Set<String> = Set("再在 在再 所说 说所 做作 作做 以已 已以 的得 得的 的地 地的 得地 地得".split(separator: " ").map(String.init))
    static func splitFunctionSwaps(_ hs: [(Range<Int>, Range<Int>)], _ a: [Token], _ b: [Token], japanese: [Bool]) -> [(Range<Int>, Range<Int>)] {
        var out: [(Range<Int>, Range<Int>)] = []
        for (ra, rb) in hs {
            guard ra.count == rb.count, ra.count >= 2, !japanese[ra.lowerBound],
                  ra.allSatisfy({ isHan(a[$0].text) }), rb.allSatisfy({ isHan(b[$0].text) }) else { out.append((ra, rb)); continue }
            let i1 = ra.lowerBound, j1 = rb.lowerBound
            var i2 = ra.upperBound, j2 = rb.upperBound
            var tail: (Range<Int>, Range<Int>)?
            if i2 - i1 >= 2, functionSwaps.contains(a[i2 - 1].text + b[j2 - 1].text) { tail = ((i2 - 1)..<i2, (j2 - 1)..<j2); i2 -= 1; j2 -= 1 }
            out.append((i1..<i2, j1..<j2))
            if let tail { out.append(tail) }
        }
        return out
    }

    /// Which words of b term is (the occurrence overlapping the words near)
    static func tokenRange(of term: String, in b: [Token], overlapping near: Range<Int>) -> Range<Int>? {
        let t = tokens(term).map(\.text)
        guard !t.isEmpty, b.count >= t.count else { return nil }
        for i in 0...(b.count - t.count) where i < near.upperBound && i + t.count > near.lowerBound && b[i..<(i + t.count)].map(\.text) == t {
            return i..<(i + t.count)
        }
        return nil
    }

    /// chinese: whether this pair is Chinese (from modelPairsWithEdges; when nil, guessed from the content: both changed sides all Han, no
    /// kana or Hangul). Han-only Japanese (斉藤部町、 → 斎藤部長、) is a Japanese pair and accepted the Japanese way
    /// breaks: word indexes in to where a new segmenter word starts (from modelPairsWithEdges): when a single contiguous change spans two
    /// words (白杜价期 → 百度假期), the model term only needs to cover the changed part of the words it touches (百度), not "假" as well
    /// optional: stretches of to merged in along the way (see ModelPair.optional): the model term must either cover them whole or not
    /// touch them at all and cover only the other changes
    static func acceptsModelTerm(_ term: String, from: String, to: String, asked: Set<String>, edges: PairEdges? = nil, chinese: Bool? = nil,
                                 breaks: Set<Int> = [], optional: [Range<Int>] = []) -> Bool {
        let t = tokens(term).map(\.text), toWords = tokens(to).map(\.text)
        guard !t.isEmpty, term.count <= Vocabulary.maxTermLength, !from.contains(term) else { return false }
        guard (0...max(0, toWords.count - t.count)).contains(where: { i in i + t.count <= toWords.count && Array(toWords[i..<(i + t.count)]) == t })
        else { return false }
        // Chinese: must cover this pair's whole changed stretch (on the fixed side, from the first changed character to the last, unchanged
        // ones in between included), and may only extend into unchanged characters on either side: for 同艺千闻 → 通义千问, halves like
        // "通义千" or "千问" aren't accepted. Only when both changed sides are all Han with no kana or Hangul: Japanese / Korean changes often
        // include a particle (スラッグに → スラックで, 쿠파를 → 쿠팡을), accepted the old way
        let fromToks = tokens(from), toToks = tokens(to), fromWords = fromToks.map(\.text)
        let kanaOrHangul = (from + to).unicodeScalars.contains { isKanaLetter($0) || isHangul($0) }
        if chinese ?? !kanaOrHangul, !kanaOrHangul, let hs = hunks(fromWords, toWords),
           hs.allSatisfy({ h in h.0.allSatisfy { isHan(fromToks[$0].text) } && h.1.allSatisfy { isHan(toToks[$0].text) } }) {
            let all = hs.map(\.1).filter { !$0.isEmpty }
            // Covers every change (the old way), or: leaves the merged-in stretches alone (质朴之流 → 智谱之流 answering "智谱") and covers the
            // remaining changes
            let required = all.filter { c in !optional.contains { $0.contains(c.lowerBound) } }
            func fits(_ changed: [Range<Int>], avoiding: [Range<Int>]) -> Bool {
                guard let lo = changed.map(\.lowerBound).min(), let hi = changed.map(\.upperBound).max() else { return true }
                // Another change right outside this pair (see edges in modelPairsWithEdges): if the term's start or end is 0 characters from it, or
                // one character that isn't a conjunction or particle, and that change is itself to be learned / asked, the term must cover it too;
                // that can't happen within this pair, so it's rejected (with only "言" asked in 闻新一颜, the model's "一言")
                // edge: the character at this end of the term. Adjacent: rejected if that change is to be learned / asked, or this end's character
                // is "一" / "之" (一言);
                // one character away: rejected only across "一" / "之" with that change to be learned / asked
                func clear(_ e: PairEdges.Edge?, inside: [String], edge: String) -> Bool {
                    guard let e else { return true }
                    let gap = inside.count + e.gap
                    if gap == 0 { return !(e.counts || joinerChars.contains(edge)) }
                    if gap == 1, e.counts, inside.isEmpty || joinerChars.contains(inside[0]) { return false }
                    return true
                }
                // A single contiguous change: split at word boundaries, and every segment touched must be covered; merged changes (同艺千闻) must
                // still be covered whole
                var segments = [lo..<hi]
                if changed.count == 1 {
                    segments = []
                    var s0 = lo
                    for k in (lo + 1)..<max(lo + 1, hi) where breaks.contains(k) { segments.append(s0..<k); s0 = k }
                    segments.append(s0..<hi)
                }
                func covers(_ i: Int) -> Bool {
                    let tr = i..<(i + t.count)
                    let touched = segments.filter { $0.overlaps(tr) }
                    return !touched.isEmpty && touched.allSatisfy { i <= $0.lowerBound && i + t.count >= $0.upperBound }
                }
                return (0...max(0, toWords.count - t.count)).contains(where: { i in
                    covers(i) && i + t.count <= toWords.count && Array(toWords[i..<(i + t.count)]) == t
                        && !avoiding.contains { $0.overlaps(i..<(i + t.count)) }
                        && clear(edges?.left, inside: Array(toWords[0..<i]), edge: t[0])
                        && clear(edges?.right, inside: Array(toWords[(i + t.count)...]), edge: t[t.count - 1])
                })
            }
            guard fits(all, avoiding: []) || (!optional.isEmpty && !required.isEmpty && fits(required, avoiding: optional)) else { return false }
        }
        // Covers an unsure word (越 → 月 asks about "月", the model gives "月之暗面"), or is part of one.
        // Korean: one word is asked about (the joined, changed one); a model term adding a whole space-separated word
        // (라인프렌즈 → 라인프렌즈 스토어) isn't accepted
        let chunks = { (s: String) in s.split(whereSeparator: \.isWhitespace).count }
        let hangul = term.unicodeScalars.contains(where: isHangul)
        return asked.contains { u in
            let ut = tokens(u).map(\.text)
            if containsWords(ut, t) { return true }
            return containsWords(t, ut) && !(hangul && chunks(term) > chunks(u))
        }
    }

    /// Replacements whose fixed side is all of these aren't sent (STOP_EN / STOP_ZH from the evaluation)
    private static let stopWords: Set<String> = Set("""
        a an the to of and or is are was were be been it this that these those in on at for with by from as i you we they he she me my our your
        """.split(whereSeparator: \.isWhitespace).map(String.init)).union("的地得在再做作他她它们门是事有又一以已位为了着过吗呢吧啊么这那哪你我也都就还很不没把被给和与或而但".map(String.init))

    /// Characters the backend rejects: control characters, line / paragraph separators, bidi control characters (zero-width joiner is fine)
    private static func forbidden(_ u: Unicode.Scalar) -> Bool {
        if u.properties.generalCategory == .control || u.properties.generalCategory == .lineSeparator
            || u.properties.generalCategory == .paragraphSeparator { return true }
        return (0x202A...0x202E).contains(u.value) || (0x2066...0x2069).contains(u.value) || u.value == 0x200E || u.value == 0x200F || u.value == 0x061C
    }

    /// The range of the pasted sentences in baseline (as in corrections: each sentence is searched for from the end)
    static func dictatedSpan(baseline: String, speech: [String]) -> Range<String.Index>? {
        var lo: String.Index?, hi: String.Index?
        var upTo = baseline.endIndex
        for line in speech.reversed() where line.count >= 2 {
            guard let r = baseline.range(of: line, options: .backwards, range: baseline.startIndex..<upTo)
                ?? baseline.range(of: line, options: .backwards) else { continue }
            lo = min(lo ?? r.lowerBound, r.lowerBound)
            hi = max(hi ?? r.upperBound, r.upperBound)
            if r.lowerBound < upTo { upTo = r.lowerBound }
        }
        guard let lo, let hi, lo < hi else { return nil }
        return lo..<hi
    }

    /// How many times term appears in text as a whole word (compared on tokens: Wisp doesn't count inside Wispr)
    static func occurrences(of term: String, in text: String) -> Int {
        let t = tokens(term).map(\.text), s = tokens(text).map(\.text)
        guard !t.isEmpty, s.count >= t.count else { return 0 }
        var n = 0
        for i in 0...(s.count - t.count) where s[i] == t[0] && Array(s[i..<(i + t.count)]) == t { n += 1 }
        return n
    }

    /// CJK scripts (written without spaces between words)
    static func isCompact(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x3005, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true   // 3005: 々 (佐々木)
        default: return false
        }
    }

    // MARK: Diff

    /// Where two word sequences differ: each hunk is (original word range, edited word range); either side may be empty (pure deletion /
    /// insertion).
    /// nil if they differ too much (a lot left after removing the common start and end)
    static func hunks(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)]? {
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        let am = Array(a[p..<(a.count - s)]), bm = Array(b[p..<(b.count - s)])
        guard am.count + bm.count <= 3000 else { return nil }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in bm.difference(from: am) {
            switch change {
            case .remove(let o, _, _): removed.insert(o)
            case .insert(let o, _, _): inserted.insert(o)
            }
        }
        var out: [(Range<Int>, Range<Int>)] = []
        var i = 0, j = 0
        while i < am.count || j < bm.count {
            let i0 = i, j0 = j
            while i < am.count, removed.contains(i) { i += 1 }
            while j < bm.count, inserted.contains(j) { j += 1 }
            if i > i0 || j > j0 {
                out.append(((p + i0)..<(p + i), (p + j0)..<(p + j)))
            } else {
                i += 1; j += 1   // an unchanged pair
            }
        }
        return out
    }

    // MARK: Judging one change

    private struct Verdict { var term: String; var from: String; var sure: Bool; var modelOnly = false; var pairKeyed = false; var noModel = false }

    private static func judge(_ a: [Token], _ ra: Range<Int>, _ b: [Token], _ rb: Range<Int>, in final: String, baseline: String,
                              lines: LineCache) -> Verdict? {
        // Punctuation at the ends doesn't count ("JRM，" → "GLM。"); punctuation in the middle means the sentence structure changed
        var ra = ra, rb = rb
        while let f = ra.first, a[f].kind == .punct { ra = (f + 1)..<ra.upperBound }
        while let l = ra.last, a[l].kind == .punct { ra = ra.lowerBound..<l }
        while let f = rb.first, b[f].kind == .punct { rb = (f + 1)..<rb.upperBound }
        while let l = rb.last, b[l].kind == .punct { rb = rb.lowerBound..<l }
        guard !ra.isEmpty, !rb.isEmpty else { return nil }
        var old = Array(a[ra])
        guard !old.contains(where: { $0.kind == .punct }), !b[rb].contains(where: { $0.kind == .punct }) else { return nil }
        let oldWords = old.filter { $0.kind == .word }.count, oldHan = old.count - oldWords
        guard oldWords <= 4, oldHan <= 6 else { return nil }
        let newWords = b[rb].filter { $0.kind == .word }.count, newHan = rb.count - newWords
        if newWords > 0, newHan > 0 {
            // A few characters added next to the word while fixing it ("JRM 存档" → "GLM 的存档"): if the original is all Latin letters, only
            // look at the Latin part of the new side
            guard oldHan == 0 else { return nil }
            var lead = 0
            while b[rb.lowerBound + lead].kind == .word { lead += 1 }
            var trail = 0
            while b[rb.upperBound - 1 - trail].kind == .word { trail += 1 }
            if lead == newWords { rb = rb.lowerBound..<(rb.lowerBound + lead) }
            else if trail == newWords { rb = (rb.upperBound - trail)..<rb.upperBound }
            else { return nil }
        }
        // A trailing possessive 's (GLM's, JRM’s) isn't part of the word: learn GLM, not GLM's.
        // Only 's is trimmed: other contractions (don't, it'll) wouldn't be the same word once trimmed; an apostrophe near the start, as in
        // O'Brien, isn't a possessive
        var new = Array(b[rb])
        func possessive(_ x: inout [Token], in source: String) -> Bool {
            guard let t = x.last, t.kind == .word, t.text.count >= 3, t.text.hasSuffix("'s") || t.text.hasSuffix("’s") else { return false }
            let stem = String(t.text.dropLast(2))
            guard stem.contains(where: { (c: Character) in c.isLetter }) else { return false }
            x[x.count - 1] = Token(text: stem, range: t.range.lowerBound..<source.index(t.range.upperBound, offsetBy: -2), kind: .word)
            return true
        }
        let trimmed = [possessive(&old, in: baseline), possessive(&new, in: final)].contains(true)
        // Only 's added / removed (the CEO plan → the CEO's plan, Apple → Apple's), or 's replacing a character next to it
        // (iPhone 的 → iPhone's): once trimmed both sides match, or the fixed words were already there; no word changed, nothing learned
        if trimmed, old.map(\.text) == new.map(\.text) || containsWords(old.map(\.text), new.map(\.text)) { return nil }
        let from = old.map(\.text).joined(separator: " ")
        let term = String(final[new[0].range.lowerBound..<new[new.count - 1].range.upperBound])
        // Looks like a password, key or ID number: not learned, and not put on the "learn when seen again" list either (that list is stored
        // in plain text in settings)
        guard term.count <= 40, !term.contains(where: \.isNewline), !looksLikeSecret(term) else { return nil }
        if new[0].kind == .word {
            return judgeLatin(old: old, new: new, term: term, from: from, b: b, start: rb.lowerBound, in: final)
        }
        return judgeHan(old: old, new: new, from: from, in: final, baseline: baseline, lines: lines)
    }

    // MARK: Japanese and Korean

    /// A Japanese / Korean change to hand to the model (shared by corrections and modelPairs): original and fixed word ranges, the term to
    /// learn (the fixed stretch of text) and the original stretch
    struct KanaGroup {
        var ra: Range<Int>, rb: Range<Int>
        var term: String, from: String
    }

    /// At most this many Han / kana / Hangul characters per side when sent to the model (including surrounding unchanged characters;
    /// katakana and Korean words are longer than Han ones)
    static let kanaCap = 12

    /// Japanese / Korean changes: pronunciation can't be judged locally (katakana loanwords, okurigana, Korean homophones, Japanese kanji),
    /// so they go only to the model (modelOnly).
    /// - What counts: the change has Hangul; or the sentence is Japanese (isJapaneseText: judged on the pasted sentence, not on text the
    ///   user typed or emoticons) and the change has kana or is all Han; in a non-Japanese (Chinese) sentence, only changes to a kana word
    ///   itself (kana on both sides: ユニクル → ユニクロ). Changes without kana or Hangul are judged as Chinese / English as before.
    /// - Changes less than 2 characters apart in the same word are merged into one (ワイスパ → ウィスパー, メール → メッセージ), then
    ///   widened to the whole katakana word or Korean word (Hangul with no spaces around it, 카카오 독 → 카카오톡): never half a word.
    /// - Spaces removed in Korean (카카오 톡 → 카카오톡, 삼성 전자 서비스 → 삼성전자서비스) count as changes, merged within the same word;
    ///   when what follows the space is a particle, auxiliary verb or bound noun (슬랙 에, 보내 줘, 할 수), it's a spacing habit and
    ///   doesn't count.
    /// - Inserted characters: only inside a word (no space originally between the two neighbours), and only kana, Hangul or the
    ///   long-vowel mark; a lone inserted ー must follow katakana.
    /// - A change of only the trailing particle doesn't count (Korean: same stem, the trailing particle swapped, added or removed;
    ///   Japanese: what's swapped is a particle, after Han or katakana).
    /// - Kana → English (ちゃっとじーぴーてぃー → ChatGPT) counts too.
    /// claimed: these changes (indexes into hunks) belong to Japanese / Korean and aren't judged as Chinese / English; joins: how many
    /// spaces among them were removed
    static func kanaGroups(_ a: [Token], _ b: [Token], _ hs: [(Range<Int>, Range<Int>)], baseline: String, final: String,
                           inSpeech: [Bool], japanese: [Bool], clause: [Int]) -> (groups: [KanaGroup], claimed: Set<Int>, joins: Int) {
        // Unchanged words matched one to one: which original word word j of the fixed side is
        var bToA = [Int?](repeating: nil, count: b.count)
        do {
            var i = 0, j = 0
            for (ra, rb) in hs + [(a.count..<a.count, b.count..<b.count)] {
                while i < ra.lowerBound, j < rb.lowerBound { bToA[j] = i; i += 1; j += 1 }
                i = ra.upperBound; j = rb.upperBound
            }
        }
        struct Item { var ra: Range<Int>; var rb: Range<Int>; var hunk: Int?; var join: Bool }
        var items: [Item] = hs.enumerated().map { Item(ra: $1.0, rb: $1.1, hunk: $0, join: false) }
        // Removed spaces: only inside the pasted sentence (spacing changes in text the user typed don't count), and not spacing habits
        for (ai, bj) in spaceJoins(a, b, hs) where inSpeech[ai] && inSpeech[ai + 1] && !spacingHabit(a, ai) {
            items.append(Item(ra: ai..<(ai + 2), rb: bj..<(bj + 2), hunk: nil, join: true))
        }
        // What can merge into a Japanese / Korean change: changes with kana, Hangul or ー, removed spaces, and all-Han changes in a Japanese
        // sentence. Adjacent English or Chinese changes aren't merged in
        // (JRMのクラウド → GLMのクロード: GLM is judged as English as before, クロード goes to the model)
        func kanaish(_ it: Item) -> Bool {
            if it.join { return true }
            let toks = Array(a[it.ra]) + Array(b[it.rb])
            if toks.contains(where: { $0.text.unicodeScalars.contains { isKanaLetter($0) || isHangul($0) || $0.value == 0x30FC } }) { return true }
            return !it.ra.isEmpty && !it.rb.isEmpty && toks.allSatisfy({ $0.kind == .han && isHan($0.text) }) && japanese[it.ra.lowerBound]
        }
        items.sort { ($0.rb.lowerBound, $0.ra.lowerBound) < ($1.rb.lowerBound, $1.ra.lowerBound) }
        // Where each change spans on the fixed side (deletions: the end of the previous word)
        func end(_ it: Item) -> String.Index {
            if !it.rb.isEmpty { return b[it.rb.upperBound - 1].range.upperBound }
            return it.rb.lowerBound > 0 ? b[it.rb.lowerBound - 1].range.upperBound : final.startIndex
        }
        func start(_ it: Item) -> String.Index { it.rb.isEmpty ? end(it) : b[it.rb.lowerBound].range.lowerBound }
        var merged: [[Item]] = []
        for it in items {
            if let last = merged.last?.last, kanaish(last), kanaish(it) {
                let gapLo = last.rb.upperBound, gapHi = max(gapLo, it.rb.lowerBound)
                let lo = end(last), hi = start(it)
                if gapHi - gapLo <= 2, b[gapLo..<gapHi].allSatisfy(isLetterToken),
                   lo >= hi || !final[lo..<hi].contains(where: { $0.isWhitespace }) {
                    merged[merged.count - 1].append(it)
                    continue
                }
            }
            merged.append([it])
        }

        var groups: [KanaGroup] = [], claimed = Set<Int>(), joins = 0
        for g in merged {
            var i1 = g.map(\.ra.lowerBound).min()!, i2 = g.map(\.ra.upperBound).max()!
            var j1 = g.map(\.rb.lowerBound).min()!, j2 = g.map(\.rb.upperBound).max()!
            // Punctuation at the ends doesn't count
            while i1 < i2, a[i1].kind == .punct { i1 += 1 }
            while i2 > i1, a[i2 - 1].kind == .punct { i2 -= 1 }
            while j1 < j2, b[j1].kind == .punct { j1 += 1 }
            while j2 > j1, b[j2 - 1].kind == .punct { j2 -= 1 }
            let old = Array(a[i1..<i2]), new = Array(b[j1..<j2])
            let scalars = (old + new).flatMap { Array($0.text.unicodeScalars) }
            let hangul = scalars.contains(where: isHangul)
            let oldKana = old.contains { hasKanaLetter($0.text) }, newKana = new.contains { hasKanaLetter($0.text) }
            // Whether this change's clause is Japanese (insertions look at both neighbours, others only at themselves: a Japanese line before
            // doesn't affect Chinese at the start of this line)
            let lineJapanese = old.isEmpty ? ((i1 < a.count && japanese[i1]) || (i1 > 0 && japanese[i1 - 1])) : japanese[i1]
            let allHan = !old.isEmpty && !new.isEmpty && (old + new).allSatisfy { $0.kind == .han && isHan($0.text) }
            // Characters inserted inside or after a katakana word (ノション → ノーション, コンピュータ → コンピューター)
            let afterKatakana = old.isEmpty && i1 > 0 && isKatakanaWordToken(a[i1 - 1])
            let claim = hangul || (lineJapanese && (oldKana || newKana || allHan || afterKatakana))
                || (oldKana && newKana) || (afterKatakana && new.allSatisfy(isKatakanaWordToken))
            guard claim else { continue }
            claimed.formUnion(g.compactMap(\.hunk))
            joins += g.filter(\.join).count
            guard !new.isEmpty, !(old + new).contains(where: { $0.kind == .punct }) else { continue }   // deletions only don't count; punctuation inside means the sentence changed
            // Replaced with English (all English, or English plus kana: 明日の会議は → Meetingが): the original must be one word written in kana
            // or Hangul (ちゃっとじーぴーてぃー → ChatGPT) and not the whole clause (ありがとうございます → Thanks, 감사합니다 → Thanks replace
            // the whole sentence); replacing text containing Han, or a whole sentence, with English is a rewrite
            if new.contains(where: { $0.kind == .word }), !old.contains(where: { $0.kind == .word }),
               !isOneKanaWord(a, i1..<i2) || wholeClause(a, i1..<i2, clause: clause) { continue }
            if old.isEmpty {
                // Japanese insertions: only inside katakana words (ノション → ノーション, コンピュータ → コンピューター);
                // between hiragana and kanji the word boundaries can't be told (明日すぐ会議, 東京には), so they aren't sent
                if !hangul, !(afterKatakana && new.allSatisfy(isKatakanaWordToken)) { continue }
                // Insertions: inside a word (the two neighbours were adjacent and both in the pasted sentence), only kana, Hangul or the long-vowel
                // mark
                guard i1 > 0, i1 < a.count || afterKatakana, inSpeech[i1 - 1], i1 >= a.count || inSpeech[i1],
                      i1 >= a.count || a[i1 - 1].range.upperBound == a[i1].range.lowerBound,
                      // Still one word after the insertion (no spaces around it): 김민수에게 → 김민수 씨에게 adds a separate word
                      j1 > 0, b[j1 - 1].range.upperBound == b[j1].range.lowerBound,
                      j2 >= b.count || b[j2 - 1].range.upperBound == b[j2].range.lowerBound,
                      isLetterToken(a[i1 - 1]), i1 >= a.count || isLetterToken(a[i1]),
                      new.allSatisfy({ $0.kind == .han && $0.text.unicodeScalars.allSatisfy { isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) } })
                else { continue }
                if new.allSatisfy({ $0.text == "ー" }), !afterKatakana { continue }
            } else {
                guard (i1..<i2).allSatisfy({ inSpeech[$0] }) else { continue }
            }
            if particleSwap(old: old, new: new, b, j1, j2, final: final, hangul: hangul) { continue }
            // Widen to the whole word: a katakana word (consecutive katakana and ー), a Korean word (Hangul with no spaces around it on the fixed
            // side; on the original side it may span the removed spaces)
            let katakana = scalars.contains(where: isKatakanaLetter) || afterKatakana
            if katakana || hangul {
                let fits = { (t: Token) in katakana ? isKatakanaWordToken(t) : isHangulToken(t) }
                while j1 > 0, i1 > 0, bToA[j1 - 1] == i1 - 1, inSpeech[i1 - 1], fits(b[j1 - 1]), b[j1 - 1].range.upperBound == b[j1].range.lowerBound,
                      hangul || a[i1 - 1].range.upperBound == (i1 < a.count ? a[i1].range.lowerBound : a[i1 - 1].range.upperBound) {
                    i1 -= 1; j1 -= 1
                }
                while j2 < b.count, i2 < a.count, bToA[j2] == i2, inSpeech[i2], fits(b[j2]), b[j2 - 1].range.upperBound == b[j2].range.lowerBound,
                      hangul || i2 == 0 || a[i2 - 1].range.upperBound == a[i2].range.lowerBound {
                    i2 += 1; j2 += 1
                }
            }
            let o = Array(a[i1..<i2]), n = Array(b[j1..<j2])
            guard o.filter({ $0.kind == .han }).count <= kanaCap, n.filter({ $0.kind == .han }).count <= kanaCap,
                  o.filter({ $0.kind == .word }).count <= 3, n.filter({ $0.kind == .word }).count <= 3,
                  (i1..<i2).allSatisfy({ inSpeech[$0] }) else { continue }
            let term = String(final[n[0].range.lowerBound..<n[n.count - 1].range.upperBound])
            let from = o.isEmpty ? "" : String(baseline[o[0].range.lowerBound..<o[o.count - 1].range.upperBound])
            guard term.count <= 40, !term.contains(where: \.isNewline), !looksLikeSecret(term),
                  !n.contains(where: { $0.kind == .word && isDigitRun($0.text) }),
                  n.contains(where: { $0.kind == .han }) || term.contains(where: \.isLetter) else { continue }
            groups.append(KanaGroup(ra: i1..<i2, rb: j1..<j2, term: term, from: from))
        }
        return (groups, claimed, joins)
    }

    /// Only the trailing particle changed (a grammar fix, not a misheard word):
    /// Korean: the fixed word (Hangul with no spaces around it) and the word before the edit are the same once trailing particles are
    /// stripped (자료를 → 자료도, 회의는 → 회의가, 학교에서 → 학교에게, 학교 → 학교에); changes inside a word don't count
    /// (배달이민족 → 배달의민족, 정이선 → 정의선).
    /// Japanese: what was swapped, added or removed is all particles, after Han or katakana (資料が → 資料を, 資料送って → 資料を送って);
    /// after hiragana it's inside a word (ちいがわ → ちいかわ)
    private static func particleSwap(old: [Token], new: [Token], _ b: [Token], _ j1: Int, _ j2: Int, final: String, hangul: Bool) -> Bool {
        let oldText = old.map(\.text).joined(), newText = new.map(\.text).joined()
        if hangul {
            guard j1 < j2 else { return false }
            var lo = b[j1].range.lowerBound, hi = b[j2 - 1].range.upperBound
            while lo > final.startIndex, let u = final[final.index(before: lo)].unicodeScalars.first, isHangul(u) { lo = final.index(before: lo) }
            while hi < final.endIndex, let u = final[hi].unicodeScalars.first, isHangul(u) { hi = final.index(after: hi) }
            let prefix = String(final[lo..<b[j1].range.lowerBound]), suffix = String(final[b[j2 - 1].range.upperBound..<hi])
            let newWord = prefix + newText + suffix, oldWord = prefix + oldText + suffix
            if koParticleSet.contains(newWord) && koParticleSet.contains(oldWord) { return true }
            func split(_ w: String) -> (stem: String, particle: String) {
                for p in koParticles where w.hasSuffix(p) && w.count > p.count { return (String(w.dropLast(p.count)), p) }
                return (w, "")
            }
            let o = split(oldWord), n = split(newWord)
            return o.stem == n.stem && o.particle != n.particle
        }
        guard oldText.isEmpty || jaParticles.contains(oldText), newText.isEmpty || jaParticles.contains(newText), oldText != newText,
              j1 > 0, b[j1 - 1].range.upperBound == (j1 < b.count ? b[j1].range.lowerBound : final.endIndex) || j1 == j2,
              let prev = b[j1 - 1].text.unicodeScalars.last else { return false }
        return isHanScalar(prev) || isKatakanaLetter(prev) || prev.value == 0x30FC
    }

    /// Japanese particles
    private static let jaParticles: Set<String> = Set("""
        は が を に で と も の へ や か ね よ から まで より ので けど って だけ など には では とは にも でも へは
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// Korean particles (longest first: the long ones are stripped first)
    private static let koParticles: [String] = """
        에서는 에게서 으로는 에서도 이랑 하고 한테 에서 에게 께서 으로 까지 부터 처럼 보다 마다 밖에 이나 에는 에도 로는
        을 를 이 가 은 는 도 에 의 로 와 과 랑 만 께 나
        """.split(whereSeparator: \.isWhitespace).map(String.init).sorted { $0.count > $1.count }
    private static let koParticleSet = Set(koParticles)
    /// Whether a removed space is a spacing habit rather than writing a name or product name together (카카오 톡 → 카카오톡). macOS's
    /// NLTagger doesn't tag parts of speech or names in Korean (only Language / Script / TokenType), so this goes by the closed word
    /// classes of Korean grammar: the part after the space, with trailing particles stripped,
    /// - leaves nothing (just a particle: 슬랙 에);
    /// - is a bound noun or counter (할 수, 한 번, 세 개);
    /// - is a form of an auxiliary verb, 하다 / 되다, 이다, 있다 / 없다 (보내 줘, 영화 보자, 정리 하면, 운동 했는데, 보내 드릴게요, 하고 싶어,
    ///   학생 입니다);
    /// - ends in a verb / adjective ending of two or more characters (먹었어, 좋습니다, 갔는데);
    /// or the part before the space is a numeral or demonstrative determiner (한 번, 세 개, 이 사람). Names and product names are
    /// "noun + noun", not in these classes, so the model is still asked.
    /// Misses (not asked: learns less, never wrongly): a name whose second part happens to be a particle or bound noun (제주 도, 삼다 수);
    /// asks needlessly: main verbs (밥 먹자: the model says not to learn)
    private static func spacingHabit(_ a: [Token], _ ai: Int) -> Bool {
        var k = ai + 1, right = ""
        while k < a.count, isHangulToken(a[k]), k == ai + 1 || a[k - 1].range.upperBound == a[k].range.lowerBound { right += a[k].text; k += 1 }
        var l = ai, left = ""
        while l >= 0, isHangulToken(a[l]), l == ai || a[l].range.upperBound == a[l + 1].range.lowerBound { left = a[l].text + left; l -= 1 }
        if koDeterminers.contains(left) { return true }
        // Strip trailing particles layer by layer (제주 도에: 도에 → 도 → also a particle, nothing left)
        var stem = right
        for _ in 0..<3 {
            if koParticleSet.contains(stem) { stem = ""; break }
            guard let p = koParticles.first(where: { stem.hasSuffix($0) && stem.count > $0.count }) else { break }
            if koBoundNouns.contains(stem) { break }
            stem = String(stem.dropLast(p.count))
        }
        if stem.isEmpty || koBoundNouns.contains(stem) || koBoundNouns.contains(right) { return true }
        if koPredicateStems.contains(where: { stem.hasPrefix($0) }) && stem.count <= 4 { return true }
        return stem.count >= 2 && koEndings.contains(where: { stem.hasSuffix($0) && stem.count > $0.count })
    }
    /// Numerals and demonstrative determiners (written apart from a following counter or noun)
    private static let koDeterminers: Set<String> = Set("한 두 세 네 몇 다섯 여섯 일곱 여덟 아홉 열 스무 첫 이 그 저 이런 그런 저런 어떤 무슨 모든 각 온 새 헌".split(separator: " ").map(String.init))
    /// Bound nouns and counters
    private static let koBoundNouns: Set<String> = Set("""
        수 것 거 게 때 데 줄 뿐 번 개 명 분 시 살 장 잔 권 대 등 중 쪽 편 적 채 만큼 대로 정도 동안 다음 뒤 앞 위 안 밖 마리 가지 번째 개월 년 달 주 일
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// Beginnings of auxiliary verbs and of 하다 / 되다, 이다, 있다 / 없다 forms (followed by at most three more characters)
    private static let koPredicateStems: [String] = """
        하 해 했 할 한 합 되 돼 됐 될 된 됩 입니 이에 이었 이야 있 없 싶 드리 드릴 드려 드렸 드립 주세 주고 주면 줘 줄게 줄래 줬 줍 주시 주십 봐 볼게 볼래 봤 봅 보세 보고 보면 보자 보시 보십
        놓 놔 놨 둬 두고 버리 버려 버렸 같
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    /// Verb / adjective endings of two or more characters (one-character ones like 다, 요, 자 are common in names too, 요기요, 전자, so
    /// they aren't used)
    private static let koEndings: [String] = """
        습니다 니다 어요 아요 여요 해요 세요 네요 지요 는데 은데 던데 지만 려고 면서 니까 어서 아서 해서 게요 을게 래요 을래 겠다 었다 았다 였다 했다
        었어 았어 였어 했어 거든 잖아 는다 군요 더라
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    /// Whether a[r] is all of its clause (punctuation aside)
    static func wholeClause(_ a: [Token], _ r: Range<Int>, clause: [Int]) -> Bool {
        guard !r.isEmpty, r.upperBound <= a.count, clause[r.lowerBound] >= 0 else { return false }
        let c = clause[r.lowerBound]
        return a.indices.allSatisfy { k in r.contains(k) || clause[k] != c || a[k].kind == .punct }
    }

    /// One word written in kana or Hangul (no spaces inside; only kana letters, ー and Hangul)
    static func isOneKanaWord(_ a: [Token], _ r: Range<Int>) -> Bool {
        guard !r.isEmpty, r.upperBound <= a.count else { return false }
        return r.allSatisfy { k in
            a[k].kind == .han && a[k].text.unicodeScalars.allSatisfy { isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) }
                && (k == r.lowerBound || a[k - 1].range.upperBound == a[k].range.lowerBound)
        }
    }

    /// Kana letters (hiragana, katakana; symbols like ・ ー ゛ don't count)
    static func isKanaLetter(_ u: Unicode.Scalar) -> Bool { (0x3041...0x3096).contains(u.value) || (0x30A1...0x30FA).contains(u.value) }
    static func isHiragana(_ u: Unicode.Scalar) -> Bool { (0x3041...0x3096).contains(u.value) }
    static func isKatakanaLetter(_ u: Unicode.Scalar) -> Bool { (0x30A1...0x30FA).contains(u.value) }
    static func isHangul(_ u: Unicode.Scalar) -> Bool { (0xAC00...0xD7AF).contains(u.value) }
    static func hasKanaLetter(_ s: String) -> Bool { s.unicodeScalars.contains(where: isKanaLetter) }
    /// Han characters (including 々)
    static func isHanScalar(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x3005, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }
    /// One letter: Han, a kana letter, the long-vowel mark ー, Hangul (interpuncts like ・ and punctuation don't count)
    static func isLetterToken(_ t: Token) -> Bool {
        t.kind == .han && t.text.unicodeScalars.allSatisfy { isHanScalar($0) || isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) }
    }
    private static func isKatakanaWordToken(_ t: Token) -> Bool {
        t.kind == .han && t.text.unicodeScalars.allSatisfy { isKatakanaLetter($0) || $0.value == 0x30FC }
    }
    private static func isHangulToken(_ t: Token) -> Bool { t.kind == .han && t.text.unicodeScalars.allSatisfy(isHangul) }
    /// Interpuncts (克里斯・哥伦布): surrounding characters aren't taken across them
    static func isDot(_ t: Token) -> Bool { t.text == "・" || t.text == "゠" }

    /// What kind a clause is (clauses split at full stops, commas, enumeration commas and quotes): one with characters only Chinese uses
    /// (simplified characters and Chinese function words: 们, 这, 说, 你, 她, 吗, 欢…, not used in Japanese shinjitai) is Chinese; one with
    /// hiragana is Japanese; one with neither (only Han: 斉藤部長, 日系新聞) follows the other clauses of the same sentence: if they have
    /// Japanese and no Chinese, it counts as Japanese.
    /// A lone sentence-final particle at the end of a clause (好的ね, 真的の) doesn't count as hiragana: Chinese chat often writes it that
    /// way. Japanese quoted in a Chinese sentence (她说了一句ありがとう), a stray "の" (这个の用法), katakana brand names, ー and ・ don't make
    /// it Japanese; Han-heavy Japanese (株式会社日系新聞社の記者) does
    enum ClauseKind { case japanese, chinese, neutral }
    static func clauseKind(_ s: Substring) -> ClauseKind {
        var hira: [Unicode.Scalar] = [], last: Unicode.Scalar?
        for u in s.unicodeScalars where !u.properties.isWhitespace {
            if chineseOnly.contains(u) { return .chinese }
            if isHiragana(u) { hira.append(u) }
            last = u
        }
        if hira.count == 1, let l = last, l == hira[0], "ねよなわのかさぞぜ".unicodeScalars.contains(l) { return .neutral }
        return hira.isEmpty ? .neutral : .japanese
    }
    static func isJapaneseText(_ s: String) -> Bool { clauseKind(s[...]) == .japanese }
    /// Characters only Chinese uses: common simplified characters (differing from Japanese shinjitai), Chinese function words, and
    /// characters common in Traditional Chinese but not used in Japanese.
    /// Each was checked against common Japanese words (后, 應, 學, 會, 這 appear in 皇后, 慶應, 國學院, 會津, 這う; 喝, 吃, 聊 in 恐喝,
    /// 吃音, 聊か: all left out)
    private static let chineseOnly: Set<Unicode.Scalar> = Set("""
        们这么吗呢吧啊呀嘛哦嗯啥咱你她很跟说话还给让对为时过个现发经动问题样开关车东应该专业门见长头实谱种习书买卖读认识记讲谢请访试课词语论设计订许诉证评议调谈谁员质赞费购贵资账货贴钱银铁错键锁镜页顺预领颜风飞饭馆马鸟鱼龙齐历场报处备复导层岁带帮广张录态总战户换无显杂权极构标树档气汉济测热爱环电简线结统继续网联听脑节药虽视觉贝负财转软输边运进选递适邮钟间闻阅队阶际难须频驾验
        师欢您从两儿几怎哪啦哈码鸡汤块亿
        們麼嗎說沒讓對發經樣關專實來裡
        """.unicodeScalars.filter { !$0.properties.isWhitespace })
    /// Characters that split a sentence into clauses
    private static let clauseBreaks: Set<Character> = Set("。．.！!？?，,、；;：:\n「」『』“”\"()（）【】")

    /// For each word: whether it's in the pasted sentences (searched from the end: if the field already has an identical sentence earlier,
    /// the one just pasted is the later one), whether its clause is Japanese (clauseKind; Han-only clauses follow the other clauses of the
    /// same sentence), and which clause it's in (-1 if not in the pasted text)
    static func speechMarks(_ a: [Token], baseline: String, speech: [String]) -> (inSpeech: [Bool], japanese: [Bool], clause: [Int]) {
        var inSpeech = [Bool](repeating: false, count: a.count), japanese = inSpeech
        var clauseOf = [Int](repeating: -1, count: a.count), nextClause = 0
        var upTo = baseline.endIndex
        for line in speech.reversed() where line.count >= 2 {
            guard let r = baseline.range(of: line, options: .backwards, range: baseline.startIndex..<upTo)
                ?? baseline.range(of: line, options: .backwards) else { continue }
            // Clause by clause
            var clauses: [(range: Range<String.Index>, kind: ClauseKind)] = []
            var lo = r.lowerBound, i = r.lowerBound
            while i <= r.upperBound {
                if i == r.upperBound || clauseBreaks.contains(baseline[i]) {
                    clauses.append((lo..<i, clauseKind(baseline[lo..<i])))
                    if i == r.upperBound { break }
                    lo = baseline.index(after: i)
                }
                i = baseline.index(after: i)
            }
            let lineJapanese = clauses.contains { $0.kind == .japanese } && !clauses.contains { $0.kind == .chinese }
            for (k, t) in a.enumerated() where t.range.lowerBound >= r.lowerBound && t.range.upperBound <= r.upperBound {
                inSpeech[k] = true
                if let c = clauses.firstIndex(where: { $0.range.contains(t.range.lowerBound) }) {
                    clauseOf[k] = nextClause + c
                    if clauses[c].kind == .japanese || (clauses[c].kind == .neutral && lineJapanese) { japanese[k] = true }
                }
            }
            nextClause += clauses.count
            if r.lowerBound < upTo { upTo = r.lowerBound }
        }
        return (inSpeech, japanese, clauseOf)
    }

    /// Where a space was removed in Korean: in the unchanged stretches, two Hangul characters that had a space between them now touch.
    /// Returns (index of the left character before, index of the left character now)
    static func spaceJoins(_ a: [Token], _ b: [Token], _ hs: [(Range<Int>, Range<Int>)]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0, j = 0
        func scan(until ai: Int) {
            // a[i..<ai] and b[j..<…] match one to one (an unchanged stretch)
            while i + 1 < ai, j + 1 < b.count {
                if isHangulToken(a[i]), isHangulToken(a[i + 1]), a[i].range.upperBound < a[i + 1].range.lowerBound,
                   b[j].range.upperBound == b[j + 1].range.lowerBound {
                    out.append((i, j))
                }
                i += 1; j += 1
            }
        }
        for (ra, rb) in hs {
            scan(until: ra.lowerBound)
            i = ra.upperBound; j = rb.upperBound
        }
        scan(until: a.count)
        return out
    }

    /// A model term followed by an honorific (斎藤さん, 김민수 씨): trim it and learn the name itself. from, to: the pair that was sent.
    /// Rules (no word lists):
    /// - the pair must have kana or Hangul (in Chinese, "君" and "様" are part of the name: 王昭君, 邓丽君);
    /// - the honorific was newly added by the user (not in from): if from already has the bare name, return the bare name (it's in from,
    ///   so it gets rejected when terms are accepted: the user only added an honorific, 斎藤に → 斎藤さんに); otherwise return it unchanged;
    /// - Korean 씨 and 님 are separated from the name by a space (김민수 씨, 박지성 님, written as bound nouns); written together they're
    ///   words (선생님, 고객님, 아저씨) and aren't trimmed;
    /// - Japanese: at least 2 characters left after trimming, with Han or katakana in them (names: 斎藤, トム), not starting with お / ご
    ///   (お父さん, お客様, ご主人様 are words);
    ///   "君" is trimmed only after kana (トム君; after Han, as in 王昭君, it may be part of the name).
    ///   One character left (奥さん, 赤ちゃん, 王様, 模様; also one-character surnames like 森さん) or hiragana only (みなさん): not trimmed
    static func trimHonorific(_ term: String, from: String, to: String) -> String {
        guard (from + to).unicodeScalars.contains(where: { isKanaLetter($0) || isHangul($0) }) else { return term }
        for h in ["さん", "さま", "様", "くん", "君", "ちゃん", "씨", "님"] where term.hasSuffix(h) {
            let raw = String(term.dropLast(h.count)), stem = raw.trimmingCharacters(in: .whitespaces)
            guard !stem.isEmpty else { return term }
            if !from.contains(h) { return from.contains(stem) ? stem : term }
            if h == "씨" || h == "님" { return raw.last?.isWhitespace == true ? stem : term }
            guard stem.count >= 2, stem.unicodeScalars.contains(where: { isHanScalar($0) || isKatakanaLetter($0) }),
                  !stem.hasPrefix("お"), !stem.hasPrefix("ご") else { return term }
            // 君: after Han it may be part of the name (王昭君 mentioned in a Japanese sentence), so it's only trimmed after kana (トム君)
            if h == "君", !(stem.unicodeScalars.last.map(isKanaLetter) ?? false) { return term }
            return stem
        }
        return term
    }

    /// Latin-script words (GLM, Wispr Flow, Claude Code)
    private static func judgeLatin(old: [Token], new: [Token], term: String, from: String, b: [Token], start: Int, in final: String) -> Verdict? {
        guard new.count <= 3, term.contains(where: \.isLetter) else { return nil }
        // Stretched words (coool, SOOOO) aren't words
        guard !new.contains(where: { hasStretchedLetter($0.text) }) else { return nil }
        let oldText = old.map(\.text).joined()
        let oldKey = soundKey(oldText), newKey = soundKey(term)
        guard !newKey.isEmpty, !oldKey.isEmpty else { return nil }
        let line = lineAround(new[0].range.lowerBound, in: final)
        let langs = spellLanguages(for: final[line])
        let lineHasHan = final[line].contains(where: isCompact)
        let atStart = startsSentence(b, start, in: final)
        // The fix is deliberately written like a proper noun: all caps (lead → LED, cause → COS), or capitalized / with inner capitals
        // mid-sentence (names like feed → Fed, Run → Ran). Then spoken contractions, irregular forms and doubled consonants aren't considered
        // (the old s es ed ing still apply)
        let styled = isAllCaps(term) || new.enumerated().contains { n, t in
            (n > 0 || !atStart) && (isCapitalized(t.text) || hasInnerCapital(t.text))
        }
        // The fix is all spoken contractions (want to → wanna, gon na → gonna, let me → lemme): a colloquial spelling, not a new word
        // (the spell checker mostly doesn't know them, so they used to be treated as "unsure" and sent to the model, or learned the second time)
        if !styled, new.allSatisfy({ colloquialForms.contains($0.text.lowercased().replacingOccurrences(of: "’", with: "'")) }) { return nil }
        // An ordinary English word changed to a common acronym spelled with other letters, or its plural (lead → LED, leads → LEDs): a
        // different word, not a misrecognition; neither learned nor asked about.
        // Case-only changes (ceo → CEO, aws → AWS, Ids → IDs) are still learned as below: the user is teaching the recognizer to capitalize
        // the acronym.
        // If the original is already an acronym (CPU → GPU, PDF → PNG), also as before: maybe one misheard letter, remembered first
        if !isAllCaps(oldText), old.count == 1, new.count == 1, oldKey != newKey, isCommonAcronym(new[0].text),
           !commonAcronyms.contains(oldKey), isKnownWord(oldText.lowercased(), ["en"]) { return nil }
        // An English name changed to another common spelling (Steven → Stephen, Sara → Sarah, John → Jon, Sofia → Sophia): sounds the same
        // (nameKey), spelled similarly, and the fix is a name in the dictionary (known only capitalized, not lowercase). Both spellings are
        // common, and one fix doesn't say which one this person uses, so don't force one: not learned on the spot and the model isn't asked;
        // learned when the same pair (original, fixed) shows up a second time (Outcome.pairKeyed).
        // The same at the start, middle or end of a sentence (it used to rely on the system recognizing a name, which failed in other
        // positions).
        // Fixes the dictionary doesn't know (Rose → Roz, Jake → Jaik) don't take this path and still go to the model.
        // English dictionary only: both sides are names in the English dictionary (known only capitalized, not lowercase). Not when the
        // original is an ordinary word (Cloud → Claude is a name heard as an ordinary word, learned as below; so are Mark → Marc, Rob → Robb),
        // nor when the original isn't in the dictionary (Pariss → Paris is a typo of a well-known name); nor when another language's
        // dictionary for this line knows it (German nouns are capitalized too: Fater → Vater, Hause → Haus).
        // Both sides three or more letters, letters only (not I'm → Im, Cc → Ck); not weekdays, months or holidays (Mundy → Monday,
        // Christmass → Christmas)
        let w0 = old.count == 1 ? old[0].text : "", w1 = new.count == 1 ? new[0].text : ""
        if let langs, w0.count >= 3, w1.count >= 3, w0.allSatisfy(\.isLetter), w1.allSatisfy(\.isLetter), isCapitalized(w0), isCapitalized(w1),
           !calendarWords.contains(w1.lowercased()), !holidays.contains(w1.lowercased()),
           nameKey(w0) == nameKey(w1), similar(oldKey, newKey, acronym: false),
           isKnownWord(w0, ["en"]), !isKnownWord(w0.lowercased(), ["en"]), isKnownWord(w1, ["en"]), !isKnownWord(w1.lowercased(), ["en"]),
           !isKnownWord(w1, langs.filter { !$0.hasPrefix("en") }) {
            return Verdict(term: term, from: from, sure: false, pairKeyed: true, noModel: true)
        }
        if oldKey == newKey {
            // Only case / spaces changed: the new spelling must clearly look like a proper noun (glm → GLM, Open AI → OpenAI, github → GitHub,
            // k 8 s → k8s, fig ma → Figma); things like "the → The" or "not → NOT" aren't learned. An ordinary word deliberately capitalized in
            // the middle of a Chinese sentence (cursor → Cursor): remembered first
            let joined = new.count < old.count
            var shaped = false, deliberate = false, modelOnly = false
            for t in new {
                let w = t.text
                if isCodeIdentifier(w) {
                    deliberate = true   // getUserById: a code identifier, unsure (it used to be learned directly: the only wrong one among the sure ones)
                } else if hasInnerCapital(w) {
                    shaped = true
                } else if isAllCaps(w), w.count >= 3, !isKnownWord(w.lowercased(), langs) {
                    shaped = true
                } else if joined, hasLetterAndDigit(w) {
                    shaped = true
                } else if isCapitalized(w), w.count >= 3 {
                    if joined, !isKnownWord(w, langs) { shaped = true }
                    else if lineHasHan, isRareWord(w) { shaped = true }          // claude → Claude
                    else if lineHasHan, !atStart { deliberate = true }           // cursor → Cursor
                } else if joined, w.count >= 3, !w.contains(where: \.isUppercase), old.allSatisfy({ $0.kind == .word }), !isKnownWord(w, langs) {
                    // Several words joined into one unknown all-lowercase word (red is → redis, F F Mpeg → ffmpeg): used to be dropped, now unsure and
                    // sent to the model (learning them directly would also learn a lot → alot, hot fix → hotfix)
                    modelOnly = true
                }
            }
            if shaped { return Verdict(term: term, from: from, sure: true) }
            if modelOnly, !deliberate { return Verdict(term: term, from: from, sure: false, modelOnly: true) }
            return deliberate ? Verdict(term: term, from: from, sure: false) : nil
        }
        if oldKey.contains(where: \.isNumber), newKey.contains(where: \.isNumber) {
            // Digits on both sides. The number changed (Q3 → Q4, v1.2 → v1.3), or it's "number + unit" (10am → 10pm, 20MB → 20GB): the number or
            // unit changed, not a word
            let sameDigits = oldKey.filter(\.isNumber) == newKey.filter(\.isNumber)
            guard sameDigits, let first = term.first, !first.isNumber else { return nil }
            // Same number, different letters (JRM-4 → GLM-4, Kwen3 → Qwen3): judged on the letters, and the whole spelling with digits is
            // learned. Too few letters (B2B → B2C): not learned
            let oldLetters = oldKey.filter(\.isLetter), newLetters = newKey.filter(\.isLetter)
            guard oldLetters.count >= 3, newLetters.count >= 3 else { return nil }
            let caps = term.filter(\.isLetter).allSatisfy(\.isUppercase)
            let like = similar(oldLetters, newLetters, acronym: caps) && !(caps && commonAcronyms.contains(oldLetters))
            return Verdict(term: term, from: from, sure: like)
        }
        // Only an ending added or removed (Config → Configs, Todo → Todos, HTTP → HTTPS), an irregular form swapped (ran → run,
        // children → child), or a doubled consonant (stopped → stop, running → run): not a different word
        if isInflection(oldKey, newKey, irregular: !styled) { return nil }
        // Same before the hyphen, only the part after it changed (USB-A → USB-C): a model variant changed, not a word
        if let o = oldText.lastIndex(of: "-"), let n = term.lastIndex(of: "-"),
           oldText[..<o].lowercased() == term[..<n].lowercased() { return nil }
        var strong = false   // looks like a proper noun
        var weak = false     // not enough evidence: remember it, learn when seen again
        for (n, t) in new.enumerated() {
            let w = t.text
            if calendarWords.contains(w.lowercased()) { continue }   // weekdays, months: just a different day
            if isCodeIdentifier(w) { weak = true; continue }   // getUserById: unsure
            if hasInnerCapital(w) || (isAllCaps(w) && w.count >= 2) || hasLetterAndDigit(w) { strong = true; continue }
            let unknown = w.count >= 3 && w.allSatisfy(\.isLetter) && !isKnownWord(w, langs)
            if isCapitalized(w), w.count >= 3 {
                // Capitalized: counts as a proper noun if the spell checker doesn't know it (Wispr, Vercel), or if it's not at the start of a sentence
                // and the system recognizes it as a name.
                // In a Chinese sentence: words that aren't common English words (Claude, Typeless, Gemini) count as proper nouns; common words (Modal,
                // Preview, Bot, Cursor) and weekdays / months are only "not enough evidence": transcription itself capitalizes ordinary English words
                // too (Boat, Tablet, Model), so capitals alone aren't enough
                let inSentence = n > 0 || !atStart
                if unknown, !lineHasHan, !inSentence { weak = true }   // the start of an English sentence is capitalized anyway: maybe just a typo (Their → Theyre)
                else if unknown || (inSentence && isName(t.range, in: final, line: line)) { strong = true }
                else if lineHasHan { if isRareWord(w) { strong = true } else { weak = true } }
            } else if unknown {
                weak = true   // a lowercase word the spell checker doesn't know: could also be a typo or half typed
            }
        }
        guard strong || weak else { return nil }
        let acronym = isAllCaps(term) && term.allSatisfy(\.isLetter) && oldText.allSatisfy(\.isLetter)
        var sure = strong && similar(oldKey, newKey, acronym: acronym)
        // The original is a well-known acronym (CPU, PDF, CEO): transcription most likely got it right and the user changed their mind
        if acronym, commonAcronyms.contains(oldKey) { sure = false }
        return Verdict(term: term, from: from, sure: sure)
    }

    /// Holidays (lowercase): the dictionary also knows them only capitalized, but they aren't names (Christmass → Christmas isn't learned
    /// as a name spelling)
    private static let holidays: Set<String> = ["christmas", "easter", "halloween", "thanksgiving", "hanukkah", "ramadan", "diwali",
                                                "passover", "valentine", "valentines", "xmas", "lent", "advent", "pentecost", "eid"]

    /// A common acronym (CEO, LED) or its plural (LEDs, CPUs): all the capital letters present, and in commonAcronyms
    static func isCommonAcronym(_ w: String) -> Bool {
        let stem = w.hasSuffix("s") && w.dropLast().allSatisfy(\.isUppercase) ? String(w.dropLast()) : w
        return stem.count >= 2 && stem.allSatisfy { $0.isUppercase && $0.isLetter } && commonAcronyms.contains(stem.lowercased())
    }

    /// How an English name sounds (to compare different spellings of the same name: Steven / Stephen → stfn, Sara / Sarah → sr,
    /// Mark / Marc → mrk).
    /// A few Metaphone rules: ph → f, ck / q → k, c → s before e i y and k otherwise, z → s, v → f, x → ks, th is one sound;
    /// vowels after the first letter (y counts as a vowel) and h, w not before a vowel are dropped, and repeats collapsed to one
    static func nameKey(_ w: String) -> String {
        var s = w.lowercased()
        for (a, b) in [("ph", "f"), ("ck", "k"), ("th", "0"), ("q", "k"), ("x", "ks"), ("z", "s"), ("v", "f")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        let c = Array(s)
        var out: [Character] = []
        for (i, ch) in c.enumerated() {
            guard ch.isLetter || ch == "0" else { continue }
            let next: Character? = i + 1 < c.count ? c[i + 1] : nil
            var m = ch
            if ch == "c" { m = next.map { "eiy".contains($0) } == true ? "s" : "k" }
            if "aeiouy".contains(m), i > 0 { continue }
            if "hw".contains(m), i > 0, !(next.map { "aeiou".contains($0) } ?? false) { continue }
            if out.last != m { out.append(m) }
        }
        return String(out)
    }

    /// Common acronyms (lowercase): transcription gets them right, so changing one to another acronym is most likely a change of mind
    private static let commonAcronyms: Set<String> = Set("""
        cpu gpu ram rom ssd hdd usb lan wan vpn vpc dns cdn ssh sso ftp tcp udp rpc ip id ui ux qa pr mr pm hr ai ml llm gpt api sdk jdk
        cli gui ide url uri pdf png jpg gif svg csv xml json html css sql http https aws gcp ios mac pc tv dvd cd os db vm ci kb mb gb tb
        jwt ocr tts asr nlp rag etl iot nfc gps lcd led hdmi nas qps tps mvp mvc ctr cvr gmv gmt dau mau arr mrr crm erp seo poc prd sop vip
        ceo cto cfo coo cmo vp okr kpi roi b2b b2c faq diy eta fyi asap usa uk eu un nba nfl bbc cnn fbi cia nasa mba phd rpg bi ar vr
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Whether a and b (soundKey: lowercase, letters and digits only) are forms of the same English word:
    /// - an ending s es ed ing added / removed (Config → Configs, HTTP → HTTPS; the original rule);
    /// - a "consonant + vowel + consonant" ending doubling its last consonant before ed ing (stop → stopped, run → running; not er:
    ///   run → runner, plan → planner are other words);
    /// - a final e dropped before ed ing, or d added (make → making, use → used); a final y becoming ies ied (city → cities, try → tried);
    /// - irregular verbs and plurals (ran → run, went → go, children → child), see irregularForms.
    /// With irregular false only the first rule applies (the original one): the fix is deliberately written like a proper noun (LED, Fed,
    /// Ran), see styled in judgeLatin
    static func isInflection(_ a: String, _ b: String, irregular: Bool = true) -> Bool {
        guard a != b else { return false }
        for (base, form) in [(a, b), (b, a)] {
            for suffix in ["s", "es", "ed", "ing"] where form == base + suffix { return true }
            guard irregular else { continue }
            // Double only after a "consonant + vowel + consonant" ending (stop, run, plan; add → added isn't doubled)
            let l = Array(base)
            if l.count >= 3, !"aeiouwxy".contains(l[l.count - 1]), "aeiou".contains(l[l.count - 2]), !"aeiou".contains(l[l.count - 3]) {
                for suffix in ["ed", "ing"] where form == base + String(l[l.count - 1]) + suffix { return true }
            }
            if base.count >= 3, base.hasSuffix("e") {
                if form == base + "d" { return true }
                for suffix in ["ing", "ed"] where form == String(base.dropLast()) + suffix { return true }
            }
            if base.count >= 3, base.hasSuffix("y") {
                for suffix in ["ies", "ied"] where form == String(base.dropLast()) + suffix { return true }
            }
        }
        guard irregular else { return false }
        return irregularForms[a].map { !$0.isDisjoint(with: irregularForms[b] ?? []) } ?? false
    }

    /// Common irregular verbs and noun plurals: each line holds the forms of one word (a form may be on several lines: lay is the past
    /// tense of lie, and also lay itself).
    /// Only common ones, erring on listing fewer: anything not listed is judged by the other rules
    private static let irregularForms: [String: Set<Int>] = {
        let groups = """
            be is am are was were been being|have has had|do does did done|go goes went gone|run ran|come came|become became
            see saw seen|take took taken|give gave given|get got gotten|make made|say said|know knew known|think thought
            tell told|find found|buy bought|bring brought|write wrote written|eat ate eaten|begin began begun|drink drank drunk
            swim swam swum|sing sang sung|ring rang rung|speak spoke spoken|break broke broken|choose chose chosen
            drive drove driven|ride rode ridden|rise rose risen|fall fell fallen|feel felt|keep kept|leave left|lose lost
            meet met|pay paid|send sent|sit sat|stand stood|understand understood|teach taught|catch caught|fight fought
            sell sold|hold held|win won|sleep slept|build built|spend spent|forget forgot forgotten|grow grew grown
            throw threw thrown|fly flew flown|draw drew drawn|wear wore worn|hide hid hidden|bite bit bitten|shake shook shaken
            steal stole stolen|wake woke woken|freeze froze frozen|lie lay lain|lay laid|lead led|mean meant|hear heard
            feed fed|deal dealt|seek sought|shoot shot|slide slid|stick stuck|strike struck|swing swung|tear tore torn
            child children|man men|woman women|person people|mouse mice|foot feet|tooth teeth|goose geese|ox oxen
            knife knives|life lives|wife wives|leaf leaves|half halves|wolf wolves|shelf shelves|thief thieves
            analysis analyses|crisis crises|thesis theses|basis bases|criterion criteria|phenomenon phenomena|index indices
            """
        var out: [String: Set<Int>] = [:]
        for (n, group) in groups.split(whereSeparator: { $0 == "|" || $0 == "\n" }).enumerated() {
            for w in group.split(whereSeparator: \.isWhitespace) { out[String(w), default: []].insert(n) }
        }
        return out
    }()

    /// Spoken contractions (lowercase): changing to them makes it colloquial, not a new word
    private static let colloquialForms: Set<String> = Set("""
        wanna gonna gotta kinda sorta lemme gimme dunno outta lotta oughta hafta hasta tryna gotcha betcha whatcha
        shoulda coulda woulda musta cuz coz cos 'cause y'all ya'll ain't innit c'mon dontcha didja wassup sup
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Chinese (章伟, 智谱). Japanese kana and Korean aren't handled here: pronunciation can't be compared
    private static func judgeHan(old: [Token], new: [Token], from: String, in final: String, baseline: String, lines: LineCache) -> Verdict? {
        guard new.count <= 6, new.allSatisfy({ $0.kind == .han && isHan($0.text) }) else { return nil }
        let oldKey = syllables(old.map(\.text).joined()).map(fuzzy).joined()
        let newKey = syllables(new.map(\.text).joined()).map(fuzzy).joined()
        guard !newKey.isEmpty else { return nil }
        // Same pronunciation (not telling flat from retroflex, or front from back nasals): handled as below, as before; different
        // pronunciation: only checked for "similar sound" (see judgeNearHan), and if not similar it's just different wording
        guard oldKey == newKey else { return judgeNearHan(old: old, new: new, from: from, in: final, lines: lines) }
        let lo = new[0].range.lowerBound, hi = new[new.count - 1].range.upperBound
        let line = lineAround(lo, in: final)
        // The change falls inside a person / place / organization name: learn the whole name (even if only "张" changed, learn "章伟").
        // Exception: the name is a word the system segmenter already knows (上海) and the original is also an ordinary word (伤害): one word
        // swapped for a homophone, not learned; only if the original isn't a word (中官村 → 中关村) was it misrecognized
        if let name = nameRange(covering: lo..<hi, in: final, line: line), (2...6).contains(final[name].count) {
            if insideOrdinaryWord(name, in: final, line: line) {
                let oldLo = old[0].range.lowerBound, oldHi = old[old.count - 1].range.upperBound
                if insideOrdinaryWord(oldLo..<oldHi, in: baseline, line: lineAround(oldLo, in: baseline)) { return nil }
            }
            return Verdict(term: String(final[name]), from: from, sure: true)
        }
        // Not a name: a single-character swap is most likely a typo fix (在 → 再, 他门 → 他们), not learned.
        // A swap to an ordinary word (涉及 → 设计, 回忆 → 会议) isn't learned either: it's the Chinese model → modal, and learning it would
        // skew another word (words the system segmenter knows count as ordinary). Swaps to only function words, pronouns and the like
        // (作的 → 做得, 以为 → 一位, 门再 → 们在) fix grammar, not learned.
        // The rest (质朴 → 智谱) is remembered and learned the second time it's fixed: two characters the segmenter doesn't know may be a
        // proper noun, or just one character each from two adjacent words (趣勘 → 去看, 盖玩 → 改完), which can't be told apart locally; a
        // proper noun gets fixed again and again, fragments don't
        // A single character swapped, not a function character, and not part of a word the segmenter knows (越之暗面 → 月之暗面,
        // 剪影 → 剪映): locally only that one character is known, so it can't be judged; when the model can be asked, this change is sent with
        // a few characters around it (see modelPairs), otherwise not learned, as before
        if new.count == 1, old.count == 1, !(new[0].text.first.map(functionChars.contains) ?? false),
           !insideOrdinaryWord(lo..<hi, in: final, line: line) {
            return Verdict(term: String(final[lo..<hi]), from: from, sure: false, modelOnly: true)
        }
        guard new.count >= 2, new.count <= 4, !new.allSatisfy({ $0.text.first.map(functionChars.contains) ?? false }),
              !insideOrdinaryWord(lo..<hi, in: final, line: line) else { return nil }
        return Verdict(term: String(final[lo..<hi]), from: from, sure: false)
    }

    /// Chinese replacements with similar but not identical pronunciation (for example: "这目前怎么今天没来呀" → "铮沐剑一怎么今天没来呀",
    /// zhe mu qian → zheng mu jian yi).
    /// The recognizer turns unfamiliar names into similar-sounding common characters, often dropping or adding a syllable, which the
    /// same-pronunciation rule can't catch.
    /// This tier lets in far more changes than same-pronunciation (casual typo fixes and rewordings often sound similar too), so all of
    /// them are unsure and never learned on the spot, and only the stretch that looks like one new word is taken:
    /// - similar sound per nearSound; the new side must be 2 to 6 Han characters, and the original all Han too;
    /// - neither end of the stretch may split a system-segmenter word ("不知" in 我不知道 splits "知道");
    /// - the stretch may not consist entirely of segmenter words (two or more characters) and function characters (一个, 的时候, 英文: all
    ///   ordinary words; 铮沐剑一 splits into 铮|沐|剑一, and “铮”“沐” are neither words nor function characters, so it stays);
    /// - the characters at either end may not be function characters or common single characters from looseChars (以前说, 的时候, 最好;
    ///   except a final "一": names like 剑一、浩一 are common), and the end may not be a complement or locative from tailChars (写完, 群里);
    /// - it must contain two or more consecutive characters the segmenter splits off singly (铮|沐, 智|谱: new words the system doesn't
    ///   know), or be a name the system recognizes with the surname split off (刘|建国).
    /// Names are just as unsure (the system's person / place recognition is unreliable here: 英文市场 gets tagged as a place) and aren't
    /// learned on the spot.
    /// Unsure (sure: false): when the model can be asked, the change goes to it (through modelPairs like 质朴 → 智谱, sending only this
    /// small piece); if it can't be asked or doesn't answer, it's learned when the same pair (original, fixed) shows up a second time (see
    /// Outcome.pairKeyed).
    /// Only added to the dictionary (a hint for recognition), no "original → fixed" replacement recorded: "这目前" in "这目前还不行" must
    /// not be replaced
    private static func judgeNearHan(old: [Token], new: [Token], from: String, in final: String, lines: LineCache) -> Verdict? {
        guard (2...6).contains(new.count), old.allSatisfy({ $0.kind == .han && isHan($0.text) }),
              nearSound(old.map(\.text).joined(), new.map(\.text).joined()) else { return nil }
        let lo = new[0].range.lowerBound, hi = new[new.count - 1].range.upperBound
        let function = { (t: Token) in t.text.first.map { functionChars.contains($0) || looseChars.contains($0) } ?? false }
        // Either end is a function character or a common single character that works as a word on its own (except a final "一"); or the end
        // is a complement or locative (写完, 帮到, 群里)
        let tail = new[new.count - 1].text.first.map(tailChars.contains) ?? false
        guard !function(new[0]), !(function(new[new.count - 1]) && new[new.count - 1].text != "一"), !tail else { return nil }
        let part = lines.window(final, around: lo..<hi)
        let words = lines.words(final, part)
        // Splits a system-segmenter word
        guard !words.contains(where: { ($0.lowerBound < lo && $0.upperBound > lo) || ($0.lowerBound < hi && $0.upperBound > hi) }) else { return nil }
        // Made entirely of ordinary words (two or more characters) and function characters
        let inside = words.filter { $0.lowerBound >= lo && $0.upperBound <= hi }
        guard !inside.allSatisfy({ final[$0].count >= 2 || (final[$0].first.map(functionChars.contains) ?? false) }) else { return nil }
        // Must look like a new word the segmenter doesn't know: two or more consecutive characters it splits off singly that aren't function
        // characters (or looseChars) (铮|沐|剑一, 智|谱, 通|义|千|问); a single one is most likely an ordinary character plus an ordinary word
        // (看|一下, 能|不能, 造|轮子), and ones with characters like 最, 更, 会 are most likely two common single characters (最|好, 会|更).
        // Names are the exception: recognized as a name by the system, starting with a common surname, surname split off (刘|建国)
        let single = inside.map { final[$0].count == 1 && !(final[$0].first.map { functionChars.contains($0) || looseChars.contains($0) } ?? false) }
        let unknownRun = zip(inside, inside.dropFirst()).enumerated().contains { k, p in
            single[k] && single[k + 1] && p.0.upperBound == p.1.lowerBound
        }
        let personal = single.first == true && final[inside[0]].first.map(commonSurnames.contains) == true
            && lines.people(final, part).contains { $0.lowerBound <= lo && $0.upperBound >= hi }
        guard unknownRun || personal else { return nil }
        return Verdict(term: String(final[lo..<hi]), from: from, sure: false, pairKeyed: true)
    }

    /// Common single characters that work as words on their own and that the segmenter often splits off (adverbs, modal verbs,
    /// prepositions, measure words): in the similar-sound tier, a stretch with them at either end, or whose "unknown single characters" are
    /// all these, is most likely two ordinary characters (最好, 会跟, 才会, 想要), not a new word. Used only in judgeNearHan
    private static let looseChars = Set<Character>("最更会能想要去先跟才只太够刚从向对让用拿个两几每各些啥加")
    /// Complements and locatives not accepted at the end in the similar-sound tier (写完, 帮到, 试下, 群里, 贴上, 拿出, 想起, 删掉): a
    /// stretch ending in one is most likely a verb-complement or locative phrase.
    /// 成, 中, 光 aren't included (so 写成, 改成 slip through): names often end in them (志成, 建中, 国光), and including them would stop those
    /// names from being learned when they sound similar
    private static let tailChars = Set<Character>("完到下里上出起掉")

    private static let functionChars = Set<Character>("的地得在再做作他她它们门是事有又一以已位为了着过吗呢吧啊么这那哪你我也都就还很不没把被给和与或而但")

    // MARK: Word shapes

    /// Code identifiers: start lowercase, with two or more lowercase-to-uppercase switches inside (getUserById, setValueForKey). iPhone,
    /// iOS, eBay, macOS have only one and don't count; a single leading lowercase letter followed directly by capitals is a brand spelling
    /// (iPadOS, iPhoneSE, jQueryUI) and doesn't count either
    static func isCodeIdentifier(_ w: String) -> Bool {
        guard w.first?.isLowercase == true else { return false }
        if w.count >= 2, w[w.index(after: w.startIndex)].isUppercase { return false }
        var humps = 0, prev: Character?
        for c in w {
            if c.isUppercase, prev?.isLowercase == true { humps += 1 }
            prev = c
        }
        return humps >= 2
    }

    static func hasInnerCapital(_ w: String) -> Bool {
        guard w.contains(where: \.isLowercase) else { return false }
        return w.dropFirst().contains(where: \.isUppercase)
    }

    static func isAllCaps(_ w: String) -> Bool {
        let letters = w.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    static func isCapitalized(_ w: String) -> Bool {
        guard let f = w.first, f.isUppercase else { return false }
        return w.dropFirst().allSatisfy { !$0.isUppercase }
    }

    static func hasLetterAndDigit(_ w: String) -> Bool {
        w.contains(where: \.isLetter) && w.contains(where: \.isNumber)
    }

    /// Looks like a password, key or ID number rather than a model or product name. Each space-separated segment is checked, only those
    /// mixing letters and digits (model names like GPT-5, M3, iOS17, B2B, k8s, Qwen2.5-72B-Instruct don't count):
    /// - 4+ consecutive digits (PROJ-1234, abc2024, Tiger2024x; model names like RTX4090 are given up too, better to miss them);
    /// - 4+ digits in total, or 12+ characters in the segment, with no part that's a word of 3+ letters (ab12-cd34, x9-k2-f8-q1-z7);
    ///   ones with such a word are model names with versions or parameter counts (Llama-3.1-70B);
    /// - an unbroken run of 12+ mixed letters and digits (sk9fJ2kd83jFx), or letters and digits alternating in 4+ runs (P4ssw0rd,
    ///   3f9a2b7c, a1b2c3)
    static func looksLikeSecret(_ term: String) -> Bool {
        func isLetter(_ c: Character) -> Bool { c.isLetter && !isCompact(c) }
        func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }
        for word in term.split(whereSeparator: \.isWhitespace) {
            let digits = word.filter(isDigit).count
            guard digits > 0, word.contains(where: isLetter) else { continue }
            let pieces = word.split { !isLetter($0) && !isDigit($0) }
            let hasWord = pieces.contains { $0.count >= 3 && $0.allSatisfy(isLetter) }
            var run = 0, longestRun = 0
            for c in word {
                run = isDigit(c) ? run + 1 : 0
                longestRun = max(longestRun, run)
            }
            if longestRun >= 4 { return true }
            if !hasWord, digits >= 4 || word.count >= 12 { return true }
            for piece in pieces where piece.contains(where: isDigit) && piece.contains(where: isLetter) {
                if piece.count >= 12 { return true }
                var runs = 0, last: Bool?   // how many runs of letters / digits (B2B, GPT4o have 3, P4ssw0rd has 5)
                for c in piece where isDigit(c) != last {
                    runs += 1
                    last = isDigit(c)
                }
                if runs >= 4 { return true }
            }
        }
        return false
    }

    /// The system's built-in English word-embedding vocabulary (about 57,000 common words, lowercase; names, places and products are mostly
    /// absent). Missing on some systems
    private static let englishWords = NLEmbedding.wordEmbedding(for: .english)
    private static let calendarWords: Set<String> = Set("""
        monday tuesday wednesday thursday friday saturday sunday mon tue tues wed thu thur thurs fri sat sun
        january february march april may june july august september october november december
        jan feb mar apr jun jul aug sep sept oct nov dec
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// The common-word list loads on first use (about 0.1 s): load it in the background ahead of time, not on the main thread while judging
    static func warmUp() { _ = isRareWord("a") }

    /// Not a common English word (true for Claude, Typeless; false for Modal, Preview, Monday). If the list can't be loaded, everything
    /// counts as common (nothing is learned through this)
    static func isRareWord(_ w: String) -> Bool {
        let key = w.lowercased()
        guard let englishWords, !calendarWords.contains(key) else { return false }
        return !englishWords.contains(key)
    }

    /// The same letter three or more times in a row (coool)
    static func hasStretchedLetter(_ w: String) -> Bool {
        let c = Array(w.lowercased())
        guard c.count >= 3 else { return false }
        for i in 2..<c.count {
            let x: Character = c[i]
            if x.isLetter, x == c[i - 1], x == c[i - 2] { return true }
        }
        return false
    }

    /// Han characters (not kana or Hangul)
    static func isHan(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { u in
            switch u.value {
            case 0x3005, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true   // 3005: 々 (used only in Japanese)
            default: return false
            }
        }
    }

    /// Words the system spell checker knows: known if any language in langs knows it. With langs nil (see spellLanguages) it can't tell,
    /// so everything counts as known
    static func isKnownWord(_ w: String, _ langs: [String]?) -> Bool {
        guard let langs else { return true }
        let checker = NSSpellChecker.shared
        for lang in langs {
            let r = checker.checkSpelling(of: w, startingAt: 0, language: lang, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            if r.location == NSNotFound { return true }
        }
        return false
    }

    /// Which languages' dictionaries to check for "does the spell checker know it": English, plus the user's spoken language (the system
    /// language if none was chosen) and the language this line appears to be in.
    /// If one of them uses Latin letters and has no system dictionary (Indonesian, Malay…), whether this line's words are known can't be
    /// told: returns nil (nothing is learned through this)
    static func spellLanguages(for line: Substring) -> [String]? {
        let available = NSSpellChecker.shared.availableLanguages
        // Languages that don't use Latin letters: the spell checker doesn't apply to them
        let nonLatin: Set<String> = ["zh", "ja", "ko", "yue", "ar", "he", "hi", "th", "ru", "uk", "el", "bg", "fa", "ur", "bn", "ta", "te",
                                     "ka", "hy", "mr", "ne", "pa", "gu", "kn", "ml", "si", "km", "lo", "my", "am", "sr", "mk", "be", "kk", "mn"]
        var codes = Transcriber.spokenLanguages
        if codes.isEmpty { codes = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier } }
        // The line's main language (reliable only with enough Latin letters; mixed Chinese-English sentences come out as Chinese, which is
        // fine)
        if line.filter({ $0.isLetter && !isCompact($0) }).count >= 12 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(line))
            if let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value >= 0.8 {
                codes.append(String(best.key.rawValue.prefix { $0 != "-" }))
            }
        }
        var out = available.contains("en_GB") ? ["en", "en_GB"] : ["en"]
        for var code in codes where code != "en" && !nonLatin.contains(code) {
            if code == "no" { code = "nb" }
            guard let match = available.first(where: { $0 == code || $0.hasPrefix(code + "_") }) else { return nil }
            if !out.contains(match) { out.append(match) }
        }
        return out
    }

    /// Whether this position starts a sentence (no word before it, or sentence-final punctuation / a line break): a capital at the start
    /// proves nothing
    private static func startsSentence(_ b: [Token], _ i: Int, in s: String) -> Bool {
        guard i > 0 else { return true }
        let prev = b[i - 1]
        if s[prev.range.upperBound..<b[i].range.lowerBound].contains(where: \.isNewline) { return true }
        return prev.kind == .punct && ".!?。！？:：".contains(prev.text)
    }

    private static func lineAround(_ i: String.Index, in s: String) -> Range<String.Index> {
        let lo = s[..<i].lastIndex(where: \.isNewline).map { s.index(after: $0) } ?? s.startIndex
        let hi = s[i...].firstIndex(where: \.isNewline) ?? s.endIndex
        return lo..<hi
    }

    private static func names(in s: String, line: Range<String.Index>) -> [Range<String.Index>] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = s
        var out: [Range<String.Index>] = []
        let options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .joinNames]
        tagger.enumerateTags(in: line, unit: .word, scheme: .nameType, options: options) { tag, r in
            if tag == .personalName || tag == .placeName || tag == .organizationName { out.append(r) }
            return true
        }
        return out
    }

    private static func isName(_ r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Bool {
        names(in: s, line: line).contains { $0.overlaps(r) }
    }

    /// System segmentation and names for judgeNearHan: only up to 20 characters around the change within the same sentence (not the whole
    /// line or field: re-segmenting a line of tens of thousands of characters every 0.7 s is too slow), each stretch computed once per
    /// corrections()
    final class LineCache {
        private var segmented: [Range<String.Index>: [Range<String.Index>]] = [:]
        private var named: [Range<String.Index>: [Range<String.Index>]] = [:]
        /// Up to 20 characters around r without crossing a line break or sentence-final punctuation (without finding the whole line first: on
        /// a line of tens of thousands of characters even that takes a few milliseconds)
        func window(_ s: String, around r: Range<String.Index>) -> Range<String.Index> {
            let stops: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
            let stop = { (c: Character) in c.isNewline || stops.contains(c) }
            var lo = r.lowerBound, hi = r.upperBound, n = 0
            while lo > s.startIndex, n < 20, !stop(s[s.index(before: lo)]) { lo = s.index(before: lo); n += 1 }
            n = 0
            while hi < s.endIndex, n < 20, !stop(s[hi]) { hi = s.index(after: hi); n += 1 }
            return lo..<hi
        }
        /// Give the system only this stretch, and map the resulting positions back into s
        private func back(_ r: Range<String.Index>, from sub: String, _ s: String, _ part: Range<String.Index>) -> Range<String.Index> {
            let base = part.lowerBound.utf16Offset(in: s)
            return String.Index(utf16Offset: base + r.lowerBound.utf16Offset(in: sub), in: s)
                ..< String.Index(utf16Offset: base + r.upperBound.utf16Offset(in: sub), in: s)
        }
        /// Words from the system segmenter (as Simplified or Traditional, like segmenterWords)
        func words(_ s: String, _ part: Range<String.Index>) -> [Range<String.Index>] {
            if let w = segmented[part] { return w }
            let sub = String(s[part])
            let w = CorrectionRules.segmenterWords(sub, line: sub.startIndex..<sub.endIndex).map { back($0, from: sub, s, part) }
            segmented[part] = w
            return w
        }
        /// What the system tags as person names (names only, not places or organizations)
        func people(_ s: String, _ part: Range<String.Index>) -> [Range<String.Index>] {
            if let p = named[part] { return p }
            let sub = String(s[part])
            let tagger = NLTagger(tagSchemes: [.nameType])
            tagger.string = sub
            var p: [Range<String.Index>] = []
            tagger.enumerateTags(in: sub.startIndex..<sub.endIndex, unit: .word, scheme: .nameType,
                                 options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, w in
                if tag == .personalName { p.append(back(w, from: sub, s, part)) }
                return true
            }
            named[part] = p
            return p
        }
    }

    private static func nameRange(covering r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Range<String.Index>? {
        names(in: s, line: line).first { $0.lowerBound <= r.lowerBound && $0.upperBound >= r.upperBound }
    }

    /// Whether this stretch falls inside a word the system segmenter knows (two or more characters): if so it's an ordinary word, not a
    /// proper noun
    private static func insideOrdinaryWord(_ r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Bool {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = s
        var inside = false
        tokenizer.enumerateTokens(in: line) { word, _ in
            if word.lowerBound <= r.lowerBound, word.upperBound >= r.upperBound, s[word].count >= 2 { inside = true }
            return !inside
        }
        return inside
    }

    // MARK: How alike the sound / spelling is

    /// Comparison key: Han characters become toneless pinyin, keeping only lowercase letters and digits ("章伟" → zhangwei,
    /// "Wispr Flow" → wisprflow)
    static func soundKey(_ s: String) -> String {
        let m = NSMutableString(string: s)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        return (m as String).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Pinyin, one syllable per character (toneless): "智谱" → ["zhi", "pu"]; a Latin-script word counts as one, unchanged
    static func syllables(_ s: String) -> [String] {
        let m = NSMutableString(string: s)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        return (m as String).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// Ignore flat / retroflex and front / back nasal differences (per syllable: initials zh/ch/sh, final ng)
    private static func fuzzy(_ syllable: String) -> String {
        var s = syllable
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(a) { s = b + s.dropFirst(2) }
        if s.hasSuffix("ng") { s.removeLast() }
        return s
    }

    /// Two Han strings that sound similar but not identical (for judgeNearHan; identical ones take judgeHan's original path). Syllables
    /// are matched one to one, and "similar" needs all of:
    /// - syllable counts differ by at most one; if by one, drop one syllable from the longer side and match (trying every position; any
    ///   match that passes counts): the recognizer often drops or adds a syllable
    ///   (这目前 → 铮沐剑一 adds "一");
    /// - at least two matched pairs, each the same (after fuzzy) or similar (nearSyllable), with no pair completely unlike
    ///   (一钱水 / 以前说: shui, shuo unlike; 这木头 / 这目前: tou, qian unlike);
    /// - at least one pair the same and at least one similar: all merely "somewhat alike" doesn't count; all the same with just one
    ///   syllable more / less (然后它 → 让他: ran = rang, ta = ta, hou missing) is most likely a rewording and doesn't count either.
    /// Example: zhe mu qian / zheng mu jian yi: zhe≈zheng, mu=mu, qian≈jian, plus an extra yi: similar
    static func nearSound(_ a: String, _ b: String) -> Bool {
        let x = syllables(a).map(fuzzy), y = syllables(b).map(fuzzy)
        guard x.count == a.count, y.count == b.count, x != y, abs(x.count - y.count) <= 1, min(x.count, y.count) >= 2 else { return false }
        let (long, short) = x.count >= y.count ? (x, y) : (y, x)
        let drops: [Int?] = long.count == short.count ? [nil] : (0..<long.count).map { $0 }
        for d in drops {
            var l = long
            if let d { l.remove(at: d) }
            var same = 0, near = 0, unlike = 0
            for (p, q) in zip(l, short) {
                if p == q { same += 1 } else if nearSyllable(p, q) { near += 1 } else { unlike += 1 }
            }
            if unlike == 0, same >= 1, near >= 1 { return true }
        }
        return false
    }

    /// Two syllables (after fuzzy) sound similar: same initial and similar final, or same final and similar initial. Both different
    /// doesn't count
    private static func nearSyllable(_ p: String, _ q: String) -> Bool {
        let (ip, fp) = splitSyllable(p), (iq, fq) = splitSyllable(q)
        if ip == iq { return nearFinal(fp, fq) }
        if fp == fq { return nearInitial(ip, iq) }
        return false
    }

    /// Initial and final (after fuzzy: zh ch sh are already z c s); y and w count as initials, and syllables without one (an, e) have an
    /// empty initial
    private static func splitSyllable(_ s: String) -> (initial: String, final: String) {
        guard s.count >= 2, let f = s.first, "bpmfdtnlgkhjqxrzcsyw".contains(f) else { return ("", s) }
        return (String(f), String(s.dropFirst()))
    }

    /// Similar initials (only groups the recognizer often confuses): j q x, z c s (with fuzzy, zh ch sh too), b p, d t, g k, n l, f h, r l
    private static let nearInitials = ["jqx", "zcs", "bp", "dt", "gk", "nl", "fh", "rl"]
    private static func nearInitial(_ a: String, _ b: String) -> Bool {
        guard let x = a.first, let y = b.first, x != y else { return false }
        return nearInitials.contains { $0.contains(x) && $0.contains(y) }
    }

    /// Similar finals: one more / fewer nasal ending (e / en, a / an, i / in, ia / ian, u / un; fuzzy already folds -ng into -n, so
    /// e / eng, i / ing count too), plus ian / ie. Nothing else (ao / ou, ai / ei are rarely misheard, and including them would let
    /// rewordings in)
    private static func nearFinal(_ a: String, _ b: String) -> Bool {
        guard a != b else { return false }
        if a + "n" == b || b + "n" == a { return true }
        return Set([a, b]) == ["ian", "ie"]
    }

    /// Letters that sound alike (acronyms are spelled out letter by letter): same vowel sound (B P D T E G C V Z; A J K H; F S X…), or
    /// same initial sound (G / J)
    private static let letterGroups = ["bpdtegcvz", "ajkh", "mn", "lr", "fsx", "iy", "quw", "gj", "cs", "kq"]

    /// Whether it looks like the same word misheard.
    /// - Acronyms (JRM / GLM): three to five letters, same length, at least one letter unchanged, and every changed pair must be letters
    ///   that sound alike. Nothing else counts as alike
    /// - Words of up to four letters: at most one letter different
    /// - Longer ones: less than half changed (Whisper → Wispr, cloud code → Claude Code are alike; Monday → Tuesday, Claude → Codex
    ///   aren't); or letters far apart but sounding alike (Tablets → Typeless, Shorvane → Sirven): same leading consonant, and consonant
    ///   skeletons at most a third apart
    static func similar(_ a: String, _ b: String, acronym: Bool) -> Bool {
        let x = Array(a), y = Array(b)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return false }
        if acronym {
            // One letter missed at the start (LM → GLM)
            if y.count == x.count + 1, (3...5).contains(y.count), Array(y.dropFirst()) == x { return true }
            // Two-letter acronyms (ID → IP, GB → TB) are too little evidence; other length differences mean a different word
            guard x.count == y.count, (3...5).contains(x.count) else { return false }
            let changed = zip(x, y).filter { $0 != $1 }
            return changed.count < x.count && changed.allSatisfy { p in letterGroups.contains { $0.contains(p.0) && $0.contains(p.1) } }
        }
        let d = distance(x, y)
        if longest <= 4 { return d <= 1 }
        if Double(d) / Double(longest) < 0.5 { return true }
        guard min(x.count, y.count) >= 5 else { return false }
        let p = Array(skeleton(a)), q = Array(skeleton(b))
        guard min(p.count, q.count) >= 3, p.first == q.first else { return false }
        let longer = Double(max(p.count, q.count))
        return Double(distance(p, q)) / longer <= 0.34
    }

    /// Consonant skeleton: drop vowels, fold similar-sounding consonants into one (b/p, d/t, g/k/c/q, v/f, z/s), and collapse repeats.
    /// “tablets” → tplts, “typeless” → tpls, “shorvane” / “sirven” → srfn
    static func skeleton(_ key: String) -> String {
        var s = key
        let digraphs = [("ph", "f"), ("ck", "k"), ("sh", "s"), ("ch", "s"), ("th", "t"), ("wh", "w"), ("qu", "k"),
                        ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("x", "ks")]
        for (from, to) in digraphs { s = s.replacingOccurrences(of: from, with: to) }
        let merged: [Character: Character] = ["b": "p", "d": "t", "g": "k", "c": "k", "q": "k", "v": "f", "z": "s"]
        var out: [Character] = []
        for c in s where c.isLetter && !"aeiouyhw".contains(c) {
            let m: Character = merged[c] ?? c
            if out.last != m { out.append(m) }
        }
        return String(out)
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let sub = prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                cur[j] = min(sub, prev[j] + 1, cur[j - 1] + 1)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// Text read from web text fields often has no-break spaces and zero-width characters (the same ones as when pasting, see
    /// AX.zeroWidth): normalize them before comparing
    static func clean(_ s: String) -> String {
        AX.withoutZeroWidth(s.replacingOccurrences(of: "\u{00A0}", with: " ")).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The spoken lines in session.md (one sentence per line): without action lines ("> Click …") and the closing note on how to read it
    static func speechLines(session text: String) -> [String] {
        var out: [String] = []
        for para in text.components(separatedBy: "\n\n") {
            if para.contains(Storage.guideReference) || para.contains(Storage.agentGuideURL.path) { continue }
            for line in para.components(separatedBy: "\n") {
                let t = clean(line).trimmingCharacters(in: .whitespaces)
                if t.count >= 2, !t.hasPrefix("> "), !t.hasPrefix("- ") { out.append(t) }
            }
        }
        return out
    }
}

/// Watches the text field after an auto-paste to see which words the user changes (see the notes at the top of the file)
final class CorrectionLearner {
    static let shared = CorrectionLearner()

    private struct Session {
        let id: Int
        let pid: pid_t
        let bundleID: String
        let speech: [String]
        let chunks: [String]
        let startedAt: Double
        /// Which recording this text came from (.corrections.json is written there; none in self-tests or the result card) and when it was
        /// pasted
        var dir: URL? = nil
        var pastedAt = Date()
        var element: AXUIElement?
        var baseline: String?
        /// The last version read, when it was read, and since when it hasn't changed (a keypress restarts this from the next read after it)
        var last = ""
        var lastReadAt = 0.0
        var unchangedSince = 0.0
        var misses = 0
        /// The field can be read but is empty (not unreadable): it was sent
        var cleared = false
        /// The version read at the Return keypress (the last content before sending); void if the content changes afterwards
        var sent: String?
        /// Time of the latest keypress (other than Return) typed into this text
        var lastKeyAt = 0.0
        /// A keypress not yet known to be in this text: it counts (into lastKeyAt) only if the next read still finds the text; if the field
        /// reads empty / unreadable, the key was pressed after sending (starting the next message, closing the window) and doesn't count,
        /// otherwise words just added would be removed as "can't be confirmed"
        var pendingKeyAt = 0.0
        /// Incremented on every keypress and every Return read: reading the field takes a moment, and a change during the read means what was
        /// read may already be stale
        var seq = 0
        /// The version already used for learning while editing (the same version isn't evaluated twice)
        var evaluated: String?
    }

    private let queue = DispatchQueue(label: "sayhere.learner", qos: .utility)
    private let lock = NSLock()
    private var session: Session?
    private var nextID = 0
    private var timer: DispatchSourceTimer?
    private var keyMonitor: Any?
    private var returnHandledAt = 0.0
    /// Learning state for one tracking (main thread only)
    private struct Learning {
        /// Words added to the dictionary during this tracking that are still there (in the order added), and what adding each one changed
        /// (reverted on removal / undo)
        var added: [Vocabulary.LearnedAdd] = []
        /// Words currently listed in the "Added to dictionary" notice (showing now, or queued until the pill is free)
        var announced: [String] = []
        /// Undone / deleted words currently being asked about on the pill ("Add GLM to your dictionary?")
        var asking: [String] = []
        /// Words whose notice is already gone (announced as "Added", or asked about) and words undone this time: not mentioned again during
        /// this tracking
        var past: Set<String> = []
        /// The version evaluated last (used to finalize tentative words when the app quits, see settleNow)
        var baseline = "", final = "", speech: [String] = []
        /// What each added word was originally recognized as (to see whether it was changed back or replaced by another word)
        var from: [String: String] = [:]
        /// The text version when each word was added and its position in it (word index): later, check what that position has become
        var spots: [String: (text: String, at: Int)] = [:]
        // Asking the backend model (see askModel)
        /// Waiting for an answer; something new to ask came up before it arrived (asked once this one returns)
        var inFlight = false, requery = false
        /// Pairs already asked (the same ones aren't asked again)
        var sentPairs: [String] = []
        /// How many times this tracking asked (at most maxQueries); what the pending query asked and when (one still out when the app quits
        /// is recorded in .corrections.json too)
        var sentCount = 0
        var inFlightPairs: [(from: String, to: String)] = []
        var inFlightAt = Date()
        /// Words the model said to learn → what that spot originally was
        var modelAccepted: [String: String] = [:]
        /// Unsure words the model said not to learn: not asked again during this tracking, and not learned when falling back to the old local
        /// way either
        var modelSaidNo: Set<String> = []
        /// declined: no model answer, no connection, or a timeout: this tracking uses the old local way (learn when seen again);
        /// blocked: the backend refused (not signed in, plan, version, rate limit): no unsure words are learned this time, and no more asking.
        /// The backend saying the request was bad (400, 413) doesn't count: those pairs aren't learned, but edits elsewhere can still be asked
        var modelDeclined = false, modelBlocked = false
        /// Still waiting for an answer at settling: settle once it comes back (recording whether the last version could be confirmed at
        /// settling)
        var settleConfirmed: Bool?
        /// What was asked and answered (recorded in .corrections.json)
        var queries: [[String: Any]] = []
        /// Still waiting for an answer at settling: which recording this text came from (.corrections.json is written when the answer arrives
        /// and settling finishes)
        var settleRecord: CorrectionRecord.Info?
    }
    /// Settle right away when the app quits, without waiting for the model's answer (see settleNow)
    private var settlingNow = false
    /// Which tracking is being evaluated (when evaluate shows a notice on the spot, the state isn't saved back to learning yet)
    private var evaluating: Int?

    /// "Help improve Say Here" is on: track the field even with learning off, just to write the correction records. Self-tests set
    /// recordsOverride
    static var recordsForContribute: Bool { recordsOverride ?? Contribute.enabled }
    nonisolated(unsafe) static var recordsOverride: Bool?

    /// Whether the backend model can be asked:
    /// - the user has at least one cloud feature on (cloud transcription, or cleanup): with both off (on-device transcription chosen,
    ///   cleanup off), every edit stays on this Mac;
    /// - the cloud must be usable, as for cleanup (signed in, the plan allows it, the version isn't too old);
    /// - the backend hasn't reported rate limiting (429) in the last 10 minutes.
    /// Self-tests set modelAvailableOverride (the rate-limit check still applies) and replace learnWordsCall
    static var modelAvailable: Bool {
        if Date() < modelBackoffUntil { return false }
        if let o = modelAvailableOverride { return o }
        guard cloudFeatureOn(mode: CloudTranscriber.mode, cleanup: TranscriptPolisher.enabled) else { return false }
        return CloudGate.allowed && (!Features.account || AuthToken.read() != nil)
    }
    /// The user has at least one cloud feature on: cloud transcription, or cleanup
    static func cloudFeatureOn(mode: String, cleanup: Bool) -> Bool { mode == "cloud" || cleanup }
    nonisolated(unsafe) static var modelAvailableOverride: Bool?
    /// After the backend reports rate limiting (429), don't ask for any field until this time
    nonisolated(unsafe) static var modelBackoffUntil = Date.distantPast
    static let backoffAfterRateLimit: TimeInterval = 600
    /// Max model queries per tracking (when editing a document back and forth for a long time, every pause with changed pairs asks again)
    static let maxQueries = 3
    nonisolated(unsafe) static var learnWordsCall: (@Sendable ([(from: String, to: String)]) async throws -> Backend.LearnWordsAnswer)?
    /// Max wait for the model's answer (seconds); past that, fall back to the old local way
    nonisolated(unsafe) static var modelTimeout = 30.0
    /// Words actually shown as "Added" on the pill (not ones withdrawn while still queued; see markShown): the user saw them and didn't
    /// undo, so they stay even if the whole sentence is deleted later
    private var shownTerms: [Int: Set<String>] = [:]
    private var learning: [Int: Learning] = [:]
    /// How long "Added to dictionary" + "Undo" stays up (not dismissed while the mouse is over it, for up to 10 more seconds; see
    /// PillController.undoable)
    static let undoLife = 6.0

    private let pollInterval = 0.7
    private let maxSeconds = 180.0
    private let maxFieldLength = 20_000   // UTF-16; anything longer (long documents) isn't tracked
    /// Content read within this long after a keypress may not have that character in it yet
    private let keySettle = 0.12
    /// After a pause this long, with the content unchanged for at least half a second: treat the edit as done and learn right away
    private let liveQuiet = 1.0
    /// Read this long after a keypress (instead of waiting for the next 0.7 s tick): even when the text is sent right after editing, one
    /// version is read after the last character was typed
    private let keyReadDelay = 0.15
    /// Max wait per request (seconds) when reading the field at Return or at settling: the read must beat the content changing, and a
    /// hung app gets no extra time
    private let urgentTimeout: Float = 0.1
    /// Learning evaluated when a recording starts (spell-checker lookups and segmentation, plus loading on first use) is delayed this long
    /// before running on the main thread: releasing fn within 0.5 s counts as a tap, and the hold time is measured on the main thread when
    /// handling the release, so the main thread must be free meanwhile
    static let deferAtRecordingStart = 1.0

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Debugging: `--learn-test` uses it to log the tracking (nil normally)
    var trace: ((String) -> Void)?
    /// Debugging: stands in for the real text field (returns the field's current full text, nil = unreadable). Used by
    /// `--learn-track-check` to run "paste → edit → send" at real-world timing without windows, focus or Accessibility permission
    var testField: (() -> String?)?

    /// Reads the text field: the focused field first, then the one recorded earlier. Returns recognizable content, or "the original one
    /// is readable but empty"
    private func readField(_ s: Session) -> (found: (AXUIElement?, String)?, blank: Bool) {
        if let testField {
            let raw = testField()
            if let text = good(raw, s) { return ((nil, text), false) }
            return (nil, raw?.allSatisfy(\.isWhitespace) ?? false)
        }
        // Focus still in that app's text field and the content still recognizable: that's the one (a web text field becomes a new object
        // when redrawn); focus moved elsewhere: keep watching the original field if it can still be read (the user may come back to it)
        if let f = AX.focusedElement(), AX.pid(of: f) == s.pid, let text = good(AX.text(of: f, maxLength: maxFieldLength), s) {
            return ((f, text), false)
        }
        guard let el = s.element else { return (nil, false) }
        let raw = AX.text(of: el, maxLength: maxFieldLength)
        if let text = good(raw, s) { return ((el, text), false) }
        return (nil, raw?.allSatisfy(\.isWhitespace) ?? false)
    }

    /// Reads only the field recorded earlier (at Return, at settling), waiting at most urgentTimeout per request. Call only on queue:
    /// the read temporarily changes this element's timeout, and sharing the serial queue with the 0.7 s reads keeps them from interfering
    private func readElement(_ s: Session) -> String? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let testField { return good(testField(), s) }
        guard let el = s.element else { return nil }
        return good(AX.text(of: el, maxLength: maxFieldLength, timeout: urgentTimeout), s)
    }

    /// Currently tracking (FnKey's key interception only asks while this is true)
    var isTracking: Bool {
        lock.lock(); defer { lock.unlock() }
        return session?.baseline != nil
    }

    // MARK: Start / finish

    /// An auto-paste is about to happen (called before pressing ⌘V): settle the previous tracking, then start tracking once this text is
    /// pasted
    func willPaste(session text: String, dir: URL? = nil) {
        finish(reason: "next_paste")
        // Learning off but "Help improve Say Here" on: still track and write the correction record (.corrections.json) at settling, just
        // don't add words or ask
        guard Vocabulary.autoLearn || Self.recordsForContribute else { return }
        var pid: pid_t = 0, bundleID = ""
        if testField == nil {
            guard AX.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return }
            // Terminals (what's read is the whole screen, not a text field) are detected in capture: terminals built into editors need the
            // accessibility tree, which isn't read on the main thread
            pid = app.processIdentifier
            bundleID = app.bundleIdentifier ?? ""
        }
        let speech = CorrectionRules.speechLines(session: text)
        let chunks = Self.chunks(speech)
        guard !chunks.isEmpty else { return }
        lock.lock()
        nextID += 1
        let id = nextID
        session = Session(id: id, pid: pid, bundleID: bundleID, speech: speech, chunks: chunks, startedAt: now, dir: dir)
        lock.unlock()
        queue.async { CorrectionRules.warmUp() }
        // Apps that paste in two steps (text, then attachments) and Electron-style apps take a moment to finish pasting
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.capture(id, attempt: 0) }
    }

    /// When the next recording starts, the next text is about to be pasted, or the feature is turned off: settle now (if the field is
    /// still there, read it once more, in the background; no waiting here).
    /// recordingStarts: called at recording start; learning is evaluated deferAtRecordingStart seconds later
    /// reason: why it settled (recorded in .corrections.json): next_recording at recording start, turned_off when learning is turned off
    func finish(recordingStarts: Bool = false, reason: String? = nil) {
        settle(id: nil, reread: true, quiet: 1.0, evaluateAfter: recordingStarts ? Self.deferAtRecordingStart : 0,
               reason: reason ?? (recordingStarts ? "next_recording" : "finish"))
    }

    /// Settling: this tracking ends here, and only content known to be finished is learned from.
    /// - The field is still readable (reread): its current content is final; right after a keypress (within quiet seconds) typing may
    ///   not be finished, so it doesn't count.
    /// - Unreadable / cleared: use the last version read, but only if it's one of these three:
    ///   the one read at the Return keypress (that's what was sent); the field is empty (sent) and this version was read after the last
    ///   character was typed; or this version went unchanged for 1.3 s or more with no keypress in between (a pause after editing before
    ///   switching away).
    /// - None of these (switched away mid-typing): no new words are learned, but words added while editing are checked against the last
    ///   version read and removed if they no longer hold; otherwise a half-typed word like "Wisp" would stay in the dictionary.
    /// The reread happens on queue: finish() is called on the main thread when a recording starts and can't wait on the other app there.
    /// evaluateAfter: how long after the read to evaluate, on the main thread, which words to learn
    private func settle(id: Int?, reread: Bool, quiet: Double, evaluateAfter: Double = 0, reason: String) {
        let at = now
        lock.lock()
        guard let s = session, id == nil || s.id == id else { lock.unlock(); return }
        session = nil
        lock.unlock()
        stopWatching()
        guard s.baseline != nil else { return }
        if reread {
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                conclude(s, current: readElement(s), at: at, quiet: quiet, evaluateAfter: evaluateAfter, reason: reason)
            }
        } else {
            conclude(s, current: nil, at: at, quiet: quiet, evaluateAfter: evaluateAfter, reason: reason)
        }
    }

    /// The second half of settling (see settle): current is the content read at settling (nil if not read / unreadable), at is the
    /// settling time
    private func conclude(_ s: Session, current: String?, at: Double, quiet: Double, evaluateAfter: Double, reason: String) {
        guard let baseline = s.baseline else { return }
        let id = s.id
        var text = s.last
        var confirmed = false
        if let current {
            text = current
            confirmed = at - max(s.lastKeyAt, s.pendingKeyAt) >= quiet
        } else if let sent = s.sent, sent == s.last {
            confirmed = true
        } else if s.cleared, s.lastReadAt - s.lastKeyAt >= keySettle {
            confirmed = true
        } else if s.lastReadAt - s.unchangedSince >= 1.3, s.unchangedSince >= s.lastKeyAt {
            confirmed = true
        }
        let speech = s.speech
        trace?("结算 现读到=\(current != nil) confirmed=\(confirmed) cleared=\(s.cleared) sent=\(s.sent != nil) 读后距按键=\(String(format: "%.2f", s.lastReadAt - s.lastKeyAt)) 稳定=\(String(format: "%.2f", s.lastReadAt - s.unchangedSince)) 最后一版=\(text.suffix(24))")
        let record = s.dir.map { CorrectionRecord.Info(dir: $0, pastedAt: s.pastedAt, settledBy: reason) }
        DispatchQueue.main.asyncAfter(deadline: .now() + evaluateAfter) { [self] in
            evaluate(id: id, baseline: baseline, final: text, speech: speech, last: true, confirmed: confirmed, record: record)
        }
    }

    /// Learns from the current content (main thread). Runs several times per tracking (at each pause after an edit, and at final
    /// settling), so it reconciles against "which words this tracking should have now":
    /// - Should have but doesn't yet: add to the dictionary, and the pill says "Added to dictionary: GLM" + "Undo". Undone / deleted
    ///   words aren't added; the pill asks "Add GLM to your dictionary?" instead.
    /// - Words already added (or being asked about) in this tracking: removed (withdrawn) only if their own change was reverted: the
    ///   word's count in the text is back to what it was at paste time (changed back, or half typed and then completed as something
    ///   else). If other places were edited later or the whole sentence reworded (the rules call that a "rewrite" and give no words), it
    ///   stays: the user was told it was added, and it mustn't quietly vanish because they went on editing something else.
    /// - Notice still up (showing or queued): updated in place when the content changes, dismissed when none are left. Notice already
    ///   gone: words listed on it aren't mentioned again in this tracking; later removals happen silently, words that hold again are
    ///   silently re-added, and only newly appearing words get a new notice (no flipping between "Added" and "Removed").
    /// - Words the user undid are left alone for the rest of this tracking; clicking "Add" on an asked word is the user's own decision,
    ///   so it isn't removed whatever is edited afterwards.
    /// - Words added before the tracking ends aren't final yet (Vocabulary.tentative): not passed to recognition, and only those that
    ///   still hold at settling (last) become final.
    /// last: final settling. Only then are the "learn when seen again" ones recorded (kept until the word gets into the dictionary, see
    /// Vocabulary.seenOnce).
    /// confirmed false (at settling it can't be confirmed that this version is finished): only remove / withdraw what no longer holds;
    /// add nothing new and record nothing new.
    /// Feature turned off midway: likewise only remove what no longer holds and finalize the rest; no adding or asking.
    /// (Not private: `--learn-check` tests it directly)
    /// record: at final settling, which recording this text came from: if it was edited, what changed and how the rules judged it is
    /// written to .corrections.json (see CorrectionRecord)
    func evaluate(id: Int, baseline: String, final: String, speech: [String], last: Bool, confirmed: Bool = true,
                  record: CorrectionRecord.Info? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        var st = learning[id] ?? Learning()
        st.baseline = baseline; st.final = final; st.speech = speech
        let outer = evaluating
        evaluating = id
        defer { evaluating = outer }
        // Final settling while still waiting for the model: don't wrap up yet; settle again when the answer comes back (no waiting when the
        // app quits)
        let settles = { last && (!st.inFlight || self.settlingNow) }
        if last, !settles() { st.settleConfirmed = confirmed }
        defer {
            learning[id] = settles() ? nil : st
            if last, !settles() { learning[id]?.settleConfirmed = confirmed }
            syncTentative()
        }
        let learn = Vocabulary.autoLearn
        // The notice is already gone (timed out, or clicked): words listed on it aren't mentioned again
        let (addedAlive, askAlive) = MainActor.assumeIsolated {
            (PillController.shared.hasNotice(tag: id), PillController.shared.hasNotice(tag: -id))
        }
        if !addedAlive { st.past.formUnion(st.announced); st.announced = [] }
        let shown = shownTerms[id] ?? []
        defer { if settles() { shownTerms[id] = nil } }
        if !askAlive { st.past.formUnion(st.asking); st.asking = [] }

        // Are the words added / asked about in this tracking still where they were changed (whole word, or followed by ' - .: GLM's, GLM-4)
        let holds = { (t: String) in CorrectionRules.stillChanged(t, baseline: baseline, final: final) }
        let outcome = CorrectionRules.corrections(baseline: baseline, final: final, speech: speech)
        /// When an added word is removed: it's no longer where it was changed, and either it was typed further at its old position
        /// (Wisp → Wispr, whether or not it was shown); it hasn't been shown to the user yet; it was changed back (the original recognition is
        /// back); or the old position now holds another word the rules recognize (ZGLM → ZGLN).
        /// If the user saw "Added", didn't undo, and then deleted the sentence: it stays.
        /// extended: words typed further → the longer version (checked below against the sentence as it was then, to see whether to learn it)
        var extended: [(term: String, longer: String)] = []
        func gone(_ t: String) -> Bool {
            if holds(t) { return false }
            let r = st.spots[t].flatMap { CorrectionRules.replacement(at: $0.at, term: t, then: $0.text, now: final) }
            let now = r?.words
            // Only the word aligned with its old position (after a whole-sentence rewrite, another word in the same change that happens to start
            // with it doesn't count)
            if let longer = r?.aligned, CorrectionRules.extends(longer, t) {
                extended.append((t, longer))
                return true
            }
            guard shown.contains(t), let from = st.from[t] else { return true }
            if CorrectionRules.occurrences(of: from, in: final) >= CorrectionRules.occurrences(of: from, in: baseline) { return true }
            guard let now else { return false }
            return outcome.sources.keys.contains { k in
                let kt = CorrectionRules.tokens(k).map(\.text)
                return k != t && !kt.isEmpty && now.count >= kt.count && (0...(now.count - kt.count)).contains { Array(now[$0..<($0 + kt.count)]) == kt }
            }
        }
        let mine = st.added.map(\.term)
        let held = { (t: String) in mine.contains(t) || st.asking.contains(t) }
        // New words (already added / asked ones are handled above): at most maxLearnedPerEdit (counting those already added)
        var wanted: [String] = []
        // Ask the backend model about unsure words: if the feature is on, this version can be confirmed, the cloud is usable, and the backend
        // hasn't refused or dropped out during this tracking
        let askModel = learn && confirmed && Self.modelAvailable && !st.modelDeclined && !st.modelBlocked
        var uncertain: [String] = []   // unsure words in this version to ask the model about (only their pairs are sent, and only answers about them count)
        var modelSources: [String: String] = [:]
        if learn {
            let limit = CorrectionRules.maxLearnedPerEdit
            var count = 0
            for t in outcome.learn where count < limit {
                if held(t) { count += 1; continue }
                guard confirmed, !Vocabulary.has(t) else { continue }
                wanted.append(t); count += 1
            }
            for p in outcome.pending where count < limit {
                if held(p.to) { count += 1; continue }
                guard confirmed, !Vocabulary.has(p.to), !st.modelSaidNo.contains(p.to) else { continue }   // the model already said not to learn it: don't ask again, don't learn
                if askModel, !outcome.noModel.contains(p.to) { uncertain.append(p.to); continue }   // unsure: ask the model (sent below), no more "learn when seen again"
                if st.modelBlocked || outcome.modelOnly.contains(p.to) { continue }   // backend refused / only one character known locally: not learned
                // Can't ask the model: if it was changed to this before, learn it on this edit (no need to wait for sending); if seen for the first
                // time, record it only at final settling (so half-typed pinyin from an input method isn't recorded)
                let seen = outcome.seenKey(from: p.from, to: p.to)   // similar-sounding Chinese is keyed by the pair (see Outcome.pairKeyed)
                if Vocabulary.seenBefore(seen) { wanted.append(p.to); count += 1 } else if last { Vocabulary.noteSeen(seen) }
            }
            // Words the model said to learn: added only if still where they were changed (not if the user edited again before the answer came back)
            for (t, from) in st.modelAccepted.sorted(by: { $0.key < $1.key }) where count < limit && confirmed && !held(t)
                && !wanted.contains(t) && !Vocabulary.has(t) && holds(t) {
                wanted.append(t); modelSources[t] = from; count += 1
            }
        }

        // No longer holding: words added in this tracking are removed exactly as added
        let drop = st.added.filter { gone($0.term) }
        if !drop.isEmpty {
            Vocabulary.removeLearned(drop)
            st.added.removeAll { drop.contains($0) }
        }
        // Typed further (Wisp → Wispr): put the longer version back into the sentence as it was then and apply the rules (whatever the text
        // became later: if the whole sentence was then rewritten, the rules would give nothing), and learn it if they say so
        var extraSources: [String: String] = [:]
        for (t, longer) in extended where learn && confirmed && !Vocabulary.has(longer) && !wanted.contains(longer) {
            guard let spot = st.spots[t] else { continue }
            let toks = CorrectionRules.tokens(spot.text)
            guard spot.at < toks.count else { continue }
            var then = spot.text
            then.replaceSubrange(toks[spot.at].range, with: longer)
            let o = CorrectionRules.corrections(baseline: baseline, final: then, speech: speech)
            if o.learn.contains(longer) || (o.pending.contains { $0.to == longer } && Vocabulary.seenBefore(longer)) {
                wanted.append(longer)
                extraSources[longer] = o.sources[longer]
            } else if last, o.pending.contains(where: { $0.to == longer }) {
                Vocabulary.noteSeen(longer)
            }
        }
        // New ones: undone / deleted words are asked about instead (not again if already mentioned in this tracking), others are added
        // directly; words being asked about keep being asked while they hold (not once the feature is turned off)
        var add: [String] = []
        var fullLeft: [String] = []
        var ask = learn ? st.asking.filter(holds) : []
        for t in wanted {
            if Vocabulary.wasRejected(t) { if !st.past.contains(t), !ask.contains(t) { ask.append(t) } } else { add.append(t) }
        }
        if !add.isEmpty {
            // Words added earlier in this tracking mustn't be pushed out by later ones (each pause adds one, and with the dictionary nearly full
            // the second would push out the first)
            // Words just added in other fields still being tracked aren't pushed out either
            let r = Vocabulary.addLearnedTracked(add, protecting: st.added.map(\.term) + Vocabulary.tentative)
            st.added += r.added
            for c in r.added {
                st.from[c.term] = outcome.sources[c.term] ?? extraSources[c.term] ?? modelSources[c.term]
                if let at = CorrectionRules.changedSpot(c.term, baseline: baseline, final: final) { st.spots[c.term] = (final, at) }
            }
            // Didn't fit because the dictionary is full: say which word wasn't added (once per word per tracking; queued after the "Added" notice)
            fullLeft = add.filter { t in !r.present.contains(t) && !st.past.contains(t) }
            st.past.formUnion(fullLeft)
        }

        let announce = st.added.map(\.term).filter { !st.past.contains($0) }
        if announce != st.announced {
            st.announced = announce
            if announce.isEmpty {
                MainActor.assumeIsolated { PillController.shared.cancelNotice(tag: id) }   // all words announced as added have been removed
            } else {
                Self.announce(st.added.filter { announce.contains($0.term) }, from: st.from, tag: id)
            }
        }
        if ask != st.asking {
            st.asking = ask
            if ask.isEmpty {
                MainActor.assumeIsolated { PillController.shared.cancelNotice(tag: -id) }   // the asked words no longer hold
            } else {
                // What it was originally recognized as: from this version's changes, or else what was recorded before
                var askFrom = st.from
                for t in ask { if let f = outcome.sources[t] ?? extraSources[t] ?? modelSources[t] ?? st.modelAccepted[t] { askFrom[t] = f } }
                Self.ask(ask, from: askFrom, tag: -id)
            }
        }
        if !fullLeft.isEmpty { Self.sayFull(fullLeft) }
        if !drop.isEmpty || !add.isEmpty { MainActor.assumeIsolated { Prefs.shared.changed() } }
        // Unsure words: send their pairs (only "original → fixed") to the backend model; the same pairs aren't asked twice, and while waiting
        // for an answer, ask again once it's back;
        // at most maxQueries queries per tracking, after which unsure words aren't learned
        if askModel, !uncertain.isEmpty, !settlingNow {
            let withEdges = CorrectionRules.modelPairsWithEdges(baseline: baseline, final: final, speech: speech, terms: Set(uncertain),
                                                                candidates: Set(outcome.learn + outcome.pending.map(\.to)))
            let pairs = withEdges.map { (from: $0.from, to: $0.to) }, edges = withEdges.map { (edges: $0.edges, chinese: $0.chinese, breaks: $0.breaks, optional: $0.optional) }
            let keys = pairs.map { $0.from + "\u{1F}" + $0.to }
            if !pairs.isEmpty, keys != st.sentPairs {
                if st.inFlight {
                    st.requery = true
                } else if st.sentCount < Self.maxQueries {
                    st.inFlight = true
                    st.sentPairs = keys
                    st.sentCount += 1
                    st.inFlightPairs = pairs
                    st.inFlightAt = Date()
                    if last { st.settleConfirmed = confirmed }
                    askModelNow(pairs, edges: edges, asked: Set(uncertain), id: id)
                }
            }
        }
        if let record {
            if settles() {
                if st.inFlight {
                    // Still waiting for an answer when the app quits: record what was asked too
                    st.queries.append(["sent_at": ISO8601DateFormatter().string(from: st.inFlightAt), "status": "pending_at_quit",
                                       "pairs": st.inFlightPairs.map { ["from": $0.from, "to": $0.to] }])
                }
                let kept = Set(st.added.map(\.term)), pending = Set(outcome.pending.map(\.to))
                let byModel = Set(st.modelAccepted.keys), answered = st.queries.contains { $0["status"] as? String == "answered" }
                let terms = Array(Set(outcome.sources.keys).union(kept).union(ask).union(extended.map(\.longer)).union(byModel))
                var obj = CorrectionRecord.make(baseline: baseline, final: final, speech: speech, info: record, confirmed: confirmed, terms: terms) { t in
                    !learn && (outcome.learn.contains(t) || pending.contains(t)) ? "learning_off"
                    : kept.contains(t) ? (byModel.contains(t) ? "learned_model" : "learned") : ask.contains(t) ? "asked"
                        : Vocabulary.wasRejected(t) ? "undone" : byModel.contains(t) ? "model_yes_not_added"
                        : pending.contains(t) ? (answered ? "model_no" : "pending") : Vocabulary.has(t) ? "in_dictionary" : "ignored"
                }
                // What the model was asked and answered (only the changed pairs, same as what was sent)
                if obj != nil, !st.queries.isEmpty { obj?["model_queries"] = st.queries }
                CorrectionRecord.write(obj, to: record.dir)
            } else {
                st.settleRecord = record   // still waiting for the model: written when the answer arrives and settling finishes
            }
        }
    }

    /// Asks the model in the background (off the main thread, waiting at most modelTimeout seconds), then re-evaluates the latest version
    /// on the main thread
    /// asked: the words that were unsure when sent (only model answers covering them count)
    private func askModelNow(_ pairs: [(from: String, to: String)], edges: [(edges: CorrectionRules.PairEdges?, chinese: Bool, breaks: Set<Int>, optional: [Range<Int>])],
                             asked: Set<String>, id: Int) {
        let call = Self.learnWordsCall, timeout = Self.modelTimeout, sentAt = Date()
        trace?("问模型 \(pairs.map { "\($0.from) → \($0.to)" })")
        Task.detached(priority: .utility) { [self] in
            let r = await withDeadline(timeout) { () -> Result<Backend.LearnWordsAnswer, Error> in
                do { return .success(try await (call ?? Backend.learnWords)(pairs)) } catch { return .failure(error) }
            } ?? .failure(URLError(.timedOut))
            DispatchQueue.main.async { self.modelAnswered(id: id, pairs: pairs, edges: edges, asked: asked, sentAt: sentAt, result: r) }
        }
    }

    /// The model answered (or it failed / timed out)
    private func modelAnswered(id: Int, pairs: [(from: String, to: String)], edges: [(edges: CorrectionRules.PairEdges?, chinese: Bool, breaks: Set<Int>, optional: [Range<Int>])],
                               asked: Set<String>, sentAt: Date,
                               result: Result<Backend.LearnWordsAnswer, Error>) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard var st = learning[id] else { return }   // already settled (no waiting for the answer when the app quits)
        st.inFlight = false
        let iso = ISO8601DateFormatter()
        var entry: [String: Any] = ["sent_at": iso.string(from: sentAt), "answered_at": iso.string(from: Date()),
                                    "pairs": pairs.map { ["from": $0.from, "to": $0.to] }]   // what was sent already excludes password-like words (see modelPairs)
        switch result {
        case .success(let a) where a.decided:
            entry["status"] = "answered"
            entry["results"] = a.results.map { r -> [String: Any] in r.term.map { ["learn": r.learn, "term": $0] } ?? ["learn": r.learn] }
            for (k, (p, r)) in zip(pairs, a.results).enumerated() {
                // The unsure words in this pair
                let mine = asked.filter { CorrectionRules.containsWords(CorrectionRules.tokens(p.to).map(\.text), CorrectionRules.tokens($0).map(\.text)) }
                // Only accept whole words from that pair's to that cover an unsure word (see acceptsModelTerm); words the model said not to learn
                // (or gave a bad term for) aren't asked again or learned in this tracking
                // Japanese / Korean names followed by an honorific (斎藤さん, 김민수 씨): trim it and learn the name itself
                if r.learn, let raw = r.term?.trimmingCharacters(in: .whitespaces), case let t = CorrectionRules.trimHonorific(raw, from: p.from, to: p.to),
                   CorrectionRules.acceptsModelTerm(t, from: p.from, to: p.to, asked: asked, edges: k < edges.count ? edges[k].edges : nil,
                                                    chinese: k < edges.count ? edges[k].chinese : nil, breaks: k < edges.count ? edges[k].breaks : [],
                                                    optional: k < edges.count ? edges[k].optional : []) {
                    st.modelAccepted[t] = p.from
                } else {
                    st.modelSaidNo.formUnion(mine)
                }
            }
        case .success:
            entry["status"] = "undecided"   // none of the backend's models answered: this tracking uses the old local way
            st.modelDeclined = true
        case .failure(let e):
            if let f = e as? Backend.Failure, case .http(let code, _) = f, [400, 413].contains(code) {
                entry["status"] = "http_\(code)"   // the backend rejected this request: these pairs aren't learned or resent; edits elsewhere can still be asked
            } else if let f = e as? Backend.Failure, case .http(let code, _) = f, [401, 402, 426, 429].contains(code) {
                entry["status"] = "http_\(code)"   // the backend refused: unsure words aren't learned, no more asking in this tracking
                st.modelBlocked = true
                if code == 429 { Self.modelBackoffUntil = Date().addingTimeInterval(Self.backoffAfterRateLimit) }   // rate limited: don't ask anywhere for 10 minutes
            } else {
                entry["status"] = (e as? URLError)?.code == .timedOut ? "timeout" : "error"   // no connection, timeout: the old local way
                st.modelDeclined = true
            }
        }
        trace?("模型回答 \(entry["status"] ?? "") \(st.modelAccepted.keys.sorted())")
        st.queries.append(entry)
        st.requery = false
        learning[id] = st
        // Re-evaluate the latest version; if settling was waiting for this answer, settle now
        evaluate(id: id, baseline: st.baseline, final: st.final, speech: st.speech, last: st.settleConfirmed != nil,
                 confirmed: st.settleConfirmed ?? true, record: st.settleRecord)
    }

    /// Words added to the dictionary by trackings that haven't ended: not final yet, so not passed to recognition
    /// (Vocabulary.termsForRecognition)
    private func syncTentative() {
        Vocabulary.tentative = Set(learning.values.flatMap { $0.added.map(\.term) })
    }

    /// The "Added" notice actually appeared on the pill (called by PillController): the user has seen these words
    private func markShown(_ terms: [String], id: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        // This tracking already settled (the notice was queued behind a recording): nothing to record or keep. The one being evaluated
        // (notice shown on the spot) is recorded as usual
        guard learning[id] != nil || evaluating == id else { return }
        shownTerms[id, default: []].formUnion(terms)
    }

    /// Self-test: how many trackings still have "shown" records
    var shownSessionsForTesting: Int { shownTerms.count }

    /// Self-test: clear the state of unsettled trackings (tests call evaluate directly and don't always reach last)
    func forgetForTesting() {
        learning = [:]
        shownTerms = [:]
        syncTentative()
    }

    /// The app is quitting: settle the current tracking right away (using the last version read, no reread), and finish any settling
    /// still pending (deferred by 1 s): tentative words added during tracking are removed if they no longer hold and finalized if they
    /// do (otherwise a half-typed "Wisp" would stay in the dictionary for good)
    func settleNow() {
        dispatchPrecondition(condition: .onQueue(.main))
        settlingNow = true
        defer { settlingNow = false }
        lock.lock()
        let s = session
        session = nil
        lock.unlock()
        stopWatching()
        if let s, let baseline = s.baseline {
            evaluate(id: s.id, baseline: baseline, final: s.last, speech: s.speech, last: true, confirmed: false,
                     record: s.dir.map { CorrectionRecord.Info(dir: $0, pastedAt: s.pastedAt, settledBy: "quit") })
        }
        for (id, st) in learning {
            // Still waiting for the model at settling: go by whether it could be confirmed at settling, and write the record anyway (the pending
            // query is recorded as pending_at_quit)
            evaluate(id: id, baseline: st.baseline, final: st.final, speech: st.speech, last: true, confirmed: st.settleConfirmed ?? false,
                     record: st.settleRecord)
        }
        Vocabulary.flush()   // the app is about to quit: wait for the dictionary to be written to disk
    }

    /// The pill says "Added to dictionary: GLM" with "Undo": clicking it removes these words exactly as added (putting back old words
    /// they pushed out of a full dictionary) and marks them as undone (asked first the next time they're fixed, not added automatically).
    /// Lists only words actually added. tag: the tracking's number (nil for edits in the result card)
    /// from: what each word was originally recognized as (if known): with just one word added and its origin known, it says
    /// "Added to dictionary: Sophia (was heard as Sofia)"
    private static func announce(_ changes: [Vocabulary.LearnedAdd], from: [String: String] = [:], tag: Int?) {
        let separator = L.t("clip.listSep")
        let terms = changes.map(\.term)
        MainActor.assumeIsolated {
            PillController.shared.undoable(addedText(terms, from: from), tag: tag,
                                           action: L.t("learn.undo"), seconds: undoLife,
                                           onShow: tag.map { id in { CorrectionLearner.shared.markShown(terms, id: id) } }) {
                // The user added it manually after it was learned (it's a manual word now), or already deleted it from the dictionary: nothing to
                // remove, and not counted as undone
                let removed = Vocabulary.removeLearned(changes)
                Vocabulary.reject(removed)
                if let tag { CorrectionLearner.shared.undone(terms, id: tag) }
                Prefs.shared.changed()
                return removed.isEmpty ? "" : L.t("learn.removed", removed.joined(separator: separator))
            }
        }
    }

    /// An undone / deleted word was fixed again: don't add it automatically; the pill asks "Add GLM to your dictionary?" with an "Add"
    /// button. Added only on a click (no longer counted as deleted), then "Added to dictionary: GLM" is shown, listing only words actually
    /// in the dictionary. tag: minus the tracking's number (nil for edits in the result card)
    /// from: what each word was originally recognized as (if known). When asking about one word whose origin is known, say why it asks:
    /// "You changed Sofia to Sophia. Add Sophia to your dictionary?" + "Add"
    private static func ask(_ terms: [String], from: [String: String] = [:], tag: Int?) {
        let separator = L.t("clip.listSep")
        MainActor.assumeIsolated {
            PillController.shared.ask(askText(terms, from: from), tag: tag, action: L.t("learn.add")) {
                Vocabulary.unreject(terms)
                // Don't push out words just added in fields still being tracked
                let present = Vocabulary.addLearnedTracked(terms, protecting: Array(Vocabulary.tentative)).present
                if let tag { CorrectionLearner.shared.answered(terms, id: -tag) }
                Prefs.shared.changed()
                // None made it into the dictionary: it's full
                if present.isEmpty { return L.t("learn.full") }
                let left = terms.filter { !present.contains($0) }
                if !left.isEmpty { sayFull(left) }   // only some fit: a separate notice for the rest
                return addedText(present, from: from)
            }
        }
    }

    // MARK: Notice wording

    /// Just one word, with a known original recognition (not empty, different from the fix, not long, one line): (original, fixed);
    /// otherwise nil (the plain wording).
    /// The original is joined word by word (each Han character is a word, "这 目 前"; learning keys are stored like that, left as is): for
    /// display, spaces next to Han, kana or fullwidth punctuation are removed, while spaces between Latin words stay (Open AI)
    static func fixPair(_ terms: [String], from: [String: String]) -> (from: String, to: String)? {
        guard terms.count == 1, let to = terms.first, let raw = from[to] else { return nil }
        let f = displayText(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !f.isEmpty, f != to, f.count <= 24, !f.contains(where: \.isNewline) else { return nil }
        return (f, to)
    }

    /// Word-joined text for display: a space is removed when either side is Han, kana or fullwidth punctuation (History.isCJK; Korean
    /// words have spaces between them anyway, so Hangul doesn't count)
    static func displayText(_ s: String) -> String {
        let chars = Array(s)
        var out = ""
        for (i, c) in chars.enumerated() {
            if c == " ", i > 0, i + 1 < chars.count,
               [chars[i - 1], chars[i + 1]].contains(where: { $0.unicodeScalars.first.map(History.isCJK) ?? false }) { continue }
            out.append(c)
        }
        return out
    }

    /// The question: "You changed Sofia to Sophia. Add Sophia to your dictionary?"; when the origin isn't clear: "Add Sophia to your
    /// dictionary?"
    static func askText(_ terms: [String], from: [String: String]) -> String {
        if let p = fixPair(terms, from: from) { return L.t("learn.askFix", p.from, p.to) }
        return L.t("learn.ask", terms.joined(separator: L.t("clip.listSep")))
    }

    /// The line after adding: "Added to dictionary: Sophia (was heard as Sofia)"; when the origin isn't clear: "Added to dictionary: Sophia".
    /// Learning only adds the word to the dictionary so recognition picks it up more easily; there's no "replace Sofia with Sophia from now
    /// on" rule, so the wording mustn't suggest that Sofia will never appear again
    static func addedText(_ terms: [String], from: [String: String]) -> String {
        if let p = fixPair(terms, from: from) { return L.t("learn.addedFix", p.from, p.to) }
        return L.t("learn.added", terms.joined(separator: L.t("clip.listSep")))
    }

    /// For self-tests: turns the wording with "what it was changed from" back into the plain wording
    /// ("Added to dictionary: GLM (was heard as JRM)" → "Added to dictionary: GLM", likewise for the question); plain wording is returned
    /// unchanged. Older test cases check only the words, not the original recognition
    static func plainWording(_ text: String) -> String {
        let from = NSRegularExpression.escapedPattern(for: "%1$@"), to = NSRegularExpression.escapedPattern(for: "%2$@")
        for (fix, plain) in [("learn.addedFix", "learn.added"), ("learn.askFix", "learn.ask")] {
            // In the string, %1$@ (the original) becomes a wildcard, %2$@ (the fix, may appear twice) is captured the first time and must match
            // after that, and the rest is matched literally
            let parts = NSRegularExpression.escapedPattern(for: L.t(fix)).components(separatedBy: to)
            guard parts.count >= 2 else { continue }
            let pattern = "^" + (parts[0] + "(?<to>.+?)" + parts.dropFirst().joined(separator: "\\k<to>"))
                .replacingOccurrences(of: from, with: "(?:.+?)") + "$"
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(withName: "to"), in: text) else { continue }
            return L.t(plain, String(text[r]))
        }
        return text
    }

    /// The dictionary is full of manually added words, so none of the learned words fit
    private static func sayFull(_ terms: [String]) {
        let list = terms.joined(separator: L.t("clip.listSep"))
        MainActor.assumeIsolated { PillController.shared.notice(L.t("learn.notAdded", list), action: "") }
    }

    /// The user clicked Undo: leave these words alone for the rest of this tracking (no adding, asking or mentioning)
    private func undone(_ terms: [String], id: Int) {
        guard var st = learning[id] else { return }
        st.added.removeAll { terms.contains($0.term) }
        st.announced.removeAll { terms.contains($0) }
        st.past.formUnion(terms)
        learning[id] = st
        syncTentative()
    }

    /// The user clicked "Add" on an asked word: their own decision, so it isn't removed whatever is edited later; not asked again in this
    /// tracking
    private func answered(_ terms: [String], id: Int) {
        guard var st = learning[id] else { return }
        st.asking.removeAll { terms.contains($0) }
        st.past.formUnion(terms)
        learning[id] = st
    }

    /// Diff, pick words by the rules, add them to the dictionary, and say so on the pill (with undo; undone / deleted words are asked about
    /// instead). Edits in the result card go through here. Main thread only
    static func learn(baseline: String, final: String, speech: [String]) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Vocabulary.autoLearn else { return }
        let limit = CorrectionRules.maxLearnedPerEdit
        let outcome = CorrectionRules.corrections(baseline: baseline, final: final, speech: speech)
        var wanted = Array(outcome.learn.filter { !Vocabulary.has($0) }.prefix(limit))
        for p in outcome.pending where wanted.count < limit && !Vocabulary.has(p.to) {
            // Locally only one character known / several lowercase words joined into an unknown word (越 → 月, a lot → alot): only the model can
            // judge, and the result card doesn't ask the model, so not learned and not recorded as "seen"
            if outcome.modelOnly.contains(p.to) { continue }
            let seen = outcome.seenKey(from: p.from, to: p.to)
            if Vocabulary.seenBefore(seen) { wanted.append(p.to) } else { Vocabulary.noteSeen(seen) }
        }
        let add = wanted.filter { !Vocabulary.wasRejected($0) }
        let ask = wanted.filter(Vocabulary.wasRejected)
        // What each word was originally recognized as (the notice says "You changed Sofia to Sophia")
        var sources = outcome.sources
        for p in outcome.pending where sources[p.to] == nil { sources[p.to] = p.from }
        if !add.isEmpty {
            // Don't push out words just added in fields still being tracked
            let r = Vocabulary.addLearnedTracked(add, protecting: Array(Vocabulary.tentative))
            if !r.added.isEmpty { announce(r.added, from: sources, tag: nil) }
            let left = add.filter { !r.present.contains($0) }
            if !left.isEmpty { sayFull(left) }   // didn't fit because the dictionary is full: say which
            MainActor.assumeIsolated { Prefs.shared.changed() }
        }
        if !ask.isEmpty { Self.ask(ask, from: sources, tag: nil) }
    }

    // MARK: Tracking

    /// Whether the text got pasted: read the focused field's full text, and start tracking only if the pasted text is found in it
    private func capture(_ id: Int, attempt: Int) {
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.id == id else { return }
        // Terminals (including focus in an editor's built-in terminal): what's read is the whole screen, not a text field, so not tracked
        if testField == nil, Clipboard.focusInTerminal(bundleID: s.bundleID) {
            lock.lock()
            if session?.id == id { session = nil }
            lock.unlock()
            return
        }
        var ok = false
        var read: (AXUIElement?, String)?
        if let testField {
            read = testField().map { (nil, CorrectionRules.clean($0)) }
        } else if let el = AX.focusedElement(), AX.pid(of: el) == s.pid,
                  let text = AX.text(of: el, maxLength: maxFieldLength).map(CorrectionRules.clean) {
            read = (el, text)
        }
        if let (el, text) = read, s.speech.contains(where: { text.contains($0) }) {
            lock.lock()
            if session?.id == id {
                session?.element = el
                session?.baseline = text
                session?.last = text
                session?.lastReadAt = now
                session?.unchangedSince = now
                ok = true
            }
            lock.unlock()
        }
        if ok {
            DispatchQueue.main.async { [weak self] in self?.startWatching(id) }
        } else if attempt < 2 {
            queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.capture(id, attempt: attempt + 1) }
        } else {
            lock.lock()
            if session?.id == id { session = nil }
            lock.unlock()
        }
    }

    private func startWatching(_ id: Int) {
        lock.lock()
        let current = session?.id == id
        lock.unlock()
        guard current else { return }
        stopWatching()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        t.setEventHandler { [weak self] in self?.tick(id) }
        t.resume()
        timer = t
        // Only "a key was pressed" and "was it Return"; which key is never recorded
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let isReturn = e.keyCode == 36 || e.keyCode == 76
            if isReturn, e.isARepeat { return }
            self?.keyDown(isReturn: isReturn)
        }
    }

    private func stopWatching() {
        let work = { [self] in
            timer?.cancel(); timer = nil
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Read the field once. timer: the regular 0.7 s read (failed reads are counted); the extra read after a keypress isn't counted
    private func tick(_ id: Int, timer: Bool = true) {
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.id == id else { return }
        if timer, now - s.startedAt > maxSeconds { settle(id: id, reread: true, quiet: 2.0, reason: "timeout"); return }
        let readAt = now
        let (found, blank) = readField(s)
        lock.lock()
        guard session?.id == id else { lock.unlock(); return }
        if !timer { trace?("按键后补读: \(found.map { String($0.1.suffix(24)) } ?? (blank ? "空的" : "读不到")) seq一致=\(session?.seq == s.seq)") }
        guard let (el, text) = found else {
            session?.pendingKeyAt = 0   // the text is gone: that keypress wasn't in it
            if blank { session?.cleared = true }
            if timer { session?.misses += 1 }
            let gone = (session?.misses ?? 0) >= 2, cleared = session?.cleared == true
            lock.unlock()
            if gone { settle(id: id, reread: false, quiet: 0, reason: cleared ? "cleared" : "unreadable") }   // cleared (sent) or unreadable
            return
        }
        session?.misses = 0
        session?.cleared = false
        // A key was pressed during the read / a newer version was already read at Return: discard this read
        if session?.seq == s.seq {
            if let el { session?.element = el }
            let pending: Double = session?.pendingKeyAt ?? 0
            if pending > 0 {   // the text is still there: that keypress was in it
                let committed: Double = max(session?.lastKeyAt ?? 0, pending)
                session?.lastKeyAt = committed
                session?.pendingKeyAt = 0
            }
            let changed = text != session?.last
            let keyed = (session?.lastKeyAt ?? 0) > (session?.unchangedSince ?? 0)
            if changed {
                session?.last = text
                session?.sent = nil   // content changed after Return (Return was a newline, not send)
            }
            if changed || keyed { session?.unchangedSince = readAt }
            session?.lastReadAt = readAt
        }
        // Learning while editing: the user paused after editing (content unchanged for half a second or more, no keypress in the last second),
        // and this version hasn't been evaluated yet
        var live: (baseline: String, text: String)?
        if let cur = session, let baseline = cur.baseline, cur.last != cur.evaluated,
           cur.last != baseline || cur.evaluated != nil,
           cur.lastReadAt - cur.unchangedSince >= 0.5, readAt - max(cur.lastKeyAt, cur.pendingKeyAt) >= liveQuiet {
            session?.evaluated = cur.last
            live = (baseline, cur.last)
        }
        lock.unlock()
        if let live {
            let speech = s.speech
            DispatchQueue.main.async { [self] in
                lock.lock()
                let current = session?.id == id
                lock.unlock()
                if current { evaluate(id: id, baseline: live.baseline, final: live.text, speech: speech, last: false) }
            }
        }
    }

    /// Whether the content read still belongs to that field (still holds over a third of the pasted text)
    private func good(_ raw: String?, _ s: Session) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let text = CorrectionRules.clean(raw)
        let hit = s.chunks.filter { text.contains($0) }.count
        return hit * 3 >= s.chunks.count ? text : nil
    }

    /// The pasted text cut into 4-character chunks, used to recognize "is it still that text"
    private static func chunks(_ speech: [String]) -> [String] {
        var out: [String] = []
        for line in speech {
            let c = Array(line)
            var i = 0
            while i < c.count {
                let piece = String(c[i..<min(i + 4, c.count)])
                if piece.count >= 3 { out.append(piece) }
                i += 4
            }
        }
        guard out.count > 60 else { return out }
        let step = Double(out.count) / 60
        return (0..<60).map { out[Int(Double($0) * step)] }
    }

    // MARK: Keys

    /// Return was pressed (not an auto-repeat). Called from FnKey's key interception: Return hasn't reached the other app yet, so the
    /// field holds the last version before sending.
    /// The interception can't wait (keyboard input for the whole system stalls meanwhile), so it only notes when Return was pressed and
    /// dispatches a read on queue (at most 0.1 s per request), returning right away. The read request reaches the other app almost
    /// together with Return: usually the read is handled first and still sees the version before sending;
    /// if the app handled Return first and already cleared the field, this read gets nothing, and settling falls back to the read made
    /// after the last keypress (see settle).
    /// A key pressed during the read: the result may include text typed after Return, so it isn't used. Reads only while the app the
    /// text was pasted into is frontmost
    func returnKeyDown() {
        let t = now
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.baseline != nil else { return }
        if testField == nil {
            guard s.element != nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == s.pid else { return }
        }
        returnHandledAt = t
        queue.async(qos: .userInteractive, flags: .enforceQoS) { [self] in   // must beat the other app handling Return
            let readAt = now
            let text = readElement(s)
            lock.lock()
            defer { lock.unlock() }
            guard session?.id == s.id, session?.seq == s.seq, let text else { return }
            session?.seq += 1   // extra reads scheduled by keys before Return are no longer needed: this version is newer
            session?.misses = 0
            let lastKey: Double = max(session?.lastKeyAt ?? 0, session?.pendingKeyAt ?? 0)
            session?.lastKeyAt = lastKey
            session?.pendingKeyAt = 0
            if text != session?.last || lastKey > (session?.unchangedSince ?? 0) { session?.unchangedSince = readAt }
            session?.last = text
            session?.lastReadAt = readAt
            // Return came too soon after the previous key, which the app may not have inserted yet: this version isn't treated as "what was sent"
            let settled: Bool = t - lastKey >= keySettle
            session?.sent = settled ? text : nil
        }
    }

    /// Another key was pressed (not private: `--learn-test` uses it to simulate keypresses)
    func keyDown(isReturn: Bool) {
        if isReturn {
            // Skip if the interception just handled it; without the interception (not installed yet), try a read anyway, though the app may have
            // cleared the field already
            if now - returnHandledAt > 0.3 { returnKeyDown() }
            return
        }
        lock.lock()
        session?.seq += 1
        session?.pendingKeyAt = now
        let id = session?.id, seq = session?.seq
        lock.unlock()
        // One extra read after this key (dropped if another key follows; the last key's read does it)
        guard let id, let seq else { return }
        queue.asyncAfter(deadline: .now() + keyReadDelay) { [self] in
            lock.lock()
            let current = session?.id == id && session?.seq == seq
            lock.unlock()
            if current { tick(id, timer: false) }
        }
    }
}
