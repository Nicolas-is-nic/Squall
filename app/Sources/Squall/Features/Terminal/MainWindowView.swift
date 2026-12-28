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
    @State private var showWorkspaces = false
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
    /// 快速命令侧栏开合（1.3.0 条目四 D5：窗口级，不跨启动记忆——
    /// 真机反馈「连上主机侧栏自动弹出」后改为每次启动默认关闭）
    @State private var quickSidebarOpen = false
    /// 侧栏广播模式（命令发当前 tab 全窗格）
    @State private var quickCmdBroadcast = false
    /// 快速命令编辑弹窗（窗口级挂载：侧栏仅 300px 宽，弹窗在侧栏内居中会向右溢出被窗口裁掉）
    @State private var cmdEditorOpen = false
    @State private var cmdEditing: QuickCommand?
    @State private var cmdPresetFolder: UUID?
    /// 文件夹名称弹窗（nil=新建）
    @State private var folderEditorOpen = false
    @State private var folderEditing: QuickCommandFolder?
    /// 删除文件夹确认
    @State private var folderDeleting: QuickCommandFolder?
    @State private var showBroadcast = false
    /// 「新建主机」入口打开管理器时直接进新建表单
    @State private var managerStartsNew = false
    /// 收缩分屏前的确认（M5a：多余窗格关闭会结束会话）
    @State private var pendingSplitPreset: SplitPreset?
    /// 分屏预设下拉展开态（自绘面板：系统 Menu 会把自定义 label 渲染成模板白字）
    @Environment(\.colorScheme) private var systemScheme
    @State private var showThemeMenu = false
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
    /// 当前实际显示主机确认/交互认证弹窗的槽位（R03：提示期间重连卡片让位，结束后恢复）
    @State private var promptVisibleSlots: Set<UUID> = []
    /// 窗格过小时提升到窗口级承载的提示（键 = 槽位 id，保留原槽位/会话/提示 ID）
    @State private var windowPrompts: [UUID: WindowPromptPayload] = [:]
    /// 克隆确认层挂起的 tab（1.3.0 条目三；多窗格标签克隆前确认）
    @State private var cloneTabID: UUID?
    @State private var renameText = ""
    private var windowContent: some View {
        VStack(spacing: 0) {
            TitlebarView()
            HStack(spacing: 0) {
                RailView(target: railTarget, telemetry: railTelemetry, onOpenWorkspaces: {
                    guard !hasBlockingFloatingOverlay, windowPrompts.isEmpty else { return }
                    showWorkspaces = true
                }, onOpenSettings: { showSettings = true })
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
                        sftpAvailable: currentSftpSession != nil || currentTabShowsSftp,
                        sftpActive: currentTabShowsSftp && currentSftpSession != nil,
                        onToggleSftp: {
                            // SFTP 页为每 tab 独立状态（新会话默认终端页，互不影响传输）
                            if let id = store.selectedTabID {
                                store.toggleSftp(tabID: id)
                                // SftpStore 必须在事件上下文创建：body 内写 @State 缓存会被
                                // SwiftUI 丢弃，导致每次求值重建新实例（面板跳回初始路径 /、
                                // 事件订阅被顶掉、列表等待者孤儿化挂死——传输后跳根目录的根因）
                                if let item = store.tabItems.first(where: { $0.id == id }),
                                   item.showsSftp,
                                   let session = store.sftpSession(for: item) {
                                    _ = sftpStore(for: session)
                                }
                            }
                        },
                        tunnelAvailable: currentSshSession != nil,
                        onToggleTunnels: { showTunnels.toggle() },
                        splitAvailable: store.selectedTabID != nil,
                        splitMenuOpen: showSplitMenu,
                        onToggleSplitMenu: { showSplitMenu.toggle() },
                        showThemeMenu: $showThemeMenu,
                        themeMenuBlocked: hasBlockingFloatingOverlay && !showThemeMenu,
                        quickCommandsAvailable: currentTabShowsTerminal,
                        quickCommandsActive: quickSidebarOpen && currentTabShowsTerminal,
                        onToggleQuickCommands: { toggleQuickSidebar() },
                        onSelect: { store.selectedTabID = $0 },
                        onClose: { store.closeTab(id: $0) },
                        onRenameTab: { id in
                            // 浮层互斥：克隆确认/收缩确认打开时不叠开重命名
                            guard cloneTabID == nil, pendingSplitPreset == nil else { return }
                            renameText = store.tabItems.first(where: { $0.id == id })?.title ?? ""
                            renameTabID = id
                        },
                        onCloneTab: { id in requestClone(tabID: id) },
                        canCloneTab: { id in
                            // 聚焦窗格有活动会话才可克隆（空槽/断线槽置灰）
                            guard let item = store.tabItems.first(where: { $0.id == id }),
                                  item.panes.indices.contains(item.focusedPane) else { return false }
                            return item.panes[item.focusedPane].session != nil
                        },
                        onMoveTab: { store.moveTab($0, to: $1) }
                    )
                    content
                }
            }
        }
    }

    private var windowWithPanels: some View {
        windowContent
        .background(p.ink0.ignoresSafeArea())
        .background(WindowConfigurator())
        // 主题切换 0.18s 全窗口过渡（7 章）
        // RECENT 真实化：session_opened 成功回填书签连接时间（含断线重连成功）
        .onAppear {
            theme.updateSystem(systemScheme)
            store.onBookmarkConnected = { bookmarksStore.markConnected(bookmarkID: $0) }
            // 快速命令库与书签同库同队列（建表在 BookmarkStore.init）
            quickCommands.attach(database: bookmarksStore.database)
        }
        .onChange(of: systemScheme) { theme.updateSystem($0) }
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
                GeometryReader { geo in
                    ManagerOverlay(
                        bookmarks: bookmarksStore,
                        startsNew: managerStartsNew,
                        maxHeight: max(320, geo.size.height - 96),
                        onConnect: { cfg, bookmarkID in
                            if let target = pendingPaneTarget {
                                store.connectPane(tabID: target.tabID, slotID: target.slotID, config: cfg,
                                                  bookmarkID: bookmarkID)
                                pendingPaneTarget = nil
                            } else {
                                store.newSession(cfg, bookmarkID: bookmarkID)
                            }
                        },
                        onClose: {
                            showManager = false
                            managerStartsNew = false
                            pendingPaneTarget = nil
                        }
                    )
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(100)
            }
        }
        .animation(p.menuAnimation, value: showManager)
        // 隧道面板（M3：遮罩浮层，需选中 SSH 会话）
        .overlay {
            if showTunnels, let session = currentSshSession {
                TunnelPanelView(store: tunnelStore, session: session, sessionLabel: { s in
                    if let meta = store.sessionMetas[s.id] {
                        return meta.isLocal ? L10n.t("rail.local")
                            : "\(meta.username)@\(meta.host):\(meta.port)"
                    }
                    return String(s.id.uuidString.prefix(8))
                }, onClose: {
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
        // M5b：批量输入（广播）
        .overlay {
            if showBroadcast {
                BroadcastInputSheet(paneCount: currentTabPanes, onSend: { text in
                    broadcastToPanes(text)
                }, onClose: { showBroadcast = false })
                .zIndex(120)
            }
        }
        .animation(p.menuAnimation, value: showBroadcast)

        // 窗口级认证/主机确认（窗格空间不足时承载；保留原槽位、会话与提示 ID）
        .overlay {
            if let payload = activeWindowPrompt {
                WindowPromptView(payload: payload, onEsc: {
                    if canEscWindowPrompt(payload) { payload.onDismiss() }
                })
                .id(payload.id)
                .zIndex(199)
            }
        }
        .animation(p.menuAnimation, value: activeWindowPrompt?.id)

        // 分屏预设收缩确认（M5a：多余窗格关闭前确认；红色标记被关窗格）
        .overlay {
            if let preset = pendingSplitPreset,
               let id = store.selectedTabID,
               let item = store.tabItems.first(where: { $0.id == id }) {
                SplitCloseConfirmLayer(
                    preset: preset,
                    layout: item.layout,
                    paneCount: item.panes.count,
                    trailingInset: quickSidebarInset,
                    onCancel: { pendingSplitPreset = nil },
                    onConfirm: {
                        store.applyPreset(preset, to: item)
                        pendingSplitPreset = nil
                    })
                .zIndex(180)
            }
        }
        .animation(p.menuAnimation, value: pendingSplitPreset != nil)
    }

    var body: some View {
        windowWithPanels
        .overlay {
            if showWorkspaces {
                WorkspaceDialog(sessions: store, bookmarks: bookmarksStore, onDismiss: { showWorkspaces = false })
            }
        }
        // 重命名标签页弹窗（右键菜单入口）
        .overlay {
            if let tabID = renameTabID {
                SquallModal(title: L10n.t("tab.renameTitle"), width: 360,
                            onDismiss: { renameTabID = nil }) {
                    VStack(alignment: .leading, spacing: 14) {
                        SquallTextField(placeholder: L10n.t("tab.renameHint"), text: $renameText,
                                        focusOnAppear: true)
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
        // 标签克隆确认层（多窗格）：聚焦窗格 signal 绿标记（1.3.0 条目三；zIndex 190 高于重命名 185）
        .overlay {
            if let tabID = cloneTabID,
               let item = store.tabItems.first(where: { $0.id == tabID }),
               item.panes.indices.contains(item.focusedPane) {
                CloneConfirmLayer(
                    layout: item.layout,
                    focusedPane: item.focusedPane,
                    hostLabel: item.panes[item.focusedPane].reconnectConfig?.ssh?.host ?? item.title,
                    trailingInset: quickSidebarInset,
                    onCancel: { cloneTabID = nil },
                    onConfirm: { performClone(tabID: tabID) }
                )
                .zIndex(190)
            }
        }
        .animation(p.menuAnimation, value: cloneTabID != nil)
        // 快速命令编辑/文件夹弹窗（1.3.0 真机修正）：侧栏仅 300px 宽，
        // 弹窗在侧栏内居中会向右溢出被窗口边界裁掉，故统一提升到窗口级 overlay
        .overlay {
            if cmdEditorOpen {
                SquallModal(title: cmdEditing == nil
                            ? L10n.t("quickcmd.newCmdTitle")
                            : L10n.t("quickcmd.editCmdTitle"),
                            width: 380,
                            onDismiss: { closeCmdEditor() }) {
                    CommandEditorContent(
                        store: quickCommands,
                        editing: cmdEditing,
                        presetFolder: cmdPresetFolder,
                        onCancel: { closeCmdEditor() },
                        onSave: { name, command, folderId, appendNL in
                            if var item = cmdEditing {
                                item.name = name
                                item.command = command
                                item.folderId = folderId
                                item.appendNL = appendNL
                                quickCommands.update(item)
                            } else {
                                quickCommands.add(name: name, command: command,
                                                  folderId: folderId, appendNL: appendNL)
                            }
                            closeCmdEditor()
                        })
                }
                .zIndex(195)
            }
            if folderEditorOpen {
                SquallModal(title: folderEditing == nil
                            ? L10n.t("quickcmd.addFolder")
                            : L10n.t("quickcmd.renameFolder"),
                            width: 340,
                            onDismiss: { closeFolderEditor() }) {
                    FolderEditorContent(
                        folder: folderEditing,
                        onCancel: { closeFolderEditor() },
                        onSave: { name in
                            if let folder = folderEditing {
                                quickCommands.renameFolder(folder, to: name)
                            } else {
                                quickCommands.addFolder(name)
                            }
                            closeFolderEditor()
                        })
                }
                .zIndex(195)
            }
            if let folder = folderDeleting {
                SquallModal(title: L10n.t("quickcmd.delFolderTitle"), width: 380,
                            onDismiss: { folderDeleting = nil }) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L10n.t("quickcmd.delFolderDesc", folder.name))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        ModalButtonRow(
                            cancelTitle: L10n.t("common.cancel"),
                            onCancel: { folderDeleting = nil },
                            confirmTitle: L10n.t("sftp.delete"),
                            confirmDanger: true,
                            onConfirm: {
                                quickCommands.removeFolder(folder)
                                folderDeleting = nil
                            }
                        )
                    }
                }
                .zIndex(195)
            }
        }
        .animation(p.menuAnimation, value: cmdEditorOpen)

        // 分屏预设下拉（M5a）：自绘面板锚在 tabbar 下方
        .overlay {
            if showSplitMenu {
                ZStack(alignment: .topTrailing) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showSplitMenu = false }
                    GeometryReader { geo in
                        // 右对齐保留 16pt；面板宽度与选择器内容共用同一尺寸，窗口窄到装不下时整体左移
                        let panelWidth = SplitPresetPicker.panelWidth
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
            showThemeMenu = false
            // 切换标签后恢复「当前窗格」，切回原标签不恢复旧广播
            quickCmdBroadcast = false
            syncTelemetry()
        }
        .onChange(of: store.sessionStates) { _ in syncTelemetry() }
        .onChange(of: store.sessionMetas) { _ in syncTelemetry() }
        .onChange(of: focusedPaneKey) { _ in
            syncTelemetry()
            pruneSftpStores()
        }
        // SFTP 缓存剪枝：会话换掉（断线重连）或窗格关闭后，旧 store 必须释放
        .onChange(of: store.sessions.map(\.id)) { _ in pruneSftpStores() }
        .onChange(of: store.sessionStates) { _ in pruneSftpStores() }
        // 全局 toast 层（5.9）：最高层级
        .overlay {
            ToastOverlay()
                .zIndex(200)
        }
        // 主题注入：必须挂在修饰链最外层。后面挂的 overlay 子树（管理器/设置抽屉/浮窗等）
        // 与上方链路是兄弟子树，注入挂在中途时它们继承不到、落到默认亮色（曾致暗色主题下管理器整块亮色）
        .environment(\.colorScheme, theme.kind == .dark ? .dark : .light)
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

    /// 槽位当前是否可接收快速命令：已连接且不在重连/认证等待中（空槽、建连、重连均不可发送）
    private func slotIsSendable(_ slot: SessionStore.PaneSlot) -> Bool {
        guard let session = slot.session else { return false }
        return store.sessionStates[session.id] == .connected
            && store.reconnectStates[slot.id] == nil
            && !promptVisibleSlots.contains(slot.id)
            && windowPrompts[slot.id] == nil
    }

    /// 当前标签聚焦窗格是否可发送
    private var focusedPaneSendable: Bool {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              item.panes.indices.contains(item.focusedPane) else { return false }
        return slotIsSendable(item.panes[item.focusedPane])
    }

    /// 当前标签可发送的已连接会话（本地与 SSH 均计入；广播范围与计数共用规则）
    private var currentBroadcastTargets: [TerminalSession] {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return [] }
        return item.panes.filter(slotIsSendable).compactMap(\.session)
    }

    private var currentBroadcastTargetCount: Int { currentBroadcastTargets.count }

    /// 当前标签是否处于终端页（首页/SFTP 页不可开合侧栏）
    private var currentTabShowsTerminal: Bool {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return false }
        return !item.showsSftp
    }

    /// 快速命令侧栏开合入口：工具栏、右键与侧栏关闭钮共用收口逻辑
    private func toggleQuickSidebar() {
        guard currentTabShowsTerminal else { return }
        if quickSidebarOpen {
            closeQuickSidebar()
        } else {
            quickSidebarOpen = true
        }
    }

    private func closeQuickSidebar() {
        quickSidebarOpen = false
        // 关闭侧栏后恢复「当前窗格」
        quickCmdBroadcast = false
    }

    /// 命令发送到焦点窗格（appendNL：发送后自动回车；1.3.0 快速命令行内勾选）
    /// 只发当前标签聚焦且已连接的会话；不可发送时静默不回落其他窗格
    private func sendToFocused(_ text: String, appendNL: Bool = true) {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              item.panes.indices.contains(item.focusedPane),
              slotIsSendable(item.panes[item.focusedPane]),
              let session = item.panes[item.focusedPane].session else { return }
        try? session.write(Data((text + (appendNL ? "\n" : "")).utf8))
    }

    /// 侧栏广播发送：只发当前标签已连接会话，点击时重新核对范围与目标
    private func sendBroadcastToConnected(_ text: String, appendNL: Bool = false) {
        let targets = currentBroadcastTargets
        guard !targets.isEmpty else { return }
        let payload = text + (appendNL ? "\n" : "")
        for session in targets {
            try? session.write(Data(payload.utf8))
        }
    }

    /// 广播输入浮层：发送到当前 tab 全部非空窗格（BroadcastInputSheet 预拼回车，appendNL 默认关）
    /// 独立入口保持原有范围与回车拼接逻辑，不受侧栏复位或筛选影响
    private func broadcastToPanes(_ text: String, appendNL: Bool = false) {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return }
        let payload = text + (appendNL ? "\n" : "")
        for session in item.panes.compactMap(\.session) {
            try? session.write(Data(payload.utf8))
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

    private var currentSftpSession: TerminalSession? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return nil }
        return store.sftpSession(for: item)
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
            if let session = store.sftpSession(for: item), sftpStores[session.id] == nil {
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
                do {
                    store.newSession(try bookmarksStore.config(for: bookmark), bookmarkID: bookmark.id)
                } catch {
                    ToastManager.shared.show(.error, error.localizedDescription)
                }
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
                        HStack(spacing: 0) {
                            // 分屏区必须显式填充剩余空间：GeometryReader 与固定宽侧栏同处 HStack 时，
                            // 不给 maxWidth 会让分屏区按全宽铺开、侧栏变成覆盖式（真机实测终端 frame 到 1270）
                            splitPane(item)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // 快速命令侧栏（1.3.0：挤压式停靠，绝不进分屏布局树——
                            // 契约 21 三处共用几何零改动；SFTP 页随终端同 opacity 隐藏）
                            if quickSidebarOpen {
                                QuickCommandSidebar(
                                    store: quickCommands,
                                    broadcast: quickCmdBroadcast,
                                    broadcastTargetCount: currentBroadcastTargetCount,
                                    sendDisabled: quickCmdBroadcast
                                        ? currentBroadcastTargetCount == 0
                                        : !focusedPaneSendable,
                                    onSend: { cmd, nl in
                                        if quickCmdBroadcast {
                                            sendBroadcastToConnected(cmd, appendNL: nl)
                                        } else {
                                            sendToFocused(cmd, appendNL: nl)
                                        }
                                    },
                                    onSetBroadcast: { quickCmdBroadcast = $0 },
                                    onClose: { closeQuickSidebar() },
                                    onEditCommand: { cmd, folderID in
                                        cmdEditing = cmd
                                        cmdPresetFolder = folderID
                                        cmdEditorOpen = true
                                    },
                                    onEditFolder: { folder in
                                        folderEditing = folder
                                        folderEditorOpen = true
                                    },
                                    onDeleteFolder: { folderDeleting = $0 })
                                    // 固定宽不参与压缩（水平方向 fixedSize），保证真实挤占而非被分屏区覆盖
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(1)
                                    .transition(.move(edge: .trailing))
                            }
                        }
                            .opacity(item.id == store.selectedTabID && !item.showsSftp ? 1 : 0)
                            .allowsHitTesting(item.id == store.selectedTabID && !item.showsSftp)
                            .accessibilityHidden(!(item.id == store.selectedTabID && !item.showsSftp))
                        // 面板只读缓存里的 store（创建只发生在切换按钮的事件上下文）；
                        // 按会话保留已打开的面板，切换分屏时保留原选区和后台刷新标记。
                        ForEach(item.panes.compactMap(\.session), id: \.id) { session in
                            if let sftp = sftpStores[session.id] {
                                let active = item.id == store.selectedTabID && item.showsSftp
                                    && store.sftpSession(for: item)?.id == session.id
                                SftpPanelView(store: sftp, transfers: transfers, editor: sftp.editor, active: active)
                                    .opacity(active ? 1 : 0)
                                    .allowsHitTesting(active)
                                    .accessibilityHidden(!active)
                            }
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

    /// 重连卡片显示裁决（R03）：本槽位有实际可见的认证提示时让位；
    /// 槽位级重连状态保留在 store.reconnectStates，提示结束后自动恢复展示。
    static func showsReconnectOverlay(promptVisible: Bool, phase: SessionStore.ReconnectPhase?) -> Bool {
        guard !promptVisible else { return false }
        return phase != nil
    }

    /// 窗口级提示的展示选择：优先当前标签聚焦槽位，其余按 id 稳定排序
    private var activeWindowPrompt: WindowPromptPayload? {
        guard !windowPrompts.isEmpty else { return nil }
        if let id = store.selectedTabID,
           let item = store.tabItems.first(where: { $0.id == id }),
           item.panes.indices.contains(item.focusedPane),
           let payload = windowPrompts[item.panes[item.focusedPane].id] {
            return payload
        }
        return windowPrompts.values.sorted { $0.id.uuidString < $1.id.uuidString }.first
    }

    private var currentFocusedSlotID: UUID? {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              !item.showsSftp,
              item.panes.indices.contains(item.focusedPane) else { return nil }
        return item.panes[item.focusedPane].id
    }

    /// 除终端提示外的窗口级浮层（用于重连卡片可见性与窗口提示 Esc 裁决）
    private var hasBlockingFloatingOverlay: Bool {
        showWorkspaces || showSettings || showManager || showTunnels || showBroadcast || showSplitMenu || showThemeMenu
            || transferHovered
            || pendingSplitPreset != nil
            || renameTabID != nil
            || cloneTabID != nil || cmdEditorOpen || folderEditorOpen || folderDeleting != nil
    }

    /// Esc 仅作用于前台聚焦窗格当前最上层提示（无更高层浮层遮挡）
    private func canEscWindowPrompt(_ payload: WindowPromptPayload) -> Bool {
        payload.slotID == currentFocusedSlotID && !hasBlockingFloatingOverlay
    }

    /// 同次断线、同前台聚焦槽位的重连卡片是否实际可见：
    /// 需要窗口激活、当前标签终端页、聚焦槽位一致、重连状态存在、无认证提示/窗口提示/其他浮层遮挡
    private func reconnectCardVisiblyPresented(slotID: UUID) -> Bool {
        guard NSApp.isActive else { return false }
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              !item.showsSftp,
              item.panes.indices.contains(item.focusedPane),
              item.panes[item.focusedPane].id == slotID,
              store.reconnectStates[slotID] != nil,
              !promptVisibleSlots.contains(slotID),
              windowPrompts.isEmpty,
              !hasBlockingFloatingOverlay else { return false }
        return true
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
                                // 焦点环只在分屏时画：单窗格传 nil（TerminalTabView 的 Bool? 语义），
                                // 此前无条件传 Bool 导致单窗格也描一圈 wave 蓝线（注释与实现不一致）
                                focused: item.panes.count > 1 ? (paneIdx == item.focusedPane) : nil,
                                isInputTarget: item.id == store.selectedTabID
                                    && paneIdx == item.focusedPane && !item.showsSftp,
                                onFocus: { store.focusPane(session) },
                                onOpenQuickCommands: { toggleQuickSidebar() },
                                onOpenBroadcast: { showBroadcast = true },
                                floatingLayerActive: hasBlockingFloatingOverlay || !windowPrompts.isEmpty,
                                // 侧栏占位区让出命中，避免终端抢走侧栏的点击。
                                trailingHitInset: quickSidebarInset,
                                onPromptVisibilityChange: { visible in
                                    if visible {
                                        promptVisibleSlots.insert(slot.id)
                                    } else {
                                        promptVisibleSlots.remove(slot.id)
                                    }
                                },
                                onWindowPromptChange: { slot, payload in
                                    if let payload {
                                        windowPrompts[slot] = payload
                                    } else if windowPrompts[slot] != nil {
                                        windowPrompts.removeValue(forKey: slot)
                                    }
                                },
                                reconnectCardVisiblyPresented: { slot in
                                    reconnectCardVisiblyPresented(slotID: slot)
                                }
                            )
                            .id(session.id)
                        } else if slot.pendingSource != nil {
                            ProgressView()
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
                    // R03：本槽位认证提示实际可见时让位（否则卡片会盖住主机确认/交互认证弹窗），
                    // 槽位级重连状态不变，提示关闭后自动恢复展示。
                    .overlay {
                        if let phase = store.reconnectStates[slot.id],
                           Self.showsReconnectOverlay(promptVisible: promptVisibleSlots.contains(slot.id),
                                                      phase: phase) {
                            ReconnectOverlay(
                                phase: phase,
                                onRetry: { store.retryReconnectNow(slotID: slot.id) },
                                onCancel: {
                                    store.cancelReconnect(slotID: slot.id)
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


    // MARK: 快速命令侧栏辅助（1.3.0 条目四）

    /// 关闭命令编辑弹窗（取消/保存共用收口）
    private func closeCmdEditor() {
        cmdEditorOpen = false
        cmdEditing = nil
        cmdPresetFolder = nil
    }

    /// 关闭文件夹名称弹窗
    private func closeFolderEditor() {
        folderEditorOpen = false
        folderEditing = nil
    }

    /// 当前 tab 可见窗格数（FAB 避让分屏关闭钮用）
    private var currentPaneCount: Int {
        guard let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }) else { return 1 }
        return item.panes.count
    }

    /// 确认层 area 侧栏占用（侧栏开且终端页可见时 300；评审 P1-4 高亮与窗格重合）
    private var quickSidebarInset: CGFloat {
        guard quickSidebarOpen,
              let id = store.selectedTabID,
              let item = store.tabItems.first(where: { $0.id == id }),
              !item.showsSftp else { return 0 }
        return 300
    }
    // MARK: 标签克隆（1.3.0 条目三）

    /// 克隆入口（tab 右键）：浮层互斥 + 单窗格直克隆 / 多窗格弹确认层
    private func requestClone(tabID: UUID) {
        // 浮层互斥：任一确认层/弹窗打开时忽略新入口（收缩 180 / 重命名 185 / 克隆 190）
        guard pendingSplitPreset == nil, renameTabID == nil, cloneTabID == nil else { return }
        guard let item = store.tabItems.first(where: { $0.id == tabID }),
              item.panes.indices.contains(item.focusedPane) else { return }
        if item.panes.count > 1 {
            cloneTabID = tabID
        } else {
            performClone(tabID: tabID)
        }
    }

    /// 执行克隆：聚焦窗格配置 → 新标签（单窗格）；远端 cwd 不跟随（协议限制，预期行为）
    private func performClone(tabID: UUID) {
        cloneTabID = nil
        store.cloneTab(tabID: tabID)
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
                zoomButton.action = #selector(Coordinator.toggleFullScreenAction(_:))
            }
            // 1.3.1：把窗口交给 Coordinator 托管，注册全屏通知
            //（全屏时红绿灯由系统接管，按钮 .window 可能为 nil；切换后系统也可能重置 target/action）
            context.coordinator.attach(window: window)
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

    /// 绿钮动作：直接切原生全屏（不用系统 zoom 的 bestFrame 计算，规避空 frame 崩坏）。
    /// 1.3.1 修复「进得去出不来」：不依赖 `sender.window`（全屏时可能为 nil），
    /// 改用 attach 时持有的 weak window；并在全屏切换前后维护按钮绑定与过渡期保护。
    final class Coordinator: NSObject {
        private weak var window: NSWindow?
        /// 全屏过渡中（will* → did*）：此期间忽略点击，避免把 AppKit 状态机连点打乱
        private var inTransition = false
        private var observers: [NSObjectProtocol] = []

        /// 绑定窗口：幂等（重复调用先清旧 observer）
        func attach(window: NSWindow) {
            self.window = window
            rebindZoomButton()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            let nc = NotificationCenter.default
            observers = [
                nc.addObserver(forName: NSWindow.willEnterFullScreenNotification,
                               object: window, queue: .main) { [weak self] _ in
                    self?.inTransition = true
                },
                nc.addObserver(forName: NSWindow.willExitFullScreenNotification,
                               object: window, queue: .main) { [weak self] _ in
                    self?.inTransition = true
                },
                nc.addObserver(forName: NSWindow.didEnterFullScreenNotification,
                               object: window, queue: .main) { [weak self] _ in
                    self?.inTransition = false
                    self?.rebindZoomButton()
                },
                nc.addObserver(forName: NSWindow.didExitFullScreenNotification,
                               object: window, queue: .main) { [weak self] _ in
                    self?.inTransition = false
                    self?.rebindZoomButton()
                },
            ]
        }

        /// 释放监听（视图销毁时调用，防泄漏）
        func detach() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            window = nil
        }

        /// 重新挂绿钮：覆盖系统在全屏切换后可能重置按钮归属的情况
        private func rebindZoomButton() {
            guard let window, let button = window.standardWindowButton(.zoomButton) else { return }
            button.isEnabled = true
            button.target = self
            button.action = #selector(toggleFullScreenAction(_:))
        }

        @objc func toggleFullScreenAction(_ sender: Any?) {
            guard !inTransition else { return }
            guard let window else { return }
            window.toggleFullScreen(nil)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - 连接管理器占位（批②实现 5.5 弹窗本体）

// MARK: - 管理器遮罩浮层（5.5：遮罩 scrim + 居中弹窗；点遮罩/Esc 关闭）

struct ManagerOverlay: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let startsNew: Bool
    /// 当前窗口可用高度上限（上下保留安全间距）
    var maxHeight: CGFloat = .infinity
    let onConnect: (SessionConfigSwift, UUID?) -> Void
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
                onConnect: { cfg, bookmarkID in
                    onConnect(cfg, bookmarkID)
                    onClose()
                },
                startInNewMode: startsNew,
                onClose: onClose,
                maxHeight: maxHeight,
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
