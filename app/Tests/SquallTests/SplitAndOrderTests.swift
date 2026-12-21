import XCTest
@testable import Squall

/// 1.1.0 分屏几何 / 预设结构比较 / 主机排序的纯逻辑回归
final class SplitAndOrderTests: XCTestCase {

    // MARK: - SplitLayoutMath

    func test窗格矩形铺满容器并扣掉缝隙() {
        let area = CGRect(x: 0, y: 0, width: 806, height: 400)
        let panes = SplitLayoutMath.panes(.split(axis: .horizontal, ratio: 0.5,
                                                  top: .pane(0), bottom: .pane(1)), in: area)
        XCTAssertEqual(panes.count, 2)
        let left = panes.first { $0.index == 0 }!.rect
        let right = panes.first { $0.index == 1 }!.rect
        XCTAssertEqual(left.minX, 0)
        XCTAssertEqual(right.maxX, area.width, accuracy: 0.001)
        // 两窗格之间恰好扣掉一个缝隙
        XCTAssertEqual(right.minX - left.maxX, SplitLayoutMath.thickness, accuracy: 0.001)
        XCTAssertEqual(left.width, right.width, accuracy: 0.001)
    }

    func test嵌套分割路径与比例() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let node = SplitPreset.threeColumns.build()
        let divisions = SplitLayoutMath.divisions(node, in: area)
        XCTAssertEqual(divisions.map(\.path), ["", "r"])
        // 三列按 0.666 + 0.5 的真实比例，不是三分等分
        let panes = SplitLayoutMath.panes(node, in: area)
        XCTAssertEqual(panes.count, 3)
        let first = panes.first { $0.index == 0 }!.rect
        let third = panes.first { $0.index == 2 }!.rect
        XCTAssertGreaterThan(first.width, third.width)
        // 分隔条自身必须正好落在两窗格之间的缝隙里（命中区唯一来源，错位会让拖拽抓空）
        let split = SplitNode.split(axis: .horizontal, ratio: 0.5, top: .pane(0), bottom: .pane(1))
        let pair = SplitLayoutMath.panes(split, in: area)
        let div = SplitLayoutMath.divisions(split, in: area).first!
        let left = pair.first { $0.index == 0 }!.rect
        let right = pair.first { $0.index == 1 }!.rect
        XCTAssertEqual(div.rect.minX, left.maxX, accuracy: 0.001)
        XCTAssertEqual(div.rect.maxX, right.minX, accuracy: 0.001)
        XCTAssertEqual(div.rect.width, SplitLayoutMath.thickness, accuracy: 0.001)
    }

    func test垂直分割窗格高度() {
        let area = CGRect(x: 0, y: 0, width: 400, height: 600)
        let panes = SplitLayoutMath.panes(.split(axis: .vertical, ratio: 0.25,
                                                  top: .pane(0), bottom: .pane(1)), in: area)
        let top = panes.first { $0.index == 0 }!.rect
        XCTAssertEqual(top.height,
                       (area.height - SplitLayoutMath.thickness) * 0.25,
                       accuracy: 0.001)
    }

    // MARK: - SplitPreset.matches（忽略比例的结构比较）

    func test拖动比例后仍判定为当前预设() {
        let dragged = SplitNode.split(axis: .horizontal, ratio: 0.73,
                                      top: .pane(0), bottom: .pane(1))
        XCTAssertTrue(SplitPreset.twoColumns.matches(dragged))
    }

    func test不同结构不误判() {
        let rows = SplitNode.split(axis: .vertical, ratio: 0.5, top: .pane(0), bottom: .pane(1))
        XCTAssertFalse(SplitPreset.twoColumns.matches(rows))
        XCTAssertTrue(SplitPreset.twoRows.matches(rows))
        XCTAssertFalse(SplitPreset.single.matches(rows))
        XCTAssertTrue(SplitPreset.single.matches(.pane(0)))
    }

    func test同窗格数不同嵌套轴互不误判() {
        // 上二下一 / 上一下二 都是纵向 0.5 三等分，只有嵌套轴不同：matches 写错时最先暴露
        XCTAssertTrue(SplitPreset.twoTopOneBottom.matches(SplitPreset.twoTopOneBottom.build()))
        XCTAssertTrue(SplitPreset.oneTopTwoBottom.matches(SplitPreset.oneTopTwoBottom.build()))
        XCTAssertFalse(SplitPreset.twoTopOneBottom.matches(SplitPreset.oneTopTwoBottom.build()))
        XCTAssertFalse(SplitPreset.oneTopTwoBottom.matches(SplitPreset.twoTopOneBottom.build()))
        // 三列 / 三行 同理
        XCTAssertFalse(SplitPreset.threeColumns.matches(SplitPreset.threeRows.build()))
    }

    // MARK: - HostOrder（同一层级主机自然序）

    private func bookmark(host: String, port: UInt16? = 22, title: String = "t") -> Bookmark {
        Bookmark(title: title, host: host, port: port, username: "u", authKind: "password")
    }

    private func sortedHosts(_ hosts: [String]) -> [String] {
        hosts.map { bookmark(host: $0) }.sorted(by: HostOrder.less).map(\.host)
    }

    func test同网段按数值递增() {
        let order = sortedHosts(["10.0.0.10", "10.0.0.2", "10.0.0.100", "10.0.0.11"])
        XCTAssertEqual(order, ["10.0.0.2", "10.0.0.10", "10.0.0.11", "10.0.0.100"])
    }

    func test跨网段按数值递增() {
        let order = sortedHosts(["192.168.1.5", "9.8.7.6", "10.0.0.1"])
        XCTAssertEqual(order, ["9.8.7.6", "10.0.0.1", "192.168.1.5"])
    }

    func test带序号主机名按数值递增() {
        let order = sortedHosts(["db-10", "db-2", "db-100"])
        XCTAssertEqual(order, ["db-2", "db-10", "db-100"])
    }

    func test同主机按端口升序() {
        let list = [bookmark(host: "10.0.0.1", port: 2222),
                    bookmark(host: "10.0.0.1", port: 22),
                    bookmark(host: "10.0.0.1", port: 8022)]
        XCTAssertEqual(list.sorted(by: HostOrder.less).map { $0.port ?? 0 }, [22, 2222, 8022])
    }

    func test排序稳定全序() {
        let list = [bookmark(host: "10.0.0.1", title: "b"),
                    bookmark(host: "10.0.0.1", title: "a"),
                    bookmark(host: "10.0.0.1", title: "a")]
        let baseline = list.sorted(by: HostOrder.less).map(\.id)
        // 打乱输入后结果必须一致（恒真/恒假的比较器都能骗过「连排两次相同」）
        XCTAssertEqual(list.shuffled().sorted(by: HostOrder.less).map(\.id), baseline)
        XCTAssertEqual(list.reversed().sorted(by: HostOrder.less).map(\.id), baseline)
        // 自反性：任何元素都不小于自身（严格弱序的基本要求）
        for item in list {
            XCTAssertFalse(HostOrder.less(item, item))
        }
    }

    // MARK: - SFTP 自适应列宽（表头与行共用规则）

    func test文件列表列宽优先文件名并尊重关闭列() {
        // 900 窗口双栏约 343 pt：缩短时间，权限移入选中详情，保留文件名空间
        let narrow = FileColumnLayout(width: 343, showSize: true, showDate: true)
        XCTAssertTrue(narrow.showSize)
        XCTAssertTrue(narrow.showDate)
        XCTAssertEqual(narrow.dateWidth, 64)
        XCTAssertTrue(narrow.compactDate)
        XCTAssertFalse(narrow.showMode)
        XCTAssertEqual(narrow.modeWidth, 0)

        // 宽面板：完整时间与权限列同时显示
        let wide = FileColumnLayout(width: 640, showSize: true, showDate: true)
        XCTAssertEqual(wide.dateWidth, 120)
        XCTAssertFalse(wide.compactDate)
        XCTAssertTrue(wide.showMode)

        // 用户关闭时间/大小列：不占宽度、不显示
        let noDate = FileColumnLayout(width: 640, showSize: true, showDate: false)
        XCTAssertFalse(noDate.showDate)
        XCTAssertEqual(noDate.dateWidth, 0)
        let noSize = FileColumnLayout(width: 640, showSize: false, showDate: true)
        XCTAssertFalse(noSize.showSize)
        XCTAssertEqual(noSize.sizeWidth, 0)
    }
}
