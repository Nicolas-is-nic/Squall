import AppKit

// MARK: - 终端主题（设计方案 3.2 节，取值来源 ANCHOR QN 常量，勿手改数值）

/// 终端 16 色 + 光标 + 选区配色，用于 SwiftTerm
struct TerminalTheme {
    let background: NSColor
    let foreground: NSColor
    let cursor: NSColor
    let cursorAccent: NSColor
    let selection: NSColor
    /// ANSI 0-15：black red green yellow blue magenta cyan white + bright 变体
    let ansi: [NSColor]

    /// 按索引取色（0-15），越界回退前景色
    func color(at index: Int) -> NSColor {
        ansi.indices.contains(index) ? ansi[index] : foreground
    }

    /// 琥珀暗（UI 暗色时使用，ANCHOR 默认终端主题）
    static let amberDark = TerminalTheme(
        background: NSColor(hex: 0x0F141D),
        foreground: NSColor(hex: 0xDCE1F0),
        cursor: NSColor(hex: 0xFFB454),
        cursorAccent: NSColor(hex: 0x0F141D),
        selection: NSColor(hex: 0xFFB454, alpha: 0.48),
        ansi: [
            NSColor(hex: 0x3A3D52), NSColor(hex: 0xFF6B6B), NSColor(hex: 0x3FD68F), NSColor(hex: 0xFFD483),
            NSColor(hex: 0x5C8DFF), NSColor(hex: 0xC792EA), NSColor(hex: 0x7FDBCA), NSColor(hex: 0xE8EBF4),
            NSColor(hex: 0x565A7A), NSColor(hex: 0xFF8B8B), NSColor(hex: 0x6EE7A8), NSColor(hex: 0xFFE3A3),
            NSColor(hex: 0x8AB4FF), NSColor(hex: 0xDDB3F5), NSColor(hex: 0xA8E8D8), NSColor(hex: 0xF5F7FC),
        ]
    )

    /// 纸白（UI 亮色时使用）
    static let paperLight = TerminalTheme(
        background: NSColor(hex: 0xFFFFFF),
        foreground: NSColor(hex: 0x1C2634),
        cursor: NSColor(hex: 0xB26A00),
        cursorAccent: NSColor(hex: 0xFFFFFF),
        selection: NSColor(hex: 0xB26A00, alpha: 0.45),
        ansi: [
            NSColor(hex: 0x3A4356), NSColor(hex: 0xC04343), NSColor(hex: 0x177A4C), NSColor(hex: 0x9A5B00),
            NSColor(hex: 0x20599E), NSColor(hex: 0x7A3F9E), NSColor(hex: 0x0C6A74), NSColor(hex: 0x77839A),
            NSColor(hex: 0x5D6B7E), NSColor(hex: 0xD43741), NSColor(hex: 0x1E9E63), NSColor(hex: 0xB26A00),
            NSColor(hex: 0x2F6FC4), NSColor(hex: 0x9350BD), NSColor(hex: 0x128391), NSColor(hex: 0x4A5568),
        ]
    )
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}
