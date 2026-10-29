import Foundation

// MARK: - 本地文件系统操作（双栏本地侧；FileManager 封装）

/// 本地面板文件操作（M2 实施计划第 2 条）
enum LocalFileStore {
    static var homeDirectory: String {
        NSHomeDirectory()
    }

    /// 列目录（抛错给上层展示）
    static func list(path: String) throws -> [FileEntry] {
        let items = try FileManager.default.contentsOfDirectory(atPath: path)
        var entries: [FileEntry] = []
        for name in items {
            let full = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            var symlink = false
            if let attrs = try? FileManager.default.attributesOfItem(atPath: full),
               let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink {
                symlink = true
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: full)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            let perm = ((attrs?[.posixPermissions] as? NSNumber)?.uint32Value ?? 0) & 0o7777
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            entries.append(FileEntry(
                name: name,
                isDir: isDir.boolValue,
                isSymlink: symlink,
                size: size,
                permissions: perm,
                mtime: Int64(mtime)
            ))
        }
        return FileEntrySort.sort(entries)
    }

    static func mkdir(at dir: String, name: String) throws {
        let full = (dir as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: false)
    }

    static func remove(path: String, isDir: Bool) throws {
        if isDir {
            try FileManager.default.removeItem(atPath: path)
        } else {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    static func rename(old: String, new: String) throws {
        try FileManager.default.moveItem(atPath: old, toPath: new)
    }

    static func setPermissions(_ perm: UInt32, path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: perm], ofItemAtPath: path)
    }

    static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    static func isDir(_ path: String) -> Bool {
        var flag: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &flag)
        return flag.boolValue
    }

    static func size(_ path: String) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64 ?? 0
    }

    /// 父目录（根返回自身）
    static func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// 枚举本地目录树（递归上传用）：返回 (相对远端路径, 本地绝对路径) 文件对与需建目录
    static func walkTree(root: String) throws -> (dirs: [String], files: [(relPath: String, localPath: String)]) {
        var dirs: [String] = []
        var files: [(String, String)] = []
        let fm = FileManager.default
        if let enumerator = fm.enumerator(atPath: root) {
            while let sub = enumerator.nextObject() as? String {
                let full = (root as NSString).appendingPathComponent(sub)
                var isDir: ObjCBool = false
                fm.fileExists(atPath: full, isDirectory: &isDir)
                if isDir.boolValue {
                    dirs.append(sub)
                } else {
                    files.append((sub, full))
                }
            }
        }
        return (dirs, files)
    }
}
