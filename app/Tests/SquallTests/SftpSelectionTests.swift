import XCTest
@testable import Squall

final class SftpSelectionTests: XCTestCase {
    func test正反范围增减和过滤() {
        let order = ["a", "b", "c", "d"].map { Data($0.utf8) }
        var selection = SftpSelection()
        selection.select(order[1], in: order)
        selection.select(order[3], in: order, range: true)
        XCTAssertEqual(selection.paths, Set(order[1...3]))
        selection.select(order[0], in: order, range: true)
        XCTAssertEqual(selection.paths, Set(order[0...1]))
        selection.select(order[3], in: order, toggle: true, range: true)
        XCTAssertEqual(selection.paths, Set(order))
        selection.select(order[1], in: order, toggle: true)
        XCTAssertEqual(selection.start, order[0])
        selection.retain([order[3]])
        selection.retain(order)
        XCTAssertNil(selection.start)
        XCTAssertEqual(selection.paths, [order[3]])
    }

    func test目标路径比较遵循平台和会话边界() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(SftpBatch.key(.download, a, "/É"), SftpBatch.key(.download, b, "/e\u{301}"))
        XCTAssertNotEqual(SftpBatch.key(.upload, a, "/é"), SftpBatch.key(.upload, a, "/e\u{301}"))
        XCTAssertNotEqual(SftpBatch.key(.upload, a, "/x"), SftpBatch.key(.upload, b, "/x"))
    }

    func test拖动名称保真且保留顺序() throws {
        let id = UUID()
        let payloads = ["1|2", "中文"].map {
            DragPayload(side: .remote, name: $0, isDir: false, panePath: "/a|b", panel: id, size: 42)
        }
        let data = try JSONEncoder().encode(payloads)
        let decoded = try JSONDecoder().decode([DragPayload].self, from: data)
        XCTAssertEqual(decoded.map(\.name), ["1|2", "中文"])
        XCTAssertTrue(decoded.allSatisfy { $0.panel == id && $0.panePath == "/a|b" && $0.size == 42 })
    }

    func test未知远端类型不可当作普通文件() {
        func entry(_ mode: UInt32) -> FileEntry {
            FileEntry(name: "a", isDir: false, isSymlink: false, size: 0, permissions: mode, mtime: 0)
        }
        XCTAssertFalse(SftpBatch.knownRemoteType(entry(0)))
        XCTAssertFalse(SftpBatch.knownRemoteType(entry(0o010644)))
        XCTAssertTrue(SftpBatch.knownRemoteType(entry(0o100644)))
    }

    func test本地查询保留失效链接() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let link = root.appendingPathComponent("link")
        let missing = root.appendingPathComponent("missing")
        try manager.createSymbolicLink(at: link, withDestinationURL: missing)
        XCTAssertNil(try SftpBatch.localInfo(missing.path))
        XCTAssertTrue(try XCTUnwrap(SftpBatch.localInfo(link.path)).isSymlink)
    }
}
