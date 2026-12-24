#if DEBUG
import Foundation
import XCTest

@testable import Squall

/// 两个弱引用观察结果：辅助函数只把弱引用带出创建作用域，避免测试自身保活被测对象。
private struct SessionWeakRefs {
    weak var session: TerminalSession?
    weak var relay: AnyObject?
}

private var responderConfig: SessionConfigSwift {
    var config = SessionConfigSwift(kind: "local", command: "/bin/sh", ssh: nil)
    // 应答带有输入中没有的前缀，排除伪终端自身的回显。
    config.args = ["-c", "while IFS= read -r line; do printf 'ack-%s\\n' \"$line\"; done"]
    return config
}

/// 带超时轮询条件，超时返回 false；不用固定休眠断定结果。
private func waitUntil(timeout: TimeInterval, interval: UInt64 = 5_000_000,
                       condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if Task.isCancelled { return false }
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: interval)
    }
    return await condition()
}

/// 始终消费到两条流结束，超时则取消，避免测试任务持有会话。
private struct SessionConsumers {
    let opened = XCTestExpectation(description: "收到打开事件")
    let finished = XCTestExpectation(description: "数据流和事件流均结束")
    let events: Task<Void, Never>
    let data: Task<Data, Never>

    init(_ session: TerminalSession, closeOnExit: Bool = false) async {
        let eventStream = await session.subscribeEvents()
        let dataStream = await session.subscribeData()
        finished.expectedFulfillmentCount = 2
        events = Task { [opened, finished] in
            var sawExit = false
            for await event in eventStream {
                if event.type == "session_opened" { opened.fulfill() }
                if closeOnExit && event.type == "session_closed" {
                    sawExit = true
                    await session.close()
                }
            }
            if closeOnExit { XCTAssertTrue(sawExit, "未收到自然退出的终态") }
            finished.fulfill()
        }
        data = Task { [finished] in
            var output = Data()
            for await chunk in dataStream { output.append(chunk) }
            finished.fulfill()
            return output
        }
    }

    @discardableResult
    func finish() async -> Data {
        let result = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
        if result != .completed {
            events.cancel()
            data.cancel()
            XCTFail("会话关闭后消费任务未及时结束")
            return Data()
        }
        await events.value
        return await data.value
    }
}

private func startObservedSession(_ session: TerminalSession, closeOnExit: Bool = false) async -> SessionConsumers {
    let consumers = await SessionConsumers(session, closeOnExit: closeOnExit)
    await session.start()
    let result = await XCTWaiter.fulfillment(of: [consumers.opened], timeout: 5)
    XCTAssertEqual(result, .completed, "未收到打开事件，无法确认注册")
    return consumers
}

/// 在独立创建作用域内运行会话操作并始终关闭，只返回两个弱引用。
private func withObservedSession(_ config: SessionConfigSwift,
                                 _ body: (TerminalSession) async -> Void) async throws -> SessionWeakRefs {
    var refs = SessionWeakRefs()
    do {
        let session = try TerminalSession(config: config)
        refs.session = session
        refs.relay = session.relayForTesting
        // 运行中两个观察对象都应存在，避免观察入口失效造成假阴性。
        XCTAssertNotNil(refs.session, "创建作用域内会话应存活")
        XCTAssertNotNil(refs.relay, "创建作用域内 Relay 应存活")
        await body(session)
        // 失败路径也保证本地会话关闭（幂等）。
        await session.close()
    }
    return refs
}

private func makeClosedSessionWeakRefs() async throws -> SessionWeakRefs {
    try await withObservedSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)) { session in
        let consumers = await startObservedSession(session)
        await session.close()
        await consumers.finish()
    }
}

/// 统计仍存活的会话与 Relay 数量。
private func aliveCounts(_ refs: [SessionWeakRefs]) -> (sessions: Int, relays: Int) {
    (refs.filter { $0.session != nil }.count, refs.filter { $0.relay != nil }.count)
}

/// 限时等待一批观察对象全部释放，返回仍存活的会话与 Relay 数量。
private func waitForRelease(_ refs: [SessionWeakRefs],
                            timeout: TimeInterval = 5) async -> (sessions: Int, relays: Int) {
    _ = await waitUntil(timeout: timeout) {
        refs.allSatisfy { $0.session == nil && $0.relay == nil }
    }
    return aliveCounts(refs)
}

/// 分别报告会话与 Relay 存活数量，供各用例统一断言。
private func assertReleased(_ counts: (sessions: Int, relays: Int), context: String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
    let prefix = context.isEmpty ? "" : "\(context)："
    XCTAssertEqual(counts.sessions, 0, "\(prefix)TerminalSession 仍存活 \(counts.sessions) 个",
                   file: file, line: line)
    XCTAssertEqual(counts.relays, 0, "\(prefix)Relay 仍存活 \(counts.relays) 个",
                   file: file, line: line)
}

private func sessionEchoes(_ session: TerminalSession, marker: Data) async -> Bool {
    let data = await session.subscribeData()
    let reply = Data("ack-".utf8) + marker
    let found = XCTestExpectation(description: "收到子进程应答")
    let consumer = Task {
        var received = Data()
        for await chunk in data {
            received.append(chunk)
            if received.range(of: reply) != nil {
                found.fulfill()
                break
            }
        }
    }
    defer { consumer.cancel() }
    do {
        try await session.write(marker + Data("\n".utf8))
    } catch {
        XCTFail("写入会话失败，\(error)")
        return false
    }
    return await XCTWaiter.fulfillment(of: [found], timeout: 5) == .completed
}

/// 在 store 新建本地会话，等待入表后只返回槽位标识与弱引用，不保留强引用。
@MainActor
private func addStoreSession(
    _ store: SessionStore, config: SessionConfigSwift
) async -> (tabID: UUID, slotID: UUID, refs: SessionWeakRefs)? {
    store.newSession(config)
    let ready = await waitUntil(timeout: 5) { @MainActor in
        store.tabItems.first?.panes.first?.session != nil
    }
    guard ready,
          let item = store.tabItems.first,
          let slot = item.panes.first,
          let session = slot.session else {
        XCTFail("未在限时内创建 store 会话")
        return nil
    }
    var refs = SessionWeakRefs()
    refs.session = session
    refs.relay = session.relayForTesting
    return (item.id, slot.id, refs)
}

/// 在指定空窗格建本地会话，等待槽位写入后只返回弱引用。
@MainActor
private func connectStoreSession(_ store: SessionStore, tabID: UUID, slotID: UUID,
                                 config: SessionConfigSwift) async -> SessionWeakRefs {
    store.connectPane(tabID: tabID, slotID: slotID, config: config)
    let ready = await waitUntil(timeout: 5) { @MainActor in
        store.tabItems.first(where: { $0.id == tabID })?
            .panes.first(where: { $0.id == slotID })?.session != nil
    }
    var refs = SessionWeakRefs()
    if ready,
       let session = store.tabItems.first(where: { $0.id == tabID })?
           .panes.first(where: { $0.id == slotID })?.session {
        refs.session = session
        refs.relay = session.relayForTesting
    } else {
        XCTFail("未在限时内完成新窗格会话")
    }
    return refs
}

/// 限定强引用的作用域，验证指定槽位的子进程仍能应答。
@MainActor
private func storeSlotEchoes(_ store: SessionStore, tabID: UUID, slotID: UUID,
                             marker: Data) async -> Bool {
    guard let session = store.tabItems.first(where: { $0.id == tabID })?
        .panes.first(where: { $0.id == slotID })?.session else {
        XCTFail("目标槽位没有会话")
        return false
    }
    return await sessionEchoes(session, marker: marker)
}

final class SessionReclamationTests: XCTestCase {
    /// M02-1 基线：注册后主动关闭，退出创建作用域后会话与私有 Relay 均应释放。
    func test注册后主动关闭释放会话和中转对象() async throws {
        let refs = try await makeClosedSessionWeakRefs()
        assertReleased(await waitForRelease([refs]))
    }

    /// M02-1 批量：连续开关 100 个已完成注册的本地会话，每 10 次批量有界检查，失败即退出。
    func test连续开关一百个本地会话分批释放() async throws {
        var batch: [SessionWeakRefs] = []
        for index in 1...100 {
            batch.append(try await makeClosedSessionWeakRefs())
            guard index % 10 == 0 else { continue }
            let surviving = await waitForRelease(batch, timeout: 2)
            let range = "\(index - 9)-\(index)"
            NSLog("[Squall] 第 \(range) 次关闭后，会话存活 \(surviving.sessions) 个，中转对象存活 \(surviving.relays) 个")
            if surviving.sessions > 0 || surviving.relays > 0 {
                assertReleased(surviving, context: "第 \(index - 9)-\(index) 次批次")
                return
            }
            batch.removeAll(keepingCapacity: true)
        }
    }

    /// M02-2：未启动先关闭再启动，仍可安全释放两者。
    func test先关闭后启动释放会话和中转对象() async throws {
        let refs = try await withObservedSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)) { session in
            await session.close()
            await session.start()
            await session.close()
        }
        assertReleased(await waitForRelease([refs]), context: "先关后启")
    }

    /// M02-2：重复启动与关闭均幂等，退出作用域后两者释放。
    func test重复启停后释放会话和中转对象() async throws {
        let refs = try await withObservedSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)) { session in
            let consumers = await startObservedSession(session)
            await session.start()
            await session.close()
            await session.close()
            await consumers.finish()
        }
        assertReleased(await waitForRelease([refs]), context: "重复启停")
    }

    /// M02-2：启动后注册尚未执行时立即关闭；有界观察 closed 后恢复队列，避免死锁。
    func test启动后注册未执行即关闭仍能释放() async throws {
        let refs = try await withObservedSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)) { session in
            let consumers = await SessionConsumers(session)
            let queue = session.relayQueueForTesting
            queue.suspend()
            var resumed = false
            defer { if !resumed { queue.resume() } }

            await session.start()
            let closeDone = XCTestExpectation(description: "关闭完成")
            let closeTask = Task {
                await session.close()
                closeDone.fulfill()
            }
            let closed = await waitUntil(timeout: 2) { await session.closed }
            XCTAssertTrue(closed, "注册排队期间未关闭核心句柄")
            queue.resume()
            resumed = true
            await self.fulfillment(of: [closeDone], timeout: 2)
            closeTask.cancel()
            await consumers.finish()
        }
        assertReleased(await waitForRelease([refs]), context: "注册未执行即关闭")
    }

    func test高速连续输出期间关闭并释放会话和中转对象() async throws {
        try await checkCloseDuringOutput(
            command: "i=0; while [ $i -lt 50000 ]; do printf 'active-output\\n'; i=$((i+1)); done; read -r line",
            marker: "active-output")
    }

    func test分批输出期间关闭并释放会话和中转对象() async throws {
        try await checkCloseDuringOutput(
            command: "for i in 1 2 3 4 5; do /usr/bin/seq 1 2000; printf 'batch-%s\\n' \"$i\"; /bin/sleep 0.1; done",
            marker: "batch-2")
    }

    private func checkCloseDuringOutput(command: String, marker: String) async throws {
        var config = SessionConfigSwift(kind: "local", command: "/bin/sh", ssh: nil)
        config.args = ["-c", command]
        let refs: SessionWeakRefs
        do {
            let session = try TerminalSession(config: config)
            refs = SessionWeakRefs(session: session, relay: session.relayForTesting)
            let output = await session.subscribeData()
            let started = XCTestExpectation(description: "收到指定输出")
            let finished = XCTestExpectation(description: "持续输出结束")
            let reader = Task {
                var buffered = Data()
                let target = Data(marker.utf8)
                var seen = false
                for await chunk in output where !seen {
                    buffered.append(chunk)
                    if buffered.range(of: target) != nil {
                        seen = true
                        started.fulfill()
                    }
                }
                finished.fulfill()
            }
            defer { reader.cancel() }
            await session.start()
            await self.fulfillment(of: [started], timeout: 3)
            let alreadyClosed = await session.closed
            XCTAssertFalse(alreadyClosed, "子进程已自然退出，未覆盖主动关闭")
            // 若核心在等待子进程时阻塞，测试仍需能报告超时，不能再同步等待该会话。
            let closed = XCTestExpectation(description: "核心关闭返回")
            Task {
                await session.close()
                closed.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [closed, finished], timeout: 5)
            guard result == .completed else {
                XCTFail("输出期间关闭未完成，标记为 \(marker)")
                return
            }
        }
        assertReleased(await waitForRelease([refs]), context: "工作中主动关闭")
    }

    /// M02-3：自然退出时由事件消费者调用 close，退出作用域后两者释放。
    func test自然退出后消费者关闭并释放会话和中转对象() async throws {
        var config = SessionConfigSwift(kind: "local", command: "/bin/sh", ssh: nil)
        config.args = ["-c", "printf 'squall-natural-exit\\n'; exit 7"]
        config.env = [["TERM", "xterm-256color"]]
        let refs = try await withObservedSession(config) { session in
            let consumers = await startObservedSession(session, closeOnExit: true)
            let output = await consumers.finish()
            XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("squall-natural-exit"))
        }
        assertReleased(await waitForRelease([refs]), context: "自然退出后消费者关闭")
    }

    /// M02-4：关闭单个窗格后邻格仍可真实收发，关闭标签后两者都释放。
    @MainActor
    func test关闭窗格后邻格仍可收发且关闭标签释放() async throws {
        let store = SessionStore()
        defer { for item in store.tabItems { store.closeTab(id: item.id) } }
        let config = responderConfig
        let added = await addStoreSession(store, config: config)
        let first = try XCTUnwrap(added)

        // 独立作用域补邻格，避免局部 TabItem 副本强持有旧会话。
        do {
            let tab = try XCTUnwrap(store.tabItems.first(where: { $0.id == first.tabID }))
            store.addPane(to: tab)
        }
        let neighborSlot = try XCTUnwrap(store.tabItems.first(where: { $0.id == first.tabID })?.panes.last)
        let neighborRefs = await connectStoreSession(store, tabID: first.tabID,
                                                     slotID: neighborSlot.id, config: config)
        XCTAssertNotNil(neighborRefs.session, "邻格会话应创建成功")

        store.closeSlot(tabID: first.tabID, slotID: first.slotID)
        XCTAssertEqual(store.tabItems.first(where: { $0.id == first.tabID })?.panes.map(\.id),
                       [neighborSlot.id], "关闭窗格不得影响邻格槽位")
        assertReleased(await waitForRelease([first.refs]), context: "关闭窗格")

        let echoed = await storeSlotEchoes(store, tabID: first.tabID, slotID: neighborSlot.id,
                                           marker: Data("squall-neighbor".utf8))
        XCTAssertTrue(echoed, "关闭窗格后邻格应仍能真实收发")

        store.closeTab(id: first.tabID)
        XCTAssertTrue(store.tabItems.isEmpty, "关闭标签后应移除整个标签")
        assertReleased(await waitForRelease([neighborRefs]), context: "关闭标签")
    }

    /// M02-4：取消重连后同槽替换新会话可真实收发，旧对象释放，关闭标签后新对象释放。
    @MainActor
    func test取消重连替换后收发正常且释放() async throws {
        let store = SessionStore()
        defer { for item in store.tabItems { store.closeTab(id: item.id) } }
        let config = responderConfig
        let added = await addStoreSession(store, config: config)
        let first = try XCTUnwrap(added)

        // 同一 MainActor 回合内立即重试并取消，重连任务尚未取得 MainActor，不访问真实主机或设置。
        store.retryReconnectNow(slotID: first.slotID)
        store.cancelReconnect(slotID: first.slotID)
        XCTAssertNil(store.tabItems.first(where: { $0.id == first.tabID })?
            .panes.first(where: { $0.id == first.slotID })?.session)
        XCTAssertNil(store.reconnectStates[first.slotID])
        assertReleased(await waitForRelease([first.refs]), context: "取消重连")

        let replacementRefs = await connectStoreSession(store, tabID: first.tabID,
                                                        slotID: first.slotID, config: config)
        XCTAssertNotNil(replacementRefs.session, "取消重连后应能替换新会话")
        let echoed = await storeSlotEchoes(store, tabID: first.tabID, slotID: first.slotID,
                                           marker: Data("squall-replacement".utf8))
        XCTAssertTrue(echoed, "替换后的新会话应能真实收发")

        store.closeTab(id: first.tabID)
        XCTAssertTrue(store.tabItems.isEmpty)
        assertReleased(await waitForRelease([replacementRefs]), context: "关闭替换后的标签")
    }
}
#endif
