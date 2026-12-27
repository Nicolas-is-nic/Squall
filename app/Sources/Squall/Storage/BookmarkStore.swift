import Foundation
import GRDB

/// 书签模型（GRDB 行；密码存 secret 表密文，不落本表）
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
    /// 书签级保活秒数（nil/0=跟随全局设置；对齐参考实现 keepaliveInterval）
    var keepaliveInterval: Int?
    var createdAt: Date = Date()
    /// 最近连接成功时间（1.3.0 RECENT 真实化；nil=从未连接，session_opened 回填）
    var lastConnectedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, title, host, port, username, keyPath, category, tags, hops, proxy, keepaliveInterval, createdAt
        case authKind = "auth_kind"
        case lastConnectedAt
    }
}

/// 只保留出错的角色和原因，避免把文件路径或凭据带入提示。
struct BookmarkKeyError: LocalizedError, Equatable {
    enum Role: String { case target, jump }
    enum Reason: String { case empty, directory, missing, permission, unreadable }

    let role: Role
    let reason: Reason

    var errorDescription: String? {
        L10n.t("ssh.keyError.\(reason.rawValue)", L10n.t("ssh.keyError.\(role.rawValue)"))
    }
}

extension Bookmark {
    /// 测试连接装配使用的最小快照（不携带凭据）。
    var testRecord: SshTestHostRecord {
        SshTestHostRecord(id: id, host: host, port: port, username: username,
                          authKind: authKind, keyPath: keyPath, hops: hops, proxy: proxy)
    }
}

/// 书签存储：GRDB（书签明文 + secret 密文两表）+ 凭据加密经 Rust sc_secret_*（方案 B）
@MainActor
final class BookmarkStore: ObservableObject {
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published var searchText = ""
    /// 凭据模块就绪（init + check 自检通过；此前读密码回退 Keychain）
    @Published private(set) var secretReady = false
    /// 凭据模块首次初始化已结束（成功或失败）；测试连接等待其结束后再判定凭据读取结果
    @Published private(set) var secretBootstrapSettled = false
#if DEBUG
    /// 仅测试：替换测试连接的凭据读取结果（模拟延迟/失败/迟到回填），正式连接不读取该钩子。
    var testCredentialOverride: ((Bookmark) -> TestCredentialRead)?
#endif

    private var db: DatabaseQueue?

    /// 暴露队列（QuickCommandStore 注入同库同队列；1.3.0 条目四）
    var database: DatabaseQueue? { db }
    /// 测试连接装配私钥路径时使用的当前用户主目录（不触碰个人文件）
    var testHomeDirectory: String { homeDirectory }
    /// Keychain（仅迁移期与回退读；方案 B 前的旧存储）
    private let keychainService = "local.squall.bookmark"
    private let dataDir: String

    private let defaults: UserDefaults
    private let useLegacyKeychain: Bool
    private let homeDirectory: String

    init(directory: String? = nil, defaults: UserDefaults = .standard, useLegacyKeychain: Bool = true,
         homeDirectory: String = NSHomeDirectory()) {
        self.homeDirectory = homeDirectory
        self.defaults = defaults
        self.useLegacyKeychain = useLegacyKeychain
        emptyFolders = defaults.stringArray(forKey: Self.emptyFoldersKey) ?? []
        // 路径可注入（单测用）；默认用户数据目录
        let dir = directory ?? (homeDirectory + "/Library/Application Support/Squall")
        dataDir = dir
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
                    t.column("lastConnectedAt", .datetime)
                }
                // 凭据密文表（方案 B；id 与 bookmark.id 同键同 BLOB 编码）
                try db.create(table: "secret", ifNotExists: true) { t in
                    t.column("id", .blob).primaryKey()
                    t.column("blob", .text).notNull()
                }
                try db.create(table: "secret_meta", ifNotExists: true) { t in
                    t.column("key", .text).primaryKey()
                    t.column("value", .blob).notNull()
                }
                // 快速命令与文件夹（1.3.0 条目四；QuickCommandStore 注入同一队列使用）
                try db.create(table: "quick_commands", ifNotExists: true) { t in
                    t.column("id", .blob).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("command", .text).notNull()
                    t.column("folderId", .blob)
                    t.column("appendNL", .integer).notNull()
                }
                try db.create(table: "quick_folders", ifNotExists: true) { t in
                    t.column("id", .blob).primaryKey()
                    t.column("name", .text).notNull()
                }
                try WorkspaceStore.createTable(db)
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
                if !cols.contains("lastConnectedAt") {
                    try db.alter(table: "bookmark") { t in
                        t.add(column: "lastConnectedAt", .datetime)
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
        bootstrapSecrets()
    }

    // MARK: 凭据模块引导（后台；100k PBKDF2 + ioreg 不冻主线程）

    private func bootstrapSecrets() {
        guard let dbQueue = db else { return }
        let dir = dataDir
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // salt：读库或生成落库（GRDB 独占写）
                let salt: String = try await dbQueue.write { db in
                    if let row = try SecretMetaRow.fetchOne(db, key: "salt"),
                       let existing = String(data: row.value, encoding: .utf8) {
                        return existing
                    }
                    let fresh = try SecretFfi.genSalt()
                    var saltRow = SecretMetaRow(key: "salt", value: Data(fresh.utf8))
                    try saltRow.save(db)
                    return fresh
                }
                try SecretFfi.initialize(saltB64: salt, deviceDir: dir)
                // check 行自检（密钥链完整性；缺行则建立）
                try await dbQueue.write { db in
                    if let row = try SecretMetaRow.fetchOne(db, key: "check"),
                       let blob = String(data: row.value, encoding: .utf8) {
                        _ = try SecretFfi.decrypt(blob) // 失败即密钥链断（机器标识/salt 变更）
                    } else {
                        let blob = try SecretFfi.encrypt("squall-check")
                        var checkRow = SecretMetaRow(key: "check", value: Data(blob.utf8))
                        try checkRow.save(db)
                    }
                }
                await self?.markSecretReady()
                await self?.migrateFromKeychain()
            } catch {
                // 密钥链断/初始化失败：读路径维持 Keychain 回退，本启不迁移
                NSLog("[Squall] 凭据模块初始化失败（回退 Keychain 读）: %@", "\(error)")
                await self?.markSecretBootstrapFailed()
            }
        }
    }

    private func markSecretReady() {
        secretReady = true
        secretBootstrapSettled = true
    }

    private func markSecretBootstrapFailed() {
        secretBootstrapSettled = true
    }

    // MARK: Keychain → secret 迁移（可幂等、可回滚、回验后延迟删）

    /// 连续 N 启迁移完整后才删 Keychain 条目（窗口内可全身回退）
    private static let keychainDeleteAfterLaunches = 3

    private func migrateFromKeychain() async {
        guard useLegacyKeychain, let db else { return }
        do {
            var migrated: [(UUID, String)] = []
            for b in bookmarks {
                // 只迁 Keychain 仍可读到的（用户拒绝授权=保留条目下启再试）
                guard let pw = KeychainHelper.get(service: keychainService, account: b.id.uuidString),
                      !pw.isEmpty else { continue }
                let blob = try SecretFfi.encrypt(pw)
                // 回读比对一致才计入待删（防加密静默损坏）
                let verified = (try? SecretFfi.decrypt(blob)) == pw
                try await db.write { db in
                    var row = SecretRow(id: b.id, blob: blob)
                    try row.save(db)
                }
                if verified {
                    migrated.append((b.id, pw))
                } else {
                    NSLog("[Squall] 凭据迁移回验不一致，中止本启迁移: %@", b.title)
                    return
                }
            }
            // kmig 计数（连续完整迁移的启动次数）
            let count: Int = try await db.write { db in
                let current = try SecretMetaRow.fetchOne(db, key: "kmig")
                    .flatMap { Int(String(data: $0.value, encoding: .utf8) ?? "") } ?? 0
                let next = current + 1
                var kmigRow = SecretMetaRow(key: "kmig", value: Data("\(next)".utf8))
                try? kmigRow.save(db)
                return next
            }
            if count >= Self.keychainDeleteAfterLaunches {
                for (id, _) in migrated {
                    KeychainHelper.delete(service: keychainService, account: id.uuidString)
                }
                try? await db.write { db in
                    _ = try SecretMetaRow.deleteOne(db, key: "kmig")
                }
                NSLog("[Squall] Keychain 凭据迁移完成，已清理 %lu 条旧条目", migrated.count)
            }
        } catch {
            NSLog("[Squall] Keychain 凭据迁移中止（保留条目下启重试）: %@", "\(error)")
        }
    }

    // MARK: 密码读写（secret 表密文；未就绪/解密失败回退 Keychain）

    /// 取书签密码（连接时用；读出后立即用于 cfg，不落日志）
    func password(for bookmark: Bookmark) -> String {
        guard let db else { return "" }
        if secretReady,
           let row = try? db.read({ db in try SecretRow.fetchOne(db, key: bookmark.id) }),
           let plain = try? SecretFfi.decrypt(row.blob) {
            return plain
        }
        guard useLegacyKeychain else { return "" }
        return KeychainHelper.get(service: keychainService, account: bookmark.id.uuidString) ?? ""
    }

    /// 测试连接用：区分已读、确认无值、仍在加载和读取失败；正式连接仍走 `password(for:)`。
    func testCredential(for bookmark: Bookmark) -> TestCredentialRead {
#if DEBUG
        if let override = testCredentialOverride { return override(bookmark) }
#endif
        guard let db else { return .failed(code: 6002) }
        let row: SecretRow?
        do {
            row = try db.read { db in try SecretRow.fetchOne(db, key: bookmark.id) }
        } catch {
            return .failed(code: 6002)
        }
        if let row {
            if secretReady {
                do {
                    return .loaded(try SecretFfi.decrypt(row.blob))
                } catch {
                    let code = (error as? ScErrorFfi)?.code ?? 7002
                    if useLegacyKeychain {
                        switch KeychainHelper.load(service: keychainService, account: bookmark.id.uuidString) {
                        case .value(let value): return .loaded(value)
                        case .notFound, .error: return .failed(code: code)
                        }
                    }
                    return .failed(code: code)
                }
            }
            if !secretBootstrapSettled {
                return .loading
            }
            // 初始化失败：沿用允许的 Keychain 回退；已有密文却无法解密时按本地读取失败处理
            if useLegacyKeychain {
                switch KeychainHelper.load(service: keychainService, account: bookmark.id.uuidString) {
                case .value(let value): return .loaded(value)
                case .notFound, .error: return .failed(code: 7001)
                }
            }
            return .failed(code: 7001)
        }
        if useLegacyKeychain {
            switch KeychainHelper.load(service: keychainService, account: bookmark.id.uuidString) {
            case .value(let value): return .loaded(value)
            case .notFound: return .missing
            case .error(let status):
                NSLog("[Squall] 测试连接读取 Keychain 失败: %d", status)
                return .failed(code: 6002)
            }
        }
        return .missing
    }

    /// 未编辑凭据传 nil，明确清空传空串，非空值替换。书签与密文同事务提交。
    func save(_ bookmark: Bookmark, password: String?) throws {
        guard let db else { throw ScErrorFfi(code: 6002, message: "书签库不可用") }
        var b = bookmark
        let change = b.authKind == "agent" ? "" : password
        let blob: String?
        if let change, !change.isEmpty {
            guard secretReady else { throw ScErrorFfi(code: 7001, message: "凭据模块尚未就绪") }
            blob = try SecretFfi.encrypt(change)
        } else {
            blob = nil
        }
        try db.write { db in
            try b.save(db)
            if let blob {
                var row = SecretRow(id: b.id, blob: blob)
                try row.save(db)
            } else if change != nil {
                _ = try SecretRow.deleteOne(db, key: b.id)
            }
        }
        reload()
    }

    func delete(_ bookmark: Bookmark) {
        guard let db else { return }
        try? db.write { db in
            _ = try Bookmark.deleteOne(db, key: bookmark.id)
            _ = try SecretRow.deleteOne(db, key: bookmark.id)
        }
        if useLegacyKeychain { KeychainHelper.delete(service: keychainService, account: bookmark.id.uuidString) }
        reload()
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

    /// 连接成功回填（session_opened 驱动；1.3.0 RECENT 真实化）
    func markConnected(bookmarkID: UUID) {
        guard let db else { return }
        let now = Date()
        try? db.write { db in
            try db.execute(sql: "UPDATE bookmark SET lastConnectedAt = ? WHERE id = ?",
                           arguments: [now, bookmarkID])
        }
        // 就地更新列表，避免整表重载导致列表闪烁
        if let idx = bookmarks.firstIndex(where: { $0.id == bookmarkID }) {
            bookmarks[idx].lastConnectedAt = now
        }
    }

    nonisolated static func recentSorted(_ list: [Bookmark], limit: Int = 5) -> [Bookmark] {
        Array(list.sorted {
            ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
        }.prefix(limit))
    }
    /// 书签转连接配置
    func config(for bookmark: Bookmark, settings: SettingsStore? = nil) throws -> SessionConfigSwift {
        let settings = settings ?? SettingsStore.shared
        let target = try hopConfig(from: bookmark, role: .target)
        var cfg = SessionConfigSwift(kind: "ssh", command: nil, ssh: .init(
            host: target.host, port: target.port, username: target.username,
            auth: target.auth, knownHostsPath: nil))
        settings.apply(to: &cfg)
        if let seconds = bookmark.keepaliveInterval, seconds > 0 {
            cfg.keepaliveIntervalMs = UInt64(seconds) * 1000
        }
        // M5b→M6：跳板链书签引用化（hops = 有序书签 id JSON；连接时解析，认证凭据跟随被引用书签）
        cfg.ssh?.hops = try resolveHopChain(of: bookmark, visited: [bookmark.id])
        // M5b：书签代理（全局开关打开时生效）
        if let proxy = bookmark.proxy, !proxy.isEmpty,
           settings.enableGlobalProxy {
            cfg.ssh?.proxy = proxy
        } else if settings.enableGlobalProxy,
                  !settings.defaultProxy.isEmpty {
            cfg.ssh?.proxy = settings.defaultProxy
        }
        return cfg
    }

    /// 解析跳板引用链（递归拉平被引用书签自身的跳板；visited 防环与自引用）
    private func resolveHopChain(of bookmark: Bookmark, visited: Set<UUID>) throws -> [SessionConfigSwift.SshHopSwift] {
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
            result.append(contentsOf: try resolveHopChain(of: ref, visited: visited.union([ref.id])))
            result.append(try hopConfig(from: ref, role: .jump))
        }
        return result
    }

    private func readPrivateKey(_ path: String?, role: BookmarkKeyError.Role) throws -> String {
        do {
            return try SshTestKeyFileReader.read(path: path, homeDirectory: homeDirectory)
        } catch let error as SshTestKeyReadError {
            let reason: BookmarkKeyError.Reason
            switch error.reason {
            case "empty": reason = .empty
            case "directory": reason = .directory
            case "notFound": reason = .missing
            case "permission": reason = .permission
            default: reason = .unreadable
            }
            throw BookmarkKeyError(role: role, reason: reason)
        }
    }

    private func hopConfig(from b: Bookmark, role: BookmarkKeyError.Role) throws -> SessionConfigSwift.SshHopSwift {
        let auth: SessionConfigSwift.SshAuthSwift
        switch b.authKind {
        case "key":
            let key = try readPrivateKey(b.keyPath, role: role)
            // 口令与密码同槽位；加密私钥缺口令会在 Rust 侧解密失败（review P1-2）
            let phrase = password(for: b)
            auth = .key(privateKey: key, passphrase: phrase.isEmpty ? nil : phrase)
        case "agent":
            auth = .agent
        default:
            auth = .password(password(for: b))
        }
        return SessionConfigSwift.SshHopSwift(
            host: b.host, port: b.port, username: b.username,
            auth: auth, knownHostsPath: nil)
    }

    // MARK: 导入导出（方案 B；口令加密单一文件跨机迁移）

    struct ExportPayload {
        let json: String
        let undecryptable: Int
    }

    /// 导出装配（主线程快路径：解密各条密码组 JSON；600k PBKDF2 加密由调用方后台执行）
    /// tags 导出为纯数组（与 Windows 端格式一致）；顶层带全量文件夹（含空文件夹）
    func exportPayload() -> ExportPayload {
        var items: [[String: Any]] = []
        var failed = 0
        for b in bookmarks {
            var item: [String: Any] = [
                "id": b.id.uuidString,
                "title": b.title,
                "host": b.host,
                "port": b.port ?? 22,
                "username": b.username,
                "authKind": b.authKind,
                "keyPath": b.keyPath ?? "",
                "category": b.category ?? "",
                "hops": b.hops ?? "",
                "proxy": b.proxy ?? "",
                "keepaliveInterval": b.keepaliveInterval ?? 0,
                "createdAt": b.createdAt.timeIntervalSince1970,
                "lastConnectedAt": b.lastConnectedAt?.timeIntervalSince1970 ?? 0,
            ]
            // tags：本机存 JSON 数组字符串，导出为纯数组（与 Windows 端格式一致）
            let tagsArray: [Any] = b.tags
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [Any] ?? []
            item["tags"] = tagsArray
            let pw = password(for: b)
            if pw.isEmpty && b.authKind != "agent" && hasStoredSecret(b.id) {
                failed += 1 // 有存档但本机解不开（密钥链变更）
            }
            item["secret"] = pw
            items.append(item)
        }
        // 顶层带全量文件夹（含空文件夹；导入端合并保真）
        let json = (try? JSONSerialization.data(withJSONObject: ["version": 1, "bookmarks": items, "folders": allCategories]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return ExportPayload(json: json, undecryptable: failed)
    }

    private func hasStoredSecret(_ id: UUID) -> Bool {
        guard let db else { return false }
        return ((try? db.read({ db in try SecretRow.fetchOne(db, key: id) })) ?? nil) != nil
    }

    struct ImportOutcome {
        let added: Int
        let updated: Int
        let droppedHops: Int
    }

    /// 导入并合并（同 host+port+username 同 authKind → 更新；不同 authKind → 追加；id 撞车重生成并重映射 hops）
    /// decryptedJson 由调用方后台解密后传入（避免 MainActor 上跑 600k PBKDF2）
    func importMerge(decryptedJson: String) throws -> ImportOutcome {
        guard let db else { throw ScErrorFfi(code: 6002, message: "书签库不可用") }
        let json = decryptedJson
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["bookmarks"] as? [[String: Any]] else {
            throw ScErrorFfi(code: 7004, message: "导出文件结构异常")
        }
        // 归一化判重键
        func normKey(_ host: String, _ port: Int, _ user: String) -> String {
            "\(host.trimmingCharacters(in: .whitespaces).lowercased()):\(port):\(user.trimmingCharacters(in: .whitespaces))"
        }
        // tags：导入纯数组 → 本机 JSON 数组字符串存储（与导出对称）
        func tagsFromItem(_ item: [String: Any]) -> String? {
            let list = (item["tags"] as? [Any])?.compactMap { $0 as? String } ?? []
            guard !list.isEmpty else { return nil }
            return (try? JSONSerialization.data(withJSONObject: list))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        var existing: [String: Bookmark] = [:]
        for b in bookmarks {
            existing[normKey(b.host, Int(b.port ?? 22), b.username) + "|" + b.authKind] = b
        }
        var toAdd: [Bookmark] = []
        var toUpdate: [Bookmark] = []
        var secrets: [UUID: String] = [:]
        var idRemap: [String: UUID] = [:]
        func sourceKey(_ id: String) -> String { UUID(uuidString: id)?.uuidString ?? id }
        for item in items {
            // 保真导入：空 host 条目也如实还原（曾静默跳过导致「文件夹整体消失」，
            // 用户口径：导出是啥样导入就应是啥样，不校验不丢弃）
            let host = (item["host"] as? String) ?? ""
            let port = (item["port"] as? Int) ?? 22
            let user = (item["username"] as? String) ?? NSUserName()
            let authKind = (item["authKind"] as? String) ?? "password"
            let key = normKey(host, port, user) + "|" + authKind
            let sourceID = item["id"] as? String ?? ""
            let id = UUID(uuidString: sourceID) ?? UUID()
            var bm: Bookmark
            if let mine = existing[key] {
                bm = mine // 更新分支保持本机 id（hops 引用不断链）
                bm.title = (item["title"] as? String) ?? mine.title
                bm.keyPath = (item["keyPath"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                bm.category = (item["category"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                bm.hops = (item["hops"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                bm.proxy = (item["proxy"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                bm.keepaliveInterval = (item["keepaliveInterval"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                bm.tags = tagsFromItem(item)
                toUpdate.append(bm)
            } else {
                bm = Bookmark(
                    id: id,
                    title: (item["title"] as? String) ?? host,
                    host: host,
                    port: UInt16(clamping: port),
                    username: user,
                    authKind: authKind,
                    keyPath: (item["keyPath"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    category: (item["category"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    tags: tagsFromItem(item),
                    hops: (item["hops"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    proxy: (item["proxy"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    keepaliveInterval: (item["keepaliveInterval"] as? Int).flatMap { $0 > 0 ? $0 : nil },
                    createdAt: Date(),
                    // 新增条目还原导入的连接时间（跨机迁移不丢字段；更新条目保留本机值——连接历史是设备本机行为）
                    lastConnectedAt: (item["lastConnectedAt"] as? Double)
                        .flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil })
                if bookmarks.contains(where: { $0.id == id }) || toAdd.contains(where: { $0.id == id }) {
                    bm.id = UUID()
                }
                toAdd.append(bm)
            }
            if !sourceID.isEmpty { idRemap[sourceKey(sourceID)] = bm.id }
            if let secret = item["secret"] as? String, !secret.isEmpty {
                secrets[bm.id] = secret
            }
        }
        // 全部本机编号确定后再按源字符串解析，允许 Windows 非 UUID 编号和前向引用。
        let valid = Set(bookmarks.map(\.id)).union(toAdd.map(\.id))
        var dropped = 0
        func remapHops(_ json: String?, owner: UUID) -> String? {
            guard let json, let data = json.data(using: .utf8),
                  let ids = try? JSONDecoder().decode([String].self, from: data) else { return json }
            let filtered = ids.compactMap { raw -> UUID? in
                guard let id = idRemap[sourceKey(raw)] ?? UUID(uuidString: raw),
                      id != owner, valid.contains(id) else {
                    dropped += 1
                    return nil
                }
                return id
            }
            if filtered.isEmpty { return nil }
            return String(data: (try? JSONEncoder().encode(filtered)) ?? Data(), encoding: .utf8)
        }
        for i in toAdd.indices {
            toAdd[i].hops = remapHops(toAdd[i].hops, owner: toAdd[i].id)
        }
        for i in toUpdate.indices {
            toUpdate[i].hops = remapHops(toUpdate[i].hops, owner: toUpdate[i].id)
        }
        // 单事务落库（书签 + 密文）
        try db.write { db in
            for var bm in toUpdate {
                try bm.save(db)
            }
            for var bm in toAdd {
                try bm.save(db)
            }
            for (id, secret) in secrets {
                if let blob = try? SecretFfi.encrypt(secret) {
                    var row = SecretRow(id: id, blob: blob)
                    try row.save(db)
                }
            }
        }
        // 顶层 folders 合并（含空文件夹保真；判重后追加）
        if let list = root["folders"] as? [String] {
            let used = Set(bookmarks.compactMap(\.category)).union(emptyFolders)
            var next = emptyFolders
            var changed = false
            for name in list {
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty && !used.contains(trimmed) && !next.contains(trimmed) {
                    next.append(trimmed)
                    changed = true
                }
            }
            if changed {
                emptyFolders = next.sorted()
            }
        }
        reload()
        return ImportOutcome(added: toAdd.count, updated: toUpdate.count, droppedHops: dropped)
    }

    // MARK: 空文件夹（管理器树用；文件夹=category 分组视图，无实体表）

    private static let emptyFoldersKey = "mgr.emptyFolders"

    /// 用户手动创建的空文件夹（持久化 UserDefaults；有书签后从列表移除）
    @Published var emptyFolders: [String] = [] {
        didSet {
            defaults.set(emptyFolders, forKey: Self.emptyFoldersKey)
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

    /// 级联删除文件夹：同事务删书签与密文行；DB 删除成功才清 Keychain；失败行记日志不阻塞其余
    func deleteFolderCascade(_ name: String) {
        guard let db else { return }
        let victims = bookmarks.filter { $0.category == name }
        var keychainVictims: [UUID] = []
        try? db.write { db in
            for b in victims {
                do {
                    _ = try SecretRow.deleteOne(db, key: b.id)
                    if try Bookmark.deleteOne(db, key: b.id) {
                        keychainVictims.append(b.id)
                    }
                } catch {
                    NSLog("[Squall] 级联删除书签失败（保留行与口令）%@: %@", b.title, "\(error)")
                }
            }
        }
        for id in keychainVictims where useLegacyKeychain {
            KeychainHelper.delete(service: keychainService, account: id.uuidString)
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

/// Keychain 读写工具（旧存储；方案 B 迁移期回退读 + 迁移源，验证完成后移除）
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

    enum LoadResult {
        case value(String)
        case notFound
        case error(OSStatus)
    }

    static func load(service: String, account: String) -> LoadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess, let data = result as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return .error(status == errSecSuccess ? errSecParam : status)
        }
        return .value(text)
    }

    static func get(service: String, account: String) -> String? {
        if case .value(let text) = load(service: service, account: account) { return text }
        return nil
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
