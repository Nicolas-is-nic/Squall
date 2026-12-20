import XCTest
@testable import Squall

/// F01（不区分大小写的暂存卷上不同远端路径草稿隔离）与
/// F10（回传稳定快照、成功后保留工作文件与版本确认）回归。
/// 全部在独立临时目录运行：不连远端、不读写真实暂存目录、偏好、历史或回收站。
final class ExternalEditRepairTests: XCTestCase {
    private var root: URL!
    private var sessionA: UUID!
    private var sessionB: UUID!

    override func setUp() async throws {
        try await super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-edit-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base
        sessionA = UUID()
        sessionB = UUID()
        await MainActor.run { ExternalEditStore.stagingRootOverride = base }
    }

    override func tearDown() async throws {
        await MainActor.run { ExternalEditStore.stagingRootOverride = nil }
        if let root { try FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    @MainActor
    private func makeStore() -> ExternalEditStore {
        let store = ExternalEditStore()
        // 放弃走替身：不调用 NSWorkspace.recycle，避免把临时文件移入真实回收站
        store.disposeStaged = { urls in
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        return store
    }

    @MainActor
    @discardableResult
    private func register(_ store: ExternalEditStore, session: UUID, remotePath: String,
                          content: String, baselineSize: UInt64? = nil,
                          baselineMtime: Int64 = 1_700_000_000) throws -> ExternalEditStore.Item {
        let staged = ExternalEditStore.stagedURL(sessionId: session, remotePath: remotePath)
        try Data(content.utf8).write(to: staged, options: .atomic)
        store.register(remotePath: remotePath, staged: staged,
                       size: baselineSize ?? UInt64(content.utf8.count), mtime: baselineMtime)
        return try XCTUnwrap(store.items.first(where: { $0.remotePath == remotePath }))
    }

    @MainActor
    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    @MainActor
    private func read(_ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// 结束替身事件流并等 SftpStore 走到会话清理收尾（不触碰真实暂存目录）
    @MainActor
    private func finishSession(_ session: ExternalEditFakeSession, store: SftpStore,
                               wiped: @escaping () -> Bool) async throws {
        session.finishStream()
        try await waitUntil("等待会话清理收尾超时") {
            store.editor.items.isEmpty && wiped()
        }
    }

    @MainActor
    private func waitUntil(_ label: String = "等待状态超时",
                           _ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail(label)
        throw NSError(domain: "ExternalEditRepairTests", code: 1)
    }

    // MARK: - F01 大小写卷草稿隔离

    @MainActor
    func test大小写不同的远端路径分配独立暂存位置() async throws {
        let lower = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/work/a.txt")
        let upper = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/work/A.txt")
        XCTAssertNotEqual(lower.path, upper.path)
        // 扩展名与原名保留，供外部编辑器关联
        XCTAssertEqual(lower.lastPathComponent, "a.txt")
        XCTAssertEqual(upper.lastPathComponent, "A.txt")
        XCTAssertEqual(lower.pathExtension, "txt")
        XCTAssertEqual(upper.pathExtension, "txt")
        // 仅目录大小写不同也要分开
        let dirLower = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/work/sub/a.txt")
        let dirUpper = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/work/Sub/a.txt")
        XCTAssertNotEqual(dirLower.path, dirUpper.path)
        // 不区分大小写的卷上两份草稿可同时存在且互不覆盖
        try write("lower", to: lower.path)
        try write("UPPER", to: upper.path)
        XCTAssertEqual(try read(lower.path), Data("lower".utf8))
        XCTAssertEqual(try read(upper.path), Data("UPPER".utf8))
        let sessionDir = lower.deletingLastPathComponent().deletingLastPathComponent()
        let slots = try FileManager.default.contentsOfDirectory(atPath: sessionDir.path)
        XCTAssertEqual(Set(slots).count, 4, "四个远端路径应各占一个独立槽目录")
        // 不同会话不共用目录
        let otherSession = ExternalEditStore.stagedURL(sessionId: sessionB, remotePath: "/work/a.txt")
        XCTAssertNotEqual(otherSession.path, lower.path)
    }

    @MainActor
    func test同一远端路径重复打开复用同一暂存位置() async {
        let first = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/d/note.md")
        let second = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/d/note.md")
        XCTAssertEqual(first.path, second.path)
        // 同名不同目录也不共用位置
        let otherDir = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/e/note.md")
        XCTAssertNotEqual(otherDir.path, first.path)
    }

    @MainActor
    func test转义特殊字符并保留扩展名与长度限制() async {
        let colon = ExternalEditStore.safeFileName("/d/a:b%c.txt")
        XCTAssertTrue(colon.hasSuffix(".txt"))
        XCTAssertFalse(colon.contains(":"))
        XCTAssertFalse(colon.contains("%c"))
        let longPath = "/d/" + String(repeating: "x", count: 300) + ".md"
        let truncated = ExternalEditStore.safeFileName(longPath)
        XCTAssertTrue(truncated.hasSuffix(".md"), "长文件名截断后仍保留扩展名")
        XCTAssertLessThanOrEqual(truncated.utf8.count, 200)
        XCTAssertEqual(ExternalEditStore.safeFileName("/"), "file")
    }

    @MainActor
    func test大小写不同的草稿登记放弃与回传互不影响() async throws {
        let store = makeStore()
        let lower = try register(store, session: sessionA, remotePath: "/work/a.txt", content: "lower-1")
        let upper = try register(store, session: sessionA, remotePath: "/work/A.txt", content: "UPPER-1")
        XCTAssertEqual(store.items.count, 2)
        XCTAssertNotEqual(lower.id, upper.id)
        XCTAssertEqual(lower.displayName, "a.txt")
        XCTAssertEqual(upper.displayName, "A.txt")
        try write("lower-2", to: lower.id)
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: lower.id)?.dirty, true)
        XCTAssertEqual(store.item(forID: upper.id)?.dirty, false)
        // 放弃 a.txt：只删自己的草稿与登记，A.txt 原样保留
        store.discard(lower)
        XCTAssertEqual(store.items.map(\.remotePath), ["/work/A.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: lower.id))
        XCTAssertEqual(try read(upper.id), Data("UPPER-1".utf8))
        // A.txt 的快照取到自己的内容
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: upper.id))
        XCTAssertEqual(try read(snapshot.url.path), Data("UPPER-1".utf8))
        XCTAssertNotEqual(snapshot.url.path, upper.id)
    }

    @MainActor
    func test会话清理只删除该会话的暂存目录() async throws {
        let store = makeStore()
        let a = try register(store, session: sessionB, remotePath: "/x/a.txt", content: "A")
        let b = try register(store, session: sessionA, remotePath: "/x/b.txt", content: "B")
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: a.id))
        ExternalEditStore.wipeSession(sessionB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.url.path), "会话目录里的快照随会话清理")
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.id), "其他会话的草稿不受影响")
    }

    // MARK: - F10 稳定快照与版本确认

    @MainActor
    func test回传成功后保留工作文件与登记并更新远端基线() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt",
                                content: "v0-old", baselineMtime: 100)
        try write("v2-2222", to: item.id)
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true)

        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        XCTAssertNotEqual(snapshot.url.path, item.id, "上传必须使用独立快照，而不是工作文件本身")
        XCTAssertEqual(try read(snapshot.url.path), Data("v2-2222".utf8))
        XCTAssertEqual(snapshot.size, 7)
        XCTAssertEqual(snapshot.digest, ExternalEditStore.contentDigest(data: Data("v2-2222".utf8)))

        store.completeUpload(itemID: item.id, snapshot: snapshot, remotePath: "/w/note.txt",
                             remoteStat: (size: 7, mtime: 200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.url.path), "上传完成后快照清理")
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.id), "工作文件不得被成功收尾删除")
        XCTAssertEqual(try read(item.id), Data("v2-2222".utf8))
        let after = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertFalse(after.dirty)
        XCTAssertEqual(after.baselineSize, 7, "远端基线应更新为已上传版本")
        XCTAssertEqual(after.baselineMtime, 200)
        // 未再修改：继续监测不会误报脏
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: item.id)?.dirty, false)
        // 之后真正再改一次仍能检出（监测保留到会话结束）
        try write("v3-3333", to: item.id)
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true)
    }

    @MainActor
    func test回传期间再次保存时同长度第二版保留待回传且可再上传() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt",
                                content: "v1-aaa", baselineMtime: 100)
        try write("v1-bbb", to: item.id)
        store.refreshDirty()
        let first = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        XCTAssertEqual(try read(first.url.path), Data("v1-bbb".utf8))

        // 延迟成功回执期间，编辑器把同长度不同内容的第二版替换到同一路径
        try write("v2-ccc", to: item.id)
        store.completeUpload(itemID: item.id, snapshot: first, remotePath: "/w/note.txt",
                             remoteStat: (size: 6, mtime: 300))
        let after = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertTrue(after.dirty, "回传期间又保存过：必须保持待回传")
        XCTAssertEqual(after.baselineSize, 6)
        XCTAssertEqual(after.baselineMtime, 300, "远端基线更新为已上传的第一版")
        XCTAssertEqual(try read(item.id), Data("v2-ccc".utf8), "第二版草稿不得丢失")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path), "本次快照已清理")
        XCTAssertNotEqual(after.stagedDigest, first.digest)

        // 第二版仍可回传：基线已同步，下一次上传取到第二版内容
        let second = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        XCTAssertEqual(try read(second.url.path), Data("v2-ccc".utf8))
        store.completeUpload(itemID: item.id, snapshot: second, remotePath: "/w/note.txt",
                             remoteStat: (size: 6, mtime: 400))
        let done = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertFalse(done.dirty)
        XCTAssertEqual(done.baselineMtime, 400)
        XCTAssertEqual(try read(item.id), Data("v2-ccc".utf8))
    }

    @MainActor
    func test同长度同修改时间的内容变化仍可检出() async throws {
        let store = makeStore()
        let staged = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: "/w/same.txt")
        try Data("AAAA".utf8).write(to: staged, options: .atomic)
        let fixed = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: staged.path)
        store.register(remotePath: "/w/same.txt", staged: staged, size: 4, mtime: 100)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.stagedDigest, ExternalEditStore.contentDigest(data: Data("AAAA".utf8)))

        try Data("BBBB".utf8).write(to: staged, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: staged.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: staged.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.uint64Value, 4)
        XCTAssertEqual((attrs[.modificationDate] as? Date), fixed)
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true, "尺寸与 mtime 都没变，靠内容摘要检出")
    }

    @MainActor
    func test拿不到远端新基线时保持待回传() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt",
                                content: "v1", baselineMtime: 100)
        try write("v2", to: item.id)
        store.refreshDirty()
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        store.completeUpload(itemID: item.id, snapshot: snapshot, remotePath: "/w/note.txt",
                             remoteStat: nil)
        let after = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertTrue(after.dirty, "远端当前状态无法确认：保持待回传，下一次走冲突检查")
        XCTAssertEqual(after.baselineMtime, 100, "确认不了新基线时保留旧基线")
        XCTAssertEqual(try read(item.id), Data("v2".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.url.path))
    }

    @MainActor
    func test远端基线大小与快照不符时保持待回传() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt",
                                content: "v1", baselineMtime: 100)
        try write("v2", to: item.id)
        store.refreshDirty()
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        // 回传后 stat 到的远端尺寸不是刚上传的快照：说明期间又有别人改过，不能当己方版本
        store.completeUpload(itemID: item.id, snapshot: snapshot, remotePath: "/w/note.txt",
                             remoteStat: (size: 9, mtime: 500))
        let after = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertTrue(after.dirty)
        XCTAssertEqual(after.baselineSize, 2, "基线保持下载时的旧值，下次回传会走冲突检查")
        XCTAssertEqual(after.baselineMtime, 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.url.path))
    }

    @MainActor
    func test另存为副本不改变原位远端基线() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt",
                                content: "base", baselineMtime: 100)
        try write("copy", to: item.id)
        store.refreshDirty()
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        store.completeUpload(itemID: item.id, snapshot: snapshot, remotePath: "/w/note-edited.txt",
                             remoteStat: (size: 4, mtime: 900))
        let after = try XCTUnwrap(store.item(forID: item.id))
        XCTAssertFalse(after.dirty, "工作文件与已上传副本一致，清掉脏标记")
        XCTAssertEqual(after.baselineMtime, 100, "原位远端没动，基线保持")
        XCTAssertEqual(after.baselineSize, 4)
        XCTAssertEqual(try read(item.id), Data("copy".utf8))
    }

    @MainActor
    func test上传失败只清快照并保留草稿待回传() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt", content: "draft-1")
        try write("draft-2", to: item.id)
        store.refreshDirty()
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true)
        let snapshot = try XCTUnwrap(store.makeUploadSnapshot(forID: item.id))
        store.cleanupSnapshot(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.id))
        XCTAssertEqual(try read(item.id), Data("draft-2".utf8))
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true)
        XCTAssertNotNil(store.item(forID: item.id))
    }

    @MainActor
    func test工作文件暂时不可读时保持登记与待回传() async throws {
        let store = makeStore()
        let item = try register(store, session: sessionA, remotePath: "/w/note.txt", content: "v1")
        store.refreshDirty()
        let hidden = root.appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(atPath: item.id, toPath: hidden.path)
        store.refreshDirty()
        XCTAssertNotNil(store.item(forID: item.id), "读不到工作文件不能静默摘掉登记")
        XCTAssertEqual(store.item(forID: item.id)?.dirty, true)
        XCTAssertNil(store.makeUploadSnapshot(forID: item.id), "工作文件不可读时不生成残留快照")
        try FileManager.default.moveItem(atPath: hidden.path, toPath: item.id)
        XCTAssertNotNil(store.makeUploadSnapshot(forID: item.id))
    }

    // MARK: - SftpStore 回传编排（替身会话，延迟成功回执）

    @MainActor
    func test延迟成功回执期间再次保存第二版仍可回传() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-1.json"))
        var wiped = false
        let store = SftpStore(session: session, transfers: queue,
                              wipeStaging: { _ in wiped = true })
        store.editor.disposeStaged = { urls in
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        await session.waitSubscribed()
        defer { session.finishStream() }

        let remotePath = "/w/note.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("v1-aaa".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 6, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)

        // 编辑器保存第一版；远端仍是打开时的基线，不触发冲突
        try Data("v1-bbb".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 6, mtime: 100)
        await store.uploadEdited(item)

        let firstTasks = session.tasks(kind: "upload")
        XCTAssertEqual(firstTasks.count, 1)
        let snapshotPath = try XCTUnwrap(firstTasks.first?["local"] as? String)
        XCTAssertNotEqual(snapshotPath, staged.path, "上传源必须是独立快照")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: snapshotPath)), Data("v1-bbb".utf8))
        XCTAssertEqual(try Data(contentsOf: staged), Data("v1-bbb".utf8))
        let firstId = try XCTUnwrap(session.taskIds(kind: "upload").first)

        // 延迟成功回执：期间编辑器把同长度不同内容的第二版替换到工作文件路径
        try Data("v2-ccc".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 6, mtime: 300)
        session.emit("sftp_task_done", ["task_id": firstId, "ok": true, "code": 0, "message": ""])
        try await waitUntil("等待第一版回传收尾超时") {
            store.editor.items.first?.baselineMtime == 300 && !store.editor.items.isEmpty
        }

        let after = try XCTUnwrap(store.editor.items.first)
        XCTAssertTrue(after.dirty, "回传期间又保存过：第二版必须保持待回传")
        XCTAssertEqual(after.baselineSize, 6)
        XCTAssertEqual(after.baselineMtime, 300)
        XCTAssertEqual(try Data(contentsOf: staged), Data("v2-ccc".utf8), "第二版草稿保留")
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotPath), "第一版快照清理")
        XCTAssertFalse(queue.items.contains { $0.state == .running || $0.state == .queued })

        // 第二版仍可回传：基线已更新，不再误报冲突，快照内容取第二版
        await store.uploadEdited(after)
        let allTasks = session.tasks(kind: "upload")
        XCTAssertEqual(allTasks.count, 2)
        let secondPath = try XCTUnwrap(allTasks.last?["local"] as? String)
        XCTAssertNotEqual(secondPath, snapshotPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: secondPath)), Data("v2-ccc".utf8))
        let secondId = try XCTUnwrap(session.taskIds(kind: "upload").last)
        session.setStat(path: remotePath, size: 6, mtime: 400)
        session.emit("sftp_task_done", ["task_id": secondId, "ok": true, "code": 0, "message": ""])
        try await waitUntil("等待第二版回传收尾超时") {
            store.editor.items.first?.dirty == false
        }
        let done = try XCTUnwrap(store.editor.items.first)
        XCTAssertEqual(done.baselineMtime, 400)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path), "成功后保留编辑器工作文件")
        XCTAssertEqual(try Data(contentsOf: staged), Data("v2-ccc".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondPath), "第二版快照也清理")

        // 编辑器原位清空文件，仍须以零偏移派发一次真实上传。
        try Data().write(to: staged)
        await store.uploadEdited(done)
        let emptyTask = try XCTUnwrap(session.tasks(kind: "upload").last)
        let emptyPath = try XCTUnwrap(emptyTask["local"] as? String)
        XCTAssertEqual(try read(emptyPath), Data())
        XCTAssertEqual((emptyTask["offset"] as? NSNumber)?.uint64Value, 0)
        let emptyId = try XCTUnwrap(session.taskIds(kind: "upload").last)
        session.setStat(path: remotePath, size: 0, mtime: 500)
        session.emit("sftp_task_done", ["task_id": emptyId, "ok": true, "code": 0])
        try await waitUntil("等待空文件回传收尾超时") { store.editor.items.first?.baselineMtime == 500 }
        XCTAssertEqual(store.editor.items.first?.dirty, false)
        XCTAssertEqual(try Data(contentsOf: staged), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyPath))
        try await finishSession(session, store: store, wiped: { wiped })
    }

    @MainActor
    func test回传在途与暂停期间禁止放弃取消后可放弃() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("paused.json"))
        var wiped = false
        let store = SftpStore(session: session, transfers: queue, wipeStaging: { _ in wiped = true })
        var disposed: [URL] = []
        store.editor.disposeStaged = { disposed.append(contentsOf: $0) }
        await session.waitSubscribed()
        defer { session.finishStream() }
        let remote = "/w/paused.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remote)
        try write("old", to: staged.path)
        store.editor.register(remotePath: remote, staged: staged, size: 3, mtime: 100)
        try write("new", to: staged.path)
        session.setStat(path: remote, size: 3, mtime: 100)
        let draft = try XCTUnwrap(store.editor.items.first)
        await store.uploadEdited(draft)
        let transfer = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(transfer.name, "paused.txt")
        store.discardEdited(draft)
        XCTAssertTrue(disposed.isEmpty)
        await queue.pause(transfer)
        let taskId = try XCTUnwrap(transfer.taskId)
        session.emit("sftp_task_done", ["task_id": taskId, "ok": false, "code": 4004])
        try await waitUntil("等待暂停回执") { queue.items.first?.taskId == nil }
        store.discardEdited(draft)
        XCTAssertTrue(disposed.isEmpty)
        XCTAssertEqual(store.editor.items.first?.dirty, true)
        XCTAssertEqual(try read(transfer.localPath), Data("new".utf8))
        await queue.cancel(transfer)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transfer.localPath))
        store.discardEdited(draft)
        XCTAssertEqual(disposed.map(\.path), [staged.path])
        XCTAssertTrue(store.editor.items.isEmpty)
        await queue.resume(transfer)
        XCTAssertEqual(session.tasks(kind: "upload").count, 1)
        try await finishSession(session, store: store, wiped: { wiped })
    }

    @MainActor
    func test远端被改仍走冲突三选并保留放弃语义() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-2.json"))
        var wiped = false
        let store = SftpStore(session: session, transfers: queue,
                              wipeStaging: { _ in wiped = true })
        var disposed: [String] = []
        store.editor.disposeStaged = { urls in
            disposed.append(contentsOf: urls.map(\.path))
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        await session.waitSubscribed()
        defer { session.finishStream() }

        let remotePath = "/w/note.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("draft".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 5, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)

        // 远端被别人改过：mtime 与基线不一致
        session.setStat(path: remotePath, size: 9, mtime: 500)
        let task = Task { await store.uploadEdited(item) }
        try await waitUntil("等待冲突弹窗") { store.editConflict != nil }
        XCTAssertTrue(session.tasks(kind: "upload").isEmpty, "冲突未决不得发起上传")
        store.resolveEditConflict(.discard)
        await task.value
        XCTAssertTrue(store.editor.items.isEmpty)
        XCTAssertTrue(session.tasks(kind: "upload").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(disposed, [staged.path], "放弃的草稿走回收站处理，不静默删除")
        try await finishSession(session, store: store, wiped: { wiped })
    }

    @MainActor
    func test冲突选择另存副本上传独立快照且不改原位基线() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-3.json"))
        var wiped = false
        let store = SftpStore(session: session, transfers: queue,
                              wipeStaging: { _ in wiped = true })
        store.editor.disposeStaged = { urls in
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        await session.waitSubscribed()
        defer { session.finishStream() }

        let remotePath = "/w/note.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("base".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 4, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)
        try Data("copy".utf8).write(to: staged, options: .atomic)

        session.setStat(path: remotePath, size: 8, mtime: 500)  // 远端已变
        let task = Task { await store.uploadEdited(item) }
        try await waitUntil("等待冲突弹窗") { store.editConflict != nil }
        store.resolveEditConflict(.saveAsCopy)
        await task.value

        let tasks = session.tasks(kind: "upload")
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?["remote"] as? String, "/w/note-edited.txt")
        let snapshotPath = try XCTUnwrap(tasks.first?["local"] as? String)
        XCTAssertNotEqual(snapshotPath, staged.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: snapshotPath)), Data("copy".utf8))

        let taskId = try XCTUnwrap(session.taskIds(kind: "upload").first)
        session.emit("sftp_task_done", ["task_id": taskId, "ok": true, "code": 0, "message": ""])
        try await waitUntil("等待另存副本回传收尾超时") {
            store.editor.items.first?.dirty == false
        }
        let after = try XCTUnwrap(store.editor.items.first)
        XCTAssertEqual(after.remotePath, remotePath)
        XCTAssertEqual(after.baselineSize, 4, "另存副本不改原路径的远端基线")
        XCTAssertEqual(after.baselineMtime, 100)
        XCTAssertEqual(try Data(contentsOf: staged), Data("copy".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotPath))
        try await finishSession(session, store: store, wiped: { wiped })
    }

    // MARK: 回传历史与失败重试

    @MainActor
    private func newToasts(since ids: Set<UUID>) -> [ToastMessage] {
        ToastManager.shared.toasts.filter { !ids.contains($0.id) }
    }

    @MainActor
    private func dismissToasts(since ids: Set<UUID>) {
        for toast in ToastManager.shared.toasts where !ids.contains(toast.id) {
            ToastManager.shared.dismiss(toast.id)
        }
    }

    @MainActor
    private func makeExternalEditStore(_ queue: TransferQueue, session: ExternalEditFakeSession) -> SftpStore {
        let store = SftpStore(session: session, transfers: queue, wipeStaging: { _ in })
        store.editor.disposeStaged = { urls in
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        return store
    }

    // MARK: 第 5 项：F10 传输历史显示名

    @MainActor
    func test外置编辑回传成功历史沿用原名且重载兼容() async throws {
        let session = ExternalEditFakeSession()
        let historyURL = root.appendingPathComponent("history-name-success.json")
        let queue = TransferQueue(historyURL: historyURL)
        let store = makeExternalEditStore(queue, session: session)
        defer { session.finishStream() }
        await session.waitSubscribed()

        let remotePath = "/w/note.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("v1".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 2, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)
        try Data("v2-draft".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 2, mtime: 100)

        let before = Set(ToastManager.shared.toasts.map(\.id))
        defer { dismissToasts(since: before) }

        await store.uploadEdited(item)
        let active = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(active.name, "note.txt", "活动行沿用原显示名")
        let snapshotPath = try XCTUnwrap(session.tasks(kind: "upload").first?["local"] as? String)
        let snapshotName = (snapshotPath as NSString).lastPathComponent
        XCTAssertNotEqual(snapshotName, "note.txt", "上传源为临时快照")

        let taskId = try XCTUnwrap(session.taskIds(kind: "upload").first)
        session.setStat(path: remotePath, size: 8, mtime: 200)
        session.emit("sftp_task_done", ["task_id": taskId, "ok": true, "code": 0, "message": ""])
        try await waitUntil("等待历史写入超时") { queue.history.count == 1 }

        let entry = try XCTUnwrap(queue.history.first)
        XCTAssertEqual(entry.kind, "↑")
        XCTAssertEqual(entry.ok, true)
        XCTAssertEqual(entry.localPath, snapshotPath, "历史仍持久化快照路径，不改持久化结构")
        XCTAssertEqual(entry.displayName, "note.txt", "成功历史必须显示原名而不是临时快照名")
        // 重载（含旧版本只写快照路径的记录）仍推导为原名
        let reloaded = TransferQueue(historyURL: historyURL)
        XCTAssertEqual(reloaded.history.count, 1)
        XCTAssertEqual(try XCTUnwrap(reloaded.history.first).displayName, "note.txt",
                       "重载后历史仍显示原名")

        // 持久化结构不变：JSON 字段集合与旧记录一致
        let raw = try Data(contentsOf: historyURL)
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        XCTAssertEqual(array.count, 1)
        for dict in array {
            XCTAssertEqual(Set(dict.keys),
                           ["id", "kind", "localPath", "remotePath", "size", "finishedAt", "ok", "message"],
                           "历史 JSON 字段集合不得变化")
        }
        try await finishSession(session, store: store, wiped: { true })
    }

    @MainActor
    func test外置编辑回传失败历史沿用原名() async throws {
        let session = ExternalEditFakeSession()
        let historyURL = root.appendingPathComponent("history-name-failure.json")
        let queue = TransferQueue(historyURL: historyURL)
        let store = makeExternalEditStore(queue, session: session)
        defer { session.finishStream() }
        await session.waitSubscribed()

        let remotePath = "/w/broken.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("v1".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 2, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)
        try Data("v2".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 2, mtime: 100)

        let before = Set(ToastManager.shared.toasts.map(\.id))
        defer { dismissToasts(since: before) }

        await store.uploadEdited(item)
        let snapshotPath = try XCTUnwrap(session.tasks(kind: "upload").first?["local"] as? String)
        let taskId = try XCTUnwrap(session.taskIds(kind: "upload").first)
        session.emit("sftp_task_done", ["task_id": taskId, "ok": false, "code": 4001, "message": "disk full"])
        try await waitUntil("等待失败历史写入超时") { queue.history.count == 1 }
        try await waitUntil("等待占位释放超时") { store.uploadingEdits.isEmpty }

        let entry = try XCTUnwrap(queue.history.first)
        XCTAssertEqual(entry.ok, false)
        XCTAssertEqual(entry.localPath, snapshotPath)
        XCTAssertEqual(entry.displayName, "broken.txt", "失败历史也必须显示原名")
        let reloaded = TransferQueue(historyURL: historyURL)
        XCTAssertEqual(try XCTUnwrap(reloaded.history.first).displayName, "broken.txt",
                       "重载后失败历史仍显示原名")
        XCTAssertTrue(store.editor.items.first?.dirty ?? false, "失败保留草稿待回传")
        try await finishSession(session, store: store, wiped: { true })
    }

    @MainActor
    func test普通上传历史保持原显示规则且旧记录重载兼容() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-normal-upload.json"))
        defer { session.finishStream() }
        let before = Set(ToastManager.shared.toasts.map(\.id))
        defer { dismissToasts(since: before) }

        await queue.enqueue(.upload, localPath: "/tmp/local/plain-report.txt",
                            remotePath: "/r/plain-report.txt", total: 10, offset: 0, session: session)
        try await waitUntil("等待上传任务创建超时") { queue.items.first?.taskId != nil }
        let taskId = try XCTUnwrap(queue.items.first?.taskId)
        queue.finish(taskId: taskId, sessionId: session.id, ok: true, code: 0, message: "")
        XCTAssertEqual(queue.history.count, 1)
        let entry = try XCTUnwrap(queue.history.first)
        XCTAssertEqual(entry.displayName, "plain-report.txt", "普通上传历史行为不变")
        let reloadedNormal = TransferQueue(historyURL: root.appendingPathComponent("history-normal-upload.json"))
        XCTAssertEqual(try XCTUnwrap(reloadedNormal.history.first).displayName,
                       "plain-report.txt", "普通上传重载后显示不变")
        XCTAssertTrue(ExternalEditStore.isUploadSnapshotFileName(".squall-snapshot-\(UUID().uuidString).tmp"))
        XCTAssertFalse(ExternalEditStore.isUploadSnapshotFileName(".squall-snapshot-user.tmp"),
                       "用户自己的同名文件不得被当成临时快照")

        // 旧版本写下的历史（只有既有字段、localPath 为快照路径）重新加载后兼容
        let legacyURL = root.appendingPathComponent("history-legacy.json")
        let legacySnapshot = "/tmp/x/slot/.squall-snapshot-\(UUID().uuidString).tmp"
        let legacy = """
        [{"id":"\(UUID().uuidString)","kind":"↑","localPath":"\(legacySnapshot)","remotePath":"/w/legacy.txt","size":8,"finishedAt":750000000,"ok":false,"message":"io"}]
        """
        try Data(legacy.utf8).write(to: legacyURL, options: .atomic)
        let reloaded = TransferQueue(historyURL: legacyURL)
        XCTAssertEqual(reloaded.history.count, 1)
        let legacyEntry = try XCTUnwrap(reloaded.history.first)
        XCTAssertEqual(legacyEntry.displayName, "legacy.txt", "已有记录重载后也应显示原名")
    }

    // MARK: 第 6 项：F10 回传反馈

    @MainActor
    func test快照准备失败提示且释放占位保留草稿可重试() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-snapshot-fail.json"))
        let store = makeExternalEditStore(queue, session: session)
        defer { session.finishStream() }
        await session.waitSubscribed()

        let remotePath = "/w/note.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("v1".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 2, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)
        try Data("v2-draft".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 2, mtime: 100)

        let before = Set(ToastManager.shared.toasts.map(\.id))
        defer { dismissToasts(since: before) }

        // 编辑器安全保存间隙或外部移走：工作文件暂时读不到
        let hidden = root.appendingPathComponent("hidden-draft.txt")
        try FileManager.default.moveItem(atPath: staged.path, toPath: hidden.path)
        await store.uploadEdited(item)
        // 连续再试一次：仍失败，占位必须每次都释放
        await store.uploadEdited(item)

        XCTAssertTrue(session.tasks(kind: "upload").isEmpty, "快照准备失败不得发起上传")
        XCTAssertTrue(store.uploadingEdits.isEmpty, "失败后占位必须释放，允许立即重试")
        XCTAssertEqual(store.editor.items.count, 1, "登记与草稿不得丢失")
        XCTAssertEqual(store.editor.items.first?.dirty, true)
        XCTAssertTrue(queue.history.isEmpty)
        let failureToasts = newToasts(since: before)
        XCTAssertEqual(failureToasts.filter { $0.text == L10n.t("sftp.edit.snapshotFailed") }.count, 2,
                       "每次失败都要提示快照准备失败")
        XCTAssertFalse(failureToasts.contains { $0.text == L10n.t("sftp.edit.uploaded", "note.txt") },
                       "不得误报已上传")
        XCTAssertTrue(L10n.allKeys(language: "zh").contains("sftp.edit.snapshotFailed"), "中文文案存在")
        XCTAssertTrue(L10n.allKeys(language: "en").contains("sftp.edit.snapshotFailed"), "英文文案存在")

        // 恢复可读后立即重试：占位已释放，可正常发起上传
        try FileManager.default.moveItem(atPath: hidden.path, toPath: staged.path)
        await store.uploadEdited(item)
        let tasks = session.tasks(kind: "upload")
        XCTAssertEqual(tasks.count, 1, "恢复后重试应发起上传")
        let snapshotPath = try XCTUnwrap(tasks.first?["local"] as? String)
        XCTAssertEqual(try read(snapshotPath), Data("v2-draft".utf8))
        let taskId = try XCTUnwrap(session.taskIds(kind: "upload").first)
        session.setStat(path: remotePath, size: 8, mtime: 300)
        session.emit("sftp_task_done", ["task_id": taskId, "ok": true, "code": 0, "message": ""])
        try await waitUntil("等待重试回传成功收尾超时") { store.editor.items.first?.dirty == false }
        XCTAssertEqual(store.uploadingEdits, [])
        try await finishSession(session, store: store, wiped: { true })
    }

    @MainActor
    func test快照写入失败提示且恢复目录权限后可重试() async throws {
        let session = ExternalEditFakeSession()
        let queue = TransferQueue(historyURL: root.appendingPathComponent("history-snapshot-write-fail.json"))
        let store = makeExternalEditStore(queue, session: session)
        defer { session.finishStream() }
        await session.waitSubscribed()

        let remotePath = "/w/readonly.txt"
        let staged = ExternalEditStore.stagedURL(sessionId: session.id, remotePath: remotePath)
        try Data("v1".utf8).write(to: staged, options: .atomic)
        store.editor.register(remotePath: remotePath, staged: staged, size: 2, mtime: 100)
        let item = try XCTUnwrap(store.editor.items.first)
        try Data("v2".utf8).write(to: staged, options: .atomic)
        session.setStat(path: remotePath, size: 2, mtime: 100)

        let slotDir = staged.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)],
                                              ofItemAtPath: slotDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)],
                                                   ofItemAtPath: slotDir.path)
        }

        let before = Set(ToastManager.shared.toasts.map(\.id))
        defer { dismissToasts(since: before) }

        await store.uploadEdited(item)
        XCTAssertTrue(session.tasks(kind: "upload").isEmpty, "快照写不进去不得发起上传")
        XCTAssertTrue(store.uploadingEdits.isEmpty, "失败后占位必须释放")
        XCTAssertEqual(store.editor.items.first?.dirty, true)
        let failureToasts = newToasts(since: before)
        XCTAssertTrue(failureToasts.contains { $0.text == L10n.t("sftp.edit.snapshotFailed") },
                      "快照写入失败必须明确提示")
        XCTAssertFalse(failureToasts.contains { $0.text == L10n.t("sftp.edit.uploaded", "readonly.txt") },
                       "不得误报已上传")
        XCTAssertTrue(queue.history.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)],
                                              ofItemAtPath: slotDir.path)
        await store.uploadEdited(item)
        XCTAssertEqual(session.tasks(kind: "upload").count, 1, "恢复写权限后重试应发起上传")
        try await finishSession(session, store: store, wiped: { true })
    }

    // MARK: 第 7 项：F01 完整文件名限制

    @MainActor
    func test长扩展名与多字节转义后完整文件名受限且可创建part() async throws {
        // 旧实现主名至少留 1 字节但扩展名自身不受限：a. + 249 个 ASCII 字符得 251 字节，
        // 核心追加 .part 后 256 字节，超过单段 255 限制的卷上无法创建残片
        let longExtRemote = "/d/a." + String(repeating: "b", count: 249)
        let longExtName = ExternalEditStore.safeFileName(longExtRemote)
        XCTAssertLessThanOrEqual(longExtName.utf8.count, 200, "转义后完整文件名（含长扩展名）必须受限")
        XCTAssertLessThanOrEqual(longExtName.utf8.count + ".part".utf8.count, 255,
                                 "必须给核心追加的 .part 留足空间")
        XCTAssertTrue(longExtName.hasPrefix("a"), "主名不得被挤空")

        let longExtStaged = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: longExtRemote)
        let longExtPart = longExtStaged.path + ".part"
        XCTAssertNoThrow(try Data("partial".utf8).write(to: URL(fileURLWithPath: longExtPart)),
                         "长扩展名文件必须能在真实临时目录创建 .part")

        // 多字节扩展名：按字节而非字符计数，且不得截断半个字符
        let multiRemote = "/d/a." + String(repeating: "汉", count: 120)
        let multiName = ExternalEditStore.safeFileName(multiRemote)
        XCTAssertLessThanOrEqual(multiName.utf8.count, 200)
        XCTAssertLessThanOrEqual(multiName.utf8.count + ".part".utf8.count, 255)
        XCTAssertTrue(multiName.hasPrefix("a"))
        XCTAssertTrue(multiName.contains("汉"))
        let multiStaged = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: multiRemote)
        XCTAssertNoThrow(try Data("partial".utf8).write(to: URL(fileURLWithPath: multiStaged.path + ".part")),
                         "多字节扩展名必须能在真实临时目录创建 .part")

        // 转义后变长的扩展名（: → %3A）同样受限
        let escapedRemote = "/d/a." + String(repeating: ":", count: 100)
        let escapedName = ExternalEditStore.safeFileName(escapedRemote)
        XCTAssertFalse(escapedName.contains(":"))
        XCTAssertLessThanOrEqual(escapedName.utf8.count, 200)
        XCTAssertLessThanOrEqual(escapedName.utf8.count + ".part".utf8.count, 255)
        let escapedStaged = ExternalEditStore.stagedURL(sessionId: sessionA, remotePath: escapedRemote)
        XCTAssertNoThrow(try Data("partial".utf8).write(to: URL(fileURLWithPath: escapedStaged.path + ".part")),
                         "转义扩展名必须能在真实临时目录创建 .part")

        // 常规扩展名继续保留
        let normal = ExternalEditStore.safeFileName("/d/" + String(repeating: "x", count: 300) + ".md")
        XCTAssertTrue(normal.hasSuffix(".md"))
        XCTAssertLessThanOrEqual(normal.utf8.count, 200)
        XCTAssertEqual(ExternalEditStore.safeFileName("/d/report.tar.gz"), "report.tar.gz")
    }
}

/// 隔离替身会话：只记录 SFTP 调用与任务，按需投递事件；不建连、不读设置或远端
private final class ExternalEditFakeSession: SftpSessionBridging, @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var continuation: AsyncStream<ScEvent>.Continuation?
    private var subscribed = false
    private var nextTaskId: Int64 = 100
    private var taskList: [(id: Int64, task: [String: Any])] = []
    private var statTable: [String: [String: Any]] = [:]

    func setStat(path: String, size: Int, mtime: Int64) {
        lock.lock()
        defer { lock.unlock() }
        statTable[path] = ["size": size, "is_dir": false, "mtime": mtime]
    }

    func tasks(kind: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return taskList.filter { ($0.task["kind"] as? String) == kind }.map { $0.task }
    }

    func taskIds(kind: String) -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return taskList.filter { ($0.task["kind"] as? String) == kind }.map { $0.id }
    }

    func waitSubscribed() async {
        for _ in 0..<200 {
            if lock.withLock({ subscribed }) { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func subscribeSftpEvents() async -> AsyncStream<ScEvent> {
        var cont: AsyncStream<ScEvent>.Continuation?
        let stream = AsyncStream<ScEvent> { cont = $0 }
        lock.withLock {
            continuation = cont
            subscribed = true
        }
        return stream
    }

    func sftpTaskNewBridge(_ task: [String: Any]) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        nextTaskId += 1
        taskList.append((nextTaskId, task))
        return nextTaskId
    }

    func sftpCancelBridge(taskId: Int64) {}

    func sftpCallBridge(_ op: [String: Any]) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if op["op"] as? String == "stat", let path = op["path"] as? String,
           let entry = statTable[path] {
            return entry
        }
        throw ScErrorFfi(code: 4004, message: "not found")
    }

    func emit(_ type: String, _ payload: [String: Any]) {
        lock.lock()
        let current = continuation
        lock.unlock()
        current?.yield(ScEvent(ver: ScEvent.contractVer, type: type, payload: payload))
    }

    func finishStream() {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.finish()
    }
}
