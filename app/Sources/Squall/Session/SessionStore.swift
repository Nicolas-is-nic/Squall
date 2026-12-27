import Foundation
import Observation

/// 会话仓库：窗口内全部终端会话的创建、寻址与销毁（设计文档 5.1）
@MainActor
final class SessionStore: ObservableObject {
    /// 窗格槽位（M5a）：id 为槽位稳定标识；session 为 nil 时渲染连接引导页
    struct PaneSlot: Identifiable {
        let id: UUID
        var session: TerminalSession?
        /// 建连参数留存（断线自动重连用；分屏窗格也必须能拿到）
        var reconnectConfig: SessionConfigSwift?
        /// 书签来源（1.3.0 RECENT 真实化；session_opened 回填 lastConnectedAt 用，随槽位生灭）
        var bookmarkID: UUID?
        var pendingSource: Workspace.Pane?

        var workspaceSource: Workspace.Pane {
            if let pendingSource { return pendingSource }
            guard session != nil, let config = reconnectConfig else { return .empty }
            return .source(kind: config.kind, bookmarkID: bookmarkID)
        }

        init(id: UUID = UUID(), session: TerminalSession? = nil,
             reconnectConfig: SessionConfigSwift? = nil, bookmarkID: UUID? = nil) {
            self.id = id
            self.session = session
            // 曾漏赋值：书签/快速连接建的会话配置被丢弃，断开时判成 cfg=nil 而不重连
            self.reconnectConfig = reconnectConfig
            self.bookmarkID = bookmarkID
        }
    }

    struct TabItem: Identifiable {
        let id: UUID
        /// 多窗格（M5a 分屏）：槽位数组；首槽位为主会话（tab 标题用存储的 title）
        var panes: [PaneSlot]
        var title: String
        let kind: String
        /// 当前布局树（preset.build() 产物，比例可被拖动改写）
        var layout: SplitNode
        var focusedPane: Int = 0
        /// SFTP 页开关（每 tab 独立；新会话默认终端页，切换不影响其他 tab 的传输）
        var showsSftp = false
        /// 打开面板时固定目标；失效后退回终端，不借用邻格连接。
        var sftpSessionID: UUID?

        var focusedSlot: PaneSlot? {
            panes.indices.contains(focusedPane) ? panes[focusedPane] : nil
        }
        /// M5b：断线重连用的原始配置
        var reconnectConfig: SessionConfigSwift?

        /// 主会话（首个槽位；空窗格 tab 为 nil）
        var session: TerminalSession? { panes.first?.session }

        init(workspaceTab tab: Workspace.Tab) {
            id = UUID()
            panes = tab.panes.map { _ in PaneSlot() }
            title = tab.title
            kind = tab.panes.first == .local ? "local" : "ssh"
            layout = tab.layout
            focusedPane = tab.focusedPane
        }

        init(id: UUID = UUID(), session: TerminalSession, title: String, kind: String,
             layout: SplitNode = .pane(0), reconnectConfig: SessionConfigSwift? = nil,
             bookmarkID: UUID? = nil) {
            self.id = id
            self.panes = [PaneSlot(session: session, reconnectConfig: reconnectConfig,
                                   bookmarkID: bookmarkID)]
            self.title = title
            self.kind = kind
            self.layout = layout
            self.reconnectConfig = reconnectConfig
        }
    }

    @Published private(set) var tabItems: [TabItem] = []
    @Published var selectedTabID: UUID?
    @Published var lastError: String?

    /// 遥测侧栏 TARGET 数据链（2026-11-09）：会话身份 + 在线相位，按窗格 id 索引
    enum SessionPhase: Equatable { case connecting, connected, closed }
    struct SessionIdentity: Equatable {
        let username: String
        let host: String
        let port: UInt16
        let isLocal: Bool
        let hopCount: Int
    }
    @Published private(set) var sessionStates: [UUID: SessionPhase] = [:]
    @Published private(set) var sessionMetas: [UUID: SessionIdentity] = [:]

    /// 记录窗格身份与初始相位（Task 开始、start() 之前调；session.id 为 nonisolated let 可跨域访问）
    func registerPane(_ session: TerminalSession, config: SessionConfigSwift) {
        if let ssh = config.ssh {
            sessionMetas[session.id] = SessionIdentity(
                username: ssh.username,
                host: ssh.host,
                port: ssh.port ?? 22,
                isLocal: false,
                hopCount: ssh.hops?.count ?? 0)
        } else {
            sessionMetas[session.id] = SessionIdentity(
                username: NSUserName(), host: "local", port: 0,
                isLocal: true, hopCount: 0)
        }
        sessionStates[session.id] = .connecting
    }

    /// start() 完成（shell 就绪）后置 connected
    /// 书签连接成功回调（MainWindowView 接 BookmarkStore.markConnected；1.3.0 RECENT 真实化）
    var onBookmarkConnected: ((UUID) -> Void)?

    func markConnected(_ session: TerminalSession) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        sessionStates[session.id] = .connected
        // RECENT 真实化：session_opened（首连与重连共用此点）回填书签连接时间
        if let bid = bookmarkID(ofSession: session) {
            onBookmarkConnected?(bid)
        }
    }

    /// 会话所属槽位的书签来源（槽位跨重连稳定，映射随槽位生灭）
    private func bookmarkID(ofSession session: TerminalSession) -> UUID? {
        for item in tabItems {
            for pane in item.panes where pane.session?.id == session.id {
                return pane.bookmarkID
            }
        }
        return nil
    }

    /// 收到 session_closed 后置 closed（spec §5.2；曾全仓无人写该相位成死码——
    /// 断开圆点靠 tab 关闭兜底存在短暂绿点窗口，review P2）
    func markClosed(_ session: TerminalSession) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        sessionStates[session.id] = .closed
        reconcileSftpTargets()
    }

    // MARK: - 断线自动重连

    /// 重连相位（key = 窗格槽位 id；会话会换，槽位不变）
    enum ReconnectPhase: Equatable {
        case waiting(attempt: Int, nextRetryAt: Date)
        case connecting(attempt: Int)
        case authenticating(attempt: Int)
    }

    /// 最多尝试次数与退避等待（秒）；等待合计 31s，不含每次建连的 sshReadyTimeout
    static let reconnectMaxAttempts = 5
    static let reconnectDelays: [UInt64] = [1, 2, 4, 8, 16]

    /// 认证失败判定：2xxx 且非 normal 退出；normal 的 code 是远端退出码，不按认证失败处理。
    nonisolated static func isAuthFailureEvent(reason: String, code: Int32) -> Bool {
        reason != "normal" && code >= 2000 && code < 3000
    }

#if DEBUG
    /// 离线测试覆盖自动重连开关，避免读取或改写用户偏好。
    var autoReconnectOverride: Bool?
#endif

    /// 自动重连总开关（生产读取全局设置）。
    private var isAutoReconnectEnabled: Bool {
#if DEBUG
        if let autoReconnectOverride { return autoReconnectOverride }
#endif
        return SettingsStore.shared.autoReconnect
    }

    @Published private(set) var reconnectStates: [UUID: ReconnectPhase] = [:]
    private var reconnectAttempts: [UUID: Int] = [:]
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]
    /// 用户显式关闭的会话：其 session_closed 不得触发重连
    private var userClosedSessions: Set<UUID> = []

    /// session_closed 收口：决定重连还是结束会话。返回 true 表示已进入重连流程（槽位保留）
    @discardableResult
    func handleSessionClosed(_ session: TerminalSession, reason: String, code: Int32,
                             message: String) -> Bool {
        let explicit = userClosedSessions.contains(session.id)
        userClosedSessions.remove(session.id)
        guard let tabIdx = tabItems.firstIndex(where: { tab in
            tab.panes.contains { $0.session?.id == session.id }
        }), let paneIdx = tabItems[tabIdx].panes.firstIndex(where: { $0.session?.id == session.id })
        else { return false }
        sessionStates[session.id] = .closed
        reconcileSftpTargets()
        let item = tabItems[tabIdx]
        let slot = item.panes[paneIdx]
        // 认证被拒（2xxx）与本地会话重试无意义；normal 是远端主动结束（exit）
        let retryable = ["error", "peer_closed", "buffer_overflow"].contains(reason)
        let authFailed = Self.isAuthFailureEvent(reason: reason, code: code)
        let config = slot.reconnectConfig
        let inFlight = reconnectStates[slot.id] != nil
        // 重连途中又断开：这次断开的是「重连尝试建的新会话」。
        // 建连失败不会从 TerminalSession.start() 抛错（连接是异步的），失败只以本事件回来，
        // 所以退避续接必须在这里推进，否则一次失败就停摆（覆盖层永久停在第 2 次）
        if inFlight, !explicit {
            Task { await session.close() }
            if authFailed {
                clearReconnect(slotID: slot.id)
                // 终端已显示具体认证错误（含 2001 RSA 与 2002–2004 私钥错误），避免再叠加通用的重连失败提示。
                let reported = reason == "error"
                    && L10n.sessionErrorText(code: code, message: message) != nil
                finishReconnect(slotID: slot.id, notify: !reported)
                return true
            }
            if retryable, let config, isAutoReconnectEnabled {
                scheduleReconnect(tabID: item.id, slotID: slot.id, config: config)
            } else {
                clearReconnect(slotID: slot.id)
                finishReconnect(slotID: slot.id)
            }
            return true
        }
        guard !explicit, retryable, !authFailed,
              let config, config.kind == "ssh", isAutoReconnectEnabled else {
            clearReconnect(slotID: slot.id)
            Task { await session.close() }   // 幂等；结束的会话也要释放 C 句柄
            endPaneSession(session)
            return false
        }
        Task { await session.close() }   // 幂等；不 close 会漏 C 句柄（每次尝试一个）
        reconnectAttempts[slot.id] = 0
        scheduleReconnect(tabID: item.id, slotID: slot.id, config: config)
        return true
    }

    /// 立即重试（覆盖层按钮）：跳过当前退避等待
    func retryReconnectNow(slotID: UUID) {
        // 正在连接中不重复触发：会并起第二条建连任务（连点/长按）
        if case .connecting = reconnectStates[slotID] { return }
        guard let tabIdx = tabItems.firstIndex(where: { $0.panes.contains { $0.id == slotID } }),
              let config = tabItems[tabIdx].panes.first(where: { $0.id == slotID })?.reconnectConfig
        else { return }
        let tabID = tabItems[tabIdx].id
        reconnectTasks[slotID]?.cancel()
        reconnectTasks[slotID] = nil
        let attempt = max(1, reconnectAttempts[slotID] ?? 1)
        reconnectAttempts[slotID] = attempt
        reconnectStates[slotID] = .connecting(attempt: attempt)
        reconnectTasks[slotID] = Task { [weak self] in
            await self?.attemptReconnect(tabID: tabID, slotID: slotID, config: config, attempt: attempt)
        }
    }

    /// 重连过程中收到 host key / 2FA 提示：覆盖层切到「等待认证」
    func markReconnectingAuth(_ session: TerminalSession) {
        guard let tabIdx = tabItems.firstIndex(where: { tab in
            tab.panes.contains { $0.session?.id == session.id }
        }), let paneIdx = tabItems[tabIdx].panes.firstIndex(where: { $0.session?.id == session.id })
        else { return }
        let slotID = tabItems[tabIdx].panes[paneIdx].id
        guard let phase = reconnectStates[slotID] else { return }
        let attempt: Int
        switch phase {
        case .waiting(let a, _): attempt = a
        case .connecting(let a): attempt = a
        case .authenticating(let a): attempt = a
        }
        reconnectStates[slotID] = .authenticating(attempt: attempt)
    }

    /// 剪掉「用户关闭」标记里已不存在于任何槽位的会话（关 tab 后 session_closed 未必再到）
    func pruneClosedMarks() {
        let live = Set(tabItems.flatMap(\.panes).compactMap(\.session).map(\.id))
        userClosedSessions.formIntersection(live)
    }

    /// 取消重连并回到空窗格引导页（覆盖层「取消」/关 tab/关窗格/关开关）
    func cancelReconnect(slotID: UUID) {
        let wasReconnecting = reconnectStates[slotID] != nil
        // 在任何 await 之前固定归属并撤销重试；迟到事件不能再取得这个槽位。
        let session = tabItems.flatMap(\.panes).first { $0.id == slotID }?.session
        clearReconnect(slotID: slotID)
        guard wasReconnecting, let session else { return }
        userClosedSessions.insert(session.id)
        Task { await session.close() }
        endPaneSession(session)
    }

    /// 自然失败只清调度状态，不记成用户取消。
    private func clearReconnect(slotID: UUID) {
        reconnectTasks[slotID]?.cancel()
        reconnectTasks[slotID] = nil
        reconnectStates[slotID] = nil
        reconnectAttempts[slotID] = nil
    }

    /// 排下一次尝试：等待退避后建连（次数用尽则结束会话）
    private func scheduleReconnect(tabID: UUID, slotID: UUID, config: SessionConfigSwift) {
        let next = (reconnectAttempts[slotID] ?? 0) + 1
        guard next <= Self.reconnectMaxAttempts else {
            reconnectStates[slotID] = nil
            finishReconnect(slotID: slotID)
            return
        }
        reconnectAttempts[slotID] = next
        let delay = Self.reconnectDelays[min(next - 1, Self.reconnectDelays.count - 1)]
        reconnectStates[slotID] = .waiting(attempt: next,
                                          nextRetryAt: Date().addingTimeInterval(TimeInterval(delay)))
        reconnectTasks[slotID]?.cancel()
        reconnectTasks[slotID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.attemptReconnect(tabID: tabID, slotID: slotID, config: config, attempt: next)
        }
    }

    /// 只在「建连真正就绪」时收口：由 TerminalTabView 的 session_opened 调用。
    /// 不能拿 `TerminalSession.start()` 的返回当成功——它是同步函数，Rust 侧连接是异步的，
    /// 失败只以 session_closed 事件回来（曾把 start() 返回当成功，导致 5 次上限失效 + 误报已重连）
    func confirmReconnected(_ session: TerminalSession) {
        guard let tabIdx = tabItems.firstIndex(where: { tab in
            tab.panes.contains { $0.session?.id == session.id }
        }), let paneIdx = tabItems[tabIdx].panes.firstIndex(where: { $0.session?.id == session.id })
        else { return }
        let slotID = tabItems[tabIdx].panes[paneIdx].id
        guard reconnectStates[slotID] != nil else { return }
        reconnectStates[slotID] = nil
        reconnectTasks[slotID] = nil
        reconnectAttempts[slotID] = nil
        ToastManager.shared.show(.success, L10n.t("ssh.reconnect.ok"))
    }

    /// 单次建连尝试：只负责「发起」并把新会话挂进槽位（终端立刻显示连接中），
    /// 成功/失败分别由 session_opened / session_closed 推进
    private func attemptReconnect(tabID: UUID, slotID: UUID, config: SessionConfigSwift,
                                  attempt: Int) async {
        guard !Task.isCancelled, reconnectStates[slotID] != nil else { return }   // 已取消
        // 关掉设置开关后不再发起（父级取消入口另有覆盖层/关 tab）
        guard isAutoReconnectEnabled else {
            clearReconnect(slotID: slotID)
            finishReconnect(slotID: slotID)
            return
        }
        reconnectStates[slotID] = .connecting(attempt: attempt)
        var created: TerminalSession?
        do {
            let session = try TerminalSession(config: config)
            created = session
            guard let idx = tabItems.firstIndex(where: { $0.id == tabID }),
                  let k = tabItems[idx].panes.firstIndex(where: { $0.id == slotID }) else {
                // 槽位已消失：回收刚建的会话
                unregisterPane(session)
                clearReconnect(slotID: slotID)
                await session.close()
                return
            }
            // 换新会话前先注销旧会话的状态链，否则每次尝试累积一条死会话条目
            if let old = tabItems[idx].panes[k].session, old.id != session.id {
                unregisterPane(old)
            }
            registerPane(session, config: config)
            tabItems[idx].panes[k].session = session
            reconcileSftpTargets()
            // start() 只是装回调泵（actor 跳一次），不等建连；连上与否经 session_opened/session_closed 回来
            await session.start()
            // actor 跳转期间用户可能已取消或替换；只回收本次创建的会话。
            if Task.isCancelled {
                await session.close()
            }
        } catch {
            if let created {
                unregisterPane(created)
                await created.close()
            }
            let code = (error as? ScErrorFfi)?.code ?? 0
            // 认证类错误重试必然同样失败：立即收尾
            if code >= 2000 && code < 3000 {
                reconnectStates[slotID] = nil
                reconnectTasks[slotID] = nil
                reconnectAttempts[slotID] = nil
                finishReconnect(slotID: slotID)
                return
            }
            scheduleReconnect(tabID: tabID, slotID: slotID, config: config)
        }
    }

    /// 重连失败收尾：清状态并把该槽位退回引导页
    private func finishReconnect(slotID: UUID, notify: Bool = true) {
        guard let tabIdx = tabItems.firstIndex(where: { $0.panes.contains { $0.id == slotID } }),
              let k = tabItems[tabIdx].panes.firstIndex(where: { $0.id == slotID }) else { return }
        reconnectAttempts[slotID] = nil
        if let session = tabItems[tabIdx].panes[k].session {
            Task { await session.close() }   // 幂等：失败收尾也要释放句柄
            endPaneSession(session)
        } else {
            tabItems[tabIdx].panes[k].session = nil
        }
        if notify { ToastManager.shared.show(.error, L10n.t("ssh.reconnect.failed")) }
    }

    /// 窗格移除时清理状态链（tab/窗格消失 → 侧栏回占位态）
    private func unregisterPane(_ session: TerminalSession) {
        sessionStates.removeValue(forKey: session.id)
        sessionMetas.removeValue(forKey: session.id)
    }
    var sessions: [TerminalSession] { tabItems.flatMap(\.panes).compactMap(\.session) }

    /// SFTP 只接受焦点槽内已就绪的 SSH，不回退到首槽或邻格。
    func sftpSession(for item: TabItem) -> TerminalSession? {
        guard let session = item.focusedSlot?.session,
              sessionMetas[session.id]?.isLocal == false,
              sessionStates[session.id] == .connected else { return nil }
        return session
    }

    /// 切换指定 tab 的 SFTP 页；关闭入口始终可用。
    func toggleSftp(tabID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }) else { return }
        if tabItems[idx].showsSftp {
            tabItems[idx].showsSftp = false
            tabItems[idx].sftpSessionID = nil
        } else if let session = sftpSession(for: tabItems[idx]) {
            tabItems[idx].sftpSessionID = session.id
            tabItems[idx].showsSftp = true
        }
    }

    private func reconcileSftpTargets() {
        for idx in tabItems.indices where tabItems[idx].showsSftp {
            if sftpSession(for: tabItems[idx])?.id != tabItems[idx].sftpSessionID {
                tabItems[idx].showsSftp = false
                tabItems[idx].sftpSessionID = nil
            }
        }
    }

    /// 显式断开只清指定会话的槽位，不依赖核心的关闭事件。
    func disconnectPane(_ session: TerminalSession) {
        guard let slot = tabItems.flatMap(\.panes).first(where: { $0.session?.id == session.id }) else { return }
        clearReconnect(slotID: slot.id)
        userClosedSessions.insert(session.id)
        endPaneSession(session)
        Task { await session.close() }
    }

    func cloneTab(tabID: UUID) {
        guard let item = tabItems.first(where: { $0.id == tabID }),
              let slot = item.focusedSlot, slot.session != nil,
              let config = slot.reconnectConfig else { return }
        newSession(config, title: item.title, bookmarkID: slot.bookmarkID)
    }

    /// 重命名标签页（右键菜单入口；空标题忽略）
    func renameTab(id: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = tabItems.firstIndex(where: { $0.id == id }) else { return }
        tabItems[idx].title = trimmed
    }

    /// 标签页拖动排序：把 id 移到 targetID 所在位置（右移落在目标之后，左移落在目标之前）
    func moveTab(_ id: UUID, to targetID: UUID) {
        guard let from = tabItems.firstIndex(where: { $0.id == id }),
              let to = tabItems.firstIndex(where: { $0.id == targetID }),
              from != to else { return }
        var items = tabItems
        let moving = items.remove(at: from)
        items.insert(moving, at: to)
        tabItems = items
    }

    func workspace(name: String) -> Workspace {
        let tabs = tabItems.map { tab in
            Workspace.Tab(title: tab.title, layout: tab.layout, focusedPane: tab.focusedPane,
                          panes: tab.panes.map(\.workspaceSource))
        }
        return Workspace(name: name, selectedTab: tabItems.firstIndex { $0.id == selectedTabID } ?? 0, tabs: tabs)
    }

    /// 先一次性追加布局，异步建连只填充自己的槽位。
    func restore(_ workspace: Workspace, resolve: (UUID) throws -> SessionConfigSwift?) throws -> Int {
        try workspace.validate()
        let items = workspace.tabs.map(TabItem.init(workspaceTab:))
        tabItems.append(contentsOf: items)
        selectedTabID = items[workspace.selectedTab].id
        var skipped = 0
        for (tab, item) in zip(workspace.tabs, items) {
            for (source, slot) in zip(tab.panes, item.panes) {
                switch source {
                case .empty: continue
                case .local: connectPane(tabID: item.id, slotID: slot.id, config: .local(), restoring: true)
                case .bookmark(let id):
                    guard let config = try? resolve(id) else { skipped += 1; continue }
                    connectPane(tabID: item.id, slotID: slot.id, config: config, bookmarkID: id, restoring: true)
                }
            }
        }
        return skipped
    }

    /// 新建本地会话
    func newLocalSession() {
        newSession(SessionConfigSwift.local())
    }

    /// 按配置新建会话（本地/SSH），创建在后台线程（SSH 连接阻塞至 shell 建立）
    func newSession(_ config: SessionConfigSwift, title customTitle: String? = nil,
                    bookmarkID: UUID? = nil) {
        let kind = config.kind
        // 标题：克隆等场景显式指定；默认主机名/本地终端
        let title = customTitle ?? (kind == "ssh"
            ? "\(config.ssh?.host ?? "ssh")"
            : L10n.t("tab.local"))
        Task.detached(priority: .userInitiated) {
            var created: TerminalSession?
            do {
                let session = try TerminalSession(config: config)
                created = session
                await MainActor.run { self.registerPane(session, config: config) }
                await session.start()
                await MainActor.run {
                    let item = TabItem(id: session.id, session: session, title: title, kind: kind,
                                       reconnectConfig: config, bookmarkID: bookmarkID)
                    self.tabItems.append(item)
                    self.selectedTabID = item.id
                }
            } catch {
                let failed = created
                await MainActor.run {
                    // 连接失败：pane 从未入 tabItems，须手动反注册状态链
                    // （曾残留 connecting 死条目累积，review P2）
                    if let failed { self.unregisterPane(failed) }
                    self.lastError = "\(error)"
                }
            }
        }
    }

    /// 关闭并移除会话（所在 tab 全部窗格）
    /// 关闭并移除会话（所在 tab 全部窗格）
    func close(_ session: TerminalSession) {
        guard let item = tabItems.first(where: { tab in
            tab.panes.contains { $0.session?.id == session.id }
        }) else { return }
        closeTab(item)
    }

    /// 关闭整个 tab（按 id；tab 条关闭钮用）
    func closeTab(id: UUID) {
        guard let item = tabItems.first(where: { $0.id == id }) else { return }
        closeTab(item)
    }

    /// 关闭整个 tab
    func closeTab(_ item: TabItem) {
        Task {
            // 显式关闭：先登记，避免 session_closed 触发自动重连；并撤掉在途重连
            for slot in item.panes {
                if let session = slot.session { userClosedSessions.insert(session.id) }
                cancelReconnect(slotID: slot.id)
            }
            for slot in item.panes {
                if let session = slot.session {
                    unregisterPane(session)
                    await session.close()
                }
            }
        }
        tabItems.removeAll { $0.id == item.id }
        if selectedTabID == item.id {
            selectedTabID = tabItems.last?.id
        }
    }

    /// 分屏：往当前 tab 加空窗格槽位（M5a；先显示引导页，选完再建会话）
    func addPane(to item: TabItem) {
        guard let idx = tabItems.firstIndex(where: { $0.id == item.id }) else { return }
        tabItems[idx].panes.append(PaneSlot())
        tabItems[idx].focusedPane = tabItems[idx].panes.count - 1
        reconcileSftpTargets()
    }

    /// 空窗格连接（引导页选择后调用）：建连流程与 newSession 相同，结果写回指定槽位
    func connectPane(tabID: UUID, slotID: UUID, config: SessionConfigSwift,
                     bookmarkID: UUID? = nil, restoring: Bool = false) {
        guard let tab = tabItems.firstIndex(where: { $0.id == tabID }),
              let pane = tabItems[tab].panes.firstIndex(where: { $0.id == slotID }),
              tabItems[tab].panes[pane].session == nil, tabItems[tab].panes[pane].pendingSource == nil else { return }
        tabItems[tab].panes[pane].pendingSource = .source(kind: config.kind, bookmarkID: bookmarkID)
        Task.detached(priority: .userInitiated) {
            var created: TerminalSession?
            do {
                let session = try TerminalSession(config: config)
                created = session
                await MainActor.run { self.registerPane(session, config: config) }
                await session.start()
                await MainActor.run {
                    guard let idx = self.tabItems.firstIndex(where: { $0.id == tabID }),
                          let k = self.tabItems[idx].panes.firstIndex(where: { $0.id == slotID }),
                          self.tabItems[idx].panes[k].session == nil else {
                        // 槽位已消失（tab/窗格关闭）：回收刚建的会话
                        self.unregisterPane(session)
                        Task { await session.close() }
                        return
                    }
                    self.tabItems[idx].panes[k].session = session
                    self.tabItems[idx].panes[k].pendingSource = nil
                    // 配置随槽位留存：分屏窗格也能断线重连
                    self.tabItems[idx].panes[k].reconnectConfig = config
                    // 书签来源随槽位留存（重连换会话 id 也能回填 RECENT）
                    self.tabItems[idx].panes[k].bookmarkID = bookmarkID
                    // 异步完成不改写用户在等待期间选中的焦点槽。
                    self.reconcileSftpTargets()
                }
            } catch {
                let failed = created
                await MainActor.run {
                    if let failed { self.unregisterPane(failed) }
                    guard let idx = self.tabItems.firstIndex(where: { $0.id == tabID }),
                          let k = self.tabItems[idx].panes.firstIndex(where: { $0.id == slotID }) else { return }
                    self.tabItems[idx].panes[k].pendingSource = nil
                    if restoring { ToastManager.shared.show(.error, L10n.t("workspace.startFailed")) }
                    self.lastError = "\(error)"
                }
            }
        }
    }

    /// 应用布局预设（补足/收敛窗格由调用方驱动）
    func applyPreset(_ preset: SplitPreset, to item: TabItem) {
        guard let idx = tabItems.firstIndex(where: { $0.id == item.id }) else { return }
        let need = preset.paneCount
        let have = tabItems[idx].panes.count
        // 收敛：多余窗格关闭（调用方已弹确认；对应会话随之结束）
        if have > need {
            for slot in tabItems[idx].panes.suffix(have - need) {
                if let session = slot.session {
                    unregisterPane(session)
                    Task { await session.close() }
                }
            }
            tabItems[idx].panes.removeLast(have - need)
            tabItems[idx].focusedPane = min(tabItems[idx].focusedPane, need - 1)
        }
        tabItems[idx].layout = preset.build()
        reconcileSftpTargets()
        if have < need {
            // 补空窗格：显示连接引导页（本地终端 / 连接主机）
            for _ in have..<need {
                addPane(to: tabItems[idx])
            }
        }
    }

    /// 点击窗格切换焦点（焦点环 / TARGET / 遥测 / 快捷命令发送目标跟随）
    func focusPane(_ session: TerminalSession) {
        guard let idx = tabItems.firstIndex(where: { $0.panes.contains { $0.session?.id == session.id } }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.session?.id == session.id }),
              tabItems[idx].focusedPane != k else { return }
        tabItems[idx].focusedPane = k
        reconcileSftpTargets()
    }

    /// 焦点切到指定槽位（空窗格引导页点击时用）
    func focusSlot(tabID: UUID, slotID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.id == slotID }),
              tabItems[idx].focusedPane != k else { return }
        tabItems[idx].focusedPane = k
        reconcileSftpTargets()
    }

    /// 比例拖动回调（写回布局树）
    func setRatio(path: String, ratio: Double, in item: TabItem) {
        guard let idx = tabItems.firstIndex(where: { $0.id == item.id }) else { return }
        tabItems[idx].layout = applyRatio(tabItems[idx].layout, path: path, ratio: ratio)
    }

    private func applyRatio(_ node: SplitNode, path: String, ratio: Double) -> SplitNode {
        switch node {
        case .pane:
            return node
        case .split(let axis, let old, let top, let bottom):
            // path 标识分隔条所属的分屏节点本身（""=根，"l"=上/左子树，"r"=下/右子树）；
            // 旧实现把子节点路径的比例写到父节点上，嵌套分屏拖动会改错层
            if path.isEmpty {
                return .split(axis: axis, ratio: ratio, top: top, bottom: bottom)
            }
            let head = path.first!
            let rest = String(path.dropFirst())
            if head == "l" {
                return .split(axis: axis, ratio: old,
                              top: applyRatio(top, path: rest, ratio: ratio), bottom: bottom)
            } else {
                return .split(axis: axis, ratio: old,
                              top: top, bottom: applyRatio(bottom, path: rest, ratio: ratio))
            }
        }
    }
    /// 关闭单个窗格（M5a）：末窗格退化为关 tab；多窗格时移除该窗格并重排布局树索引
    /// 关闭窗格槽位（显式 ×）：结束其会话并移除槽位；末位退化为关 tab
    func closeSlot(tabID: UUID, slotID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.id == slotID }) else { return }
        guard tabItems[idx].panes.count > 1 else {
            closeTab(tabItems[idx])
            return
        }
        // 显式关窗格：登记用户关闭（不得触发重连）并撤掉在途重连
        cancelReconnect(slotID: slotID)
        if let session = tabItems[idx].panes[k].session {
            userClosedSessions.insert(session.id)
            Task { await session.close() }
            unregisterPane(session)
        }
        tabItems[idx].panes.remove(at: k)
        // 布局树窗格索引重排：>k 的索引减一，k 本身剔除；单侧为空时提升另一侧
        tabItems[idx].layout = Self.removingPane(k, from: tabItems[idx].layout) ?? .pane(0)
        if tabItems[idx].focusedPane == k {
            tabItems[idx].focusedPane = 0
        } else if tabItems[idx].focusedPane > k {
            tabItems[idx].focusedPane -= 1
        }
        reconcileSftpTargets()
    }

    /// 会话结束（logout/SSH 断开）：槽位保留并回到空窗格引导页；显式 × 才彻底关窗格
    func endPaneSession(_ session: TerminalSession) {
        unregisterPane(session)
        guard let idx = tabItems.firstIndex(where: { $0.panes.contains { $0.session?.id == session.id } }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.session?.id == session.id }) else { return }
        tabItems[idx].panes[k].session = nil
        reconcileSftpTargets()
    }

    /// 关闭单个窗格（M5a）：末窗格退化为关 tab；多窗格时移除该窗格并重排布局树索引
    func closePane(session: TerminalSession) {
        guard let idx = tabItems.firstIndex(where: { $0.panes.contains { $0.session?.id == session.id } }),
              let slot = tabItems[idx].panes.first(where: { $0.session?.id == session.id }) else { return }
        closeSlot(tabID: tabItems[idx].id, slotID: slot.id)
    }

    /// 布局树剔除窗格 k 并重排索引；被剔除侧为唯一子树时返回另一侧（可选链语义）
    static func removingPane(_ k: Int, from node: SplitNode) -> SplitNode? {
        switch node {
        case .pane(let i):
            if i == k { return nil }
            return .pane(i > k ? i - 1 : i)
        case .split(let axis, let ratio, let top, let bottom):
            let t = removingPane(k, from: top)
            let b = removingPane(k, from: bottom)
            switch (t, b) {
            case (let t?, let b?):
                return .split(axis: axis, ratio: ratio, top: t, bottom: b)
            case (let t?, nil):
                return t
            case (nil, let b?):
                return b
            default:
                return nil
            }
        }
    }


#if DEBUG
    /// 离线测试：仅替换槽位的重连配置为虚构 SSH 配置，不创建会话、不拨号。
    func setReconnectConfigForTesting(slotID: UUID, config: SessionConfigSwift) {
        guard let tabIdx = tabItems.firstIndex(where: { $0.panes.contains { $0.id == slotID } }),
              let paneIdx = tabItems[tabIdx].panes.firstIndex(where: { $0.id == slotID }) else { return }
        tabItems[tabIdx].panes[paneIdx].reconnectConfig = config
        tabItems[tabIdx].reconnectConfig = config
    }

    /// 离线测试：读取指定槽位的重连相位、尝试次数与调度任务存在性。
    func reconnectDiagnosticsForTesting(slotID: UUID) -> (phase: ReconnectPhase?, attempts: Int?, hasTask: Bool) {
        (reconnectStates[slotID], reconnectAttempts[slotID], reconnectTasks[slotID] != nil)
    }
#endif
}
