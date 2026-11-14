import Foundation
import Observation

// MARK: - SFTP 远程浏览器（每 SSH 会话一个；事件泵 + 列表/操作 + 传输派发）

/// 远端面板状态与操作：经 SftpBridge 调 Rust，经 SFTP 事件流收结果
@MainActor
final class SftpStore: ObservableObject {
    let session: TerminalSession

    @Published var path = "/"
    @Published var entries: [FileEntry] = []
    @Published var loading = false
    @Published var errorText: String?
    /// 导航栈（返回用）
    private(set) var backStack: [String] = []

    /// 列表任务完成回调登记（task_id -> 续体）；先到结果后注册走 earlyDone
    private var listWaiters: [Int64: CheckedContinuation<[FileEntry], Error>] = [:]
    private var earlyDone: [Int64: Result<[FileEntry], Error>] = [:]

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

    init(session: TerminalSession, transfers: TransferQueue) {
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
        // 会话结束：清掉该会话的队列条目与外部编辑暂存
        transfers.dropSession(session.id)
        // 冲突对话框还挂着：必须先恢复续体，否则 Task 永久悬挂
        resolveEditConflict(.discard)
        editor.discardAll()
        ExternalEditStore.wipeSession(session.id)
    }

    private func handleDone(_ event: ScEvent) {
        guard let taskId = (event.payload["task_id"] as? NSNumber)?.int64Value else { return }
        let ok = event.payload["ok"] as? Bool ?? false
        if let waiter = listWaiters.removeValue(forKey: taskId) {
            finishList(waiter: waiter, event: event, ok: ok)
            return
        }
        if earlyDone[taskId] == nil, event.payload["data"] != nil {
            // list 结果早于等待者注册：缓存（注意 path 在 data 内层，顶层无此字段）
            earlyDone[taskId] = listResult(from: event, ok: ok)
        }
        // 传输任务完成 → 队列收尾
        transfers.finish(taskId: taskId, sessionId: session.id, ok: ok,
                         code: (event.payload["code"] as? NSNumber)?.int32Value ?? 0,
                         message: event.payload["message"] as? String ?? "")
    }

    private func finishList(waiter: CheckedContinuation<[FileEntry], Error>, event: ScEvent, ok: Bool) {
        if ok, let entries = listEntries(from: event) {
            waiter.resume(returning: entries)
        } else {
            waiter.resume(throwing: ScErrorFfi(
                code: (event.payload["code"] as? NSNumber)?.int32Value ?? 4003,
                message: event.payload["message"] as? String ?? L10n.t("sftp.listFailed")
            ))
        }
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
    func list(path: String) async throws -> [FileEntry] {
        let session = self.session
        let taskId = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
            Task.detached {
                do {
                    let id = try session.sftpTaskNewBridge(["kind": "list", "path": path])
                    cont.resume(returning: id)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        // 任务已受理：注册等待者（done 可能先到 → earlyDone 命中）
        if let early = earlyDone.removeValue(forKey: taskId) {
            return try early.get()
        }
        loading = true
        defer { loading = false }
        return try await withCheckedThrowingContinuation { cont in
            listWaiters[taskId] = cont
        }
    }

    /// 轻量操作包装（后台线程执行）
    private func call(_ op: [String: Any]) async throws -> [String: Any] {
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
        do {
            let out = try await call(["op": "realpath", "path": "."])
            let home = out["path"] as? String ?? "/"
            backStack.removeAll()
            path = home
            await reload()
        } catch {
            errorText = "\(error)"
        }
    }

    /// 回传后静默刷新：失败不覆盖当前错误提示（回传本身已有 toast）
    func reloadSilently() async {
        await reload()
    }

    func reload() async {
        errorText = nil
        loading = true
        do {
            entries = try await list(path: path)
        } catch {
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
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        // 基线取「打开前那一刻」的远端状态：列表可能是几分钟前的，
        // 用列表值会让「列表→下载」之间被改过的文件在回传时必然误报冲突
        let baseline = await stat(path: remotePath)
        let baseSize = baseline?.size ?? entry.size
        let baseMtime = baseline?.mtime ?? entry.mtime
        await transfers.enqueue(.download, localPath: staged.path, remotePath: remotePath,
                                total: baseSize, offset: 0, session: session) { [weak self] ok in
            guard ok, let self else { return }
            self.editor.register(remotePath: remotePath, staged: staged,
                                 size: baseSize, mtime: baseMtime)
            if let item = self.editor.items.first(where: { $0.id == staged.path }) {
                self.editor.openStaged(item)
            }
        }
    }

    /// 回传中的暂存 id：连点/「全部回传」并发时避免同一文件起两条上传
    private var uploadingEdits: Set<String> = []

    /// 回传：先 stat 比对基线，远端被动过则交给用户三选（覆盖/放弃/另存）
    func uploadEdited(_ item: ExternalEditStore.Item) async {
        guard !uploadingEdits.contains(item.id) else { return }
        uploadingEdits.insert(item.id)
        defer { uploadingEdits.remove(item.id) }
        editor.refreshDirty()
        guard let current = editor.item(forID: item.id) else { return }
        guard let remote = await stat(path: current.remotePath) else {
            ToastManager.shared.show(.error, L10n.t("sftp.edit.remoteMissing"))
            return
        }
        if remote.size != current.baselineSize || remote.mtime != current.baselineMtime {
            let decision = await withCheckedContinuation { cont in
                editConflict = EditConflict(item: current, continuation: cont)
            }
            switch decision {
            case .discard:
                editor.discard(current)
                return
            case .overwrite:
                break
            case .saveAsCopy:
                await uploadEditedAsCopy(current)
                return
            }
        }
        await uploadStaged(current, remotePath: current.remotePath)
    }

    /// UI 提交冲突决策
    func resolveEditConflict(_ decision: EditDecision) {
        guard var req = editConflict else { return }
        editConflict = nil
        req.continuation?.resume(returning: decision)
        req.continuation = nil
    }

    /// 另存为远端副本：`<原名>-edited[.ext]`，被占则递增
    private func uploadEditedAsCopy(_ item: ExternalEditStore.Item) async {
        let dir = (item.remotePath as NSString).deletingLastPathComponent
        let ns = item.remotePath as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let preferred = ext.isEmpty ? "\(ns.lastPathComponent)-edited"
            : "\(stem.components(separatedBy: "/").last ?? stem)-edited.\(ext)"
        let unique = await uniqueRemoteName(preferred: preferred, dir: dir)
        await uploadStaged(item, remotePath: SftpPath.join(dir, unique))
    }

    private func uploadStaged(_ item: ExternalEditStore.Item, remotePath: String) async {
        let size = LocalFileStore.size(item.id)
        await transfers.enqueue(.upload, localPath: item.id, remotePath: remotePath,
                                total: size, offset: 0, session: session) { [weak self] ok in
            guard ok, let self else { return }
            self.editor.finish(item)
            ToastManager.shared.show(.success, L10n.t("sftp.edit.uploaded", item.displayName))
            Task { await self.reloadSilently() }
        }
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

    private func uploadDir(localPath: String, remotePath: String) async {
        guard let tree = try? LocalFileStore.walkTree(root: localPath) else { return }
        for rel in tree.dirs {
            let remote = SftpPath.join(remotePath, rel)
            let _ = try? await call(["op": "mkdir", "path": remote])
        }
        for file in tree.files {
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
    /// 写入目标为 `<local>.part`（Rust 侧），派发按残片三分支定 offset：
    /// 仅 .part 纯续传不弹窗；仅最终名走冲突窗（merge 先种子改名）；并存以 .part 为基数
    private func downloadFile(remotePath: String, localPath: String, knownSize: UInt64) async {
        let size = knownSize
        let part = localPath + ".part"
        let hasPart = LocalFileStore.exists(part) && !LocalFileStore.isDir(part)
        let hasFinal = LocalFileStore.exists(localPath)

        // 仅 .part：目标名尚不存在，无冲突，静默续传
        if hasPart && !hasFinal {
            let partSize = LocalFileStore.size(part)
            // 远端已知且比残片小：远端已变化，残片失效按覆盖重传
            let offset: UInt64 = (size > 0 && partSize > size) ? 0 : partSize
            await transfers.enqueue(.download, localPath: localPath, remotePath: remotePath,
                                    total: size, offset: offset, session: session)
            return
        }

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
                // 以 .part 为基数（并存时最终名在收尾改名时被原子覆盖，全程不删文件）；
                // 无 .part 时把旧文件改名成 .part 做种子（1.0.0 残留半文件升级路径）
                let offset: UInt64
                if hasPart {
                    let partSize = LocalFileStore.size(part)
                    offset = (size > 0 && partSize > size) ? 0 : partSize
                } else if localSize > 0 {
                    try? FileManager.default.moveItem(atPath: localPath, toPath: part)
                    offset = localSize
                } else {
                    offset = 0
                }
                await transfers.enqueue(.download, localPath: localPath, remotePath: remotePath,
                                        total: size, offset: offset, session: session)
                return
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
                    // 目录内文件直传（不重复冲突弹窗按设置默认处理；残片 .part 优先续传）
                    if transfers.dragDropBehavior == "skip" { continue }
                    var offset: UInt64 = 0
                    var skip = false
                    let childPart = childLocal + ".part"
                    let hasPart = LocalFileStore.exists(childPart) && !LocalFileStore.isDir(childPart)
                    if transfers.dragDropBehavior == "overwrite" {
                        offset = 0
                    } else if hasPart {
                        // 残片优先：远端已知且比残片小，说明远端已变化，按覆盖重传
                        let partSize = LocalFileStore.size(childPart)
                        offset = (entry.size > 0 && partSize > entry.size) ? 0 : partSize
                    } else if LocalFileStore.exists(childLocal) {
                        if LocalFileStore.isDir(childLocal) {
                            offset = 0 // 目录无法做种子，按覆盖；收尾 rename 失败会报错并保留残片
                        } else {
                            let localSize = LocalFileStore.size(childLocal)
                            if entry.size > 0, localSize >= entry.size {
                                skip = true // 本地已是完整文件，视同跳过
                            } else {
                                // 1.0.0 残留半文件：改名成 .part 做种子后续传
                                try? FileManager.default.moveItem(atPath: childLocal, toPath: childPart)
                                offset = localSize
                            }
                        }
                    }
                    if !skip {
                        await transfers.enqueue(.download, localPath: childLocal, remotePath: childRemote,
                                                total: entry.size, offset: offset, session: session)
                    }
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
