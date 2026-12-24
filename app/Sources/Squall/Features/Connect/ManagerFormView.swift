import AppKit
import SwiftUI

// MARK: - 管理器主机编辑表单（5.5 右栏 / 5.6 fld 字段体系）
//
// 宽 300 固定：标签 58 右对齐 + 输入框弹性宽；认证方式切换显示密码/私钥字段。
// 跳板链/高级为 dr-sec 折叠区（对齐参考实现 书签表单分区：跳板引用已有主机，保活秒数）。

struct ManagerFormView: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    @Binding var draft: Bookmark?
    @Binding var draftPassword: String
    let categories: [String]
    let onCancel: () -> Void
    /// 保存回调携带书签和凭据变更。
    let onSave: (SavedBookmark) -> Void

    struct SavedBookmark {
        let bookmark: Bookmark
        let password: String?

        init(bookmark: Bookmark, originalKind: String, originalSecret: String,
             password: String, passphrase: String) {
            self.bookmark = bookmark
            let value = bookmark.authKind == "key" ? passphrase : password
            if bookmark.authKind == "agent" {
                self.password = ""
            } else {
                self.password = originalKind == bookmark.authKind && value == originalSecret ? nil : value
            }
        }
    }

    // 本地编辑态（draft 切换时加载）
    @State private var title = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var authKind = "password"
    @State private var password = ""
    @State private var keyPath = ""
    @State private var pickingKeyFile = false
    @State private var passphrase = ""
    @State private var category = ""
    /// 跳板链（有序书签引用；nil = 已添加未选择）
    @State private var hopSlots: [UUID?] = []
    /// 当前 hopSlots 已装载完成对应的草稿 id（兜底展示用）
    @State private var loadedDraftID: UUID?
    @State private var keepaliveText = ""
    /// 新建分类弹窗（分类下拉的「新建分类」入口）
    @State private var showNewCategory = false
    @State private var newCategoryName = ""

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
                        SquallTextField(placeholder: "", text: $title)
                    }
                    FormFieldRow(label: L10n.t("form.host")) {
                        SquallTextField(placeholder: "", text: $host)
                    }
                    FormFieldRow(label: L10n.t("form.port")) {
                        SquallTextField(placeholder: "22", text: $port)
                    }
                    FormFieldRow(label: L10n.t("form.user")) {
                        SquallTextField(placeholder: "", text: $username)
                    }
                    FormFieldRow(label: L10n.t("form.auth")) {
                        SquallDropdown(options: authOrder.map(authLabel),
                                       selection: Binding(
                                        get: { authLabel(authKind) },
                                        set: { newValue in
                                            authKind = authOrder.first { authLabel($0) == newValue } ?? "password"
                                        }))
                    }
                    if authKind == "password" {
                        FormFieldRow(label: L10n.t("form.password")) {
                            SquallTextField(placeholder: "", text: $password, secure: true)
                        }
                    }
                    if authKind == "key" {
                        FormFieldRow(label: L10n.t("form.keyPath")) {
                            SquallTextField(placeholder: "~/.ssh/id_ed25519", text: $keyPath)
                                .lineLimit(1)
                                .frame(minWidth: 0, maxWidth: .infinity)
                            Button(action: pickKeyFile) {
                                Image(systemName: "folder")
                                    .foregroundStyle(p.snow)
                                    .frame(width: 26, height: 26)
                                    .background(p.ink2, in: RoundedRectangle(cornerRadius: Radii.button))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(pickingKeyFile || draft == nil || loadedDraftID != draft?.id)
                            .help(L10n.t("form.pickKeyFile"))
                            .accessibilityLabel(Text(L10n.t("form.pickKeyFile")))
                        }
                        FormFieldRow(label: L10n.t("form.passphrase")) {
                            SquallTextField(placeholder: "", text: $passphrase, secure: true)
                        }
                    }
                    FormFieldRow(label: L10n.t("form.category")) {
                        SquallDropdown(options: categoryOptions, selection: categorySelection)
                    }
                    hopSection
                    advancedSection
                }
                .padding(12)
            }

            // 底部按钮组：右对齐 取消 + 保存(pri)
            HStack(spacing: 10) {
                Spacer()
                SquallButton(title: L10n.t("common.cancel")) { onCancel() }
                SquallPrimaryButton(title: L10n.t("common.save")) { save() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(alignment: .top) {
                Rectangle().fill(p.line).frame(height: 1)
            }
        }
        // 草稿装载用 .task(id:)：onAppear/onChange 会在视图插入的同一渲染事务里写 @State，
        // 失效通知被 SwiftUI 丢弃（跳板行不渲染、点「+添加跳板」后旧值才浮现的时序 bug）；
        // .task 在事务外执行，插入与 draft 内容变化都能干净触发
        .task(id: draft) {
            loadDraft()
        }
        .overlay {
            // 新建分类命名弹窗（居中模态，同连接管理器的文件夹命名弹层样式）
            if showNewCategory {
                newCategoryPopover
            }
        }
        .animation(p.menuAnimation, value: showNewCategory)
    }

    private func pickKeyFile() {
        guard !pickingKeyFile, authKind == "key",
              let id = draft?.id, loadedDraftID == id,
              let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        pickingKeyFile = true
        let panel = NSOpenPanel()
        panel.title = L10n.t("form.pickKeyFile")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.beginSheetModal(for: window) { response in
            pickingKeyFile = false
            guard response == .OK, let url = panel.url,
                  draft?.id == id, loadedDraftID == id, authKind == "key" else { return }
            keyPath = url.path
        }
    }

    // MARK: 跳板链（对齐 参考实现：引用已有主机，有序，上下移/移除）

    /// 可选跳板候选（排除自己，防自引用）
    private var hopCandidates: [Bookmark] {
        bookmarks.bookmarks.filter { $0.id != draft?.id }
    }

    /// 下拉显示文本（带端口防同名同主机歧义，review P2-6）
    private func hopLabel(_ b: Bookmark) -> String {
        let name = b.title.isEmpty ? b.host : b.title
        return "\(name) · \(b.host):\(b.port ?? 22)"
    }

    /// 草稿 hops JSON 直读（兜底展示与装载补齐共用）
    private var draftHopIDs: [UUID] {
        guard let d = draft, let json = d.hops, let data = json.data(using: .utf8),
              let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
        return ids
    }

    /// 展示用槽位：装载完成后以 hopSlots（编辑态）为准；否则直读草稿。
    /// 这样跳板行的显示不依赖 loadDraft 的调用时序（曾在视图插入事务内写 @State
    /// 被 SwiftUI 丢弃失效通知，表现为「无跳板」，点「+添加跳板」后旧值才浮现）
    private var displaySlots: [UUID?] {
        if loadedDraftID == draft?.id { return hopSlots }
        return draftHopIDs
    }

    /// 编辑操作（选值/移动/删除）前确保槽位已实体化
    private func ensureSlotsLoaded() {
        if loadedDraftID != draft?.id {
            hopSlots = draftHopIDs
            loadedDraftID = draft?.id
        }
    }

    private var hopSection: some View {
        CollapseSection(title: L10n.t("form.hopsSection")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("form.hops.hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                if displaySlots.isEmpty {
                    Text(L10n.t("form.hops.empty"))
                        .font(.system(size: 11))
                        .foregroundStyle(p.fog)
                }
                ForEach(Array(displaySlots.enumerated()), id: \.offset) { idx, _ in
                    hopRow(idx)
                }
                SquallTextButton(title: "+ " + L10n.t("form.hops.add")) {
                    ensureSlotsLoaded()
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
            SquallDropdown(
                options: [L10n.t("form.hops.pick")] + hopCandidates.map(hopLabel),
                selection: Binding(
                    get: {
                        if let id = displaySlots.indices.contains(idx) ? displaySlots[idx] : nil,
                           let b = hopCandidates.first(where: { $0.id == id }) {
                            return hopLabel(b)
                        }
                        return L10n.t("form.hops.pick")
                    },
                    set: { newValue in
                        ensureSlotsLoaded()
                        if hopSlots.indices.contains(idx) {
                            hopSlots[idx] = hopCandidates.first { hopLabel($0) == newValue }?.id
                        }
                    }))
            .frame(maxWidth: .infinity)
            RowActionButton(label: "↑", danger: false) { moveHop(idx, -1) }
            RowActionButton(label: "↓", danger: false) { moveHop(idx, 1) }
            RowActionButton(label: "×", danger: true) { removeHop(idx) }
        }
    }

    private func moveHop(_ idx: Int, _ delta: Int) {
        ensureSlotsLoaded()
        let target = idx + delta
        guard target >= 0, target < hopSlots.count else { return }
        hopSlots.swapAt(idx, target)
    }

    private func removeHop(_ idx: Int) {
        ensureSlotsLoaded()
        guard hopSlots.indices.contains(idx) else { return }
        hopSlots.remove(at: idx)
    }

    // MARK: 高级（书签级保活）

    private var advancedSection: some View {
        CollapseSection(title: L10n.t("form.advanced")) {
            FormFieldRow(label: L10n.t("form.keepalive")) {
                HStack(spacing: 6) {
                    SquallTextField(placeholder: L10n.t("form.keepalive.ph"), text: $keepaliveText)
                    keepaliveHint
                }
            }
        }
    }

    /// 保活提示：仅去除首尾空白后的正整数显示「秒」；
    /// 空值由占位符「跟随全局」表达，零/负数/非数字明确提示将跟随全局（保存语义不变）
    @ViewBuilder
    private var keepaliveHint: some View {
        let trimmed = keepaliveText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            EmptyView()
        } else if let secs = Int(trimmed), secs > 0 {
            Text(L10n.t("form.keepalive.unit"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
        } else {
            Text(L10n.t("form.keepalive.willFollow"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
                .lineLimit(2)
        }
    }

    // MARK: 分类下拉（未分组 + 已有文件夹含空文件夹 + 新建分类弹窗）

    private var categoryOptions: [String] {
        [L10n.t("form.category.unGrouped")] + categories + [L10n.t("form.category.new")]
    }

    /// 下拉选中「新建分类」不直接生效（get 仍返回原值），由弹窗确认后写入 category
    private var categorySelection: Binding<String> {
        Binding(
            get: {
                let c = category.trimmingCharacters(in: .whitespaces)
                return c.isEmpty ? L10n.t("form.category.unGrouped") : c
            },
            set: { newValue in
                if newValue == L10n.t("form.category.new") {
                    newCategoryName = ""
                    showNewCategory = true
                } else if newValue == L10n.t("form.category.unGrouped") {
                    category = ""
                } else {
                    category = newValue
                }
            })
    }

    private var newCategoryPopover: some View {
        SquallModal(title: L10n.t("form.category.new"), width: 280,
                    onDismiss: { showNewCategory = false }) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("", text: $newCategoryName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: Radii.button).fill(p.ink0))
                    .overlay(RoundedRectangle(cornerRadius: Radii.button).stroke(p.line, lineWidth: 1))
                    .onSubmit { confirmNewCategory() }
                ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                               onCancel: { showNewCategory = false },
                               confirmTitle: L10n.t("common.save"),
                               onConfirm: { confirmNewCategory() })
            }
        }
    }

    /// 确认新建分类：立即建空文件夹（树区可见），当前连接保存后归入该分类
    private func confirmNewCategory() {
        let name = newCategoryName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        bookmarks.addFolder(name)
        category = name
        showNewCategory = false
    }

    // MARK: 草稿装载 / 保存

    private func loadDraft() {
        guard let d = draft else { return }
        title = d.title
        host = d.host
        port = d.port.map { "\($0)" } ?? "22"
        username = d.username
        authKind = d.authKind
        password = d.authKind == "password" ? draftPassword : ""
        keyPath = d.keyPath ?? ""
        passphrase = d.authKind == "key" ? draftPassword : ""
        category = d.category ?? ""
        // 分类弹窗态复位（草稿切换时不残留）
        showNewCategory = false
        newCategoryName = ""

        // 跳板引用 JSON -> 槽位
        hopSlots = draftHopIDs
        loadedDraftID = d.id
        keepaliveText = d.keepaliveInterval.map { "\($0)" } ?? ""
    }

    private func save() {
        guard var d = draft, loadedDraftID == d.id else { return }
        let originalKind = d.authKind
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
        // 先实体化槽位：兜底展示模式下 hopSlots 可能尚未装载，直接保存会把跳板存丢
        ensureSlotsLoaded()
        let ids = hopSlots.compactMap { $0 }.filter { id in
            hopCandidates.contains(where: { $0.id == id })
        }
        d.hops = ids.isEmpty ? nil : String(data: (try? JSONEncoder().encode(ids)) ?? Data(), encoding: .utf8)
        // 保活：非正数归 nil（跟随全局）
        let secs = Int(keepaliveText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        d.keepaliveInterval = secs > 0 ? secs : nil
        onSave(SavedBookmark(bookmark: d, originalKind: originalKind, originalSecret: draftPassword,
                             password: password, passphrase: passphrase))
    }
}
