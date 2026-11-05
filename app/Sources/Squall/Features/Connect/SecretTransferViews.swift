import SwiftUI
import AppKit

// MARK: - 书签导出/导入弹窗（方案 B：口令加密单一文件跨机迁移）
//
// 导出：NSSavePanel 选路径 + 口令×2（后台 600k PBKDF2 加密，主线程不阻塞）
// 导入：NSOpenPanel 选 .sqlexport + 口令（7003 → 常驻重试）

struct ExportSheet: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let onDone: () -> Void

    @State private var pass1 = ""
    @State private var pass2 = ""
    @State private var working = false
    @State private var mismatch = false

    var body: some View {
        AnchorModal(title: L10n.t("secret.export.title"), width: 380, onDismiss: onDone) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.t("secret.export.hint"))
                    .font(.system(size: 12))
                    .foregroundStyle(p.fog)
                FormFieldRow(label: L10n.t("secret.passphrase")) {
                    AnchorTextField(placeholder: "", text: $pass1, secure: true)
                }
                FormFieldRow(label: L10n.t("secret.passphrase2")) {
                    AnchorTextField(placeholder: "", text: $pass2, secure: true)
                }
                if mismatch {
                    Text(L10n.t("secret.passMismatch"))
                        .font(.system(size: 11))
                        .foregroundStyle(p.alert)
                }
                if working {
                    HStack(spacing: 6) {
                        ProgressView().tint(p.amber)
                        Text(L10n.t("secret.working"))
                            .font(.system(size: 11))
                            .foregroundStyle(p.fog)
                    }
                }
                ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                               onCancel: onDone,
                               confirmTitle: L10n.t("secret.export.confirm"),
                               onConfirm: runExport)
            }
        }
    }

    private func runExport() {
        mismatch = false
        guard !pass1.isEmpty, pass1 == pass2 else {
            mismatch = true
            return
        }
        // 主线程装配（快），PBKDF2 加密后台执行
        let payload = bookmarks.exportPayload()
        let passphrase = pass1
        working = true
        Task.detached(priority: .userInitiated) {
            do {
                let fileB64 = try SecretFfi.exportFile(bookmarksJson: payload.json, passphrase: passphrase)
                let data = Data(base64Encoded: fileB64) ?? Data()
                await MainActor.run {
                    working = false
                    guard let url = savePanel() else {
                        onDone()
                        return
                    }
                    do {
                        try data.write(to: url)
                        ToastManager.shared.show(.success,
                                                 payload.undecryptable > 0
                                                 ? L10n.t("secret.export.donePartial", "\(payload.undecryptable)")
                                                 : L10n.t("secret.export.done"))
                    } catch {
                        ToastManager.shared.show(.error, L10n.t("secret.export.writeFailed"))
                    }
                    onDone()
                }
            } catch {
                await MainActor.run {
                    working = false
                    ToastManager.shared.show(.error, "\(error)")
                    onDone()
                }
            }
        }
    }

    @MainActor
    private func savePanel() -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = []
        panel.nameFieldStringValue = "squall-bookmarks.sqlexport"
        panel.message = L10n.t("secret.export.panelHint")
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

struct ImportSheet: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let onDone: () -> Void

    @State private var pass = ""
    /// 已选导入文件（第一步；未选前口令输入不可用）
    @State private var fileURL: URL?
    @State private var working = false
    @State private var errorText: String?

    var body: some View {
        AnchorModal(title: L10n.t("secret.import.title"), width: 380, onDismiss: onDone) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.t("secret.import.hint"))
                    .font(.system(size: 12))
                    .foregroundStyle(p.fog)
                // 第一步：选文件（已选后显示文件名，可重点换文件）
                FormFieldRow(label: L10n.t("secret.import.file")) {
                    Button(action: pickFile) {
                        HStack(spacing: 6) {
                            Text(fileURL?.lastPathComponent ?? L10n.t("secret.import.pickFile"))
                                .font(.system(size: 12))
                                .foregroundStyle(fileURL == nil ? p.fog : p.snow)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: Radii.button)
                                .fill(p.ink2)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radii.button)
                                .stroke(p.line, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                // 第二步：口令（选完文件才可用）
                FormFieldRow(label: L10n.t("secret.passphrase")) {
                    AnchorTextField(placeholder: "", text: $pass, secure: true)
                        .disabled(fileURL == nil)
                        .onSubmit { runImport() }
                }
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(p.alert)
                }
                if working {
                    HStack(spacing: 6) {
                        ProgressView().tint(p.amber)
                        Text(L10n.t("secret.working"))
                            .font(.system(size: 11))
                            .foregroundStyle(p.fog)
                    }
                }
                // 第三步：确认后校验（口令错误常驻提示，可改口令重试）
                ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                               onCancel: onDone,
                               confirmTitle: L10n.t("secret.import.confirm"),
                               onConfirm: runImport)
            }
        }
    }

    private func pickFile() {
        guard let url = openPanel() else { return }
        fileURL = url
        errorText = nil
    }

    private func runImport() {
        guard let url = fileURL else {
            errorText = L10n.t("secret.import.noFile")
            return
        }
        guard !pass.isEmpty else {
            errorText = L10n.t("secret.import.noPass")
            return
        }
        guard let raw = try? Data(contentsOf: url) else {
            errorText = L10n.t("secret.import.readFailed")
            return
        }
        let fileB64 = raw.base64EncodedString()
        let passphrase = pass
        working = true
        Task.detached(priority: .userInitiated) {
            do {
                // PBKDF2 解密在后台，合并回主线程（DB 写；解密仅此一次）
                let json = try SecretFfi.importFile(fileB64: fileB64, passphrase: passphrase)
                let outcome = try await MainActor.run {
                    try bookmarks.importMerge(decryptedJson: json)
                }
                await MainActor.run {
                    working = false
                    var msg = L10n.t("secret.import.added", "\(outcome.added)") + " · " + L10n.t("secret.import.updated", "\(outcome.updated)")
                    if outcome.droppedHops > 0 {
                        msg += " · " + L10n.t("secret.import.droppedHops", "\(outcome.droppedHops)")
                    }
                    ToastManager.shared.show(.success, msg)
                    onDone()
                }
            } catch let e as ScErrorFfi where e.code == 7003 {
                await MainActor.run {
                    working = false
                    // 口令错误/文件损坏：常驻提示，用户可改口令重试
                    errorText = L10n.t("secret.import.badPass")
                }
            } catch {
                await MainActor.run {
                    working = false
                    errorText = "\(error)"
                }
            }
        }
    }

    @MainActor
    private func openPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsMultipleSelection = false
        panel.message = L10n.t("secret.import.panelHint")
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}
