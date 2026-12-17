import AppKit

/// Start / end recording cues (Resources/Sounds, synthesized ourselves, see scripts/make_sounds.py): a very short, soft, low "click",
/// not annoying even dozens of times a day. The start cue plays when recording really starts (once you hear it you can talk);
/// the end cue plays the moment stop is pressed.
/// It used to play the system Glass only after recording (once the result was ready): long and bright, noisy with heavy use,
/// and silent at the start. Can be turned off in Settings → Shortcuts & Recording (Prefs.finishSound)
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

    /// Cue when nearing the per-recording limit: the softest system sound (Tink), with the volume lowered further;
    /// different from the start and end cues so it isn't mistaken for recording restarting
    static func warn() {
        guard Prefs.finishSound, let s = NSSound(named: "Tink") else { return }
        s.volume = 0.3
        s.play()
    }
}
