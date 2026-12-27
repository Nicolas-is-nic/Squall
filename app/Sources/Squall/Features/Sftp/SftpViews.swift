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
    let active: Bool
    @State private var panelID = UUID()
    @State private var expanded = false
    @State private var localSelection = SftpSelection()
    @State private var remoteSelection = SftpSelection()
    @State private var decoding = false
    @State private var foreground = false
    @State private var deferredLocal: String?
    @State private var deferredRemote: String?

    private var canTransfer: Bool {
        active && store.ready && local.readyPath == local.path && store.preparingCount == nil && !decoding
    }

    private func submit(_ payloads: [DragPayload], to destination: String) {
        guard foreground, canTransfer, let first = payloads.first else { return }
        let upload = first.side == .local
        let root = upload ? local.path : store.path
        let entries = upload ? local.entries : store.entries
        let hidden = upload ? local.showHidden : storeRemoteHidden
        let available = Dictionary(grouping: entries.filter { hidden || !$0.isHidden }, by: { Data($0.name.utf8) })
        let selection = upload ? localSelection : remoteSelection
        var sources: [(FileEntry, String)] = []
        guard destination.utf8.elementsEqual((upload ? store.path : local.path).utf8) else {
            store.errorText = L10n.t("sftp.batch.invalid")
            return
        }
        for payload in payloads {
            if payload.panel == nil && upload {
                let path = SftpPath.join(payload.panePath, payload.name)
                let file = FileEntry(name: payload.name, isDir: payload.isDir, isSymlink: false, size: 0, permissions: 0, mtime: 0)
                sources.append((file, path))
            } else {
                guard payload.panel == panelID, payload.side == first.side, payload.panePath.utf8.elementsEqual(root.utf8),
                      let entry = available[Data(payload.name.utf8)]?.first, entry.isDir == payload.isDir,
                      entry.size == payload.size, entry.isSymlink == payload.link,
                      payloads.count == 1 || (selection.paths.count == payloads.count &&
                          selection.paths.contains(Data(entry.fullPath(under: root).utf8))) else {
                    store.errorText = L10n.t("sftp.batch.invalid"); return
                }
                sources.append((entry, entry.fullPath(under: root)))
            }
        }
        SftpBatch(store: store, kind: upload ? .upload : .download, target: destination) { [weak store, weak local] in
            if !foreground {
                if upload && store?.path.utf8.elementsEqual(destination.utf8) == true { deferredRemote = destination }
                if !upload && local?.path == destination { deferredLocal = destination }
                return
            }
            if upload {
                Task { if let store, store.path.utf8.elementsEqual(destination.utf8) { await store.reload() } }
            } else if local?.path == destination { local?.reload() }
        }.start(sources)
    }

    @ViewBuilder private var batchStatus: some View {
        if let count = store.preparingCount {
            HStack {
                Text(L10n.t("sftp.batch.preparing", count))
                Spacer()
                PaneIconButton(title: L10n.t("sftp.transfer.cancelQueued"), disabled: false) { transfers.cancelQueued() }
            }.padding(.horizontal, 12)
        }
        if let result = store.batchReport {
            HStack {
                Text(result.summary)
                Spacer()
                if !result.details.isEmpty {
                    PaneIconButton(title: L10n.t(expanded ? "sftp.batch.hide" : "sftp.batch.details"), disabled: false) { expanded.toggle() }
                }
                PaneIconButton(title: L10n.t("sftp.clearHistory"), disabled: false) { store.batchReport = nil }
            }.padding(.horizontal, 12)
            if expanded && !result.details.isEmpty {
                ScrollView { Text(result.details.joined(separator: "\n")).textSelection(.enabled) }.frame(maxHeight: 100)
            }
        }
    }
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

    enum PaneSide: String, Identifiable, Codable { case local, remote; var id: String { rawValue } }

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
                    dragSide: .local, panel: panelID, selection: $localSelection, decoding: $decoding,
                    enabled: canTransfer, active: active && store.batchConflict == nil,
                    onTransfer: { submit($0, to: store.path) }, onDropEntries: submit,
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
                    dragSide: .remote, panel: panelID, selection: $remoteSelection, decoding: $decoding,
                    enabled: canTransfer, active: active && store.batchConflict == nil,
                    onTransfer: { submit($0, to: local.path) }, onDropEntries: submit,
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
            batchStatus.font(.system(size: 11)).foregroundStyle(p.fog)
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
        .onAppear { foreground = active }
        .onDisappear { foreground = false }
        .onChange(of: active) { value in
            foreground = value
            if value {
                if deferredLocal == local.path { local.reload() }
                if let target = deferredRemote {
                    Task { if store.path.utf8.elementsEqual(target.utf8) { await store.reload() } }
                }
                deferredLocal = nil
                deferredRemote = nil
            }
        }
        .task(id: active) {
            if active && local.takeStartDirectoryNotice() {
                ToastManager.shared.show(.warn, L10n.t("sftp.startDirectoryMissing"))
            }
        }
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
            if active, let conflict = store.batchConflict {
                ConflictDialog(request: conflict) { store.answer(conflict, $0, $1) }
                    .id(conflict.id)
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
    let dragSide: SftpPanelView.PaneSide
    let panel: UUID
    @Binding var selection: SftpSelection
    @Binding var decoding: Bool
    let enabled: Bool
    let active: Bool
    let onTransfer: ([DragPayload]) -> Void
    let onDropEntries: ([DragPayload], String) -> Void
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

    @FocusState private var focused: Bool
    /// 窄栏「更多」菜单展开态
    @State private var showMore = false
    @State private var targeted = false
    private var incomingType: UTType { dragSide == .local ? DragPayload.remoteType : DragPayload.localType }
    private var dropTypes: [UTType] { dragSide == .local ? [incomingType] : [incomingType, .fileURL] }

    private var visible: [FileEntry] {
        showHidden ? entries : entries.filter { !$0.isHidden }
    }

    private func key(_ entry: FileEntry) -> Data { Data(entry.fullPath(under: path).utf8) }
    private var order: [Data] { visible.map(key) }
    private var selected: [FileEntry] { visible.filter { selection.paths.contains(key($0)) } }
    private var actionTitle: String { L10n.t(dragSide == .local ? "sftp.upload" : "sftp.download") }
    private func payloads(_ files: [FileEntry]) -> [DragPayload] {
        files.map { DragPayload(side: dragSide, name: $0.name, isDir: $0.isDir, panePath: path,
                                panel: panel, size: $0.size, link: $0.isSymlink) }
    }
    private func select(_ entry: FileEntry, modifiers: NSEvent.ModifierFlags = []) {
        focused = true
        selection.select(key(entry), in: order, toggle: modifiers.contains(.command), range: modifiers.contains(.shift))
    }
    private func multiBar(_ files: [FileEntry]) -> some View {
        let dirs = files.filter(\.isDir).count
        let size = files.reduce(UInt64(0)) { $0 &+ $1.size }
        let summary: String
        if dirs == 0 {
            summary = L10n.t("sftp.batch.files", String(files.count), size == 0 ? "0 B" : FileFormat.size(size))
        } else if dirs == files.count {
            summary = L10n.t("sftp.batch.folders", dirs)
        } else {
            summary = String(format: L10n.t("sftp.batch.mixed"), files.count, files.count - dirs, dirs)
        }
        let actions = HStack {
            PaneIconButton(title: L10n.t("sftp.batch.clear"), disabled: false) { selection = SftpSelection() }
            PaneIconButton(title: actionTitle, disabled: !enabled) { if enabled { onTransfer(payloads(files)) } }
        }
        return ViewThatFits(in: .horizontal) {
            HStack { Text(summary).fixedSize(); Spacer(); actions }
            VStack(alignment: .leading) { Text(summary); actions }
        }.font(.system(size: 11)).foregroundStyle(p.fog).padding(8).background(p.ink1)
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
                                    ForEach(visible, id: \.byteID) { entry in
                                        let fullPath = entry.fullPath(under: path)
                                        FileRow(entry: entry,
                                                selected: selection.paths.contains(Data(fullPath.utf8)),
                                                layout: layout,
                                                edited: editedPaths.contains(fullPath))
                                            .contentShape(Rectangle())
                                            .onDrag {
                                                let group = selection.paths.contains(key(entry)) ? selected : [entry]
                                                if group.count == 1 { select(entry) }
                                                let provider = NSItemProvider()
                                                let data = try? JSONEncoder().encode(payloads(group))
                                                let type = dragSide == .local ? DragPayload.localType : DragPayload.remoteType
                                                provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { load in
                                                    load(data, nil)
                                                    return nil
                                                }
                                                return provider
                                            } preview: {
                                                Text(L10n.t("sftp.batch.drag", selection.paths.contains(key(entry)) ? selection.paths.count : 1)).padding(8)
                                            }
                                            .onTapGesture { select(entry, modifiers: NSEvent.modifierFlags) }
                                            .simultaneousGesture(
                                                // 双击：开目录/传输文件（对齐 TreeRowView 已验收模式，
                                                // onTapGesture(count:2) 挂外层会被单击手势吞掉）
                                                TapGesture(count: 2).onEnded {
                                                    guard NSEvent.modifierFlags.intersection([.command, .shift, .control]).isEmpty else { return }
                                                    if entry.isDir {
                                                        onOpen(entry.fullPath(under: path))
                                                    } else {
                                                        if SettingsStore.shared.dblClickTransfer {
                                                            if enabled { onTransfer(payloads([entry])) }
                                                        }
                                                    }
                                                }
                                            )
                                            .contextMenu {
                                                if selection.paths.contains(key(entry)), selected.count > 1 {
                                                    let group = payloads(selected)
                                                    Button(L10n.t(dragSide == .local ? "sftp.batch.upload" : "sftp.batch.download", group.count)) {
                                                        onTransfer(group)
                                                    }.disabled(!enabled)
                                                    Divider()
                                                    Button(L10n.t("sftp.batch.all")) { selection.all(order) }
                                                    Button(L10n.t("sftp.batch.clear")) { selection = SftpSelection() }
                                                } else {
                                                    contextItems(entry)
                                                        .onAppear { select(entry) }
                                                }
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
                        .contentShape(Rectangle())
                        .onTapGesture { focused = true; selection = SftpSelection() }
                        .focusable()
                        .focused($focused)
                        .onCommand(#selector(NSResponder.selectAll(_:))) {
                            if active && focused && !showMore { selection.all(order) }
                        }
                        .onExitCommand {
                            if showMore { showMore = false }
                            else if active && focused { selection = SftpSelection() }
                        }
                    }
                    if !loading && selected.count > 1 { multiBar(selected) }
                    else if !loading, let file = selected.first {
                        detailBar(file)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .onDrop(of: dropTypes, isTargeted: $targeted, perform: handleDrop)
                .overlay {
                    if targeted && active && enabled {
                        Rectangle().strokeBorder(p.amber, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .padding(3).allowsHitTesting(false)
                    }
                }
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
        .onChange(of: Data(path.utf8)) { _ in
            selection = SftpSelection()
            showMore = false
        }
        .onChange(of: order) { selection.retain($0) }
        .onChange(of: active) { value in
            if !value { focused = false; showMore = false }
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
        guard active, !providers.isEmpty, !decoding else { return false }
        guard enabled else {
            ToastManager.shared.show(.error, L10n.t("sftp.batch.invalid"))
            return false
        }
        let destination = path
        decoding = true
        Task { @MainActor in
            var result: [DragPayload] = []
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(incomingType.identifier) {
                    let data: Data? = await withCheckedContinuation { cont in
                        provider.loadDataRepresentation(forTypeIdentifier: incomingType.identifier) { data, _ in cont.resume(returning: data) }
                    }
                    guard providers.count == 1, let data, let group = try? JSONDecoder().decode([DragPayload].self, from: data),
                          !group.isEmpty, group.allSatisfy({ $0.panel == panel && $0.side != dragSide }) else { result = []; break }
                    result = group
                } else if dragSide == .remote && provider.canLoadObject(ofClass: NSURL.self) {
                    let url: URL? = await withCheckedContinuation { cont in
                        provider.loadObject(ofClass: NSURL.self) { object, _ in cont.resume(returning: object as? URL) }
                    }
                    guard let url, url.isFileURL else { result = []; break }
                    result.append(DragPayload(side: .local, name: url.lastPathComponent, isDir: url.hasDirectoryPath,
                                              panePath: url.deletingLastPathComponent().path))
                } else { result = []; break }
            }
            decoding = false
            if result.isEmpty { ToastManager.shared.show(.error, L10n.t("sftp.batch.invalid")) }
            else { onDropEntries(result, destination) }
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
            Button(actionTitle) { onTransfer(payloads([entry])) }.disabled(!enabled)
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
    @Published var path: String
    @Published var entries: [FileEntry] = []
    @Published var errorText: String?
    @Published private(set) var readyPath: String?
    @Published var showHidden: Bool
    private(set) var backStack: [String] = []
    private let homeDirectory: String
    private var startDirectoryNotice = false

    init(defaults: UserDefaults = .standard, homeDirectory: String = LocalFileStore.homeDirectory) {
        self.homeDirectory = homeDirectory
        let custom = defaults.string(forKey: "startDirectoryLocal") ?? ""
        path = custom.isEmpty ? homeDirectory : custom
        showHidden = defaults.object(forKey: "sftpShowHidden") as? Bool ?? true
        // 仅首次读取自定义目录时允许回退，保留偏好以便磁盘重新挂载后使用。
        let failure = loadDirectory()
        guard path != homeDirectory, let reason = failure as? CocoaError,
              reason.code == .fileReadNoSuchFile || reason.code == .fileNoSuchFile else { return }
        path = homeDirectory
        startDirectoryNotice = loadDirectory() == nil
    }

    func takeStartDirectoryNotice() -> Bool {
        defer { startDirectoryNotice = false }
        return startDirectoryNotice && path == homeDirectory && readyPath == path
    }

    func reload() {
        _ = loadDirectory()
    }

    private func loadDirectory() -> Error? {
        readyPath = nil
        do {
            entries = try LocalFileStore.list(path: path)
            readyPath = path
            errorText = nil
            return nil
        } catch {
            errorText = "\(error)"
            entries = []
            return error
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
        open(homeDirectory)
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

struct DragPayload: Codable {
    static let localType = UTType(exportedAs: "com.squall.sftpentry.local")
    static let remoteType = UTType(exportedAs: "com.squall.sftpentry.remote")

    let side: SftpPanelView.PaneSide
    let name: String
    let isDir: Bool
    /// 来源面板当前路径（本地面板为绝对路径前缀；远程面板为远端目录）
    let panePath: String

    var panel: UUID?
    var size: UInt64 = 0
    var link = false

    var encoded: String { (try? JSONEncoder().encode(self).base64EncodedString()) ?? "" }
    static func decode(_ text: String) -> DragPayload? {
        guard let data = Data(base64Encoded: text) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

// MARK: - SftpStore 辅助（面板进入时懒加载 home + 拖拽路径版传输）

extension SftpStore {
    func loadHomeIfNeeded() async {
        if !sessionEnded && !loading && readyPath == nil && backStack.isEmpty && path == "/" {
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
