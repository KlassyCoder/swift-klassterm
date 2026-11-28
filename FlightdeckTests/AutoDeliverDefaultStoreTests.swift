import Foundation
import Observation
import Testing
@testable import Flightdeck

/// Auto-Deliver Default Setting, Batch A: migration
/// `v14_peer_auto_deliver_default`, the store's three-state per-pane
/// override plus the global default, and `MessageCenter`'s readers and
/// setters over them. Rows AD1, AD2, AD14-AD20 and AD26 of the plan's
/// recovery matrix (`Ship Runs/2026-11-24 Auto-Deliver Default Setting -
/// Plan.md`).
///
/// Expected SQL values are literals copied from the plan's step 1 DDL
/// (`DEFAULT 0`, `CHECK (... IN (0, 1))`), never derived from the
/// migration. Raw SQL runs through `SQLite3CLI` (off the main thread). GRDB
/// fixtures use real `workstream` and `pane` rows inserted through the
/// production workstream store or, for the v13 fixture, by raw SQL. No file here writes
/// `import GRDB`.
@MainActor
@Suite("Auto-deliver default: schema, store and center (Batch A)")
struct AutoDeliverDefaultStoreTests {
    private typealias F = PeerMessagingFixtures
    private let t0 = PeerMessagingFixtures.t0

    final class Fired {
        var count = 0
    }

    private func makeDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-auto-deliver-default-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func query(_ path: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(path, sql).stdout
    }

    /// A fully migrated database with one workstream and three panes,
    /// created through the production workstream store.
    private func openWithThreePanes() throws -> (database: FlightdeckDatabase, url: URL, a: PaneID, b: PaneID, c: PaneID) {
        let url = try makeDatabaseURL()
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreams.createWorkstream(name: "Alpha")
        let a = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/auto-deliver-a", displayName: "Alice", ordinal: 0)
        let b = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/auto-deliver-b", displayName: "Bert", ordinal: 1)
        let c = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/auto-deliver-c", displayName: "Cleo", ordinal: 2)
        _ = try workstreams.insertPane(a)
        _ = try workstreams.insertPane(b)
        _ = try workstreams.insertPane(c)
        return (database, url, a.id, b.id, c.id)
    }

    private static let defaultColumnCountSQL =
        "SELECT count(*) FROM pragma_table_info('appState') WHERE name = 'autoDeliverWhenIdleDefault';"

    // MARK: - AD1, SP-AD10

    /// **Row AD1, SP-AD10.** A fresh database records
    /// `v14_peer_auto_deliver_default`, and `appState.autoDeliverWhenIdleDefault`
    /// is declared `DEFAULT 0` and reads `0`. The store loads `false`; a
    /// center over it reads the default OFF and every pane (no override)
    /// OFF. Paired positive: setting the default ON through the center
    /// returns `true`, writes `1` to disk, and the same pane then reads ON,
    /// so the OFF reading is not the only value the fixture can produce.
    ///
    /// Production edit that makes this fail: register no `v14` migration;
    /// declare the column `DEFAULT 1`; make the center's default setter not
    /// write the store.
    @Test func aFreshDatabaseDefaultsAutoDeliverOff() async throws {
        let (database, url, _, b, _) = try openWithThreePanes()
        try #require(!database.isReadOnly, "fixture premise: a fresh database is writable")
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v14_peer_auto_deliver_default';") == "1")
        #expect(try await query(url.path, "SELECT dflt_value FROM pragma_table_info('appState') WHERE name = 'autoDeliverWhenIdleDefault';") == "0")
        #expect(try await query(url.path, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "0")

        let store = GRDBPeerMessageStore(queue: database.queue)
        #expect(try store.loadAutoDeliverDefault() == false)
        #expect(try store.loadAutoDeliverOverrides().isEmpty)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.autoDeliverWhenIdleDefault == false)
        #expect(center.autoDeliverOverride(paneID: b) == nil)
        #expect(center.autoDeliverWhenIdle(paneID: b) == false)

        // Paired positive.
        #expect(center.setAutoDeliverWhenIdleDefault(true))
        #expect(try await query(url.path, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1")
        #expect(center.autoDeliverWhenIdle(paneID: b))
        #expect(try await query(url.path, "SELECT count(*) FROM panePeerMessaging;") == "0", "SP-AD2: the default writes no per-pane row")
    }

    // MARK: - AD2

    /// **Row AD2.** A genuine v13 database (pane A with an explicit 0, pane
    /// B with an explicit 1, pane C with no row) upgrades: `v14` is
    /// recorded, the default reads 0, both `panePeerMessaging` rows read
    /// back exactly as seeded, and the store loads them as two explicit
    /// overrides, OFF included (`[a: false, b: true]`). A center over it
    /// reads A's override OFF, B's ON, and C as following the default (no
    /// override, effective OFF).
    ///
    /// Production edit that makes this fail: register no `v14`; select only
    /// `autoDeliverWhenIdle = 1` in the overrides loader; a data migration
    /// deleting rows that hold 0.
    @Test func aV13DatabaseUpgradesKeepingEveryPaneChoice() async throws {
        let url = try makeDatabaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v13_peer_message")
        let workstream = UUID().uuidString.lowercased()
        let a = PaneID()
        let b = PaneID()
        let c = PaneID()
        let seed = try await SQLite3CLI.run(url.path, """
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt) VALUES ('\(workstream)', 'Alpha', 0, 0, '2026-01-01 00:00:00.000');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle, kind)
              VALUES ('\(F.lower(a))', '\(workstream)', NULL, '/tmp/v13 a', 'V13 A', NULL, 0, '2026-01-01 00:00:00.000', 'claude', NULL, 'terminal');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle, kind)
              VALUES ('\(F.lower(b))', '\(workstream)', NULL, '/tmp/v13 b', 'V13 B', NULL, 1, '2026-01-01 00:00:00.000', 'claude', NULL, 'terminal');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle, kind)
              VALUES ('\(F.lower(c))', '\(workstream)', NULL, '/tmp/v13 c', 'V13 C', NULL, 2, '2026-01-01 00:00:00.000', 'claude', NULL, 'terminal');
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(a))', 0);
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(b))', 1);
            """)
        try #require(seed.status == 0, "fixture premise: v13 rows were not seeded: \(seed.stderr)")
        try #require(try await query(url.path, Self.defaultColumnCountSQL) == "0", "fixture premise: v13 has no default column")
        try #require(try await query(url.path, "SELECT count(*) FROM panePeerMessaging;") == "2", "fixture premise: two v13 setting rows")

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(database.openWarning == nil)
        #expect(!database.isReadOnly)
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v14_peer_auto_deliver_default';") == "1")
        #expect(try await query(url.path, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "0")
        #expect(try await query(url.path, "SELECT paneId || '|' || autoDeliverWhenIdle FROM panePeerMessaging ORDER BY autoDeliverWhenIdle;")
            == "\(F.lower(a))|0\n\(F.lower(b))|1")

        let store = GRDBPeerMessageStore(queue: database.queue)
        #expect(try store.loadAutoDeliverOverrides() == [a: false, b: true])
        let center = MessageCenter(store: store, isReadOnly: database.isReadOnly)
        center.load(now: t0)
        #expect(center.autoDeliverOverride(paneID: a) == false)
        #expect(center.autoDeliverOverride(paneID: b) == true)
        #expect(center.autoDeliverOverride(paneID: c) == nil)
        #expect(center.autoDeliverWhenIdle(paneID: a) == false)
        #expect(center.autoDeliverWhenIdle(paneID: b))
        #expect(center.autoDeliverWhenIdle(paneID: c) == false)
    }

    // MARK: - AD14, SP-AD5

    /// **Row AD14, SP-AD5 (R11).** On a read-only center, the default
    /// setter, a pane toggle (ON), and "Use Default" (`nil`) on a pane that
    /// already holds an override each return `false`, write nothing to the
    /// store, leave memory as it was, and leave `revision` unchanged.
    /// Paired permit: the same three calls on a writable center over a
    /// store seeded identically each return `true`, write the store, and
    /// bump `revision` once each.
    ///
    /// The Settings switch's `.disabled(...)` half of this row is a view
    /// property, covered by Batch C's source scan, not here.
    ///
    /// Production edit that makes this fail: drop `!isReadOnly` from
    /// `setAutoDeliverWhenIdleDefault` or from the `nil` path of
    /// `setAutoDeliverWhenIdle`; assign memory before the store write.
    @Test func theDefaultAndOverridesAreRefusedWhenReadOnly() throws {
        let b = PaneID()
        let c = PaneID()

        // Refusal.
        let readOnlyStore = InMemoryPeerMessageStore()
        try readOnlyStore.setAutoDeliver(paneID: c, true)
        try #require(try readOnlyStore.loadAutoDeliverOverrides() == [c: true], "fixture premise: c holds an override")
        let readOnly = MessageCenter(store: readOnlyStore, isReadOnly: true)
        readOnly.load(now: t0)
        let r0 = readOnly.revision
        #expect(readOnly.setAutoDeliverWhenIdleDefault(true) == false)
        #expect(readOnly.setAutoDeliverWhenIdle(paneID: b, true) == false)
        #expect(readOnly.setAutoDeliverWhenIdle(paneID: c, nil) == false)
        #expect(readOnly.revision == r0)
        #expect(try readOnlyStore.loadAutoDeliverDefault() == false)
        #expect(try readOnlyStore.loadAutoDeliverOverrides() == [c: true])
        #expect(readOnly.autoDeliverWhenIdleDefault == false)
        #expect(readOnly.autoDeliverOverride(paneID: b) == nil)
        #expect(readOnly.autoDeliverOverride(paneID: c) == true)

        // Permit.
        let writableStore = InMemoryPeerMessageStore()
        try writableStore.setAutoDeliver(paneID: c, true)
        let writable = MessageCenter(store: writableStore, isReadOnly: false)
        writable.load(now: t0)
        let w0 = writable.revision
        #expect(writable.setAutoDeliverWhenIdleDefault(true))
        #expect(writable.revision == w0 + 1)
        #expect(writable.setAutoDeliverWhenIdle(paneID: b, true))
        #expect(writable.revision == w0 + 2)
        #expect(writable.setAutoDeliverWhenIdle(paneID: c, nil))
        #expect(writable.revision == w0 + 3)
        #expect(try writableStore.loadAutoDeliverDefault() == true)
        #expect(try writableStore.loadAutoDeliverOverrides() == [b: true])
        #expect(writable.autoDeliverWhenIdleDefault)
        #expect(writable.autoDeliverOverride(paneID: b) == true)
        #expect(writable.autoDeliverOverride(paneID: c) == nil)
    }

    // MARK: - AD15, SP-AD6

    /// **Row AD15, SP-AD6.** A read-only center over a store whose default
    /// is ON and whose pane B holds an ON override, with a queued message
    /// for B loaded, still DISPLAYS the stored truth (default ON, B ON, C
    /// ON by following the default) but `autoDeliverMayNudge` is `false`
    /// for both. Paired positive: a writable center over the same store
    /// says `true` for both.
    ///
    /// Production edit that makes this fail: drop `!isReadOnly` from
    /// `autoDeliverMayNudge`; make the read-only center hide the stored
    /// value instead of refusing to act on it.
    @Test func autoDeliverMayNudgeIsFalseWhenReadOnly() throws {
        let a = PaneID()
        let b = PaneID()
        let c = PaneID()
        let store = InMemoryPeerMessageStore()
        try store.setAutoDeliver(paneID: b, true)
        try store.setAutoDeliverDefault(true)
        _ = try store.insert(F.record(from: a, to: b, state: .queued, createdAt: t0))
        try #require(try store.loadAutoDeliverOverrides() == [b: true], "fixture premise: B holds an ON override")
        #expect(try store.loadAutoDeliverDefault() == true, "fixture premise: the stored default is ON")

        let readOnly = MessageCenter(store: store, isReadOnly: true)
        readOnly.load(now: t0)
        try #require(readOnly.isReadOnly, "fixture premise: the center is read-only")
        #expect(readOnly.waitingCounts(for: [b], at: t0) == [b: 1], "premise: the queued row was loaded")
        #expect(readOnly.autoDeliverWhenIdleDefault)
        #expect(readOnly.autoDeliverWhenIdle(paneID: b))
        #expect(readOnly.autoDeliverWhenIdle(paneID: c))
        #expect(readOnly.autoDeliverMayNudge(paneID: b) == false)
        #expect(readOnly.autoDeliverMayNudge(paneID: c) == false)

        // Paired positive.
        let writable = MessageCenter(store: store, isReadOnly: false)
        writable.load(now: t0)
        #expect(writable.autoDeliverMayNudge(paneID: b))
        #expect(writable.autoDeliverMayNudge(paneID: c))
    }

    // MARK: - AD16, SP-AD5

    /// **Row AD16, SP-AD5.** While the store's setting writes throw, the
    /// default setter, a pane toggle and "Use Default" each return `false`
    /// and change neither memory nor `revision`, including when a value is
    /// already held (default ON, B overridden OFF), so a memory-first write
    /// is visible. Paired permit: with writes succeeding, the same calls
    /// return `true` and move memory and `revision`.
    ///
    /// Production edit that makes this fail: assign `autoDeliverDefault` or
    /// the override in memory before the store write, or bump `revision`
    /// on a failed write.
    @Test func aFailedSettingWriteChangesNothing() throws {
        let b = PaneID()
        let store = HookedPeerMessageStore()
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)

        store.failSettingWrites = true
        let r0 = center.revision
        #expect(center.setAutoDeliverWhenIdleDefault(true) == false)
        #expect(center.setAutoDeliverWhenIdle(paneID: b, true) == false)
        #expect(center.setAutoDeliverWhenIdle(paneID: b, nil) == false)
        #expect(center.revision == r0)
        #expect(center.autoDeliverWhenIdleDefault == false)
        #expect(center.autoDeliverOverride(paneID: b) == nil)
        #expect(try store.inner.loadAutoDeliverOverrides().isEmpty)

        // Permit.
        store.failSettingWrites = false
        #expect(center.setAutoDeliverWhenIdleDefault(true))
        #expect(center.setAutoDeliverWhenIdle(paneID: b, false))
        #expect(center.revision == r0 + 2)
        #expect(center.autoDeliverWhenIdleDefault)
        #expect(center.autoDeliverOverride(paneID: b) == false)

        // A failure over held values leaves them held.
        store.failSettingWrites = true
        let r1 = center.revision
        #expect(center.setAutoDeliverWhenIdleDefault(false) == false)
        #expect(center.setAutoDeliverWhenIdle(paneID: b, nil) == false)
        #expect(center.setAutoDeliverWhenIdle(paneID: b, true) == false)
        #expect(center.revision == r1)
        #expect(center.autoDeliverWhenIdleDefault)
        #expect(center.autoDeliverOverride(paneID: b) == false)
        #expect(center.autoDeliverWhenIdle(paneID: b) == false)
    }

    // MARK: - AD17

    /// **Row AD17.** With the `appState` row present, the store writes the
    /// default (reads back `1`). With the row deleted (a hand-edited
    /// database), `setAutoDeliverDefault` throws `.appStateRowMissing`, the
    /// loader reads `false` without throwing (not the stale `1`), and the
    /// center's setter returns `false` with `revision` unchanged.
    ///
    /// Production edit that makes this fail: drop the `changesCount == 1`
    /// guard (an `UPDATE` matching no row silently succeeds); make the
    /// loader throw or trap on a missing row.
    @Test func aMissingAppStateRowFailsTheWriteAndReadsOff() async throws {
        let (database, url, _, _, _) = try openWithThreePanes()
        let store = GRDBPeerMessageStore(queue: database.queue)

        // Paired positive: the row is present.
        try store.setAutoDeliverDefault(true)
        #expect(try await query(url.path, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1")
        #expect(try store.loadAutoDeliverDefault() == true)

        let delete = try await SQLite3CLI.run(url.path, "DELETE FROM appState;")
        try #require(delete.status == 0, "fixture premise: \(delete.stderr)")
        try #require(try await query(url.path, "SELECT count(*) FROM appState;") == "0", "fixture premise: the appState row is gone")

        #expect(throws: PeerMessageStoreError.appStateRowMissing) {
            try store.setAutoDeliverDefault(false)
        }
        #expect(try store.loadAutoDeliverDefault() == false)

        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let r0 = center.revision
        #expect(center.autoDeliverWhenIdleDefault == false)
        #expect(center.setAutoDeliverWhenIdleDefault(true) == false)
        #expect(center.revision == r0)
        #expect(center.autoDeliverWhenIdleDefault == false)
    }

    // MARK: - AD18

    /// **Row AD18.** When the default cannot be read (its column absent, as
    /// in a v13-shaped `appState`), the store's loader throws, and a center
    /// loading over it reads the default OFF while still loading every
    /// override (A explicit OFF, B explicit ON): one failing read never
    /// discards the other.
    ///
    /// Fixture: a fully migrated database whose default column is set to 1
    /// and then dropped by raw SQL, rather than a store over a database
    /// migrated only to v13 as the plan words it; tests here never write
    /// `import GRDB`, so a `DatabaseQueue` can only come from
    /// `FlightdeckDatabase.open`. The resulting `appState` has v13's
    /// columns. Before the migration exists the column is already absent
    /// and the drop is skipped.
    ///
    /// Production edit that makes this fail: load both values inside one
    /// `do`/`try?` so the default's failure empties the overrides; make the
    /// default loader swallow a SQL error and return a cached value.
    @Test func aDefaultThatCannotBeReadIsOff() async throws {
        let (database, url, a, b, c) = try openWithThreePanes()
        let seed = try await SQLite3CLI.run(url.path, """
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(a))', 0);
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(b))', 1);
            """)
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        if try await query(url.path, Self.defaultColumnCountSQL) == "1" {
            let drop = try await SQLite3CLI.run(url.path, """
                UPDATE appState SET autoDeliverWhenIdleDefault = 1 WHERE id = 1;
                ALTER TABLE appState DROP COLUMN autoDeliverWhenIdleDefault;
                """)
            try #require(drop.status == 0, "fixture premise: the default column was not dropped: \(drop.stderr)")
        }
        try #require(try await query(url.path, Self.defaultColumnCountSQL) == "0", "fixture premise: the default column is absent")

        let store = GRDBPeerMessageStore(queue: database.queue)
        #expect(throws: (any Error).self) {
            _ = try store.loadAutoDeliverDefault()
        }
        #expect(try store.loadAutoDeliverOverrides() == [a: false, b: true])

        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.autoDeliverWhenIdleDefault == false)
        #expect(center.autoDeliverOverride(paneID: a) == false)
        #expect(center.autoDeliverOverride(paneID: b) == true)
        #expect(center.autoDeliverWhenIdle(paneID: b))
        #expect(center.autoDeliverWhenIdle(paneID: c) == false)
    }

    // MARK: - AD19

    /// **Row AD19.** The column's CHECK refuses `2` and `'1abc'` (value
    /// unchanged at `0`). `'1 '` is UNVERIFIED in the plan: SQLite 3.54 on
    /// the authoring Mac coerced it to integer 1 under INTEGER affinity;
    /// either outcome is accepted, and the loader's answer is checked
    /// against the stored value's own `typeof` read back by raw SQL. With
    /// the CHECK bypassed (`PRAGMA ignore_check_constraints`), a stored `2`
    /// and a stored text `'1abc'` load as `false` without throwing; paired
    /// positive: a stored integer `1` loads `true`.
    ///
    /// Production edit that makes this fail: drop the column CHECK; decode
    /// with a trapping `row[...]` subscript or a `Bool` decode that throws
    /// on text; read any non-zero value as ON.
    @Test func theDefaultColumnRefusesJunkAndTheLoaderNeverTraps() async throws {
        let (database, url, _, _, _) = try openWithThreePanes()
        let store = GRDBPeerMessageStore(queue: database.queue)
        let readBack = "SELECT typeof(autoDeliverWhenIdleDefault) || '|' || autoDeliverWhenIdleDefault FROM appState WHERE id = 1;"

        let two = try await SQLite3CLI.run(url.path, "UPDATE appState SET autoDeliverWhenIdleDefault = 2 WHERE id = 1;")
        #expect(two.status != 0, "the CHECK refuses 2")
        let junk = try await SQLite3CLI.run(url.path, "UPDATE appState SET autoDeliverWhenIdleDefault = '1abc' WHERE id = 1;")
        #expect(junk.status != 0, "the CHECK refuses '1abc'")
        #expect(try await query(url.path, readBack) == "integer|0")

        let padded = try await SQLite3CLI.run(url.path, "UPDATE appState SET autoDeliverWhenIdleDefault = '1 ' WHERE id = 1;")
        let paddedStored = try await query(url.path, readBack)
        if padded.status == 0 {
            #expect(paddedStored == "integer|1", "accepted '1 ' must have been coerced to integer 1, not stored as text")
        } else {
            #expect(paddedStored == "integer|0", "a refused '1 ' leaves the value unchanged")
        }
        #expect(try store.loadAutoDeliverDefault() == (paddedStored == "integer|1"))

        // CHECK bypassed: junk that reached the column anyway.
        let bypassTwo = try await SQLite3CLI.run(url.path, "PRAGMA ignore_check_constraints = ON; UPDATE appState SET autoDeliverWhenIdleDefault = 2 WHERE id = 1;")
        #expect(bypassTwo.status == 0, "premise: \(bypassTwo.stderr)")
        #expect(try await query(url.path, readBack) == "integer|2", "premise: 2 is stored")
        #expect(try store.loadAutoDeliverDefault() == false)

        let bypassText = try await SQLite3CLI.run(url.path, "PRAGMA ignore_check_constraints = ON; UPDATE appState SET autoDeliverWhenIdleDefault = '1abc' WHERE id = 1;")
        #expect(bypassText.status == 0, "premise: \(bypassText.stderr)")
        #expect(try await query(url.path, readBack) == "text|1abc", "premise: '1abc' is stored as text")
        #expect(try store.loadAutoDeliverDefault() == false)

        // Paired positive.
        let one = try await SQLite3CLI.run(url.path, "UPDATE appState SET autoDeliverWhenIdleDefault = 1 WHERE id = 1;")
        #expect(one.status == 0, "premise: \(one.stderr)")
        #expect(try await query(url.path, readBack) == "integer|1", "premise: integer 1 is stored")
        #expect(try store.loadAutoDeliverDefault() == true)
    }

    // MARK: - AD20

    /// **Row AD20.** `noteRecipientRemoved` forgets the removed pane's
    /// override in memory: B (override ON, default OFF) then reads OFF and
    /// C (override OFF, default ON) reads ON, both with no override.
    /// Paired positive: D (override ON, not removed) keeps its override.
    ///
    /// Production edit that makes this fail: leave `noteRecipientRemoved`
    /// not touching the override map (a stale override outlives its pane).
    @Test func removingAPaneForgetsItsOverride() throws {
        let b = PaneID()
        let d = PaneID()
        let center = MessageCenter(store: InMemoryPeerMessageStore(), isReadOnly: false)
        center.load(now: t0)
        try #require(center.setAutoDeliverWhenIdle(paneID: b, true), "fixture premise: B's override was stored")
        try #require(center.setAutoDeliverWhenIdle(paneID: d, true), "fixture premise: D's override was stored")
        try #require(center.autoDeliverWhenIdle(paneID: b), "fixture premise: B reads ON")

        center.noteRecipientRemoved(b)
        #expect(center.autoDeliverOverride(paneID: b) == nil)
        #expect(center.autoDeliverWhenIdle(paneID: b) == false)
        #expect(center.autoDeliverOverride(paneID: d) == true)
        #expect(center.autoDeliverWhenIdle(paneID: d))

        // An explicit OFF under a default ON.
        let c = PaneID()
        #expect(center.setAutoDeliverWhenIdleDefault(true))
        #expect(center.setAutoDeliverWhenIdle(paneID: c, false))
        #expect(center.autoDeliverWhenIdle(paneID: c) == false, "premise: C's OFF override holds against the default")
        center.noteRecipientRemoved(c)
        #expect(center.autoDeliverOverride(paneID: c) == nil)
        #expect(center.autoDeliverWhenIdle(paneID: c))
    }

    // MARK: - AD26

    /// **Row AD26.** A tracked read of `autoDeliverWhenIdleDefault` fires
    /// on a default change; a tracked read of `autoDeliverWhenIdle` for a
    /// pane with no override fires on a default change; a tracked read of
    /// `autoDeliverOverride` fires on an override change.
    ///
    /// Production edit that makes this fail: `autoDeliverWhenIdleDefault` or
    /// `autoDeliverOverride` not reading `revision`; the default setter not
    /// calling `bumpRevision()`.
    @Test func theDefaultIsObserved() throws {
        let b = PaneID()
        let center = MessageCenter(store: InMemoryPeerMessageStore(), isReadOnly: false)
        center.load(now: t0)

        let defaultFired = Fired()
        let effectiveFired = Fired()
        withObservationTracking {
            _ = center.autoDeliverWhenIdleDefault
        } onChange: {
            MainActor.assumeIsolated { defaultFired.count += 1 }
        }
        withObservationTracking {
            _ = center.autoDeliverWhenIdle(paneID: b)
        } onChange: {
            MainActor.assumeIsolated { effectiveFired.count += 1 }
        }
        #expect(center.setAutoDeliverWhenIdleDefault(true))
        #expect(center.autoDeliverWhenIdleDefault, "premise: the default took")
        #expect(defaultFired.count >= 1)
        #expect(effectiveFired.count >= 1)

        let overrideFired = Fired()
        withObservationTracking {
            _ = center.autoDeliverOverride(paneID: b)
        } onChange: {
            MainActor.assumeIsolated { overrideFired.count += 1 }
        }
        #expect(center.setAutoDeliverWhenIdle(paneID: b, false))
        #expect(center.autoDeliverOverride(paneID: b) == false, "premise: the override took")
        #expect(overrideFired.count >= 1)
    }

    // MARK: - Plan Amendment 1: AD35, AD36, AD39 (SP-AD11)

    /// Seeds a store with A explicit OFF, B explicit ON, C no row, the
    /// default ON, then arms the one-shot override-load failure. The
    /// premises read the store directly (before arming), so the fixture is
    /// known to hold an explicit OFF the default must not reach.
    private func storeWithUnreadableOverrides(a: PaneID, b: PaneID) throws -> InMemoryPeerMessageStore {
        let store = InMemoryPeerMessageStore()
        try store.setAutoDeliver(paneID: a, false)
        try store.setAutoDeliver(paneID: b, true)
        try store.setAutoDeliverDefault(true)
        try #require(try store.loadAutoDeliverOverrides() == [a: false, b: true], "fixture premise: A explicit OFF, B explicit ON, C no row")
        try #require(try store.loadAutoDeliverDefault(), "fixture premise: the stored default is ON")
        store.failNextOverridesLoad = true
        return store
    }

    /// **Row AD35, SP-AD11 (a) and (b).** The override read throws at
    /// `load()` while the default reads ON: the center reports the
    /// overrides unavailable, still reports the stored default ON, and for
    /// A (stored OFF), B (stored ON) and C (no row) alike reads no
    /// override, an unknown choice, effective OFF and may-not-nudge. So the
    /// default never reaches A's explicit OFF. Paired positive, same body:
    /// a second center over the same store (the one-shot is spent) loads
    /// cleanly, reports nothing unavailable or unknown, and reads each
    /// stored value back (A OFF; B ON; C ON by following the default).
    ///
    /// Production edit that makes this fail: the override catch in `load()`
    /// leaving the load-failed flag false; the unknown branch of
    /// `autoDeliverWhenIdle` returning `autoDeliverDefault`; the in-memory
    /// store not honouring `failNextOverridesLoad`; a successful `load()`
    /// not clearing the flag.
    @Test func anUnreadableOverrideSetNeverLetsTheDefaultReachAnExplicitOffPane() throws {
        let a = PaneID()
        let b = PaneID()
        let c = PaneID()
        let store = try storeWithUnreadableOverrides(a: a, b: b)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        try #require(center.autoDeliverOverridesUnavailable, "the failed override read was not reported as unavailable")
        #expect(center.autoDeliverWhenIdleDefault, "Settings must still show the stored default ON")
        for (name, pane) in [("A", a), ("B", b), ("C", c)] {
            #expect(center.autoDeliverOverride(paneID: pane) == nil, "\(name): no override is known")
            #expect(center.autoDeliverChoiceIsUnknown(paneID: pane), "\(name): the choice is unknown")
            #expect(center.autoDeliverWhenIdle(paneID: pane) == false, "\(name): an unknown choice reads OFF")
            #expect(center.autoDeliverMayNudge(paneID: pane) == false, "\(name): an unknown choice never nudges")
        }

        // Paired positive: the next successful load restores every value.
        let reloaded = MessageCenter(store: store, isReadOnly: false)
        reloaded.load(now: t0)
        #expect(reloaded.autoDeliverOverridesUnavailable == false)
        #expect(reloaded.autoDeliverWhenIdle(paneID: a) == false)
        #expect(reloaded.autoDeliverWhenIdle(paneID: b))
        #expect(reloaded.autoDeliverWhenIdle(paneID: c))
        #expect(reloaded.autoDeliverMayNudge(paneID: a) == false)
        #expect(reloaded.autoDeliverMayNudge(paneID: b))
        #expect(reloaded.autoDeliverMayNudge(paneID: c))
        for (name, pane) in [("A", a), ("B", b), ("C", c)] {
            #expect(reloaded.autoDeliverChoiceIsUnknown(paneID: pane) == false, "\(name): nothing is unknown after a clean load")
        }
    }

    /// **Rows AD36 and AD39, SP-AD11 (c).** After an unreadable load
    /// (default ON): "Use Default" on C resolves C only (C follows the
    /// default ON; A stays unknown and OFF); two default writes (OFF, then
    /// back ON) resolve nobody (A and B stay unknown and OFF, C reads ON);
    /// B's explicit ON resolves B only; and no write clears the
    /// unavailable flag. Read-only half (AD39): every write is refused, so
    /// C is never resolved and stays OFF; the writable half above is its
    /// paired permit.
    ///
    /// Production edit that makes this fail: `setAutoDeliverWhenIdleDefault`
    /// clearing the flag or marking panes resolved; a per-pane write not
    /// resolving its pane, or resolving every pane; any write clearing the
    /// flag; the read-only refusal resolving the pane before refusing.
    @Test func aWriteAfterAnUnreadableLoadResolvesOnlyThatPane() throws {
        let a = PaneID()
        let b = PaneID()
        let c = PaneID()
        let center = MessageCenter(store: try storeWithUnreadableOverrides(a: a, b: b), isReadOnly: false)
        center.load(now: t0)
        try #require(center.autoDeliverOverridesUnavailable, "fixture premise: the override read failed")

        // Step 1: "Use Default" on C resolves C only.
        #expect(center.setAutoDeliverWhenIdle(paneID: c, nil))
        #expect(center.autoDeliverChoiceIsUnknown(paneID: c) == false)
        #expect(center.autoDeliverWhenIdle(paneID: c))
        #expect(center.autoDeliverMayNudge(paneID: c))
        #expect(center.autoDeliverChoiceIsUnknown(paneID: a))
        #expect(center.autoDeliverWhenIdle(paneID: a) == false)

        // Step 2: default writes resolve nobody.
        #expect(center.setAutoDeliverWhenIdleDefault(false))
        #expect(center.autoDeliverWhenIdle(paneID: c) == false, "premise: C follows the default OFF")
        #expect(center.setAutoDeliverWhenIdleDefault(true))
        for (name, pane) in [("A", a), ("B", b)] {
            #expect(center.autoDeliverChoiceIsUnknown(paneID: pane), "\(name): a default write resolved this pane")
            #expect(center.autoDeliverWhenIdle(paneID: pane) == false, "\(name): the default reached an unknown pane")
            #expect(center.autoDeliverMayNudge(paneID: pane) == false, "\(name): an unknown pane may nudge")
        }
        #expect(center.autoDeliverWhenIdle(paneID: c))

        // Step 3: B's explicit ON resolves B only.
        #expect(center.setAutoDeliverWhenIdle(paneID: b, true))
        #expect(center.autoDeliverChoiceIsUnknown(paneID: b) == false)
        #expect(center.autoDeliverWhenIdle(paneID: b))
        #expect(center.autoDeliverChoiceIsUnknown(paneID: a))
        #expect(center.autoDeliverWhenIdle(paneID: a) == false)

        // Step 4: no write clears the flag.
        #expect(center.autoDeliverOverridesUnavailable)

        // Read-only half (AD39).
        let readOnly = MessageCenter(store: try storeWithUnreadableOverrides(a: a, b: b), isReadOnly: true)
        readOnly.load(now: t0)
        try #require(readOnly.autoDeliverOverridesUnavailable, "fixture premise: the read-only center's override read failed")
        #expect(readOnly.setAutoDeliverWhenIdle(paneID: c, nil) == false)
        #expect(readOnly.setAutoDeliverWhenIdle(paneID: a, true) == false)
        #expect(readOnly.autoDeliverChoiceIsUnknown(paneID: c))
        #expect(readOnly.autoDeliverChoiceIsUnknown(paneID: a))
        #expect(readOnly.autoDeliverWhenIdle(paneID: c) == false)
        #expect(readOnly.autoDeliverWhenIdle(paneID: a) == false)
        #expect(readOnly.autoDeliverMayNudge(paneID: c) == false)
    }

    // MARK: - Plan Amendment 1: AD38 (SP-AD12)

    /// **Row AD38, SP-AD12.** A `panePeerMessaging` row whose `paneId` is
    /// not a UUID (seeded by raw SQL with foreign keys off) is skipped: the
    /// GRDB loader returns the other two rows (`[a: false, b: true]`)
    /// without throwing, and a center over it is not in the unavailable
    /// state, reads A's explicit OFF and B's explicit ON, and C is not
    /// unknown. Premises: three rows are stored, one of them the junk key,
    /// and that key is not a UUID (`UUID(uuidString:)`, independent of
    /// `PaneID`).
    ///
    /// The `.error` log the amendment specifies for the skip is not
    /// asserted; no test seam reads `os.Logger` output.
    ///
    /// Production edit that makes this fail: restoring the throwing
    /// `row.decode(PaneID.self, forColumn: "paneId")` in
    /// `GRDBPeerMessageStore.loadAutoDeliverOverrides`, so one junk row
    /// empties every pane's choice; returning an empty map on a bad row.
    @Test func anUndecodableOverrideRowIsSkippedNotFatal() async throws {
        let (database, url, a, b, c) = try openWithThreePanes()
        let junk = "not-a-uuid"
        try #require(UUID(uuidString: junk) == nil, "fixture premise: the junk key is not a UUID")
        // `PRAGMA foreign_keys = OFF` is explicit: the stock sqlite3 CLI
        // already defaults it off (read 0 on the authoring Mac), but the
        // runner's binary is not checked, and the junk key references no
        // pane row.
        let seed = try await SQLite3CLI.run(url.path, """
            PRAGMA foreign_keys = OFF;
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(a))', 0);
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(b))', 1);
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(junk)', 1);
            """)
        try #require(seed.status == 0, "fixture premise: the rows were not seeded: \(seed.stderr)")
        try #require(try await query(url.path, "SELECT count(*) FROM panePeerMessaging;") == "3", "fixture premise: three setting rows")
        try #require(try await query(url.path, "SELECT count(*) FROM panePeerMessaging WHERE paneId = '\(junk)';") == "1", "fixture premise: the junk row is stored")

        let store = GRDBPeerMessageStore(queue: database.queue)
        let loaded = try? store.loadAutoDeliverOverrides()
        #expect(loaded == [a: false, b: true], "the loader threw or kept the junk row: \(String(describing: loaded))")

        try store.setAutoDeliverDefault(true)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.autoDeliverOverridesUnavailable == false)
        #expect(center.autoDeliverOverride(paneID: a) == false)
        #expect(center.autoDeliverOverride(paneID: b) == true)
        #expect(center.autoDeliverChoiceIsUnknown(paneID: c) == false)
        #expect(center.autoDeliverWhenIdle(paneID: a) == false)
        #expect(center.autoDeliverWhenIdle(paneID: b))
        #expect(center.autoDeliverWhenIdle(paneID: c), "C follows the default ON")
    }
}
