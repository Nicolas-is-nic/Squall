import SwiftUI

// MARK: - 标题栏（5.1 titlebar）

/// 高 40，ink1 底，左 padding 84（红黄绿区）；整条可拖拽（WindowDragArea 接管，
/// 窗口背景拖拽已关闭以免抢走终端拖选与分隔条拖动）。全屏时系统自动隐藏标题栏。
struct TitlebarView: View {
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 8) {
            // 品牌：IBM Plex Mono 13 粗体 amber，字距 2
            Text(L10n.t("app.brand"))
                .font(FontAssets.plexMono(13).bold())
                .kerning(2)
                .foregroundStyle(p.amber)
            // 副标题：11px fog 非粗体
            Text(L10n.t("app.brandSub"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
            Spacer()
        }
        .padding(.leading, LayoutMetrics.titlebarTrafficPadding)
        .frame(maxWidth: .infinity)
        .frame(height: LayoutMetrics.titlebarHeight)
        .background(p.ink1)
        .background(WindowDragArea())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 标题栏拖拽区（窗口背景拖拽关闭后接管整条标题栏拖动）

/// 透明 NSView：mouseDown 直接驱动窗口拖动；按钮（红黄绿/无）在其上时优先命中。
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
