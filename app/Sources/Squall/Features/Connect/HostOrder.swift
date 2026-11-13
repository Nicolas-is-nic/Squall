import Foundation

// MARK: - 连接管理器主机排序

/// 同一层级内的书签排序（2026-11-13 定案）。
/// 主键用 Finder 风格自然序（`localizedStandardCompare`），使列表整体单调递增：
/// 10.0.0.2 在 10.0.0.10 前、9.8.7.6 在 192.168.1.5 前、db-2 在 db-10 前。
/// 后续键只为止「同主机多端口/同名条目」时顺序稳定，不承担产品语义。
enum HostOrder {
    static func less(_ a: Bookmark, _ b: Bookmark) -> Bool {
        let hostA = a.host.lowercased()
        let hostB = b.host.lowercased()
        if hostA != hostB {
            return hostA.localizedStandardCompare(hostB) == .orderedAscending
        }
        let portA = a.port ?? 22
        let portB = b.port ?? 22
        if portA != portB { return portA < portB }
        let titleA = a.title.lowercased()
        let titleB = b.title.lowercased()
        if titleA != titleB {
            return titleA.localizedStandardCompare(titleB) == .orderedAscending
        }
        // 兜底：保证全序，任何刷新都不会因排序不稳定而换位
        return a.id.uuidString < b.id.uuidString
    }
}
