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

    var sessions: [TerminalSession] { tabItems.flatMap(\.panes) }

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
            do {
                let session = try TerminalSession(config: config)
                await session.start()
                await MainActor.run {
                    let item = TabItem(id: session.id, session: session, title: title, kind: kind,
                                       reconnectConfig: config)
                    self.tabItems.append(item)
                    self.selectedTabID = item.id
                }
            } catch {
                await MainActor.run {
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
            do {
                let session = try TerminalSession(config: config)
                await session.start()
                await MainActor.run {
                    if let idx = self.tabItems.firstIndex(where: { $0.id == item.id }) {
                        self.tabItems[idx].panes.append(session)
                        self.tabItems[idx].focusedPane = self.tabItems[idx].panes.count - 1
                    }
                }
            } catch {
                await MainActor.run {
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
}
