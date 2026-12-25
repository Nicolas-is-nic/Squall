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
    /// 当前草稿已保存凭据读取状态（由连接管理器装载/回填，测试连接用于识别加载与失败）
    @Binding var draftCredentialState: TestCredentialRead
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
    /// SSH 连接测试控制器（独立请求；不写入书签/凭据/最近连接，不影响正式会话）
    @StateObject private var testController = SshTestController()
    @State private var passwordEdited = false
    @State private var passphraseEdited = false
    @State private var testDetailExpanded = false
    @State private var testEscMonitor: Any?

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
            ScrollViewReader { proxy in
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
                                SquallTextField(placeholder: "", text: passwordBinding, secure: true)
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
                                SquallTextField(placeholder: "", text: passphraseBinding, secure: true)
                            }
                        }
                        FormFieldRow(label: L10n.t("form.category")) {
                            SquallDropdown(options: categoryOptions, selection: categorySelection)
                        }
                        hopSection
                        advancedSection
                        testSection
                            .id("sshTestSection")
                    }
                    .padding(12)
                }
                .onChange(of: testController.state) { newState in
                    guard newState != .idle else { return }
                    withAnimation(p.menuAnimation) {
                        proxy.scrollTo("sshTestSection", anchor: .bottom)
                    }
                }
            }

            footer
        }
        // 草稿装载用 .task(id:)：onAppear/onChange 会在视图插入的同一渲染事务里写 @State，
        // 失效通知被 SwiftUI 丢弃（跳板行不渲染、点「+添加跳板」后旧值才浮现的时序 bug）；
        // .task 在事务外执行，插入与 draft 内容变化都能干净触发
        .task(id: draft) {
            loadDraft()
            await awaitCredentialIfLoading()
        }
        .onChange(of: draft?.id) { _ in resetTestState() }
        .onChange(of: host) { _ in invalidateTestForEdit() }
        .onChange(of: port) { _ in invalidateTestForEdit() }
        .onChange(of: username) { _ in invalidateTestForEdit() }
        .onChange(of: authKind) { _ in invalidateTestForEdit() }
        .onChange(of: keyPath) { _ in invalidateTestForEdit() }
        .onChange(of: hopSlots) { _ in invalidateTestForEdit() }
        .onChange(of: keepaliveText) { _ in invalidateTestForEdit() }
        .onChange(of: testHasPrompt) { _ in refreshTestEscMonitor() }
        .overlay {
            // 新建分类命名弹窗（居中模态，同连接管理器的文件夹命名弹层样式）
            if showNewCategory {
                newCategoryPopover
            }
        }
        .animation(p.menuAnimation, value: showNewCategory)
        .onDisappear {
            removeTestEscMonitor()
            testController.reset()
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(p.line).frame(height: 1)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    testButton
                    Spacer(minLength: 8)
                    SquallButton(title: L10n.t("common.cancel")) { cancelForm() }
                    SquallPrimaryButton(title: L10n.t("common.save"), disabled: testController.isBusy) { save() }
                }
                VStack(alignment: .leading, spacing: 8) {
                    testButton
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        SquallButton(title: L10n.t("common.cancel")) { cancelForm() }
                        SquallPrimaryButton(title: L10n.t("common.save"), disabled: testController.isBusy) { save() }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private var testButton: some View {
        Group {
            if testController.isBusy {
                SquallButton(title: L10n.t("ssh.test.stop"), disabled: false) {
                    testController.stop()
                }
            } else {
                SquallButton(title: L10n.t("ssh.test.button"), disabled: testStartDisabled) {
                    startTest()
                }
            }
        }
        .help(testController.isBusy ? L10n.t("ssh.test.stop") : L10n.t("ssh.test.button"))
        .accessibilityLabel(Text(testController.isBusy ? L10n.t("ssh.test.stop") : L10n.t("ssh.test.button")))
    }

    private var testStartDisabled: Bool {
        if pickingKeyFile || draft == nil || loadedDraftID != draft?.id { return true }
        // 已存凭据仍在加载且用户尚未输入时禁止发起；主动输入后使用表单值。
        guard draftCredentialState.isLoading, authKind == draft?.authKind else { return false }
        return (authKind == "key" && !passphraseEdited) || (authKind == "password" && !passwordEdited)
    }

    private var passwordBinding: Binding<String> {
        Binding(get: { password }, set: { value in
            password = value
            passwordEdited = true
            invalidateTestForEdit()
        })
    }

    private var passphraseBinding: Binding<String> {
        Binding(get: { passphrase }, set: { value in
            passphrase = value
            passphraseEdited = true
            invalidateTestForEdit()
        })
    }

    private var testHasPrompt: Bool {
        testController.hasPendingPrompt
    }

    private func cancelForm() {
        testController.reset()
        removeTestEscMonitor()
        onCancel()
    }

    private func resetTestState() {
        testDetailExpanded = false
        testController.reset()
    }

    /// 修改连接参数：取消在途测试并清掉旧结果/旧提示（不稳定展示不得覆盖新草稿）。
    private func invalidateTestForEdit() {
        testDetailExpanded = false
        testController.reset()
    }

    private func startTest() {
        guard !testController.isBusy, !testStartDisabled,
              let d = draft, loadedDraftID == d.id else { return }
        ensureSlotsLoaded()
        let snapshot = SshTestDraftSnapshot(
            draftID: d.id,
            isExistingBookmark: bookmarks.bookmarks.contains { $0.id == d.id },
            originalAuthKind: d.authKind,
            host: host,
            portText: port,
            username: username,
            authKind: authKind,
            password: password,
            keyPath: keyPath.trimmingCharacters(in: .whitespacesAndNewlines),
            passphrase: passphrase,
            passwordEdited: passwordEdited,
            passphraseEdited: passphraseEdited,
            hopSlots: hopSlots,
            proxy: d.proxy,
            keepaliveSeconds: parseKeepaliveSeconds(keepaliveText))
        let settings = SettingsStore.shared
        let settingsSnapshot = SshTestSettingsSnapshot(
            sshReadyTimeoutMs: UInt64(max(0, settings.sshReadyTimeout)),
            keepaliveIntervalMs: UInt64(max(0, settings.keepaliveInterval)),
            keepaliveCountMax: UInt32(max(0, settings.keepaliveCountMax)),
            terminalType: settings.terminalType,
            enableGlobalProxy: settings.enableGlobalProxy,
            defaultProxy: settings.defaultProxy)
        let records = bookmarks.bookmarks.map(\.testRecord)
        testDetailExpanded = false
        testController.start(
            snapshot: snapshot,
            records: records,
            settings: settingsSnapshot,
            homeDirectory: bookmarks.testHomeDirectory,
            credentialReader: { [bookmarks] id in
                guard let bookmark = bookmarks.bookmarks.first(where: { $0.id == id }) else {
                    return .missing
                }
                return bookmarks.testCredential(for: bookmark)
            })
    }

    private func parseKeepaliveSeconds(_ text: String) -> Int? {
        let secs = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return secs > 0 ? secs : nil
    }

    private func applyCredentialState(_ state: TestCredentialRead, for draft: Bookmark) {
        guard self.draft?.id == draft.id, loadedDraftID == draft.id else { return }
        draftCredentialState = state
        guard case .loaded(let value) = state else { return }
        // 迟到回填只更新未编辑字段与原始值（保存比较用），不得覆盖用户输入/主动清空。
        draftPassword = value
        let originalKind = SshTestPlanner.normalizedAuthKind(draft.authKind)
        if originalKind == "password" {
            if !passwordEdited { password = value }
        } else if originalKind == "key" {
            if !passphraseEdited { passphrase = value }
        }
    }

    private func awaitCredentialIfLoading() async {
        guard let d = draft, loadedDraftID == d.id,
              bookmarks.bookmarks.contains(where: { $0.id == d.id }),
              draftCredentialState.isLoading else { return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled { return }
            guard draft?.id == d.id, loadedDraftID == d.id else { return }
            let state = bookmarks.testCredential(for: d)
            if state.isLoading { continue }
            applyCredentialState(state, for: d)
            return
        }
    }

    private func refreshTestEscMonitor() {
        removeTestEscMonitor()
        guard testHasPrompt else { return }
        testEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, !event.isARepeat,
                  testController.hasPendingPrompt else { return event }
            testController.stop()
            return nil
        }
    }

    private func removeTestEscMonitor() {
        if let monitor = testEscMonitor {
            NSEvent.removeMonitor(monitor)
            testEscMonitor = nil
        }
    }


    // MARK: - 测试结果与提示（表单内联，操作区上方可滚动区域）

    @ViewBuilder
    private var testSection: some View {
        switch testController.state {
        case .idle:
            EmptyView()
        case .preparing(let step):
            testCard(accent: p.wave) {
                HStack(spacing: 8) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(0.65)
                        .frame(width: 14, height: 14)
                    Text(preparingText(step))
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.snow)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        case .connecting(let progress):
            testCard(accent: p.wave) {
                HStack(spacing: 8) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(0.65)
                        .frame(width: 14, height: 14)
                    Text(progress.map(SshTestDiagnosticFormatter.progressText)
                         ?? L10n.t("ssh.test.connecting"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.snow)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        case .hostKey(let prompt, _):
            hostKeyCard(prompt)
        case .auth(let prompt, _):
            SshTestAuthPromptCard(
                prompt: prompt,
                busy: testController.promptActionInFlight,
                onSubmit: { responses in
                    testController.submitAuth(promptId: prompt.promptId, responses: responses)
                },
                onCancel: { testController.stop() })
                .id("\(prompt.requestId):\(prompt.promptId)")
        case .succeeded(let elapsedMs):
            successCard(elapsedMs)
        case .failed(let diagnostic):
            failureCard(diagnostic)
        case .cancelled:
            cancelledCard
        }
    }

    private func preparingText(_ step: SshTestPreparationStep) -> String {
        switch step {
        case .config: return L10n.t("ssh.test.preparing.config")
        case .credentials: return L10n.t("ssh.test.preparing.credentials")
        case .key: return L10n.t("ssh.test.preparing.key")
        }
    }

    private func testCard<Content: View>(accent: Color,
                                         @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radii.menu).fill(p.ink1))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(accent)
                .frame(width: 2)
                .padding(.vertical, 6)
        }
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(p.line, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func hostKeyCard(_ prompt: SshTestHostKeyPrompt) -> some View {
        testCard(accent: p.amber) {
            Text(L10n.t("ssh.test.hostkey.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.snow)
                .fixedSize(horizontal: false, vertical: true)
            let hostLabel = SshTestDiagnosticFormatter.hostKeyHostLabel(prompt)
            if !hostLabel.isEmpty {
                Text(L10n.t("ssh.prompt.host", hostLabel))
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(SshTestDiagnosticFormatter.hostKeyWarning(prompt))
                .font(.system(size: 11.5))
                .foregroundStyle(p.amber)
                .fixedSize(horizontal: false, vertical: true)
            Text(TerminalTabView.displayFingerprint(keyType: prompt.keyType,
                                                    fingerprint: prompt.fingerprint))
                .font(FontAssets.plexMono(11.5))
                .foregroundStyle(p.snow)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.t("ssh.test.hostkey.onlyOnce"))
                .font(.system(size: 10.5))
                .foregroundStyle(p.fog)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    SquallButton(title: L10n.t("common.reject"),
                                 disabled: testController.promptActionInFlight) {
                        testController.confirmHostKey(accept: false)
                    }
                    Spacer(minLength: 0)
                    SquallPrimaryButton(title: L10n.t("ssh.test.hostkey.acceptOnce"),
                                        disabled: testController.promptActionInFlight) {
                        testController.confirmHostKey(accept: true)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SquallButton(title: L10n.t("common.reject"),
                                 disabled: testController.promptActionInFlight) {
                        testController.confirmHostKey(accept: false)
                    }
                    SquallPrimaryButton(title: L10n.t("ssh.test.hostkey.acceptOnce"),
                                        disabled: testController.promptActionInFlight) {
                        testController.confirmHostKey(accept: true)
                    }
                }
            }
        }
    }

    private func successCard(_ elapsedMs: Int) -> some View {
        testCard(accent: p.signal) {
            Text(L10n.t("ssh.test.success.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.signal)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.t("ssh.test.success.elapsed", "\(max(0, elapsedMs))"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
            SquallButton(title: L10n.t("ssh.test.retry"), disabled: testStartDisabled) {
                startTest()
            }
        }
    }

    private func failureCard(_ diagnostic: SshTestDiagnostic) -> some View {
        let text = SshTestDiagnosticFormatter.text(for: diagnostic)
        return testCard(accent: p.alert) {
            Text(text.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.snow)
                .fixedSize(horizontal: false, vertical: true)
            if let nodeStage = text.nodeStage {
                Text(nodeStage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.snow)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(text.reason)
                .font(.system(size: 11.5))
                .foregroundStyle(p.alert)
                .fixedSize(horizontal: false, vertical: true)
            if !text.suggestion.isEmpty {
                Text(text.suggestion)
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = text.detail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.fog)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    detailToggleButton
                    SquallTextButton(title: L10n.t("ssh.test.copy")) {
                        copyFailure(text.copyText)
                    }
                    Spacer(minLength: 0)
                    SquallButton(title: L10n.t("ssh.test.retry"), disabled: testStartDisabled) {
                        startTest()
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    detailToggleButton
                    SquallTextButton(title: L10n.t("ssh.test.copy")) {
                        copyFailure(text.copyText)
                    }
                    SquallButton(title: L10n.t("ssh.test.retry"), disabled: testStartDisabled) {
                        startTest()
                    }
                }
            }
            if testDetailExpanded {
                ScrollView {
                    Text(text.copyText)
                        .font(.system(size: 11))
                        .foregroundStyle(p.fog)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: Radii.button).fill(p.ink0))
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.button)
                        .stroke(p.line, lineWidth: 1)
                )
            }
        }
    }

    private var detailToggleButton: some View {
        SquallTextButton(title: L10n.t(testDetailExpanded ? "ssh.test.hideDetails" : "ssh.test.showDetails")) {
            testDetailExpanded.toggle()
        }
    }

    private var cancelledCard: some View {
        testCard(accent: p.amber) {
            Text(L10n.t("ssh.test.cancelled"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.amber)
            Text(L10n.t("ssh.test.cancelled.detail"))
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
                .fixedSize(horizontal: false, vertical: true)
            SquallButton(title: L10n.t("ssh.test.retry"), disabled: testStartDisabled) {
                startTest()
            }
        }
    }

    private func copyFailure(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        ToastManager.shared.show(.success, L10n.t("ssh.test.copied"))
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
        resetTestState()
        passwordEdited = false
        passphraseEdited = false
        let isExisting = bookmarks.bookmarks.contains { $0.id == d.id }
        if !isExisting {
            draftCredentialState = .missing
        }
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
        if isExisting, case .loaded = draftCredentialState {
            applyCredentialState(draftCredentialState, for: d)
        }
    }

    private func save() {
        guard !testController.isBusy, var d = draft, loadedDraftID == d.id else { return }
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

// MARK: - 测试交互认证提示卡片（多轮/零问题/隐藏输入；表单内联，不干扰其他终端）

private struct SshTestAuthPromptCard: View {
    @Environment(\.palette) private var p
    let prompt: SshTestAuthPrompt
    let busy: Bool
    let onSubmit: ([String]) -> Void
    let onCancel: () -> Void
    @State private var answers: [String]

    init(prompt: SshTestAuthPrompt, busy: Bool,
         onSubmit: @escaping ([String]) -> Void, onCancel: @escaping () -> Void) {
        self.prompt = prompt
        self.busy = busy
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _answers = State(initialValue: Array(repeating: "", count: prompt.items.count))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(prompt.name.isEmpty ? L10n.t("ssh.test.auth.title") : prompt.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.snow)
                .fixedSize(horizontal: false, vertical: true)
            if let hostText = SshTestDiagnosticFormatter.promptHostText(
                role: prompt.role, hopIndex: prompt.hopIndex,
                host: prompt.host, port: prompt.port), !hostText.isEmpty {
                Text(L10n.t("ssh.prompt.host", hostText))
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !prompt.instruction.isEmpty {
                Text(prompt.instruction)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if prompt.items.isEmpty {
                Text(L10n.t("ssh.test.auth.noPrompts"))
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(prompt.items.enumerated()), id: \.offset) { index, item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.prompt)
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                        SquallTextField(placeholder: "", text: binding(index), secure: !item.echo)
                    }
                }
            }
            Text(L10n.t("ssh.test.auth.cancelHint"))
                .font(.system(size: 10.5))
                .foregroundStyle(p.fog)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    SquallButton(title: L10n.t("common.cancel")) { onCancel() }
                    Spacer(minLength: 0)
                    SquallPrimaryButton(title: L10n.t("ssh.test.auth.submit"), disabled: busy) { submit() }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SquallButton(title: L10n.t("common.cancel")) { onCancel() }
                    SquallPrimaryButton(title: L10n.t("ssh.test.auth.submit"), disabled: busy) { submit() }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radii.menu).fill(p.ink1))
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(p.line, lineWidth: 1)
        )
    }

    private func binding(_ index: Int) -> Binding<String> {
        Binding(
            get: { index < answers.count ? answers[index] : "" },
            set: { value in
                if index < answers.count { answers[index] = value }
            })
    }

    private func submit() {
        guard !busy, answers.count == prompt.items.count else { return }
        onSubmit(answers)
    }
}
