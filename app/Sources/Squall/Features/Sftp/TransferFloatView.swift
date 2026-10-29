import SwiftUI

// MARK: - 传输浮窗（anchor-transfer-float 风格）与传输历史

/// 右下角传输浮窗：当前任务名/进度/速度；点击展开历史列表
struct TransferFloatView: View {
    @Environment(\.palette) private var p
    @ObservedObject var queue: TransferQueue

    @State private var hover = false
    @State private var expanded = false

    private var current: TransferItem? {
        queue.activeItems.first
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                historyPanel
            }
            if let item = current {
                floatCard(item)
            } else if expanded {
                floatIdleCard
            }
        }
        .padding(.trailing, 14)
        .padding(.bottom, 14)
        .animation(p.contentAnimation, value: expanded)
    }

    // MARK: 浮窗卡片（264 宽；5.5 传输浮窗规范）

    private func floatCard(_ item: TransferItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(item.kind.rawValue)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(p.amber)
                Text(item.name)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(meta(item))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.amber)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(p.rail)
                    Capsule()
                        .fill(p.amber)
                        .frame(width: max(2, geo.size.width * item.fraction))
                }
            }
            .frame(height: 3)
            .padding(.top, 7)
            HStack(spacing: 10) {
                controlButton(L10n.t(item.state == .paused ? "sftp.resume" : "sftp.pause")) {
                    Task {
                        if item.state == .paused {
                            await queue.resume(item)
                        } else {
                            await queue.pause(item)
                        }
                    }
                }
                controlButton(L10n.t("sftp.cancelTransfer")) {
                    Task { await queue.cancel(item) }
                }
                Spacer()
                Text(stateText(item.state))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(p.fog)
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 264)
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
        .onTapGesture { expanded.toggle() }
        .help(L10n.t("sftp.transfers"))
    }

    private var floatIdleCard: some View {
        HStack(spacing: 8) {
            Text(L10n.t("sftp.transfers"))
                .font(.system(size: 12))
                .foregroundStyle(p.snow)
            Spacer()
            Text("\(queue.history.count)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(p.amber)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 264)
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
        .onTapGesture { expanded.toggle() }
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
                controlButton(L10n.t("sftp.clearHistory")) {
                    queue.clearHistory()
                }
                controlButton("×") { expanded = false }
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
        .frame(width: 264)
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
            Text((entry.kind == "↑" ? entry.localPath : entry.remotePath) as NSString != ""
                 ? ((entry.kind == "↑" ? entry.localPath : entry.remotePath) as NSString).lastPathComponent
                 : "")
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

    // MARK: 小件

    private func controlButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
        }
        .buttonStyle(.plain)
        .onHover { _ in }
    }

    private func meta(_ item: TransferItem) -> String {
        let pct = Int(item.fraction * 100)
        return "\(pct)% \(FileFormat.speed(item.speed))"
    }

    private func stateText(_ state: TransferItem.State) -> String {
        switch state {
        case .queued: return L10n.t("sftp.state.queued")
        case .running: return L10n.t("sftp.state.running")
        case .paused: return L10n.t("sftp.state.paused")
        case .done: return L10n.t("sftp.state.done")
        case .failed: return L10n.t("sftp.state.failed")
        case .cancelled: return L10n.t("sftp.state.cancelled")
        }
    }
}
