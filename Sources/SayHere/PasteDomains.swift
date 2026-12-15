import Foundation

/// 大家一起测出来的“哪些网站贴得进截图”（官网的公开名单）。认不出的网页先看本机自己贴过的结果（WebImageMemory），
/// 没贴过再看这份名单，都没有才第一次试着贴（见 PasteController.matches）。写死的已知网站（ChatGPT、Slack……）排在最前面，名单改不了它们。
/// - 名单：GET /api/paste-domains → {"version":1,"images":[…],"text":[…]}，公开、不带设备号和令牌；
///   images 里的网站截图贴得进（文字标“图N”），text 里的贴不进（只贴文字）。一个条目也管它的子域名，按最长的那条算。
///   本机缓存一天（~/Library/Application Support/SayHere/paste-domains.json），放进有截图的新内容时在后台看要不要更新，粘贴时只读内存。
/// - 上报：本机核对出一个网站贴得进 / 贴不进（WebImageMemory 记下的那种确定的结果）时，开着“帮助改进”才报：
///   POST /api/paste-domains/report {"domain", "landed", "consent_version"?}，带登录令牌、不带设备号（和“帮助改进”的上传一样，见 Contribute）。
///   只报后台收的公网域名（规则和后台的 publicHost() 一样，见 reportable：不报 IP、本机和局域网地址、公司内网的名字、
///   自己的机器和隧道（*.ts.net、*.synology.me、*.ngrok-free.app……）、*.github.io 这类一个域名下是很多人各自的网站的；
///   非 ASCII 的域名不报：没有现成的 punycode 转换，后台要 punycode），每个域名只报一次（报过的记在缓存文件里）。
///   后台说“帮助改进”没开（404）、限流（429）：这次运行不再报；令牌、同意不对（401、403）：这次不报，下次再说；域名不收（400）：记成报过。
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
    /// 只在主线程读写
    nonisolated(unsafe) private static var cache: Cache?
    nonisolated(unsafe) private static var fetching = false
    /// 这次运行不再上报（后台说没开、限流）
    nonisolated(unsafe) private static var reportsOff = false
    nonisolated(unsafe) private static var reporting: Set<String> = []
    private static let writeQueue = DispatchQueue(label: "sayhere.pastedomains", qos: .utility)

    // MARK: 名单

    /// 这个网站在名单上：贴得进 true、贴不进 false、不在名单上（或者两边一样长的条目都有）nil
    static func lookup(_ host: String) -> Bool? {
        guard let list = load().list else { return nil }
        return verdict(host, in: list)
    }

    /// 同上（纯函数，自检用）：host 和条目都按小写、去掉开头的 www. 比；条目也管它的子域名；最长的那条说了算
    static func verdict(_ host: String, in list: List) -> Bool? {
        let h = WebImageMemory.key(host)
        func best(_ entries: [String]) -> Int {
            entries.map(WebImageMemory.key).filter { !$0.isEmpty && (h == $0 || h.hasSuffix("." + $0)) }.map(\.count).max() ?? -1
        }
        let yes = best(list.images), no = best(list.text)
        if yes < 0 && no < 0 { return nil }
        return yes == no ? nil : yes > no
    }

    /// 名单该不该重新下（纯函数，自检用）：没下过、超过一天
    static func stale(fetchedAt: Date?, now: Date = Date()) -> Bool {
        guard let fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= maxAge || fetchedAt > now
    }

    /// 放进有截图的新内容时调（主线程）：读进缓存；名单超过一天就在后台重新下（失败了下次再说）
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

    /// 后台给的 JSON 变成名单（纯函数，自检用）：版本 1，images / text 是字符串数组；不是这样的不用
    static func parse(_ obj: [String: Any]) -> List? {
        guard obj["version"] as? Int == 1, let images = obj["images"] as? [String], let text = obj["text"] as? [String] else { return nil }
        let clean = { (a: [String]) in a.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }.prefix(5000).map { $0 } }
        return List(version: 1, images: clean(images), text: clean(text))
    }

    // MARK: 上报

    /// 本机核对出了这个网站贴不贴得进截图（PasteController.rememberWebImages 调，主线程）：开着“帮助改进”、是公网域名、没报过就报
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
                outcome = .retryLater   // 断网、超时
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

    /// 后台回的状态码怎么办（纯函数，自检用）：收下了、域名不收（400：再报也一样）算报过；
    /// “帮助改进”没开（404）、限流（429）这次运行不再报；令牌、同意不对（401、403）和别的错下次再说
    static func outcome(status: Int) -> ReportOutcome {
        switch status {
        case 200..<300, 400: return .done
        case 404, 429: return .stopForNow
        default: return .retryLater
        }
    }

    /// 能不能报这个域名（纯函数，自检用）：和后台 publicHost() 一样的规则（改一边要改另一边），
    /// 后台不收的这里就不发，免得带着登录令牌把公司内网、自己的 NAS、隧道地址这种名字发出去再被 400 退回来：
    /// ASCII、4～253 个字符、至少两段、每段 1～63 个字符且不以“-”开头结尾；最后一段是字母（或 xn--）且不是 local、corp、lan 这类；
    /// 名字里没有 IP（10.0.0.5、192-168-1-1.x.com）；不是自己的机器、隧道（*.ts.net、*.synology.me、*.ngrok-free.app、*.trycloudflare.com……）；
    /// 除了最后两段，没有一段是 internal、intranet、corp、vpn 这类（jira.corp.acme.com）；去掉 www. 后不是 github.io、co.uk 这种很多网站共用的后缀本身。
    /// 比后台多挡的：本机和局域网地址（Clipboard.isLocalHost）、带结尾的点，以及 *.github.io（每个人自己的网站，后台收）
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

    // 下面几份名单和后台的一样（NON_PUBLIC、PERSONAL、SHARED_SUFFIXES、GENERIC_SLD、INSIDE、IP_LIKE），两边要一样
    /// 不是公网的名字（最后一段）
    private static let nonPublic: Set<String> = ["localhost", "local", "test", "example", "invalid", "internal", "intranet", "lan", "home",
        "corp", "private", "localdomain", "onion", "arpa", "alt", "lab", "box", "intra", "priv", "mail", "domain",
        "workgroup", "localnet", "gateway", "router"]
    /// 给自己的机器、隧道起的名字：这下面的都是某个人自己的机器
    private static let personal = ["ts.net", "nip.io", "sslip.io", "xip.io", "ngrok.io", "ngrok.app", "ngrok.dev", "ngrok-free.app",
        "ngrok-free.dev", "synology.me", "duckdns.org", "dyndns.org", "ddns.net", "no-ip.org", "dynu.net", "myfritz.net",
        "trycloudflare.com", "loca.lt", "localhost.run"]
    /// 很多不相干的网站共用的托管后缀：光这个名字说明不了哪个网站
    private static let sharedSuffixes: Set<String> = ["github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "herokuapp.com", "web.app", "firebaseapp.com", "appspot.com", "azurewebsites.net", "cloudfront.net", "blogspot.com",
        "glitch.me", "replit.app", "repl.co", "onrender.com", "fly.dev", "railway.app", "surge.sh", "now.sh", "wixsite.com",
        "notion.site", "framer.app", "webflow.io", "bubbleapps.io", "streamlit.app"]
    /// co.uk 这种公共后缀的第二段：两段的这种名字是后缀，不是网站
    private static let genericSLD: Set<String> = ["co", "com", "net", "org", "gov", "edu", "ac", "or", "ne", "go", "gob", "mil", "nic", "ltd", "plc"]
    /// 说明在公司自己网络里的段，哪怕在公网域名下面
    private static let inside: Set<String> = ["internal", "intranet", "corp", "vpn", "lan", "private", "int", "local", "office", "staff"]
    private static let ipLike = try! NSRegularExpression(pattern: #"(^|[.-])\d{1,3}([.-]\d{1,3}){3}([.-]|$)"#)
    private static let tldPattern = try! NSRegularExpression(pattern: #"^(?:[a-z]{2,63}|xn--[a-z0-9-]{2,59})$"#)
    private static func matches(_ s: String, _ re: NSRegularExpression) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    // MARK: 缓存文件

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

    /// 自检用：换一个文件、清掉内存里的（下次从文件读）；写一份名单进去（不联网）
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
