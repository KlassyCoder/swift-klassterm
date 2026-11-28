import Foundation
import Testing
@testable import Flightdeck

/// **An unrecognised `pane.cli` value survives a READ and is silently
/// repaired by an ordinary WRITE.**
///
/// `PaneCLIColumnMigrationTests
/// .oneUnrecognisedCliValueDegradesThatRowToClaudeWithoutLosingTheSnapshot`
/// already pins the read half: `loadAll()` degrades `'quux'` to `.claude`
/// in memory and leaves `'quux'` on disk, with the stated reason that "a
/// repair would hide the drift that caused it, and a future build that DOES
/// know `quux` would find it rewritten to `claude`."
///
/// That claim is only true of `loadAll()`. `GRDBWorkstreamStore` mutates
/// panes by fetch-decode-mutate-`update(db)`, and the fetch runs
/// `CLIKind.init(from:)` - the same tolerant decode - so the record the
/// store then writes back carries `.claude` in place of the value it read.
/// `PaneRecord`'s `PersistableRecord` conformance encodes every declared
/// property, so `update(db)` rewrites the WHOLE row, `cli` included. Two
/// call sites do this:
///
/// - `renumberPanes` (`Store/WorkstreamStore.swift:221`), reached from
///   `removePane` and from `movePane`'s source-workstream cleanup, rewrites
///   every surviving pane whose ordinal changed.
/// - `movePane` (`:142`) rewrites the moved pane itself, unconditionally.
///
/// So **closing any pane above a degraded row in the same workstream
/// permanently rewrites that row's `cli`**, and so does moving the degraded
/// pane anywhere. There is no user-visible step, no log line, and no
/// existing test: every other test in this suite either reads or inserts,
/// and neither path re-encodes a row that was already on disk.
///
/// Reached through real SQLite the same way `PaneCLIColumnMigrationTests`
/// reaches it - `FlightdeckDatabase.open` for the schema, the store for the
/// Swift-side operation, and `/usr/bin/sqlite3` for what the column
/// actually holds afterwards, which is the only level at which "the write
/// did not repair" is a statement about anything. A fake store cannot show
/// this defect at all: the defect IS the encode/decode round trip that only
/// the GRDB implementation performs.
///
/// Each test owns its own temp directory, sharing no state with any other
/// suite that opens the test-host-redirected default database path.
@MainActor
@Suite("pane.cli survives ordinary pane operations")
struct PaneCLIPreservationTests {

    // MARK: - Fixtures

    /// One `/usr/bin/sqlite3` invocation keeping exit status and stderr.
    ///
    /// **Shared, async, and off the main thread (2026-09-20 Flaky Suite
    /// Repair, T-6).** This suite used to carry its own copy of the
    /// blocking spawn, following the one-self-contained-harness-per-file
    /// precedent the scan suites set. T-6 retires that copy on purpose: the
    /// guard that keeps a `sqlite3` spawn off the main thread needs exactly
    /// one place where the blocking primitive lives, and a per-file copy is
    /// a per-file place for it to drift back onto the main actor. The spawn
    /// is still the real `/usr/bin/sqlite3`; see `Support/SQLite3CLI.swift`
    /// and `SQLite3CLIOffMainTests`.
    private func sqlite3Run(_ dbPath: String, _ sql: String) async throws -> SQLite3CLI.Run {
        try await SQLite3CLI.run(dbPath, sql)
    }

    private func sqlite3Query(_ dbPath: String, _ sql: String) async throws -> String {
        let run = try await sqlite3Run(dbPath, sql)
        try #require(run.status == 0, "the query was rejected: \(run.stderr)")
        return run.stdout
    }

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-pane-cli-preservation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Tuple rather than a nested struct, matching
    /// `PaneCLIColumnMigrationTests.makePanesWithRawCLIValues`' own return
    /// shape: `GRDBWorkstreamStore` is `@MainActor`, and a nested type
    /// declared inside this suite would not inherit that isolation.
    private func makeDatabase() throws -> (dbURL: URL, store: GRDBWorkstreamStore) {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly, "premise: the database opened writable, so the store operations below really run")
        return (dbURL: dbURL, store: GRDBWorkstreamStore(queue: database.queue))
    }

    @discardableResult
    private func insertPane(
        into store: GRDBWorkstreamStore,
        workstreamID: WorkstreamID,
        name: String,
        ordinal: Int
    ) throws -> PaneID {
        let pane = PaneRecord(
            workstreamId: workstreamID,
            projectId: nil,
            folderPath: "/tmp/flightdeck-cli-preservation-\(name)",
            displayName: name,
            ordinal: ordinal
        )
        try store.insertPane(pane)
        return pane.id
    }

    /// Writes an unrecognised `cli` value straight into the column, which is
    /// the only way to produce one: `CLIKind` has no case for it, so no
    /// Swift path in this app can create this row. The realistic origins are
    /// a hand edit, and a downgrade from a future build that shipped a third
    /// CLI - the case the read-side degradation already exists for.
    private func setRawCLI(_ dbPath: String, paneID: PaneID, to rawValue: String) async throws {
        let escaped = rawValue.replacingOccurrences(of: "'", with: "''")
        let id = paneID.rawValue.uuidString.lowercased()
        let run = try await sqlite3Run(dbPath, "UPDATE pane SET cli = '\(escaped)' WHERE id = '\(id)';")
        try #require(run.status == 0, "setup: writing the raw cli value was rejected: \(run.stderr)")
        try #require(
            try await sqlite3Query(dbPath, "SELECT cli FROM pane WHERE id = '\(id)';") == rawValue,
            "premise: the unrecognised value really is on disk BEFORE the operation under test, so a red below is a repair and not a failed setup"
        )
    }

    private func storedCLI(_ dbPath: String, paneID: PaneID) async throws -> String {
        try await sqlite3Query(dbPath, "SELECT cli FROM pane WHERE id = '\(paneID.rawValue.uuidString.lowercased())';")
    }

    private func storedOrdinal(_ dbPath: String, paneID: PaneID) async throws -> String {
        try await sqlite3Query(dbPath, "SELECT ordinal FROM pane WHERE id = '\(paneID.rawValue.uuidString.lowercased())';")
    }

    private func storedWorkstream(_ dbPath: String, paneID: PaneID) async throws -> String {
        try await sqlite3Query(dbPath, "SELECT workstreamId FROM pane WHERE id = '\(paneID.rawValue.uuidString.lowercased())';")
    }

    // MARK: - removePane -> renumberPanes

    /// **The defect, via the commonest operation there is: closing a pane.**
    ///
    /// Three panes in one workstream at ordinals 0, 1, 2; the middle one
    /// holds an unrecognised `cli`. Closing the FIRST one is an operation
    /// that has nothing to do with the middle one and that the user would
    /// never connect to it - but `removePane` renumbers the survivors, and
    /// renumbering re-encodes each changed row in full.
    ///
    /// The assertion is on the column, not on `loadAll()`: from Swift the
    /// row already reads `.claude` either way, which is exactly why this is
    /// invisible to every existing test.
    ///
    /// Two premises keep the red honest. The value is verified present on
    /// disk before the operation (in `setRawCLI`), so a red cannot be a
    /// failed setup; and the ordinals are asserted to have actually moved
    /// afterwards, so a green cannot come from `renumberPanes` no-opping -
    /// `renumberPanes` only calls `update(db)` for rows whose ordinal
    /// changed, so a fixture where nothing moved would pass while proving
    /// nothing.
    ///
    /// **Production edit that makes this pass** (`Store/WorkstreamStore.swift`,
    /// `renumberPanes`): stop re-encoding the whole record and write only
    /// the column that changed.
    ///
    /// ```diff
    ///  for (index, pane) in panes.enumerated() where pane.ordinal != index {
    /// -    var pane = pane
    /// -    pane.ordinal = index
    /// -    try pane.update(db)
    /// +    try db.execute(sql: "UPDATE pane SET ordinal = ? WHERE id = ?", arguments: [index, pane.id])
    ///  }
    /// ```
    @Test func closingAPaneAboveADegradedRowLeavesThatRowsCliValueOnDisk() async throws {
        let (dbURL, store) = try makeDatabase()
        let dbPath = dbURL.path
        let workstream = try store.createWorkstream(name: "Degraded Row")

        let first = try insertPane(into: store, workstreamID: workstream.id, name: "first", ordinal: 0)
        let degraded = try insertPane(into: store, workstreamID: workstream.id, name: "degraded", ordinal: 1)
        let third = try insertPane(into: store, workstreamID: workstream.id, name: "third", ordinal: 2)
        try await setRawCLI(dbPath, paneID: degraded, to: "quux")
        try #require(try await storedOrdinal(dbPath, paneID: degraded) == "1", "premise: the degraded row starts at ordinal 1, so closing the row above it must move it")

        try store.removePane(id: first)

        // Premise: the operation really did what it is here to do. Without
        // this, `renumberPanes` silently skipping every row would produce a
        // green that means nothing.
        try #require(try await sqlite3Query(dbPath, "SELECT count(*) FROM pane;") == "2", "premise: the close actually removed a row")
        try #require(try await storedOrdinal(dbPath, paneID: degraded) == "0", "premise: renumbering actually ran and moved the degraded row, so it went through update(db)")
        try #require(try await storedOrdinal(dbPath, paneID: third) == "1", "premise: renumbering reached the row below it too")

        #expect(
            try await storedCLI(dbPath, paneID: degraded) == "quux",
            "closing an unrelated pane rewrote a degraded row's cli; the read degraded, and then an ordinary write repaired it permanently"
        )
        // Paired positive: the rows that were never degraded still hold the
        // value they should, so a green above cannot come from the column
        // having stopped being written at all.
        #expect(try await storedCLI(dbPath, paneID: third) == "claude", "an ordinary row lost its cli value")
    }

    // MARK: - movePane

    /// **The same defect through the other write path.** `movePane`
    /// re-encodes the moved record itself, unconditionally - no ordinal
    /// comparison guards it - so moving a degraded pane between workstreams
    /// rewrites its `cli` even when nothing else in the database changes.
    ///
    /// This is a genuinely separate call site from the one above, not a
    /// restatement: `renumberPanes` is a private helper both paths share,
    /// but `pane.update(db)` in `movePane` is its own statement and a fix
    /// applied only to the helper would leave this red.
    ///
    /// Premises: the value is on disk beforehand, and the move is asserted
    /// to have actually happened (the row's `workstreamId` changed), so a
    /// green cannot come from `movePane` taking its `oldWorkstreamID !=
    /// workstreamID` early return.
    ///
    /// **Production edit that makes this pass** (`Store/WorkstreamStore.swift`,
    /// `movePane`): write the two columns the move changes rather than the
    /// whole record.
    ///
    /// ```diff
    /// -    pane.workstreamId = workstreamID
    /// -    pane.ordinal = destinationCount
    /// -    try pane.update(db)
    /// +    try db.execute(
    /// +        sql: "UPDATE pane SET workstreamId = ?, ordinal = ? WHERE id = ?",
    /// +        arguments: [workstreamID, destinationCount, id]
    /// +    )
    /// ```
    @Test func movingADegradedPaneToAnotherWorkstreamLeavesItsCliValueOnDisk() async throws {
        let (dbURL, store) = try makeDatabase()
        let dbPath = dbURL.path
        let source = try store.createWorkstream(name: "Source")
        let destination = try store.createWorkstream(name: "Destination")

        let degraded = try insertPane(into: store, workstreamID: source.id, name: "degraded", ordinal: 0)
        let companion = try insertPane(into: store, workstreamID: source.id, name: "companion", ordinal: 1)
        try await setRawCLI(dbPath, paneID: degraded, to: "quux")

        try store.movePane(id: degraded, toWorkstream: destination.id)

        let destinationID = destination.id.rawValue.uuidString.lowercased()
        try #require(
            try await storedWorkstream(dbPath, paneID: degraded) == destinationID,
            "premise: the move actually happened, so update(db) really ran on this row"
        )

        #expect(
            try await storedCLI(dbPath, paneID: degraded) == "quux",
            "moving a degraded pane between workstreams rewrote its cli; the read degraded, and then an ordinary write repaired it permanently"
        )
        // Paired positive: the pane left behind is intact and was renumbered,
        // so the move did the rest of its job too.
        #expect(try await storedCLI(dbPath, paneID: companion) == "claude", "the pane left behind lost its cli value")
        #expect(try await storedOrdinal(dbPath, paneID: companion) == "0", "the source workstream was not renumbered after the move")
    }

    // MARK: - The read side, restated at the write boundary

    /// **Characterisation pin, green today.** The tolerant read is not what
    /// this suite is changing, and the fix for the write side must not
    /// change it: a degraded row still reads back as `.claude` in memory
    /// and still holds its original bytes on disk after a pure read.
    ///
    /// This exists so that a fix which "solves" the write problem by making
    /// the READ throw, or by making `CLIKind` carry the raw string, is
    /// caught here rather than only by the migration suite.
    ///
    /// Production edit that makes this fail: decode `cli` with
    /// `CLIKind(rawValue:)` directly (throws on `quux`, losing the whole
    /// snapshot), or make `loadAll()` write a repair back.
    @Test func aPureReadStillDegradesInMemoryAndStillLeavesTheBytesOnDisk() async throws {
        let (dbURL, store) = try makeDatabase()
        let dbPath = dbURL.path
        let workstream = try store.createWorkstream(name: "Read Only")
        let degraded = try insertPane(into: store, workstreamID: workstream.id, name: "degraded", ordinal: 0)
        try await setRawCLI(dbPath, paneID: degraded, to: "quux")

        let snapshot = try store.loadAll()

        try #require(snapshot.panes.count == 1, "premise: the unrecognised value did not cost the whole snapshot")
        #expect(snapshot.panes.first?.cli == CLIKind.claude, "the degraded row did not read back as .claude")
        #expect(try await storedCLI(dbPath, paneID: degraded) == "quux", "a pure read rewrote the column")
    }
}
