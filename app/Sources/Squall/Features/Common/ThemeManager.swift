import SwiftUI
import Combine

// MARK: - 主题管理（设计方案第 8 章）

/// UI 主题种类
enum ThemeKind: String {
    case dark
    case light
}

/// 主题管理器：手动昼夜切换、持久化、终端配色联动（设计方案 8 章）
@MainActor
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()

    static let storageKey = "uiTheme"

    /// 当前主题（首启默认亮色，与 ANCHOR 一致；之后记住上次选择）
    @Published var kind: ThemeKind {
        didSet {
            guard oldValue != kind else { return }
            UserDefaults.standard.set(kind.rawValue, forKey: Self.storageKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        kind = ThemeKind(rawValue: defaults.string(forKey: Self.storageKey) ?? "") ?? .light
    }

    /// 切换昼夜
    func toggle() {
        kind = (kind == .dark) ? .light : .dark
    }

    /// 当前调色板
    var palette: ThemePalette {
        kind == .dark ? .dark : .light
    }

    /// 当前终端主题（UI 暗 → 琥珀暗，UI 亮 → 纸白）
    var terminalTheme: TerminalTheme {
        kind == .dark ? .amberDark : .paperLight
    }

    /// 系统减少动态设置（动画禁用）
    var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

// MARK: - SwiftUI 环境注入

private struct ThemePaletteKey: EnvironmentKey {
    static let defaultValue: ThemePalette = .light
}

extension EnvironmentValues {
    /// 视图内取色统一入口：@Environment(\\.palette)
    var palette: ThemePalette {
        get { self[ThemePaletteKey.self] }
        set { self[ThemePaletteKey.self] = newValue }
    }
}
