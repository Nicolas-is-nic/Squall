import Foundation
import Observation

// MARK: - 传输队列（M2b：进度/暂停/续传/取消、冲突四选、传输历史）

/// 传输条目
struct TransferItem: Identifiable {
    enum Kind: String { case upload = "↑", download = "↓" }
    enum State: String {
        case queued, running, paused, done, failed, cancelled
    }

    let id = UUID()
    /// 所属会话（task_id 仅会话内唯一，多会话并存时必须带会话维度匹配，
    /// 否则 B 会话列目录的 task 完成事件会误杀 A 会话进行中的同名号传输）
    let sessionId: UUID
    /// Rust 任务号（running 期间有效）
    var taskId: Int64?
    let kind: Kind
    let localPath: String
    let remotePath: String
    var total: UInt64
    /// 续传偏移（暂停后再入队时用）
    var offset: UInt64
    var transferred: UInt64
    var speed: UInt64 = 0
    var state: State
    var message: String = ""

    /// 显示名（取路径尾段）
    var name: String {
        let source = kind == .upload ? localPath : remotePath
        return (source as NSString).lastPathComponent
    }

    /// 进度 0~1
    var fraction: Double {
        guard total > 0 else { return 0 }
        return Double(transferred) / Double(total)
    }
}

/// 冲突决策（四选：合并/覆盖/重命名/跳过）
enum ConflictDecision: Equatable {
    case merge
    case overwrite
    case renameTo(String)
    case skip
}

/// 冲突请求描述（UI 呈现用）
struct ConflictRequest: Identifiable {
    let id = UUID()
    let name: String
    let isUpload: Bool
    let sourceSize: UInt64
    let destSize: UInt64
    var continuation: CheckedContinuation<ConflictDecision, Never>?
}

/// 历史记录（持久化形态）
struct TransferHistoryEntry: Codable, Identifiable {
    var id = UUID()
    let kind: String
    let localPath: String
    let remotePath: String
    let size: UInt64
    let finishedAt: Date
    let ok: Bool
    let message: String
}

/// 传输队列：串行执行（一次一个任务，对齐参考实现 行为），暂停=取消+记偏移，续传=偏移重入队
@MainActor
final class TransferQueue: ObservableObject {
    @Published private(set) var items: [TransferItem] = []
    @Published private(set) var history: [TransferHistoryEntry] = []
    @Published var currentConflict: ConflictRequest?

    /// 悬挂的冲突决策（applyAll 批量应用）
    private var batchDecision: ConflictDecision?

    private var session: TerminalSession?

    private static let historyURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Squall", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("transfer-history.json")
    }()

    /// 拖放行为设置（ask/overwrite/skip/merge；附录 A dragDropBehavior）
    var dragDropBehavior: String {
        UserDefaults.standard.string(forKey: "dragDropBehavior") ?? "ask"
    }

    init() {
        loadHistory()
    }

    // MARK: - 队列

    /// 入队并驱动执行
    func enqueue(_ kind: TransferItem.Kind, localPath: String, remotePath: String,
                 total: UInt64, offset: UInt64, session: TerminalSession) async {
        self.session = session
        let item = TransferItem(
            sessionId: session.id, taskId: nil, kind: kind, localPath: localPath, remotePath: remotePath,
            total: total + offset, offset: offset,
            transferred: offset,
            state: offset > 0 && offset >= total + offset ? .done : .queued
        )
        items.append(item)
        await pump()
    }

    /// 驱动队列：串行启动队首任务
    private func pump() async {
        guard !items.contains(where: { $0.state == .running }) else { return }
        guard let idx = items.firstIndex(where: { $0.state == .queued }) else { return }
        guard let session else { return }
        var item = items[idx]
        let sessionForStart = session
        let kind = item.kind == .upload ? "upload" : "download"
        let startOffset = item.offset
        let localPathArg = item.localPath
        let remotePathArg = item.remotePath
        let taskId: Int64
        do {
            taskId = try await Task.detached(priority: .userInitiated) {
                try sessionForStart.sftpTaskNewBridge([
                    "kind": kind,
                    "local": localPathArg,
                    "remote": remotePathArg,
                    "offset": startOffset,
                ] as [String: Any])
            }.value
        } catch {
            item.state = .failed
            item.message = "\(error)"
            items[idx] = item
            await pump()
            return
        }
        item.taskId = taskId
        item.state = .running
        items[idx] = item
    }

    // MARK: - 事件驱动（SftpStore 泵转发）

    func update(taskId: Int64, sessionId: UUID, transferred: UInt64, total: UInt64, speed: UInt64) {
        guard let idx = items.firstIndex(where: { $0.taskId == taskId && $0.sessionId == sessionId }) else { return }
        items[idx].transferred = transferred
        items[idx].total = max(total, items[idx].total)
        items[idx].speed = speed
    }

    func finish(taskId: Int64, sessionId: UUID, ok: Bool, code: Int32, message: String) {
        guard let idx = items.firstIndex(where: { $0.taskId == taskId && $0.sessionId == sessionId }) else { return }
        var item = items[idx]
        item.taskId = nil
        item.speed = 0
        if ok {
            item.state = .done
            item.transferred = item.total
            appendHistory(item, ok: true, message: "")
        } else if code == 4004, item.state == .paused {
            // 暂停触发的取消：保留偏移，状态已置 paused
        } else if code == 4004 {
            item.state = .cancelled
        } else {
            item.state = .failed
            item.message = message
            appendHistory(item, ok: false, message: message)
            // 失败可见性：此前失败只写 history 文件，UI 无任何提示（「点了没反应」的体验放大器）
            ToastManager.shared.show(.error, L10n.t("toast.transferFailed",
                                                    message.isEmpty ? item.name : "\(item.name) · \(message)"))
        }
        items[idx] = item
        if items[idx].state != .paused {
            items.remove(at: idx)
        }
        Task { await pump() }
    }

    // MARK: - 用户操作

    /// 暂停：取消任务并记录已传偏移
    func pause(_ item: TransferItem) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].state = .paused
        items[idx].offset = items[idx].transferred
        if let tid = items[idx].taskId, let session {
            let s = session
            _ = try? await Task.detached { s.sftpCancelBridge(taskId: tid) }.value
        }
    }

    /// 续传：paused → queued（带偏移重新入队）
    func resume(_ item: TransferItem) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].state = .queued
        await pump()
    }

    /// 取消：移除条目（运行中先取消任务）
    func cancel(_ item: TransferItem) async {
        if let tid = item.taskId, let session {
            let s = session
            _ = try? await Task.detached { s.sftpCancelBridge(taskId: tid) }.value
        }
        items.removeAll { $0.id == item.id }
    }

    /// 冲突决策入口：设置为非 ask 或有批量决策时直接返回；否则挂起等 UI
    func resolveConflict(name: String, kind: TransferItem.Kind, size: UInt64, destSize: UInt64) async -> ConflictDecision {
        if let batch = batchDecision {
            return batch
        }
        if dragDropBehavior == "overwrite" { return .overwrite }
        if dragDropBehavior == "skip" { return .skip }
        // 目录递归批处理场景静默续传（单文件交互弹窗由顶层双击/拖拽触发）
        return await withCheckedContinuation { cont in
            currentConflict = ConflictRequest(
                name: name, isUpload: kind == .upload,
                sourceSize: size, destSize: destSize,
                continuation: cont
            )
        }
    }

    /// UI 提交决策（含全部应用）
    /// 重命名本质逐名（候选名随源文件名变化），批量复用同一字面名会让后续冲突文件
    /// 全部写到同一个「-1」名互相覆盖：applyAll 对 renameTo 不生效，后续冲突重新弹窗逐个确认
    func resolveCurrent(_ decision: ConflictDecision, applyAll: Bool) {
        guard var req = currentConflict else { return }
        currentConflict = nil
        if applyAll, case .renameTo = decision {} else if applyAll {
            batchDecision = decision
        }
        req.continuation?.resume(returning: decision)
        req.continuation = nil
    }


    /// 批量决策作用域结束（传输派发完成）
    func endBatch() {
        batchDecision = nil
    }

    /// 跳过项记历史（同尺寸合并视为完成）
    func recordSkipped(localPath: String, remotePath: String) async {
        appendHistory(TransferItem(
            sessionId: UUID(), taskId: nil, kind: .upload, localPath: localPath, remotePath: remotePath,
            total: 0, offset: 0, transferred: 0, state: .done
        ), ok: true, message: L10n.t("sftp.skippedSameSize"))
    }

    /// 活动项（浮窗展示）
    var activeItems: [TransferItem] {
        items.filter { $0.state == .running || $0.state == .queued || $0.state == .paused }
    }

    // MARK: - 历史

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    private func appendHistory(_ item: TransferItem, ok: Bool, message: String) {
        history.insert(TransferHistoryEntry(
            kind: item.kind.rawValue,
            localPath: item.localPath,
            remotePath: item.remotePath,
            size: item.total,
            finishedAt: Date(),
            ok: ok,
            message: message
        ), at: 0)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        saveHistory()
    }

    private func loadHistory() {
        guard let data = try? Data(contentsOf: Self.historyURL),
              let list = try? JSONDecoder().decode([TransferHistoryEntry].self, from: data)
        else { return }
        history = list
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: Self.historyURL, options: .atomic)
        }
    }
}
