import CoreGraphics
import Foundation
import SQLite3
import Testing
@testable import Flightdeck

/// Workstream Close slice C, the database half of the closed marker:
/// migration `v9_workstream_closed` (plan section 4.3), which adds
/// `workstream.isClosed INTEGER NOT NULL DEFAULT 0 CHECK (isClosed IN (0, 1)
/// AND (isClosed = 0 OR windowId IS NULL))`.
///
/// **Expected DDL facts are the plan's section 4.3 text**, not read back from
/// `FlightdeckSchema`.
///
/// **Two SQLite engines, deliberately.** `/usr/bin/sqlite3` (through
/// `SQLite3CLI`, the house convention) seeds fixtures and reads what the file
/// says. It embeds its own SQLite: `otool -L /usr/bin/sqlite3` on the dev Mac
/// lists no `libsqlite3`. The app's engine is a different one: GRDB's
/// `GRDBSQLite` module map says `link "sqlite3"`, the system
/// `/usr/lib/libsqlite3.dylib`. U-2 is a question about THAT engine, so
/// every write whose refusal or permission this suite asserts goes through
/// the SDK's `SQLite3` module, in-process, which links the same system
/// library the app's GRDB does. The migration itself runs through the app's
/// own `FlightdeckDatabase.open`. No file here writes `import GRDB` (the
/// test target has no GRDB dependency).
@MainActor
@Suite("v9_workstream_closed: schema (Workstream Close slice C)")
struct WorkstreamClosedMigrationTests {

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-workstream-closed-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func query(_ dbPath: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(dbPath, sql).stdout
    }

    /// `SQLITE_CONSTRAINT_CHECK`, the extended result code for a failed
    /// `CHECK`: `SQLITE_CONSTRAINT (19) | (1 << 8)` = 275, per
    /// https://sqlite.org/rescode.html#constraint_check. Spelled as a number
    /// because the C macro is a compound expression Swift does not import.
    private static let constraintCheckExtendedCode: Int32 = 275

    /// One write through the app's SQLite library, in-process.
    private struct AppEngineWrite {
        let resultCode: Int32
        let extendedCode: Int32
        let changes: Int32
    }

    private enum AppEngineError: Error {
        case openFailed(Int32)
    }

    private static func openAppEngine(_ path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            sqlite3_close_v2(handle)
            throw AppEngineError.openFailed(rc)
        }
        sqlite3_busy_timeout(opened, 5000)
        return opened
    }

    private static func write(_ handle: OpaquePointer, _ sql: String) -> AppEngineWrite {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        return AppEngineWrite(
            resultCode: rc,
            extendedCode: sqlite3_extended_errcode(handle),
            changes: sqlite3_changes(handle)
        )
    }

    private static func appEngineVersion() -> String {
        String(cString: sqlite3_libversion())
    }

    /// **V-1 (settles U-2, row C14's portability).** A v8 database meets a
    /// v9 build. The fixture stops at `v8_display_profile` (premises: no
    /// `isClosed` column, v8 recorded, v9 not recorded) and carries one
    /// window, one workstream hosted by it and one unhosted. The hosted row
    /// is the one that matters: SQLite checks an added column's `CHECK`
    /// against every existing row, and this row carries a non-null
    /// `windowId`, so a `CHECK` evaluated wrongly on it fails the migration
    /// and quarantines the database.
    ///
    /// Then, in the app's own SQLite, the `CHECK` refuses both halves of the
    /// range guard: out of range (`isClosed = 2`), and the combine-past
    /// input (closed and hosted, reached both ways: marking a hosted row
    /// closed, and hosting a closed row with a plain `windowId` write). Each
    /// refusal has its permit: closing an unhosted row succeeds, and hosting
    /// it while clearing `isClosed` in the same statement succeeds.
    ///
    /// Production edit that makes this fail: omit or rename
    /// `v9_workstream_closed`; declare `isClosed` without `NOT NULL`, or
    /// with a default other than 0; drop the `CHECK` (U-2's fallback, which
    /// must then rewrite this test to assert the store refuses instead); or
    /// write a `CHECK` that rejects an existing hosted row (the migration
    /// throws and the database opens read-only with a warning).
    @Test func aV8DatabaseUpgradesWithEveryWorkstreamOpen() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let path = dbURL.path
        try FlightdeckSchema.migrateForTesting(fileURL: dbURL, upTo: "v8_display_profile")

        let windowUUID = UUID()
        let hostedUUID = UUID()
        let freeUUID = UUID()
        let windowID = windowUUID.uuidString.lowercased()
        let hostedID = hostedUUID.uuidString.lowercased()
        let freeID = freeUUID.uuidString.lowercased()
        let seed = try await SQLite3CLI.run(path, """
            INSERT INTO window (id, ordinal, selectedWorkstreamId, createdAt) VALUES ('\(windowID)', 0, NULL, '2026-01-01 00:00:00.000');
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt, windowId, selectedPaneId) VALUES ('\(hostedID)', 'V8 Hosted', 0, 0, '2026-01-01 00:00:00.000', '\(windowID)', NULL);
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt, windowId, selectedPaneId) VALUES ('\(freeID)', 'V8 Free', 1, 0, '2026-01-01 00:00:00.000', NULL, NULL);
            """)
        try #require(seed.status == 0, "setup: the v8-era seed was rejected: \(seed.stderr)")
        try #require(try await query(path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name = 'isClosed';") == "0", "premise: a v8 workstream table has no isClosed column")
        try #require(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v8_display_profile';") == "1", "premise: v8 is applied")
        try #require(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v9_workstream_closed';") == "0", "premise: v9 is not applied yet")
        try #require(try await query(path, "SELECT id || ':' || IFNULL(windowId, 'NULL') FROM workstream ORDER BY ordinal;") == """
            \(hostedID):\(windowID)
            \(freeID):NULL
            """, "premise: one hosted and one unhosted v8-era row, so the added CHECK meets a non-null windowId")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        let engine = Self.appEngineVersion()
        #expect(database.openWarning == nil, "the upgrade quarantined the database on app SQLite \(engine): \(database.openWarning ?? "")")
        #expect(!database.isReadOnly, "the upgraded database opened read-only on app SQLite \(engine)")
        #expect(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v9_workstream_closed';") == "1")
        #expect(try await query(path, "SELECT name || ':' || upper(type) || ':' || \"notnull\" || ':' || IFNULL(dflt_value, 'NULL') FROM pragma_table_info('workstream') WHERE name = 'isClosed';") == "isClosed:INTEGER:1:0")
        #expect(try await query(path, "SELECT id || ':' || IFNULL(windowId, 'NULL') || ':' || isClosed FROM workstream ORDER BY ordinal;") == """
            \(hostedID):\(windowID):0
            \(freeID):NULL:0
            """)

        let snapshot = try GRDBWindowStore(queue: database.queue).loadAll()
        let expectedHosting: [WorkstreamID: WindowID] = [WorkstreamID(hostedUUID): WindowID(windowUUID)]
        #expect(snapshot.hosting == expectedHosting)

        let handle = try Self.openAppEngine(path)
        defer { sqlite3_close_v2(handle) }

        let closeHosted = Self.write(handle, "UPDATE workstream SET isClosed = 1 WHERE id = '\(hostedID)';")
        #expect(closeHosted.resultCode == SQLITE_CONSTRAINT, "app SQLite accepted marking a hosted workstream closed")
        #expect(closeHosted.extendedCode == Self.constraintCheckExtendedCode, "marking a hosted workstream closed failed for a reason other than the CHECK")

        let outOfRange = Self.write(handle, "UPDATE workstream SET isClosed = 2 WHERE id = '\(freeID)';")
        #expect(outOfRange.resultCode == SQLITE_CONSTRAINT, "app SQLite accepted isClosed = 2")
        #expect(outOfRange.extendedCode == Self.constraintCheckExtendedCode, "isClosed = 2 failed for a reason other than the CHECK")

        let closeFree = Self.write(handle, "UPDATE workstream SET isClosed = 1 WHERE id = '\(freeID)';")
        #expect(closeFree.resultCode == SQLITE_OK, "app SQLite refused closing an unhosted workstream")
        #expect(closeFree.changes == 1)
        #expect(try await query(path, "SELECT IFNULL(windowId, 'NULL') || ':' || isClosed FROM workstream WHERE id = '\(freeID)';") == "NULL:1")

        let plainHost = Self.write(handle, "UPDATE workstream SET windowId = '\(windowID)' WHERE id = '\(freeID)';")
        #expect(plainHost.resultCode == SQLITE_CONSTRAINT, "app SQLite accepted hosting a closed workstream without clearing isClosed")
        #expect(plainHost.extendedCode == Self.constraintCheckExtendedCode, "hosting a closed workstream failed for a reason other than the CHECK")
        #expect(try await query(path, "SELECT IFNULL(windowId, 'NULL') || ':' || isClosed FROM workstream WHERE id = '\(freeID)';") == "NULL:1")

        let hostAndReopen = Self.write(handle, "UPDATE workstream SET windowId = '\(windowID)', isClosed = 0 WHERE id = '\(freeID)';")
        #expect(hostAndReopen.resultCode == SQLITE_OK, "app SQLite refused hosting a workstream while clearing isClosed in the same statement")
        #expect(hostAndReopen.changes == 1)

        #expect(try await query(path, "SELECT id || ':' || IFNULL(windowId, 'NULL') || ':' || isClosed FROM workstream ORDER BY ordinal;") == """
            \(hostedID):\(windowID):0
            \(freeID):\(windowID):0
            """)
    }

    // MARK: - The store and the registry over a real file (rows C6, C9, K12)

    private func openFresh() throws -> (FlightdeckDatabase, String) {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly, "premise: a fresh database opens clean and writable")
        return (database, dbURL.path)
    }

    private static func lowered(_ id: WorkstreamID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    private static func lowered(_ id: WindowID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    /// **Row C6, SP-5.** A workstream closed through `WindowRegistry` is
    /// closed after a reload: a new registry over the same queue reads it
    /// closed and hosted nowhere, and the snapshot names exactly it.
    /// Permit in the same body: a second workstream hosted by the same
    /// window stays hosted and open across the reload.
    ///
    /// Production edit that makes this fail: close in memory only (M-C5);
    /// `loadAll` does not select `isClosed`; `load()` ignores the snapshot's
    /// closed set.
    @Test func theClosedMarkerSurvivesAReload() throws {
        let (database, _) = try openFresh()
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let closing = try workstreamStore.createWorkstream(name: "Closing")
        let staying = try workstreamStore.createWorkstream(name: "Staying")
        let registry = WindowRegistry(store: GRDBWindowStore(queue: database.queue))
        registry.load()
        let window = registry.claimWindow()
        registry.host(workstream: closing.id, in: window)
        registry.host(workstream: staying.id, in: window)
        try #require(registry.lastSaveError == nil, "premise: the hosting writes committed")

        let closed = registry.closeWorkstream(closing.id, in: window)
        #expect(closed)
        #expect(registry.lastSaveError == nil)

        let reloaded = WindowRegistry(store: GRDBWindowStore(queue: database.queue))
        reloaded.load()
        #expect(reloaded.isClosed(closing.id))
        #expect(reloaded.window(hosting: closing.id) == nil)
        #expect(!reloaded.isClosed(staying.id))
        #expect(reloaded.window(hosting: staying.id) == window)
        let snapshot = try GRDBWindowStore(queue: database.queue).loadAll()
        #expect(snapshot.closedWorkstreams == [closing.id])
    }

    /// **Row C9, SP-2.** On the real schema, the close write leaves the row
    /// `windowId NULL, isClosed 1`; hosting it again through the registry
    /// commits (no `CHECK` refusal, no `lastSaveError`) and leaves the row
    /// `windowId = window, isClosed 0`, in the same write.
    ///
    /// Production edit that makes this fail: drop the `isClosed = CASE ...`
    /// clause from `GRDBWindowStore.host` (M-C2: the `CHECK` refuses the
    /// write, `lastSaveError` is set, and the row stays closed).
    @Test func hostingAClosedWorkstreamClearsTheMarkerInTheSameWrite() async throws {
        let (database, path) = try openFresh()
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "W")
        let registry = WindowRegistry(store: GRDBWindowStore(queue: database.queue))
        registry.load()
        let window = registry.claimWindow()
        registry.host(workstream: workstream.id, in: window)
        let rowSQL = "SELECT IFNULL(windowId, 'NULL') || ':' || isClosed FROM workstream WHERE id = '\(Self.lowered(workstream.id))';"
        try #require(try await query(path, rowSQL) == "\(Self.lowered(window)):0", "premise: W is hosted and open on disk")

        registry.closeWorkstream(workstream.id, in: window)
        #expect(try await query(path, rowSQL) == "NULL:1")

        registry.host(workstream: workstream.id, in: window)

        #expect(registry.lastSaveError == nil, "hosting a closed workstream failed to commit: \(registry.lastSaveError ?? "")")
        #expect(try await query(path, rowSQL) == "\(Self.lowered(window)):0")
        #expect(!registry.isClosed(workstream.id))
    }

    /// **F1's discipline on the new write (plan section 4.3, "with the
    /// `changesCount == 1` check").** Closing a workstream id with no row
    /// throws `workstreamNotFound`. Permit: closing a real row does not
    /// throw.
    ///
    /// Production edit that makes this fail: drop the `changesCount` check
    /// (an unknown id becomes a silent success).
    @Test func closingAnUnknownWorkstreamThrows() throws {
        let (database, _) = try openFresh()
        let store = GRDBWindowStore(queue: database.queue)
        let bogus = WorkstreamID()
        #expect(throws: WindowStoreError.workstreamNotFound(bogus)) {
            try store.closeWorkstream(bogus)
        }
        let real = try GRDBWorkstreamStore(queue: database.queue).createWorkstream(name: "Real")
        try store.closeWorkstream(real.id)
    }

    /// A workspace through the production init path over `databaseURL`, the
    /// `EnvironmentSpawnWiringTests` recipe: GRDB stores over the file, a
    /// fake port per pane, git scripted with no executable.
    private func makeDatabaseWorkspace(_ databaseURL: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: databaseURL
        )
    }

    /// **Row K12.** Session 1 closes W (a running Claude pane with a minted
    /// session id, and a running shell pane) with confirmation; both
    /// terminations land. Session 2 over the same file: W is closed and
    /// hosted nowhere, the re-adopted window stays empty, both panes
    /// restore `.dormant` with their ids (the Claude pane keeps its session
    /// id), and reopening W shows it with a dormant pane (the rail's
    /// "Resume Workstream").
    ///
    /// Production edit that makes this fail: a stop that deletes rows or
    /// clears the session id; a close that is not persisted.
    @Test func aClosedWorkstreamsPanesRestoreDormantWithTheirIDs() throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let first = try makeDatabaseWorkspace(dbURL)
        try #require(first.database.openWarning == nil && !first.database.isReadOnly, "premise: the database opens clean and writable")
        let window = first.adoptWindow(presented: nil)
        first.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        let workstream = try #require(first.createWorkstream(name: "W"), "premise: the workstream was created").id
        try #require(first.windows.window(hosting: workstream) == window, "premise: the new workstream is hosted by the only window")
        let claude = first.openPane(projectID: nil, folderPath: PerWindowWorkspaceFixture.makeTempDirectory(), displayName: "claude", workstreamID: workstream, select: false)
        let shell = first.openPane(projectID: nil, folderPath: PerWindowWorkspaceFixture.makeTempDirectory(), displayName: "shell", workstreamID: workstream, cli: .shell, select: false)
        try #require(claude.state == .running && shell.state == .running, "premise: both panes run against their fake ports")
        let sessionID = try #require(claude.claudeSessionID, "premise: the Claude pane minted a session id")

        let outcome = first.closeWorkstream(workstream, inWindow: window, stoppingActivePanes: true)
        #expect(outcome == .closed(stoppedPaneCount: 2))
        for session in [claude, shell] {
            let port = try PerWindowWorkspaceFixture.port(for: session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        }

        let second = try makeDatabaseWorkspace(dbURL)
        second.loadPersistedState()

        #expect(second.windows.isClosed(workstream))
        #expect(second.windows.window(hosting: workstream) == nil)
        let restoredClaude = second.sessionForTesting(id: claude.id)
        let restoredShell = second.sessionForTesting(id: shell.id)
        #expect(restoredClaude?.state == .dormant)
        #expect(restoredClaude?.claudeSessionID == sessionID)
        #expect(restoredShell?.state == .dormant)

        let readopted = second.adoptWindow(presented: window)
        #expect(second.windows.hostedWorkstreams(in: readopted).isEmpty, "the re-adopted window resurrected the closed workstream")
        second.showWorkstream(workstream, inWindow: readopted)
        let section = second.railModel(inWindow: readopted).sections.first { candidate in candidate.id == workstream }
        #expect(section?.hasDormantPane == true)
        #expect(section?.paneCount == 2)
    }
}
