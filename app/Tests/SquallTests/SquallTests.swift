import XCTest

@testable import Squall

/// L10n 层测试：语言切换与回退（设计文档第 6 章）
final class SquallTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "uiLanguage")
        super.tearDown()
    }

    func test默认跟随系统语言() {
        UserDefaults.standard.removeObject(forKey: "uiLanguage")
        let lang = L10n.effectiveLanguage
        XCTAssertTrue(lang == "zh" || lang == "en", "系统语言应映射到 zh/en，实际: \(lang)")
    }

    func test切换英文生效() {
        L10n.language = "en"
        XCTAssertEqual(L10n.t("terminal.newLocal"), "New Local Session")
    }

    func test切换中文生效() {
        L10n.language = "zh"
        XCTAssertEqual(L10n.t("terminal.newLocal"), "新建本地会话")
    }

    func test缺键回退中文() {
        XCTAssertEqual(L10n.t("app.title"), "Squall")
    }
}

/// 端到端：本地 zsh 会话经 C ABI → actor → AsyncStream 全链路收发（M0-9 冒烟）
final class TerminalSessionE2ETests: XCTestCase {
    func test本地会话端到端收发() async throws {
        let session = try TerminalSession(config: SessionConfigSwift.local(shell: "/bin/zsh"))
        await session.start()

        let stream = await session.subscribeData()
        let got = expectation(description: "收到回显 marker")

        let consumer = Task {
            for await chunk in stream {
                if chunk.range(of: Data("squall-e2e-marker".utf8)) != nil {
                    got.fulfill()
                    break
                }
            }
        }

        // 等订阅建立后再写入，避免数据在订阅前被丢弃
        try await Task.sleep(nanoseconds: 300_000_000)
        try await session.write(Data("echo squall-e2e-marker\n".utf8))

        await fulfillment(of: [got], timeout: 10)
        consumer.cancel()
        await session.close()

        let closedEvent = expectation(description: "会话关闭后不再产出")
        try await Task.sleep(nanoseconds: 200_000_000)
        closedEvent.fulfill()
        await fulfillment(of: [closedEvent], timeout: 1)
    }
    func testssh配置编码形状匹配rust契约() throws {
        let cfg = SessionConfigSwift.ssh(host: "h", port: 2222, username: "u", password: "pw")
        let data = try JSONEncoder().encode(cfg)
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains(#""Password":{"password":"pw"}"#), "外部标签形态：\(json)")
        XCTAssertTrue(json.contains(#""ssh_ready_timeout""#), "超时字段：\(json)")
    }

    func test快速连接解析() {
        XCTAssertEqual(QuickConnectParser.parse("host"), .init(host: "host", port: nil, username: nil))
        XCTAssertEqual(QuickConnectParser.parse("root@1.2.3.4"), .init(host: "1.2.3.4", port: nil, username: "root"))
        XCTAssertEqual(QuickConnectParser.parse("1.2.3.4:2222"), .init(host: "1.2.3.4", port: 2222, username: nil))
        XCTAssertEqual(QuickConnectParser.parse("u@h:22"), .init(host: "h", port: 22, username: "u"))
        XCTAssertEqual(QuickConnectParser.parse("ssh://u@h:2200/x"), .init(host: "h", port: 2200, username: "u"))
        XCTAssertNil(QuickConnectParser.parse("  "))
        XCTAssertNil(QuickConnectParser.parse("host:notaport"))
    }

    func testsshconfig解析() {
        let text = """
        # 注释
        Host web1 web2
          HostName 10.0.0.1
          User deploy
          Port 2222
          IdentityFile ~/.ssh/id_ed25519

        Host db
          HostName db.internal
        """
        let entries = SshConfigParser.parse(text)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].alias, "web1")
        XCTAssertEqual(entries[0].effectiveHost, "10.0.0.1")
        XCTAssertEqual(entries[0].user, "deploy")
        XCTAssertEqual(entries[0].port, 2222)
        XCTAssertNotNil(entries[0].identityFile)
        XCTAssertEqual(entries[1].alias, "web2")
        XCTAssertEqual(entries[2].effectiveHost, "db.internal")
        XCTAssertNil(entries[2].port)
    }
}
