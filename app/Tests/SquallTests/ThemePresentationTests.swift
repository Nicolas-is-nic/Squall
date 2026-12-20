import AppKit
import SwiftUI
import XCTest
@testable import Squall

final class ThemePresentationTests: XCTestCase {
    @MainActor
    func test深浅主题按字节换算透明度并保留原有小数() {
        for palette in [ThemePalette.dark, .light] {
            XCTAssertEqual(NSColor(palette.closeHoverBg).alphaComponent, 31.0 / 255, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.searchHitBg).alphaComponent, 82.0 / 255, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.toastSuccessBorder).alphaComponent, 115.0 / 255, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.toastWarnBorder).alphaComponent, 140.0 / 255, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.toastErrorBorder).alphaComponent, 140.0 / 255, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.scrim).alphaComponent, 0.45, accuracy: 0.0001)
            XCTAssertEqual(NSColor(palette.line).alphaComponent, 1)
        }
        XCTAssertEqual(NSColor(ThemePalette.dark.rowSeparator).alphaComponent, 69.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(NSColor(ThemePalette.light.rowSeparator).alphaComponent, 0.45, accuracy: 0.0001)
    }

    @MainActor
    func test分组和提示动画时长遵循系统设置() {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for palette in [ThemePalette.dark, .light] {
            XCTAssertEqual(palette.menuAnimation, .easeOut(duration: reduced ? 0 : 0.12))
            XCTAssertEqual(palette.contentAnimation, .easeOut(duration: reduced ? 0 : 0.18))
        }
    }

    @MainActor
    func test关闭指定提示时保留其他提示() throws {
        let manager = ToastManager()
        manager.show(.success, "第一条")
        manager.show(.warn, "第二条")
        let first = try XCTUnwrap(manager.toasts.first?.id)
        let second = try XCTUnwrap(manager.toasts.last?.id)
        manager.setHovering(first, true)
        manager.dismiss(first)
        manager.dismiss(first)
        XCTAssertEqual(manager.toasts.map(\.id), [second])
        manager.dismiss(second)
        XCTAssertTrue(manager.toasts.isEmpty)
    }
}
