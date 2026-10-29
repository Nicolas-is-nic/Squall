import SwiftUI

// MARK: - 遥测侧栏（5.2 anchor-rail）

/// 宽 212 固定，ink1 底，右边框 1px line，内 padding 12。
/// 本期无数据源：TARGET 区块仅画占位态；TREND 不画（方案 5.2）。
/// 底部（推底）：脚注 + 设置按钮（hover 文字与边框变 amber）。
struct RailView: View {
    @Environment(\.palette) private var p
    let onOpenSettings: () -> Void

    @State private var settingsHover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // TARGET 区块（5.2 连接态结构预留：标题 + 圆点 + kv 行；本期占位态）
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    capText(L10n.t("rail.target"))
                    // 在线圆点：无会话不显示（数据接入里程碑再启用）
                }
                .padding(.bottom, 6)
                Text(L10n.t("rail.noSession"))
                    .font(.system(size: 10))
                    .foregroundStyle(p.fog.opacity(0.7))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)

            Spacer(minLength: 0)

            // 底部：脚注 + 设置按钮
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("rail.foot"))
                    .font(FontAssets.plexMono(10))
                    .foregroundStyle(p.tertiaryText)
                Button(action: onOpenSettings) {
                    Text(L10n.t("settings.title"))
                        .font(.system(size: 12))
                        .foregroundStyle(settingsHover ? p.amber : p.fog)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(settingsHover ? p.amber : p.line, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { settingsHover = $0 }
                .animation(p.hoverAnimation, value: settingsHover)
                .accessibilityLabel(Text(L10n.t("settings.title")))
            }
        }
        .padding(12)
        .frame(width: LayoutMetrics.railWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(p.ink1)
        .overlay(alignment: .trailing) {
            Rectangle().fill(p.line).frame(width: 1)
        }
    }

    /// 区块标题 cap：IBM Plex Mono 10 fog 全大写 字距 2（3.4）
    private func capText(_ key: String) -> some View {
        Text(key)
            .font(FontAssets.plexMono(10))
            .kerning(2)
            .textCase(.uppercase)
            .foregroundStyle(p.fog)
    }
}
