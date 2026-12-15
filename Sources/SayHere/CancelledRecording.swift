import Foundation

/// 按 × 取消的录制先留 1 分钟：胶囊上的“恢复”和菜单里的“恢复刚才取消的录制”能把它找回来，恢复后照常转写、整理、粘贴。
/// 过了 1 分钟、又取消了一次、或者恢复了，就不再留（过时的直接删掉）。
/// 留着的时候会话文件夹里有个 .cancelled 标记：App 中途退出、崩溃的话，下次启动时删掉
/// （主窗口的历史本来就不列没有 session.md 的文件夹，留着的这 1 分钟里它不会出现在历史里）
@MainActor
enum CancelledRecording {
    struct Pending {
        let dir: URL
        let events: [InputEvent]
        let meta: SessionMeta
        let tag: Int        // 胶囊上那条提示的编号（恢复了、过时了要收起它）
        let until: Date
    }

    static let window: TimeInterval = 60
    /// 胶囊上“已取消录制 · 恢复”显示多久（鼠标停在上面时再多留一会儿）；之后在菜单里恢复，直到 window 过完
    static let noticeSeconds: TimeInterval = 6

    /// 胶囊上显示“已取消录制 · 恢复”：只留几秒、鼠标停在上面时多留一会儿、开始新的一段就作废（AppDelegate 取消时调，自检也走这里）
    static func showNotice(tag: Int, restore: @escaping () -> Void) {
        PillController.shared.notice(L.t("cancel.notice"), tag: tag, action: L.t("cancel.restore"), done: L.t("cancel.restoring"),
                                     icon: "arrow.uturn.backward.circle.fill", seconds: noticeSeconds, urgent: true,
                                     hold: true, dropOnRecording: true, undo: restore)
    }
    nonisolated private static let marker = ".cancelled"

    private(set) static var pending: Pending?
    private static var expiry: DispatchWorkItem?
    private static var count = 0
    /// 过时、被新的取消顶掉时调用（收起胶囊上的提示）
    static var onDiscard: (Pending) -> Void = { _ in }

    /// 现在还能恢复吗（没过时、文件夹还在）
    static var available: Bool {
        guard let p = pending else { return false }
        return p.until > Date() && FileManager.default.fileExists(atPath: Storage.videoURL(in: p.dir).path)
    }

    /// 取消时调用：留下这次录制（上一次没恢复的就不要了）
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

    /// 恢复：拿走留着的录制（之后由调用的一方照常处理），不再删
    static func take() -> Pending? {
        guard available, let p = pending else { return nil }
        expiry?.cancel(); expiry = nil
        pending = nil
        try? FileManager.default.removeItem(at: p.dir.appendingPathComponent(marker))
        return p
    }

    /// 不要了：删掉文件夹
    static func discard() {
        expiry?.cancel(); expiry = nil
        guard let p = pending else { return }
        pending = nil
        onDiscard(p)
        try? FileManager.default.removeItem(at: p.dir)
    }

    /// 启动时：上次留着、没来得及删的（App 在那 1 分钟里退出了）
    nonisolated static func removeLeftovers() {
        let fm = FileManager.default
        let root = Storage.sessionsRoot
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let dir = root.appendingPathComponent(name)
            if fm.fileExists(atPath: dir.appendingPathComponent(marker).path) { try? fm.removeItem(at: dir) }
        }
    }
}
