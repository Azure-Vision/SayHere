import AppKit

/// Per-recording time limit:
/// - Free: at most 3 minutes per recording; Pro and trial at most 60 minutes
///   (no mid-recording continuation).
///   Both numbers come from the backend in plan (free_recording_seconds / pro_recording_seconds);
/// - Only follows the plan: Settings used to have "Maximum recording time" options (10 / 30 / 60 minutes, stored in maxRecordingMinutes);
///   they were removed
///   and the stored value is no longer read; with no plan (sign-in feature off, not signed in, backend billing off) 60 minutes,
///   with the same warning and notice at the limit; at most 4 hours whatever the plan says;
/// - Cloud transcription also checks how long this connection may record (max_seconds in the transcription token, 60 minutes if absent);
///   all decided when recording starts, not changed midway (trial expiring, going offline);
/// - Warn only once: with 30 seconds left on Free, 1 minute on Pro, the timer on the pill turns into a countdown with one very soft cue
///   (respecting the sound setting), no upgrade pitch;
/// - At the limit: stop at the next pause (wait at most 3 more seconds so a sentence isn't cut in half), the exact same path as clicking ■:
///   transcribe, paste, save to history; after pasting, a small card at the top right: "Recording limit reached (3 minutes).
///   Everything you said is transcribed. Press fn to keep going.", with "Paste Last Result" (the user didn't stop it themselves,
///   focus may have moved); on Free, at most once a day it carries "Go Pro for up to 1 hour", otherwise it only states the fact
enum RecordingLimit {
    static let defaultFreeSeconds = 3 * 60
    static let defaultProSeconds = 60 * 60
    /// Cloud transcription: 60 minutes when the backend doesn't say how long this connection may record (fallback provider, billing off)
    static let cloudMaxSeconds = 60 * 60
    /// With no plan (sign-in feature off, not signed in, backend billing off), 60 minutes per recording at most: forgetting to stop won't record forever
    static let noPlanSeconds = 60 * 60
    /// Whatever the plan says, at most 4 hours per recording (even a misconfigured backend won't record forever; same as the backend usage endpoint's cap)
    static let hardMaxSeconds = 4 * 3600

    /// Maximum seconds for this recording: the plan's per-recording limit (60 minutes with no plan, at most 4 hours);
    /// cloud transcription then takes the smaller of that and how long this connection may record (max_seconds in the transcription token, 60 minutes if absent)
    static func cap(planLimit: Int?, cloud: Bool, cloudMax: Int?) -> Int {
        let base = min(planLimit ?? noPlanSeconds, hardMaxSeconds)
        return cloud ? min(base, cloudMax ?? cloudMaxSeconds) : base
    }
    /// Max seconds to wait to wrap up after the limit; volume below which counts as a pause (ScreenRecorder.level's 0…1, usually above 0.6 while speaking)
    static let graceSeconds = 3.0
    static let pauseLevel = 0.3

    /// How long Pro allows per recording, as shown to users (comparison page, upgrade prompts): the Pro limit from the backend
    static func proSeconds(_ plan: Account.Plan) -> Int { plan.proLimitSeconds }

    /// How early to warn: 30 seconds on Free, 1 minute on Pro; a third of it when the limit is very short (20 seconds in plan simulation)
    static func warnLead(cap: Int, free: Bool) -> Int { min(free ? 30 : 60, max(5, cap / 3)) }

    /// Temporarily shorten the Free limit in plan simulation (test build): 0 or unset = use the backend's
    static var simFreeOverride: Int? {
        get { (UserDefaults.standard.object(forKey: "simFreeRecordingSeconds") as? Int).flatMap { $0 > 0 ? $0 : nil } }
        set { UserDefaults.standard.set(newValue ?? 0, forKey: "simFreeRecordingSeconds") }
    }

    /// "3 minutes" / "20 seconds" / "3 hours"
    static func text(_ seconds: Int) -> String {
        if seconds < 60 { return L.t("limit.seconds", seconds) }
        if seconds % 3600 == 0, seconds >= 3600 { return seconds == 3600 ? L.t("limit.hourOne") : L.t("limit.hours", seconds / 3600) }
        return L.t("limit.minutes", seconds / 60)
    }

    /// "Paste Last Result" (set by AppDelegate)
    @MainActor static var pasteLast: (() -> Void)?

    /// The upgrade button appears at most once a day: if it hasn't appeared today, record it and return true
    static func takeUpsell(now: Date = Date()) -> Bool {
        let today = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        if UserDefaults.standard.double(forKey: "limitUpsellDay") == today { return false }
        UserDefaults.standard.set(today, forKey: "limitUpsellDay")
        return true
    }

    /// This recording hit the limit and has been transcribed and pasted: small card at the top right
    /// (dismisses itself after 12 seconds). Doesn't interrupt while the downgrade notice is open
    @MainActor static func noteHit(seconds: Int, free: Bool) {
        guard Account.shared.showWindows, !DowngradeNotice.shared.isShowing else { return }
        let p = Account.shared.plan
        let upsell = free && takeUpsell()
        DowngradeNotice.shared.show(.recordingLimit(limit: seconds, pro: p.map(proSeconds) ?? defaultProSeconds, upsell: upsell),
                                    plan: p, autoHide: 12)
    }
}
