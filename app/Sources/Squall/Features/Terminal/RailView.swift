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
    let onOpenSettings: () -> Void

    @State private var settingsHover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            targetBlock
            if let telemetry {
                RailTrendBlock(store: telemetry)
            }
            Spacer(minLength: 0)
            // 底部：脚注 + 设置按钮
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("rail.foot"))
                    .font(FontAssets.plexMono(10))
                    .foregroundStyle(p.tertiaryText)
                Button(action: onOpenSettings) {
                    Text(L10n.t("settings.title"))
                        .font(.system(size: 12))
                        .foregroundStyle(settingsHover ? p.amber : p.fog)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(settingsHover ? p.amber : p.line, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { settingsHover = $0 }
                .animation(p.hoverAnimation, value: settingsHover)
                .accessibilityLabel(Text(L10n.t("settings.title")))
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

// MARK: - TREND 区块（M-T3：内存/CPU 双 tab + 当前值 + sparkline；本地窗格整体隐藏）

/// 独立子视图：@ObservedObject 观察 TelemetryStore（RailView 主体不观察，避免无关刷新）
struct RailTrendBlock: View {
    @Environment(\.palette) private var palette
    @ObservedObject var store: TelemetryStore

    @State private var tab: TrendTab = .memory

    enum TrendTab { case memory, cpu }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题 + 双 tab
            HStack(spacing: 10) {
                capText(L10n.t("rail.trend"))
                trendTab(.memory, labelKey: "rail.trend.memory")
                trendTab(.cpu, labelKey: "rail.trend.cpu")
                Spacer(minLength: 0)
            }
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

    /// 内容区：running=大字+sparkline；unavailable=降级文案；idle=等待
    @ViewBuilder
    private var content: some View {
        switch store.phase {
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                bigValue
                sparkline
            }
            .padding(.bottom, 4)
        case .unavailable(let reason):
            Text(L10n.t(reason == "unsupported" ? "rail.telemetry.unsupported" : "rail.telemetry.unavailable"))
                .font(.system(size: 10))
                .foregroundStyle(palette.fog.opacity(0.7))
        case .idle:
            Text(L10n.t("rail.telemetry.waiting"))
                .font(.system(size: 10))
                .foregroundStyle(palette.fog.opacity(0.7))
        }
    }

    /// 当前值：内存 `2.1G / 8.0G`；CPU `37.5%`（13px 与侧栏字号体系对齐，曾 16 过大）
    private var bigValue: some View {
        let sample = store.latest
        return Group {
            switch tab {
            case .memory:
                if let used = sample?.memUsedMb, let total = sample?.memTotalMb {
                    Text("\(String(format: "%.1f", Double(used) / 1024))G / \(String(format: "%.1f", Double(total) / 1024))G")
                } else {
                    Text("—")
                }
            case .cpu:
                if let cpu = sample?.cpuPct {
                    Text(String(format: "%.1f%%", cpu))
                } else {
                    Text("—")
                }
            }
        }
        .font(FontAssets.plexMono(13))
        .foregroundStyle(palette.snow)
    }

    /// sparkline：amber 折线 + 面积填充；固定量程（CPU 0~100%，内存 0~总量）+ Y 轴参考系
    /// （25/50/75% 网格虚线 + 右上量程标注——曾无量程，无法读出高低水位）
    private var sparkline: some View {
        let series = tab == .memory
            ? store.memSeries.map { Double($0) }
            : store.cpuSeries
        let fixedMax = tab == .memory
            ? Double(store.latest?.memTotalMb ?? 1)          // MB 量程
            : 100.0                                          // CPU 百分比量程
        let maxLabel = tab == .memory
            ? String(format: "%.1fG", fixedMax / 1024)
            : "100%"
        return SparklineShape(values: series, capacity: TelemetryStore.capacity, fixedMax: fixedMax)
            .stroke(palette.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            .background(
                SparklineShape(values: series, capacity: TelemetryStore.capacity,
                               fixedMax: fixedMax, fill: true)
                    .foregroundStyle(palette.amber.opacity(0.18))
            )
            .frame(height: 34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) {
                // Y 轴网格：25/50/75% 虚线（fog 15%，不抢折线）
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
                // 量程标注：读到折线高度即知对应值（内存=总量，CPU=100%）
                Text(maxLabel)
                    .font(.system(size: 9))
                    .foregroundStyle(palette.fog.opacity(0.55))
                    .padding(.top, 1)
                    .padding(.trailing, 2)
            }
            .allowsHitTesting(false)
    }

    /// 小 tab 按钮：选中 amber 文字 + 底部 2px 指示线
    private func trendTab(_ value: TrendTab, labelKey: String) -> some View {
        let selected = tab == value
        return Button {
            withAnimation(palette.menuAnimation) { tab = value }
        } label: {
            VStack(spacing: 2) {
                Text(L10n.t(labelKey))
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? palette.amber : palette.fog)
                Rectangle()
                    .fill(selected ? palette.amber : .clear)
                    .frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
