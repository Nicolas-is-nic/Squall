import SwiftUI

/// 书签侧栏：搜索、列表、连接、增删改（M1：分类按文本字段显示）
struct BookmarkSidebar: View {
    @ObservedObject var store: BookmarkStore
    let onConnect: (SessionConfigSwift) -> Void

    @State private var editing: Bookmark?
    @State private var showEditor = false

    var body: some View {
        List {
            Section {
                ForEach(store.filtered) { bookmark in
                    Button(action: { connect(bookmark) }) {
                        HStack {
                            Image(systemName: "network")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title.isEmpty ? bookmark.host : bookmark.title)
                                    .foregroundStyle(.primary)
                                Text("\(bookmark.username)@\(bookmark.host)\(bookmark.port.map { ":\($0)" } ?? "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    .contextMenu {
                        Button(L10n.t("bookmark.edit")) { editing = bookmark; showEditor = true }
                        Button(L10n.t("common.delete"), role: .destructive) { store.delete(bookmark) }
                    }
                }
                .onDelete { offsets in
                    for offset in offsets where offset < store.filtered.count {
                        store.delete(store.filtered[offset])
                    }
                }
            } header: {
                Text(L10n.t("bookmark.list"))
            }
        }
        .safeAreaInset(edge: .top) {
            VStack(spacing: 6) {
                HStack {
                    TextField(L10n.t("bookmark.search"), text: $store.searchText)
                        .textFieldStyle(.roundedBorder)
                    Button(action: { editing = nil; showEditor = true }, label: {
                        Image(systemName: "plus")
                    })
                    .buttonStyle(.borderless)
                    .help(L10n.t("bookmark.new"))
                }
                .padding(.horizontal, 8)
            }
            .padding(.vertical, 4)
            .background(.bar)
        }
        .frame(minWidth: 200)
        .sheet(isPresented: $showEditor) {
            BookmarkEditView(bookmark: editing) { bookmark, password in
                store.save(bookmark, password: password)
            }
        }
    }

    private func connect(_ bookmark: Bookmark) {
        var config = store.config(for: bookmark)
        SettingsStore.shared.apply(to: &config)
        onConnect(config)
    }
}

// List(selection:) 的空占位扩展已移除：侧栏改为无 selection 的 List

/// 书签编辑表单
struct BookmarkEditView: View {
    let bookmark: Bookmark?
    let onSave: (Bookmark, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var host = ""
    @State private var port = ""
    @State private var username = NSUserName()
    @State private var category = ""
    @State private var password = ""
    @State private var authKind = 0 // 0 密码 1 私钥 2 agent
    @State private var keyPath = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(bookmark == nil ? L10n.t("bookmark.new") : L10n.t("bookmark.edit"))
                .font(.headline)

            Form {
                TextField(L10n.t("bookmark.title"), text: $title)
                TextField(L10n.t("ssh.host"), text: $host)
                TextField(L10n.t("ssh.port"), text: $port)
                TextField(L10n.t("ssh.user"), text: $username)
                TextField(L10n.t("bookmark.category"), text: $category)
                Picker(L10n.t("ssh.auth"), selection: $authKind) {
                    Text(L10n.t("ssh.auth.password")).tag(0)
                    Text(L10n.t("ssh.auth.key")).tag(1)
                    Text(L10n.t("ssh.auth.agent")).tag(2)
                }
                .pickerStyle(.segmented)
                if authKind == 0 {
                    SecureField(L10n.t("ssh.password"), text: $password)
                } else if authKind == 1 {
                    TextField(L10n.t("ssh.keyPath"), text: $keyPath)
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }
                Button(L10n.t("common.save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.isEmpty || username.isEmpty)
            }
        }
        .padding()
        .frame(width: 380)
        .onAppear { load() }
    }

    private func load() {
        guard let b = bookmark else { return }
        title = b.title
        host = b.host
        port = b.port.map(String.init) ?? ""
        username = b.username
        category = b.category ?? ""
        keyPath = b.keyPath ?? ""
        switch b.authKind {
        case "key": authKind = 1
        case "agent": authKind = 2
        default: authKind = 0
        }
    }

    private func save() {
        var b = bookmark ?? Bookmark(
            title: "", host: "", port: nil, username: "",
            authKind: "password", keyPath: nil, category: nil, tags: nil)
        b.title = title.isEmpty ? host : title
        b.host = host
        b.port = UInt16(port)
        b.username = username
        b.category = category.isEmpty ? nil : category
        b.keyPath = authKind == 1 ? keyPath : nil
        b.authKind = authKind == 1 ? "key" : (authKind == 2 ? "agent" : "password")
        onSave(b, authKind == 0 && !password.isEmpty ? password : nil)
        dismiss()
    }
}
