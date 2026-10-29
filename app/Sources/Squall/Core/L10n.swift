import Foundation

/// 轻量本地化层：中英双语字典 + 运行时切换（设计文档第 6 章）。
/// 当前为内嵌字典形态；引入 Xcode 工程后迁移 String Catalogs 作为翻译源。
enum L10n {
    /// 界面语言（ UserDefaults 持久化；system 表示跟随系统）
    static var language: String {
        get { UserDefaults.standard.string(forKey: "uiLanguage") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "uiLanguage") }
    }

    /// 当前生效语言
    static var effectiveLanguage: String {
        let pref = language
        if pref == "system" {
            let sys = Locale.preferredLanguages.first ?? "zh"
            return sys.hasPrefix("zh") ? "zh" : "en"
        }
        return pref
    }

    /// 取本地化字符串；缺 key 时回退中文原文
    static func t(_ key: String) -> String {
        let lang = effectiveLanguage
        return table[lang]?[key] ?? table["zh"]?[key] ?? key
    }

    private static let table: [String: [String: String]] = [
        "zh": [
            "app.title": "Squall",
            "terminal.newLocal": "新建本地会话",
            "terminal.empty": "暂无会话，点击左上角按钮新建",
            "tab.close": "关闭标签",
        ],
        "en": [
            "app.title": "Squall",
            "terminal.newLocal": "New Local Session",
            "terminal.empty": "No session yet. Click the button above to create one.",
            "tab.close": "Close Tab",
        ],
    ]
}
