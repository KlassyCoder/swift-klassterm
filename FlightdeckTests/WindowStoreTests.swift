import Foundation
import Testing
@testable import Flightdeck

/// P5.3 `GRDBWindowStore` against a REAL, migrated `flightdeck.sqlite` (via
/// `FlightdeckDatabase.open(fileURL:legacyRegistryURL:)`, exactly like
/// `WorktreeStoreTests`): the `v4_window` table and the two columns it adds
/// to `workstream`, both `ON DELETE SET NULL` foreign keys, the single-
/// transaction hosting move (row C10), the trailing-junk parser row (W20)
/// driven end to end through `WindowRegistry.load()`, and the v3-era
/// launch restore (row C8) through a `PaneWorkspace` built over these real
/// stores.
///
/// Raw on-disk inspection goes through the system `sqlite3` CLI, never
/// GRDB - no file in this suite writes `import GRDB`. Every test uses its
/// OWN temp directory.
///
/// **Row W20's hazard, stated for the implementer:** the fail-closed
/// assertions below require `GRDBWindowStore.loadAll()` to decode the two
/// id columns through a THROWING path (`FetchableRecord`, or a `try
/// row.decode`), never a non-throwing `Row` subscript, which traps on a
/// value that does not convert. Under a trapping implementation these
/// tests crash the host rather than fail - a loud red, not a silent green.
@MainActor
@Suite("WindowStore (P5.3)")
struct WindowStoreTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-window-store-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct Opened {
        let database: FlightdeckDatabase
        let windows: GRDBWindowStore
        let workstreams: GRDBWorkstreamStore
        let dbPath: String
    }

    private func open() throws -> Opened {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        return Opened(database: database, windows: GRDBWindowStore(queue: database.queue), workstreams: GRDBWorkstreamStore(queue: database.queue), dbPath: dbURL.path)
    }

    private func sqlite3Query(_ dbPath: String, _ sql: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [dbPath, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.window-store-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    // MARK: - createWindow / loadAll

    /// `createWindow()` takes the current row count as its ordinal, and
    /// `loadAll()` orders by `(ordinal, id)` regardless of insertion order.
    /// The out-of-order row is inserted by raw SQL (ordinal 7 first) so
    /// the ordering assertion cannot pass on insertion order. Production
    /// edit that makes it fail: `ORDER BY createdAt`; ordinal computed as
    /// anything but the row count.
    @Test func createWindowTakesTheRowCountAsOrdinalAndLoadAllOrdersByOrdinal() throws {
        let opened = try open()
        let lateID = UUID().uuidString.lowercased()
        _ = try sqlite3Query(opened.dbPath, "INSERT INTO window (id, ordinal, selectedWorkstreamId, createdAt) VALUES ('\(lateID)', 7, NULL, '2026-01-01T00:00:00.000Z');")
        try #require(try sqlite3Query(opened.dbPath, "SELECT count(*) FROM window;") == "1", "premise: the raw insert landed")

        let created = try opened.windows.createWindow()

        // One row existed at insert time, so the ordinal is 1 - below the
        // raw row's 7, so ordinal order is [created, raw] while insertion
        // order is [raw, created].
        #expect(created.ordinal == 1)
        let snapshot = try opened.windows.loadAll()
        #expect(snapshot.windows.map(\.ordinal) == [1, 7])
        #expect(snapshot.windows.first?.id == created.id)
        #expect(snapshot.windows.last?.id.rawValue.uuidString.lowercased() == lateID)
        #expect(snapshot.hosting.isEmpty)
        #expect(snapshot.selectedPaneByWorkstream.isEmpty)
    }

    // MARK: - Row C10: two hosts in one turn, one hosting row

    /// **Row C10, the race fixture (plan section 8).** Two sequential
    /// `host` calls for one workstream in ONE turn against the real store,
    /// then `loadAll()`: exactly one hosting, naming B. A fake cannot reach
    /// this - the property is that `host` writes the one `workstream
    /// .windowId` column inside a single transaction, and a fake has no
    /// transactions. Production edit that makes it fail: a `window_workstream`
    /// join table with INSERTs (two rows, `hosting[w]` ambiguous or the
    /// first).
    @Test func hostingTwiceInOneTurnLeavesExactlyOneHostingNamingTheLastWindow() throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        let b = try opened.windows.createWindow()

        try opened.windows.host(workstream: w.id, in: a.id)
        try opened.windows.host(workstream: w.id, in: b.id)

        let snapshot = try opened.windows.loadAll()
        #expect(snapshot.hosting == [w.id: b.id])
        #expect(try sqlite3Query(opened.dbPath, "SELECT windowId FROM workstream WHERE id = '\(w.id.rawValue.uuidString.lowercased())';") == b.id.rawValue.uuidString.lowercased())
    }

    /// `host(workstream:in: nil)` nulls the column; a host for a workstream
    /// row that does not exist THROWS rather than silently matching zero
    /// rows (F1's discipline); a host into a window row that does not
    /// exist is refused by the foreign key. Production edit that makes it
    /// fail: drop the `changesCount == 1` check (the unknown workstream
    /// call returns normally).
    @Test func hostingNilUnhostsAndAnUnknownWorkstreamOrWindowThrows() throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        try opened.windows.host(workstream: w.id, in: a.id)
        try #require(try opened.windows.loadAll().hosting[w.id] == a.id, "premise: the host took")

        try opened.windows.host(workstream: w.id, in: nil)
        #expect(try opened.windows.loadAll().hosting[w.id] == nil)

        #expect(throws: (any Error).self) {
            try opened.windows.host(workstream: WorkstreamID(), in: a.id)
        }
        #expect(throws: (any Error).self) {
            try opened.windows.host(workstream: w.id, in: WindowID())
        }
    }

    // MARK: - Both foreign keys cascade to NULL

    /// `workstream.windowId REFERENCES window(id) ON DELETE SET NULL`:
    /// deleting the window row unhosts the workstream; the workstream row
    /// itself survives. Production edit that makes it fail: `ON DELETE
    /// CASCADE` (the workstream row is gone); no `REFERENCES` clause (the
    /// hosting survives naming a row that no longer exists).
    @Test func deletingAWindowRowUnhostsItsWorkstreamsAndKeepsThem() throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        try opened.windows.host(workstream: w.id, in: a.id)
        try #require(try opened.windows.loadAll().hosting[w.id] == a.id)

        try opened.windows.deleteWindow(id: a.id)

        let snapshot = try opened.windows.loadAll()
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.hosting.isEmpty, "the hosting survived the window row it named")
        #expect(try opened.workstreams.loadAll().workstreams.map(\.id) == [w.id], "deleting a window deleted a workstream")
    }

    /// `workstream.selectedPaneId REFERENCES pane(id) ON DELETE SET NULL`:
    /// removing the remembered pane's row forgets the memory; another
    /// workstream's memory is untouched. Also the round trip itself.
    /// Production edit that makes it fail: no `REFERENCES` clause (the
    /// memory names a pane row that is gone); `ON DELETE CASCADE` (the
    /// workstream row is gone).
    @Test func removingTheRememberedPaneRowForgetsThatWorkstreamsMemoryOnly() throws {
        let opened = try open()
        let w1 = try opened.workstreams.createWorkstream(name: "One")
        let w2 = try opened.workstreams.createWorkstream(name: "Two")
        let p1 = PaneRecord(workstreamId: w1.id, projectId: nil, folderPath: "/tmp/flightdeck-window-store-p1", displayName: "P1", ordinal: 0)
        let p2 = PaneRecord(workstreamId: w2.id, projectId: nil, folderPath: "/tmp/flightdeck-window-store-p2", displayName: "P2", ordinal: 0)
        try opened.workstreams.insertPane(p1)
        try opened.workstreams.insertPane(p2)
        try opened.windows.setSelectedPane(inWorkstream: w1.id, to: p1.id)
        try opened.windows.setSelectedPane(inWorkstream: w2.id, to: p2.id)
        try #require(try opened.windows.loadAll().selectedPaneByWorkstream == [w1.id: p1.id, w2.id: p2.id], "premise: both memories round-tripped")

        try opened.workstreams.removePane(id: p1.id)

        let snapshot = try opened.windows.loadAll()
        #expect(snapshot.selectedPaneByWorkstream == [w2.id: p2.id])
        #expect(try opened.workstreams.loadAll().workstreams.count == 2)

        try opened.windows.setSelectedPane(inWorkstream: w2.id, to: nil)
        #expect(try opened.windows.loadAll().selectedPaneByWorkstream.isEmpty)
    }

    /// Deleting a WORKSTREAM row takes its hosting and its memory with it
    /// (both live on that row); the window row it was hosted in survives -
    /// row C2's persistence half. Production edit that makes it fail: a
    /// hosting side table without `ON DELETE CASCADE` from `workstream`.
    @Test func deletingAWorkstreamRowTakesItsHostingWithItAndKeepsTheWindow() throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        try opened.windows.host(workstream: w.id, in: a.id)
        try #require(try opened.windows.loadAll().hosting[w.id] == a.id)

        try opened.workstreams.deleteWorkstream(id: w.id)

        let snapshot = try opened.windows.loadAll()
        #expect(snapshot.hosting.isEmpty)
        #expect(snapshot.windows.map(\.id) == [a.id])
    }

    /// `setSelectedWorkstream(windowID:to:)` round-trips, and throws for a
    /// window row that does not exist (F1). Production edit that makes it
    /// fail: drop the `changesCount == 1` check.
    @Test func setSelectedWorkstreamRoundTripsAndThrowsForAnUnknownWindow() throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        try #require(try opened.windows.loadAll().windows.first?.selectedWorkstreamId == nil)

        try opened.windows.setSelectedWorkstream(windowID: a.id, to: w.id)
        #expect(try opened.windows.loadAll().windows.first?.selectedWorkstreamId == w.id)

        #expect(throws: (any Error).self) {
            try opened.windows.setSelectedWorkstream(windowID: WindowID(), to: w.id)
        }
    }

    // MARK: - Row W20: trailing junk in either id column fails closed

    /// **Row W20, parser 1, the `workstream.windowId` column.** Junk written
    /// by raw SQL (the CLI has foreign keys OFF, which is exactly how junk
    /// gets in) makes `WindowRegistry.load()` fail closed: empty lists,
    /// `loadFailure` set, `isReadOnly` true - matching `WorkstreamRegistry
    /// .load()`. The positive control (a valid lowercase uuid loads and
    /// hosts) runs first in the same body so a registry that ALWAYS fails
    /// cannot pass. Production edit that makes it fail: decode junk to
    /// `nil` and keep going (`isReadOnly` stays false, `windows` non-empty);
    /// or `UUID(uuidString: String(text.prefix(36)))`, which truncates the
    /// `" trailing"` and `"x"` cases into a valid id.
    @Test(arguments: [" trailing", "x", "", "not-a-uuid"])
    func junkInWorkstreamWindowIdFailsTheRegistryClosed(junkSuffix: String) throws {
        let opened = try open()
        let w = try opened.workstreams.createWorkstream(name: "W")
        let a = try opened.windows.createWindow()
        try opened.windows.host(workstream: w.id, in: a.id)
        let control = WindowRegistry(store: opened.windows)
        control.load()
        try #require(control.hosting[w.id] == a.id, "premise: a valid id loads and hosts")
        try #require(!control.isReadOnly)

        // `""` and `"not-a-uuid"` are whole-value cases, not suffixes.
        let junk = junkSuffix == "" || junkSuffix == "not-a-uuid" ? junkSuffix : a.id.rawValue.uuidString.lowercased() + junkSuffix
        _ = try sqlite3Query(opened.dbPath, "UPDATE workstream SET windowId = '\(junk)' WHERE id = '\(w.id.rawValue.uuidString.lowercased())';")
        try #require(try sqlite3Query(opened.dbPath, "SELECT windowId FROM workstream;") == junk, "premise: the junk landed on disk")

        let registry = WindowRegistry(store: opened.windows)
        registry.load()

        #expect(registry.isReadOnly, "junk in workstream.windowId did not fail the registry closed")
        #expect(registry.loadFailure != nil)
        #expect(registry.windows.isEmpty)
        #expect(registry.hosting.isEmpty)
    }

    /// **Row W20, parser 1, the `window.id` column.** Same shape, junk in
    /// the primary key itself. Production edit that makes it fail: skip
    /// rows that do not decode instead of failing the load (`isReadOnly`
    /// stays false).
    @Test(arguments: [" trailing", "x", "not-a-uuid"])
    func junkInWindowIdFailsTheRegistryClosed(junkSuffix: String) throws {
        let opened = try open()
        let a = try opened.windows.createWindow()
        let control = WindowRegistry(store: opened.windows)
        control.load()
        try #require(control.windows.map(\.id) == [a.id], "premise: a valid id loads")

        let junk = junkSuffix == "not-a-uuid" ? junkSuffix : UUID().uuidString.lowercased() + junkSuffix
        _ = try sqlite3Query(opened.dbPath, "INSERT INTO window (id, ordinal, selectedWorkstreamId, createdAt) VALUES ('\(junk)', 1, NULL, '2026-01-01T00:00:00.000Z');")
        try #require(try sqlite3Query(opened.dbPath, "SELECT count(*) FROM window;") == "2", "premise: the junk row landed on disk")

        let registry = WindowRegistry(store: opened.windows)
        registry.load()

        #expect(registry.isReadOnly, "junk in window.id did not fail the registry closed")
        #expect(registry.loadFailure != nil)
        #expect(registry.windows.isEmpty)
    }

    // MARK: - Row C8: a v3-era database restores with nothing hosted, then the launch window hosts exactly one

    /// **Row C8.** A database written before `v4_window` (two workstreams,
    /// no `windowId`/`selectedPaneId` column yet) migrates with every
    /// workstream reading `windowId == nil` - no backfill, no default
    /// window - and a `PaneWorkspace` built over these REAL stores, after
    /// `bootstrap()`, adopts its launch window and hosts exactly ONE
    /// workstream in it: `reopenTarget()`'s first-by-ordinal pick, persisted
    /// through the real store. A NULL-windowed workstream is "not shown",
    /// a legitimate state, so the other one stays unhosted. Production
    /// edit that makes it fail: backfill every NULL `windowId` to a default
    /// window in the migration (`hosting.count` reads 2 before any adoption);
    /// host every unhosted workstream at adoption (reads 2 after).
    @Test func aV3EraDatabaseRestoresUnhostedAndTheLaunchWindowHostsExactlyOne() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let v3Store = try FlightdeckSchema.workstreamStoreForTestingAtV3(fileURL: dbURL)
        let first = try v3Store.createWorkstream(name: "First")
        let second = try v3Store.createWorkstream(name: "Second")
        try #require(try v3Store.loadAll().workstreams.map(\.id) == [first.id, second.id])
        try #require(try sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name IN ('windowId', 'selectedPaneId');") == "0", "premise: the v3-era table has neither column yet")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let windowStore = GRDBWindowStore(queue: database.queue)
        let migrated = try windowStore.loadAll()
        #expect(migrated.windows.isEmpty)
        #expect(migrated.hosting.isEmpty, "a pre-P5.3 workstream was auto-hosted by the migration")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM workstream WHERE windowId IS NULL AND selectedPaneId IS NULL;") == "2")

        let workspace = PaneWorkspace(
            registryStore: GRDBProjectRegistryStore(queue: database.queue),
            workstreamStore: GRDBWorkstreamStore(queue: database.queue),
            portFactory: { FakeChildProcessPort() },
            locator: try Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: true,
            windowStore: windowStore
        )
        workspace.bootstrap()
        try #require(workspace.workstreams.workstreams.map(\.id) == [first.id, second.id], "premise: bootstrap restored both workstreams")

        let launch = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.hostedWorkstreams(in: launch) == [first.id])
        #expect(workspace.windows.window(hosting: second.id) == nil, "the launch window hosted more than the reopen target's pick")
        let persisted = try windowStore.loadAll()
        #expect(persisted.windows.map(\.id) == [launch])
        #expect(persisted.hosting == [first.id: launch])
    }
}
