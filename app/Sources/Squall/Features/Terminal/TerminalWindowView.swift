import SwiftUI

/// 主窗口：侧栏（快速连接/书签/ssh config）+ 多标签终端
struct TerminalWindowView: View {
    @StateObject private var store = SessionStore()
    @StateObject private var bookmarks = BookmarkStore()
    @State private var showSshConnect = false
    @State private var showSettings = false
    @State private var quickConnect = ""
    @State private var sshConfigEntries: [SshConfigEntry] = []

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            terminalArea
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 400)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { store.newLocalSession() }, label: {
                    Label(L10n.t("terminal.newLocal"), systemImage: "plus.square")
                })
                .keyboardShortcut("t", modifiers: .command)
                .help(L10n.t("terminal.newLocal"))

                Button(action: { showSshConnect = true }, label: {
                    Label(L10n.t("terminal.newSsh"), systemImage: "plus.circle")
                })
                .keyboardShortcut("k", modifiers: .command)
                .help(L10n.t("terminal.newSsh"))

                Button(action: { showSettings = true }, label: {
                    Label(L10n.t("settings.title"), systemImage: "gearshape")
                })
                .keyboardShortcut(",", modifiers: .command)
                .help(L10n.t("settings.title"))
            }
        }
        .sheet(isPresented: $showSshConnect) {
            SshConnectView { config in
                var cfg = config
                SettingsStore.shared.apply(to: &cfg)
                store.newSession(cfg)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .onAppear {
            sshConfigEntries = SshConfigParser.loadDefault()
        }
        .alert(L10n.t("ssh.error.title"), isPresented: Binding(
            get: { store.lastError != nil },
            set: { _ in store.lastError = nil })) {
            Button(L10n.t("common.ok"), role: .cancel) {}
        } message: {
            Text(store.lastError ?? "")
        }
    }

    /// 侧栏：快速连接栏 + 书签 + ssh config 别名
    private var sidebar: some View {
        List {
            Section {
                QuickConnectBar(text: $quickConnect) { target in
                    var cfg = SessionConfigSwift.ssh(
                        host: target.host,
                        port: target.port,
                        username: target.username ?? NSUserName(),
                        password: "")
                    SettingsStore.shared.apply(to: &cfg)
                    // 快速连接无密码时弹出连接表单预填
                    showSshConnect = true
                    _ = cfg
                }
            } header: {
                Text(L10n.t("quickconnect.title"))
            }

            Section {
                ForEach(sshConfigEntries) { entry in
                    Button(action: { connectConfigEntry(entry) }) {
                        HStack {
                            Image(systemName: "doc.text")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.alias)
                                Text(entry.effectiveHost)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("~/.ssh/config")
            }

            BookmarkSidebar(store: bookmarks) { config in
                store.newSession(config)
            }
            .listRowSeparator(.hidden)
        }
    }

    private func connectConfigEntry(_ entry: SshConfigEntry) {
        var cfg: SessionConfigSwift
        if let key = entry.identityFile {
            cfg = SessionConfigSwift.ssh(
                host: entry.effectiveHost, port: entry.port,
                username: entry.user ?? NSUserName(), password: "",
                keyPath: key)
        } else {
            cfg = SessionConfigSwift.ssh(
                host: entry.effectiveHost, port: entry.port,
                username: entry.user ?? NSUserName(), password: "")
        }
        SettingsStore.shared.apply(to: &cfg)
        store.newSession(cfg)
    }

    /// 终端多标签区域
    private var terminalArea: some View {
        Group {
            if store.tabItems.isEmpty {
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
    }

    private var selectionBinding: Binding<UUID?> {
        Binding(
            get: { store.selectedTabID },
            set: { store.selectedTabID = $0 }
        )
    }
}

/// 快速连接栏：解析 user@host:port / ssh://…，回车连接
struct QuickConnectBar: View {
    @Binding var text: String
    let onParsed: (QuickConnectParser.Target) -> Void

    var body: some View {
        HStack {
            Image(systemName: "bolt")
                .foregroundStyle(.secondary)
            TextField("user@host:port", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if let target = QuickConnectParser.parse(text) {
                        onParsed(target)
                        text = ""
                    }
                }
        }
    }
}
