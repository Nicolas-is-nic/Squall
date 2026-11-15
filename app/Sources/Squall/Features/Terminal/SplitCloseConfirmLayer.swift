import SwiftUI

// MARK: - 分屏收缩确认（遮罩 / 红色窗格标记 / 卡片 三层）

/// 收缩分屏前的确认层。
/// 标记必须夹在遮罩之上、卡片之下：若画在窗格内部，会被 45% 遮罩压暗成死红而失去警示作用
/// （2026-11-13 定案；遮罩因此从 SquallModal 内部拆出，用 showsScrim: false 接管）
struct SplitCloseConfirmLayer: View {
    @Environment(\.palette) private var p
    let preset: SplitPreset
    let layout: SplitNode
    let paneCount: Int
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

                SplitCloseMarks(layout: layout, closing: closing, area: area)
                    .allowsHitTesting(false)

                SquallModal(title: L10n.t("split.confirm.title"), width: 400,
                            showsScrim: false, onDismiss: onCancel) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L10n.t("split.confirm.message", preset.label))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                                       onCancel: onCancel,
                                       confirmTitle: L10n.t("split.confirm.ok"),
                                       confirmDanger: true,
                                       onConfirm: onConfirm)
                    }
                }
            }
        }
        // 与其余弹窗一致的进场（卡片在层内常驻，过渡挂在整层上）
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }

    /// 将被关闭的窗格索引：与 SessionStore.applyPreset 的 panes.suffix(have - need) 严格一致
    private var closing: Set<Int> {
        let need = preset.paneCount
        guard paneCount > need else { return [] }
        return Set(need..<paneCount)
    }
}

// MARK: - 被关窗格的红色标记（方案 C：蒙层 + 密斜线 + 内描边 + 药丸标签）

struct SplitCloseMarks: View {
    @Environment(\.palette) private var p
    let layout: SplitNode
    let closing: Set<Int>
    /// 内容区矩形（窗口坐标系）
    let area: CGRect
    /// 标记色（nil=警示红；克隆确认传 signal 绿，1.3.0 复用）
    var markColor: Color? = nil
    /// 药丸标签文案（nil=默认「将被关闭」）
    var markLabel: String? = nil
    /// 密斜线（删除语义；克隆确认为 false）
    var hatched = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(SplitLayoutMath.panes(layout, in: area).filter { closing.contains($0.index) },
                    id: \.index) { item in
                mark(item.rect)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func mark(_ rect: CGRect) -> some View {
        // 参数化标记（1.3.0）：收缩=红+斜线「将被关闭」；克隆=绿无斜线「将复制」
        let color = markColor ?? p.alert
        let label = markLabel ?? L10n.t("split.confirm.marked")
        return ZStack(alignment: .top) {
            // 蒙层（+ 删除语义密斜线）
            RoundedRectangle(cornerRadius: 2)
                .fill(color.opacity(0.10))
                .overlay(Group {
                    if hatched {
                        HatchLines(color: color.opacity(0.20), spacing: 6)
                    }
                })
            // 内描边
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(color.opacity(0.95), lineWidth: 2)
            // 药丸标签
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(p.priText)
                .padding(.horizontal, 10)
                .frame(height: 18)
                .background(Capsule().fill(color))
                .padding(.top, 8)
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
        .allowsHitTesting(false)
    }
}

// MARK: - 45 度斜线填充（Canvas 绘制，不引资源文件）

struct HatchLines: View {
    let color: Color
    /// 线间距（pt）
    let spacing: CGFloat

    var body: some View {
        Canvas { context, size in
            let step = max(2, spacing)
            let span = size.width + size.height
            var x = -size.height
            while x < span {
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x + size.height, y: size.height))
                context.stroke(path, with: .color(color), lineWidth: 1)
                x += step
            }
        }
    }
}
