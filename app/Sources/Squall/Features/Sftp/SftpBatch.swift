import Foundation

struct SftpSelection {
    private(set) var paths = Set<Data>()
    private(set) var start: Data?

    mutating func select(_ key: Data, in order: [Data], toggle: Bool = false, range: Bool = false) {
        if range, let start, let a = order.firstIndex(of: start), let b = order.firstIndex(of: key) {
            if !toggle { paths.removeAll() }
            paths.formUnion(order[min(a, b)...max(a, b)])
        } else if toggle && !range {
            if paths.remove(key) != nil {
                if start == key { start = order.first(where: paths.contains) }
            } else {
                paths.insert(key)
                start = key
            }
        } else {
            paths = [key]
            start = key
        }
    }

    mutating func all(_ order: [Data]) {
        paths = Set(order)
        start = order.first
    }

    mutating func retain(_ order: [Data]) {
        paths.formIntersection(order)
        if let start, !paths.contains(start) { self.start = nil }
    }
}

struct SftpReport {
    var success = 0
    var skipped = 0
    var failures = 0
    var cancelled = 0
    var details: [String] = []

    var summary: String {
        String(format: L10n.t("sftp.batch.result"), success, skipped, failures, cancelled)
    }
}

@MainActor
final class SftpBatch {
    private let store: SftpStore
    private let queue: TransferQueue
    private let kind: TransferItem.Kind
    private let target: String
    private let refresh: () -> Void
    private var decision: ConflictDecision?
    private var keys = Set<Data>()
    private var pending = 0
    private var stopped = false
    private var finished = false
    private var enumerated = false
    private var changed = false
    private var multiple = false
    private var report = SftpReport()

    init(store: SftpStore, kind: TransferItem.Kind, target: String, refresh: @escaping () -> Void) {
        self.store = store
        self.queue = store.transfers
        self.kind = kind
        self.target = target
        self.refresh = refresh
    }

    nonisolated static func key(_ kind: TransferItem.Kind, _ session: UUID, _ path: String) -> Data {
        if kind == .upload { return Data((session.uuidString + path).utf8) }
        let local = (path as NSString).standardizingPath.precomposedStringWithCanonicalMapping
        return Data(local.folding(options: .caseInsensitive, locale: nil).utf8)
    }

    func start(_ sources: [(FileEntry, String)]) {
        let id = store.session.id
        guard !sources.isEmpty, store.ready, queue.preparing[id] == nil else { return }
        multiple = sources.count > 1 || sources[0].0.isDir
        queue.preparing[id] = { [weak self] in self?.stop() }
        store.applyBatchDecision = false
        store.preparingCount = 0
        Task {
            for (entry, source) in sources where !stopped {
                await visit(entry, source: source, parent: target, relative: entry.name)
            }
            queue.preparing[id] = nil
            store.preparingCount = nil
            enumerated = true
            finishIfReady()
        }
    }

    private func stop() {
        guard !stopped else { return }
        stopped = true
        report.details.append(L10n.t("sftp.batch.stopped"))
        if let request = store.batchConflict { store.answer(request, .skip, false) }
    }

    private func finishIfReady() {
        guard enumerated, pending == 0, !finished else { return }
        finished = true
        queue.reserved.subtract(keys)
        guard !store.sessionEnded else { return }
        if multiple || !report.details.isEmpty { store.batchReport = report }
        if changed { refresh() }
    }

    private func failure(_ path: String, _ reason: String) {
        report.failures += 1
        report.details.append(path + "  " + reason)
    }

    private func check() throws {
        if stopped || store.sessionEnded { throw CancellationError() }
    }

    nonisolated static func localInfo(_ path: String) throws -> FileEntry? {
        let attrs: [FileAttributeKey: Any]
        do { attrs = try FileManager.default.attributesOfItem(atPath: path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        let type = attrs[.type] as? FileAttributeType
        guard type == .typeRegular || type == .typeDirectory || type == .typeSymbolicLink else { throw CocoaError(.fileReadUnsupportedScheme) }
        return FileEntry(name: (path as NSString).lastPathComponent, isDir: type == .typeDirectory,
                         isSymlink: type == .typeSymbolicLink, size: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
                         permissions: 0, mtime: 0)
    }

    // SFTP 的权限高位携带类型。缺失时不能把特殊文件或未知类型当成普通文件。
    nonisolated static func knownRemoteType(_ entry: FileEntry) -> Bool {
        entry.isDir || entry.isSymlink || (entry.permissions & 0o170000) == 0o100000
    }

    private func probe(_ path: String) async throws -> FileEntry? {
        try check()
        if kind == .download { return try await Task.detached { try Self.localInfo(path) }.value }
        let out = try await store.call(["op": "probe", "path": path])
        if out["entry"] is NSNull { return nil }
        guard let fields = out["entry"] as? [String: Any], let dir = fields["is_dir"] as? Bool,
              let link = fields["is_symlink"] as? Bool, let size = fields["size"] as? NSNumber else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let item = FileEntry(name: (path as NSString).lastPathComponent, isDir: dir, isSymlink: link,
                             size: size.uint64Value, permissions: (fields["permissions"] as? NSNumber)?.uint32Value ?? 0, mtime: 0)
        guard Self.knownRemoteType(item) else {
            throw ScErrorFfi(code: 4003, message: L10n.t("sftp.batch.unknownType"))
        }
        return item
    }

    private func ask(_ entry: FileEntry, existing: FileEntry?, protected: Bool) async -> ConflictDecision {
        if !protected {
            if let decision { return decision }
            if queue.dragDropBehavior == "skip" { return .skip }
            if queue.dragDropBehavior == "overwrite" { return .overwrite }
        }
        return await withCheckedContinuation { continuation in
            store.batchConflict = ConflictRequest(name: entry.name, isUpload: kind == .upload, sourceSize: entry.size,
                destSize: existing?.size ?? 0, continuation: continuation, batch: multiple, protectedTarget: protected)
        }
    }

    private func visit(_ entry: FileEntry, source: String, parent: String, relative: String) async {
        guard !stopped else { return }
        store.preparingCount = (store.preparingCount ?? 0) + 1
        do {
            guard !["", ".", ".."].contains(entry.name), !entry.name.contains("/"), !entry.name.contains("\0") else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            if kind == .download && !Self.knownRemoteType(entry) {
                failure(relative, L10n.t("sftp.batch.unknownType")); return
            }
            var item = entry
            if kind == .upload {
                guard let actual = try await Task.detached(operation: { try Self.localInfo(source) }).value else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                item = actual
                if actual.isDir { multiple = true }
            }
            try check()
            if item.isSymlink {
                report.skipped += 1
                report.details.append(relative + "  " + L10n.t("sftp.batch.link"))
                return
            }
            var suffix = 0
            var offset: UInt64 = 0
            while true {
                let ext = (entry.name as NSString).pathExtension
                let base = (entry.name as NSString).deletingPathExtension
                let name = suffix == 0 ? entry.name : base + "-\(suffix)" + (ext.isEmpty ? "" : "." + ext)
                let dest = SftpPath.join(parent, name)
                let key = Self.key(kind, store.session.id, dest)
                let existing = try await probe(dest)
                try check()
                let protected = queue.occupied(key) || existing?.isSymlink == true
                if suffix > 0 && (protected || existing != nil) { suffix += 1; continue }
                if let existing, !protected, existing.isDir != item.isDir {
                    failure(relative, L10n.t("sftp.batch.type")); return
                }
                if protected || (existing != nil && !item.isDir) {
                    let choice = await ask(item, existing: existing, protected: protected)
                    try check()
                    if store.applyBatchDecision && !protected {
                        if choice == .overwrite || choice == .skip { decision = choice }
                    }
                    switch choice {
                    case .skip:
                        report.skipped += 1
                        if protected { report.details.append(relative + "  " + L10n.t("sftp.batch.busy")) }
                        return
                    case .renameTo: suffix = 1; continue
                    case .merge:
                        guard !multiple, !protected, let existing else { return }
                        if existing.size >= item.size && (item.size > 0 || kind == .upload) {
                            queue.recordSkipped(kind: kind, localPath: kind == .upload ? source : dest,
                                                remotePath: kind == .upload ? dest : source)
                            return
                        }
                        if kind == .upload { offset = existing.size }
                    case .overwrite: break
                    }
                    if protected { throw CocoaError(.fileWriteFileExists) }
                    let latest = try await probe(dest)
                    try check()
                    if latest?.isSymlink == true || latest?.isDir == true { throw CocoaError(.fileWriteFileExists) }
                }
                if queue.occupied(key) { continue }
                keys.insert(key)
                queue.reserved.insert(key)
                if item.isDir {
                    if existing == nil {
                        if kind == .upload { _ = try await store.call(["op": "mkdir", "path": dest]) }
                        else { try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: false) }
                        changed = true
                    }
                    try check()
                    let children: [FileEntry]
                    if kind == .upload {
                        let names = try await Task.detached { try FileManager.default.contentsOfDirectory(atPath: source).sorted() }.value
                        children = names.map { FileEntry(name: $0, isDir: false, isSymlink: false, size: 0, permissions: 0, mtime: 0) }
                    } else { children = try await store.list(path: source, showLoading: false) }
                    try check()
                    if children.isEmpty { report.success += 1 }
                    for child in children where !stopped {
                        await visit(child, source: child.fullPath(under: source), parent: dest, relative: relative + "/" + child.name)
                    }
                } else {
                    pending += 1
                    changed = true
                    await queue.enqueue(kind, localPath: kind == .upload ? source : dest,
                        remotePath: kind == .upload ? dest : source, total: item.size, offset: offset,
                        session: store.session, batchResult: { [self] state, message in
                            pending -= 1
                            if state == .done { report.success += 1 }
                            else if state == .cancelled { report.cancelled += 1 }
                            else { failure(relative, message.isEmpty ? L10n.t("sftp.state.failed") : message) }
                            finishIfReady()
                        })
                }
                return
            }
        } catch {
            if !stopped { failure(relative, (error as? ScErrorFfi)?.message ?? error.localizedDescription) }
        }
    }
}
