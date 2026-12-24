import SwiftUI
import UniformTypeIdentifiers

// MARK: - Tab 条（5.3 tabbar）

/// 标签栏高 40 点，右侧快速命令紧跟分屏，侧栏开合时保持原位。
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
    @Binding var showThemeMenu: Bool
    var themeMenuBlocked: Bool
    /// 快速命令侧栏入口（终端页可用；首页/SFTP 置灰占位，保持固定位置）
    var quickCommandsAvailable = false
    var quickCommandsActive = false
    var onToggleQuickCommands: () -> Void = {}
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
        GeometryReader { geo in
            // 窄窗先收起隧道类型和主题文字，为活动标签保留空间。
            let compact = geo.size.width < 900
            HStack(spacing: 6) {
                managerButton
                tabsStrip.frame(minWidth: 112)
                newTabButton
                Spacer(minLength: 0)
                sftpButton
                tunnelButton(showKind: !compact)
                splitButton
                quickCommandsButton
                themeButton(showText: !compact)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: LayoutMetrics.tabbarHeight)
        }
        .frame(height: LayoutMetrics.tabbarHeight)
        .background(p.ink1)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 连接管理器按钮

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

    private func tunnelButton(showKind: Bool) -> some View {
        Button(action: onToggleTunnels) {
            HStack(spacing: showKind ? 6 : 0) {
                if showKind {
                    Text("L/R/D")
                        .font(.system(size: 11, design: .monospaced))
                }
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

    // MARK: 快速命令侧栏入口（位于「分屏」与主题之间；首页/SFTP 置灰占位且不高亮）

    @State private var quickCmdHover = false

    private var quickCommandsButton: some View {
        let active = quickCommandsAvailable && quickCommandsActive
        let highlighted = active || (quickCommandsAvailable && quickCmdHover)
        let prompt = Text(verbatim: ">_")
            .font(FontAssets.plexMono(12).bold())
            .foregroundStyle(quickCommandsAvailable ? p.amber : p.dot)
        return Button(action: onToggleQuickCommands) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    prompt
                    Text(L10n.t("quickcmd.title"))
                        .font(.system(size: 12))
                        .foregroundStyle(!quickCommandsAvailable ? p.dot : (highlighted ? p.amber : p.snow))
                }
                .padding(.horizontal, 10)
                .fixedSize()
                prompt.frame(width: 32)
            }
            .frame(height: LayoutMetrics.themeBtnHeight)
            .background(Capsule().fill(active ? p.quickCommandActiveBg : p.ink2))
            .overlay(Capsule().strokeBorder(highlighted ? p.amber : p.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .disabled(!quickCommandsAvailable)
        .onHover { quickCmdHover = $0 }
        .animation(p.hoverAnimation, value: quickCmdHover)
        .help(L10n.t("quickcmd.title"))
        .accessibilityLabel(Text(L10n.t("quickcmd.title")))
    }

    // MARK: 昼夜切换

    @State private var themeHover = false

    private func themeButton(showText: Bool) -> some View {
        Button {
            guard !themeMenuBlocked, !showThemeMenu else { return }
            showThemeMenu = true
        } label: {
            HStack(spacing: showText ? 6 : 0) {
                SquallIcon(kind: theme.kind == .light ? .sun : .moon, side: 12)
                if showText {
                    Text(theme.mode.title)
                        .font(.system(size: 12))
                        .fixedSize()
                }
            }
            .fixedSize()
            .foregroundStyle(themeHover ? p.amber : p.fog)
            .padding(.horizontal, showText ? 12 : 8)
            .frame(height: LayoutMetrics.themeBtnHeight)
            .overlay(Capsule().stroke(themeHover ? p.amber : p.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { themeHover = $0 }
        .animation(p.hoverAnimation, value: themeHover)
        .disabled(themeMenuBlocked)
        .help(theme.description(for: theme.mode))
        .accessibilityLabel(Text(theme.description(for: theme.mode)))
        .popover(isPresented: $showThemeMenu, arrowEdge: .bottom) {
            SquallThemeMenu(theme: theme, isOpen: $showThemeMenu)
        }
    }
}

private struct SquallThemeMenu: View {
    @ObservedObject var theme: ThemeManager
    @Binding var isOpen: Bool
    @State private var highlighted: ColorMode = .system
    @State private var monitor: Any?

    private func select(_ mode: ColorMode) {
        guard isOpen else { return }
        if theme.mode != mode { theme.mode = mode }
        isOpen = false
    }

    var body: some View {
        VStack(spacing: 2) {
            ForEach(ColorMode.allCases, id: \.self) { mode in
                Button {
                    select(mode)
                } label: {
                    HStack {
                        Text(mode.title)
                        Spacer()
                        if mode == theme.mode { Image(systemName: "checkmark") }
                    }
                    .padding(7)
                    .background(highlighted == mode ? theme.palette.dropdownSelectedBg : Color.clear)
                    .foregroundStyle(highlighted == mode ? theme.palette.dropdownSelectedText : theme.palette.snow)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { if $0 { highlighted = mode } }
            }
        }
        .padding(5)
        .frame(width: 160)
        .background(theme.palette.ink1)
        .onAppear {
            highlighted = theme.mode
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard isOpen, event.window?.isKeyWindow == true else { return event }
                switch event.keyCode {
                case 53: isOpen = false
                case 36, 49, 76: select(highlighted)
                case 48, 125, 126:
                    let modes = ColorMode.allCases
                    let index = modes.firstIndex(of: highlighted) ?? 0
                    let back = event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
                    highlighted = modes[(index + (back ? -1 : 1) + modes.count) % modes.count]
                default: return event
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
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
        HStack(spacing: 0) {
            // 切换区与关闭钮为平级区域：切换手势只挂在主体上，点关闭钮不会触发选中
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
            }
            .padding(.leading, 12)
            .padding(.trailing, 7)
            .frame(height: LayoutMetrics.tabHeight)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            closeButton
        }
        .padding(.trailing, 12)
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
                // 命中区 22×22，视觉中心仍保持紧凑；独立占位不侵占切换与拖动区域
                .frame(width: 22, height: 22)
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
