import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 5, the database half of session names: migration
/// `v7_pane_session_title` (`ALTER TABLE pane ADD COLUMN sessionTitle
/// TEXT;`, plan section 4.5), fresh and upgraded from a v6 database, and the
/// GRDB store's `updatePaneSessionTitle` round trip (row N14's persistence).
///
/// Reached the way `EnvironmentVariableMigrationTests` reaches `v6`:
/// `FlightdeckDatabase.open` for the migration, the app's own store for
/// Swift-side reads and writes, and `/usr/bin/sqlite3` for what only the
/// file can say. No file here writes `import GRDB`. Every test uses its own
/// temp directory.
///
/// **Expected DDL facts are the plan's section 4.5 text** (a nullable TEXT
/// column, no default), not read back from `FlightdeckSchema`.
@MainActor
@Suite("v7_pane_session_title: schema and store (Pane Actions slice 5)")
struct PaneSessionTitleMigrationTests {

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-session-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func query(_ dbPath: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(dbPath, sql).stdout
    }

    /// **The migration exists, is named as the brief requires, and adds a
    /// nullable TEXT `sessionTitle` to `pane` with no default.** It is
    /// recorded after `v6_environment_variable`, in registration order.
    ///
    /// Production edit that makes this fail: omit or rename the migration;
    /// declare the column `NOT NULL` or give it a default (a default would
    /// show a fabricated name on every pre-existing pane).
    @Test func aFreshDatabaseHasThePaneSessionTitleColumn() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        #expect(database.openWarning == nil)
        let path = dbURL.path

        #expect(try await query(path, "SELECT name || ':' || upper(type) || ':' || \"notnull\" || ':' || IFNULL(dflt_value, 'NULL') FROM pragma_table_info('pane') WHERE name = 'sessionTitle';") == "sessionTitle:TEXT:0:NULL")

        let migrations = try await query(path, "SELECT identifier FROM grdb_migrations ORDER BY rowid;")
            .split(separator: "\n").map(String.init)
        #expect(Array(migrations.prefix(8)) == [
            "v1", "v1_import_legacy_json", "v2_worktree", "v3_worktree_disk_cleanup", "v4_window", "v5_pane_cli", "v6_environment_variable", "v7_pane_session_title",
        ])
    }

    /// **A v6 database meets a v7 build.** The fixture stops at
    /// `v6_environment_variable` (premises: no `sessionTitle` column, v6
    /// recorded) and carries a Claude pane with a stored session id and a
    /// shell pane. The re-open adds the column without a quarantine, every
    /// row keeps its id, session id and CLI, and every pre-existing pane
    /// reads `sessionTitle` as NULL, in the file and through the store.
    ///
    /// Production edit that makes this fail: a v7 that throws on an existing
    /// database (for example, one that rebuilds `pane` and trips the partial
    /// unique index); or one that backfills a title.
    @Test func aV6DatabaseUpgradesWithoutLosingAPaneOrItsSessionID() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let path = dbURL.path
        try FlightdeckSchema.migrateForTesting(fileURL: dbURL, upTo: "v6_environment_variable")

        let workstreamID = UUID().uuidString.lowercased()
        let claudePaneID = UUID().uuidString.lowercased()
        let shellPaneID = UUID().uuidString.lowercased()
        let sessionID = "00000002-abcd-4000-8000-000000000002"
        let seed = try await SQLite3CLI.run(path, """
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt) VALUES ('\(workstreamID)', 'V6 Workstream', 0, 0, '2026-01-01 00:00:00.000');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli) VALUES ('\(claudePaneID)', '\(workstreamID)', NULL, '/tmp/flightdeck-v6-era', 'V6 Claude', '\(sessionID)', 0, '2026-01-01 00:00:00.000', 'claude');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli) VALUES ('\(shellPaneID)', '\(workstreamID)', NULL, '/tmp/flightdeck-v6-era', 'V6 Terminal', NULL, 1, '2026-01-01 00:00:00.000', 'shell');
            """)
        try #require(seed.status == 0, "setup: the v6-era seed was rejected: \(seed.stderr)")
        try #require(try await query(path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'sessionTitle';") == "0", "premise: a v6 pane table has no sessionTitle column")
        try #require(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v6_environment_variable';") == "1", "premise: v6 is applied")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(database.openWarning == nil, "the upgrade quarantined the database: \(database.openWarning ?? "")")
        #expect(!database.isReadOnly)
        #expect(try await query(path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'sessionTitle';") == "1")
        #expect(try await query(path, "SELECT id || ':' || IFNULL(claudeSessionId, 'NULL') || ':' || cli || ':' || IFNULL(sessionTitle, 'NULL') FROM pane ORDER BY ordinal;") == """
            \(claudePaneID):\(sessionID):claude:NULL
            \(shellPaneID):NULL:shell:NULL
            """)

        let panes = try GRDBWorkstreamStore(queue: database.queue).loadAll().panes
        #expect(panes.count == 2)
        #expect(panes.allSatisfy { $0.sessionTitle == nil })
        let claudeIDs = panes.compactMap { $0.claudeSessionId?.uuidString.lowercased() }
        #expect(claudeIDs == [sessionID])
    }

    /// **Row N14's persistence.** `updatePaneSessionTitle` writes the title
    /// as TEXT on exactly that pane, and `loadAll` reads it back into
    /// `PaneRecord.sessionTitle`; the neighbouring pane is untouched.
    ///
    /// Production edit that makes this fail: write nothing; write every row
    /// (a missing `WHERE id = ?`); or leave `PaneRecord.sessionTitle` out of
    /// decoding.
    @Test func theSessionTitleRoundTripsThroughTheStore() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Titles")
        let titled = PaneID()
        let untouched = PaneID()
        try store.insertPane(PaneRecord(id: titled, workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-title-a", displayName: "A", ordinal: 0))
        try store.insertPane(PaneRecord(id: untouched, workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-title-b", displayName: "B", ordinal: 1))

        try store.updatePaneSessionTitle(id: titled, to: "Flight Deck Worker")

        let panes = try store.loadAll().panes
        #expect(panes.first(where: { $0.id == titled })?.sessionTitle == "Flight Deck Worker")
        #expect(panes.first(where: { $0.id == untouched })?.sessionTitle == nil)
        #expect(try await query(dbURL.path, "SELECT typeof(sessionTitle) || ':' || sessionTitle FROM pane WHERE id = '\(titled.rawValue.uuidString.lowercased())';") == "text:Flight Deck Worker")
    }
}
