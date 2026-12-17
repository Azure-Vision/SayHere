import Foundation

/// Features not launched yet: the code is all here, but until the backend and the site are ready they don't appear in the UI or run in the background.
/// To try one locally first: defaults write here.say.mac featureAccount -bool true (same for featureContribute), then reopen the app.
enum Features {
    /// Sign-in, trial, payment, recording limit, usage reporting (see Account). On by default since 0.5.0;
    /// to turn it off locally for now: defaults write here.say.mac featureAccount -bool false.
    /// When the server hasn't turned on billing (/me has no plan) everything works as before; when the sign-in service is unreachable,
    /// transcribe on this Mac for now (see Account.signInServiceDown)
    static var account: Bool { UserDefaults.standard.object(forKey: "featureAccount") as? Bool ?? true }

    /// "Help improve Say Here" (see Contribute): the switch under the sign-in step of onboarding, the switch and delete button in Settings,
    /// uploading after recording. On by default since 0.7.0:
    /// /api/contrib/* and the rewritten privacy page went live 2026-11-30. Whether it defaults on or off per region is decided by contrib_default from
    /// the backend's /api/auth/me
    /// (plus the system region: US, Japan, Hong Kong, New Zealand, see Contribute.defaultOnRegions);
    /// the free plan doesn't upload. To turn it off locally for now: defaults write here.say.mac featureContribute -bool false
    static var contribute: Bool { UserDefaults.standard.object(forKey: "featureContribute") as? Bool ?? true }

    /// Plan simulation (see PlanSimulator.swift): pretend locally that /me returned some plan, to see how the app looks in each case.
    /// While simulating, Account.reportUsage doesn't report usage to the backend, so **ordinary accounts must never get it**: only
    /// - admin accounts verified by the server (Account.isAdmin, is_admin from /me; recognized on any machine and any version), or
    /// - the test build (Say Here Test, bundle id ending in .test; testable without an admin account too)
    /// have it. The release build used to also honor the featurePlanSimulator UserDefaults key (anyone could turn it on with `defaults write`);
    /// that's gone entirely.
    static var planSimulator: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".test") == true || adminUnlocked
    }
    /// Written by Account when it updates isAdmin on the main thread (see Account.isAdmin's didSet), read by the nonisolated planSimulator.
    /// Account is @MainActor and Features isn't; this mirror sidesteps isolation (same approach as TestBuild.yieldKeys). Defaults to false at launch, fail-closed
    nonisolated(unsafe) static var adminUnlocked = false
}
