import Foundation
import Observation

/// 会话仓库：窗口内全部终端会话的创建、寻址与销毁（设计文档 5.1）
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [TerminalSession] = []

    /// 新建本地会话
    func newLocalSession() {
        let config = SessionConfigSwift.local()
        do {
            let session = try TerminalSession(config: config)
            Task { await session.start() }
            sessions.append(session)
        } catch {
            NSLog("[Squall] 创建本地会话失败: %@", "\(error)")
        }
    }

    /// 关闭并移除会话
    func close(_ session: TerminalSession) {
        Task {
            await session.close()
        }
        sessions.removeAll { $0.id == session.id }
    }
}
