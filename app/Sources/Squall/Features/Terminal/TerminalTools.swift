import SwiftUI

// MARK: - M5b 收尾组件：终端搜索 / 快速命令面板 / 批量输入（广播）

/// 终端搜索浮层（SwiftTerm findNext/findPrevious；cmd+F 唤起）
struct TerminalSearchOverlay: View {
    @Environment(\.palette) private var p
    @Binding var term: String
    let onNext: () -> Bool
    let onPrevious: () -> Bool
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AnchorIcon(kind: .folder, side: 12)
                .foregroundStyle(p.amber)
            AnchorTextField(placeholder: L10n.t("search.placeholder"), text: $term)
                .frame(width: 220)
            PaneIconButton(title: "↑", disabled: false) { _ = onPrevious() }
            PaneIconButton(title: "↓", disabled: false) { _ = onNext() }
            PaneIconButton(title: "×", disabled: false, action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Radii.menu).fill(p.ink2))
        .overlay(RoundedRectangle(cornerRadius: Radii.menu).stroke(p.line, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 4)
    }
}

/// 快速命令（条目：名字 + 命令文本；UserDefaults 持久化）
struct QuickCommand: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var command: String
}

/// 快速命令仓库
@MainActor
final class QuickCommandStore: ObservableObject {
    @Published private(set) var commands: [QuickCommand] = [] {
        didSet { save() }
    }

    private static let key = "quickCommands"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([QuickCommand].self, from: data) {
            commands = list
        }
    }

    func add(_ name: String, _ command: String) {
        commands.append(QuickCommand(name: name, command: command))
    }

    func remove(_ item: QuickCommand) {
        commands.removeAll { $0.id == item.id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(commands) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

/// 快速命令面板（cmd-palette 风格：搜索 + 列表 + 发送到终端）
struct QuickCommandPanel: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: QuickCommandStore
    /// 发送：命令文本写入当前会话（可广播到同 tab 全窗格）
    var broadcast: Bool
    let onSend: (String) -> Void
    let onClose: () -> Void

    @State private var search = ""
    @State private var newCommand = ""
    @State private var newName = ""

    private var filtered: [QuickCommand] {
        guard !search.isEmpty else { return store.commands }
        let q = search.lowercased()
        return store.commands.filter {
            $0.name.lowercased().contains(q) || $0.command.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            Rectangle().fill(p.scrim).contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text(L10n.t("quickcmd.title"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.snow)
                    if broadcast {
                        Text(L10n.t("quickcmd.broadcast"))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(p.amber)
                    }
                    Spacer()
                    PaneIconButton(title: "×", disabled: false, action: onClose)
                }
                .padding(14)
                Divider().overlay(p.line)

                HStack(spacing: 8) {
                    AnchorTextField(placeholder: L10n.t("search.placeholder"), text: $search)
                        .frame(width: 200)
                    AnchorTextField(placeholder: L10n.t("quickcmd.nameHint"), text: $newName)
                        .frame(width: 120)
                    AnchorTextField(placeholder: L10n.t("quickcmd.cmdHint"), text: $newCommand)
                    AnchorPrimaryButton(title: L10n.t("quickcmd.add")) {
                        let name = newName.trimmingCharacters(in: .whitespaces)
                        let cmd = newCommand.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty, !cmd.isEmpty else { return }
                        store.add(name, cmd)
                        newName = ""
                        newCommand = ""
                    }
                }
                .padding(12)

                if filtered.isEmpty {
                    Text(L10n.t("quickcmd.empty"))
                        .font(.system(size: 12))
                        .foregroundStyle(p.fog)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(filtered) { item in
                                HStack(spacing: 10) {
                                    Text(item.name)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(p.snow)
                                        .frame(width: 130, alignment: .leading)
                                    Text(item.command)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(p.fog)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    PaneIconButton(title: L10n.t("quickcmd.send"), disabled: false) {
                                        onSend(item.command)
                                        onClose()
                                    }
                                    PaneIconButton(title: L10n.t("sftp.delete"), disabled: false) {
                                        store.remove(item)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background(RoundedRectangle(cornerRadius: Radii.small).fill(p.ink1))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                    }
                    .frame(maxHeight: 240)
                }
            }
            .frame(width: 480)
            .background(RoundedRectangle(cornerRadius: Radii.panel).fill(p.ink2))
            .overlay(RoundedRectangle(cornerRadius: Radii.panel).stroke(p.line, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.45), radius: 16, y: 8)
        }
        .background {
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

/// 批量输入（广播输入对话框：文本发送到 tab 内全部窗格）
struct BroadcastInputSheet: View {
    @Environment(\.palette) private var p
    let paneCount: Int
    let onSend: (String) -> Void
    let onClose: () -> Void

    @State private var text = ""

    var body: some View {
        AnchorModal(title: L10n.t("broadcast.title"), width: 420, onDismiss: onClose) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("broadcast.desc", "\(paneCount)"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.fog)
                AnchorTextField(placeholder: L10n.t("broadcast.hint"), text: $text)
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onClose,
                    confirmTitle: L10n.t("broadcast.send"),
                    onConfirm: {
                        let payload = text
                        guard !payload.isEmpty else { return }
                        onSend(payload + "\n")
                        onClose()
                    }
                )
            }
        }
    }
}
