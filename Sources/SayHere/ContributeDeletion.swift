import AppKit
import SwiftUI

/// Progress of "Delete Shared Recordings". Kept here, not on the settings page:
/// after leaving the settings page and coming back, the button is still grayed out and won't start another run
@MainActor
final class ContributeDeletion: ObservableObject {
    static let shared = ContributeDeletion()
    @Published private(set) var running = false
    /// The result of deleting this time (while the app has been open); nil: nothing deleted
    @Published private(set) var status: String?
    /// Which account clicked delete: after switching accounts, someone else's progress and result aren't shown
    private var statusAccount = ""

    /// The small print under that row: deleting (recordings deleted so far) / the result / unfinished from before / the usual explanation
    /// Normally there's none, just the title and the button (the confirmation dialog says it deletes what was shared from every Mac);
    /// small print only when signed out, deleting, showing a result, or unfinished from before
    var detail: String? {
        if let status, statusAccount == Contribute.account { return status }
        if !Contribute.signedIn { return L.t("main.general.contributeDeleteSignIn") }
        return Contribute.deleting.isEmpty ? nil : L.t("main.general.contributeDeleteLater")
    }

    func start() {
        guard !running else { return }
        running = true
        statusAccount = Contribute.account
        status = L.t("main.general.contributeDeleting", Fmt.number(0))
        Task {
            let text: String
            do {
                let r = try await Contribute.deleteShared { @Sendable n in
                    Task { @MainActor in
                        let me = ContributeDeletion.shared
                        if me.running { me.status = L.t("main.general.contributeDeleting", Fmt.number(n)) }
                    }
                }
                switch r {
                case .done(_, true): text = L.t("main.general.contributeDeleted")
                // The backend didn't recognize the token: only this Mac's IDs were deleted,
                // so don't say "everything was deleted". Ask /me again: if the token really expired, sign out,
                // and the user clicks again after signing back in (otherwise it still shows signed in, and clicking again sends the same expired token)
                case .done(_, false):
                    text = L.t("main.general.contributeDeletedThisMac")
                    Task { _ = await Account.shared.fetchMe() }
                case .unfinished: text = L.t("main.general.contributeDeleteLater")
                }
            } catch Contribute.DeleteError.signedOut {
                text = L.t("main.general.contributeDeleteSignIn")
            } catch is URLError {
                text = L.t("main.general.contributeDeleteFailed")   // Offline, can't connect: check the network
            } catch {
                text = L.t("main.general.contributeDeleteError")    // Backend error, feature not enabled (404): try again later
            }
            status = text
            running = false
        }
    }
}
