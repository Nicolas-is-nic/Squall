import SwiftUI

// MARK: - 快速命令侧栏（1.3.0 条目四：右停靠 300px 挤压式列 + 终端区右上 FAB）

/// 右停靠全高列：头部（标题/广播徽标/关闭）+ 工具行（搜索/新增）+ 列表（文件夹 + 命令行两行式）。
/// 布局语义：由外层 HStack 挤压终端让位（不进分屏布局树，契约 21 零改动），内容零遮挡。
struct QuickCommandSidebar: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: QuickCommandStore
    /// 广播模式：命令发往当前 tab 全窗格（复用既有广播目标逻辑）
    var broadcast = false
    /// 发送（appendNL=行内勾选：发送后自动回车）
    let onSend: (String, Bool) -> Void
    let onToggleBroadcast: () -> Void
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
        HStack(spacing: 8) {
            Text(L10n.t("quickcmd.title"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.snow)
            Button(action: onToggleBroadcast) {
                Text(broadcast ? L10n.t("quickcmd.broadcastOn") : L10n.t("quickcmd.broadcastOff"))
                    .font(FontAssets.plexMono(9))
                    .foregroundStyle(broadcast ? p.amber : p.fog)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 3)
                        .stroke(broadcast ? p.amber.opacity(0.6) : p.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            Spacer()
            PaneIconButton(title: "×", disabled: false, action: onClose)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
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
                            ForEach(commands(in: folder)) { cmd in
                                commandRow(cmd, child: true)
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
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("quickcmd.sendHint"))

            // 回车勾选框（勾=发送后自动回车）
            Button(action: onToggleNL) {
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
                // 命中区放大到 20×20（视觉仍 12×12）：小方框靠精确点击很容易点空落到发送区
                .padding(4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { nlHover = $0 }
            .help(L10n.t("quickcmd.appendNL"))

            // 操作按钮常驻低透明（hover 全亮）：避免 hover 插入/移除造成同行控件位移
            HStack(spacing: 4) {
                PaneIconButton(title: L10n.t("quickcmd.edit"), disabled: false, action: onEdit)
                PaneIconButton(title: L10n.t("sftp.delete"), disabled: false, action: onDelete)
            }
            .opacity(hover ? 1 : 0.35)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .padding(.leading, child ? 14 : 0)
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
    @State private var folderId: UUID?
    @State private var appendNL = true
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SquallTextField(placeholder: L10n.t("quickcmd.nameHint"), text: $name)
            SquallTextField(placeholder: L10n.t("quickcmd.cmdHint"), text: $command)
            // 所属文件夹（一层下拉：根级 + 全部文件夹）
            Picker(L10n.t("quickcmd.folderHint"), selection: $folderId) {
                Text(L10n.t("quickcmd.root")).tag(UUID?.none)
                ForEach(store.folders) { folder in
                    Text(folder.name).tag(UUID?.some(folder.id))
                }
            }
            .labelsHidden()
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
                           folderId, appendNL)
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let editing {
                name = editing.name
                command = editing.command
                folderId = editing.folderId
                appendNL = editing.appendNL
            } else {
                folderId = presetFolder
            }
        }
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
