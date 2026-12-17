import Foundation
import QuartzCore

/// Our own backend (say.here, the same project as the website; its code isn't in this repo). The app ships no provider keys, and users don't configure any.
/// - Transcription: `POST /api/stt-token` gets a temporary token (the backend also says which provider: Soniox / ElevenLabs),
///   and the app streams to the provider directly with it — audio doesn't pass through our servers, and latency is unchanged.
/// - Cleanup: `POST /api/polish` sends the sentences and the on-screen text;
///   the server builds the prompt, calls the model, and returns each sentence cleaned up.
/// Every request carries the device ID (random, generated on first run and stored locally) and the app version,
/// which the server rate-limits by; when signed in, also the token (Authorization: Bearer sh_…, see Account).
/// Once billing is on, cloud transcription and cleanup need a sign-in and a trial or Pro: 401 / 402 / 426 go to Account.rejected.
/// Development: the SAYHERE_API environment variable changes the backend address (plus SAYHERE_BYPASS for preview deployments);
/// only with SAYHERE_DIRECT=1 plus SONIOX_API_KEY / ELEVENLABS_API_KEY / OPENROUTER_API_KEY
/// does it skip the backend and call providers directly (keys alone don't).
enum Backend {
    static var base: URL {
        URL(string: ProcessInfo.processInfo.environment["SAYHERE_API"] ?? UserDefaults.standard.string(forKey: "apiBase") ?? "https://say.here")!
    }

    /// A page on the website, in the UI language (no language prefix for English,
    /// same as the login page): sitePage("privacy/", anchor: "privacy.improve")
    static func sitePage(_ path: String, anchor: String? = nil) -> URL {
        let b = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: b + "/" + (L.code == "en" ? "" : L.code + "/") + path + (anchor.map { "#" + $0 } ?? ""))!
    }

    /// This Mac's device ID (random, no personal information), used for rate limiting
    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "deviceID")
        return id
    }

    enum Failure: LocalizedError {
        case http(Int, String)
        case badResponse
        /// Rate limited by the backend (an hourly cap per device and per IP): retrying won't help; wait a while before recording again
        var rateLimited: Bool { if case .http(429, _) = self { return true }; return false }
        /// Blocked by version / sign-in / plan (426 update_required, 401 sign_in_required, 402 plan_required); retrying won't help.
        /// Sign-in and plan only count while the sign-in feature is on (when it's off they're
        /// ordinary errors as before: retry once, then fall back to the downloaded on-device model)
        var gate: CloudGate.Block? {
            guard case .http(let s, _) = self else { return nil }
            switch (s, code) {
            case (426, "update_required"?): return .update
            case (401, "sign_in_required"?) where Features.account: return .signIn
            case (402, "plan_required"?) where Features.account: return .plan
            default: return nil
            }
        }
        var blocksCloud: Bool { gate != nil }
        /// Free plan (402): switch to on-device transcription
        var planRequired: Bool { gate == .plan }
        var status: Int { if case .http(let s, _) = self { return s }; return 0 }
        /// The backend's error code: the reply is {"error": "…"}
        var code: String? { if case .http(_, let body) = self { return Self.errorCode(in: body) }; return nil }
        var errorDescription: String? {
            switch self {
            case .http(429, _): return L.t("out.rateLimited")
            case .http(401, _): return L.t("plan.err.signIn")
            case .http(402, _): return L.t("plan.err.free")
            case .http(426, _): return L.t("plan.err.update")
            case .http(let c, let m): return "say.here \(c): \(m.prefix(200))"
            case .badResponse: return "say.here: bad response"
            }
        }

        /// Other fields in the error (retry_in, attempts_left and so on)
        func field(_ key: String) -> Any? {
            guard case .http(_, let body) = self,
                  let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
            return obj[key]
        }
        static func errorCode(in body: String) -> String? {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
            return obj["error"] as? String
        }
    }

    static func post(_ path: String, _ body: [String: Any], timeout: Double) async throws -> [String: Any] {
        try await request(path, body: body, timeout: timeout)
    }

    /// Which site this endpoint goes to: during plan simulation (test builds), cloud transcription
    /// and cleanup go to the production site (previews don't have the transcription service's keys)
    private static func site(for path: String) -> URL {
        SimRouting.cloudViaSite && (path == "api/stt-token" || path == "api/polish") ? URL(string: "https://say.here")! : base
    }

    /// Sends a request and returns the JSON object; throws Failure.http (with the status code and the reply body) unless it's 200.
    /// When signed in, carries the token (Authorization: Bearer); the token parameter is for carrying the just-deleted one when signing out.
    /// anonymous: no device ID or token. device: false: just no device ID ("Help improve":
    /// recordings are stored per account and deleted with it, but not linked to this Mac's device ID, see Contribute)
    /// metrics: the connection details of this request (used by cleanup requests:
    /// how long it took, whether the connection was reused; written to .diag.json).
    /// Also given on errors (timeout, offline, cancelled), with failure set; status is the status code when it isn't 200
    static func request(_ path: String, method: String = "POST", body: [String: Any]? = nil, timeout: Double,
                        token: String? = nil, anonymous: Bool = false, device: Bool = true,
                        metrics: ((Connection) -> Void)? = nil) async throws -> [String: Any] {
        var req = URLRequest(url: site(for: path).appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if !anonymous && device { req.setValue(deviceID, forHTTPHeaderField: "X-SayHere-Device") }
        req.setValue(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev", forHTTPHeaderField: "X-SayHere-Version")
        req.setValue(L.code, forHTTPHeaderField: "X-SayHere-Locale")
        if !anonymous, let t = token ?? AuthToken.read() { req.setValue("Bearer " + t, forHTTPHeaderField: "Authorization") }
        // For development testing only: Vercel preview deployments have access protection,
        // and SAYHERE_BYPASS holds its bypass secret (production doesn't need it, and the app never contains it)
        // The test build opened from Launchpad has no environment variables,
        // so it reads a local file (TestBuild.previewBypass); requests to production don't carry it
        if let b = TestBuild.previewBypass, req.url?.host != "say.here" { req.setValue(b, forHTTPHeaderField: "x-vercel-protection-bypass") }
        if method != "GET" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        }
        // The token this request carried (on a 401 delete only it, not a new token from a sign-in meanwhile)
        let sentToken = anonymous ? nil : req.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
        let watcher = metrics.map { _ in MetricsCollector() }
        let sentAt = CACurrentMediaTime()
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req, delegate: watcher)
        } catch {
            metrics?(Connection(ms: Int((CACurrentMediaTime() - sentAt) * 1000), from: watcher?.metrics, failure: Connection.failure(error)))
            throw error
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let metrics {
            var c = Connection(ms: Int((CACurrentMediaTime() - sentAt) * 1000), from: watcher?.metrics)
            c.status = code
            metrics(c)
        }
        guard code == 200 else {
            let text = String(data: data, encoding: .utf8) ?? ""
            // Cloud transcription, cleanup, payment or referrals blocked by sign-in / plan / version:
            // hand over to Account (back to sign-in, switch to on-device transcription and prompt to upgrade, prompt to update).
            // The sign-in endpoints' own 401s (signed_out, expired code) are handled by Account there
            if [401, 402, 426].contains(code), !path.hasPrefix("api/auth/") {
                let error = Failure.errorCode(in: text)
                Task { @MainActor in Account.shared.rejected(status: code, error: error, token: sentToken) }
            }
            throw Failure.http(code, text)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.badResponse }
        return obj
    }

    /// A temporary token for streaming transcription (the backend exchanges its own provider key for it,
    /// about 0.25 seconds). provider: soniox / elevenlabs (older backends don't return it, meaning elevenlabs);
    /// model: the model the backend picks, may be empty
    /// recording: this recording's ID (if the trial allowance runs out mid-recording, the backend uses it to still finish cleaning up this recording)
    /// maxSeconds: the longest this connection may record (with billing on,
    /// the backend gives pro_recording_seconds, or 3600 when Soniox won't accept that long;
    /// absent for the ElevenLabs fallback and with billing off)
    static func sttToken(recording: String? = nil) async throws -> (provider: String?, token: String, model: String?, maxSeconds: Int?) {
        let obj = try await post("api/stt-token", recording.map { ["recording": $0] } ?? [:], timeout: 5)
        guard let t = obj["token"] as? String else { throw Failure.badResponse }
        return (obj["provider"] as? String, t, obj["model"] as? String, obj["max_seconds"] as? Int)
    }

    /// Cleanup: returns sentences matching the input one to one (the server already does model hedging and strips thinking output)
    /// tone: the tone of the paste target's category (Tone.rawValue); tones an older backend doesn't know count as none.
    /// note: the user's one-line rule for that category (ToneCategory.note); older backends don't know it and ignore it.
    /// noteApplied: the backend says the rule went into the prompt (sentences cleaned
    /// up to nothing are then accepted more strictly, see TranscriptPolisher.accept)
    /// breaks: the lines the backend suggests starting a new paragraph at, by meaning (1-based line numbers into sentences;
    /// absent from older backends). Passed back as is and checked in TranscriptPolisher
    /// diag: this recording's diagnostic record (the cleanup request's own timing and connection
    /// details go on it). Fixed before sending, not "the recording being processed now":
    /// if the reply comes late, that may be a different recording by then; not recorded when re-transcribing (nil)
    static func polish(sentences: [String], screen: String, languages: [String], recording: String? = nil,
                       tone: String? = nil, note: String? = nil, diag: RecordingDiag? = nil)
        async throws -> (texts: [String], model: String, noteApplied: Bool, breaks: Any?) {
        var body: [String: Any] = ["sentences": sentences, "screen": screen, "languages": languages]
        if let recording { body["recording"] = recording }
        if let tone { body["tone"] = tone }
        if let note, !note.isEmpty { body["toneNote"] = note }
        let obj = try await request("api/polish", body: body, timeout: 8, metrics: diag.map { diag in { c in
            // Only this cleanup request: from sending to the reply (.diag.json's
            // stages_ms.polish counts from pressing stop, including waiting for transcription).
            // Failures are recorded too (the slow ones are often these): polish_req_failed is the cause, polish_req_status whether it was 200
            diag.set("polish_req_ms", c.ms)
            if let reused = c.reused { diag.set("polish_conn_reused", reused) }
            if let connect = c.connectMs { diag.set("polish_connect_ms", connect) }
            if let status = c.status, status != 200 { diag.set("polish_req_status", status) }
            if let failure = c.failure { diag.set("polish_req_failed", failure) }
        } })
        guard let texts = obj["texts"] as? [String], texts.count == sentences.count else { throw Failure.badResponse }
        return (texts, obj["model"] as? String ?? "say.here", obj["noteApplied"] as? Bool == true, obj["breaks"])
    }
}

extension Backend {
    /// Word learning: ask the backend's model about the few changes the local rules
    /// aren't sure of (only "original → changed to", see CorrectionRules.modelPairs).
    /// The results come back matching pairs one to one; term is the spelling to save (one whole word from that change's to).
    /// decided false: no model answered (all the backend's models errored),
    /// so fall back to the old local approach. Waits at most 30 seconds (callers add an overall deadline on top)
    struct LearnWordsAnswer: Sendable {
        var results: [(learn: Bool, term: String?)]
        var decided: Bool
    }

    static func learnWords(_ pairs: [(from: String, to: String)]) async throws -> LearnWordsAnswer {
        let obj = try await post("api/learn-words", ["pairs": pairs.map { ["from": $0.from, "to": $0.to] }], timeout: 30)
        guard let results = obj["results"] as? [[String: Any]], results.count == pairs.count else { throw Failure.badResponse }
        return LearnWordsAnswer(results: results.map { ($0["learn"] as? Bool == true, $0["term"] as? String) },
                                decided: obj["decided"] as? Bool ?? true)
    }
}

extension Backend {
    /// Connection details of one request: ms from sending to the reply;
    /// reused whether an existing connection was used; connectMs how long a new connection (TCP + TLS) took
    struct Connection {
        var ms: Int
        var reused: Bool?
        var connectMs: Int?
        /// The reply's status code (nil on errors with no reply)
        var status: Int?
        /// Why it failed: timeout / offline / cancelled / another error code
        var failure: String?

        init(ms: Int, from m: URLSessionTaskMetrics?, failure: String? = nil) {
            self.ms = ms
            self.failure = failure
            let t = m?.transactionMetrics.last { $0.resourceFetchType == .networkLoad } ?? m?.transactionMetrics.last
            reused = t?.isReusedConnection
            if let a = t?.connectStartDate, let b = t?.connectEndDate { connectMs = Int(b.timeIntervalSince(a) * 1000) }
        }

        static func failure(_ error: Error) -> String {
            switch (error as? URLError)?.code {
            case .timedOut?: return "timeout"
            case .notConnectedToInternet?, .networkConnectionLost?, .cannotFindHost?, .cannotConnectToHost?, .dnsLookupFailed?: return "offline"
            case .cancelled?: return "cancelled"
            case let code?: return "url_\(code.rawValue)"
            case nil: return error is CancellationError ? "cancelled" : "error"
            }
        }
    }

    /// Collects one request's URLSessionTaskMetrics
    final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var collected: URLSessionTaskMetrics?
        var metrics: URLSessionTaskMetrics? { lock.withLock { collected } }
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.withLock { collected = metrics }
        }
    }
}
