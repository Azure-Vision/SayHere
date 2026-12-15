import AVKit
import SwiftUI

/// 录屏就在记录详情里放。
/// - 系统的播放条（AVPlayerView 的 inline 样式）：拖进度、音量、倍速、全屏；出现时就拿到键盘焦点，空格暂停 / 继续；
///   鼠标在视频上滚轮照样滚动详情
/// - 圆角、细边框，和详情里的截图一样；大小按视频实际的宽高比算（最高 360pt），竖屏录的窄一些、居中
/// - 收起、关掉详情就停；开始录音时也暂停（外放的声音会被麦克风录进去）
/// - 打不开（文件坏了、被删了）就说一句；要拿文件还是用详情底部的“在 Finder 中显示”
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
                // 按视频的宽高比定大小，不留黑边：横屏的占满可用宽度（太高就按最高 360 缩），竖屏的窄一些、居中。
                // 读到实际比例之前先不显示（免得按猜的比例画一下再跳）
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
    /// 圆角、细边框，和详情里的截图一样
    func card() -> some View {
        clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

/// 一段录屏的播放器（跟着详情里的播放区一起建、一起没）。所有开着的放在一张弱引用表里，开始录音时一起暂停
@MainActor
final class RecordingPlayback: ObservableObject {
    let player: AVPlayer
    @Published private(set) var aspect: CGFloat = 16 / 10   // 宽 / 高，读到视频轨之前先按常见的屏幕比例
    @Published private(set) var failed = false
    @Published private(set) var sized = false   // 读到视频的实际宽高比了（读不到也算，按默认比例）
    private var status: NSKeyValueObservation?

    private static let open = NSHashTable<AVPlayer>.weakObjects()

    /// 开始录音时叫（AppDelegate）：所有正在放的录屏都暂停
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
            // 竖着录的、外接竖屏：按视频轨实际的方向算宽高比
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

/// 系统的播放视图。关掉时停下（免得详情关了声音还在放）
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = ScrollThroughPlayerView()
        v.player = player
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.speeds = AVPlaybackSpeed.systemDefaultSpeeds   // 倍速：录得长的可以快放
        v.allowsPictureInPicturePlayback = false   // 画中画会比详情活得久，关掉详情时不好收
        v.videoGravity = .resizeAspect
        v.allowsVideoFrameAnalysis = false   // 暂停时不在画面上找文字（省电，也不挡点击和滚轮）
        v.updatesNowPlayingInfoCenter = false   // 不当系统的“正在播放”：键盘上的播放键、耳机不会把它放起来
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

/// 系统播放视图里面的几层会把滚轮吃掉：鼠标停在视频上时详情滚不动（播放器占了上面一大块）。
/// 滚轮事件找落点时把自己当落点，再整个交给外面的滚动区；点击、拖进度条、悬停这些照旧交给播放器
private final class ScrollThroughPlayerView: AVPlayerView {
    private var focused = false

    /// 第一次出现时拿到键盘焦点：空格就是暂停 / 继续，左右方向键快退快进。
    /// 只拿一次：进出全屏时也会换窗口，那时再抢焦点会把详情里选中的文字弄掉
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
