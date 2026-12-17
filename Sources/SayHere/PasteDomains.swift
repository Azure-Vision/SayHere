import Foundation

/// The crowd-sourced list of "which sites take pasted screenshots" (the website's public
/// list). Unrecognized web pages first use this Mac's own results (WebImageMemory),
/// then this list, and only when neither knows do they try pasting for the first time (see
/// PasteController.matches). Hard-coded known sites (ChatGPT, Slack…) come first; the list can't change them.
/// - The list: GET /api/paste-domains → {"version":1,"images":[…],"text":[…]}, public, no device ID or token;
///   sites in images take screenshots (text labelled "image N"), sites in text don't
///   (text only). An entry also covers its subdomains; the longest match wins.
///   Cached locally for a day (~/Library/Application Support/SayHere/paste-domains.json); setting new
///   content with screenshots checks in the background whether to refresh; pasting reads memory only.
/// - Reports: when this Mac determines that a site does / doesn't take screenshots (a definite
///   result of the kind WebImageMemory records), it's reported only with "Help improve" on:
///   POST /api/paste-domains/report {"domain", "landed", "consent_version"?}, with the
///   sign-in token, no device ID (as with "Help improve" uploads, see Contribute).
///   Only public domains the backend accepts (same rules as the backend's publicHost(),
///   see reportable: no IPs, local or LAN addresses, company intranet names,
///   personal machines and tunnels (*.ts.net, *.synology.me, *.ngrok-free.app…), or *.github.io-style domains where many people each have their own site;
///   no non-ASCII domains: there's no ready punycode conversion and the backend needs
///   punycode); each domain is reported once (reported ones are recorded in the cache file).
///   Backend says "Help improve" is off (404) or rate limited (429): no more reports this run; token
///   or consent wrong (401, 403): not now, next time; domain rejected (400): recorded as reported.
enum PasteDomains {
    struct List: Codable, Equatable {
        var version: Int
        var images: [String]
        var text: [String]
    }

    private struct Cache: Codable {
        var fetchedAt: Date?
        var list: List?
        var reported: [String]
    }

    static let maxAge: TimeInterval = 86_400
    nonisolated(unsafe) static var fileURL = Storage.modelsRoot.deletingLastPathComponent().appendingPathComponent("paste-domains.json")
    /// Read and written on the main thread only
    nonisolated(unsafe) private static var cache: Cache?
    nonisolated(unsafe) private static var fetching = false
    /// No more reports this run (backend says it's off, or rate limited)
    nonisolated(unsafe) private static var reportsOff = false
    nonisolated(unsafe) private static var reporting: Set<String> = []
    private static let writeQueue = DispatchQueue(label: "sayhere.pastedomains", qos: .utility)

    // MARK: List

    /// This site on the list: takes screenshots true, doesn't false, not listed (or equally long matching entries on both sides) nil
    static func lookup(_ host: String) -> Bool? {
        guard let list = load().list else { return nil }
        return verdict(host, in: list)
    }

    /// Same as above (pure function, for self-checks): host and entries compared lowercased with
    /// a leading www. removed; an entry also covers its subdomains; the longest one decides
    static func verdict(_ host: String, in list: List) -> Bool? {
        let h = WebImageMemory.key(host)
        func best(_ entries: [String]) -> Int {
            entries.map(WebImageMemory.key).filter { !$0.isEmpty && (h == $0 || h.hasSuffix("." + $0)) }.map(\.count).max() ?? -1
        }
        let yes = best(list.images), no = best(list.text)
        if yes < 0 && no < 0 { return nil }
        return yes == no ? nil : yes > no
    }

    /// Whether the list should be downloaded again (pure function, for self-checks): never downloaded, or older than a day
    static func stale(fetchedAt: Date?, now: Date = Date()) -> Bool {
        guard let fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= maxAge || fetchedAt > now
    }

    /// Called when new content with screenshots is set (main thread): loads the cache; if the
    /// list is older than a day, downloads it again in the background (on failure, next time)
    static func refreshIfStale() {
        guard stale(fetchedAt: load().fetchedAt), !fetching else { return }
        fetching = true
        Task {
            let list = try? await Backend.request("api/paste-domains", method: "GET", timeout: 10, anonymous: true)
            await MainActor.run {
                fetching = false
                guard let list, let parsed = parse(list) else { return }
                var c = load()
                c.list = parsed
                c.fetchedAt = Date()
                save(c)
            }
        }
    }

    /// Turns the backend's JSON into a list (pure function, for self-checks): version 1, images / text as string arrays; anything else isn't used
    static func parse(_ obj: [String: Any]) -> List? {
        guard obj["version"] as? Int == 1, let images = obj["images"] as? [String], let text = obj["text"] as? [String] else { return nil }
        let clean = { (a: [String]) in a.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }.prefix(5000).map { $0 } }
        return List(version: 1, images: clean(images), text: clean(text))
    }

    // MARK: Reporting

    /// This Mac determined whether this site takes screenshots (called by PasteController.rememberWebImages,
    /// main thread): report if "Help improve" is on, it's a public domain and not reported yet
    static func report(_ host: String, landed: Bool) {
        let key = WebImageMemory.key(host)
        guard !reportsOff, reportable(key), Contribute.enabled, !load().reported.contains(key), !reporting.contains(key) else { return }
        let token = Contribute.token()
        guard token.ok else { return }
        var body: [String: Any] = ["domain": key, "landed": landed]
        if let c = Contribute.consentRecord { body["consent_version"] = c.version }
        reporting.insert(key)
        Task {
            let outcome: ReportOutcome
            do {
                _ = try await Backend.request("api/paste-domains/report", body: body, timeout: 10, token: token.token, device: false)
                outcome = .done
            } catch Backend.Failure.http(let status, _) {
                outcome = Self.outcome(status: status)
            } catch {
                outcome = .retryLater   // offline, timeout
            }
            await MainActor.run {
                reporting.remove(key)
                switch outcome {
                case .done:
                    var c = load()
                    if !c.reported.contains(key) { c.reported.append(key); c.reported = Array(c.reported.suffix(2000)) }
                    save(c)
                case .stopForNow: reportsOff = true
                case .retryLater: break
                }
            }
        }
    }

    enum ReportOutcome: Equatable { case done, stopForNow, retryLater }

    /// What to do with the backend's status code (pure function, for self-checks): accepted,
    /// or domain rejected (400: reporting again won't change it), count as reported;
    /// "Help improve" off (404) or rate limited (429): no more reports this run; token or consent wrong (401, 403) and other errors: try next time
    static func outcome(status: Int) -> ReportOutcome {
        switch status {
        case 200..<300, 400: return .done
        case 404, 429: return .stopForNow
        default: return .retryLater
        }
    }

    /// Whether this domain may be reported (pure function, for self-checks): same rules as
    /// the backend's publicHost() (change one, change the other),
    /// so what the backend rejects isn't sent from here, rather than sending names of company
    /// intranets, your own NAS or tunnel addresses with the sign-in token only to get a 400 back:
    /// ASCII, 4–253 characters, at least two labels, each 1–63 characters and not starting or
    /// ending with "-"; the last label is letters (or xn--) and not local, corp, lan or similar;
    /// no IP in the name (10.0.0.5, 192-168-1-1.x.com); not a personal machine or tunnel (*.ts.net, *.synology.me, *.ngrok-free.app, *.trycloudflare.com…);
    /// apart from the last two labels, no label is internal, intranet, corp, vpn or similar
    /// (jira.corp.acme.com); without www. it isn't itself a shared suffix like github.io or co.uk.
    /// Blocked here beyond the backend: local and LAN addresses (Clipboard.isLocalHost),
    /// a trailing dot, and *.github.io (personal sites, which the backend accepts)
    static func reportable(_ host: String) -> Bool {
        var h = host.lowercased()
        guard h.count >= 4, h.count <= 253, h.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }),
              !Clipboard.isLocalHost(h) else { return false }
        var labels = h.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { return false }
        let tld = labels[labels.count - 1]
        guard matches(tld, tldPattern), !nonPublic.contains(tld), !matches(h, ipLike) else { return false }
        func under(_ suffixes: [String]) -> Bool { suffixes.contains { h == $0 || h.hasSuffix("." + $0) } }
        if under(personal) || labels.dropLast(2).contains(where: inside.contains) { return false }
        if h.hasPrefix("www."), labels.count > 2 { h = String(h.dropFirst(4)); labels.removeFirst() }
        if sharedSuffixes.contains(h) || (labels.count == 2 && genericSLD.contains(labels[0])) { return false }
        return !under(["github.io"])
    }

    // The lists below are the same as the backend's (NON_PUBLIC, PERSONAL, SHARED_SUFFIXES, GENERIC_SLD, INSIDE, IP_LIKE); keep both sides identical
    /// Non-public names (last label)
    private static let nonPublic: Set<String> = ["localhost", "local", "test", "example", "invalid", "internal", "intranet", "lan", "home",
        "corp", "private", "localdomain", "onion", "arpa", "alt", "lab", "box", "intra", "priv", "mail", "domain",
        "workgroup", "localnet", "gateway", "router"]
    /// Names given to personal machines and tunnels: everything under these is someone's own machine
    private static let personal = ["ts.net", "nip.io", "sslip.io", "xip.io", "ngrok.io", "ngrok.app", "ngrok.dev", "ngrok-free.app",
        "ngrok-free.dev", "synology.me", "duckdns.org", "dyndns.org", "ddns.net", "no-ip.org", "dynu.net", "myfritz.net",
        "trycloudflare.com", "loca.lt", "localhost.run"]
    /// Hosting suffixes shared by many unrelated sites: the suffix alone says nothing about which site
    private static let sharedSuffixes: Set<String> = ["github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "herokuapp.com", "web.app", "firebaseapp.com", "appspot.com", "azurewebsites.net", "cloudfront.net", "blogspot.com",
        "glitch.me", "replit.app", "repl.co", "onrender.com", "fly.dev", "railway.app", "surge.sh", "now.sh", "wixsite.com",
        "notion.site", "framer.app", "webflow.io", "bubbleapps.io", "streamlit.app"]
    /// Second labels of public suffixes like co.uk: two-label names like these are suffixes, not sites
    private static let genericSLD: Set<String> = ["co", "com", "net", "org", "gov", "edu", "ac", "or", "ne", "go", "gob", "mil", "nic", "ltd", "plc"]
    /// Labels that mean inside a company's own network, even under a public domain
    private static let inside: Set<String> = ["internal", "intranet", "corp", "vpn", "lan", "private", "int", "local", "office", "staff"]
    private static let ipLike = try! NSRegularExpression(pattern: #"(^|[.-])\d{1,3}([.-]\d{1,3}){3}([.-]|$)"#)
    private static let tldPattern = try! NSRegularExpression(pattern: #"^(?:[a-z]{2,63}|xn--[a-z0-9-]{2,59})$"#)
    private static func matches(_ s: String, _ re: NSRegularExpression) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    // MARK: Cache file

    private static func load() -> Cache {
        if let cache { return cache }
        let c = (try? Data(contentsOf: fileURL)).flatMap { try? decoder.decode(Cache.self, from: $0) } ?? Cache(fetchedAt: nil, list: nil, reported: [])
        cache = c
        return c
    }

    private static func save(_ c: Cache) {
        cache = c
        let url = fileURL
        writeQueue.async {
            guard let data = try? encoder.encode(c) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    /// For self-checks: switch to another file and clear memory (read from the file next time); write a list into it (offline)
    static func testUse(_ url: URL) {
        writeQueue.sync {}
        fileURL = url
        cache = nil
    }
    static func testSet(_ list: List?, fetchedAt: Date?) {
        var c = load()
        c.list = list
        c.fetchedAt = fetchedAt
        save(c)
        writeQueue.sync {}
    }
}
