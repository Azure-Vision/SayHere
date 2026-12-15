import AppKit
import SwiftUI

/// “删除已分享的录制”的进度。放在这里、不放在设置页上：离开设置页再回来，按钮照样是灰的，不会再开一轮
@MainActor
final class ContributeDeletion: ObservableObject {
    static let shared = ContributeDeletion()
    @Published private(set) var running = false
    /// 这次（App 开着的这段时间里）删的结果；nil：没删过
    @Published private(set) var status: String?
    /// 是哪个账号点的删除：换了账号，看不到别人的进度和结果
    private var statusAccount = ""

    /// 那一行下面的小字：正在删（删了多少段）/ 删的结果 / 以前没删完 / 平时的说明
    /// 平时没有小字（只有标题和按钮：确认框里写着会删掉所有 Mac 上分享的）；没登录、正在删、删的结果、以前没删完时才有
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
                // 令牌后台没认出来：只删了这台 Mac 的编号，不能说“全删了”。再问一下 /me：令牌真的失效了就退出登录，
                // 用户重新登录后再点（不然还显示着已登录，再点一次还是同一个失效的令牌）
                case .done(_, false):
                    text = L.t("main.general.contributeDeletedThisMac")
                    Task { _ = await Account.shared.fetchMe() }
                case .unfinished: text = L.t("main.general.contributeDeleteLater")
                }
            } catch Contribute.DeleteError.signedOut {
                text = L.t("main.general.contributeDeleteSignIn")
            } catch is URLError {
                text = L.t("main.general.contributeDeleteFailed")   // 断网、连不上：检查网络
            } catch {
                text = L.t("main.general.contributeDeleteError")    // 后台出错、功能没开（404）：过一会儿再试
            }
            status = text
            running = false
        }
    }
}
