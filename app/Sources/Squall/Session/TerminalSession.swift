import Foundation
import SquallCoreLib

/// 终端会话 actor：持有 C ABI 句柄，把 Rust 回调桥接进 Swift 并发域。
///
/// 桥接：C 回调（Rust 线程）经串行 DispatchQueue 异步投递到 actor，
/// 回调内只做拷贝入队（契约：禁止阻塞/重入/UI 操作）。
/// 订阅前到达的数据/事件在 actor 内缓冲，订阅时冲积压（修复早期事件丢弃竞态）。
actor TerminalSession: Identifiable {
    nonisolated let id = UUID()

    /// C 回调上下文盒：Rust 线程写入，经队列串行消费
    private final class Relay: @unchecked Sendable {
        let queue = DispatchQueue(label: "squall.session.relay")
        var onData: ((Data) -> Void)?
        var onEvent: ((String) -> Void)?
    }

    private var handle: sc_handle?
    private let relay = Relay()

    private var dataContinuation: AsyncStream<Data>.Continuation?
    private var eventContinuation: AsyncStream<ScEvent>.Continuation?
    /// 订阅前到达的数据/事件缓冲（订阅时冲积压）
    private var pendingData: [Data] = []
    private var pendingEvents: [ScEvent] = []

    private(set) var closed = false

    init(config: SessionConfigSwift) throws {
        let encoder = JSONEncoder()
        let cfgData = try encoder.encode(config)
        let cfgJson = String(data: cfgData, encoding: .utf8)!

        var result = sc_result()
        let raw = cfgJson.withCString { ptr -> sc_handle? in
            sc_session_new(ptr, &result)
        }
        if raw == nil {
            let message = result.message == nil ? "" : String(cString: result.message)
            let code = result.code
            sc_result_free(&result)
            throw ScErrorFfi(code: code, message: message)
        }
        handle = raw

        // 注册回调：user 指针携带 Relay 盒（与句柄同生命周期）
        let user = Unmanaged.passRetained(relay).toOpaque()
        sc_set_event_cb(raw, { user, json, len in
            TerminalSession.relayEvent(user, json, len)
        }, user)
        sc_set_data_cb(raw, { user, data, len in
            TerminalSession.relayData(user, data, len)
        }, user)
    }

    /// 订阅终端输出流：先冲积压数据
    func subscribeData() -> AsyncStream<Data> {
        AsyncStream { continuation in
            self.dataContinuation = continuation
            for chunk in self.pendingData {
                continuation.yield(chunk)
            }
            self.pendingData = []
        }
    }

    /// 订阅控制事件流：先冲积压事件
    func subscribeEvents() -> AsyncStream<ScEvent> {
        AsyncStream { continuation in
            self.eventContinuation = continuation
            for event in self.pendingEvents {
                continuation.yield(event)
            }
            self.pendingEvents = []
        }
    }

    /// 启动消费：把 Relay 队列里的数据/事件泵进各 Stream
    func start() {
        let relay = self.relay
        let session = self
        relay.queue.async {
            relay.onData = { data in
                Task { await session.deliver(data) }
            }
            relay.onEvent = { json in
                Task { await session.deliver(json) }
            }
        }
    }

    private func deliver(_ data: Data) {
        if let cont = dataContinuation {
            cont.yield(data)
        } else {
            pendingData.append(data)
        }
    }

    private func deliver(_ json: String) {
        guard let event = ScEvent.parse(json) else {
            NSLog("[Squall] 忽略无法解析的事件: %@", json)
            return
        }
        if event.type == "session_closed" {
            closed = true
        }
        if let cont = eventContinuation {
            cont.yield(event)
        } else {
            pendingEvents.append(event)
        }
    }

    /// 键盘输入（热路径）
    func write(_ data: Data) throws {
        guard let handle, !closed else { return }
        var res = data.withUnsafeBytes { ptr -> sc_result in
            sc_session_write(handle, ptr.baseAddress?.assumingMemoryBound(to: UInt8.self), ptr.count)
        }
        try scCheck(&res)
    }

    /// 终端尺寸调整
    func resize(cols: UInt16, rows: UInt16) throws {
        guard let handle else { return }
        var res = sc_session_resize(handle, cols, rows)
        try scCheck(&res)
    }

    /// host key 确认回流
    func confirmHostKey(accept: Bool, writeKnownHosts: Bool) throws {
        guard let h = handle else { return }
        var res = sc_session_confirm_host_key(h, accept, writeKnownHosts)
        try scCheck(&res)
    }

    /// 键盘交互（2FA）应答回流
    func answer(_ responses: [String]) throws {
        guard let h = handle else { return }
        let data = try JSONEncoder().encode(responses)
        let text = String(data: data, encoding: .utf8) ?? "[]"
        var res = text.withCString { ptr in
            sc_session_answer(h, ptr)
        }
        try scCheck(&res)
    }

    /// 关闭会话（幂等）；返回后回调静默
    func close() {
        guard let h = handle else { return }
        closed = true
        sc_session_close(h)
        handle = nil
        dataContinuation?.finish()
        eventContinuation?.finish()
    }

    // ---- C 回调入口（Rust 线程执行）：仅拷贝，经队列转发 ----

    private nonisolated static func relayData(_ user: UnsafeMutableRawPointer?, _ data: UnsafePointer<UInt8>?, _ len: Int) {
        guard let user, let data, len > 0 else { return }
        let relay = Unmanaged<Relay>.fromOpaque(user).takeUnretainedValue()
        let copy = Data(bytes: data, count: len)
        relay.queue.async {
            relay.onData?(copy)
        }
    }

    private nonisolated static func relayEvent(_ user: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?, _ len: Int) {
        guard let user, let json, len > 0 else { return }
        let relay = Unmanaged<Relay>.fromOpaque(user).takeUnretainedValue()
        let copy = Data(bytes: json, count: len)
        relay.queue.async {
            if let text = String(data: copy, encoding: .utf8) {
                relay.onEvent?(text)
            }
        }
    }
}
