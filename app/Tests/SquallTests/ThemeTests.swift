import XCTest
import SwiftUI

@testable import Squall

/// 主题体系测试：调色板 token 值、主题管理器行为（设计方案 3.1/3.2/8 章）
final class ThemeTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: ThemeManager.storageKey)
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
    func test终端主题与UI主题联动() {
        UserDefaults.standard.removeObject(forKey: ThemeManager.storageKey)
        let mgr = ThemeManager()
        mgr.kind = .dark
        let darkBg = mgr.terminalTheme.background.usingColorSpace(.sRGB)
        let expectDark = TerminalTheme.amberDark.background.usingColorSpace(.sRGB)
        XCTAssertNotNil(darkBg)
        XCTAssertNotNil(expectDark)
        XCTAssertEqual(darkBg?.redComponent ?? -1, expectDark?.redComponent ?? -2, accuracy: 0.001)
        mgr.kind = .light
        let lightBg = mgr.terminalTheme.background.usingColorSpace(.sRGB)
        let expectLight = TerminalTheme.paperLight.background.usingColorSpace(.sRGB)
        XCTAssertEqual(lightBg?.redComponent ?? -1, expectLight?.redComponent ?? -2, accuracy: 0.001)
    }

    // MARK: - 主题管理器

    @MainActor
    func test首启默认亮色() {
        UserDefaults.standard.removeObject(forKey: ThemeManager.storageKey)
        let mgr = ThemeManager()
        XCTAssertEqual(mgr.kind, .light, "首启默认亮色（与 ANCHOR 一致）")
    }

    @MainActor
    func test切换持久化() {
        UserDefaults.standard.removeObject(forKey: ThemeManager.storageKey)
        let mgr = ThemeManager()
        mgr.toggle()
        XCTAssertEqual(mgr.kind, .dark)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ThemeManager.storageKey), "dark")
        // 重启后恢复
        let mgr2 = ThemeManager()
        XCTAssertEqual(mgr2.kind, .dark)
    }

    @MainActor
    func test脏值回退亮色() {
        UserDefaults.standard.set("xxx" as NSString, forKey: ThemeManager.storageKey)
        let mgr = ThemeManager()
        XCTAssertEqual(mgr.kind, .light)
    }
}
