import XCTest
import SwiftUI

@testable import Squall

/// SVG path 解析器测试（ANCHOR 图标数据基础）
final class SVGPathTests: XCTestCase {
    func test简单矩形() {
        // M0 0 H10 V10 H0 Z = 10x10 矩形
        let path = SVGPath.parse("M0 0 H10 V10 H0 Z")
        let box = path.boundingRect
        XCTAssertEqual(box.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(box.origin.y, 0, accuracy: 0.001)
        XCTAssertEqual(box.width, 10, accuracy: 0.001)
        XCTAssertEqual(box.height, 10, accuracy: 0.001)
    }

    func test相对坐标() {
        // m10 10 l10 0 l0 10 z = (10,10) 起的 10x10 矩形
        let path = SVGPath.parse("m10 10 l10 0 l0 10 z")
        let box = path.boundingRect
        XCTAssertEqual(box.minX, 10, accuracy: 0.001)
        XCTAssertEqual(box.minY, 10, accuracy: 0.001)
        XCTAssertEqual(box.width, 10, accuracy: 0.001)
        XCTAssertEqual(box.height, 10, accuracy: 0.001)
    }

    func test隐式坐标组重复() {
        // L 后多组坐标应全部消费
        let path = SVGPath.parse("M0 0 L10 0 10 10 0 10 Z")
        let box = path.boundingRect
        XCTAssertEqual(box.width, 10, accuracy: 0.001)
        XCTAssertEqual(box.height, 10, accuracy: 0.001)
    }

    func test粘连负号() {
        // 1-1 形式应拆成两个数字
        let path = SVGPath.parse("M0 0L10-10Z")
        let box = path.boundingRect
        XCTAssertEqual(box.width, 10, accuracy: 0.001)
        XCTAssertEqual(box.height, 10, accuracy: 0.001)
    }

    func test弧线整圆() {
        // 两段半圆弧构成直径 20 的圆
        let path = SVGPath.parse("M0 10 A10 10 0 0 1 20 10 A10 10 0 0 1 0 10 Z")
        let box = path.boundingRect
        XCTAssertEqual(box.width, 20, accuracy: 0.1)
        XCTAssertEqual(box.height, 20, accuracy: 0.1)
    }

    func test全部图标路径可解析() {
        // 9 个 antd 图标逐个解析：非空且包围盒落在 viewBox 附近
        for kind in AnchorIconKind.allCases {
            let data = AnchorIconProvider.shared.data(for: kind)
            XCTAssertNotNil(data, "图标缺少数据: \(kind)")
            guard let data else { continue }
            for d in data.paths {
                let path = SVGPath.parse(d)
                let box = path.boundingRect
                XCTAssertFalse(box.isNull, "路径为空: \(kind)")
                XCTAssertLessThanOrEqual(box.maxX, data.viewBox.maxX + 0.5, "\(kind) 越界 x")
                XCTAssertLessThanOrEqual(box.maxY, data.viewBox.maxY + 0.5, "\(kind) 越界 y")
                XCTAssertGreaterThanOrEqual(box.minX, data.viewBox.minX - 0.5, "\(kind) 越界 minX")
                XCTAssertGreaterThanOrEqual(box.minY, data.viewBox.minY - 0.5, "\(kind) 越界 minY")
            }
        }
    }

    func test图标缩放后尺寸正确() {
        let data = AnchorIconProvider.shared.data(for: .folderOpen)
        XCTAssertNotNil(data)
        guard let data else { return }
        let path = data.path(in: 12)
        let box = path.boundingRect
        XCTAssertLessThanOrEqual(box.width, 12.001)
        XCTAssertLessThanOrEqual(box.height, 12.001)
        XCTAssertGreaterThan(box.width, 8, "缩放后图形不应过小")
        XCTAssertGreaterThan(box.height, 8, "缩放后图形不应过小")
    }
}
