import XCTest

@testable import Squall

/// macOS 本地终端字符环境专项测试。
/// 本地工厂用例只读取 `terminalType` 设置，其余不读写用户偏好、数据或凭据；
/// 不修改父进程环境；PTY 用例只运行 `/bin/zsh -f -c` 固定脚本。
final class LocalTerminalLocaleTests: XCTestCase {
    private let utf8Locale = "en_US.UTF-8"
    private let ptyTerm = "xterm-256color"
    private let marker = "SQUALL_LOCALE_RESULT"
    private let endMarker = "SQUALL_LOCALE_RESULT_END"

    // MARK: - A1 配置矩阵与编码

    func test本地环境配置矩阵及JSON编码() throws {
        let term = "screen-256color"
        let appendCases: [(String, [String: String])] = [
            ("三项均缺失", [:]),
            ("三项均为空", ["LC_ALL": "", "LC_CTYPE": "", "LANG": ""]),
            ("缺失与空值混合", ["LC_CTYPE": "", "LANG": ""]),
            ("仅无关环境变量", ["LC_TIME": "zh_CN.UTF-8", "PATH": "/usr/bin:/bin"]),
        ]
        for (name, processEnvironment) in appendCases {
            let env = SessionConfigSwift.localEnvironment(
                processEnvironment: processEnvironment, term: term)
            let expected = [["TERM", term], ["LC_CTYPE", utf8Locale]]
            XCTAssertEqual(env, expected, "\(name) 时仅应追加一次 LC_CTYPE")
            try assertEncodedEnv(env, expected: expected)
        }

        let preserveCases: [(String, [String: String])] = [
            ("仅 LANG 为 UTF-8", ["LANG": "zh_CN.UTF-8"]),
            ("仅 LC_CTYPE 为 UTF-8", ["LC_CTYPE": "UTF-8"]),
            ("仅 LC_ALL 为 UTF-8", ["LC_ALL": utf8Locale]),
            ("高优先级为空但 LANG 非空", ["LC_ALL": "", "LC_CTYPE": "", "LANG": "zh_CN.UTF-8"]),
            ("显式 LANG=C", ["LANG": "C"]),
            ("显式 LC_CTYPE=C", ["LC_CTYPE": "C"]),
            ("显式 LC_ALL=POSIX", ["LC_ALL": "POSIX"]),
            ("多项冲突值", ["LC_ALL": "POSIX", "LC_CTYPE": "UTF-8", "LANG": "zh_CN.UTF-8"]),
        ]
        for (name, processEnvironment) in preserveCases {
            let env = SessionConfigSwift.localEnvironment(
                processEnvironment: processEnvironment, term: term)
            let expected = [["TERM", term]]
            XCTAssertEqual(env, expected, "\(name) 时应只下发 TERM，不追加也不改写")
            try assertEncodedEnv(env, expected: expected)
        }
    }

    func test本地工厂使用同一规则并保留shell与TERM() throws {
        let configuredTerm = UserDefaults.standard.string(forKey: "terminalType") ?? "xterm-256color"
        let factory = SessionConfigSwift.local(shell: "/bin/zsh")
        XCTAssertEqual(factory.kind, "local")
        XCTAssertEqual(factory.command, "/bin/zsh")
        XCTAssertEqual(factory.args, [])
        XCTAssertNil(factory.ssh)

        let processEnvironment = ProcessInfo.processInfo.environment
        let localeEmpty = ["LC_ALL", "LC_CTYPE", "LANG"].allSatisfy {
            (processEnvironment[$0] ?? "").isEmpty
        }
        let expected = localeEmpty
            ? [["TERM", configuredTerm], ["LC_CTYPE", utf8Locale]]
            : [["TERM", configuredTerm]]
        XCTAssertEqual(factory.env, expected, "本地工厂应按进程三项字符环境决定是否补 LC_CTYPE")
        try assertEncodedEnv(factory.env, expected: expected)
    }

    func testSSH配置编码不新增字符环境变量() throws {
        let passwordConfig = SessionConfigSwift.ssh(
            host: "example.invalid", port: 22, username: "u", password: "pw")
        let agentConfig = SessionConfigSwift.sshAgent(
            host: "example.invalid", port: 22, username: "u")
        for config in [passwordConfig, agentConfig] {
            let data = try JSONEncoder().encode(config)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let env = try XCTUnwrap(object["env"] as? [[String]])
            XCTAssertEqual(env, [], "SSH 配置不应新增环境变量")
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("LC_CTYPE"))
        }
    }

    // MARK: - A2 本地 PTY 对照

    func test本地PTYZsh字符环境对照() async throws {
        // 控制组在子进程中清空三项，避免构建机自身 UTF-8 环境掩盖失败。
        let clearedEnv: [[String]] = [
            ["TERM", ptyTerm],
            ["LC_ALL", ""],
            ["LC_CTYPE", ""],
            ["LANG", ""],
        ]
        // 补值组把生产配置合并进子进程清空环境，避免重复键。
        let patchedEnv = mergeEnv(
            clearedEnv,
            SessionConfigSwift.localEnvironment(processEnvironment: [:], term: ptyTerm))

        let control = try await runLocaleProbe(environment: clearedEnv)
        let patched = try await runLocaleProbe(environment: patchedEnv)

        let controlExpected = "\(marker)|charmap=US-ASCII|len=6|LC_ALL=|LC_CTYPE=|LANG=|TERM=\(ptyTerm)|\(endMarker)"
        XCTAssertEqual(control.trimmingCharacters(in: .newlines), controlExpected,
                       "未补值组应落回 C/US-ASCII，中文按 6 字节计数")
        let patchedExpected = "\(marker)|charmap=UTF-8|len=2|LC_ALL=|LC_CTYPE=\(utf8Locale)|LANG=|TERM=\(ptyTerm)|\(endMarker)"
        XCTAssertEqual(patched.trimmingCharacters(in: .newlines), patchedExpected,
                       "补值组应处于 UTF-8，中文按 2 个字符计数")
    }

    // MARK: - 辅助

    /// 按环境键覆盖合并，避免配置中出现重复键。
    private func mergeEnv(_ base: [[String]], _ overrides: [[String]]) -> [[String]] {
        var merged = base
        for pair in overrides {
            if let index = merged.firstIndex(where: { $0.first == pair.first }) {
                merged[index] = pair
            } else {
                merged.append(pair)
            }
        }
        return merged
    }

    /// 编码后核对 env 为期望二维数组，且每项为字符串对、无重复键、无其他环境数据。
    private func assertEncodedEnv(_ env: [[String]], expected: [[String]],
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        let config = SessionConfigSwift(kind: "local", command: "/bin/zsh", env: env, ssh: nil)
        let data = try JSONEncoder().encode(config)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
        let encoded = try XCTUnwrap(object["env"] as? [[String]], file: file, line: line)
        XCTAssertEqual(encoded, expected, file: file, line: line)
        XCTAssertTrue(encoded.allSatisfy { $0.count == 2 }, "env 每项应为字符串对",
                      file: file, line: line)
        let keys = encoded.compactMap { $0.first }
        XCTAssertEqual(Set(keys).count, keys.count, "env 不应有重复键", file: file, line: line)
        XCTAssertTrue(Set(keys).isSubset(of: ["TERM", "LC_CTYPE"]),
                      "env 不应包含其他环境数据", file: file, line: line)
    }

    /// 通过独立 PTY 启动非交互 zsh，等到结尾标记后关闭会话并返回完整输出。
    private func runLocaleProbe(environment: [[String]]) async throws -> String {
        let marker = self.marker
        let endMarker = self.endMarker
        var config = SessionConfigSwift(kind: "local", command: "/bin/zsh", ssh: nil)
        config.args = ["-f", "-c", """
        x='你好'
        print -r -- "\(marker)|charmap=$(/usr/bin/locale charmap)|len=${#x}|LC_ALL=${LC_ALL-__unset__}|LC_CTYPE=${LC_CTYPE-__unset__}|LANG=${LANG-__unset__}|TERM=${TERM-__unset__}|\(endMarker)"
        """]
        config.env = environment

        let session = try TerminalSession(config: config)
        await session.start()
        let stream = await session.subscribeData()

        let gotEnd = expectation(description: "收到 zsh 字符环境整行结果")
        let consumer = Task { () -> String in
            var received = Data()
            for await chunk in stream {
                received.append(chunk)
                if String(decoding: received, as: UTF8.self).contains(endMarker) {
                    gotEnd.fulfill()
                    break
                }
            }
            return String(decoding: received, as: UTF8.self)
        }

        await fulfillment(of: [gotEnd], timeout: 10)
        await session.close()
        consumer.cancel()
        return await consumer.value
    }
}
