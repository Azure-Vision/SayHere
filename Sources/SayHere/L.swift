import Foundation

/// 多语言（i18n）：界面文字，以及写进结果里的文字（操作描述、图号、提示）。
/// - 语言包：App 里的 `Resources/i18n/<语言代码>.json`（键 → 文字）。英文 `en.json` 是基准，其他语言缺的键用英文。
/// - 语言：右键菜单 → 语言 → 界面语言里选，默认跟随系统（系统语言没有语言包时用英文）。切换后立即生效。
/// - 文字里的 `%@`、`%d` 按顺序填参数。
enum L {
    /// 有语言包的界面语言（代码, 本地名称）
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("ja", "日本語"), ("ko", "한국어"),
        ("es", "Español"), ("fr", "Français"), ("de", "Deutsch"), ("it", "Italiano"), ("pt-BR", "Português (Brasil)"),
        ("pt-PT", "Português (Portugal)"), ("ru", "Русский"), ("uk", "Українська"), ("pl", "Polski"), ("nl", "Nederlands"),
        ("sv", "Svenska"), ("da", "Dansk"), ("nb", "Norsk bokmål"), ("fi", "Suomi"), ("cs", "Čeština"), ("tr", "Türkçe"),
        ("el", "Ελληνικά"), ("he", "עברית"), ("ar", "العربية"), ("hi", "हिन्दी"), ("id", "Bahasa Indonesia"),
        ("ms", "Bahasa Melayu"), ("th", "ไทย"), ("vi", "Tiếng Việt"), ("ro", "Română"), ("hu", "Magyar"), ("ca", "Català"),
    ]

    /// 用户的选择："auto"（跟随系统）或语言代码
    static var setting: String {
        get { UserDefaults.standard.string(forKey: "uiLanguage") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "uiLanguage"); reload() }
    }

    /// 实际使用的语言代码
    private(set) static var code = resolve()
    private static var table: [String: String] = load(code)
    private static let english: [String: String] = load("en")

    static func t(_ key: String) -> String { table[key] ?? english[key] ?? key }

    static func t(_ key: String, _ args: CVarArg...) -> String { String(format: t(key), arguments: args) }

    static func reload() {
        code = resolve()
        table = load(code)
    }

    /// 跟随系统时：系统首选语言里第一个有语言包的（先比完整代码如 zh-Hans、pt-BR，再只比语言如 zh、pt），都没有就用英文
    private static func resolve() -> String {
        syncSystemLanguage()
        let s = setting
        if s != "auto", languages.contains(where: { $0.code == s }) { return s }
        let codes = languages.map(\.code)
        for pref in Locale.preferredLanguages {
            if let exact = codes.first(where: { pref.hasPrefix($0) }) { return exact }
            let lang = Locale(identifier: pref).language.languageCode?.identifier ?? ""
            switch lang {
            case "zh": return Locale(identifier: pref).language.script?.identifier == "Hant" || pref.contains("TW") || pref.contains("HK") ? "zh-Hant" : "zh-Hans"
            case "pt": return "pt-BR"
            case "no", "nn": return "nb"
            default: if let c = codes.first(where: { $0 == lang }) { return c }
            }
        }
        return "en"
    }

    /// 系统自带的界面（检查更新窗口、系统按钮和菜单）不读语言包，只按本 App 的 AppleLanguages 选语言
    /// （和“系统设置 → 语言与地区 → App”里给单个 App 选语言是同一个设置）。
    /// 选了具体语言就写成这一种，下次启动起生效；改回跟随系统就删掉（只删自己写的，用户在系统设置里选的不动）。
    private static func syncSystemLanguage() {
        let d = UserDefaults.standard, mark = "appleLanguagesFromUI"
        let s = setting
        if s != "auto", languages.contains(where: { $0.code == s }) {
            if d.string(forKey: mark) != s { d.set([s], forKey: "AppleLanguages"); d.set(s, forKey: mark) }
        } else if d.string(forKey: mark) != nil {
            d.removeObject(forKey: "AppleLanguages"); d.removeObject(forKey: mark)
        }
    }

    private static func load(_ code: String) -> [String: String] {
        for dir in searchDirs {
            let url = dir.appendingPathComponent("\(code).json")
            if let data = try? Data(contentsOf: url), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                return obj
            }
        }
        return [:]
    }

    /// 语言包在哪：App 里；从命令行跑编译产物时先找源码里的 Resources（最新），再退回已安装的 App
    private static var searchDirs: [URL] {
        var dirs: [URL] = []
        if let r = Bundle.main.resourceURL { dirs.append(r.appendingPathComponent("i18n")) }
        dirs.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/i18n"))
        dirs.append(URL(fileURLWithPath: "/Applications/Say Here.app/Contents/Resources/i18n"))
        return dirs
    }
}
