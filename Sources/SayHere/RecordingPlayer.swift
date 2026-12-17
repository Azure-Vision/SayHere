import AVKit
import SwiftUI

/// The screen recording plays right in the recording details.
/// - The system playback bar (AVPlayerView's inline style): scrubbing, volume, speed, full screen; it takes keyboard focus when it appears,
///   Space pauses / resumes; the scroll wheel over the video still scrolls the details
/// - Rounded corners and a thin border, same as the screenshots in the details; size follows the video's actual aspect ratio
///   (at most 360pt tall), portrait recordings narrower and centered
/// - Stops when collapsed or the details close; also pauses when recording starts (sound from the speakers would be picked up by the mic)
/// - If it can't be opened (file corrupt or deleted) it says so; to get the file, still use "Show in Finder" at the bottom of the details
struct RecordingPlayer: View {
    @StateObject private var playback: RecordingPlayback
    static let maxHeight: CGFloat = 360

    init(url: URL, autoplay: Bool = true) {
        _playback = StateObject(wrappedValue: RecordingPlayback(url: url, autoplay: autoplay))
    }

    var body: some View {
        Group {
            if playback.failed {
                Text(L.t("main.video.failed")).font(.system(size: 13)).foregroundStyle(MP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                    .frame(maxWidth: .infinity).frame(height: 64)
                    .background(MP.soft)
                    .card()
            } else {
                // Size by the video's aspect ratio, no black bars: landscape fills the available width (scaled down to the 360 max if too tall),
                // portrait narrower and centered.
                // Don't show it until the actual ratio is known (so it doesn't draw at a guessed ratio and then jump)
                ZStack {
                    Color.black
                    PlayerView(player: playback.player)
                }
                .aspectRatio(playback.aspect, contentMode: .fit)
                .card()
                .frame(maxWidth: Self.maxHeight * playback.aspect)
                .opacity(playback.sized ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: playback.sized)
            }
        }
        .frame(maxWidth: .infinity)
        .onDisappear { playback.player.pause() }
    }
}

private extension View {
    /// Rounded corners and a thin border, same as the screenshots in the details
    func card() -> some View {
        clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

/// Player for one screen recording (created and dropped with the playback area in the details). All open ones are kept in a weak table and paused
/// together when recording starts
@MainActor
final class RecordingPlayback: ObservableObject {
    let player: AVPlayer
    @Published private(set) var aspect: CGFloat = 16 / 10   // width / height; a common screen ratio until the video track is read
    @Published private(set) var failed = false
    @Published private(set) var sized = false   // the video's actual aspect ratio has been read (unreadable counts too, using the default ratio)
    private var status: NSKeyValueObservation?

    private static let open = NSHashTable<AVPlayer>.weakObjects()

    /// Called when recording starts (AppDelegate): pauses every screen recording that's playing
    static func pauseAll() {
        for p in open.allObjects where p.rate != 0 { p.pause() }
    }

    init(url: URL, autoplay: Bool) {
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        Self.open.add(player)
        guard FileManager.default.fileExists(atPath: url.path) else { failed = true; return }
        status = item.observe(\.status) { [weak self] item, _ in
            let bad = item.status == .failed
            DispatchQueue.main.async { MainActor.assumeIsolated { if bad { self?.failed = true } } }
        }
        Task { [weak self] in
            // Recorded in portrait, external portrait display: compute the aspect ratio from the video track's actual orientation
            if let track = try? await item.asset.loadTracks(withMediaType: .video).first,
               let loaded = try? await track.load(.naturalSize, .preferredTransform) {
                let r = CGRect(origin: .zero, size: loaded.0).applying(loaded.1)
                if r.width > 0, r.height > 0 { self?.aspect = abs(r.width / r.height) }
            }
            self?.sized = true
        }
        if autoplay { player.play() }
    }
}

/// The system playback view. Stops when torn down (so the sound doesn't keep playing after the details close)
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = ScrollThroughPlayerView()
        v.player = player
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.speeds = AVPlaybackSpeed.systemDefaultSpeeds   // playback speed: long recordings can be sped up
        v.allowsPictureInPicturePlayback = false   // picture in picture would outlive the details and be hard to clean up when they close
        v.videoGravity = .resizeAspect
        v.allowsVideoFrameAnalysis = false   // don't look for text in the frame while paused (saves power, and doesn't block clicks and scrolling)
        v.updatesNowPlayingInfoCenter = false   // not the system's "Now Playing": the keyboard's play key and headphones won't start it
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}

/// Some layers inside the system playback view eat scroll wheel events: with the mouse over the video,
/// the details won't scroll (the player takes up a big area at the top).
/// When hit-testing a scroll event, claim it ourselves and hand the whole event to the enclosing scroll view;
/// clicks, scrubbing and hover still go to the player
private final class ScrollThroughPlayerView: AVPlayerView {
    private var focused = false

    /// Take keyboard focus the first time it appears: Space pauses / resumes, left and right arrows skip back and forward.
    /// Only once: entering and leaving full screen also changes windows, and grabbing focus then would clear text selected in the details
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !focused, let w = window else { return }
        focused = true
        DispatchQueue.main.async { [weak self] in if let self, self.window === w { w.makeFirstResponder(self) } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, NSApp.currentEvent?.type == .scrollWheel, enclosingScrollView != nil { return self }
        return hit
    }

    override func scrollWheel(with event: NSEvent) {
        if let outer = enclosingScrollView { outer.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}
