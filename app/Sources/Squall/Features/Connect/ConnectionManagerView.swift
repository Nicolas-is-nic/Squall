import SwiftUI

// MARK: - 连接管理器弹窗（5.5 mgr）
//
// 窗口自适应宽度×62vh 居中浮层：ink2 底 边框 line 圆角 8 大阴影；工具条 + 树/表单双栏 + 底栏。
// 呈现方式：MainWindowView 顶层遮罩浮层（非系统 sheet），出现 0.12s scale 淡入。

struct ConnectionManagerView: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let onConnect: (SessionConfigSwift, UUID?) -> Void
    /// 出现时是否直接进入新建主机表单（home「新建主机」入口）
    var startInNewMode = false
    /// 右上角关闭（nil = 不显示关闭钮；1.3.0 真机反馈：此前只能 Esc 退出）
    var onClose: (() -> Void)? = nil
    /// 当前窗口可承载的最大高度（由外层按窗口尺寸传入，上下保留安全间距）
    var maxHeight: CGFloat = .infinity

    /// 选中态：书签编辑 / 文件夹 / 新建主机草稿
    enum Selection: Equatable {
        case bookmark(UUID)
        case folder(String)
        case newBookmark
    }

    @State private var searchText = ""
    /// 展开的文件夹名集合
    @State private var expandedFolders: Set<String> = []
    @State private var selected: Selection?
    /// 新建/编辑表单草稿
    @State private var draft: Bookmark?
    @State private var draftPassword = ""
    /// 当前草稿已保存凭据的读取状态（测试连接区分加载/缺失/失败；新建草稿为 missing）
    @State private var draftCredentialState: TestCredentialRead = .missing
    /// 正在编辑的既有书签 id（nil 表示新建草稿）；用于删除后清理失效草稿
    @State private var editingBookmarkID: UUID?
    /// 新建文件夹输入弹层
    @State private var showFolderInput = false
    @State private var newFolderName = ""
    /// 新建主机时预填的分类（来自选中的文件夹，右键或选中态入口写入）
    @State private var pendingCategory: String?
    /// 书签导入/导出弹窗（方案 B）
    @State private var showExport = false
    @State private var showImport = false
    /// 行内「删除」按钮的删除请求（书签/含连接文件夹二次确认由外层 ManagerOverlay 呈现）
    var onDeleteRequest: ((DeleteRequest) -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            HStack(spacing: 0) {
                treeColumn
                if draft != nil {
                    Rectangle().fill(p.line).frame(width: 1)
                    ManagerFormView(
                        bookmarks: bookmarks,
                        draft: $draft,
                        draftPassword: $draftPassword,
                        draftCredentialState: $draftCredentialState,
                        // 分类下拉候选：已有分类 ∪ 空文件夹，排序去重（新建分类弹窗可即时新增）
                        categories: Array(Set(bookmarks.allCategories)
                                            .union(bookmarks.emptyFolders)).sorted(),
                        // 取消走 closeForm：draft/selected/draftPassword 三态齐清
                        // （残留会让再点同行不触发 onChange；密码残留会被新建表单预填，review P1-2）
                        onCancel: { closeForm() },
                        onSave: { saved in
                            // 正在编辑的既有书签若已在别处被删除，禁止把旧草稿当作新建/更新写回
                            if let editing = editingBookmarkID,
                               !bookmarks.bookmarks.contains(where: { $0.id == editing }) {
                                closeForm()
                                return
                            }
                            do {
                                try bookmarks.save(saved.bookmark, password: saved.password)
                                closeForm()
                                ToastManager.shared.show(.success, L10n.t("toast.bookmarkSaved"))
                            } catch {
                                ToastManager.shared.show(.error, L10n.t("toast.bookmarkSaveFailed"))
                            }
                        }
                    )
                    .frame(width: 300)
                }
            }
            footer
        }
        .frame(maxWidth: 860)
        .frame(height: preferredHeight)
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink2)
                .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                        radius: p.modalShadow.radius, y: p.modalShadow.y)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(p.line, lineWidth: 1)
        )
        .overlay {
            // 新建文件夹命名弹窗：居中模态（原 toolbar 右上小浮层会被树区遮挡且位置偏角落）
            if showFolderInput {
                folderInputPopover
            }
        }
        .animation(p.menuAnimation, value: showFolderInput)
        .overlay {
            // 书签导出/导入（方案 B：口令加密跨机迁移）
            if showExport {
                ExportSheet(bookmarks: bookmarks, onDone: { showExport = false })
                    .zIndex(40)
            }
            if showImport {
                ImportSheet(bookmarks: bookmarks, onDone: { showImport = false })
                    .zIndex(40)
            }
        }
        .padding(.horizontal, 20)
        .onAppear {
            if startInNewMode { selected = .newBookmark }
            // 进入管理器默认全部展开（文件夹行为已收敛为：单击行即切换展开/收起）
            expandedFolders = Set(bookmarks.allCategories).union(bookmarks.emptyFolders)
        }
        .onChange(of: selected) { newValue in
            syncDraft(with: newValue)
        }
        // 删除成功后按书签库实际结果清理失效选择、草稿和预填分类；
        // 取消、失败或删除无关项时仍有效的编辑内容不受影响
        .onChange(of: bookmarks.bookmarks) { _ in reconcileAfterDataChange() }
        .onChange(of: bookmarks.emptyFolders) { _ in reconcileAfterDataChange() }
    }

    /// 书签/文件夹数据变化后的状态收口
    private func reconcileAfterDataChange() {
        let validFolders = Set(bookmarks.allCategories)
        let ids = Set(bookmarks.bookmarks.map(\.id))
        // 编辑中的书签被删除：关闭表单并清掉选择、草稿和临时密码，旧草稿不得作为新建再次保存
        if let editing = editingBookmarkID, !ids.contains(editing) {
            closeForm()
        }
        // 选中的书签已不存在：清除选择
        if case .bookmark(let id) = selected, !ids.contains(id) {
            selected = nil
            if editingBookmarkID == id {
                closeForm()
            }
        }
        // 选中的文件夹已不存在：清除失效的文件夹选择
        if case .folder(let name) = selected, !validFolders.contains(name) {
            selected = nil
            if draft == nil || editingBookmarkID == nil {
                draft = nil
                draftPassword = ""
                draftCredentialState = .missing
            }
        }
        // 待预填分类失效：清掉预填分类（真正的新建草稿仍保留，仅回到未分组）
        if let pending = pendingCategory, !validFolders.contains(pending) {
            pendingCategory = nil
            if editingBookmarkID == nil, draft != nil, draft?.category == pending {
                draft?.category = nil
            }
        }
    }

    /// 目标高度约 62vh，同时受当前窗口可用高度限制（上下安全间距）
    private var preferredHeight: CGFloat {
        let desired = (NSScreen.main?.visibleFrame.height ?? 900) * 0.62
        return max(320, min(desired, maxHeight))
    }

    /// 搜索条件是否生效
    private var searching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: 工具栏

    private var toolbar: some View {
        HStack(spacing: 8) {
            ManagerToolButton(title: L10n.t("mgr.newHost"), icon: .plus) {
                // 选中文件夹时新建：分类预填该文件夹名，保存即归入
                if case .folder(let name) = selected { pendingCategory = name } else { pendingCategory = nil }
                selected = .newBookmark
            }
            ManagerToolButton(title: L10n.t("mgr.newFolder"), icon: .plus) {
                showFolderInput = true
                newFolderName = ""
            }
            ManagerToolButton(title: L10n.t("secret.export.short"), icon: .folderOpen) {
                showExport = true
            }
            ManagerToolButton(title: L10n.t("secret.import.short"), icon: .folderOpen) {
                showImport = true
            }
            Spacer(minLength: 12)
            searchField
                .layoutPriority(1)
            if let onClose {
                PaneIconButton(title: "×", disabled: false, action: onClose)
                    .help(L10n.t("common.close"))
                    .accessibilityLabel(Text(L10n.t("common.close")))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    /// 搜索框随工具栏的剩余空间收窄。
    private var searchField: some View {
        ZStack(alignment: .leading) {
            if searchText.isEmpty {
                Text(L10n.t("mgr.search.ph"))
                    .font(.system(size: 12))
                    .foregroundStyle(p.fog)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }
            TextField("", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(p.snow)
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Capsule().fill(p.ink0))
        .overlay(Capsule().stroke(p.line, lineWidth: 1))
        .frame(minWidth: 180, idealWidth: 240, maxWidth: 240)
        .accessibilityLabel(Text(L10n.t("mgr.search.ph")))
    }

    /// 文件夹命名输入（居中模态 5.10：遮罩 + Esc/点遮罩关闭）
    private var folderInputPopover: some View {
        SquallModal(title: L10n.t("mgr.newFolder"), width: 320, onDismiss: { showFolderInput = false }) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("", text: $newFolderName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: Radii.button).fill(p.ink0))
                    .overlay(RoundedRectangle(cornerRadius: Radii.button).stroke(p.line, lineWidth: 1))
                    .onSubmit { confirmNewFolder() }
                ModalButtonRow(cancelTitle: L10n.t("common.cancel"),
                               onCancel: { showFolderInput = false },
                               confirmTitle: L10n.t("common.save"),
                               onConfirm: { confirmNewFolder() })
            }
        }
        .zIndex(30)
    }

    private func confirmNewFolder() {
        bookmarks.addFolder(newFolderName)
        expandedFolders.insert(newFolderName.trimmingCharacters(in: .whitespaces))   // 新文件夹默认展开
        showFolderInput = false
    }

    // MARK: 连接树

    private var treeColumn: some View {
        Group {
            if bookmarks.bookmarks.isEmpty && bookmarks.emptyFolders.isEmpty {
                emptyState(text: L10n.t("mgr.empty"))
            } else if topLevelNodes.isEmpty {
                // 搜索无匹配：与真空态区分，别误导用户新建
                emptyState(text: L10n.t("mgr.search.noMatch"))
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(topLevelNodes) { node in
                            nodeRow(node, depth: 0)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink0)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(p.line, lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// 树区空态：图标 + 引导文案（复用树盒描边样式，居中呈现）
    private func emptyState(text: String) -> some View {
        VStack(spacing: 12) {
            SquallIcon(kind: .folderOpen, side: 28)
                .foregroundStyle(p.fog)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(p.fog)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 底栏 mg-foot：上边框 line；右侧「双击连接」提示

    private var footer: some View {
        HStack {
            Spacer(minLength: 0)
            if !bookmarks.bookmarks.isEmpty {
                Text(L10n.t("mgr.foot.tip"))
                    .font(.system(size: 12))
                    .foregroundStyle(p.fog)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .overlay(alignment: .top) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 树数据：空文件夹 + 分类文件夹 + 未分组书签

    private var topLevelNodes: [TreeNode] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = query.isEmpty ? bookmarks.bookmarks : bookmarks.bookmarks.filter {
            $0.title.lowercased().contains(query)
                || $0.host.lowercased().contains(query)
                || $0.username.lowercased().contains(query)
        }
        let grouped = Dictionary(grouping: filtered) { $0.category ?? "" }
        var nodes: [TreeNode] = []

        let folderNames = Array(Set(grouped.keys).union(
            query.isEmpty ? bookmarks.emptyFolders : []
        )).filter { !$0.isEmpty }.sorted()
        for name in folderNames {
            nodes.append(.folder(name: name, bookmarks: grouped[name] ?? []))
        }
        for bookmark in (grouped[""] ?? []).sorted(by: HostOrder.less) {
            nodes.append(.host(bookmark))
        }
        return nodes
    }

    enum TreeNode: Identifiable {
        case folder(name: String, bookmarks: [Bookmark])
        case host(Bookmark)

        var id: String {
            switch self {
            case .folder(let name, _): return "folder:\(name)"
            case .host(let b): return "host:\(b.id.uuidString)"
            }
        }
    }

    // MARK: 节点行

    @ViewBuilder
    private func nodeRow(_ node: TreeNode, depth: Int) -> some View {
        switch node {
        case .folder(let name, let children):
            // 搜索命中折叠分组时临时展开，不写回原展开集合；清空搜索即恢复原折叠状态
            let expanded = searching || expandedFolders.contains(name)
            let total = bookmarks.bookmarks.filter { $0.category == name }.count
            VStack(spacing: 1) {
                TreeRowView(
                    kind: .folder(expanded: expanded, name: name, count: children.count, total: total),
                    depth: depth,
                    selected: selected == .folder(name),
                    query: searchText,
                    onTap: {
                        // 点文件夹：始终可选中并用于新建预填；搜索态点击不写回原展开集合
                        selected = .folder(name)
                        if !searching { toggleFolder(name) }
                    },
                    onDelete: {
                        // 有连接的文件夹 → 二次确认级联删除（按全组计数）；空文件夹直接删
                        let count = bookmarks.bookmarks.filter { $0.category == name }.count
                        if count > 0, let cb = onDeleteRequest {
                            cb(.folder(name: name, count: count))
                        } else {
                            bookmarks.removeFolder(name)
                        }
                    },
                    onNewInFolder: { newBookmark(in: $0) }
                )
                if expanded {
                    ForEach(children.sorted(by: HostOrder.less)) { bookmark in
                        TreeRowView(
                            kind: .host(bookmark),
                            depth: depth + 1,
                            selected: selected == .bookmark(bookmark.id),
                            query: searchText,
                            onTap: { selectHost(bookmark) },
                            onDoubleTap: { connectBookmark(bookmark) },
                            onEdit: { editHost(bookmark) },
                            onDelete: { onDeleteRequest?(.bookmark(bookmark)) }
                        )
                    }
                }
            }
        case .host(let bookmark):
            TreeRowView(
                kind: .host(bookmark),
                depth: depth,
                selected: selected == .bookmark(bookmark.id),
                query: searchText,
                onTap: { selectHost(bookmark) },
                onDoubleTap: { connectBookmark(bookmark) },
                onEdit: { editHost(bookmark) },
                onDelete: { onDeleteRequest?(.bookmark(bookmark)) }
            )
        }
    }

    private func toggleFolder(_ name: String) {
        if expandedFolders.contains(name) {
            expandedFolders.remove(name)
        } else {
            expandedFolders.insert(name)
        }
    }

    /// 在文件夹内新建连接（右键入口）：预填分类后进入新建表单
    private func newBookmark(in folder: String) {
        pendingCategory = folder
        selected = .newBookmark
    }

    // MARK: 动作

    private func connectBookmark(_ bookmark: Bookmark) {
        do {
            onConnect(try bookmarks.config(for: bookmark), bookmark.id)
        } catch {
            ToastManager.shared.show(.error, error.localizedDescription)
        }
    }


    /// 单击主机行：仅高亮选中并关掉旧表单（编辑是低频操作，入口在行内「编辑」按钮）
    private func selectHost(_ bookmark: Bookmark) {
        selected = .bookmark(bookmark.id)
        draft = nil
        draftPassword = ""   // 防上一书签密码残留进后续新建表单（review P1-2）
        draftCredentialState = .missing
        editingBookmarkID = nil
    }

    /// 打开编辑表单（行内「编辑」按钮）：装载完整草稿 + 密码读取状态
    private func editHost(_ bookmark: Bookmark) {
        selected = .bookmark(bookmark.id)
        draft = bookmark
        let credential = bookmarks.testCredential(for: bookmark)
        draftCredentialState = credential
        draftPassword = credential.loadedValue ?? ""
        editingBookmarkID = bookmark.id
    }

    /// 关闭编辑表单：三态一起清（selected 残留致 onChange 不触发；密码残留致错存，review P1-2）
    private func closeForm() {
        draft = nil
        selected = nil
        draftPassword = ""
        draftCredentialState = .missing
        editingBookmarkID = nil
    }

    /// 选中态 → 表单草稿（注意：.bookmark 只选中不装载表单，装载由 editHost 直接驱动）
    private func syncDraft(with selection: Selection?) {
        switch selection {
        case .bookmark:
            break
        case .newBookmark:
            // 新建：空白草稿（端口默认 22，用户名不预填）；选中文件夹时分类预填
            editingBookmarkID = nil
            draftPassword = ""   // 清上一书签装载的密码（review P1-2）
            draftCredentialState = .missing
            draft = Bookmark(title: "", host: "", port: 22,
                             username: "", authKind: "password")
            draft?.category = pendingCategory
        case .folder, .none:
            editingBookmarkID = nil
            draft = nil
            draftPassword = ""   // 同 P1-2
            draftCredentialState = .missing
        }
    }
}

// MARK: - 工具栏按钮

struct ManagerToolButton: View {
    @Environment(\.palette) private var p
    let title: String
    let icon: SquallIconKind
    var action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                SquallIcon(kind: icon, side: 12)
                Text(title)
                    .font(.system(size: 12))
            }
            .fixedSize()
            .foregroundStyle(hover ? p.amber : p.fog)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .overlay(
                RoundedRectangle(cornerRadius: Radii.button)
                    .stroke(hover ? p.amber : p.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}

// MARK: - 行内悬浮操作按钮（默认隐藏随行 hover 显现；danger hover 变 alert）

struct RowActionButton: View {
    @Environment(\.palette) private var p
    let label: String
    let danger: Bool
    /// 仅连接树使用带边框的文字按钮，跳板操作保留紧凑样式。
    var boxed: Bool = false
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, 5)
                .frame(minWidth: boxed ? 48 : 24, minHeight: 26)
                .background {
                    if boxed {
                        RoundedRectangle(cornerRadius: Radii.button).fill(p.ink1)
                    }
                }
                .overlay {
                    if boxed {
                        RoundedRectangle(cornerRadius: Radii.button)
                            .strokeBorder(hover ? foreground : p.line, lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
    }
    private var foreground: Color {
        hover ? (danger ? p.alert : p.amber) : p.fog
    }
}

// MARK: - 连接树行

struct TreeRowView: View {
    @Environment(\.palette) private var p

    enum Kind {
        case folder(expanded: Bool, name: String, count: Int, total: Int)
        case host(Bookmark)
    }

    let kind: Kind
    let depth: Int
    let selected: Bool
    let query: String
    let onTap: () -> Void
    var onDoubleTap: () -> Void = {}
    var onEdit: () -> Void = {}
    var onDelete: () -> Void = {}
    /// 文件夹行右键「新建连接」回调（仅文件夹行生效）
    var onNewInFolder: ((String) -> Void)? = nil

    @State private var hover = false

    /// 操作列固定预留宽度：悬停或选中只切换可见性，不移动名称与账号列
    private let actionColumnWidth: CGFloat = 102
    private let accountColumnWidth: CGFloat = 90

    var body: some View {
        // 行主体、账号与操作平级排布：操作按钮不在主体 Button 内，点击不会触发选中/连接；
        // 双击手势只挂在主体上，点在操作区或账号列不会触发连接。
        HStack(spacing: 10) {
            Button(action: onTap) {
                HStack(spacing: 7) {
                    leadingPart
                    middlePart
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(depth) * 14)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if case .host = kind { onDoubleTap() }
                }
            )

            usernameColumn
            actionsColumn
        }
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: Radii.button)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.button)
                .stroke(selected ? p.wave : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(.isButton)
        .modifier(FolderRowContextMenu(kind: kind, onNewInFolder: onNewInFolder))
    }

    private var rowBackground: Color {
        if selected { return p.ink2 }
        return hover ? p.ink2 : Color.clear
    }

    /// 操作按钮仅悬停或选中时显示，隐藏时不参与命中
    private var actionsVisible: Bool { hover || selected }

    // 前置：展开箭头（叶子隐藏）/ 图标
    @ViewBuilder
    private var leadingPart: some View {
        switch kind {
        case .folder(let expanded, _, _, _):
            Text("▸")
                .font(.system(size: 9))
                .foregroundStyle(p.fog)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .animation(p.menuAnimation, value: expanded)
                .frame(width: 12)
            SquallIcon(kind: .folder, side: 12)
                .foregroundStyle(p.amber)
        case .host:
            Color.clear.frame(width: 12, height: 1)
            SquallIcon(kind: .desktop, side: 12)
                .foregroundStyle(p.fog)
        }
    }

    @ViewBuilder
    private var middlePart: some View {
        switch kind {
        case .folder(_, let name, let count, let total):
            Text(highlighted(name))
                .font(.system(size: 13))
                .foregroundStyle(p.amber)
                .lineLimit(1)
            // 计数徽标：搜索态显示「匹配数/总数」，否则显示总数
            Text(searching ? "\(count)/\(total)" : "\(count)")
                .font(FontAssets.plexMono(11))
                .foregroundStyle(p.fog)
                .fixedSize()
        case .host(let bookmark):
            Text(highlighted(bookmark.title))
                .font(.system(size: 14))
                .foregroundStyle(p.snow)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(bookmark.title)
        }
    }

    @ViewBuilder
    private var usernameColumn: some View {
        switch kind {
        case .folder:
            EmptyView()
        case .host(let bookmark):
            Text(bookmark.username)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: accountColumnWidth, alignment: .trailing)
                .help(bookmark.username)
        }
    }

    private var actionsColumn: some View {
        HStack(spacing: 6) {
            if case .host = kind {
                RowActionButton(label: L10n.t("common.edit"), danger: false, boxed: true, action: onEdit)
                    .help(L10n.t("common.edit"))
                    .accessibilityLabel(Text(L10n.t("common.edit")))
            }
            RowActionButton(label: L10n.t("common.delete"), danger: true, boxed: true, action: onDelete)
                .help(L10n.t("common.delete"))
                .accessibilityLabel(Text(L10n.t("common.delete")))
        }
        .frame(width: actionColumnWidth, alignment: .trailing)
        // 账号右缘到首个按钮约 18pt（外层 HStack spacing 10 + 8）
        .padding(.leading, 8)
        .opacity(actionsVisible ? 1 : 0)
        .allowsHitTesting(actionsVisible)
        .accessibilityHidden(!actionsVisible)
    }

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var accessibilityText: String {
        switch kind {
        case .folder(_, let name, let count, let total):
            return searching ? "\(name) \(count)/\(total)" : "\(name) \(count)"
        case .host(let b):
            return "\(b.title) \(b.host) \(b.username)"
        }
    }

    /// 搜索命中高亮：命中文字底 searchHitBg（5.5）
    private func highlighted(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let range = attr.range(of: q,
                                                options: .caseInsensitive) else {
            return attr
        }
        attr[range].backgroundColor = p.searchHitBg
        return attr
    }
}

/// 文件夹行右键菜单（仅文件夹行挂载；与 SFTP 面板一致用原生 contextMenu）
private struct FolderRowContextMenu: ViewModifier {
    let kind: TreeRowView.Kind
    let onNewInFolder: ((String) -> Void)?

    func body(content: Content) -> some View {
        if case .folder(_, let name, _, _) = kind {
            content.contextMenu {
                Button { onNewInFolder?(name) } label: {
                    Text(L10n.t("mgr.newInFolder"))
                }
            }
        } else {
            content
        }
    }
}

/// 删除确认请求（管理器树行「删除」按钮触发；弹窗由 ManagerOverlay 全窗口呈现）
enum DeleteRequest {
    case bookmark(Bookmark)
    case folder(name: String, count: Int)
}
