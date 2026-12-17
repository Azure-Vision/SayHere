import Foundation

/// Localization (i18n): UI text, plus text written into results (action descriptions, image numbers, notes).
/// - Language packs: `Resources/i18n/<language code>.json` in the app (key → text). English `en.json` is the base; keys missing in other languages use English.
/// - Language: chosen in the context menu → Language → App Language, follows the system by default
///   (English if the system language has no pack). Takes effect immediately.
/// - `%@` and `%d` in the text are filled with the arguments in order.
enum L {
    /// UI languages that have a language pack (code, native name)
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("ja", "日本語"), ("ko", "한국어"),
        ("es", "Español"), ("fr", "Français"), ("de", "Deutsch"), ("it", "Italiano"), ("pt-BR", "Português (Brasil)"),
        ("pt-PT", "Português (Portugal)"), ("ru", "Русский"), ("uk", "Українська"), ("pl", "Polski"), ("nl", "Nederlands"),
        ("sv", "Svenska"), ("da", "Dansk"), ("nb", "Norsk bokmål"), ("fi", "Suomi"), ("cs", "Čeština"), ("tr", "Türkçe"),
        ("el", "Ελληνικά"), ("he", "עברית"), ("ar", "العربية"), ("hi", "हिन्दी"), ("id", "Bahasa Indonesia"),
        ("ms", "Bahasa Melayu"), ("th", "ไทย"), ("vi", "Tiếng Việt"), ("ro", "Română"), ("hu", "Magyar"), ("ca", "Català"),
    ]

    /// The user's choice: "auto" (follow the system) or a language code
    static var setting: String {
        get { UserDefaults.standard.string(forKey: "uiLanguage") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "uiLanguage"); reload() }
    }

    /// The language code actually in use
    private(set) static var code = resolve()
    private static var table: [String: String] = load(code)
    private static let english: [String: String] = load("en")

    static func t(_ key: String) -> String { table[key] ?? english[key] ?? key }

    static func t(_ key: String, _ args: CVarArg...) -> String { String(format: t(key), arguments: args) }

    static func reload() {
        code = resolve()
        table = load(code)
    }

    /// When following the system: the first of the system's preferred languages that has a pack (full codes like zh-Hans, pt-BR first,
    /// then just the language like zh, pt); English if none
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

    /// System-provided UI (the check-for-updates window, system buttons and menus) doesn't read the language packs;
    /// it picks the language only from this app's AppleLanguages
    /// (the same setting as choosing a per-app language in "System Settings → Language & Region → Applications").
    /// Choosing a specific language writes that one, taking effect from the next launch; switching back to following the system deletes it
    /// (only what we wrote; one the user picked in System Settings is left alone).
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

    /// Where the language packs are: in the app; when running a build product from the command line, first the Resources in the source tree (newest),
    /// then fall back to the installed app
    private static var searchDirs: [URL] {
        var dirs: [URL] = []
        if let r = Bundle.main.resourceURL { dirs.append(r.appendingPathComponent("i18n")) }
        dirs.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/i18n"))
        dirs.append(URL(fileURLWithPath: "/Applications/Say Here.app/Contents/Resources/i18n"))
        return dirs
    }
}
