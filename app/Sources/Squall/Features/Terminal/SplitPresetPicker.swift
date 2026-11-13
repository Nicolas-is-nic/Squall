import SwiftUI

// MARK: - 分屏预设图示选择器（方案 B：缩略图 + 常显文字）

/// 分屏预设选择面板：3 列 × 3 行磁贴，缩略图由 SplitLayoutMath 从布局树实时生成，
/// 因此图示与真实布局永不漂移，新增预设自动出现对应图示（2026-11-13 定案）
struct SplitPresetPicker: View {
    @Environment(\.palette) private var p
    let currentLayout: SplitNode
    let onPick: (SplitPreset) -> Void

    @State private var hovered: SplitPreset?

    private let tileW: CGFloat = 72
    private let tileH: CGFloat = 44
    private let gap: CGFloat = 6
    private let pad: CGFloat = 10
    private let columns = 3
    /// 缩略图尺寸（磁贴内缩 4，底部留文字行）
    private let thumbW: CGFloat = 64
    private let thumbH: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("split.toggle"))
                .font(FontAssets.plexMono(10))
                .kerning(1)
                .foregroundStyle(p.fog)
                .padding(.leading, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileW), spacing: gap), count: columns),
                      alignment: .leading, spacing: gap) {
                ForEach(SplitPreset.allCases) { preset in
                    tile(preset)
                }
            }
        }
        .padding(pad)
        .background(
            RoundedRectangle(cornerRadius: Radii.menu)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(p.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                radius: p.modalShadow.radius, y: p.modalShadow.y)
    }

    private func tile(_ preset: SplitPreset) -> some View {
        let isCurrent = preset.matches(currentLayout)
        let isHover = hovered == preset
        return Button {
            onPick(preset)
        } label: {
            VStack(spacing: 2) {
                thumbnail(preset, active: isCurrent, hover: isHover)
                    .frame(width: thumbW, height: thumbH)
                    .padding(.top, 4)
                Text(preset.label)
                    .font(.system(size: 9.5))
                    .foregroundStyle(isCurrent ? p.amber : p.fog)
                    .lineLimit(1)
                    .padding(.bottom, 4)
            }
            .frame(width: tileW, height: tileH)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill((isCurrent || isHover) ? p.ink1 : p.ink0)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke((isCurrent || isHover) ? p.amber : p.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? preset : nil }
        .help(preset.label)
    }

    /// 缩略图：同一份布局算法在小矩形上求窗格块，块间留 2pt 缝隙
    private func thumbnail(_ preset: SplitPreset, active: Bool, hover: Bool) -> some View {
        let area = CGRect(x: 0, y: 0, width: thumbW, height: thumbH)
        let blocks = SplitLayoutMath.panes(preset.build(), in: area)
        let fill: Color = active ? p.amber.opacity(0.9)
            : hover ? p.amber.opacity(0.55) : p.dot
        return ZStack(alignment: .topLeading) {
            ForEach(blocks, id: \.index) { block in
                RoundedRectangle(cornerRadius: 1)
                    .fill(fill)
                    .frame(width: max(1, block.rect.width - 2),
                           height: max(1, block.rect.height - 2))
                    .offset(x: block.rect.minX + 1, y: block.rect.minY + 1)
            }
        }
        .frame(width: thumbW, height: thumbH, alignment: .topLeading)
    }
}
