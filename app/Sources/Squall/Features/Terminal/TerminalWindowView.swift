import SwiftUI

/// 主窗口：多标签终端容器（M1 起支持本地与 SSH 会话）
struct TerminalWindowView: View {
    @StateObject private var store = SessionStore()
    @State private var showSshConnect = false

    var body: some View {
        Group {
            if store.sessions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "terminal")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("terminal.empty"))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TabView(selection: selectionBinding) {
                    ForEach(store.tabItems) { item in
                        TerminalTabView(
                            session: item.session,
                            title: item.title,
                            onClose: { store.close(item.session) }
                        )
                        .tabItem {
                            Label(item.title, systemImage: item.kind == "ssh" ? "network" : "terminal")
                        }
                        .tag(item.id)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: {
                    store.newLocalSession()
                }, label: {
                    Label(L10n.t("terminal.newLocal"), systemImage: "plus.square")
                })
                .keyboardShortcut("t", modifiers: .command)
                .help(L10n.t("terminal.newLocal"))

                Button(action: {
                    showSshConnect = true
                }, label: {
                    Label(L10n.t("terminal.newSsh"), systemImage: "plus.circle")
                })
                .keyboardShortcut("k", modifiers: .command)
                .help(L10n.t("terminal.newSsh"))
            }
        }
        .sheet(isPresented: $showSshConnect) {
            SshConnectView { config in
                store.newSession(config)
            }
        }
    }

    private var selectionBinding: Binding<UUID?> {
        Binding(
            get: { store.selectedTabID },
            set: { store.selectedTabID = $0 }
        )
    }
}
