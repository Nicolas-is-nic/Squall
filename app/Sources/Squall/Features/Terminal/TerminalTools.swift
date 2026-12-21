import SwiftUI
import GRDB

// MARK: - 终端搜索 / 快速命令数据层 / 批量输入（广播）

/// 终端搜索浮层（SwiftTerm findNext/findPrevious；cmd+F 唤起）
struct TerminalSearchOverlay: View {
    @Environment(\.palette) private var p
    @Binding var term: String
    let onNext: () -> Bool
    let onPrevious: () -> Bool
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            SquallIcon(kind: .folder, side: 12)
                .foregroundStyle(p.amber)
            SquallTextField(placeholder: L10n.t("search.placeholder"), text: $term)
                .frame(width: 220)
            PaneIconButton(title: "↑", disabled: false) { _ = onPrevious() }
            PaneIconButton(title: "↓", disabled: false) { _ = onNext() }
            PaneIconButton(title: "×", disabled: false, action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Radii.menu).fill(p.ink2))
        .overlay(RoundedRectangle(cornerRadius: Radii.menu).stroke(p.line, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 4)
    }
}

// MARK: 快速命令数据层（1.3.0 条目四：GRDB 持久化 + 文件夹 + 回车开关）

/// 命令条目（行内勾选 appendNL：发送后自动回车）
struct QuickCommand: Codable, Identifiable, Equatable, FetchableRecord, MutablePersistableRecord {
    var id = UUID()
    var name: String
    var command: String
    /// 所属文件夹（nil=根级散命令）
    var folderId: UUID?
    /// 发送后自动回车（默认开）
    var appendNL = true

    static let databaseTableName = "quick_commands"
}

/// 命令文件夹（一层不嵌套）
struct QuickCommandFolder: Codable, Identifiable, Equatable, FetchableRecord, MutablePersistableRecord {
    var id = UUID()
    var name: String

    static let databaseTableName = "quick_folders"
}

/// 快速命令仓库：GRDB（与书签同库同队列，BookmarkStore 建表）；
/// UserDefaults 旧数据一次性迁移（异常保留旧键下次重试）；文件夹展开态 UserDefaults 记忆
@MainActor
final class QuickCommandStore: ObservableObject {
    @Published private(set) var commands: [QuickCommand] = []
    @Published private(set) var folders: [QuickCommandFolder] = []
    /// 展开态记忆（文件夹 id 集；默认全收起）
    @Published var expandedFolders: Set<UUID> = [] {
        didSet {
            if let data = try? JSONEncoder().encode(expandedFolders) {
                UserDefaults.standard.set(data, forKey: Self.expandedKey)
            }
        }
    }

    private var db: DatabaseQueue?
    /// UserDefaults 旧存储键（1.2.0 前的 JSON 列表）
    private static let legacyKey = "quickCommands"
    private static let expandedKey = "quickCmdExpandedFolders"

    init() {}

    /// 注入书签库队列并加载（MainWindowView onAppear；建表在 BookmarkStore.init）
    func attach(database: DatabaseQueue?) {
        guard db == nil else { return }
        db = database
        migrateLegacyIfNeeded()
        reload()
        if let data = UserDefaults.standard.data(forKey: Self.expandedKey),
           let set = try? JSONDecoder().decode(Set<UUID>.self, from: data) {
            expandedFolders = set
        }
    }

    func reload() {
        guard let db else { return }
        commands = (try? db.read { db in
            try QuickCommand.order(Column("name")).fetchAll(db)
        }) ?? []
        folders = (try? db.read { db in
            try QuickCommandFolder.order(Column("name")).fetchAll(db)
        }) ?? []
    }

    /// UserDefaults 旧数据一次性迁移（folderId=nil、appendNL=true；失败保留旧键重试）
    private func migrateLegacyIfNeeded() {
        guard let db,
              let data = UserDefaults.standard.data(forKey: Self.legacyKey) else { return }
        // 旧结构只有 id/name/command 三字段，独立结构解码避免新字段缺键失败
        struct LegacyCommand: Codable {
            var id = UUID()
            var name: String
            var command: String
        }
        guard let legacy = try? JSONDecoder().decode([LegacyCommand].self, from: data) else {
            return
        }
        do {
            try db.write { db in
                for item in legacy {
                    var cmd = QuickCommand(id: item.id, name: item.name, command: item.command,
                                           folderId: nil, appendNL: true)
                    try cmd.insert(db)
                }
            }
            UserDefaults.standard.removeObject(forKey: Self.legacyKey)
        } catch {
            NSLog("[Squall] 快速命令旧数据迁移失败，保留待重试: %@", "\(error)")
        }
    }

    // MARK: 命令 CRUD

    func add(name: String, command: String, folderId: UUID? = nil, appendNL: Bool = true) {
        guard let db else { return }
        var item = QuickCommand(name: name, command: command, folderId: folderId, appendNL: appendNL)
        do {
            try db.write { try item.insert($0) }
            reload()
        } catch {
            NSLog("[Squall] 快速命令写入失败: %@", "\(error)")
        }
    }

    func update(_ item: QuickCommand) {
        guard let db else { return }
        var cmd = item
        do {
            try db.write { try cmd.update($0) }
            reload()
        } catch {
            NSLog("[Squall] 快速命令更新失败: %@", "\(error)")
        }
    }

    func remove(_ item: QuickCommand) {
        guard let db else { return }
        try? db.write { try item.delete($0) }
        reload()
    }

    // MARK: 文件夹 CRUD

    func addFolder(_ name: String) {
        guard let db else { return }
        var folder = QuickCommandFolder(name: name)
        do {
            try db.write { try folder.insert($0) }
            reload()
        } catch {
            NSLog("[Squall] 快速命令文件夹写入失败: %@", "\(error)")
        }
    }

    func renameFolder(_ folder: QuickCommandFolder, to name: String) {
        guard let db else { return }
        var f = folder
        f.name = name
        try? db.write { try f.update($0) }
        reload()
    }

    /// 删除文件夹：子命令 folderId 置 nil 回根级（评审 P1-5，不级联删命令）
    func removeFolder(_ folder: QuickCommandFolder) {
        guard let db else { return }
        try? db.write { db in
            try folder.delete(db)
            try db.execute(sql: "UPDATE quick_commands SET folderId = NULL WHERE folderId = ?",
                           arguments: [folder.id])
        }
        expandedFolders.remove(folder.id)
        reload()
    }

    /// 展开态切换
    func toggleExpanded(_ folderID: UUID) {
        if expandedFolders.contains(folderID) {
            expandedFolders.remove(folderID)
        } else {
            expandedFolders.insert(folderID)
        }
    }
}

/// 批量输入（广播输入对话框：文本发送到 tab 内全部窗格）
struct BroadcastInputSheet: View {
    @Environment(\.palette) private var p
    let paneCount: Int
    let onSend: (String) -> Void
    let onClose: () -> Void

    @State private var text = ""

    var summaryText: String { L10n.t("broadcast.desc", paneCount) }

    var body: some View {
        SquallModal(title: L10n.t("broadcast.title"), width: 420, onDismiss: onClose) {
            VStack(alignment: .leading, spacing: 10) {
                Text(summaryText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.fog)
                SquallTextField(placeholder: L10n.t("broadcast.hint"), text: $text)
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onClose,
                    confirmTitle: L10n.t("broadcast.send"),
                    onConfirm: {
                        let payload = text
                        guard !payload.isEmpty else { return }
                        onSend(payload + "\n")
                        onClose()
                    }
                )
            }
        }
    }
}
