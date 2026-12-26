import Foundation

// MARK: - 文件条目模型（本地/远程统一形态，字段对齐契约 sftp_task_done.data.entries）

struct FileEntry: Identifiable, Hashable {
    let name: String
    let isDir: Bool
    let isSymlink: Bool
    let size: UInt64
    let permissions: UInt32
    /// Unix 秒
    let mtime: Int64

    var id: String { name }
    var byteID: Data { Data(name.utf8) }

    var isHidden: Bool { name.hasPrefix(".") }

    /// 完整路径拼接（远端用 / 连接）
    func fullPath(under dir: String) -> String {
        if dir.hasSuffix("/") { return dir + name }
        return dir + "/" + name
    }
}

enum FileEntrySort {
    /// 目录优先、名称不区分大小写排序（对齐参考实现 双栏默认排序）
    static func sort(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}

enum FileFormat {
    /// 字节数人性化（KB/MB/GB，1 位小数）
    static func size(_ bytes: UInt64) -> String {
        guard bytes > 0 else { return "-" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024 && idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 { return "\(Int(value)) B" }
        return String(format: "%.1f %@", value, units[idx])
    }

    /// 速度（进度事件 speed_bps）
    static func speed(_ bps: UInt64) -> String {
        bps == 0 ? "-" : size(bps) + "/s"
    }

    /// Unix 秒 -> 本地日期字符串
    static func date(_ seconds: Int64) -> String {
        guard seconds > 0 else { return "-" }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 列宽受限时的缩短日期（省去年份，完整时间在选中详情查看）
    static func shortDate(_ seconds: Int64) -> String {
        guard seconds > 0 else { return "-" }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 权限八进制（如 644）
    static func permission(_ perm: UInt32) -> String {
        String(format: "%o", perm & 0o7777)
    }

    /// rwx 九位串（如 rwxr-xr-x）
    static func permissionString(_ perm: UInt32) -> String {
        let bits = "rwxrwxrwx"
        var out = ""
        for (idx, ch) in bits.enumerated() {
            let mask: UInt32 = 1 << (8 - UInt32(idx))
            out += (perm & mask) != 0 ? String(ch) : "-"
        }
        return out
    }
}
