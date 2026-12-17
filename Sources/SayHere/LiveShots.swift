import AppKit
import CoreImage

/// Take screenshots and recognize screen text (OCR) while recording, so after stopping there's no pulling frames from the video and OCR'ing them one by one (about 0.7 s each, the bulk of processing time).
/// - Each action grabs the current frame from the recording stream at its screenshot moment (as PostProcessor.captureTime: 0.15 s after a drag is released, when pointing stops),
///   only once per action. Scrolls and clicks are no longer recorded (see InputTracker), so they aren't captured
/// - OCR runs serially in the background; once OCR is done, the image is compressed to JPEG and kept (a raw frame is about 10 MB, and long recordings would use too much memory).
/// - After stopping, PostProcessor uses these first; anything not captured (e.g. known to be needed only after the moment had passed) is still taken from the video as before.
final class LiveShots {
    struct Shot {
        var captureT: Double
        var jpeg: Data?          // Only set once OCR is done
        var image: CGImage?      // The raw image until OCR is done
        var ocr: [PostProcessor.OCRLine]?
    }

    private let lock = NSLock()
    private var shots: [String: Shot] = [:]
    private let queue = DispatchQueue(label: "sayhere.liveshots", qos: .utility)
    private var stopped = false

    static func key(_ ev: InputEvent) -> String { "\(ev.kind.rawValue)@\(Int((ev.t * 1000).rounded()))" }

    /// Called on a timer while recording (main thread, about 20 times a second): actions whose screenshot moment has come grab the current frame.
    /// events are InputTracker's events (appended by start time), now is the recording time (seconds)
    func poll(events: [InputEvent], now: Double, frame: () -> CGImage?) {
        guard !stopped else { return }
        // Only recent events: walk back from the end, stopping at a start time more than 20 s ago (enough even for long drags)
        var i = events.count - 1
        var grabbed: CGImage?
        while i >= 0 {
            let ev = events[i]
            i -= 1
            if ev.kind == .move { if ev.t < now - 20 { break } else { continue } }
            if ev.t < now - 20 { break }
            if ev.screen != nil { continue }   // On another screen: that screen isn't in the recording, so it's captured separately (ScreenShots)
            let ct = PostProcessor.captureTime(ev)
            guard now >= ct, now - ct < 0.4 else { continue }
            let key = Self.key(ev)
            let have: Shot? = lock.withLock { shots[key] }
            if let have, abs(have.captureT - ct) < 0.05 { continue }   // Already captured at this moment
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
            // Captured again after this one (the moment changed): no need to process this one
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

    /// Stop recording: no new captures; queued OCR not yet done is skipped too (the few that end up listed get it in take)
    func stop() { lock.withLock { stopped = true } }

    /// The frame and OCR captured during recording for this action (only if the screenshot moment matches). If OCR isn't done yet, finish it here (without queueing behind others)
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
