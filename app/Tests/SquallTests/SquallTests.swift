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
        var config = SessionConfigSwift(kind: "local", command: "/bin/sh", ssh: nil)
        // 非交互命令循环，不读取个人 shell 启动文件；仅执行本测试发送的固定命令。
        config.args = ["-c", "while IFS= read -r line; do eval \"$line\"; done"]
        let session = try TerminalSession(config: config)
        await session.start()

        let stream = await session.subscribeData()
        let got = expectation(description: "收到回显 marker")
        let finished = expectation(description: "观察者消费到流终止")

        let lateMarker = Data("squall-after-close-probe".utf8)
        // 消费到流结束，不能在见到首个标记后退出或提前取消观察者。
        let consumer = Task {
            let observation = await observeTerminalOutput(stream, marker: Data("\nsquall-e2e-marker".utf8),
                                                           forbidden: lateMarker, onMarker: { got.fulfill() })
            finished.fulfill()
            return observation
        }

        // 等订阅建立后再写入，避免数据在订阅前被丢弃
        try await Task.sleep(nanoseconds: 300_000_000)
        try await session.write(Data("echo squall-e2e-marker\n".utf8))

        await fulfillment(of: [got], timeout: 10)
        await session.close()
        // 不把关闭前已排进 AsyncStream 的块误判成迟到数据；探针只在 close 返回后发送。
        try await session.write(Data("echo squall-after-close-probe\n".utf8))
        await fulfillment(of: [finished], timeout: 2)
        consumer.cancel() // 仅在关流观察期限结束后兜底，避免失败路径挂住测试进程。
        let observation = await consumer.value
        XCTAssertTrue(observation.valid, "观察器收到了关闭后探针：\(observation.output)")
    }
    /// 回归（1.3.2）：输出块必须按到达顺序进入会话 actor，逐块投递不得乱序。
    /// 输出约 108 KB，至少跨 13 个读泵块（8192 字节一块），能放大紧邻两块互换的概率
    func test本地会话输出按序到达() async throws {
        let session = try TerminalSession(config: SessionConfigSwift.local(shell: "/bin/zsh"))
        await session.start()
        let stream = await session.subscribeData()

        // 结束标记须锚定行首：pty 会回显命令行，其中同样含标记文本，不能当结束信号
        let endMarker = Data("\nsquall-e2e-end".utf8)
        let done = expectation(description: "收到结束标记")

        // 单消费者把收到的块按到达顺序拼进缓冲，直到出现结束标记
        let consumer = Task { () -> Data in
            var received = Data()
            for await chunk in stream {
                received.append(chunk)
                if received.range(of: endMarker) != nil {
                    done.fulfill()
                    break
                }
            }
            return received
        }

        // 等订阅建立后再写入，避免数据在订阅前被丢弃。
        // 先 echo 一个换行：zsh 可能 preexec 发标题序列后紧接命令输出，保证首个数字从新行开始
        try await Task.sleep(nanoseconds: 300_000_000)
        try await session.write(Data("echo; seq 1 20000; echo squall-e2e-end\n".utf8))

        await fulfillment(of: [done], timeout: 20)
        consumer.cancel()
        // 先关会话再取结果：超时路径上关流才会让消费 Task 退出 for await，不至于挂住
        await session.close()
        let received = await consumer.value

        let text = String(data: received, encoding: .utf8) ?? ""
        // 只保留能解析为整数的行：zsh 提示符与命令回显行会被自然过滤。
        // 按 isNewline 切分：Swift 把 \r\n 当单个 Character，用 "\n" 作分隔符切不开
        let numbers = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .compactMap { Int($0) }
        let expected = Array(1...20000)
        let firstDiff = (0..<min(numbers.count, expected.count)).first { numbers[$0] != expected[$0] }
        // 两万元素的数组若用 XCTAssertEqual 会把两个完整数组打进失败信息，这里只报长度与首处差异
        var diffText = "无"
        if let i = firstDiff {
            diffText = "下标 \(i)，实际 \(numbers[i])，期望 \(expected[i])"
        }
        XCTAssertTrue(numbers == expected, "整数行数 \(numbers.count)，期望 \(expected.count)；第一处不相等：\(diffText)")
    }
    /// 回归：会话自行结束（本地 shell 退出，对应远端 exit）的断线路径。
    /// 既有两例都由测试调用 close() 收尾，没有覆盖「不经 close、由 session_closed 收口」：
    /// Swift 侧应置 closed、把 session_closed 投给订阅者，且之后 close() 仍然安全。
    func test本地会话自行退出只收一条session_closed且close幂等() async throws {
        let session = try TerminalSession(config: SessionConfigSwift.local(shell: "/bin/sh"))
        await session.start()
        let events = await session.subscribeEvents()
        let data = await session.subscribeData()

        let gotClosed = expectation(description: "收到 session_closed")
        let dataFinished = expectation(description: "close 后数据流结束")

        // 单消费者收到流结束为止，返回期间的全部控制事件
        let eventConsumer = Task { () -> [ScEvent] in
            var received: [ScEvent] = []
            var seenClosed = false
            for await event in events {
                received.append(event)
                if event.type == "session_closed", !seenClosed {
                    seenClosed = true
                    gotClosed.fulfill()
                }
            }
            return received
        }
        let dataConsumer = Task {
            for await _ in data {}
            dataFinished.fulfill()
        }

        // 等订阅与回调泵就绪后再写入，与上面两例一致
        try await Task.sleep(nanoseconds: 300_000_000)
        try await session.write(Data("exit 7\n".utf8))
        await fulfillment(of: [gotClosed], timeout: 10)

        // 断开通知由核心 emit_closed_once 保证只发一次：关流前留 0.5 秒观察窗
        try await Task.sleep(nanoseconds: 500_000_000)
        // 自行断开后 close() 仍须安全：连调两次（幂等），并由它结束仍在订阅的数据流
        await session.close()
        await session.close()
        let received = await eventConsumer.value
        await fulfillment(of: [dataFinished], timeout: 2)
        // closed 之后的写入是静默空操作，不应抛错
        try await session.write(Data("echo after-closed\n".utf8))
        dataConsumer.cancel()

        let closedEvents = received.filter { $0.type == "session_closed" }
        XCTAssertEqual(closedEvents.count, 1, "session_closed 应只到一条，实际 \(closedEvents.count) 条")
        guard let payload = closedEvents.first?.payload else { return }
        // 本地 PTY 子进程退出走核心 run_pump 的 EOF 分支：reason 为 peer_closed、code 为 0，不带子进程退出码。
        // SSH 远端 exit 才是 normal 加退出码（契约 2）；本层起不了 SSH 服务器，这里只固化本地行为
        XCTAssertEqual(payload["reason"] as? String, "peer_closed")
        XCTAssertEqual(payload["code"] as? Int, 0)
    }
    func testssh配置编码形状匹配rust契约() throws {
        let cfg = SessionConfigSwift.ssh(host: "h", port: 2222, username: "u", password: "pw")
        let data = try JSONEncoder().encode(cfg)
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains(#""Password":{"password":"pw"}"#), "外部标签形态：\(json)")
        XCTAssertTrue(json.contains(#""ssh_ready_timeout""#), "超时字段：\(json)")
    }



    // MARK: 1.3.0 条目二：RECENT 真实化

    func testRECENT排序_连接时间倒序且nil排后() {
        let none = Bookmark(title: "从未连", host: "c", username: "u", authKind: "password")
        let old = Bookmark(title: "旧", host: "a", username: "u", authKind: "password",
                           lastConnectedAt: Date(timeIntervalSince1970: 1000))
        let recent = Bookmark(title: "新", host: "b", username: "u", authKind: "password",
                              lastConnectedAt: Date(timeIntervalSince1970: 2000))
        // 输入乱序 + 含 nil，验证倒序与 nil 垫底
        let sorted = BookmarkStore.recentSorted([none, old, recent])
        XCTAssertEqual(sorted.map(\.title), ["新", "旧", "从未连"])
        XCTAssertEqual(BookmarkStore.recentSorted([none, old, recent], limit: 2).count, 2, "limit 截断生效")
    }

    func test书签lastConnectedAt编解码往返() throws {
        let date = Date(timeIntervalSince1970: 1731600000)
        let bm = Bookmark(title: "t", host: "h", username: "u", authKind: "password",
                          lastConnectedAt: date)
        let decoded = try JSONDecoder().decode(Bookmark.self, from: JSONEncoder().encode(bm))
        XCTAssertEqual(decoded.lastConnectedAt, date)
        // nil 往返（旧导出文件不含该字段同构）
        let bare = Bookmark(title: "t", host: "h", username: "u", authKind: "password")
        let decodedBare = try JSONDecoder().decode(Bookmark.self, from: JSONEncoder().encode(bare))
        XCTAssertNil(decodedBare.lastConnectedAt)
    }

    @MainActor func test导入语义_新增还原连接时间更新保留本机() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-test-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = BookmarkStore(directory: dir)

        // 已有本机书签（today 连接过）：导入同键条目带旧连接时间 → 更新分支保留本机值
        let today = Date()
        let mine = Bookmark(title: "本机", host: "same", username: "u", authKind: "password",
                            lastConnectedAt: today)
        try store.save(mine, password: "")
        // 新增条目：导入连接时间应还原
        let importedAt = Date(timeIntervalSince1970: 1600000000)
        let json = """
        {"version":1,"bookmarks":[
          {"id":"\(UUID().uuidString)","title":"导入机","host":"other","port":22,
           "username":"u","authKind":"password","lastConnectedAt":\(importedAt.timeIntervalSince1970)},
          {"id":"\(mine.id.uuidString)","title":"改名","host":"same","port":22,
           "username":"u","authKind":"password","lastConnectedAt":100}
        ]}
        """
        _ = try store.importMerge(decryptedJson: json)
        let imported = store.bookmarks.first { $0.host == "other" }
        XCTAssertEqual(imported?.lastConnectedAt?.timeIntervalSince1970 ?? -1,
                       importedAt.timeIntervalSince1970, accuracy: 1, "新增条目还原导入连接时间")
        let updated = store.bookmarks.first { $0.host == "same" }
        XCTAssertEqual(updated?.lastConnectedAt?.timeIntervalSince1970 ?? -1,
                       today.timeIntervalSince1970, accuracy: 1, "更新条目保留本机连接时间")
        // 导出含字段
        let exported = store.exportPayload().json
        XCTAssertTrue(exported.contains("lastConnectedAt"), "导出载荷应含 lastConnectedAt")
    }

    // MARK: 1.3.0 条目四：快速命令 GRDB 迁移

    @MainActor func test快速命令GRDB迁移与文件夹归宿() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-test-\(UUID().uuidString)").path
        defer {
            try? FileManager.default.removeItem(atPath: dir)
            UserDefaults.standard.removeObject(forKey: "quickCommands")
        }
        // 预置旧 UserDefaults 数据（1.2.0 前的三字段结构）
        let legacy: [[String: String]] = [
            ["id": UUID().uuidString, "name": "旧命令", "command": "uptime"],
            ["id": UUID().uuidString, "name": "旧命令2", "command": "w"],
        ]
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: legacy),
                                  forKey: "quickCommands")

        let bookmarks = BookmarkStore(directory: dir)
        let store = QuickCommandStore()
        store.attach(database: bookmarks.database)
        XCTAssertEqual(store.commands.count, 2, "旧数据应无损迁移两条")
        XCTAssertEqual(store.commands.first?.appendNL, true, "迁移默认带回车")
        XCTAssertNil(store.commands.first?.folderId, "迁移落根级")
        XCTAssertNil(UserDefaults.standard.data(forKey: "quickCommands"), "迁移后旧键应清除")

        // 文件夹 CRUD：子命令随删回根级（评审 P1-5）
        store.addFolder("运维")
        guard let folder = store.folders.first else { return XCTFail("文件夹应写入") }
        store.add(name: "磁盘", command: "df -h", folderId: folder.id)
        XCTAssertEqual(store.commands.first { $0.name == "磁盘" }?.folderId, folder.id)
        store.removeFolder(folder)
        XCTAssertNil(store.commands.first { $0.name == "磁盘" }?.folderId, "删文件夹后子命令应回根级")
        XCTAssertTrue(store.folders.isEmpty)
        XCTAssertEqual(store.commands.count, 3, "删文件夹不级联删命令")
    }

    // MARK: 1.3.1：文件夹下拉显示名消歧

    func test文件夹下拉同名消歧() {
        let a = QuickCommandFolder(name: "测试")
        let b = QuickCommandFolder(name: "运维")
        let c = QuickCommandFolder(name: "测试")
        let entries = QuickFolderLabels.make(for: [a, b, c], root: "根级")
        XCTAssertEqual(entries.map(\.label), ["根级", "测试", "运维", "测试 (2)"], "同名第 2 个起追加序号")
        XCTAssertNil(entries[0].id, "根级映射 nil")
        XCTAssertEqual(entries[1].id, a.id)
        XCTAssertEqual(entries[3].id, c.id, "同名条目各自映射到真实 id，不串")
        // 全是唯一名时保持原名
        let uniq = QuickFolderLabels.make(for: [a, b], root: "根级")
        XCTAssertEqual(uniq.map(\.label), ["根级", "测试", "运维"])
    }
}
