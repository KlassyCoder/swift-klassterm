import Foundation
import GRDB

/// Persistence for MCP server definitions (plan sections 5.7 and 5.9):
/// the `mcpServer`, `mcpServerProject`, and `mcpServerEntry` rows and the
/// `mcp_secret_tombstone` table. `import GRDB` is confined to this file.
///
/// A tombstone and the row change that made it are one operation (one
/// transaction in the GRDB store), so a Keychain delete can only ever
/// follow a committed tombstone (property SP-M11).
/// Project-removal preparation may defer durable cleanup entirely to the
/// database's project-delete transaction; stores without that trigger prepare
/// their last-assignment accounts through the compatibility hook.
@MainActor
protocol MCPServerStore: AnyObject {
    func loadAll() throws -> [MCPServerRecord]
    func insert(_ record: MCPServerRecord) throws
    func update(_ record: MCPServerRecord, tombstoning accounts: [String], checkpointWAL: Bool) throws
    func delete(id: UUID, tombstoning accounts: [String]) throws
    func tombstoneSecureAccounts(projectID: UUID) throws
    func tombstoneSecureAccounts(workstreamID: WorkstreamID) throws
    func loadTombstones() throws -> [String]
    func deleteTombstone(account: String) throws
}

nonisolated enum MCPServerStoreError: Error, Equatable, Sendable {
    case stubNotImplemented
}

/// The `mcpServer` table row. `transport`/`kind` are stored as their plain
/// raw text (never the domain enum directly): `MCPTransport` and
/// `MCPEntryKind` are not mechanically `RawRepresentable`-Codable in the
/// shape GRDB's derived record encoding would accept without risk (a
/// hand-edited or newer-build transport value must decode tolerantly, row
/// R20 - a throwing `RawRepresentable` init would fail the whole batch).
private struct MCPServerRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "mcpServer"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    var id: UUID
    var projectId: UUID?
    var workstreamId: WorkstreamID?
    var scopeKind: String
    var name: String
    var transport: String
    var isEnabled: Bool
    var command: String?
    var argumentsJSON: String
    var url: String?
    var createdAt: Date
    var updatedAt: Date
}

private struct MCPServerProjectRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "mcpServerProject"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    var serverId: UUID
    var projectId: UUID
}

private struct MCPServerEntryRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "mcpServerEntry"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    var id: UUID
    var serverId: UUID
    var kind: String
    var ordinal: Int
    var name: String
    var value: String?
    var isSecure: Bool
    var valueBytes: Int?
}

@MainActor
final class GRDBMCPServerStore: MCPServerStore {
    let queue: DatabaseQueue

    init(queue: DatabaseQueue) {
        self.queue = queue
    }

    // MARK: - Row <-> domain conversion

    /// `nil` when `json` is not a well-formed JSON array of strings, or
    /// carries trailing bytes after it (row R21: never fails the batch, only
    /// this one row).
    private static func decodeArguments(_ json: String) -> [String]? {
        guard let data = json.data(using: .utf8) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return object as? [String]
    }

    private static func encodeArguments(_ arguments: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func entry(from row: MCPServerEntryRow) -> MCPServerEntry {
        MCPServerEntry(
            id: row.id,
            kind: MCPEntryKind(rawValue: row.kind) ?? .environment,
            ordinal: row.ordinal,
            name: row.name,
            value: row.value,
            isSecure: row.isSecure,
            valueBytes: row.valueBytes
        )
    }

    private static func record(from row: MCPServerRow, projectIDs: Set<UUID>, entryRows: [MCPServerEntryRow]) -> MCPServerRecord {
        let decodedArguments = decodeArguments(row.argumentsJSON)
        // R21: an unreadable `argumentsJSON` makes this ROW `.unsupported`,
        // regardless of what the `transport` column says - the row cannot be
        // trusted at all once one of its columns fails to decode.
        var transport: MCPTransport = decodedArguments == nil ? .unsupported("unreadable") : MCPTransport(rawValue: row.transport)
        let scope: MCPServerScope
        switch row.scopeKind {
        case "global" where row.projectId == nil && row.workstreamId == nil && projectIDs.isEmpty:
            scope = .global
        case "projects" where row.projectId == nil && row.workstreamId == nil:
            // An empty project scope remains repairable and never becomes global.
            scope = .projects(projectIDs)
        case "workstream" where row.projectId == nil && projectIDs.isEmpty:
            if let workstreamId = row.workstreamId {
                scope = .workstream(workstreamId)
            } else {
                scope = .projects([])
                transport = .unsupported("unreadable scope")
            }
        default:
            scope = .projects([])
            transport = .unsupported("unreadable scope")
        }
        let sorted = entryRows.sorted { $0.ordinal < $1.ordinal }
        let environment = sorted.filter { $0.kind == MCPEntryKind.environment.rawValue }.map(entry(from:))
        let headers = sorted.filter { $0.kind == MCPEntryKind.header.rawValue }.map(entry(from:))
        return MCPServerRecord(
            id: row.id,
            scope: scope,
            name: row.name,
            transport: transport,
            isEnabled: row.isEnabled,
            command: row.command,
            arguments: decodedArguments ?? [],
            url: row.url,
            environment: environment,
            headers: headers,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt
        )
    }

    private static func serverRow(from record: MCPServerRecord) -> MCPServerRow {
        var workstreamId: WorkstreamID?
        let scopeKind: String
        switch record.scope {
        case .global:
            scopeKind = "global"
        case .projects:
            scopeKind = "projects"
        case .workstream(let id):
            scopeKind = "workstream"
            workstreamId = id
        }
        return MCPServerRow(
            id: record.id,
            projectId: nil,
            workstreamId: workstreamId,
            scopeKind: scopeKind,
            name: record.name,
            transport: record.transport.rawValue,
            isEnabled: record.isEnabled,
            command: record.command,
            argumentsJSON: encodeArguments(record.arguments),
            url: record.url,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt
        )
    }

    private static func entryRow(from entry: MCPServerEntry, serverId: UUID) -> MCPServerEntryRow {
        MCPServerEntryRow(
            id: entry.id,
            serverId: serverId,
            kind: entry.kind.rawValue,
            ordinal: entry.ordinal,
            name: entry.name,
            value: entry.value,
            isSecure: entry.isSecure,
            valueBytes: entry.valueBytes
        )
    }

    private static func insertTombstone(_ account: String, db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO mcp_secret_tombstone (account, createdAt) VALUES (?, ?)", arguments: [account, Date()])
    }

    private static func insertProjects(for record: MCPServerRecord, db: Database) throws {
        guard case .projects(let ids) = record.scope else { return }
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            try MCPServerProjectRow(serverId: record.id, projectId: id).insert(db)
        }
    }

    // MARK: - MCPServerStore

    func loadAll() throws -> [MCPServerRecord] {
        try queue.read { db in
            let serverRows = try MCPServerRow.fetchAll(db)
            let entryRows = try MCPServerEntryRow.fetchAll(db)
            let projectRows = try MCPServerProjectRow.fetchAll(db)
            let entriesByServer = Dictionary(grouping: entryRows, by: \.serverId)
            let projectsByServer = Dictionary(grouping: projectRows, by: \.serverId)
            return serverRows.map {
                Self.record(from: $0, projectIDs: Set((projectsByServer[$0.id] ?? []).map(\.projectId)), entryRows: entriesByServer[$0.id] ?? [])
            }
        }
    }

    func insert(_ record: MCPServerRecord) throws {
        try queue.write { db in
            try Self.serverRow(from: record).insert(db)
            try Self.insertProjects(for: record, db: db)
            for entry in record.environment + record.headers {
                try Self.entryRow(from: entry, serverId: record.id).insert(db)
            }
        }
    }

    /// The final `record` state replaces the server row's scalar columns and
    /// its ENTIRE entry set wholesale (delete then re-insert, inside the one
    /// transaction) - simpler than a per-entry diff and equivalent, since
    /// `MCPServerRegistry` is the one that decides which entry ids survive
    /// (kept entries keep their `MCPServerEntry.id`).
    func update(_ record: MCPServerRecord, tombstoning accounts: [String], checkpointWAL: Bool) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM mcpServerProject WHERE serverId = ?", arguments: [record.id.uuidString.lowercased()])
            try Self.serverRow(from: record).update(db)
            try Self.insertProjects(for: record, db: db)
            try db.execute(sql: "DELETE FROM mcpServerEntry WHERE serverId = ?", arguments: [record.id.uuidString.lowercased()])
            for entry in record.environment + record.headers {
                try Self.entryRow(from: entry, serverId: record.id).insert(db)
            }
            for account in accounts {
                try Self.insertTombstone(account, db: db)
            }
        }
        // Row V18's precedent: run the checkpoint AFTER the transaction that
        // removed the plaintext commits, never inside it.
        if checkpointWAL {
            try queue.writeWithoutTransaction { db in
                try db.checkpoint(.truncate)
            }
        }
    }

    func delete(id: UUID, tombstoning accounts: [String]) throws {
        try queue.write { db in
            _ = try MCPServerRow.deleteOne(db, key: id)
            for account in accounts {
                try Self.insertTombstone(account, db: db)
            }
        }
    }

    /// `mcp_project_cleanup` owns these tombstones inside project deletion.
    /// A separate preparatory write would survive a later deletion rollback.
    func tombstoneSecureAccounts(projectID: UUID) throws {}

    func tombstoneSecureAccounts(workstreamID: WorkstreamID) throws {
        try queue.write { db in
            let accounts = try String.fetchAll(db, sql: """
                SELECT mcpServerEntry.id FROM mcpServerEntry
                JOIN mcpServer ON mcpServer.id = mcpServerEntry.serverId
                WHERE mcpServer.workstreamId = ? AND mcpServerEntry.isSecure = 1
                """, arguments: [workstreamID])
            for account in accounts {
                try Self.insertTombstone(account, db: db)
            }
        }
    }

    func loadTombstones() throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT account FROM mcp_secret_tombstone ORDER BY account")
        }
    }

    func deleteTombstone(account: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM mcp_secret_tombstone WHERE account = ?", arguments: [account])
        }
    }
}

/// The store over the in-memory placeholder database (every test that
/// injects both `registryStore` and `workstreamStore`), so a load never
/// fails for a missing table. Process memory only, matching
/// `InMemoryEnvironmentVariableStore`'s precedent.
@MainActor
final class InMemoryMCPServerStore: MCPServerStore {
    private var rows: [MCPServerRecord] = []
    private var tombstones: Set<String> = []

    init() {}

    func loadAll() throws -> [MCPServerRecord] {
        rows
    }

    func insert(_ record: MCPServerRecord) throws {
        rows.append(record)
    }

    func update(_ record: MCPServerRecord, tombstoning accounts: [String], checkpointWAL: Bool) throws {
        guard rows.contains(where: { $0.id == record.id }) else {
            throw MCPServerStoreError.stubNotImplemented
        }
        rows = rows.map { $0.id == record.id ? record : $0 }
        tombstones.formUnion(accounts)
    }

    func delete(id: UUID, tombstoning accounts: [String]) throws {
        rows.removeAll { $0.id == id }
        tombstones.formUnion(accounts)
    }

    func tombstoneSecureAccounts(projectID: UUID) throws {
        for row in rows where row.scope == .project(projectID) {
            for entry in row.environment + row.headers where entry.isSecure {
                tombstones.insert(entry.id.uuidString.lowercased())
            }
        }
    }

    func tombstoneSecureAccounts(workstreamID: WorkstreamID) throws {
        for row in rows where row.scope == .workstream(workstreamID) {
            for entry in row.environment + row.headers where entry.isSecure {
                tombstones.insert(entry.id.uuidString.lowercased())
            }
        }
    }

    func loadTombstones() throws -> [String] {
        tombstones.sorted()
    }

    func deleteTombstone(account: String) throws {
        tombstones.remove(account)
    }
}
