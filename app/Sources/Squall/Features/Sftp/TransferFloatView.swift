import SwiftUI

// MARK: - 传输浮窗（transfer-float 风格）与传输历史

/// 右下角传输浮窗：清单卡（最多 3 行 + 汇总行），点击「历史」展开历史列表
struct TransferFloatView: View {
    @Environment(\.palette) private var p
    @ObservedObject var queue: TransferQueue
    /// hover 变化回调：主窗口据此让终端 NSView 让出命中（契约 11）
    var onHoverChange: ((Bool) -> Void)? = nil

    @State private var hover = false
    @State private var expanded = false

    /// 清单最多展示的行数（超出收成汇总行）
    private static let maxRows = 3

    /// 展示顺序：进行中 > 已暂停 > 排队中 > 完成/失败（同组保持入队顺序）
    private var orderedItems: [TransferItem] {
        let items = queue.visibleItems
        return items.filter { $0.state == .running }
            + items.filter { $0.state == .paused }
            + items.filter { $0.state == .queued }
            + items.filter { $0.state == .done || $0.state == .failed }
    }

    private var rows: [TransferItem] {
        Array(orderedItems.prefix(Self.maxRows))
    }

    private var runningCount: Int {
        queue.visibleItems.filter { $0.state == .running }.count
    }

    private var queuedCount: Int {
        queue.visibleItems.filter { $0.state == .queued }.count
    }

    /// 未显示的排队项数量（汇总行用）
    private var hiddenQueued: Int {
        max(0, queuedCount - rows.filter { $0.state == .queued }.count)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                historyPanel
            }
            if !queue.visibleItems.isEmpty {
                card
            }
        }
        .padding(.trailing, 14)
        .padding(.bottom, 14)
        .contentShape(Rectangle())
        .onHover { onHoverChange?($0) }
        .onDisappear { onHoverChange?(false) }
        .animation(p.contentAnimation, value: expanded)
    }

    // MARK: 清单卡

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(p.line)
                        .frame(height: 1)
                }
                rowView(item)
            }
            if hiddenQueued > 0 {
                Rectangle()
                    .fill(p.line)
                    .frame(height: 1)
                summaryRow
            }
        }
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(hover ? p.amber : p.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 6)
        .onHover { hover = $0 }
        .help(L10n.t("sftp.transfers"))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(L10n.t("sftp.transfers"))
                .font(.system(size: 12))
                .foregroundStyle(p.snow)
            Text(countText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(p.fog)
                .lineLimit(1)
            Spacer(minLength: 4)
            TransferRowButton(title: L10n.t("sftp.history.short")) { expanded.toggle() }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
    }

    private var countText: String {
        var parts: [String] = []
        if runningCount > 0 {
            parts.append(L10n.t("sftp.transfer.count.running", runningCount))
        }
        if queuedCount > 0 {
            parts.append(L10n.t("sftp.transfer.count.queued", queuedCount))
        }
        return parts.joined(separator: " · ")
    }

    private func rowView(_ item: TransferItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.kind.rawValue)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(p.amber)
                    .frame(width: 10, alignment: .leading)
                Text(item.name)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(percentText(item))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(percentColor(item))
            }
            .frame(height: 18)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(p.rail)
                    Capsule()
                        .fill(barColor(item))
                        .frame(width: item.state == .queued ? 0 : max(0, geo.size.width * item.fraction))
                }
            }
            .frame(height: 3)
            HStack(spacing: 4) {
                Text(stateText(item))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(stateColor(item))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.state == .running, item.speed > 0 {
                    Text(FileFormat.speed(item.speed))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(p.fog)
                }
                Spacer(minLength: 4)
                rowActions(item)
            }
            // 操作带加高以容纳 22pt 命中区
            .frame(height: 22)
        }
        .padding(.horizontal, 12)
        .frame(height: 58)
        .help(tooltip(item))
    }

    @ViewBuilder
    private func rowActions(_ item: TransferItem) -> some View {
        switch item.state {
        case .running:
            TransferRowButton(title: L10n.t("sftp.pause")) {
                Task { await queue.pause(item) }
            }
            TransferRowButton(title: L10n.t("sftp.cancelTransfer")) {
                Task { await queue.cancel(item) }
            }
        case .paused:
            TransferRowButton(title: L10n.t("sftp.resume"), disabled: item.taskId != nil || item.creating) {
                Task { await queue.resume(item) }
            }
            TransferRowButton(title: L10n.t("sftp.cancelTransfer")) {
                Task { await queue.cancel(item) }
            }
        case .queued:
            TransferRowButton(title: L10n.t("sftp.cancelTransfer")) {
                Task { await queue.cancel(item) }
            }
        default:
            EmptyView()
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 8) {
            Text(L10n.t("sftp.transfer.more", hiddenQueued))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(p.fog)
            Spacer(minLength: 4)
            TransferRowButton(title: L10n.t("sftp.transfer.cancelQueued")) {
                queue.cancelQueued()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
    }

    // MARK: 行内取值

    private func percentText(_ item: TransferItem) -> String {
        switch item.state {
        case .queued, .failed:
            return "-"
        default:
            return "\(Int((item.fraction * 100).rounded()))%"
        }
    }

    private func percentColor(_ item: TransferItem) -> Color {
        switch item.state {
        case .running:
            return p.amber
        case .done:
            return p.signal
        case .failed:
            return p.alert
        default:
            return p.fog
        }
    }

    private func barColor(_ item: TransferItem) -> Color {
        switch item.state {
        case .running:
            return p.amber
        case .done:
            return p.signal
        case .failed:
            return p.alert
        default:
            return p.fog
        }
    }

    private func stateColor(_ item: TransferItem) -> Color {
        item.state == .failed || item.pauseStalled ? p.alert : p.fog
    }

    private func stateText(_ item: TransferItem) -> String {
        switch item.state {
        case .queued:
            return L10n.t("sftp.state.queued")
        case .running:
            return L10n.t("sftp.state.running")
        case .paused:
            if item.pauseStalled {
                return L10n.t("sftp.state.pauseStalled")
            }
            // 取消回执未回时旧任务仍在收尾，此刻不能续传（防两任务写同一文件）
            return item.creating || item.taskId != nil ? L10n.t("sftp.state.pausing") : L10n.t("sftp.state.paused")
        case .done:
            return L10n.t("sftp.state.done")
        case .failed:
            let message = item.message.isEmpty ? L10n.t("sftp.state.failed")
                : "\(L10n.t("sftp.state.failed")) · \(item.message)"
            return message
        case .cancelled:
            return L10n.t("sftp.state.cancelled")
        }
    }

    private func tooltip(_ item: TransferItem) -> String {
        switch item.state {
        case .failed:
            return item.message.isEmpty ? item.name : "\(item.name)\n\(item.message)"
        default:
            return item.name
        }
    }

    // MARK: 历史面板

    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("sftp.history"))
                    .font(.system(size: 11, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(p.fog)
                Spacer()
                TransferRowButton(title: L10n.t("sftp.clearHistory")) {
                    queue.clearHistory()
                }
                TransferRowButton(title: "×") { expanded = false }
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 6)

            Divider().overlay(p.line)

            if queue.history.isEmpty {
                Text(L10n.t("sftp.historyEmpty"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.fog)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(queue.history) { entry in
                            historyRow(entry)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(p.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 6)
    }

    private func historyRow(_ entry: TransferHistoryEntry) -> some View {
        HStack(spacing: 8) {
            Text(entry.kind)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(entry.ok ? p.signal : p.alert)
            Text(entry.displayName)
                .font(.system(size: 11.5))
                .foregroundStyle(p.snow)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(FileFormat.size(entry.size))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(p.fog)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
    }
    }

/// 浮窗内文本按钮（11pt，hover 琥珀，支持禁用）
private struct TransferRowButton: View {
    @Environment(\.palette) private var p
    let title: String
    var disabled = false
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundStyle(disabled ? p.dot : (hover ? p.amber : p.fog))
                .padding(.horizontal, 6)
                .frame(minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}
