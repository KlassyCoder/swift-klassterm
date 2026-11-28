import Foundation
import Testing
@testable import Flightdeck

/// `GRDBWorktreeStore` against a REAL, migrated `flightdeck.sqlite` (via
/// `FlightdeckDatabase.open(fileURL:legacyRegistryURL:)`, exactly like
/// `FlightdeckSchemaTests`) - the `worktree` table's own `ON DELETE SET
/// NULL`, its UNIQUE path index, and R3's "TEXT, never BLOB or JSON" id
/// storage discipline. `WorktreeRegistry`'s in-memory mutation behaviour is
/// not this file's job (mirroring how `WorkstreamRegistryTests` versus
/// `FlightdeckSchemaTests` already split that) - `InMemoryWorktreeStore` is
/// exercised indirectly through `WorktreeReconcilerTests`/
/// `WorktreeTeardownCoordinatorTests` instead.
///
/// Every test uses its OWN temp directory, so nothing here shares state with
/// any other suite that opens the real test-host-redirected default
/// database path.
@MainActor
@Suite("WorktreeStore")
struct WorktreeStoreTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-store-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore() throws -> (store: GRDBWorktreeStore, dbPath: String) {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        return (GRDBWorktreeStore(queue: database.queue), dbURL.path)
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

    private func makeRecord(worktreePath: String = "/tmp/flightdeck-worktree-store-tests/worktree-\(UUID().uuidString)") -> WorktreeRecord {
        WorktreeRecord(repoPath: "/tmp/flightdeck-worktree-store-tests/repo", worktreePath: worktreePath, branch: "feature")
    }

    // MARK: - insert / loadAll

    @Test func insertThenLoadAllRoundTripsEveryField() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()

        try store.insert(record)
        let loaded = try store.loadAll()

        #expect(loaded.count == 1)
        #expect(loaded.first?.id == record.id)
        #expect(loaded.first?.repoPath == record.repoPath)
        #expect(loaded.first?.worktreePath == record.worktreePath)
        #expect(loaded.first?.branch == record.branch)
        #expect(loaded.first?.state == .creating)
        #expect(loaded.first?.paneId == nil)
    }

    /// D1: the `worktree` row's schema-level shape - inserted with
    /// `paneId` NULL, `.creating` state, before any pane exists at all
    /// (recovery matrix row 10).
    @Test func aFreshlyInsertedRowHasNoPaneAndIsInCreatingState() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()

        try store.insert(record)

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.paneId == nil)
        #expect(loaded.state == .creating)
    }

    // MARK: - UNIQUE worktreePath index (recovery matrix row 18)

    /// Row 18: "Two worktree rows for one path | Impossible: `idx_worktree_path`
    /// UNIQUE. Duplicate create fails the insert before any git call."
    /// Falsifying edit: delete `CREATE UNIQUE INDEX idx_worktree_path` from
    /// `FlightdeckSchema.swift`'s `v2_worktree` migration - this test would
    /// then observe TWO rows for the identical path instead of a thrown
    /// error on the second insert.
    @Test func aSecondInsertForTheSameWorktreePathThrows() throws {
        let (store, _) = try makeStore()
        let sharedPath = "/tmp/flightdeck-worktree-store-tests/shared-\(UUID().uuidString)"
        try store.insert(makeRecord(worktreePath: sharedPath))

        var threw = false
        do {
            try store.insert(makeRecord(worktreePath: sharedPath))
        } catch {
            threw = true
        }

        #expect(threw, "expected the UNIQUE worktreePath index to refuse a second row for the same path")
        #expect(try store.loadAll().count == 1)
    }

    // MARK: - attach

    /// **Bug found and fixed while writing this test**: the original
    /// version attached a freshly-minted, never-inserted `PaneID()` with no
    /// corresponding row in `pane` at all - which throws "FOREIGN KEY
    /// constraint failed" against the real schema's `paneId TEXT REFERENCES
    /// pane(id)` column (`foreignKeysEnabled` is on by default per
    /// `FlightdeckDatabase.makeConfiguration()`), not the success this test
    /// claims to prove. `attach(worktreeID:paneID:)` requires a REAL,
    /// already-persisted pane row, exactly like production always provides
    /// one (attach only ever runs after `openPane` has produced a live
    /// pane).
    @Test func attachSetsPaneIdOnTheTargetedRow() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let worktreeStore = GRDBWorktreeStore(queue: database.queue)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "Attach Test Workstream")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-worktree-store-tests-attach", displayName: "Pane", ordinal: 0)
        try workstreamStore.insertPane(pane)

        let record = makeRecord()
        try worktreeStore.insert(record)

        try worktreeStore.attach(worktreeID: record.id, paneID: pane.id)

        let loaded = try #require(try worktreeStore.loadAll().first)
        #expect(loaded.paneId == pane.id)
    }

    @Test func attachThrowsForAnUnknownWorktreeID() throws {
        let (store, _) = try makeStore()
        var threw = false
        do {
            try store.attach(worktreeID: WorktreeID(), paneID: PaneID())
        } catch WorktreeStoreError.notFound {
            threw = true
        }
        #expect(threw)
    }

    // MARK: - D1: paneId ON DELETE SET NULL, never CASCADE

    /// **D1's own named enforcement point.** The worktree row must OUTLIVE a
    /// deleted pane row, with `paneId` set back to NULL - never
    /// cascade-deleted along with the pane. Drives this through a REAL
    /// `pane` row (via `GRDBWorkstreamStore`) and a real delete THROUGH
    /// GRDB's own connection (`WorkstreamStore.removePane`), not a
    /// hand-simulated flag flip, so this proves the actual foreign key
    /// constraint declared in `FlightdeckSchema.swift`'s `v2_worktree`
    /// migration (`paneId TEXT REFERENCES pane(id) ON DELETE SET NULL`).
    /// Falsifying edit: change that column's foreign key to `ON DELETE
    /// CASCADE` - the worktree row would then be deleted along with the
    /// pane, and `loadAll()` below would return zero rows instead of one
    /// with `paneId == nil`.
    ///
    /// **Bug found and fixed while writing this test**: the original
    /// version deleted the pane row via the `sqlite3` COMMAND-LINE TOOL
    /// (`sqlite3Query`), a SEPARATE connection to the same file with its
    /// own default `PRAGMA foreign_keys` setting (OFF, per SQLite's own
    /// default) - independent of `FlightdeckDatabase.makeConfiguration()`'s
    /// `foreignKeysEnabled = true`, which only applies to CONNECTIONS
    /// OPENED THROUGH IT. A `DELETE` issued by a connection with foreign
    /// keys OFF does not fire `ON DELETE SET NULL` at all, so the row was
    /// actually deleted but `worktree.paneId` was left DANGLING, pointing
    /// at a pane that no longer existed - the opposite of what this test
    /// claims to prove, and it only read back correctly-nulled data by
    /// accident never. Deleting through `removePane(id:)` (GRDB's own
    /// queue, where `foreign_keys` really is on) is what makes the FK
    /// action actually fire.
    @Test func deletingTheOwningPaneRowSetsWorktreePaneIdToNullRatherThanDeletingTheWorktreeRow() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let worktreeStore = GRDBWorktreeStore(queue: database.queue)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)

        let workstream = try workstreamStore.createWorkstream(name: "Worktree Store Tests")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-worktree-store-tests", displayName: "Pane", ordinal: 0)
        try workstreamStore.insertPane(pane)

        let record = makeRecord()
        try worktreeStore.insert(record)
        try worktreeStore.attach(worktreeID: record.id, paneID: pane.id)
        #expect(try worktreeStore.loadAll().first?.paneId == pane.id) // setup

        try workstreamStore.removePane(id: pane.id)

        let survivors = try worktreeStore.loadAll()
        #expect(survivors.count == 1, "the worktree row must survive its owning pane's deletion")
        #expect(survivors.first?.paneId == nil, "paneId must be set back to NULL, not left dangling or cascaded")
    }

    // MARK: - detachPane (P4a review finding 13)

    /// `detachPane(id:)` is a DEFENSIVE, redundant write - the real FK's
    /// `ON DELETE SET NULL` already does this (the test above proves it
    /// happens on a pane delete). This proves the method works
    /// STANDALONE, against a pane row that is still very much alive - the
    /// exact call shape `PaneWorkspace.closePane` uses (it calls this
    /// right after removing the pane's own row, unconditionally, and does
    /// not know or care whether the real cascade already ran).
    @Test func detachPaneClearsPaneIdWithoutDeletingEitherRow() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let worktreeStore = GRDBWorktreeStore(queue: database.queue)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)

        let workstream = try workstreamStore.createWorkstream(name: "Detach Test Workstream")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-worktree-store-tests-detach", displayName: "Pane", ordinal: 0)
        try workstreamStore.insertPane(pane)
        let record = makeRecord()
        try worktreeStore.insert(record)
        try worktreeStore.attach(worktreeID: record.id, paneID: pane.id)
        #expect(try worktreeStore.loadAll().first?.paneId == pane.id) // setup

        try worktreeStore.detachPane(id: pane.id)

        let survivors = try worktreeStore.loadAll()
        #expect(survivors.count == 1, "detachPane must never delete the worktree row")
        #expect(survivors.first?.paneId == nil)
        #expect(try workstreamStore.loadAll().panes.contains { $0.id == pane.id }, "detachPane must never delete the pane row")
    }

    /// A no-op when nothing references `paneID` - never throws.
    @Test func detachPaneIsANoOpWhenNoRowReferencesThePane() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)

        try store.detachPane(id: PaneID())

        #expect(try store.loadAll().first?.paneId == nil)
    }

    // MARK: - updateState

    @Test func updateStateOverwritesTeardownErrorAndRemovedAtEvenWithNil() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)

        try store.updateState(worktreeID: record.id, state: .active, teardownError: "boom", removedAt: nil)
        #expect(try store.loadAll().first?.teardownError == "boom") // setup

        // A `nil` on a SUBSEQUENT call must CLEAR the previous error, not
        // leave it in place - "always overwritten with the value passed,
        // never merged," per `WorktreeStore.updateState`'s own doc comment.
        try store.updateState(worktreeID: record.id, state: .removed, teardownError: nil, removedAt: Date())

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.state == .removed)
        #expect(loaded.teardownError == nil)
        #expect(loaded.removedAt != nil)
    }

    @Test func updateStateThrowsForAnUnknownWorktreeID() throws {
        let (store, _) = try makeStore()
        var threw = false
        do {
            try store.updateState(worktreeID: WorktreeID(), state: .removed, teardownError: nil, removedAt: nil)
        } catch WorktreeStoreError.notFound {
            threw = true
        }
        #expect(threw)
    }

    // MARK: - updateStepFlags (P4a scope: `gitRemoved` only)

    /// P4a narrowed `updateStepFlags` to `gitRemoved` alone - the
    /// DerivedData/LaunchServices flags this suite used to also cover are
    /// deferred to P4b along with their own columns (see the P4a
    /// amendment). What remains worth pinning here: the flag actually
    /// persists, and `lastAttemptAt` is touched by the call.
    @Test func updateStepFlagsSetsGitRemovedAndTouchesLastAttemptAt() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)
        #expect(try store.loadAll().first?.gitRemoved == false) // setup: default

        try store.updateStepFlags(worktreeID: record.id, gitRemoved: true)

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.gitRemoved == true)
        #expect(loaded.lastAttemptAt != nil)
    }

    @Test func updateStepFlagsThrowsForAnUnknownWorktreeID() throws {
        let (store, _) = try makeStore()
        var threw = false
        do {
            try store.updateStepFlags(worktreeID: WorktreeID(), gitRemoved: true)
        } catch WorktreeStoreError.notFound {
            threw = true
        }
        #expect(threw)
    }

    // MARK: - updateDiskCleanupFlags (P4b-1)

    /// A fresh row's three disk-cleanup columns start `nil` - no disk step
    /// has ever been applicable - and a call sets all three TOGETHER,
    /// touching `lastAttemptAt`.
    @Test func updateDiskCleanupFlagsSetsAllThreeColumnsAndTouchesLastAttemptAt() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)
        #expect(try store.loadAll().first?.derivedDataRemoved == nil) // setup

        try store.updateDiskCleanupFlags(worktreeID: record.id, derivedDataRemoved: true, launchServicesUnregistered: false, derivedDataMatchCount: 2)

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.derivedDataRemoved == true)
        #expect(loaded.launchServicesUnregistered == false)
        #expect(loaded.derivedDataMatchCount == 2)
        #expect(loaded.lastAttemptAt != nil)
    }

    /// A `false` write is DISTINCT from the `nil` a fresh row starts at -
    /// design decision 2.4's whole point.
    @Test func updateDiskCleanupFlagsCanWriteFalseDistinctFromTheInitialNil() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)

        try store.updateDiskCleanupFlags(worktreeID: record.id, derivedDataRemoved: false, launchServicesUnregistered: false, derivedDataMatchCount: 1)

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.derivedDataRemoved == false)
        #expect(loaded.derivedDataRemoved != nil)
    }

    @Test func updateDiskCleanupFlagsThrowsForAnUnknownWorktreeID() throws {
        let (store, _) = try makeStore()
        var threw = false
        do {
            try store.updateDiskCleanupFlags(worktreeID: WorktreeID(), derivedDataRemoved: true, launchServicesUnregistered: true, derivedDataMatchCount: 0)
        } catch WorktreeStoreError.notFound {
            threw = true
        }
        #expect(threw)
    }

    // MARK: - updatePath (row 14)

    @Test func updatePathChangesOnlyTheWorktreePathField() throws {
        let (store, _) = try makeStore()
        let record = makeRecord()
        try store.insert(record)
        let newPath = "/tmp/flightdeck-worktree-store-tests/moved-\(UUID().uuidString)"

        try store.updatePath(worktreeID: record.id, to: newPath)

        let loaded = try #require(try store.loadAll().first)
        #expect(loaded.worktreePath == newPath)
        #expect(loaded.branch == record.branch)
        #expect(loaded.repoPath == record.repoPath)
    }

    // MARK: - deleteRow (row-only, never touches disk)

    @Test func deleteRowRemovesExactlyTheTargetedRow() throws {
        let (store, _) = try makeStore()
        let toDelete = makeRecord()
        let toKeep = makeRecord()
        try store.insert(toDelete)
        try store.insert(toKeep)

        try store.deleteRow(worktreeID: toDelete.id)

        let remaining = try store.loadAll()
        #expect(remaining.map(\.id) == [toKeep.id])
    }

    @Test func deleteRowThrowsForAnUnknownWorktreeID() throws {
        let (store, _) = try makeStore()
        var threw = false
        do {
            try store.deleteRow(worktreeID: WorktreeID())
        } catch WorktreeStoreError.notFound {
            threw = true
        }
        #expect(threw)
    }

    // MARK: - R3: ids stored as lowercase TEXT, never BLOB or JSON

    /// Falsifying edit: delete `WorktreeRecord.databaseUUIDEncodingStrategy`
    /// or `WorktreeID`'s manual `DatabaseValueConvertible` conformance - the
    /// `id`/`paneId` columns would then store a BLOB or a JSON-string
    /// column (`{"rawValue":"..."}"`) instead of a bare lowercase UUID
    /// string, and the `typeof()` checks below would read `"blob"` instead
    /// of `"text"`, or the round-trip decode would fail to match `record.id`.
    @Test func worktreeIdAndPaneIdAreStoredAsLowercaseTextNeverBlobOrJSON() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let worktreeStore = GRDBWorktreeStore(queue: database.queue)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)

        let workstream = try workstreamStore.createWorkstream(name: "Typeof Worktree Store")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-worktree-store-tests-typeof", displayName: "Pane", ordinal: 0)
        try workstreamStore.insertPane(pane)

        let record = makeRecord()
        try worktreeStore.insert(record)
        try worktreeStore.attach(worktreeID: record.id, paneID: pane.id)

        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(id) FROM worktree;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(paneId) FROM worktree;") == "text")

        let idValue = try sqlite3Query(dbURL.path, "SELECT id FROM worktree;")
        #expect(idValue == record.id.rawValue.uuidString.lowercased())
        #expect(!idValue.contains("{"), "must be a bare UUID string, not a JSON-encoded wrapper")

        // Positive, round-trip proof through GRDB's own decode path too -
        // `typeof() == 'text'` alone cannot rule out a JSON-string column,
        // which also reports as TEXT.
        let reloaded = try #require(try worktreeStore.loadAll().first)
        #expect(reloaded.id == record.id)
        #expect(reloaded.paneId == pane.id)
    }
}
