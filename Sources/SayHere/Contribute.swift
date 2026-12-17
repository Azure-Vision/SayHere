import AppKit
import AVFoundation
import Foundation

/// "Help improve Say Here": with the user's consent, upload recordings to say.here for evaluation,
/// training our own models and finding the causes of errors.
/// A separate switch from anonymous stats (Telemetry): that one has numbers only, no content; this one includes content.
/// - Where it's chosen (one switch, never asked separately anywhere):
///   a row under the sign-in step of onboarding (title, one sentence, the switch,
///   "Learn more"; see Onboarding's ImproveRow), not a step of its own and no consent window;
///   the same switch is in Settings → General; turning it on or off takes effect right away.
/// - How the switch starts out: the backend sends contrib_default in /api/auth/me ("on" | "ask",
///   worked out from the request's country and state and the regions this account has been in),
///   **and** this Mac's system region is one of the default-on places (defaultOnRegions:
///   US, Japan, Hong Kong, New Zealand); only then is it on (defaultOn);
///   anything missing or mismatched means off. The backend can switch any place to off at any
///   time (no release needed); adding a place needs both the backend and defaultOnRegions.
///   When the row is on and visible on screen (rowShown): record the notice, timed when it appeared
///   — the onboarding sign-in step (new users, opened just to sign in, switched accounts),
///   or the same row on the Settings → Data and Privacy page (source settings;
///   for sign-ins from Settings → Account, the account page only has a link to that page);
///   clicking "Continue" or just closing the window afterwards both count. Left on, it uploads as on by default (default_on).
///   Turned on by the user (in onboarding, on the account page, in Settings):
///   recorded as consent (text version, time, where it was turned on); off: no uploads.
///   Existing users (signed in on this Mac when updating to this version, markExistingAccount) need no notice,
///   and default-on uploads go straight out; every other account (signed in only in this version, or switched to)
///   uploads by default only after the notice (needsNotice; the row on Home's "You're all set" card counts too).
///   Each upload records the basis it was accepted on (finish's meta: basis consent / default_on with the matching version and time).
/// - Recordings transcribed on device aren't uploaded (decided when recording starts): with on-device transcription chosen,
///   or the cloud unavailable, the audio never leaves this Mac, and that promise must hold.
/// - Consent is recorded per account, with the text version (consentVersion): never chosen, switched to an account that never chose,
///   or consent to text older than oldestConsent all count as not chosen, and nothing is uploaded.
///   Not recorded while signed out (recorded under an empty account, it would count for whoever signs in next).
/// - Needs a sign-in with a readable token (when Features.account is on): without a token the backend can't
///   tie the upload to an account, and neither deleting the account nor clicking "Delete" would reach it.
///   When the keychain briefly can't read the token (locked, access rules mismatched after re-signing),
///   the app still counts as signed in: then nothing is uploaded or deleted, and the queue waits until it's readable.
/// - Who a recording belongs to: noted when recording starts (.contribute.json: account, contributor ID,
///   consented text version, whether it was on); queued only if that still holds when processing finishes —
///   processing takes tens of seconds, and if meanwhile the user signed out and someone else signed in,
///   clicked delete, or turned it off, that recording isn't uploaded. Each queued entry records these too,
///   and they're checked again before uploading and at every step of the upload.
/// - What's uploaded: the audio (extracted from the screen recording; not the whole video),
///   the raw transcript, the final text (including the user's edits in the result card),
///   screenshots (crops and full screen), the text recognized in them, the timeline of pointing / clicks / selections
///   (only the listed actions: filtered-out scrolls and hovers recorded by older versions aren't uploaded,
///   and the local events.jsonl keeps everything as before; entries the user deleted carry
///   "removed": "card" for ones deleted in the result card (already missing from the final text),
///   "field" for ones deleted in the input field after pasting (only those visible
///   from corrections.json, which is uploaded too; scope in fieldRemovedActions) —
///   this only marks which entries, collecting nothing more; the backend uses them for a "misjudged pointing" evaluation set,
///   see removedActions), diagnostics (time per step, models used, what kind of app it was pasted into),
///   which screenshot-text lines cleanup kept (screen-filter.json), and what the user changed after pasting (corrections.json, see CorrectionRecord:
///   the pasted passage before and after, each change and the word-learning rules' verdicts;
///   what the user typed inside that passage is recorded too, but password- and key-like words aren't).
/// - Identity: recordings are stored under a random "contributor ID" (unrelated to the device ID);
///   uploads carry the sign-in token but not the device ID: the backend records the account and deletes them along with it.
///   On sign-out or account switch, take a new ID; nothing not yet uploaded gets uploaded,
///   and an upload in progress stops (it must not land under the next account).
/// - Deletion ("Delete Shared Recordings"): with the account and token at the moment of the click,
///   the backend deletes this ID's uploads, then what this account shared earlier under other IDs (other Macs, before a reinstall);
///   if one call doesn't finish (done: false), keep deleting with the same ID, and stop if the account changes
///   midway (it continues the next time that account clicks). Once delete is clicked, this ID is no longer used
///   for uploads (its queued entries removed, the upload in progress stopped) and a new ID is taken;
///   unfinished IDs are remembered per account. If the backend says this ID was already deleted (start returns accept: false,
///   reason: deleted, i.e. deleted on another Mac): take a new ID and remove this ID's entries from the queue.
/// - Not uploaded: recordings that used a password manager or Keychain Access (matched by the bundle id recorded in the events;
///   older recordings have no bundle id, so by app name, including its names in every system language);
///   a recording whose audio is over 30 MB isn't uploaded at all (rather than half of it without the audio).
/// - Uploaded 200 seconds after recording (waiting for the user to finish editing in the result card,
///   and for post-paste edit tracking to end: at most 3 minutes); offline or on backend errors, kept for next time, at most 50 recordings;
///   survives quitting the app (the queue is stored locally, separate per bundle id: test and release builds don't mix).
///   A retry reuses the same session (the backend keeps receiving it instead of starting a new one).
///   Queued or half-uploaded recordings no longer wanted (turned off, account switched, delete clicked,
///   text version changed): ones already started go on an "abort" list (stored locally)
///   so the backend discards them (finish with abort); discards that failed (offline, rate limited, app quit) are retried next time.
///   If a file upload was just cancelled, wait 5 seconds before discarding (let the PUT already sent land first).
/// Backend API:
///   POST /api/contrib/start  {contributor, session, files:[{name,type,size}]} → {accept, uploads:[{name,url,path}]}
///     (accept=false: this recording isn't wanted; reason: deleted (this ID was deleted) / sampled / daily_cap / finished)
///   PUT each url (direct upload to storage)
///   POST /api/contrib/finish {contributor, session, files:[path], meta} (meta carries the consented text version and time);
///     {contributor, session, abort: true}: discard what was already uploaded for this recording, and its record
///   POST /api/contrib/delete {contributor} → {ok, deleted, done, account} (done=false: not finished, call again with the same ID; 502: retry;
///     account=false: the token wasn't recognized, only this ID's uploads were deleted)
enum Contribute {
    /// Version of the consent text (recorded when the user turns it on, reported with uploads).
    /// 5: the switch row in onboarding, on the account page and in Settings, and its sentence
    /// "Allow your audio, screenshots and text to be used to evaluate and improve our AI models. Stored in the US. Learn more →" (2026-11-30);
    /// 4: "Share audio and screenshots to help us test and train models (stored in the US).", 3: a longer sentence (both only in test builds);
    /// 2: the old consent window, the approved full text plus a "Share recordings" button (2026-11-25)
    static let consentVersion = 5
    /// The oldest consent that still counts. Version 2's full text says more than version 3's one sentence and needs a button click,
    /// so it counts too; when the text changes materially later (must ask again), set this to the new version
    static let oldestConsent = 2

    /// The signed-in account (as Account reports it, see accountChanged; "" when signed out)
    static var account: String { settings.string(forKey: accountKey) ?? "" }

    /// Version of the notice (default on: the row shown switched on in onboarding and on the account page, the row on Home — all the same sentence
    /// — the row in Settings and the section on the privacy page). Bump it when the text changes materially: notify again.
    /// 4: the "Allow your audio, screenshots and text…" sentence (the same sentence
    /// as consentVersion 5, 2026-11-30). 3, 2: earlier sentences (test builds);
    /// early test builds recorded "notified" as soon as the notice window appeared (version 1)
    static let noticeVersion = 4
    /// New default-on users: upload only after the notice. **One-line switch**:
    /// false skips waiting for the notice, and default-on uploads go straight out
    nonisolated(unsafe) static var noticeRequired = true
    /// For tests: overrides the system region
    nonisolated(unsafe) static var regionOverride: String?

    /// Whether the backend lets this account be on by default (contrib_default in /api/auth/me and /api/auth/exchange; treated as "ask" when missing)
    static func serverDefaultChanged(_ value: String?) {
        guard !account.isEmpty else { return }
        var all = settings.dictionary(forKey: serverDefaultKey) ?? [:]
        all[account] = value == "on" ? "on" : "ask"
        settings.set(all, forKey: serverDefaultKey)
    }
    private static let serverDefaultKey = "contributeServerDefault"

    /// On by default only when the system region is one of these and the backend says on. Matches the backend's list (DEFAULT_ON):
    /// the US (except Illinois and Washington, which the backend handles by state), Japan, Hong Kong, New Zealand;
    /// Singapore is off for now (the backend's list has it; not being here means off).
    /// The backend goes by where the request comes from (maybe through a proxy); the system region is a second safeguard:
    /// Macs from places that require consent first (EU, UK, China) don't become default-on just by connecting from the US
    static let defaultOnRegions: Set<String> = ["US", "JP", "HK", "NZ"]

    /// This account is on by default: the backend says on, and this Mac's system region is in defaultOnRegions (both must hold, see the top of the file)
    static var defaultOn: Bool {
        feature && settings.dictionary(forKey: serverDefaultKey)?[account] as? String == "on"
            && defaultOnRegions.contains(regionOverride ?? Locale.current.region?.identifier ?? "")
    }

    /// When this account was notified (default on): when the row in onboarding appeared (kind row),
    /// the Data and Privacy page (kind settings; test builds also had kind account for the account page), the row on Home (kind new);
    /// in earlier test builds, when an existing user clicked the notice (kind upgrade)
    static var notice: (version: Int, at: Double, kind: String)? {
        guard let rec = settings.dictionary(forKey: noticeKey)?[account] as? [String: Any] else { return nil }
        return (rec["version"] as? Int ?? 0, rec["at"] as? Double ?? 0, rec["kind"] as? String ?? "upgrade")
    }
    private static let noticeKey = "contributeNotice"

    /// Called on the first launch after updating to this version (when Account initializes, with the account signed in then):
    /// this account is an existing user and needs no notice.
    /// Recorded only this once: accounts signed in later (new users, switched accounts,
    /// signed in from Settings → Account after signing out) all need the notice before default-on uploads.
    /// (New users used to be told apart by "finished onboarding in this version": anyone who signed in or
    /// switched accounts after finishing onboarding became an existing user with no notice — found in review)
    static func markExistingAccount(_ user: String?) {
        guard !settings.bool(forKey: existingCheckedKey) else { return }
        settings.set(true, forKey: existingCheckedKey)
        guard let user, !user.isEmpty else { return }
        settings.set([user: true], forKey: existingKey)
    }
    private static let existingCheckedKey = "contributeExistingChecked"
    private static let existingKey = "contributeExisting"
    /// This account is an existing user, signed in before the update
    static var isExistingAccount: Bool { settings.dictionary(forKey: existingKey)?[account] as? Bool == true }

    /// Notified: the row in onboarding or on the account page was shown switched on (rowShown),
    /// or the row on Home was seen. Not recorded again once notified for this version (the first time is what counts).
    /// If the backend's contrib_default later turns to ask and back to on:
    /// the earlier notice still counts (same text, the user already knows), no second notice
    static func noticeShown(kind: String, at time: Date = Date()) {
        guard signedIn, (notice?.version ?? 0) < noticeVersion else { return }
        var all = settings.dictionary(forKey: noticeKey) ?? [:]
        all[account] = ["version": noticeVersion, "at": time.timeIntervalSince1970, "kind": kind]
        settings.set(all, forKey: noticeKey)
    }

    /// The "Help improve" row is on and visible on screen (default on, this account hasn't chosen): record the notice (time is now).
    /// source: row (the onboarding sign-in step) / settings (Settings → Data and Privacy)
    /// (earlier test builds also had account: the row on the account page).
    /// Callers check first that the window is on screen (covered or behind other windows doesn't count).
    /// Every way the window was opened counts (new users, opened just to sign in, switched accounts),
    /// and so does clicking "Continue" or just closing the window afterwards: seen means notified (review:
    /// recording only on "Continue" meant that a user who looked at a window opened just to sign in and closed it had uploads without a notice time)
    static func rowShown(source: String = "row", at time: Date = Date()) {
        guard choice == nil, defaultOn else { return }
        noticeShown(kind: source, at: time)
    }
    /// Whether the row counts as shown: its window is visible and not fully covered (tests swap this for onScreenOverride, --contrib-row-check),
    /// and the row itself is mostly in the visible area (scrolled above or below in a scroll
    /// view doesn't count: "Privacy" is at the very bottom of the Data and Privacy page)
    @MainActor static func onScreen(_ view: NSView?) -> Bool {
        guard let view, let window = view.window else { return false }
        let windowShown = onScreenOverride.map { $0(window) } ?? (window.isVisible && window.occlusionState.contains(.visible))
        guard windowShown else { return false }
        // The row's frame in the window, intersected with the visible area of the window content and of the
        // enclosing scroll view (not visibleRect: for views that don't clip, it counts area outside them)
        // Not laid out yet (height 0): position unknown, so not seen (review: .task,
        // or the moment right after being put in the window, may run before the first layout)
        let h = view.bounds.height
        guard h > 0 else { return false }
        var shown = view.convert(view.bounds, to: nil)
        if let content = window.contentView { shown = shown.intersection(content.convert(content.bounds, to: nil)) }
        if let clip = view.enclosingScrollView?.contentView { shown = shown.intersection(clip.convert(clip.bounds, to: nil)) }
        return !shown.isNull && shown.height >= h * 0.6
    }
    nonisolated(unsafe) static var onScreenOverride: ((NSWindow) -> Bool)?

    /// Notified for this version; existing users (markExistingAccount), or no notice required, count as ready right away
    private static var noticeReady: Bool {
        guard noticeRequired, !isExistingAccount else { return true }
        guard let n = notice, n.version >= noticeVersion else { return false }
        return true
    }

    /// Whether the switch shows on (the row in onboarding, Settings): a default-on account that hasn't chosen shows on too
    static var switchOn: Bool { choice == true || (choice == nil && defaultOn) }

    /// What this account uploads on now: "consent:<version>" (turned on by the user,
    /// the text version at the time) / "default_on:<version>" (default on, notified); not uploading: nil.
    /// Every queued entry and recording-start record keeps it: when it changes (turned off and on again,
    /// consented again to new text), the entry isn't uploaded on the old basis
    static var terms: String? {
        guard feature, signedIn else { return nil }
        if choice == true { return "consent:\(consentRecord?.version ?? consentVersion)" }
        if choice == nil, defaultOn, noticeReady { return "default_on:\(noticeVersion)" }
        return nil
    }

    /// This account's own choice (the switch in onboarding or Settings); never chosen, or consent to text older than oldestConsent: nil
    static var choice: Bool? {
        guard let rec = settings.dictionary(forKey: consentKey)?[account] as? [String: Any] else { return nil }
        // An explicit "no" counts for any text version (a text change must not turn "no" into
        // "not chosen" and then upload by default); a "yes" must be for a version that still counts
        if rec["share"] as? Bool == false { return false }
        return (rec["version"] as? Int ?? 0) >= oldestConsent ? rec["share"] as? Bool : nil
    }

    /// Which text version this account consented to, when it clicked, and where it was turned on
    /// (reported with each recording: in a dispute this proves consent and which text was shown).
    /// source: row (the row in onboarding, its one sentence) / settings (in Settings,
    /// with the long explanation there); the old consent window (version 2) didn't record it: nil
    static var consentRecord: (version: Int, at: Double, source: String?)? {
        guard choice == true, let rec = settings.dictionary(forKey: consentKey)?[account] as? [String: Any] else { return nil }
        return (rec["version"] as? Int ?? 0, rec["at"] as? Double ?? 0, rec["source"] as? String)
    }

    /// Records this account's choice (with the text version, time and where it was made: row / settings).
    /// Not recorded while signed out (it can only be turned off: queued and in-progress uploads stop all the same).
    /// Not sharing: nothing not yet uploaded gets uploaded, and an upload in progress stops
    static func choose(_ share: Bool, source: String? = nil) {
        if signedIn {
            var all = settings.dictionary(forKey: consentKey) ?? [:]
            var rec: [String: Any] = ["share": share, "version": consentVersion, "at": Date().timeIntervalSince1970]
            if let source { rec["source"] = source }
            all[account] = rec
            settings.set(all, forKey: consentKey)
        }
        if !share {
            dropQueued { _ in true }
            stopUploads { _ in true }
        }
    }

    /// Uploads need a sign-in (when Features.account is on)
    static var signedIn: Bool { !accountRequired || !account.isEmpty }
    private static var accountRequired: Bool { accountRequiredOverride ?? Features.account }

    /// Whether uploads happen now (with a basis: turned on by the user, or default on and notified)
    static var enabled: Bool {
        get { terms != nil }
        set { choose(newValue) }
    }

    /// Default on, not an existing user, never chosen, not yet notified for this version: hold uploads until
    /// the row is seen (the onboarding sign-in step, the account page, the row on Home's "You're all set" card)
    static var needsNotice: Bool {
        noticeRequired && !isExistingAccount && feature && signedIn && choice == nil && defaultOn && (notice?.version ?? 0) < noticeVersion
    }

    private static var feature: Bool { featureOverride ?? Features.contribute }
    private static let consentKey = "contributeConsent"

    /// Random contributor ID (unrelated to the device ID); created if there's none yet
    static var contributorID: String {
        if let id = settings.string(forKey: "contributorID") { return id }
        let id = newID()
        settings.set(id, forKey: "contributorID")
        return id
    }
    private static func newID() -> String { "c_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// The signed-in account changed (from Account: the account ID at launch,
    /// on sign-in and on account checks; nil on sign-out). On sign-out or account switch: take a new ID,
    /// drop what hasn't been uploaded and stop the upload in progress (the previous account recorded them).
    /// The first time after updating to this version, only note the current account, no new ID
    static func accountChanged(to user: String?) {
        let now = user ?? ""
        let was = settings.string(forKey: accountKey)
        guard was != now else { return }
        settings.set(now, forKey: accountKey)
        guard was != nil else { return }
        settings.removeObject(forKey: "contributorID")
        dropQueued { _ in true }
        stopUploads { _ in true }
    }
    private static let accountKey = "contributorAccount"

    /// The sign-in token: required when Features.account is on (no uploads or deletions if the
    /// keychain can't read it); not needed without the account feature (token nil, ok true)
    static func token() -> (ok: Bool, token: String?) {
        guard accountRequired else { return (true, nil) }
        if let tokenOverride { let t = tokenOverride(); return (t != nil, t) }
        if case .token(let t) = AuthToken.load() { return (true, t) }
        return (false, nil)
    }

    // MARK: Who a recording belongs to

    static let stampFile = ".contribute.json"

    /// Called when recording starts (AppDelegate): notes which account the recording belongs to,
    /// which ID, the basis for uploading (terms), and whether it's uploaded at all.
    /// local: this recording is transcribed on device (on-device chosen, or the cloud unavailable)
    /// — the audio doesn't leave this Mac, so it isn't uploaded
    static func recordingStarted(dir: URL, local: Bool = false) {
        let t = terms
        let on = t != nil && !local
        let stamp: [String: Any] = ["account": account, "contributor": on ? contributorID : "", "terms": t ?? "", "local": local, "share": on]
        if let data = try? JSONSerialization.data(withJSONObject: stamp) { try? data.write(to: dir.appendingPathComponent(stampFile)) }
    }

    /// What was noted at recording start still holds (uploading, not on-device, same account,
    /// same ID, same basis). Deletes the record once read (it holds the account ID)
    private static func stampStillHolds(_ dir: URL) -> Bool {
        let url = dir.appendingPathComponent(stampFile)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any], s["share"] as? Bool == true, s["local"] as? Bool != true
        else { return false }
        return s["account"] as? String == account && s["contributor"] as? String == settings.string(forKey: "contributorID")
            && s["terms"] as? String == terms
    }

    /// For recordings that never reached recorded() (errors, failed transcription with no actions to list): deletes the record (it holds the account ID)
    static func discardStamp(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(stampFile))
    }

    /// At launch: deletes records left by crashes or force quits (written over 1 day ago).
    /// Leaves ones within 1 day alone: they may belong to a recording another running Say Here is making
    static func sweepStamps(in root: URL, olderThan age: TimeInterval = 86_400) {
        let fm = FileManager.default, cutoff = Date().addingTimeInterval(-age)
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(name).appendingPathComponent(stampFile)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Password managers

    /// Recordings that used these apps aren't uploaded (by the bundle id in the events,
    /// case-insensitive, prefix match). Keeper's two prefixes are unverified (old version / new version)
    static let excludedBundles = [
        "com.apple.keychainaccess", "com.apple.passwords", "com.agilebits.onepassword", "com.1password.", "com.bitwarden.",
        "com.dashlane.", "com.lastpass.", "org.keepassxc.", "com.keepassium.", "in.sinew.enpass", "me.proton.pass", "com.nordsec.nordpass",
        "com.siber.roboform", "com.callpod.keeper", "com.keepersecurity.", "com.markmcguill.strongbox", "com.hicknhacksoftware.macpass",
    ]
    /// macOS 14 has no Passwords app: Apple's passwords are on the Passwords page of System
    /// Settings and the Passwords tab of Safari's settings (Technology Preview included);
    /// the Wallet & Apple Pay page of System Settings has card details.
    /// These apps' window titles are the page name (in the system language); matching any of these counts.
    /// The names come from the system's own translations (InfoPlist.loctable of macOS
    /// 26's Passwords app and of the Wallet & Apple Pay settings page, all languages),
    /// normalized before comparing to lowercase, plain spaces and plain hyphens (the system
    /// strings contain no-break spaces, non-breaking hyphens and Arabic direction marks).
    /// Not covered (known, deferred): Safari's AutoFill tab (card numbers; Safari's own translations couldn't be found on this Mac),
    /// browsers' built-in password managers (Chrome, Edge, Firefox settings pages).
    /// Conversely, a Safari web page whose title happens to be one of these words
    /// (e.g. Italian "Password", "Parole") is taken for a password page and that recording isn't uploaded — just one fewer upload, left as is
    static let passwordWindowApps: Set<String> = ["com.apple.systempreferences", "com.apple.safari", "com.apple.safaritechnologypreview"]
    static let passwordTitles: Set<String> = [
        "adgangskoder", "contrasenyes", "contraseñas", "gesla", "hasła", "hesla", "heslá", "jelszavak", "kata laluan", "kata sandi",
        "lozinke", "lösenord", "mots de passe", "mật khẩu", "palavras-passe", "parolalar", "parole", "passord", "password", "passwords",
        "passwörter", "salasanat", "senhas", "wachtwoorden", "συνθηματικά", "пароли", "паролі", "סיסמאות", "كلمات السر", "पासवर्ड",
        "รหัสผ่าน", "パスワード", "密码", "密碼", "암호",
    ]
    static let walletTitles: Set<String> = [
        "carteira e apple pay", "cartera i apple pay", "cartera y apple pay", "cartes et apple pay", "cüzdan ve apple pay",
        "denarnica in apple pay", "dompet & apple pay", "lommebok og apple pay", "lompakko ja apple pay", "novčanik i apple pay",
        "peněženka a apple pay", "peňaženka a apple pay", "plånbok och apple pay", "portefeuille et apple pay", "portfel i apple pay",
        "portofel și apple pay", "tárca és apple pay", "ví & apple pay", "wallet & apple pay", "wallet e apple pay", "wallet en apple pay",
        "wallet y apple pay", "wallet и apple pay", "πορτοφόλι και apple pay", "гаманець і apple pay", "ארנק ו-apple pay",
        "المحفظة و apple pay", "वॉलेट और apple pay", "กระเป๋าสตางค์และ apple pay", "ウォレットとapple pay", "銀包與apple pay", "錢包與apple pay",
        "钱包与apple pay", "지갑 및 apple pay",
    ]
    static func normalizedTitle(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "\u{200F}", with: "").replacingOccurrences(of: "\u{200E}", with: "").lowercased()
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    /// Older recordings didn't record the bundle id: match by app name (lowercase).
    /// Only names known for sure, plus this Mac's current names (localNames).
    /// Recordings uploaded now all have bundle ids (they're queued only with a recording-start record); this is just a fallback
    static let excludedApps: Set<String> = [
        "1password", "1password 7", "1password 8", "bitwarden", "dashlane", "lastpass", "keepassxc", "keepassium", "enpass",
        "proton pass", "nordpass", "roboform", "keeper password manager", "strongbox", "macpass",
        "passwords", "密码", "keychain access", "钥匙串访问", "鑰匙圈存取", "キーチェーンアクセス", "키체인 접근", "schlüsselbundverwaltung",
    ]
    private static let localNames: Set<String> = {
        var out = Set<String>()
        for id in ["com.apple.keychainaccess", "com.apple.Passwords"] {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                out.insert(FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "").lowercased())
            }
        }
        return out
    }()

    /// This recording used a password manager or similar: not uploaded at all (all events in events.jsonl, filtered-out ones included)
    static func inExcludedApp(_ dir: URL) -> Bool {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return false }
        for line in text.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let b = (obj["bundle"] as? String)?.lowercased()
            if let b, excludedBundles.contains(where: { b.hasPrefix($0) }) { return true }
            if let b, passwordWindowApps.contains(b), let w = (obj["window"] as? String).map(normalizedTitle),
               passwordTitles.contains(w) || (b == "com.apple.systempreferences" && walletTitles.contains(w)) { return true }
            if let app = (obj["app"] as? String)?.lowercased(), excludedApps.contains(app) || localNames.contains(app) { return true }
        }
        return false
    }

    // MARK: Queue

    private static let delay: TimeInterval = 200   // A bit more than edit tracking's 3-minute maximum, so corrections.json is ready in time
    private static let maxQueued = 50
    /// Maximum size of one file (the backend's limit). A recording whose audio is over it isn't uploaded at all
    nonisolated(unsafe) static var maxFileBytes = 30_000_000
    private static let queue = DispatchQueue(label: "sayhere.contribute")
    nonisolated(unsafe) private static var pending: [[String: Any]] = load()
    nonisolated(unsafe) private static var running = false
    /// The recording being uploaded (stopped when turned off, on account switch or on delete: cancels the file upload in progress)
    nonisolated(unsafe) private static var current: (task: Task<UploadOutcome, Error>, dir: String, contributor: String)?

    // For the self-check (--contrib-check): overrides the settings, queue file, feature switch,
    // sign-in requirement, token, backend requests, file uploads and audio extraction
    nonisolated(unsafe) private static var settings = UserDefaults.standard
    nonisolated(unsafe) private static var queueFile: URL?
    nonisolated(unsafe) static var featureOverride: Bool?
    nonisolated(unsafe) static var accountRequiredOverride: Bool?
    nonisolated(unsafe) static var tokenOverride: (() -> String?)?
    nonisolated(unsafe) static var call: ((_ path: String, _ body: [String: Any], _ token: String?) async throws -> [String: Any])?
    nonisolated(unsafe) static var put: ((_ request: URLRequest, _ file: URL) async throws -> Int)?
    nonisolated(unsafe) static var extractOverride: ((URL) async -> URL?)?
    /// How long to wait before retrying a deletion after a backend error (5xx) (seconds, times n on the nth try)
    nonisolated(unsafe) static var deleteRetryDelay: Double = 3
    /// When a deletion isn't finished (done: false), how long to wait before the next call (seconds)
    nonisolated(unsafe) static var deleteSpacing: Double = 1
    /// After a file upload is cancelled, how long to wait before asking the backend to discard the recording (seconds)
    nonisolated(unsafe) static var abortDelayAfterCancel: Double = 5
    /// Where temporary copies (screenshots, audio, events.jsonl) go:
    /// the self-check uses its own folder, so counting leftovers doesn't count other processes' files
    nonisolated(unsafe) static var tempDirOverride: URL?
    static var tempDir: URL { tempDirOverride ?? FileManager.default.temporaryDirectory }
    /// Recording or cleaning up (set by AppDelegate): don't re-encode screenshots or start uploads
    /// then (HEIC encoding would compete with the screen recording for the encoder); look again later
    @MainActor static var isBusy: () -> Bool = { false }
    nonisolated(unsafe) static var busyOverride: (() -> Bool)?
    /// How long to wait while busy before looking again (seconds)
    nonisolated(unsafe) static var busyRetry: Double = 60
    nonisolated(unsafe) private static var busyRetryScheduled = false
    private static func busy() async -> Bool {
        if let busyOverride { return busyOverride() }
        return await MainActor.run { isBusy() }
    }
    static func useForTesting(settings d: UserDefaults, queueFile url: URL) {
        settings = d
        queueFile = url
        queue.sync { pending = load() }
    }
    /// For tests: the queued entries (recording folder, contributor ID, session)
    static var queuedForTesting: [(dir: String, contributor: String?, session: String?)] {
        queue.sync { pending.map { ($0["dir"] as? String ?? "", $0["contributor"] as? String, $0["session"] as? String) } }
    }

    /// The queue file's name: separate per bundle id (test and release builds have
    /// different settings, keychains and backends, so their queues mustn't mix)
    static func queueFileName(bundleID: String?) -> String { "contribute-queue.\(bundleID.flatMap { $0.isEmpty ? nil : $0 } ?? "debug").json" }
    private static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
    }
    private static var queueURL: URL {
        if let queueFile { return queueFile }
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        return supportDir.appendingPathComponent(queueFileName(bundleID: Bundle.main.bundleIdentifier))
    }

    /// A recording finished processing: if "Help improve" is on and what was noted at recording start still holds, queue it for upload 200 seconds later
    static func recorded(dir: URL, now: Date = Date()) {
        let holds = stampStillHolds(dir)   // Check first (the record is deleted once read), then decide
        guard let t = terms, holds else { return }
        let contributor = contributorID, who = account
        queue.async {
            pending.removeAll { $0["dir"] as? String == dir.path }
            pending.append(["dir": dir.path, "at": now.timeIntervalSince1970 + delay, "contributor": contributor, "account": who, "terms": t])
            save()
            // Queue full (recording nearly nonstop while uploads keep failing): drop the oldest.
            // Started ones still get discarded by the backend, and an upload in progress stops
            let overflow = Set(pending.prefix(max(0, pending.count - maxQueued)).compactMap { $0["dir"] as? String })
            guard !overflow.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async {
                dropQueued { overflow.contains($0["dir"] as? String ?? "") }
                if let c = queue.sync(execute: { current }), overflow.contains(c.dir) { c.task.cancel() }
            }
        }
        queue.asyncAfter(deadline: .now() + delay + 1) { Task(priority: .utility) { await flush() } }
    }

    /// At launch: clear what older versions left behind, keep discarding what failed to discard last time, resume uploads after 1 minute
    static func start() {
        migrateLegacy(in: supportDir)
        DispatchQueue.global(qos: .utility).async { sweepStamps(in: Storage.sessionsRoot) }
        Task { await processAborts() }
        queue.asyncAfter(deadline: .now() + 60) { Task(priority: .utility) { await flush() } }
    }

    /// Left by older versions: the shared queue file, and choices that recorded only on / off
    static func migrateLegacy(in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("contribute-queue.json"))
        settings.removeObject(forKey: "contributeData")
    }

    /// Whether this recording should still be uploaded: still on,
    /// still the account it was queued under, same basis, ID not being deleted, still in the queue
    private static func stillWanted(_ e: [String: Any]) -> Bool {
        guard let dir = e["dir"] as? String, let c = e["contributor"] as? String, let t = terms else { return false }
        return account == e["account"] as? String && e["terms"] as? String == t && !allDeleting.contains(c)
            && queue.sync { pending.contains { $0["dir"] as? String == dir } }
    }

    /// Stops the upload in progress (which: picks by its contributor ID)
    private static func stopUploads(_ which: (String) -> Bool) {
        let c = queue.sync { current }
        if let c, which(c.contributor) { c.task.cancel() }
    }

    /// Removes entries from the queue (the ones which picks). Ones already started (with a
    /// recorded session) go on the abort list, so the backend discards what was uploaded.
    /// abort: false — the whole ID is being deleted, no need to discard recording by recording
    /// abort: false — the whole ID is being deleted, no need to discard recording by recording;
    /// but the recording in progress (flying) is still discarded after a short wait: a PUT sent before the cancel
    /// may land after the deletion, and that file has no record, so neither deletion nor cleanup would find it.
    /// flying: false — not stopping an in-progress upload from outside (the uploader removes it itself)
    private static func dropQueued(abort: Bool = true, flying abortFlying: Bool = true, _ which: ([String: Any]) -> Bool) {
        // Removing entries and adding to the abort list happen on the same queue: this and abortPass's changes to the list can't overwrite each other
        let wait: Double? = queue.sync {
            let gone = pending.filter(which)
            guard !gone.isEmpty else { return nil }
            pending.removeAll(where: which)
            save()
            let inFlight = current?.dir
            let started: [[String: Any]] = gone.compactMap { e in
                guard let s = e["session"] as? String, let c = e["contributor"] as? String else { return nil }
                let flying = abortFlying && e["dir"] as? String == inFlight
                guard abort || flying else { return nil }
                // The recording in progress: its file upload was just cancelled, so wait a moment before discarding (let the PUT already sent land first)
                var a: [String: Any] = ["contributor": c, "session": s, "after": Date().timeIntervalSince1970 + (flying ? abortDelayAfterCancel : 0)]
                if e["finishing"] as? Bool == true { a["keep"] = true }   // finish was sent: it may already be fully received; if discarding fails, keep it indefinitely
                return a
            }
            guard !started.isEmpty else { return nil }
            addAborts(started)
            return started.compactMap { $0["after"] as? Double }.max().map { max(0, $0 - Date().timeIntervalSince1970) } ?? 0
        }
        if let wait { queue.asyncAfter(deadline: .now() + wait + 0.2) { Task { await processAborts() } } }
    }

    /// Adds to the abort list (call on queue). At most 200 recordings; entries older than 3 days
    /// are dropped (the backend's cleanup job deletes unfinished recordings after 2 days) —
    /// except ones that sent finish (keep): they may be fully received, which the cleanup job won't delete,
    /// so they stay until discarded; over 200, entries that would expire go first
    private static func addAborts(_ list: [[String: Any]]) {
        let cutoff = Date().timeIntervalSince1970 - 3 * 86_400
        var all = ((settings.array(forKey: abortKey) as? [[String: Any]] ?? []) + list)
            .filter { $0["keep"] as? Bool == true || ($0["after"] as? Double ?? 0) >= cutoff }
        while all.count > 200 { all.remove(at: all.firstIndex { $0["keep"] as? Bool != true } ?? 0) }
        settings.set(all, forKey: abortKey)
    }

    private static let abortKey = "contributeAborts"
    /// The recordings the backend still has to discard (for tests)
    static var abortsForTesting: [[String: Any]] { settings.array(forKey: abortKey) as? [[String: Any]] ?? [] }

    nonisolated(unsafe) private static var abortsRunning = false, abortsAgain = false

    /// Asks the backend to discard the recordings on the list (those that are due): crossed off on success or
    /// when the backend says the request is bad (4xx); kept for next time when offline, on 5xx or rate limiting.
    /// Only one run at a time: if another discard is requested meanwhile,
    /// look again after this pass (ones that failed in this pass aren't retried right away)
    static func processAborts() async {
        let mine: Bool = queue.sync {
            if abortsRunning { abortsAgain = true; return false }
            abortsRunning = true
            return true
        }
        guard mine else { return }
        var tried = Set<String>()
        repeat {
            queue.sync { abortsAgain = false }
            await abortPass(skipping: &tried)
        } while queue.sync(execute: { abortsAgain })
        queue.sync { abortsRunning = false }
    }

    private static func abortPass(skipping tried: inout Set<String>) async {
        let now = Date().timeIntervalSince1970
        for a in settings.array(forKey: abortKey) as? [[String: Any]] ?? [] where (a["after"] as? Double ?? 0) <= now {
            guard let c = a["contributor"] as? String, let s = a["session"] as? String, tried.insert(s).inserted else { continue }
            var finished = true
            do { _ = try await post("api/contrib/finish", ["contributor": c, "session": s, "abort": true], timeout: 15, token: token().token) }
            catch let e as Backend.Failure where (400..<500).contains(e.status) && e.status != 429 { finished = true }
            catch { finished = false }
            if finished {
                queue.sync {   // On the same queue as dropQueued adding entries: won't overwrite ones just added
                    let left = (settings.array(forKey: abortKey) as? [[String: Any]] ?? []).filter { !($0["session"] as? String == s && $0["contributor"] as? String == c) }
                    settings.set(left, forKey: abortKey)
                }
            }
        }
    }

    /// Uploads the recordings that are due; failures stay for next time (the next recording or the next launch). A retry reuses the same session
    /// aborts: false — the retry after being busy skips the discard pass (recording nonstop while offline, a 15-second timeout every minute is pointless)
    static func flush(now: Date = Date(), aborts: Bool = true) async {
        if aborts { await processAborts() }
        guard enabled else { return }
        // The basis changed (old text, turned off and on again, default-on changed to consent): no longer uploaded
        let t = terms
        dropQueued { $0["terms"] as? String != t }
        // The keychain can't read the token: don't upload yet, keep the queue
        let tok = token()
        guard tok.ok else { return }
        let due: [[String: Any]] = queue.sync {
            guard !running else { return [] }
            let list = pending.filter { ($0["at"] as? Double ?? 0) <= now.timeIntervalSince1970 }
            if !list.isEmpty { running = true }
            return list
        }
        guard !due.isEmpty else { return }
        var later = false   // Recording started: keep what's not uploaded, upload a bit later
        for e in due {
            guard let path = e["dir"] as? String, let contributor = e["contributor"] as? String else { continue }
            if await busy() { later = true; break }
            // Shared recordings deleted, account switched or turned off meanwhile: no longer uploaded
            guard stillWanted(e) else { dropQueued { $0["dir"] as? String == path }; continue }
            // This recording's session: saved to the queue before first asking the backend (start) (in upload),
            // and reused on retries (the backend keeps receiving it instead of starting a new one).
            // Not saved if it stopped before asking the backend (recording started, no content): a session the backend never saw needs no discard
            let triedBefore = e["session"] != nil   // Asked once before (the backend may already have part of it)
            let session = e["session"] as? String ?? UUID().uuidString.lowercased()
            let entry = e
            let task = Task(priority: .utility) {   // Re-encoding screenshots takes a lot of CPU: give way to foreground work
                try await upload(dir: URL(fileURLWithPath: path), contributor: contributor, session: session, token: tok.token,
                                 terms: entry["terms"] as? String) { stillWanted(entry) }
            }
            queue.sync { current = (task, path, contributor) }
            var done = false, abort = false, stop = false
            do {
                let outcome = try await task.value
                done = true
                switch outcome {
                case .finished, .stopped: break   // Uploaded / stopped (whoever cleared the queue already put the uploaded part on the abort list)
                // Recording started while screenshots were being encoded: no upload started yet, keep it and upload a bit later
                case .deferred: done = false; later = true
                // No upload started this time: if it was tried before, discard the backend's part
                case .skipped: abort = triedBefore
                // The backend doesn't want it: discard what an earlier try uploaded too — except when already fully
                // received (finished: discarding would delete what was received) or when the whole ID was deleted
                case .refused(let r): abort = triedBefore && r != "finished" && r != "deleted"
                }
            } catch {
                Diag.log("SayHere contribute: \(error.localizedDescription)")
                if task.isCancelled {
                    done = true   // Stopped: whoever cleared the queue removed it and put the uploaded part on the abort list
                } else if let f = error as? Backend.Failure, case .http(let c, _) = f {
                    if c == 401 {
                        // Token no longer accepted: keep it until the user signs in again (Account handles the sign-out).
                        // Without the account feature (development): the backend accepts nothing, remove it
                        if accountRequired { stop = true } else { done = true }
                    } else if c == 403 {
                        done = true   // This ID / session belongs to another account: remove it without discarding (discarding would delete someone else's)
                    } else if (400..<500).contains(c) && c != 429 {
                        done = true; abort = true   // The backend won't take this recording: remove it and discard what was uploaded
                    }
                }
            }
            queue.sync { current = nil }
            // finish was sent (the reply may have been lost on the way, while it was actually fully received):
            // when removing it ourselves, don't ask the backend to discard — a retry finding the recording
            // auto-cleaned (skipped) or the backend checking consent first both end up here,
            // and discarding would delete what the user shared. Unfinished ones are cleaned up by the backend after 2 days.
            // Only discard when the user turns it off, signs out or clicks delete (those places add to the abort list themselves)
            if abort, queue.sync(execute: { pending.first { $0["dir"] as? String == path }?["finishing"] as? Bool == true }) { abort = false }
            // Uploaded, not meant to be uploaded, unwanted by the backend (accept=false),
            // or the backend says this recording is bad (4xx): remove from the queue; offline, 5xx, rate limiting: keep
            if done { dropQueued(abort: abort, flying: false) { $0["dir"] as? String == path } }
            if stop || later { break }
        }
        queue.sync { running = false }
        if later { retryWhenIdle() }
    }

    /// Not uploaded because busy (recording, cleaning up): try again after busyRetry seconds (only one scheduled)
    private static func retryWhenIdle() {
        let first: Bool = queue.sync {
            if busyRetryScheduled { return false }
            busyRetryScheduled = true
            return true
        }
        guard first else { return }
        queue.asyncAfter(deadline: .now() + busyRetry) {
            busyRetryScheduled = false
            Task(priority: .utility) { await flush(aborts: false) }
        }
    }

    /// The result of uploading one recording
    enum UploadOutcome: Equatable {
        /// Uploaded (finish succeeded)
        case finished
        /// No upload started this time (recording gone, a password manager was used, no content, audio too large)
        case skipped
        /// The backend doesn't want it (accept=false, with its reason)
        case refused(String)
        /// Recording started while screenshots were being encoded: not uploading this time (no upload started yet), keep the queued entry
        case deferred
        /// No longer wanted midway (turned off, account switched, delete clicked): whoever cleared the queue already put the uploaded part on the abort list
        case stopped
    }

    /// Uploads one recording. contributor, session: set when it was queued; token: the sign-in token (passed explicitly, not re-read midway);
    /// terms: the basis for uploading (turned on by the user: start carries the consented text version);
    /// wanted: checked before each step whether it should still be uploaded
    static func upload(dir: URL, contributor: String? = nil, session: String? = nil, token: String? = nil, terms entryTerms: String? = nil,
                       wanted: @escaping () -> Bool = { enabled }) async throws -> UploadOutcome {
        let fm = FileManager.default
        guard wanted() else { return .stopped }
        guard fm.fileExists(atPath: dir.appendingPathComponent("session.md").path), !inExcludedApp(dir) else { return .skipped }
        // Files to upload: name when uploaded → local file
        var files: [(name: String, url: URL, type: String)] = []
        // Temporary copies, deleted after uploading
        var temps: [URL] = []
        defer { for t in temps { try? fm.removeItem(at: t) } }
        // transcript.json is uploaded as a copy without "Your own rule" (the user's own words), deleted after uploading
        let transcriptURL = dir.appendingPathComponent("transcript.json")
        let transcriptCopy = fm.fileExists(atPath: transcriptURL.path) ? TranscriptOutput.shareableCopy(of: transcriptURL) : nil
        defer { if let transcriptCopy { TranscriptOutput.removeShareableCopy(transcriptCopy, original: transcriptURL) } }
        if let transcriptCopy { files.append(("transcript.json", transcriptCopy, "application/json")) }
        files.append(("session.md", dir.appendingPathComponent("session.md"), "text/markdown"))
        // events.jsonl: only the listed actions (shown isn't false). Scrolls (recorded by older versions) and hovers recorded by older versions,
        // along with their element names, window titles and selected text, aren't uploaded; the local copy keeps everything as before
        if let events = shownEventsCopy(dir) { files.append(("events.jsonl", events, "application/x-ndjson")); temps.append(events) }
        for (local, name, type) in [(".diag.json", "diag.json", "application/json"), (".meta.json", "meta.json", "application/json")] {
            let u = dir.appendingPathComponent(local)
            if fm.fileExists(atPath: u.path) { files.append((name, u, type)) }
        }
        // Audio: extracted from the screen recording (AAC) into a temp folder, deleted after uploading.
        // Too large (over the backend's per-file limit): the whole recording isn't uploaded, rather than half of it without audio
        if fm.fileExists(atPath: dir.appendingPathComponent("rec.mp4").path) {
            let rec = dir.appendingPathComponent("rec.mp4")
            if let audio = await (extractOverride ?? extractAudio)(rec) {
                temps.append(audio)
                let size = (try? fm.attributesOfItem(atPath: audio.path)[.size] as? Int) ?? 0
                if size > maxFileBytes {
                    Diag.log("SayHere contribute: 录音 \(size / 1_000_000) MB，超过上限，这段不传")
                    return .skipped
                }
                files.append(("audio.m4a", audio, "audio/mp4"))
            }
        }
        // Screenshots in order: each one's crop, recognized text, full-screen image (the backend takes
        // at most 60 files per recording; with too many screenshots the later ones aren't uploaded)
        let all = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
        let listedShots = PostProcessor.shownShots(in: dir)   // Screenshots of actions filtered out when re-transcribing aren't uploaded
        let indices = all.compactMap { n -> Int? in
            guard n.range(of: #"^\d{1,4}\.jpg$"#, options: .regularExpression) != nil, let i = Int(n.dropLast(4)) else { return nil }
            if let listedShots, !listedShots.contains(i) { return nil }
            return i
        }.sorted()
        // Screenshots are uploaded as re-encoded copies: HEIC 0.5 (JPEG 0.6 when this Mac can't encode HEIC);
        // the originals in the local recording folder are untouched and not downscaled.
        // Measured on 16 recordings: HEIC 0.5 is about 37% of the original (JPEG 0.82),
        // and the text recognized from the screenshots is within 2 percentage points of the original's
        // Encoded one at a time (each one's memory freed when done), with a check before each: if recording has started,
        // hold the upload and come back later (don't compete with the screen recording for the encoder);
        // at most 60 files per recording, so stop encoding once there are enough
        var originals: [String: URL] = [:]   // Name when uploaded → local original (to upload JPEG instead when the backend won't take .heic)
        var encodingOf: [String: String] = [:]   // Name when uploaded → how it was encoded (meta records only files actually uploaded)
        let heic = canEncodeHEIC && !heicRejected
        shots: for i in indices {
            for n in ["\(i).jpg", "\(i).txt", "\(i)-full.jpg"] where all.contains(n) {
                if files.count >= 60 { break shots }
                let u = dir.appendingPathComponent(n)
                guard n.hasSuffix(".jpg") else { files.append((n, u, "text/plain")); continue }
                if await busy() { return .deferred }
                if let copy = reencode(u, heic: heic) {
                    temps.append(copy.url)
                    let name = String(n.dropLast(4)) + "." + copy.ext
                    originals[name] = u
                    encodingOf[name] = copy.encoding
                    files.append((name, copy.url, copy.type))
                } else {
                    files.append((n, u, "image/jpeg"))   // Couldn't encode it (broken image): upload the original
                    encodingOf[n] = "original"
                }
            }
        }
        // Which screenshot-text lines cleanup kept and dropped (ScreenFilter),
        // and what the user changed after pasting (CorrectionRecord): for reviewing the rules.
        // Placed after the screenshots: at most 60 files per recording, and these mustn't push screenshots out
        for (local, name) in [(".screen-filter.json", "screen-filter.json"), (CorrectionRecord.fileName, CorrectionRecord.uploadName)]
            where all.contains(local) {
            files.append((name, dir.appendingPathComponent(local), "application/json"))
        }
        let sizes = files.map { ((try? fm.attributesOfItem(atPath: $0.url.path)[.size] as? Int) ?? 0) }
        var list = Array(zip(files, sizes).filter { $1 > 0 && $1 <= maxFileBytes }.prefix(60))
        guard !list.isEmpty else { return .skipped }
        guard wanted() else { return .stopped }
        func size(_ u: URL) -> Int { (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0 }
        /// The timeline's "removed":"field" is derived from corrections.json: when that isn't uploaded (pushed
        /// out of the 60 by many screenshots; dropped because the backend doesn't know it), leave the marks out,
        /// using a copy without field (its size changes; the new size is reported when asking the backend below)
        func dropFieldMarksUnlessRecordSent() {
            guard !list.contains(where: { $0.0.name == CorrectionRecord.uploadName }),
                  let i = list.firstIndex(where: { $0.0.name == "events.jsonl" }), let plain = shownEventsCopy(dir, field: false) else { return }
            temps.append(plain)
            list[i] = (("events.jsonl", plain, "application/x-ndjson"), size(plain))
        }
        dropFieldMarksUnlessRecordSent()

        let fromQueue = session != nil   // Queued (passed in by flush); direct uploads from --contrib-test have no queue
        let session = session ?? UUID().uuidString.lowercased()
        let contributor = contributor ?? contributorID
        let consented = (entryTerms ?? terms)?.hasPrefix("consent") == true
        func begin(_ list: [((name: String, url: URL, type: String), Int)]) async throws -> [String: Any] {
            var body: [String: Any] = ["contributor": contributor, "session": session,
                                       "files": list.map { ["name": $0.0.name, "type": $0.0.type, "size": $0.1] }]
            // Turned on by the user: send the consented text version (without it, in regions that can't be default-on, the backend replies with reason consent)
            if consented, let c = consentRecord { body["consent_version"] = c.version }
            return try await post("api/contrib/start", body, timeout: 15, token: token)
        }
        // The backend doesn't know the newly added files yet (the site isn't deployed with the version
        // that accepts them): first retry with .heic screenshots as JPEG 0.6, then drop the new files,
        // so they don't keep the whole recording from uploading
        var answer: [String: Any]?
        var triedJPEG = false, triedNewer = false
        // After the check above that it's still wanted, this recording may have just been removed (sharing turned
        // off on the main thread): then don't ask the backend — or it gets a started record nobody discards
        if fromQueue, !noteSession(dir.path, session) { return .stopped }
        while answer == nil {
            do {
                answer = try await begin(list)
            } catch let e as Backend.Failure where e.status == 400 && e.code == "bad_files" {
                if !triedJPEG, list.contains(where: { $0.0.name.hasSuffix(".heic") }) {
                    triedJPEG = true
                    // Each .heic becomes a JPEG 0.6 copy; if JPEG fails too, or comes out too large or empty:
                    // upload the original (if that won't do either, skip this screenshot)
                    list = list.compactMap { item in
                        guard item.0.name.hasSuffix(".heic") else { return item }
                        guard let orig = originals[item.0.name] else { return nil }
                        let name = String(item.0.name.dropLast(5)) + ".jpg"
                        if let copy = reencode(orig, heic: false) {
                            temps.append(copy.url)
                            let n = size(copy.url)
                            if n > 0, n <= maxFileBytes {
                                encodingOf[name] = copy.encoding
                                return ((name, copy.url, copy.type), n)
                            }
                        }
                        let n = size(orig)
                        guard n > 0, n <= maxFileBytes else { return nil }
                        encodingOf[name] = "original"
                        return ((name, orig, "image/jpeg"), n)
                    }
                } else if !triedNewer, list.contains(where: { newerFiles.contains($0.0.name) }) {
                    triedNewer = true
                    list.removeAll { newerFiles.contains($0.0.name) }
                    dropFieldMarksUnlessRecordSent()
                } else {
                    throw e
                }
            }
        }
        // Accepted only after switching to JPEG: the backend just doesn't take .heic in this run (the site isn't
        // deployed with the version that accepts it), so encode JPEG from now on instead of twice per recording
        // (accepted only after also dropping the new files: can't tell whether .heic is rejected too,
        // so treat it as rejected — otherwise every recording asks three times)
        if triedJPEG { heicRejected = true }
        let start = answer ?? [:]
        guard start["accept"] as? Bool == true, let uploads = start["uploads"] as? [[String: Any]] else {
            let reason = start["reason"] as? String ?? ""
            // This ID was deleted (delete clicked on another Mac, or the account deleted): take a new ID; nothing queued under this ID is uploaded
            if reason == "deleted" { forget(contributor) }
            // The backend says default-on isn't allowed here (e.g. the person is now somewhere that requires asking first):
            // switch this account to ask (the switch shows off, and uploads need the user to turn it on); queued default-on recordings are no longer uploaded
            if reason == "consent" { serverDefaultChanged("ask") }
            return .refused(reason)
        }
        // No longer wanted midway (turned off, account switched, delete clicked): just stop
        // — whoever cleared the queue puts it on the abort list so the backend discards the uploaded part
        var done: [String] = []
        for (f, _) in list {
            guard wanted(), !Task.isCancelled else { return .stopped }
            guard let u = uploads.first(where: { $0["name"] as? String == f.name }),
                  let s = u["url"] as? String, let url = URL(string: s), let path = u["path"] as? String else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.timeoutInterval = 120
            req.setValue(f.type, forHTTPHeaderField: "Content-Type")
            let code: Int
            do {
                if let put { code = try await put(req, f.url) } else {
                    let (_, resp) = try await URLSession.shared.upload(for: req, fromFile: f.url)
                    code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                }
            } catch {
                if Task.isCancelled || !wanted() { return .stopped }   // The file upload in progress was stopped
                throw error
            }
            if (200..<300).contains(code) { done.append(path) }
            // Long uploads (slow network, many files): refresh the temp copies' modification time,
            // so another Say Here that just launched doesn't clean them up as "left over from over an hour ago"
            let now = Date()
            for t in temps { try? fm.setAttributes([.modificationDate: now], ofItemAtPath: t.path) }
        }
        guard wanted(), !Task.isCancelled else { return .stopped }
        var meta: [String: Any] = ["version": Telemetry.version, "locale": L.code, "os": ProcessInfo.processInfo.operatingSystemVersionString]
        // How the screenshots were encoded (to tell them apart in evaluation):
        // heic-0.5 / jpeg-0.6 / original (not re-encoded); comma-joined when there are several
        let encodings = Set(list.compactMap { encodingOf[$0.0.name] })
        if !encodings.isEmpty { meta["screenshot_encoding"] = encodings.sorted().joined(separator: ",") }
        // The basis it was accepted on (stored by the backend): turned on by the user
        // — which text version was consented to, when and where (consent_source: row / settings);
        // default on — which notice version, when and where it was seen (notice_source:
        // row the onboarding row / new the row on Home / upgrade the old notice)
        let iso = ISO8601DateFormatter()
        // Notice fields are sent only when this version was actually seen (the same version as the
        // default_on:<version> basis): existing users signed in before the update need no notice,
        // and may still have a record of an older version seen in a test build — that isn't a notice for this version,
        // so it's left out (review: we can't claim the user saw a version they didn't)
        if let t = entryTerms ?? terms, t.hasPrefix("default_on") {
            meta["basis"] = "default_on"
            if let n = notice, n.version >= (Int(t.split(separator: ":").last ?? "") ?? noticeVersion) {
                meta["notice_version"] = n.version
                meta["notice_at"] = iso.string(from: Date(timeIntervalSince1970: n.at))
                meta["notice_source"] = n.kind
            }
        } else if let c = consentRecord {
            meta["basis"] = "consent"
            meta["consent_version"] = c.version
            meta["consented_at"] = iso.string(from: Date(timeIntervalSince1970: c.at))
            if let s = c.source { meta["consent_source"] = s }
        }
        markFinishing(dir.path)
        _ = try await post("api/contrib/finish", ["contributor": contributor, "session": session, "files": done, "meta": meta],
                           timeout: 15, token: token)
        return .finished
    }

    /// Saves the session to the queue before first asking the backend (start):
    /// if this recording is discarded later, the backend's part is discarded by it
    /// Returns whether the recording is still in the queue (if not: it was just removed, don't ask the backend). Called directly by the self-check
    static func noteSession(_ path: String, _ session: String) -> Bool {
        queue.sync {
            guard let i = pending.firstIndex(where: { $0["dir"] as? String == path }) else { return false }
            if pending[i]["session"] == nil {
                pending[i]["session"] = session
                save()
            }
            return true
        }
    }

    /// Marks the queue entry before sending finish: if the recording is discarded later,
    /// the backend may already have fully received it (reply lost on the way), and its cleanup job won't delete it,
    /// so its abort entry must not expire (see addAborts)
    private static func markFinishing(_ path: String) {
        queue.sync {
            guard let i = pending.firstIndex(where: { $0["dir"] as? String == path }), pending[i]["finishing"] == nil else { return }
            pending[i]["finishing"] = true
            save()
        }
    }

    /// events.jsonl with only the listed actions (shown isn't false), written as a temp copy; nil if there's no such file.
    /// Scrolls are never uploaded (no longer recorded; ones recorded and listed by older versions aren't uploaded either)
    /// field: whether to include the "deleted in the input field after pasting"
    /// marks (left out when corrections.json isn't uploaded this time, see upload)
    static func shownEventsCopy(_ dir: URL, field: Bool = true) -> URL? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return nil }
        // Actions the user deleted: in the result card (card), or in the input field after pasting (field,
        // only those visible in the edit record). Deleted in both counts as card
        var sources: [(name: String, shots: Set<Int>, times: [String])] = []
        for (name, r) in [("card", removedActions(dir)), ("field", field ? fieldRemovedActions(dir) : (shots: [], times: []))] { sources.append((name, r.shots, r.times)) }
        let kept = text.split(separator: "\n").compactMap { line -> String? in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["shown"] as? Bool != false, obj["kind"] as? String != "scroll" else { return nil }
            // This entry was deleted: add "removed":"card" / "field" (only this one field, everything else unchanged).
            // Ones without a screenshot are matched by time: as many as were deleted at that time
            var how: String?
            for k in sources.indices where how == nil {
                if let shot = obj["shot"] as? Int {
                    if sources[k].shots.contains(shot) { how = sources[k].name }
                } else if let t = obj["t"] as? Double, let i = sources[k].times.firstIndex(of: SessionWriter.mmss(t)) {
                    how = sources[k].name
                    sources[k].times.remove(at: i)
                }
            }
            guard let how, line.hasPrefix("{") else { return String(line) }
            return "{\"removed\":\"\(how)\"," + line.dropFirst()
        }
        let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString)-events.jsonl")
        guard (try? (kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n")).write(to: out, atomically: true, encoding: .utf8)) != nil else { return nil }
        return out
    }

    /// Actions the user deleted in the result card (ResultEditor saves the original as session.orig.md
    /// before the first edit; action lines in it that aren't in the current session.md).
    /// Matched by screenshot number (the `…/N.jpg` in the parentheses at the end of the line);
    /// ones without a screenshot by the start time in the parentheses (mm:ss). Card never edited (no session.orig.md): both empty.
    /// Re-transcribing archives session.orig.md under another name (Retranscribe), and later comparisons go by the new result
    static func removedActions(_ dir: URL) -> (shots: Set<Int>, times: [String]) {
        guard let orig = try? String(contentsOf: dir.appendingPathComponent("session.orig.md"), encoding: .utf8),
              let now = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) else { return ([], []) }
        func actions(_ text: String) -> [String] {
            text.components(separatedBy: "\n").filter { $0.hasPrefix("> ") || $0.hasPrefix("- ") }
        }
        var left = actions(now)
        var shots = Set<Int>(), times: [String] = []
        for line in actions(orig) {
            if let i = left.firstIndex(of: line) { left.remove(at: i); continue }   // Still there (maybe moved)
            let key = actionKey(line)
            if let n = key.shot { shots.insert(n) } else if let t = key.time { times.append(t) }
        }
        return (shots, times)
    }

    /// Which action a line is: the screenshot number …/N.jpg in the parentheses at the end of the line (time,
    /// app, screenshot path); without a screenshot, the start time mm:ss.
    /// The parentheses are found by the first "space + ( + time" (followed by ", ", ")" or "-time"):
    /// parentheses in app names or the home folder (Foo (Beta), /Users/John (Work)/) don't confuse it,
    /// and a "(10:30 开会)" (meeting at 10:30) in what was said doesn't count as an action time
    static func actionKey(_ line: String) -> (shot: Int?, time: String?) {
        guard let m = line.range(of: #" \(\d{2,}:\d{2}(?=, |\)|-\d{2,}:\d{2})"#, options: .regularExpression) else { return (nil, nil) }
        let time = String(line[m].dropFirst(2))
        let detail = line[m.upperBound...]
        if let p = detail.range(of: #"/\d{1,4}\.jpg"#, options: [.regularExpression, .backwards]),
           let n = Int(detail[p].dropFirst().prefix { $0.isNumber }) {
            return (n, nil)
        }
        return (nil, time)
    }

    /// Action lines deleted in the input field after pasting (e.g. deleting the "> 指向 …" (point)
    /// line in Claude's input box): read only from the edit record (.corrections.json,
    /// see CorrectionRecord: the passage before and after when tracking settled), nothing collected separately. Only these are visible:
    /// - auto-pasted into a trackable input field (terminals, password fields,
    ///   unreadable fields and ones over 20,000 characters aren't tracked), with word learning or "Help improve" on;
    /// - action lines between the first and the last spoken sentence — the record covers only the pasted sentences,
    ///   so actions above the first sentence (an action is written above its passage,
    ///   so the first action is always outside) and after the last sentence aren't in it;
    /// - deleted before tracking ended (sent / cleared, focus left, the next recording started, 3 minutes passed); later deletions are unknown;
    /// - the record is confirmed as finished (confirmed), not truncated (4,000 characters),
    ///   and the edited text isn't empty (clearing the whole passage usually means it was sent, not a deletion).
    /// If the edited text still has the line's screenshot number / time (the line was edited, not deleted): doesn't count.
    /// Limitation (logic left as is, worth knowing when using this): only the passage before and
    /// after is compared, so moving an action line above the first sentence / after the last,
    /// or deleting only the trailing parentheses (time, app, screenshot path) while keeping the description, also counts as deleted and gets marked field
    static func fieldRemovedActions(_ dir: URL) -> (shots: Set<Int>, times: [String]) {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(CorrectionRecord.fileName)),
              let rec = try? JSONSerialization.jsonObject(with: data) as? [String: Any], rec["confirmed"] as? Bool == true,
              let before = rec["before"] as? String, let after = rec["after"] as? String,
              before.count <= CorrectionRecord.maxChars, after.count <= CorrectionRecord.maxChars,
              !after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ([], []) }
        func keys(_ text: String) -> [(shot: Int?, time: String?)] {
            text.components(separatedBy: "\n").map(actionKey).filter { $0.shot != nil || $0.time != nil }
        }
        var left = keys(after)
        var shots = Set<Int>(), times: [String] = []
        for k in keys(before) {
            if let i = left.firstIndex(where: { $0.shot == k.shot && $0.time == k.time }) { left.remove(at: i); continue }
            if let n = k.shot { shots.insert(n) } else if let t = k.time { times.append(t) }
        }
        return (shots, times)
    }

    /// Self-check (--contrib-removed-check): actions deleted in the result card carry removed in the uploaded timeline; others don't and stay unchanged
    static func removedSelfCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool, _ got: Any) { print(pass ? "✓" : "✗", name, "→", got); if !pass { ok = false } }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sayhere-removed-check-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let p = dir.path
        let events = [
            #"{"id":1,"kind":"point","shot":1,"shown":true,"t":1.2,"x":10,"y":20}"#,
            #"{"id":2,"kind":"click","shot":2,"shown":true,"t":3.5,"x":11,"y":21}"#,
            #"{"id":3,"kind":"click","shown":true,"t":5.1,"x":12,"y":22}"#,
            #"{"id":4,"kind":"drag","shot":3,"shown":true,"t":7,"x":13,"y":23}"#,
            #"{"id":5,"kind":"click","shown":false,"t":8,"x":14,"y":24}"#,
        ]
        let orig = """
        > 指向 按钮「Invalid email (beta)」 (00:01, Safari, `\(p)/1.jpg`)

        > 点击 (00:04, Safari, `\(p)/2.jpg`)

        这里改一下

        > 点击 (00:05, Safari)

        > 划选 "abc" (00:07-00:08, Safari, `\(p)/3.jpg`)

        把这段发给 Agent

        """
        let write = { (name: String, text: String) in try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        write("events.jsonl", events.joined(separator: "\n") + "\n")
        write("session.md", orig)
        func uploaded() -> [[String: Any]] {
            guard let u = shownEventsCopy(dir), let t = try? String(contentsOf: u, encoding: .utf8) else { return [] }
            try? fm.removeItem(at: u)
            return t.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func removedIDs(_ how: String = "card") -> [Int] { uploaded().filter { $0["removed"] as? String == how }.compactMap { $0["id"] as? Int } }
        check("没改过卡片：一条都不带 removed，被筛掉的不传", removedIDs().isEmpty && uploaded().count == 4, uploaded().count)
        // Delete the "point" (with a screenshot) and the click without one, and drag the "select" to another position
        write("session.orig.md", orig)
        let lines = orig.components(separatedBy: "\n\n")
        write("session.md", [lines[4], lines[1], lines[2], lines[5]].joined(separator: "\n\n"))
        check("删掉指向（有截图）和没截图的点击：这两条带 removed，换位置的不算", removedIDs() == [1, 3], removedIDs())
        let copy = shownEventsCopy(dir)
        let line = copy.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.split(separator: "\n").first.map(String.init) ?? ""
        if let copy { try? fm.removeItem(at: copy) }
        check("带 removed 的那一行别的字段原样", line == #"{"removed":"card","id":1,"kind":"point","shot":1,"shown":true,"t":1.2,"x":10,"y":20}"#, line)
        write("session.md", orig)
        check("删了又放回去（撤销）：都不带", removedIDs().isEmpty, removedIDs())
        try? fm.removeItem(at: dir.appendingPathComponent("session.orig.md"))

        // Deleted in the input field after pasting: the passage before and after in the edit record (.corrections.json) (first sentence to last)
        let field = """
        这里改一下

        > 点击 (00:05, Safari)

        > 划选 "abc" (00:07-00:08, Safari, `\(p)/3.jpg`)

        把这段发给 Agent
        """
        func record(after: String, confirmed: Bool = true) {
            let obj: [String: Any] = ["version": 1, "confirmed": confirmed, "before": field, "after": after, "changes": [[String: Any]]()]
            CorrectionRecord.write(obj, to: dir)
        }
        let parts = field.components(separatedBy: "\n\n")
        record(after: [parts[0], parts[2], parts[3]].joined(separator: "\n\n"))
        check("输入框里删掉没截图的点击：带 removed field", removedIDs("field") == [3] && removedIDs().isEmpty, removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"))
        check("两行都删：都带 field", removedIDs("field") == [3, 4], removedIDs("field"))
        record(after: [parts[0], "> 划选 abc 改了说明 (00:07-00:08, Safari, `\(p)/3.jpg`)", parts[3]].joined(separator: "\n\n"))
        check("改了一行的说明、截图还在：只算删掉的那行", removedIDs("field") == [3], removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"), confirmed: false)
        check("记录没法确定改完了（confirmed false）：不标", removedIDs("field").isEmpty, removedIDs("field"))
        record(after: "")
        check("整段清空（多半是发出去了）：不标", removedIDs("field").isEmpty, removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"))
        write("session.orig.md", orig)
        write("session.md", [lines[0], lines[1], lines[2], lines[5]].joined(separator: "\n\n"))
        check("卡片里删了、输入框里也删了：算 card，输入框里另删的算 field",
              removedIDs() == [3, 4] && removedIDs("field").isEmpty, "card \(removedIDs()) field \(removedIDs("field"))")
        write("session.md", orig)
        check("第一句话上面的“指向”在修改记录之外：输入框里删了也看不出，不标", !removedIDs("field").contains(1), removedIDs("field"))
        // A real edit record (CorrectionRecord.make, as when tracking settles): what was pasted into
        // the input field is session.md, and the user deleted the "> 点击 (00:05…)" (click) line in it
        let pasted = orig.trimmingCharacters(in: .whitespacesAndNewlines)
        let edited = pasted.replacingOccurrences(of: "> 点击 (00:05, Safari)\n\n", with: "")
        let made = CorrectionRecord.make(baseline: "前面自己写的字\n" + pasted, final: "前面自己写的字\n" + edited,
                                         speech: CorrectionRules.speechLines(session: orig),
                                         info: .init(dir: dir, pastedAt: Date(), settledBy: "cleared"), confirmed: true,
                                         terms: [], decide: { _ in "ignored" })
        CorrectionRecord.write(made, to: dir)
        check("跟踪结算时写的修改记录里看得出来：删掉的那行带 field", made != nil && removedIDs("field") == [3], removedIDs("field"))
        let editedFirst = pasted.replacingOccurrences(of: "> 指向 按钮「Invalid email (beta)」 (00:01, Safari, `\(p)/1.jpg`)\n\n", with: "")
        CorrectionRecord.write(CorrectionRecord.make(baseline: pasted, final: editedFirst, speech: CorrectionRules.speechLines(session: orig),
                                                     info: .init(dir: dir, pastedAt: Date(), settledBy: "cleared"), confirmed: true,
                                                     terms: [], decide: { _ in "ignored" }), to: dir)
        check("删的是第一句话上面的“指向”：修改记录里没有（记录只记那几句话那一段），不标", removedIDs("field").isEmpty, removedIDs("field"))
        // Which action it is: the first "space + ( + time" parentheses; parentheses in app names or the
        // home folder don't confuse it; "(10:30 开会)" (meeting at 10:30) in what was said doesn't count
        let keyCases: [(String, Int?, String?)] = [
            ("> 点击 按钮「OK」 (00:05, Foo (Beta), `/Users/John (Work)/.sayhere/r/2.jpg`)", 2, nil),
            ("> 点击 (00:05, Foo (Beta))", nil, "00:05"),
            ("> 划选 \"a (b)\" (00:07-00:08, Safari)", nil, "00:07"),
            ("> 指向 按钮「Invalid email (beta)」 (00:01, Safari, `/tmp/x/1.jpg`)", 1, nil),
            ("我们 (10:30 开会) 再说", nil, nil),
        ]
        for (line, shot, time) in keyCases {
            let k = actionKey(line)
            check("认操作行：\(line)", k.shot == shot && k.time == time, "\(k)")
        }
        return ok
    }

    /// The backend deleted this ID: stop using it (take a new one if it's the current one),
    /// and remove all its queued entries (the whole ID is gone, no need to discard one by one)
    private static func forget(_ contributor: String) {
        if settings.string(forKey: "contributorID") == contributor { settings.removeObject(forKey: "contributorID") }
        dropQueued(abort: false, flying: false) { $0["contributor"] as? String == contributor }
    }

    /// Sends to the backend with the sign-in token (passed explicitly; the backend records the account and deletes along with it), without the device ID.
    /// anonymous: no token at all (Backend reads the current one itself when none is given, so this has to be explicit)
    private static func post(_ path: String, _ body: [String: Any], timeout: Double, token: String?, anonymous: Bool = false) async throws -> [String: Any] {
        if let call { return try await call(path, body, anonymous ? nil : token) }
        return try await Backend.request(path, body: body, timeout: timeout, token: token, anonymous: anonymous, device: false)
    }

    // MARK: Re-encoding screenshots

    static let heicQuality = 0.5
    static let jpegQuality = 0.6
    /// For tests: pretend this Mac can't encode HEIC
    nonisolated(unsafe) static var heicOverride: Bool?
    /// The backend rejected .heic in this run (accepted only as JPEG): encode later screenshots straight to JPEG
    nonisolated(unsafe) static var heicRejected = false
    /// Whether this Mac can encode HEIC (ImageIO decides; WebP can only be read, not written, so it isn't used)
    static var canEncodeHEIC: Bool {
        heicOverride ?? ((CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.heic") == true)
    }

    /// Re-encodes a screenshot into a temp copy: with heic true, try HEIC 0.5 first,
    /// then JPEG 0.6 if that fails (encoding error). The original is untouched
    /// Copied over from the original: DPI (Retina screenshots are 144; without it the copy reads as 72; pixels unchanged). Used by the self-check
    static func dpi(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return (p[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
    }
    static func reencode(_ url: URL, heic: Bool) -> (url: URL, ext: String, type: String, encoding: String)? {
        // Each one is encoded in its own autoreleasepool: the decoded full-screen image (about 59 MB at 5K)
        // is freed when done, not after all of the recording's screenshots are encoded
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            var options: [CFString: Any] = [:]
            if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                for k in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] { if let v = p[k] { options[k] = v } }
            }
            let tries: [(uti: String, ext: String, type: String, q: Double, label: String)] =
                (heic ? [("public.heic", "heic", "image/heic", heicQuality, "heic")] : []) + [("public.jpeg", "jpg", "image/jpeg", jpegQuality, "jpeg")]
            for t in tries {
                let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString).\(t.ext)")
                guard let dest = CGImageDestinationCreateWithURL(out as CFURL, t.uti as CFString, 1, nil) else { continue }
                options[kCGImageDestinationLossyCompressionQuality] = t.q
                CGImageDestinationAddImage(dest, img, options as CFDictionary)
                if CGImageDestinationFinalize(dest) { return (out, t.ext, t.type, "\(t.label)-\(t.q)") }
                try? FileManager.default.removeItem(at: out)
            }
            return nil
        }
    }

    /// Files the backend may not know (the app added them before the backend did): when the backend says a file name is bad, drop them and retry
    private static let newerFiles: Set<String> = ["screen-filter.json", CorrectionRecord.uploadName]

    /// Copies the screen recording's audio out as is (no re-encoding: it's recorded as AAC 96 kbps mono, about 105 kbps once copied out).
    /// A pass-through copy can only be saved in an MP4 container (a single AAC track,
    /// the same format as m4a, with mp42 in the header), still named audio.m4a;
    /// if that fails (unusual recordings), re-encode to an AAC m4a (about 250 kbps)
    static func extractAudio(from video: URL) async -> URL? {
        let asset = AVURLAsset(url: video)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), let track = tracks.first else { return nil }
        let audioOnly = AVMutableComposition()
        if let range = try? await track.load(.timeRange),
           let t = audioOnly.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
           (try? t.insertTimeRange(range, of: track, at: range.start)) != nil,
           let out = await export(audioOnly, preset: AVAssetExportPresetPassthrough, as: .mp4) {
            return out
        }
        return await export(asset, preset: AVAssetExportPresetAppleM4A, as: .m4a)
    }

    private static func export(_ asset: AVAsset, preset: String, as type: AVFileType) async -> URL? {
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString).m4a")
        // export(to:as:) is macOS 15+; the app supports macOS 14, where the old API is used (Xcode 16.2's SDK rejects it outright; newer SDKs may not)
        if #available(macOS 15, *) {
            do {
                try await export.export(to: out, as: type)
                return out
            } catch {
                try? FileManager.default.removeItem(at: out)
                return nil
            }
        }
        export.outputURL = out
        export.outputFileType = type
        await export.export()
        if export.status == .completed { return out }
        try? FileManager.default.removeItem(at: out)
        return nil
    }

    // MARK: Deletion

    private static let deletingKey = "contributeDeleting"
    /// IDs this account clicked delete for that aren't fully deleted yet (offline, rate limited, not finished in one call):
    /// their queued entries aren't uploaded and uploads in progress stop; this account's next "Delete" click continues
    static var deleting: [String] { deletingIDs(for: account) }
    private static func deletingIDs(for who: String) -> [String] { (settings.dictionary(forKey: deletingKey)?[who] as? [String]) ?? [] }
    private static func setDeleting(_ ids: [String], for who: String) {
        var all = settings.dictionary(forKey: deletingKey) ?? [:]
        all[who] = ids.isEmpty ? nil : ids
        settings.set(all, forKey: deletingKey)
    }
    /// IDs being deleted for any account (none of them are used for uploads anymore)
    private static var allDeleting: Set<String> {
        Set((settings.dictionary(forKey: deletingKey) ?? [:]).values.flatMap { $0 as? [String] ?? [] })
    }
    /// Max backend calls per "Delete" click (each call deletes for at most 45 seconds, then 1 second until the next).
    /// Within the backend's limits (contrib-delete: 30 calls an hour for each ID, 120 for each IP),
    /// leaving room for one more click within the hour to continue
    nonisolated(unsafe) static var maxDeleteCalls = 20

    enum DeleteError: Error { case signedOut }

    enum DeleteResult: Equatable {
        /// Done. everywhere: what the account shared elsewhere was deleted too (false:
        /// the backend didn't recognize the token, only this Mac's IDs were deleted)
        case done(deleted: Int, everywhere: Bool)
        /// Not finished yet (this run's calls used up, rate limited by the backend,
        /// account switched midway): the IDs are remembered; click again later to continue
        case unfinished(deleted: Int)
    }

    /// Deletes shared recordings. Uses the account and token at the moment of the click (no token,
    /// or signed out: nothing is deleted, DeleteError.signedOut):
    /// first marks this account's unfinished IDs and the current ID as "being deleted"
    /// — their queued entries aren't uploaded and uploads in progress stop — and takes a new ID;
    /// then deletes them one by one: when the backend returns done: false, continue with the same ID; on 5xx (502:
    /// the backend failed looking up the account) retry twice a few seconds apart; stop if the account changes midway.
    /// With the token, the backend also deletes what this account shared earlier under
    /// other IDs (other Macs, before a reinstall). progress: recordings deleted so far.
    /// Offline, or the backend keeps erroring: throws, and the unfinished IDs are remembered (the next click continues).
    /// accountWide: false (called before deleting the account, Account.deleteAccount):
    /// the request carries no token, and the backend deletes only this Mac's IDs, which is quick;
    /// what the account shared elsewhere is deleted by the backend when it deletes the account. everywhere is false in the result
    static func deleteShared(accountWide: Bool = true, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> DeleteResult {
        let tok = token()
        guard signedIn, tok.ok else { throw DeleteError.signedOut }
        let who = account
        var ids = deletingIDs(for: who)
        if let now = settings.string(forKey: "contributorID") {
            if !ids.contains(now) { ids.append(now) }
            settings.removeObject(forKey: "contributorID")
        }
        // This account hasn't used an ID on this Mac yet (and has no unfinished ones):
        // delete with a one-off ID plus the token, so what the account shared elsewhere still gets deleted
        // (without a token such a request deletes nothing: no ID means nothing to delete)
        if ids.isEmpty {
            guard accountWide else { return .done(deleted: 0, everywhere: false) }
            ids = [newID()]
        }
        setDeleting(ids, for: who)
        dropQueued(abort: false) { ids.contains($0["contributor"] as? String ?? "") }   // The whole ID is being deleted, no need to discard one by one
        stopUploads { ids.contains($0) }

        var deleted = 0, calls = 0, everywhere = true
        for id in ids {
            var finished = false
            while calls < maxDeleteCalls {
                if calls > 0, deleteSpacing > 0 { try await Task.sleep(nanoseconds: UInt64(deleteSpacing * 1_000_000_000)) }
                guard account == who else { return .unfinished(deleted: deleted) }   // Account switched midway: stop; this account continues next time
                calls += 1
                var answer: [String: Any]?
                var attempt = 0
                while answer == nil {
                    do {
                        // The backend deletes for at most 45 seconds per call (the endpoint times out at 60 seconds);
                        // carries the token from the moment of the click, not re-read midway
                        answer = try await post("api/contrib/delete", ["contributor": id], timeout: 70, token: accountWide ? tok.token : nil, anonymous: !accountWide)
                    } catch let e as Backend.Failure where e.status == 429 {
                        return .unfinished(deleted: deleted)   // Rate limited: click again later
                    } catch let e as Backend.Failure where (500..<600).contains(e.status) && attempt < 2 {
                        attempt += 1
                        try await Task.sleep(nanoseconds: UInt64(deleteRetryDelay * Double(attempt) * 1_000_000_000))
                        guard account == who else { return .unfinished(deleted: deleted) }   // Account switched while waiting: don't retry with the old token
                    }
                }
                let r = answer ?? [:]
                deleted += r["deleted"] as? Int ?? 0
                if r["account"] as? Bool == false { everywhere = false }   // The backend didn't recognize the token: only this ID's uploads were deleted
                progress(deleted)
                if r["done"] as? Bool != false { finished = true; break }   // Older backends don't return done: everything was deleted in one call
            }
            guard finished else { return .unfinished(deleted: deleted) }
            setDeleting(deletingIDs(for: who).filter { $0 != id }, for: who)
        }
        return .done(deleted: deleted, everywhere: everywhere)
    }

    private static func save() {
        if let data = try? JSONSerialization.data(withJSONObject: pending) { try? data.write(to: queueURL, options: .atomic) }
    }

    /// Reads the queue. Entries queued by older versions (no account, ID or basis recorded):
    /// dropped (consent from back then doesn't count); entries whose basis no longer matches are removed before uploading (flush)
    private static func load() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: queueURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.filter { $0["contributor"] is String && $0["account"] is String && $0["terms"] is String }
    }
}
