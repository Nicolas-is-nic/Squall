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
    /// 是否按容器可用区域自适应（全窗口/窗格浮层为 true；sheet 根视图传 false，保留内容固有尺寸）
    var adaptsToAvailable = true
    let onDismiss: () -> Void
    /// Esc 关闭动作（默认同 onDismiss；窗口级提示可据此只对聚焦槽位生效）
    var onEsc: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if adaptsToAvailable {
                GeometryReader { geo in
                    // 按可用区域自适应：窄窗格收窄卡片，过高内容改为滚动，操作按钮由 ModalButtonRow 纵排回落
                    let cardWidth = min(width, max(200, geo.size.width - 32))
                    let maxHeight = max(120, geo.size.height - 32)
                    ZStack {
                        if showsScrim {
                            Rectangle()
                                .fill(p.scrim)
                                .contentShape(Rectangle())
                                .onTapGesture(perform: onDismiss)
                        }
                        ViewThatFits(in: .vertical) {
                            modalCard(width: cardWidth)
                            ScrollView {
                                modalCard(width: cardWidth)
                            }
                            .frame(width: cardWidth)
                        }
                        .frame(width: geo.size.width, height: maxHeight)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            } else {
                // sheet 根视图：GeometryReader 无固有尺寸会把 sheet 压成最小尺寸，这里保持卡片固有大小
                ZStack {
                    if showsScrim {
                        Rectangle()
                            .fill(p.scrim)
                            .contentShape(Rectangle())
                            .onTapGesture(perform: onDismiss)
                    }
                    modalCard(width: width)
                }
            }
        }
        .background {
            // Esc 关闭（5.10 交互底线）
            Button("") { (onEsc ?? onDismiss)() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }

    private func modalCard(width cardWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.snow)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(20)
        .frame(width: cardWidth, alignment: .leading)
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
        // 宽度足够时横排；空间不足时纵排操作，避免按钮被裁切或挤压文字
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                if !extraTitle.isEmpty {
                    SquallButton(title: extraTitle) { onExtra?() }
                }
                Spacer(minLength: 0)
                cancelButton
                confirmButton
            }
            VStack(alignment: .trailing, spacing: 8) {
                if !extraTitle.isEmpty {
                    SquallButton(title: extraTitle) { onExtra?() }
                }
                cancelButton
                confirmButton
            }
        }
    }

    private var cancelButton: some View {
        SquallButton(title: cancelTitle) { onCancel() }
    }

    @ViewBuilder
    private var confirmButton: some View {
        if !confirmTitle.isEmpty, onConfirm != nil {
            if confirmDanger {
                DangerButton(title: confirmTitle) { onConfirm?() }
            } else {
                SquallPrimaryButton(title: confirmTitle, disabled: confirmDisabled) { onConfirm?() }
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
