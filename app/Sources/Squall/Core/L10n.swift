import Foundation

/// 轻量本地化层：中英双语字典 + 运行时切换（设计文档第 6 章）。
/// 当前为内嵌字典形态；引入 Xcode 工程后迁移 String Catalogs 作为翻译源。
enum L10n {
    /// 界面语言（UserDefaults 持久化；system 表示跟随系统）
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

    /// 带一个参数的格式化（%@ 占位）
    static func t(_ key: String, _ arg: String) -> String {
        String(format: t(key), arg)
    }

    private static let zh: [String: String] = [
        "app.title": "Squall",
        "terminal.newLocal": "新建本地会话",
        "terminal.newSsh": "新建 SSH 连接",
        "terminal.empty": "暂无会话，点击右上角按钮新建",
        "tab.local": "本地",
        "common.cancel": "取消",
        "common.ok": "好",
        "common.reject": "拒绝",
        "ssh.connect.title": "新建 SSH 连接",
        "ssh.connect": "连接",
        "ssh.host": "主机",
        "ssh.port": "端口",
        "ssh.user": "用户",
        "ssh.auth": "认证",
        "ssh.auth.password": "密码",
        "ssh.auth.key": "私钥",
        "ssh.password": "密码",
        "ssh.keyPath": "私钥路径",
        "ssh.passphrase": "私钥口令",
        "ssh.hostkey.title": "服务器指纹确认",
        "ssh.hostkey.unknown": "首次连接 %@，请核对指纹",
        "ssh.hostkey.changed": "警告：%@ 的服务器指纹已变化",
        "ssh.hostkey.acceptOnce": "本次接受",
        "ssh.hostkey.acceptSave": "接受并保存",
        "ssh.authprompt.title": "双因素认证",
        "ssh.error.title": "连接错误",
        "ssh.error.closed": "连接已断开",
    ]

    private static let en: [String: String] = [
        "app.title": "Squall",
        "terminal.newLocal": "New Local Session",
        "terminal.newSsh": "New SSH Connection",
        "terminal.empty": "No session yet. Click the button above to create one.",
        "tab.local": "Local",
        "common.cancel": "Cancel",
        "common.ok": "OK",
        "common.reject": "Reject",
        "ssh.connect.title": "New SSH Connection",
        "ssh.connect": "Connect",
        "ssh.host": "Host",
        "ssh.port": "Port",
        "ssh.user": "User",
        "ssh.auth": "Auth",
        "ssh.auth.password": "Password",
        "ssh.auth.key": "Key",
        "ssh.password": "Password",
        "ssh.keyPath": "Key Path",
        "ssh.passphrase": "Passphrase",
        "ssh.hostkey.title": "Verify Server Fingerprint",
        "ssh.hostkey.unknown": "First connection to %@. Verify the fingerprint.",
        "ssh.hostkey.changed": "Warning: server fingerprint for %@ has changed.",
        "ssh.hostkey.acceptOnce": "Accept Once",
        "ssh.hostkey.acceptSave": "Accept & Save",
        "ssh.authprompt.title": "Two-Factor Authentication",
        "ssh.error.title": "Connection Error",
        "ssh.error.closed": "Connection closed.",
    ]

    private static let table: [String: [String: String]] = ["zh": zh, "en": en]
}
