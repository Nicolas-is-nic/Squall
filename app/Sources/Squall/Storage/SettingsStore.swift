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
    /// 本地终端 shell（P0，对齐参考实现 execMac）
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
    /// 界面语言（P0；切换重启生效，对齐 参考实现）
    @Published var language: String {
        didSet { L10n.language = language }
    }
    /// SFTP 初始显示隐藏文件（P1；对齐参考实现 showHiddenFilesOnSftpStart，默认开）
    @Published var sftpShowHidden: Bool {
        didSet { defaults.set(sftpShowHidden, forKey: "sftpShowHidden") }
    }
    /// 拖放传输冲突行为：ask/overwrite/skip（P1；对齐参考实现 dragDropBehavior）
    @Published var dragDropBehavior: String {
        didSet { defaults.set(dragDropBehavior, forKey: "dragDropBehavior") }
    }
    /// 外部编辑器路径（P1；对齐参考实现 defaultEditor）
    @Published var externalEditor: String {
        didSet { defaults.set(externalEditor, forKey: "defaultEditor") }
    }
    /// 全局代理开关（M5b；对齐参考实现 enableGlobalProxy）
    @Published var enableGlobalProxy: Bool {
        didSet { defaults.set(enableGlobalProxy, forKey: "enableGlobalProxy") }
    }
    /// 默认代理地址（M5b；socks5://host:port 或 http://host:port）
    @Published var defaultProxy: String {
        didSet { defaults.set(defaultProxy, forKey: "defaultProxy") }
    }
    /// 断线自动重连（M5b）
    @Published var autoReconnect: Bool {
        didSet { defaults.set(autoReconnect, forKey: "autoReconnect") }
    }
    /// 本地面板起始目录（P1；对齐参考实现 startDirectoryLocal，空 = 用户主目录）
    @Published var startDirectoryLocal: String {
        didSet { defaults.set(startDirectoryLocal, forKey: "startDirectoryLocal") }
    }
    /// 文件面板列显示（P1；对齐参考实现 filePropsEnabled，默认 name/size/modifyTime）
    @Published var fileProps: [String] {
        didSet { defaults.set(fileProps, forKey: "filePropsEnabled") }
    }
    /// 切到 SFTP 面板时自动刷新（P1；对齐参考实现 autoRefreshWhenSwitchToSftp，默认关）
    @Published var autoRefreshSftp: Bool {
        didSet { defaults.set(autoRefreshSftp, forKey: "autoRefreshWhenSwitchToSftp") }
    }
    /// 双击文件触发传输（默认关：误操作率高；拖拽与右键菜单不受影响）
    @Published var dblClickTransfer: Bool {
        didSet { defaults.set(dblClickTransfer, forKey: "sftpDblClickTransfer") }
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
        // 10s × 3 ≈ 30s 判定断开。旧默认 10（≈100s）在 Wi-Fi 掉线时窗口过长
        keepaliveCountMax = defaults.object(forKey: "keepaliveCountMax") as? Int ?? 3
        language = defaults.string(forKey: "uiLanguage") ?? "system"
        sftpShowHidden = defaults.object(forKey: "sftpShowHidden") as? Bool ?? true
        dragDropBehavior = defaults.string(forKey: "dragDropBehavior") ?? "ask"
        externalEditor = defaults.string(forKey: "defaultEditor") ?? ""
        enableGlobalProxy = defaults.object(forKey: "enableGlobalProxy") as? Bool ?? false
        defaultProxy = defaults.string(forKey: "defaultProxy") ?? ""
        autoReconnect = defaults.object(forKey: "autoReconnect") as? Bool ?? false
        startDirectoryLocal = defaults.string(forKey: "startDirectoryLocal") ?? ""
        fileProps = defaults.stringArray(forKey: "filePropsEnabled") ?? ["name", "size", "modifyTime"]
        autoRefreshSftp = defaults.object(forKey: "autoRefreshWhenSwitchToSftp") as? Bool ?? false
        dblClickTransfer = defaults.object(forKey: "sftpDblClickTransfer") as? Bool ?? false
    }

    /// 把连接参数应用到会话配置（超时、keepalive、终端类型）
    func apply(to config: inout SessionConfigSwift) {
        config.sshReadyTimeout = UInt64(sshReadyTimeout)
        config.keepaliveIntervalMs = UInt64(keepaliveInterval)
        config.keepaliveCountMax = UInt32(keepaliveCountMax)
        if config.kind == "ssh", var ssh = config.ssh {
            ssh.knownHostsPath = nil
            // 终端类型：request_pty 的 TERM（已连接会话无法热改，UI 已注明「新会话生效」）
            ssh.term = terminalType
            config.ssh = ssh
        }
    }
}
