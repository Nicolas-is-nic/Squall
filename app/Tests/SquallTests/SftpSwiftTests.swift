import XCTest
import Foundation

@testable import Squall

/// M2 SFTP Swift 侧测试：路径工具、排序、格式化、本地文件操作、传输逻辑、契约错误映射
final class SftpSwiftTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "dragDropBehavior")
        UserDefaults.standard.removeObject(forKey: "sftpShowHidden")
        super.tearDown()
    }

    /// 历史文件指向临时目录，用例结束后清理：
    /// TransferQueue 默认写真实数据目录，单测不注入会清空真实传输历史
    private func makeTempHistoryURL() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("transfer-history.json")
    }

    // MARK: - 路径工具

    func test远端路径拼接() {
        XCTAssertEqual(SftpPath.join("/home/user", "a.txt"), "/home/user/a.txt")
        XCTAssertEqual(SftpPath.join("/", "tmp"), "/tmp")
        XCTAssertEqual(SftpPath.join("/a/", "b"), "/a/b")
    }

    func test远端父目录() {
        XCTAssertEqual(SftpPath.parent(of: "/a/b/c"), "/a/b")
        XCTAssertEqual(SftpPath.parent(of: "/a"), "/")
        XCTAssertEqual(SftpPath.parent(of: "/"), "/")
    }

    func test条目完整路径() {
        let entry = FileEntry(name: "x", isDir: false, isSymlink: false, size: 1, permissions: 0o644, mtime: 0)
        XCTAssertEqual(entry.fullPath(under: "/d"), "/d/x")
        XCTAssertEqual(entry.fullPath(under: "/d/"), "/d/x")
    }

    // MARK: - 排序与格式化

    func test目录优先排序() {
        let entries = [
            FileEntry(name: "z.txt", isDir: false, isSymlink: false, size: 0, permissions: 0, mtime: 0),
            FileEntry(name: "adir", isDir: true, isSymlink: false, size: 0, permissions: 0, mtime: 0),
            FileEntry(name: "bdir", isDir: true, isSymlink: false, size: 0, permissions: 0, mtime: 0),
        ]
        let sorted = FileEntrySort.sort(entries)
        XCTAssertEqual(sorted.map(\.name), ["adir", "bdir", "z.txt"])
    }

    func test隐藏文件判定() {
        let hidden = FileEntry(name: ".bashrc", isDir: false, isSymlink: false, size: 0, permissions: 0, mtime: 0)
        XCTAssertTrue(hidden.isHidden)
    }

    func test尺寸与权限格式化() {
        XCTAssertEqual(FileFormat.size(0), "-")
        XCTAssertEqual(FileFormat.size(512), "512 B")
        XCTAssertEqual(FileFormat.size(2048), "2.0 KB")
        XCTAssertEqual(FileFormat.permissionString(0o644), "rw-r--r--")
        XCTAssertEqual(FileFormat.permissionString(0o755), "rwxr-xr-x")
        XCTAssertEqual(FileFormat.permission(0o755), "755")
    }

    // MARK: - 本地文件操作（临时目录）

    func test本地列目录与增删改() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-sftp-swift-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: false)
        try "hello".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)

        let entries = try LocalFileStore.list(path: root)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].isDir) // 目录优先

        try LocalFileStore.rename(old: root + "/a.txt", new: root + "/b.txt")
        XCTAssertTrue(LocalFileStore.exists(root + "/b.txt"))

        try LocalFileStore.setPermissions(0o600, path: root + "/b.txt")
        let perm = try LocalFileStore.list(path: root).first { $0.name == "b.txt" }?.permissions
        XCTAssertEqual(perm, 0o600)

        try LocalFileStore.remove(path: root + "/b.txt", isDir: false)
        XCTAssertFalse(LocalFileStore.exists(root + "/b.txt"))
        XCTAssertEqual(LocalFileStore.parent(of: root + "/sub"), root)
    }

    func test本地目录树枚举() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-walk-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root + "/d1/d2", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "x".write(toFile: root + "/d1/f1", atomically: true, encoding: .utf8)
        try "y".write(toFile: root + "/d1/d2/f2", atomically: true, encoding: .utf8)

        let tree = try LocalFileStore.walkTree(root: root)
        XCTAssertTrue(tree.dirs.contains("d1"))
        XCTAssertTrue(tree.dirs.contains("d1/d2"))
        XCTAssertEqual(tree.files.count, 2)
    }

    // MARK: - 传输逻辑（MainActor 状态机）

    @MainActor
    func test冲突设置跳过决策() async {
        UserDefaults.standard.set("skip", forKey: "dragDropBehavior")
        let queue = TransferQueue(historyURL: makeTempHistoryURL())
        let decision = await queue.resolveConflict(name: "a", kind: .upload, size: 10, destSize: 5)
        XCTAssertTrue(decision == .skip, "设置为 skip 时应直接跳过")
    }

    @MainActor
    func test冲突设置覆盖决策() async {
        UserDefaults.standard.set("overwrite", forKey: "dragDropBehavior")
        let queue = TransferQueue(historyURL: makeTempHistoryURL())
        let decision = await queue.resolveConflict(name: "a", kind: .download, size: 10, destSize: 5)
        XCTAssertTrue(decision == .overwrite, "设置为 overwrite 时应直接覆盖")
    }

    @MainActor
    func test进度与历史持久化() async {
        let historyURL = makeTempHistoryURL()
        let queue = TransferQueue(historyURL: historyURL)
        queue.recordSkipped(kind: .download, localPath: "/tmp/a", remotePath: "/remote/a")
        XCTAssertEqual(queue.history.count, 1)
        XCTAssertEqual(queue.history.first?.localPath, "/tmp/a")
        XCTAssertEqual(queue.history.first?.kind, "↓", "下载方向应记为 ↓（曾一律记成上传）")
        // 落盘必须落在注入的临时文件上，而不是真实数据目录
        let persisted = (try? Data(contentsOf: historyURL)).flatMap { try? JSONDecoder().decode([TransferHistoryEntry].self, from: $0) } ?? []
        XCTAssertEqual(persisted.first?.localPath, "/tmp/a", "历史应写入注入的临时文件")
        queue.clearHistory()
        XCTAssertEqual(queue.history.count, 0)
    }

    // MARK: - 事件解析（契约 ver 2）

    func testSftpTaskDoneData解析() {
        let json = """
        {"ver":2,"type":"sftp_task_done","payload":{"task_id":3,"ok":true,
        "data":{"path":"/tmp","entries":[{"name":"a","is_dir":false,"is_symlink":false,
        "size":12,"permissions":420,"mtime":1700000000}]}}}
        """
        guard let event = ScEvent.parse(json) else {
            return XCTFail("ver 2 事件应可解析")
        }
        XCTAssertEqual(event.type, "sftp_task_done")
        let data = event.payload["data"] as? [String: Any]
        let entries = data?["entries"] as? [[String: Any]]
        XCTAssertEqual(entries?.first?["name"] as? String, "a")
    }


    func test跳板编码进会话配置() throws {
        let hop = SessionConfigSwift.SshHopSwift(host: "h", port: 22, username: "u", auth: .agent, knownHostsPath: nil)
        var cfg = SessionConfigSwift.sshAgent(host: "t", port: 22, username: "me")
        cfg.ssh?.hops = [hop]
        let data = try JSONEncoder().encode(cfg)
        let text = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("\"hops\":"), "hops 应编码进 cfg_json：\(text)")
        XCTAssertTrue(text.contains("\"host\":\"h\""))
    }

    // MARK: - 拖拽载荷（跨面板互传）

    func test拖拽载荷编解码往返() {
        let payload = DragPayload(side: .local, name: "a b中文.txt", isDir: true, panePath: "/Users/x/dir")
        let decoded = DragPayload.decode(payload.encoded)
        XCTAssertEqual(decoded?.side, .local)
        XCTAssertEqual(decoded?.name, "a b中文.txt")
        XCTAssertEqual(decoded?.isDir, true)
        XCTAssertEqual(decoded?.panePath, "/Users/x/dir")

        XCTAssertNil(DragPayload.decode("garbage"), "非法载荷应返回 nil")
        let remote = DragPayload(side: .remote, name: "x", isDir: false, panePath: "/remote")
        XCTAssertEqual(DragPayload.decode(remote.encoded)?.side, .remote)
    }

    // MARK: - FFI 契约：本地会话上 SFTP 不可用（4001）

    func test本地会话SftpCall返回4001() async throws {
        let session = try TerminalSession(config: SessionConfigSwift.local(shell: "/bin/zsh"))
        await session.start()
        defer { Task { await session.close() } }
        do {
            _ = try await Task.detached {
                try session.sftpCallBridge(["op": "realpath", "path": "/"])
            }.value
            XCTFail("本地会话上 SFTP 应返回 4001")
        } catch let err as ScErrorFfi {
            XCTAssertEqual(err.code, 4001, "错误码应为 4001（非 SSH 会话），实际: \(err.code)")
        }
    }
}
