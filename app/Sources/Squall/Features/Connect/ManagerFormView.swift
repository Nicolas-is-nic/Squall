import SwiftUI

// MARK: - 管理器主机编辑表单（5.5 右栏 / 5.6 fld 字段体系）
//
// 宽 300 固定：标签 58 右对齐 + 输入框弹性宽；认证方式切换显示密码/私钥字段。
// 跳板链/高级为 dr-sec 折叠区（对齐 ANCHOR 书签表单分区：跳板引用已有主机，保活秒数）。

struct ManagerFormView: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    @Binding var draft: Bookmark?
    @Binding var draftPassword: String
    let categories: [String]
    let onCancel: () -> Void
    /// 保存回调：组装好的书签 + 密码（Keychain 写入由仓库处理）
    let onSave: (SavedBookmark) -> Void

    struct SavedBookmark {
        let bookmark: Bookmark
        let password: String
    }

    // 本地编辑态（draft 切换时加载）
    @State private var title = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var authKind = "password"
    @State private var password = ""
    @State private var keyPath = ""
    @State private var passphrase = ""
    @State private var category = ""
    /// 跳板链（有序书签引用；nil = 已添加未选择）
    @State private var hopSlots: [UUID?] = []
    /// 书签级保活秒数（空 = 跟随全局设置）
    @State private var keepaliveText = ""

    /// 认证方式（存储 key ↔ 显示文案）
    private let authOrder = ["password", "key", "agent"]
    private func authLabel(_ key: String) -> String {
        switch key {
        case "key": return L10n.t("ssh.auth.key")
        case "agent": return L10n.t("ssh.auth.agent")
        default: return L10n.t("ssh.auth.password")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    FormFieldRow(label: L10n.t("form.title")) {
                        AnchorTextField(placeholder: "", text: $title)
                    }
                    FormFieldRow(label: L10n.t("form.host")) {
                        AnchorTextField(placeholder: "", text: $host)
                    }
                    FormFieldRow(label: L10n.t("form.port")) {
                        AnchorTextField(placeholder: "22", text: $port)
                    }
                    FormFieldRow(label: L10n.t("form.user")) {
                        AnchorTextField(placeholder: "", text: $username)
                    }
                    FormFieldRow(label: L10n.t("form.auth")) {
                        AnchorDropdown(options: authOrder.map(authLabel),
                                       selection: Binding(
                                        get: { authLabel(authKind) },
                                        set: { newValue in
                                            authKind = authOrder.first { authLabel($0) == newValue } ?? "password"
                                        }))
                    }
                    if authKind == "password" {
                        FormFieldRow(label: L10n.t("form.password")) {
                            AnchorTextField(placeholder: "", text: $password, secure: true)
                        }
                    }
                    if authKind == "key" {
                        FormFieldRow(label: L10n.t("form.keyPath")) {
                            AnchorTextField(placeholder: "~/.ssh/id_ed25519", text: $keyPath)
                        }
                        FormFieldRow(label: L10n.t("form.passphrase")) {
                            AnchorTextField(placeholder: "", text: $passphrase, secure: true)
                        }
                    }
                    FormFieldRow(label: L10n.t("form.category")) {
                        AnchorTextField(placeholder: "", text: $category)
                    }
                    hopSection
                    advancedSection
                }
                .padding(12)
            }

            // 底部按钮组：右对齐 取消 + 保存(pri)
            HStack(spacing: 10) {
                Spacer()
                AnchorButton(title: L10n.t("common.cancel")) { onCancel() }
                AnchorPrimaryButton(title: L10n.t("common.save")) { save() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(alignment: .top) {
                Rectangle().fill(p.line).frame(height: 1)
            }
        }
        .onAppear { loadDraft() }
        .onChange(of: draft?.id) { _ in loadDraft() }
    }

    // MARK: 跳板链（对齐 ANCHOR：引用已有主机，有序，上下移/移除）

    /// 可选跳板候选（排除自己，防自引用）
    private var hopCandidates: [Bookmark] {
        bookmarks.bookmarks.filter { $0.id != draft?.id }
    }

    /// 下拉显示文本（带端口防同名同主机歧义，review P2-6）
    private func hopLabel(_ b: Bookmark) -> String {
        let name = b.title.isEmpty ? b.host : b.title
        return "\(name) · \(b.host):\(b.port ?? 22)"
    }

    private var hopSection: some View {
        CollapseSection(title: L10n.t("form.hopsSection")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("form.hops.hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                if hopSlots.isEmpty {
                    Text(L10n.t("form.hops.empty"))
                        .font(.system(size: 11))
                        .foregroundStyle(p.fog)
                }
                ForEach(Array(hopSlots.enumerated()), id: \.offset) { idx, _ in
                    hopRow(idx)
                }
                AnchorTextButton(title: "+ " + L10n.t("form.hops.add")) {
                    hopSlots.append(nil)
                }
            }
        }
    }

    private func hopRow(_ idx: Int) -> some View {
        HStack(spacing: 6) {
            Text("\(idx + 1)")
                .font(FontAssets.plexMono(11))
                .foregroundStyle(p.fog)
                .frame(width: 12)
            AnchorDropdown(
                options: [L10n.t("form.hops.pick")] + hopCandidates.map(hopLabel),
                selection: Binding(
                    get: {
                        if let id = hopSlots[idx],
                           let b = hopCandidates.first(where: { $0.id == id }) {
                            return hopLabel(b)
                        }
                        return L10n.t("form.hops.pick")
                    },
                    set: { newValue in
                        hopSlots[idx] = hopCandidates.first { hopLabel($0) == newValue }?.id
                    }))
            .frame(maxWidth: .infinity)
            RowActionButton(label: "↑", danger: false) { moveHop(idx, -1) }
            RowActionButton(label: "↓", danger: false) { moveHop(idx, 1) }
            RowActionButton(label: "×", danger: true) { hopSlots.remove(at: idx) }
        }
    }

    private func moveHop(_ idx: Int, _ delta: Int) {
        let target = idx + delta
        guard target >= 0, target < hopSlots.count else { return }
        hopSlots.swapAt(idx, target)
    }

    // MARK: 高级（书签级保活）

    private var advancedSection: some View {
        CollapseSection(title: L10n.t("form.advanced")) {
            FormFieldRow(label: L10n.t("form.keepalive")) {
                HStack(spacing: 6) {
                    AnchorTextField(placeholder: L10n.t("form.keepalive.ph"), text: $keepaliveText)
                    Text(L10n.t("form.keepalive.unit"))
                        .font(.system(size: 11))
                        .foregroundStyle(p.fog)
                }
            }
        }
    }

    // MARK: 草稿装载 / 保存

    private func loadDraft() {
        guard let d = draft else { return }
        title = d.title
        host = d.host
        port = d.port.map { "\($0)" } ?? "22"
        username = d.username
        authKind = d.authKind
        password = draftPassword
        keyPath = d.keyPath ?? ""
        passphrase = ""
        category = d.category ?? ""
        // 跳板引用 JSON -> 槽位
        if let json = d.hops, let data = json.data(using: .utf8),
           let ids = try? JSONDecoder().decode([UUID].self, from: data) {
            hopSlots = ids
        } else {
            hopSlots = []
        }
        keepaliveText = d.keepaliveInterval.map { "\($0)" } ?? ""
    }

    private func save() {
        guard var d = draft else { return }
        let trimmedPort = Int(port.trimmingCharacters(in: .whitespaces)) ?? 22
        d.title = title.trimmingCharacters(in: .whitespaces)
        d.host = host.trimmingCharacters(in: .whitespaces)
        d.port = UInt16(clamping: trimmedPort)
        d.username = username.trimmingCharacters(in: .whitespaces)
        d.authKind = authKind
        d.keyPath = authKind == "key" ? keyPath.trimmingCharacters(in: .whitespaces) : nil
        // 分类：空串归 nil（未分组）
        let trimmedCategory = category.trimmingCharacters(in: .whitespaces)
        d.category = trimmedCategory.isEmpty ? nil : trimmedCategory
        // 跳板链：未选择槽位丢弃；引用已不存在的书签一并丢弃（UI 显示与持久化一致，review P2-4）
        let ids = hopSlots.compactMap { $0 }.filter { id in
            hopCandidates.contains(where: { $0.id == id })
        }
        d.hops = ids.isEmpty ? nil : String(data: (try? JSONEncoder().encode(ids)) ?? Data(), encoding: .utf8)
        // 保活：非正数归 nil（跟随全局）
        let secs = Int(keepaliveText.trimmingCharacters(in: .whitespaces)) ?? 0
        d.keepaliveInterval = secs > 0 ? secs : nil
        // 密码认证保存密码；key 认证保存口令到 Keychain（同一槽位，连接时按 authKind 取用）
        let secret: String
        switch authKind {
        case "key": secret = passphrase
        case "agent": secret = ""
        default: secret = password
        }
        onSave(SavedBookmark(bookmark: d, password: secret))
    }
}
