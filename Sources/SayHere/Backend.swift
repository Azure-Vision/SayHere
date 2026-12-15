import Foundation
import QuartzCore

/// 我们自己的后台（say.here，和官网是同一个项目，代码不在这个仓库里）。App 里不带任何服务商的 Key，用户也不用配。
/// - 语音转写：`POST /api/stt-token` 要一个临时令牌（后台同时说用哪家：Soniox / ElevenLabs），App 拿着令牌直连服务商实时转写——音频不经过我们的服务器，延迟不变。
/// - 文字整理：`POST /api/polish` 发句子和屏幕上的文字，服务器拼提示词、调模型，返回每句整理后的文字。
/// 每个请求带设备号（第一次运行时随机生成、存在本机）和 App 版本，服务器按它们限流；登录了的话还带上令牌（Authorization: Bearer sh_…，见 Account）。
/// 收费开了以后，云端转写和整理要登录、要有试用或 Pro：401 / 402 / 426 交给 Account.rejected。
/// 开发调试：环境变量 SAYHERE_API 改后台地址（预览部署再加 SAYHERE_BYPASS）；设了 SAYHERE_DIRECT=1 再加 SONIOX_API_KEY / ELEVENLABS_API_KEY / OPENROUTER_API_KEY 才绕过后台直接调服务商（只有 Key 不算）。
enum Backend {
    static var base: URL {
        URL(string: ProcessInfo.processInfo.environment["SAYHERE_API"] ?? UserDefaults.standard.string(forKey: "apiBase") ?? "https://say.here")!
    }

    /// 官网上的一页，按界面语言（英文不带语言前缀，和登录页一样）：sitePage("privacy/", anchor: "privacy.improve")
    static func sitePage(_ path: String, anchor: String? = nil) -> URL {
        let b = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: b + "/" + (L.code == "en" ? "" : L.code + "/") + path + (anchor.map { "#" + $0 } ?? ""))!
    }

    /// 本机的设备号（随机，不含任何个人信息），用于限流
    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "deviceID")
        return id
    }

    enum Failure: LocalizedError {
        case http(Int, String)
        case badResponse
        /// 后台限流（每台设备、每个 IP 每小时有上限）：重试也没用，等一会儿再录
        var rateLimited: Bool { if case .http(429, _) = self { return true }; return false }
        /// 被版本 / 登录 / 套餐拦下（426 update_required、401 sign_in_required、402 plan_required），重试也没用。
        /// 登录和套餐只在登录功能开着时算（关着时照旧当普通错误：重推一遍，不行再用已下载的本机模型）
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
        /// Free 套餐（402）：改用本机转写
        var planRequired: Bool { gate == .plan }
        var status: Int { if case .http(let s, _) = self { return s }; return 0 }
        /// 后台的错误码：返回的是 {"error": "…"}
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

        /// 错误里别的字段（retry_in、attempts_left 这些）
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

    /// 这个接口发到哪个站：套餐模拟中（测试版）云端转写、整理走正式站（预览上没有转写服务的 Key）
    private static func site(for path: String) -> URL {
        SimRouting.cloudViaSite && (path == "api/stt-token" || path == "api/polish") ? URL(string: "https://say.here")! : base
    }

    /// 发一个请求，返回 JSON 对象；不是 200 就抛 Failure.http（带状态码和返回的内容）。
    /// 登录了的话带上令牌（Authorization: Bearer）；token 参数用来在退出登录时带上刚删掉的那个。
    /// anonymous：不带设备号和令牌。device: false：只是不带设备号（“帮助改进”：录制按账号存、能随账号删，但不和这台 Mac 的设备号关联，见 Contribute）
    /// metrics：要这次请求的连接情况（整理的请求用：花了多久、连接是不是现成的，写进 .diag.json）。
    /// 出错（超时、断网、被取消）时也给一次，带上 failure；不是 200 时 status 是那个状态码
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
        // 只给开发联调：Vercel 预览部署有访问保护，SAYHERE_BYPASS 放它的绕过密钥（正式站不需要，App 里永远没有）
        // 测试版从启动台打开时没有环境变量，读本机文件（TestBuild.previewBypass）；发往正式站的请求不带
        if let b = TestBuild.previewBypass, req.url?.host != "say.here" { req.setValue(b, forHTTPHeaderField: "x-vercel-protection-bypass") }
        if method != "GET" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        }
        // 这个请求带的令牌（401 时只删它，不删期间刚登录换到的新令牌）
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
            // 云端转写、整理、付款、推荐被登录 / 套餐 / 版本拦下：交给 Account（回到登录、改用本机转写并提示升级、提示更新）。
            // 登录接口自己的 401（signed_out、过期的 code）由 Account 在那边处理
            if [401, 402, 426].contains(code), !path.hasPrefix("api/auth/") {
                let error = Failure.errorCode(in: text)
                Task { @MainActor in Account.shared.rejected(status: code, error: error, token: sentToken) }
            }
            throw Failure.http(code, text)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.badResponse }
        return obj
    }

    /// 实时转写的临时令牌（后台用自己的服务商 Key 去换，约 0.25 秒）。provider：soniox / elevenlabs（老后台不返回，即 elevenlabs）；
    /// model：后台指定的模型，可能为空
    /// recording：这段录制的编号（录到一半用完试用额度时，后台据此让这段照样整理完）
    /// maxSeconds：这次连接最多能录多少秒（收费开着时后台按 pro_recording_seconds 给，Soniox 不接受那么长就是 3600；
    /// 备用的 ElevenLabs 和收费关着时没有）
    static func sttToken(recording: String? = nil) async throws -> (provider: String?, token: String, model: String?, maxSeconds: Int?) {
        let obj = try await post("api/stt-token", recording.map { ["recording": $0] } ?? [:], timeout: 5)
        guard let t = obj["token"] as? String else { throw Failure.badResponse }
        return (obj["provider"] as? String, t, obj["model"] as? String, obj["max_seconds"] as? Int)
    }

    /// 文字整理：返回和输入一一对应的句子（服务器那边已经做了模型对冲、去掉思考内容）
    /// tone：粘贴目标那一类的语气（Tone.rawValue）；后台不认得的语气（老后台）当没有。
    /// note：那一类用户写的一句要求（ToneCategory.note）；老后台不认得、不管。
    /// noteApplied：后台说要求放进了提示词（这时整句被删空的要求更严，见 TranscriptPolisher.accept）
    /// breaks：后台按意思建议从哪几行另起一段（1 开始的行号，对应 sentences；老后台没有）。原样带回去，在 TranscriptPolisher 里检查
    /// diag：这一段录制的诊断记录（整理请求本身的耗时、连接情况记在它上面）。在发之前就定下来，不用“现在正在处理的那一段”：
    /// 回复来得晚的话，那时可能已经换成别的录制了；重新转写不记（nil）
    static func polish(sentences: [String], screen: String, languages: [String], recording: String? = nil,
                       tone: String? = nil, note: String? = nil, diag: RecordingDiag? = nil)
        async throws -> (texts: [String], model: String, noteApplied: Bool, breaks: Any?) {
        var body: [String: Any] = ["sentences": sentences, "screen": screen, "languages": languages]
        if let recording { body["recording"] = recording }
        if let tone { body["tone"] = tone }
        if let note, !note.isEmpty { body["toneNote"] = note }
        let obj = try await request("api/polish", body: body, timeout: 8, metrics: diag.map { diag in { c in
            // 只算整理这一个请求：发出去到收到回复（.diag.json 的 stages_ms.polish 是从按下结束算起的，含等转写）。
            // 出错的也记（慢的往往是这些）：polish_req_failed 是原因，polish_req_status 是不是 200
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
    /// 学词：本机规则拿不准的几处改动（只有“原来的 → 改成的”，见 CorrectionRules.modelPairs）问后台的模型。
    /// 回来的 results 和 pairs 一一对应；term 是要存的写法（那一处 to 里的一个完整的词）。
    /// decided 为 false：没有模型回答（后台的模型都出错了），按本机的老办法。最多等 30 秒（调用方再套一层总的期限）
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
    /// 一次请求的连接情况：ms 发出到收到回复；reused 用的是不是现成的连接；connectMs 新建连接（TCP + TLS）花了多久
    struct Connection {
        var ms: Int
        var reused: Bool?
        var connectMs: Int?
        /// 回复的状态码（出错没有回复时 nil）
        var status: Int?
        /// 出错的原因：timeout / offline / cancelled / 其他错误码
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

    /// 收集一次请求的 URLSessionTaskMetrics
    final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var collected: URLSessionTaskMetrics?
        var metrics: URLSessionTaskMetrics? { lock.withLock { collected } }
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.withLock { collected = metrics }
        }
    }
}
