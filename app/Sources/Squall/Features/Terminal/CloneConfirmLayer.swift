import SwiftUI

// MARK: - 标签克隆确认层（1.3.0 条目三；多窗格标签克隆前确认聚焦窗格）

/// 范式与 SplitCloseConfirmLayer 同构：遮罩 / 窗格标记（signal 绿）/ 卡片三层。
/// 标记必须夹在遮罩之上、卡片之下（同收缩确认 2026-11-13 定案）；
/// 命中 gate 由外层 floatingLayerActive 聚合（契约 11，renameTabID 前科 6cf80fe）。
struct CloneConfirmLayer: View {
    @Environment(\.palette) private var p
    let layout: SplitNode
    let focusedPane: Int
    /// 卡片展示的连接目标（主机名；本地会话为标题）
    let hostLabel: String
    /// 侧栏占用宽（area 推导扣除，保证标记与窗格重合；1.3.0 评审 P1-4）
    var trailingInset: CGFloat = 0
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        GeometryReader { geo in
            let top = LayoutMetrics.titlebarHeight + LayoutMetrics.tabbarHeight
            let area = CGRect(x: LayoutMetrics.railWidth,
                              y: top,
                              width: max(0, geo.size.width - LayoutMetrics.railWidth - trailingInset),
                              height: max(0, geo.size.height - top))
            ZStack {
                Rectangle()
                    .fill(p.scrim)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onCancel)

                SplitCloseMarks(layout: layout, closing: [focusedPane], area: area,
                                markColor: p.signal,
                                markLabel: L10n.t("clone.confirm.marked"),
                                hatched: false)
                    .allowsHitTesting(false)

                SquallModal(title: L10n.t("clone.confirm.title"), width: 400,
                            showsScrim: false, onDismiss: onCancel) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L10n.t("clone.confirm.desc", hostLabel))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                                       onCancel: onCancel,
                                       confirmTitle: L10n.t("clone.confirm.ok"),
                                       onConfirm: onConfirm)
                    }
                }
            }
        }
        // 与其余弹窗一致的进场（卡片在层内常驻，过渡挂在整层上）
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }
}
