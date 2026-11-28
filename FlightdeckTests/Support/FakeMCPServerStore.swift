import Foundation
@testable import Flightdeck

/// MCP Server Definitions: a scriptable, behaving `MCPServerStore` for the
/// registry, spawn and settings suites. Unlike the production
/// `InMemoryMCPServerStore` (a stub at the test-first checkpoint), this
/// fake really stores what it is given, so a red in a suite using it is the
/// registry's or the wiring's, never the fixture's.
///
/// A tombstone and its row change are one operation here, as they are one
/// transaction in the GRDB store. `eventLog` is the same shared log
/// `FakeSecureValueStore` appends to, so a test can assert the ORDER of
/// store and Keychain operations (property SP-M11, fixture X6).
///
/// Values recorded here are synthetic fixture literals, never real
/// secrets.
@MainActor
final class FakeMCPServerStore: MCPServerStore {
    private(set) var rows: [MCPServerRecord] = []
    private(set) var tombstones: Set<String> = []

    private(set) var loadAllCount = 0
    private(set) var insertCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0
    /// Every `update` call's `checkpointWAL` argument, in order.
    private(set) var checkpointRequests: [Bool] = []
    /// Every `update`/`delete` call's `accounts` argument, in order.
    private(set) var tombstonedAccountsPerCall: [[String]] = []

    var loadError: Error?
    var insertError: Error?
    var updateError: Error?
    var deleteError: Error?
    var tombstoneScopeError: Error?

    var eventLog: EnvironmentStoreEventLog?

    init(rows: [MCPServerRecord] = [], eventLog: EnvironmentStoreEventLog? = nil) {
        self.rows = rows
        self.eventLog = eventLog
    }

    /// Setup only: bypasses the counters and the failure scripts.
    func seed(_ record: MCPServerRecord) {
        rows.append(record)
    }

    /// Setup only.
    func seedTombstone(_ account: String) {
        tombstones.insert(account)
    }

    /// Setup only: what an FK cascade would do to a deleted project's rows.
    func cascadeProjectDelete(_ projectID: UUID) {
        rows = rows.compactMap { record in
            guard case .projects(var ids) = record.scope, ids.contains(projectID) else { return record }
            ids.remove(projectID)
            guard !ids.isEmpty else { return nil }
            var kept = record
            kept.scope = .projects(ids)
            return kept
        }
    }

    /// Setup only: what an FK cascade would do to a deleted workstream's rows.
    func cascadeWorkstreamDelete(_ workstreamID: WorkstreamID) {
        rows.removeAll { $0.scope == .workstream(workstreamID) }
    }

    func row(id: UUID) -> MCPServerRecord? {
        rows.first { $0.id == id }
    }

    var totalWrites: Int { insertCount + updateCount + deleteCount }

    func loadAll() throws -> [MCPServerRecord] {
        loadAllCount += 1
        if let loadError { throw loadError }
        return rows
    }

    func insert(_ record: MCPServerRecord) throws {
        insertCount += 1
        eventLog?.record("store.insert")
        if let insertError { throw insertError }
        rows.append(record)
    }

    func update(_ record: MCPServerRecord, tombstoning accounts: [String], checkpointWAL: Bool) throws {
        updateCount += 1
        checkpointRequests.append(checkpointWAL)
        tombstonedAccountsPerCall.append(accounts)
        eventLog?.record("store.update")
        if let updateError { throw updateError }
        guard rows.contains(where: { $0.id == record.id }) else {
            throw FakeEnvironmentStoreError(operation: "update: no such row")
        }
        rows = rows.map { $0.id == record.id ? record : $0 }
        tombstones.formUnion(accounts)
    }

    func delete(id: UUID, tombstoning accounts: [String]) throws {
        deleteCount += 1
        tombstonedAccountsPerCall.append(accounts)
        eventLog?.record("store.delete")
        if let deleteError { throw deleteError }
        rows.removeAll { $0.id == id }
        tombstones.formUnion(accounts)
    }

    func tombstoneSecureAccounts(projectID: UUID) throws {
        eventLog?.record("store.tombstoneProject")
        if let tombstoneScopeError { throw tombstoneScopeError }
        for row in rows where row.scope == .project(projectID) {
            for entry in row.environment + row.headers where entry.isSecure {
                tombstones.insert(entry.id.uuidString.lowercased())
            }
        }
    }

    func tombstoneSecureAccounts(workstreamID: WorkstreamID) throws {
        eventLog?.record("store.tombstoneWorkstream")
        if let tombstoneScopeError { throw tombstoneScopeError }
        for row in rows where row.scope == .workstream(workstreamID) {
            for entry in row.environment + row.headers where entry.isSecure {
                tombstones.insert(entry.id.uuidString.lowercased())
            }
        }
    }

    func loadTombstones() throws -> [String] {
        if let loadError { throw loadError }
        return tombstones.sorted()
    }

    func deleteTombstone(account: String) throws {
        eventLog?.record("store.deleteTombstone")
        tombstones.remove(account)
    }
}

/// Builders shared by the MCP server suites. Every date is a whole second
/// so records round-trip through a database exactly.
enum MCPFixture {
    static let date = Date(timeIntervalSince1970: 1_790_000_000)

    static func stdio(
        _ name: String,
        scope: MCPServerScope = .global,
        command: String = "/bin/echo",
        arguments: [String] = [],
        environment: [MCPServerEntry] = [],
        isEnabled: Bool = true,
        id: UUID = UUID(),
        createdAt: Date = MCPFixture.date
    ) -> MCPServerRecord {
        MCPServerRecord(
            id: id, scope: scope, name: name, transport: .stdio, isEnabled: isEnabled,
            command: command, arguments: arguments, url: nil,
            environment: environment, headers: [], createdAt: createdAt, updatedAt: createdAt
        )
    }

    static func http(
        _ name: String,
        scope: MCPServerScope = .global,
        url: String = "https://x.test/mcp",
        headers: [MCPServerEntry] = [],
        isEnabled: Bool = true,
        id: UUID = UUID()
    ) -> MCPServerRecord {
        MCPServerRecord(
            id: id, scope: scope, name: name, transport: .http, isEnabled: isEnabled,
            command: nil, arguments: [], url: url,
            environment: [], headers: headers, createdAt: date, updatedAt: date
        )
    }

    static func plain(_ kind: MCPEntryKind, _ name: String, _ value: String, ordinal: Int = 0, id: UUID = UUID()) -> MCPServerEntry {
        MCPServerEntry(id: id, kind: kind, ordinal: ordinal, name: name, value: value, isSecure: false, valueBytes: value.utf8.count)
    }

    static func secure(_ kind: MCPEntryKind, _ name: String, valueBytes: Int, ordinal: Int = 0, id: UUID = UUID()) -> MCPServerEntry {
        MCPServerEntry(id: id, kind: kind, ordinal: ordinal, name: name, value: nil, isSecure: true, valueBytes: valueBytes)
    }

    static func entryDraft(_ name: String, _ value: String, isSecure: Bool = false, existing: UUID? = nil) -> MCPServerEntryDraft {
        MCPServerEntryDraft(id: UUID(), existingEntryID: existing, name: name, isSecure: isSecure, value: value)
    }

    static func stdioDraft(
        _ name: String,
        scope: MCPServerScope = .global,
        command: String = "/bin/echo",
        arguments: [String] = [],
        environment: [MCPServerEntryDraft] = [],
        isEnabled: Bool = true
    ) -> MCPServerDraft {
        MCPServerDraft(
            name: name, scope: scope, transport: .stdio, isEnabled: isEnabled,
            command: command, arguments: arguments, url: "",
            environment: environment, headers: []
        )
    }

    static func httpDraft(
        _ name: String,
        scope: MCPServerScope = .global,
        url: String = "https://x.test/mcp",
        headers: [MCPServerEntryDraft] = []
    ) -> MCPServerDraft {
        MCPServerDraft(
            name: name, scope: scope, transport: .http, isEnabled: true,
            command: "", arguments: [], url: url,
            environment: [], headers: headers
        )
    }

    /// The account the plan names for an entry: its id as a lowercase UUID
    /// string (plan section 4.1 item 1), written independently of
    /// `MCPServerRegistry.account(forEntry:)`.
    static func account(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    /// 32,000 `a` characters: the plan section 5.8 argument.
    static let bigArgument = String(repeating: "a", count: 32_000)
}
