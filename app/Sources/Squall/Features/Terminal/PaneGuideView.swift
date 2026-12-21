import SwiftUI

// MARK: - 空窗格引导页（M5a：分屏槽位未连接时选择打开内容）

/// 空窗格：本地终端 / 连接主机（分屏新增窗格与断线回退共用）
struct PaneGuideView: View {
    @Environment(\.palette) private var p
    let onLocal: () -> Void
    let onConnectHost: () -> Void

    @State private var localHover = false
    @State private var hostHover = false

    private enum LayoutMode {
        case horizontalFull   // 横排完整文字
        case verticalFull     // 竖排完整文字
        case verticalShort    // 竖排短名称（本地/主机）
        case compactIcons     // 极窄：可区分紧凑图标（带提示与无障碍名称）
    }

    var body: some View {
        GeometryReader { geo in
            let mode = layoutMode(width: geo.size.width, height: geo.size.height)
            let showTitle = (mode == .horizontalFull || mode == .verticalFull || mode == .verticalShort)
                && geo.size.height >= 130
            let showDesc = mode == .horizontalFull && geo.size.height >= 180
            let compact = mode == .compactIcons
            Group {
                if compact {
                    compactChoices(stacked: geo.size.width < 64)
                } else {
                    VStack(spacing: 14) {
                        if showTitle {
                            Text(L10n.t("paneGuide.title"))
                                .font(FontAssets.plexMono(11))
                                .kerning(1)
                                .foregroundStyle(p.fog)
                        }
                        if showDesc {
                            Text(L10n.t("paneGuide.desc"))
                                .font(.system(size: 12))
                                .foregroundStyle(p.fog)
                                .multilineTextAlignment(.center)
                        }
                        if mode == .horizontalFull {
                            HStack(spacing: 10) {
                                choice(L10n.t("paneGuide.local"), short: false,
                                       hover: $localHover, action: onLocal)
                                choice(L10n.t("paneGuide.host"), short: false,
                                       hover: $hostHover, action: onConnectHost)
                            }
                        } else {
                            VStack(spacing: 8) {
                                choice(L10n.t("paneGuide.local"), short: mode == .verticalShort,
                                       hover: $localHover, action: onLocal)
                                choice(L10n.t("paneGuide.host"), short: mode == .verticalShort,
                                       hover: $hostHover, action: onConnectHost)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // 极窄时确保内容整体位于右上角窗格关闭钮下方（在固定窗格尺寸内留出避让空间）
            .padding(.top, compact ? 32 : 0)
            .frame(width: geo.size.width, height: geo.size.height)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 按当前窗格可用尺寸逐级降级：横排完整文字 → 竖排完整文字 → 短名称 → 紧凑图标
    private func layoutMode(width: CGFloat, height: CGFloat) -> LayoutMode {
        if width >= 180 { return .horizontalFull }
        if width >= 116 { return height >= 120 ? .verticalFull : .verticalShort }
        if width >= 72 { return .verticalShort }
        return .compactIcons
    }

    /// 引导选择药丸钮（与 tabbar 动作钮同款：Capsule 描边，hover amber）
    private func choice(_ title: String, short: Bool, hover: Binding<Bool>,
                        action: @escaping () -> Void) -> some View {
        let fullLabel = title
        let display = short ? (title == L10n.t("paneGuide.local")
                               ? L10n.t("paneGuide.localShort")
                               : L10n.t("paneGuide.hostShort")) : title
        return Button(action: action) {
            Text(display)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(hover.wrappedValue ? p.amber : p.snow)
                .padding(.horizontal, short ? 10 : 14)
                .frame(height: LayoutMetrics.themeBtnHeight)
                .overlay(Capsule().stroke(hover.wrappedValue ? p.amber : p.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(false)
        .onHover { hover.wrappedValue = $0 }
        .animation(p.hoverAnimation, value: hover.wrappedValue)
        .help(fullLabel)
        .accessibilityLabel(Text(fullLabel))
    }

    /// 极窄模式：本地用桌面图标，主机用文件夹图标，二者可区分且保留完整提示/无障碍名称
    private func compactChoices(stacked: Bool) -> some View {
        let localTitle = L10n.t("paneGuide.local")
        let hostTitle = L10n.t("paneGuide.host")
        return Group {
            if stacked {
                VStack(spacing: 6) {
                    compactButton(icon: .desktop, title: localTitle, hover: $localHover, action: onLocal)
                    compactButton(icon: .folderOpen, title: hostTitle, hover: $hostHover,
                                  action: onConnectHost)
                }
            } else {
                HStack(spacing: 6) {
                    compactButton(icon: .desktop, title: localTitle, hover: $localHover, action: onLocal)
                    compactButton(icon: .folderOpen, title: hostTitle, hover: $hostHover,
                                  action: onConnectHost)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func compactButton(icon: SquallIconKind, title: String, hover: Binding<Bool>,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SquallIcon(kind: icon, side: 12)
                .foregroundStyle(hover.wrappedValue ? p.amber : p.snow)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(hover.wrappedValue ? p.ink2 : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(hover.wrappedValue ? p.amber : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.wrappedValue = $0 }
        .animation(p.hoverAnimation, value: hover.wrappedValue)
        .help(title)
        .accessibilityLabel(Text(title))
    }
}
