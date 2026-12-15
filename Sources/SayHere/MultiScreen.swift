import AppKit
import ScreenCaptureKit

/// 多块屏幕：录屏视频只录开始录制时光标所在的那块（主屏，见 ScreenRecorder），别的屏幕上也照样显示激光笔、点击标记，
/// 在那上面指、点、划选照样记下、列出来；截图不从视频里取（视频里没有那块屏幕），而是在该截图的那一刻单独给那块屏幕截一张
/// （ScreenCaptureKit 单帧，和录屏一样把 Say Here 自己的提示层排除在外），存在会话目录的 .screens/ 里，录完照常裁剪、标注、OCR。
/// 只在本机，不加任何模型调用。
struct OtherScreen {
    let id: CGDirectDisplayID
    let bounds: CGRect          // CG 全局坐标（左上角原点，单位 point）
    let name: String            // 给人看的名字（显示器型号）；同名的加编号区分
    let pixelSize: CGSize       // 截图的像素尺寸：和录屏一样，长边不超过 1920

    /// 和录屏视频同样的尺寸规则：按屏幕的像素密度，长边限 1920，偶数
    static func pixelSize(for bounds: CGRect, scale: CGFloat) -> CGSize {
        let k = min(scale, 1920 / max(bounds.width, bounds.height, 1))
        return CGSize(width: CGFloat(Int(bounds.width * k) & ~1), height: CGFloat(Int(bounds.height * k) & ~1))
    }

    /// 现在接着的、除了 main 以外的屏幕
    @MainActor
    static func current(excluding main: CGDirectDisplayID) -> [OtherScreen] {
        var out: [OtherScreen] = []
        for s in NSScreen.screens {
            guard let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value, id != main else { continue }
            let b = CGDisplayBounds(id)
            out.append(OtherScreen(id: id, bounds: b, name: s.localizedName, pixelSize: pixelSize(for: b, scale: s.backingScaleFactor)))
        }
        return uniqueNames(out)
    }

    /// 同名的屏幕（两台一样的显示器）：按从左到右加编号
    static func uniqueNames(_ screens: [OtherScreen]) -> [OtherScreen] {
        let counts = Dictionary(grouping: screens, by: \.name).mapValues(\.count)
        var seen: [String: Int] = [:]
        return screens.sorted { $0.bounds.minX < $1.bounds.minX }.map { s in
            guard counts[s.name, default: 0] > 1 else { return s }
            seen[s.name, default: 0] += 1
            return OtherScreen(id: s.id, bounds: s.bounds, name: "\(s.name) \(seen[s.name]!)", pixelSize: s.pixelSize)
        }
    }
}

/// 别的屏幕上的操作的截图：在该截图的那一刻单独截那块屏幕，写成会话目录里的 .screens/<名字>.jpg。
/// 截图在后台做（ScreenCaptureKit 是异步的，不卡主线程、不卡激光笔）；录制结束时等还没截完的（最多几秒）。
/// 截图时机（实测这台 Mac，主屏 1920×1240：单帧 55~70 毫秒、第一次 130 毫秒；本进程 CPU 每张约 6 毫秒，JPEG 5 毫秒）：
/// - 点击：按下那一刻就发起（大多数 App 松手才响应，按下到松手一般 80~150 毫秒）；开始录制后先空截一张预热，第一次不慢；
/// - 指向：激光笔在那块屏幕上亮着时每 0.2 秒截一张备用（只在亮着时，平时不截、不常开录屏流），指完用结束时刻之前最近的那张
///   （和录屏那块屏幕取结束时刻的画面一样）；没有备用的才在指完时补截。
final class ScreenShots: @unchecked Sendable {
    static let folder = ".screens"
    private let dir: URL
    private let lock = NSLock()
    private var pending = 0
    private var filters: [CGDirectDisplayID: SCContentFilter] = [:]
    private var ready: Task<Void, Never>?
    private var stopped = false
    /// 激光笔亮着时截的备用图：屏幕 → [(发起的录制时刻, 文件名)]
    private var lit: [CGDirectDisplayID: [(t: Double, name: String)]] = [:]
    /// 已经截好的（文件写完了）、截失败的、被挤出最近那几张的备用图（写完就删）
    private var written: Set<String> = []
    private var failed: Set<String> = []
    private var discard: Set<String> = []
    /// 某张备用图要另存成的名字（还没写完时先记着，写完再复制）
    private var aliases: [String: [String]] = [:]

    init(dir: URL, screens: [OtherScreen]) {
        self.dir = dir
        guard !screens.isEmpty else { return }
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent(Self.folder), withIntermediateDirectories: true)
        // 各块屏幕的截图范围：和录屏一样按 App 排除 Say Here 自己（提示层、胶囊），Say Here 的普通窗口照截
        ready = Task.detached(priority: .userInitiated) { [weak self] in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
            let own = await ScreenRecorder.ownApplication(content)
            let pid = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen }
            var f: [CGDirectDisplayID: SCContentFilter] = [:]
            for s in screens {
                guard let d = content.displays.first(where: { $0.displayID == s.id }) else { continue }
                f[s.id] = SCContentFilter(display: d, excludingApplications: own, exceptingWindows: ownWindows)
            }
            self?.lock.withLock { self?.filters = f }
            // 预热：每块屏幕先空截一张（第一次 130 毫秒左右，之后 60 毫秒），点第一下时就不慢
            for s in screens {
                guard let filter = f[s.id] else { continue }
                _ = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: Self.config(s))
            }
        }
    }

    static func config(_ screen: OtherScreen) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = Int(screen.pixelSize.width)
        config.height = Int(screen.pixelSize.height)
        config.showsCursor = true
        return config
    }

    /// 截图文件名：点击用按下那一刻（点击要按下时的样子，点击事件松手时才记下），别的用事件的开始时间
    static func name(_ ev: InputEvent) -> String { name(kind: ev.kind == .click ? "press" : ev.kind.rawValue, t: ev.t) }
    static func name(kind: String, t: Double) -> String { "\(kind)-\(Int((t * 1000).rounded()))" }
    static func url(in dir: URL, _ name: String) -> URL { dir.appendingPathComponent(folder).appendingPathComponent(name + ".jpg") }

    /// 过 delay 秒给这块屏幕截一张，存成 name.jpg（在后台）。force：录制已经结束也截（给已经记下的指向补截）
    func capture(_ name: String, screen: OtherScreen, delay: Double = 0, force: Bool = false) {
        let go: Bool = lock.withLock {
            guard !stopped || force else { return false }
            pending += 1
            return true
        }
        guard go else { return }
        let url = Self.url(in: dir, name)
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { self?.done() }
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            await self?.ready?.value
            guard let self else { return }
            let filter = self.lock.withLock { self.filters[screen.id] }
            let img: CGImage? = if let filter { try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: Self.config(screen)) } else { nil }
            guard let img else {
                // 没截到：已经被指向用上的备用图，给那条指向补截一张
                let waiting: [String] = self.lock.withLock {
                    self.failed.insert(name)
                    return self.aliases.removeValue(forKey: name) ?? []
                }
                for w in waiting { self.capture(w, screen: screen, force: true) }
                return
            }
            PostProcessor.writeJPEG(img, to: url)
            let (copies, drop): ([String], Bool) = self.lock.withLock {
                self.written.insert(name)
                // 备用图：录制已经结束、或者已经被挤出最近那几张的，用完就删
                let drop = Self.isSpare(name) && (self.stopped || self.discard.contains(name))
                return (self.aliases.removeValue(forKey: name) ?? [], drop)
            }
            for c in copies { try? FileManager.default.copyItem(at: url, to: Self.url(in: self.dir, c)) }
            if drop { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func isSpare(_ name: String) -> Bool { name.hasPrefix("lit-") }
    /// 结束时刻之前（含 0.02 秒误差）最近的那张备用图
    static func pickSpare(_ list: [(t: Double, name: String)], end: Double) -> String? { list.last(where: { $0.t <= end + 0.02 })?.name }
    /// 超过 maxSpares 张时去掉最早的，返回去掉的名字
    static func evict(_ list: inout [(t: Double, name: String)]) -> [String] {
        guard list.count > maxSpares else { return [] }
        let out = list.prefix(list.count - maxSpares).map(\.name)
        list.removeFirst(list.count - maxSpares)
        return out
    }
    /// 每块屏幕最多留这么多张备用图（0.2 秒一张，约 2 秒）：一直按着、一直亮着时滚动替换，不越积越多
    static let maxSpares = 10

    /// 激光笔在这块屏幕上亮着：截一张备用（t：录制时刻）。超过 maxSpares 张的，最早的那张删掉
    func captureLit(screen: OtherScreen, t: Double) {
        let name = Self.name(kind: "lit", t: t)
        let old: [String] = lock.withLock {
            guard !stopped else { return [] }
            lit[screen.id, default: []].append((t, name))
            var out: [String] = []
            for o in Self.evict(&lit[screen.id, default: []]) {
                // 已经被指向用上、还没截完的：截完复制过去以后再删
                if written.contains(o), aliases[o] == nil { out.append(o) } else { discard.insert(o) }
            }
            return out
        }
        for o in old { try? FileManager.default.removeItem(at: Self.url(in: dir, o)) }
        capture(name, screen: screen)
    }

    /// 指完了：用 end 之前最近的那张备用图存成 name（还没截完的，截完再存；截失败的，到时补截）。
    /// 没有备用、或者那张已经截失败了，返回 false（外面现在补截）
    @discardableResult
    func adoptLit(_ name: String, screen: OtherScreen, end: Double) -> Bool {
        let src: (name: String, ready: Bool)? = lock.withLock {
            guard let s = Self.pickSpare(lit[screen.id] ?? [], end: end), !failed.contains(s) else { return nil }
            if written.contains(s) { return (s, true) }
            aliases[s, default: []].append(name)
            return (s, false)
        }
        guard let src else { return false }
        if src.ready { try? FileManager.default.copyItem(at: Self.url(in: dir, src.name), to: Self.url(in: dir, name)) }
        return true
    }

    private func done() { lock.withLock { pending -= 1 } }

    /// 录制结束：不再截新的，等还没截完的（最多 timeout 秒；每 0.05 秒看一眼），删掉备用图
    /// （要用的已经另存成指向自己的名字；等满了才写完的那几张，写完时自己删）
    func finish(timeout: Double = 3) async {
        lock.withLock { stopped = true }
        let deadline = Date().addingTimeInterval(timeout)
        while lock.withLock({ pending > 0 }), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        Self.removeSpares(in: dir)
    }

    /// 取消录制：不再截新的，不等；备用图删掉（还在截的写完时自己删）
    func cancel() {
        lock.withLock { stopped = true }
        Self.removeSpares(in: dir)
    }

    /// 会话目录里的备用图（lit-*.jpg）都删掉：录完、取消、恢复处理完时
    static func removeSpares(in dir: URL) {
        let folder = dir.appendingPathComponent(Self.folder)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isSpare(f) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(f))
        }
    }
}
