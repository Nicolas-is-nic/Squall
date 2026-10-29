import SwiftUI

// MARK: - 自绘右键菜单（5.8 anchor-ctx）
//
// ink2 边框 line 圆角 7 padding 5 最小宽 150；条目 12.5px hover 底 ink1 文字 amber，
// 危险条目 hover alert；副文字（快捷键）fog 10；分隔线 line；cap 栏目标注字距 1。
// 出现 0.12s scale 0.96 淡入。

enum ContextMenuEntry {
    case caption(String)
    case item(label: String, shortcut: String? = nil, danger: Bool = false, action: () -> Void)
    case separator
}

struct AnchorContextMenuView: View {
    @Environment(\.palette) private var p
    let entries: [ContextMenuEntry]
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                row(entry)
            }
        }
        .padding(5)
        .frame(minWidth: 150, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Radii.menu)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(p.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(p.popShadow.opacity),
                radius: p.popShadow.radius, y: p.popShadow.y)
        .fixedSize(horizontal: true, vertical: true)
        // 拦截菜单内点击（不透传到底层）
        .onTapGesture {}
    }

    @ViewBuilder
    private func row(_ entry: ContextMenuEntry) -> some View {
        switch entry {
        case .caption(let text):
            // 栏目标注：IBM Plex Mono 10 fog 字距 1，padding 4 14 2
            Text(text)
                .font(FontAssets.plexMono(10))
                .kerning(1)
                .foregroundStyle(p.fog)
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 2)
        case .item(let label, let shortcut, let danger, let action):
            ContextMenuRow(label: label, shortcut: shortcut, danger: danger, action: {
                action()
                onDismiss()
            })
        case .separator:
            // 分隔线：高 1 line，左右 margin 4/6
            Rectangle()
                .fill(p.line)
                .frame(height: 1)
                .padding(.leading, 4)
                .padding(.trailing, 6)
                .padding(.vertical, 3)
        }
    }
}

/// 菜单条目行：padding 6 14 圆角 4；hover 底 ink1 文字 amber / 危险 alert
private struct ContextMenuRow: View {
    @Environment(\.palette) private var p
    let label: String
    let shortcut: String?
    let danger: Bool
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 12.5))
                    .foregroundStyle(hover ? (danger ? p.alert : p.amber) : p.snow)
                    .lineLimit(1)
                Spacer(minLength: 12)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10))
                        .foregroundStyle(p.fog)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minWidth: 150, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Radii.small)
                    .fill(hover ? p.ink1 : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(label))
    }
}
