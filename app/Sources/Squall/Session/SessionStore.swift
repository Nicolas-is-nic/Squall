import Foundation
import Observation

/// 会话仓库：窗口内全部终端会话的创建、寻址与销毁（设计文档 5.1）
@MainActor
final class SessionStore: ObservableObject {
    /// 窗格槽位（M5a）：id 为槽位稳定标识；session 为 nil 时渲染连接引导页
    struct PaneSlot: Identifiable {
        let id: UUID
        var session: TerminalSession?

        init(id: UUID = UUID(), session: TerminalSession? = nil) {
            self.id = id
            self.session = session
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
        /// M5b：断线重连用的原始配置
        var reconnectConfig: SessionConfigSwift?

        /// 主会话（首个槽位；空窗格 tab 为 nil）
        var session: TerminalSession? { panes.first?.session }

        init(id: UUID = UUID(), session: TerminalSession, title: String, kind: String,
             layout: SplitNode = .pane(0), reconnectConfig: SessionConfigSwift? = nil) {
            self.id = id
            self.panes = [PaneSlot(session: session)]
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
    func markConnected(_ session: TerminalSession) {
        sessionStates[session.id] = .connected
    }

    /// 收到 session_closed 后置 closed（spec §5.2；曾全仓无人写该相位成死码——
    /// 断开圆点靠 tab 关闭兜底存在短暂绿点窗口，review P2）
    func markClosed(_ session: TerminalSession) {
        sessionStates[session.id] = .closed
    }

    /// 窗格移除时清理状态链（tab/窗格消失 → 侧栏回占位态）
    private func unregisterPane(_ session: TerminalSession) {
        sessionStates.removeValue(forKey: session.id)
        sessionMetas.removeValue(forKey: session.id)
    }
    var sessions: [TerminalSession] { tabItems.flatMap(\.panes).compactMap(\.session) }

    /// 切换指定 tab 的 SFTP 页
    func toggleSftp(tabID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }) else { return }
        tabItems[idx].showsSftp.toggle()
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

    /// 新建本地会话
    func newLocalSession() {
        newSession(SessionConfigSwift.local())
    }

    /// 按配置新建会话（本地/SSH），创建在后台线程（SSH 连接阻塞至 shell 建立）
    func newSession(_ config: SessionConfigSwift) {
        let kind = config.kind
        let title = kind == "ssh"
            ? "\(config.ssh?.host ?? "ssh")"
            : L10n.t("tab.local")
        Task.detached(priority: .userInitiated) {
            var created: TerminalSession?
            do {
                let session = try TerminalSession(config: config)
                created = session
                await MainActor.run { self.registerPane(session, config: config) }
                await session.start()
                await MainActor.run {
                    let item = TabItem(id: session.id, session: session, title: title, kind: kind,
                                       reconnectConfig: config)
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
    }

    /// 空窗格连接（引导页选择后调用）：建连流程与 newSession 相同，结果写回指定槽位
    func connectPane(tabID: UUID, slotID: UUID, config: SessionConfigSwift) {
        Task.detached(priority: .userInitiated) {
            var created: TerminalSession?
            do {
                let session = try TerminalSession(config: config)
                created = session
                await MainActor.run { self.registerPane(session, config: config) }
                await session.start()
                await MainActor.run {
                    guard let idx = self.tabItems.firstIndex(where: { $0.id == tabID }),
                          let k = self.tabItems[idx].panes.firstIndex(where: { $0.id == slotID }) else {
                        // 槽位已消失（tab/窗格关闭）：回收刚建的会话
                        self.unregisterPane(session)
                        Task { await session.close() }
                        return
                    }
                    self.tabItems[idx].panes[k].session = session
                    self.tabItems[idx].focusedPane = k
                }
            } catch {
                let failed = created
                await MainActor.run {
                    if let failed { self.unregisterPane(failed) }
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
    }

    /// 焦点切到指定槽位（空窗格引导页点击时用）
    func focusSlot(tabID: UUID, slotID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.id == slotID }),
              tabItems[idx].focusedPane != k else { return }
        tabItems[idx].focusedPane = k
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
        if let session = tabItems[idx].panes[k].session {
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
    }

    /// 会话结束（logout/SSH 断开）：槽位保留并回到空窗格引导页；显式 × 才彻底关窗格
    func endPaneSession(_ session: TerminalSession) {
        unregisterPane(session)
        guard let idx = tabItems.firstIndex(where: { $0.panes.contains { $0.session?.id == session.id } }),
              let k = tabItems[idx].panes.firstIndex(where: { $0.session?.id == session.id }) else { return }
        tabItems[idx].panes[k].session = nil
        tabItems[idx].focusedPane = k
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

}
