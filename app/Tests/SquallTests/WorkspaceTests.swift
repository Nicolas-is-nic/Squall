import XCTest
import GRDB
@testable import Squall

final class WorkspaceTests: XCTestCase {
    private let id = UUID()
    private var sample: Workspace {
        let layout = SplitNode.split(axis: .horizontal, ratio: 0.37, top: .pane(1),
                                      bottom: .split(axis: .vertical, ratio: 0.63, top: .pane(0), bottom: .pane(2)))
        return Workspace(name: "值班", selectedTab: 1, tabs: [
            .init(title: "日志", layout: layout, focusedPane: 2, panes: [.bookmark(id), .empty, .bookmark(id)]),
            .init(title: "开发", layout: .pane(0), focusedPane: 0, panes: [.empty])
        ])
    }

    func test持久化与覆盖删除() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bookmarks.sqlite").path
        let queue = try DatabaseQueue(path: path)
        try queue.write(WorkspaceStore.createTable)
        let store = WorkspaceStore(database: queue)
        XCTAssertEqual(try store.list(), [])
        try store.save(sample, overwrite: false)
        let reopened = WorkspaceStore(database: try DatabaseQueue(path: path))
        XCTAssertEqual(try reopened.list(), [sample])
        let changed = Workspace(name: sample.name, selectedTab: 0, tabs: sample.tabs)
        XCTAssertThrowsError(try store.save(changed, overwrite: false))
        XCTAssertEqual(try reopened.list(), [sample])
        try store.save(changed, overwrite: true)
        XCTAssertEqual(try reopened.list(), [changed])
        try store.delete(name: sample.name)
        XCTAssertEqual(try reopened.list(), [])
        try queue.write { db in try db.execute(sql: "INSERT INTO workspaces VALUES ('bad', X'00')") }
        XCTAssertThrowsError(try store.list())
        XCTAssertThrowsError(try WorkspaceStore(database: nil).list())
    }

    @MainActor func test无效快照在建连前拒绝() throws {
        let store = SessionStore()
        var newer = sample
        newer.version += 1
        XCTAssertThrowsError(try newer.validate())
        for layout in [SplitNode.pane(7), .split(axis: .horizontal, ratio: 0.5, top: .pane(0), bottom: .pane(0)),
                       .split(axis: .vertical, ratio: .nan, top: .pane(0), bottom: .pane(1))] {
            let bad = Workspace.Tab(title: "", layout: layout, focusedPane: 0, panes: [.local, .empty])
            let item = Workspace(name: "异常", selectedTab: 0, tabs: [sample.tabs[0], bad])
            XCTAssertThrowsError(try store.restore(item) { _ in XCTFail(); return nil })
            XCTAssertTrue(store.tabItems.isEmpty)
        }
        XCTAssertThrowsError(try Workspace(name: "空", selectedTab: 0, tabs: []).validate())
        XCTAssertThrowsError(try Workspace(name: "越界", selectedTab: 2, tabs: sample.tabs).validate())
    }

    @MainActor func test缺失书签保留空槽和焦点() throws {
        let store = SessionStore()
        var requested: [UUID] = []
        XCTAssertEqual(try store.restore(sample) { requested.append($0); return nil }, 2)
        XCTAssertEqual(requested, [id, id])
        let first = store.tabItems
        XCTAssertEqual(first.map(\.title), ["日志", "开发"])
        XCTAssertEqual(first[0].layout, sample.tabs[0].layout)
        XCTAssertEqual(first[0].focusedPane, 2)
        XCTAssertEqual(store.selectedTabID, first[1].id)
        XCTAssertEqual(try store.restore(sample) { _ in throw Workspace.Failure.unavailable }, 2)
        XCTAssertEqual(store.tabItems.count, 4)
        XCTAssertEqual(Set(store.tabItems.flatMap(\.panes).map(\.id)).count, 8)
        XCTAssertEqual(store.tabItems.first?.id, first[0].id)
        XCTAssertEqual(store.selectedTabID, store.tabItems[3].id)
        store.selectedTabID = nil
        XCTAssertEqual(store.workspace(name: "首页").selectedTab, 0)
        XCTAssertEqual(store.workspace(name: "首页").tabs[0].panes, [.empty, .empty, .empty])
    }

    @MainActor func test独立本地会话与断开后来源() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var overrides = saved
        overrides["execMac"] = "/bin/cat"
        defaults.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
        let store = SessionStore()
        let item = Workspace(name: "本地", selectedTab: 0, tabs: [
            .init(title: "本地", layout: .pane(0), focusedPane: 0, panes: [.local])
        ])
        defer { for tab in store.tabItems { store.closeTab(tab) } }
        for _ in 0..<2 { XCTAssertEqual(try store.restore(item) { _ in nil }, 0) }
        XCTAssertEqual(store.workspace(name: "本地").tabs, item.tabs + item.tabs)
        for _ in 0..<200 where store.sessions.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Set(store.sessions.map(\.id)).count, 2)
        XCTAssertEqual(store.selectedTabID, store.tabItems.last?.id)
        let session = try XCTUnwrap(store.sessions.first)
        store.disconnectPane(session)
        XCTAssertEqual(store.workspace(name: "本地").tabs[0].panes, [.empty])
        XCTAssertEqual(store.sessions.count, 1)
        for session in store.sessions { await session.close() }
    }

    @MainActor func test混合来源按目标填充并保留空窗格() async throws {
        let store = SessionStore()
        let missing = UUID()
        let tab = Workspace.Tab(title: "组合", layout: sample.tabs[0].layout, focusedPane: 1,
                                panes: [.bookmark(id), .bookmark(missing), .bookmark(id)])
        let mixed = Workspace(name: "混合", selectedTab: 0, tabs: [tab])
        var connected: [UUID] = []
        store.onBookmarkConnected = { connected.append($0) }
        let skipped = try store.restore(mixed) { key in
            guard key == id else { return nil }
            return .local(shell: "/bin/cat")
        }
        defer { for tab in store.tabItems { store.closeTab(tab) } }
        XCTAssertEqual(skipped, 1)
        for _ in 0..<200 where store.sessions.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        let result = try XCTUnwrap(store.tabItems.first)
        XCTAssertEqual(result.panes.map(\.bookmarkID), [id, nil, id])
        XCTAssertEqual(result.focusedPane, 1)
        XCTAssertNil(result.focusedSlot?.session)
        XCTAssertTrue(connected.isEmpty)
        let first = try XCTUnwrap(result.panes.first?.session)
        store.markConnected(first)
        XCTAssertEqual(connected, [id])
        var slot = SessionStore.PaneSlot(session: first, reconnectConfig: .sshAgent(host: "test.invalid", port: 22,
                                                                                 username: "fixture"), bookmarkID: id)
        XCTAssertEqual(slot.workspaceSource, .bookmark(id))
        slot.session = nil
        XCTAssertEqual(slot.workspaceSource, .empty)
        for session in store.sessions { await session.close() }
    }

    func test仅编码书签引用() throws {
        XCTAssertEqual(Workspace.Pane.source(kind: "ssh", bookmarkID: nil), .empty)
        XCTAssertEqual(Workspace.Pane.source(kind: "ssh", bookmarkID: id), .bookmark(id))
        let json = String(decoding: try JSONEncoder().encode(sample), as: UTF8.self)
        XCTAssertTrue(json.contains(id.uuidString))
        for key in ["password", "ssh", "session", "host", "auth", "command", "reconnectConfig"] {
            XCTAssertFalse(json.contains("\"\(key)\""))
        }
    }
}
