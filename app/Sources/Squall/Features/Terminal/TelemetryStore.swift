import Foundation
import Observation

// MARK: - 遥测仓库（M-T3；设计 agent_docs/2026-11-09-Squall遥测侧栏设计方案.md §6.3）

/// 单条样本（事件 payload 解包；err 非空时数值字段缺省）
/// 挂载盘用量（ver 4 新增事件 telemetry_disks 的单条记录；KB 口径与 df -Pk 一致）
struct DiskUsage: Identifiable, Equatable {
    let mount: String
    let fs: String
    let totalKb: UInt64
    let availKb: UInt64

    var id: String { "\(fs)|\(mount)" }
    /// 已用比例（0~1）：avail 是权威值，保留块不影响口径
    var usedFraction: Double {
        guard totalKb > 0 else { return 0 }
        return min(1, max(0, 1 - Double(availKb) / Double(totalKb)))
    }
    /// 「可用/大小」文案：KB→M→G→T，1 位小数（与 TREND 内存口径一致）
    var usageText: String { "\(Self.sizeText(availKb))/\(Self.sizeText(totalKb))" }

    nonisolated static func sizeText(_ kb: UInt64) -> String {
        let m = Double(kb) / 1024
        if m >= 1024 * 1024 { return String(format: "%.1fT", m / 1024 / 1024) }
        if m >= 1024 { return String(format: "%.1fG", m / 1024) }
        if m >= 1 { return String(format: "%.0fM", m) }
        return "\(kb)K"
    }
}

/// 单条样本（事件 payload 解包；err 非空时数值字段缺省）
struct TelemetrySample: Equatable {
    var cpuPct: Double?
    var memUsedMb: Int?
    var memTotalMb: Int?
    var err: String?
}

/// 仓库相位：idle 未启动 / running 采集中 / unavailable 降级（远端不支持或采样失联）
enum TelemetryPhase: Equatable {
    case idle
    case running
    case unavailable(reason: String)
}

/// 每会话一个；订阅 telemetry 专用分发槽（TerminalSession.subscribeTelemetryEvents），
/// 环形缓冲 60 点（4s × 60 = 4 分钟窗口），供 RailView TREND 区块渲染。
/// 创建必须在事件回调上下文（契约 8：body 期创建会被 SwiftUI 丢弃重建、订阅被顶掉）。
@MainActor
final class TelemetryStore: ObservableObject {
    /// 采样间隔（秒）：对齐参考实现 4s
    /// 采样间隔（秒）：10s（用户偏好降负载；参考实现为 4s，偏离记录在案）
    static let intervalSecs: UInt32 = 10
    /// 环形缓冲容量：60 点 = 10 分钟窗口
    static let capacity = 60
    /// 软看门狗阈值（秒）：2 个间隔无事件 → 降级（兜住 Rust 侧静默死亡）；随间隔联动
    static var watchdogSecs: Double { Double(intervalSecs) * 2 }
    /// 启动重试上限与间隔（2026-11-10 加固：瞬时失败不得让整场遥测失联）
    private static let maxStartAttempts = 3
    private static let startRetryDelaySecs: UInt64 = 1

    @Published private(set) var phase: TelemetryPhase = .idle
    @Published private(set) var latest: TelemetrySample?
    @Published private(set) var cpuSeries: [Double] = []
    @Published private(set) var memSeries: [Int] = []
    /// 挂载盘用量（60s 一帧，与 CPU/内存的 10s 心跳解耦）
    @Published private(set) var disks: [DiskUsage] = []
    /// 被截断的挂载点数量（Rust 侧最多上报 8 条）
    @Published private(set) var diskOmitted = 0

    private let session: TerminalSession
    private var pumpTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var lastSampleAt = Date.distantPast
    private var started = false
    /// 启动重试任务（失败退避重试；stop 时取消）
    private var retryTask: Task<Void, Never>?

    init(session: TerminalSession) {
        self.session = session
    }

    deinit {
        pumpTask?.cancel()
        watchdogTask?.cancel()
        retryTask?.cancel()
    }

    /// 首次启动：bridge start + 起泵 + 起看门狗（幂等；重复调用忽略）
    func startIfNeeded() {
        guard !started else { return }
        started = true
        phase = .running
        // 看门狗基准重置（review P2）：复活首样本要 bridge+首个间隔才到，
        // 不重置会在首样本前误判「超时」闪一帧不可用
        lastSampleAt = Date()
        beginBridge(attempt: 1)
        pumpTask = Task { [weak self] in
            let stream = await session.subscribeTelemetryEvents()
            for await event in stream {
                switch event.type {
                case "telemetry_sample", "telemetry_disks":
                    self?.handle(event)
                default:
                    continue
                }
                if Task.isCancelled { break }
            }
        }
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.watchdogSecs * 1_000_000_000))
                guard let self, self.phase == .running else { continue }
                if Date().timeIntervalSince(self.lastSampleAt) > Self.watchdogSecs {
                    self.phase = .unavailable(reason: "timeout")
                }
            }
        }
    }

    /// bridge 启动（失败退避重试；耗尽后回滚启动态，等下次相位变化再试）
    private func beginBridge(attempt: Int) {
        let session = session
        Task.detached(priority: .utility) { [weak self] in
            do {
                try await session.telemetryStartBridge(intervalSecs: Self.intervalSecs)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.started else { return }
                    if attempt < Self.maxStartAttempts {
                        self.retryTask = Task { [weak self] in
                            try? await Task.sleep(nanoseconds: Self.startRetryDelaySecs * 1_000_000_000)
                            guard let self, !Task.isCancelled, self.started else { return }
                            self.beginBridge(attempt: attempt + 1)
                        }
                        return
                    }
                    // 重试耗尽：撤销本轮已起的泵/看门狗（曾不取消——每次失败启动泄漏一对任务，review P2），
                    // 回滚启动态，等下次相位变化再试（曾致 connecting 阶段误判后永久「遥测不可用」）
                    self.pumpTask?.cancel()
                    self.watchdogTask?.cancel()
                    self.pumpTask = nil
                    self.watchdogTask = nil
                    self.retryTask = nil
                    self.started = false
                    self.phase = .idle
                }
            }
        }
    }

    /// 停止：bridge stop + 泵/看门狗取消（切 tab/断开时由 MainWindowView 调度）
    func stop() {
        guard started else { return }
        started = false
        retryTask?.cancel()
        retryTask = nil
        pumpTask?.cancel()
        watchdogTask?.cancel()
        pumpTask = nil
        watchdogTask = nil
        let session = session
        Task.detached(priority: .utility) {
            session.telemetryStopBridge()
        }
        phase = .idle
        // 切走/断线后不保留上一帧磁盘数据（否则侧栏会显示过期快照）
        disks = []
        diskOmitted = 0
    }

    /// 事件处理：按 type 分派（disks 走独立节奏，不能用它推进样心健康度）
    private func handle(_ event: ScEvent) {
        if event.type == "telemetry_disks" {
            handleDisks(event)
            return
        }
        if let err = event.payload["err"] as? String {
            phase = .unavailable(reason: err)
            return
        }
        lastSampleAt = Date()
        phase = .running
        let sample = Self.parseSample(event.payload)
        latest = sample
        if let cpu = sample.cpuPct {
            cpuSeries = Self.appendCapped(cpuSeries, value: cpu)
        }
        if let used = sample.memUsedMb {
            memSeries = Self.appendCapped(memSeries, value: used)
        }
    }

    /// 磁盘帧：失败只清空区块，不动 CPU/内存相位（Rust 侧链路已隔离）
    private func handleDisks(_ event: ScEvent) {
        if event.payload["err"] is String {
            disks = []
            diskOmitted = 0
            return
        }
        guard let raw = event.payload["disks"] as? [[String: Any]] else {
            disks = []
            diskOmitted = 0
            return
        }
        disks = raw.compactMap { Self.parseDisk($0) }
        diskOmitted = (event.payload["omitted"] as? NSNumber)?.intValue ?? 0
    }

    /// payload 单项 → 挂载点（缺字段整条丢弃，不让半截数据进 UI）
    nonisolated static func parseDisk(_ p: [String: Any]) -> DiskUsage? {
        guard let mount = p["mount"] as? String, let fs = p["fs"] as? String else { return nil }
        let total = (p["total_kb"] as? NSNumber)?.uint64Value ?? 0
        let avail = (p["avail_kb"] as? NSNumber)?.uint64Value ?? 0
        guard total > 0 else { return nil }
        return DiskUsage(mount: mount, fs: fs, totalKb: total, availKb: avail)
    }

    /// payload → 样本（nonisolated 纯函数供单测：字段缺省/err 语义）
    nonisolated static func parseSample(_ p: [String: Any]) -> TelemetrySample {
        TelemetrySample(
            cpuPct: (p["cpu_pct"] as? NSNumber)?.doubleValue,
            memUsedMb: (p["mem_used_mb"] as? NSNumber)?.intValue,
            memTotalMb: (p["mem_total_mb"] as? NSNumber)?.intValue,
            err: p["err"] as? String)
    }

    /// 环形缓冲：超容量移除最旧（nonisolated 纯函数供单测）
    nonisolated static func appendCapped<T>(_ array: [T], value: T) -> [T] {
        var out = array
        out.append(value)
        if out.count > TelemetryStore.capacity {
            out.removeFirst(out.count - TelemetryStore.capacity)
        }
        return out
    }

}
