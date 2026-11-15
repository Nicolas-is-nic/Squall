import SwiftUI

// MARK: - 主窗口（第 4 章布局）

/// 布局：titlebar 全宽 40 → 下部 HStack{ rail 212 | VStack{ tabbar 40 + content } }。
/// 隔离线：rail 与主区 1px line，tabbar 与 content 1px line。
struct MainWindowView: View {
    /// 取色走单例（本视图自身读环境拿不到注入值；子视图经 \.palette 注入获得）
    private var p: ThemePalette { theme.palette }
    @ObservedObject private var theme = ThemeManager.shared
    @StateObject private var store = SessionStore()
    @StateObject private var bookmarksStore = BookmarkStore()
    @State private var showSettings = false
    @State private var showManager = false
    // SFTP（M2）：传输队列 + 各会话的远程浏览器 + 面板开关
    @StateObject private var transfers = TransferQueue()
    @State private var sftpStores: [UUID: SftpStore] = [:]
    /// 遥测仓库（M-T3，按窗格 id 索引；创建点在事件回调上下文，契约 8）
    @State private var telemetryStores: [UUID: TelemetryStore] = [:]
    // 隧道（M3）
    @StateObject private var tunnelStore = TunnelStore()
    @State private var showTunnels = false
    // M5b 工具浮层
    @StateObject private var quickCommands = QuickCommandStore()
    @State private var showQuickCommands = false
    @State private var showBroadcast = false
    /// 「新建主机」入口打开管理器时直接进新建表单
    @State private var managerStartsNew = false
    /// 收缩分屏前的确认（M5a：多余窗格关闭会结束会话）
    @State private var pendingSplitPreset: SplitPreset?
    /// 分屏预设下拉展开态（自绘面板：系统 Menu 会把自定义 label 渲染成模板白字）
    @State private var showSplitMenu = false
    /// 传输浮窗 hover（浮窗打开时让终端让出命中，否则按钮点击被终端 NSView 吃掉）
    @State private var transferHovered = false
    /// 引导页「连接主机」的目标窗格（管理器选完书签后写回该槽位）
    private struct PaneTarget: Equatable {
        let tabID: UUID
        let slotID: UUID
    }
    @State private var pendingPaneTarget: PaneTarget?
    /// 重命名标签页弹窗（右键菜单入口）
    @State private var renameTabID: UUID?
    @State private var renameText = ""
    var body: some View {
        VStack(spacing: 0) {
            TitlebarView()
            HStack(spacing: 0) {
                RailView(target: railTarget, telemetry: railTelemetry) { showSettings = true }
                VStack(spacing: 0) {
                    TabbarView(
                        tabs: store.tabItems,
                        selectedID: $store.selectedTabID,
                        onOpenManager: { showManager = true },
                        onNewTab: {
                            // 新建钮：回 home 页（5.3）；清空全部会话才无 tab，
                            // 参考实现行为是聚焦 home 语义，这里关闭选中会话的入口在 tab 上
                            store.selectedTabID = nil
                        },
                        sftpAvailable: currentSshSession != nil,
                        sftpActive: currentTabShowsSftp && currentSshSession != nil,
                        onToggleSftp: {
                            // SFTP 页为每 tab 独立状态（新会话默认终端页，互不影响传输）
                            if let id = store.selectedTabID {
                                store.toggleSftp(tabID: id)
                                // SftpStore 必须在事件上下文创建：body 内写 @State 缓存会被
                                // SwiftUI 丢弃，导致每次求值重建新实例（面板跳回初始路径 /、
                                // 事件订阅被顶掉、列表等待者孤儿化挂死——传输后跳根目录的根因）
                                if let item = store.tabItems.first(where: { $0.id == id }),
                                   item.kind == "ssh", item.showsSftp,
                                   let session = item.session {
                                    _ = sftpStore(for: session)
                                }
                            }
                        },
                        tunnelAvailable: currentSshSession != nil,
                        onToggleTunnels: { showTunnels.toggle() },
                        splitAvailable: store.selectedTabID != nil,
                        splitMenuOpen: showSplitMenu,
                        onToggleSplitMenu: { showSplitMenu.toggle() },
                        onSelect: { store.selectedTabID = $0 },
                        onClose: { store.closeTab(id: $0) },
                        onRenameTab: { id in
                            renameText = store.tabItems.first(where: { $0.id == id })?.title ?? ""
                            renameTabID = id
                        },
                        onMoveTab: { store.moveTab($0, to: $1) }
                    )
                    content
                }
            }
        }
        .background(p.ink0.ignoresSafeArea())
        .background(WindowConfigurator())
        // 主题切换 0.18s 全窗口过渡（7 章）
        .animation(p.themeAnimation, value: theme.kind)
        // 设置抽屉：右侧滑入 380px（方案 6 章；批③替换系统 sheet）
        .overlay(alignment: .trailing) {
            if showSettings {
                SettingsDrawer(onClose: { showSettings = false })
                    .transition(.move(edge: .trailing))
                    .zIndex(90)
            }
        }
        .animation(p.menuAnimation, value: showSettings)
        .overlay {
            // 连接管理器：页面内遮罩浮层（5.5；非系统 sheet）
            if showManager {
                ManagerOverlay(
                    bookmarks: bookmarksStore,
                    startsNew: managerStartsNew,
                    onConnect: { cfg in
                        if let target = pendingPaneTarget {
                            store.connectPane(tabID: target.tabID, slotID: target.slotID, config: cfg)
                            pendingPaneTarget = nil
                        } else {
                            store.newSession(cfg)
                        }
                    },
                    onClose: {
                        showManager = false
                        managerStartsNew = false
                        pendingPaneTarget = nil
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(100)
            }
        }
        .animation(p.menuAnimation, value: showManager)
        // 隧道面板（M3：遮罩浮层，需选中 SSH 会话）
        .overlay {
            if showTunnels, let session = currentSshSession {
                TunnelPanelView(store: tunnelStore, session: session, onClose: {
                    showTunnels = false
                })
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(95)
            }
        }
        .animation(p.menuAnimation, value: showTunnels)
        // 传输浮窗（M2：右下角，活动任务或完成态停留条目存在时展示）
        .overlay(alignment: .bottomTrailing) {
            if !transfers.visibleItems.isEmpty {
                TransferFloatView(queue: transfers, onHoverChange: { transferHovered = $0 })
                    .zIndex(150)
            }
        }
        // M5b：快速命令面板 / 批量输入（广播）
        .overlay {
            if showQuickCommands {
                QuickCommandPanel(store: quickCommands, broadcast: false, onSend: { cmd in
                    sendToFocused(cmd)
                }, onClose: { showQuickCommands = false })
                .zIndex(120)
            }
            if showBroadcast {
                BroadcastInputSheet(paneCount: currentTabPanes, onSend: { text in
                    broadcastToPanes(text)
                }, onClose: { showBroadcast = false })
                .zIndex(120)
            }
        }
        .animation(p.menuAnimation, value: showQuickCommands)
        .animation(p.menuAnimation, value: showBroadcast)

        // 分屏预设收缩确认（M5a：多余窗格关闭前确认；红色标记被关窗格）
        .overlay {
            if let preset = pendingSplitPreset,
               let id = store.selectedTabID,
               let item = store.tabItems.first(where: { $0.id == id }) {
                SplitCloseConfirmLayer(
                    preset: preset,
                    layout: item.layout,
                    paneCount: item.panes.count,
                    onCancel: { pendingSplitPreset = nil },
                    onConfirm: {
                        store.applyPreset(preset, to: item)
                        pendingSplitPreset = nil
                    })
                .zIndex(180)
            }
        }
        .animation(p.menuAnimation, value: pendingSplitPreset != nil)

        // 重命名标签页弹窗（右键菜单入口）
        .overlay {
            if let tabID = renameTabID {
                SquallModal(title: L10n.t("tab.renameTitle"), width: 360,
                            onDismiss: { renameTabID = nil }) {
                    VStack(alignment: .leading, spacing: 14) {
                        SquallTextField(placeholder: L10n.t("tab.renameHint"), text: $renameText)
                        ModalButtonRow(
                            cancelTitle: L10n.t("common.cancel"),
                            onCancel: { renameTabID = nil },
                            confirmTitle: L10n.t("common.save"),
                            confirmDisabled: renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            onConfirm: {
                                store.renameTab(id: tabID, title: renameText)
                                renameTabID = nil
                            })
                    }
                }
                .zIndex(185)
            }
        }
        .animation(p.menuAnimation, value: renameTabID != nil)

        // 分屏预设下拉（M5a）：自绘面板锚在 tabbar 下方
        .overlay {
            if showSplitMenu {
                ZStack(alignment: .topTrailing) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showSplitMenu = false }
                    GeometryReader { geo in
                        // 右对齐 16pt；窗口窄到装不下时整体左移（不溢出右边界）
                        let panelWidth: CGFloat = 248
                        let leading = max(8, geo.size.width - panelWidth - 16)
                        SplitPresetPicker(currentLayout: currentSplitLayout) { preset in
                            showSplitMenu = false
                            requestSplit(preset)
                        }
                        .padding(.top, LayoutMetrics.titlebarHeight + LayoutMetrics.tabbarHeight + 6)
                        .padding(.leading, leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .zIndex(170)
            }
        }
        .animation(p.menuAnimation, value: showSplitMenu)
        // 遥测调度（M-T3）：焦点切换 / tab 增删 / 会话相位变化 → 重算 start/stop
        .onChange(of: store.selectedTabID) { _ in
            showSplitMenu = false
            syncTelemetry()
        }
        .onChange(of: store.sessionStates) { _ in syncTelemetry() }
        .onChange(of: store.sessionMetas) { _ in syncTelemetry() }
        .onChange(of: focusedPaneKey) { _ in syncTelemetry() }
        // SFTP 缓存剪枝：会话换掉（断线重连）或窗格关闭后，旧 store 必须释放
        .onChange(of: store.tabItems.map(\.id)) { _ in pruneSftpStores() }
        .onChange(of: store.sessionStates) { _ in pruneSftpStores() }
        // 全局 toast 层（5.9）：最高层级
        .overlay {
            ToastOverlay()
                .zIndex(200)
        }
        // 主题注入：必须挂在修饰链最外层。后面挂的 overlay 子树（管理器/设置抽屉/浮窗等）
        // 与上方链路是兄弟子树，注入挂在中途时它们继承不到、落到默认亮色（曾致暗色主题下管理器整块亮色）
        .environment(\.palette, theme.palette)
    }

    /// 隧道事件泵登记（会话 id -> pump 任务）
    @State private var tunnelPumps: Set<UUID> = []

    private func pumpTunnelEvents(for session: TerminalSession) {
        guard !tunnelPumps.contains(session.id) else { return }
        tunnelPumps.insert(session.id)
        let store = tunnelStore
        Task { @MainActor in
            let stream = await session.subscribeTunnelEvents()
            for await event in stream {
                if event.type == "tunnel_state" {
                    store.handleEvent(event.payload, session: session)
                }
            }
            store.clearRuns(of: session)
        }
    }

    /// 当前 tab 窗格数（广播输入用）
    private var currentTabPanes: Int {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return 0 }
        return item.panes.compactMap(\.session).count
    }

    /// 命令发送到焦点窗格（M5b 快速命令）
    private func sendToFocused(_ text: String) {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              item.focusedPane < item.panes.count,
              let session = item.panes[item.focusedPane].session else { return }
        try? session.write(Data((text + "\n").utf8))
    }

    /// 广播输入：发送到当前 tab 全部窗格
    private func broadcastToPanes(_ text: String) {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return }
        for session in item.panes.compactMap(\.session) {
            try? session.write(Data(text.utf8))
        }
    }

    /// 当前选中的 SSH 会话（SFTP 面板宿主）
    private var currentSshSession: TerminalSession? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return nil }
        var candidates: [TerminalSession] = []
        if item.focusedPane < item.panes.count, let s = item.panes[item.focusedPane].session {
            candidates.append(s)
        }
        candidates.append(contentsOf: item.panes.compactMap(\.session))
        for session in candidates where store.sessionMetas[session.id]?.isLocal == false {
            pumpTunnelEvents(for: session)
            return session
        }
        return nil
    }

    /// 当前选中 tab 的 SFTP 页开关状态（每 tab 独立）
    private var currentTabShowsSftp: Bool {
        guard let id = store.selectedTabID else { return false }
        return store.tabItems.first { $0.id == id }?.showsSftp ?? false
    }

    /// 遥测侧栏 TARGET（M-T1）：跟随激活 tab 焦点窗格；无激活/无会话 → nil（占位态）
    private var railTarget: RailTarget? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              item.focusedPane < item.panes.count else { return nil }
        guard let pane = item.panes[item.focusedPane].session else { return nil }
        guard let identity = store.sessionMetas[pane.id] else { return nil }
        let phase: RailTarget.Phase
        switch store.sessionStates[pane.id] {
        case .connecting: phase = .connecting
        case .closed: phase = .closed
        default: phase = .connected
        }
        return RailTarget(username: identity.username, host: identity.host,
                          port: identity.port, isLocal: identity.isLocal,
                          hopCount: identity.hopCount, phase: phase)
    }

    /// 遥测 TREND（M-T3）：焦点窗格是 SSH 会话 → 对应仓库（懒创建）；否则 nil（区块隐藏）
    private var railTelemetry: TelemetryStore? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              item.focusedPane < item.panes.count else { return nil }
        guard let pane = item.panes[item.focusedPane].session else { return nil }
        // kind 判定走 sessionMetas.isLocal（TerminalSession 无 kind 成员；身份随注册时落库）
        guard store.sessionMetas[pane.id]?.isLocal == false else { return nil }
        return telemetryStores[pane.id]
    }

    /// 采样调度（事件回调上下文；契约 8：TelemetryStore 懒创建在这里而非 body）：
    /// 激活 SSH 窗格 startIfNeeded；其余全部 stop（后台不采）。焦点切换/关 tab 均触发
    private func syncTelemetry() {
        var activePaneID: UUID?
        if let id = store.selectedTabID,
           let item = store.tabItems.first(where: { $0.id == id }),
           item.focusedPane < item.panes.count {
            if let pane = item.panes[item.focusedPane].session {
                // 仅 connected 相位启动：connecting 阶段 Rust 侧 ssh 传输尚未挂接，
                // 会被误判「本地会话」而永久降级（2026-11-10 真机定位）
                if store.sessionMetas[pane.id]?.isLocal == false,
                   store.sessionStates[pane.id] == .connected {
                    activePaneID = pane.id
                }
            }
        }
        // 后台不采 + 已注销窗格清理（spec §6.4；曾只 stop 不删，store 连同
        // TerminalSession 强引用滞留累积，review P1）
        let livePaneIDs = Set(store.tabItems.flatMap(\.panes).compactMap(\.session).map(\.id))
        telemetryStores = telemetryStores.filter { sid, telemetry in
            if sid == activePaneID { return true }
            if !livePaneIDs.contains(sid) { telemetry.stop(); return false }   // 窗格已关：停后移除
            telemetry.stop()
            return true
        }
        if let activePaneID {
            let pane = store.tabItems
                .first(where: { $0.id == store.selectedTabID })?
                .panes.compactMap(\.session).first(where: { $0.id == activePaneID })
            if let pane {
                let store = telemetryStores[activePaneID] ?? {
                    let t = TelemetryStore(session: pane)
                    telemetryStores[activePaneID] = t
                    return t
                }()
                store.startIfNeeded()
            }
        }
    }
    /// SFTP 缓存清理：按存活会话 id 剪掉死条目（断线/重连会换会话 id）。
    /// store 强引用 TerminalSession 与其 C 句柄，不清会累积（契约 8：必须在事件回调上下文执行）
    private func pruneSftpStores() {
        let liveIDs = Set(store.tabItems.flatMap(\.panes).compactMap(\.session).map(\.id))
        sftpStores = sftpStores.filter { liveIDs.contains($0.key) }
        // 断线重连换了会话 id：停在 SFTP 页的 tab 必须重建 store，
        // 否则该页只剩空背景（面板创建只发生在切换按钮的回调里）
        store.pruneClosedMarks()
        for item in store.tabItems where item.showsSftp {
            for session in item.panes.compactMap(\.session) where sftpStores[session.id] == nil {
                _ = sftpStore(for: session)
            }
        }
    }

    /// 焦点窗格键（tab + 窗格索引）：变化时重算遥测 start/stop
    private var focusedPaneKey: String? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return nil }
        return "\(id.uuidString)/\(item.focusedPane)"
    }

    /// 分屏预设入口：收缩窗格先确认（多余窗格关闭会结束会话）
    private func requestSplit(_ preset: SplitPreset) {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return }
        if preset.paneCount < item.panes.count {
            pendingSplitPreset = preset
        } else {
            store.applyPreset(preset, to: item)
        }
    }

    /// 当前选中 tab 的布局树（预设选择器判定「当前布局」用；无选中回单窗格）
    private var currentSplitLayout: SplitNode {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return .pane(0) }
        return item.layout
    }
    /// 指定会话的 SFTP 浏览器（懒创建缓存；面板随 tab 保活，切 tab/新连接不销毁）
    private func sftpStore(for session: TerminalSession) -> SftpStore {
        if let cached = sftpStores[session.id] { return cached }
        let store = SftpStore(session: session, transfers: transfers)
        sftpStores[session.id] = store
        return store
    }

    // MARK: 内容区：无会话 → home 页；有会话 → 全部终端保活叠放（切换不丢缓冲）

    @ViewBuilder
    /// 首页内容（无会话铺满内容区；有存活会话点 + 时叠加在保活面板之上）
    private var homePage: some View {
        HomeView(
            bookmarks: bookmarksStore,
            onConnectBookmark: { bookmark in
                var cfg = bookmarksStore.config(for: bookmark)
                SettingsStore.shared.apply(to: &cfg)
                store.newSession(cfg)
            },
            onQuickConnect: { target in
                // 快速连接直连：密码留空，认证提示经 auth_prompt 事件弹层
                var cfg = SessionConfigSwift.ssh(
                    host: target.host,
                    port: target.port,
                    username: target.username ?? NSUserName(),
                    password: "")
                SettingsStore.shared.apply(to: &cfg)
                store.newSession(cfg)
            },
            onOpenManager: { showManager = true },
            onNewHost: {
                managerStartsNew = true
                showManager = true
            },
            onLocalSession: { store.newLocalSession() }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        if store.tabItems.isEmpty {
            homePage
        } else {
            ZStack {
                // 全部会话保活：非选中仅隐藏（opacity 0 + 禁交互），切回不重建、缓冲不丢；
                // SFTP 页同为每 tab 独立面板：打开过即随 tab 保活，切 tab/新连接不销毁
                // （此前全局单面板 + .id(session) 在切换选中 tab 时整体销毁重建，会中断进行中的传输）
                ForEach(store.tabItems) { item in
                    ZStack {
                        splitPane(item)
                            .opacity(item.id == store.selectedTabID && !item.showsSftp ? 1 : 0)
                            .allowsHitTesting(item.id == store.selectedTabID && !item.showsSftp)
                            .accessibilityHidden(!(item.id == store.selectedTabID && !item.showsSftp))
                        // 面板只读缓存里的 store（创建只发生在切换按钮的事件上下文）；
                        // 打开过即随 tab 保活，切回终端页不销毁（传输不中断）
                        if item.kind == "ssh", let session = item.session,
                           let sftp = sftpStores[session.id] {
                            SftpPanelView(store: sftp, transfers: transfers, editor: sftp.editor)
                                .opacity(item.id == store.selectedTabID && item.showsSftp ? 1 : 0)
                                .allowsHitTesting(item.id == store.selectedTabID && item.showsSftp)
                                .accessibilityHidden(!(item.id == store.selectedTabID && item.showsSftp))
                        }
                    }
                    .offset(y: item.id == store.selectedTabID ? 0 : 4)
                    .allowsHitTesting(item.id == store.selectedTabID)
                    .accessibilityHidden(item.id != store.selectedTabID)
                }
                // 有存活会话时点 + 回首页：HomeView 叠加呈现（面板不销毁，缓冲不丢）；
                // 此前 nil 选中会让全部面板 opacity 0，只剩 termBg 空屏
                if store.selectedTabID == nil {
                    homePage
                        .background(p.ink0.ignoresSafeArea())
                }
            }
            .background(p.termBg.ignoresSafeArea())
            .animation(p.contentAnimation, value: store.selectedTabID)
        }
    }

    /// 分屏窗格渲染（M5a：布局树 + 焦点环）
    private func splitPane(_ item: SessionStore.TabItem) -> some View {
        SplitLayoutView(node: item.layout, paneKey: { idx in
            idx < item.panes.count ? item.panes[idx].id.uuidString : "pane-\(idx)"
        }, onRatio: { path, ratio in
            store.setRatio(path: path, ratio: ratio, in: item)
        }, pane: { paneIdx in
                if paneIdx < item.panes.count {
                    let slot = item.panes[paneIdx]
                    PaneCloseChrome(showsClose: item.panes.count > 1,
                                    onClose: { store.closeSlot(tabID: item.id, slotID: slot.id) }) {
                        if let session = slot.session {
                            TerminalTabView(
                                session: session,
                                title: paneIdx == 0 ? item.title : "",
                                // 断线/退出回空窗格引导页（槽位保留）；显式 × 才关窗格
                                onClose: { store.endPaneSession(session) },
                                store: store,
                                slotID: slot.id,
                                // 配置以槽位为准（connectPane 已随槽位留存），tab 级字段仅兼容旧数据
                                reconnectConfig: slot.reconnectConfig ?? item.reconnectConfig,
                                focused: paneIdx == item.focusedPane,
                                onFocus: { store.focusPane(session) },
                                onOpenQuickCommands: { showQuickCommands = true },
                                onOpenBroadcast: { showBroadcast = true },
                                floatingLayerActive: showSettings || showManager || showTunnels
                                    || showQuickCommands || showBroadcast || showSplitMenu
                                    || transferHovered
                                    || pendingSplitPreset != nil
                                    || renameTabID != nil
                            )
                            .id(session.id)
                        } else {
                            PaneGuideView(
                                onLocal: {
                                    store.focusSlot(tabID: item.id, slotID: slot.id)
                                    store.connectPane(tabID: item.id, slotID: slot.id,
                                                      config: SessionConfigSwift.local())
                                },
                                onConnectHost: {
                                    store.focusSlot(tabID: item.id, slotID: slot.id)
                                    pendingPaneTarget = PaneTarget(tabID: item.id, slotID: slot.id)
                                    managerStartsNew = false
                                    showManager = true
                                }
                            )
                            .onTapGesture {
                                store.focusSlot(tabID: item.id, slotID: slot.id)
                            }
                        }
                    }
                    // 重连覆盖层：挂在窗格容器层（键 = 槽位 id），不能放进被 .id(session.id) 重建的子树
                    .overlay {
                        if let phase = store.reconnectStates[slot.id] {
                            ReconnectOverlay(
                                phase: phase,
                                onRetry: { store.retryReconnectNow(slotID: slot.id) },
                                onCancel: {
                                    store.cancelReconnect(slotID: slot.id)
                                    if let session = slot.session { store.endPaneSession(session) }
                                }
                            )
                            .padding(24)
                        }
                    }
                    .padding(LayoutMetrics.terminalPadding)
                } else {
                    Color.clear
                }
        })
        .id(item.id)
    }


}
/// 分屏窗格关闭钮（M5a：多窗格时右上角常显 ×；仅关该窗格并降级布局）
struct PaneCloseChrome<Content: View>: View {
    @Environment(\.palette) private var p
    let showsClose: Bool
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var btnHover = false

    var body: some View {
        content()
            .overlay(alignment: .topTrailing) {
                if showsClose {
                    Button {
                        onClose()
                    } label: {
                        Text("×")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(btnHover ? p.alert : p.fog)
                            .frame(width: 20, height: 20)
                            .background(Capsule().fill(p.ink2))
                            .overlay(Capsule().stroke(btnHover ? p.alert : p.line, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { btnHover = $0 }
                    .animation(p.hoverAnimation, value: btnHover)
                    .padding(8)
                    .accessibilityLabel(Text(L10n.t("common.close")))
                }
            }
    }
}


// MARK: - NSWindow 配置（4 章：原生红黄绿保留，标题栏透明 + 全尺寸内容）

struct WindowConfigurator: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true   // 标题栏透明
            window.titleVisibility = .hidden           // 系统标题文字不画
            window.styleMask.insert(.fullSizeContentView) // 内容延伸到标题栏区
            // 背景拖拽关闭：开启时 AppKit 会把终端内拖选/分隔条拖动抢成整窗拖动
            // （全屏无窗口可拖所以正常，窗口模式必现）。标题栏拖拽由 WindowDragArea 接管
            window.isMovableByWindowBackground = false
            window.backgroundColor = .clear
            // 绿钮恢复可用：拦截系统 zoom（透明标题栏 + fullSizeContentView 下会算出空 frame
            // 导致窗口消失），动作改为原生全屏切换，与 Ctrl+Cmd+F 完全等价
            if let zoomButton = window.standardWindowButton(.zoomButton) {
                zoomButton.isEnabled = true
                zoomButton.target = context.coordinator
                zoomButton.action = #selector(Coordinator.enterFullScreen(_:))
            }
            // 历史遗留的过小窗口尺寸（zoom bug 时代的 autosave 残留）只救一次：
            // UserDefaults 标记防止每次启动都劫持用户合法的小窗口偏好（review P1-1）
            let bumpKey = "didBumpLegacyWindowFrame"
            if !UserDefaults.standard.bool(forKey: bumpKey) {
                UserDefaults.standard.set(true, forKey: bumpKey)
                if window.frame.width < LayoutMetrics.windowMinWidth + 100
                    || window.frame.height < LayoutMetrics.windowMinHeight + 40 {
                    window.setContentSize(NSSize(width: LayoutMetrics.windowDefaultWidth,
                                                 height: LayoutMetrics.windowDefaultHeight))
                    window.center()
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    /// 绿钮动作：直接切原生全屏（不用系统 zoom 的 bestFrame 计算，规避空 frame 崩坏）
    final class Coordinator: NSObject {
        @objc func enterFullScreen(_ sender: Any?) {
            guard let button = sender as? NSButton, let window = button.window else { return }
            window.toggleFullScreen(nil)
        }
    }
}

// MARK: - 连接管理器占位（批②实现 5.5 弹窗本体）

// MARK: - 管理器遮罩浮层（5.5：遮罩 scrim + 居中弹窗；点遮罩/Esc 关闭）

struct ManagerOverlay: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let startsNew: Bool
    let onConnect: (SessionConfigSwift) -> Void
    let onClose: () -> Void

    /// 删除二次确认（树行 × → 全窗口模态）
    @State private var confirmDelete: DeleteRequest?

    var body: some View {
        ZStack {
            // 遮罩 rgba(5,8,13,0.45)，点击关闭
            Rectangle()
                .fill(p.scrim)
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)

            ConnectionManagerView(
                bookmarks: bookmarks,
                onConnect: { cfg in
                    onConnect(cfg)
                    onClose()
                },
                startInNewMode: startsNew,
                onDeleteRequest: { confirmDelete = $0 }
            )
        }
        // Esc 关闭（5.10 交互底线：Esc 关弹窗）
        .background {
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .overlay {
            // 删除二次确认（全窗口遮罩；书签 / 含连接的文件夹）
            if let req = confirmDelete {
                SquallModal(title: L10n.t("mgr.delete.confirm"), width: 420, onDismiss: { confirmDelete = nil }) {
                    VStack(alignment: .leading, spacing: 12) {
                        switch req {
                        case .bookmark(let b):
                            Text(String(format: L10n.t("mgr.delete.host"), b.title.isEmpty ? b.host : b.title))
                                .font(.system(size: 12.5))
                                .foregroundStyle(p.fog)
                        case .folder(let name, let count):
                            Text(String(format: L10n.t("mgr.delete.folder"), name, count))
                                .font(.system(size: 12.5))
                                .foregroundStyle(p.fog)
                        }
                        ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                                       onCancel: { confirmDelete = nil },
                                       confirmTitle: L10n.t("common.delete"),
                                       confirmDanger: true,
                                       onConfirm: {
                                           switch req {
                                           case .bookmark(let b):
                                               bookmarks.delete(b)
                                           case .folder(let name, _):
                                               bookmarks.deleteFolderCascade(name)
                                           }
                                           confirmDelete = nil
                                       })
                    }
                }
                .zIndex(110)
            }
        }
    }
}
