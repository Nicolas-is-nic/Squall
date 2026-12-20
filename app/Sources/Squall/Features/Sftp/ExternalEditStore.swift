import AppKit
import CryptoKit
import Foundation
import Observation

// MARK: - 外部编辑器（远端暂存 + 变更监听 + 回传）

/// 远端文件的「下载到暂存 → 外部编辑器打开 → 保存后回传」状态机。
/// 设计见 agent_docs/1.2.0-Mac端-四项功能补齐改造方案.md 4.6。
/// 监听用 2s 轮询而不是 FSEvents：编辑发生在别的进程，轮询跨编辑器行为一致、实现最短。
@MainActor
final class ExternalEditStore: ObservableObject {
    /// 单文件大小上限（方案 D10 定案 20MB）
    static let maxBytes: UInt64 = 20 * 1024 * 1024
    /// 变更轮询间隔
    private static let pollInterval: Duration = .seconds(2)

    struct Item: Identifiable, Equatable {
        /// 暂存文件绝对路径（同时作为唯一键）
        let id: String
        /// 原始远端路径（区分大小写的精确值；登记、冲突检查都用它）
        let remotePath: String
        let displayName: String
        /// 远端基线：下载那一刻，或最近一次原位回传成功后
        var baselineSize: UInt64
        var baselineMtime: Int64
        /// 最近一次观测到的工作文件状态
        var stagedSize: UInt64
        var stagedMtime: Date
        /// 工作文件内容摘要：尺寸与 mtime 都没变但内容已变时仍能判出变化
        var stagedDigest: String
        /// 编辑器改过、尚未回传
        var dirty = false
    }

    /// 回传用的稳定副本（与编辑器持续写入的工作文件分开）
    struct UploadSnapshot {
        let url: URL
        let size: UInt64
        let digest: String
    }

    /// 观测到的工作文件状态
    struct ObservedState {
        let size: UInt64
        let mtime: Date
        let digest: String
    }

    @Published private(set) var items: [Item] = []
    private var pollTask: Task<Void, Never>?
    /// 放弃修改时放置暂存文件（默认进系统回收站；测试注入替身，不碰真实回收站）
    var disposeStaged: ([URL]) -> Void = { urls in
        NSWorkspace.shared.recycle(urls, completionHandler: nil)
    }

    var dirtyCount: Int { items.filter(\.dirty).count }

    // MARK: 暂存目录

    /// 测试用暂存根替身；置空则用 `~/Library/Application Support/Squall/editor-staging`
    static var stagingRootOverride: URL?

    /// 暂存根：`~/Library/Application Support/Squall/editor-staging`
    static var stagingRoot: URL {
        if let override = stagingRootOverride {
            try? FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            return override
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Squall/editor-staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// App 启动清理：残留暂存没有基线可依，删除最稳
    static func wipeStale() {
        try? FileManager.default.removeItem(at: stagingRoot)
        try? FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
    }

    /// 会话退出清理：只删该会话目录（其他会话的编辑不受影响；上传快照也在会话目录内）
    static func wipeSession(_ sessionId: UUID) {
        let dir = stagingRoot.appendingPathComponent(sessionId.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// 暂存路径：`<会话>/<路径槽>/<原文件名>`。
    /// 暂存卷（APFS 默认）不区分大小写：直接镜像远端原名会让 `/a.txt` 与 `/A.txt`、
    /// 或仅目录大小写不同的路径落到同一本地文件，两份草稿互相覆盖。
    /// 槽名取「精确远端路径」的摘要，大小写不同的路径必然不同；同一路径重复打开复用同一位置；
    /// 文件名保留原名与扩展名，供外部编辑器按扩展名关联。
    static func stagedURL(sessionId: UUID, remotePath: String) -> URL {
        let dir = stagingRoot
            .appendingPathComponent(sessionId.uuidString, isDirectory: true)
            .appendingPathComponent(slotKey(remotePath), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(safeFileName(remotePath))
    }

    /// 精确远端路径 → 固定 32 位十六进制槽名（SHA-256 前 16 字节）
    static func slotKey(_ remotePath: String) -> String {
        let digest = SHA256.hash(data: Data(remotePath.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 暂存文件名 UTF-8 字节上限：核心下载在本地路径后追加 `.part`（重名时改用 `.{n}.part`），
    /// 单段文件名通常限 255 字节，这里给临时后缀留出余量
    static let maxStagedFileNameBytes = 200
    nonisolated private static let uploadSnapshotPrefix = ".squall-snapshot-"
    nonisolated private static let uploadSnapshotSuffix = ".tmp"

    /// 是否为回传使用的临时快照文件名（前缀 + UUID + 后缀，避免误判用户自己的同名文件）
    nonisolated static func isUploadSnapshotFileName(_ name: String) -> Bool {
        guard name.hasPrefix(uploadSnapshotPrefix), name.hasSuffix(uploadSnapshotSuffix) else { return false }
        let core = name.dropFirst(uploadSnapshotPrefix.count).dropLast(uploadSnapshotSuffix.count)
        return UUID(uuidString: String(core)) != nil
    }

    /// 远端文件名 → 本机合法文件名：转义 `%` `:` `/` 及控制字符，保留扩展名并限制长度
    static func safeFileName(_ remotePath: String) -> String {
        var name = (remotePath as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." || name == "/" { name = "file" }
        var out = ""
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x25: out += "%25"
            case 0x3A: out += "%3A"
            case 0x2F: out += "%2F"
            case 0x00..<0x20, 0x7F: out += String(format: "%%%02X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return truncateKeepingExtension(out, limit: maxStagedFileNameBytes)
    }

    /// 主名至少留一个字节，扩展名过长时也按完整字符截断。
    private static func truncateKeepingExtension(_ name: String, limit: Int) -> String {
        guard name.utf8.count > limit else { return name }
        let ns = name as NSString
        var suffix = ns.pathExtension.isEmpty ? "" : ".\(ns.pathExtension)"
        while suffix.utf8.count >= limit { suffix.removeLast() }
        if suffix == "." { suffix = "" }
        let budget = limit - suffix.utf8.count
        var stem = ns.deletingPathExtension
        while stem.utf8.count > budget { stem.removeLast() }
        return (stem.isEmpty ? "f" : stem) + suffix
    }

    // MARK: 登记与打开

    /// 下载完成后登记：基线 = 下载那一刻的远端大小/mtime
    func register(remotePath: String, staged: URL, size: UInt64, mtime: Int64) {
        if let idx = items.firstIndex(where: { $0.id == staged.path }) {
            items[idx].baselineSize = size
            items[idx].baselineMtime = mtime
            items[idx].dirty = false
            if let observed = Self.observe(path: staged.path) {
                items[idx].stagedSize = observed.size
                items[idx].stagedMtime = observed.mtime
                items[idx].stagedDigest = observed.digest
            }
            startPolling()
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
        let stagedSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? size
        let stagedMtime = (attrs?[.modificationDate] as? Date) ?? Date()
        let digest = Self.contentDigest(path: staged.path) ?? ""
        let base = (remotePath as NSString).lastPathComponent
        items.append(Item(id: staged.path, remotePath: remotePath,
                          displayName: (base.isEmpty || base == "/") ? staged.lastPathComponent : base,
                          baselineSize: size, baselineMtime: mtime,
                          stagedSize: stagedSize, stagedMtime: stagedMtime,
                          stagedDigest: digest))
        startPolling()
    }

    /// 已有暂存 → 直接用外部编辑器打开（不再重复下载）
    func openStaged(_ item: Item) {
        open(URL(fileURLWithPath: item.id))
    }

    /// 待打开的文件（设置里没配外部编辑器时，先请用户选一个应用）
    @Published var pendingOpenURL: URL?

    /// 打开：优先设置里的 app；未配置则交给 UI 弹应用选择面板（验收项 27）
    func open(_ url: URL) {
        let editorPath = UserDefaults.standard.string(forKey: "defaultEditor") ?? ""
        if !editorPath.isEmpty {
            let appURL = URL(fileURLWithPath: editorPath)
            if FileManager.default.fileExists(atPath: appURL.path),
               NSWorkspace.shared.open([url], withApplicationAt: appURL,
                                       configuration: NSWorkspace.OpenConfiguration()) != nil {
                return
            }
        }
        pendingOpenURL = url
    }

    /// 用户选定应用后：写回设置并打开待打开文件；取消则用系统默认关联程序
    func resolvePendingOpen(appURL: URL?) {
        guard let url = pendingOpenURL else { return }
        pendingOpenURL = nil
        if let appURL {
            UserDefaults.standard.set(appURL.path, forKey: "defaultEditor")
            if NSWorkspace.shared.open([url], withApplicationAt: appURL,
                                       configuration: NSWorkspace.OpenConfiguration()) != nil {
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: 变更监听

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self else { return }
                self.pollOnce()
                if self.items.isEmpty { break }
            }
            self?.pollTask = nil
        }
    }

    private func pollOnce() {
        for idx in items.indices {
            let path = items[idx].id
            guard let observed = Self.observe(path: path) else {
                // 工作文件暂时读不到（编辑器安全保存的替换间隙）或已被外部删除：
                // 无法确认内容仍是已上传版本，保持待回传，不能静默摘掉登记
                items[idx].dirty = true
                continue
            }
            let changed = observed.size != items[idx].stagedSize
                || observed.mtime != items[idx].stagedMtime
                || observed.digest != items[idx].stagedDigest
            if changed {
                items[idx].stagedSize = observed.size
                items[idx].stagedMtime = observed.mtime
                items[idx].stagedDigest = observed.digest
                items[idx].dirty = true
            }
        }
    }

    /// 手动触发一次检查（回传前调用，避免 2s 轮询窗口内漏判）
    func refreshDirty() { pollOnce() }

    func item(forID id: String) -> Item? { items.first(where: { $0.id == id }) }

    // MARK: 文件观测

    /// 读工作文件当前状态；文件不可读时返回 nil（不能当作「没变化」）
    static func observe(path: String) -> ObservedState? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        guard let digest = contentDigest(path: path) else { return nil }
        return ObservedState(size: size, mtime: mtime, digest: digest)
    }

    static func contentDigest(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return contentDigest(data: data)
    }

    static func contentDigest(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 回传快照与成功收尾

    /// 为回传生成稳定副本：一次读出工作文件内容写到独立快照路径。
    /// 回传期间编辑器再保存工作文件，既不会改动本次上传的字节，也不会被成功收尾误删。
    func makeUploadSnapshot(forID id: String) -> UploadSnapshot? {
        guard let item = item(forID: id) else { return nil }
        let working = URL(fileURLWithPath: item.id)
        guard let data = try? Data(contentsOf: working) else { return nil }
        let snapshotURL = working.deletingLastPathComponent()
            .appendingPathComponent("\(Self.uploadSnapshotPrefix)\(UUID().uuidString)\(Self.uploadSnapshotSuffix)")
        do {
            try data.write(to: snapshotURL, options: .atomic)
        } catch {
            return nil
        }
        let digest = Self.contentDigest(data: data)
        guard Self.contentDigest(path: item.id) == digest else {
            try? FileManager.default.removeItem(at: snapshotURL)
            return nil
        }
        return UploadSnapshot(url: snapshotURL, size: UInt64(data.count), digest: digest)
    }

    /// 只删本次上传的快照（草稿工作文件不动）
    func cleanupSnapshot(_ snapshot: UploadSnapshot) {
        Self.removeSnapshot(snapshot)
    }

    /// 回传成功后的登记收尾（不改动工作文件本身）：
    /// - 工作文件仍与已上传快照一致，且原位回传已取得远端新基线 → 清掉脏标记，继续监测
    /// - 期间又保存过，或无法确认（读不到工作文件／拿不到远端 stat）→ 保持待回传
    /// - 原位回传仅在取得与快照大小一致的远端属性时更新基线
    func completeUpload(itemID: String, snapshot: UploadSnapshot, remotePath: String,
                        remoteStat: (size: UInt64, mtime: Int64)?) {
        Self.removeSnapshot(snapshot)
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
        let inPlace = remotePath == items[idx].remotePath
        let observed = Self.observe(path: items[idx].id)
        if let observed {
            items[idx].stagedSize = observed.size
            items[idx].stagedMtime = observed.mtime
            items[idx].stagedDigest = observed.digest
        }
        // 原位回传：只有远端 stat 与刚上传的快照尺寸一致才算取得可信的新基线
        // （不一致说明远端在回传前后又被改过，不能把它当作自己的版本）
        let baselineKnown: Bool
        if inPlace {
            if let remoteStat, remoteStat.size == snapshot.size {
                items[idx].baselineSize = remoteStat.size
                items[idx].baselineMtime = remoteStat.mtime
                baselineKnown = true
            } else {
                baselineKnown = false
            }
        } else {
            baselineKnown = true
        }
        let sameAsUploaded = observed != nil && !snapshot.digest.isEmpty
            && observed?.digest == snapshot.digest
        items[idx].dirty = !(sameAsUploaded && baselineKnown)
    }

    /// 仅删除当前回传的快照，草稿在会话结束时统一清理。
    static func removeSnapshot(_ snapshot: UploadSnapshot) {
        try? FileManager.default.removeItem(at: snapshot.url)
    }

    // MARK: 放弃

    /// 放弃修改：暂存送系统回收站（可恢复）。
    /// 不用手拼 ~/.Trash 再先删同名项——那会永久删掉用户回收站里的同名文件
    func discard(_ item: Item) {
        items.removeAll { $0.id == item.id }
        disposeStaged([URL(fileURLWithPath: item.id)])
        if items.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    func discardAll() {
        for item in items { discard(item) }
    }
}
