import SwiftUI

// MARK: - ANCHOR 图标库（path 数据提取自 ANCHOR 5.3.14 内嵌 antd 图标，MIT 许可）
// 本文件由 agent_scripts/gen_anchor_icons.js 生成，勿手改

/// 图标种类（设计方案 5.2/5.3/5.5 章引用）
enum AnchorIconKind: String, CaseIterable {
    /// 管理器树-展开箭头（viewBox 0 0 1024 1024）
    case caretRight
    /// 管理器树-主机（viewBox 64 64 896 896）
    case desktop
    /// 管理器树-文件夹（viewBox 64 64 896 896）
    case folder
    /// 昼夜切换-黑夜（viewBox 64 64 896 896）
    case moon
    /// 侧栏设置按钮（viewBox 64 64 896 896）
    case setting
    /// 昼夜切换-白天（viewBox 64 64 896 896）
    case sun
    /// 命令面板（备用）（viewBox 64 64 896 896）
    case thunderbolt
    /// 连接管理器按钮（viewBox 64 64 896 896）
    case folderOpen
    /// 管理器-新建主机/文件夹（viewBox 64 64 896 896）
    case plus
}

/// 图标原始数据（viewBox + path 组）
struct AnchorIconData {
    let viewBox: CGRect
    let paths: [String]

    /// 解析并缩放到给定边长的方形内
    func path(in side: CGFloat) -> Path {
        var combined = Path()
        for d in paths {
            let raw = SVGPath.parse(d)
            let sx = side / viewBox.width
            let sy = side / viewBox.height
            let transformed = raw.applying(CGAffineTransform(scaleX: sx, y: sy))
                .applying(CGAffineTransform(translationX: -viewBox.minX * sx, y: -viewBox.minY * sy))
            combined.addPath(transformed)
        }
        return combined
    }
}

/// antd 风格图标视图（填充形，fill 随 foregroundStyle 语义色）
struct AnchorIcon: View {
    let kind: AnchorIconKind
    var side: CGFloat = 12

    var body: some View {
        AnchorIconProvider.shared.view(kind: kind, side: side)
    }
}

/// 图标数据缓存（解析一次全局复用）
final class AnchorIconProvider {
    static let shared = AnchorIconProvider()

    private let data: [AnchorIconKind: AnchorIconData]
    private var cache: [String: Path] = [:]
    private let lock = NSLock()

    init() {
        data = [
        .caretRight: AnchorIconData(viewBox: CGRect(x: 0, y: 0, width: 1024, height: 1024), paths: ["M715.8 493.5L335 165.1c-14.2-12.2-35-1.2-35 18.5v656.8c0 19.7 20.8 30.7 35 18.5l380.8-328.4c10.9-9.4 10.9-27.6 0-37z"]),
        .desktop: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M928 140H96c-17.7 0-32 14.3-32 32v496c0 17.7 14.3 32 32 32h380v112H304c-8.8 0-16 7.2-16 16v48c0 4.4 3.6 8 8 8h432c4.4 0 8-3.6 8-8v-48c0-8.8-7.2-16-16-16H548V700h380c17.7 0 32-14.3 32-32V172c0-17.7-14.3-32-32-32zm-40 488H136V212h752v416z"]),
        .folder: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M880 298.4H521L403.7 186.2a8.15 8.15 0 00-5.5-2.2H144c-17.7 0-32 14.3-32 32v592c0 17.7 14.3 32 32 32h736c17.7 0 32-14.3 32-32V330.4c0-17.7-14.3-32-32-32zM840 768H184V256h188.5l119.6 114.4H840V768z"]),
        .moon: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M489.5 111.66c30.65-1.8 45.98 36.44 22.58 56.33A243.35 243.35 0 00426 354c0 134.76 109.24 244 244 244 72.58 0 139.9-31.83 186.01-86.08 19.87-23.38 58.07-8.1 56.34 22.53C900.4 745.82 725.15 912 512.5 912 291.31 912 112 732.69 112 511.5c0-211.39 164.29-386.02 374.2-399.65l.2-.01zm-81.15 79.75l-4.11 1.36C271.1 237.94 176 364.09 176 511.5 176 697.34 326.66 848 512.5 848c148.28 0 274.94-96.2 319.45-230.41l.63-1.93-.11.07a307.06 307.06 0 01-159.73 46.26L670 662c-170.1 0-308-137.9-308-308 0-58.6 16.48-114.54 46.27-162.47z"]),
        .setting: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M924.8 625.7l-65.5-56c3.1-19 4.7-38.4 4.7-57.8s-1.6-38.8-4.7-57.8l65.5-56a32.03 32.03 0 009.3-35.2l-.9-2.6a443.74 443.74 0 00-79.7-137.9l-1.8-2.1a32.12 32.12 0 00-35.1-9.5l-81.3 28.9c-30-24.6-63.5-44-99.7-57.6l-15.7-85a32.05 32.05 0 00-25.8-25.7l-2.7-.5c-52.1-9.4-106.9-9.4-159 0l-2.7.5a32.05 32.05 0 00-25.8 25.7l-15.8 85.4a351.86 351.86 0 00-99 57.4l-81.9-29.1a32 32 0 00-35.1 9.5l-1.8 2.1a446.02 446.02 0 00-79.7 137.9l-.9 2.6c-4.5 12.5-.8 26.5 9.3 35.2l66.3 56.6c-3.1 18.8-4.6 38-4.6 57.1 0 19.2 1.5 38.4 4.6 57.1L99 625.5a32.03 32.03 0 00-9.3 35.2l.9 2.6c18.1 50.4 44.9 96.9 79.7 137.9l1.8 2.1a32.12 32.12 0 0035.1 9.5l81.9-29.1c29.8 24.5 63.1 43.9 99 57.4l15.8 85.4a32.05 32.05 0 0025.8 25.7l2.7.5a449.4 449.4 0 00159 0l2.7-.5a32.05 32.05 0 0025.8-25.7l15.7-85a350 350 0 0099.7-57.6l81.3 28.9a32 32 0 0035.1-9.5l1.8-2.1c34.8-41.1 61.6-87.5 79.7-137.9l.9-2.6c4.5-12.3.8-26.3-9.3-35zM788.3 465.9c2.5 15.1 3.8 30.6 3.8 46.1s-1.3 31-3.8 46.1l-6.6 40.1 74.7 63.9a370.03 370.03 0 01-42.6 73.6L721 702.8l-31.4 25.8c-23.9 19.6-50.5 35-79.3 45.8l-38.1 14.3-17.9 97a377.5 377.5 0 01-85 0l-17.9-97.2-37.8-14.5c-28.5-10.8-55-26.2-78.7-45.7l-31.4-25.9-93.4 33.2c-17-22.9-31.2-47.6-42.6-73.6l75.5-64.5-6.5-40c-2.4-14.9-3.7-30.3-3.7-45.5 0-15.3 1.2-30.6 3.7-45.5l6.5-40-75.5-64.5c11.3-26.1 25.6-50.7 42.6-73.6l93.4 33.2 31.4-25.9c23.7-19.5 50.2-34.9 78.7-45.7l37.9-14.3 17.9-97.2c28.1-3.2 56.8-3.2 85 0l17.9 97 38.1 14.3c28.7 10.8 55.4 26.2 79.3 45.8l31.4 25.8 92.8-32.9c17 22.9 31.2 47.6 42.6 73.6L781.8 426l6.5 39.9zM512 326c-97.2 0-176 78.8-176 176s78.8 176 176 176 176-78.8 176-176-78.8-176-176-176zm79.2 255.2A111.6 111.6 0 01512 614c-29.9 0-58-11.7-79.2-32.8A111.6 111.6 0 01400 502c0-29.9 11.7-58 32.8-79.2C454 401.6 482.1 390 512 390c29.9 0 58 11.6 79.2 32.8A111.6 111.6 0 01624 502c0 29.9-11.7 58-32.8 79.2z"]),
        .sun: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M548 818v126a16 16 0 01-16 16h-40a16 16 0 01-16-16V818c15.85 1.64 27.84 2.46 36 2.46 8.15 0 20.16-.82 36-2.46m205.25-115.66l89.1 89.1a16 16 0 010 22.62l-28.29 28.29a16 16 0 01-22.62 0l-89.1-89.1c12.37-10.04 21.43-17.95 27.2-23.71 5.76-5.77 13.67-14.84 23.71-27.2m-482.5 0c10.04 12.36 17.95 21.43 23.71 27.2 5.77 5.76 14.84 13.67 27.2 23.71l-89.1 89.1a16 16 0 01-22.62 0l-28.29-28.29a16 16 0 010-22.63zM512 278c129.24 0 234 104.77 234 234S641.24 746 512 746 278 641.24 278 512s104.77-234 234-234m0 72c-89.47 0-162 72.53-162 162s72.53 162 162 162 162-72.53 162-162-72.53-162-162-162M206 476c-1.64 15.85-2.46 27.84-2.46 36 0 8.15.82 20.16 2.46 36H80a16 16 0 01-16-16v-40a16 16 0 0116-16zm738 0a16 16 0 0116 16v40a16 16 0 01-16 16H818c1.64-15.85 2.46-27.84 2.46-36 0-8.15-.82-20.16-2.46-36zM814.06 180.65l28.29 28.29a16 16 0 010 22.63l-89.1 89.09c-10.04-12.37-17.95-21.43-23.71-27.2-5.77-5.76-14.84-13.67-27.2-23.71l89.1-89.1a16 16 0 0122.62 0m-581.5 0l89.1 89.1c-12.37 10.04-21.43 17.95-27.2 23.71-5.76 5.77-13.67 14.84-23.71 27.2l-89.1-89.1a16 16 0 010-22.62l28.29-28.29a16 16 0 0122.62 0M532 64a16 16 0 0116 16v126c-15.85-1.64-27.84-2.46-36-2.46-8.15 0-20.16.82-36 2.46V80a16 16 0 0116-16z"]),
        .thunderbolt: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M848 359.3H627.7L825.8 109c4.1-5.3.4-13-6.3-13H436c-2.8 0-5.5 1.5-6.9 4L170 547.5c-3.1 5.3.7 12 6.9 12h174.4l-89.4 357.6c-1.9 7.8 7.5 13.3 13.3 7.7L853.5 373c5.2-4.9 1.7-13.7-5.5-13.7zM378.2 732.5l60.3-241H281.1l189.6-327.4h224.6L487 427.4h211L378.2 732.5z"]),
        .folderOpen: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M928 444H820V330.4c0-17.7-14.3-32-32-32H473L355.7 186.2a8.15 8.15 0 00-5.5-2.2H96c-17.7 0-32 14.3-32 32v592c0 17.7 14.3 32 32 32h698c13 0 24.8-7.9 29.7-20l134-332c1.5-3.8 2.3-7.9 2.3-12 0-17.7-14.3-32-32-32zM136 256h188.5l119.6 114.4H748V444H238c-13 0-24.8 7.9-29.7 20L136 643.2V256zm635.3 512H159l103.3-256h612.4L771.3 768z"]),
        .plus: AnchorIconData(viewBox: CGRect(x: 64, y: 64, width: 896, height: 896), paths: ["M482 152h60q8 0 8 8v704q0 8-8 8h-60q-8 0-8-8V160q0-8 8-8z", "M192 474h672q8 0 8 8v60q0 8-8 8H160q-8 0-8-8v-60q0-8 8-8z"]),
        ]
    }

    /// 取图标原始数据（测试与自定义渲染用）
    func data(for kind: AnchorIconKind) -> AnchorIconData? {
        data[kind]
    }

    func view(kind: AnchorIconKind, side: CGFloat) -> some View {
        let key = "\(kind.rawValue)-\(side)"
        lock.lock()
        let cached = cache[key]
        lock.unlock()
        let path: Path
        if let cached {
            path = cached
        } else if let d = data[kind] {
            path = d.path(in: side)
            lock.lock()
            cache[key] = path
            lock.unlock()
        } else {
            path = Path()
        }
        return ShapeView(path: path, side: side)
    }

    /// 透明形状载体：fill 跟随前景语义色
    /// 透明形状载体：fill 跟随前景语义色
    /// （2026-10-29 补 frame：Path 为贪婪视图，不加 frame 会撑满父容器剩余空间）
    private struct ShapeView: View {
        let path: Path
        let side: CGFloat
        var body: some View {
            path.fill(style: FillStyle(eoFill: true))
                .frame(width: side, height: side)
        }
    }
}
