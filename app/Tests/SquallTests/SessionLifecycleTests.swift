import SwiftUI
import XCTest
@testable import Squall

/// 同一观察器同时用于真实会话和迟到数据负对照，保留观察直到流终止。
func observeTerminalOutput(_ stream: AsyncStream<Data>, marker: Data, forbidden: Data,
                           onMarker: () -> Void) async -> (valid: Bool, output: Data) {
    var output = Data()
    var marked = false
    for await chunk in stream {
        output.append(chunk)
        if !marked, output.range(of: marker) != nil {
            marked = true
            onMarker()
        }
    }
    return (output.range(of: forbidden) == nil, output)
}

final class SessionLifecycleTests: XCTestCase {
    @MainActor func test关闭主机和交互提示只断开原会话一次() async throws {
        let host = TerminalTabView.HostKeyPrompt(fingerprint: "", keyType: "", host: "", knownKind: "unknown")
        try await checkDismissal(host)
        for prompts: [(prompt: String, echo: Bool)] in [[], [("验证码", false)]] {
            let auth = TerminalTabView.AuthPromptData(name: "", instruction: "", prompts: prompts, prefillPassword: false)
            try await checkDismissal(auth)
        }
    }

    @MainActor private func checkDismissal<P: Identifiable>(_ prompt: P) async throws {
        let store = SessionStore()
        store.newSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil))
        for _ in 0..<200 {
            if store.tabItems.first?.panes.first?.session != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let slot = try XCTUnwrap(store.tabItems.first?.panes.first)
        let session = try XCTUnwrap(slot.session)
        defer { Task { await session.close() } }
        // 同一主线程回合内进入等待认证并关闭，重连任务尚未开始拨号。
        store.retryReconnectNow(slotID: slot.id)
        store.markReconnectingAuth(session)
        XCTAssertEqual(store.reconnectStates[slot.id], .authenticating(attempt: 1))
        var current: P? = prompt
        var count = 0
        let binding = Binding(get: { current }, set: { current = $0 })
        let dismiss = TerminalTabView.promptDismissal(prompt, current: binding) {
            count += 1
            store.disconnectPane(session)
        }
        dismiss()
        dismiss()
        XCTAssertNil(current)
        XCTAssertEqual(count, 1)
        XCTAssertNil(store.tabItems.first?.panes.first?.session)
        XCTAssertNil(store.reconnectStates[slot.id])
        for _ in 0..<200 {
            if await session.closed { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("已撤销提示但仍未关闭会话")
    }

    @MainActor func test已提交提示的迟到关闭不能断开后续认证() {
        let old = TerminalTabView.AuthPromptData(name: "", instruction: "", prompts: [], prefillPassword: false)
        var current: TerminalTabView.AuthPromptData? = old
        let binding = Binding(get: { current }, set: { current = $0 })
        let dismiss = TerminalTabView.promptDismissal(old, current: binding) { XCTFail("不应断开") }
        current = nil
        dismiss()
        let next = TerminalTabView.AuthPromptData(name: "", instruction: "", prompts: [], prefillPassword: false)
        current = next
        dismiss()
        XCTAssertEqual(current?.id, next.id)
    }

    func test关闭观察器允许已排队数据并否决迟到探针() async {
        let marker = Data("ready".utf8)
        let forbidden = Data("late-probe".utf8)
        var goodContinuation: AsyncStream<Data>.Continuation!
        let goodStream = AsyncStream<Data> { goodContinuation = $0 }
        goodContinuation.yield(marker)
        goodContinuation.yield(Data("queued-before-close".utf8))
        goodContinuation.finish()
        let good = await observeTerminalOutput(goodStream, marker: marker, forbidden: forbidden,
                                               onMarker: {})
        XCTAssertTrue(good.valid, "关闭前排队的普通输出应允许消费")

        var badContinuation: AsyncStream<Data>.Continuation!
        let badStream = AsyncStream<Data> { badContinuation = $0 }
        let sawMarker = expectation(description: "观察者已看到正常标记")
        let observer = Task {
            await observeTerminalOutput(badStream, marker: marker, forbidden: forbidden,
                                        onMarker: { sawMarker.fulfill() })
        }
        badContinuation.yield(marker)
        await fulfillment(of: [sawMarker], timeout: 2)
        // 模拟 close 后仍接受数据的错误源；拆块也必须被同一个判据否决。
        badContinuation.yield(Data("late-".utf8))
        badContinuation.yield(Data("probe".utf8))
        badContinuation.finish()
        let bad = await observer.value
        XCTAssertFalse(bad.valid, "若观察者在正常标记处退出，此负对照会失败")
        XCTAssertNotNil(bad.output.range(of: forbidden))
    }

    @MainActor func test取消已挂接重连会话并忽略旧会话迟到事件() async throws {
        // 使用真实本地句柄代替网络尝试；同一 MainActor 回合内取消，不访问重连设置或真实主机。
        for authenticating in [false, true] {
            let store = SessionStore()
            let config = SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)
            store.newSession(config)
            for _ in 0..<200 {
                if !store.tabItems.isEmpty { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let item = try XCTUnwrap(store.tabItems.first)
            let slot = try XCTUnwrap(item.panes.first)
            let cancelled = try XCTUnwrap(slot.session)
            defer { Task { await cancelled.close() } }
            // 立即重试入口同步进入 connecting；紧接着取消，调度任务还未取得 MainActor。
            store.retryReconnectNow(slotID: slot.id)
            if authenticating { store.markReconnectingAuth(cancelled) }
            XCTAssertNotNil(store.reconnectStates[slot.id])
            store.cancelReconnect(slotID: slot.id)
            XCTAssertNil(store.tabItems.first?.panes.first?.session)
            XCTAssertNil(store.reconnectStates[slot.id])
            for _ in 0..<200 {
                if await cancelled.closed { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let didClose = await cancelled.closed
            XCTAssertTrue(didClose, "只清槽不关闭句柄会在这里失败")

            // 原槽重新连上另一会话，再消费旧会话的迟到成功、终态和认证提示。
            store.connectPane(tabID: item.id, slotID: slot.id, config: config)
            for _ in 0..<200 {
                if store.tabItems.first?.panes.first?.session != nil { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let replacement = try XCTUnwrap(store.tabItems.first?.panes.first?.session)
            defer { Task { await replacement.close() } }
            store.markConnected(cancelled)
            store.markClosed(cancelled)
            store.markReconnectingAuth(cancelled)
            XCTAssertFalse(store.handleSessionClosed(cancelled, reason: "error", code: 3002,
                                                      message: "迟到失败"))
            store.endPaneSession(cancelled)
            XCTAssertEqual(store.tabItems.first?.panes.first?.session?.id, replacement.id)
            XCTAssertNil(store.sessionStates[cancelled.id], "旧事件不得重建已注销的状态")
            XCTAssertEqual(store.sessionStates[replacement.id], .connecting)
            let replacementClosed = await replacement.closed
            XCTAssertFalse(replacementClosed, "旧事件不得关闭新连接")
            await replacement.close()
            store.endPaneSession(replacement)
        }
    }

    func test两种协议多选含失效文件时桥接返回所有失败项() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let valid = root.appendingPathComponent("ok.txt")
        try Data("test".utf8).write(to: valid)
        let missing = ["missing-a.txt", "missing-b.txt"]
        let session = try TerminalSession(config: SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil))
        await session.start()
        for send in [session.zmodemSendBridge, session.trzszSendBridge] {
            for prefix in [[], [valid.path]] {
                let paths = prefix + missing.map { root.appendingPathComponent($0).path }
                XCTAssertThrowsError(try send(paths)) { error in
                    for name in missing {
                        XCTAssertTrue(String(describing: error).contains(name))
                    }
                }
            }
        }
        await session.close()
    }

    func test注册前立即输出及快速退出不会丢打开事件首块或终态() async throws {
        // 非交互 shell 不加载个人启动脚本，路径和环境均显式给定。
        var config = SessionConfigSwift(kind: "local", command: "/bin/sh", ssh: nil)
        config.args = ["-c", "printf 'first-block\\n'; /usr/bin/seq 1 2000; exit 7"]
        config.env = [["TERM", "xterm-256color"]]
        let session = try TerminalSession(config: config)
        // 给立即退出的子进程留下先于 start() 的窗口；session_opened 本身同步产生。
        try await Task.sleep(nanoseconds: 200_000_000)
        await session.start()
        await session.start() // 幂等，不应重新注册并破坏有序任务链。
        // 再留出订阅前积压窗口。
        try await Task.sleep(nanoseconds: 50_000_000)
        let events = await session.subscribeEvents()
        let data = await session.subscribeData()
        let didClose = expectation(description: "自然终态可补投")
        let dataDrained = expectation(description: "数据末行已消费")
        let eventConsumer = Task { () -> [ScEvent] in
            var received: [ScEvent] = []
            for await event in events {
                received.append(event)
                if event.type == "session_closed" {
                    didClose.fulfill()
                    // 与界面收口一致，终态一到就清理；不能因此丢掉另一条链上的尾块。
                    await session.close()
                }
            }
            return received
        }
        let dataConsumer = Task { () -> Data in
            var received = Data()
            var sawEnd = false
            for await chunk in data {
                received.append(chunk)
                let text = String(decoding: received, as: UTF8.self)
                    .replacingOccurrences(of: "\r", with: "")
                if !sawEnd, text.contains("\n2000\n") {
                    sawEnd = true
                    dataDrained.fulfill()
                }
            }
            return received
        }
        await fulfillment(of: [didClose, dataDrained], timeout: 5)
        // 自然终态早于旁路订阅：新订阅必须立即结束，不能永久挂起。
        let sideStreams = [await session.subscribeSftpEvents(), await session.subscribeXferEvents(),
                           await session.subscribeTunnelEvents(), await session.subscribeTelemetryEvents()]
        let sideFinished = expectation(description: "迟订阅旁路也终止")
        sideFinished.expectedFulfillmentCount = sideStreams.count
        let sideConsumers = sideStreams.map { stream in
            Task {
                for await _ in stream {}
                sideFinished.fulfill()
            }
        }
        await fulfillment(of: [sideFinished], timeout: 2)
        // 数据末行和自然终态分别确认，不能把跨流的终态当作数据排空屏障。
        await session.close()
        let receivedEvents = await eventConsumer.value
        let receivedData = await dataConsumer.value
        for consumer in sideConsumers { await consumer.value }
        XCTAssertEqual(receivedEvents.map(\.type).filter { $0 == "session_opened" }.count, 1)
        XCTAssertEqual(receivedEvents.map(\.type).filter { $0 == "session_closed" }.count, 1)
        let lines = String(decoding: receivedData, as: UTF8.self).split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.first.map(String.init), "first-block")
        let numbers = lines.dropFirst().compactMap { Int($0) }
        XCTAssertTrue(numbers == Array(1...2000), "首块、尾块或块序不符，数字行数：\(numbers.count)")
    }

    func test主动关闭后才启动及订阅所有流均可结束() async throws {
        let config = SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil)
        let session = try TerminalSession(config: config)
        await session.close()
        await session.start()
        await session.close()
        let streams = [await session.subscribeEvents(), await session.subscribeSftpEvents(),
                       await session.subscribeXferEvents(), await session.subscribeTunnelEvents(),
                       await session.subscribeTelemetryEvents()]
        let finished = expectation(description: "主动关闭后的订阅均结束")
        finished.expectedFulfillmentCount = streams.count + 1
        let observers = streams.map { stream in
            Task {
                for await _ in stream { XCTFail("主动关闭后不得补投事件") }
                finished.fulfill()
            }
        }
        let data = await session.subscribeData()
        let dataObserver = Task {
            for await _ in data { XCTFail("主动关闭后不得补投数据") }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        for observer in observers { observer.cancel() }
        dataObserver.cancel()
    }

    // MARK: - 第 11 批 R03 / R06

    @MainActor func test重连提示可见时重连卡片让位且结束后恢复显示() async throws {
        let store = SessionStore()
        store.newSession(SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil))
        for _ in 0..<200 {
            if store.tabItems.first?.panes.first?.session != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let slot = try XCTUnwrap(store.tabItems.first?.panes.first)
        let session = try XCTUnwrap(slot.session)
        defer { Task { await session.close() } }
        store.retryReconnectNow(slotID: slot.id)
        store.markReconnectingAuth(session)
        let phase = try XCTUnwrap(store.reconnectStates[slot.id])
        XCTAssertEqual(phase, .authenticating(attempt: 1))

        // 提示实际可见：重连卡片不展示，但槽位级重连状态原样保留。
        XCTAssertFalse(MainWindowView.showsReconnectOverlay(promptVisible: true, phase: phase))
        XCTAssertEqual(store.reconnectStates[slot.id], .authenticating(attempt: 1),
                       "卡片让位不得改动槽位重连状态")
        XCTAssertEqual(store.tabItems.first?.panes.first?.id, slot.id, "槽位层级保留")
        XCTAssertNotNil(store.tabItems.first?.panes.first?.session, "提示期间不得断开连接")

        // 提示结束：重连状态展示恢复；取消重连后不再显示。
        XCTAssertTrue(MainWindowView.showsReconnectOverlay(promptVisible: false, phase: phase))
        store.cancelReconnect(slotID: slot.id)
        XCTAssertNil(store.reconnectStates[slot.id])
        XCTAssertFalse(MainWindowView.showsReconnectOverlay(promptVisible: false,
                                                            phase: store.reconnectStates[slot.id]))
        for _ in 0..<200 {
            if await session.closed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let didClose = await session.closed
        XCTAssertTrue(didClose)
    }

    @MainActor func test提示Esc仅消费当前标签聚焦窗格的最上层提示() {
        typealias Target = TerminalTabView.PromptKind
        // 正常目标：两提示共存时交互认证在上，先消费它。
        XCTAssertEqual(TerminalTabView.promptEscTarget(windowIsKey: true, isCurrentTab: true,
                                                       isFocusedPane: true, showsSftp: false,
                                                       higherLayerActive: false,
                                                       hasHostKeyPrompt: true, hasAuthPrompt: true), .auth)
        XCTAssertEqual(TerminalTabView.promptEscTarget(windowIsKey: true, isCurrentTab: true,
                                                       isFocusedPane: true, showsSftp: false,
                                                       higherLayerActive: false,
                                                       hasHostKeyPrompt: true, hasAuthPrompt: false), .hostKey)
        // 无提示、非有效窗口、隐藏标签/后台窗格、SFTP 页或更高层浮层：不消费，Esc 照常送到终端。
        let rejected: [(String, Bool, Bool, Bool, Bool, Bool, Bool, Bool)] = [
            ("无提示", true, true, true, false, false, false, false),
            ("非有效窗口", false, true, true, false, false, true, true),
            ("非当前标签", true, false, true, false, false, true, true),
            ("非聚焦窗格", true, true, false, false, false, true, true),
            ("SFTP 页", true, true, true, true, false, true, true),
            ("更高层浮层", true, true, true, false, true, true, true),
        ]
        for (name, windowIsKey, isCurrentTab, isFocusedPane, showsSftp, higher, host, auth) in rejected {
            let got: Target? = TerminalTabView.promptEscTarget(
                windowIsKey: windowIsKey, isCurrentTab: isCurrentTab, isFocusedPane: isFocusedPane,
                showsSftp: showsSftp, higherLayerActive: higher,
                hasHostKeyPrompt: host, hasAuthPrompt: auth)
            XCTAssertNil(got, name)
        }
    }

    @MainActor func test提示Esc消费后只走一次关闭路径且不误清其他提示() {
        let host = TerminalTabView.HostKeyPrompt(fingerprint: "", keyType: "", host: "", knownKind: "unknown")
        let auth = TerminalTabView.AuthPromptData(name: "", instruction: "", prompts: [], prefillPassword: false)
        var currentHost: TerminalTabView.HostKeyPrompt? = host
        var currentAuth: TerminalTabView.AuthPromptData? = auth
        var disconnects = 0
        let hostBinding = Binding(get: { currentHost }, set: { currentHost = $0 })
        let authBinding = Binding(get: { currentAuth }, set: { currentAuth = $0 })
        let cancelAuth = TerminalTabView.promptDismissal(auth, current: authBinding) { disconnects += 1 }

        XCTAssertEqual(TerminalTabView.promptEscTarget(windowIsKey: true, isCurrentTab: true,
                                                       isFocusedPane: true, showsSftp: false,
                                                       higherLayerActive: false, hasHostKeyPrompt: true,
                                                       hasAuthPrompt: currentAuth != nil), .auth)
        cancelAuth()
        XCTAssertNil(currentAuth, "提示状态切换后应清理当前提示")
        XCTAssertNotNil(currentHost, "关闭最上层提示不得误清主机确认")
        XCTAssertEqual(disconnects, 1)
        // 监听尚未拆除前迟到的第二次 Esc（或重复调用）不得再次断开。
        cancelAuth()
        XCTAssertEqual(disconnects, 1, "提示只允许消费一次")
        XCTAssertEqual(TerminalTabView.promptEscTarget(windowIsKey: true, isCurrentTab: true,
                                                       isFocusedPane: true, showsSftp: false,
                                                       higherLayerActive: false,
                                                       hasHostKeyPrompt: currentHost != nil,
                                                       hasAuthPrompt: currentAuth != nil), .hostKey)
        let rejectHost = TerminalTabView.promptDismissal(host, current: hostBinding) { disconnects += 1 }
        rejectHost()
        XCTAssertNil(currentHost)
        XCTAssertEqual(disconnects, 2)
        XCTAssertEqual(TerminalTabView.promptEscTarget(windowIsKey: true, isCurrentTab: true,
                                                       isFocusedPane: true, showsSftp: false,
                                                       higherLayerActive: false,
                                                       hasHostKeyPrompt: currentHost != nil,
                                                       hasAuthPrompt: currentAuth != nil), nil)
    }

    func test指纹展示去除重复算法前缀且保留完整内容() {
        XCTAssertEqual(TerminalTabView.displayFingerprint(keyType: "ssh-ed25519",
                                                          fingerprint: "SHA256:abc123"),
                       "ssh-ed25519 SHA256:abc123")
        XCTAssertEqual(TerminalTabView.displayFingerprint(keyType: "ssh-ed25519",
                                                          fingerprint: "abc123"),
                       "ssh-ed25519 SHA256:abc123")
        XCTAssertEqual(TerminalTabView.displayFingerprint(keyType: "",
                                                          fingerprint: "SHA256:abc123"),
                       "SHA256:abc123")
    }
}
