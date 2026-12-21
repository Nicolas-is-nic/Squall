import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - SFTP 双栏面板（M2：列表/导航/隐藏开关/增删改/重命名/权限/拖拽互传）

/// 双栏文件管理器：左本地右远程（对齐参考实现 双栏；视觉走 DesignTokens）
struct SftpPanelView: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: SftpStore
    @ObservedObject var transfers: TransferQueue
    /// 外部编辑状态单独观察：它不走 SftpStore 的 @Published，绑定到 store 不会触发刷新
    @ObservedObject var editor: ExternalEditStore
    /// 设置项观察（显示隐藏文件等需要随设置即时生效，见 onChange）
    @ObservedObject private var settings = SettingsStore.shared

    /// 本地面板状态（本地直查 FileManager，独立小状态机）
    @StateObject private var local = LocalPaneModel()

    /// 对话框状态
    @State private var renameTarget: RenameTarget?
    @State private var permTarget: PermTarget?
    @State private var newFolderPane: PaneSide?

    struct PermTarget: Identifiable {
        let id = UUID()
        let side: PaneSide
        let entry: FileEntry
    }

    enum PaneSide: String, Identifiable { case local, remote; var id: String { rawValue } }

    struct RenameTarget: Identifiable {
        let id = UUID()
        let side: PaneSide
        let entry: FileEntry
        var name: String
    }

    var body: some View {
        VStack(spacing: 0) {
            if editor.dirtyCount > 0 {
                HStack(spacing: 8) {
                    Text(L10n.t("sftp.edit.pending", editor.dirtyCount))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(p.amber)
                    Spacer(minLength: 4)
                    PaneIconButton(title: L10n.t("sftp.edit.uploadAll"), disabled: false) {
                        Task {
                            for item in editor.items where item.dirty {
                                await store.uploadEdited(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(p.ink1)
                .overlay(alignment: .bottom) { Rectangle().fill(p.line).frame(height: 1) }
            }
            HStack(spacing: 0) {
                FilePaneView(
                    title: L10n.t("sftp.local"),
                    path: local.path,
                    entries: local.entries,
                    loading: false,
                    showHidden: $local.showHidden,
                    onBack: { local.back() },
                    onUp: { local.up() },
                    onHome: { local.goHome() },
                    onOpen: { local.open($0) },
                    onRefresh: { local.reload() },
                    onNewFolder: { newFolderPane = .local },
                    onRename: { entry in renameTarget = RenameTarget(side: .local, entry: entry, name: entry.name) },
                    onDelete: { entry in local.remove(entry) },
                    onPerms: { entry in permTarget = PermTarget(side: .local, entry: entry) },
                    onTransfer: { entry in
                        Task {
                            // 批作用域开始/结束：清「全部应用」决策残留（曾全 app 永久残留致冲突弹窗静默）
                            store.transfers.endBatch()
                            await store.upload(local: entry, from: local.path)
                            store.transfers.endBatch()
                        }
                    },
                    dragSide: .local,
                    onDropEntries: { payloads in
                        // 拖到本地面板 = 从远端下载（单 Task 串行派发：多文件共享同一批作用域，逐个冲突确认）
                        Task {
                            store.transfers.endBatch()
                            for payload in payloads where payload.side == .remote {
                                let remotePath = payload.panePath == "/"
                                    ? "/" + payload.name
                                    : payload.panePath + "/" + payload.name
                                await store.downloadByPath(remotePath: remotePath, isDir: payload.isDir,
                                                           name: payload.name, to: local.path) {
                                    local.reload()
                                }
                            }
                            store.transfers.endBatch()
                        }
                    },
                    onEditExternal: { entry in
                        NSWorkspace.shared.open(URL(fileURLWithPath: entry.fullPath(under: local.path)))
                    },
                    showSizeColumn: SettingsStore.shared.fileProps.contains("size"),
                    showDateColumn: SettingsStore.shared.fileProps.contains("modifyTime")
                )
                divider
                FilePaneView(
                    title: L10n.t("sftp.remote"),
                    path: store.path,
                    entries: store.entries,
                    loading: store.loading,
                    showHidden: Binding(
                        get: { storeRemoteHidden },
                        set: { storeRemoteHidden = $0 }
                    ),
                    onBack: { store.back() },
                    onUp: { store.up() },
                    onHome: { Task { await store.loadHome() } },
                    onOpen: { target in store.open(target) },
                    onRefresh: { Task { await store.reload() } },
                    onNewFolder: { newFolderPane = .remote },
                    onRename: { entry in renameTarget = RenameTarget(side: .remote, entry: entry, name: entry.name) },
                    onDelete: { entry in Task { try? await store.remove(entry: entry) } },
                    onPerms: { entry in permTarget = PermTarget(side: .remote, entry: entry) },
                    onTransfer: { entry in
                        Task {
                            // 批作用域开始/结束：清「全部应用」决策残留（曾全 app 永久残留致冲突弹窗静默）
                            store.transfers.endBatch()
                            await store.download(remote: entry, to: local.path) {
                                local.reload()
                            }
                            store.transfers.endBatch()
                        }
                    },
                    dragSide: .remote,
                    onDropEntries: { payloads in
                        // 拖到远程面板 = 上传（本地面板条目或 Finder 文件；单 Task 串行派发共享批作用域）
                        Task {
                            store.transfers.endBatch()
                            for payload in payloads where payload.side == .local {
                                let localFull = (payload.panePath as NSString).appendingPathComponent(payload.name)
                                if payload.isDir {
                                    await store.uploadDirByPath(localPath: localFull,
                                                                remotePath: SftpPath.join(store.path, payload.name))
                                } else {
                                    await store.uploadFileByPath(localPath: localFull,
                                                                 remotePath: SftpPath.join(store.path, payload.name))
                                }
                            }
                            await store.reload()
                            store.transfers.endBatch()
                        }
                    },
                    onEditExternal: { entry in
                        Task { await store.editRemote(entry: entry) }
                    },
                    onUploadEdited: { entry in
                        let remotePath = entry.fullPath(under: store.path)
                        if let item = editor.items.first(where: { $0.remotePath == remotePath }) {
                            Task { await store.uploadEdited(item) }
                        }
                    },
                    onDiscardEdited: { entry in
                        let remotePath = entry.fullPath(under: store.path)
                        if let item = store.editor.items.first(where: { $0.remotePath == remotePath }) {
                            store.discardEdited(item)
                        }
                    },
                    editedPaths: Set(editor.items.filter(\.dirty).map(\.remotePath)),
                    uploadingPaths: Set(editor.items.filter { store.uploadingEdits.contains($0.id) }.map(\.remotePath)),
                    showSizeColumn: SettingsStore.shared.fileProps.contains("size"),
                    showDateColumn: SettingsStore.shared.fileProps.contains("modifyTime")
                )
            }
            if let err = store.errorText ?? local.errorText {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(p.alert)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(p.ink1)
            }
        }
        .background(p.ink0)
        .task {
            await store.loadHomeIfNeeded()
            if SettingsStore.shared.autoRefreshSftp && !store.entries.isEmpty {
                await store.reload()
            }
        }
        // 显示隐藏文件：设置项变化即刻作用于两个已打开的面板（此前只在面板创建时读一次）
        .onChange(of: settings.sftpShowHidden) { value in
            local.showHidden = value
            storeRemoteHidden = value
        }
        .sheet(item: $renameTarget) { target in
            RenameSheet(target: target) { newName in
                Task {
                    do {
                        if target.side == .local {
                            try local.rename(entry: target.entry, to: newName)
                        } else {
                            try await store.rename(entry: target.entry, to: newName)
                        }
                    } catch {
                        local.errorText = "\(error)"
                    }
                    renameTarget = nil
                }
            } onCancel: { renameTarget = nil }
        }
        .sheet(item: $newFolderPane) { pane in
            NewFolderSheet { name in
                Task {
                    do {
                        if pane == .local {
                            try local.mkdir(name: name)
                        } else {
                            try await store.mkdir(name: name)
                        }
                    } catch {
                        local.errorText = "\(error)"
                    }
                    newFolderPane = nil
                }
            } onCancel: { newFolderPane = nil }
        }
        .sheet(isPresented: Binding(
            get: { editor.pendingOpenURL != nil },
            set: { if !$0 { editor.resolvePendingOpen(appURL: nil) } }
        )) {
            EditorPickSheet { url in editor.resolvePendingOpen(appURL: url) }
        }
        .sheet(item: $store.editConflict) { conflict in
            EditConflictSheet(name: conflict.item.displayName) { decision in
                store.resolveEditConflict(decision)
            }
        }
        .sheet(item: $permTarget) { target in
            PermissionEditor(entryName: target.entry.name, initial: target.entry.permissions, onApply: { perm in
                Task {
                    do {
                        if target.side == .remote {
                            try await store.setPermissions(entry: target.entry, perm: perm)
                        } else {
                            try local.setPermissions(entry: target.entry, perm: perm)
                        }
                    } catch {
                        local.errorText = "\(error)"
                    }
                    permTarget = nil
                }
            }, onCancel: { permTarget = nil })
        }
        .overlay(alignment: .top) {
            if let conflict = transfers.currentConflict {
                ConflictDialog(request: conflict, queue: transfers)
                    .padding(.top, 60)
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(p.line)
            .frame(width: 1)
    }

    @State private var storeRemoteHidden: Bool = UserDefaults.standard.object(forKey: "sftpShowHidden") as? Bool ?? true
}

// MARK: - 单栏（导航条 + 列表 + 右键菜单）

struct FilePaneView: View {
    @Environment(\.palette) private var p
    let title: String
    let path: String
    let entries: [FileEntry]
    let loading: Bool
    @Binding var showHidden: Bool
    let onBack: () -> Void
    let onUp: () -> Void
    let onHome: () -> Void
    let onOpen: (String) -> Void
    let onRefresh: () -> Void
    let onNewFolder: () -> Void
    let onRename: (FileEntry) -> Void
    let onDelete: (FileEntry) -> Void
    let onPerms: (FileEntry) -> Void
    /// 传输动作：本地面板=上传该条目，远程面板=下载该条目
    let onTransfer: (FileEntry) -> Void
    /// 拖拽源载荷（本地面板=本地条目可拖上传；远程面板=远端条目可拖下载）
    let dragSide: SftpPanelView.PaneSide
    /// 放落处理：收到拖入条目（来自对侧面板或 Finder）
    var onDropEntries: (([DragPayload]) -> Void)?
    /// 外部编辑器入口（本地：直接打开；远端：暂存下载后打开）
    var onEditExternal: ((FileEntry) -> Void)?
    /// 回传 / 放弃（仅远端且该文件有未回传修改时可用）
    var onUploadEdited: ((FileEntry) -> Void)?
    var onDiscardEdited: ((FileEntry) -> Void)?
    /// 有未回传修改的条目完整路径（行首黄点 + 右键菜单切换；按全路径而不是文件名，
    /// 否则浏览 / 时 /root/x/b.txt 的标记会串到 /b.txt）
    var editedPaths: Set<String> = []
    var uploadingPaths: Set<String> = []

    /// 列显隐（P1 filePropsEnabled）
    var showSizeColumn = true
    var showDateColumn = true

    /// 选中项完整路径（不保存条目快照；详情从当前目录最新可见条目解析）
    @State private var selectedPath: String?
    /// 窄栏「更多」菜单展开态
    @State private var showMore = false

    private var visible: [FileEntry] {
        showHidden ? entries : entries.filter { !$0.isHidden }
    }

    /// 当前选中完整路径对应的最新可见条目；切换目录/刷新/改名/删除/过滤/加载中都会失效清空
    private var selectedEntry: FileEntry? {
        guard !loading, let selectedPath else { return nil }
        return visible.first { $0.fullPath(under: path) == selectedPath }
    }

    var body: some View {
        GeometryReader { geo in
            let layout = FileColumnLayout(width: geo.size.width,
                                          showSize: showSizeColumn,
                                          showDate: showDateColumn)
            let narrow = geo.size.width < 420
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    navBar(width: geo.size.width)
                    if loading {
                        headerRow(layout)
                        Divider().overlay(p.line)
                        Spacer()
                        ProgressView()
                            .tint(p.amber)
                        Spacer()
                    } else if visible.isEmpty {
                        headerRow(layout)
                        Divider().overlay(p.line)
                        Spacer()
                        Text(L10n.t("sftp.empty"))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                        Spacer()
                    } else {
                        // 表头放进同一 ScrollView 并吸顶：滚动条占用宽度时与数据行仍共用同一有效宽度
                        ScrollView {
                            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                                Section {
                                    ForEach(visible) { entry in
                                        let fullPath = entry.fullPath(under: path)
                                        FileRow(entry: entry,
                                                selected: selectedPath == fullPath,
                                                layout: layout,
                                                edited: editedPaths.contains(fullPath))
                                            .contentShape(Rectangle())
                                            .onDrag {
                                                let payload = DragPayload(side: dragSide, name: entry.name,
                                                                          isDir: entry.isDir, panePath: path)
                                                return NSItemProvider(item: payload.encoded as NSString,
                                                                      typeIdentifier: DragPayload.typeId)
                                            }
                                            .onTapGesture {
                                                // 保存完整路径：同名条目在不同目录/过滤变化后不会误用旧详情
                                                selectedPath = fullPath
                                            }
                                            .simultaneousGesture(
                                                // 双击：开目录/传输文件（对齐 TreeRowView 已验收模式，
                                                // onTapGesture(count:2) 挂外层会被单击手势吞掉）
                                                TapGesture(count: 2).onEnded {
                                                    if entry.isDir {
                                                        onOpen(entry.fullPath(under: path))
                                                    } else {
                                                        if SettingsStore.shared.dblClickTransfer {
                                                            onTransfer(entry)
                                                        }
                                                    }
                                                }
                                            )
                                            .contextMenu {
                                                // 右键操作直接使用当前行对象
                                                contextItems(entry)
                                            }
                                    }
                                } header: {
                                    headerRow(layout)
                                        .background(p.ink0)
                                        .overlay(alignment: .bottom) {
                                            Rectangle().fill(p.line).frame(height: 1)
                                        }
                                }
                            }
                        }
                        .onDrop(of: [DragPayload.dropType, .fileURL], isTargeted: nil) { providers in
                            handleDrop(providers)
                        }
                    }
                    if let selected = selectedEntry {
                        detailBar(selected)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .background(p.ink0)

                // 窄栏「更多」菜单：弹层挂在面板顶层，点击空白关闭；宽栏不保留孤立菜单
                if showMore, narrow {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showMore = false }
                    moreMenu
                        .padding(.top, 32)
                        .padding(.trailing, 8)
                }
            }
            .onChange(of: narrow) { isNarrow in
                if !isNarrow { showMore = false }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.ink0)
        // 切换目录清空选择
        .onChange(of: path) { _ in
            selectedPath = nil
            showMore = false
        }
        // 刷新后同一完整路径按最新可见条目解析；删除、改名或被过滤后自动清空
        // （加载期间 selectedEntry 因 loading 守卫不展示旧详情，但保留选中路径以便刷新后读新属性）
        .onChange(of: visible) { current in
            guard let selectedPath else { return }
            if !current.contains(where: { $0.fullPath(under: path) == selectedPath }) {
                self.selectedPath = nil
            }
        }
    }

    /// 选中详情：完整文件名、大小、完整时间与权限（窄栏主列表隐藏权限/缩短时间时在此核对）
    private func detailBar(_ entry: FileEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.name)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(p.snow)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            HStack(spacing: 10) {
                if !entry.isDir {
                    Text(FileFormat.size(entry.size))
                }
                Text(FileFormat.date(entry.mtime))
                Text(FileFormat.permissionString(entry.permissions)
                     + " (" + FileFormat.permission(entry.permissions) + ")")
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(p.fog)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(p.ink1)
        .overlay(alignment: .top) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    /// 解析拖入载荷（对侧面板条目 + Finder 文件）
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var payloads: [DragPayload] = []
        let group = DispatchGroup()
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(DragPayload.typeId) {
                group.enter()
                provider.loadObject(ofClass: NSString.self) { obj, _ in
                    if let text = obj as? String, let payload = DragPayload.decode(text) {
                        payloads.append(payload)
                    }
                    group.leave()
                }
            } else if provider.canLoadObject(ofClass: NSURL.self) {
                group.enter()
                provider.loadObject(ofClass: NSURL.self) { obj, _ in
                    if let url = obj as? URL {
                        payloads.append(DragPayload(side: .local, name: url.lastPathComponent,
                                                    isDir: false, panePath: url.deletingLastPathComponent().path))
                    }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            if !payloads.isEmpty { onDropEntries?(payloads) }
        }
        return true
    }

    private func navBar(width: CGFloat) -> some View {
        let narrow = width < 420
        return HStack(spacing: 6) {
            if !narrow {
                Text(title)
                    .font(.system(size: 11, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(p.fog)
            }
            PaneIconButton(title: "‹", disabled: false, action: onBack)
            PaneIconButton(title: "↑", disabled: path == "/", action: onUp)
            if !narrow {
                PaneIconButton(title: L10n.t("sftp.home"), disabled: false, action: onHome)
                PaneIconButton(title: L10n.t("sftp.newFolder"), disabled: false, action: onNewFolder)
            }
            PaneIconButton(title: L10n.t("sftp.refresh"), disabled: false, action: onRefresh)
            Spacer(minLength: 4)
            Text(path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: narrow ? .infinity : 220, alignment: narrow ? .trailing : .center)
                .help(path)
            if narrow {
                moreButton
            } else {
                Toggle("", isOn: $showHidden)
                    .toggleStyle(.switch)
                    .tint(p.amber)
                    .labelsHidden()
                    .help(L10n.t("sftp.hidden"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(p.ink1)
    }

    private var moreButton: some View {
        Button(action: { showMore.toggle() }) {
            Text(L10n.t("sftp.more"))
                .font(.system(size: 11))
                .foregroundStyle(showMore ? p.amber : p.fog)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(showMore ? p.amber : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.t("sftp.more")))
    }

    private var moreMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            moreMenuButton(L10n.t("sftp.home")) {
                showMore = false
                onHome()
            }
            moreMenuButton(L10n.t("sftp.newFolder")) {
                showMore = false
                onNewFolder()
            }
            Divider().overlay(p.line)
            moreMenuButton(L10n.t(showHidden ? "sftp.hiddenOn" : "sftp.hiddenOff")) {
                // 收纳隐藏文件开关并标明状态
                showHidden.toggle()
            }
        }
        .padding(4)
        .frame(width: 176)
        .background(RoundedRectangle(cornerRadius: Radii.menu).fill(p.ink2))
        .overlay(RoundedRectangle(cornerRadius: Radii.menu).stroke(p.line, lineWidth: 1))
        .shadow(color: Color.black.opacity(p.popShadow.opacity),
                radius: p.popShadow.radius, y: p.popShadow.y)
        .zIndex(40)
    }

    private func moreMenuButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func headerRow(_ layout: FileColumnLayout) -> some View {
        HStack(spacing: 0) {
            Text(L10n.t("sftp.col.name"))
                .frame(maxWidth: .infinity, alignment: .leading)
            if layout.showSize {
                Text(L10n.t("sftp.col.size"))
                    .frame(width: layout.sizeWidth, alignment: .trailing)
            }
            if layout.showDate {
                Text(L10n.t("sftp.col.date"))
                    .frame(width: layout.dateWidth, alignment: .leading)
                    .padding(.leading, 10)
            }
            if layout.showMode {
                Text(L10n.t("sftp.col.mode"))
                    .frame(width: layout.modeWidth, alignment: .leading)
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .tracking(1)
        .foregroundStyle(p.fog)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func contextItems(_ entry: FileEntry) -> some View {
        if entry.isDir {
            Button(L10n.t("sftp.open")) { onOpen(entry.fullPath(under: path)) }
        } else {
            Button(L10n.t(dragSide == .local ? "sftp.upload" : "sftp.download")) { onTransfer(entry) }
        }
        if !entry.isDir {
            if editedPaths.contains(entry.fullPath(under: path)) {
                Button(L10n.t("sftp.edit.upload")) { onUploadEdited?(entry) }
                    .disabled(uploadingPaths.contains(entry.fullPath(under: path)))
                Button(L10n.t("sftp.edit.discard")) { onDiscardEdited?(entry) }
                    .disabled(uploadingPaths.contains(entry.fullPath(under: path)))
            } else if onEditExternal != nil {
                Button(L10n.t("sftp.edit.open")) { onEditExternal?(entry) }
            }
        }
        Button(L10n.t("sftp.rename")) { onRename(entry) }
        Button(L10n.t("sftp.perm")) { onPerms(entry) }
        Divider()
        Button(L10n.t("sftp.delete"), role: .destructive) { onDelete(entry) }
    }
}

/// 表头与行共用的自适应列宽：扣除滚动条与行内边距，优先保证文件名；
/// 空间不足时缩短时间、把权限移入选中详情，并尊重用户关闭的大小/时间列。
struct FileColumnLayout {
    let showSize: Bool
    let showDate: Bool
    let showMode: Bool
    let sizeWidth: CGFloat
    let dateWidth: CGFloat
    let modeWidth: CGFloat
    /// 时间列是否为缩短格式
    let compactDate: Bool

    init(width: CGFloat, showSize: Bool, showDate: Bool) {
        self.showSize = showSize
        self.showDate = showDate
        let content = max(0, width - 36) // 左右 12 内边距 + 12 滚动条预留
        let sizeW: CGFloat = showSize ? 80 : 0
        let dateW: CGFloat = showDate ? (content >= 420 ? 120 : 64) : 0
        let modeAllowed = content >= 360 && (content - sizeW - dateW) >= 160
        self.sizeWidth = sizeW
        self.dateWidth = dateW
        self.modeWidth = modeAllowed ? 78 : 0
        self.showMode = modeAllowed
        self.compactDate = showDate && content < 420
    }
}

/// 面板小图标按钮（tl 风格：26 高 边框 line fog 12；hover amber）
struct PaneIconButton: View {
    @Environment(\.palette) private var p
    let title: String
    let disabled: Bool
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(disabled ? p.dot : (hover ? p.amber : p.fog))
                .padding(.horizontal, 8)
                .frame(height: 24)
                // 命中区必须覆盖整个按钮矩形（扩展后）——SwiftUI 默认只命中可见内容（字形 + 描边），
                // 中央空白不响应，表现为「按钮看起来按了却没反应」（1.3.1 真机定位：20 次点击仅 3 次触发）
                .contentShape(Rectangle())
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(hover && !disabled ? p.amber : p.line, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
    }
}

/// 文件行：图标 + 名称 + 大小 + 日期 + 权限（目录 amber、hover ink2）
struct FileRow: View {
    @Environment(\.palette) private var p
    let entry: FileEntry
    let selected: Bool
    var layout = FileColumnLayout(width: 600, showSize: true, showDate: true)
    /// 有未回传的外部编辑修改
    var edited = false

    @State private var hover = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(entry.isDir ? "▸" : (entry.isSymlink ? "↗" : "·"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(entry.isDir ? p.amber : p.fog)
                    .frame(width: 14)
                Text(entry.name + (entry.isSymlink ? " " + L10n.t("sftp.link") : ""))
                    .font(.system(size: 12.5))
                    .foregroundStyle(entry.isDir ? p.amber : p.snow)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if edited {
                    Circle()
                        .fill(p.amber)
                        .frame(width: 5, height: 5)
                        .help(L10n.t("sftp.edit.dirty"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if layout.showSize {
                Text(entry.isDir ? "-" : FileFormat.size(entry.size))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(p.fog)
                    .frame(width: layout.sizeWidth, alignment: .trailing)
            }
            if layout.showDate {
                Text(layout.compactDate ? FileFormat.shortDate(entry.mtime) : FileFormat.date(entry.mtime))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.fog)
                    .lineLimit(1)
                    .frame(width: layout.dateWidth, alignment: .leading)
                    .padding(.leading, 10)
            }
            if layout.showMode {
                Text(FileFormat.permissionString(entry.permissions))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.fog)
                    .frame(width: layout.modeWidth, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: Radii.small)
                .fill(selected ? p.ink2 : (hover ? p.ink2 : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.small)
                .stroke(selected ? p.wave : .clear, lineWidth: 1)
        )
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
    }
}

// MARK: - 本地面板小状态机（独立于远程 SftpStore）

@MainActor
final class LocalPaneModel: ObservableObject {
    @Published var path = {
        let custom = UserDefaults.standard.string(forKey: "startDirectoryLocal") ?? ""
        return custom.isEmpty ? LocalFileStore.homeDirectory : custom
    }()
    @Published var entries: [FileEntry] = []
    @Published var errorText: String?
    @Published var showHidden = UserDefaults.standard.object(forKey: "sftpShowHidden") as? Bool ?? true
    private(set) var backStack: [String] = []

    init() {
        reload()
    }

    func reload() {
        do {
            entries = try LocalFileStore.list(path: path)
            errorText = nil
        } catch {
            errorText = "\(error)"
            entries = []
        }
    }

    func open(_ target: String) {
        backStack.append(path)
        path = target
        reload()
    }

    func back() {
        guard let last = backStack.popLast() else { return }
        path = last
        reload()
    }

    func up() {
        guard path != "/" else { return }
        open(LocalFileStore.parent(of: path))
    }

    func goHome() {
        open(LocalFileStore.homeDirectory)
    }

    func mkdir(name: String) throws {
        try LocalFileStore.mkdir(at: path, name: name)
        reload()
    }

    func remove(_ entry: FileEntry) {
        try? LocalFileStore.remove(path: entry.fullPath(under: path), isDir: entry.isDir)
        reload()
    }

    func rename(entry: FileEntry, to newName: String) throws {
        try LocalFileStore.rename(
            old: entry.fullPath(under: path),
            new: (path as NSString).appendingPathComponent(newName)
        )
        reload()
    }

    func setPermissions(entry: FileEntry, perm: UInt32) throws {
        try LocalFileStore.setPermissions(perm, path: entry.fullPath(under: path))
        reload()
    }
}

// MARK: - 重命名 / 新建文件夹输入弹层（复用 SquallModal）

struct RenameSheet: View {
    let target: SftpPanelView.RenameTarget
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    @State private var name: String

    init(target: SftpPanelView.RenameTarget, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.target = target
        self.onCommit = onCommit
        self.onCancel = onCancel
        _name = State(initialValue: target.name)
    }

    var body: some View {
        SquallModal(title: L10n.t("sftp.rename"), width: 360,
                    adaptsToAvailable: false, onDismiss: onCancel) {
            VStack(spacing: 12) {
                SquallTextField(placeholder: L10n.t("sftp.renamePlaceholder"), text: $name)
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onCancel,
                    confirmTitle: L10n.t("common.ok"),
                    onConfirm: { onCommit(name) }
                )
            }
        }
    }
}

struct NewFolderSheet: View {
    let onCommit: (String) -> Void
    let onCancel: () -> Void
    @State private var name = ""

    var body: some View {
        SquallModal(title: L10n.t("sftp.newFolder"), width: 360,
                    adaptsToAvailable: false, onDismiss: onCancel) {
            VStack(spacing: 12) {
                SquallTextField(placeholder: L10n.t("sftp.folderName"), text: $name)
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onCancel,
                    confirmTitle: L10n.t("common.ok"),
                    onConfirm: { onCommit(name) }
                )
            }
        }
    }
}

// MARK: - 拖拽载荷（跨面板拖拽互传；类型标识同进程注册即用）

struct DragPayload {
    static let typeId = "com.squall.sftpentry"
    /// 导出类型声明：UTType(typeId) 对未注册标识返回 nil（曾致面板一渲染即崩溃），exportedAs 恒可用
    static let dropType = UTType(exportedAs: typeId)

    let side: SftpPanelView.PaneSide
    let name: String
    let isDir: Bool
    /// 来源面板当前路径（本地面板为绝对路径前缀；远程面板为远端目录）
    let panePath: String

    /// 编码为字符串载荷
    var encoded: String {
        let sideKey = side == .local ? "local" : "remote"
        return "squall|\(sideKey)|\(isDir ? 1 : 0)|\(panePath)|\(name)"
    }

    static func decode(_ text: String) -> DragPayload? {
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0] == "squall" else { return nil }
        let side: SftpPanelView.PaneSide = parts[1] == "local" ? .local : .remote
        return DragPayload(side: side, name: parts[4], isDir: parts[2] == "1", panePath: parts[3])
    }
}

// MARK: - SftpStore 辅助（面板进入时懒加载 home + 拖拽路径版传输）

extension SftpStore {
    func loadHomeIfNeeded() async {
        if entries.isEmpty && backStack.isEmpty && path == "/" {
            await loadHome()
        }
    }
}

// MARK: - 外部编辑器选择（设置里未配置时）

/// 首次用外部编辑器时请用户选定应用：NSOpenPanel 以窗口 sheet 挂载，选中后写回设置
struct EditorPickSheet: View {
    @Environment(\.palette) private var p
    let onPicked: (URL?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("sftp.edit.pick.title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.snow)
            Text(L10n.t("sftp.edit.pick.body"))
                .font(.system(size: 11.5))
                .foregroundStyle(p.fog)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                pickButton(L10n.t("common.cancel")) { onPicked(nil) }
                pickButton(L10n.t("sftp.edit.pick.choose"), primary: true) {
                    presentPanel { url in onPicked(url) }
                }
            }
        }
        .padding(18)
        .frame(width: 420)
        .background(p.ink2)
    }

    /// 以 sheet 形式挂到当前窗口（不用 runModal：连点会被重放）
    private func presentPanel(completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
            completion(nil)
            return
        }
        panel.beginSheetModal(for: window) { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    private func pickButton(_ title: String, primary: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(primary ? p.priText : p.fog)
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: Radii.small)
                    .fill(primary ? p.amber : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: Radii.small)
                    .stroke(primary ? Color.clear : p.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 外部编辑回传冲突（编辑期间远端被改）

/// 三选：覆盖 / 放弃本地修改 / 另存为远端副本（`<名>-edited`）
struct EditConflictSheet: View {
    @Environment(\.palette) private var p
    let name: String
    let onDecide: (SftpStore.EditDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("sftp.edit.conflict.title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.snow)
            Text(L10n.t("sftp.edit.conflict.body", name))
                .font(.system(size: 11.5))
                .foregroundStyle(p.fog)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                sheetButton(L10n.t("sftp.edit.conflict.overwrite")) { onDecide(.overwrite) }
                sheetButton(L10n.t("sftp.edit.conflict.saveAs")) { onDecide(.saveAsCopy) }
                sheetButton(L10n.t("sftp.edit.conflict.discard"), primary: true) { onDecide(.discard) }
            }
        }
        .padding(18)
        .frame(width: 420)
        .background(p.ink2)
    }

    private func sheetButton(_ title: String, primary: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(primary ? p.priText : p.fog)
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: Radii.small)
                    .fill(primary ? p.amber : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: Radii.small)
                    .stroke(primary ? Color.clear : p.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
