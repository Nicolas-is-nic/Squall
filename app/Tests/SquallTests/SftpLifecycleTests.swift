import Foundation
import XCTest
@testable import Squall

/// F09 传输/列表早到结果与断线清理、F05 暂停回执回调生命周期的隔离测试。
/// 仅使用临时历史文件与 SFTP 会话替身，不创建真实 SSH 会话、不访问用户数据。
final class SftpLifecycleTests: XCTestCase {

    // MARK: - 替身与工具

    private final class FakeSession: SftpSessionBridging, @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private var continuation: AsyncStream<ScEvent>.Continuation?
        private var pendingEvents: [ScEvent] = []
        private var subscribed = false
        private var nextTaskId: Int64 = 1
        private var blockedCreations = 0
        private var enteredBlockedCreations = 0
        private let creationGate = DispatchSemaphore(value: 0)
        private var createdTasks: [[String: Any]] = []
        private var cancelledTaskIds: [Int64] = []
        private var nextCreateError: Error?

        var isSubscribed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return subscribed
        }

        var creationStartedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return enteredBlockedCreations
        }

        var createdCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return createdTasks.count
        }

        var createdKinds: [String] {
            lock.lock()
            defer { lock.unlock() }
            return createdTasks.compactMap { $0["kind"] as? String }
        }

        var cancelledIds: [Int64] {
            lock.lock()
            defer { lock.unlock() }
            return cancelledTaskIds
        }

        func subscribeSftpEvents() async -> AsyncStream<ScEvent> {
            AsyncStream<ScEvent> { cont in
                lock.lock()
                subscribed = true
                let old = continuation
                continuation = cont
                let pending = pendingEvents
                pendingEvents.removeAll()
                lock.unlock()
                old?.finish()
                for event in pending { cont.yield(event) }
            }
        }

        func emit(_ event: ScEvent) {
            lock.lock()
            let cont = continuation
            if cont == nil { pendingEvents.append(event) }
            lock.unlock()
            cont?.yield(event)
        }

        func finishEvents() {
            lock.lock()
            let cont = continuation
            continuation = nil
            pendingEvents.removeAll()
            lock.unlock()
            cont?.finish()
        }

        func blockNextCreations(_ count: Int = 1) {
            lock.lock()
            blockedCreations += count
            lock.unlock()
        }

        func releaseCreation() {
            creationGate.signal()
        }

        func failNextCreation(_ message: String) {
            lock.lock()
            nextCreateError = ScErrorFfi(code: 4003, message: message)
            lock.unlock()
        }

        func sftpTaskNewBridge(_ task: [String: Any]) throws -> Int64 {
            lock.lock()
            let shouldBlock = blockedCreations > 0
            if shouldBlock {
                blockedCreations -= 1
                enteredBlockedCreations += 1
            }
            let taskId = nextTaskId
            nextTaskId += 1
            let error = nextCreateError
            nextCreateError = nil
            lock.unlock()
            if shouldBlock {
                if creationGate.wait(timeout: .now() + 5) == .timedOut {
                    throw ScErrorFfi(code: 9000, message: "测试受理门超时")
                }
            }
            if let error { throw error }
            lock.lock()
            createdTasks.append(task)
            lock.unlock()
            return taskId
        }

        func sftpCancelBridge(taskId: Int64) {
            lock.lock()
            cancelledTaskIds.append(taskId)
            lock.unlock()
        }

        func sftpCallBridge(_ op: [String: Any]) throws -> [String: Any] {
            throw ScErrorFfi(code: 4003, message: "测试替身未实现轻量操作")
        }
    }

    private final class FinishRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Bool] = []

        func record(_ ok: Bool) {
            lock.lock()
            storage.append(ok)
            lock.unlock()
        }

        var values: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func makeTempHistoryURL() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("transfer-history.json")
    }

    @MainActor
    private func makeQueue() -> TransferQueue {
        TransferQueue(historyURL: makeTempHistoryURL())
    }

    @MainActor
    private func makeStore(session: FakeSession, queue: TransferQueue) async throws -> SftpStore {
        addTeardownBlock { session.finishEvents() }
        let store = SftpStore(session: session, transfers: queue, wipeStaging: { _ in })
        try await waitUntil("SFTP 事件流已订阅") { session.isSubscribed }
        return store
    }

    @MainActor
    private func waitUntil(_ description: String, timeout: TimeInterval = 2,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("等待超时: \(description)")
                throw NSError(domain: "SftpLifecycleTests", code: 1)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// 让事件泵在受理门仍阻塞时消费已投递的事件，确保走早到分支
    @MainActor
    private func drainMainActor() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 10_000_000)
        for _ in 0..<20 { await Task.yield() }
    }

    private func doneEvent(taskId: Int64, ok: Bool, code: Int32? = nil,
                           message: String? = nil, data: [String: Any]? = nil) -> ScEvent {
        var payload: [String: Any] = [
            "task_id": NSNumber(value: taskId),
            "ok": ok,
        ]
        if let code { payload["code"] = NSNumber(value: code) }
        if let message { payload["message"] = message }
        if let data { payload["data"] = data }
        return ScEvent(ver: ScEvent.contractVer, type: "sftp_task_done", payload: payload)
    }

    private func entriesData(_ names: [String]) -> [String: Any] {
        ["entries": names.map { name in
            [
                "name": name,
                "is_dir": false,
                "is_symlink": false,
                "size": NSNumber(value: 1),
                "permissions": NSNumber(value: 0o100644),
                "mtime": NSNumber(value: 1),
            ] as [String: Any]
        }]
    }

    @MainActor
    private func startTransfer(_ queue: TransferQueue, kind: TransferItem.Kind,
                               session: FakeSession, recorder: FinishRecorder) async throws {
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-local-\(UUID().uuidString)").path
        let task = Task {
            await queue.enqueue(kind, localPath: local, remotePath: "/remote/file",
                                total: 100, offset: 0, session: session, onFinish: { recorder.record($0) })
        }
        await task.value
        try await waitUntil("传输任务已登记任务号") {
            queue.items.contains(where: { $0.state == .running && $0.taskId != nil })
        }
    }

    @MainActor
    func test批量下载等长冲突取消后只等实际停写() async throws {
        let session = FakeSession()
        let suite = "Squall.batch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ask", forKey: "dragDropBehavior")
        let queue = TransferQueue(historyURL: makeTempHistoryURL(), defaults: defaults)
        let store = try await makeStore(session: session, queue: queue)
        let loading = Task { await store.reload() }
        try await waitUntil("初始列目录") { session.createdCount == 1 }
        session.emit(doneEvent(taskId: 1, ok: true, data: entriesData(["a", "b", "c"])))
        await loading.value
        let target = makeTempHistoryURL().deletingLastPathComponent()
        try Data([1]).write(to: target.appendingPathComponent("b"))
        var refreshes = 0
        let batch = SftpBatch(store: store, kind: .download, target: target.path) { refreshes += 1 }
        batch.start(store.entries.map { ($0, $0.fullPath(under: "/")) })
        try await waitUntil("第二项冲突") { store.batchConflict != nil }
        let request = try XCTUnwrap(store.batchConflict)
        XCTAssertTrue(request.batch)
        XCTAssertEqual(queue.items.count, 1)
        queue.cancelQueued()
        store.answer(request, .overwrite, true)
        try await waitUntil("停止后续派发") { store.preparingCount == nil }
        XCTAssertEqual(session.createdCount, 2)
        XCTAssertEqual(refreshes, 0)
        let running = try XCTUnwrap(queue.items.first)
        await queue.cancel(running)
        XCTAssertTrue(queue.visibleItems.isEmpty)
        XCTAssertFalse(queue.reserved.isEmpty)
        session.emit(doneEvent(taskId: 2, ok: false, code: 4004))
        try await waitUntil("实际停写后释放占用") { queue.reserved.isEmpty }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(store.batchReport?.success, 0)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("b")), Data([1]))
    }

    @MainActor
    func test批量取消后迟到成功不重复结算() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        var results: [TransferItem.State] = []
        let path = makeTempHistoryURL().deletingLastPathComponent().appendingPathComponent("a").path
        await queue.enqueue(.download, localPath: path, remotePath: "/a", total: 1, offset: 0,
                            session: session, batchResult: { status, _ in results.append(status) })
        let running = try XCTUnwrap(queue.items.first)
        await queue.cancel(running)
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(queue.occupied(SftpBatch.key(.download, session.id, path)))
        queue.finish(taskId: 1, sessionId: session.id, ok: true, code: 0, message: "")
        queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "")
        XCTAssertEqual(results, [.cancelled])
        XCTAssertFalse(queue.occupied(SftpBatch.key(.download, session.id, path)))
    }

    @MainActor
    func test目录乱序返回只接受最新路径() async throws {
        let session = FakeSession()
        let store = try await makeStore(session: session, queue: makeQueue())
        store.open("/a")
        try await waitUntil("第一目录开始") { session.createdCount == 1 }
        store.open("/b")
        try await waitUntil("第二目录开始") { session.createdCount == 2 }
        session.emit(doneEvent(taskId: 2, ok: true, data: entriesData([])))
        try await waitUntil("空目录就绪") { store.ready }
        session.emit(doneEvent(taskId: 1, ok: true, data: entriesData(["old"])))
        await drainMainActor()
        XCTAssertEqual(store.readyPath, "/b")
        XCTAssertTrue(store.entries.isEmpty)
    }

    @MainActor
    func test百项批量下载只在最后一项完成后刷新() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        let target = makeTempHistoryURL().deletingLastPathComponent()
        let load = Task { await store.reload() }
        try await waitUntil("列目录开始") { session.createdCount == 1 }
        session.emit(doneEvent(taskId: 1, ok: true, data: entriesData((0..<100).map { "f\($0)" })))
        await load.value
        var refreshes = 0
        let batch = SftpBatch(store: store, kind: .download, target: target.path) { refreshes += 1 }
        let sources = store.entries.map { ($0, $0.fullPath(under: "/")) }
        batch.start(sources)
        batch.start(sources)
        try await waitUntil("百项入队") { store.preparingCount == nil && queue.items.count == 100 }
        XCTAssertEqual(queue.items.map(\.remotePath), sources.map { $0.1 })
        for id in 2...101 {
            try await waitUntil("串行受理文件") { queue.items.contains { $0.taskId == Int64(id) } }
            XCTAssertEqual(refreshes, 0)
            session.emit(doneEvent(taskId: Int64(id), ok: true))
        }
        try await waitUntil("整批完成") { store.batchReport != nil }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(store.batchReport?.success, 100)
        XCTAssertEqual(session.createdCount, 101)
        XCTAssertTrue(queue.reserved.isEmpty)
    }

    // MARK: - F09 列表早到结果

    @MainActor
    func test列表早到成功在任务号返回前缓存并只消费一次() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        session.blockNextCreations(1)
        let listTask = Task { try await store.list(path: "/tmp") }
        try await waitUntil("列表进入受理门") { session.creationStartedCount == 1 }
        session.emit(doneEvent(taskId: 1, ok: true, data: entriesData(["b.txt", "a.txt"])))
        await drainMainActor()
        session.releaseCreation()
        let entries = try await listTask.value
        XCTAssertEqual(entries.map(\.name), ["a.txt", "b.txt"])

        // 早到结果已被消费：第二次列表正常等事件，不会命中旧缓存
        let second = Task { try await store.list(path: "/tmp2") }
        try await waitUntil("第二次列表等待者登记") { store.loading }
        session.emit(doneEvent(taskId: 2, ok: true, data: entriesData(["c.txt"])))
        let secondEntries = try await second.value
        XCTAssertEqual(secondEntries.map(\.name), ["c.txt"])
        XCTAssertEqual(session.createdKinds, ["list", "list"])
    }

    @MainActor
    func test列表早到失败在任务号返回前缓存并抛出() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        session.blockNextCreations(1)
        let listTask = Task { try await store.list(path: "/denied") }
        try await waitUntil("列表进入受理门") { session.creationStartedCount == 1 }
        session.emit(doneEvent(taskId: 1, ok: false, code: 4003, message: "目录不存在"))
        await drainMainActor()
        session.releaseCreation()
        do {
            _ = try await listTask.value
            XCTFail("早到的列表失败应抛出")
        } catch let error as ScErrorFfi {
            XCTAssertEqual(error.code, 4003)
            XCTAssertEqual(error.message, "目录不存在")
        } catch {
            XCTFail("错误类型不符: \(error)")
        }

        // 受理窗口关闭后清理残留：下一次列表仍可正常登记并消费自己的完成事件
        let next = Task { try await store.list(path: "/ok") }
        try await waitUntil("失败后的下一次列表登记") { store.loading }
        session.emit(doneEvent(taskId: 2, ok: true, data: entriesData(["ok.txt"])))
        let entries = try await next.value
        XCTAssertEqual(entries.map(\.name), ["ok.txt"])
    }

    // MARK: - F09 断线清理

    @MainActor
    func test断线在列表登记前发生时候任务号不能复挂() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        session.blockNextCreations(1)
        let listTask = Task { try await store.list(path: "/") }
        try await waitUntil("列表进入受理门") { session.creationStartedCount == 1 }
        session.finishEvents()
        await drainMainActor()
        session.releaseCreation()
        do {
            _ = try await listTask.value
            XCTFail("断线后迟到的任务号应失败，不能登记等待者")
        } catch let error as ScErrorFfi {
            XCTAssertEqual(error.code, 4001)
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
        let createdBefore = session.createdCount
        do {
            _ = try await store.list(path: "/late")
            XCTFail("断线后新的列表请求应立即失败")
        } catch let error as ScErrorFfi {
            XCTAssertEqual(error.code, 4001)
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
        XCTAssertEqual(session.createdCount, createdBefore, "迟到请求不得再创建任务或复挂等待者")
        XCTAssertTrue(queue.items.isEmpty)
    }

    @MainActor
    func test断线在列表登记后唤醒等待者() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        let listTask = Task { try await store.list(path: "/") }
        try await waitUntil("列表等待者已登记") { store.loading }
        XCTAssertEqual(session.createdCount, 1)
        session.finishEvents()
        do {
            _ = try await listTask.value
            XCTFail("断线必须结束挂起的列表等待者")
        } catch let error as ScErrorFfi {
            XCTAssertEqual(error.code, 4001)
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
        try await waitUntil("列表 loading 收尾") { !store.loading }
        let createdBefore = session.createdCount
        do {
            _ = try await store.list(path: "/late")
            XCTFail("断线后不得再复挂")
        } catch let error as ScErrorFfi {
            XCTAssertEqual(error.code, 4001)
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
        XCTAssertEqual(session.createdCount, createdBefore)
        XCTAssertTrue(queue.items.isEmpty)
    }

    // MARK: - F09 早到传输完成/失败

    @MainActor
    func test创建中暂停且成功抢先仍结算一次() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let recorder = FinishRecorder()
        session.blockNextCreations()
        let task = Task {
            await queue.enqueue(.download, localPath: makeTempHistoryURL().path, remotePath: "/file",
                                total: 10, offset: 0, session: session, onFinish: { recorder.record($0) })
        }
        try await waitUntil("任务正在创建") { session.creationStartedCount == 1 }
        await queue.pause(try XCTUnwrap(queue.items.first))
        queue.finish(taskId: 1, sessionId: session.id, ok: true, code: 0, message: "")
        session.releaseCreation()
        await task.value
        XCTAssertEqual(recorder.values, [true])
        XCTAssertEqual(queue.items.first?.state, .done)
        XCTAssertTrue(session.cancelledIds.isEmpty)
    }

    @MainActor
    func test传输成功早于任务号回填时按会话缓存并继续队列() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        defer { withExtendedLifetime(store) {} }
        let recorder = FinishRecorder()
        session.blockNextCreations(1)
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-download-\(UUID().uuidString)").path
        let first = Task {
            await queue.enqueue(.download, localPath: local, remotePath: "/remote/a",
                                total: 100, offset: 0, session: session, onFinish: { recorder.record($0) })
        }
        try await waitUntil("下载进入受理门") {
            queue.items.first?.creating == true && session.creationStartedCount == 1
        }
        session.emit(doneEvent(taskId: 1, ok: true))
        await drainMainActor()
        session.releaseCreation()
        await first.value
        try await waitUntil("早到成功结算") { queue.items.first?.state == .done }
        XCTAssertEqual(recorder.values, [true])
        XCTAssertNil(queue.items.first?.taskId)

        // 队列未被卡住：后续任务可继续派发并正常完成
        let secondRecorder = FinishRecorder()
        try await startTransfer(queue, kind: .upload, session: session, recorder: secondRecorder)
        XCTAssertEqual(queue.items.last?.taskId, Int64(2))
        queue.finish(taskId: 2, sessionId: session.id, ok: true, code: 0, message: "")
        try await waitUntil("队列继续完成") {
            queue.items.contains(where: { $0.kind == .upload && $0.state == .done })
        }
        XCTAssertEqual(secondRecorder.values, [true])
    }

    @MainActor
    func test传输失败早于任务号回填时结算一次并继续队列() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        defer { withExtendedLifetime(store) {} }
        let recorder = FinishRecorder()
        session.blockNextCreations(1)
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-upload-\(UUID().uuidString)").path
        let first = Task {
            await queue.enqueue(.upload, localPath: local, remotePath: "/remote/fail",
                                total: 100, offset: 0, session: session, onFinish: { recorder.record($0) })
        }
        try await waitUntil("上传进入受理门") {
            queue.items.first?.creating == true && session.creationStartedCount == 1
        }
        session.emit(doneEvent(taskId: 1, ok: false, code: 4003, message: "远端拒绝"))
        await drainMainActor()
        session.releaseCreation()
        await first.value
        try await waitUntil("早到失败结算") {
            queue.items.first?.state == .failed && queue.items.first?.message == "远端拒绝"
        }
        XCTAssertEqual(recorder.values, [false])
        XCTAssertEqual(queue.items.first?.taskId, nil)
        XCTAssertEqual(queue.history.first?.ok, false)

        // 失败后队列仍可继续
        let secondRecorder = FinishRecorder()
        try await startTransfer(queue, kind: .download, session: session, recorder: secondRecorder)
        XCTAssertEqual(queue.items.last?.taskId, Int64(2))
        queue.finish(taskId: 2, sessionId: session.id, ok: true, code: 0, message: "")
        try await waitUntil("失败后的队列继续完成") {
            queue.items.contains(where: { $0.kind == .download && $0.state == .done })
        }
        XCTAssertEqual(secondRecorder.values, [true])
    }

    @MainActor
    func test断线清理传输早到结果且迟到编号不再结算() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let store = try await makeStore(session: session, queue: queue)
        defer { withExtendedLifetime(store) {} }
        let recorder = FinishRecorder()
        session.blockNextCreations(1)
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-drop-\(UUID().uuidString)").path
        let first = Task {
            await queue.enqueue(.upload, localPath: local, remotePath: "/remote/drop",
                                total: 100, offset: 0, session: session, onFinish: { recorder.record($0) })
        }
        try await waitUntil("上传进入受理门") {
            queue.items.first?.creating == true && session.creationStartedCount == 1
        }
        session.emit(doneEvent(taskId: 1, ok: true))
        await drainMainActor()
        session.finishEvents()
        await drainMainActor()
        XCTAssertEqual(recorder.values, [false])
        XCTAssertTrue(queue.items.isEmpty)
        session.releaseCreation()
        await first.value
        try await waitUntil("迟到任务被撤销") { session.cancelledIds.contains(1) }
        XCTAssertEqual(recorder.values, [false], "断线清理后迟到编号不得再结算")
        XCTAssertTrue(queue.items.isEmpty)
    }

    // MARK: - F05 暂停回执与一次结算

    @MainActor
    func test暂停回执不取走回调且继续后终态只结算一次() async throws {
        for kind in [TransferItem.Kind.download, .upload] {
            for success in [true, false] {
                let session = FakeSession()
                let queue = makeQueue()
                let recorder = FinishRecorder()
                try await startTransfer(queue, kind: kind, session: session, recorder: recorder)
                let snapshot = try XCTUnwrap(queue.items.first)
                await queue.pause(snapshot)
                XCTAssertEqual(queue.items.first?.state, .paused)
                XCTAssertEqual(queue.items.first?.taskId, Int64(1))
                XCTAssertNotNil(queue.items.first?.onFinish, "暂停时不得取走完成回调")

                // 暂停产生的 4004 回执：恢复可继续状态，但保留回调且不结算
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "传输已取消")
                XCTAssertEqual(queue.items.first?.state, .paused)
                XCTAssertNil(queue.items.first?.taskId)
                XCTAssertNotNil(queue.items.first?.onFinish, "暂停回执(4004)不得清除完成回调")
                XCTAssertTrue(recorder.values.isEmpty, "暂停回执不是最终结束")

                await queue.resume(try XCTUnwrap(queue.items.first))
                XCTAssertEqual(queue.items.first?.state, .running)
                XCTAssertEqual(queue.items.first?.taskId, Int64(2))
                if success {
                    queue.finish(taskId: 2, sessionId: session.id, ok: true, code: 0, message: "")
                } else {
                    queue.finish(taskId: 2, sessionId: session.id, ok: false, code: 4003, message: "远端失败")
                }
                XCTAssertEqual(recorder.values, [success], "方向 \(kind) 继续后应只结算一次")
                let settled = try XCTUnwrap(queue.items.first { $0.id == snapshot.id })
                XCTAssertEqual(settled.state, success ? .done : .failed)
                XCTAssertNil(settled.onFinish)

                // 重复终态事件不得再次结算
                queue.finish(taskId: 2, sessionId: session.id, ok: !success, code: success ? 4003 : 0,
                             message: "重复回执")
                XCTAssertEqual(recorder.values, [success])
            }
        }
    }

    @MainActor
    func test暂停回执后取消与断线各结算一次() async throws {
        for kind in [TransferItem.Kind.download, .upload] {
            // 暂停回执后取消
            do {
                let session = FakeSession()
                let queue = makeQueue()
                let recorder = FinishRecorder()
                try await startTransfer(queue, kind: kind, session: session, recorder: recorder)
                await queue.pause(try XCTUnwrap(queue.items.first))
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "传输已取消")
                XCTAssertNotNil(queue.items.first?.onFinish)
                await queue.cancel(try XCTUnwrap(queue.items.first))
                XCTAssertEqual(recorder.values, [false])
                XCTAssertTrue(queue.items.isEmpty)
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "迟到回执")
                queue.dropSession(session.id)
                XCTAssertEqual(recorder.values, [false], "取消后迟到事件不得重复结算")
            }

            // 暂停回执后断线
            do {
                let session = FakeSession()
                let queue = makeQueue()
                let recorder = FinishRecorder()
                try await startTransfer(queue, kind: kind, session: session, recorder: recorder)
                await queue.pause(try XCTUnwrap(queue.items.first))
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "传输已取消")
                XCTAssertNotNil(queue.items.first?.onFinish)
                queue.dropSession(session.id)
                XCTAssertEqual(recorder.values, [false])
                XCTAssertTrue(queue.items.isEmpty)
                queue.dropSession(session.id)
                queue.finish(taskId: 1, sessionId: session.id, ok: true, code: 0, message: "迟到成功")
                XCTAssertEqual(recorder.values, [false], "断线清理后迟到事件不得重复结算")
            }
        }
    }

    @MainActor
    func test完成抢先于暂停或暂停回执只结算一次() async throws {
        for kind in [TransferItem.Kind.download, .upload] {
            // 完成先于暂停调用
            do {
                let session = FakeSession()
                let queue = makeQueue()
                let recorder = FinishRecorder()
                try await startTransfer(queue, kind: kind, session: session, recorder: recorder)
                let snapshot = try XCTUnwrap(queue.items.first)
                queue.finish(taskId: 1, sessionId: session.id, ok: true, code: 0, message: "")
                await queue.pause(snapshot)
                XCTAssertEqual(recorder.values, [true])
                XCTAssertEqual(queue.items.first?.state, .done)
                XCTAssertNil(queue.items.first?.onFinish)
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "迟到取消")
                XCTAssertEqual(recorder.values, [true], "完成后的迟到暂停/取消不得二次结算")
            }

            // 已暂停但 4004 回执前成功抢先
            do {
                let session = FakeSession()
                let queue = makeQueue()
                let recorder = FinishRecorder()
                try await startTransfer(queue, kind: kind, session: session, recorder: recorder)
                await queue.pause(try XCTUnwrap(queue.items.first))
                XCTAssertEqual(queue.items.first?.state, .paused)
                queue.finish(taskId: 1, sessionId: session.id, ok: true, code: 0, message: "")
                XCTAssertEqual(recorder.values, [true])
                XCTAssertEqual(queue.items.first?.state, .done)
                XCTAssertNil(queue.items.first?.onFinish)
                queue.finish(taskId: 1, sessionId: session.id, ok: false, code: 4004, message: "迟到暂停回执")
                XCTAssertEqual(recorder.values, [true])
                XCTAssertEqual(queue.items.first?.state, .done)
            }
        }
    }

    @MainActor
    func test受理失败也结算一次失败回调() async throws {
        let session = FakeSession()
        let queue = makeQueue()
        let recorder = FinishRecorder()
        session.failNextCreation("无法创建任务")
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-b6-create-fail-\(UUID().uuidString)").path
        await queue.enqueue(.download, localPath: local, remotePath: "/remote/x",
                            total: 10, offset: 0, session: session, onFinish: { recorder.record($0) })
        try await waitUntil("受理失败落态") { queue.items.first?.state == .failed }
        XCTAssertEqual(recorder.values, [false])
        XCTAssertNil(queue.items.first?.onFinish)
        XCTAssertTrue(queue.items.first?.message.contains("无法创建任务") == true)
    }
}
