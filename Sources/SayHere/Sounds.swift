import AppKit

/// 开始 / 结束录制的提示音（Resources/Sounds，自己合成的，见 scripts/make_sounds.py）：很短、很轻、偏低的一声“哒”，
/// 一天响几十次也不烦。开始那声在录制真正开始时响（听到就可以说了），结束那声在按下停止的那一刻响。
/// 以前是录完（结果好了）才响系统的 Glass：又长又亮，用多了吵，而且开始时没有声音。设置 → 快捷键与录制 里可以关（Prefs.finishSound）
@MainActor
enum Sounds {
    enum Kind: String { case start = "record-start", stop = "record-stop" }

    private static var cache: [Kind: NSSound] = [:]

    static func play(_ kind: Kind) {
        guard Prefs.finishSound else { return }
        let s = cache[kind] ?? Bundle.main.url(forResource: kind.rawValue, withExtension: "wav").flatMap { NSSound(contentsOf: $0, byReference: true) }
        guard let s else { return }
        cache[kind] = s
        s.volume = 0.6
        s.stop()
        s.play()
    }

    /// 快到单次录音上限时的提示：系统里最轻的一声（Tink），音量再压低；和开始、结束那两声不一样，免得以为重新开始录了
    static func warn() {
        guard Prefs.finishSound, let s = NSSound(named: "Tink") else { return }
        s.volume = 0.3
        s.play()
    }
}
