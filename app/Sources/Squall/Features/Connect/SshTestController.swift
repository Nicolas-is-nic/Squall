import Combine
import Foundation

// MARK: - SSH 连接测试控制器（表单唯一活动请求）

enum SshTestPreparationStep: Equatable, Sendable {
    case config
    case credentials
    case key
}

enum SshTestState: Equatable {
    case idle
    case preparing(SshTestPreparationStep)
    case connecting(SshTestProgress?)
    case hostKey(SshTestHostKeyPrompt, progress: SshTestProgress?)
    case auth(SshTestAuthPrompt, progress: SshTestProgress?)
    case succeeded(elapsedMs: Int)
    case failed(SshTestDiagnostic)
    case cancelled

    var isRunning: Bool {
        switch self {
        case .preparing, .connecting, .hostKey, .auth:
            return true
        case .idle, .succeeded, .failed, .cancelled:
            return false
        }
    }
}

/// 单次表单测试生命周期：登记唯一请求、准备配置、消费测试事件、等待提示并回收。
/// 结果只接受当前请求标识与当前表单修订匹配的事件；停止/切换/编辑后旧事件全部失效。
@MainActor
final class SshTestController: ObservableObject {
    typealias CredentialReader = @MainActor (UUID) -> TestCredentialRead
    typealias TransportFactory = (String) -> any SshTestTransport

    @Published private(set) var state: SshTestState = .idle
    @Published private(set) var promptActionInFlight = false

    private let transportFactory: TransportFactory
    private let clock: () -> UInt64

    /// 当前有效令牌：每次发起/停止/结束递增，旧请求事件和异步回调按令牌丢弃。
    private var token = 0
    private var activeRequestId: String?
    private var activeTransport: (any SshTestTransport)?
    private var prepareTask: Task<Void, Never>?
    private var consumerTask: Task<Void, Never>?
    private var clickTime: UInt64 = 0
    private var prepareElapsedMs = 0
    private var lastProgress: SshTestProgress?
    /// 已展示/处理过的最大提示号：旧轮次与重复提示不得重新打开等待或影响新提示。
    private var lastPromptId: UInt64 = 0

    init(transportFactory: @escaping TransportFactory = { SshTestCRequest(requestId: $0) },
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.transportFactory = transportFactory
        self.clock = clock
    }

    var isBusy: Bool { state.isRunning }

    var hasPendingPrompt: Bool {
        switch state {
        case .hostKey, .auth: return true
        default: return false
        }
    }

    /// 发起一次测试；运行中重复点击/重复调用不会启动第二个请求。
    func start(snapshot: SshTestDraftSnapshot,
               records: [SshTestHostRecord],
               settings: SshTestSettingsSnapshot,
               homeDirectory: String,
               credentialReader: @escaping CredentialReader) {
        guard !state.isRunning else { return }
        token &+= 1
        let myToken = token
        let requestId = UUID().uuidString
        let transport = transportFactory(requestId)

        activeRequestId = requestId
        activeTransport = transport
        promptActionInFlight = false
        lastProgress = nil
        lastPromptId = 0
        prepareElapsedMs = 0
        clickTime = clock()
        state = .preparing(.config)

        let events = transport.events
        consumerTask = Task { [weak self] in
            for await event in events {
                if Task.isCancelled { break }
                guard let self else { break }
                self.handle(event: event, token: myToken, requestId: requestId)
            }
        }
        prepareTask = Task { [weak self] in
            await self?.prepare(token: myToken, requestId: requestId, transport: transport,
                                snapshot: snapshot, records: records, settings: settings,
                                homeDirectory: homeDirectory, credentialReader: credentialReader)
        }
    }

    /// 用户显式停止（含取消验证码）：先确定唯一结果，再唤醒/关闭在途请求。
    func stop() {
        guard state.isRunning else { return }
        invalidateActive()
        state = .cancelled
    }

    /// 修改连接参数、切换草稿或关闭表单：静默取消并清空结果。
    func reset() {
        invalidateActive()
        state = .idle
    }

    /// 主机密钥确认仅本次信任或拒绝；只消费当前提示一次。
    func confirmHostKey(accept: Bool) {
        guard case .hostKey(let prompt, let progress) = state,
              !promptActionInFlight,
              prompt.requestId == activeRequestId,
              prompt.promptId == lastPromptId,
              let transport = activeTransport
        else { return }
        let myToken = token
        let promptId = prompt.promptId
        promptActionInFlight = true
        Task { [weak self] in
            do {
                try await transport.confirmHostKey(promptId: promptId, accept: accept)
                guard let self, self.token == myToken,
                      self.activeRequestId == prompt.requestId else { return }
                self.promptActionInFlight = false
                if case .hostKey(let current, _) = self.state, current.promptId == promptId {
                    self.state = .connecting(self.lastProgress ?? progress)
                }
            } catch {
                guard let self, self.token == myToken else { return }
                // 过期/重复应答不消费当前提示；保留提示等待用户重试或停止。
                self.promptActionInFlight = false
            }
        }
    }

    /// 提交当前验证码提示的回答；数量不符、旧轮次、重复提交均不调用核心。
    func submitAuth(promptId: UInt64, responses: [String]) {
        guard case .auth(let prompt, let progress) = state,
              !promptActionInFlight,
              prompt.requestId == activeRequestId,
              prompt.promptId == promptId,
              prompt.promptId == lastPromptId,
              responses.count == prompt.items.count,
              let transport = activeTransport
        else { return }
        let myToken = token
        let requestId = prompt.requestId
        promptActionInFlight = true
        Task { [weak self] in
            do {
                try await transport.answer(promptId: promptId, responses: responses)
                guard let self, self.token == myToken,
                      self.activeRequestId == requestId else { return }
                self.promptActionInFlight = false
                if case .auth(let current, _) = self.state, current.promptId == promptId {
                    self.state = .connecting(self.lastProgress ?? progress)
                }
            } catch {
                guard let self, self.token == myToken else { return }
                self.promptActionInFlight = false
            }
        }
    }

    // MARK: - 配置装配与启动

    private func prepare(token myToken: Int, requestId: String, transport: any SshTestTransport,
                         snapshot: SshTestDraftSnapshot, records: [SshTestHostRecord],
                         settings: SshTestSettingsSnapshot, homeDirectory: String,
                         credentialReader: @escaping CredentialReader) async {
        func isActive() -> Bool {
            token == myToken && activeRequestId == requestId && !Task.isCancelled
        }
        guard isActive() else { return }

        let plan: SshTestPlan
        switch SshTestPlanner.makePlan(draft: snapshot, records: records, settings: settings) {
        case .success(let value):
            plan = value
        case .failure(let diagnostic):
            failAndFinish(diagnostic, token: myToken)
            return
        }

        while true {
            if !isActive() { return }
            state = .preparing(.credentials)

            var loading = false
            var hopCredentials: [UUID: TestCredentialRead] = [:]
            for hop in plan.hops {
                let kind = SshTestPlanner.normalizedAuthKind(hop.authKind)
                guard kind == "password" || kind == "key" else { continue }
                let read = credentialReader(hop.id)
                hopCredentials[hop.id] = read
                if read.isLoading { loading = true }
            }
            var targetCredential: TestCredentialRead = .missing
            if plan.draft.targetUsesStoredCredential {
                targetCredential = credentialReader(plan.draft.draftID)
                if targetCredential.isLoading { loading = true }
            }
            if loading {
                // 凭据仍在加载：不拨号、不发送空凭据；等待后重新判定。
                try? await Task.sleep(nanoseconds: 50_000_000)
                continue
            }

            let needsTargetKey = SshTestPlanner.normalizedAuthKind(plan.draft.authKind) == "key"
            let needsAnyKey = needsTargetKey || plan.hops.contains {
                SshTestPlanner.normalizedAuthKind($0.authKind) == "key"
            }
            if needsAnyKey { state = .preparing(.key) }
            var targetKey: SshTestKeyReadResult?
            if needsTargetKey {
                targetKey = await readKey(path: plan.draft.keyPath, homeDirectory: homeDirectory)
            }
            var hopKeys: [UUID: SshTestKeyReadResult] = [:]
            for hop in plan.hops where SshTestPlanner.normalizedAuthKind(hop.authKind) == "key" {
                hopKeys[hop.id] = await readKey(path: hop.keyPath, homeDirectory: homeDirectory)
            }
            if !isActive() { return }

            let inputs = SshTestCredentialInputs(
                targetCredential: targetCredential, hopCredentials: hopCredentials,
                targetKey: targetKey, hopKeys: hopKeys)
            switch SshTestPlanner.resolve(plan: plan, inputs: inputs) {
            case .waitingCredential:
                try? await Task.sleep(nanoseconds: 50_000_000)
                continue
            case .failure(let diagnostic):
                failAndFinish(diagnostic, token: myToken)
                return
            case .ready(let config):
                let encoder = JSONEncoder()
                guard let data = try? encoder.encode(config),
                      let cfgJson = String(data: data, encoding: .utf8) else {
                    failAndFinish(
                        SshTestDiagnostic.localStartFailure(code: 1002, host: plan.targetHost, port: plan.targetPort),
                        token: myToken)
                    return
                }
                let now = clock()
                let delta = now >= clickTime ? now - clickTime : 0
                prepareElapsedMs = Int(min(delta / 1_000_000, UInt64(Int.max)))
                guard isActive() else { return }
                state = .connecting(nil)
                do {
                    try await transport.start(configJson: cfgJson)
                    if !isActive() {
                        await transport.close()
                    }
                } catch {
                    if isActive() {
                        let code = (error as? ScErrorFfi)?.code ?? 0
                        failAndFinish(
                            SshTestDiagnostic.localStartFailure(code: code, host: plan.targetHost, port: plan.targetPort),
                            token: myToken)
                    } else {
                        await transport.close()
                    }
                }
                return
            }
        }
    }

    private func readKey(path: String?, homeDirectory: String) async -> SshTestKeyReadResult {
        await Task.detached(priority: .userInitiated) { () -> SshTestKeyReadResult in
            do {
                return .content(try SshTestKeyFileReader.read(path: path, homeDirectory: homeDirectory))
            } catch let error as SshTestKeyReadError {
                return .failure(reason: error.reason)
            } catch {
                return .failure(reason: "unreadable")
            }
        }.value
    }

    // MARK: - 事件处理

    private func handle(event: ScEvent, token myToken: Int, requestId: String) {
        guard token == myToken, activeRequestId == requestId else { return }
        guard let payloadRequestId = event.payload["request_id"] as? String,
              payloadRequestId == requestId else { return }

        switch event.type {
        case "ssh_test_progress":
            guard let progress = SshTestProgress.parse(event.payload),
                  progress.requestId == requestId else { return }
            lastProgress = progress
            switch state {
            case .hostKey(let prompt, _):
                state = .hostKey(prompt, progress: progress)
            case .auth(let prompt, _):
                state = .auth(prompt, progress: progress)
            default:
                state = .connecting(progress)
            }
        case "host_key_prompt":
            guard let prompt = SshTestHostKeyPrompt.parse(event.payload),
                  prompt.requestId == requestId,
                  prompt.promptId > lastPromptId else { return }
            lastPromptId = prompt.promptId
            promptActionInFlight = false
            state = .hostKey(prompt, progress: lastProgress)
        case "auth_prompt":
            guard let prompt = SshTestAuthPrompt.parse(event.payload),
                  prompt.requestId == requestId,
                  prompt.promptId > lastPromptId else { return }
            lastPromptId = prompt.promptId
            promptActionInFlight = false
            state = .auth(prompt, progress: lastProgress)
        case "ssh_test_result":
            guard let ok = SshTestJSON.bool(event.payload["ok"]) else { return }
            if ok {
                let coreMs = max(0, SshTestJSON.int(event.payload["elapsed_ms"]) ?? 0)
                let elapsed = prepareElapsedMs + coreMs
                invalidateActive()
                state = .succeeded(elapsedMs: elapsed)
            } else {
                let diagnostic = SshTestDiagnostic.parse(event.payload["diagnostic"]) ?? .genericResultFailure()
                invalidateActive()
                state = .failed(diagnostic)
            }
        default:
            break // 非测试事件/未知类型忽略
        }
    }

    // MARK: - 回收

    private func failAndFinish(_ diagnostic: SshTestDiagnostic, token myToken: Int) {
        guard token == myToken else { return }
        invalidateActive()
        state = .failed(diagnostic)
    }

    private func invalidateActive() {
        token &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        consumerTask?.cancel()
        consumerTask = nil
        let transport = activeTransport
        activeTransport = nil
        activeRequestId = nil
        promptActionInFlight = false
        lastProgress = nil
        lastPromptId = 0
        if let transport {
            Task.detached(priority: .userInitiated) { await transport.close() }
        }
    }
}
