import Foundation
import Observation

/// 会话仓库：窗口内全部终端会话的创建、寻址与销毁（设计文档 5.1）
@MainActor
final class SessionStore: ObservableObject {
    struct TabItem: Identifiable {
        let id: UUID
        let session: TerminalSession
        let title: String
        let kind: String
    }

    @Published private(set) var tabItems: [TabItem] = []
    @Published var selectedTabID: UUID?
    @Published var lastError: String?

    var sessions: [TerminalSession] { tabItems.map(\.session) }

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
                    let item = TabItem(id: session.id, session: session, title: title, kind: kind)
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

    /// 关闭并移除会话
    func close(_ session: TerminalSession) {
        Task {
            await session.close()
        }
        tabItems.removeAll { $0.id == session.id }
        if selectedTabID == session.id {
            selectedTabID = tabItems.last?.id
        }
    }
}
