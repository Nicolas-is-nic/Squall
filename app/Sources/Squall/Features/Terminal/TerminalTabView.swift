import SwiftUI
import SwiftTerm

// MARK: - 单个终端标签：终端视图 + 右键菜单 + host key / 2FA 模态 + 断线 toast
/// 窗口级提示负载：窗格过小时把认证/主机确认提升到窗口可用区域承载，
/// 保留原槽位、会话与提示 ID，迟到的动作按提示 ID 失效
struct WindowPromptPayload: Identifiable {
    enum Kind {
        case hostKey(host: String, keyType: String, fingerprint: String, knownKind: String)
        case auth(name: String, instruction: String, prompts: [(prompt: String, echo: Bool)], host: String)
    }
    let id: UUID
    let slotID: UUID
    let sessionID: UUID
    let kind: Kind
    let onDismiss: () -> Void
    let onAcceptOnce: (() -> Void)?
    let onAcceptSave: (() -> Void)?
    let onSubmit: (([String]) -> Void)?
}


struct TerminalTabView: View {
    @Environment(\.palette) private var p
    let session: TerminalSession
    let title: String
    let onClose: () -> Void
    /// 会话仓库（断线判定/重连状态由它收口）
    var store: SessionStore? = nil
    /// 窗格槽位稳定标识：重连状态键、命中 gate 与「立即重试/取消」回调都用它（会话会换，槽位不变）
    var slotID: UUID? = nil
    /// 断线重连配置（由外部传入；避免 TabItem 双向依赖）
    var reconnectConfig: SessionConfigSwift? = nil
    /// 终端外观设置：观察 SettingsStore 后才能触发 updateNSView（见 TerminalViewRepresentable 注释）
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var settings = SettingsStore.shared
    /// 分屏焦点环（M5a；nil = 单窗格不画）
    var focused: Bool? = nil
    /// 仅当前可见标签的焦点槽可在创建或更新时请求第一响应者。
    var isInputTarget = true
    /// 点击窗格回调（分屏焦点跟随；单窗格无影响）
    var onFocus: (() -> Void)? = nil

    /// M5b 工具入口（命令面板 / 批量输入由主窗口承载浮层）
    var onOpenQuickCommands: (() -> Void)?
    var onOpenBroadcast: (() -> Void)?
    /// 主窗口浮层（设置抽屉/管理器/隧道/快速命令/广播）是否打开：
    /// 打开时终端 NSView 让出 AppKit 命中，浮层区域点击不再被终端吃掉
    var floatingLayerActive = false
    /// 右侧命中排除宽（快速命令侧栏占位，1.3.1）：侧栏开时传其宽度，终端让出该区域命中
    var trailingHitInset: CGFloat = 0
    /// 主机确认/交互认证弹窗实际可见性变化（宿主据此在提示期间让重连卡片让位，R03）
    var onPromptVisibilityChange: ((Bool) -> Void)? = nil
    /// 窗格过小时把当前提示上报到窗口级承载（槽位 id, 负载；nil 表示撤销）
    var onWindowPromptChange: ((UUID, WindowPromptPayload?) -> Void)? = nil
    /// 同次断线、同前台聚焦槽位的重连卡片是否实际可见（用于省略重复的通用断开提示）
    var reconnectCardVisiblyPresented: (UUID) -> Bool = { _ in false }

    @State private var terminalReference = TerminalViewReference()
    /// 当前窗格可用尺寸（判定提示是否需要提升到窗口级承载）
    @State private var paneSize: CGSize = .zero
    @State private var showSearch = false
    @State private var searchTerm = ""

    @State private var hostKeyPrompt: HostKeyPrompt?
    @State private var authPrompt: AuthPromptData?
    @State private var answers: [String] = []
    @State private var contextMenu: ContextMenuState?
    /// Esc 本地监听句柄（右键菜单期间生效；SwiftTerm 的 keyDown 不可跨模块覆写）
    @State private var escMonitor: Any?
    /// 模态提示的 Esc 本地监听句柄（仅本槽位当前可见且有提示时安装，R06）
    @State private var promptEscMonitor: Any?
    /// 保活探针报告「无应答」：链路可能已断但 TCP 还没报错（Wi-Fi 掉线典型表现）
    @State private var unstable = false
    /// 该窗格是否处于重连状态（覆盖层在窗格容器层渲染，这里只用于让出命中）
    private var reconnectOverlayActive: Bool {
        guard let slotID else { return false }
        return store?.reconnectStates[slotID] != nil
    }
    /// 主机确认/交互认证弹窗是否实际可见
    private var promptVisible: Bool {
        hostKeyPrompt != nil || authPrompt != nil
    }
    /// 窗格空间不足以容纳完整提示时提升到窗口级承载
    private var needsWindowPrompt: Bool {
        guard promptVisible else { return false }
        return paneSize.width < 300 || paneSize.height < 220
    }

    /// 提示承载位置变化键：提示出现/消失、切换提示或窗格尺寸跨阈值时驱动上报
    private var promptReportKey: String {
        let escalated = needsWindowPrompt
        let promptID = authPrompt?.id.uuidString ?? hostKeyPrompt?.id.uuidString ?? "-"
        return "\(escalated):\(promptVisible):\(promptID)"
    }

    /// 模态 Esc 监听键：本槽位是当前标签的聚焦终端窗格且存在提示时非 nil。
    /// 切换标签/窗格、SFTP 页、窗口级浮层、提示出现或消失都会改变该值，驱动监听安装与清理。
    private var escPromptKey: String? {
        guard isInputTarget, !floatingLayerActive, !needsWindowPrompt,
              contextMenu == nil else { return nil }
        if let authPrompt { return "auth:\(authPrompt.id.uuidString)" }
        if let hostKeyPrompt { return "host:\(hostKeyPrompt.id.uuidString)" }
        return nil
    }

    struct ContextMenuState {
        let point: CGPoint
        let entries: [ContextMenuEntry]
    }

    struct HostKeyPrompt: Identifiable {
        let id = UUID()
        let fingerprint: String
        let keyType: String
        let host: String
        let knownKind: String
    }

    struct AuthPromptData: Identifiable {
        let id = UUID()
        let name: String
        let instruction: String
        let prompts: [(prompt: String, echo: Bool)]
        let prefillPassword: Bool
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                TerminalViewRepresentable(
                    session: session,
                    terminalReference: terminalReference,
                    isInputTarget: isInputTarget,
                    onRightClick: { screenPoint in
                        showContextMenu(at: screenPoint, in: geo)
                    },
                    onFocusPick: onFocus,
                    // 终端内的模态/搜索/右键菜单与主窗口浮层一样需要终端让出命中
                    overlayHitTestGate: floatingLayerActive
                                 || hostKeyPrompt != nil || authPrompt != nil
                                 || showSearch || contextMenu != nil
                                 || reconnectOverlayActive,
                    trailingHitInset: trailingHitInset,
                    // 外观设置以值传入：设置抽屉改动后本视图重算，updateNSView 才会真正下发
                    terminalTheme: theme.terminalTheme,
                    fontSize: settings.fontSize,
                    scrollback: settings.scrollback,
                    cursorStyleKey: settings.cursorStyle,
                    cursorBlink: settings.cursorBlink
                )
                .id(session.id)

                // 无响应提示条：链路已断但 TCP 未报错时，至少让用户知道「不是卡了，是网络没了」
                if unstable {
                    Text(L10n.t("ssh.unstable"))
                        .font(.system(size: 11))
                        .foregroundStyle(p.amber)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(p.ink2)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(p.amber.opacity(0.5)).frame(height: 1)
                        }
                        .allowsHitTesting(false)
                }

                // 分屏焦点环（M5a：wave 1px；单窗格不画）
                if focused == true {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(p.wave, lineWidth: 1)
                        .allowsHitTesting(false)
                }

                // 右键菜单（5.8）：跟随点击位置
                // 右键菜单（5.8）：跟随点击位置；空白处左键或 Esc 关闭
                if let menu = contextMenu {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { contextMenu = nil }
                    SquallContextMenuView(entries: menu.entries, onDismiss: { contextMenu = nil })
                        .position(menu.point)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .onAppear { paneSize = geo.size }
            .onChange(of: geo.size) { size in paneSize = size }
        }
        .overlay(alignment: .topTrailing) {
            if showSearch {
                TerminalSearchOverlay(term: $searchTerm, onNext: {
                    guard let tv = findTerminalView() else { return false }
                    return tv.findNext(searchTerm)
                }, onPrevious: {
                    guard let tv = findTerminalView() else { return false }
                    return tv.findPrevious(searchTerm)
                }, onClose: {
                    showSearch = false
                    findTerminalView()?.clearSearch()
                })
                .padding(.trailing, 14)
                .padding(.top, 8)
            }
        }
        .animation(p.menuAnimation, value: contextMenu?.point)
        .ignoresSafeArea(.container, edges: .bottom)
        .task { await listenEvents() }
        .onAppear { reportWindowPrompt() }
        .onChange(of: promptReportKey) { _ in reportWindowPrompt() }
        .onChange(of: contextMenu != nil) { open in
            if let monitor = escMonitor {
                NSEvent.removeMonitor(monitor)
                escMonitor = nil
            }
            guard open else { return }
            escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                contextMenu = nil
                return nil
            }
        }
        // 提示可见性上报（R03）：仅实际可见时为 true，提示关闭/视图消失时复位
        .onChange(of: promptVisible) { visible in
            onPromptVisibilityChange?(visible)
        }
        .onChange(of: escPromptKey) { _ in
            refreshPromptEscMonitor()
        }
        .onDisappear {
            if let monitor = escMonitor {
                NSEvent.removeMonitor(monitor)
                escMonitor = nil
            }
            removePromptEscMonitor()
            onPromptVisibilityChange?(false)
            if let slotID { onWindowPromptChange?(slotID, nil) }
        }

        // MARK: host key 确认模态（5.10）
        .overlay {
            if !needsWindowPrompt, let prompt = hostKeyPrompt {
                let reject = Self.promptDismissal(prompt, current: $hostKeyPrompt, disconnect: disconnect)
                SquallModal(title: L10n.t("ssh.hostkey.title"), width: 460, onDismiss: reject) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(prompt.knownKind == "changed"
                             ? L10n.t("ssh.hostkey.changed", prompt.host)
                             : L10n.t("ssh.hostkey.unknown", prompt.host))
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        // 主机指纹：去除展示时重复的算法前缀，完整内容可选可复制
                        Text(Self.displayFingerprint(keyType: prompt.keyType,
                                                     fingerprint: prompt.fingerprint))
                            .font(FontAssets.plexMono(13))
                            .foregroundStyle(p.amber)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        ModalButtonRow(
                            cancelTitle: L10n.t("common.reject"),
                            onCancel: reject,
                            extraTitle: L10n.t("ssh.hostkey.acceptOnce"),
                            onExtra: { acceptHostKey(prompt, save: false) },
                            confirmTitle: L10n.t("ssh.hostkey.acceptSave"),
                            onConfirm: { acceptHostKey(prompt, save: true) }
                        )
                    }
                }
            }
        }

        // MARK: 2FA 应答模态（5.10）
        .overlay {
            if !needsWindowPrompt, let prompt = authPrompt {
                let cancel = Self.promptDismissal(prompt, current: $authPrompt) {
                    answers = []
                    disconnect()
                }
                SquallModal(title: prompt.name.isEmpty ? L10n.t("ssh.authprompt.title") : prompt.name,
                            onDismiss: cancel) {
                    VStack(alignment: .leading, spacing: 10) {
                        let hostLabel = authHostLabel()
                        if !hostLabel.isEmpty {
                            Text(L10n.t("ssh.prompt.host", hostLabel))
                                .font(.system(size: 11.5))
                                .foregroundStyle(p.fog)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !prompt.instruction.isEmpty {
                            Text(prompt.instruction)
                                .font(.system(size: 12.5))
                                .foregroundStyle(p.fog)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(Array(prompt.prompts.enumerated()), id: \.offset) { idx, item in
                            FormFieldRow(label: item.prompt) {
                                SquallTextField(placeholder: "", text: binding(idx), secure: !item.echo)
                            }
                        }
                        Text(L10n.t("ssh.authprompt.cancelHint"))
                            .font(.system(size: 11))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        ModalButtonRow(
                            cancelTitle: L10n.t("common.cancel"),
                            onCancel: cancel,
                            confirmTitle: L10n.t("ssh.connect"),
                            onConfirm: { submitAuthPrompt(prompt, responses: answers) }
                        )
                    }
                }
            }
        }
    }

    /// 展示用主机指纹：只去除展示时重复的算法前缀，保留完整指纹内容供选择复制
    static func displayFingerprint(keyType: String, fingerprint: String) -> String {
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "SHA256:"
        let upper = trimmed.uppercased()
        if upper.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
            return keyType.isEmpty ? "\(prefix)\(rest)" : "\(keyType) \(prefix)\(rest)"
        }
        return keyType.isEmpty ? "\(prefix)\(trimmed)" : "\(keyType) \(prefix)\(trimmed)"
    }

    /// 认证提示所属主机（用于窗口级承载时明确归属）
    private func authHostLabel() -> String {
        if let meta = store?.sessionMetas[session.id] {
            return meta.isLocal ? L10n.t("rail.local")
                : "\(meta.username)@\(meta.host):\(meta.port)"
        }
        if let ssh = reconnectConfig?.ssh {
            return "\(ssh.username)@\(ssh.host):\(ssh.port ?? 22)"
        }
        return ""
    }

    /// 接受主机密钥（本次或保存）；只处理当前提示 ID，迟到动作无效
    private func acceptHostKey(_ prompt: HostKeyPrompt, save: Bool) {
        guard hostKeyPrompt?.id == prompt.id else { return }
        hostKeyPrompt = nil
        Task {
            if save {
                do {
                    try await session.confirmHostKey(accept: true, writeKnownHosts: true)
                    ToastManager.shared.show(.success, L10n.t("toast.knownHostsSaved"))
                } catch {
                    ToastManager.shared.show(.error, L10n.t("toast.knownHostsSaveFailed"))
                }
            } else {
                try? await session.confirmHostKey(accept: true, writeKnownHosts: false)
            }
        }
    }

    /// 取消交互认证：等价于关闭提示并断开本次连接（取消不等于提交空答复）
    private func cancelAuthPrompt(_ prompt: AuthPromptData) {
        let cancel = Self.promptDismissal(prompt, current: $authPrompt) {
            answers = []
            disconnect()
        }
        cancel()
    }

    /// 提交交互认证答复：核对提示 ID，只向捕获的原会话发送
    private func submitAuthPrompt(_ prompt: AuthPromptData, responses: [String]) {
        guard authPrompt?.id == prompt.id else { return }
        authPrompt = nil
        answers = []
        Task { try? await session.answer(responses) }
    }

    /// 按当前提示与窗格尺寸上报窗口级承载；不满足条件时撤销上报
    private func reportWindowPrompt() {
        guard let slotID else { return }
        onWindowPromptChange?(slotID, makeWindowPromptPayload())
    }

    private func makeWindowPromptPayload() -> WindowPromptPayload? {
        guard needsWindowPrompt, let slotID else { return nil }
        // 同一窗格同时存在时交互认证在最上层，窗口级承载与 Esc 裁决保持一致
        if let prompt = authPrompt {
            let captured = prompt
            return WindowPromptPayload(
                id: prompt.id, slotID: slotID, sessionID: session.id,
                kind: .auth(name: prompt.name, instruction: prompt.instruction,
                            prompts: prompt.prompts, host: authHostLabel()),
                onDismiss: { cancelAuthPrompt(captured) },
                onAcceptOnce: nil,
                onAcceptSave: nil,
                onSubmit: { responses in submitAuthPrompt(captured, responses: responses) }
            )
        }
        if let prompt = hostKeyPrompt {
            let captured = prompt
            return WindowPromptPayload(
                id: prompt.id, slotID: slotID, sessionID: session.id,
                kind: .hostKey(host: prompt.host, keyType: prompt.keyType,
                               fingerprint: prompt.fingerprint, knownKind: prompt.knownKind),
                onDismiss: { rejectHostKey(captured) },
                onAcceptOnce: { acceptHostKey(captured, save: false) },
                onAcceptSave: { acceptHostKey(captured, save: true) },
                onSubmit: nil
            )
        }
        return nil
    }

    /// 拒绝主机密钥：清提示并断开本次连接（拒绝语义不变）
    private func rejectHostKey(_ prompt: HostKeyPrompt) {
        let reject = Self.promptDismissal(prompt, current: $hostKeyPrompt, disconnect: disconnect)
        reject()
    }

    // 空问题列表的空答复仍是有效提交。取消时主动断开这次连接，同时停止该槽位的重试。
    static func promptDismissal<Prompt: Identifiable>(_ prompt: Prompt, current: Binding<Prompt?>,
                                                       disconnect: @escaping () -> Void) -> () -> Void {
        {
            guard current.wrappedValue?.id == prompt.id else { return }
            current.wrappedValue = nil
            disconnect()
        }
    }

    // MARK: Esc 关闭模态提示（R06：参考右键菜单本地监听，限当前标签的聚焦窗格）

    /// 模态提示类型；同一窗格同时存在时交互认证弹窗在主机确认之上。
    enum PromptKind: Equatable {
        case hostKey
        case auth
    }

    /// Esc 消费裁决：仅有效窗口、当前标签、聚焦窗格、终端页且无更高层浮层时，
    /// 返回应先关闭的最上层提示；否则返回 nil，让 Esc 照常送到终端。
    static func promptEscTarget(windowIsKey: Bool,
                                isCurrentTab: Bool,
                                isFocusedPane: Bool,
                                showsSftp: Bool,
                                higherLayerActive: Bool,
                                hasHostKeyPrompt: Bool,
                                hasAuthPrompt: Bool) -> PromptKind? {
        guard windowIsKey, isCurrentTab, isFocusedPane, !showsSftp, !higherLayerActive else { return nil }
        if hasAuthPrompt { return .auth }
        if hasHostKeyPrompt { return .hostKey }
        return nil
    }

    /// 事件时刻的实时裁决：提示可能已被按钮或另一条路径关闭，且须核对事件确属本窗格窗口。
    private func activePromptEscTarget(for eventWindow: NSWindow?) -> PromptKind? {
        guard let hostWindow = findTerminalView()?.window, eventWindow === hostWindow,
              let store, let slotID,
              let item = store.tabItems.first(where: { $0.panes.contains { $0.id == slotID } }),
              item.panes.indices.contains(item.focusedPane) else { return nil }
        let focusedPane = item.panes[item.focusedPane]
        return Self.promptEscTarget(windowIsKey: hostWindow.isKeyWindow,
                                    isCurrentTab: item.id == store.selectedTabID,
                                    isFocusedPane: focusedPane.id == slotID && focusedPane.session?.id == session.id,
                                    showsSftp: item.showsSftp,
                                    higherLayerActive: floatingLayerActive || contextMenu != nil,
                                    hasHostKeyPrompt: hostKeyPrompt != nil,
                                    hasAuthPrompt: authPrompt != nil)
    }

    private func refreshPromptEscMonitor() {
        removePromptEscMonitor()
        guard let key = escPromptKey else { return }
        promptEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, !event.isARepeat, key == escPromptKey,
                  let target = activePromptEscTarget(for: event.window) else { return event }
            switch target {
            case .auth:
                if let prompt = self.authPrompt {
                    let cancel = Self.promptDismissal(prompt, current: self.$authPrompt) {
                        self.answers = []
                        self.disconnect()
                    }
                    cancel()
                }
            case .hostKey:
                if let prompt = self.hostKeyPrompt {
                    let reject = Self.promptDismissal(prompt, current: self.$hostKeyPrompt,
                                                      disconnect: self.disconnect)
                    reject()
                }
            }
            return nil
        }
    }

    private func removePromptEscMonitor() {
        if let monitor = promptEscMonitor {
            NSEvent.removeMonitor(monitor)
            promptEscMonitor = nil
        }
    }

    private func disconnect() {
        if let store {
            store.disconnectPane(session)
        } else {
            onClose()
            Task { await session.close() }
        }
    }

    // MARK: 右键菜单（5.8：复制/粘贴/清除缓冲/断开）

    private func showContextMenu(at screenPoint: NSPoint, in geo: GeometryProxy) {
        // 屏幕坐标（左下原点）→ 视图坐标（左上原点）
        guard let winFrame = NSApp.keyWindow?.frame else { return }
        let viewFrame = geo.frame(in: .global)
        let x = screenPoint.x - winFrame.origin.x - viewFrame.minX
        let y = viewFrame.height - (screenPoint.y - winFrame.origin.y - viewFrame.minY)

        // 捕获终端视图引用执行复制/粘贴/清缓冲
        guard let termView = findTerminalView() else {
            contextMenu = ContextMenuState(point: CGPoint(x: x, y: y), entries: baseEntries(termView: nil))
            return
        }
        contextMenu = ContextMenuState(point: CGPoint(x: x, y: y), entries: baseEntries(termView: termView))
    }

    private func findTerminalView() -> TerminalView? {
        terminalReference.view
    }

    private func baseEntries(termView: TerminalView?) -> [ContextMenuEntry] {
        [
            .caption(L10n.t("ctx.cap")),
            .item(label: L10n.t("ctx.copy"), shortcut: "⌘C") { termView?.copy(NSNull()) },
            .item(label: L10n.t("ctx.paste"), shortcut: "⌘V") { termView?.paste(NSNull()) },
            .item(label: L10n.t("ctx.clearBuffer")) { termView?.terminal.clearScrollback() },
            .separator,
            .item(label: L10n.t("ctx.disconnect"), danger: true) {
                disconnect()
            },
            .separator,
            .item(label: L10n.t("ctx.zmodemSend")) { pickAndSend(zmodem: true) },
            .item(label: L10n.t("ctx.trzszSend")) { pickAndSend(zmodem: false) },
            .separator,
            .item(label: L10n.t("ctx.search"), shortcut: "⌘F") { showSearch = true },
            .item(label: L10n.t("ctx.quickCmd")) { onOpenQuickCommands?() },
            .item(label: L10n.t("ctx.broadcast")) { onOpenBroadcast?() },
        ]
    }

    /// 文件选择 + 发起 zmodem/trzsz 发送
    private func pickAndSend(zmodem: Bool) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let s = session
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            let paths = panel.urls.map(\.path)
            guard !paths.isEmpty else { return }
            Task { @MainActor in
                do {
                    try await Task.detached {
                        if zmodem {
                            try s.zmodemSendBridge(paths)
                        } else {
                            try s.trzszSendBridge(paths)
                        }
                    }.value
                } catch {
                    // 多选时失败列表可能超过提示条的三行限制。
                    let alert = NSAlert()
                    alert.messageText = L10n.t(zmodem ? "xfer.zmodem.failed" : "xfer.trzsz.failed")
                    alert.informativeText = String(describing: error)
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    // MARK: 事件监听：host key 确认、2FA、断开
    /// 处理 session_closed：按错误码提示具体认证错误（每个关闭事件一次），
    /// 相位与自动重连判定统一交给 SessionStore；事件循环与离线测试共用。
    @MainActor
    static func handleSessionClosedEvent(
        session: TerminalSession,
        payload: [String: Any],
        store: SessionStore?,
        slotID: UUID?,
        reconnectCardVisiblyPresented: (UUID) -> Bool,
        toasts: ToastManager,
        onClose: () -> Void
    ) {
        store?.markClosed(session)
        let reason = payload["reason"] as? String ?? ""
        let code = (payload["code"] as? NSNumber)?.int32Value ?? 0
        let detail = payload["message"] as? String ?? ""
        // 首连与重连共用此处的具体错误提示：2001 仅精确匹配 RSA SHA-2，2002–2004 按码翻译。
        if reason == "error" {
            let text: String
            if let diagnostic = SshTestDiagnostic.parse(payload["diagnostic"]) {
                text = SshTestDiagnosticFormatter.formalToast(for: diagnostic)
            } else {
                text = L10n.sessionErrorText(code: code, message: detail)
                    ?? (detail.isEmpty ? L10n.t("ssh.error.closed") : detail)
            }
            toasts.show(.error, text)
        }
        if let store {
            // 是否重连由 SessionStore 单点判定；返回 false 时它已把槽位退回引导页
            let enteredReconnect = store.handleSessionClosed(
                session, reason: reason, code: code, message: detail)
            // 通用「连接已断开」只在同次断线、同前台聚焦槽位的重连卡片实际可见时省略；
            // 后台标签、非聚焦窗格、被遮挡/无重试/最终失败都保留原通知
            if reason != "normal" && reason != "error" {
                let cardVisible = enteredReconnect
                    && (slotID.map { reconnectCardVisiblyPresented($0) } ?? false)
                if !cardVisible {
                    toasts.show(.info, L10n.t("ssh.error.closed"))
                }
            }
        } else {
            onClose()
        }
    }

    private func listenEvents() async {
        let stream = await session.subscribeEvents()
        for await event in stream {
            switch event.type {
            case "host_key_prompt":
                store?.markReconnectingAuth(session)
                hostKeyPrompt = HostKeyPrompt(
                    fingerprint: str(event.payload, "fingerprint"),
                    keyType: str(event.payload, "key_type"),
                    host: str(event.payload, "host"),
                    knownKind: str(event.payload, "known_kind")
                )
            case "auth_prompt":
                store?.markReconnectingAuth(session)
                let prompts = (event.payload["prompts"] as? [[String: Any]] ?? []).map {
                    (prompt: $0["prompt"] as? String ?? "", echo: $0["echo"] as? Bool ?? false)
                }
                authPrompt = AuthPromptData(
                    name: str(event.payload, "name"),
                    instruction: str(event.payload, "instruction"),
                    prompts: prompts,
                    prefillPassword: event.payload["prefill_password"] as? Bool ?? false
                )
                answers = Array(repeating: "", count: prompts.count)
            case "zmodem_start":
                ToastManager.shared.show(.info, L10n.t("xfer.zmodem.start"))
            case "zmodem_end":
                let ok = event.payload["ok"] as? Bool ?? false
                let file = event.payload["file"] as? String ?? ""
                if ok {
                    ToastManager.shared.show(.success, file.isEmpty
                        ? L10n.t("xfer.zmodem.done")
                        : L10n.t("xfer.saved", file.isEmpty ? "-" : file))
                } else {
                    ToastManager.shared.show(.error, (event.payload["message"] as? String)
                        ?? L10n.t("xfer.zmodem.failed"))
                }
            case "trzsz_start":
                ToastManager.shared.show(.info, L10n.t("xfer.trzsz.start"))
            case "trzsz_end":
                let ok = event.payload["ok"] as? Bool ?? false
                ToastManager.shared.show(ok ? .success : .error,
                                         ok ? L10n.t("xfer.trzsz.done") : L10n.t("xfer.trzsz.failed"))
            case "session_unstable":
                unstable = event.payload["unstable"] as? Bool ?? false
            case "session_opened":
                unstable = false
                // 真实连接就绪（Rust 在 attach_ssh 之后发）：相位改由事件驱动。
                // 遥测启动须等 SSH 传输挂接完成，否则会误判「本地会话无遥测通道」
                // （2026-11-10 阿里云冷连接整场无数据根因）
                store?.markConnected(session)
                // 重连尝试的会话真正连上了：在这里收口（不能在建连调用返回时就认定成功）
                store?.confirmReconnected(session)
            case "session_closed":
                unstable = false
                // 断开通知必须送达（Rust 侧豁免抑制）；是否自动重连由 SessionStore 单点判定，
                // 这里只负责相位、提示与转交（重连失败/不重连时才回空窗格引导页）
                Self.handleSessionClosedEvent(
                    session: session,
                    payload: event.payload,
                    store: store,
                    slotID: slotID,
                    reconnectCardVisiblyPresented: reconnectCardVisiblyPresented,
                    toasts: ToastManager.shared,
                    onClose: onClose)
            default:
                break // 未知事件忽略（契约）
            }
        }
    }

    private func str(_ dict: [String: Any], _ key: String) -> String {
        dict[key] as? String ?? ""
    }

    private func binding(_ idx: Int) -> Binding<String> {
        Binding(
            get: { idx < answers.count ? answers[idx] : "" },
            set: { if idx < answers.count { answers[idx] = $0 } }
        )
    }
}


/// 窗口级主机确认/认证提示视图：使用窗口可用区域承载，保留原槽位、会话与提示 ID
struct WindowPromptView: View {
    @Environment(\.palette) private var p
    let payload: WindowPromptPayload
    /// Esc 动作（由宿主按前台聚焦槽位与最上层浮层裁决）
    let onEsc: () -> Void

    var body: some View {
        switch payload.kind {
        case .hostKey(let host, let keyType, let fingerprint, let knownKind):
            SquallModal(title: L10n.t("ssh.hostkey.title"), width: 460,
                        onDismiss: payload.onDismiss, onEsc: onEsc) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(knownKind == "changed"
                         ? L10n.t("ssh.hostkey.changed", host)
                         : L10n.t("ssh.hostkey.unknown", host))
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.fog)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(TerminalTabView.displayFingerprint(keyType: keyType, fingerprint: fingerprint))
                        .font(FontAssets.plexMono(13))
                        .foregroundStyle(p.amber)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ModalButtonRow(
                        cancelTitle: L10n.t("common.reject"),
                        onCancel: payload.onDismiss,
                        extraTitle: L10n.t("ssh.hostkey.acceptOnce"),
                        onExtra: payload.onAcceptOnce,
                        confirmTitle: L10n.t("ssh.hostkey.acceptSave"),
                        onConfirm: payload.onAcceptSave
                    )
                }
            }
        case .auth(let name, let instruction, let prompts, let host):
            WindowAuthPromptView(
                name: name, instruction: instruction, prompts: prompts, host: host,
                onDismiss: payload.onDismiss,
                onSubmit: payload.onSubmit ?? { _ in },
                onEsc: onEsc
            )
        }
    }
}

/// 窗口级交互认证应答视图（独立保存输入答案，提交时按原提示 ID 核对）
private struct WindowAuthPromptView: View {
    @Environment(\.palette) private var p
    let name: String
    let instruction: String
    let prompts: [(prompt: String, echo: Bool)]
    let host: String
    let onDismiss: () -> Void
    let onSubmit: ([String]) -> Void
    let onEsc: () -> Void

    @State private var answers: [String]

    init(name: String, instruction: String, prompts: [(prompt: String, echo: Bool)], host: String,
         onDismiss: @escaping () -> Void, onSubmit: @escaping ([String]) -> Void,
         onEsc: @escaping () -> Void) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
        self.host = host
        self.onDismiss = onDismiss
        self.onSubmit = onSubmit
        self.onEsc = onEsc
        _answers = State(initialValue: Array(repeating: "", count: prompts.count))
    }

    var body: some View {
        SquallModal(title: name.isEmpty ? L10n.t("ssh.authprompt.title") : name,
                    onDismiss: onDismiss, onEsc: onEsc) {
            VStack(alignment: .leading, spacing: 10) {
                if !host.isEmpty {
                    Text(L10n.t("ssh.prompt.host", host))
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.fog)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !instruction.isEmpty {
                    Text(instruction)
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.fog)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(prompts.enumerated()), id: \.offset) { idx, item in
                    FormFieldRow(label: item.prompt) {
                        SquallTextField(placeholder: "", text: binding(idx), secure: !item.echo)
                    }
                }
                Text(L10n.t("ssh.authprompt.cancelHint"))
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onDismiss,
                    confirmTitle: L10n.t("ssh.connect"),
                    onConfirm: { onSubmit(answers) }
                )
            }
        }
    }

    private func binding(_ idx: Int) -> Binding<String> {
        Binding(
            get: { idx < answers.count ? answers[idx] : "" },
            set: { if idx < answers.count { answers[idx] = $0 } }
        )
    }
}
