import AppKit
import CryptoKit
import Foundation
import Security

/// The dictionary (four lists: words, auto-learned, removed, seen once) is stored encrypted, no longer in plain text in UserDefaults:
/// `defaults read here.say.mac vocabulary` used to read out the whole thing, which is exactly how other apps' "import" read it.
/// - File: ~/Library/Application Support/SayHere/vocabulary.<bundle id>.enc, holding JSON encrypted with AES-GCM (CryptoKit):
///   a 4-byte header "SHV1", then nonce + ciphertext + tag;
/// - Key: 256 random bits, stored in the keychain (service <bundle id>.vocabulary). Like the sign-in token (AuthToken in
///   Account.swift), it's a generic password item in the legacy login keychain: our app created the item, so it reads it without a
///   prompt; when another app reads it, the system prompts the user;
/// - The release (here.say.mac) and the test build (here.say.mac.test) share the Application Support/SayHere folder,
///   but the file name and keychain service both include the bundle id: each has its own key and file, and migrates from its own
///   UserDefaults domain;
/// - The command-line debug build (.build/debug/SayHere) has no bundle id and is ad-hoc re-signed on every build, so a keychain item
///   would prompt after every build: its key lives next to the file in vocabulary.debug.key instead (debug build only; encryption
///   protects nothing there).
///   When debugging, the SAYHERE_VOCAB_DIR environment variable can point to another folder (debug build only).
/// Read into memory once (under a lock), and later reads come from memory; changes are written back to the file synchronously.
///
/// Migration: on the first read after each launch, check whether UserDefaults still has the four plain-text keys (left by old
/// versions, or written back by an old version / debug code); if so, merge them into the encrypted file (existing words untouched,
/// extra words from the plain text appended), and delete the plain-text keys once the write succeeds.
final class VocabularyStore: @unchecked Sendable {
    struct Lists: Codable, Equatable {
        var terms: [String] = []
        var auto: [String] = []
        /// Learned words that were undone or deleted from the dictionary (lowercase): asked about first when fixed again, not added
        /// automatically (Vocabulary.rejected).
        /// 0.6.0 and 0.6.1 were "ask first, add on click" and neither read nor wrote it; entries from earlier versions still count
        var rejected: [String] = []
        var seenOnce: [String] = []
        /// Words learned while a text field is still being tracked and not yet final (CorrectionLearner): not passed to recognition; the mark
        /// is cleared at settling if they still hold.
        /// Stored in the file: if the app crashes / is force-quit they're still marked, and get removed on the next file read (see load)
        var tentative: [String] = []

        init(terms: [String] = [], auto: [String] = [], rejected: [String] = [], seenOnce: [String] = [], tentative: [String] = []) {
            self.terms = terms
            self.auto = auto
            self.rejected = rejected
            self.seenOnce = seenOnce
            self.tentative = tentative
        }

        /// Old files stay readable when fields are added later
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            terms = try c.decodeIfPresent([String].self, forKey: .terms) ?? []
            auto = try c.decodeIfPresent([String].self, forKey: .auto) ?? []
            rejected = try c.decodeIfPresent([String].self, forKey: .rejected) ?? []
            seenOnce = try c.decodeIfPresent([String].self, forKey: .seenOnce) ?? []
            tentative = try c.decodeIfPresent([String].self, forKey: .tentative) ?? []
        }

        var isEmpty: Bool { terms.isEmpty && auto.isEmpty && rejected.isEmpty && seenOnce.isEmpty && tentative.isEmpty }

        /// Learned words left "not final" by the last run (the app crashed / was force-quit while tracking): removed from the dictionary,
        /// marks cleared. Manually added ones (not in auto) are left alone
        func droppingLeftoverTentative() -> Lists {
            guard !tentative.isEmpty else { return self }
            var out = self
            let leftover = Set(tentative)
            out.terms.removeAll { leftover.contains($0) && auto.contains($0) }
            out.auto.removeAll { leftover.contains($0) }
            out.tentative = []
            return out
        }
    }

    /// Where the key lives: the keychain for release / test builds; a file for the command-line debug build
    enum KeySource {
        case keychain(service: String)
        case file(URL)
        /// Self-tests only: the key is never available (simulates a locked keychain or the user declining)
        case unavailableForTesting
    }

    /// The four keys formerly stored in plain text in UserDefaults (switches like vocabularyAutoLearn, vocabularyRememberRemoved stay in
    /// UserDefaults)
    static let plainKeys = (terms: "vocabulary", auto: "vocabularyAuto", rejected: "vocabularyRejected", seenOnce: "vocabularySeenOnce")
    static var allPlainKeys: [String] { [plainKeys.terms, plainKeys.auto, plainKeys.rejected, plainKeys.seenOnce] }

    /// The dictionary changed (posted on the main thread, once per run-loop turn however many changes): the main window redraws on it
    /// (see Prefs.start)
    static let changed = Notification.Name("SayHereVocabularyChanged")

    let file: URL
    let keySource: KeySource
    private let defaults: UserDefaults

    // All state is guarded by lock; nothing that can block, like file or keychain reads, happens inside it (a keychain prompt waits
    // indefinitely), only in-memory changes
    private let lock = NSLock()
    /// The dictionary as read (normally)
    private var cache: Lists?
    /// Words added before the dictionary could be read (still reading at launch, or the key unavailable): merged in once it's read.
    /// Also stashed in the plain-text UserDefaults keys so they survive quitting (merged in on the next successful read like old versions'
    /// plain text, and deleted once the write is verified)
    private var pending: Lists?
    /// The file exists but the key can't be had (keychain locked, the user clicked Deny in the prompt, a keychain error): not treated as
    /// an empty dictionary; retry later
    private var keyUnavailable = false
    private var loading = false
    private var key: SymmetricKey?
    /// The plain-text keys have been merged into memory: deleted only after the next file write is decrypted and verified to match
    private var plainFolded = false
    private var notifyPending = false
    private var savePending = false
    /// In the app (after preload): the main thread only reads memory, and file reads, keychain access and file writes go to the io queue;
    /// the command line (debug commands, self-tests) doesn't preload: reads and writes stay synchronous on the calling thread, with
    /// results right away
    private var background = false
    private let io = DispatchQueue(label: "sayhere.vocabulary.io", qos: .userInitiated)
    private var retryTimer: Timer?
    private var observers: [Any] = []

    private static let magic = Data("SHV1".utf8)
    /// Additional authenticated data: the ciphertext is bound to this purpose, so something encrypted elsewhere with the same key can't
    /// pass for it
    private static let aad = Data("SayHere vocabulary v1".utf8)

    init(file: URL, key: KeySource, defaults: UserDefaults = .standard) {
        self.file = file
        self.keySource = key
        self.defaults = defaults
    }

    /// This app's own store (separate per bundle id)
    static func standard() -> VocabularyStore {
        // The same folder as Storage.appName (release, test and debug builds all live here, with different file names)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
        if let id = Bundle.main.bundleIdentifier, !id.isEmpty {
            return VocabularyStore(file: support.appendingPathComponent("vocabulary.\(id).enc"), key: .keychain(service: id + ".vocabulary"))
        }
        // Command-line debug build: the key sits next to the file (debugging only, see the notes above)
        let dir = ProcessInfo.processInfo.environment["SAYHERE_VOCAB_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        return VocabularyStore(file: dir.appendingPathComponent("vocabulary.debug.enc"), key: .file(dir.appendingPathComponent("vocabulary.debug.key")))
    }

    /// A throwaway dictionary for debug commands and self-checks (--learn-check, --cloud-stream…): a temporary folder, the key in a
    /// file, a separate preferences domain, never touching the app's real dictionary. Deleted when the process exits
    /// (removeTemporaries, called via atexit in main.swift)
    static func temporary() -> VocabularyStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-vocab-selftest-\(UUID().uuidString)", isDirectory: true)
        let s = VocabularyStore(file: dir.appendingPathComponent("vocabulary.enc"), key: .file(dir.appendingPathComponent("vocabulary.key")),
                                defaults: MemoryDefaults())
        s.scratch = dir
        claimScratch(dir)
        tempLock.withLock { temporaries.append(s) }
        return s
    }

    // MARK: Cleaning up after self-checks

    nonisolated(unsafe) private static var temporaries: [VocabularyStore] = []
    private static let tempLock = NSLock()
    /// The throwaway dictionary's temporary folder (only set for ones made by temporary(); its settings live only in memory, see
    /// MemoryDefaults)
    private var scratch: URL?

    /// Deletes this throwaway dictionary's files (does nothing for one that isn't throwaway)
    func removeScratch() {
        guard let dir = scratch else { return }
        flush()
        try? FileManager.default.removeItem(at: dir)
        Self.tempLock.withLock { Self.temporaries.removeAll { $0 === self } }
    }

    /// Deletes the throwaway dictionaries this process created and hasn't deleted yet (at exit)
    static func removeTemporaries() {
        for s in tempLock.withLock({ temporaries }) { s.removeScratch() }
    }

    /// Records in the temporary folder which process created it (owner.pid): cleanup only deletes folders whose creating process is
    /// gone, so even a long-running evaluation won't have its folder deleted by another session
    static func claimScratch(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "\(getpid())".write(to: dir.appendingPathComponent("owner.pid"), atomically: true, encoding: .utf8)
    }

    /// The pid of the process that created this temporary folder (owner.pid; for SayHere-vocab-store-test-<pid>, taken from the name)
    static func scratchOwner(_ dir: URL) -> Int32? {
        if let s = try? String(contentsOf: dir.appendingPathComponent("owner.pid"), encoding: .utf8), let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return pid
        }
        let name = dir.lastPathComponent
        return name.hasPrefix("SayHere-vocab-store-test-") ? Int32(name.dropFirst("SayHere-vocab-store-test-".count)) : nil
    }

    /// Name prefixes of the temporary folders of self-checks and debug commands
    static let scratchPrefixes = ["SayHere-vocab-selftest-", "SayHere-vocab-store-test-", "sayhere-contrib-check-"]

    /// Name prefixes of preferences domains used by self-checks in older versions (self-check settings now live only in memory and no
    /// domain is created; empty files left from before are found by these and deleted)
    static let selfTestPrefixes = ["SayHere.vocab-selftest.", "SayHere.learn-test.", "SayHere.contrib-check.", "SayHere.selftest.",
                                   "SayHere.vocab-store-test"]

    /// Leftovers from earlier self-checks: self-check preferences domain files untouched for over half an hour (after a domain was
    /// cleared, the preferences service used to write the empty file back); temporary folders whose creating process is gone (a killed
    /// self-check had no chance to delete them). Old folders without a recorded pid go by half an hour untouched
    static func sweepStaleSelfTests() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-1800)
        func stale(_ url: URL) -> Bool { ((try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date).map { $0 < cutoff } ?? false }
        let prefs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        for name in (try? fm.contentsOfDirectory(atPath: prefs.path)) ?? []
            where name.hasSuffix(".plist") && selfTestPrefixes.contains(where: { name.hasPrefix($0) }) && stale(prefs.appendingPathComponent(name)) {
            try? fm.removeItem(at: prefs.appendingPathComponent(name))   // an empty domain nobody uses: delete the file directly (clearing it would make the preferences service write another empty file)
        }
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where scratchPrefixes.contains(where: { name.hasPrefix($0) }) {
            let dir = tmp.appendingPathComponent(name)
            let gone: Bool
            if let pid = scratchOwner(dir) { gone = pid != getpid() && kill(pid, 0) != 0 && errno == ESRCH } else { gone = stale(dir) }
            if gone { try? fm.removeItem(at: dir) }
        }
    }

    // MARK: Reading and writing

    /// Read. Called on the main thread in the app, it only reads memory: until the file has been read it returns what's known (the
    /// stash), and once the background read finishes, a changed notification triggers a redraw
    func read() -> Lists {
        let (now, mustLoad): (Lists?, Bool) = lock.withLock {
            if let cache { return (cache, false) }
            return (nil, !(background && Thread.isMainThread))
        }
        if let now { return now }
        if mustLoad { load(allowUI: true) } else { loadInBackground(allowUI: false) }
        return lock.withLock { cache ?? pending ?? Lists() }
    }

    /// Make a change; writes the file and notifies only if something actually changed. Returns whether it did.
    /// Before the dictionary has been read (still reading, key unavailable), changes go to the stash, kept in the plain-text keys and
    /// merged in once it's read
    @discardableResult
    func update(_ change: (inout Lists) -> Void) -> Bool {
        // The stash starts from what's already in the plain-text keys (on the first launch after upgrading with the keychain unreadable, the
        // old version's words are still there and mustn't be overwritten by new ones)
        let plainNow = hasPlain ? readPlain() : nil
        let result: (changed: Bool, loaded: Bool, snapshot: Lists?) = lock.withLock {
            if var lists = cache {
                let before = lists
                change(&lists)
                guard lists != before else { return (false, true, nil) }
                cache = lists
                return (true, true, nil)
            }
            var lists = pending ?? plainNow ?? Lists()
            let before = lists
            change(&lists)
            guard lists != before else { return (false, false, nil) }
            pending = lists
            return (true, false, lists)
        }
        guard result.changed else { return false }
        if result.loaded {
            scheduleSave()
        } else if let p = result.snapshot {
            writePlain(p)   // stash: survives quitting
            if !(background && Thread.isMainThread) { load(allowUI: true) } else { loadInBackground(allowUI: false) }
        }
        notifySoon()
        return true
    }

    /// Called at app launch: from then on the main thread never waits on the file or keychain; reads once in the background first (the
    /// first read may show a keychain prompt, which only blocks the background queue).
    /// If it can't read, retries every minute, on screen unlock and on wake (without prompting)
    func preload() {
        lock.withLock { background = true }
        loadInBackground(allowUI: true)
        DispatchQueue.main.async { self.watchForRetry() }
    }

    /// The dictionary can't be read right now (keychain locked or access not allowed): the UI says so, and words added now are stashed
    var isUnavailable: Bool { lock.withLock { keyUnavailable && cache == nil } }

    /// The user clicked "Try Again": read again, this time allowing a keychain prompt
    func retry() { loadInBackground(allowUI: true) }

    /// Waits for queued file writes to finish (called before the app quits, at most timeout seconds: the background may be stuck on a
    /// keychain prompt, so it can't wait forever)
    func flush(timeout: Double = 2) {
        let done = DispatchSemaphore(value: 0)
        io.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Self-tests only: drop the in-memory copy so the next read goes back to the file / keychain (like a relaunch)
    func dropCacheForTesting() {
        lock.withLock {
            cache = nil
            key = nil
            pending = nil
            keyUnavailable = false
            plainFolded = false
        }
    }

    // MARK: Reading the file

    private func loadInBackground(allowUI: Bool) {
        io.async { self.load(allowUI: allowUI) }
    }

    /// Reads the file and gets the key (outside the lock), then swaps the result in under the lock. Only one read at a time
    private func load(allowUI: Bool) {
        let go: Bool = lock.withLock {
            guard cache == nil, !loading else { return false }
            loading = true
            return true
        }
        guard go else { return }
        var lists = Lists()
        var cleaned = false   // removed "not final" words left by the last run: the file must be written back
        var gotKey: SymmetricKey?
        var ok = true
        if FileManager.default.fileExists(atPath: file.path) {
            switch fetchKey(allowUI: allowUI) {
            case .found(let k):
                gotKey = k
                if let data = try? Data(contentsOf: file), let l = Self.open(data, key: k) {
                    // The file is only read on the first read after launch (or when it couldn't be read before and now can): anything still marked
                    // "not final" in it was left by the last run
                    lists = l.droppingLeftoverTentative()
                    cleaned = lists != l
                } else {
                    // The file is corrupt, or doesn't match the key: rename it with a timestamp and keep it (no deleting), and start empty
                    setAside("can't decrypt")
                }
            case .missing, .badLength:
                // The keychain item is missing (deleted), or isn't the length we write: the file can't be decrypted, so it's likewise renamed and
                // kept
                setAside("no key")
            case .unavailable:
                ok = false
            }
        }
        let plain = hasPlain ? readPlain() : nil
        let changed: Bool = lock.withLock {
            loading = false
            guard ok else {
                // Can't read: the UI shows what's known for now (from the plain-text keys: left by old versions or stashed before, plus what was
                // stashed during this run)
                keyUnavailable = true
                if let plain { pending = Self.merge(pending ?? Lists(), plain: plain) }
                return false
            }
            keyUnavailable = false
            if let gotKey { key = gotKey }
            var merged = lists
            // Merge in what was added before the read (the in-memory stash) and the plain-text keys (stashed, or left by old versions); the
            // plain-text keys are deleted only after the write is verified
            if let p = pending { merged = Self.merge(merged, plain: p) }
            if let plain { merged = Self.merge(merged, plain: plain); plainFolded = true }
            pending = nil
            cache = merged
            return merged != lists || plain != nil || cleaned
        }
        if !ok {
            DispatchQueue.main.async { self.startRetryTimer() }
            notifySoon()   // the UI shows "can't be read right now"
            return
        }
        DispatchQueue.main.async { self.stopRetryTimer() }
        if changed { scheduleSave() }
        notifySoon()
    }

    // MARK: Writing the file

    /// In the app: queued on io (several changes in a row write only the last version). Command line: written synchronously right away
    private func scheduleSave() {
        let bg: Bool = lock.withLock {
            if background { if savePending { return true } ; savePending = true }
            return background
        }
        if bg {
            io.async {
                self.lock.withLock { self.savePending = false }
                self.saveNow()
            }
        } else {
            saveNow()
        }
    }

    private func saveNow() {
        guard let lists = lock.withLock({ cache }) else { return }
        let k = lock.withLock { key } ?? obtainKey()
        guard let k else {
            Diag.log("SayHere vocabulary: no key, keeping changes in memory (plain keys kept)")
            return
        }
        lock.withLock { key = k }
        guard write(lists, key: k) else { return }
        // Plain-text keys: deleted only after the file is reread with the key, decrypted, and verified to match what was just written
        let fold = lock.withLock { plainFolded }
        if fold, let data = try? Data(contentsOf: file), Self.open(data, key: k) == lists {
            deletePlain()
            lock.withLock { plainFolded = false }
        }
    }

    private func write(_ lists: Lists, key k: SymmetricKey) -> Bool {
        do {
            let json = try JSONEncoder().encode(lists)
            let box = try AES.GCM.seal(json, using: k, authenticating: Self.aad)
            guard let combined = box.combined else { return false }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (Self.magic + combined).write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            Diag.log("SayHere vocabulary save: \(error)")
            return false
        }
    }

    static func open(_ data: Data, key: SymmetricKey) -> Lists? {
        guard data.count > magic.count, data.prefix(magic.count) == magic,
              let box = try? AES.GCM.SealedBox(combined: Data(data.dropFirst(magic.count))),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
        return try? JSONDecoder().decode(Lists.self, from: plain)
    }

    /// A file that can't be decrypted is renamed and kept: timestamped, one copy each time, never deleted automatically (it can still be
    /// decrypted if the key turns up later)
    private func setAside(_ why: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        var aside = URL(fileURLWithPath: file.path + ".unreadable-" + f.string(from: Date()))
        var n = 1
        while FileManager.default.fileExists(atPath: aside.path) {
            n += 1
            aside = URL(fileURLWithPath: file.path + ".unreadable-" + f.string(from: Date()) + "-\(n)")
        }
        try? FileManager.default.moveItem(at: file, to: aside)
        Diag.log("SayHere vocabulary: \(why), moved \(file.lastPathComponent) aside to \(aside.lastPathComponent)")
    }

    // MARK: Retrying when unreadable

    private func watchForRetry() {
        guard observers.isEmpty else { return }
        let retry: (Notification) -> Void = { [weak self] _ in
            guard let self, self.lock.withLock({ self.keyUnavailable && self.cache == nil }) else { return }
            self.loadInBackground(allowUI: false)
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil,
                                                                             queue: .main, using: retry))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                           queue: .main, using: retry))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification,
                                                                           object: nil, queue: .main, using: retry))
    }

    private func startRetryTimer() {
        guard retryTimer == nil else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.loadInBackground(allowUI: false) }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    private func stopRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    // MARK: Plain-text keys (migration, stash)

    private var hasPlain: Bool { Self.allPlainKeys.contains { defaults.object(forKey: $0) != nil } }

    private func readPlain() -> Lists {
        Lists(terms: defaults.stringArray(forKey: Self.plainKeys.terms) ?? [],
              auto: defaults.stringArray(forKey: Self.plainKeys.auto) ?? [],
              rejected: defaults.stringArray(forKey: Self.plainKeys.rejected) ?? [],
              seenOnce: defaults.stringArray(forKey: Self.plainKeys.seenOnce) ?? [])
    }

    /// The stash (the dictionary before it could be read): written whole into the plain-text keys (the stash starts from what's already
    /// in them, so old versions' words are included)
    private func writePlain(_ p: Lists) {
        defaults.set(p.terms, forKey: Self.plainKeys.terms)
        defaults.set(p.auto, forKey: Self.plainKeys.auto)
        defaults.set(p.rejected, forKey: Self.plainKeys.rejected)
        defaults.set(p.seenOnce, forKey: Self.plainKeys.seenOnce)
    }

    private func deletePlain() {
        Self.allPlainKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    /// Merges plain text into the encrypted lists: on the first migration the encrypted side is empty, so it's moved over as is;
    /// plain-text keys that show up later (an old version reinstalled and words added, or debug code writing them back): existing words
    /// untouched, extra ones from the plain text appended
    static func merge(_ base: Lists, plain: Lists) -> Lists {
        if base.isEmpty { return plain }
        var out = base
        var have = Set(base.terms.map { $0.lowercased() })
        var added: [String] = []
        for t in plain.terms where out.terms.count < Vocabulary.maxTerms && have.insert(t.lowercased()).inserted {
            out.terms.append(t)
            added.append(t)
        }
        let plainAuto = Set(plain.auto)
        out.auto += added.filter { plainAuto.contains($0) && !out.auto.contains($0) }
        func union(_ a: [String], _ b: [String], limit: Int) -> [String] {
            var seen = Set<String>()
            return Array((a + b).filter { seen.insert($0).inserted }.suffix(limit))
        }
        out.rejected = union(base.rejected, plain.rejected, limit: 500)
        out.seenOnce = union(base.seenOnce, plain.seenOnce, limit: 200)
        out.tentative = union(base.tentative, plain.tentative, limit: 100).filter { out.terms.contains($0) }
        return out
    }

    // MARK: Key

    private enum KeyState {
        case found(SymmetricKey)
        case missing
        /// The keychain has the item, but it isn't 32 bytes (not a key we wrote)
        case badLength
        /// It exists but can't be had (the user declined, the keychain is locked or failed): don't create a new one, or the old file could
        /// never be decrypted again
        case unavailable
    }

    /// allowUI = false: fail instead of prompting (keychain unlock, authorization); for automatic retries
    private func fetchKey(allowUI: Bool) -> KeyState {
        switch keySource {
        case .keychain(let service):
            var q = Self.keychainQuery(service)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            if !allowUI { q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            if status == errSecItemNotFound { return .missing }
            guard status == errSecSuccess, let data = out as? Data else {
                Diag.log("SayHere vocabulary keychain read: \(status)")
                return .unavailable
            }
            guard data.count == 32 else { return .badLength }
            return .found(SymmetricKey(data: data))
        case .file(let url):
            guard let data = try? Data(contentsOf: url), data.count == 32 else { return .missing }
            return .found(SymmetricKey(data: data))
        case .unavailableForTesting:
            return .unavailable
        }
    }

    /// Used when writing the file (on the io queue or the command line): use the existing key, or create one
    private func obtainKey() -> SymmetricKey? {
        switch fetchKey(allowUI: true) {
        case .found(let k): return k
        case .unavailable: return nil
        case .missing, .badLength: break
        }
        let k = SymmetricKey(size: .bits256)
        let data = k.withUnsafeBytes { Data($0) }
        switch keySource {
        case .keychain(let service):
            var q = Self.keychainQuery(service)
            q[kSecValueData as String] = data
            // Not ThisDeviceOnly: the dictionary moves along to a new Mac (Migration Assistant moves the login keychain)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            var status = SecItemAdd(q as CFDictionary, nil)
            if status == errSecDuplicateItem {
                // An item already exists: if another thread just created it, use it; replace its contents only if the length is wrong (it can't
                // decrypt anything)
                switch fetchKey(allowUI: true) {
                case .found(let existing): return existing
                case .badLength:
                    status = SecItemUpdate(Self.keychainQuery(service) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                default: return nil
                }
            }
            guard status == errSecSuccess else {
                Diag.log("SayHere vocabulary keychain save: \(status)")
                return nil
            }
        case .file(let url):
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                Diag.log("SayHere vocabulary key file: \(error)")
                return nil
            }
        case .unavailableForTesting:
            return nil
        }
        return k
    }

    private static func keychainQuery(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "key"]
    }

    /// Self-tests only: delete the key (keychain item or key file)
    func deleteKeyForTesting() {
        lock.withLock {
            switch keySource {
            case .keychain(let service): SecItemDelete(Self.keychainQuery(service) as CFDictionary)
            case .file(let url): try? FileManager.default.removeItem(at: url)
            case .unavailableForTesting: break
            }
            key = nil
        }
    }

    // MARK: Notifications

    private func notifySoon() {
        let schedule: Bool = lock.withLock {
            guard !notifyPending else { return false }
            notifyPending = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.main.async {
            self.lock.withLock { self.notifyPending = false }
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }
}

// MARK: - Self-tests

/// Command-line self-test (doesn't touch the app's own dictionary: uses a temporary folder and in-memory settings (MemoryDefaults),
/// deleted afterwards):
///   SayHere --vocab-store-test [keychain] [folder to keep the files in]
/// Tests: migration from plain-text UserDefaults (plain-text keys deleted afterwards, switch keys untouched), reading back after a
/// "relaunch", no plain text visible in the file, plain-text keys that reappear get merged in, the old file renamed and kept when
/// the key is gone, and Vocabulary's addManual / addLearned / removeLearned / edited etc. working as before.
/// With keychain: the key goes in the keychain (service SayHere.vocab-store-test, deleted afterwards), otherwise in a file.
/// To hook it into main.swift: add a line `VocabularyStoreDebug.run(args)` next to `VocabImportDebug.run(args)`
/// In-memory UserDefaults for self-checks and debug commands (swapping in the learning switch, the dictionary's plain-text
/// migration, "Help improve Say Here" settings).
/// Creates no preferences domain and writes nothing to ~/Library/Preferences: one-off domains were used before, and after one was
/// cleared the preferences service wrote an empty file back a few seconds later, so they never got fully cleaned up
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    private let lock = NSLock()

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ url: URL?, forKey key: String) { set(url as Any?, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }
    override func synchronize() -> Bool { true }
}

enum VocabularyStoreDebug {
    static func run(_ args: [String]) {
        guard args.count >= 2, args[1] == "--vocab-store-test" else { return }
        let useKeychain = args.contains("keychain")
        let keep = args.dropFirst(2).first { $0 != "keychain" }.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let dir = keep ?? FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-vocab-store-test-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let d: UserDefaults = MemoryDefaults()   // the "old settings" the migration checks need: in memory only, no preferences file, so two sessions running at once don't collide
        let service = "SayHere.vocab-store-test"
        func source(_ name: String) -> VocabularyStore.KeySource {
            useKeychain ? .keychain(service: service + "." + name) : .file(dir.appendingPathComponent(name + ".key"))
        }
        func store(_ name: String) -> VocabularyStore {
            VocabularyStore(file: dir.appendingPathComponent(name + ".enc"), key: source(name), defaults: d)
        }
        var failed = 0
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, ok ? "" : detail())
        }

        // 1. Migration: the four plain-text keys → the encrypted file, plain-text keys deleted, switches untouched
        let words = ["Zorblax", "Kubernetes", "智谱清言", "Wispr"]
        d.set(words, forKey: plainKeysForTest.terms)
        d.set(["Wispr"], forKey: plainKeysForTest.auto)
        d.set(["cloudx"], forKey: plainKeysForTest.rejected)
        d.set(["quuxly"], forKey: plainKeysForTest.seenOnce)
        d.set(true, forKey: "vocabularyAutoLearn")
        let want = VocabularyStore.Lists(terms: words, auto: ["Wispr"], rejected: ["cloudx"], seenOnce: ["quuxly"])
        let s1 = store("main")
        check(s1.read() == want, "迁移：读到的和明文的一样", "\(s1.read())")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "迁移：明文的四个键删掉了")
        check(d.object(forKey: "vocabularyAutoLearn") as? Bool == true, "迁移：开关类的键还在")
        let data = (try? Data(contentsOf: s1.file)) ?? Data()
        check(data.prefix(4) == Data("SHV1".utf8), "文件：有文件头", "\(data.count) 字节")
        let leaks = (words + ["cloudx", "quuxly"]).filter { w in
            [w.data(using: .utf8), w.data(using: .utf16LittleEndian), w.data(using: .utf16BigEndian)].contains { $0.map { data.range(of: $0) != nil } ?? false }
        }
        check(leaks.isEmpty, "文件：里面找不到任何一个词（UTF-8 / UTF-16）", "\(leaks)")
        let perms = (try? FileManager.default.attributesOfItem(atPath: s1.file.path))?[.posixPermissions] as? Int
        check(perms == 0o600, "文件：权限 600", "\(String(perms ?? 0, radix: 8))")

        // 2. "Relaunch": a new instance reads from the file
        check(store("main").read() == want, "重启后读回来一样")

        // 3. Plain-text keys reappear (written by an old version / debug code): merged in, existing ones untouched, then deleted
        d.set(["Newword", "kubernetes"], forKey: plainKeysForTest.terms)
        d.set(["Newword"], forKey: plainKeysForTest.auto)
        d.set(["cloudx", "zzrej"], forKey: plainKeysForTest.rejected)
        let s3 = store("main")
        let merged = s3.read()
        check(merged.terms == words + ["Newword"] && merged.auto == ["Wispr", "Newword"] && merged.rejected == ["cloudx", "zzrej"]
              && merged.seenOnce == ["quuxly"], "又冒出明文：并进来（重复的不加）", "\(merged)")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "又冒出明文：并完删掉")

        // 4. Changes are written back to the file right away
        s3.update { $0.terms.append("Zeta") }
        check(store("main").read().terms.last == "Zeta", "改完写回：新实例读得到")

        // 5. Key gone: the old file is renamed and kept, start empty, and writing works afterwards
        s3.deleteKeyForTesting()
        let s5 = store("main")
        check(s5.read().isEmpty, "钥匙没了：从空的开始")
        func asides() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("main.enc.unreadable-") }
        }
        check(asides().count == 1, "钥匙没了：旧文件带时间戳改名留着", "\(asides())")
        s5.update { $0.terms = ["Again"] }
        check(store("main").read().terms == ["Again"], "钥匙没了之后：新钥匙、新文件能读写")
        store("main").deleteKeyForTesting()
        _ = store("main").read()
        check(asides().count == 2, "又一次钥匙没了：再留一份，前一份不删", "\(asides())")
        store("main").update { $0.terms = ["Base"] }

        // 5b. Key unavailable (keychain locked, Deny clicked): not treated as empty, not renamed; words added meanwhile are stashed in the
        // plain-text keys, merged in once readable, and the plain text is deleted after the write is verified
        let locked = VocabularyStore(file: dir.appendingPathComponent("main.enc"), key: .unavailableForTesting, defaults: d)
        check(locked.read().isEmpty && locked.isUnavailable, "钥匙拿不到：标成读不到")
        check(FileManager.default.fileExists(atPath: locked.file.path) && asides().count == 2, "钥匙拿不到：文件原样不动")
        locked.update { $0.terms.append("Later") }
        check(locked.read().terms == ["Later"] && d.stringArray(forKey: plainKeysForTest.terms) == ["Later"], "钥匙拿不到：新加的暂存（明文键）")
        let unlocked = store("main")
        check(unlocked.read().terms == ["Base", "Later"], "钥匙拿到了：暂存的并进去", "\(unlocked.read())")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "钥匙拿到了：写好核对后删掉暂存的明文")
        check(store("main").read().terms == ["Base", "Later"], "钥匙拿到了：重启后读回来")

        // 5c. As in the app (after preload): reads and changes on the main thread touch neither the file nor the keychain; the I/O finishes
        // in the background
        let bgFile = dir.appendingPathComponent("bg.enc")
        let seed = store("bg")
        seed.update { $0.terms = ["Seed"] }
        let bg = store("bg")
        bg.preload()
        var waited = 0.0
        while bg.read().terms != ["Seed"], waited < 3 { Thread.sleep(forTimeInterval: 0.05); waited += 0.05 }
        check(bg.read().terms == ["Seed"], "后台：preload 之后读到", "\(bg.read())")
        let t0 = Date()
        bg.update { $0.terms.append("Fast") }
        check(Date().timeIntervalSince(t0) < 0.05 && bg.read().terms == ["Seed", "Fast"], "后台：主线程上改马上生效、不等写文件")
        waited = 0
        while store("bg").read().terms != ["Seed", "Fast"], waited < 3 { Thread.sleep(forTimeInterval: 0.05); waited += 0.05 }
        check(store("bg").read().terms == ["Seed", "Fast"], "后台：随后写进文件", "\(bgFile.lastPathComponent)")

        // 6. Vocabulary's rules work as before (with a temporary dictionary swapped in)
        let api = store("api")
        let original = Vocabulary.store
        Vocabulary.useStoreForTesting(api)
        Vocabulary.addManual(["Alpha", "Beta"])
        check(Vocabulary.terms == ["Alpha", "Beta"], "addManual", "\(Vocabulary.terms)")
        check(Vocabulary.addLearned(["Gamma"]) == ["Gamma"] && Vocabulary.terms == ["Alpha", "Beta", "Gamma"] && Vocabulary.isAuto("Gamma"), "addLearned")
        check(Vocabulary.addLearned(["gamma"]) == ["gamma"] && Vocabulary.terms == ["Alpha", "Beta", "Gamma"],
              "addLearned：已经有了（不分大小写）不重复加，照样算在词表里")
        Vocabulary.terms.removeAll { $0 == "Gamma" }
        Vocabulary.edited()
        check(Vocabulary.terms == ["Alpha", "Beta"] && !Vocabulary.autoTerms.contains("Gamma"), "edited：删掉的词不再标成学到的", "\(Vocabulary.terms)")
        check(Vocabulary.addLearned(["Gamma"]) == ["Gamma"] && Vocabulary.isAuto("Gamma"), "删掉之后还能再加（edited() 不给 before 就不记删过的词）")
        Vocabulary.addManual(["Gamma"])
        check(Vocabulary.terms == ["Alpha", "Beta", "Gamma"] && !Vocabulary.isAuto("Gamma"), "addManual：学到的词手动再加一次，改成手动的")
        let seenFirst = Vocabulary.seenBefore("Delta")
        Vocabulary.noteSeen("delta")
        check(!seenFirst && Vocabulary.seenBefore("DELTA"), "seenBefore / noteSeen（不分大小写）")
        check(Vocabulary.addLearned(["Delta"]) == ["Delta"] && !Vocabulary.seenBefore("Delta"), "addLearned：加进去之后“见过一次”的记录消掉")
        Vocabulary.terms.removeAll { $0 == "Delta" }
        Vocabulary.edited()
        // Dictionary full: later learned words don't push out those in protecting (added earlier in the same tracking)
        let keepLists = Vocabulary.snapshotForTesting()
        Vocabulary.replaceForTesting(.init())
        Vocabulary.terms = (1...299).map { "M\($0)" }
        Vocabulary.addLearned(["Old"])
        let first = Vocabulary.addLearnedTracked(["Epsilon"])
        check(first.added.first?.evicted == "Old" && Vocabulary.terms.last == "Epsilon", "满了：挤掉最旧的学到的词", "\(first.added)")
        let second = Vocabulary.addLearnedTracked(["Zeta"], protecting: ["Epsilon"])
        check(second.added.isEmpty && Vocabulary.terms.last == "Epsilon" && !Vocabulary.has("Zeta"), "protecting：不挤掉同一次先加的，放不下就不加",
              "\(second.added) \(Vocabulary.terms.suffix(2))")
        let third = Vocabulary.addLearnedTracked(["Zeta"])
        check(third.added.first?.evicted == "Epsilon", "不保护时照旧挤掉最旧的学到的词")
        Vocabulary.replaceForTesting(keepLists)
        // Learned words not yet final: the mark is stored in the file; after a crash / force quit they're removed on the next file read
        // (manually added ones untouched)
        let crash = store("crash")
        crash.update { $0 = VocabularyStore.Lists(terms: ["Hand", "Wisp", "Kept"], auto: ["Wisp", "Kept"], tentative: ["Wisp", "Hand"]) }
        crash.flush()
        crash.dropCacheForTesting()
        let reopened = crash.read()
        check(reopened.terms == ["Hand", "Kept"] && reopened.auto == ["Kept"] && reopened.tentative.isEmpty,
              "重新打开：上次没定下来的学到的词拿掉，手动的留着，标记清空", "\(reopened)")
        crash.dropCacheForTesting()
        check(crash.read().terms == ["Hand", "Kept"], "拿掉之后写回了文件", "\(crash.read())")
        let saved = Vocabulary.snapshotForTesting()
        Vocabulary.replaceForTesting(.init())
        check(Vocabulary.terms.isEmpty, "replaceForTesting：清空")
        Vocabulary.replaceForTesting(saved)
        api.dropCacheForTesting()
        check(Vocabulary.terms == ["Alpha", "Beta", "Gamma"], "Vocabulary：重启后读回来")
        Vocabulary.useStoreForTesting(original)

        // Cleanup: keychain item, preferences domain, temporary folder
        if useKeychain { [store("main"), store("api")].forEach { $0.deleteKeyForTesting() } }

        if keep == nil { try? FileManager.default.removeItem(at: dir) } else { print("文件留在", dir.path) }
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }

    private static let plainKeysForTest = VocabularyStore.plainKeys
}
