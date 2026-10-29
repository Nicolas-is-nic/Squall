import SwiftUI

// MARK: - Toast 通知（5.9 message-item）
//
// 顶部居中 top 52px，纵向堆叠间距 8；ink2 圆角 7；图标按类型着色，边框同色半透明；
// 动作链接 amber；出现/消失 0.18s；hover 不消失（暂停 4s 自动消失计时）。

struct ToastMessage: Identifiable {
    enum Kind {
        case success, warn, error, info

        var iconText: String {
            switch self {
            case .success: return "✓"
            case .warn: return "⚠"
            case .error: return "✕"
            case .info: return "i"
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let text: String
    var actionLabel: String?
    var action: (() -> Void)?
}

@MainActor
final class ToastManager: ObservableObject {
    static let shared = ToastManager()
    @Published private(set) var toasts: [ToastMessage] = []
    private var timers: [UUID: Task<Void, Never>] = [:]

    /// 弹 toast（默认 4s 自动消失；hover 暂停）
    func show(_ kind: ToastMessage.Kind, _ text: String,
              actionLabel: String? = nil, action: (() -> Void)? = nil) {
        let toast = ToastMessage(kind: kind, text: text,
                                 actionLabel: actionLabel, action: action)
        toasts.append(toast)
        scheduleDismiss(toast.id)
    }

    private func scheduleDismiss(_ id: UUID) {
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.dismiss(id)
        }
    }

    /// hover 暂停 / 离开恢复
    func setHovering(_ id: UUID, _ hovering: Bool) {
        if hovering {
            timers[id]?.cancel()
        } else {
            scheduleDismiss(id)
        }
    }

    func dismiss(_ id: UUID) {
        timers[id]?.cancel()
        timers.removeValue(forKey: id)
        withAnimation(.easeOut(duration: 0.18)) {
            toasts.removeAll { $0.id == id }
        }
    }
}

/// 全局 toast 层（挂窗口顶部）
struct ToastOverlay: View {
    @ObservedObject private var manager = ToastManager.shared

    var body: some View {
        VStack(spacing: 8) {
            ForEach(manager.toasts) { toast in
                ToastView(message: toast)
            }
        }
        .padding(.top, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(!manager.toasts.isEmpty)
        .animation(.easeOut(duration: 0.18), value: manager.toasts.map(\.id))
    }
}

/// 单条 toast：ink2 底 + 类型色边框 + 左侧图标
struct ToastView: View {
    @Environment(\.palette) private var p
    let message: ToastMessage

    var body: some View {
        HStack(spacing: 8) {
            Text(message.kind.iconText)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(accentColor)
            Text(message.text)
                .font(.system(size: 12.5))
                .foregroundStyle(p.snow)
                .lineLimit(3)
            if let label = message.actionLabel {
                Button(action: {
                    message.action?()
                    ToastManager.shared.dismiss(message.id)
                }) {
                    Text(label)
                        .font(.system(size: 12))
                        .foregroundStyle(p.amber)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: Radii.menu)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(borderColor, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(p.toastShadow.opacity),
                radius: p.toastShadow.radius, y: p.toastShadow.y)
        .onHover { ToastManager.shared.setHovering(message.id, $0) }
        .onTapGesture { ToastManager.shared.dismiss(message.id) }
    }

    private var accentColor: Color {
        switch message.kind {
        case .success: return p.signal
        case .warn: return p.amber
        case .error: return p.alert
        case .info: return p.fog
        }
    }

    private var borderColor: Color {
        switch message.kind {
        case .success: return p.toastSuccessBorder
        case .warn: return p.toastWarnBorder
        case .error: return p.toastErrorBorder
        case .info: return p.line
        }
    }
}
