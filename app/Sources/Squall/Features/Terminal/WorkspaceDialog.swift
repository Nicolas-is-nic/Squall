import SwiftUI

struct WorkspaceDialog: View {
    @Environment(\.palette) private var p
    @ObservedObject var sessions: SessionStore
    @ObservedObject var bookmarks: BookmarkStore
    let onDismiss: () -> Void
    @State private var items: [Workspace]?
    @State private var name = ""
    @State private var confirmation: Workspace?
    @State private var deleting = false
    @State private var opening = false
    @State private var failed = false

    private var storage: WorkspaceStore { WorkspaceStore(database: bookmarks.database) }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping }
    private var canSave: Bool { items != nil && !trimmed.isEmpty && (1...64).contains(sessions.tabItems.count) }
    private var canOpen: Bool { !opening && bookmarks.secretBootstrapSettled }

    var body: some View {
        SquallModal(title: L10n.t("workspace.title"), width: 520, onDismiss: dismiss) {
            VStack(alignment: .leading, spacing: 14) {
                if let confirmation {
                    Text(L10n.t(deleting ? "workspace.remove" : "workspace.replace", confirmation.name))
                    ModalButtonRow(cancelTitle: L10n.t("common.cancel"), onCancel: dismiss,
                                   confirmTitle: L10n.t(deleting ? "common.delete" : "workspace.overwrite"),
                                   confirmDanger: true, onConfirm: {
                        guard self.confirmation != nil else { return }
                        self.confirmation = nil
                        commit(confirmation, deleting: deleting, overwrite: true)
                    })
                } else {
                    HStack {
                        SquallTextField(placeholder: L10n.t("workspace.name"), text: $name)
                        SquallPrimaryButton(title: L10n.t("common.save"), action: save, disabled: !canSave)
                    }
                    Text(L10n.t("workspace.hint")).foregroundStyle(p.fog)
                    if sessions.tabItems.count > 64 { Text(L10n.t("workspace.limit")).foregroundStyle(p.alert) }
                    if let items {
                        if items.isEmpty { Text(L10n.t("workspace.empty")).foregroundStyle(p.fog) }
                        else { list(items) }
                    }
                    HStack {
                        Spacer()
                        SquallButton(title: L10n.t("common.close"), action: dismiss)
                    }
                }
                if failed { Text(L10n.t("workspace.error")).foregroundStyle(p.alert) }
            }
            .font(.system(size: 12))
            .foregroundStyle(p.snow)
        }
        .task { reload() }
    }

    private func list(_ entries: [Workspace]) -> some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(entries) { item in
                    HStack {
                        Text(item.name).lineLimit(1).help(item.name)
                        Spacer()
                        Text(L10n.t("workspace.tabs", item.tabs.count)).foregroundStyle(p.fog)
                        SquallButton(title: L10n.t("workspace.open"), action: { open(item) }, disabled: !canOpen)
                        SquallTextButton(title: L10n.t("common.delete"), danger: true) {
                            deleting = true
                            confirmation = item
                        }
                    }
                }
            }.padding(2)
        }.frame(height: min(220, CGFloat(entries.count) * 42))
    }

    private func dismiss() {
        if confirmation != nil { confirmation = nil } else { onDismiss() }
    }

    private func reload() {
        do { items = try storage.list(); failed = false }
        catch { items = nil; failed = true }
    }

    private func save() {
        guard canSave, confirmation == nil else { return }
        let item = sessions.workspace(name: trimmed)
        if items?.contains(where: { $0.name == trimmed }) == true {
            deleting = false
            confirmation = item
        } else {
            commit(item, deleting: false, overwrite: false)
        }
    }

    private func commit(_ item: Workspace, deleting: Bool, overwrite: Bool) {
        do {
            if deleting { try storage.delete(name: item.name) }
            else { try storage.save(item, overwrite: overwrite); name = "" }
            reload()
        } catch { failed = true }
    }

    private func open(_ item: Workspace) {
        guard canOpen else { return }
        opening = true
        do {
            let skipped = try sessions.restore(item) { id in
                guard let bookmark = bookmarks.bookmarks.first(where: { $0.id == id }),
                      !bookmark.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return try bookmarks.config(for: bookmark)
            }
            onDismiss()
            if skipped > 0 { ToastManager.shared.show(.error, L10n.t("workspace.skipped", skipped)) }
        } catch { failed = true; opening = false }
    }
}
