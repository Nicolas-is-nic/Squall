import XCTest
@testable import Squall

/// 凭据 FFI 冒烟（方案 B §9-2：Swift 侧经 C ABI 全链路往返）
final class SecretStoreTests: XCTestCase {

    /// 临时目录 + 独立 salt 初始化
    private func initIsolated(_ tag: String) throws -> String {
        let dir = NSTemporaryDirectory() + "squall-secret-swift-\(tag)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let salt = try SecretFfi.genSalt()
        try SecretFfi.initialize(saltB64: salt, deviceDir: dir)
        return dir
    }

    func test加密解密往返() throws {
        try initIsolated("roundtrip")
        let blob = try SecretFfi.encrypt("s3cret-密码-🔐")
        XCTAssertNotEqual(blob, "s3cret-密码-🔐")
        XCTAssertEqual(try SecretFfi.decrypt(blob), "s3cret-密码-🔐")
    }

    func test错误数据报7002() throws {
        try initIsolated("bad")
        // 合法 base64 但内容为全零（解密必败）
        let zeros = Data(repeating: 0, count: 40).base64EncodedString()
        XCTAssertThrowsError(try SecretFfi.decrypt(zeros)) { error in
            let ffi = error as? ScErrorFfi
            XCTAssertEqual(ffi?.code, 7002)
        }
    }

    func test导出导入往返() throws {
        try initIsolated("export")
        let json = #"{"version":1,"bookmarks":[{"host":"a.com","secret":"pw"}]}"#
        let file = try SecretFfi.exportFile(bookmarksJson: json, passphrase: "导出-口令")
        let back = try SecretFfi.importFile(fileB64: file, passphrase: "导出-口令")
        XCTAssertEqual(back, json)
        // 错误口令 → 7003
        XCTAssertThrowsError(try SecretFfi.importFile(fileB64: file, passphrase: "错的")) { error in
            let ffi = error as? ScErrorFfi
            XCTAssertEqual(ffi?.code, 7003)
        }
    }
}
