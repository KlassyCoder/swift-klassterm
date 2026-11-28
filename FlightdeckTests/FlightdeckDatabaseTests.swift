import Foundation
import Testing
@testable import Flightdeck

/// `FlightdeckDatabase.open(fileURL:legacyRegistryURL:)`'s recovery-matrix
/// behaviour (rows 8, 9, 11): fresh open, a newer-schema database refusing
/// writes, and a corrupt database being quarantined - `.sqlite`, `-wal`, and
/// `-shm` together, matrix row 9's explicit "moving only the main file would
/// leave a `-wal` a fresh database could try to replay against the wrong
/// base file."
///
/// No `import GRDB` anywhere in this file: every assertion reads either a
/// plain `FlightdeckDatabase` property (`isReadOnly`/`openWarning`, both
/// declared on the `Flightdeck`-module type itself) or the real filesystem
/// via `FileManager` - never a raw GRDB `Database`/`Row` type. The one place
/// this suite needs to inspect or fabricate SQLite-level state that no
/// app-side accessor exposes (seeding a bogus `grdb_migrations` row to
/// simulate a newer schema) goes through the system `sqlite3` CLI via
/// `Process`, exactly like `FlightdeckSchemaTests`.
@MainActor
@Suite("FlightdeckDatabase")
struct FlightdeckDatabaseTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-database-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func sqlite3Exec(_ dbPath: String, _ sql: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [dbPath, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Matrix row 8: fresh open

    /// Fails if `open(...)` stopped creating the schema on an absent file
    /// (e.g. a regression that requires the file to pre-exist), or if a
    /// fresh, first-launch database were ever marked `isReadOnly`/given a
    /// non-`nil` `openWarning` for no reason.
    @Test func freshOpenCreatesAWritableDatabaseWithNoWarning() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(!database.isReadOnly)
        #expect(database.openWarning == nil)
        #expect(!database.didImportLegacyProjects)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        // Positive proof it is genuinely writable, not just flagged as such.
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "First")
        #expect(try workstreamStore.loadAll().workstreams.map(\.id) == [workstream.id])
    }

    // MARK: - Matrix row 11: superseded schema refuses writes

    /// **Falsifying edit: delete or reorder the `let superseded = try
    /// queue.read { db in try migrator.hasBeenSuperseded(db) }` check in
    /// `FlightdeckDatabase.openAndMigrate` so it runs AFTER `migrator
    /// .migrate(queue)` instead of before** - either edit lets an older
    /// build silently write to (and thereby corrupt, from a newer build's
    /// point of view) a database it does not fully understand. Seeds a
    /// bogus `grdb_migrations` row directly via `sqlite3` (never through
    /// GRDB) to simulate "written by a build with a migration this one
    /// doesn't know about," exactly what `hasBeenSuperseded` checks for.
    @Test func aDatabaseWithAnUnknownAppliedMigrationOpensReadOnlyWithAWarning() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")

        // Establishes the real schema (v1 + v1_import_legacy_json applied).
        _ = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        try sqlite3Exec(dbURL.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")

        let reopened = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(reopened.isReadOnly)
        #expect(reopened.openWarning?.contains("newer version") == true)

        // Positive proof the refusal is REAL, not merely a flag nobody
        // enforces: the workstream table this build already knows about is
        // still readable (proving the file wasn't quarantined-and-replaced),
        // just via a store that should refuse to write - `GRDBWorkstreamStore`
        // itself does not gate on `isReadOnly` (that gate lives one layer up
        // in `WorkstreamRegistry`), so this reads directly to prove the schema
        // survived intact rather than being wiped.
        let workstreamStore = GRDBWorkstreamStore(queue: reopened.queue)
        #expect(try workstreamStore.loadAll().workstreams.isEmpty)
    }

    // MARK: - Matrix row 9: corrupt quarantine moves all three files together

    /// **Falsifying edit: `quarantineTogether(fileURL:)` moving only
    /// `<fileURL>` and dropping the `-wal`/`-shm` loop** (or changing either
    /// `moveItem` to `copyItem`, which would leave the corrupt bytes still
    /// occupying the live path). Writes garbage to all three files - the
    /// main `.sqlite`, and simulated `-wal`/`-shm` sidecars - so this
    /// discriminates a fix that only moves the main file: matrix row 9's own
    /// reasoning is that a stray `-wal` left behind at the live path could
    /// make a FRESH database at that same path try to replay it.
    ///
    /// **Measured, not assumed:** a first version of this test asserted the
    /// live `-wal`/`-shm` paths were completely EMPTY after quarantine and
    /// that the QUARANTINED sidecars retained the planted garbage bytes
    /// exactly. Both assumptions were wrong, and the real run is what
    /// revealed why: SQLite's own connection-opening sequence touches a
    /// `-wal` sidecar (even a garbage one) before the main file's corruption
    /// is ever detected - by the time `quarantineTogether` runs,
    /// `fileManager.fileExists(atPath: source.path)` for the ORIGINAL
    /// garbage `-wal`/`-shm` can already read `false` (SQLite consumed/
    /// replaced them during the failed open), and the SUCCESSFUL retry -
    /// itself WAL-mode, with an uncheckpointed `CREATE TABLE` transaction -
    /// legitimately creates ITS OWN fresh `-wal` at the live path
    /// immediately afterward. Asserting the live path is empty, or that the
    /// quarantined name holds the exact planted bytes, therefore does not
    /// hold in general and would be testing SQLite's internal WAL lifecycle
    /// rather than `quarantineTogether`'s own logic. What the property
    /// actually requires - and what remains checked below - is narrower and
    /// still real: whichever bytes end up live at the original `-wal`/`-shm`
    /// paths must NOT be the STALE, pre-corruption content, so a fresh open
    /// can never replay a corrupt sidecar against the new database.
    @Test func corruptDatabaseIsQuarantinedTogetherAndNoStaleSidecarSurvivesAtTheLivePath() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        let staleWal = Data("wal garbage".utf8)
        let staleShm = Data("shm garbage".utf8)

        let garbage = Data("not a sqlite database at all".utf8)
        try garbage.write(to: dbURL)
        try staleWal.write(to: walURL)
        try staleShm.write(to: shmURL)

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        // Fresh-and-writable per the doc comment: "a freshly quarantined,
        // freshly migrated database is fully writable, it's just empty."
        #expect(!database.isReadOnly)
        #expect(database.openWarning?.lowercased().contains("corrupt") == true)

        // The core, reliable property: the corrupt MAIN file was moved
        // aside, bytes intact, under the documented naming pattern - found
        // by that pattern rather than a predicted timestamp string.
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let quarantinedMain = entries.first { $0.hasPrefix("flightdeck.corrupt-") && $0.hasSuffix(".sqlite") }
        let quarantinedMainName = try #require(quarantinedMain, "no quarantined main .sqlite file found among: \(entries)")
        let quarantinedBytes = try Data(contentsOf: dir.appendingPathComponent(quarantinedMainName))
        #expect(quarantinedBytes == garbage)

        // The narrower, reliable sidecar property: the STALE bytes must not
        // be reachable at the LIVE path under any name - not left there
        // unmoved, and not silently reintroduced. Either path may
        // legitimately be ABSENT (if the retry's own WAL was checkpointed
        // and removed by the time `open` returns) or PRESENT with the
        // retry's own fresh content - only "still holds the stale bytes" is
        // disallowed.
        if FileManager.default.fileExists(atPath: walURL.path) {
            #expect(try Data(contentsOf: walURL) != staleWal)
        }
        if FileManager.default.fileExists(atPath: shmURL.path) {
            #expect(try Data(contentsOf: shmURL) != staleShm)
        }
        // F3 (P2 review): deliberately NOT scanning every other directory
        // entry for the stale bytes "smuggled in under some other name."
        // The removed version of this check asserted that NO file in `dir`
        // (other than the quarantined main file) contained `staleWal`/
        // `staleShm` - but if `quarantineTogether` actually moved the
        // sidecars to `flightdeck.corrupt-<ts>.sqlite-wal`/`-shm` (matrix
        // row 9's own requirement) BEFORE SQLite's failed-open attempt
        // touched them, the quarantined sidecar files legitimately DO carry
        // those exact bytes, and that assertion would fire for a CORRECT
        // implementation - it only ever passed here because SQLite happened
        // to consume the garbage sidecars first. The sidecar-move branch is
        // instead proven POSITIVELY and deterministically, independent of
        // SQLite's own WAL-touching nondeterminism, by
        // `quarantineTogetherMovesMainWalAndShmToTheQuarantinedNameWithBytesIntact`
        // below.

        // Positive proof the fresh database at the live path is genuinely
        // usable, not just "not flagged read-only."
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "After Quarantine")
        #expect(try workstreamStore.loadAll().workstreams.map(\.id) == [workstream.id])
    }

    /// **F3 (P2 review): matrix row 9's sidecar-move requirement, proven
    /// POSITIVELY and deterministically.** Calls `quarantineTogether(fileURL:)`
    /// DIRECTLY rather than through `open(...)`'s full corrupt-then-retry
    /// path, so this is never at the mercy of SQLite's own WAL-touching
    /// behaviour during a failed open (see the previous test's own comment
    /// for why that path cannot deterministically prove this). Falsifying
    /// edit: drop the `-wal`/`-shm` loop inside `quarantineTogether`, or
    /// change either `moveItem` call to `copyItem` - either turns this red,
    /// since the live-path files would then still exist and/or the
    /// quarantined ones would be missing or hold the wrong bytes.
    @Test func quarantineTogetherMovesMainWalAndShmToTheQuarantinedNameWithBytesIntact() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        let mainBytes = Data("main garbage".utf8)
        let walBytes = Data("wal garbage".utf8)
        let shmBytes = Data("shm garbage".utf8)
        try mainBytes.write(to: dbURL)
        try walBytes.write(to: walURL)
        try shmBytes.write(to: shmURL)

        let quarantinedPath = try FlightdeckDatabase.quarantineTogether(fileURL: dbURL)

        // Negative proof: nothing stale left live at the original paths.
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: walURL.path))
        #expect(!FileManager.default.fileExists(atPath: shmURL.path))

        // Positive proof: all three landed at the quarantined name, bytes
        // intact - the exact "moved together" property matrix row 9 requires.
        #expect(try Data(contentsOf: URL(fileURLWithPath: quarantinedPath)) == mainBytes)
        #expect(try Data(contentsOf: URL(fileURLWithPath: quarantinedPath + "-wal")) == walBytes)
        #expect(try Data(contentsOf: URL(fileURLWithPath: quarantinedPath + "-shm")) == shmBytes)
    }

    // MARK: - F1: a raw UPDATE matching zero rows must throw, not silently succeed

    /// **F1 (P2 review, the most severe finding), proven at the REAL SQL
    /// layer.** `GRDBWorkstreamStore.updatePaneSessionID` runs `UPDATE pane
    /// SET claudeSessionId = ? WHERE id = ?` - an UPDATE matching zero rows
    /// does NOT throw on its own, from either SQLite or GRDB, so without the
    /// `db.changesCount == 1` check this call would return normally for a
    /// pane id that names no row, `PaneSession.attemptSpawn()`'s `try
    /// onSessionIDMinted?(...)` would succeed, and the child would spawn
    /// with `--session-id <X>` where `X` was recorded nowhere (matrix row
    /// 20). Falsifying edit: delete the `guard db.changesCount == 1 else {
    /// throw ... }` in `GRDBWorkstreamStore.updatePaneSessionID`.
    @Test func updatePaneSessionIDThrowsAgainstARealDatabaseWhenThePaneRowDoesNotExist() throws {
        let dir = makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let ghostPaneID = PaneID() // never inserted - no `pane` row exists for it at all

        #expect(throws: (any Error).self) {
            try workstreamStore.updatePaneSessionID(id: ghostPaneID, to: UUID())
        }
    }
}
