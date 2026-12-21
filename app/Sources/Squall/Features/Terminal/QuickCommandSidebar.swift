import SwiftUI

// MARK: - 快速命令侧栏（1.3.0 条目四：右停靠 300px 挤压式列 + 终端区右上 FAB）

/// 右停靠全高列：头部（标题/广播徽标/关闭）+ 工具行（搜索/新增）+ 列表（文件夹 + 命令行两行式）。
/// 布局语义：由外层 HStack 挤压终端让位（不进分屏布局树，契约 21 零改动），内容零遮挡。
struct QuickCommandSidebar: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: QuickCommandStore
    /// 广播模式：命令发往当前标签的已连接窗格
    var broadcast = false
    /// 广播模式下当前标签可发送的已连接窗格数
    var broadcastTargetCount = 0
    /// 当前范围下没有可发送目标时禁用发送（管理命令仍可用）
    var sendDisabled = false
    /// 发送（appendNL=行内勾选：发送后自动回车）
    let onSend: (String, Bool) -> Void
    /// 显式设置范围（重复选择不翻转）
    let onSetBroadcast: (Bool) -> Void
    let onClose: () -> Void
    /// 弹窗统一由窗口级挂载（侧栏仅 300px 宽，居中弹窗向右溢出会被窗口边界裁掉）：
    /// nil = 新建命令（folderID 非空则预置所属文件夹）；非 nil = 编辑该命令
    let onEditCommand: (QuickCommand?, UUID?) -> Void
    /// nil = 新建文件夹；非 nil = 重命名
    let onEditFolder: (QuickCommandFolder?) -> Void
    let onDeleteFolder: (QuickCommandFolder) -> Void

    @State private var search = ""

    private var searching: Bool {
        !search.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 搜索命中（名称 + 命令内容 contains；过滤态拍平，不分文件夹）
    private var matched: [QuickCommand] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return store.commands.filter {
            $0.name.lowercased().contains(q) || $0.command.lowercased().contains(q)
        }
    }

    private func commands(in folder: QuickCommandFolder) -> [QuickCommand] {
        store.commands.filter { $0.folderId == folder.id }
    }

    private var rootCommands: [QuickCommand] {
        store.commands.filter { $0.folderId == nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            toolRow
            list
        }
        .frame(width: 300, alignment: .leading)
        .background(p.ink1)
        .overlay(alignment: .leading) {
            Rectangle().fill(p.line).frame(width: 1)
        }
    }

    // MARK: 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.t("quickcmd.title"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.snow)
                Spacer()
                PaneIconButton(title: "×", disabled: false, action: onClose)
            }
            // 范围显式选项：当前窗格 / 广播；重复点击已选项不翻转、不发送
            HStack(spacing: 6) {
                scopeButton(title: L10n.t("quickcmd.scope.current"), active: !broadcast) {
                    onSetBroadcast(false)
                }
                scopeButton(title: L10n.t("quickcmd.scope.broadcast"), active: broadcast) {
                    onSetBroadcast(true)
                }
                Spacer(minLength: 0)
            }
            if broadcast {
                Text(L10n.t("quickcmd.broadcastCount", broadcastTargetCount))
                    .font(.system(size: 10.5))
                    .foregroundStyle(broadcastTargetCount > 0 ? p.fog : p.alert)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(L10n.t("quickcmd.broadcastCount", broadcastTargetCount)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    private func scopeButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? p.amber : p.fog)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(active ? p.ink2 : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(active ? p.amber.opacity(0.7) : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: 工具行

    private var toolRow: some View {
        HStack(spacing: 6) {
            SquallTextField(placeholder: L10n.t("search.placeholder"), text: $search)
            SquallSmallButton(title: L10n.t("quickcmd.add")) {
                onEditCommand(nil, nil)
            }
            SquallSmallButton(title: L10n.t("quickcmd.addFolder")) {
                onEditFolder(nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 列表

    private var list: some View {
        ScrollView {
            VStack(spacing: 2) {
                if searching {
                    // 过滤态：命中拍平（跳过文件夹分组）
                    ForEach(matched) { cmd in
                        commandRow(cmd, child: false)
                    }
                    if matched.isEmpty {
                        Text(L10n.t("quickcmd.noMatch"))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                } else if store.commands.isEmpty && store.folders.isEmpty {
                    Text(L10n.t("quickcmd.emptyHint"))
                        .font(.system(size: 12))
                        .foregroundStyle(p.fog)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                        .padding(.horizontal, 14)
                } else {
                    ForEach(store.folders) { folder in
                        folderRow(folder)
                        if store.expandedFolders.contains(folder.id) {
                            // 子命令组：左侧 1px 竖向层级线从文件夹下方贯穿到该组最后一项
                            // （x 对齐文件夹箭头中心 = 列表 8 + 行内 8 + 箭头半宽 6 = 22pt）
                            VStack(spacing: 2) {
                                ForEach(commands(in: folder)) { cmd in
                                    commandRow(cmd, child: true)
                                }
                            }
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(p.line)
                                    .frame(width: 1)
                                    .padding(.leading, 14)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    ForEach(rootCommands) { cmd in
                        commandRow(cmd, child: false)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
    }

    // MARK: 文件夹行（单击展开/收起；hover 浮现重命名/删除）

    private func folderRow(_ folder: QuickCommandFolder) -> some View {
        FolderRowView(
            folder: folder,
            count: commands(in: folder).count,
            expanded: store.expandedFolders.contains(folder.id),
            onToggle: { store.toggleExpanded(folder.id) },
            onAddCommand: { onEditCommand(nil, folder.id) },
            onRename: { onEditFolder(folder) },
            onDelete: { onDeleteFolder(folder) }
        )
    }

    // MARK: 命令行（两行式：名称+回车勾选+hover 操作 / 命令截断）

    private func commandRow(_ cmd: QuickCommand, child: Bool) -> some View {
        CommandRowView(
            command: cmd,
            child: child,
            sendDisabled: sendDisabled,
            onSend: { onSend(cmd.command, cmd.appendNL) },
            onToggleNL: {
                var updated = cmd
                updated.appendNL.toggle()
                store.update(updated)
            },
            onEdit: { onEditCommand(cmd, nil) },
            onDelete: { store.remove(cmd) }
        )
    }

}

// MARK: - 文件夹行

private struct FolderRowView: View {
    @Environment(\.palette) private var p
    let folder: QuickCommandFolder
    let count: Int
    let expanded: Bool
    let onToggle: () -> Void
    let onAddCommand: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var hover = false

    var body: some View {
        // 折叠区与行内按钮互为平级 Button（避免父子手势竞争，同命令行处理）
        HStack(spacing: 6) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Text(expanded ? "▾" : "▸")
                        .font(.system(size: 9))
                        .foregroundStyle(p.fog)
                        .frame(width: 12)
                    Text(folder.name)
                        .font(.system(size: 12))
                        .foregroundStyle(p.snow)
                        .lineLimit(1)
                    Text("\(count)")
                        .font(FontAssets.plexMono(10))
                        .foregroundStyle(p.fog)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 操作按钮常驻低透明（hover 全亮）：避免 hover 插入/移除导致同行控件位移
            HStack(spacing: 4) {
                PaneIconButton(title: "+", disabled: false, action: onAddCommand)
                    .help(L10n.t("quickcmd.add"))
                PaneIconButton(title: L10n.t("quickcmd.rename"), disabled: false, action: onRename)
                PaneIconButton(title: L10n.t("sftp.delete"), disabled: false, action: onDelete)
            }
            .opacity(hover ? 1 : 0.35)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(hover ? p.ink2 : Color.clear)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(folder.name))
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 命令行（两行式）

private struct CommandRowView: View {
    @Environment(\.palette) private var p
    let command: QuickCommand
    /// 文件夹子命令（缩进）
    var child = false
    /// 无可用发送目标时禁用发送区（编辑/删除等管理操作保持可用）
    var sendDisabled = false
    let onSend: () -> Void
    let onToggleNL: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var hover = false
    @State private var nlHover = false

    var body: some View {
        // 三个可点区域互为**平级 Button**（发送区 / 勾选框 / 操作按钮），
        // 不存在父子手势嵌套，点击不会互相抢事件（1.3.0 真机两轮反馈的最终修法：
        // onTapGesture 挂内容层会与子 Button 竞争，挂 background 层又会吃掉 Button 点击）
        HStack(spacing: 8) {
            Button(action: onSend) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(command.name)
                        .font(.system(size: 12))
                        .foregroundStyle(p.snow)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(command.command)
                        .font(FontAssets.plexMono(11))
                        .foregroundStyle(p.fog)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(sendDisabled ? 0.45 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendDisabled)
            .help(sendDisabled ? L10n.t("quickcmd.noTarget") : L10n.t("quickcmd.sendHint"))

            // 回车勾选框（勾=发送后自动回车；常显「回车」说明含义）
            Button(action: onToggleNL) {
                HStack(spacing: 4) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(nlHover ? p.amber : (command.appendNL ? p.amber : p.line),
                                    lineWidth: 1)
                        if command.appendNL {
                            Text("✓")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(p.amber)
                        }
                    }
                    .frame(width: 12, height: 12)
                    Text(L10n.t("quickcmd.enter"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(command.appendNL ? p.amber : p.fog)
                        .lineLimit(1)
                }
                // 命中区放大：整个勾选框与「回车」文案均可点击
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { nlHover = $0 }
            .help(L10n.t("quickcmd.appendNL"))
            .accessibilityLabel(Text(L10n.t("quickcmd.appendNL")))
            .accessibilityAddTraits(command.appendNL ? .isSelected : [])

            // 操作按钮常驻低透明（hover 全亮）：避免 hover 插入/移除造成同行控件位移
            HStack(spacing: 4) {
                PaneIconButton(title: L10n.t("quickcmd.edit"), disabled: false, action: onEdit)
                PaneIconButton(title: L10n.t("sftp.delete"), disabled: false, action: onDelete)
            }
            .opacity(hover ? 1 : 0.35)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // 子命令缩进 32pt：命令名起点落在文件夹名（行内 8+箭头 12+间距 6）右侧 14pt
        .padding(.leading, child ? 32 : 0)
        .background(hover ? p.ink2 : Color.clear)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("\(command.name) \(command.command)"))
    }
}

// MARK: - 命令编辑弹窗内容

struct CommandEditorContent: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: QuickCommandStore
    let editing: QuickCommand?
    /// 新建时的预置文件夹（编辑态忽略）
    let presetFolder: UUID?
    let onCancel: () -> Void
    let onSave: (String, String, UUID?, Bool) -> Void

    @State private var name = ""
    @State private var command = ""
    /// 文件夹用显示名绑定（SquallDropdown 以字符串为选项），保存时经 folderEntries 反查 UUID?
    @State private var folderLabel = ""
    @State private var appendNL = true
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            labeledField(L10n.t("quickcmd.label.name")) {
                SquallTextField(placeholder: L10n.t("quickcmd.nameHint"), text: $name)
            }
            labeledField(L10n.t("quickcmd.label.command")) {
                SquallTextField(placeholder: L10n.t("quickcmd.cmdHint"), text: $command, mono: true)
            }
            // 所属文件夹：自绘下拉（系统 Picker 跟随系统外观，白天主题下白字不可见，1.3.1 真机反馈）
            labeledField(L10n.t("quickcmd.label.folder")) {
                SquallDropdown(options: folderEntries.map(\.label),
                               selection: $folderLabel,
                               overlayMode: true)
            }
            Toggle(L10n.t("quickcmd.appendNL"), isOn: $appendNL)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
            ModalButtonRow(
                cancelTitle: L10n.t("common.cancel"),
                onCancel: onCancel,
                confirmTitle: L10n.t("common.save"),
                confirmDisabled: name.trimmingCharacters(in: .whitespaces).isEmpty
                    || command.trimmingCharacters(in: .whitespaces).isEmpty,
                onConfirm: {
                    onSave(name.trimmingCharacters(in: .whitespaces),
                           command.trimmingCharacters(in: .whitespaces),
                           quickFolderID(for: folderLabel), appendNL)
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            let wantID: UUID?
            if let editing {
                name = editing.name
                command = editing.command
                appendNL = editing.appendNL
                wantID = editing.folderId
            } else {
                wantID = presetFolder
            }
            // 反查显示名：文件夹可能已被删除 → 落根级
            folderLabel = folderEntries.first { $0.id == wantID }?.label
                ?? folderEntries.first?.label ?? ""
        }
    }

    private func labeledField<Content: View>(_ label: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
            content()
        }
    }

    /// 文件夹下拉选项：根级 + 全部文件夹，同名第 2 个起追加「 (N)」消歧（用户拍板 1.3.1）
    private var folderEntries: [(label: String, id: UUID?)] {
        QuickFolderLabels.make(for: store.folders, root: L10n.t("quickcmd.root"))
    }

    /// 显示名 → 文件夹 id（根级/文件夹已删 → nil）
    private func quickFolderID(for label: String) -> UUID? {
        folderEntries.first { $0.label == label }?.id ?? nil
    }
}

/// 文件夹下拉显示名消歧：同名第 2 个起追加「 (N)」，顺序与传入 folders 一致（调用方负责排序）。
/// 抽成纯函数便于单测（1.3.1）。
enum QuickFolderLabels {
    static func make(for folders: [QuickCommandFolder], root: String) -> [(label: String, id: UUID?)] {
        var result: [(label: String, id: UUID?)] = [(root, nil)]
        var seen: [String: Int] = [:]
        for folder in folders {
            let n = (seen[folder.name] ?? 0) + 1
            seen[folder.name] = n
            result.append((n == 1 ? folder.name : "\(folder.name) (\(n))", folder.id))
        }
        return result
    }
}

// MARK: - 文件夹名称弹窗内容

struct FolderEditorContent: View {
    let folder: QuickCommandFolder?
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var name = ""
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SquallTextField(placeholder: L10n.t("quickcmd.folderNameHint"), text: $name)
            ModalButtonRow(
                cancelTitle: L10n.t("common.cancel"),
                onCancel: onCancel,
                confirmTitle: L10n.t("common.save"),
                confirmDisabled: name.trimmingCharacters(in: .whitespaces).isEmpty,
                onConfirm: { onSave(name.trimmingCharacters(in: .whitespaces)) }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let folder { name = folder.name }
        }
    }
}

// MARK: - 终端区右上悬浮钮（窗口级一颗，不随分屏；常态 40% 透明，hover 高亮）

struct QuickCommandFab: View {
    @Environment(\.palette) private var p
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(">_")
                .font(FontAssets.plexMono(11))
                .foregroundStyle(hover ? p.amber : p.fog)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(hover ? p.ink2 : p.ink2.opacity(0.55))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(hover ? p.amber : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(hover ? 1 : 0.4)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .help(L10n.t("quickcmd.title"))
        .accessibilityLabel(Text(L10n.t("quickcmd.title")))
    }
}

// MARK: - 侧栏工具行小按钮（无边框 11px fog；hover snow 底 ink2）

struct SquallSmallButton: View {
    @Environment(\.palette) private var p
    let title: String
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(hover ? p.snow : p.fog)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(hover ? p.ink2 : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}
