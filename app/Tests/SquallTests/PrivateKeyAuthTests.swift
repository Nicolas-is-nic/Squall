#if DEBUG
import XCTest
@testable import Squall

/// 离线验证私钥错误（2002–2004）的双语文案、单次提示与重连收口；
/// 仅用显式 /bin/cat 本地会话模拟句柄，SSH 配置为虚构且从不发起拨号或个人数据读取。
final class PrivateKeyAuthTests: XCTestCase {
    private var localConfig: SessionConfigSwift {
        SessionConfigSwift(kind: "local", command: "/bin/cat", env: [["TERM", "xterm-256color"]], ssh: nil)
    }

    private var fakeSSHConfig: SessionConfigSwift {
        SessionConfigSwift.sshAgent(host: "example.invalid", port: 22, username: "fixture")
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等待条件超时", file: file, line: line)
        throw NSError(domain: "PrivateKeyAuthTests", code: 1)
    }

    @MainActor
    private func waitClosed(_ session: TerminalSession,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if await session.closed { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("会话未在限时内关闭", file: file, line: line)
        throw NSError(domain: "PrivateKeyAuthTests", code: 2)
    }

    /// 创建真实本地 /bin/cat 句柄并注入虚构 SSH 重连配置；不触碰设置偏好或真实主机。
    @MainActor
    private func makePane(autoReconnect: Bool = true) async throws
        -> (store: SessionStore, tabID: UUID, slotID: UUID, session: TerminalSession) {
        let store = SessionStore()
        store.autoReconnectOverride = autoReconnect
        store.newSession(localConfig)
        try await waitUntil { store.tabItems.count == 1 }
        let item = try XCTUnwrap(store.tabItems.first)
        let slot = try XCTUnwrap(item.panes.first)
        let session = try XCTUnwrap(slot.session)
        store.setReconnectConfigForTesting(slotID: slot.id, config: fakeSSHConfig)
        store.markConnected(session)
        return (store, item.id, slot.id, session)
    }

    @MainActor
    private func toastBaseline() -> Set<UUID> {
        Set(ToastManager.shared.toasts.map(\.id))
    }

    @MainActor
    private func addedToasts(since baseline: Set<UUID>) -> [ToastMessage] {
        ToastManager.shared.toasts.filter { !baseline.contains($0.id) }
    }

    @MainActor
    private func clearAddedToasts(since baseline: Set<UUID>) {
        for toast in ToastManager.shared.toasts where !baseline.contains(toast.id) {
            ToastManager.shared.dismiss(toast.id)
        }
    }

    private func closedPayload(reason: String = "error", code: Int32,
                               message: String) -> [String: Any] {
        ["reason": reason, "code": NSNumber(value: code), "message": message]
    }

    /// 直接调用生产关闭事件处理入口，避免在测试中复写提示与转交逻辑。
    @MainActor
    private func deliverClosed(_ payload: [String: Any],
                               session: TerminalSession,
                               store: SessionStore?,
                               slotID: UUID?,
                               reconnectCardVisible: Bool = false,
                               onClose: () -> Void = {}) {
        TerminalTabView.handleSessionClosedEvent(
            session: session,
            payload: payload,
            store: store,
            slotID: slotID,
            reconnectCardVisiblyPresented: { _ in reconnectCardVisible },
            toasts: ToastManager.shared,
            onClose: onClose)
    }

    @MainActor
    private func assertPaneCanConnectManually(store: SessionStore, tabID: UUID,
                                              slotID: UUID) async throws {
        store.connectPane(tabID: tabID, slotID: slotID, config: localConfig)
        try await waitUntil { store.tabItems.first?.panes.first?.session != nil }
        let manual = try XCTUnwrap(store.tabItems.first?.panes.first?.session)
        XCTAssertEqual(store.tabItems.first?.panes.first?.id, slotID, "重试失败的槽位仍可手动重用")
        await manual.close()
        try await waitClosed(manual)
    }

    // MARK: - 文案

    func test私钥错误双语文案与错误码映射() {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }

        l10n.set("zh")
        XCTAssertEqual(L10n.privateKeyError(code: 2002), "私钥格式不受支持或文件已损坏")
        XCTAssertEqual(L10n.privateKeyError(code: 2003), "请输入私钥口令")
        XCTAssertEqual(L10n.privateKeyError(code: 2004), "私钥解密失败，请检查口令和文件")
        XCTAssertNil(L10n.privateKeyError(code: 2001))
        XCTAssertNil(L10n.privateKeyError(code: 1002))
        XCTAssertNil(L10n.privateKeyError(code: 3002))

        let rsa = "服务器不支持 RSA SHA-2 签名"
        XCTAssertEqual(L10n.sessionErrorText(code: 2001, message: rsa), L10n.t("ssh.error.rsaSha2"))
        XCTAssertNil(L10n.sessionErrorText(code: 2001, message: rsa + "。"))
        XCTAssertEqual(L10n.sessionErrorText(code: 2003, message: "核心原始详情不得展示"),
                       "请输入私钥口令", "按码翻译，不把原始详情或私钥内容带进提示")

        l10n.set("en")
        XCTAssertEqual(L10n.privateKeyError(code: 2002),
                       "The private key format is unsupported or the file is damaged.")
        XCTAssertEqual(L10n.privateKeyError(code: 2003), "Enter the private key passphrase.")
        XCTAssertEqual(L10n.privateKeyError(code: 2004),
                       "Could not decrypt the private key. Check the passphrase and file.")
        XCTAssertNil(L10n.privateKeyError(code: 2001))
        XCTAssertNil(L10n.sessionErrorText(code: 2001, message: rsa + "。"))

        for language in ["zh", "en"] {
            let zh = Set(L10n.allKeys(language: "zh"))
            let en = Set(L10n.allKeys(language: "en"))
            XCTAssertEqual(zh.symmetricDifference(en), [], "中英字典键不一致")
            let keys = Set(L10n.allKeys(language: language))
            for key in ["ssh.error.keyUnsupported", "ssh.error.keyPassphraseRequired",
                        "ssh.error.keyDecryptFailed", "ssh.error.rsaSha2", "ssh.error.closed"] {
                XCTAssertTrue(keys.contains(key), "缺少键 \(key) @\(language)")
            }
        }
    }

    // MARK: - 首连与重连提示收口

    @MainActor
    func test首连私钥错误按码双语提示一次停止重连并保留槽位可手动再连() async throws {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }

        let codes: [Int32] = [2002, 2003, 2004]
        for language in ["zh", "en"] {
            l10n.set(language)
            for code in codes {
                let expected = try XCTUnwrap(L10n.privateKeyError(code: code))
                let (store, tabID, slotID, session) = try await makePane()
                let baseline = toastBaseline()
                defer { clearAddedToasts(since: baseline) }

                deliverClosed(closedPayload(code: code, message: "核心原始详情不得展示"),
                              session: session, store: store, slotID: slotID)
                let added = addedToasts(since: baseline)
                XCTAssertEqual(added.map(\.text), [expected],
                               "\(language) \(code) 首连只提示一次具体错误")
                for toast in added {
                    guard case .error = toast.kind else {
                        XCTFail("私钥错误应以错误提示展示")
                        continue
                    }
                }
                XCTAssertEqual(store.tabItems.first?.panes.first?.id, slotID, "槽位保留")
                XCTAssertNil(store.tabItems.first?.panes.first?.session, "失败后回到引导页")
                let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
                XCTAssertNil(diagnostics.phase)
                XCTAssertNil(diagnostics.attempts)
                XCTAssertFalse(diagnostics.hasTask, "2002–2004 首连失败不得启动自动重连")
                try await waitClosed(session)

                try await assertPaneCanConnectManually(store: store, tabID: tabID, slotID: slotID)
            }
        }
    }

    @MainActor
    func test重连中私钥错误只提示一次清理状态不排下一次并可手动再连() async throws {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }

        let codes: [Int32] = [2002, 2003, 2004]
        for language in ["zh", "en"] {
            l10n.set(language)
            for code in codes {
                let expected = try XCTUnwrap(L10n.privateKeyError(code: code))
                let (store, tabID, slotID, session) = try await makePane()
                let baseline = toastBaseline()
                defer { clearAddedToasts(since: baseline) }

                // 同一 MainActor 回合内进入重连并消费关闭事件，重连任务尚未取得执行权。
                store.retryReconnectNow(slotID: slotID)
                store.markReconnectingAuth(session)
                let before = store.reconnectDiagnosticsForTesting(slotID: slotID)
                XCTAssertEqual(before.phase, .authenticating(attempt: 1))
                XCTAssertEqual(before.attempts, 1)
                XCTAssertTrue(before.hasTask)

                deliverClosed(closedPayload(code: code, message: "核心原始详情不得展示"),
                              session: session, store: store, slotID: slotID)
                let added = addedToasts(since: baseline)
                XCTAssertEqual(added.map(\.text), [expected],
                               "\(language) \(code) 重连中只提示一次具体错误")
                XCTAssertFalse(added.contains { $0.text == L10n.t("ssh.reconnect.failed") },
                               "已显示具体错误时不得叠加通用重连失败提示")
                let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
                XCTAssertNil(diagnostics.phase, "认证失败须停止重连覆盖层状态")
                XCTAssertNil(diagnostics.attempts, "尝试计数须清理")
                XCTAssertFalse(diagnostics.hasTask, "不得再安排下一次重连")
                XCTAssertNil(store.tabItems.first?.panes.first?.session)
                XCTAssertEqual(store.tabItems.first?.panes.first?.id, slotID)
                try await waitClosed(session)

                try await assertPaneCanConnectManually(store: store, tabID: tabID, slotID: slotID)
            }
        }
    }

    // MARK: - 对照组

    @MainActor
    func test首连对照组保留普通错误与网络断开的重连和通知() async throws {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")

        let scenarios: [(payload: [String: Any], expectedToast: String?, cardVisible: Bool)] = [
            (closedPayload(code: 1002, message: "其他连接失败"), "其他连接失败", false),
            (closedPayload(code: 3002, message: "连接超时"), "连接超时", false),
            (closedPayload(reason: "peer_closed", code: 0, message: ""), L10n.t("ssh.error.closed"), false),
            (closedPayload(reason: "peer_closed", code: 0, message: ""), nil, true),
        ]

        for scenario in scenarios {
            let (store, _, slotID, session) = try await makePane()
            let baseline = toastBaseline()
            defer { clearAddedToasts(since: baseline) }

            var onCloseCalls = 0
            deliverClosed(scenario.payload, session: session, store: store, slotID: slotID,
                          reconnectCardVisible: scenario.cardVisible,
                          onClose: { onCloseCalls += 1 })
            let added = addedToasts(since: baseline)
            if let expected = scenario.expectedToast {
                XCTAssertEqual(added.map(\.text), [expected])
            } else {
                XCTAssertTrue(added.isEmpty, "重连卡片实际可见时省略通用断开提示")
            }
            XCTAssertEqual(onCloseCalls, 0, "有 store 时由槽位收口，不回调 onClose")

            let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
            XCTAssertEqual(diagnostics.attempts, 1, "非认证错误首连应进入自动重连")
            XCTAssertTrue(diagnostics.hasTask)
            let phase = try XCTUnwrap(diagnostics.phase)
            if case .waiting(let attempt, _) = phase {
                XCTAssertEqual(attempt, 1)
            } else {
                XCTFail("应进入等待重试相位")
            }

            store.cancelReconnect(slotID: slotID)
            let cleared = store.reconnectDiagnosticsForTesting(slotID: slotID)
            XCTAssertNil(cleared.phase)
            XCTAssertNil(cleared.attempts)
            XCTAssertFalse(cleared.hasTask)
            try await waitClosed(session)
        }
    }

    @MainActor
    func test重连中对照组保留自动续接与2001原有提示() async throws {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")

        // 其他 1002：重连中失败仍按原退避续接。
        do {
            let (store, _, slotID, session) = try await makePane()
            let baseline = toastBaseline()
            defer { clearAddedToasts(since: baseline) }

            store.retryReconnectNow(slotID: slotID)
            store.markReconnectingAuth(session)
            deliverClosed(closedPayload(code: 1002, message: "其他连接失败"),
                          session: session, store: store, slotID: slotID)
            XCTAssertEqual(addedToasts(since: baseline).map(\.text), ["其他连接失败"])
            let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
            let phase = try XCTUnwrap(diagnostics.phase)
            if case .waiting(let attempt, _) = phase {
                XCTAssertEqual(attempt, 2, "其他 1002 保持原重试推进")
            } else {
                XCTFail("其他 1002 应继续等待下一次重连")
            }
            XCTAssertEqual(diagnostics.attempts, 2)
            XCTAssertTrue(diagnostics.hasTask)
            store.cancelReconnect(slotID: slotID)
            try await waitClosed(session)
        }

        // 2001 精确 RSA 提示：只显示 RSA 文案，不叠加通用重连失败。
        do {
            let (store, _, slotID, session) = try await makePane()
            let baseline = toastBaseline()
            defer { clearAddedToasts(since: baseline) }

            store.retryReconnectNow(slotID: slotID)
            deliverClosed(closedPayload(code: 2001, message: "服务器不支持 RSA SHA-2 签名"),
                          session: session, store: store, slotID: slotID)
            XCTAssertEqual(addedToasts(since: baseline).map(\.text), [L10n.t("ssh.error.rsaSha2")])
            let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
            XCTAssertNil(diagnostics.phase)
            XCTAssertNil(diagnostics.attempts)
            XCTAssertFalse(diagnostics.hasTask)
            try await waitClosed(session)
        }

        // 2001 非 RSA 原文：保留原有详情提示与通用重连失败提示。
        do {
            let (store, _, slotID, session) = try await makePane()
            let baseline = toastBaseline()
            defer { clearAddedToasts(since: baseline) }

            store.retryReconnectNow(slotID: slotID)
            deliverClosed(closedPayload(code: 2001, message: "认证失败"),
                          session: session, store: store, slotID: slotID)
            XCTAssertEqual(addedToasts(since: baseline).map(\.text),
                           ["认证失败", L10n.t("ssh.reconnect.failed")])
            let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
            XCTAssertNil(diagnostics.phase)
            XCTAssertNil(diagnostics.attempts)
            XCTAssertFalse(diagnostics.hasTask)
            try await waitClosed(session)
        }
    }

    @MainActor
    func test正常退出码与私钥码相同不按认证失败提示或重试() async throws {
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "normal", code: 2002))
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "normal", code: 2003))
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "normal", code: 2004))
        XCTAssertTrue(SessionStore.isAuthFailureEvent(reason: "error", code: 2002))
        XCTAssertTrue(SessionStore.isAuthFailureEvent(reason: "peer_closed", code: 2003))
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "error", code: 1002))

        let (store, _, slotID, session) = try await makePane()
        let baseline = toastBaseline()
        defer { clearAddedToasts(since: baseline) }

        deliverClosed(closedPayload(reason: "normal", code: 2002,
                                    message: "私钥格式不受支持或文件已损坏"),
                      session: session, store: store, slotID: slotID)
        XCTAssertTrue(addedToasts(since: baseline).isEmpty,
                      "normal 退出码不得解释为私钥错误提示")
        let diagnostics = store.reconnectDiagnosticsForTesting(slotID: slotID)
        XCTAssertNil(diagnostics.phase)
        XCTAssertNil(diagnostics.attempts)
        XCTAssertFalse(diagnostics.hasTask)
        XCTAssertNil(store.tabItems.first?.panes.first?.session)
        try await waitClosed(session)
    }
}
#endif
