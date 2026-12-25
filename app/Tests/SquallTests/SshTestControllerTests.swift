#if DEBUG
import Foundation
import XCTest
@testable import Squall

/// 2.2.0 SSH 连接测试控制器：用可注入传输替身验证生命周期、提示匹配、失败与回收（不拨号、不接触个人数据）。
final class SshTestControllerTests: XCTestCase {

    private let settings = SshTestSettingsSnapshot(
        sshReadyTimeoutMs: 5000, keepaliveIntervalMs: 10000, keepaliveCountMax: 3,
        terminalType: "xterm-256color", enableGlobalProxy: false, defaultProxy: "")

    private func snapshot(existing: Bool = false, host: String = "target.example",
                          port: String = "22", kind: String = "password",
                          password: String = "pw", passwordEdited: Bool = false,
                          passphrase: String = "", passphraseEdited: Bool = false,
                          draftID: UUID = UUID(), keyPath: String = "") -> SshTestDraftSnapshot {
        SshTestDraftSnapshot(
            draftID: draftID, isExistingBookmark: existing,
            originalAuthKind: kind, host: host, portText: port, username: "alice",
            authKind: kind, password: password, keyPath: keyPath, passphrase: passphrase,
            passwordEdited: passwordEdited, passphraseEdited: passphraseEdited,
            hopSlots: [], proxy: nil, keepaliveSeconds: nil)
    }

    @MainActor
    private func waitUntil(_ timeoutMs: Int = 2000,
                           _ predicate: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<(timeoutMs / 5) {
            if await predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("等待条件超时")
    }

    private func sleepBrief(_ ms: Int = 40) async {
        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
    }

    private func isConnecting(_ state: SshTestState) -> Bool {
        if case .connecting = state { return true }
        return false
    }

    @MainActor
    func test真实桥接早到的代理配置错误关闭后可复用请求号() async throws {
        let id = UUID().uuidString
        let config = #"{"kind":"ssh","ssh":{"host":"127.0.0.1","username":"fixture","auth":{"Password":{"password":""}},"proxy":"http://user:fixture-marker@127.0.0.1:1"}}"#
        for _ in 0..<3 {
            let request = SshTestCRequest(requestId: id)
            try await request.start(configJson: config)
            let received = expectation(description: "收到独立测试终态")
            let consumer = Task { () -> [ScEvent] in
                var results: [ScEvent] = []
                for await event in request.events where event.type == "ssh_test_result" {
                    results.append(event)
                    received.fulfill()
                }
                return results
            }
            await fulfillment(of: [received], timeout: 3)
            await request.close()
            await request.close()
            let results = await consumer.value
            XCTAssertEqual(results.count, 1)
            let event = try XCTUnwrap(results.first)
            XCTAssertEqual(event.ver, 5)
            XCTAssertEqual(event.payload["request_id"] as? String, id)
            XCTAssertFalse(String(describing: event.payload).contains("fixture-marker"))
            let diagnostic = try XCTUnwrap(SshTestDiagnostic.parse(event.payload["diagnostic"]))
            XCTAssertEqual(diagnostic.role, "proxy")
            XCTAssertEqual(diagnostic.stage, "config")
            XCTAssertEqual(diagnostic.code, 1002)
        }
    }
    // MARK: - 成功与提示

    @MainActor
    func test成功流程进度主机确认多轮认证零问题与耗时相加() async throws {
        var transports: [FakeSshTestTransport] = []
        var now: UInt64 = 0
        let controller = SshTestController(
            transportFactory: { requestId in
                let fake = FakeSshTestTransport(requestId: requestId)
                transports.append(fake)
                return fake
            },
            clock: {
                defer { now += 12_000_000 }
                return now
            })

        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        XCTAssertTrue(controller.isBusy)
        await waitUntil {
            let snap = transports.first?.snapshot()
            return snap?.startCount == 1 && controller.state == .connecting(nil)
        }
        let fake = transports[0]
        let requestId = fake.requestId
        let snap = fake.snapshot()
        let cfg = try JSONDecoder().decode(SessionConfigSwift.self, from: Data(snap.configs[0].utf8))
        XCTAssertEqual(cfg.ssh?.host, "target.example")
        XCTAssertEqual(cfg.ssh?.port, 22)
        XCTAssertEqual(cfg.ssh?.username, "alice")
        XCTAssertNil(cfg.ssh?.knownHostsPath)
        guard case .password(let pw) = cfg.ssh?.auth else { return XCTFail("密码认证") }
        XCTAssertEqual(pw, "pw")

        // 阶段进度（含跳数与主机）
        fake.emit("ssh_test_progress", ["request_id": requestId, "role": "hop", "hop_index": 1,
                                        "host": "jump.example", "port": 22, "stage": "handshake"])
        await waitUntil {
            if case .connecting(let progress) = controller.state {
                return progress?.node.stage == "handshake" && progress?.node.hopIndex == 1
            }
            return false
        }

        // 非本请求事件忽略
        fake.emit("ssh_test_progress", ["request_id": "foreign", "role": "target", "stage": "auth"])
        fake.emit("ssh_test_result", ["request_id": "foreign", "ok": true, "elapsed_ms": 1])
        await sleepBrief()
        XCTAssertTrue(controller.isBusy, "非本请求事件不得结束测试")

        // 主机确认：仅本次信任；旧重复提示无效
        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 1, "role": "hop",
                                      "hop_index": 1, "host": "jump.example", "port": 22,
                                      "key_type": "ssh-ed25519", "fingerprint": "SHA256:first",
                                      "known_kind": "unknown"])
        await waitUntil {
            if case .hostKey(let prompt, _) = controller.state { return prompt.promptId == 1 }
            return false
        }
        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 1, "role": "hop",
                                      "hop_index": 1, "host": "jump.example", "port": 22,
                                      "key_type": "ssh-ed25519", "fingerprint": "SHA256:duplicate",
                                      "known_kind": "changed"])
        await sleepBrief()
        if case .hostKey(let prompt, _) = controller.state {
            XCTAssertEqual(prompt.fingerprint, "SHA256:first", "重复 prompt_id 不覆盖当前提示")
        } else {
            XCTFail("应保持当前主机确认提示")
        }

        controller.confirmHostKey(accept: true)
        await waitUntil {
            let snap = fake.snapshot()
            return snap.confirmCalls.count == 1 && !controller.promptActionInFlight && self.isConnecting(controller.state)
        }
        let confirmCalls = fake.snapshot().confirmCalls
        XCTAssertEqual(confirmCalls, [FakeSshTestTransport.ConfirmCall(promptId: 1, accept: true)])

        // 多问题验证码：错误数量与旧 prompt_id 均不调用核心
        fake.emit("auth_prompt", ["request_id": requestId, "prompt_id": 2, "role": "target",
                                  "host": "target.example", "port": 22, "name": "OTP",
                                  "instruction": "Enter code",
                                  "prompts": [["prompt": "Code", "echo": false],
                                              ["prompt": "Backup", "echo": true]]])
        await waitUntil {
            if case .auth(let prompt, _) = controller.state { return prompt.promptId == 2 }
            return false
        }
        controller.submitAuth(promptId: 2, responses: ["only-one"])
        controller.submitAuth(promptId: 1, responses: ["a", "b"])
        await sleepBrief()
        let earlyAnswers = fake.snapshot().answerCalls
        XCTAssertTrue(earlyAnswers.isEmpty, "数量不符/过期提示不得调用核心")
        if case .auth(let prompt, _) = controller.state {
            XCTAssertEqual(prompt.promptId, 2, "错误提交不消费当前提示")
        } else {
            XCTFail("提示应保留")
        }

        controller.submitAuth(promptId: 2, responses: ["123456", "backup"])
        await waitUntil {
            let snap = fake.snapshot()
            return snap.answerCalls.count == 1 && !controller.promptActionInFlight && self.isConnecting(controller.state)
        }
        let answerCalls = fake.snapshot().answerCalls
        XCTAssertEqual(answerCalls, [FakeSshTestTransport.AnswerCall(promptId: 2, responses: ["123456", "backup"])])
        controller.submitAuth(promptId: 2, responses: ["123456", "backup"])
        await sleepBrief()
        let afterDuplicate = fake.snapshot().answerCalls
        XCTAssertEqual(afterDuplicate.count, 1, "重复提交无效")

        // 零问题下一轮：空数组有效；旧轮次提示不复活
        fake.emit("auth_prompt", ["request_id": requestId, "prompt_id": 3, "role": "target",
                                  "host": "target.example", "port": 22, "name": "No Questions",
                                  "instruction": "", "prompts": []])
        await waitUntil {
            if case .auth(let prompt, _) = controller.state { return prompt.promptId == 3 }
            return false
        }
        if case .auth(let prompt, _) = controller.state {
            XCTAssertTrue(prompt.items.isEmpty)
        }
        controller.submitAuth(promptId: 3, responses: [])
        await waitUntil {
            let snap = fake.snapshot()
            return snap.answerCalls.count == 2 && !controller.promptActionInFlight
        }
        let zeroCalls = fake.snapshot().answerCalls
        XCTAssertEqual(zeroCalls.last, FakeSshTestTransport.AnswerCall(promptId: 3, responses: []))
        fake.emit("auth_prompt", ["request_id": requestId, "prompt_id": 2, "role": "target",
                                  "name": "Old", "instruction": "", "prompts": []])
        await sleepBrief()
        if case .auth = controller.state { XCTFail("旧轮次提示不得复活") }

        // 成功结果：核心耗时 + 客户端准备耗时（12ms）相加；重复结果忽略
        fake.emit("ssh_test_result", ["request_id": requestId, "ok": true, "elapsed_ms": 345])
        await waitUntil { controller.state == .succeeded(elapsedMs: 357) }
        await waitUntil { fake.snapshot().closeCount >= 1 }
        XCTAssertFalse(controller.isBusy)
        fake.emit("ssh_test_result", ["request_id": requestId, "ok": true, "elapsed_ms": 999])
        await sleepBrief()
        XCTAssertEqual(controller.state, .succeeded(elapsedMs: 357))

        // 重新测试：新请求标识；运行中重复发起被忽略
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil {
            let snap = transports.last?.snapshot()
            return transports.count == 2 && snap?.startCount == 1
        }
        XCTAssertNotEqual(transports[1].requestId, requestId)
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await sleepBrief()
        XCTAssertEqual(transports.count, 2, "连点只发起一次")

        // 旧请求迟到事件不得影响新表单/新请求
        fake.emit("ssh_test_progress", ["request_id": requestId, "role": "target", "stage": "auth"])
        fake.emit("ssh_test_result", ["request_id": requestId, "ok": false,
                                      "diagnostic": ["code": 2001, "kind": "auth_failed", "stage": "auth"]])
        await sleepBrief()
        XCTAssertTrue(isConnecting(controller.state), "旧请求结果不覆盖新请求")

        // 停止：唯一结果已停止，关闭请求，迟到结果忽略；随后可重置并再测
        let second = transports[1]
        controller.stop()
        XCTAssertEqual(controller.state, .cancelled)
        await waitUntil { second.snapshot().closeCount >= 1 }
        second.emit("ssh_test_result", ["request_id": second.requestId, "ok": true, "elapsed_ms": 10])
        await sleepBrief()
        XCTAssertEqual(controller.state, .cancelled)
        controller.reset()
        XCTAssertEqual(controller.state, .idle)
    }

    @MainActor
    func test主机指纹拒绝与失败诊断只结算一次() async throws {
        var fake: FakeSshTestTransport!
        let controller = SshTestController(transportFactory: { id in
            fake = FakeSshTestTransport(requestId: id)
            return fake
        }, clock: { 0 })
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil { fake.snapshot().startCount == 1 }
        let requestId = fake.requestId

        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 7, "role": "target",
                                      "host": "target.example", "port": 22,
                                      "key_type": "ssh-ed25519", "fingerprint": "SHA256:changed",
                                      "known_kind": "conflict"])
        await waitUntil {
            if case .hostKey(let prompt, _) = controller.state { return prompt.promptId == 7 }
            return false
        }
        controller.confirmHostKey(accept: false)
        await waitUntil { fake.snapshot().confirmCalls.count == 1 }
        let confirmCalls = fake.snapshot().confirmCalls
        XCTAssertEqual(confirmCalls, [FakeSshTestTransport.ConfirmCall(promptId: 7, accept: false)])

        fake.emit("ssh_test_result", ["request_id": requestId, "ok": false,
                                      "diagnostic": ["code": 2001, "kind": "host_key", "role": "target",
                                                     "host": "target.example", "port": 22,
                                                     "stage": "host_key", "known_kind": "conflict",
                                                     "rejected": true]])
        await waitUntil {
            if case .failed(let diag) = controller.state {
                return diag.kind == "host_key" && diag.knownKind == "conflict" && diag.rejected == true
            }
            return false
        }
        await waitUntil { fake.snapshot().closeCount >= 1 }
        XCTAssertFalse(controller.isBusy)
        fake.emit("ssh_test_result", ["request_id": requestId, "ok": true, "elapsed_ms": 1])
        await sleepBrief()
        if case .failed(let diag) = controller.state {
            XCTAssertEqual(diag.kind, "host_key", "重复结果不覆盖首次终态")
        } else {
            XCTFail("失败结果应保留")
        }
    }

    @MainActor
    func test凭据加载等待与失败不拨号且主动输入优先() async throws {
        var transports: [FakeSshTestTransport] = []
        var credential: TestCredentialRead = .loading
        let controller = SshTestController(transportFactory: { requestId in
            let fake = FakeSshTestTransport(requestId: requestId)
            transports.append(fake)
            return fake
        }, clock: { 0 })
        let draftID = UUID()
        let existing = snapshot(existing: true, password: "", draftID: draftID)
        controller.start(snapshot: existing, records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in credential })
        await waitUntil {
            transports.count == 1 && controller.state == .preparing(.credentials)
        }
        await sleepBrief(120)
        let loadingStarts = transports[0].snapshot().startCount
        XCTAssertEqual(loadingStarts, 0, "凭据加载中禁止拨号")

        credential = .failed(code: 7002)
        await waitUntil {
            if case .failed(let diag) = controller.state {
                return diag.kind == "credential_read" && diag.code == 7002 && diag.role == "target"
            }
            return false
        }
        let failedStarts = transports[0].snapshot().startCount
        XCTAssertEqual(failedStarts, 0, "读取失败禁止以空值拨号")
        await waitUntil { transports[0].snapshot().closeCount >= 1 }
        controller.reset()

        // 用户主动输入后使用表单值，不受旧读取失败影响
        let edited = snapshot(existing: true, password: "typed-password",
                              passwordEdited: true, draftID: draftID)
        controller.start(snapshot: edited, records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in credential })
        await waitUntil {
            transports.count == 2 && transports[1].snapshot().startCount == 1
        }
        let cfgText = transports[1].snapshot().configs[0]
        let cfg = try JSONDecoder().decode(SessionConfigSwift.self, from: Data(cfgText.utf8))
        guard case .password(let pw) = cfg.ssh?.auth else { return XCTFail("密码认证") }
        XCTAssertEqual(pw, "typed-password")
        controller.stop()
    }

    @MainActor
    func test本地配置校验失败不拨号() async throws {
        let fake = FakeSshTestTransport(requestId: "unused")
        let controller = SshTestController(transportFactory: { _ in fake }, clock: { 0 })
        controller.start(snapshot: snapshot(port: "99999"), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil {
            if case .failed(let diag) = controller.state {
                return diag.kind == "invalid_config" && diag.code == 1001 && diag.local == .invalidPort
            }
            return false
        }
        let localFailStarts = fake.snapshot().startCount
        XCTAssertEqual(localFailStarts, 0, "本地校验失败不调用核心测试")
        await waitUntil { fake.snapshot().closeCount >= 1 }
        XCTAssertFalse(controller.isBusy)

        controller.reset()
        controller.start(snapshot: snapshot(host: "   "), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil {
            if case .failed(let diag) = controller.state { return diag.local == .missingHost }
            return false
        }
        let missingHostStarts = fake.snapshot().startCount
        XCTAssertEqual(missingHostStarts, 0)
    }

    @MainActor
    func test提交失败不消费当前提示且可重试() async throws {
        var fake: FakeSshTestTransport!
        let controller = SshTestController(transportFactory: { id in
            fake = FakeSshTestTransport(requestId: id)
            return fake
        }, clock: { 0 })
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil { fake.snapshot().startCount == 1 }
        let requestId = fake.requestId

        fake.setConfirmError(ScErrorFfi(code: 1004, message: "过期"))
        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 1, "role": "target",
                                      "host": "h", "port": 22, "key_type": "ssh-ed25519",
                                      "fingerprint": "SHA256:f", "known_kind": "unknown"])
        await waitUntil {
            if case .hostKey = controller.state { return true }
            return false
        }
        controller.confirmHostKey(accept: true)
        await waitUntil {
            let snap = fake.snapshot()
            return snap.confirmCalls.count == 1 && !controller.promptActionInFlight
        }
        await sleepBrief()
        if case .hostKey(let prompt, _) = controller.state {
            XCTAssertEqual(prompt.promptId, 1, "应答失败不消费当前提示")
        } else {
            XCTFail("提示应保留")
        }
        fake.setConfirmError(nil)
        controller.confirmHostKey(accept: true)
        await waitUntil {
            let snap = fake.snapshot()
            return snap.confirmCalls.count == 2 && self.isConnecting(controller.state)
        }

        fake.setAnswerError(ScErrorFfi(code: 1004, message: "旧轮次"))
        fake.emit("auth_prompt", ["request_id": requestId, "prompt_id": 2, "role": "target",
                                  "host": "h", "port": 22, "name": "OTP", "instruction": "",
                                  "prompts": [["prompt": "Code", "echo": false]]])
        await waitUntil {
            if case .auth(let prompt, _) = controller.state { return prompt.promptId == 2 }
            return false
        }
        controller.submitAuth(promptId: 2, responses: ["a"])
        await waitUntil {
            let snap = fake.snapshot()
            return snap.answerCalls.count == 1 && !controller.promptActionInFlight
        }
        await sleepBrief()
        if case .auth(let prompt, _) = controller.state {
            XCTAssertEqual(prompt.promptId, 2)
        } else {
            XCTFail("回答失败应保留当前提示")
        }
        fake.setAnswerError(nil)
        controller.submitAuth(promptId: 2, responses: ["a"])
        await waitUntil {
            let snap = fake.snapshot()
            return snap.answerCalls.count == 2 && self.isConnecting(controller.state)
        }
        controller.stop()
    }

    @MainActor
    func test开始失败与重置忽略迟到事件() async throws {
        let failedFake = FakeSshTestTransport(requestId: "unused")
        failedFake.setStartError(ScErrorFfi(code: 1002, message: "非法配置"))
        let failedController = SshTestController(transportFactory: { _ in failedFake }, clock: { 0 })
        failedController.start(snapshot: snapshot(), records: [], settings: settings,
                               homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil {
            if case .failed(let diag) = failedController.state {
                return diag.code == 1002 && diag.kind == "invalid_config" && diag.role == "target"
            }
            return false
        }
        XCTAssertFalse(failedController.isBusy)
        await waitUntil { failedFake.snapshot().closeCount >= 1 }

        // 重置/编辑：立即取消并清空结果，旧结果不得写回
        var fake: FakeSshTestTransport!
        let controller = SshTestController(transportFactory: { id in
            fake = FakeSshTestTransport(requestId: id)
            return fake
        }, clock: { 0 })
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil { fake.snapshot().startCount == 1 }
        let requestId = fake.requestId
        controller.reset()
        XCTAssertEqual(controller.state, .idle)
        await waitUntil { fake.snapshot().closeCount >= 1 }
        fake.emit("ssh_test_result", ["request_id": requestId, "ok": true, "elapsed_ms": 10])
        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 1, "role": "target",
                                      "host": "h", "port": 22, "key_type": "k",
                                      "fingerprint": "f", "known_kind": "unknown"])
        await sleepBrief()
        XCTAssertEqual(controller.state, .idle, "修改参数/重置后旧提示与结果不得更新表单")
    }

    @MainActor
    func test无效结果无诊断回退与其他载荷被忽略() async throws {
        var fake: FakeSshTestTransport!
        let controller = SshTestController(transportFactory: { id in
            fake = FakeSshTestTransport(requestId: id)
            return fake
        }, clock: { 0 })
        controller.start(snapshot: snapshot(), records: [], settings: settings,
                         homeDirectory: "/tmp", credentialReader: { _ in .missing })
        await waitUntil { fake.snapshot().startCount == 1 }
        let requestId = fake.requestId

        fake.emit("unknown_type", ["request_id": requestId])
        fake.emit("ssh_test_progress", ["request_id": requestId, "role": "target"]) // 无 stage
        fake.emit("host_key_prompt", ["request_id": requestId, "prompt_id": 0,
                                      "host": "h", "fingerprint": "f"])
        await sleepBrief()
        XCTAssertTrue(isConnecting(controller.state), "无效/未知事件不破坏连接状态")

        fake.emit("ssh_test_result", ["request_id": requestId, "ok": false])
        await waitUntil {
            if case .failed(let diag) = controller.state {
                return diag.kind == "other" && diag.code == 0 && diag.role == nil && diag.stage == nil
            }
            return false
        }
        let text = SshTestDiagnosticFormatter.text(
            for: SshTestDiagnostic.genericResultFailure())
        XCTAssertEqual(text.title, L10n.t("ssh.test.failed.title"))
        XCTAssertNil(text.node)
    }
}

// MARK: - 可注入传输替身（仅测试；同步状态用串行队列保护）

private final class FakeSshTestTransport: SshTestTransport, @unchecked Sendable {
    struct ConfirmCall: Equatable, Sendable {
        let promptId: UInt64
        let accept: Bool
    }
    struct AnswerCall: Equatable, Sendable {
        let promptId: UInt64
        let responses: [String]
    }
    struct Snapshot: Sendable {
        let requestId: String
        let startCount: Int
        let configs: [String]
        let confirmCalls: [ConfirmCall]
        let answerCalls: [AnswerCall]
        let closeCount: Int
    }

    let requestId: String
    nonisolated let events: AsyncStream<ScEvent>
    private let continuation: AsyncStream<ScEvent>.Continuation
    private let queue = DispatchQueue(label: "squall.test.fake-ssh-test")
    private var state = State()

    private struct State {
        var startCount = 0
        var configs: [String] = []
        var confirmCalls: [ConfirmCall] = []
        var answerCalls: [AnswerCall] = []
        var closeCount = 0
        var startError: ScErrorFfi?
        var confirmError: ScErrorFfi?
        var answerError: ScErrorFfi?
    }

    init(requestId: String) {
        self.requestId = requestId
        var cont: AsyncStream<ScEvent>.Continuation!
        self.events = AsyncStream<ScEvent> { cont = $0 }
        self.continuation = cont
    }

    private func read<T>(_ body: (State) -> T) -> T {
        queue.sync { body(state) }
    }

    private func update<T>(_ body: (inout State) -> T) -> T {
        queue.sync { body(&state) }
    }

    func snapshot() -> Snapshot {
        read { state in
            Snapshot(requestId: requestId, startCount: state.startCount,
                     configs: state.configs, confirmCalls: state.confirmCalls,
                     answerCalls: state.answerCalls, closeCount: state.closeCount)
        }
    }

    func setStartError(_ error: ScErrorFfi?) { update { $0.startError = error } }
    func setConfirmError(_ error: ScErrorFfi?) { update { $0.confirmError = error } }
    func setAnswerError(_ error: ScErrorFfi?) { update { $0.answerError = error } }

    func emit(_ type: String, _ payload: [String: Any]) {
        continuation.yield(ScEvent(ver: 5, type: type, payload: payload))
    }

    func start(configJson: String) async throws {
        let error: ScErrorFfi? = update { state in
            state.startCount += 1
            state.configs.append(configJson)
            return state.startError
        }
        if let error { throw error }
    }

    func confirmHostKey(promptId: UInt64, accept: Bool) async throws {
        let error: ScErrorFfi? = update { state in
            state.confirmCalls.append(ConfirmCall(promptId: promptId, accept: accept))
            return state.confirmError
        }
        if let error { throw error }
    }

    func answer(promptId: UInt64, responses: [String]) async throws {
        let error: ScErrorFfi? = update { state in
            state.answerCalls.append(AnswerCall(promptId: promptId, responses: responses))
            return state.answerError
        }
        if let error { throw error }
    }

    func close() async {
        update { $0.closeCount += 1 }
        continuation.finish()
    }
}
#endif
