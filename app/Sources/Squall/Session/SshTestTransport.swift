import Foundation

/// 单次测试请求的异步运行时抽象（测试可注入替身，生产走 `SshTestCRequest`）。
protocol SshTestTransport: Sendable {
    var events: AsyncStream<ScEvent> { get }
    func start(configJson: String) async throws
    func confirmHostKey(promptId: UInt64, accept: Bool) async throws
    func answer(promptId: UInt64, responses: [String]) async throws
    func close() async
}

/// 回调中转对象：所有可变状态由串行队列管理，核心回调内只复制入队。
private final class SshTestRelay: @unchecked Sendable {
    let queue = DispatchQueue(label: "squall.ssh-test.relay")
    var continuation: AsyncStream<ScEvent>.Continuation?
    var retainedContext: Unmanaged<SshTestRelay>?
}

/// 文件级回调入口（C 函数指针只能由全局 func 或字面量闭包形成）。
private func sshTestEventCallback(_ user: UnsafeMutableRawPointer?,
                                  _ json: UnsafePointer<CChar>?,
                                  _ len: Int) {
    guard let user, let json, len > 0 else { return }
    let relay = Unmanaged<SshTestRelay>.fromOpaque(user).takeUnretainedValue()
    let copy = Data(bytes: json, count: len)
    relay.queue.async {
        guard let text = String(data: copy, encoding: .utf8),
              let event = ScEvent.parse(text) else {
            NSLog("[Squall] 忽略无法解析的 SSH 测试事件")
            return
        }
        relay.continuation?.yield(event)
    }
}

/// 独立测试请求：拥有自己的回调上下文与事件流，不进入正式会话表或保活墓园。
actor SshTestCRequest: SshTestTransport {
    nonisolated let requestId: String
    nonisolated let events: AsyncStream<ScEvent>

    private let relay: SshTestRelay
    private var started = false
    private var closed = false

    init(requestId: String) {
        self.requestId = requestId
        let relay = SshTestRelay()
        self.relay = relay
        var continuation: AsyncStream<ScEvent>.Continuation!
        self.events = AsyncStream<ScEvent> { cont in
            continuation = cont
        }
        relay.continuation = continuation
    }

    func start(configJson: String) async throws {
        guard !closed, !started else {
            throw ScErrorFfi(code: 1004, message: "测试请求已关闭")
        }
        // 先持有回调上下文再登记；核心可能在启动返回前同步触发早到事件。
        let relay = self.relay
        let context = Unmanaged.passRetained(relay)
        relay.queue.sync {
            relay.retainedContext = context
        }
        do {
            try SshTestBridge.start(requestId: requestId, cfgJson: configJson,
                                    callback: sshTestEventCallback,
                                    user: context.toOpaque())
            started = true
        } catch {
            await releaseContextAndFinish()
            closed = true
            throw error
        }
    }

    func confirmHostKey(promptId: UInt64, accept: Bool) async throws {
        guard started, !closed else {
            throw ScErrorFfi(code: 1004, message: "测试请求已结束")
        }
        try SshTestBridge.confirmHostKey(requestId: requestId, promptId: promptId, accept: accept)
    }

    func answer(promptId: UInt64, responses: [String]) async throws {
        guard started, !closed else {
            throw ScErrorFfi(code: 1004, message: "测试请求已结束")
        }
        try SshTestBridge.answer(requestId: requestId, promptId: promptId, responses: responses)
    }

    /// 幂等关闭：先让核心取消并保证不再回调，再在串行队列上排空已入队复制、结束流并释放上下文。
    func close() async {
        guard !closed else { return }
        closed = true
        let wasStarted = started
        started = false
        if wasStarted {
            let id = requestId
            await Task.detached(priority: .userInitiated) {
                SshTestBridge.close(requestId: id)
            }.value
        }
        await releaseContextAndFinish()
    }

    private func releaseContextAndFinish() async {
        let relay = self.relay
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            relay.queue.async {
                relay.continuation?.finish()
                relay.continuation = nil
                if let context = relay.retainedContext {
                    relay.retainedContext = nil
                    context.release()
                }
                continuation.resume()
            }
        }
    }
}
