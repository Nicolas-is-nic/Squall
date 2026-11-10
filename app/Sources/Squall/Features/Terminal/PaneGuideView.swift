import SwiftUI

// MARK: - 空窗格引导页（M5a：分屏槽位未连接时选择打开内容）

/// 空窗格：本地终端 / 连接主机（分屏新增窗格与断线回退共用）
struct PaneGuideView: View {
    @Environment(\.palette) private var p
    let onLocal: () -> Void
    let onConnectHost: () -> Void

    @State private var localHover = false
    @State private var hostHover = false

    var body: some View {
        VStack(spacing: 14) {
            Text(L10n.t("paneGuide.title"))
                .font(FontAssets.plexMono(11))
                .kerning(1)
                .foregroundStyle(p.fog)
            Text(L10n.t("paneGuide.desc"))
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
            HStack(spacing: 10) {
                choice(L10n.t("paneGuide.local"), hover: $localHover, action: onLocal)
                choice(L10n.t("paneGuide.host"), hover: $hostHover, action: onConnectHost)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(p.termBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(p.line, lineWidth: 1)
        )
        .contentShape(Rectangle())
    }

    /// 引导选择药丸钮（与 tabbar 动作钮同款：Capsule 描边，hover amber）
    private func choice(_ title: String, hover: Binding<Bool>, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(hover.wrappedValue ? p.amber : p.snow)
                .padding(.horizontal, 14)
                .frame(height: LayoutMetrics.themeBtnHeight)
                .overlay(Capsule().stroke(hover.wrappedValue ? p.amber : p.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.wrappedValue = $0 }
        .animation(p.hoverAnimation, value: hover.wrappedValue)
    }
}
