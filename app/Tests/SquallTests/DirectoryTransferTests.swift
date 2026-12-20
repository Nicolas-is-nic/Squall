import XCTest
import Foundation
@testable import Squall

/// F06 目录上传建根/建父目录与分支阻断、F07 目录下载选择跳过仅跳过真实冲突的隔离测试。
/// 仅使用临时目录、注入历史文件与 SFTP 会话替身，不建连、不访问真实远端或用户数据。
final class DirectoryTransferTests: XCTestCase {

    private final class FakeSession: SftpSessionBridging, @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private let events = AsyncStream<ScEvent>.makeStream()
        private var nextID: Int64 = 0
        private var dirs: Set<String> = ["/", "/remote"]
        private var files: Set<String> = []
        private var denied: Set<String> = []
        private var lists: [String: [[String: Any]]] = [:]
        private var created: [String] = []
        private var queried: [String] = []
        private var started: [String: [String]] = [:]

        var mkdirCalls: [String] { lock.withLock { created } }
        var statCalls: [String] { lock.withLock { queried } }
        var remoteDirs: Set<String> { lock.withLock { dirs } }
        func addRemoteDir(_ path: String) { _ = lock.withLock { dirs.insert(path) } }
        func addRemoteFile(_ path: String) { _ = lock.withLock { files.insert(path) } }
        func failMkdir(_ path: String) { _ = lock.withLock { denied.insert(path) } }
        func setList(path: String, entries: [[String: Any]]) { lock.withLock { lists[path] = entries } }
        func taskRemotePaths(kind: String) -> [String] { lock.withLock { started[kind] ?? [] } }
        func subscribeSftpEvents() async -> AsyncStream<ScEvent> { events.stream }
        func finishEvents() { events.continuation.finish() }
        func sftpCancelBridge(taskId: Int64) {}

        func sftpTaskNewBridge(_ task: [String: Any]) throws -> Int64 {
            lock.withLock {
                nextID += 1
                let kind = task["kind"] as? String ?? ""
                if kind == "list", let path = task["path"] as? String {
                    events.continuation.yield(ScEvent(ver: ScEvent.contractVer, type: "sftp_task_done", payload: [
                        "task_id": nextID, "ok": true, "data": ["entries": lists[path] ?? []],
                    ]))
                } else if let remote = task["remote"] as? String {
                    if kind == "upload" {
                        XCTAssertTrue(dirs.contains((remote as NSString).deletingLastPathComponent),
                                      "上传文件前必须建立目标父目录")
                    }
                    started[kind, default: []].append(remote)
                }
                return nextID
            }
        }

        func sftpCallBridge(_ op: [String: Any]) throws -> [String: Any] {
            let path = op["path"] as? String ?? ""
            return try lock.withLock {
                switch op["op"] as? String {
                case "stat":
                    queried.append(path)
                    if dirs.contains(path) { return ["is_dir": true] }
                    if files.contains(path) { return ["is_dir": false, "size": 1] }
                    throw ScErrorFfi(code: 4003, message: "路径不存在")
                case "mkdir":
                    created.append(path)
                    let parent = (path as NSString).deletingLastPathComponent
                    guard dirs.contains(parent), !dirs.contains(path), !files.contains(path), !denied.contains(path) else {
                        throw ScErrorFfi(code: 4003, message: "无法创建目录")
                    }
                    dirs.insert(path)
                    return [:]
                default:
                    throw ScErrorFfi(code: 4003, message: "未实现的操作")
                }
            }
        }
    }

    private func makeTempDir() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.path
    }

    @MainActor
    private func makeQueue(behavior: String? = nil) throws -> TransferQueue {
        let suite = "squall-directory-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if let behavior { defaults.set(behavior, forKey: "dragDropBehavior") }
        let root = URL(fileURLWithPath: try makeTempDir())
        return TransferQueue(historyURL: root.appendingPathComponent("history.json"), defaults: defaults)
    }

    @MainActor
    private func makeStore(session: FakeSession, queue: TransferQueue) -> SftpStore {
        addTeardownBlock { session.finishEvents() }
        return SftpStore(session: session, transfers: queue, wipeStaging: { _ in })
    }

    private func writeFile(_ path: String, _ text: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func entry(_ name: String, isDir: Bool = false, size: UInt64 = 0) -> [String: Any] {
        [
            "name": name,
            "is_dir": isDir,
            "is_symlink": false,
            "size": NSNumber(value: size),
            "permissions": NSNumber(value: isDir ? 0o755 : 0o644),
            "mtime": NSNumber(value: 0),
        ]
    }

    @MainActor
    private func newErrorToasts(since baseline: Int) -> [ToastMessage] {
        Array(ToastManager.shared.toasts.dropFirst(baseline))
    }

    @MainActor
    private func dismissNewToasts(since baseline: Int) {
        for toast in newErrorToasts(since: baseline) {
            ToastManager.shared.dismiss(toast.id)
        }
    }

    private func assertErrorToast(_ toasts: [ToastMessage], contains text: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let matched = toasts.contains { toast in
            if case .error = toast.kind { return toast.text.contains(text) }
            return false
        }
        XCTAssertTrue(matched, "应提示错误且包含「\(text)」，实际: \(toasts.map(\.text))", file: file, line: line)
    }

    // MARK: - F06 目录上传

    @MainActor
    func test空目录上传先创建远端根() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let local = try makeTempDir() + "/empty"
        try FileManager.default.createDirectory(atPath: local, withIntermediateDirectories: false)

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/empty")

        XCTAssertEqual(session.mkdirCalls, ["/remote/empty"], "空目录也必须创建目标根目录")
        XCTAssertTrue(session.remoteDirs.contains("/remote/empty"))
        XCTAssertTrue(queue.items.isEmpty, "空目录不产生文件任务")
    }

    @MainActor
    func test仅含文件的新目录在文件派发前创建根() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let local = try makeTempDir() + "/src"
        try writeFile(local + "/only.txt", "only")

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertEqual(session.mkdirCalls, ["/remote/src"])
        XCTAssertEqual(session.taskRemotePaths(kind: "upload"), ["/remote/src/only.txt"])
    }

    @MainActor
    func test多层目录上传按层创建并逐个入队() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let base = try makeTempDir()
        let local = base + "/src"
        try writeFile(local + "/root.txt", "root")
        try writeFile(local + "/a/a.txt", "a")
        try writeFile(local + "/a/b/b.txt", "b")
        try writeFile(local + "/c/c.txt", "c")

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertEqual(session.mkdirCalls,
                       ["/remote/src", "/remote/src/a", "/remote/src/c", "/remote/src/a/b"],
                       "应先建根，再按层建子目录")
        XCTAssertTrue(session.remoteDirs.isSuperset(of: [
            "/remote/src", "/remote/src/a", "/remote/src/c", "/remote/src/a/b",
        ]))
        let remotePaths = queue.items.map(\.remotePath).sorted()
        XCTAssertEqual(remotePaths, [
            "/remote/src/a/a.txt",
            "/remote/src/a/b/b.txt",
            "/remote/src/c/c.txt",
            "/remote/src/root.txt",
        ])
        XCTAssertEqual(session.taskRemotePaths(kind: "upload"), [try XCTUnwrap(queue.items.first?.remotePath)])
    }

    @MainActor
    func test同名远端文件阻挡根目录时阻断整支并提示() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let base = try makeTempDir()
        let local = base + "/src"
        try writeFile(local + "/a.txt", "a")
        try writeFile(local + "/sub/b.txt", "b")
        session.addRemoteFile("/remote/src")
        let toastBaseline = ToastManager.shared.toasts.count
        defer { dismissNewToasts(since: toastBaseline) }

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertTrue(session.mkdirCalls.isEmpty, "同名文件阻挡时不应继续建目录")
        XCTAssertTrue(queue.items.isEmpty, "根目录被阻挡后整支文件都不得上传")
        XCTAssertTrue(session.taskRemotePaths(kind: "upload").isEmpty)
        XCTAssertTrue(session.remoteDirs.contains("/remote/src") == false)
        let toasts = newErrorToasts(since: toastBaseline)
        assertErrorToast(toasts, contains: "/remote/src")
    }

    @MainActor
    func test远端根目录已存在时直接复用() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let base = try makeTempDir()
        let local = base + "/src"
        try writeFile(local + "/f.txt", "f")
        session.addRemoteDir("/remote/src")

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertTrue(session.mkdirCalls.isEmpty, "已有根目录不应再次 mkdir")
        XCTAssertEqual(queue.items.map(\.remotePath), ["/remote/src/f.txt"])
    }

    @MainActor
    func test子目录被同名文件阻挡时只阻断该分支() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let base = try makeTempDir()
        let local = base + "/src"
        try writeFile(local + "/root.txt", "root")
        try writeFile(local + "/a/a.txt", "a")
        try writeFile(local + "/a/deep/n.txt", "n")
        try writeFile(local + "/b/b.txt", "b")
        session.addRemoteDir("/remote/src")
        session.addRemoteFile("/remote/src/a")
        let toastBaseline = ToastManager.shared.toasts.count
        defer { dismissNewToasts(since: toastBaseline) }

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertEqual(session.mkdirCalls, ["/remote/src/b"], "只继续创建未受影响的兄弟分支")
        XCTAssertTrue(session.remoteDirs.contains("/remote/src/b"))
        XCTAssertFalse(session.remoteDirs.contains("/remote/src/a/deep"))
        let remotePaths = queue.items.map(\.remotePath).sorted()
        XCTAssertEqual(remotePaths, ["/remote/src/b/b.txt", "/remote/src/root.txt"])
        XCTAssertFalse(session.statCalls.contains("/remote/src/a/deep"),
                       "被阻断分支的后代不再尝试创建")
        let toasts = newErrorToasts(since: toastBaseline)
        assertErrorToast(toasts, contains: "/remote/src/a")
    }

    @MainActor
    func test子目录创建失败时阻断该分支并提示() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let base = try makeTempDir()
        let local = base + "/src"
        try writeFile(local + "/free/f.txt", "f")
        try writeFile(local + "/locked/l.txt", "l")
        try writeFile(local + "/locked/deep/d.txt", "d")
        session.addRemoteDir("/remote/src")
        session.failMkdir("/remote/src/locked")
        let toastBaseline = ToastManager.shared.toasts.count
        defer { dismissNewToasts(since: toastBaseline) }

        await store.uploadDirByPath(localPath: local, remotePath: "/remote/src")

        XCTAssertEqual(session.mkdirCalls, ["/remote/src/free", "/remote/src/locked"])
        XCTAssertEqual(queue.items.map(\.remotePath), ["/remote/src/free/f.txt"])
        XCTAssertFalse(session.remoteDirs.contains("/remote/src/locked/deep"))
        let toasts = newErrorToasts(since: toastBaseline)
        assertErrorToast(toasts, contains: "/remote/src/locked")
    }

    // MARK: - F07 目录下载

    @MainActor
    func test目录下载选择跳过时仅跳过已有文件并补齐缺失() async throws {
        let session = FakeSession()
        let queue = try makeQueue(behavior: "skip")
        let store = makeStore(session: session, queue: queue)
        let localBase = try makeTempDir()
        let targetDir = localBase + "/dir"
        try FileManager.default.createDirectory(atPath: targetDir, withIntermediateDirectories: true)
        try writeFile(targetDir + "/keep.txt", "旧内容")
        // 仅有残片、没有最终文件：仍应补齐下载，旧残片保持原样由核心核对
        try writeFile(targetDir + "/missing.txt.part", "旧残片")
        session.setList(path: "/remote/dir", entries: [
            entry("keep.txt", size: 3),
            entry("missing.txt", size: 5),
            entry("sub", isDir: true),
        ])
        session.setList(path: "/remote/dir/sub", entries: [
            entry("nested.txt", size: 2),
        ])

        await store.downloadByPath(remotePath: "/remote/dir", isDir: true, name: "dir",
                                   to: localBase, refreshLocal: {})

        let remotePaths = queue.items.map(\.remotePath).sorted()
        XCTAssertEqual(remotePaths, [
            "/remote/dir/missing.txt",
            "/remote/dir/sub/nested.txt",
        ], "选择跳过只能跳过已存在的 keep.txt，缺失文件必须入队")
        XCTAssertEqual(session.taskRemotePaths(kind: "download"), ["/remote/dir/sub/nested.txt"])
        let firstID = try XCTUnwrap(queue.items.first?.taskId)
        queue.finish(taskId: firstID, sessionId: session.id, ok: true, code: 0, message: "")
        for _ in 0..<200 where queue.items.last?.taskId == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(session.taskRemotePaths(kind: "download").sorted(), remotePaths)
        XCTAssertEqual(queue.items.first { $0.remotePath == "/remote/dir/missing.txt" }?.localPath,
                       targetDir + "/missing.txt")
        XCTAssertEqual(try String(contentsOfFile: targetDir + "/keep.txt", encoding: .utf8), "旧内容",
                       "已存在的冲突文件不得被改写")
        XCTAssertTrue(LocalFileStore.isDir(targetDir + "/sub"), "远端子目录应在本地对应创建")
        XCTAssertEqual(try String(contentsOfFile: targetDir + "/missing.txt.part", encoding: .utf8), "旧残片",
                       "缺失文件的旧残片应保留，不能跳过也不能被删除")
        XCTAssertFalse(LocalFileStore.exists(targetDir + "/keep.txt.part"))
    }

    @MainActor
    func test目录下载选择跳过时空目录全部入队() async throws {
        let session = FakeSession()
        let queue = try makeQueue(behavior: "skip")
        let store = makeStore(session: session, queue: queue)
        let localBase = try makeTempDir()
        session.setList(path: "/remote/dir", entries: [
            entry("a.txt", size: 1),
            entry("b.txt", size: 2),
            entry("sub", isDir: true),
        ])
        session.setList(path: "/remote/dir/sub", entries: [
            entry("c.txt", size: 3),
        ])

        await store.downloadByPath(remotePath: "/remote/dir", isDir: true, name: "dir",
                                   to: localBase, refreshLocal: {})

        let remotePaths = queue.items.map(\.remotePath).sorted()
        XCTAssertEqual(remotePaths, [
            "/remote/dir/a.txt",
            "/remote/dir/b.txt",
            "/remote/dir/sub/c.txt",
        ], "目标为空时没有冲突，选择跳过也必须下载全部文件")
        XCTAssertEqual(LocalFileStore.isDir(localBase + "/dir"), true)
        XCTAssertEqual(LocalFileStore.isDir(localBase + "/dir/sub"), true)
    }

    @MainActor
    func test目录下载默认策略保留同尺寸跳过且缺失照常入队() async throws {
        let session = FakeSession()
        let queue = try makeQueue()
        let store = makeStore(session: session, queue: queue)
        let localBase = try makeTempDir()
        let targetDir = localBase + "/dir"
        try writeFile(targetDir + "/keep.txt", "abc")
        session.setList(path: "/remote/dir", entries: [
            entry("keep.txt", size: 3),
            entry("new.txt", size: 4),
        ])

        await store.downloadByPath(remotePath: "/remote/dir", isDir: true, name: "dir",
                                   to: localBase, refreshLocal: {})

        XCTAssertEqual(queue.items.map(\.remotePath), ["/remote/dir/new.txt"])
        XCTAssertEqual(try String(contentsOfFile: targetDir + "/keep.txt", encoding: .utf8), "abc")
    }
}
