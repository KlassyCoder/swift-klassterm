import Foundation
import Testing
@testable import Flightdeck

/// `FlightdeckSchema`'s migrations, exercised entirely through
/// `FlightdeckDatabase.open(fileURL:legacyRegistryURL:)` - the ONLY way this
/// suite ever reaches GRDB, since `open(...)` runs the whole
/// migrate-then-mark-migrated sequence internally and returns a plain
/// `FlightdeckDatabase`. Downstream inspection goes through
/// `GRDBProjectRegistryStore`/`GRDBWorkstreamStore` (both declared in the
/// `Flightdeck` module, both returning plain Swift/Foundation types from
/// their own `load()`/`loadAll()`/mutation methods) or, for the ONE thing
/// no app-side accessor exposes (a raw column's on-disk SQLite storage
/// class), the system `sqlite3` command-line tool via `Process` - Foundation
/// only, never GRDB. No file in this suite writes `import GRDB`.
///
/// Every test uses its OWN temp directory (`makeTempDirectory()`), so
/// nothing here shares state with `FlightdeckDatabaseTests` or with any
/// other suite that might open the real test-host-redirected default
/// database path.
@MainActor
@Suite("FlightdeckSchema migrations")
struct FlightdeckSchemaTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-schema-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeLegacySnapshot(_ snapshot: ProjectRegistrySnapshot, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: url)
    }

    /// Runs the real `sqlite3` CLI against a database FILE (never through
    /// GRDB) and returns trimmed stdout, one line per row/column pair as
    /// `sqlite3` itself formats it. The only way this suite can inspect a
    /// raw column's on-disk storage class (property P12) without `import
    /// GRDB` - `sqlite3` is a stock macOS system tool, not a project
    /// dependency.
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

    // MARK: - P1: the import never loses a project

    /// **Falsifying edit: delete the `for record in snapshot.projects { try
    /// record.insert(db, onConflict: .ignore) }` loop body (or the whole
    /// `v1_import_legacy_json` migration) from `FlightdeckSchema.swift`.**
    /// Also fails if a decode error silently produced zero rows instead of
    /// N, or if the migration were marked applied without ever running the
    /// insert loop. Covers the two edge cases the plan calls out by name: a
    /// record with `defaultBranch: nil`, and a record whose `folderPath`
    /// contains spaces and a `#` (a path a naive string-based SQL builder,
    /// as opposed to bound parameters, would mangle).
    @Test func importMigrationRoundTripsEveryLegacyProjectIncludingNilBranchAndAnAwkwardPath() throws {
        let dir = makeTempDirectory()
        let legacyURL = dir.appendingPathComponent("project-registry.json")
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")

        let withNilBranch = ProjectRecord(folderPath: "/tmp/flightdeck-nil-branch", displayName: "Nil Branch", defaultBranch: nil)
        let awkwardPath = ProjectRecord(folderPath: "/tmp/flightdeck examples/repo #2", displayName: "Awkward Path", defaultBranch: "main")
        let ordinary = ProjectRecord(folderPath: "/tmp/flightdeck-ordinary", displayName: "Ordinary", defaultBranch: "develop")
        let legacySnapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: [withNilBranch, awkwardPath, ordinary]
        )
        try writeLegacySnapshot(legacySnapshot, to: legacyURL)

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)
        #expect(database.didImportLegacyProjects)
        #expect(!database.isReadOnly)

        let loaded = try GRDBProjectRegistryStore(queue: database.queue).load()
        #expect(loaded.projects.count == 3)

        let byPath = Dictionary(uniqueKeysWithValues: loaded.projects.map { ($0.folderPath, $0) })
        #expect(byPath["/tmp/flightdeck-nil-branch"]?.displayName == "Nil Branch")
        #expect(byPath["/tmp/flightdeck-nil-branch"]?.defaultBranch == nil)
        #expect(byPath["/tmp/flightdeck examples/repo #2"]?.displayName == "Awkward Path")
        #expect(byPath["/tmp/flightdeck examples/repo #2"]?.defaultBranch == "main")
        #expect(byPath["/tmp/flightdeck-ordinary"]?.defaultBranch == "develop")
    }

    // MARK: - P2: the import never runs twice

    /// **Falsifying edit: move the import out of the `DatabaseMigrator` and
    /// into `PaneWorkspace.bootstrap()` behind a `UserDefaults` "have we
    /// imported yet" flag** (`apple-native-app.md`'s recorded trap) -
    /// `grdb_migrations` is what actually makes re-running the import
    /// structurally impossible, so this test re-opens the SAME database file
    /// a second time against a legacy file that has REAPPEARED at the
    /// original path (simulating `markMigrated`'s rename having been
    /// interrupted on a prior launch, per `FlightdeckDatabase
    /// .didImportLegacyProjects`'s own doc comment) and asserts the project
    /// count is UNCHANGED, not doubled.
    @Test func importMigrationNeverRunsTwiceEvenIfTheLegacyFileReappears() throws {
        let dir = makeTempDirectory()
        let legacyURL = dir.appendingPathComponent("project-registry.json")
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let snapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: [ProjectRecord(folderPath: "/tmp/flightdeck-once", displayName: "Once")]
        )
        try writeLegacySnapshot(snapshot, to: legacyURL)

        let first = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)
        let firstLoad = try GRDBProjectRegistryStore(queue: first.queue).load()
        #expect(firstLoad.projects.count == 1)
        // Positive proof the legacy file really was consumed once - it no
        // longer exists at the original path (`markMigrated`'s rename).
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

        // Simulate the file reappearing at the same path (a second export,
        // or an interrupted rename on some OTHER launch) with a snapshot
        // that would double the count if the import ran again.
        try writeLegacySnapshot(snapshot, to: legacyURL)

        let second = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)
        // The second `open` did NOT need to import anything new - matches
        // `didImportLegacyProjects`'s documented "proxy, not precise" caveat:
        // the file existed at open time, but `grdb_migrations` already
        // recorded the identifier, so the migration body never re-ran.
        let secondLoad = try GRDBProjectRegistryStore(queue: second.queue).load()
        #expect(secondLoad.projects.count == 1, "the import ran a second time and doubled the project count")
    }

    // MARK: - Matrix rows 14/15: corrupt / newer-schema legacy files

    /// Matrix row 14. **Falsifying edit: delete the `catch { importWarning
    /// .warning = ...; return }` branch** in `v1_import_legacy_json` (which
    /// would instead let the decode error propagate and fail `migrate()`
    /// entirely, wedging every future launch on a corrupt file that can
    /// never self-heal) **or weaken it to `throw error` instead of `return`.**
    ///
    /// The plan's matrix row 14 also requires the file be left COMPLETELY
    /// untouched ("do not rename it, do not quarantine it") - the assertion
    /// below on the legacy file's continued existence AT ITS ORIGINAL PATH
    /// is a real, spec-derived check, not a formality: if
    /// `FlightdeckDatabase.openAndMigrate`'s unconditional post-migrate
    /// `markMigrated` call (guarded only on `FileManager.default
    /// .fileExists`, not on whether the import inside `migrate()` actually
    /// SUCCEEDED) renames a corrupt file away too, that assertion fails and
    /// is a genuine, verified production defect against the plan's own
    /// stated contract - not a reason to loosen this test.
    @Test func corruptLegacyFileImportsNothingButStillRecordsTheMigrationAsApplied() throws {
        let dir = makeTempDirectory()
        let legacyURL = dir.appendingPathComponent("project-registry.json")
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let garbage = Data("not valid json at all".utf8)
        try garbage.write(to: legacyURL)

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)

        #expect(database.openWarning?.contains("could not be imported") == true)
        let loaded = try GRDBProjectRegistryStore(queue: database.queue).load()
        #expect(loaded.projects.isEmpty)

        // Migration recorded as applied regardless (P2's guarantee, from the
        // OTHER side): re-opening the same db file with the SAME corrupt
        // legacy file still present must not re-attempt the import or
        // re-raise the warning as a fresh open failure.
        let reopened = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)
        #expect(!reopened.isReadOnly)

        // Matrix row 14's "do not rename it, do not quarantine it" - see
        // this test's own doc comment for why this assertion is load-bearing
        // rather than incidental. Guarded with `fileExists` first (rather
        // than an unconditional `try Data(contentsOf:)`) so a failure here
        // reports as ONE clean, named expectation failure - "the file is
        // gone" - rather than a second, confusing thrown-error crash on top
        // of it when the file genuinely isn't there to read.
        let stillExists = FileManager.default.fileExists(atPath: legacyURL.path)
        #expect(stillExists, "matrix row 14 requires a corrupt legacy file to be left untouched at its original path")
        if stillExists {
            let stillGarbage = try Data(contentsOf: legacyURL)
            #expect(stillGarbage == garbage)
        }
    }

    /// Matrix row 15, same reasoning as row 14 above, for a `schemaVersion`
    /// this build's importer does not understand. **Falsifying edit: drop
    /// the `snapshot.schemaVersion <= ProjectRegistrySnapshot
    /// .supportedSchemaVersion` guard inside `LegacyProjectRegistryFile
    /// .read(at:)`,** which would let a future-format file be decoded and
    /// partially, wrongly imported instead of refused outright.
    @Test func newerSchemaLegacyFileImportsNothingButStillRecordsTheMigrationAsApplied() throws {
        let dir = makeTempDirectory()
        let legacyURL = dir.appendingPathComponent("project-registry.json")
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let newerSnapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion + 1,
            projects: [ProjectRecord(folderPath: "/tmp/flightdeck-future", displayName: "From The Future")]
        )
        try writeLegacySnapshot(newerSnapshot, to: legacyURL)

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: legacyURL)

        #expect(database.openWarning != nil)
        let loaded = try GRDBProjectRegistryStore(queue: database.queue).load()
        #expect(loaded.projects.isEmpty)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path), "matrix row 15 requires a too-new legacy file to be left untouched at its original path")
    }

    // MARK: - P12: UUIDs are stored as TEXT, never BLOB

    /// **Falsifying edit: delete `WorkstreamRecord.databaseUUIDEncodingStrategy`/
    /// `PaneRecord.databaseUUIDEncodingStrategy`/`ProjectRecord
    /// .databaseUUIDEncodingStrategy` (any one of the three), or delete
    /// `WorkstreamID`/`PaneID`'s manual `DatabaseValueConvertible` conformance
    /// in `WorkstreamID.swift`/`PaneID.swift`.** Either edit reverts the
    /// affected column(s) to GRDB's `.deferredToUUID` default (a 16-byte
    /// BLOB) or, for the wrapper-typed columns specifically, to a
    /// JSON-string column (`{"rawValue":"..."}`) - and `typeof(...)` below
    /// would read `"blob"` or `"text"`-but-JSON instead of a bare
    /// TEXT-encoded lowercase UUID string, silently breaking every
    /// `ON DELETE CASCADE`/`ON DELETE SET NULL` foreign key and every
    /// `WHERE id = ?` lookup in this schema (they all compare byte-for-byte
    /// TEXT, never BLOB-to-TEXT or JSON-to-TEXT).
    ///
    /// Covers BOTH classes the plan calls out: the WRAPPER-typed columns
    /// (`workstream.id`, `pane.id`, `pane.workstreamId` - `WorkstreamID`/`PaneID`) and
    /// the RAW `UUID` columns (`project.id`, `pane.projectId`,
    /// `pane.claudeSessionId`).
    @Test func everyUUIDAndWrapperTypedIDColumnIsStoredAsTextNeverBlobOrJSON() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "Typeof Workstream")

        let projectStore = GRDBProjectRegistryStore(queue: database.queue)
        let project = ProjectRecord(folderPath: "/tmp/flightdeck-typeof", displayName: "Typeof Project")
        try projectStore.save(ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project]))

        // `projectId`/`claudeSessionId` set AFTER insert, via the same raw-SQL
        // `updatePaneSessionID` path production uses for `claudeSessionId` -
        // and, for `projectId`, via a direct `UPDATE` here (no `WorkstreamStore`
        // method sets `projectId` after insert; production only ever writes
        // it once, at `insertPane` time, from an already-persisted project's
        // id). Splitting the insert from the FK-bearing update isolates
        // WHICH column's encoding a future regression broke, rather than one
        // failing `INSERT` masking every other assertion in this test.
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-typeof", displayName: "Typeof Pane", ordinal: 0)
        try workstreamStore.insertPane(pane)
        try workstreamStore.updatePaneSessionID(id: pane.id, to: UUID())
        _ = try sqlite3Query(dbURL.path, "UPDATE pane SET projectId = '\(project.id.uuidString.lowercased())' WHERE id = '\(pane.id.rawValue.uuidString.lowercased())';")

        // Wrapper-typed columns (WorkstreamID/PaneID): P12's SECOND, extra
        // instance the implementer found beyond the plan's original scope.
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(id) FROM workstream;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(id) FROM pane;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(workstreamId) FROM pane;") == "text")

        // Raw UUID columns: the plan's originally-named instance of P12.
        let projectIDStorage = try sqlite3Query(dbURL.path, "SELECT typeof(id), hex(id), length(id) FROM project;")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(id) FROM project;") == "text", "project.id storage: \(projectIDStorage), expected uuid \(project.id.uuidString.lowercased())")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(projectId) FROM pane;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(claudeSessionId) FROM pane;") == "text")

        // Positive proof the values are also genuinely READABLE back as the
        // SAME logical id through GRDB's own decode path, not merely
        // "typed text" by accident - a JSON-string column also reports
        // `typeof() == 'text'`, so the typeof checks alone can't rule that
        // failure mode out; this closes that gap.
        let reloadedWorkstreams = try workstreamStore.loadAll()
        #expect(reloadedWorkstreams.workstreams.first?.id == workstream.id)
        #expect(reloadedWorkstreams.panes.first?.id == pane.id)
        #expect(reloadedWorkstreams.panes.first?.workstreamId == workstream.id)
        // The raw-SQL-set `projectId` (same lowercase-string write discipline
        // `WorkstreamStore.updatePaneSessionID`'s own doc comment names for
        // `claudeSessionId`) decodes back through GRDB's Codable path as the
        // SAME logical id `ProjectRecord.id` used - proving the two write
        // paths (raw SQL, Codable) agree on-disk, which is the whole of R3.
        #expect(reloadedWorkstreams.panes.first?.projectId == project.id)

        // P5.3 (row W29, plan section 7): the three columns `v4_window`
        // adds - `window.id` (a `WindowID`), `workstream.windowId` (a
        // `WindowID?`), `workstream.selectedPaneId` (a `PaneID?`) - are
        // TEXT, never BLOB or JSON, and read back as the same logical ids
        // through GRDB's own decode path. Falsifying edit: delete
        // `WindowID`'s manual `DatabaseValueConvertible` conformance in
        // `WindowID.swift` (`typeof(id) FROM window` reads `text`-but-JSON
        // and the round trip below disagrees), or write either column via
        // a raw `UUID` value (BLOB). Placed after the pre-P5.3 assertions
        // so a stub store that throws here leaves them recorded.
        let windowStore = GRDBWindowStore(queue: database.queue)
        let window = try windowStore.createWindow()
        try windowStore.host(workstream: workstream.id, in: window.id)
        try windowStore.setSelectedPane(inWorkstream: workstream.id, to: pane.id)

        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(id) FROM window;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(windowId) FROM workstream;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT typeof(selectedPaneId) FROM workstream;") == "text")
        #expect(try sqlite3Query(dbURL.path, "SELECT id FROM window;") == window.id.rawValue.uuidString.lowercased(), "window.id is not the bare lowercase uuid string")
        #expect(try sqlite3Query(dbURL.path, "SELECT windowId FROM workstream;") == window.id.rawValue.uuidString.lowercased())
        #expect(try sqlite3Query(dbURL.path, "SELECT selectedPaneId FROM workstream;") == pane.id.rawValue.uuidString.lowercased())

        let windowSnapshot = try windowStore.loadAll()
        #expect(windowSnapshot.windows.first?.id == window.id)
        #expect(windowSnapshot.hosting[workstream.id] == window.id)
        #expect(windowSnapshot.selectedPaneByWorkstream[workstream.id] == pane.id)
    }

    // MARK: - P5.3: v4_window adds two nullable columns to a v3-era workstream table

    /// **Row W29 (measured at settle S0.4, pinned here).** Migrates a
    /// database only up to `"v3_worktree_disk_cleanup"` (BEFORE `v4_window`
    /// exists), writes two genuinely v3-era workstream rows through the
    /// v3-era store, then re-opens the SAME file through `FlightdeckDatabase
    /// .open(...)`: the `window` table exists, both `ALTER TABLE workstream
    /// ADD COLUMN ... REFERENCES ... ON DELETE SET NULL` statements applied
    /// under GRDB's immediate foreign-key checks, every pre-existing row
    /// reads both new columns as `NULL` (row C8's requirement satisfied by
    /// the migration's shape, never a backfill), and `PRAGMA
    /// foreign_key_check` is empty. Falsifying edit: give either `ADD
    /// COLUMN` a non-NULL `DEFAULT` (SQLite refuses the `REFERENCES` clause
    /// outright, the open throws and quarantines, `isReadOnly`/the
    /// `openWarning` move); backfill `windowId` (the `IS NULL` count reads
    /// `0`).
    @Test func aV3EraDatabaseGainsTheWindowTableAndTwoNullWorkstreamColumns() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let v3Store = try FlightdeckSchema.workstreamStoreForTestingAtV3(fileURL: dbURL)
        let first = try v3Store.createWorkstream(name: "First")
        let second = try v3Store.createWorkstream(name: "Second")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM workstream;") == "2") // setup
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'window';") == "0", "premise: the v3-era database has no window table yet")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name IN ('windowId', 'selectedPaneId');") == "0", "premise: the v3-era workstream table has neither column yet")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(!database.isReadOnly)
        #expect(database.openWarning == nil, "the migration was quarantined: \(database.openWarning ?? "")")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'window';") == "1")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name IN ('windowId', 'selectedPaneId');") == "2")
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM workstream WHERE windowId IS NULL AND selectedPaneId IS NULL;") == "2", "a pre-existing workstream row was backfilled")
        #expect(try sqlite3Query(dbURL.path, "PRAGMA foreign_key_check;") == "")
        // Both FKs really reference their parents: a non-NULL value that
        // names no parent row is rejected by SQLite when foreign keys are
        // ON (which they are on GRDB's connection - `sqlite3` CLI writes
        // bypass this, so this goes through the real store).
        let windowStore = GRDBWindowStore(queue: database.queue)
        #expect(throws: (any Error).self) {
            try windowStore.host(workstream: first.id, in: WindowID())
        }
        #expect(throws: (any Error).self) {
            try windowStore.setSelectedPane(inWorkstream: second.id, to: PaneID())
        }
        let survivors = try GRDBWorkstreamStore(queue: database.queue).loadAll().workstreams.map(\.id)
        #expect(survivors == [first.id, second.id], "the v3-era rows themselves must survive the migration untouched")
    }

    // MARK: - P4b-1: v3_worktree_disk_cleanup seeds NULL, never a backfilled default

    /// **Design decision 2.4's own named enforcement point.** Migrates a
    /// database only up to `"v2_worktree"` (BEFORE the three disk-cleanup
    /// columns exist at all) and inserts a genuinely v2-era row via RAW SQL
    /// naming only the v1/v2 columns (`sqlite3Query`, the real `sqlite3`
    /// CLI, never GRDB) - `GRDBWorktreeStore.insert(_:)` cannot be used for
    /// this setup step: `WorktreeRecord`'s `PersistableRecord` conformance
    /// encodes ALL of its declared properties, including the three NEWER
    /// nullable ones, into the INSERT's column list regardless of their
    /// value being `nil`, and a v2-schema table simply has no such columns
    /// yet to receive them - genuinely proving this requires a row that
    /// could not have gone through the Codable path at all. Then re-opens
    /// the SAME file through `FlightdeckDatabase.open(...)` to run the REST
    /// of the real migrator - proving GRDB's own resumable-migration
    /// bookkeeping carries that row forward with `derivedDataRemoved`/
    /// `launchServicesUnregistered`/`derivedDataMatchCount` all reading
    /// back `nil`, never a backfilled `false`/`0`. Falsifying edit: add
    /// `NOT NULL DEFAULT 0` to any of the three `ALTER TABLE` statements in
    /// `v3_worktree_disk_cleanup` - SQLite fills a `DEFAULT` into every
    /// pre-existing row, and this test's `nil` assertions redden.
    @Test func aV2EraWorktreeRowReadsAllThreeDiskCleanupColumnsAsNilAfterMigration() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")

        _ = try FlightdeckSchema.worktreeStoreForTestingAtV2(fileURL: dbURL)
        let rowID = UUID().uuidString.lowercased()
        let insertSQL = """
            INSERT INTO worktree (id, repoPath, worktreePath, branch, state, gitRemoved, createdAt)
            VALUES ('\(rowID)', '/tmp/flightdeck-v2-era-repo', '/tmp/flightdeck-v2-era-worktree', 'feature', 'active', 0, '2026-01-01T00:00:00.000Z');
            """
        _ = try sqlite3Query(dbURL.path, insertSQL)
        #expect(try sqlite3Query(dbURL.path, "SELECT count(*) FROM worktree;") == "1") // setup

        // Re-open the SAME file - GRDB's own `grdb_migrations` bookkeeping
        // must run only "v3_worktree_disk_cleanup" (the only unapplied
        // migration), never re-run "v1"/"v2_worktree" against tables that
        // already exist.
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let store = GRDBWorktreeStore(queue: database.queue)
        let reloaded = try #require(try store.loadAll().first)

        #expect(reloaded.id.rawValue.uuidString.lowercased() == rowID, "the v2-era row itself must survive the migration untouched")
        #expect(reloaded.derivedDataRemoved == nil)
        #expect(reloaded.launchServicesUnregistered == nil)
        #expect(reloaded.derivedDataMatchCount == nil)
    }

    /// Round-trips `true`/`false`/`nil` through the real column, proving
    /// `NULL` is genuinely DISTINGUISHABLE from `false`/`0` at read time -
    /// not merely "never written," which the test above already covers.
    @Test func theThreeDiskCleanupColumnsRoundTripTrueFalseAndNilIndependently() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let store = GRDBWorktreeStore(queue: database.queue)

        let record = WorktreeRecord(repoPath: "/tmp/flightdeck-roundtrip-repo", worktreePath: "/tmp/flightdeck-roundtrip-worktree", branch: "feature")
        try store.insert(record)
        #expect(try store.loadAll().first?.derivedDataRemoved == nil) // setup: nil before any disk step ever ran

        try store.updateDiskCleanupFlags(worktreeID: record.id, derivedDataRemoved: true, launchServicesUnregistered: false, derivedDataMatchCount: 3)
        let afterFirstRun = try #require(try store.loadAll().first)
        #expect(afterFirstRun.derivedDataRemoved == true)
        #expect(afterFirstRun.launchServicesUnregistered == false)
        #expect(afterFirstRun.derivedDataMatchCount == 3)

        try store.updateDiskCleanupFlags(worktreeID: record.id, derivedDataRemoved: false, launchServicesUnregistered: true, derivedDataMatchCount: 0)
        let afterSecondRun = try #require(try store.loadAll().first)
        #expect(afterSecondRun.derivedDataRemoved == false)
        #expect(afterSecondRun.launchServicesUnregistered == true)
        #expect(afterSecondRun.derivedDataMatchCount == 0)
    }
}
