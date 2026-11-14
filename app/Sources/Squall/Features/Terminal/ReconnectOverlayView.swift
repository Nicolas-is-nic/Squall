import SwiftUI

// MARK: - 断线重连覆盖层（挂在窗格容器层，键 = 槽位 id）

/// 为什么不做在 TerminalTabView 内部：它被 `.id(session.id)` 绑死，
/// 重连成功写回新会话的瞬间整棵子树重建，覆盖层会在「等待认证」阶段就消失。
/// 命中：终端侧 `overlayHitTestGate` 已把重连态并入，否则按钮悬停变色但点击被 SwiftTerm 吃掉。
struct ReconnectOverlay: View {
    @Environment(\.palette) private var p
    let phase: SessionStore.ReconnectPhase
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(L10n.t("ssh.reconnect.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.snow)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.fog)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 230)
            }
            HStack(spacing: 8) {
                overlayButton(L10n.t("ssh.reconnect.retry"), primary: true, action: onRetry)
                overlayButton(L10n.t("common.cancel"), primary: false, action: onCancel)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.ink2))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(p.line, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        .transition(.opacity)
    }

    private var detail: String {
        let total = "\(SessionStore.reconnectMaxAttempts)"
        switch phase {
        case .waiting(let attempt, let nextRetryAt):
            let secs = max(0, Int(nextRetryAt.timeIntervalSinceNow.rounded(.up)))
            return L10n.t("ssh.reconnect.waiting", "\(attempt)/\(total)", "\(secs)s")
        case .connecting(let attempt):
            return L10n.t("ssh.reconnect.connecting", "\(attempt)/\(total)")
        case .authenticating(let attempt):
            return L10n.t("ssh.reconnect.auth", "\(attempt)/\(total)")
        }
    }

    private func overlayButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(primary ? p.priText : p.fog)
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(primary ? p.amber : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(primary ? Color.clear : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
