import AppKit
import XCTest
@testable import Squall

/// 只创建显式 /bin/cat 句柄；SSH 身份由内存元数据模拟，不拨号、不读取设置或凭据。
final class PaneOwnershipTests: XCTestCase {
    private var config: SessionConfigSwift {
        SessionConfigSwift(kind: "local", command: "/bin/cat", env: [["TERM", "xterm-256color"]], ssh: nil)
    }

    @MainActor private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("会话未在限时内挂入槽位")
        throw NSError(domain: "PaneOwnershipTests", code: 1)
    }

    @MainActor private func makeStore() async throws -> SessionStore {
        let store = SessionStore()
        store.newSession(config)
        try await waitFor { store.tabItems.count == 1 }
        return store
    }

    @MainActor private func addSession(_ store: SessionStore) async throws -> TerminalSession {
        let item = try XCTUnwrap(store.tabItems.first)
        store.addPane(to: item)
        let slot = try XCTUnwrap(store.tabItems.first?.panes.last)
        store.connectPane(tabID: item.id, slotID: slot.id, config: config)
        try await waitFor { store.tabItems.first?.panes.last?.session != nil }
        return try XCTUnwrap(store.tabItems.first?.panes.last?.session)
    }

    @MainActor private func simulateSsh(_ session: TerminalSession, in store: SessionStore) {
        // 仅注册身份，不把虚构远端配置交给 TerminalSession。
        store.registerPane(session, config: .sshAgent(host: "example.invalid", port: 22, username: "fixture"))
        store.markConnected(session)
    }

    @MainActor func test后台清槽及取消不改变前台焦点并忽略旧事件() async throws {
        let store = try await makeStore()
        defer { for session in store.sessions { Task { await session.close() } } }
        let first = try XCTUnwrap(store.sessions.first)
        let second = try await addSession(store)
        let item = try XCTUnwrap(store.tabItems.first)
        let backgroundSlot = try XCTUnwrap(item.panes.first)
        XCTAssertEqual(item.focusedSlot?.session?.id, second.id)
        // 在同一 MainActor 回合启动并取消，调度任务不会触及真实设置或发起重连。
        store.retryReconnectNow(slotID: backgroundSlot.id)
        store.cancelReconnect(slotID: backgroundSlot.id)
        XCTAssertEqual(store.tabItems.first?.focusedSlot?.id, item.panes[1].id)
        XCTAssertNil(store.tabItems.first?.panes.first?.session)
        store.markConnected(first)
        store.endPaneSession(first)
        XCTAssertEqual(store.tabItems.first?.focusedSlot?.session?.id, second.id)
        XCTAssertNil(store.sessionStates[first.id])
        await first.close()

        // 连接完成前重新选择 B，A 的异步挂入也不能把焦点夺回。
        store.connectPane(tabID: item.id, slotID: backgroundSlot.id, config: config)
        try await waitFor { store.tabItems.first?.panes.first?.session != nil }
        XCTAssertEqual(store.tabItems.first?.focusedSlot?.session?.id, second.id)
        let replacement = try XCTUnwrap(store.tabItems.first?.panes.first?.session)
        store.endPaneSession(first)
        XCTAssertEqual(store.tabItems.first?.panes.first?.session?.id, replacement.id)
        store.disconnectPane(replacement)
        XCTAssertEqual(store.tabItems.first?.focusedSlot?.session?.id, second.id)
        await replacement.close()
        await second.close()
    }

    @MainActor func testSftp只认焦点SSH并在目标失效后退终端() async throws {
        let store = try await makeStore()
        defer { for session in store.sessions { Task { await session.close() } } }
        let local = try XCTUnwrap(store.sessions.first)
        let ssh = try await addSession(store)
        simulateSsh(ssh, in: store)
        let item = try XCTUnwrap(store.tabItems.first)
        XCTAssertEqual(store.sftpSession(for: item)?.id, ssh.id, "本地首槽不能遮蔽焦点 SSH")
        store.toggleSftp(tabID: item.id)
        XCTAssertTrue(store.tabItems[0].showsSftp)
        XCTAssertEqual(store.tabItems[0].sftpSessionID, ssh.id)
        store.focusPane(local)
        XCTAssertNil(store.sftpSession(for: store.tabItems[0]), "不得回退到邻格 SSH")
        XCTAssertFalse(store.tabItems[0].showsSftp)
        store.toggleSftp(tabID: item.id)
        XCTAssertFalse(store.tabItems[0].showsSftp)

        store.focusPane(ssh)
        store.toggleSftp(tabID: item.id)
        store.markClosed(ssh)
        XCTAssertFalse(store.tabItems[0].showsSftp)
        XCTAssertNil(store.tabItems[0].sftpSessionID)
        XCTAssertNotNil(store.tabItems[0].focusedSlot?.session, "失效回终端时保留原槽重连入口")
        store.markConnected(ssh)
        XCTAssertFalse(store.tabItems[0].showsSftp, "恢复后不自动重新打开面板")
        store.toggleSftp(tabID: item.id)
        store.disconnectPane(ssh)
        XCTAssertFalse(store.tabItems[0].showsSftp)
        XCTAssertNil(store.sftpSession(for: store.tabItems[0]))
        XCTAssertEqual(store.tabItems[0].focusedSlot?.id, item.panes[1].id)
        await ssh.close()
        await local.close()
    }

    @MainActor func test空首槽不阻挡焦点SSH且失效不改投在线邻格() async throws {
        let store = try await makeStore()
        defer { for session in store.sessions { Task { await session.close() } } }
        let first = try XCTUnwrap(store.sessions.first)
        let second = try await addSession(store)
        simulateSsh(first, in: store)
        simulateSsh(second, in: store)
        let item = store.tabItems[0]
        store.toggleSftp(tabID: item.id)
        store.markClosed(second)
        XCTAssertFalse(store.tabItems[0].showsSftp)
        XCTAssertNil(store.sftpSession(for: store.tabItems[0]), "邻格在线也不能成为替代目标")
        store.markConnected(second)
        store.disconnectPane(first)
        XCTAssertEqual(store.sftpSession(for: store.tabItems[0])?.id, second.id)
        store.toggleSftp(tabID: item.id)
        XCTAssertTrue(store.tabItems[0].showsSftp)
        store.disconnectPane(second)
        store.toggleSftp(tabID: item.id)
        XCTAssertFalse(store.tabItems[0].showsSftp, "空焦点槽禁用入口")
        await first.close()
        await second.close()
    }

    @MainActor func test显式断开取消重连并保留槽与邻格() async throws {
        let store = try await makeStore()
        defer { for session in store.sessions { Task { await session.close() } } }
        let first = try XCTUnwrap(store.sessions.first)
        let second = try await addSession(store)
        let item = store.tabItems[0]
        let slot = item.panes[1]
        store.retryReconnectNow(slotID: slot.id)
        store.markReconnectingAuth(second)
        store.disconnectPane(second)
        XCTAssertEqual(store.tabItems[0].panes.map(\.id), item.panes.map(\.id))
        XCTAssertNil(store.tabItems[0].panes[1].session)
        XCTAssertEqual(store.tabItems[0].panes[0].session?.id, first.id)
        XCTAssertNil(store.reconnectStates[slot.id])
        XCTAssertFalse(store.handleSessionClosed(second, reason: "error", code: 3002, message: "迟到"))
        await second.close()
        let closed = await second.closed
        XCTAssertTrue(closed)
        await first.close()
    }

    @MainActor func test克隆沿用焦点书签且只在打开事件回填() async throws {
        let store = SessionStore()
        let bookmark = UUID()
        var connected: [UUID] = []
        store.onBookmarkConnected = { connected.append($0) }
        store.newSession(config, title: "fixture", bookmarkID: bookmark)
        try await waitFor { store.tabItems.count == 1 }
        defer { for session in store.sessions { Task { await session.close() } } }
        let item = store.tabItems[0]
        store.cloneTab(tabID: item.id)
        try await waitFor { store.tabItems.count == 2 }
        let clone = store.tabItems[1]
        let session = try XCTUnwrap(clone.session)
        XCTAssertEqual(clone.focusedSlot?.bookmarkID, bookmark)
        XCTAssertEqual(clone.title, item.title)
        XCTAssertTrue(connected.isEmpty, "创建句柄不等于连接成功")
        store.markConnected(session)
        XCTAssertEqual(connected, [bookmark])
        store.disconnectPane(session)
        store.markConnected(session)
        XCTAssertEqual(connected, [bookmark], "失效会话的迟到打开事件不得更新排序")
        await session.close()
        for session in store.sessions { await session.close() }
    }

    @MainActor func test终端引用隔离搜索与清除且后台视图不抢焦点() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let first = SquallTerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let second = SquallTerminalView(frame: NSRect(x: 320, y: 0, width: 320, height: 240))
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        let firstReference = TerminalViewReference()
        let secondReference = TerminalViewReference()
        firstReference.view = first
        secondReference.view = second
        first.feed(text: "only-first\r\n")
        second.feed(text: "only-second\r\n")
        XCTAssertTrue(firstReference.view?.findNext("only-first") == true)
        XCTAssertTrue(secondReference.view?.findPrevious("only-second") == true)
        XCTAssertFalse(secondReference.view?.findNext("only-first") == true)
        firstReference.view?.clearSearch()
        firstReference.view?.terminal.clearScrollback()
        XCTAssertTrue(secondReference.view?.findNext("only-second") == true)

        second.isInputTarget = true
        XCTAssertTrue(window.makeFirstResponder(second))
        first.isInputTarget = false
        first.requestInputFocus()
        // 模拟前台新建后在异步请求执行前用户又切焦。
        first.isInputTarget = true
        first.requestInputFocus()
        first.isInputTarget = false
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(window.firstResponder === second)
        first.isInputTarget = true
        first.overlayHitTestGate = true
        first.requestInputFocus()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(window.firstResponder === second, "浮层打开时不能把输入框焦点夺回终端")
    }
}
