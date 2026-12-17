import Foundation

/// A recording cancelled with × is kept for 1 minute: "Restore" on the pill and "Restore Cancelled Recording" in the menu bring it back;
/// once restored it's transcribed, cleaned up and pasted as usual.
/// After 1 minute, another cancel, or a restore, it's no longer kept (stale ones are deleted).
/// While kept, the session folder has a .cancelled marker: if the app quits or crashes meanwhile, it's deleted at next launch
/// (the main window's history never lists folders without session.md, so it doesn't appear in history during that minute)
@MainActor
enum CancelledRecording {
    struct Pending {
        let dir: URL
        let events: [InputEvent]
        let meta: SessionMeta
        let tag: Int        // ID of the notice on the pill (dismiss it when restored or stale)
        let until: Date
    }

    static let window: TimeInterval = 60
    /// How long "Recording cancelled · Restore" stays on the pill (a bit longer while the mouse is over it);
    /// after that, restore from the menu until window runs out
    static let noticeSeconds: TimeInterval = 6

    /// Show "Recording cancelled · Restore" on the pill: only a few seconds, a bit longer while the mouse is over it,
    /// void once a new recording starts (called by AppDelegate on cancel; the self-check goes through here too)
    static func showNotice(tag: Int, restore: @escaping () -> Void) {
        PillController.shared.notice(L.t("cancel.notice"), tag: tag, action: L.t("cancel.restore"), done: L.t("cancel.restoring"),
                                     icon: "arrow.uturn.backward.circle.fill", seconds: noticeSeconds, urgent: true,
                                     hold: true, dropOnRecording: true, undo: restore)
    }
    nonisolated private static let marker = ".cancelled"

    private(set) static var pending: Pending?
    private static var expiry: DispatchWorkItem?
    private static var count = 0
    /// Called when it goes stale or is replaced by a newer cancel (dismisses the notice on the pill)
    static var onDiscard: (Pending) -> Void = { _ in }

    /// Can it still be restored (not stale, folder still there)
    static var available: Bool {
        guard let p = pending else { return false }
        return p.until > Date() && FileManager.default.fileExists(atPath: Storage.videoURL(in: p.dir).path)
    }

    /// Called on cancel: keep this recording (drop the previous one if it wasn't restored)
    @discardableResult
    static func keep(dir: URL, events: [InputEvent], meta: SessionMeta) -> Pending {
        discard()
        try? Data().write(to: dir.appendingPathComponent(marker))
        count += 1
        let p = Pending(dir: dir, events: events, meta: meta, tag: 900_000 + count, until: Date().addingTimeInterval(window))
        pending = p
        let work = DispatchWorkItem { if pending?.dir == dir { discard() } }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + window, execute: work)
        return p
    }

    /// Restore: take the kept recording (the caller then handles it as usual); no longer deleted
    static func take() -> Pending? {
        guard available, let p = pending else { return nil }
        expiry?.cancel(); expiry = nil
        pending = nil
        try? FileManager.default.removeItem(at: p.dir.appendingPathComponent(marker))
        return p
    }

    /// Not wanted: delete the folder
    static func discard() {
        expiry?.cancel(); expiry = nil
        guard let p = pending else { return }
        pending = nil
        onDiscard(p)
        try? FileManager.default.removeItem(at: p.dir)
    }

    /// At launch: one kept last time that didn't get deleted (the app quit during that minute)
    nonisolated static func removeLeftovers() {
        let fm = FileManager.default
        let root = Storage.sessionsRoot
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let dir = root.appendingPathComponent(name)
            if fm.fileExists(atPath: dir.appendingPathComponent(marker).path) { try? fm.removeItem(at: dir) }
        }
    }
}
