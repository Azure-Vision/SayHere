import Foundation

/// 还没正式上线的功能：代码都在，后台和网站准备好之前先不出现在界面里、也不在后台运行。
/// 本机想先试：defaults write here.say.mac featureAccount -bool true（featureContribute 同理），重开 App。
enum Features {
    /// 登录、试用、付费、录音上限、用量上报（见 Account）。0.5.0 起默认开着；
    /// 本机临时关掉：defaults write here.say.mac featureAccount -bool false。
    /// 服务端没开收费时（/me 没有 plan）一切照旧；登录服务连不上时先用本机转写（见 Account.signInServiceDown）
    static var account: Bool { UserDefaults.standard.object(forKey: "featureAccount") as? Bool ?? true }

    /// “帮助改进 Say Here”（见 Contribute）：引导登录那一步底下的一行开关、设置里的开关和删除按钮、录完上传。0.7.0 起默认开着：
    /// /api/contrib/* 和改写后的隐私页 2026-11-30 已上线。各地默认开还是关由后台 /api/auth/me 返回的 contrib_default 决定
    /// （加上系统地区：美国、日本、香港、新西兰，见 Contribute.defaultOnRegions），
    /// 免费版不上传。本机临时关掉：defaults write here.say.mac featureContribute -bool false
    static var contribute: Bool { UserDefaults.standard.object(forKey: "featureContribute") as? Bool ?? true }

    /// 套餐模拟（见 PlanSimulator.swift）：在本机假装 /me 返回了某种套餐，看 App 在各种情况下的样子。
    /// 模拟中 Account.reportUsage 不向后台上报用量，所以**普通账户绝不能打开**：只有
    /// - 服务端认证的管理员账户（Account.isAdmin，/me 的 is_admin；换哪台机器、哪个版本都认），或
    /// - 测试版（bundle id 以 .test 结尾的 Say Here Test，没有管理员账户时也能测）
    /// 才有。以前正式版还认 featurePlanSimulator 这个 UserDefaults 键（谁都能 `defaults write` 打开），已彻底去掉。
    static var planSimulator: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".test") == true || adminUnlocked
    }
    /// Account 在主线程更新 isAdmin 时写进来（见 Account.isAdmin 的 didSet），给非隔离的 planSimulator 读。
    /// Account 是 @MainActor、Features 不是，用这个镜像避开隔离（同 TestBuild.yieldKeys 的做法）。启动默认 false，fail-closed
    nonisolated(unsafe) static var adminUnlocked = false
}
