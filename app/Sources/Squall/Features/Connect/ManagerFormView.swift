import SwiftUI

// MARK: - 管理器主机编辑表单（5.5 右栏 / 5.6 fld 字段体系）
//
// 宽 300 固定：标签 58 右对齐 + 输入框弹性宽；认证方式切换显示密码/私钥字段。
// dr-sec 折叠组用于设置抽屉（批③）；本表单字段少平铺。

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
