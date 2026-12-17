import AppKit

/// The user's custom dictionary: names, product names, terms, abbreviations, one per line.
/// Passed to Soniox live transcription as context.terms, so recognition leans toward these words.
/// Tested: "Whisper Flow" → "Wispr Flow" and model → modal are both recognized correctly;
/// the cost is that common words that sound the same also get written the dictionary's way (saying Whisper may come out as Wispr);
/// the Settings window notes this.
/// Not passed to text cleanup: in testing, the cleanup model given the dictionary also replaced words that were already right
/// (changing a real "model" to "modal"), while once Soniox gets it right cleanup keeps it as is.
/// Local Whisper doesn't use it: fed prompt words, it tends to make up content (see Transcriber's usePromptHints, off by default).
/// The dictionary itself (words, learned ones, ones seen once) is stored encrypted in Application Support, not in UserDefaults (see VocabularyStore):
/// so other software can't take the whole thing with one `defaults read`. Switch-type settings (vocabularyAutoLearn etc.) are still in UserDefaults
enum Vocabulary {
    static let maxTerms = 300
    static let maxTermLength = 60

    /// This app's own copy (one each for the release build, test build and command-line debug build). Self-tests can swap in a temporary one (useStoreForTesting)
    nonisolated(unsafe) private(set) static var store = VocabularyStore.standard()

    /// The dictionary changed (posted on the main thread): the main window redraws on it (it used to rely on UserDefaults change notifications)
    static var changed: Notification.Name { VocabularyStore.changed }

    /// Read once in the background at launch, so later reads on the main thread don't wait for the keychain
    static func preload() { store.preload() }

    /// The dictionary can't be read for now (keychain locked, Say Here not allowed to read it): the dictionary page says so;
    /// words added meanwhile are held and merged in once it's read
    static var unavailable: Bool { store.isUnavailable }

    /// "Try Again" on the dictionary page: read once more (allowing the keychain prompt)
    static func retryLoad() { store.retry() }

    static var terms: [String] {
        get { store.read().terms }
        set { store.update { $0.terms = newValue } }
    }

    /// One word per line: trim surrounding whitespace, drop empty lines and duplicates (case-insensitive), truncate overly long ones, at most maxTerms
    static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let t = String(line.trimmingCharacters(in: .whitespaces).prefix(maxTermLength))
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
            if out.count == maxTerms { break }
        }
        return out
    }

    // MARK: Words learned from edits (see CorrectionLearner)

    /// After the user corrects a misrecognized proper noun, add the corrected word to the dictionary with an undo on the pill
    /// (on by default). Words that were undone / deleted from the dictionary are asked about first instead
    static var autoLearn: Bool {
        get { settings.object(forKey: "vocabularyAutoLearn") as? Bool ?? true }
        set { settings.set(newValue, forKey: "vocabularyAutoLearn") }
    }
    /// Where the switches are stored: UserDefaults.standard in the app; self-tests swap in a throwaway one (useSettingsForTesting),
    /// so two sessions running self-tests at once, or the app being open, never change each other's
    nonisolated(unsafe) private(set) static var settings = UserDefaults.standard
    static func useSettingsForTesting(_ d: UserDefaults) { settings = d }

    /// Which dictionary words were learned from edits (they get a small mark in the list; when the dictionary is full, the oldest of these is pushed out first)
    private(set) static var autoTerms: [String] {
        get { store.read().auto }
        set { store.update { $0.auto = newValue } }
    }

    /// Words that were corrected to once (lowercased): learned the next time something is corrected to it. Keyed by the corrected word,
    /// whatever it was originally recognized as
    /// (Claude may be recognized as cloud, Cloud, claud; all count toward Claude).
    /// Chinese words with similar pronunciation are keyed by the pair "original␟corrected" (see CorrectionRules.Outcome.pairKeyed).
    /// The record stays until the word is in the dictionary (pair-keyed ones whose corrected word is this word are cleared too);
    /// if it's taken out again after being added (edited again, undone), the record goes back
    private static var seenOnce: [String] {
        get { store.read().seenOnce }
        set { store.update { $0.seenOnce = Array(newValue.suffix(200)) } }
    }

    /// Learned words (lowercased) the user undid or deleted from the dictionary: no longer added automatically;
    /// on the next correction, the pill asks instead (added only on "Add").
    /// No longer counted once the user adds it back by hand or clicks "Add" on the pill
    private static var rejected: [String] {
        get { store.read().rejected }
        set { store.update { $0.rejected = Array(newValue.suffix(500)) } }
    }

    static func wasRejected(_ term: String) -> Bool { rejected.contains(term.lowercased()) }

    static func isAuto(_ term: String) -> Bool { autoTerms.contains(term) }

    /// Whether the dictionary has this word (case-insensitive)
    static func has(_ term: String) -> Bool {
        let key = term.trimmingCharacters(in: .whitespaces).lowercased()
        return terms.contains { $0.lowercased() == key }
    }

    /// What changed when a word learned from edits was added to the dictionary: undo (removeLearned) reverts exactly this
    struct LearnedAdd: Equatable {
        var term: String
        /// The previously learned word pushed out to make room when the dictionary was full, and its original position (put back on undo)
        var evicted: String?
        var evictedAt = 0
        /// There was a "corrected to once" record before adding (cleared on add, put back on undo)
        var wasSeen = false
        /// Pair-keyed "corrected to once" records from before adding ("original␟this word"; cleared on add, put back on undo)
        var seenPairs: [String] = []
    }

    /// Add these words learned from edits to the dictionary. Returns the ones now actually in the dictionary (just added, and ones already there).
    /// When full, push out the oldest learned word first, but never one being added this time (otherwise later ones would push out earlier ones);
    /// if manually added words fill it, nothing can be added
    @discardableResult
    static func addLearned(_ raws: [String]) -> [String] { addLearnedTracked(raws).present }

    /// Same as addLearned, and also returns what changed for each word actually added this time (ones already there don't count): passed to removeLearned on undo.
    /// protecting: when the full dictionary needs to push out old learned words, these aren't pushed out either
    /// (words added earlier in the same tracking, see CorrectionLearner.evaluate)
    static func addLearnedTracked(_ raws: [String], protecting: [String] = []) -> (present: [String], added: [LearnedAdd]) {
        var wanted: [String] = []
        for raw in raws {
            guard let term = parse(raw).first, term == raw.trimmingCharacters(in: .whitespaces) else { continue }
            if !wanted.contains(where: { $0.lowercased() == term.lowercased() }) { wanted.append(term) }
        }
        let keys = Set((wanted + protecting).map { $0.lowercased() })
        var list = terms
        var auto = autoTerms.filter { list.contains($0) }
        let seen = seenOnce
        var present: [String] = []
        var added: [LearnedAdd] = []
        for term in wanted {
            if list.contains(where: { $0.lowercased() == term.lowercased() }) { present.append(term); continue }
            var change = LearnedAdd(term: term, wasSeen: seen.contains(term.lowercased()),
                                    seenPairs: seen.filter { Self.isPair($0, of: term.lowercased()) })
            if list.count >= maxTerms {
                guard let at = list.firstIndex(where: { auto.contains($0) && !keys.contains($0.lowercased()) }) else { continue }
                let oldest = list.remove(at: at)
                auto.removeAll { $0 == oldest }
                change.evicted = oldest
                change.evictedAt = at
            }
            list.append(term)
            auto.append(term)
            present.append(term)
            added.append(change)
        }
        terms = list
        autoTerms = auto
        let done = Set(present.map { $0.lowercased() })
        let cleared = { (k: String) in done.contains(k) || done.contains { isPair(k, of: $0) } }
        if seenOnce.contains(where: cleared) { seenOnce = seenOnce.filter { !cleared($0) } }
        return (present, added)
    }

    /// A pair-keyed entry in seenOnce ("original␟corrected") whose corrected word is term (lowercased)
    private static func isPair(_ key: String, of term: String) -> Bool { key.hasSuffix("\u{1F}" + term) }

    /// Take out the words added by addLearnedTracked exactly (undo, or edited again so the word no longer holds):
    /// only ones still in the dictionary and still marked "learned" (ones the user added again by hand stay);
    /// old words pushed out back then go back in place, and "corrected to once" records go back.
    /// Returns the words actually taken out
    @discardableResult
    static func removeLearned(_ changes: [LearnedAdd]) -> [String] {
        var list = terms
        var auto = autoTerms.filter { list.contains($0) }
        var seen = seenOnce
        var removed: [String] = []
        for c in changes.reversed() {   // take out the last added first: pushed-out words go back to their original positions
            if let i = list.firstIndex(of: c.term), auto.contains(c.term) {
                list.remove(at: i)
                auto.removeAll { $0 == c.term }
                removed.append(c.term)
            }
            if c.wasSeen, !seen.contains(c.term.lowercased()) { seen.append(c.term.lowercased()) }
            for k in c.seenPairs where !seen.contains(k) { seen.append(k) }
            if let old = c.evicted, list.count < maxTerms, !list.contains(where: { $0.lowercased() == old.lowercased() }) {
                list.insert(old, at: min(c.evictedAt, list.count))
                auto.append(old)
            }
        }
        terms = list
        autoTerms = auto
        if seen != seenOnce { seenOnce = seen }
        return removed.reversed()
    }

    /// Words just learned while a text field is still being tracked (set by CorrectionLearner): may still be taken out (half typed, reverted);
    /// they're settled only if still valid when tracking ends.
    /// Shown in the dictionary as usual, but not yet passed to recognition (termsForRecognition). The mark is stored with the dictionary (in the encrypted file):
    /// any still marked when the app crashes / is force-quit are removed when the file is read at next launch (VocabularyStore.load),
    /// so they never become permanent or reach recognition
    static var tentative: Set<String> {
        get { Set(store.read().tentative) }
        set { store.update { $0.tentative = newValue.sorted() } }
    }

    /// Wait for the dictionary to be written to the file (before the app quits)
    static func flush() { store.flush() }

    /// Words passed to recognition: the dictionary minus unsettled ones (when the next recording starts,
    /// the previous one's tracking needs another second to settle, and a half word it learned can't go along yet)
    static var termsForRecognition: [String] {
        let skip = tentative
        let all = terms
        return skip.isEmpty ? all : all.filter { !skip.contains($0) }
    }

    /// The user undid these learned words: record them, so next time a correction asks first instead of adding automatically
    static func reject(_ raws: [String]) {
        let keys = raws.map { $0.lowercased() }.filter { !rejected.contains($0) }
        if !keys.isEmpty { rejected += keys }
    }

    /// The user clicked "Add" on the pill (for a word undone / deleted before): no longer counted as deleted
    static func unreject(_ raws: [String]) {
        let keys = Set(raws.map { $0.lowercased() })
        if rejected.contains(where: keys.contains) { rejected = rejected.filter { !keys.contains($0) } }
    }

    /// The user adds words themselves. When full, push out the oldest learned word first (learned words shouldn't hold a spot and keep manual ones out);
    /// a word that was learned becomes manual; ones undone / deleted before are no longer counted as deleted
    static func addManual(_ new: [String]) {
        var list = terms
        let newKeys = Set(new.map { $0.lowercased() })
        var auto = autoTerms.filter { !newKeys.contains($0.lowercased()) }
        let have = Set(list.map { $0.lowercased() })
        let fresh = new.filter { !have.contains($0.lowercased()) }
        var overflow = list.count + fresh.count - maxTerms
        while overflow > 0, let oldest = list.first(where: { auto.contains($0) }) {
            list.removeAll { $0 == oldest }
            auto.removeAll { $0 == oldest }
            overflow -= 1
        }
        list = parse((list + fresh).joined(separator: "\n"))
        terms = list
        autoTerms = auto.filter { list.contains($0) }
        unreject(new)
    }

    /// Called after the user edits the dictionary on the dictionary page: words no longer in the dictionary lose their "learned" mark too.
    /// before: the dictionary before the edit (without it, deleted words aren't recorded). A deleted learned word is recorded,
    /// so next time a correction asks first and doesn't add it back automatically;
    /// a deleted word added back by hand is no longer counted as deleted
    static func edited(before: [String]? = nil) {
        let now = terms
        let auto = autoTerms
        if let before {
            let nowKeys = Set(now.map { $0.lowercased() })
            reject(before.filter { auto.contains($0) && !nowKeys.contains($0.lowercased()) })
            unreject(now.filter { !before.contains($0) })
        }
        autoTerms = auto.filter { now.contains($0) }
    }

    /// Whether something was corrected to this word before (only looks, doesn't record)
    static func seenBefore(_ to: String) -> Bool {
        seenOnce.contains(to.lowercased())
    }

    /// Record "corrected to this word": learn it the next time something is corrected to it
    static func noteSeen(_ to: String) {
        let key = to.lowercased()
        if !seenOnce.contains(key) { seenOnce += [key] }
    }

    // MARK: For self-tests

    /// For debug commands testing word learning before / after (they used to read and write the UserDefaults keys vocabulary / vocabularyAuto /
    /// vocabularySeenOnce directly,
    /// those keys are unused now): let saved = Vocabulary.snapshotForTesting(); Vocabulary.replaceForTesting(.init()); …; Vocabulary.replaceForTesting(saved)
    static func snapshotForTesting() -> VocabularyStore.Lists { store.read() }
    static func replaceForTesting(_ lists: VocabularyStore.Lists) { store.update { $0 = lists } }
    /// Swap in a temporary dictionary (self-tests don't touch this app's own copy)
    static func useStoreForTesting(_ s: VocabularyStore) { store = s }
}

/// This app has no main menu (menu bar app), so ⌘X / ⌘C / ⌘V / ⌘A / ⌘Z don't work in text fields by default:
/// forward them straight to the current text field here
enum EditKeys {
    static func handle(_ e: NSEvent, from sender: Any?) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let k = e.charactersIgnoringModifiers?.lowercased() else { return false }
        let sel: Selector?
        switch (mods, k) {
        case (.command, "x"): sel = #selector(NSText.cut(_:))
        case (.command, "c"): sel = #selector(NSText.copy(_:))
        case (.command, "v"): sel = #selector(NSText.paste(_:))
        case (.command, "a"): sel = #selector(NSText.selectAll(_:))
        case (.command, "z"): sel = Selector(("undo:"))
        case ([.command, .shift], "z"): sel = Selector(("redo:"))
        default: sel = nil
        }
        guard let sel else { return false }
        return NSApp.sendAction(sel, to: nil, from: sender)
    }
}

final class EditingWindow: NSWindow {
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        EditKeys.handle(e, from: self) || super.performKeyEquivalent(with: e)
    }
}
