import AppKit
import CoreImage

/// 录制时就截图、识别屏幕文字（OCR）：停止后不用再从录屏里一张张取图、一张张 OCR（每张约 0.7 秒，是处理时间的大头）。
/// - 每个操作在该截图的那一刻（和 PostProcessor.captureTime 一样：点击按下时、拖拽松手后 0.15 秒、指向停手时）从录屏流里取当前画面，
///   每个操作只截一次。滚动不再录（见 InputTracker），也就不截
/// - OCR 在后台串行做；图片做完 OCR 就压成 JPEG 存着（一张原图约 10MB，长录制会占太多内存）。
/// - 停止后 PostProcessor 先用这里的；没截到的（比如时刻已经过去才知道要截）照旧从录屏里取。
final class LiveShots {
    struct Shot {
        var captureT: Double
        var jpeg: Data?          // OCR 做完后才有
        var image: CGImage?      // OCR 做完前的原图
        var ocr: [PostProcessor.OCRLine]?
    }

    private let lock = NSLock()
    private var shots: [String: Shot] = [:]
    private var presses: [Int: Shot] = [:]           // 按下鼠标那一刻的画面（点击要按下时的样子，点击事件松手时才记下）
    private let queue = DispatchQueue(label: "sayhere.liveshots", qos: .utility)
    private var stopped = false

    static func key(_ ev: InputEvent) -> String { "\(ev.kind.rawValue)@\(Int((ev.t * 1000).rounded()))" }

    /// 按下鼠标：先存下这一刻的画面，之后成了点击就用它
    func press(at t: Double, frame: CGImage?) {
        guard let frame else { return }
        lock.withLock {
            presses[Int((t * 1000).rounded())] = Shot(captureT: t, image: frame)
            // 只留最近几次（多数会变成拖拽、或者早就用掉了）
            if presses.count > 8, let oldest = presses.keys.min() { presses[oldest] = nil }
        }
    }

    /// 录制中定时调用（主线程，约 20 次/秒）：到了截图时刻的操作取一张当前画面。
    /// events 是 InputTracker 的事件（按开始时间追加），now 是录制时间（秒）
    func poll(events: [InputEvent], now: Double, frame: () -> CGImage?) {
        guard !stopped else { return }
        // 只看最近的事件：从后往前，开始时间早于 20 秒前就停（长拖拽也够了）
        var i = events.count - 1
        var grabbed: CGImage?
        while i >= 0 {
            let ev = events[i]
            i -= 1
            if ev.kind == .move { if ev.t < now - 20 { break } else { continue } }
            if ev.t < now - 20 { break }
            if ev.screen != nil { continue }   // 别的屏幕上的：录屏里没有那块屏幕，单独截（ScreenShots）
            let ct = PostProcessor.captureTime(ev)
            guard now >= ct, now - ct < 0.4 else { continue }
            let key = Self.key(ev)
            let have: Shot? = lock.withLock { shots[key] }
            if let have, abs(have.captureT - ct) < 0.05 { continue }   // 已经截过这一刻
            // 左键点击：用按下那一刻的画面
            if ev.kind == .click, let p = lock.withLock({ presses.removeValue(forKey: Int((ev.t * 1000).rounded())) }) {
                add(key, Shot(captureT: ct, image: p.image))
                continue
            }
            if grabbed == nil { grabbed = frame() }
            guard let img = grabbed else { return }
            add(key, Shot(captureT: ct, image: img))
        }
    }

    private func add(_ key: String, _ shot: Shot) {
        lock.withLock { shots[key] = shot }
        guard let img = shot.image else { return }
        queue.async { [weak self] in
            guard let self else { return }
            // 截完之后又重截了（时刻变了）：这张不用再做
            guard self.lock.withLock({ self.shots[key]?.captureT == shot.captureT && !self.stopped }) else { return }
            let ocr = PostProcessor.recognizeText(img)
            let jpeg = PostProcessor.jpegData(img)
            self.lock.withLock {
                guard self.shots[key]?.captureT == shot.captureT else { return }
                self.shots[key]?.ocr = ocr
                self.shots[key]?.jpeg = jpeg
                if jpeg != nil { self.shots[key]?.image = nil }
            }
        }
    }

    /// 停止录制：不再截新的；排着队还没做的 OCR 也不做了（最后要列出的那几张在 take 里补做）
    func stop() { lock.withLock { stopped = true; presses = [:] } }

    /// 这个操作录制时截到的画面和 OCR（截图时刻对得上才算）。OCR 还没做完的话，在这里接着做完（不排队等别的）
    func take(_ ev: InputEvent) -> (CGImage, [PostProcessor.OCRLine])? {
        let key = Self.key(ev), ct = PostProcessor.captureTime(ev)
        guard let s: Shot = lock.withLock({ shots[key] }), abs(s.captureT - ct) < 0.05 else { return nil }
        if let ocr = s.ocr, let jpeg = s.jpeg, let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return (img, ocr)
        }
        if let img = s.image {
            let ocr = s.ocr ?? PostProcessor.recognizeText(img)
            lock.withLock { shots[key]?.ocr = ocr }
            return (img, ocr)
        }
        return nil
    }
}
