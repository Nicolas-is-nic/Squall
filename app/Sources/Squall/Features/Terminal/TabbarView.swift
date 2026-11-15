import SwiftUI
import UniformTypeIdentifiers

// MARK: - Tab 条（5.3 tabbar）

/// 高 40，ink1 底，下边框 1px line，横向 padding 10，元素间距 6。
/// 布局：连接管理器钮 | tab 列表（横向滚动）| 新建钮 | 弹性空隙 | 昼夜切换。
struct TabbarView: View {
    @Environment(\.palette) private var p
    @ObservedObject var theme = ThemeManager.shared
    let tabs: [SessionStore.TabItem]
    @Binding var selectedID: UUID?
    let onOpenManager: () -> Void
    let onNewTab: () -> Void
    /// SFTP 双栏开关（仅选中 SSH 会话可用；M2）
    var sftpAvailable = false
    var sftpActive = false
    var onToggleSftp: () -> Void = {}
    /// 隧道面板开关（M3；选中 SSH 会话可用）
    var tunnelAvailable = false
    var onToggleTunnels: () -> Void = {}
    /// 分屏预设（M5a；有选中 tab 时可用）
    var splitAvailable = false
    /// 预设下拉是否展开（按钮高亮用；下拉本体由主窗口承载）
    var splitMenuOpen = false
    var onToggleSplitMenu: () -> Void = {}
    let onSelect: (UUID) -> Void
    let onClose: (UUID) -> Void
    /// 右键重命名入口
    /// 右键重命名入口
    var onRenameTab: (UUID) -> Void = { _ in }
    /// 右键克隆窗格入口（1.3.0 条目三）
    var onCloneTab: (UUID) -> Void = { _ in }
    /// 克隆可用性（聚焦窗格有活动会话才可克隆）
    var canCloneTab: (UUID) -> Bool = { _ in true }
    /// 拖动排序（拖动中的 id, 目标 id）
    var onMoveTab: (UUID, UUID) -> Void = { _, _ in }
    /// 正在拖动的 tab（onDrag/dropEntered 交接）
    @State private var draggedTabID: UUID?

    var body: some View {
        HStack(spacing: 6) {
            managerButton
            tabsStrip
            newTabButton
            Spacer(minLength: 0)
            sftpButton
            tunnelButton
            splitButton
            themeButton
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: LayoutMetrics.tabbarHeight)
        .background(p.ink1)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 连接管理器按钮（5.3 mgr-btn）

    @State private var mgrHover = false

    private var managerButton: some View {
        Button(action: onOpenManager) {
            HStack(spacing: 6) {
                SquallIcon(kind: .folderOpen, side: 12)
                Text(L10n.t("mgr.open"))
                    .font(.system(size: 12))
            }
            .fixedSize()
            .foregroundStyle(mgrHover ? p.amber : p.fog)
            .padding(.horizontal, 10)
            .frame(height: LayoutMetrics.mgrBtnHeight)
            .overlay(
                RoundedRectangle(cornerRadius: Radii.button)
                    .stroke(p.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { mgrHover = $0 }
        .animation(p.hoverAnimation, value: mgrHover)
        .accessibilityLabel(Text(L10n.t("mgr.open")))
    }

    // MARK: tab 列表（不换行，超出横向滚动，隐藏滚动条）

    private var tabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(tabs) { item in
                    TabChipView(
                        title: item.title,
                        selected: item.id == selectedID,
                        onSelect: { onSelect(item.id) },
                        onClose: { onClose(item.id) },
                        onRename: { onRenameTab(item.id) },
                        onClone: { onCloneTab(item.id) },
                        cloneDisabled: !canCloneTab(item.id)
                    )
                    .onDrag {
                        draggedTabID = item.id
                        return NSItemProvider(object: item.id.uuidString as NSString)
                    }
                    .onDrop(of: [.text], delegate: TabReorderDrop(
                        targetID: item.id,
                        draggedID: $draggedTabID,
                        onMove: onMoveTab))
                }
            }
            .padding(.vertical, 1) // 防止 29px tab 在 40px 条内被裁剪阴影
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    // MARK: 新建按钮（5.3 newtab：26×26 虚线边框，点击回 home 页）

    @State private var newTabHover = false

    private var newTabButton: some View {
        Button(action: onNewTab) {
            Text("+")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(newTabHover ? p.amber : p.fog)
                .frame(width: LayoutMetrics.newtabSize, height: LayoutMetrics.newtabSize)
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.button)
                        .strokeBorder(newTabHover ? p.amber : p.line,
                                      style: StrokeStyle(lineWidth: 1, dash: [3])
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { newTabHover = $0 }
        .animation(p.hoverAnimation, value: newTabHover)
        .accessibilityLabel(Text(L10n.t("terminal.newLocal")))
    }

    // MARK: SFTP 开关（M2：药丸钮，选中 SSH 会话可用；active 时 amber）

    @State private var sftpHover = false

    private var sftpButton: some View {
        Button(action: onToggleSftp) {
            HStack(spacing: 6) {
                SquallIcon(kind: .folder, side: 12)
                Text(L10n.t("sftp.toggle"))
                    .font(.system(size: 12))
            }
            .fixedSize()
            .foregroundStyle(!sftpAvailable ? p.dot : (sftpActive ? p.amber : (sftpHover ? p.amber : p.fog)))
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.themeBtnHeight)
            .overlay(Capsule().stroke(!sftpAvailable ? p.line : (sftpActive || sftpHover ? p.amber : p.line), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!sftpAvailable)
        .onHover { sftpHover = $0 }
        .animation(p.hoverAnimation, value: sftpHover)
        .accessibilityLabel(Text(L10n.t("sftp.toggle")))
    }

    // MARK: 隧道开关（M3：药丸钮）

    @State private var tunnelHover = false

    private var tunnelButton: some View {
        Button(action: onToggleTunnels) {
            HStack(spacing: 6) {
                Text("L/R/D")
                    .font(.system(size: 11, design: .monospaced))
                Text(L10n.t("tunnel.toggle"))
                    .font(.system(size: 12))
            }
            .fixedSize()
            .foregroundStyle(!tunnelAvailable ? p.dot : (tunnelHover ? p.amber : p.fog))
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.themeBtnHeight)
            .overlay(Capsule().stroke(!tunnelAvailable ? p.line : (tunnelHover ? p.amber : p.line), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!tunnelAvailable)
        .onHover { tunnelHover = $0 }
        .animation(p.hoverAnimation, value: tunnelHover)
        .accessibilityLabel(Text(L10n.t("tunnel.toggle")))
    }

    // MARK: 分屏预设菜单（M5a：药丸钮 + 布局预设下拉）

    @State private var splitHover = false

    private var splitButton: some View {
        Button(action: onToggleSplitMenu) {
            Text(L10n.t("split.toggle"))
                .font(.system(size: 12))
                .fixedSize()
                .foregroundStyle(!splitAvailable ? p.dot
                                 : (splitMenuOpen || splitHover ? p.amber : p.fog))
                .padding(.horizontal, 12)
                .frame(height: LayoutMetrics.themeBtnHeight)
                .overlay(Capsule().stroke(!splitAvailable ? p.line
                                           : (splitMenuOpen || splitHover ? p.amber : p.line),
                                           lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!splitAvailable)
        .onHover { splitHover = $0 }
        .animation(p.hoverAnimation, value: splitHover)
        .accessibilityLabel(Text(L10n.t("split.toggle")))
    }

    // MARK: 昼夜切换（5.3 theme-btn：高 26 药丸；亮色显「黑夜」+月亮，暗色显「白天」+太阳）

    @State private var themeHover = false

    private var themeButton: some View {
        Button(action: { theme.toggle() }) {
            HStack(spacing: 6) {
                SquallIcon(kind: theme.kind == .light ? .moon : .sun, side: 12)
                Text(theme.kind == .light ? L10n.t("theme.toLight") : L10n.t("theme.toDark"))
                    .font(.system(size: 12))
            }
            .fixedSize()
            .foregroundStyle(themeHover ? p.amber : p.fog)
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.themeBtnHeight)
            .overlay(Capsule().stroke(themeHover ? p.amber : p.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { themeHover = $0 }
        .animation(p.hoverAnimation, value: themeHover)
        .accessibilityLabel(Text(L10n.t("theme.toLight")))
    }
}

// MARK: - 单个 tab（5.3：高 29 圆角 6，状态点 + 标题 + 关闭钮）

struct TabChipView: View {
    @Environment(\.palette) private var p
    let title: String
    let selected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onRename: () -> Void
    let onClone: () -> Void
    var cloneDisabled = false

    @State private var rowHover = false
    @State private var closeHover = false

    var body: some View {
        HStack(spacing: 7) {
            // 状态点：6px，激活 signal + 光晕，默认 dot
            Circle()
                .fill(selected ? p.signal : p.dot)
                .frame(width: 6, height: 6)
                .shadow(color: selected ? p.signal.opacity(0.9) : .clear, radius: 3)

            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(selected ? p.snow : p.fog)
                .lineLimit(1)
                .frame(maxWidth: 140, alignment: .leading)

            closeButton
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.tabHeight)
        .background(
            RoundedRectangle(cornerRadius: Radii.tab)
                .fill(selected ? p.ink2 : Color.clear)
        )
        .overlay(
            // 激活 tab：ink2 底 + 内描边 1px line
            RoundedRectangle(cornerRadius: Radii.tab)
                .stroke(selected ? p.line : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { rowHover = $0 }
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button(L10n.t("tab.rename")) { onRename() }
            Button(L10n.t("ctx.cloneTab")) { onClone() }
                .disabled(cloneDisabled)
        }
        .animation(p.hoverAnimation, value: rowHover)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(Text(title))
        .accessibilityAction(named: Text(L10n.t("tab.close"))) { onClose() }
    }

    /// 关闭钮：16×16，默认透明（hover 所在 tab 显现）；hover 红
    private var closeButton: some View {
        Button(action: onClose) {
            Text("×")
                .font(.system(size: 13))
                .foregroundStyle(closeHover ? p.closeHoverText : p.fog)
                .frame(width: LayoutMetrics.tabCloseSize, height: LayoutMetrics.tabCloseSize)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(closeHover ? p.closeHoverBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(rowHover ? 1 : 0)
        .onHover { closeHover = $0 }
        .animation(p.hoverAnimation, value: closeHover)
        .accessibilityLabel(Text(L10n.t("tab.close")))
    }
}

/// tab 拖动排序（dropEntered 时即时换位；松手结束）
struct TabReorderDrop: DropDelegate {
    let targetID: UUID
    @Binding var draggedID: UUID?
    let onMove: (UUID, UUID) -> Void

    func dropEntered(info: DropInfo) {
        guard let draggedID, draggedID != targetID else { return }
        onMove(draggedID, targetID)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedID = nil
        return true
    }
}
