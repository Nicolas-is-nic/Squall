import XCTest
import SwiftUI

@testable import Squall

/// 主题体系测试：调色板 token 值、主题管理器行为（设计方案 3.1/3.2/8 章）
final class ThemeTests: XCTestCase {
    private let domain = "Squall.ThemeTests." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: domain)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: domain)
        super.tearDown()
    }

    // MARK: - 调色板 token 抽查（完整表见设计方案 3.1）

    func test暗色调色板抽查() {
        let p = ThemePalette.dark
        XCTAssertEqual(p.ink0.description, Color(hex: 0x0F141D).description)
        XCTAssertEqual(p.ink1.description, Color(hex: 0x151C28).description)
        XCTAssertEqual(p.ink2.description, Color(hex: 0x1C2534).description)
        XCTAssertEqual(p.line.description, Color(hex: 0x2A3547).description)
        XCTAssertEqual(p.fog.description, Color(hex: 0x8B98AB).description)
        XCTAssertEqual(p.snow.description, Color(hex: 0xE6EDF5).description)
        XCTAssertEqual(p.amber.description, Color(hex: 0xFFB454).description)
        XCTAssertEqual(p.signal.description, Color(hex: 0x3FD68F).description)
        XCTAssertEqual(p.alert.description, Color(hex: 0xF2555A).description)
        XCTAssertEqual(p.wave.description, Color(hex: 0x5AA9E6).description)
        XCTAssertEqual(p.rail.description, Color(hex: 0x232D3E).description)
        XCTAssertEqual(p.dot.description, Color(hex: 0x3A465A).description)
    }

    func test亮色调色板抽查() {
        let p = ThemePalette.light
        XCTAssertEqual(p.ink0.description, Color(hex: 0xEEF1F5).description)
        XCTAssertEqual(p.ink1.description, Color(hex: 0xF7F9FB).description)
        XCTAssertEqual(p.ink2.description, Color(hex: 0xFFFFFF).description)
        XCTAssertEqual(p.snow.description, Color(hex: 0x1C2634).description)
        XCTAssertEqual(p.amber.description, Color(hex: 0xB26A00).description)
        XCTAssertEqual(p.dot.description, Color(hex: 0xC3CCD8).description)
    }

    // MARK: - 终端主题

    func test终端主题16色齐备() {
        XCTAssertEqual(TerminalTheme.amberDark.ansi.count, 16)
        XCTAssertEqual(TerminalTheme.paperLight.ansi.count, 16)
    }

    @MainActor
    func test跟随系统不覆盖偏好() {
        let manager = ThemeManager(defaults: defaults, systemKind: .light)
        XCTAssertEqual(manager.mode, .system)
        XCTAssertEqual(manager.terminalTheme, .paperLight)
        manager.updateSystem(.dark)
        XCTAssertEqual(manager.kind, .dark)
        XCTAssertEqual(manager.terminalTheme, .amberDark)
        XCTAssertNil(defaults.string(forKey: ThemeManager.storageKey))
        manager.mode = .light
        XCTAssertEqual(manager.kind, .light)
        manager.updateSystem(.light)
        manager.updateSystem(.dark)
        XCTAssertEqual(manager.kind, .light)
        manager.mode = .system
        XCTAssertEqual(manager.kind, .dark)
        manager.updateSystem(.light)
        XCTAssertEqual(defaults.string(forKey: ThemeManager.storageKey), "system")
    }

    @MainActor
    func test旧模式与独立配色持久化() {
        defaults.set("dark", forKey: ThemeManager.storageKey)
        let manager = ThemeManager(defaults: defaults, systemKind: .light)
        XCTAssertEqual(manager.kind, .dark)
        manager.lightTerminalTheme = .amberDark
        XCTAssertEqual(manager.terminalTheme, .amberDark)
        manager.darkTerminalTheme = .paperLight
        XCTAssertEqual(manager.terminalTheme, .paperLight)
        manager.mode = .light
        let restored = ThemeManager(defaults: defaults, systemKind: .dark)
        XCTAssertEqual(restored.kind, .light)
        XCTAssertEqual(restored.terminalTheme, .amberDark)
        XCTAssertEqual(restored.darkTerminalTheme, .paperLight)
        restored.lightTerminalTheme = .paperLight
        restored.mode = .system
        XCTAssertEqual(restored.kind, .dark)
        XCTAssertEqual(restored.terminalTheme, .paperLight)
    }

    @MainActor
    func test未知模式和配色分别回退() {
        defaults.set("unknown", forKey: ThemeManager.storageKey)
        defaults.set("unknown", forKey: "lightTerminalTheme")
        defaults.set("paperLight", forKey: "darkTerminalTheme")
        let manager = ThemeManager(defaults: defaults, systemKind: .dark)
        XCTAssertEqual(manager.mode, .system)
        XCTAssertEqual(manager.lightTerminalTheme, .paperLight)
        XCTAssertEqual(manager.darkTerminalTheme, .paperLight)
    }
}
