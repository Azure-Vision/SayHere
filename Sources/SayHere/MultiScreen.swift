import AppKit
import ScreenCaptureKit

/// Multiple screens: the screen recording only covers the screen the pointer was on when recording started (the main one, see ScreenRecorder), but other screens still show the laser
/// and click marks, and pointing, clicking and selecting there are still recorded and listed; their screenshots don't come from the video (that screen isn't in it) but are taken of
/// that screen on its own at the screenshot moment (a ScreenCaptureKit single frame, excluding Say Here's own overlay as the screen recording does), saved in the session folder's
/// .screens/, and cropped, annotated and OCR'd as usual after recording.
/// Local only, no model calls added.
struct OtherScreen {
    let id: CGDirectDisplayID
    let bounds: CGRect          // CG global coordinates (top-left origin, in points)
    let name: String            // Name shown to people (display model); duplicates get a number to tell them apart
    let pixelSize: CGSize       // Screenshot pixel size: as in the screen recording, long side at most 1920

    /// The same size rules as the screen recording video: by the screen's pixel density, long side capped at 1920, even numbers
    static func pixelSize(for bounds: CGRect, scale: CGFloat) -> CGSize {
        let k = min(scale, 1920 / max(bounds.width, bounds.height, 1))
        return CGSize(width: CGFloat(Int(bounds.width * k) & ~1), height: CGFloat(Int(bounds.height * k) & ~1))
    }

    /// The screens connected now, other than main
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

    /// Screens with the same name (two identical displays): numbered left to right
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

/// Screenshots of actions on other screens: taken of that screen on its own at the screenshot moment, written as .screens/<name>.jpg in the session folder.
/// Captures run in the background (ScreenCaptureKit is async, so neither the main thread nor the laser stalls); when recording ends, unfinished ones are awaited (a few seconds at most).
/// Capture timing (measured on this Mac, main screen 1920×1240: 55–70 ms per frame, 130 ms the first time; this process's CPU about 6 ms per shot, JPEG 5 ms):
/// - Click: started at mouse-down (most apps respond on release; press to release is usually 80–150 ms); a throwaway warm-up shot after recording starts, so the first one isn't slow;
/// - Pointing: while the laser is lit on that screen, a spare shot every 0.2 s (only while lit; normally no shots and no screen stream kept open); when pointing ends, the latest one before
///   the end time is used (the same as taking the frame at the end time on the recorded screen); only if there's no spare is one taken when pointing ends.
final class ScreenShots: @unchecked Sendable {
    static let folder = ".screens"
    private let dir: URL
    private let lock = NSLock()
    private var pending = 0
    private var filters: [CGDirectDisplayID: SCContentFilter] = [:]
    private var ready: Task<Void, Never>?
    private var stopped = false
    /// Spare shots taken while the laser is lit: screen → [(recording time when started, file name)]
    private var lit: [CGDirectDisplayID: [(t: Double, name: String)]] = [:]
    /// Spare shots already done (file written), failed, or pushed out of the latest few (deleted once written)
    private var written: Set<String> = []
    private var failed: Set<String> = []
    private var discard: Set<String> = []
    /// Names a spare shot should also be saved as (noted while it's still being written, copied once written)
    private var aliases: [String: [String]] = [:]

    init(dir: URL, screens: [OtherScreen]) {
        self.dir = dir
        guard !screens.isEmpty else { return }
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent(Self.folder), withIntermediateDirectories: true)
        // Capture scope for each screen: as in the screen recording, exclude Say Here itself by app (overlay, pill); ordinary Say Here windows are still captured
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
            // Warm-up: a throwaway shot of each screen first (about 130 ms the first time, 60 ms after that), so the first click isn't slow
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

    /// Screenshot file name: the event's start time (earlier versions also recorded clicks: a click used the moment of mouse-down, see InputEvent.Kind)
    static func name(_ ev: InputEvent) -> String { name(kind: ev.kind == .click ? "press" : ev.kind.rawValue, t: ev.t) }
    static func name(kind: String, t: Double) -> String { "\(kind)-\(Int((t * 1000).rounded()))" }
    static func url(in dir: URL, _ name: String) -> URL { dir.appendingPathComponent(folder).appendingPathComponent(name + ".jpg") }

    /// Capture this screen after delay seconds, saved as name.jpg (in the background). force: capture even after recording has ended (filling in for pointing already recorded)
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
                // Not captured: for spare shots already claimed by a pointing, take a fill-in shot for that pointing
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
                // Spare shots: if recording has ended, or they've been pushed out of the latest few, delete them once done
                let drop = Self.isSpare(name) && (self.stopped || self.discard.contains(name))
                return (self.aliases.removeValue(forKey: name) ?? [], drop)
            }
            for c in copies { try? FileManager.default.copyItem(at: url, to: Self.url(in: self.dir, c)) }
            if drop { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func isSpare(_ name: String) -> Bool { name.hasPrefix("lit-") }
    /// The latest spare shot before the end time (with a 0.02 s tolerance)
    static func pickSpare(_ list: [(t: Double, name: String)], end: Double) -> String? { list.last(where: { $0.t <= end + 0.02 })?.name }
    /// Drop the oldest ones beyond maxSpares and return the dropped names
    static func evict(_ list: inout [(t: Double, name: String)]) -> [String] {
        guard list.count > maxSpares else { return [] }
        let out = list.prefix(list.count - maxSpares).map(\.name)
        list.removeFirst(list.count - maxSpares)
        return out
    }
    /// At most this many spare shots per screen (one per 0.2 s, about 2 s): replaced on a rolling basis while held or lit, so they don't pile up
    static let maxSpares = 10

    /// The laser is lit on this screen: take a spare shot (t: recording time). Beyond maxSpares, the oldest one is deleted
    func captureLit(screen: OtherScreen, t: Double) {
        let name = Self.name(kind: "lit", t: t)
        let old: [String] = lock.withLock {
            guard !stopped else { return [] }
            lit[screen.id, default: []].append((t, name))
            var out: [String] = []
            for o in Self.evict(&lit[screen.id, default: []]) {
                // Already claimed by a pointing but not finished capturing: delete after it's captured and copied over
                if written.contains(o), aliases[o] == nil { out.append(o) } else { discard.insert(o) }
            }
            return out
        }
        for o in old { try? FileManager.default.removeItem(at: Self.url(in: dir, o)) }
        capture(name, screen: screen)
    }

    /// Pointing done: save the latest spare shot before end as name (if it isn't captured yet, save it once captured; if it failed, fill in then).
    /// Returns false if there's no spare or that one already failed (the caller fills in now)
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

    /// Recording ended: no new shots; wait for unfinished ones (at most timeout seconds, checking every 0.05 s), then delete the spare shots
    /// (the ones needed were already saved under their pointing's own names; the few that finish after the wait delete themselves when written)
    func finish(timeout: Double = 3) async {
        lock.withLock { stopped = true }
        let deadline = Date().addingTimeInterval(timeout)
        while lock.withLock({ pending > 0 }), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        Self.removeSpares(in: dir)
    }

    /// Recording cancelled: no new shots, no waiting; spare shots deleted (ones still capturing delete themselves when written)
    func cancel() {
        lock.withLock { stopped = true }
        Self.removeSpares(in: dir)
    }

    /// Delete all spare shots (lit-*.jpg) in the session folder: after recording, cancelling, or finishing recovery processing
    static func removeSpares(in dir: URL) {
        let folder = dir.appendingPathComponent(Self.folder)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isSpare(f) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(f))
        }
    }
}
