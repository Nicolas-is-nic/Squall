import SwiftUI

// MARK: - 连接管理器弹窗（5.5 mgr）
//
// 860×62vh 居中浮层：ink2 底 边框 line 圆角 8 大阴影；工具条 + 树/表单双栏 + 底栏。
// 呈现方式：MainWindowView 顶层遮罩浮层（非系统 sheet），出现 0.12s scale 淡入。

struct ConnectionManagerView: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let sshConfigEntries: [SshConfigEntry]
    /// 双击主机/点击 ssh config 条目回调
    let onConnect: (SessionConfigSwift) -> Void
    /// 出现时是否直接进入新建主机表单（home「新建主机」入口）
    var startInNewMode = false

    /// 选中态：书签编辑 / 文件夹 / ssh config / 新建主机草稿
    enum Selection: Equatable {
        case bookmark(UUID)
        case folder(String)
        case sshConfig(String)
        case newBookmark
    }

    @State private var searchText = ""
    /// 展开的文件夹名集合
    @State private var expandedFolders: Set<String> = []
    @State private var selected: Selection?
    /// 新建/编辑表单草稿
    @State private var draft: Bookmark?
    @State private var draftPassword = ""
    /// 新建文件夹输入弹层
    @State private var showFolderInput = false
    @State private var newFolderName = ""
    /// 新建主机时预填的分类（来自选中的文件夹，右键或选中态入口写入）
    @State private var pendingCategory: String?
    /// 书签导入/导出弹窗（方案 B）
    @State private var showExport = false
    @State private var showImport = false
    /// 行内 × 的删除请求（书签/含连接文件夹二次确认由外层 ManagerOverlay 呈现）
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
                        // 分类下拉候选：已有分类 ∪ 空文件夹，排序去重（新建分类弹窗可即时新增）
                        categories: Array(Set(bookmarks.allCategories)
                                            .union(bookmarks.emptyFolders)).sorted(),
                        // 取消走 closeForm：draft/selected/draftPassword 三态齐清
                        // （残留会让再点同行不触发 onChange；密码残留会被新建表单预填，review P1-2）
                        onCancel: { closeForm() },
                        onSave: { saved in
                            bookmarks.save(saved.bookmark, password: saved.password)
                            ToastManager.shared.show(.success, L10n.t("toast.bookmarkSaved"))
                            draft = nil
                            // 保存后取消选中：残留 .bookmark(id) 会让再点同行「编辑」不触发 onChange（表单打不开）
                            selected = nil
                        }
                    )
                    .frame(width: 300)
                }
            }
            footer
        }
        .frame(width: 860, height: preferredHeight)
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(p.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                radius: p.modalShadow.radius, y: p.modalShadow.y)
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
        .onAppear {
            if startInNewMode { selected = .newBookmark }
            // 进入管理器默认全部展开（文件夹行为已收敛为：单击行即切换展开/收起）
            expandedFolders = Set(bookmarks.allCategories).union(bookmarks.emptyFolders)
        }
        .onChange(of: selected) { newValue in
            syncDraft(with: newValue)
        }
    }

    /// 高 62vh（5.5）
    private var preferredHeight: CGFloat {
        (NSScreen.main?.visibleFrame.height ?? 900) * 0.62
    }

    // MARK: 工具条 mg-tools：下边框 line，padding 10 4，间距 8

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
            searchField
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    /// 搜索框 mg-search：弹性宽 高 26 全圆角 14 底 ink0 聚焦 wave
    private var searchField: some View {
        TextField(L10n.t("mgr.search.ph"), text: $searchText)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(p.snow)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Capsule().fill(p.ink0))
            .overlay(Capsule().stroke(p.line, lineWidth: 1))
            .frame(maxWidth: .infinity)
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

    // MARK: 树区 mg-tree：ink0 底 边框 line 圆角 6 margin 10 padding 8

    private var treeColumn: some View {
        Group {
            if bookmarks.bookmarks.isEmpty && sshConfigEntries.isEmpty {
                // 真空态：无书签也无 ssh config，给引导（空描边盒意义不明）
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
                        // SSH Config 只读分组（5.6：独立分组 点击即连）
                        if !sshConfigEntries.isEmpty {
                            sshConfigSection
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(p.ink0)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(p.line, lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// 树区空态：图标 + 引导文案（复用树盒描边样式，居中呈现）
    private func emptyState(text: String) -> some View {
        VStack(spacing: 10) {
            SquallIcon(kind: .folderOpen, side: 28)
                .foregroundStyle(p.fog)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 底栏 mg-foot：上边框 line；右侧「双击连接」提示

    private var footer: some View {
        HStack {
            // 空态下「双击连接」提示无意义，隐藏（行高由 padding 保持不变）
            if !(bookmarks.bookmarks.isEmpty && sshConfigEntries.isEmpty) {
                Text(L10n.t("mgr.foot.tip"))
                    .font(.system(size: 12))
                    .foregroundStyle(p.fog)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 树数据：空文件夹 + 分类文件夹 + 未分组书签

    private var topLevelNodes: [TreeNode] {
        let query = searchText.lowercased()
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
        for bookmark in (grouped[""] ?? []).sorted(by: { $0.createdAt > $1.createdAt }) {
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
            let expanded = expandedFolders.contains(name)
            VStack(spacing: 1) {
                TreeRowView(
                    kind: .folder(expanded: expanded, name: name, count: children.count),
                    depth: depth,
                    selected: selected == .folder(name),
                    query: searchText,
                    onTap: {
                        // 点文件夹：选中并展开/收起（选中态供新建主机预填分类）
                        selected = .folder(name)
                        toggleFolder(name)
                    },
                    onDelete: {
                        // 有连接的文件夹 → 二次确认级联删除；空文件夹直接删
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
                    ForEach(children.sorted(by: { $0.createdAt > $1.createdAt })) { bookmark in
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

    /// SSH Config 只读分组（5.6：点击即连，图标区别于普通书签）
    private var sshConfigSection: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                Text(L10n.t("mgr.sshConfig"))
                    .font(FontAssets.plexMono(10))
                    .kerning(1)
                    .foregroundStyle(p.fog)
                Spacer()
            }
            .padding(.leading, 8)
            .padding(.vertical, 4)

            ForEach(sshConfigEntries) { entry in
                TreeRowView(
                    kind: .sshConfig(entry),
                    depth: 0,
                    selected: selected == .sshConfig(entry.alias),
                    query: "",
                    onTap: { connectSshConfig(entry) }
                )
            }
        }
    }

    // MARK: 动作

    private func connectBookmark(_ bookmark: Bookmark) {
        var cfg = bookmarks.config(for: bookmark)
        SettingsStore.shared.apply(to: &cfg)
        // 书签级保活覆盖全局（秒 → 毫秒；0/nil 跟随全局）
        if let secs = bookmark.keepaliveInterval, secs > 0 {
            cfg.keepaliveIntervalMs = UInt64(secs) * 1000
        }
        onConnect(cfg)
    }

    private func connectSshConfig(_ entry: SshConfigEntry) {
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
        // ProxyJump（M3）：解析为跳板链注入 cfg.ssh.hops
        if let jump = entry.proxyJump,
           let target = ProxyJumpParser.parse(jump),
           let all = SshConfigParser.loadDefault().first(where: { $0.alias == target.host }) {
            let hopAuth: SessionConfigSwift.SshAuthSwift
            if let keyPath = all.identityFile, let key = try? String(contentsOfFile: keyPath, encoding: .utf8) {
                hopAuth = .key(privateKey: key, passphrase: nil)
            } else {
                hopAuth = .agent
            }
            cfg.ssh?.hops = [SessionConfigSwift.SshHopSwift(
                host: all.effectiveHost,
                port: all.port ?? target.port ?? 22,
                username: all.user ?? target.username ?? NSUserName(),
                auth: hopAuth,
                knownHostsPath: nil
            )]
        }
        SettingsStore.shared.apply(to: &cfg)
        onConnect(cfg)
    }

    /// 单击主机行：仅高亮选中并关掉旧表单（编辑是低频操作，入口在行内「编辑」按钮）
    private func selectHost(_ bookmark: Bookmark) {
        selected = .bookmark(bookmark.id)
        draft = nil
        draftPassword = ""   // 防上一书签密码残留进后续新建表单（review P1-2）
    }

    /// 打开编辑表单（行内「编辑」按钮）：装载完整草稿 + 密码
    private func editHost(_ bookmark: Bookmark) {
        selected = .bookmark(bookmark.id)
        draft = bookmark
        draftPassword = bookmarks.password(for: bookmark)
    }

    /// 关闭编辑表单：三态一起清（selected 残留致 onChange 不触发；密码残留致错存，review P1-2）
    private func closeForm() {
        draft = nil
        selected = nil
        draftPassword = ""
    }

    /// 选中态 → 表单草稿（注意：.bookmark 只选中不装载表单，装载由 editHost 直接驱动）
    private func syncDraft(with selection: Selection?) {
        switch selection {
        case .bookmark:
            break
        case .newBookmark:
            // 新建：空白草稿（端口默认 22，用户名不预填）；选中文件夹时分类预填
            draftPassword = ""   // 清上一书签装载的密码（review P1-2）
            draft = Bookmark(title: "", host: "", port: 22,
                             username: "", authKind: "password")
            draft?.category = pendingCategory
        case .folder, .sshConfig, .none:
            draft = nil
            draftPassword = ""   // 同 P1-2
        }
    }
}

// MARK: - 工具条小按钮（5.5 tl：高 26 padding 0 9 边框 line 圆角 5 图标+文字；hover 文字与边框 amber）

struct ManagerToolButton: View {
    @Environment(\.palette) private var p
    let title: String
    let icon: SquallIconKind
    var action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SquallIcon(kind: icon, side: 11)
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
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(hover ? (danger ? p.alert : p.amber) : p.fog)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
    }
}

// MARK: - 树行（5.5 tnode）：高 26 padding 4 8 圆角 5 间距 7 12.5px
//
// hover 底 ink2；选中 ink2 + 内描边 1px wave；搜索命中文字底 searchHitBg。

struct TreeRowView: View {
    @Environment(\.palette) private var p

    enum Kind {
        case folder(expanded: Bool, name: String, count: Int)
        case host(Bookmark)
        case sshConfig(SshConfigEntry)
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

    var body: some View {
        // 行主体仍是 Button（onTapGesture 在本层级被吞，Button 可靠）；但行尾操作按钮必须
        // 放在 Button 之外——嵌套按钮点击时内外两个 action 都会触发（实测），点「编辑」会被
        // 外层 onTap 的 selectHost 立刻清掉 draft，表单永远打不开
        HStack(spacing: 7) {
            Button(action: onTap) {
                HStack(spacing: 7) {
                    leadingPart
                    middlePart
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailingPart
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .padding(.leading, CGFloat(depth) * 14)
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
        // 双击连接：手势挂在行容器（非 Button 本体），单击选中（不开表单）后第二击触发连接
        .simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleTap() })
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(.isButton)
        .modifier(FolderRowContextMenu(kind: kind, onNewInFolder: onNewInFolder))
    }

    private var rowBackground: Color {
        if selected { return p.ink2 }
        return hover ? p.ink2.opacity(0.6) : Color.clear
    }

    // 前置：展开箭头（叶子隐藏）/ 图标
    @ViewBuilder
    private var leadingPart: some View {
        switch kind {
        case .folder(let expanded, _, _):
            // 箭头 12px 宽位，▸ 展开 90° 旋转 0.15s（5.5）
            Text("▸")
                .font(.system(size: 9))
                .foregroundStyle(p.fog)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .animation(p.menuAnimation, value: expanded)
                .frame(width: 12)
            SquallIcon(kind: .folder, side: 12)
                .foregroundStyle(p.amber)
        case .host:
            Text(" ")
                .font(.system(size: 9))
                .frame(width: 12)
            SquallIcon(kind: .desktop, side: 12)
                .foregroundStyle(p.fog)
        case .sshConfig:
            Text(" ")
                .font(.system(size: 9))
                .frame(width: 12)
            SquallIcon(kind: .thunderbolt, side: 12)
                .foregroundStyle(p.wave)
        }
    }

    @ViewBuilder
    private var middlePart: some View {
        switch kind {
        case .folder(_, let name, let count):
            Text(highlighted(name))
                .font(.system(size: 12.5))
                .foregroundStyle(p.amber)
                .lineLimit(1)
            // 计数徽标：IBM Plex Mono 11，暗 #4d5b72 / 亮 fog
            Text("\(count)")
                .font(FontAssets.plexMono(11))
                .foregroundStyle(p.tertiaryText)
        case .host(let bookmark):
            Text(highlighted(bookmark.title))
                .font(.system(size: 12.5))
                .foregroundStyle(p.snow)
                .lineLimit(1)
        case .sshConfig(let entry):
            Text(highlighted(entry.alias))
                .font(.system(size: 12.5))
                .foregroundStyle(p.snow)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var trailingPart: some View {
        switch kind {
        case .folder:
            // 空文件夹 hover 显示删除
            if hover {
                RowActionButton(label: "×", danger: true, action: onDelete)
            }
        case .host(let bookmark):
            // 行内悬浮操作（编辑/删除）：默认透明度 0，行 hover 显现；删除 hover 变 alert
            if hover {
                RowActionButton(label: L10n.t("common.edit"), danger: false, action: onEdit)
                RowActionButton(label: "×", danger: true, action: onDelete)
            }
            // 用户名右对齐 fog 11
            Text(bookmark.username)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .frame(maxWidth: 90, alignment: .trailing)
        case .sshConfig(let entry):
            Text(entry.effectiveHost)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .frame(maxWidth: 120, alignment: .trailing)
        }
    }

    private var accessibilityText: String {
        switch kind {
        case .folder(_, let name, let count): return "\(name) \(count)"
        case .host(let b): return "\(b.title) \(b.host)"
        case .sshConfig(let e): return e.alias
        }
    }

    /// 搜索命中高亮：命中文字底 searchHitBg（5.5）
    private func highlighted(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        guard !query.isEmpty, let range = attr.range(of: query,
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
        if case .folder(_, let name, _) = kind {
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

/// 删除确认请求（管理器树行 × 触发；弹窗由 ManagerOverlay 全窗口呈现）
enum DeleteRequest {
    case bookmark(Bookmark)
    case folder(name: String, count: Int)
}
