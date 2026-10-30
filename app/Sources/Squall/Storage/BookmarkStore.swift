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
    /// 跳板链（M5b 书签化；JSON 数组字符串：[{host,port,username,authKind,keyPath}]）
    var hops: String?
    /// 连接代理（"socks5://host:port" / "http://host:port"；空=直连）
    var proxy: String?
    var createdAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case id, title, host, port, username, keyPath, category, tags, hops, proxy, createdAt
        case authKind = "auth_kind"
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
            if let password, !password.isEmpty {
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
        if let hopsJson = bookmark.hops, let data = hopsJson.data(using: .utf8),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            cfg.ssh?.hops = raw.compactMap { hop in
                guard let host = hop["host"] as? String else { return nil }
                let auth: SessionConfigSwift.SshAuthSwift
                switch hop["authKind"] as? String {
                case "key":
                    let keyPath = hop["keyPath"] as? String
                    if let keyPath, let key = try? String(contentsOfFile: keyPath, encoding: .utf8) {
                        auth = .key(privateKey: key, passphrase: nil)
                    } else {
                        auth = .agent
                    }
                case "agent":
                    auth = .agent
                default:
                    auth = .password(hop["password"] as? String ?? "")
                }
                return SessionConfigSwift.SshHopSwift(
                    host: host,
                    port: hop["port"] as? UInt16,
                    username: hop["username"] as? String ?? NSUserName(),
                    auth: auth,
                    knownHostsPath: nil)
            }
        }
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
    /// 级联删除文件夹：删除该分类下全部书签（含 Keychain 秘钥）并移除空文件夹记录
    func deleteFolderCascade(_ name: String) {
        guard let db else { return }
        let victims = bookmarks.filter { $0.category == name }
        try? db.write { db in
            for b in victims {
                _ = try? Bookmark.deleteOne(db, key: b.id)
            }
        }
        for b in victims {
            KeychainHelper.delete(service: keychainService, account: b.id.uuidString)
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
        delete(service: service, account: account)
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("[Squall] Keychain 写入失败: %d", status)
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
