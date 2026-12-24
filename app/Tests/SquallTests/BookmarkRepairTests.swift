import XCTest
import GRDB
@testable import Squall

final class BookmarkRepairTests: XCTestCase {
    @MainActor private func withStore(_ body: @MainActor (BookmarkStore, UserDefaults, URL) async throws -> Void) async throws {
        let name = "squall-bookmark-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = BookmarkStore(directory: dir.path, defaults: defaults, useLegacyKeychain: false,
                                  homeDirectory: dir.path)
        try await ready(store)
        try await body(store, defaults, dir)
    }

    @MainActor private func ready(_ store: BookmarkStore) async throws {
        for _ in 0..<500 {
            if store.secretReady { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw ScErrorFfi(code: 7001, message: "测试凭据库初始化超时")
    }

    @MainActor func test编辑保留替换清空和事务回滚() async throws {
        try await withStore { store, defaults, dir in
            var b = Bookmark(title: "原名", host: "one", username: "u", authKind: "key")
            try store.save(b, password: "first")
            let db = try XCTUnwrap(store.database)
            func blob() throws -> String? {
                try db.read { try SecretRow.fetchOne($0, key: b.id)?.blob }
            }
            let original = try XCTUnwrap(blob())
            b.title = "改名"
            let same = ManagerFormView.SavedBookmark(bookmark: b, originalKind: "key", originalSecret: "first",
                                                     password: "", passphrase: "first")
            XCTAssertNil(same.password)
            try store.save(b, password: same.password)
            XCTAssertTrue(try blob() == original)
            try await db.write { try $0.execute(sql: "CREATE TRIGGER fail_save BEFORE UPDATE ON secret BEGIN SELECT RAISE(ABORT, '回滚'); END") }
            b.title = "重试"
            let change = ManagerFormView.SavedBookmark(bookmark: b, originalKind: "key", originalSecret: "first",
                                                       password: "", passphrase: "next")
            XCTAssertThrowsError(try store.save(b, password: change.password))
            store.reload()
            XCTAssertEqual(store.bookmarks.first?.title, "改名")
            XCTAssertTrue(try blob() == original)
            try await db.write { try $0.execute(sql: "DROP TRIGGER fail_save") }
            try store.save(b, password: change.password)
            let reopened = BookmarkStore(directory: dir.path, defaults: defaults, useLegacyKeychain: false)
            try await ready(reopened)
            XCTAssertTrue(reopened.password(for: b) == "next")
            let clear = ManagerFormView.SavedBookmark(bookmark: b, originalKind: "key", originalSecret: "next",
                                                      password: "", passphrase: "")
            try reopened.save(b, password: clear.password)
            XCTAssertNil(try blob())
            b.authKind = "password"
            let switched = ManagerFormView.SavedBookmark(bookmark: b, originalKind: "key", originalSecret: "",
                                                         password: "new", passphrase: "ignored")
            try reopened.save(b, password: switched.password)
            XCTAssertTrue(reopened.password(for: b) == "new")
            b.authKind = "agent"
            try reopened.save(b, password: nil)
            XCTAssertNil(try blob())
        }
    }

    @MainActor func test目标与跳板使用各自口令和保活覆盖() async throws {
        try await withStore { store, defaults, dir in
            let settings = SettingsStore(defaults: defaults)
            settings.keepaliveInterval = 12000
            let file = dir.appendingPathComponent("fixture")
            try Data("fixture".utf8).write(to: file)
            let jump = Bookmark(title: "跳板", host: "jump", username: "u", authKind: "key", keyPath: file.path)
            var target = Bookmark(title: "目标", host: "host", username: "u", authKind: "key", keyPath: "~/fixture")
            try store.save(jump, password: "a")
            try store.save(target, password: "b")
            let direct = try store.config(for: target, settings: settings)
            XCTAssertEqual(direct.keepaliveIntervalMs, 12000)
            guard case .key(_, let directPhrase) = direct.ssh?.auth else { return XCTFail("直连认证不符") }
            XCTAssertTrue(directPhrase == "b")
            target.keepaliveInterval = 7
            target.hops = "[\"\(jump.id.uuidString)\"]"
            let cfg = try store.config(for: target, settings: settings)
            XCTAssertEqual(cfg.keepaliveIntervalMs, 7000)
            guard case .key(let targetKey, let targetPhrase) = cfg.ssh?.auth,
                  case .key(let jumpKey, let jumpPhrase) = cfg.ssh?.hops?.first?.auth else { return XCTFail("跳板认证不符") }
            XCTAssertTrue(targetKey == "fixture" && targetKey == jumpKey)
            XCTAssertEqual(store.bookmarks.first { $0.id == target.id }?.keyPath, "~/fixture")
            XCTAssertTrue(targetPhrase == "b" && jumpPhrase == "a")
            target.keepaliveInterval = 0
            try store.save(target, password: "")
            let cleared = try store.config(for: target, settings: settings)
            XCTAssertEqual(cleared.keepaliveIntervalMs, 12000)
            guard case .key(_, nil) = cleared.ssh?.auth else { return XCTFail("清空口令未生效") }
        }
    }

    @MainActor func test私钥读取错误阻止目标和嵌套跳板建连() async throws {
        try await withStore { store, defaults, dir in
            let settings = SettingsStore(defaults: defaults)
            try Data([0xff, 0xfe, 0xff]).write(to: dir.appendingPathComponent("invalid"))
            var key = Bookmark(title: "私钥", host: "key", username: "u", authKind: "key")
            let jump = Bookmark(title: "跳板", host: "jump", username: "u", authKind: "agent",
                                hops: "[\"\(key.id.uuidString)\"]")
            try store.save(jump, password: nil)
            let target = Bookmark(title: "目标", host: "target", username: "u", authKind: "agent",
                                  hops: "[\"\(jump.id.uuidString)\"]")
            let cases: [(String?, BookmarkKeyError.Reason)] = [
                (nil, .empty), ("", .empty), ("  ", .empty), ("~", .directory), ("~/", .directory),
                (dir.path, .directory), ("~/missing", .missing), ("~/invalid", .unreadable)
            ]
            for (path, reason) in cases {
                key.keyPath = path
                try store.save(key, password: nil)
                XCTAssertThrowsError(try store.config(for: key, settings: settings)) { error in
                    XCTAssertEqual(error as? BookmarkKeyError, BookmarkKeyError(role: .target, reason: reason))
                }
                XCTAssertThrowsError(try store.config(for: target, settings: settings)) { error in
                    XCTAssertEqual(error as? BookmarkKeyError, BookmarkKeyError(role: .jump, reason: reason))
                }
            }
        }
    }

    @MainActor func test私钥无权限时停止建连() async throws {
        try await withStore { store, defaults, dir in
            let file = dir.appendingPathComponent("denied")
            try Data("fixture".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            try XCTSkipIf(FileManager.default.isReadableFile(atPath: file.path), "当前进程可绕过文件权限")
            let target = Bookmark(title: "目标", host: "target", username: "u", authKind: "key", keyPath: file.path)
            XCTAssertThrowsError(try store.config(for: target, settings: SettingsStore(defaults: defaults))) { error in
                XCTAssertEqual(error as? BookmarkKeyError, BookmarkKeyError(role: .target, reason: .permission))
            }
        }
    }

    @MainActor func test显式代理和密码忽略无效私钥路径() async throws {
        try await withStore { store, defaults, _ in
            let jump = Bookmark(title: "跳板", host: "jump", username: "u", authKind: "agent", keyPath: "~/missing")
            try store.save(jump, password: nil)
            let target = Bookmark(title: "目标", host: "target", username: "u", authKind: "password",
                                  keyPath: "~/missing", hops: "[\"\(jump.id.uuidString)\"]")
            try store.save(target, password: "fixture")
            let cfg = try store.config(for: target, settings: SettingsStore(defaults: defaults))
            guard case .password(let password) = cfg.ssh?.auth,
                  case .agent = cfg.ssh?.hops?.first?.auth else { return XCTFail("认证方式不符") }
            XCTAssertTrue(password == "fixture")
        }
    }

    @MainActor func test混合编号前向引用合并碰撞与空目录重启() async throws {
        try await withStore { store, defaults, dir in
            store.addFolder("空目录")
            let jump = Bookmark(title: "已有", host: "jump", username: "u", authKind: "agent",
                                lastConnectedAt: Date(timeIntervalSince1970: 1234))
            try store.save(jump, password: nil)
            try store.save(Bookmark(title: "更新", host: "updated", username: "u", authKind: "agent"), password: nil)
            let uuid = UUID().uuidString
            let hops = "[\"win-id\",\"\(uuid.lowercased())\",\"\(jump.id.uuidString)\"]"
            let items = [("target", "target"), ("old", "updated"), ("win-id", "jump"),
                         (uuid, "second"), (jump.id.uuidString, "third"), ("empty", "")]
            let rows = items.map { id, host in
                ["id": id, "host": host, "username": "u", "authKind": "agent",
                 "hops": host == "target" || host == "updated" ? hops : ""]
            }
            let data = try JSONSerialization.data(withJSONObject: ["bookmarks": rows, "folders": ["导入目录"]] as [String: Any])
            let result = try store.importMerge(decryptedJson: String(decoding: data, as: UTF8.self))
            XCTAssertEqual(result.added, 4)
            XCTAssertEqual(result.updated, 2)
            XCTAssertEqual(result.droppedHops, 0)
            let reopened = BookmarkStore(directory: dir.path, defaults: defaults, useLegacyKeychain: false)
            try await ready(reopened)
            XCTAssertEqual(Set(reopened.emptyFolders), Set(["导入目录", "空目录"]))
            XCTAssertTrue(reopened.bookmarks.contains { $0.host.isEmpty })
            XCTAssertEqual(reopened.bookmarks.first { $0.id == jump.id }?.lastConnectedAt, jump.lastConnectedAt)
            for name in ["target", "updated"] {
                let b = try XCTUnwrap(reopened.bookmarks.first { $0.host == name })
                let cfg = try reopened.config(for: b, settings: SettingsStore(defaults: defaults))
                XCTAssertEqual(cfg.ssh?.hops?.map(\.host), ["jump", "second", "third"])
            }
            let exported = reopened.exportPayload().json
            XCTAssertTrue(exported.contains("导入目录") && exported.contains("空目录"))
            XCTAssertFalse(exported.contains("win-id"))
            let roundTrip = try reopened.importMerge(decryptedJson: exported)
            XCTAssertEqual(roundTrip.droppedHops, 0)
            XCTAssertEqual(roundTrip.updated, 6)
        }
    }
}
