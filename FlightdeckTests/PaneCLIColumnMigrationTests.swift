import Foundation
import Testing
@testable import Flightdeck

/// `v5_pane_cli`, the Codex CLI Support slice's schema change: one column,
/// `pane.cli TEXT NOT NULL DEFAULT 'claude'`, backfilling every pane row that
/// existed before it.
///
/// **Reached the same way `FlightdeckSchemaTests` reaches every other
/// migration** - through `FlightdeckDatabase.open(fileURL:legacyRegistryURL:)`
/// for the migration itself, through `GRDBWorkstreamStore` for the Swift-side
/// read, and through the stock `/usr/bin/sqlite3` CLI for the one thing no
/// app-side accessor exposes: what a column actually is, and actually holds,
/// on disk. No file in this suite writes `import GRDB`, matching
/// `FlightdeckSchemaTests`' own stated constraint.
///
/// **Why the SQLite-level assertions are not redundant with the Swift ones.**
/// Two GRDB encoding failures can be invisible from Swift: a value
/// that round-trips perfectly through `Codable` can still be sitting in the
/// column as a JSON object (`{"rawValue":"codex"}`) rather than as the bare
/// string every `WHERE` clause and every raw-SQL write in this codebase
/// compares against. A Swift-only round-trip test cannot tell those apart.
/// So every claim here is made twice, once against the column and once
/// against the decoded record.
///
/// Every test uses its OWN temp directory, so nothing here shares state with
/// `FlightdeckSchemaTests`, `FlightdeckDatabaseTests`, or any other suite
/// that opens the test-host-redirected default database path.
@MainActor
@Suite("v5_pane_cli: the pane.cli column")
struct PaneCLIColumnMigrationTests {

    // MARK: - Fixtures

    /// One `/usr/bin/sqlite3` invocation, with its exit status and stderr
    /// kept rather than discarded.
    ///
    /// `FlightdeckSchemaTests`' own `sqlite3Query` helper returns stdout
    /// only, which cannot distinguish "the statement was rejected" from "the
    /// statement succeeded and printed nothing" - and a rejected statement is
    /// precisely what `theCliColumnRejectsANullAtTheSqliteLevel` below is
    /// asserting on. Hence the wider return type here.
    ///
    /// **Async, and off the main thread (2026-09-20 Flaky Suite Repair,
    /// T-6).** The spawn is still the real `/usr/bin/sqlite3`; it now blocks
    /// a GCD worker inside `SQLite3CLI.run` while this main-actor suite is
    /// suspended, instead of holding the main thread across
    /// `waitUntilExit()`. See `Support/SQLite3CLI.swift` for why, and
    /// `SQLite3CLIOffMainTests` for the guard that keeps it there.
    private func sqlite3Run(_ dbPath: String, _ sql: String) async throws -> SQLite3CLI.Run {
        try await SQLite3CLI.run(dbPath, sql)
    }

    private func sqlite3Query(_ dbPath: String, _ sql: String) async throws -> String {
        try await sqlite3Run(dbPath, sql).stdout
    }

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-pane-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A pane row written with RAW SQL naming only the columns a `v1`-era
    /// `pane` table has.
    ///
    /// `GRDBWorkstreamStore.insertPane` cannot be used for this setup step,
    /// for the same reason `aV2EraWorktreeRowReadsAllThreeDiskCleanupColumnsAsNilAfterMigration`
    /// gives for its own: `PaneRecord`'s `PersistableRecord` conformance
    /// encodes ALL of its declared properties - `cli` now included - into the
    /// INSERT's column list, and a v4-schema `pane` table has no such column
    /// to receive it. Genuinely proving a backfill requires a row that could
    /// not have gone through the Codable path at all.
    ///
    /// The `createdAt` literal is the same ISO-8601-with-`Z` shape the
    /// existing v2-era fixture uses and which that test proves GRDB decodes
    /// back into a `Date`.
    private func insertV1EraPaneRow(
        dbPath: String,
        id: String,
        workstreamID: String,
        displayName: String,
        claudeSessionId: String?,
        ordinal: Int
    ) async throws {
        let sessionLiteral = claudeSessionId.map { "'\($0)'" } ?? "NULL"
        let run = try await sqlite3Run(dbPath, """
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt)
            VALUES ('\(id)', '\(workstreamID)', NULL, '/tmp/flightdeck-v4-era-\(ordinal)', '\(displayName)', \(sessionLiteral), \(ordinal), '2026-01-01T00:00:00.000Z');
            """)
        try #require(run.status == 0, "setup: the raw-SQL pane INSERT was rejected: \(run.stderr)")
    }

    /// A database migrated to `v4_window` and no further, carrying three
    /// genuinely v4-era pane rows.
    ///
    /// Three rows, not one, and deliberately unalike: a per-row backfill that
    /// only reached the first row, or that keyed on `claudeSessionId` being
    /// non-NULL, passes a one-row fixture and fails this one.
    private struct V4EraFixture {
        let dbURL: URL
        let paneIDs: [String]
        let sessionIDs: [String?]
    }

    private func makeV4EraDatabase() async throws -> V4EraFixture {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        // Deliberately not returned to the caller: the v4-era connection has
        // served its purpose once the rows are written, and the tests below
        // re-open the SAME FILE through the real `FlightdeckDatabase.open`,
        // which is the whole point of the fixture.
        let v4Store = try FlightdeckSchema.workstreamStoreForTestingAtV4(fileURL: dbURL)
        let workstream = try v4Store.createWorkstream(name: "V4 Era")
        let workstreamID = workstream.id.rawValue.uuidString.lowercased()

        let paneIDs = [UUID(), UUID(), UUID()].map { $0.uuidString.lowercased() }
        let sessionIDs: [String?] = [
            UUID().uuidString.lowercased(),
            nil,
            UUID().uuidString.lowercased()
        ]
        // `zip`, not a subscript: a force-index in a test kills the host
        // rather than failing the test, and `zip` also makes the two arrays
        // being the same length structural rather than assumed.
        for (index, row) in zip(paneIDs, sessionIDs).enumerated() {
            try await insertV1EraPaneRow(
                dbPath: dbURL.path,
                id: row.0,
                workstreamID: workstreamID,
                displayName: "V4 Pane \(index)",
                claudeSessionId: row.1,
                ordinal: index
            )
        }

        // Premises, halting rather than recording: every assertion in every
        // test below is meaningless if any of these is false, and each one
        // is a way this fixture could silently stop discriminating.
        try #require(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'window';") == "1",
            "premise: the helper really stopped at v4_window, not short of it - a v3-era database would be proving a different migration"
        )
        try #require(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'cli';") == "0",
            "premise: the v4-era pane table has no cli column yet, so what follows observes a backfill and not a column that was there all along"
        )
        try #require(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pane;") == "3", "premise: three v4-era pane rows exist")
        try #require(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v4_window';") == "1",
            "premise: v4_window is recorded as applied, so the re-open below has exactly one unapplied migration left to run"
        )

        return V4EraFixture(dbURL: dbURL, paneIDs: paneIDs, sessionIDs: sessionIDs)
    }

    // MARK: - Matrix row ST1: a v4-era database meets a v5 build

    /// **Production edit that makes this fail: change `v5_pane_cli`'s
    /// `DEFAULT 'claude'` to any other value, or drop the `DEFAULT` clause
    /// entirely** (SQLite then fills every pre-existing row with NULL, and
    /// `SELECT cli FROM pane` reads three empty strings instead of three
    /// `claude`s). Also fails if the column were added by anything other
    /// than a migration that runs against an already-populated table - for
    /// instance a `CREATE TABLE` rewrite, which would take the three rows
    /// with it.
    ///
    /// The expected value `claude` has its own provenance: it is the literal
    /// in the plan's DDL (`ALTER TABLE pane ADD COLUMN cli TEXT NOT NULL
    /// DEFAULT 'claude'`), not `CLIKind.claude.rawValue`, so the assertion
    /// cannot be satisfied by an implementation that agrees with itself and
    /// disagrees with the specification.
    @Test func aV4EraDatabaseBackfillsEveryPaneRowsCliColumnToClaude() async throws {
        let fixture = try await makeV4EraDatabase()
        let dbPath = fixture.dbURL.path

        let database = try FlightdeckDatabase.open(fileURL: fixture.dbURL, legacyRegistryURL: nil)
        #expect(!database.isReadOnly)
        #expect(database.openWarning == nil, "the migration was quarantined: \(database.openWarning ?? "")")

        #expect(try await sqlite3Query(dbPath, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'cli';") == "1")
        // The value itself, not a count of matches: a count assertion that
        // fails prints "0 == 3" and says nothing about WHAT the column
        // holds, which is the one thing worth knowing when this reddens.
        // `DISTINCT` over three rows collapses to one line when they agree,
        // so this asserts the value and their agreement in one read.
        #expect(try await sqlite3Query(dbPath, "SELECT DISTINCT cli FROM pane;") == "claude")
        // And the count, which is what catches a backfill that reached some
        // rows and not others - the shape `DISTINCT` above would report as a
        // multi-line mismatch but could not attribute.
        #expect(try await sqlite3Query(dbPath, "SELECT count(*) FROM pane WHERE cli = 'claude';") == "3")
        #expect(try await sqlite3Query(dbPath, "SELECT DISTINCT typeof(cli) FROM pane;") == "text")
        // All three rows still present, and still the same three rows: a
        // migration that rebuilt the table would satisfy every assertion
        // above while losing the fixture's identities.
        #expect(try await sqlite3Query(dbPath, "SELECT count(*) FROM pane;") == "3")
        // One id per line, in ordinal order - `group_concat` is deliberately
        // avoided here: SQLite does not define its concatenation order, so
        // an assertion built on it would be pinning an implementation detail
        // of the query planner rather than the row set.
        #expect(
            try await sqlite3Query(dbPath, "SELECT id FROM pane ORDER BY ordinal;") == fixture.paneIDs.joined(separator: "\n"),
            "the v4-era rows themselves must survive the migration untouched"
        )
        #expect(try await sqlite3Query(dbPath, "PRAGMA foreign_key_check;") == "")
    }

    /// **Production edit that makes this fail: change `v5_pane_cli`'s
    /// `DEFAULT 'claude'` to `'codex'`** (or to anything `CLIKind` does not
    /// spell `.claude`), which is the single-character slip that would
    /// silently reclassify every pane a user already had as a Codex pane and
    /// then hand its Claude session id to `codex resume`.
    ///
    /// This is the same claim as the test above, made one layer up, and the
    /// duplication is deliberate: the SQL assertion proves the bytes on disk,
    /// this one proves `PaneRecord`'s decode agrees with them. A `CLIKind`
    /// whose `Codable` conformance disagreed with its raw value would pass
    /// exactly one of the two.
    @Test func aV4EraPaneRowDecodesAsClaudeWithItsOtherColumnsUntouched() async throws {
        let fixture = try await makeV4EraDatabase()

        let database = try FlightdeckDatabase.open(fileURL: fixture.dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let snapshot = try GRDBWorkstreamStore(queue: database.queue).loadAll()

        try #require(snapshot.panes.count == 3, "premise: all three v4-era rows came back through the real store")
        let byOrdinal = snapshot.panes.sorted { $0.ordinal < $1.ordinal }
        #expect(byOrdinal.map { $0.cli } == [CLIKind.claude, .claude, .claude])

        // The migration must not have disturbed anything else on the row.
        // `claudeSessionId` in particular is the first of the two recorded
        // GRDB silent-failure classes (a raw `UUID` column that would encode
        // as a 16-byte BLOB without `databaseUUIDEncodingStrategy`): these
        // three rows were written as lowercase TEXT by raw SQL, so if the
        // decode path ever stopped agreeing with that representation, the
        // ids come back nil rather than wrong, and silently.
        #expect(byOrdinal.map { $0.id.rawValue.uuidString.lowercased() } == fixture.paneIDs)
        #expect(byOrdinal.map { $0.displayName } == ["V4 Pane 0", "V4 Pane 1", "V4 Pane 2"])
        #expect(byOrdinal.map { $0.claudeSessionId?.uuidString.lowercased() } == fixture.sessionIDs)
    }

    // MARK: - The declaration, at the SQLite level rather than the Swift level

    /// **Production edit that makes this fail: drop `NOT NULL` from
    /// `v5_pane_cli`'s `ALTER TABLE`, or drop the `DEFAULT 'claude'`
    /// clause.** Swift cannot observe either loss on its own: `PaneRecord.cli`
    /// is non-optional, so every write through the Codable path supplies a
    /// value whether or not the column would have accepted NULL, and the
    /// column's default is never exercised by that path at all.
    ///
    /// Expected values and where they come from, measured with
    /// `/usr/bin/sqlite3` on 2026-09-19 against a table declared exactly as
    /// the plan's DDL declares it:
    ///
    ///     ALTER TABLE pane ADD COLUMN cli TEXT NOT NULL DEFAULT 'claude';
    ///     SELECT name, type, "notnull", dflt_value FROM pragma_table_info('pane') WHERE name='cli';
    ///     -> cli|TEXT|1|'claude'
    ///
    /// So `notnull` is the integer `1`, and `dflt_value` is the DEFAULT
    /// clause's literal SQL TEXT - seven characters, `'claude'`, the single
    /// quotes included. Neither expectation is read back out of the code
    /// under test.
    @Test func theCliColumnIsDeclaredNotNullWithASqliteLevelDefaultOfClaude() async throws {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)

        try #require(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'cli';") == "1",
            "premise: the column exists at all, so the three assertions below are about its declaration and not about its absence"
        )
        #expect(try await sqlite3Query(dbURL.path, "SELECT type FROM pragma_table_info('pane') WHERE name = 'cli';") == "TEXT")
        #expect(try await sqlite3Query(dbURL.path, "SELECT \"notnull\" FROM pragma_table_info('pane') WHERE name = 'cli';") == "1")
        #expect(try await sqlite3Query(dbURL.path, "SELECT dflt_value FROM pragma_table_info('pane') WHERE name = 'cli';") == "'claude'")
    }

    /// **Production edit that makes this fail: drop `DEFAULT 'claude'` from
    /// `v5_pane_cli`.** The declaration test above pins what the schema says;
    /// this pins what SQLite then does with it, through a write that names
    /// every other column and omits `cli` - which is what a hand-written
    /// repair, a future raw-SQL insert, or a third-party tool touching this
    /// database all look like.
    @Test func aRawInsertOmittingCliGetsClaudeFromSqliteNotFromSwift() async throws {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)

        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Default Holder")
        let paneID = UUID().uuidString.lowercased()
        try await insertV1EraPaneRow(
            dbPath: dbURL.path,
            id: paneID,
            workstreamID: workstream.id.rawValue.uuidString.lowercased(),
            displayName: "Omits cli",
            claudeSessionId: nil,
            ordinal: 0
        )

        try #require(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pane;") == "1", "premise: the INSERT that named no cli column did land a row")
        #expect(try await sqlite3Query(dbURL.path, "SELECT cli FROM pane WHERE id = '\(paneID)';") == "claude")
        #expect(try await sqlite3Query(dbURL.path, "SELECT typeof(cli) FROM pane WHERE id = '\(paneID)';") == "text")
    }

    /// **Production edit that makes this fail: drop `NOT NULL` from
    /// `v5_pane_cli`'s `ALTER TABLE`.**
    ///
    /// The negative assertion is "SQLite refuses the write"; its paired
    /// positive is "and the row still reads `claude` afterwards", because a
    /// refusal that also lost the row would be a different, worse outcome
    /// that a status check alone would score as a pass. The status `19` is
    /// SQLite's `SQLITE_CONSTRAINT`, and the `sqlite3` CLI exits with the
    /// result code it got; measured on 2026-09-19:
    ///
    ///     UPDATE pane SET cli = NULL WHERE id='a';
    ///     -> Error: stepping, NOT NULL constraint failed: pane.cli (19)   status 19
    ///
    /// The assertion is on `status != 0` plus the stderr text rather than on
    /// the literal 19, so a future SQLite that reports the same refusal with
    /// an extended result code still reads as a refusal.
    @Test func theCliColumnRejectsANullAtTheSqliteLevel() async throws {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)

        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Null Refuser")
        let pane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/flightdeck-cli-notnull",
            displayName: "Null Refuser Pane",
            ordinal: 0
        )
        try store.insertPane(pane)
        let paneID = pane.id.rawValue.uuidString.lowercased()
        try #require(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pane WHERE id = '\(paneID)';") == "1", "premise: the row exists before the NULL is attempted")

        let attempt = try await sqlite3Run(dbURL.path, "UPDATE pane SET cli = NULL WHERE id = '\(paneID)';")

        #expect(attempt.status != 0, "SQLite accepted a NULL cli; the column is nullable")
        #expect(attempt.stderr.contains("NOT NULL constraint failed: pane.cli"), "refused, but not for the reason under test: \(attempt.stderr)")
        // Paired positive: refused AND the row survived with its value.
        #expect(try await sqlite3Query(dbURL.path, "SELECT typeof(cli) FROM pane WHERE id = '\(paneID)';") == "text")
        #expect(try await sqlite3Query(dbURL.path, "SELECT cli FROM pane WHERE id = '\(paneID)';") == "claude")
    }

    // MARK: - The second recorded GRDB silent-failure class, applied to this column

    /// **Production edit that makes this fail: give `CLIKind` a hand-written
    /// `Codable` conformance that encodes into a keyed container, or replace
    /// the enum with a one-property wrapper struct** - either turns the
    /// column into `{"rawValue":"codex"}` while every Swift round trip keeps
    /// working. `PaneID` and `WorkstreamID` already guard against this with
    /// `DatabaseValueConvertible`; this is the same hazard arriving on the
    /// first non-UUID typed column in the schema.
    ///
    /// Two panes, not one, and with different CLIs: a fixture with a single
    /// `.codex` pane cannot tell a column that stores the value from a column
    /// that stores a constant.
    @Test func aPanesCliIsStoredAsBareTextNeverAJSONWrappedValue() async throws {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)

        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Both CLIs")
        let claudePane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/flightdeck-cli-claude",
            displayName: "Claude Pane",
            cli: .claude,
            ordinal: 0
        )
        let codexPane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/flightdeck-cli-codex",
            displayName: "Codex Pane",
            cli: .codex,
            ordinal: 1
        )
        try store.insertPane(claudePane)
        try store.insertPane(codexPane)
        let claudeID = claudePane.id.rawValue.uuidString.lowercased()
        let codexID = codexPane.id.rawValue.uuidString.lowercased()
        try #require(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pane;") == "2", "premise: both panes were inserted")

        // The two on-disk representations, which are what a raw-SQL `WHERE
        // cli = 'codex'` and any external tool would see.
        #expect(try await sqlite3Query(dbURL.path, "SELECT cli FROM pane WHERE id = '\(codexID)';") == "codex")
        #expect(try await sqlite3Query(dbURL.path, "SELECT cli FROM pane WHERE id = '\(claudeID)';") == "claude")
        #expect(try await sqlite3Query(dbURL.path, "SELECT DISTINCT typeof(cli) FROM pane;") == "text")
        // Paired positive: the fixture really did write two different values,
        // so the two assertions above are discriminating and not both reading
        // one constant.
        #expect(try await sqlite3Query(dbURL.path, "SELECT count(DISTINCT cli) FROM pane;") == "2")

        // And the values survive a round trip through the real decode path,
        // which is the half a JSON-wrapped column would still pass.
        let reloaded = try store.loadAll().panes.sorted { $0.ordinal < $1.ordinal }
        #expect(reloaded.map { $0.cli } == [CLIKind.claude, .codex])
    }

    // MARK: - Rows ST3 and ST4: one bad cli value must cost one field, never the snapshot

    /// Inserts panes carrying the given raw `cli` strings, bypassing
    /// `CLIKind` entirely by writing the column with raw SQL after the
    /// record insert. That is the only way to produce a value no Swift
    /// enum case can express, which is exactly what rows ST3 and ST4 are
    /// about: a hand-edited row, a downgrade from a build with a third
    /// CLI, or any future value.
    private func makePanesWithRawCLIValues(_ rawValues: [String]) async throws -> (dbURL: URL, store: GRDBWorkstreamStore, paneIDs: [String]) {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Raw CLI Values")

        var paneIDs: [String] = []
        for (index, raw) in rawValues.enumerated() {
            let pane = PaneRecord(
                workstreamId: workstream.id,
                projectId: nil,
                folderPath: "/tmp/flightdeck-raw-cli-\(index)",
                displayName: "Raw \(index)",
                ordinal: index
            )
            try store.insertPane(pane)
            let paneID = pane.id.rawValue.uuidString.lowercased()
            paneIDs.append(paneID)
            let escaped = raw.replacingOccurrences(of: "'", with: "''")
            let run = try await sqlite3Run(dbURL.path, "UPDATE pane SET cli = '\(escaped)' WHERE id = '\(paneID)';")
            try #require(run.status == 0, "setup: writing the raw cli value was rejected: \(run.stderr)")
        }

        try #require(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pane;") == "\(rawValues.count)", "premise: every row was inserted")
        return (dbURL, store, paneIDs)
    }

    /// **Row ST3.** `GRDBWorkstreamStore.loadAll` fetches every pane in one
    /// `PaneRecord.fetchAll`, so a decode that THREW on one unrecognised
    /// `cli` value would take the whole snapshot with it: one hand-edited
    /// row and the user loses every pane they have. The requirement is that
    /// a bad value costs exactly ONE FIELD of ONE ROW.
    ///
    /// The surviving-columns assertions are not padding. The tolerant read
    /// has to leave the rest of the row alone, and `createdAt` in
    /// particular is the column a hand-rolled decoder is most likely to get
    /// wrong, since GRDB applies its own date strategy that a manual
    /// `container.decode(Date.self)` path can silently diverge from.
    ///
    /// Production edit that makes this fail: decode `cli` with
    /// `CLIKind(rawValue:)` directly, or with `container.decode(CLIKind
    /// .self, forKey: .cli)`, either of which throws on `"quux"`.
    @Test func oneUnrecognisedCliValueDegradesThatRowToClaudeWithoutLosingTheSnapshot() async throws {
        let fixture = try await makePanesWithRawCLIValues(["claude", "quux", "codex"])

        let panes = try fixture.store.loadAll().panes.sorted { $0.ordinal < $1.ordinal }

        // The snapshot survived at all. Declared green under the stub: the
        // tolerant-read STRUCTURE is what stops the throw, and it is part
        // of the stub so that every red below is an assertion rather than a
        // thrown error taking the suite's attribution with it.
        #expect(panes.count == 3, "one unrecognised cli value lost the whole pane snapshot")

        #expect(panes.map { $0.cli } == [CLIKind.claude, .claude, .codex])
        // The rest of the degraded row is untouched, which is what makes
        // this a one-field degradation rather than a one-row loss.
        #expect(panes.map { $0.displayName } == ["Raw 0", "Raw 1", "Raw 2"])
        #expect(panes.map { $0.folderPath } == [
            "/tmp/flightdeck-raw-cli-0",
            "/tmp/flightdeck-raw-cli-1",
            "/tmp/flightdeck-raw-cli-2",
        ])
        #expect(panes.map { $0.id.rawValue.uuidString.lowercased() } == fixture.paneIDs)
        #expect(panes.allSatisfy { $0.createdAt.timeIntervalSince1970 > 0 }, "a createdAt decoded as the epoch means the date strategy diverged")
        // And the bad value is still on disk: the read degraded, the write
        // did not silently repair. A repair would hide the drift that
        // caused it, and a future build that DOES know `quux` would find
        // it rewritten to `claude`.
        #expect(try await sqlite3Query(fixture.dbURL.path, "SELECT count(*) FROM pane WHERE cli = 'quux';") == "1")
    }

    /// **Row ST4, the parser trailing-junk row.** Four near-miss spellings,
    /// each chosen to defeat one plausible wrong implementation, asserted
    /// INDIVIDUALLY because an implementation can pass three and fail one:
    ///
    /// - `""` defeats an `isEmpty` guard that then force-unwraps.
    /// - `"codex "` defeats `CLIKind(rawValue: s.trimmingCharacters(...))`,
    ///   which would wrongly ACCEPT it.
    /// - `"codexX"` defeats `hasPrefix`.
    /// - `"CODEX"` defeats `lowercased()`.
    ///
    /// This is the shape `attention-and-hooks.md` records as the reusable
    /// lesson, and it has already bitten this run once: the commit-2
    /// sentinel `"STUB-FlightdeckCodexPath"` CONTAINS `"FlightdeckCodexPath"`
    /// and passed every `contains` assertion on the key.
    ///
    /// The two genuine spellings are the paired positives: without them, an
    /// implementation returning `.claude` for everything passes all four
    /// near-miss assertions while making a Codex pane unlaunchable.
    ///
    /// Production edit that makes this fail: trim, lowercase, or prefix-match
    /// inside `CLIKind.recognised(_:)`.
    @Test func everyNearMissCliSpellingDegradesToClaudeAndTheTwoGenuineOnesDoNot() async throws {
        let fixture = try await makePanesWithRawCLIValues(["", "codex ", "codexX", "CODEX", "codex", "claude"])

        let panes = try fixture.store.loadAll().panes.sorted { $0.ordinal < $1.ordinal }
        try #require(panes.count == 6, "premise: all six rows came back, so the assertions below are about values and not about a lost snapshot")

        #expect(panes.map { $0.cli } == [
            CLIKind.claude, // ""
            .claude,        // "codex "
            .claude,        // "codexX"
            .claude,        // "CODEX"
            .codex,         // "codex", the genuine one
            .claude,        // "claude", the genuine one
        ])
    }

    // MARK: - The column comes from a registered migration, not from an open-time repair

    /// **Production edit that makes this fail: add the column from anywhere
    /// other than a `migrator.registerMigration("v5_pane_cli")` block** - an
    /// `ALTER TABLE` run inside `FlightdeckDatabase.openAndMigrate`, a
    /// `CREATE TABLE IF NOT EXISTS` repair at bootstrap, or a
    /// `UserDefaults`-flag-guarded "have we added it yet" check, which
    /// `FlightdeckSchema`'s own header names as a recorded trap.
    ///
    /// This is not bookkeeping pedantry. `grdb_migrations` is what
    /// `migrator.hasBeenSuperseded(db)` reads, and that call is the entire
    /// enforcement of R11: a database this build wrote must make an OLDER
    /// build go read-only rather than quietly write rows it cannot represent.
    /// A column added outside the migrator leaves no identifier behind, an
    /// older build sees nothing newer than it knows about, and R11 never
    /// fires.
    @Test func theCliColumnComesFromAMigrationRegisteredAsV5PaneCli() async throws {
        let dir = try makeTempDirectory()
        let dbURL = dir.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        try #require(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'cli';") == "1",
            "premise: the column exists, so this test is about where it came from and not about whether it is there"
        )

        #expect(try await sqlite3Query(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v5_pane_cli';") == "1")
        // Paired positive: the five migrations that predate this slice are
        // recorded too, proving this suite is reading the real bookkeeping
        // table and that an empty answer above would mean an absent
        // identifier rather than an absent table.
        #expect(
            try await sqlite3Query(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier IN ('v1', 'v1_import_legacy_json', 'v2_worktree', 'v3_worktree_disk_cleanup', 'v4_window');") == "5"
        )
    }
}
