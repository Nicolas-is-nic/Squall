import SwiftUI
import Combine

// MARK: - 主题管理（设计方案第 8 章）

/// UI 主题种类
enum ThemeKind: String {
    case dark
    case light
}

enum ColorMode: String, CaseIterable {
    case system, light, dark

    var title: String { L10n.t("theme." + rawValue) }
}

enum TerminalThemeID: String, CaseIterable {
    case paperLight, amberDark

    var title: String { L10n.t("theme." + rawValue) }
    var colors: TerminalTheme { self == .paperLight ? .paperLight : .amberDark }
}

@MainActor
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()
    static let storageKey = "uiTheme"
    private let defaults: UserDefaults

    @Published var mode: ColorMode {
        didSet {
            if oldValue != mode { defaults.set(mode.rawValue, forKey: Self.storageKey) }
        }
    }
    @Published var lightTerminalTheme: TerminalThemeID {
        didSet {
            if oldValue != lightTerminalTheme {
                defaults.set(lightTerminalTheme.rawValue, forKey: "lightTerminalTheme")
            }
        }
    }
    @Published var darkTerminalTheme: TerminalThemeID {
        didSet {
            if oldValue != darkTerminalTheme {
                defaults.set(darkTerminalTheme.rawValue, forKey: "darkTerminalTheme")
            }
        }
    }
    @Published private(set) var systemKind: ThemeKind

    init(defaults: UserDefaults = .standard, systemKind: ThemeKind? = nil) {
        self.defaults = defaults
        self.systemKind = systemKind ?? (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light)
        mode = ColorMode(rawValue: defaults.string(forKey: Self.storageKey) ?? "") ?? .system
        lightTerminalTheme = TerminalThemeID(rawValue: defaults.string(forKey: "lightTerminalTheme") ?? "") ?? .paperLight
        darkTerminalTheme = TerminalThemeID(rawValue: defaults.string(forKey: "darkTerminalTheme") ?? "") ?? .amberDark
    }

    func updateSystem(_ scheme: ColorScheme) {
        let next: ThemeKind = scheme == .dark ? .dark : .light
        if next != systemKind { systemKind = next }
    }

    var kind: ThemeKind {
        switch mode {
        case .system: return systemKind
        case .light: return .light
        case .dark: return .dark
        }
    }

    func description(for option: ColorMode) -> String {
        guard option == .system else { return option.title }
        return L10n.t("theme.current", systemKind == .dark ? ColorMode.dark.title : ColorMode.light.title)
    }

    var palette: ThemePalette { kind == .dark ? .dark : .light }
    var terminalTheme: TerminalThemeID { kind == .dark ? darkTerminalTheme : lightTerminalTheme }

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
