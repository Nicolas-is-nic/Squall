import Foundation
import Observation

/// 会话仓库：窗口内全部终端会话的创建、寻址与销毁（设计文档 5.1）
@MainActor
final class SessionStore: ObservableObject {
    struct TabItem: Identifiable {
        let id: UUID
        /// 多窗格（M5a 分屏）：首窗格为主会话（tab 标题取主会话）
        var panes: [TerminalSession]
        let title: String
        let kind: String
        /// 当前布局树（preset.build() 产物，比例可被拖动改写）
        var layout: SplitNode
        var focusedPane: Int = 0
        /// SFTP 页开关（每 tab 独立；新会话默认终端页，切换不影响其他 tab 的传输）
        var showsSftp = false
        /// M5b：断线重连用的原始配置
        var reconnectConfig: SessionConfigSwift?

        var session: TerminalSession { panes[0] }

        init(id: UUID = UUID(), session: TerminalSession, title: String, kind: String,
             layout: SplitNode = .pane(0), reconnectConfig: SessionConfigSwift? = nil) {
            self.id = id
            self.panes = [session]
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
    var sessions: [TerminalSession] { tabItems.flatMap(\.panes) }

    /// 切换指定 tab 的 SFTP 页
    func toggleSftp(tabID: UUID) {
        guard let idx = tabItems.firstIndex(where: { $0.id == tabID }) else { return }
        tabItems[idx].showsSftp.toggle()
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
                    self.markConnected(session)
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
    func close(_ session: TerminalSession) {
        let item = tabItems.first { item in item.panes.contains { $0.id == session.id } }
        guard let item else { return }
        closeTab(item)
    }

    /// 关闭整个 tab
    func closeTab(_ item: TabItem) {
        Task {
            for pane in item.panes {
                unregisterPane(pane)
                await pane.close()
            }
        }
        tabItems.removeAll { $0.id == item.id }
        if selectedTabID == item.id {
            selectedTabID = tabItems.last?.id
        }
    }

    /// 分屏：往当前 tab 加窗格（M5a；kind 由布局槽位决定）
    func addPane(to item: TabItem, config: SessionConfigSwift) {
        let kind = config.kind
        let title = kind == "ssh" ? (config.ssh?.host ?? "ssh") : L10n.t("tab.local")
        Task.detached(priority: .userInitiated) {
            var created: TerminalSession?
            do {
                let session = try TerminalSession(config: config)
                created = session
                await MainActor.run { self.registerPane(session, config: config) }
                await session.start()
                await MainActor.run {
                    if let idx = self.tabItems.firstIndex(where: { $0.id == item.id }) {
                        self.tabItems[idx].panes.append(session)
                        self.tabItems[idx].focusedPane = self.tabItems[idx].panes.count - 1
                    }
                    self.markConnected(session)
                }
            } catch {
                let failed = created
                await MainActor.run {
                    // 同 newSession：失败窗格反注册状态链
                    if let failed { self.unregisterPane(failed) }
                    self.lastError = "\(error)"
                }
            }
        }
        _ = title
    }

    /// 应用布局预设（补足/收敛窗格由调用方驱动）
    func applyPreset(_ preset: SplitPreset, to item: TabItem) {
        guard let idx = tabItems.firstIndex(where: { $0.id == item.id }) else { return }
        let need = preset.paneCount
        let have = tabItems[idx].panes.count
        tabItems[idx].layout = preset.build()
        if have < need {
            // 补本地窗格（分屏新开默认本地终端；SSH 经显式入口）
            for _ in have..<need {
                addPane(to: tabItems[idx], config: SessionConfigSwift.local())
            }
        }
    }

    /// 比例拖动回调（写回布局树）
    func setRatio(path: String, ratio: Double, in item: TabItem) {
        guard let idx = tabItems.firstIndex(where: { $0.id == item.id }) else { return }
        tabItems[idx].layout = applyRatio(tabItems[idx].layout, path: path, ratio: ratio)
    }

    private func applyRatio(_ node: SplitNode, path: String, ratio: Double) -> SplitNode {
        guard !path.isEmpty else { return node }
        switch node {
        case .pane:
            return node
        case .split(let axis, let old, let top, let bottom):
            let head = path.first!
            let rest = String(path.dropFirst())
            if head == "l" {
                let newTop = rest.isEmpty ? top : applyRatio(top, path: rest, ratio: ratio)
                let r = rest.isEmpty ? ratio : old
                return .split(axis: axis, ratio: r, top: newTop, bottom: bottom)
            } else {
                let newBottom = rest.isEmpty ? bottom : applyRatio(bottom, path: rest, ratio: ratio)
                let r = rest.isEmpty ? ratio : old
                return .split(axis: axis, ratio: r, top: top, bottom: newBottom)
            }
        }
    }
    /// 关闭单个窗格（M5a）：末窗格退化为关 tab；多窗格时移除该窗格并重排布局树索引
    func closePane(session: TerminalSession) {
        guard let idx = tabItems.firstIndex(where: { $0.panes.contains { $0.id == session.id } }) else { return }
        guard tabItems[idx].panes.count > 1 else {
            closeTab(tabItems[idx])
            return
        }
        guard let k = tabItems[idx].panes.firstIndex(where: { $0.id == session.id }) else { return }
        Task { await session.close() }
        unregisterPane(session)
        tabItems[idx].panes.remove(at: k)
        // 布局树窗格索引重排：>k 的索引减一，k 本身剔除；单侧为空时提升另一侧
        tabItems[idx].layout = Self.removingPane(k, from: tabItems[idx].layout) ?? .pane(0)
        if tabItems[idx].focusedPane == k {
            tabItems[idx].focusedPane = 0
        } else if tabItems[idx].focusedPane > k {
            tabItems[idx].focusedPane -= 1
        }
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
