import Foundation
import Observation

/// SFTP 会话能力边界：生产由 TerminalSession 提供，隔离测试可注入替身
protocol SftpSessionBridging: AnyObject, Sendable {
    var id: UUID { get }
    func subscribeSftpEvents() async -> AsyncStream<ScEvent>
    func sftpTaskNewBridge(_ task: [String: Any]) throws -> Int64
    func sftpCancelBridge(taskId: Int64)
    func sftpCallBridge(_ op: [String: Any]) throws -> [String: Any]
}

extension TerminalSession: SftpSessionBridging {}

// MARK: - 传输队列（M2b：进度/暂停/续传/取消、冲突四选、传输历史）

/// 传输条目
struct TransferItem: Identifiable {
    enum Kind: String { case upload = "↑", download = "↓" }
    enum State: String {
        case queued, running, paused, done, failed, cancelled
    }

    let id = UUID()
    /// 归属会话：task_id 仅会话内唯一，队列又是窗口级共享，
    /// 必须按条目记会话（曾用「最后一个入队的会话」，多 tab 时把 A 主机的排队任务发到 B 主机）
    let session: any SftpSessionBridging
    /// Rust 任务号（running 期间有效）
    var taskId: Int64?
    let kind: Kind
    let localPath: String
    let remotePath: String
    /// 完整文件大小（不叠加 offset；曾写成 total + offset，续传进度永远到不了 100%）
    var total: UInt64
    /// 续传偏移（暂停后再入队时用）
    var offset: UInt64
    var transferred: UInt64
    var speed: UInt64 = 0
    var state: State
    var message: String = ""
    /// 完成/失败停留计时（浮窗展示数秒后移除）
    var finishedAt: Date?
    /// 任务号尚在受理中（窗口期内的暂停/继续要等它落定，避免双任务同写）
    var creating = false

    /// 暂停回执迟迟不回（取消被网络阻塞拖住）时为 true，仅供 UI 提示，不影响状态机
    var pauseStalled = false
    /// 完成回调（外部编辑器「下载后打开」等一次性挂载点；成功 true，失败/取消 false）
    var onFinish: ((Bool) -> Void)?
    var batchResult: ((State, String) -> Void)?
    var displayName: String?

    var sessionId: UUID { session.id }

    /// 显示名（取路径尾段）
    var name: String {
        if let displayName { return displayName }
        let source = kind == .upload ? localPath : remotePath
        return (source as NSString).lastPathComponent
    }

    /// 进度 0~1
    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(transferred) / Double(total))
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
    var batch = false
    var protectedTarget = false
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

extension TransferHistoryEntry {
    /// 旧记录只保存回传快照路径，按远端目标名显示，保持历史文件格式不变。
    var displayName: String {
        let source = kind == "↑" ? localPath : remotePath
        if source.isEmpty { return "" }
        let base = (source as NSString).lastPathComponent
        if kind == "↑", ExternalEditStore.isUploadSnapshotFileName(base) {
            let remote = (remotePath as NSString).lastPathComponent
            return remote.isEmpty ? base : remote
        }
        return base
    }
}

/// 传输队列：串行执行（一次一个任务，对齐参考实现 行为），暂停=取消+记偏移，续传=偏移重入队
@MainActor
final class TransferQueue: ObservableObject {
    @Published private(set) var items: [TransferItem] = []
    @Published private(set) var history: [TransferHistoryEntry] = []
    @Published var currentConflict: ConflictRequest?
    var preparing: [UUID: () -> Void] = [:]
    var reserved: Set<Data> = []

    func occupied(_ key: Data) -> Bool {
        reserved.contains(key) || items.contains {
            $0.finishedAt == nil && SftpBatch.key($0.kind, $0.sessionId, $0.kind == .upload ? $0.remotePath : $0.localPath) == key
        }
    }

    /// 完成/失败在浮窗的停留时长（秒）
    static let finishedGrace: TimeInterval = 4

    /// 悬挂的冲突决策（applyAll 批量应用）
    private var batchDecision: ConflictDecision?

    /// 完成态清扫任务（有停留条目时存活）
    private var sweepTask: Task<Void, Never>?

    /// 早到传输结果：仅受理窗口（任务号尚未回填）按会话 + 任务号暂存，由 pump 消费或清理
    private struct SessionTaskKey: Hashable {
        let sessionId: UUID
        let taskId: Int64
    }

    private struct EarlyFinish {
        let ok: Bool
        let code: Int32
        let message: String
    }

    private var earlyFinishes: [SessionTaskKey: EarlyFinish] = [:]

    /// 默认历史文件地址（真实数据目录）；单测经初始化参数注入临时路径，不得直写真实目录
    private static let defaultHistoryURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Squall", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("transfer-history.json")
    }()

    /// 本实例使用的历史文件地址（默认取 defaultHistoryURL）
    private let historyURL: URL
    private let defaults: UserDefaults

    /// 拖放行为设置（ask/overwrite/skip/merge；附录 A dragDropBehavior）
    var dragDropBehavior: String {
        defaults.string(forKey: "dragDropBehavior") ?? "ask"
    }

    init(historyURL: URL = TransferQueue.defaultHistoryURL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.historyURL = historyURL
        loadHistory()
    }

    // MARK: - 队列

    /// 入队并驱动执行
    func enqueue(_ kind: TransferItem.Kind, localPath: String, remotePath: String,
                 total: UInt64, offset: UInt64, session: any SftpSessionBridging,
                 displayName: String? = nil,
                 batchResult: ((TransferItem.State, String) -> Void)? = nil,
                 onFinish: ((Bool) -> Void)? = nil) async {
        var item = TransferItem(
            session: session, taskId: nil, kind: kind, localPath: localPath, remotePath: remotePath,
            total: total > 0 ? max(total, offset) : 0, offset: offset,
            transferred: offset,
            state: .queued
        )
        item.onFinish = onFinish
        item.batchResult = batchResult
        if batchResult == nil && occupied(SftpBatch.key(kind, session.id, kind == .upload ? remotePath : localPath)) {
            ToastManager.shared.show(.error, L10n.t("sftp.batch.busy"))
            onFinish?(false)
            return
        }
        item.displayName = displayName
        items.append(item)
        await pump()
    }

    /// 驱动队列：串行启动队首任务
    private func pump() async {
        guard !items.contains(where: { $0.state == .running }) else { return }
        // taskId 未清空的条目仍在等取消确认（暂停后立刻继续的窗口），跳过避免同一条目双写
        guard let idx = items.firstIndex(where: { $0.state == .queued && $0.taskId == nil }) else { return }
        // 先置 running 再 await：并发 enqueue 时不会重复启动同一任务
        items[idx].state = .running
        items[idx].creating = true
        let item = items[idx]
        let session = item.session
        let kind = item.kind == .upload ? "upload" : "download"
        let localPathArg = item.localPath
        let remotePathArg = item.remotePath
        let startOffset = item.offset
        defer {
            if !items.contains(where: { $0.sessionId == session.id && $0.creating }) {
                earlyFinishes = earlyFinishes.filter { $0.key.sessionId != session.id }
            }
        }
        let taskId: Int64
        do {
            taskId = try await Task.detached(priority: .userInitiated) {
                try session.sftpTaskNewBridge([
                    "kind": kind,
                    "local": localPathArg,
                    "remote": remotePathArg,
                    "offset": startOffset,
                ] as [String: Any])
            }.value
        } catch {
            guard let i = items.firstIndex(where: { $0.id == item.id }) else {
                await pump()
                return
            }
            if items[i].state == .cancelled {
                let removed = items.remove(at: i)
                removed.batchResult?(.cancelled, "")
                await pump()
                return
            }
            items[i].state = .failed
            items[i].creating = false
            let text = "\(error)"
            items[i].finishedAt = Date()
            items[i].message = text
            let onFinish = items[i].onFinish
            items[i].onFinish = nil
            appendHistory(items[i], ok: false, message: text)
            scheduleSweep()
            if let result = items[i].batchResult {
                items[i].batchResult = nil
                result(.failed, text)
            } else {
                ToastManager.shared.show(.error, L10n.t("toast.transferFailed", text.isEmpty ? items[i].name : text))
            }
            onFinish?(false)
            await pump()
            return
        }
        guard let i = items.firstIndex(where: { $0.id == item.id }) else {
            // 任务受理期间条目被取消：撤销刚创建的 Rust 任务，并丢弃可能早到的结果
            await Task.detached { session.sftpCancelBridge(taskId: taskId) }.value
            await pump()
            return
        }
        items[i].creating = false
        items[i].taskId = taskId
        if let early = takeEarlyFinish(sessionId: session.id, taskId: taskId) {
            finish(taskId: taskId, sessionId: session.id, ok: early.ok,
                   code: early.code, message: early.message)
        } else if items[i].state == .paused || items[i].state == .cancelled {
            // 创建中暂停也要让完成事件能命中该条目，成功抢先时仍结算原回调。
            await Task.detached { session.sftpCancelBridge(taskId: taskId) }.value
            scheduleStallWatch(item.id, pausedTaskId: taskId)
            await pump()
        }
    }

    // MARK: - 事件驱动（SftpStore 泵转发）

    func update(taskId: Int64, sessionId: UUID, transferred: UInt64, total: UInt64, speed: UInt64) {
        guard let idx = items.firstIndex(where: { $0.taskId == taskId && $0.sessionId == sessionId }) else { return }
        // 暂停中的条目正在等取消确认，迟到的事件不再刷新进度
        guard items[idx].state != .paused else { return }
        items[idx].transferred = transferred
        // Rust 侧 total 是完整文件大小（权威值）；stat 失败时 Swift 侧为 0，用事件值补
        if total > 0 { items[idx].total = total }
        items[idx].speed = speed
    }

    func finish(taskId: Int64, sessionId: UUID, ok: Bool, code: Int32, message: String) {
        guard let idx = items.firstIndex(where: { $0.taskId == taskId && $0.sessionId == sessionId }) else {
            // 尚未回填任务号（受理窗口）：按会话 + 任务号暂存，等 pump 返回后消费；
            // 条目已被取消/移除：仍要驱动队列，否则后续排队项永久停摆
            rememberEarlyFinish(sessionId: sessionId, taskId: taskId, ok: ok, code: code, message: message)
            Task { await pump() }
            return
        }
        var item = items[idx]
        item.taskId = nil
        item.speed = 0
        let isPauseReceipt = !ok && code == 4004 && item.state == .paused
        if item.state == .cancelled {
            items.remove(at: idx)
            item.batchResult?(.cancelled, "")
            Task { await pump() }
            return
        }
        if ok {
            item.state = .done
            item.transferred = item.total
            item.finishedAt = Date()
            appendHistory(item, ok: true, message: "")
        } else if isPauseReceipt {
            // 暂停触发的取消：保留偏移与暂停态，等用户继续（回执已到，「暂停中」提示撤掉）
            item.pauseStalled = false
        } else if code == 4004 {
            item.state = .cancelled
        } else {
            item.state = .failed
            item.message = message
            item.finishedAt = Date()
            appendHistory(item, ok: false, message: message)
            // 失败可见性：此前失败只写 history 文件，UI 无任何提示（「点了没反应」的体验放大器）
            if item.batchResult == nil {
                ToastManager.shared.show(.error, L10n.t("toast.transferFailed", message.isEmpty ? item.name : message))
            }
        }
        if isPauseReceipt {
            // 暂停回执不是最终结束：不取走 onFinish，留给继续后的真正终态结算
            items[idx] = item
            Task { await pump() }
            return
        }
        // 完成回调先取出再置空：回调里可能重新入队（外部编辑器回传），且保证只结算一次
        let result = item.batchResult
        item.batchResult = nil
        let onFinish = item.onFinish
        item.onFinish = nil
        if item.state == .cancelled {
            items.remove(at: idx)
        } else {
            items[idx] = item
            if item.finishedAt != nil { scheduleSweep() }
        }
        result?(item.state, message)
        onFinish?(ok)
        Task { await pump() }
    }

    /// 早到结果仅在受理窗口暂存：该会话存在等待任务号的条目才收纳，防止迟到编号堆积
    private func rememberEarlyFinish(sessionId: UUID, taskId: Int64, ok: Bool, code: Int32, message: String) {
        guard items.contains(where: {
            $0.sessionId == sessionId && $0.creating && $0.taskId == nil
        }) else { return }
        let key = SessionTaskKey(sessionId: sessionId, taskId: taskId)
        if earlyFinishes[key] == nil {
            earlyFinishes[key] = EarlyFinish(ok: ok, code: code, message: message)
        }
    }

    private func takeEarlyFinish(sessionId: UUID, taskId: Int64) -> EarlyFinish? {
        earlyFinishes.removeValue(forKey: SessionTaskKey(sessionId: sessionId, taskId: taskId))
    }

    /// 一次性摘除匹配条目的完成回调并清空字段，避免重入或重复结算
    private func drainOnFinish(where predicate: (TransferItem) -> Bool) -> [(Bool) -> Void] {
        var callbacks: [(Bool) -> Void] = []
        for idx in items.indices where predicate(items[idx]) {
            if let result = items[idx].batchResult {
                items[idx].batchResult = nil
                callbacks.append { _ in result(.cancelled, "") }
            }
            if let callback = items[idx].onFinish {
                callbacks.append(callback)
                items[idx].onFinish = nil
            }
        }
        return callbacks
    }

    // MARK: - 用户操作

    /// 暂停：取消任务并记录已传偏移
    func pause(_ item: TransferItem) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard items[idx].state == .running else { return }
        items[idx].state = .paused
        items[idx].offset = items[idx].transferred
        items[idx].speed = 0
        items[idx].pauseStalled = false
        if let tid = items[idx].taskId {
            let session = items[idx].session
            await Task.detached { session.sftpCancelBridge(taskId: tid) }.value
            scheduleStallWatch(item.id, pausedTaskId: tid)
        }
        // 放行兜底：回执（finish 内的 pump）与 1s 定时器谁先到谁拉起队首。
        // 取消回执受 chunk 边界与 60s 请求超时约束，链路抖动时可能很慢，队列不能一直等
        scheduleReleasePump()
    }

    /// 1s 后无条件尝试放行队首（pump 幂等：有 running 项时空转）
    private func scheduleReleasePump() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self?.pump()
        }
    }

    /// 回执等待监视：30s 仍未确认则标记「停止中（网络阻塞）」。
    /// 刻意不清 taskId —— 上传续传按内存 offset 追加写，提前放开会让远端重复字节（方案 4.3）
    private func scheduleStallWatch(_ id: UUID, pausedTaskId: Int64) {
        Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                guard let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                // 回执已到（taskId 被清）或已续传出新任务：都不再算「卡住」
                if self.items[idx].taskId != pausedTaskId || self.items[idx].state != .paused {
                    return
                }
            }
            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
            if self.items[idx].taskId == pausedTaskId, self.items[idx].state == .paused {
                self.items[idx].pauseStalled = true
            }
        }
    }

    /// 续传：paused -> queued（按原队列位置重新参与调度）
    func resume(_ item: TransferItem) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        // taskId 未清空说明旧任务的取消确认还没回来，此时重开会让两个任务同时写同一文件
        guard items[idx].state == .paused, items[idx].taskId == nil, !items[idx].creating else { return }
        // 保留暂停时的进度，核心核对实际残片后从正确位置续传。
        items[idx].pauseStalled = false
        items[idx].state = .queued
        await pump()
    }

    /// 取消：移除条目（运行中先取消任务），并驱动下一个排队任务
    func cancel(_ item: TransferItem) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard items[idx].finishedAt == nil, items[idx].state != .cancelled else { return }
        let taskId = items[idx].taskId
        let session = items[idx].session
        let onFinish = items[idx].onFinish
        items[idx].onFinish = nil
        if taskId != nil || items[idx].creating {
            items[idx].state = .cancelled
        } else {
            let removed = items.remove(at: idx)
            removed.batchResult?(.cancelled, "")
        }
        onFinish?(false)
        if let taskId {
            await Task.detached { session.sftpCancelBridge(taskId: taskId) }.value
        }
        await pump()
    }

    /// 取消全部排队项（进行中/已暂停不动）
    func cancelQueued() {
        for stop in Array(preparing.values) { stop() }
        // 回调失败：外部编辑器的等待方不能在静默移除后永久悬挂
        let callbacks = drainOnFinish { $0.state == .queued }
        items.removeAll { $0.state == .queued }
        callbacks.forEach { $0(false) }
        Task { await pump() }
    }

    /// 会话结束：清掉该会话的全部条目（含停留态）与早到结果，让其他会话的队列继续
    func dropSession(_ sessionId: UUID) {
        preparing.removeValue(forKey: sessionId)?()
        earlyFinishes = earlyFinishes.filter { $0.key.sessionId != sessionId }
        let callbacks = drainOnFinish { $0.sessionId == sessionId }
        items.removeAll { $0.sessionId == sessionId }
        callbacks.forEach { $0(false) }
        Task { await pump() }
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
    func recordSkipped(kind: TransferItem.Kind, localPath: String, remotePath: String) {
        insertHistory(TransferHistoryEntry(
            kind: kind.rawValue, localPath: localPath, remotePath: remotePath,
            size: 0, finishedAt: Date(), ok: true,
            message: L10n.t("sftp.skippedSameSize")
        ))
    }

    /// 可见条目（活动态 + 完成/失败停留态）
    var visibleItems: [TransferItem] {
        items.filter { $0.state != .cancelled }
    }

    // MARK: - 完成态清扫

    private func scheduleSweep() {
        guard sweepTask == nil else { return }
        sweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                let now = Date()
                self.items.removeAll { item in
                    guard let finishedAt = item.finishedAt else { return false }
                    return now.timeIntervalSince(finishedAt) >= Self.finishedGrace
                }
                if !self.items.contains(where: { $0.finishedAt != nil }) { break }
            }
            self?.sweepTask = nil
        }
    }

    // MARK: - 历史

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    private func appendHistory(_ item: TransferItem, ok: Bool, message: String) {
        insertHistory(TransferHistoryEntry(
            kind: item.kind.rawValue,
            localPath: item.localPath,
            remotePath: item.remotePath,
            size: item.total,
            finishedAt: Date(),
            ok: ok,
            message: message
        ))
    }

    private func insertHistory(_ entry: TransferHistoryEntry) {
        history.insert(entry, at: 0)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        saveHistory()
    }

    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL),
              let list = try? JSONDecoder().decode([TransferHistoryEntry].self, from: data)
        else { return }
        history = list
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }
}
