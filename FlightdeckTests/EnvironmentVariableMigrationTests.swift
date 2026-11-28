import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4, the database half: migration
/// `v6_environment_variable` (fresh create and upgrade from a v5 database),
/// the table's `CHECK` and unique index, the GRDB store's round trip and
/// on-disk encoding, the project-removal cascade, and the V18 byte scan
/// (rows V10, V18, V21, V28; property SP-V4).
///
/// **Reached the way `PaneCLIColumnMigrationTests` reaches `v5_pane_cli`:**
/// through `FlightdeckDatabase.open` for the migration, the app's own store
/// for Swift-side reads and writes, and the stock `/usr/bin/sqlite3` for
/// what only the file can say (a column's declaration, its storage class,
/// a constraint's refusal). No file here writes `import GRDB`.
///
/// Every test uses its OWN temp directory; nothing touches the test host's
/// default database or the user's real one. The secure store is always
/// `FakeSecureValueStore`.
///
/// **Expected DDL facts are the plan's section 4.4 text**, not read back
/// from `FlightdeckSchema`.
@MainActor
@Suite("v6_environment_variable: schema, store, byte scan (Pane Actions slice 4)")
struct EnvironmentVariableMigrationTests {

    // MARK: - Fixtures

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-envvar-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sqlite3(_ dbPath: String, _ sql: String) async throws -> SQLite3CLI.Run {
        try await SQLite3CLI.run(dbPath, sql)
    }

    private func query(_ dbPath: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(dbPath, sql).stdout
    }

    /// Whole seconds, so GRDB's millisecond date text round-trips exactly
    /// and `Equatable` on the record compares the fields that matter.
    private static let fixedDate = Date(timeIntervalSince1970: 1_790_000_000)

    private func openFresh() throws -> (FlightdeckDatabase, URL) {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        return (database, dbURL)
    }

    private func insertProject(_ database: FlightdeckDatabase, id: UUID) throws {
        let store = GRDBProjectRegistryStore(queue: database.queue)
        var snapshot = try store.load()
        snapshot.projects.append(ProjectRecord(id: id, folderPath: "/tmp/flightdeck-envvar-project-\(id.uuidString)", displayName: "P"))
        try store.save(snapshot)
    }

    // MARK: - Fresh create

    /// **The migration exists, is named as the brief requires, and creates
    /// the plan's table.** Columns, types, NOT NULL and primary key per the
    /// plan's DDL; the foreign key cascades from `project`; the unique index
    /// exists. `v6_environment_variable` is recorded after the five earlier
    /// migrations, in registration order.
    ///
    /// `valueBytes` (review finding 4) is checked by
    /// `theSchemaCarriesValueBytesAndTheTombstoneTable` and excluded here,
    /// so this ordered list does not depend on where the column lands.
    ///
    /// Production edit that makes this fail: omit or rename the migration;
    /// drop `NOT NULL` from `isSecure` or `name`; make `projectId`'s foreign
    /// key `SET NULL` (a removed project's variables would silently become
    /// global).
    @Test func aFreshDatabaseHasTheEnvironmentVariableTable() async throws {
        let (database, dbURL) = try openFresh()
        #expect(database.openWarning == nil)
        let path = dbURL.path

        #expect(try await query(path, "SELECT name || ':' || upper(type) || ':' || \"notnull\" || ':' || pk FROM pragma_table_info('environmentVariable') WHERE name <> 'valueBytes' ORDER BY cid;") == """
            id:TEXT:1:1
            projectId:TEXT:0:0
            name:TEXT:1:0
            value:TEXT:0:0
            isSecure:INTEGER:1:0
            createdAt:TEXT:1:0
            """)
        #expect(try await query(path, "SELECT \"table\" || ':' || \"from\" || ':' || \"to\" || ':' || on_delete FROM pragma_foreign_key_list('environmentVariable');") == "project:projectId:id:CASCADE")
        #expect(try await query(path, "SELECT \"unique\" FROM pragma_index_list('environmentVariable') WHERE name = 'idx_envvar_scope_name';") == "1")

        let migrations = try await query(path, "SELECT identifier FROM grdb_migrations ORDER BY rowid;")
            .split(separator: "\n").map(String.init)
        #expect(Array(migrations.prefix(7)) == [
            "v1", "v1_import_legacy_json", "v2_worktree", "v3_worktree_disk_cleanup", "v4_window", "v5_pane_cli", "v6_environment_variable",
        ])
    }

    // MARK: - Upgrade from v5

    /// **A v5 database meets a v6 build.** The fixture stops at
    /// `v5_pane_cli` (premises: no `environmentVariable` table, v5
    /// recorded) and carries a project, a workstream and a shell pane. The
    /// re-open through `FlightdeckDatabase.open` adds the table WITHOUT a
    /// quarantine (an `openWarning` here would mean the migration threw and
    /// the user's database was moved aside), every earlier row survives with
    /// its identity, and a variable can reference the pre-existing project.
    ///
    /// Production edit that makes this fail: a v6 migration that throws on
    /// an existing database (for example, one that re-creates `project`);
    /// or one that is never registered.
    @Test func aV5DatabaseUpgradesWithoutLosingARow() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("flightdeck.sqlite")
        let path = dbURL.path
        try FlightdeckSchema.migrateForTesting(fileURL: dbURL, upTo: "v5_pane_cli")

        let projectID = UUID().uuidString.lowercased()
        let workstreamID = UUID().uuidString.lowercased()
        let paneID = UUID().uuidString.lowercased()
        let seed = try await sqlite3(path, """
            INSERT INTO project (id, folderPath, displayName, defaultBranch, addedAt) VALUES ('\(projectID)', '/tmp/flightdeck-v5-era', 'V5 Project', NULL, '2026-01-01 00:00:00.000');
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt) VALUES ('\(workstreamID)', 'V5 Workstream', 0, 0, '2026-01-01 00:00:00.000');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli) VALUES ('\(paneID)', '\(workstreamID)', '\(projectID)', '/tmp/flightdeck-v5-era', 'V5 Terminal', NULL, 0, '2026-01-01 00:00:00.000', 'shell');
            """)
        try #require(seed.status == 0, "setup: the v5-era seed was rejected: \(seed.stderr)")
        try #require(try await query(path, "SELECT count(*) FROM sqlite_master WHERE name = 'environmentVariable';") == "0", "premise: a v5 database has no environmentVariable table")
        try #require(try await query(path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v5_pane_cli';") == "1", "premise: v5_pane_cli is applied")

        let database = try FlightdeckDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)

        #expect(database.openWarning == nil, "the upgrade quarantined the database: \(database.openWarning ?? "")")
        #expect(!database.isReadOnly)
        #expect(try await query(path, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'environmentVariable';") == "1")
        #expect(try await query(path, "SELECT id FROM project;") == projectID)
        #expect(try await query(path, "SELECT id || ':' || cli FROM pane;") == "\(paneID):shell")
        #expect(try await query(path, "SELECT id FROM workstream;") == workstreamID)

        let insert = try await sqlite3(path, "PRAGMA foreign_keys = ON; INSERT INTO environmentVariable (id, projectId, name, value, isSecure, createdAt) VALUES ('\(UUID().uuidString.lowercased())', '\(projectID)', 'FOO', 'bar', 0, '2026-01-01 00:00:00.000');")
        #expect(insert.status == 0, "a variable for the pre-existing project was rejected: \(insert.stderr)")
    }

    // MARK: - V28: the CHECK

    /// **Row V28, property SP-V4.** The table itself refuses a value on a
    /// secure row, and a missing value on a plain row. Permits in the same
    /// body: a secure row with `NULL` and a plain row with a value are
    /// accepted (which is also the premise that the table exists, so the
    /// refusals are not "no such table").
    ///
    /// Production edit that makes this fail: drop or weaken the `CHECK`.
    @Test func theSchemaRejectsAValueOnASecureRow() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path
        func insert(_ name: String, _ valueLiteral: String, _ isSecure: Int) async throws -> SQLite3CLI.Run {
            try await sqlite3(path, "INSERT INTO environmentVariable (id, projectId, name, value, isSecure, createdAt) VALUES ('\(UUID().uuidString.lowercased())', NULL, '\(name)', \(valueLiteral), \(isSecure), '2026-01-01 00:00:00.000');")
        }

        let securePermit = try await insert("SECURE_OK", "NULL", 1)
        let plainPermit = try await insert("PLAIN_OK", "'v'", 0)
        try #require(securePermit.status == 0, "permit: a secure row with NULL value was rejected: \(securePermit.stderr)")
        try #require(plainPermit.status == 0, "permit: a plain row with a value was rejected: \(plainPermit.stderr)")

        let secureWithValue = try await insert("SECURE_BAD", "'leaked'", 1)
        let plainWithoutValue = try await insert("PLAIN_BAD", "NULL", 0)
        #expect(secureWithValue.status != 0)
        #expect(secureWithValue.stderr.contains("CHECK constraint failed"), "stderr: \(secureWithValue.stderr)")
        #expect(plainWithoutValue.status != 0)
        #expect(plainWithoutValue.stderr.contains("CHECK constraint failed"), "stderr: \(plainWithoutValue.stderr)")
        #expect(try await query(path, "SELECT count(*) FROM environmentVariable WHERE isSecure = 1 AND value IS NOT NULL;") == "0")
    }

    // MARK: - V10: the unique index

    /// **Row V10, the index.** `IFNULL(projectId, ''), name` makes the
    /// global scope ONE scope: a second global `FOO` is refused, which a
    /// plain `UNIQUE(projectId, name)` would allow (SQLite treats NULLs as
    /// distinct). Per-project: a second `FOO` in P is refused; `FOO` in Q is
    /// accepted, as is the first `FOO` in P.
    ///
    /// Production edit that makes this fail: index `(projectId, name)`
    /// without `IFNULL`; or drop the index.
    @Test func aDuplicateNameInOneScopeIsRefusedByTheSchema() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path
        let projectP = UUID().uuidString.lowercased()
        let projectQ = UUID().uuidString.lowercased()
        func insert(_ projectLiteral: String) async throws -> SQLite3CLI.Run {
            try await sqlite3(path, "INSERT INTO environmentVariable (id, projectId, name, value, isSecure, createdAt) VALUES ('\(UUID().uuidString.lowercased())', \(projectLiteral), 'FOO', 'v', 0, '2026-01-01 00:00:00.000');")
        }

        let firstGlobal = try await insert("NULL")
        try #require(firstGlobal.status == 0, "permit: the first global FOO was rejected: \(firstGlobal.stderr)")
        let secondGlobal = try await insert("NULL")
        #expect(secondGlobal.status != 0)
        #expect(secondGlobal.stderr.contains("UNIQUE constraint failed"), "stderr: \(secondGlobal.stderr)")

        #expect(try await insert("'\(projectP)'").status == 0)
        #expect(try await insert("'\(projectP)'").status != 0)
        #expect(try await insert("'\(projectQ)'").status == 0)
        #expect(try await query(path, "SELECT count(*) FROM environmentVariable;") == "3")
    }

    // MARK: - The store: round trip and on-disk encoding

    /// **The GRDB store round-trips, with ids as lowercase TEXT.** GRDB's
    /// default UUID encoding is a 16-byte BLOB, which a raw
    /// SQL lookup, a foreign key to `project.id` (TEXT) and the Keychain
    /// account (the lowercase id) would all silently fail to match. So the
    /// storage class and the text are read from the file, not only through
    /// Swift. Update and delete round-trip too.
    ///
    /// Production edit that makes this fail: drop
    /// `databaseUUIDEncodingStrategy(for:)` from `EnvironmentVariableRecord`
    /// (the project row's foreign key then rejects the insert, or the ids
    /// read back as `blob`); or any no-op store method.
    @Test func theStoreRoundTripsWithLowercaseTextIDs() async throws {
        let (database, dbURL) = try openFresh()
        let path = dbURL.path
        let projectID = UUID()
        try insertProject(database, id: projectID)
        let store = GRDBEnvironmentVariableStore(queue: database.queue)
        let global = EnvironmentVariableRecord(projectId: nil, name: "PLAIN", value: "p", isSecure: false, createdAt: Self.fixedDate)
        let scoped = EnvironmentVariableRecord(projectId: projectID, name: "TOKEN", value: nil, isSecure: true, createdAt: Self.fixedDate)

        try store.insert(global)
        try store.insert(scoped)
        let loaded = try store.loadAll()

        #expect(loaded.count == 2)
        #expect(loaded.first { $0.id == global.id } == global)
        #expect(loaded.first { $0.id == scoped.id } == scoped)
        #expect(try await query(path, "SELECT typeof(id) || ':' || id || ':' || typeof(projectId) || ':' || projectId FROM environmentVariable WHERE name = 'TOKEN';")
            == "text:\(scoped.id.uuidString.lowercased()):text:\(projectID.uuidString.lowercased())")

        var edited = global
        edited.value = "p2"
        try store.update(edited)
        try store.delete(id: scoped.id)
        #expect(try store.loadAll() == [edited])
    }

    /// **`checkpointAndTruncate()` empties the WAL** (row V18 step 3). After
    /// the migrations and a write the `-wal` file is non-empty (premise);
    /// after the checkpoint it is zero bytes.
    ///
    /// Production edit that makes this fail: a `PASSIVE` checkpoint (the WAL
    /// keeps its frames), or a no-op.
    @Test func checkpointAndTruncateEmptiesTheWAL() throws {
        let (database, dbURL) = try openFresh()
        let store = GRDBEnvironmentVariableStore(queue: database.queue)
        let walPath = dbURL.path + "-wal"
        try store.insert(EnvironmentVariableRecord(projectId: nil, name: "FOO", value: "v", isSecure: false, createdAt: Self.fixedDate))
        let before = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size] as? Int) ?? nil
        try #require((before ?? 0) > 0, "premise: the WAL holds frames before the checkpoint (size \(String(describing: before)))")

        try store.checkpointAndTruncate()

        let after = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size] as? Int) ?? nil
        #expect(after == 0)
    }

    // MARK: - V21: removing a project, under the tombstone rule

    /// **Row V21, the database half, rewritten for the tombstone rule.**
    /// Over the real GRDB stores: `prepareForProjectRemoval` (wired here to
    /// `onWillRemoveProject`, as `PaneWorkspace` must wire it) tombstones
    /// the project's secure account while its row still exists; the project
    /// row's deletion then removes its variable rows by `ON DELETE CASCADE`;
    /// the sweep (wired to `onDidRemoveProject`) deletes exactly that
    /// project's item and removes its tombstone. The global secure variable
    /// and its item survive, and so does an untracked item nothing marked.
    /// `EnvironmentSpawnWiringTests.removingAProjectSweepsItsSecureValues`
    /// is what proves `PaneWorkspace` wires both hooks.
    ///
    /// Production edit that makes this fail: `SET NULL` instead of
    /// `CASCADE`; tombstone from the in-memory list instead of the store;
    /// call `onWillRemoveProject` after `persist()` (the rows are gone and
    /// nothing is tombstoned); or sweep by listing the Keychain.
    @Test func removingAProjectRemovesItsRowsAndItsKeychainItems() throws {
        let (database, _) = try openFresh()
        let projectFolder = try makeTempDirectory()
        let projects = ProjectRegistry(store: GRDBProjectRegistryStore(queue: database.queue), isReadOnly: false, branchProbe: { _ in
            GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        })
        projects.load()
        guard case .success(let project) = projects.addProject(folderPath: projectFolder.path, displayName: "Doomed") else {
            Issue.record("setup: could not add the project")
            return
        }

        let store = GRDBEnvironmentVariableStore(queue: database.queue)
        let secure = FakeSecureValueStore()
        let scoped = EnvironmentVariableRecord(projectId: project.id, name: "TOKEN", value: nil, isSecure: true, createdAt: Self.fixedDate, valueBytes: 14)
        let global = EnvironmentVariableRecord(projectId: nil, name: "KEEP", value: nil, isSecure: true, createdAt: Self.fixedDate, valueBytes: 4)
        try store.insert(scoped)
        try store.insert(global)
        let untracked = UUID().uuidString.lowercased()
        secure.seed(account: scoped.id.environmentAccount, value: "project-secret")
        secure.seed(account: global.id.environmentAccount, value: "kept")
        secure.seed(account: untracked, value: "untracked")
        let environment = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: true)
        environment.load()
        try #require(try store.loadAll().count == 2, "premise: both rows are stored")

        var willRemove: [UUID] = []
        var didRemove: [UUID] = []
        projects.onWillRemoveProject = { id in
            willRemove.append(id)
            environment.prepareForProjectRemoval(projectID: id)
        }
        projects.onDidRemoveProject = { id in
            didRemove.append(id)
            environment.sweepOrphanedSecureValues()
        }
        projects.remove(id: project.id)

        #expect(willRemove == [project.id])
        #expect(didRemove == [project.id])
        #expect(try store.loadAll().map(\.id) == [global.id])
        #expect(secure.items == [global.id.environmentAccount: "kept", untracked: "untracked"])
        #expect(try store.loadTombstones().isEmpty)
    }

    /// **The tombstone store round-trips, and a row change and its tombstone
    /// commit together.** `delete(id:tombstoningAccount:)` removes the row
    /// and leaves the tombstone; `insertTombstone`/`deleteTombstone` add
    /// and remove one; `tombstoneSecureAccounts(projectID:)` marks exactly
    /// that project's SECURE rows (not its plain rows, not another
    /// project's). Each is read back through `/usr/bin/sqlite3` as well, as
    /// lowercase TEXT in `environment_secret_tombstone`.
    ///
    /// Production edit that makes this fail: any no-op tombstone method;
    /// write the tombstone in a separate transaction that a failure between
    /// the two could lose; tombstone plain rows.
    @Test func theTombstoneStoreRoundTrips() async throws {
        let (database, dbURL) = try openFresh()
        let projectID = UUID()
        try insertProject(database, id: projectID)
        let store = GRDBEnvironmentVariableStore(queue: database.queue)
        let secureRow = EnvironmentVariableRecord(projectId: projectID, name: "S", value: nil, isSecure: true, createdAt: Self.fixedDate, valueBytes: 1)
        let plainRow = EnvironmentVariableRecord(projectId: projectID, name: "P", value: "p", isSecure: false, createdAt: Self.fixedDate, valueBytes: 1)
        let deleted = EnvironmentVariableRecord(projectId: nil, name: "D", value: nil, isSecure: true, createdAt: Self.fixedDate, valueBytes: 1)
        try store.insert(secureRow)
        try store.insert(plainRow)
        try store.insert(deleted)

        try store.delete(id: deleted.id, tombstoningAccount: deleted.id.environmentAccount)
        #expect(try store.loadAll().contains { $0.id == deleted.id } == false)
        #expect(try store.loadTombstones() == [deleted.id.environmentAccount])

        try store.deleteTombstone(account: deleted.id.environmentAccount)
        let standalone = UUID().environmentAccount
        try store.insertTombstone(account: standalone)
        try store.tombstoneSecureAccounts(projectID: projectID)

        #expect(Set(try store.loadTombstones()) == [standalone, secureRow.id.environmentAccount])
        let onDisk = try await query(dbURL.path, "SELECT account FROM environment_secret_tombstone ORDER BY account;")
        #expect(onDisk == [standalone, secureRow.id.environmentAccount].sorted().joined(separator: "\n"))
    }

    // MARK: - Review finding 4: valueBytes on disk

    /// **Review finding 4, the schema.** `v6_environment_variable` (edited
    /// in place, it is unreleased) gains a nullable `valueBytes INTEGER`
    /// that refuses a negative value, and the
    /// `environment_secret_tombstone` table with `account TEXT PRIMARY KEY
    /// NOT NULL` and `createdAt DATETIME NOT NULL` (the coordinator's DDL).
    /// Permits in the same body: `valueBytes` 0 and NULL are accepted.
    ///
    /// Production edit that makes this fail: omit the column, the table,
    /// or the non-negative `CHECK`.
    @Test func theSchemaCarriesValueBytesAndTheTombstoneTable() async throws {
        let (_, dbURL) = try openFresh()
        let path = dbURL.path

        #expect(try await query(path, "SELECT upper(type) || ':' || \"notnull\" FROM pragma_table_info('environmentVariable') WHERE name = 'valueBytes';") == "INTEGER:0")
        #expect(try await query(path, "SELECT name || ':' || upper(type) || ':' || \"notnull\" || ':' || pk FROM pragma_table_info('environment_secret_tombstone') ORDER BY cid;") == """
            account:TEXT:1:1
            createdAt:DATETIME:1:0
            """)

        func insert(_ bytesLiteral: String) async throws -> SQLite3CLI.Run {
            try await sqlite3(path, "INSERT INTO environmentVariable (id, projectId, name, value, isSecure, createdAt, valueBytes) VALUES ('\(UUID().uuidString.lowercased())', NULL, 'V\(UUID().uuidString.prefix(8))', NULL, 1, '2026-01-01 00:00:00.000', \(bytesLiteral));")
        }
        let zero = try await insert("0")
        let null = try await insert("NULL")
        try #require(zero.status == 0, "permit: valueBytes 0 was rejected: \(zero.stderr)")
        try #require(null.status == 0, "permit: valueBytes NULL was rejected: \(null.stderr)")
        let negative = try await insert("-1")
        #expect(negative.status != 0)
        #expect(negative.stderr.contains("CHECK constraint failed"), "stderr: \(negative.stderr)")
    }

    /// **Review finding 4, a secure row stores its length.** A secure add
    /// through the registry over the real store writes the value's UTF-8
    /// byte count to `valueBytes` on disk, and never the value. The value is
    /// 12 copies of `é` (U+00E9): 12 characters, 24 bytes.
    ///
    /// Production edit that makes this fail: leave `valueBytes` out of the
    /// record's persisted columns; or record the character count.
    @Test func aSecureRowStoresItsValueLengthOnDisk() async throws {
        let (database, dbURL) = try openFresh()
        let secure = FakeSecureValueStore()
        let registry = EnvironmentRegistry(store: GRDBEnvironmentVariableStore(queue: database.queue), secureStore: secure, isReadOnly: false, sweepPermitted: false)
        registry.load()

        #expect(registry.add(name: "TOKEN", value: String(repeating: "\u{00E9}", count: 12), isSecure: true, projectID: nil) == nil)

        #expect(try await query(dbURL.path, "SELECT coalesce(value, 'NULL') || ':' || valueBytes FROM environmentVariable WHERE name = 'TOKEN';") == "NULL:24")
    }

    // MARK: - V18: no copy left in the database files

    /// The unique marker a byte scan looks for, and the value it heads.
    /// **Why the 2,000-byte tail (measured, 2026-09-23, sqlite3 3.51.0 on
    /// the test author's machine, the connection held open as GRDB holds
    /// it):** a short value updated to `NULL` has its freed cell reused by
    /// the new, smaller cell, which overwrites the value's bytes whether or
    /// not `secure_delete` is on, so the plan's own control (`"FDSECRET-" +
    /// UUID`, 45 bytes) finds nothing without `secure_delete` either and
    /// would record a premise failure forever. With a 2,000-byte tail the
    /// residue survives in the database file after the checkpoint with
    /// `secure_delete` OFF and is gone with it ON; without the checkpoint it
    /// survives in the WAL either way.
    private static func secretValue() -> (marker: String, value: String) {
        let marker = "FDSECRET-\(UUID().uuidString)"
        return (marker, marker + "-" + String(repeating: "x", count: 2_000))
    }

    private static func filesContain(_ marker: String, databaseURL: URL) throws -> Bool {
        let needle = Data(marker.utf8)
        for path in [databaseURL.path, databaseURL.path + "-wal"] where FileManager.default.fileExists(atPath: path) {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            if bytes.range(of: needle) != nil { return true }
        }
        return false
    }

    /// Stores a plain variable through `store`, loads a registry over it,
    /// and toggles it secure. Returns the row id.
    private func storePlainThenToggleSecure(store: GRDBEnvironmentVariableStore, secure: FakeSecureValueStore, value: String, databaseURL: URL, marker: String) throws -> UUID {
        let row = EnvironmentVariableRecord(projectId: nil, name: "TOKEN", value: value, isSecure: false, createdAt: Self.fixedDate)
        try store.insert(row)
        try #require(try Self.filesContain(marker, databaseURL: databaseURL), "premise: the plain value is visible to the byte scan before the toggle")
        let registry = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: false)
        registry.load()
        _ = registry.setSecure(id: row.id, true)
        return row.id
    }

    /// **Row V18, property SP-V4: toggling to secure leaves no copy in the
    /// database files.** A plain value is stored, then toggled secure
    /// through the registry over the production database configuration;
    /// the raw bytes of `flightdeck.sqlite` and `flightdeck.sqlite-wal`
    /// then contain no occurrence of it, and the fake secure store holds
    /// exactly the value under the row id.
    ///
    /// **Positive control first (the plan's own requirement).** The same
    /// steps against a database identical but for `secure_delete = OFF`
    /// DO leave the bytes: only then does the absence below mean anything.
    /// The control's database is opened by
    /// `FlightdeckSchema.environmentVariableStoreForTesting(secureDelete:
    /// false)`, never by production code.
    ///
    /// Production edit that makes this fail: omit `PRAGMA secure_delete =
    /// ON` from `FlightdeckDatabase.makeConfiguration()`; skip the
    /// checkpoint; or leave the value on the row.
    @Test func togglingToSecureLeavesNoCopyInTheDatabaseFiles() throws {
        let controlDirectory = try makeTempDirectory()
        let controlURL = controlDirectory.appendingPathComponent("flightdeck.sqlite")
        let control = Self.secretValue()
        let controlStore = try FlightdeckSchema.environmentVariableStoreForTesting(fileURL: controlURL, secureDelete: false)
        _ = try storePlainThenToggleSecure(store: controlStore, secure: FakeSecureValueStore(), value: control.value, databaseURL: controlURL, marker: control.marker)
        try #require(try Self.filesContain(control.marker, databaseURL: controlURL), "positive control: without secure_delete the toggled value's bytes should remain; the byte scan cannot see a residue, so its absence below proves nothing")

        let (database, dbURL) = try openFresh()
        let secret = Self.secretValue()
        let secure = FakeSecureValueStore()
        let rowID = try storePlainThenToggleSecure(store: GRDBEnvironmentVariableStore(queue: database.queue), secure: secure, value: secret.value, databaseURL: dbURL, marker: secret.marker)

        #expect(try Self.filesContain(secret.marker, databaseURL: dbURL) == false)
        #expect(secure.items == [rowID.environmentAccount: secret.value])
    }
}
