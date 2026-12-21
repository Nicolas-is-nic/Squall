import SwiftUI

// MARK: - ThemePalette（设计方案 3.1 主题变量全表，取色唯一入口）
//
// 视图统一 @Environment(\.palette) 取本对象；13 语义色 + 亮暗差异静态色 + 阴影规格。
// 数值来源：electerm-main.js ZN 运行时常量（已验证），禁止视图内散落硬编码色。

/// UI 调色板种类（与 ThemeKind 一一对应；视图取色经 \.palette 注入）
enum ThemePalette {
    case dark
    case light
}

/// 每主题取色表（enum 形态，与 ThemeManager.palette 对接）
extension ThemePalette {
    // ---- 13 语义色 ----
    var ink0: Color { color(0x0f141d, 0xeef1f5) }   // 最深层背景（内容区、输入框底）
    var ink1: Color { color(0x151c28, 0xf7f9fb) }   // 次层背景（标题栏、侧栏、tab 条、面板底）
    var ink2: Color { color(0x1c2534, 0xffffff) }   // 浮层背景（选中 tab、菜单、弹窗、toast）
    var line: Color { color(0x2a3547, 0xd4dbe4) }   // 全部边框与分隔线
    var fog: Color { color(0x8b98ab, 0x5d6b7e) }    // 次要文字、未选中 tab、图标默认色
    var snow: Color { color(0xe6edf5, 0x1c2634) }   // 主文字
    var amber: Color { color(0xffb454, 0xb26a00) }  // 主强调色（品牌字/hover/pri 底/树文件夹名）
    var signal: Color { color(0x3fd68f, 0x1e9e63) } // 成功/在线状态点
    var alert: Color { color(0xf2555a, 0xd43741) }  // 危险/删除/上行流量
    var wave: Color { color(0x5aa9e6, 0x2563c4) }   // 焦点边框/信息色
    var rail: Color { color(0x232d3e, 0xd9e0e8) }   // 进度条轨道
    var dot: Color { color(0x3a465a, 0xc3ccd8) }    // 未激活状态点/禁用
    var termBg: Color { color(0x0f141d, 0xffffff) } // 终端背景（与终端主题 bg 一致）

    // ---- 亮暗差异静态色（3.1 静态区 + 3.3 规则）----
    /// 第三级文字：暗色 #4d5b72，亮色按 3.3 规则换 fog
    var tertiaryText: Color { isDark ? Color(hex: 0x4d5b72) : fog }
    /// pri 主按钮文字：暗 #1a1206，亮白
    var priText: Color { isDark ? Color(hex: 0x1a1206) : .white }
    /// pri 主按钮 hover 底：暗 #ffc472；亮色底 #b26a00 无独立 hover 值，轻微提亮
    var priHoverBg: Color { isDark ? Color(hex: 0xffc472) : Color(hex: 0xc97a05) }
    /// tab 关闭按钮 hover 文字
    var closeHoverText: Color { Color(hex: 0xff6b6b) }
    /// 标签关闭按钮的悬停背景
    var closeHoverBg: Color { Color(hex: 0xff6b6b, alpha: 0x1f / 255.0) }
    /// 树节点的搜索命中背景
    var searchHitBg: Color { Color(hex: 0xffb454, alpha: 0x52 / 255.0) }
    /// 成功、警告和错误提示的边框
    var toastSuccessBorder: Color { Color(hex: 0x3fd68f, alpha: 0x73 / 255.0) }
    var toastWarnBorder: Color { Color(hex: 0xffb454, alpha: 0x8c / 255.0) }
    var toastErrorBorder: Color { Color(hex: 0xf2555a, alpha: 0x8c / 255.0) }
    /// 下拉选项选中底：暗 #2a2216 / 亮 #f7ecd9
    var dropdownSelectedBg: Color { isDark ? Color(hex: 0x2a2216) : Color(hex: 0xf7ecd9) }
    var quickCommandActiveBg: Color { isDark ? Color(hex: 0x382d21) : dropdownSelectedBg }
    /// 下拉选中文字：暗 amber / 亮 #b26a00
    var dropdownSelectedText: Color { isDark ? amber : Color(hex: 0xb26a00) }
    /// 下拉选项 hover 底：暗 #1c2534 / 亮 #f0f3f7
    var dropdownHoverBg: Color { isDark ? Color(hex: 0x1c2534) : Color(hex: 0xf0f3f7) }
    /// 首页行分隔线，暗色主题使用字节值，亮色主题使用小数
    var rowSeparator: Color { isDark ? Color(hex: 0x2a3547, alpha: 0x45 / 255.0) : Color(hex: 0xd4dbe4, alpha: 0.45) }

    // ---- 阴影规格（3.3：亮色减弱）----
    struct ShadowSpec {
        let radius: CGFloat
        let y: CGFloat
        let opacity: Double
    }

    /// 大浮层（管理器弹窗/模态）：暗 0 10px 30px 45% / 亮 0 4px 12px 15%
    var modalShadow: ShadowSpec {
        isDark ? ShadowSpec(radius: 30, y: 10, opacity: 0.45)
               : ShadowSpec(radius: 12, y: 4, opacity: 0.15)
    }

    /// 普通浮层（右键菜单）：暗 0 8px 24px 40%
    var popShadow: ShadowSpec {
        isDark ? ShadowSpec(radius: 24, y: 8, opacity: 0.4)
               : ShadowSpec(radius: 12, y: 4, opacity: 0.15)
    }

    /// toast：0 6px 18px 35%
    var toastShadow: ShadowSpec {
        isDark ? ShadowSpec(radius: 18, y: 6, opacity: 0.35)
               : ShadowSpec(radius: 12, y: 4, opacity: 0.15)
    }

    /// 遮罩色 rgba(5,8,13,0.45)
    var scrim: Color { Color(hex: 0x05080d, alpha: 0.45) }

    // ---- 动画（7 章）----
    /// 全窗口主题过渡 0.18s；reduce-motion 时瞬时
    var themeAnimation: Animation { .easeOut(duration: reduceMotion ? 0 : 0.18) }
    /// 通用 hover 过渡 0.12s
    var hoverAnimation: Animation { .easeOut(duration: reduceMotion ? 0 : 0.12) }
    /// 内容切换淡入 0.18s
    var contentAnimation: Animation { .easeOut(duration: reduceMotion ? 0 : 0.18) }
    /// 菜单弹出 0.12s
    var menuAnimation: Animation { .easeOut(duration: reduceMotion ? 0 : 0.12) }

    /// 系统「减少动态」（8 章约束：全部动画禁用）
    var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // ---- 内部工具 ----
    private var isDark: Bool { self == .dark }

    private func color(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(hex: isDark ? dark : light)
    }
}

// MARK: - 布局与圆角常量（3.5 / 第 4 章）

/// 尺寸常量（px 对齐 CSS 值；SwiftUI pt ≈ CSS px）
enum LayoutMetrics {
    static let titlebarHeight: CGFloat = 40
    static let titlebarTrafficPadding: CGFloat = 84   // 红黄绿区
    static let railWidth: CGFloat = 212
    static let tabbarHeight: CGFloat = 40
    static let tabHeight: CGFloat = 29
    static let tabCloseSize: CGFloat = 16
    static let newtabSize: CGFloat = 26
    static let mgrBtnHeight: CGFloat = 28
    static let themeBtnHeight: CGFloat = 26
    static let terminalPadding: CGFloat = 10          // 终端四边内边距
    static let windowMinWidth: CGFloat = 900
    static let windowMinHeight: CGFloat = 600
    static let windowDefaultWidth: CGFloat = 1280   // 首启默认尺寸（连接管理器随窗口自适应宽度）
    static let windowDefaultHeight: CGFloat = 800
}

/// 圆角速查（3.5）
enum Radii {
    static let hairline: CGFloat = 2      // 细进度条、滚动条 thumb
    static let small: CGFloat = 4         // 菜单条目、小图标按钮、tab 关闭钮
    static let button: CGFloat = 5        // 普通按钮、输入框
    static let tab: CGFloat = 6           // tab
    static let menu: CGFloat = 7          // 右键菜单、toast、折叠分组
    static let panel: CGFloat = 8         // 大面板、模态弹窗
    static let pill: CGFloat = 13         // 药丸按钮
}

// MARK: - 颜色工具

extension Color {
    /// 0xRRGGBB + 可选 alpha（0~1 或按 0xNN/255 传入），sRGB
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255.0,
                  green: Double((hex >> 8) & 0xff) / 255.0,
                  blue: Double(hex & 0xff) / 255.0,
                  opacity: alpha)
    }
}
