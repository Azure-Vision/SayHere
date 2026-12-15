import AppKit

/// 单次录音时长上限：
/// - 免费版单次最长 3 分钟；Pro 和试用最长 60 分钟（不做中途续接）。
///   两个数都由后台在 plan 里下发（free_recording_seconds / pro_recording_seconds）；
/// - 只跟着套餐走：以前设置里有“最长录制时间”的档位（10 / 30 / 60 分钟，存在 maxRecordingMinutes）
///   去掉了，存着的值也不再读；
///   没有套餐（登录功能关着、没登录、后台没开收费）时按 60 分钟，也一样预警、到点后提示；不管套餐怎么说最长 4 小时；
/// - 云端转写再看这次连接能录多久（转写令牌带的 max_seconds，没有时按 60 分钟）；
///   都在开始录的时候定下，录到一半（试用到期、断网）不改；
/// - 预警只一次：免费版剩 30 秒、Pro 剩 1 分钟时，胶囊上的计时改成倒计时，响一声很轻的提示音（遵守声音设置），不提升级；
/// - 到点：等下一个停顿再停（最多再等 3 秒，免得把半句话截掉），走和点 ■ 完全一样的路径：转写、粘贴、存进历史；
///   粘贴完右上角一张小卡片：“已录满 3 分钟，说的内容都已转写。再按 fn 接着说。”，带“粘贴上一次的结果”
///   （不是用户自己停的，焦点可能已经换了）；免费版每天最多一次带“升级 Pro，单次最长 1 小时”，其余时候只说事实
enum RecordingLimit {
    static let defaultFreeSeconds = 3 * 60
    static let defaultProSeconds = 60 * 60
    /// 云端转写：后台没说这次连接能录多久时（备用服务商、收费关着）按 60 分钟
    static let cloudMaxSeconds = 60 * 60
    /// 没有套餐时（登录功能关着、没登录、后台没开收费）单次最长 60 分钟：忘了停也不会一直录下去
    static let noPlanSeconds = 60 * 60
    /// 不管套餐怎么说，单次最长 4 小时（后台配错了也不会一直录；和后台用量接口的上限一样）
    static let hardMaxSeconds = 4 * 3600

    /// 这次录音最长几秒：套餐的单次上限（没有套餐时 60 分钟，最长 4 小时）；
    /// 云端转写再和这次连接能录多久取小的（转写令牌带的 max_seconds，没有时 60 分钟）
    static func cap(planLimit: Int?, cloud: Bool, cloudMax: Int?) -> Int {
        let base = min(planLimit ?? noPlanSeconds, hardMaxSeconds)
        return cloud ? min(base, cloudMax ?? cloudMaxSeconds) : base
    }
    /// 到点后最多再等几秒收尾；音量低于多少算停顿（ScreenRecorder.level 的 0…1，说话时一般 0.6 以上）
    static let graceSeconds = 3.0
    static let pauseLevel = 0.3

    /// 对外说 Pro 单次能录多久（对比页、升级提示）：后台给的 Pro 上限
    static func proSeconds(_ plan: Account.Plan) -> Int { plan.proLimitSeconds }

    /// 提前多久预警：免费版 30 秒，Pro 1 分钟；上限很短时（套餐模拟的 20 秒）按三分之一
    static func warnLead(cap: Int, free: Bool) -> Int { min(free ? 30 : 60, max(5, cap / 3)) }

    /// 套餐模拟（测试版）里把免费版的上限临时改短：0 或没设 = 用后台的
    static var simFreeOverride: Int? {
        get { (UserDefaults.standard.object(forKey: "simFreeRecordingSeconds") as? Int).flatMap { $0 > 0 ? $0 : nil } }
        set { UserDefaults.standard.set(newValue ?? 0, forKey: "simFreeRecordingSeconds") }
    }

    /// “3 分钟” / “20 秒” / “3 小时”
    static func text(_ seconds: Int) -> String {
        if seconds < 60 { return L.t("limit.seconds", seconds) }
        if seconds % 3600 == 0, seconds >= 3600 { return seconds == 3600 ? L.t("limit.hourOne") : L.t("limit.hours", seconds / 3600) }
        return L.t("limit.minutes", seconds / 60)
    }

    /// “粘贴上一次的结果”（AppDelegate 设）
    @MainActor static var pasteLast: (() -> Void)?

    /// 升级按钮每天最多出现一次：今天还没出现过就记下、返回 true
    static func takeUpsell(now: Date = Date()) -> Bool {
        let today = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        if UserDefaults.standard.double(forKey: "limitUpsellDay") == today { return false }
        UserDefaults.standard.set(today, forKey: "limitUpsellDay")
        return true
    }

    /// 这段录到了上限、已经转写粘贴完：右上角小卡片（12 秒后自己收起）。降级提示正开着时不打扰
    @MainActor static func noteHit(seconds: Int, free: Bool) {
        guard Account.shared.showWindows, !DowngradeNotice.shared.isShowing else { return }
        let p = Account.shared.plan
        let upsell = free && takeUpsell()
        DowngradeNotice.shared.show(.recordingLimit(limit: seconds, pro: p.map(proSeconds) ?? defaultProSeconds, upsell: upsell),
                                    plan: p, autoHide: 12)
    }
}
