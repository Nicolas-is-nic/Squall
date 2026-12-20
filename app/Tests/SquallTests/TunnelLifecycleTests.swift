import XCTest
@testable import Squall

final class TunnelLifecycleTests: XCTestCase {
    @MainActor
    func test目标端口无效时不占用运行表且同一配置可修正重试() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = TunnelStore(fileURL: url)
        let session = try TerminalSession(config: SessionConfigSwift(kind: "local", command: "/bin/cat", ssh: nil))
        await session.start()
        defer { Task { await session.close() } }
        let toasts = ToastManager.shared
        let previous = Set(toasts.toasts.map(\.id))
        defer {
            for toast in toasts.toasts where !previous.contains(toast.id) { toasts.dismiss(toast.id) }
        }
        for kind in ["L", "R"] {
            var config = TunnelConfig(kind: kind, name: "测试", bindHost: "127.0.0.1", bindPort: 0,
                                      destHost: "127.0.0.1", destPort: 0)
            store.add(config)
            await store.start(config, session: session)
            let failure = try XCTUnwrap(toasts.toasts.last)
            XCTAssertTrue(failure.text.contains("dest_port"))
            XCTAssertTrue(store.runs.isEmpty)
            XCTAssertTrue(store.startingSessions.isEmpty)

            config.destPort = 22
            store.update(config)
            let saved = try XCTUnwrap(TunnelStore(fileURL: url).configs.first { $0.id == config.id })
            XCTAssertEqual(saved, config)
            await store.start(saved, session: session)
            // 本地会话没有 SSH。第二次调用须通过端口校验，实际到达连接检查。
            let retry = try XCTUnwrap(toasts.toasts.last)
            XCTAssertNotEqual(failure.id, retry.id)
            XCTAssertTrue(retry.text.contains("SSH 未连接"))
            XCTAssertTrue(store.runs.isEmpty)
            XCTAssertTrue(store.startingSessions.isEmpty)
        }
    }
}
