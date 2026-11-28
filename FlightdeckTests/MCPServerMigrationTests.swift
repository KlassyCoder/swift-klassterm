import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, the database half: migration `v12_mcp_server`
/// (fresh create and upgrade from v11), its CHECKs, unique index and
/// cascades, the GRDB store's round trip and per-row tolerant decode, and
/// the R67 byte scan (rows R7, R8, R13, R20, R21, R67, R73; property
/// SP-M1's on-disk half).
///
/// Reached the way `EnvironmentVariableMigrationTests` reaches
/// `v6_environment_variable`: `FlightdeckDatabase.open` for the migration,
/// the app's own store for Swift reads and writes, and `/usr/bin/sqlite3`
/// (through `SQLite3CLI`, off the main thread) for what only the file can
/// say. No file here writes `import GRDB`.
///
/// **Expected DDL facts are the plan's section 5.9 text**, not read back
/// from `FlightdeckSchema`.
@MainActor
@Suite("v12_mcp_server: schema, store, byte scan (MCP Server Definitions)")
struct MCPServerMigrationTests {
    private typealias X = MCPFixture

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-mcp-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func openFresh() throws -> (FlightdeckDatabase, URL) {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        return (try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil), dbURL)
    }

    private func sqlite3(_ path: String, _ sql: String) async throws -> SQLite3CLI.Run {
        try await SQLite3CLI.run(path, sql)
    }

    private func query(_ path: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(path, sql).stdout
    }

    private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func insertProject(_ path: String, id: UUID) async throws {
        let run = try await sqlite3(path, "INSERT INTO project (id, folderPath, displayName, defaultBranch, addedAt) VALUES ('\(lower(id))', '/tmp/flightdeck-mcp-\(lower(id))', 'P', NULL, '2026-01-01 00:00:00.000');")
        try #require(run.status == 0, "setup: project insert rejected: \(run.stderr)")
    }

    private func insertWorkstream(_ path: String, id: UUID) async throws {
        let run = try await sqlite3(path, "INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt) VALUES ('\(lower(id))', 'W', 0, 0, '2026-01-01 00:00:00.000');")
        try #require(run.status == 0, "setup: workstream insert rejected: \(run.stderr)")
    }

    /// Raw server insert. `projectLiteral`/`workstreamLiteral` are SQL
    /// literals (`NULL` or a quoted id).
    private func insertServer(_ path: String, id: UUID = UUID(), projectLiteral: String = "NULL", workstreamLiteral: String = "NULL", name: String, transport: String = "stdio", argumentsJSON: String = "[]") async throws -> SQLite3CLI.Run {
        // Historical schemas retain their original raw shape. Latest fixtures
        // use explicit scopeKind and normalized membership, never projectId.
        let hasScopeKind = try await query(path, "SELECT count(*) FROM pragma_table_info('mcpServer') WHERE name='scopeKind';") == "1"
        if hasScopeKind {
            try #require(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier='v14_mcp_server_projects';") == "1", "v14 required before new-column SQL")
            let kind = workstreamLiteral != "NULL" ? "workstream" : projectLiteral != "NULL" ? "projects" : "global"
            let legacyProject = projectLiteral != "NULL" && workstreamLiteral != "NULL" ? projectLiteral : "NULL"
            let membership = kind == "projects" ? "INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(id))',\(projectLiteral));" : ""
            return try await sqlite3(path, "PRAGMA foreign_keys=ON; BEGIN; INSERT INTO mcpServer (id, projectId, workstreamId, name, transport, isEnabled, command, argumentsJSON, url, createdAt, updatedAt, scopeKind) VALUES ('\(lower(id))', \(legacyProject), \(workstreamLiteral), '\(name)', '\(transport)', 1, '/bin/echo', '\(argumentsJSON)', NULL, '2026-01-01 00:00:00.000', '2026-01-01 00:00:00.000','\(kind)'); \(membership) COMMIT;")
        }
        return try await sqlite3(path, "INSERT INTO mcpServer (id, projectId, workstreamId, name, transport, isEnabled, command, argumentsJSON, url, createdAt, updatedAt) VALUES ('\(lower(id))', \(projectLiteral), \(workstreamLiteral), '\(name)', '\(transport)', 1, '/bin/echo', '\(argumentsJSON)', NULL, '2026-01-01 00:00:00.000', '2026-01-01 00:00:00.000');")
    }

    // MARK: - Fresh create

    /// **Plan 5.9, fresh create.** The three tables exist with the plan's
    /// columns; `v12_mcp_server` is recorded directly after `v11_api_chat`;
    /// both scope keys cascade; the unique index exists.
    ///
    /// Production edit that makes this fail: omit or rename the migration;
    /// make a scope key `SET NULL` (a deleted project's servers would turn
    /// global). Row I1: register `v14_mcp_server_projects` before
    /// `v14_peer_auto_deliver_default` (reddens `peer == v13 + 1` by
    /// value, reading `v13 + 2`), or rename it to
    /// `v15_mcp_server_projects` (its index reads `nil`, not `peer + 1`).
    @Test func aFreshDatabaseHasTheMCPServerTables() async throws {
        let (database, dbURL) = try openFresh()
        #expect(database.openWarning == nil)
        let path = dbURL.path

        #expect(try await query(path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('mcpServer') ORDER BY cid);")
            == "id,projectId,workstreamId,name,transport,isEnabled,command,argumentsJSON,url,createdAt,updatedAt,scopeKind")
        #expect(try await query(path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('mcpServerEntry') ORDER BY cid);")
            == "id,serverId,kind,ordinal,name,value,isSecure,valueBytes")
        #expect(try await query(path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('mcp_secret_tombstone') ORDER BY cid);")
            == "account,createdAt")
        #expect(try await query(path, "SELECT group_concat(\"table\" || ':' || \"from\" || ':' || on_delete, ',') FROM (SELECT * FROM pragma_foreign_key_list('mcpServer') ORDER BY \"from\");")
            == "project:projectId:CASCADE,workstream:workstreamId:CASCADE")
        #expect(try await query(path, "SELECT \"table\" || ':' || \"from\" || ':' || on_delete FROM pragma_foreign_key_list('mcpServerEntry');")
            == "mcpServer:serverId:CASCADE")
        #expect(try await query(path, "SELECT \"unique\" FROM pragma_index_list('mcpServer') WHERE name = 'idx_mcpServer_global_name';") == "1")
        #expect(try await query(path, "SELECT \"unique\" FROM pragma_index_list('mcpServer') WHERE name = 'idx_mcpServer_workstream_name';") == "1")
        #expect(try await query(path, "SELECT count(*) FROM pragma_index_list('mcpServer') WHERE name = 'idx_mcpServer_scope_name';") == "0")

        let migrations = try await query(path, "SELECT identifier FROM grdb_migrations ORDER BY rowid;").split(separator: "\n").map(String.init)
        let v11 = try #require(migrations.firstIndex(of: "v11_api_chat"), "premise: v11_api_chat is recorded")
        #expect(migrations.firstIndex(of: "v12_mcp_server") == v11 + 1)
        // Row I1 (Project Settings Modal plan 1.3): after the merge with
        // main, main's `v14_peer_auto_deliver_default` runs directly after
        // `v13_peer_message`, and the branch-era `v14_mcp_server_projects`
        // runs directly after that, keeping its identifier verbatim.
        let v13 = try #require(migrations.firstIndex(of: "v13_peer_message"), "premise: v13_peer_message is recorded")
        let peer = try #require(migrations.firstIndex(of: "v14_peer_auto_deliver_default"), "premise: main's v14_peer_auto_deliver_default is recorded")
        #expect(peer == v13 + 1)
        #expect(migrations.firstIndex(of: "v14_mcp_server_projects") == peer + 1)
        #expect(try await query(path, "SELECT count(*) FROM pragma_table_info('appState') WHERE name = 'autoDeliverWhenIdleDefault';") == "1")
        try #require(migrations.contains("v14_mcp_server_projects"), "v14 required before relation fixture SQL")
        #expect(try await query(path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('mcpServerProject') ORDER BY cid);") == "serverId,projectId")
        #expect(try await query(path, "SELECT group_concat(\"table\" || ':' || \"from\" || ':' || on_delete, ',') FROM (SELECT * FROM pragma_foreign_key_list('mcpServerProject') ORDER BY \"from\");") == "project:projectId:CASCADE,mcpServer:serverId:CASCADE")
        #expect(try await query(path, "SELECT count(*) FROM pragma_index_list('mcpServerProject') WHERE name='idx_mcpServerProject_project';") == "1")
    }

    /// **R73's safe half: a v11 database upgrades without a quarantine.**
    /// The fixture stops at `v11_api_chat` (premise: no `mcpServer` table)
    /// and carries a project; re-opening adds the tables, keeps the row,
    /// and a server can reference the pre-existing project.
    ///
    /// Production edit that makes this fail: a v12 migration that throws on
    /// an existing database.
    @Test func aV11DatabaseUpgradesWithoutLosingARow() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let path = dbURL.path
        try FlightdeckSchema.migrateForTesting(fileURL: dbURL, upTo: "v11_api_chat")
        let project = UUID()
        try await insertProject(path, id: project)
        try #require(try await query(path, "SELECT count(*) FROM sqlite_master WHERE name = 'mcpServer';") == "0", "premise: a v11 database has no mcpServer table")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(database.openWarning == nil, "the upgrade quarantined the database: \(database.openWarning ?? "")")
        #expect(try await query(path, "SELECT id FROM project;") == lower(project))
        let insert = try await insertServer(path, projectLiteral: "'\(lower(project))'", name: "p")
        #expect(insert.status == 0, "a server for the pre-existing project was rejected: \(insert.stderr)")
    }

    // MARK: - CHECKs and the index

    /// **SP-M1 on disk, plan 5.9 CHECKs.** A secure entry with a value, a
    /// plain entry without one, and a server with both scope keys are each
    /// refused by the table; the matching permits are accepted.
    ///
    /// Production edit that makes this fail: drop either CHECK.
    @Test func theSchemaRejectsAValueOnASecureEntryAndADoubleScope() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path
        let server = UUID()
        let permitServer = try await insertServer(path, id: server, name: "x")
        try #require(permitServer.status == 0, "permit: a global server was rejected: \(permitServer.stderr)")

        func entry(_ name: String, _ valueLiteral: String, _ isSecure: Int) async throws -> SQLite3CLI.Run {
            try await sqlite3(path, "INSERT INTO mcpServerEntry (id, serverId, kind, ordinal, name, value, isSecure, valueBytes) VALUES ('\(lower(UUID()))', '\(lower(server))', 'env', 0, '\(name)', \(valueLiteral), \(isSecure), 1);")
        }
        #expect(try await entry("SECURE_OK", "NULL", 1).status == 0)
        #expect(try await entry("PLAIN_OK", "'v'", 0).status == 0)
        let leaked = try await entry("SECURE_BAD", "'leaked'", 1)
        #expect(leaked.status != 0 && leaked.stderr.contains("CHECK constraint failed"), "stderr: \(leaked.stderr)")
        let empty = try await entry("PLAIN_BAD", "NULL", 0)
        #expect(empty.status != 0 && empty.stderr.contains("CHECK constraint failed"), "stderr: \(empty.stderr)")
        let badKind = try await sqlite3(path, "INSERT INTO mcpServerEntry (id, serverId, kind, ordinal, name, value, isSecure) VALUES ('\(lower(UUID()))', '\(lower(server))', 'cookie', 0, 'C', 'v', 0);")
        #expect(badKind.status != 0)

        let project = UUID()
        let workstream = UUID()
        try await insertProject(path, id: project)
        try await insertWorkstream(path, id: workstream)
        let both = try await insertServer(path, projectLiteral: "'\(lower(project))'", workstreamLiteral: "'\(lower(workstream))'", name: "both")
        #expect(both.status != 0, "double scope was accepted: \(both.stderr)")
    }

    /// **R13's backstop, R15.** `IFNULL` makes global one scope: a second
    /// global `x` is refused, while `x` in a project and `x` in a
    /// workstream are accepted.
    ///
    /// Production edit that makes this fail: index `(projectId,
    /// workstreamId, name)` without `IFNULL`.
    @Test func aDuplicateNameInOneScopeIsRefusedByTheSchema() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path
        let project = UUID()
        let workstream = UUID()
        try await insertProject(path, id: project)
        try await insertWorkstream(path, id: workstream)

        try #require(try await insertServer(path, name: "x").status == 0, "permit: the first global x")
        let second = try await insertServer(path, name: "x")
        #expect(second.status != 0 && second.stderr.contains("UNIQUE constraint failed"), "stderr: \(second.stderr)")
        #expect(try await insertServer(path, projectLiteral: "'\(lower(project))'", name: "x").status == 0)
        #expect(try await insertServer(path, workstreamLiteral: "'\(lower(workstream))'", name: "x").status == 0)
    }

    // MARK: - R7, R8: cascades

    /// **R7, R8 at the schema.** Deleting a project row removes its servers
    /// and their entries; deleting a workstream row likewise; the global
    /// server and its entry survive.
    ///
    /// Production edit that makes this fail: omit `ON DELETE CASCADE` on
    /// either scope key or on `serverId`.
    @Test func deletingAProjectOrWorkstreamCascadesItsServers() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path
        let project = UUID()
        let workstream = UUID()
        try await insertProject(path, id: project)
        try await insertWorkstream(path, id: workstream)
        let projectServer = UUID()
        let workstreamServer = UUID()
        let globalServer = UUID()
        try #require(try await insertServer(path, id: projectServer, projectLiteral: "'\(lower(project))'", name: "p").status == 0, "setup")
        try #require(try await insertServer(path, id: workstreamServer, workstreamLiteral: "'\(lower(workstream))'", name: "w").status == 0, "setup")
        try #require(try await insertServer(path, id: globalServer, name: "g").status == 0, "setup")
        for server in [projectServer, workstreamServer, globalServer] {
            let run = try await sqlite3(path, "INSERT INTO mcpServerEntry (id, serverId, kind, ordinal, name, value, isSecure, valueBytes) VALUES ('\(lower(UUID()))', '\(lower(server))', 'env', 0, 'K', 'v', 0, 1);")
            try #require(run.status == 0, "setup: entry insert rejected: \(run.stderr)")
        }

        let delete = try await sqlite3(path, "PRAGMA foreign_keys = ON; DELETE FROM project WHERE id = '\(lower(project))'; DELETE FROM workstream WHERE id = '\(lower(workstream))';")
        try #require(delete.status == 0, "the deletes failed: \(delete.stderr)")

        #expect(try await query(path, "SELECT name FROM mcpServer;") == "g")
        #expect(try await query(path, "SELECT serverId FROM mcpServerEntry;") == lower(globalServer))
    }

    // MARK: - The store

    /// **Plan 5.9, the store round trip with lowercase text ids.** A
    /// workstream-scoped stdio server with plain and secure env entries and
    /// a project-scoped http server with headers load back equal; ids and
    /// scope keys are lowercase `text` in the file.
    ///
    /// Production edit that makes this fail: default UUID encoding (a
    /// 16-byte blob); lose entry order; or any no-op store method.
    @Test func theStoreRoundTripsWithLowercaseTextIDs() async throws {
        let (database, dbURL) = try openFresh()
        let path = dbURL.path
        let project = UUID()
        let workstream = UUID()
        try await insertProject(path, id: project)
        try await insertWorkstream(path, id: workstream)
        let store = GRDBMCPServerStore(queue: database.queue)
        let stdio = X.stdio("gh", scope: .workstream(WorkstreamID(workstream)), command: "/usr/bin/gh-mcp", arguments: ["--a", "b c", "q\"uote"], environment: [
            X.plain(.environment, "PLAIN", "p", ordinal: 0),
            X.secure(.environment, "TOKEN", valueBytes: 7, ordinal: 1),
        ])
        let http = X.http("h", scope: .project(project), headers: [
            X.plain(.header, "X-Plain", "v", ordinal: 0),
            X.secure(.header, "Authorization", valueBytes: 9, ordinal: 1),
        ])

        try store.insert(stdio)
        try store.insert(http)
        let loaded = try store.loadAll()

        #expect(loaded.first { $0.id == stdio.id } == stdio)
        #expect(loaded.first { $0.id == http.id } == http)
        #expect(try await query(path, "SELECT typeof(id) || ':' || id || ':' || typeof(workstreamId) || ':' || workstreamId FROM mcpServer WHERE name = 'gh';")
            == "text:\(lower(stdio.id)):text:\(lower(workstream))")
        #expect(try await query(path, "SELECT count(*) FROM mcpServerEntry WHERE isSecure = 1 AND value IS NULL;") == "2")
    }

    /// **R20 at the store.** A row with an unknown transport loads as
    /// `.unsupported(raw)` without failing the load, beside a normal row.
    ///
    /// Production edit that makes this fail: decode `transport` with a
    /// throwing `RawRepresentable` init.
    @Test func anUnknownTransportLoadsAsUnsupported() async throws {
        let (database, dbURL) = try openFresh()
        let path = dbURL.path
        try #require(try await insertServer(path, name: "legacy", transport: "sse").status == 0, "setup: the table accepts any transport text (no CHECK, plan 5.9)")
        try #require(try await insertServer(path, name: "ok").status == 0, "setup")

        let loaded = try GRDBMCPServerStore(queue: database.queue).loadAll()

        #expect(loaded.first { $0.name == "legacy" }?.transport == .unsupported("sse"))
        #expect(loaded.first { $0.name == "ok" }?.transport == .stdio)
    }

    /// **R21.** A malformed `argumentsJSON` (here, trailing junk after a
    /// valid array) makes THAT row `.unsupported("unreadable")` and never
    /// fails the batch; the neighbouring row keeps its arguments.
    ///
    /// Production edit that makes this fail: decode the column leniently
    /// (the junk passes); or throw from `loadAll`.
    @Test func aMalformedArgumentsColumnIsPerRow() async throws {
        let (database, dbURL) = try openFresh()
        let path = dbURL.path
        try #require(try await insertServer(path, name: "bad", argumentsJSON: "[\"a\"] x").status == 0, "setup")
        try #require(try await insertServer(path, name: "good", argumentsJSON: "[\"a\",\"b\"]").status == 0, "setup")

        let loaded = try GRDBMCPServerStore(queue: database.queue).loadAll()

        #expect(loaded.count == 2)
        #expect(loaded.first { $0.name == "bad" }?.transport == .unsupported("unreadable"))
        #expect(loaded.first { $0.name == "good" }?.arguments == ["a", "b"])
    }

    /// **Tombstones in one transaction with the delete (SP-M11 at the
    /// store).** `delete(id:tombstoning:)` removes the server and its
    /// entries and records both accounts; `deleteTombstone` clears one.
    ///
    /// Production edit that makes this fail: write the tombstones in a
    /// separate transaction that can be skipped; or a no-op delete.
    @Test func deleteRecordsItsTombstones() async throws {
        let (database, dbURL) = try openFresh()
        let store = GRDBMCPServerStore(queue: database.queue)
        let a = X.secure(.environment, "A", valueBytes: 1)
        let server = X.stdio("x", environment: [a])
        try store.insert(server)

        try store.delete(id: server.id, tombstoning: [X.account(a.id), "other"])

        #expect(try store.loadAll().isEmpty)
        #expect(try store.loadTombstones() == [X.account(a.id), "other"].sorted())
        #expect(try await query(dbURL.path, "SELECT count(*) FROM mcpServerEntry;") == "0")
        try store.deleteTombstone(account: "other")
        #expect(try store.loadTombstones() == [X.account(a.id)])
    }

    // MARK: - R67: no plaintext left after plain -> secure

    private static func secretValue() -> (marker: String, value: String) {
        let marker = "FDMCPSECRET-\(UUID().uuidString)"
        return (marker, marker + "-" + String(repeating: "x", count: 2_000))
    }

    private static func filesContain(_ marker: String, databaseURL: URL) throws -> Bool {
        let needle = Data(marker.utf8)
        for path in [databaseURL.path, databaseURL.path + "-wal"] where FileManager.default.fileExists(atPath: path) {
            if try Data(contentsOf: URL(fileURLWithPath: path)).range(of: needle) != nil { return true }
        }
        return false
    }

    /// Stores a plain entry through `store`, then toggles it secure through
    /// a registry over the same store.
    private func storePlainThenToggleSecure(store: GRDBMCPServerStore, value: String, databaseURL: URL, marker: String) throws {
        let entry = X.plain(.environment, "TOKEN", value)
        let server = X.stdio("x", environment: [entry])
        try store.insert(server)
        try #require(try Self.filesContain(marker, databaseURL: databaseURL), "premise: the plain value is visible to the byte scan before the toggle")
        let registry = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false)
        registry.load()
        let draft = X.stdioDraft("x", environment: [X.entryDraft("TOKEN", value, isSecure: true, existing: entry.id)])
        _ = registry.update(id: server.id, draft: draft)
    }

    /// **R67, SP-M1 on disk.** A plain entry toggled secure through the
    /// registry leaves no copy of its value in `flightdeck.sqlite` or its
    /// WAL. **Positive control first:** the same steps over a database with
    /// `secure_delete = OFF` (the environment suite's test seam, which
    /// migrates fully and therefore includes `v12_mcp_server`) DO leave the
    /// bytes, so the absence below means something. The 2,000-byte tail is
    /// the environment suite's measured requirement.
    ///
    /// Production edit that makes this fail: skip the WAL checkpoint after
    /// a plain-to-secure switch; or keep the value on the row.
    @Test func togglingToSecureLeavesNoCopyInTheDatabaseFiles() throws {
        let controlURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let control = Self.secretValue()
        let controlQueue = try FlightdeckSchema.environmentVariableStoreForTesting(fileURL: controlURL, secureDelete: false).queue
        try storePlainThenToggleSecure(store: GRDBMCPServerStore(queue: controlQueue), value: control.value, databaseURL: controlURL, marker: control.marker)
        try #require(try Self.filesContain(control.marker, databaseURL: controlURL), "positive control: without secure_delete the value's bytes should remain; the scan cannot see a residue, so its absence below proves nothing")

        let (database, dbURL) = try openFresh()
        let secret = Self.secretValue()
        try storePlainThenToggleSecure(store: GRDBMCPServerStore(queue: database.queue), value: secret.value, databaseURL: dbURL, marker: secret.marker)

        #expect(try Self.filesContain(secret.marker, databaseURL: dbURL) == false)
    }
}
