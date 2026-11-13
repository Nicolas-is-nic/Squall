import SwiftUI

// MARK: - 模态弹窗（5.10 ant-modal 风格）
//
// 遮罩 rgba(5,8,13,0.45)；居中弹窗 ink2 边框 line 圆角 8 大阴影，宽 420（内容定）；
// 结构：标题 15px 600 snow + 内容 + 按钮行；出现 0.18s scale 0.98；Esc/点遮罩关闭。

struct SquallModal<Content: View>: View {
    @Environment(\.palette) private var p
    let title: String
    var width: CGFloat = 420
    /// 是否自绘遮罩：分屏收缩确认需要把红色窗格标记夹在遮罩与卡片之间，由外层自建遮罩层时传 false
    var showsScrim = true
    let onDismiss: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            // 遮罩
            if showsScrim {
                Rectangle()
                    .fill(p.scrim)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onDismiss)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.snow)
                content()
            }
            .padding(20)
            .frame(width: width, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Radii.panel)
                    .fill(p.ink2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radii.panel)
                    .stroke(p.line, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                    radius: p.modalShadow.radius, y: p.modalShadow.y)
        }
        .background {
            // Esc 关闭（5.10 交互底线）
            Button("") { onDismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }
}

/// 模态按钮行（右对齐：普通 + pri/危险）
struct ModalButtonRow: View {
    let cancelTitle: String
    let onCancel: () -> Void
    var extraTitle: String = ""
    var onExtra: (() -> Void)?
    var confirmTitle: String = ""
    /// 确认钮置灰禁点（幂等：任务进行中防重复提交）
    var confirmDisabled = false
    var confirmDanger = false
    var onConfirm: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            if !extraTitle.isEmpty {
                SquallButton(title: extraTitle) { onExtra?() }
            }
            Spacer()
            SquallButton(title: cancelTitle) { onCancel() }
            if !confirmTitle.isEmpty, onConfirm != nil {
                if confirmDanger {
                    DangerButton(title: confirmTitle) { onConfirm?() }
                } else {
                    SquallPrimaryButton(title: confirmTitle, disabled: confirmDisabled) { onConfirm?() }
                }
            }
        }
    }
}

/// 危险主按钮（红底；用于「拒绝」等确认性危险操作）
struct DangerButton: View {
    @Environment(\.palette) private var p
    let title: String
    var action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Radii.button)
                        .fill(hover ? p.alert.opacity(0.85) : p.alert)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}
