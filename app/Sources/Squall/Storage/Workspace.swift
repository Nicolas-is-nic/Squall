import Foundation
import GRDB

/// 只持久化布局与来源，不编码会话和连接配置。
struct Workspace: Codable, Equatable, Identifiable {
    enum Pane: Codable, Equatable {
        case empty, local, bookmark(UUID)

        static func source(kind: String, bookmarkID: UUID?) -> Self {
            if kind == "local" { return .local }
            return bookmarkID.map(Self.bookmark) ?? .empty
        }
    }

    struct Tab: Codable, Equatable {
        let title: String
        let layout: SplitNode
        let focusedPane: Int
        let panes: [Pane]

        func valid() -> Bool {
            guard (1...3).contains(panes.count), panes.indices.contains(focusedPane) else { return false }
            var remaining = Set(panes.indices)
            func visit(_ node: SplitNode, depth: Int) -> Bool {
                guard depth < panes.count else { return false }
                switch node {
                case .pane(let index): return remaining.remove(index) != nil
                case .split(_, let ratio, let top, let bottom):
                    return ratio > 0 && ratio < 1 && visit(top, depth: depth + 1) && visit(bottom, depth: depth + 1)
                }
            }
            return visit(layout, depth: 0) && remaining.isEmpty
        }
    }

    enum Failure: Error { case invalid, unavailable }
    var id: String { name }
    var version = 1
    let name: String
    let selectedTab: Int
    let tabs: [Tab]

    func validate() throws {
        guard version == 1, !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              tabs.count <= 64, tabs.indices.contains(selectedTab), tabs.allSatisfy({ $0.valid() }) else {
            throw Failure.invalid
        }
    }
}

struct WorkspaceStore {
    let database: DatabaseQueue?

    static func createTable(_ db: Database) throws {
        try db.create(table: "workspaces", ifNotExists: true) { table in
            table.column("name", .text).primaryKey()
            table.column("snapshot", .blob).notNull()
        }
    }

    func list() throws -> [Workspace] {
        guard let database else { throw Workspace.Failure.unavailable }
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT name, snapshot FROM workspaces ORDER BY name")
            return try rows.map { row in
                guard let data: Data = row["snapshot"], let name: String = row["name"],
                      let item = try? JSONDecoder().decode(Workspace.self, from: data), item.name == name else {
                    throw Workspace.Failure.invalid
                }
                try item.validate()
                return item
            }
        }
    }

    func save(_ item: Workspace, overwrite: Bool) throws {
        guard let database else { throw Workspace.Failure.unavailable }
        try item.validate()
        let data = try JSONEncoder().encode(item)
        try database.write { db in
            let sql = overwrite ? "UPDATE workspaces SET snapshot = ? WHERE name = ?"
                                : "INSERT INTO workspaces(snapshot, name) VALUES (?, ?)"
            try db.execute(sql: sql, arguments: [data, item.name])
            guard db.changesCount == 1 else { throw Workspace.Failure.unavailable }
        }
    }

    func delete(name: String) throws {
        guard let database else { throw Workspace.Failure.unavailable }
        try database.write { db in
            try db.execute(sql: "DELETE FROM workspaces WHERE name = ?", arguments: [name])
        }
    }
}
