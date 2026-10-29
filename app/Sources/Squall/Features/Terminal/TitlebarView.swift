import SwiftUI

// MARK: - 标题栏（5.1 anchor-titlebar）

/// 高 40，ink1 底，左 padding 84（红黄绿区），整条可拖拽（isMovableByWindowBackground）。
/// 全屏时系统自动隐藏标题栏。
struct TitlebarView: View {
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 8) {
            // 品牌：IBM Plex Mono 13 粗体 amber，字距 2
            Text(L10n.t("anchor.brand"))
                .font(FontAssets.plexMono(13).bold())
                .kerning(2)
                .foregroundStyle(p.amber)
            // 副标题：11px fog 非粗体
            Text(L10n.t("anchor.brandSub"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
            Spacer()
        }
        .padding(.leading, LayoutMetrics.titlebarTrafficPadding)
        .frame(maxWidth: .infinity)
        .frame(height: LayoutMetrics.titlebarHeight)
        .background(p.ink1)
        .accessibilityElement(children: .combine)
    }
}
