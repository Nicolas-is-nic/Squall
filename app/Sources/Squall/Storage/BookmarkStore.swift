import Foundation
import GRDB

/// 书签模型（GRDB 行；密码不入库，存 Keychain）
struct Bookmark: Codable, Identifiable, Equatable, FetchableRecord, MutablePersistableRecord {
    var id: UUID = UUID()
    var title: String
    var host: String
    var port: UInt16?
    var username: String
    /// 认证方式："password" | "key" | "agent"
    var authKind: String
    /// 私钥路径（authKind=key 时有效）
    var keyPath: String?
    var category: String?
    var tags: String?
    /// 跳板链（M6 引用化；JSON 数组字符串 = 有序书签 id，连接时解析、认证凭据跟随被引用书签）
    var hops: String?
    /// 连接代理（"socks5://host:port" / "http://host:port"；空=直连）
    var proxy: String?
    /// 书签级保活秒数（nil/0=跟随全局设置；对齐 ANCHOR keepaliveInterval）
    var keepaliveInterval: Int?
    var createdAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case authKind = "auth_kind"
        case id, title, host, port, username, keyPath, category, tags, hops, proxy, keepaliveInterval, createdAt
    }
}

/// 书签存储：GRDB（书签明文）+ Keychain（密码）
@MainActor
final class BookmarkStore: ObservableObject {
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published var searchText = ""

    private var db: DatabaseQueue?

    /// 密码经 Keychain 读写（service 常量；account 为书签 UUID）
    private let keychainService = "local.squall.bookmark"

    init() {
        let dir = NSHomeDirectory() + "/Library/Application Support/Squall"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            let queue = try DatabaseQueue(path: dir + "/bookmarks.sqlite")
            try queue.write { db in
                try db.create(table: "bookmark", ifNotExists: true) { t in
                    t.column("id", .text).primaryKey()
                    t.column("title", .text).notNull()
                    t.column("host", .text).notNull()
                    t.column("port", .integer)
                    t.column("username", .text).notNull()
                    t.column("auth_kind", .text).notNull()
                    t.column("keyPath", .text)
                    t.column("category", .text)
                    t.column("tags", .text)
                    t.column("hops", .text)
                    t.column("proxy", .text)
                    t.column("keepaliveInterval", .integer)
                    t.column("createdAt", .datetime).notNull()
                }
                // 旧库补列（GRDB 无 ifNotExists 的 addColumn 需自检）
                let cols = try db.columns(in: "bookmark").map(\.name)
                if !cols.contains("hops") {
                    try db.alter(table: "bookmark") { t in
                        t.add(column: "hops", .text)
                    }
                }
                if !cols.contains("proxy") {
                    try db.alter(table: "bookmark") { t in
                        t.add(column: "proxy", .text)
                    }
                }
                if !cols.contains("keepaliveInterval") {
                    try db.alter(table: "bookmark") { t in
                        t.add(column: "keepaliveInterval", .integer)
                    }
                }
                // 历史 id 编码迁移：GRDB 对 UUID 统一按 BLOB 编码写入，但能从 TEXT 解码；
                // 早期直接以 uuidString 落库的行可显示、却删除/更新按 BLOB 匹配不到（静默 0 行）。
                // 启动时把 TEXT id 统一迁回 BLOB（幂等；Keychain 账户用 uuidString 不受影响）。
                let textIds = try String.fetchAll(db, sql: "SELECT id FROM bookmark WHERE typeof(id) = 'text'")
                for textId in textIds {
                    if let uuid = UUID(uuidString: textId) {
                        try db.execute(sql: "UPDATE bookmark SET id = ? WHERE typeof(id) = 'text' AND id = ?",
                                       arguments: [uuid, textId])
                    }
                }
            }
            db = queue
            reload()
        } catch {
            NSLog("[Squall] 书签库初始化失败: %@", "\(error)")
        }
    }

    /// 搜索过滤后的书签列表
    var filtered: [Bookmark] {
        guard !searchText.isEmpty else { return bookmarks }
        let q = searchText.lowercased()
        return bookmarks.filter {
            $0.title.lowercased().contains(q)
                || $0.host.lowercased().contains(q)
                || ($0.category?.lowercased().contains(q) ?? false)
                || ($0.tags?.lowercased().contains(q) ?? false)
        }
    }

    func reload() {
        guard let db else { return }
        bookmarks = (try? db.read { db in
            try Bookmark
                .order(Column("createdAt").desc)
                .fetchAll(db)
        }) ?? []
    }

    /// 新增或更新书签；password 非空时写入 Keychain
    func save(_ bookmark: Bookmark, password: String?) {
        guard let db else { return }
        do {
            var b = bookmark
            try db.write { db in
                try b.save(db)
            }
            // 密码未变化时跳过重写：set 的重建动作会重置条目 ACL，导致此后每次读都弹钥匙串授权框
            if let password, !password.isEmpty,
               KeychainHelper.get(service: keychainService, account: bookmark.id.uuidString) != password {
                KeychainHelper.set(service: keychainService, account: bookmark.id.uuidString, value: password)
            }
            reload()
        } catch {
            NSLog("[Squall] 书签保存失败: %@", "\(error)")
        }
    }

    func delete(_ bookmark: Bookmark) {
        guard let db else { return }
        try? db.write { db in
            _ = try Bookmark.deleteOne(db, key: bookmark.id)
        }
        KeychainHelper.delete(service: keychainService, account: bookmark.id.uuidString)
        reload()
    }

    /// 取书签密码（连接时用；读出后立即用于 cfg，不落日志）
    func password(for bookmark: Bookmark) -> String {
        KeychainHelper.get(service: keychainService, account: bookmark.id.uuidString) ?? ""
    }

    /// 书签转连接配置
    func config(for bookmark: Bookmark) -> SessionConfigSwift {
        let pw = password(for: bookmark)
        var cfg: SessionConfigSwift
        switch bookmark.authKind {
        case "agent":
            cfg = SessionConfigSwift.sshAgent(host: bookmark.host, port: bookmark.port, username: bookmark.username)
        case "key":
            cfg = SessionConfigSwift.ssh(
                host: bookmark.host, port: bookmark.port,
                username: bookmark.username, password: pw,
                keyPath: bookmark.keyPath)
        default:
            cfg = SessionConfigSwift.ssh(
                host: bookmark.host, port: bookmark.port,
                username: bookmark.username, password: pw)
        }
        // M5b：跳板链书签化（JSON -> hops）
        // M5b→M6：跳板链书签引用化（hops = 有序书签 id JSON；连接时解析，认证凭据跟随被引用书签）
        cfg.ssh?.hops = resolveHopChain(of: bookmark, visited: [bookmark.id])
        // M5b：书签代理（全局开关打开时生效）
        if let proxy = bookmark.proxy, !proxy.isEmpty,
           SettingsStore.shared.enableGlobalProxy {
            cfg.ssh?.proxy = proxy
        } else if SettingsStore.shared.enableGlobalProxy,
                  !SettingsStore.shared.defaultProxy.isEmpty {
            cfg.ssh?.proxy = SettingsStore.shared.defaultProxy
        }
        return cfg
    }
    /// 解析跳板引用链（递归拉平被引用书签自身的跳板；visited 防环与自引用）
    private func resolveHopChain(of bookmark: Bookmark, visited: Set<UUID>) -> [SessionConfigSwift.SshHopSwift] {
        guard let json = bookmark.hops, let data = json.data(using: .utf8),
              let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
        var result: [SessionConfigSwift.SshHopSwift] = []
        for id in ids {
            guard !visited.contains(id),
                  let ref = bookmarks.first(where: { $0.id == id }) else {
                NSLog("[Squall] 跳板引用无效或成环，已跳过: %@", id.uuidString)
                continue
            }
            // 被引用书签自身的跳板先递归展开（流量依次经过）
            result.append(contentsOf: resolveHopChain(of: ref, visited: visited.union([ref.id])))
            result.append(hopConfig(from: ref))
        }
        return result
    }

    /// 书签 → 单跳配置（认证按其 authKind：密码走 Keychain，私钥口令也走 Keychain；读文件失败回退 agent 并记日志）
    private func hopConfig(from b: Bookmark) -> SessionConfigSwift.SshHopSwift {
        let auth: SessionConfigSwift.SshAuthSwift
        switch b.authKind {
        case "key":
            if let path = b.keyPath, let key = try? String(contentsOfFile: path, encoding: .utf8) {
                // 口令与密码同槽位存 Keychain；加密私钥缺口令会在 Rust 侧解密失败（review P1-2）
                auth = .key(privateKey: key, passphrase: password(for: b))
            } else {
                NSLog("[Squall] 跳板私钥读取失败，回退 agent 认证: %@", b.title)
                auth = .agent
            }
        case "agent":
            auth = .agent
        default:
            auth = .password(password(for: b))
        }
        return SessionConfigSwift.SshHopSwift(
            host: b.host, port: b.port, username: b.username,
            auth: auth, knownHostsPath: nil)
    }

    // MARK: 空文件夹（管理器树用；文件夹=category 分组视图，无实体表）

    private static let emptyFoldersKey = "mgr.emptyFolders"

    /// 用户手动创建的空文件夹（持久化 UserDefaults；有书签后从列表移除）
    @Published var emptyFolders: [String] = [] {
        didSet {
            UserDefaults.standard.set(emptyFolders, forKey: Self.emptyFoldersKey)
        }
    }

    /// 新建文件夹（重名忽略）
    func addFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let used = Set(bookmarks.compactMap(\.category)).union(emptyFolders)
        guard !used.contains(trimmed) else { return }
        emptyFolders.append(trimmed)
    }

    /// 删除空文件夹（仅当该分类下已无书签）
    func removeFolder(_ name: String) {
        let hasBookmarks = bookmarks.contains { $0.category == name }
        guard !hasBookmarks else { return }
        emptyFolders.removeAll { $0 == name }
    }
    /// 级联删除文件夹：DB 删除成功的行才清 Keychain；失败行记日志不阻塞其余（review P2-1）
    func deleteFolderCascade(_ name: String) {
        guard let db else { return }
        let victims = bookmarks.filter { $0.category == name }
        try? db.write { db in
            for b in victims {
                do {
                    if try Bookmark.deleteOne(db, key: b.id) {
                        KeychainHelper.delete(service: keychainService, account: b.id.uuidString)
                    }
                } catch {
                    NSLog("[Squall] 级联删除书签失败（保留行与口令）%@: %@", b.title, "\(error)")
                }
            }
        }
        emptyFolders.removeAll { $0 == name }
        reload()
    }


    /// 全部分类名（书签 category 去重 + 空文件夹，排序）
    var allCategories: [String] {
        let fromBookmarks = Set(bookmarks.compactMap(\.category))
        return Array(fromBookmarks.union(emptyFolders)).sorted()
    }

}

/// Keychain 读写工具（Generic Password；M1 简化为同步接口）
enum KeychainHelper {
    static func set(service: String, account: String, value: String) {
        let data = Data(value.utf8)
        // 查询条件（service+account 唯一定位条目）
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // 已存在则原地更新（保留创建时的 ACL 信任列表；delete+add 会重置 ACL 引发反复弹授权框）
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            if addStatus != errSecSuccess {
                NSLog("[Squall] Keychain 写入失败: %d", addStatus)
            }
        } else if status != errSecSuccess {
            NSLog("[Squall] Keychain 更新失败: %d", status)
        }
    }

    static func get(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
