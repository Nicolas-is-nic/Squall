import AppKit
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
        let remotePath: String
        let displayName: String
        let baselineSize: UInt64
        let baselineMtime: Int64
        var stagedSize: UInt64
        var stagedMtime: Date
        /// 编辑器改过、尚未回传
        var dirty = false
    }

    @Published private(set) var items: [Item] = []
    private var pollTask: Task<Void, Never>?

    var dirtyCount: Int { items.filter(\.dirty).count }

    // MARK: 暂存目录

    /// 暂存根：`~/Library/Application Support/Squall/editor-staging`
    static var stagingRoot: URL {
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

    /// 会话退出清理：只删该会话目录（其他会话的编辑不受影响）
    static func wipeSession(_ sessionId: UUID) {
        let dir = stagingRoot.appendingPathComponent(sessionId.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// 暂存路径：会话目录 + 远端路径镜像（保留层级，避免同名文件互撞）
    static func stagedURL(sessionId: UUID, remotePath: String) -> URL {
        let trimmed = remotePath.hasPrefix("/") ? String(remotePath.dropFirst()) : remotePath
        let safe = trimmed.isEmpty ? "root" : trimmed
        let url = stagingRoot
            .appendingPathComponent(sessionId.uuidString, isDirectory: true)
            .appendingPathComponent(safe)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        return url
    }

    // MARK: 登记与打开

    /// 下载完成后登记：基线 = 下载那一刻的远端大小/mtime
    func register(remotePath: String, staged: URL, size: UInt64, mtime: Int64) {
        if let idx = items.firstIndex(where: { $0.id == staged.path }) {
            items[idx].dirty = false
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: staged.path)
        let stagedSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? size
        let stagedMtime = (attrs?[.modificationDate] as? Date) ?? Date()
        items.append(Item(id: staged.path, remotePath: remotePath,
                          displayName: staged.lastPathComponent,
                          baselineSize: size, baselineMtime: mtime,
                          stagedSize: stagedSize, stagedMtime: stagedMtime))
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
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
                // 暂存被外部删除：直接摘掉条目
                continue
            }
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date) ?? Date()
            if size != items[idx].stagedSize || mtime != items[idx].stagedMtime {
                items[idx].stagedSize = size
                items[idx].stagedMtime = mtime
                items[idx].dirty = true
            }
        }
    }

    /// 手动触发一次检查（回传前调用，避免 2s 轮询窗口内漏判）
    func refreshDirty() { pollOnce() }

    func item(forID id: String) -> Item? { items.first(where: { $0.id == id }) }

    /// 放弃修改：暂存送系统回收站（可恢复）。
    /// 不用手拼 ~/.Trash 再先删同名项——那会永久删掉用户回收站里的同名文件
    func discard(_ item: Item) {
        items.removeAll { $0.id == item.id }
        NSWorkspace.shared.recycle([URL(fileURLWithPath: item.id)], completionHandler: nil)
        if items.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    /// 回传成功后清除：暂存是副本，直接删（不进回收站，避免每次编辑都留垃圾）
    func finish(_ item: Item) {
        items.removeAll { $0.id == item.id }
        try? FileManager.default.removeItem(atPath: item.id)
        if items.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    func discardAll() {
        for item in items { discard(item) }
    }
}
