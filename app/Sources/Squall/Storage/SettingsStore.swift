import Foundation
import Observation

/// 应用设置（UserDefaults 持久化；附录 A 的 P0 键全集）
@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    /// 字号（P0）
    @Published var fontSize: Double {
        didSet { defaults.set(fontSize, forKey: "fontSize") }
    }
    /// 回滚行数（P0）
    @Published var scrollback: Int {
        didSet { defaults.set(scrollback, forKey: "scrollback") }
    }
    /// 终端类型（P0）
    @Published var terminalType: String {
        didSet { defaults.set(terminalType, forKey: "terminalType") }
    }
    /// 光标闪烁（P0）
    @Published var cursorBlink: Bool {
        didSet { defaults.set(cursorBlink, forKey: "cursorBlink") }
    }
    /// 光标风格：block/bar/underline（P0）
    @Published var cursorStyle: String {
        didSet { defaults.set(cursorStyle, forKey: "cursorStyle") }
    }
    /// 本地终端 shell（P0，对齐 ANCHOR execMac）
    @Published var execMac: String {
        didSet { defaults.set(execMac, forKey: "execMac") }
    }
    /// 连接就绪超时毫秒（P0）
    @Published var sshReadyTimeout: Double {
        didSet { defaults.set(sshReadyTimeout, forKey: "sshReadyTimeout") }
    }
    /// keepalive 间隔毫秒（P0）
    @Published var keepaliveInterval: Double {
        didSet { defaults.set(keepaliveInterval, forKey: "keepaliveInterval") }
    }
    /// keepalive 无应答上限（P0）
    @Published var keepaliveCountMax: Int {
        didSet { defaults.set(keepaliveCountMax, forKey: "keepaliveCountMax") }
    }
    /// 界面语言（P0；切换重启生效，对齐 ANCHOR）
    @Published var language: String {
        didSet { L10n.language = language }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 16
        scrollback = defaults.object(forKey: "scrollback") as? Int ?? 3000
        terminalType = defaults.string(forKey: "terminalType") ?? "xterm-256color"
        cursorBlink = defaults.object(forKey: "cursorBlink") as? Bool ?? false
        cursorStyle = defaults.string(forKey: "cursorStyle") ?? "block"
        execMac = defaults.string(forKey: "execMac") ?? "/bin/zsh"
        sshReadyTimeout = defaults.object(forKey: "sshReadyTimeout") as? Double ?? 50000
        keepaliveInterval = defaults.object(forKey: "keepaliveInterval") as? Double ?? 10000
        keepaliveCountMax = defaults.object(forKey: "keepaliveCountMax") as? Int ?? 10
        language = defaults.string(forKey: "uiLanguage") ?? "system"
    }

    /// 把连接参数应用到会话配置（超时与 keepalive）
    func apply(to config: inout SessionConfigSwift) {
        config.sshReadyTimeout = UInt64(sshReadyTimeout)
        config.keepaliveIntervalMs = UInt64(keepaliveInterval)
        config.keepaliveCountMax = UInt32(keepaliveCountMax)
        if config.kind == "ssh", var ssh = config.ssh {
            ssh.knownHostsPath = nil
            config.ssh = ssh
        }
    }
}
