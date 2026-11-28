import Foundation
import Testing
@testable import Flightdeck

/// Project Settings Modal, increment 1 (plan section 1, rows I2 and I3):
/// the merge of `mcp-multi-project` into main left two migrations that both
/// carry a `v14_` label, `v14_peer_auto_deliver_default` (main) and
/// `v14_mcp_server_projects` (branch), registered in that order. These
/// rows open each of the two pre-merge database histories through the
/// merged build's real `FlightdeckDatabase.open` and prove both stay
/// writable and keep their data.
///
/// Characterization rows: green on the merged tree by design. Their
/// pre-registered falsifiers (F-I2, F-I3) are what prove them
/// load-bearing.
///
/// **Fixture rule (plan 1.2, test hazard).** No branch-shaped database is
/// ever passed to `FlightdeckSchema.migrateForTesting(fileURL:upTo:)`:
/// GRDB's "already migrated beyond" check is a `fatalError` that kills
/// the test host. The branch shape is built from a full migration and then
/// cut back with `/usr/bin/sqlite3` (through `SQLite3CLI`, off the main
/// thread), with premises proving the cut before the reopen.
@MainActor
@Suite("MCP multi-project merge: both v14 database histories open writable")
struct MCPMultiProjectIntegrationTests {
    /// The branch-era identifier, written literally rather than read back
    /// from `FlightdeckSchema`: it is what a database a branch build opened
    /// actually holds, so it must not follow a production rename.
    private static let branchMCPMigration = "v14_mcp_server_projects"
    private static let mainPeerMigration = "v14_peer_auto_deliver_default"

    private func databaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent("mcp-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func query(_ url: URL, _ sql: String) async throws -> String {
        let result = try await SQLite3CLI.run(url.path, sql)
        try #require(result.status == 0, "SQL query failed: \(result.stderr)")
        return result.stdout
    }

    private func execute(_ url: URL, _ sql: String) async throws {
        let result = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; " + sql)
        try #require(result.status == 0, "SQL fixture write failed: \(result.stderr)")
    }

    private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func migrationCount(_ url: URL, _ identifier: String) async throws -> String {
        try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier = '\(identifier)';")
    }

    private func columnCount(_ url: URL, table: String, column: String) async throws -> String {
        try await query(url, "SELECT count(*) FROM pragma_table_info('\(table)') WHERE name = '\(column)';")
    }

    /// A full migration through the build under test, its
    /// `FlightdeckDatabase` (and so its `DatabaseQueue`) released on return
    /// so the reopen below is the only GRDB connection to the file.
    private func migrateFully(_ url: URL) throws {
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly, "setup: a fresh database opened degraded: \(database.openWarning ?? "")")
    }

    // MARK: - I2: a database a branch build opened

    /// **Row I2.** A branch-shaped database (v1..v13 plus
    /// `v14_mcp_server_projects`, no `v14_peer_auto_deliver_default`, no
    /// `appState.autoDeliverWhenIdleDefault`) carrying a project-scoped
    /// server opens writable under the merged build: no read-only flag, no
    /// warning, main's migration applied exactly once, the branch's never
    /// re-run (its non-idempotent `ADD COLUMN scopeKind` would otherwise
    /// throw and quarantine the file), and the server keeps its membership.
    ///
    /// Fixture: a full migration, then `sqlite3` deletes main's
    /// `grdb_migrations` row, drops its column, and pins the MCP row to the
    /// literal branch identifier, so the shape does not depend on what the
    /// production code calls the migration.
    ///
    /// Production edit that makes this fail (F-I2): rename the migration to
    /// `v15_mcp_server_projects`, with or without `merging:`. The literal
    /// `v14_mcp_server_projects` row is then unknown to the migrator,
    /// `hasBeenSuperseded` is true, and `database.isReadOnly == false`
    /// reddens by value (reads `true`, with the "written by a newer
    /// version" `openWarning`). Also: an unconditional re-run of the MCP
    /// SQL (`openWarning` reads the quarantine note).
    @Test func aBranchShapedDatabaseOpensWritableAndAppliesOnlyMainsMigration() async throws {
        let url = try databaseURL()
        try migrateFully(url)

        let project = try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000001"))
        let server = try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000011"))
        try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(project))','/fixture/\(lower(project))','Alpha','2026-01-01 00:00:00.000');")
        try await execute(url, "BEGIN; INSERT INTO mcpServer(id,projectId,workstreamId,name,transport,isEnabled,command,argumentsJSON,url,createdAt,updatedAt,scopeKind) VALUES('\(lower(server))',NULL,NULL,'x','stdio',1,'/bin/echo','[]',NULL,'2026-01-01 00:00:00.000','2026-01-01 00:00:00.000','projects'); INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(server))','\(lower(project))'); COMMIT;")

        // Cut back to the branch shape.
        try #require(try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier GLOB '*_mcp_server_projects';") == "1", "premise: exactly one MCP multi-project migration row to pin")
        try await execute(url, "UPDATE grdb_migrations SET identifier = '\(Self.branchMCPMigration)' WHERE identifier GLOB '*_mcp_server_projects'; DELETE FROM grdb_migrations WHERE identifier = '\(Self.mainPeerMigration)'; ALTER TABLE appState DROP COLUMN autoDeliverWhenIdleDefault;")

        // Premises: the file is branch-shaped before the reopen.
        try #require(try await migrationCount(url, Self.branchMCPMigration) == "1", "premise: the branch identifier is recorded")
        try #require(try await migrationCount(url, Self.mainPeerMigration) == "0", "premise: main's v14 is not recorded")
        try #require(try await columnCount(url, table: "appState", column: "autoDeliverWhenIdleDefault") == "0", "premise: main's column is gone")
        try #require(try await columnCount(url, table: "mcpServer", column: "scopeKind") == "1", "premise: the branch's column is present")
        try #require(try await query(url, "SELECT serverId || ':' || projectId FROM mcpServerProject;") == "\(lower(server)):\(lower(project))", "premise: the server's membership row is present")

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)

        #expect(database.isReadOnly == false)
        #expect(database.openWarning == nil, "openWarning: \(database.openWarning ?? "")")
        #expect(try await migrationCount(url, Self.mainPeerMigration) == "1")
        #expect(try await migrationCount(url, Self.branchMCPMigration) == "1")
        #expect(try await columnCount(url, table: "mcpServer", column: "scopeKind") == "1")
        #expect(try await columnCount(url, table: "appState", column: "autoDeliverWhenIdleDefault") == "1")
        #expect(try await query(url, "SELECT serverId || ':' || projectId FROM mcpServerProject;") == "\(lower(server)):\(lower(project))")
        let loaded = try GRDBMCPServerStore(queue: database.queue).loadAll()
        let record = try #require(loaded.first { $0.id == server }, "the pre-seeded server is gone after the reopen")
        #expect(record.scope == .projects([project]))
    }

    // MARK: - I3: a database a main build opened

    /// **Row I3.** A main-shaped database (v1..v13 plus
    /// `v14_peer_auto_deliver_default`, built by `migrateForTesting(upTo:)`
    /// on a FRESH file, which is safe because nothing beyond the target has
    /// run) holding a v12-shape singleton project server and
    /// `autoDeliverWhenIdleDefault = 1` opens writable under the merged
    /// build; the server loads as `.projects([A])` with its original server
    /// id and entry ids, and the auto-deliver default keeps its `1`.
    ///
    /// Production edit that makes this fail (F-I3): delete the backfill
    /// `INSERT INTO mcpServerProject (serverId, projectId) SELECT id,
    /// projectId FROM mcpServer WHERE projectId IS NOT NULL;` from the
    /// `v14_mcp_server_projects` SQL. The server then loads as
    /// `.projects([])`, reddening `record.scope == .projects([project])` by
    /// value. Also: any edit that re-IDs entries (the entry-id list
    /// mismatches), or a v14 that rewrites `appState` (the `1` reads `0`).
    @Test func aMainShapedDatabaseBackfillsItsSingletonProjectServer() async throws {
        let url = try databaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: Self.mainPeerMigration)

        try #require(try await migrationCount(url, Self.mainPeerMigration) == "1", "premise: main's v14 is recorded")
        try #require(try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier GLOB '*_mcp_server_projects';") == "0", "premise: no MCP multi-project migration has run")
        try #require(try await columnCount(url, table: "mcpServer", column: "scopeKind") == "0", "premise: the server table is in its v12 shape")

        let project = try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000001"))
        let server = try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000011"))
        let plainEntry = try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000021"))
        let secureEntry = try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000022"))
        try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(project))','/fixture/\(lower(project))','Alpha','2026-01-01 00:00:00.000');")
        try await execute(url, "INSERT INTO mcpServer(id,projectId,workstreamId,name,transport,isEnabled,command,argumentsJSON,url,createdAt,updatedAt) VALUES('\(lower(server))','\(lower(project))',NULL,'x','stdio',1,'/bin/echo','[]',NULL,'2026-01-01 00:00:00.000','2026-01-01 00:00:00.000');")
        try await execute(url, "INSERT INTO mcpServerEntry(id,serverId,kind,ordinal,name,value,isSecure,valueBytes) VALUES('\(lower(plainEntry))','\(lower(server))','env',0,'PLAIN','literal',0,7); INSERT INTO mcpServerEntry(id,serverId,kind,ordinal,name,value,isSecure,valueBytes) VALUES('\(lower(secureEntry))','\(lower(server))','env',1,'TOKEN',NULL,1,9);")
        try await execute(url, "UPDATE appState SET autoDeliverWhenIdleDefault = 1 WHERE id = 1;")
        try #require(try await query(url, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1", "premise: the auto-deliver default was set")
        try #require(try await query(url, "SELECT projectId FROM mcpServer;") == lower(project), "premise: the server is a v12-shape singleton project server")

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)

        #expect(database.isReadOnly == false)
        #expect(database.openWarning == nil, "openWarning: \(database.openWarning ?? "")")
        #expect(try await migrationCount(url, Self.branchMCPMigration) == "1")
        #expect(try await query(url, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1")
        let loaded = try GRDBMCPServerStore(queue: database.queue).loadAll()
        let record = try #require(loaded.first { $0.id == server }, "the singleton server is gone after the upgrade")
        #expect(record.scope == .projects([project]))
        #expect(record.environment.map(\.id) == [plainEntry, secureEntry])
    }
}
