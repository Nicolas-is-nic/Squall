import XCTest
@testable import Squall

@MainActor
final class LocalPaneStartDirectoryTests: XCTestCase {
    private func withDirectories(_ body: (UserDefaults, URL, URL) throws -> Void) throws {
        let name = "Squall.LocalPane.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(name)
        let home = root.appendingPathComponent("home")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? files.removeItem(at: root)
        }
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent("sample.txt"))
        try body(defaults, home, root.appendingPathComponent("custom"))
    }

    func test起始目录不存在时仅提示一次且不覆盖偏好() async throws {
        try withDirectories { defaults, home, custom in
            defaults.set(custom.path, forKey: "startDirectoryLocal")
            let pane = LocalPaneModel(defaults: defaults, homeDirectory: home.path)
            XCTAssertEqual(pane.path, home.path)
            XCTAssertEqual(pane.readyPath, home.path)
            XCTAssertEqual(pane.entries.map(\.name), ["sample.txt"])
            XCTAssertNil(pane.errorText)
            XCTAssertTrue(pane.backStack.isEmpty)
            XCTAssertTrue(pane.takeStartDirectoryNotice())
            pane.reload()
            XCTAssertFalse(pane.takeStartDirectoryNotice())
            XCTAssertEqual(defaults.string(forKey: "startDirectoryLocal"), custom.path)

            try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: false)
            let restored = LocalPaneModel(defaults: defaults, homeDirectory: home.path)
            XCTAssertEqual(restored.readyPath, custom.path)
            XCTAssertTrue(restored.entries.isEmpty)
            XCTAssertFalse(restored.takeStartDirectoryNotice())
        }
    }

    func test留空使用主目录且手动导航失败不回退() async throws {
        try withDirectories { defaults, home, custom in
            defaults.set("", forKey: "startDirectoryLocal")
            let pane = LocalPaneModel(defaults: defaults, homeDirectory: home.path)
            XCTAssertEqual(pane.readyPath, home.path)
            XCTAssertFalse(pane.takeStartDirectoryNotice())
            pane.open(custom.path)
            XCTAssertEqual(pane.path, custom.path)
            XCTAssertNil(pane.readyPath)
            XCTAssertNotNil(pane.errorText)
            XCTAssertFalse(pane.takeStartDirectoryNotice())
            pane.back()
            XCTAssertEqual(pane.readyPath, home.path)
            XCTAssertNil(pane.errorText)
        }
    }

    func test主目录也不存在时保留失败状态() async throws {
        try withDirectories { defaults, home, custom in
            defaults.set(custom.path, forKey: "startDirectoryLocal")
            let missingHome = home.appendingPathComponent("missing").path
            let pane = LocalPaneModel(defaults: defaults, homeDirectory: missingHome)
            XCTAssertEqual(pane.path, missingHome)
            XCTAssertNil(pane.readyPath)
            XCTAssertTrue(pane.entries.isEmpty)
            XCTAssertNotNil(pane.errorText)
            XCTAssertFalse(pane.takeStartDirectoryNotice())
        }
    }

    func test起始目录无权读取时不回退() async throws {
        try withDirectories { defaults, home, custom in
            let files = FileManager.default
            try files.createDirectory(at: custom, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o000])
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: custom.path) }
            try XCTSkipIf(files.isReadableFile(atPath: custom.path), "当前账户仍可读取该目录")
            defaults.set(custom.path, forKey: "startDirectoryLocal")
            let pane = LocalPaneModel(defaults: defaults, homeDirectory: home.path)
            XCTAssertEqual(pane.path, custom.path)
            XCTAssertNil(pane.readyPath)
            XCTAssertNotNil(pane.errorText)
            XCTAssertFalse(pane.takeStartDirectoryNotice())
        }
    }
}
