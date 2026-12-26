import Foundation
import Observation

// MARK: - SFTP 远程浏览器（每 SSH 会话一个；事件泵 + 列表/操作 + 传输派发）

/// 远端面板状态与操作：经 SftpBridge 调 Rust，经 SFTP 事件流收结果
@MainActor
final class SftpStore: ObservableObject {
    let session: any SftpSessionBridging

    @Published var path = "/"
    @Published var entries: [FileEntry] = []
    @Published var loading = false
    @Published var errorText: String?
    /// 导航栈（返回用）
    private(set) var backStack: [String] = []

    /// 列表任务完成回调登记（task_id -> 续体）；先到结果后注册走 earlyDone
    private var listWaiters: [Int64: CheckedContinuation<[FileEntry], Error>] = [:]
    private var earlyDone: [Int64: Result<[FileEntry], Error>] = [:]
    /// 正在受理中的列表任务数：仅该窗口接收早到结果，窗口关闭后清理残留
    private var pendingListCreations = 0
    /// 事件流已结束：迟到的任务号不得重新挂起等待者
    private(set) var sessionEnded = false
    private var generation = 0
    @Published private(set) var readyPath: String?
    @Published var preparingCount: Int?
    @Published var batchConflict: ConflictRequest?
    @Published var batchReport: SftpReport?
    var applyBatchDecision = false
    var ready: Bool { !sessionEnded && !loading && readyPath?.utf8.elementsEqual(path.utf8) == true }

    func answer(_ request: ConflictRequest, _ choice: ConflictDecision, _ apply: Bool) {
        guard batchConflict?.id == request.id else { return }
        batchConflict = nil
        applyBatchDecision = apply && !request.protectedTarget
        request.continuation?.resume(returning: choice)
    }

    /// 传输队列（窗口级共享）
    let transfers: TransferQueue

    /// 外部编辑器（该会话的暂存与变更监听）
    let editor = ExternalEditStore()
    /// 回传冲突（编辑期间远端被改）：等 UI 三选
    @Published var editConflict: EditConflict?

    enum EditDecision { case overwrite, discard, saveAsCopy }

    struct EditConflict: Identifiable {
        let id = UUID()
        let item: ExternalEditStore.Item
        var continuation: CheckedContinuation<EditDecision, Never>?
    }

    private let wipeStaging: @MainActor (UUID) -> Void

    init(session: any SftpSessionBridging, transfers: TransferQueue,
         wipeStaging: @escaping @MainActor (UUID) -> Void = { ExternalEditStore.wipeSession($0) }) {
        self.wipeStaging = wipeStaging
        self.session = session
        self.transfers = transfers
        Task { await pumpEvents() }
    }

    // MARK: - 事件泵

    private func pumpEvents() async {
        let stream = await session.subscribeSftpEvents()
        for await event in stream {
            switch event.type {
            case "sftp_task_done":
                handleDone(event)
            case "sftp_task_progress":
                handleProgress(event)
            default:
                break
            }
        }
        // 会话结束：先结束未完成的列表等待并清掉早到结果，迟到任务号不得再挂起
        sessionEnded = true
        readyPath = nil
        failListWaiters()
        earlyDone.removeAll()
        // 清掉该会话的队列条目与外部编辑暂存
        transfers.dropSession(session.id)
        // 冲突对话框还挂着：必须先恢复续体，否则 Task 永久悬挂
        resolveEditConflict(.discard)
        editor.discardAll()
        wipeStaging(session.id)
    }

    private func sessionUnavailableError() -> ScErrorFfi {
        ScErrorFfi(code: 4001, message: L10n.t("sftp.sessionUnavailable"))
    }

    /// 结束所有挂起的列表等待者并清空登记
    private func failListWaiters() {
        let waiters = listWaiters
        listWaiters.removeAll()
        let error = sessionUnavailableError()
        for (_, waiter) in waiters {
            waiter.resume(throwing: error)
        }
    }

    private func handleDone(_ event: ScEvent) {
        guard !sessionEnded else { return }
        guard let taskId = (event.payload["task_id"] as? NSNumber)?.int64Value else { return }
        let ok = event.payload["ok"] as? Bool ?? false
        if let waiter = listWaiters.removeValue(forKey: taskId) {
            waiter.resume(with: listResult(from: event, ok: ok))
            return
        }
        if pendingListCreations > 0, earlyDone[taskId] == nil {
            // list 结果早于等待者注册：成功和失败都在受理窗口内缓存，任务号返回后消费
            earlyDone[taskId] = listResult(from: event, ok: ok)
        }
        // 传输任务完成 → 队列收尾
        transfers.finish(taskId: taskId, sessionId: session.id, ok: ok,
                         code: (event.payload["code"] as? NSNumber)?.int32Value ?? 0,
                         message: event.payload["message"] as? String ?? "")
    }

    private func listResult(from event: ScEvent, ok: Bool) -> Result<[FileEntry], Error> {
        if ok, let entries = listEntries(from: event) {
            return .success(entries)
        }
        return .failure(ScErrorFfi(
            code: (event.payload["code"] as? NSNumber)?.int32Value ?? 4003,
            message: event.payload["message"] as? String ?? L10n.t("sftp.listFailed")
        ))
    }

    private func listEntries(from event: ScEvent) -> [FileEntry]? {
        guard let data = event.payload["data"] as? [String: Any],
              let raw = data["entries"] as? [[String: Any]] else { return nil }
        let entries = raw.map { item in
            FileEntry(
                name: item["name"] as? String ?? "",
                isDir: item["is_dir"] as? Bool ?? false,
                isSymlink: item["is_symlink"] as? Bool ?? false,
                size: (item["size"] as? NSNumber)?.uint64Value ?? 0,
                permissions: (item["permissions"] as? NSNumber)?.uint32Value ?? 0,
                mtime: (item["mtime"] as? NSNumber)?.int64Value ?? 0
            )
        }
        return FileEntrySort.sort(entries)
    }

    private func handleProgress(_ event: ScEvent) {
        guard let taskId = (event.payload["task_id"] as? NSNumber)?.int64Value else { return }
        let transferred = (event.payload["transferred"] as? NSNumber)?.uint64Value ?? 0
        let total = (event.payload["total"] as? NSNumber)?.uint64Value ?? 0
        let speed = (event.payload["speed_bps"] as? NSNumber)?.uint64Value ?? 0
        transfers.update(taskId: taskId, sessionId: session.id, transferred: transferred, total: total, speed: speed)
    }

    // MARK: - 远程操作（全部经后台线程调 C ABI）

    /// 列目录（异步任务经事件往返）
    func list(path: String, showLoading: Bool = true) async throws -> [FileEntry] {
        if sessionEnded { throw sessionUnavailableError() }
        let session = self.session
        pendingListCreations += 1
        let taskId: Int64
        do {
            taskId = try await Task.detached {
                try session.sftpTaskNewBridge(["kind": "list", "path": path])
            }.value
        } catch {
            finishListCreation()
            throw error
        }
        let early = earlyDone.removeValue(forKey: taskId)
        finishListCreation()
        // 受理期间已断线：迟到任务号直接失败，不再登记等待者
        guard !sessionEnded else { throw sessionUnavailableError() }
        // 任务已受理：注册等待者（done 可能先到 → earlyDone 命中）
        if let early {
            return try early.get()
        }
        if showLoading { loading = true }
        defer { if showLoading { loading = false } }
        return try await withCheckedThrowingContinuation { cont in
            // 同一 MainActor 回合内检查 sessionEnded 后立即登记，不会插入断线清理
            listWaiters[taskId] = cont
        }
    }

    /// 关闭一次列表受理窗口：全部返回后丢弃未被消费的早到结果
    private func finishListCreation() {
        pendingListCreations = max(0, pendingListCreations - 1)
        if pendingListCreations == 0 {
            earlyDone.removeAll()
        }
    }

    /// 轻量操作包装（后台线程执行）
    func call(_ op: [String: Any]) async throws -> [String: Any] {
        let session = self.session
        return try await Task.detached {
            try session.sftpCallBridge(op)
        }.value
    }

    // MARK: - 导航

    func open(_ target: String) {
        backStack.append(path)
        path = target
        Task { await reload() }
    }

    func back() {
        guard let last = backStack.popLast() else { return }
        path = last
        Task { await reload() }
    }

    func up() {
        guard path != "/" else { return }
        open(SftpPath.parent(of: path))
    }

    /// 首次进入：home = realpath(".")
    func loadHome() async {
        generation += 1
        let ticket = generation
        readyPath = nil
        loading = true
        do {
            let out = try await call(["op": "realpath", "path": "."])
            guard generation == ticket, !sessionEnded else { return }
            let home = out["path"] as? String ?? "/"
            backStack.removeAll()
            path = home
            await reload()
        } catch {
            guard generation == ticket else { return }
            loading = false
            entries = []
            errorText = "\(error)"
        }
    }

    /// 回传后静默刷新：失败不覆盖当前错误提示（回传本身已有 toast）
    func reloadSilently() async {
        await reload()
    }

    func reload() async {
        generation += 1
        let ticket = generation
        let requested = path
        readyPath = nil
        errorText = nil
        loading = true
        do {
            let fresh = try await list(path: requested, showLoading: false)
            guard ticket == generation, path.utf8.elementsEqual(requested.utf8), !sessionEnded else { return }
            entries = fresh
            readyPath = requested
        } catch {
            guard ticket == generation, path.utf8.elementsEqual(requested.utf8) else { return }
            errorText = "\(error)"
            entries = []
        }
        loading = false
    }

    // MARK: - 增删改（轻量操作 + 刷新）

    func mkdir(name: String) async throws {
        _ = try await call(["op": "mkdir", "path": SftpPath.join(path, name)])
        await reload()
    }

    func remove(entry: FileEntry) async throws {
        let full = entry.fullPath(under: path)
        let op = entry.isDir ? "rmdir" : "remove"
        _ = try await call(["op": op, "path": full])
        await reload()
    }

    func rename(entry: FileEntry, to newName: String) async throws {
        _ = try await call(["op": "rename", "old": entry.fullPath(under: path),
                            "new": SftpPath.join(path, newName)])
        await reload()
    }

    func setPermissions(entry: FileEntry, perm: UInt32) async throws {
        _ = try await call(["op": "setstat", "path": entry.fullPath(under: path),
                            "permissions": perm])
        await reload()
    }

    /// 远端 stat（冲突检查用；不存在返回 nil）
    struct RemoteStat {
        let size: UInt64
        let isDir: Bool
        /// 远端 mtime（秒）：外部编辑器回传前判「编辑期间远端是否被改」用
        let mtime: Int64
    }

    func stat(path: String) async -> RemoteStat? {
        do {
            let out = try await call(["op": "stat", "path": path])
            return RemoteStat(size: (out["size"] as? NSNumber)?.uint64Value ?? 0,
                              isDir: out["is_dir"] as? Bool ?? false,
                              mtime: (out["mtime"] as? NSNumber)?.int64Value ?? 0)
        } catch {
            return nil
        }
    }


    // MARK: - 冲突重命名候选

    /// 远端空闲候选名：preferred（形如 name-1.ext）被占则递增 -2、-3 直至空闲
    private func uniqueRemoteName(preferred: String, dir: String) async -> String {
        var candidate = preferred
        var n = 1
        while await stat(path: SftpPath.join(dir, candidate)) != nil {
            n += 1
            candidate = bumpedName(preferred, n)
        }
        return candidate
    }

    /// 本地空闲候选名（同上规则）
    /// 本地空闲候选名（同上规则；同时避开同名残片 .part，防新任务的残片与旧残片互写）
    private func uniqueLocalName(preferred: String, dir: String) -> String {
        var candidate = preferred
        var n = 1
        while LocalFileStore.exists((dir as NSString).appendingPathComponent(candidate))
            || LocalFileStore.exists((dir as NSString).appendingPathComponent(candidate) + ".part") {
            n += 1
            candidate = bumpedName(preferred, n)
        }
        return candidate
    }

    /// 把「-1」尾缀换成「-n」（无尾缀则直接接序号）
    private func bumpedName(_ preferred: String, _ n: Int) -> String {
        let ns = preferred as NSString
        let ext = ns.pathExtension
        var stem = ns.deletingPathExtension
        if stem.hasSuffix("-1") { stem = String(stem.dropLast(2)) }
        return ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
    }
    // MARK: - 外部编辑器（暂存下载 → 打开 → 回传）

    /// 暂存下载在途的远端路径：重复点「打开」复用同一次下载，不重复入队覆盖同一暂存
    private var downloadingEdits: Set<String> = []

    /// 远端文件用外部编辑器打开：暂存下载走队列（有进度/可取消），下载完成回调里打开
    func editRemote(entry: FileEntry) async {
        let remotePath = entry.fullPath(under: path)
        guard entry.size <= ExternalEditStore.maxBytes else {
            ToastManager.shared.show(.error, L10n.t("sftp.edit.tooLarge", FileFormat.size(entry.size)))
            return
        }
        // 已有暂存：直接打开，不再重复下载（未回传的修改仍在）
        if let existing = editor.items.first(where: { $0.remotePath == remotePath }) {
            editor.openStaged(existing)
            return
        }
        // 同一路径的下载已在途：不再重复入队（第二次下载会覆盖同一暂存与残片）
        guard downloadingEdits.insert(remotePath).inserted else {
            ToastManager.shared.show(.info, L10n.t("sftp.edit.downloading"))
            return
        }
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        // 基线取「打开前那一刻」的远端状态：列表可能是几分钟前的，
        // 用列表值会让「列表→下载」之间被改过的文件在回传时必然误报冲突
        guard let baseline = await stat(path: remotePath), !sessionEnded else {
            downloadingEdits.remove(remotePath)
            if !sessionEnded { ToastManager.shared.show(.error, L10n.t("sftp.edit.remoteMissing")) }
            return
        }
        guard baseline.size <= ExternalEditStore.maxBytes else {
            downloadingEdits.remove(remotePath)
            ToastManager.shared.show(.error, L10n.t("sftp.edit.tooLarge", FileFormat.size(baseline.size)))
            return
        }
        let baseSize = baseline.size
        let baseMtime = baseline.mtime
        await transfers.enqueue(.download, localPath: staged.path, remotePath: remotePath,
                                total: baseSize, offset: 0, session: session, onFinish: { [weak self] ok in
            guard let self else { return }
            self.downloadingEdits.remove(remotePath)
            guard ok else { return }
            self.editor.register(remotePath: remotePath, staged: staged,
                                 size: baseSize, mtime: baseMtime)
            if let item = self.editor.items.first(where: { $0.id == staged.path }) {
                self.editor.openStaged(item)
            }
        })
    }

    /// 回传中的暂存 id：连点/「全部回传」并发时避免同一文件起两条上传
    @Published private(set) var uploadingEdits: Set<String> = []

    func discardEdited(_ item: ExternalEditStore.Item) {
        guard !sessionEnded, !uploadingEdits.contains(item.id),
              let current = editor.item(forID: item.id), current.dirty else { return }
        editor.discard(current)
    }

    /// 回传：先 stat 比对基线，远端被动过则交给用户三选（覆盖/放弃/另存）
    func uploadEdited(_ item: ExternalEditStore.Item) async {
        guard !uploadingEdits.contains(item.id) else { return }
        uploadingEdits.insert(item.id)
        // 占位由上传终态回调释放；提前返回的分支在这里释放
        var handedOff = false
        defer { if !handedOff { uploadingEdits.remove(item.id) } }
        editor.refreshDirty()
        guard let current = editor.item(forID: item.id) else { return }
        guard let remote = await stat(path: current.remotePath) else {
            ToastManager.shared.show(.error, L10n.t("sftp.edit.remoteMissing"))
            return
        }
        guard !sessionEnded, editor.item(forID: item.id) != nil else { return }
        if remote.size != current.baselineSize || remote.mtime != current.baselineMtime {
            guard editConflict == nil else { return }
            let decision = await withCheckedContinuation { cont in
                editConflict = EditConflict(item: current, continuation: cont)
            }
            guard !sessionEnded else { return }
            switch decision {
            case .discard:
                editor.discard(current)
                return
            case .overwrite:
                break
            case .saveAsCopy:
                handedOff = await uploadEditedAsCopy(current)
                return
            }
        }
        handedOff = await uploadStaged(current, remotePath: current.remotePath)
    }

    /// UI 提交冲突决策
    func resolveEditConflict(_ decision: EditDecision) {
        guard var req = editConflict else { return }
        editConflict = nil
        req.continuation?.resume(returning: decision)
        req.continuation = nil
    }

    /// 另存为远端副本：`<原名>-edited[.ext]`，被占则递增
    private func uploadEditedAsCopy(_ item: ExternalEditStore.Item) async -> Bool {
        let dir = (item.remotePath as NSString).deletingLastPathComponent
        let ns = item.remotePath as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let preferred = ext.isEmpty ? "\(ns.lastPathComponent)-edited"
            : "\(stem.components(separatedBy: "/").last ?? stem)-edited.\(ext)"
        let unique = await uniqueRemoteName(preferred: preferred, dir: dir)
        return await uploadStaged(item, remotePath: SftpPath.join(dir, unique))
    }

    /// 回传独立稳定快照：编辑器的「工作文件」始终保留，上传只读快照。
    /// 成功后按远端当前状态更新基线，仅在本地仍等于已上传版本时清脏；失败/取消只清快照。
    /// 返回是否已把本次上传交给队列（占位由终态回调释放）。
    @discardableResult
    private func uploadStaged(_ item: ExternalEditStore.Item, remotePath: String) async -> Bool {
        guard let snapshot = editor.makeUploadSnapshot(forID: item.id) else {
            // 工作文件此刻读不到或快照写不进去：保持登记与草稿待回传，不发起上传，
            // 明确提示原因并释放占位，允许用户立即重试
            ToastManager.shared.show(.error, L10n.t("sftp.edit.snapshotFailed"))
            return false
        }
        let itemID = item.id
        let displayName = item.displayName
        await transfers.enqueue(.upload, localPath: snapshot.url.path, remotePath: remotePath,
                                total: snapshot.size, offset: 0, session: session,
                                displayName: displayName, onFinish: { [weak self] ok in
            guard let self else {
                ExternalEditStore.removeSnapshot(snapshot)
                return
            }
            guard ok else {
                // 失败/取消终态：快照可清，草稿（工作文件）与登记保持待回传
                self.editor.cleanupSnapshot(snapshot)
                self.uploadingEdits.remove(itemID)
                return
            }
            Task { @MainActor in
                // 回传期间编辑器可能又保存过：按工作文件与快照是否一致决定清脏或留待回传
                let remote = await self.stat(path: remotePath)
                self.editor.completeUpload(itemID: itemID, snapshot: snapshot,
                                           remotePath: remotePath,
                                           remoteStat: remote.map { (size: $0.size, mtime: $0.mtime) })
                self.uploadingEdits.remove(itemID)
                guard !self.sessionEnded else { return }
                ToastManager.shared.show(.success, L10n.t("sftp.edit.uploaded", displayName))
                await self.reloadSilently()
            }
        })
        return true
    }

    // MARK: - 传输派发

    /// 拖拽路径版：按本地绝对路径上传
    func uploadFileByPath(localPath: String, remotePath: String) async {
        let size = LocalFileStore.size(localPath)
        if let dest = await stat(path: remotePath) {
            let decision = await transfers.resolveConflict(
                name: (remotePath as NSString).lastPathComponent,
                kind: .upload, size: size, destSize: dest.size)
            switch decision {
            case .skip: return
            case .merge:
                if dest.size >= size { return }
                await transfers.enqueue(.upload, localPath: localPath, remotePath: remotePath,
                                        total: size, offset: dest.size, session: session)
                return
            case .overwrite: break
            case .renameTo(let alt):
                // alt 是裸文件名：拼回远端原目录，且候选名被占时递增 -2、-3 直至空闲
                let dir = (remotePath as NSString).deletingLastPathComponent
                let unique = await uniqueRemoteName(preferred: alt, dir: dir)
                await transfers.enqueue(.upload, localPath: localPath, remotePath: SftpPath.join(dir, unique),
                                        total: size, offset: 0, session: session)
                return
            }
        }
        await transfers.enqueue(.upload, localPath: localPath, remotePath: remotePath,
                                total: size, offset: 0, session: session)
    }

    /// 拖拽路径版：目录递归上传
    func uploadDirByPath(localPath: String, remotePath: String) async {
        await uploadDir(localPath: localPath, remotePath: remotePath)
    }

    /// 拖拽路径版：按远端绝对路径下载（名字+目录标志已知）
    func downloadByPath(remotePath: String, isDir: Bool, name: String,
                        to localDir: String, refreshLocal: @escaping () -> Void) async {
        let localFull = (localDir as NSString).appendingPathComponent(name)
        if isDir {
            await downloadDir(remotePath: remotePath, localPath: localFull)
        } else {
            await downloadFile(remotePath: remotePath, localPath: localFull, knownSize: 0)
        }
        refreshLocal()
    }

    /// 上传本地条目到远端目录（目录递归展开；逐项冲突检查）
    func upload(local: FileEntry, from localDir: String) async {
        let localFull = (localDir as NSString).appendingPathComponent(local.name)
        let remoteBase = SftpPath.join(path, local.name)
        if local.isDir {
            await uploadDir(localPath: localFull, remotePath: remoteBase)
        } else {
            await uploadFile(localPath: localFull, remotePath: remoteBase)
        }
        await reload()
    }

    private func uploadFile(localPath: String, remotePath: String) async {
        let size = LocalFileStore.size(localPath)
        if let dest = await stat(path: remotePath) {
            let decision = await transfers.resolveConflict(
                name: (remotePath as NSString).lastPathComponent,
                kind: .upload, size: size, destSize: dest.size)
            switch decision {
            case .skip: return
            case .merge:
                // 合并 = 续传（远端小于本地则补齐；同尺寸视为已完成）
                if dest.size >= size {
                    transfers.recordSkipped(kind: .upload, localPath: localPath, remotePath: remotePath)
                    return
                }
                await transfers.enqueue(.upload, localPath: localPath, remotePath: remotePath,
                                        total: size, offset: dest.size, session: session)
                return
            case .overwrite:
                break
            case .renameTo(let alt):
                // alt 是裸文件名：拼回远端原目录，且候选名被占时递增 -2、-3 直至空闲
                let dir = (remotePath as NSString).deletingLastPathComponent
                let unique = await uniqueRemoteName(preferred: alt, dir: dir)
                await transfers.enqueue(.upload, localPath: localPath, remotePath: SftpPath.join(dir, unique),
                                        total: size, offset: 0, session: session)
                return
            }
        }
        await transfers.enqueue(.upload, localPath: localPath, remotePath: remotePath,
                                total: size, offset: 0, session: session)
    }

    /// 已有目录可以复用，同名文件和创建失败只阻断当前分支。
    private func ensureRemoteDirectory(_ path: String) async -> Bool {
        if let existing = await stat(path: path) {
            if existing.isDir { return true }
            ToastManager.shared.show(.error, L10n.t("sftp.upload.dirConflict", path))
            return false
        }
        do {
            _ = try await call(["op": "mkdir", "path": path])
            return true
        } catch {
            // 另一个请求可能刚刚创建目录，失败后再确认一次。
            if let after = await stat(path: path), after.isDir { return true }
            ToastManager.shared.show(.error, L10n.t("sftp.upload.dirCreateFailed", path, "\(error)"))
            return false
        }
    }

    private func uploadDir(localPath: String, remotePath: String) async {
        guard let tree = try? LocalFileStore.walkTree(root: localPath) else { return }
        // 先创建或确认目标根目录；根失败时整支都不能继续
        guard await ensureRemoteDirectory(remotePath) else { return }
        // 按层建立子目录：父目录先于子目录，父目录失败的整条分支不再尝试
        let orderedDirs = tree.dirs.sorted { lhs, rhs in
            let lhsDepth = lhs.split(separator: "/").count
            let rhsDepth = rhs.split(separator: "/").count
            return lhsDepth == rhsDepth ? lhs < rhs : lhsDepth < rhsDepth
        }
        var blocked: Set<String> = []
        for rel in orderedDirs {
            let parent = (rel as NSString).deletingLastPathComponent
            if !parent.isEmpty, blocked.contains(parent) {
                blocked.insert(rel)
                continue
            }
            let remote = SftpPath.join(remotePath, rel)
            if !(await ensureRemoteDirectory(remote)) {
                blocked.insert(rel)
            }
        }
        for file in tree.files {
            let parent = (file.relPath as NSString).deletingLastPathComponent
            if !parent.isEmpty, blocked.contains(parent) { continue }
            let remote = SftpPath.join(remotePath, file.relPath)
            await uploadFile(localPath: file.localPath, remotePath: remote)
        }
    }

    /// 下载远端条目到本地目录（目录递归展开）
    func download(remote: FileEntry, to localDir: String, refreshLocal: @escaping () -> Void) async {
        let remoteFull = remote.fullPath(under: path)
        let localFull = (localDir as NSString).appendingPathComponent(remote.name)
        if remote.isDir {
            await downloadDir(remotePath: remoteFull, localPath: localFull)
        } else {
            await downloadFile(remotePath: remoteFull, localPath: localFull, knownSize: remote.size)
        }
        refreshLocal()
    }

    /// 单文件下载：大小用列表里的 knownSize（0 表示未知），弹窗之前不再发远端 stat
    /// （下载进行中那次 stat 会迟迟不回，用户点第二条时既没弹窗也不入队）。
    /// 冲突判断只看最终名。残片身份与续传位置由核心在打开远端后核对。
    private func downloadFile(remotePath: String, localPath: String, knownSize: UInt64) async {
        let size = knownSize
        let hasFinal = LocalFileStore.exists(localPath)

        if hasFinal {
            let localSize = LocalFileStore.size(localPath)
            let decision = await transfers.resolveConflict(
                name: (remotePath as NSString).lastPathComponent,
                kind: .download, size: size, destSize: localSize)
            switch decision {
            case .skip: return
            case .merge:
                if LocalFileStore.isDir(localPath) {
                    ToastManager.shared.show(.error, L10n.t("sftp.mergeDirConflict"))
                    return
                }
                if size > 0, localSize >= size {
                    transfers.recordSkipped(kind: .download, localPath: localPath, remotePath: remotePath)
                    return
                }
            case .overwrite:
                break
            case .renameTo(let alt):
                // alt 是裸文件名：拼回本地原目录，且候选名被占时递增 -2、-3 直至空闲
                let dir = (localPath as NSString).deletingLastPathComponent
                let unique = uniqueLocalName(preferred: alt, dir: dir)
                await transfers.enqueue(.download, localPath: (dir as NSString).appendingPathComponent(unique),
                                        remotePath: remotePath, total: size, offset: 0, session: session)
                return
            }
        }
        await transfers.enqueue(.download, localPath: localPath, remotePath: remotePath,
                                total: size, offset: 0, session: session)
    }

    private func downloadDir(remotePath: String, localPath: String) async {
        do {
            try FileManager.default.createDirectory(atPath: localPath, withIntermediateDirectories: true)
            let sub = try await list(path: remotePath)
            for entry in sub {
                let childRemote = entry.fullPath(under: remotePath)
                let childLocal = (localPath as NSString).appendingPathComponent(entry.name)
                if entry.isDir {
                    await downloadDir(remotePath: childRemote, localPath: childLocal)
                } else {
                    // 只对最终文件应用冲突策略，残片由核心核对后续传。
                    if LocalFileStore.exists(childLocal) {
                        if transfers.dragDropBehavior == "skip" { continue }
                        if transfers.dragDropBehavior != "overwrite", entry.size > 0,
                           !LocalFileStore.isDir(childLocal),
                           LocalFileStore.size(childLocal) >= entry.size { continue }
                    }
                    await transfers.enqueue(.download, localPath: childLocal, remotePath: childRemote,
                                            total: entry.size, offset: 0, session: session)
                }
            }
        } catch {
            errorText = "\(error)"
        }
    }
}

// MARK: - 远端路径工具

enum SftpPath {
    static func join(_ base: String, _ rel: String) -> String {
        let b = base.hasSuffix("/") ? String(base.dropLast()) : base
        let r = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
        return b + "/" + r
    }

    static func parent(of path: String) -> String {
        guard let idx = path.lastIndex(of: "/"), idx != path.startIndex else { return "/" }
        return String(path[..<idx])
    }
}
