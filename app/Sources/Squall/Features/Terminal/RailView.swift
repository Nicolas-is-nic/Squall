import SwiftUI

// MARK: - 遥测侧栏（5.2 rail）

/// TARGET 数据（一期 M-T1）：跟随激活 tab 焦点窗格的会话身份与在线相位
struct RailTarget: Equatable {
    enum Phase { case connecting, connected, closed }
    let username: String
    let host: String
    let port: UInt16
    let isLocal: Bool
    let hopCount: Int
    let phase: Phase
}

/// 宽 212 固定，ink1 底，右边框 1px line，内 padding 12。
/// TARGET 区块（M-T1 接入真数据）：在线圆点 + 用户/主机/地址 kv 行；
/// TREND 区块留二期（内存/CPU 采样，见 agent_docs/2026-11-09-Squall遥测侧栏设计方案.md）。
/// 底部（推底）：脚注 + 设置按钮（hover 文字与边框变 amber）。
struct RailView: View {
    @Environment(\.palette) private var p
    let target: RailTarget?
    /// TREND 仓库（M-T3）：nil = 本地窗格/无会话，区块整体隐藏
    let telemetry: TelemetryStore?
    let onOpenWorkspaces: () -> Void
    let onOpenSettings: () -> Void

    @State private var hoveredAction: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            targetBlock
            if let telemetry {
                RailTrendBlock(store: telemetry)
                // 磁盘区块（ver 4）：60s 独立节奏，无数据/本地会话/降级时整块隐藏
                RailDiskBlock(store: telemetry)
            }
            Spacer(minLength: 0)
            // 底部操作共用一行，保留遥测区高度。
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("rail.foot"))
                    .font(FontAssets.plexMono(10))
                    .foregroundStyle(p.tertiaryText)
                HStack(spacing: 6) {
                    railAction("workspace.title", action: onOpenWorkspaces)
                    railAction("settings.title", action: onOpenSettings)
                }
            }
        }
        .padding(12)
        .frame(width: LayoutMetrics.railWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(p.ink1)
        .overlay(alignment: .trailing) {
            Rectangle().fill(p.line).frame(width: 1)
        }
    }

    private func railAction(_ key: String, action: @escaping () -> Void) -> some View {
        let hovered = hoveredAction == key
        return Button(action: action) {
            Text(L10n.t(key))
                .font(.system(size: 12))
                .foregroundStyle(hovered ? p.amber : p.fog)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(hovered ? p.amber : p.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredAction = key }
            else if hoveredAction == key { hoveredAction = nil }
        }
        .animation(p.hoverAnimation, value: hovered)
    }

    // MARK: TARGET 区块（5.2 rail 区块）

    @ViewBuilder
    private var targetBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                capText(L10n.t("rail.target"))
                if let target, target.phase != .closed {
                    phaseDot(target.phase)
                }
            }
            .padding(.bottom, 6)
            if let target {
                targetRows(target)
            } else {
                Text(L10n.t("rail.noSession"))
                    .font(.system(size: 10))
                    .foregroundStyle(p.fog.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
    }

    /// 在线圆点（5.2）：6px，connected=signal 色+光晕；connecting=wave 色无光晕
    private func phaseDot(_ phase: RailTarget.Phase) -> some View {
        Circle()
            .fill(phase == .connected ? p.signal : p.wave)
            .frame(width: 6, height: 6)
            .shadow(color: phase == .connected ? p.signal : .clear,
                    radius: phase == .connected ? 6 : 0)
    }

    /// kv 行三组（5.2 kv 行规格）：键 fog 11 右列值 mono 12 截断；地址 amber
    @ViewBuilder
    private func targetRows(_ target: RailTarget) -> some View {
        kvRow(L10n.t("rail.user"), mono: target.username, accent: false)
        if target.isLocal {
            kvRow(L10n.t("rail.host"), plain: L10n.t("rail.local"), accent: false)
        } else {
            kvRow(L10n.t("rail.host"), mono: target.host, accent: false)
            // 地址行：host:port（amber）；跳板链附中转数角标
            let addr = target.port == 22 ? target.host : "\(target.host):\(target.port)"
            kvRow(L10n.t("rail.addr"),
                  plain: target.hopCount > 0 ? "\(addr) · \(L10n.t("rail.hops", "\(target.hopCount)"))" : addr,
                  accent: true)
        }
    }

    /// kv 行：两端对齐；值走 mono（等宽）或 plain（本地行文案）；accent=true 时 amber 11.5
    @ViewBuilder
    private func kvRow(_ key: String, mono: String? = nil, plain: String? = nil, accent: Bool) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
            Spacer(minLength: 4)
            if let mono {
                Text(mono)
                    .font(FontAssets.plexMono(accent ? 11.5 : 12))
                    .foregroundStyle(accent ? p.amber : p.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let plain {
                Text(plain)
                    .font(.system(size: accent ? 11.5 : 12))
                    .foregroundStyle(accent ? p.amber : p.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 1.5)
    }

    /// 区块标题 cap：IBM Plex Mono 10 fog 全大写 字距 2（3.4）
    private func capText(_ key: String) -> some View {
        Text(key)
            .font(FontAssets.plexMono(10))
            .kerning(2)
            .textCase(.uppercase)
            .foregroundStyle(p.fog)
    }
}

// MARK: - TREND 区块（M-T3：CPU/内存同图双线 + 当前值；本地窗格整体隐藏）

/// 独立子视图：@ObservedObject 观察 TelemetryStore（RailView 主体不观察，避免无关刷新）
struct RailTrendBlock: View {
    @Environment(\.palette) private var palette
    @ObservedObject var store: TelemetryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            capText(L10n.t("rail.trend"))
                .padding(.bottom, 6)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
    }

    /// 区块标题 cap：IBM Plex Mono 10 fog 全大写 字距 2（3.4，RailTrendBlock 自有）
    private func capText(_ key: String) -> some View {
        Text(key)
            .font(FontAssets.plexMono(10))
            .kerning(2)
            .textCase(.uppercase)
            .foregroundStyle(palette.fog)
    }

    /// 内容区：running=当前值+双线 sparkline；unavailable=降级文案；idle=等待
    @ViewBuilder
    private var content: some View {
        switch store.phase {
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                metricRows
                sparkline
            }
            .padding(.bottom, 4)
        case .unavailable(let reason):
            Text(L10n.t(reason == "unsupported" ? "rail.telemetry.unsupported" : "rail.telemetry.unavailable"))
                .font(.system(size: 12))
                .foregroundStyle(palette.fog)
                .fixedSize(horizontal: false, vertical: true)
        case .idle:
            Text(L10n.t("rail.telemetry.waiting"))
                .font(.system(size: 12))
                .foregroundStyle(palette.fog)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 当前值两行：标签与数值均与曲线同色，不需要额外图例
    private var metricRows: some View {
        VStack(spacing: 2) {
            metricRow(L10n.t("rail.trend.cpu"), color: palette.amber,
                      value: store.latest?.cpuPct.map { String(format: "%.1f%%", $0) } ?? "—")
            metricRow(L10n.t("rail.trend.memory"), color: palette.wave, value: memValue)
        }
    }

    /// 内存当前值：GB 为主（与旧版展示口径一致），不足 1G 用 MB
    private var memValue: String {
        guard let used = store.latest?.memUsedMb,
              let total = store.latest?.memTotalMb else { return "—" }
        if total >= 1024 {
            return String(format: "%.1fG / %.1fG", Double(used) / 1024, Double(total) / 1024)
        }
        return "\(used)M / \(total)M"
    }

    private func metricRow(_ label: String, color: Color, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(color)
                .frame(width: 40, alignment: .leading)
            Text(value)
                .font(FontAssets.plexMono(13))
                .foregroundStyle(color)
            Spacer(minLength: 0)
        }
    }

    /// 双线 sparkline：CPU% 与内存占用% 共用 0~100 量程；25/50/75% 网格虚线
    /// （2026-11-11：由双 tab 切换改为同图双线，值与线同色；本地窗格隐藏）
    private var sparkline: some View {
        let total = Double(store.latest?.memTotalMb ?? 0)
        let memPct: [Double] = total > 0
            ? store.memSeries.map { min(100, max(0, Double($0) / total * 100)) }
            : []
        return ZStack {
            SparklineShape(values: store.cpuSeries, capacity: TelemetryStore.capacity, fixedMax: 100)
                .stroke(palette.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            SparklineShape(values: memPct, capacity: TelemetryStore.capacity, fixedMax: 100)
                .stroke(palette.wave, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(height: 34)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
            GeometryReader { geo in
                ForEach([0.25, 0.5, 0.75], id: \.self) { fraction in
                    Rectangle()
                        .stroke(style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(palette.fog.opacity(0.15))
                        .frame(height: 0.5)
                        .offset(y: geo.size.height * fraction)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Text("100%")
                .font(.system(size: 9))
                .foregroundStyle(palette.fog.opacity(0.55))
                .padding(.top, 1)
                .padding(.trailing, 2)
        }
        .allowsHitTesting(false)
    }
}

/// sparkline 形状：values 归一化画折线（fill=true 时补底边闭合做面积填充）
struct SparklineShape: Shape {
    var values: [Double]
    var capacity: Int
    /// 固定量程上界（CPU=100、内存=总量）；nil 时回退数据自身最大值
    var fixedMax: Double? = nil
    var fill = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        // 耗尽容量时左移窗口（保留最近 capacity 点）；空数据画基线
        let window = values.suffix(capacity)
        guard window.count >= 2 else {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        }
        let maxV = max(fixedMax ?? (window.max() ?? 1), 1)  // 固定量程优先；避免除零
        let stepX = rect.width / CGFloat(max(window.count - 1, 1))
        let points = window.enumerated().map { pair -> CGPoint in
            let x = rect.minX + CGFloat(pair.offset) * stepX
            let ratio = CGFloat(pair.element / maxV)
            let y = rect.maxY - ratio * rect.height
            return CGPoint(x: x, y: y)
        }
        path.move(to: points[0])
        for pt in points.dropFirst() {
            path.addLine(to: pt)
        }
        if fill {
            path.addLine(to: CGPoint(x: points[points.count - 1].x, y: rect.maxY))
            path.addLine(to: CGPoint(x: points[0].x, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

// MARK: - DISK 区块（ver 4：挂载盘用量）

/// 独立子视图（@ObservedObject 观察 TelemetryStore），视觉基准见
/// agent_docs/1.2.0-Mac端-遥测磁盘区块-样式预览.html 的方案 A：
/// 路径 + 可用/大小 一行，其下 4px 水位条；条与数值按水位同色，≥92% 时路径也转 alert
struct RailDiskBlock: View {
    @Environment(\.palette) private var palette
    @ObservedObject var store: TelemetryStore

    var body: some View {
        if !store.disks.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                capText(L10n.t("rail.disk"))
                    .padding(.bottom, 6)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(store.disks) { disk in
                        row(disk)
                    }
                    if store.diskOmitted > 0 {
                        Text(L10n.t("rail.disk.more", "\(store.diskOmitted)"))
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fog.opacity(0.75))
                            .padding(.top, 1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        }
    }

    private func row(_ disk: DiskUsage) -> some View {
        let fraction = disk.usedFraction
        let fill: Color = fraction >= 0.92 ? palette.alert
            : (fraction >= 0.80 ? palette.amber : palette.wave)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(disk.mount)
                    .font(FontAssets.plexMono(11.5))
                    .foregroundStyle(fraction >= 0.92 ? palette.alert : palette.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(disk.fs)
                Spacer(minLength: 4)
                Text(disk.usageText)
                    .font(FontAssets.plexMono(11))
                    .foregroundStyle(fraction >= 0.80 ? fill : palette.fog)
                    .lineLimit(1)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.rail)
                    Capsule()
                        .fill(fill)
                        .frame(width: max(1, geo.size.width * fraction))
                }
            }
            .frame(height: 4)
        }
    }

    private func capText(_ key: String) -> some View {
        Text(key)
            .font(FontAssets.plexMono(10))
            .kerning(2)
            .textCase(.uppercase)
            .foregroundStyle(palette.fog)
    }
}
