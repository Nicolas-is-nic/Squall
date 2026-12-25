import Foundation
import SquallCoreLib

/// 终端会话 actor：持有 C ABI 句柄，把 Rust 回调桥接进 Swift 并发域。
///
/// 桥接：C 回调（Rust 线程）经串行 DispatchQueue 异步投递到 actor，
/// 回调内只做拷贝入队（契约：禁止阻塞/重入/UI 操作）。
/// 订阅前到达的数据/事件在 actor 内缓冲，订阅时冲积压（修复早期事件丢弃竞态）。
actor TerminalSession: Identifiable {
    nonisolated let id = UUID()

    /// 回调中转对象，所有可变状态均由串行队列管理。
    private final class Relay: @unchecked Sendable {
        let queue = DispatchQueue(label: "squall.session.relay")
        var onData: ((Data) -> Void)?
        var onEvent: ((String) -> Void)?
        /// 投递任务链尾：只在 queue 上读写，用来把逐块投递串行化
        var dataTail: Task<Void, Never>?
        var eventTail: Task<Void, Never>?
        /// 仅在串行队列上登记和释放回调上下文。
        var retainedContext: Unmanaged<Relay>?
    }

    /// nonisolated(unsafe)：init 写一次、close 清空；Rust 侧墓园保证清空后调用安全
    nonisolated(unsafe) private var handle: sc_handle?
    private let relay = Relay()

#if DEBUG
    /// 测试中观察中转对象的存活状态并控制回调注册时序。
    nonisolated var relayForTesting: AnyObject { relay }
    nonisolated var relayQueueForTesting: DispatchQueue { relay.queue }
#endif

    private var dataContinuation: AsyncStream<Data>.Continuation?
    private var eventContinuation: AsyncStream<ScEvent>.Continuation?
    /// SFTP 事件流（M2）：与主事件流并行，保持冲积压语义
    private var sftpContinuation: AsyncStream<ScEvent>.Continuation?
    private var pendingSftpEvents: [ScEvent] = []
    /// 隧道事件流（M3）：tunnel_state 并行分发
    private var tunnelContinuation: AsyncStream<ScEvent>.Continuation?
    private var pendingTunnelEvents: [ScEvent] = []
    /// 传输事件流（M4）：zmodem_*/trzsz_* 并行分发
    private var xferContinuation: AsyncStream<ScEvent>.Continuation?
    private var pendingXferEvents: [ScEvent] = []
    /// 遥测事件流（M-T2）：telemetry_* 专用并行分发（通用事件流是单订阅槽，被
    /// TerminalTabView.listenEvents 占用；遥测若挤上去会顶掉 host key/2FA/断开监听）
    private var telemetryContinuation: AsyncStream<ScEvent>.Continuation?
    private var pendingTelemetryEvents: [ScEvent] = []
    /// 订阅前到达的数据/事件缓冲（订阅时冲积压）
    private var pendingData: [Data] = []
    private var pendingEvents: [ScEvent] = []

    private(set) var closed = false
    /// 主动关闭抑制已入 Relay 队列的迟到投递；自然结束仍允许冲积压。
    private var explicitlyClosed = false
    private var streamsFinished = false
    private var started = false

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

        // 回调注册会同步补投：留到 start() 装好接收链之后，早到内容由核心缓冲。
    }

    /// 订阅终端输出流：先冲积压数据
    func subscribeData() -> AsyncStream<Data> {
        AsyncStream { continuation in
            self.dataContinuation = continuation
            for chunk in self.pendingData {
                continuation.yield(chunk)
            }
            self.pendingData = []
            if self.streamsFinished { continuation.finish() }
        }
    }

    /// 订阅 SFTP 事件流（sftp_* 前缀）：先冲积压事件
    func subscribeSftpEvents() -> AsyncStream<ScEvent> {
        AsyncStream { continuation in
            self.sftpContinuation = continuation
            for event in self.pendingSftpEvents {
                continuation.yield(event)
            }
            self.pendingSftpEvents = []
            if self.closed { continuation.finish() }
        }
    }

    /// 订阅传输事件流（zmodem_*/trzsz_*）：先冲积压事件
    func subscribeXferEvents() -> AsyncStream<ScEvent> {
        AsyncStream { continuation in
            self.xferContinuation = continuation
            for event in self.pendingXferEvents {
                continuation.yield(event)
            }
            self.pendingXferEvents = []
            if self.closed { continuation.finish() }
        }
    }

    /// 订阅隧道事件流（tunnel_state）：先冲积压事件
    func subscribeTunnelEvents() -> AsyncStream<ScEvent> {
        AsyncStream { continuation in
            self.tunnelContinuation = continuation
            for event in self.pendingTunnelEvents {
                continuation.yield(event)
            }
            self.pendingTunnelEvents = []
            if self.closed { continuation.finish() }
        }
    }

    /// 订阅遥测事件流（telemetry_*）：先冲积压事件
    func subscribeTelemetryEvents() -> AsyncStream<ScEvent> {
        AsyncStream { continuation in
            self.telemetryContinuation = continuation
            for event in self.pendingTelemetryEvents {
                continuation.yield(event)
            }
            self.pendingTelemetryEvents = []
            if self.closed { continuation.finish() }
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
            if self.streamsFinished { continuation.finish() }
        }
    }

    /// 启动消费：把 Relay 队列里的数据/事件泵进各 Stream
    func start() {
        guard !started, !explicitlyClosed, let handle else { return }
        started = true
        let relay = self.relay
        let session = self
        relay.queue.async {
            relay.onData = { data in
                // 无结构 Task 不保证先后：紧邻两块曾乱序到达，表现为粘贴回车后换行与提示符错位。
                // 每块先等上一块投递完成再进 actor，次序由链保证
                relay.dataTail = Task { [prev = relay.dataTail] in
                    await prev?.value
                    await session.deliver(data)
                }
            }
            relay.onEvent = { json in
                relay.eventTail = Task { [prev = relay.eventTail] in
                    await prev?.value
                    await session.deliver(json)
                }
            }
            // 与安装闭包处于同一串行队列；同步补投只会排在接收端就绪之后。
            // 事件和数据共用一次持有，即使核心拒绝迟到注册也要在关闭时释放。
            let context = Unmanaged.passRetained(relay)
            relay.retainedContext = context
            let user = context.toOpaque()
            sc_set_event_cb(handle, { user, json, len in
                TerminalSession.relayEvent(user, json, len)
            }, user)
            sc_set_data_cb(handle, { user, data, len in
                TerminalSession.relayData(user, data, len)
            }, user)
        }
    }

    private func deliver(_ data: Data) {
        guard !explicitlyClosed else { return }
        if let cont = dataContinuation {
            cont.yield(data)
        } else {
            pendingData.append(data)
        }
    }

    private func deliver(_ json: String) {
        guard !explicitlyClosed else { return }
        guard let event = ScEvent.parse(json) else {
            NSLog("[Squall] 忽略无法解析的事件: %@", json)
            return
        }
        if event.type == "session_closed" {
            closed = true
            // 先结束旁路流，让传输队列及时清理。宿主收到终态后再调用 close() 排空主流。
            sftpContinuation?.finish()
            sftpContinuation = nil
            xferContinuation?.finish()
            xferContinuation = nil
            tunnelContinuation?.finish()
            tunnelContinuation = nil
            telemetryContinuation?.finish()
            telemetryContinuation = nil
        }
        if let cont = eventContinuation {
            cont.yield(event)
        } else {
            pendingEvents.append(event)
        }
        // SFTP 事件并行分发（M2；不抢占主事件流订阅）
        if event.type.hasPrefix("sftp_") {
            if let cont = sftpContinuation {
                cont.yield(event)
            } else {
                pendingSftpEvents.append(event)
            }
        }
        // 隧道事件并行分发（M3）
        if event.type == "tunnel_state" {
            if let cont = tunnelContinuation {
                cont.yield(event)
            } else {
                pendingTunnelEvents.append(event)
            }
        }
        // 传输事件并行分发（M4）
        if event.type.hasPrefix("zmodem_") || event.type.hasPrefix("trzsz_") {
            if let cont = xferContinuation {
                cont.yield(event)
            } else {
                pendingXferEvents.append(event)
            }
        }
        // 遥测事件并行分发（M-T2）
        if event.type.hasPrefix("telemetry_") {
            if let cont = telemetryContinuation {
                cont.yield(event)
            } else {
                pendingTelemetryEvents.append(event)
            }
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
        guard let h = handle else {
            throw ScErrorFfi(code: 3003, message: L10n.t("sftp.sessionUnavailable"))
        }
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
    func close() async {
        guard let h = handle else { return }
        // 自然终态后的资源回收不等于主动取消：仍须排空已接收的数据任务链。
        explicitlyClosed = !closed
        closed = true
        sc_session_close(h)
        handle = nil
        let relay = self.relay
        // 核心已等在途回调返回。清理排在注册和已入队的投递之后，覆盖启动后立即关闭的情况。
        let tails: (Task<Void, Never>?, Task<Void, Never>?) = await withCheckedContinuation { continuation in
            relay.queue.async {
                let tails = (relay.dataTail, relay.eventTail)
                relay.onData = nil
                relay.onEvent = nil
                relay.dataTail = nil
                relay.eventTail = nil
                if let context = relay.retainedContext {
                    relay.retainedContext = nil
                    context.release()
                }
                continuation.resume(returning: tails)
            }
        }
        // 只有自然终态才等两条投递链排空。
        if !explicitlyClosed {
            await tails.0?.value
            await tails.1?.value
        }
        streamsFinished = true
        dataContinuation?.finish()
        eventContinuation?.finish()
        sftpContinuation?.finish()
        tunnelContinuation?.finish()
        xferContinuation?.finish()
        telemetryContinuation?.finish()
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

// MARK: - SFTP 桥接（M2；nonisolated 阻塞 C 调用，仅后台线程执行）

extension TerminalSession {

    /// 轻量 SFTP 操作：同步返回结果字典（含网络往返）
    nonisolated func sftpCallBridge(_ op: [String: Any]) throws -> [String: Any] {
        guard let h = handle else {
            throw ScErrorFfi(code: 4001, message: L10n.t("sftp.sessionUnavailable"))
        }
        let data = try JSONSerialization.data(withJSONObject: op)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        var result = sc_result()
        var value = text.withCString { ptr in sc_sftp_call(h, ptr, &result) }
        defer { sc_value_free(&value) }
        try scCheck(&result)
        guard let json = value.json,
              let outData = String(cString: json).data(using: .utf8),
              let out = try? JSONSerialization.jsonObject(with: outData) as? [String: Any]
        else {
            throw ScErrorFfi(code: 9001, message: "sc_sftp_call 返回不可解析")
        }
        return out
    }

    /// 发起大任务（list/upload/download），返回任务号
    nonisolated func sftpTaskNewBridge(_ task: [String: Any]) throws -> Int64 {
        guard let h = handle else {
            throw ScErrorFfi(code: 4001, message: L10n.t("sftp.sessionUnavailable"))
        }
        let data = try JSONSerialization.data(withJSONObject: task)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        var result = sc_result()
        let id = text.withCString { ptr in sc_sftp_task_new(h, ptr, &result) }
        try scCheck(&result)
        return id
    }

    /// 任务级取消（幂等容忍失败）
    nonisolated func sftpCancelBridge(taskId: Int64) {
        guard let h = handle else { return }
        var res = sc_transfer_cancel(h, taskId)
        try? scCheck(&res)
    }

    // MARK: - 遥测采样桥（M-T2；nonisolated 阻塞 C 调用，仅后台线程执行）

    /// 启动采样（幂等；本地会话/已关句柄会抛）
    nonisolated func telemetryStartBridge(intervalSecs: UInt32) throws {
        guard let h = handle else {
            throw ScErrorFfi(code: 4001, message: L10n.t("rail.telemetry.unavailable"))
        }
        var res = sc_session_telemetry_start(h, intervalSecs)
        try scCheck(&res)
    }

    /// 停止采样（幂等容忍失败）
    nonisolated func telemetryStopBridge() {
        guard let h = handle else { return }
        var res = sc_session_telemetry_stop(h)
        try? scCheck(&res)
    }

    /// 建立隧道（M3；返回隧道号，状态经 tunnel_state 事件）
    nonisolated func tunnelNewBridge(_ tunnel: [String: Any]) throws -> Int64 {
        guard let h = handle else {
            throw ScErrorFfi(code: 3003, message: L10n.t("sftp.sessionUnavailable"))
        }
        let data = try JSONSerialization.data(withJSONObject: tunnel)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        var result = sc_result()
        let id = text.withCString { ptr in
            sc_tunnel_new(h, ptr, &result)
        }
        try scCheck(&result)
        return id
    }

    /// 关闭隧道（幂等）
    nonisolated func tunnelCancelBridge(_ tunnelId: Int64) {
        guard let h = handle else { return }
        var res = sc_tunnel_close(h, tunnelId)
        try? scCheck(&res)
    }

    /// 本地发起 zmodem 发送（远端已 rz；paths 为本地绝对路径数组）
    nonisolated func zmodemSendBridge(_ paths: [String]) throws {
        guard let h = handle else {
            throw ScErrorFfi(code: 3003, message: L10n.t("sftp.sessionUnavailable"))
        }
        let data = try JSONSerialization.data(withJSONObject: paths)
        let text = String(data: data, encoding: .utf8) ?? "[]"
        var res = text.withCString { ptr in
            sc_zmodem_send(h, ptr)
        }
        try scCheck(&res)
    }

    /// 本地发起 trzsz 发送（远端已 trz）
    nonisolated func trzszSendBridge(_ paths: [String]) throws {
        guard let h = handle else {
            throw ScErrorFfi(code: 3003, message: L10n.t("sftp.sessionUnavailable"))
        }
        let data = try JSONSerialization.data(withJSONObject: paths)
        let text = String(data: data, encoding: .utf8) ?? "[]"
        var res = text.withCString { ptr in
            sc_trzsz_send(h, ptr)
        }
        try scCheck(&res)
    }

    /// 会话级取消（zmodem：CAN 恢复序列；trzsz：fail 行）
    nonisolated func xferCancelBridge(zmodem: Bool) {
        guard let h = handle else { return }
        var res = zmodem ? sc_zmodem_cancel(h) : sc_trzsz_cancel(h)
        try? scCheck(&res)
    }
}

// MARK: - SSH 连接测试桥接（独立请求；C ABI 契约见 common/events.schema.json 与 squall_core.h）

enum SshTestBridge {
    typealias EventCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int) -> Void

    /// 启动测试请求；回调可能在返回前触发，调用方须预先持有 user 上下文。
    nonisolated static func start(requestId: String, cfgJson: String,
                                  callback: @escaping EventCallback,
                                  user: UnsafeMutableRawPointer?) throws {
        var res = requestId.withCString { idPtr in
            cfgJson.withCString { cfgPtr in
                sc_ssh_test_start(idPtr, cfgPtr, callback, user)
            }
        }
        try scCheck(&res)
    }

    /// 仅本次信任或拒绝当前主机指纹提示；不写 known_hosts。
    nonisolated static func confirmHostKey(requestId: String, promptId: UInt64, accept: Bool) throws {
        var res = requestId.withCString { idPtr in
            sc_ssh_test_confirm_host_key(idPtr, promptId, accept)
        }
        try scCheck(&res)
    }

    /// 按提示问题顺序提交验证回答（零问题提交空数组）。
    nonisolated static func answer(requestId: String, promptId: UInt64, responses: [String]) throws {
        let data = try JSONEncoder().encode(responses)
        let text = String(data: data, encoding: .utf8) ?? "[]"
        var res = requestId.withCString { idPtr in
            text.withCString { answerPtr in
                sc_ssh_test_answer(idPtr, promptId, answerPtr)
            }
        }
        try scCheck(&res)
    }

    /// 关闭/释放测试请求；返回后回调静默，重复调用安全。
    nonisolated static func close(requestId: String) {
        var res = requestId.withCString { idPtr in
            sc_ssh_test_close(idPtr)
        }
        try? scCheck(&res)
    }
}
