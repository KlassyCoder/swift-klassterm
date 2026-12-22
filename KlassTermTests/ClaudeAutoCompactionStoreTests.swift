import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Claude auto-compaction: real database store (B2)")
struct ClaudeAutoCompactionStoreTests {
    private typealias F = ClaudeAutoCompactionFixture

    /// Saves A = 200000 and B = 500000 through the real store and proves both
    /// read back and are the only rows. Every refusal below starts here.
    private func requireSavedPair(_ f: F.DatabaseFixture) async throws {
        try F.requireSave(f.store, pane: f.a, value: 200_000, expected: nil)
        try F.requireSave(f.store, pane: f.b, value: 500_000, expected: nil)
        try #require(try f.store.readOverride(paneID: f.a.id) == 200_000)
        try #require(try f.store.readOverride(paneID: f.b.id) == 500_000)
        try #require(try await F.query(f.url, "SELECT count(*) FROM paneClaudeAutoCompaction;") == "2")
    }

    private func pairRows(_ f: F.DatabaseFixture, a: String = "200000", b: String = "500000") -> String {
        ["\(F.lower(f.a.id))|integer|\(a)", "\(F.lower(f.b.id))|integer|\(b)"].sorted().joined(separator: "\n")
    }

    /// R6, R58 (fresh and genuine pre-feature v19 databases; a Flightdeck
    /// import or restored older snapshot reaches the same upgrade path).
    /// Fails if KlassTermSchema omits or renames the
    /// `v20_claude_auto_compaction` registration; if v20 seeds rows or
    /// rewrites pane IDs, CLIs, kinds, ordinals or conversation IDs; if v20
    /// touches `paneCodexAutoCompaction` or the v15 identifier (SP6); if the
    /// column types, NOT NULL, primary key or `ON DELETE CASCADE` change
    /// (SP5); or if the `typeof = 'integer' AND windowTokens > 0` CHECK is
    /// removed (the DDL must refuse each malformed direct write).
    @Test(arguments: [false, true])
    func freshAndUpgradedDatabasesGainEmptyTable(upgraded: Bool) async throws {
        let url = try CodexAutoCompactionFixture.databaseURL()
        let workstream = WorkstreamID()
        let a = PaneID(), b = PaneID(), codex = PaneID(), shell = PaneID(), chat = PaneID()
        let sessionA = UUID(), sessionB = UUID(), sessionCodex = UUID()
        let paneSnapshotSQL = "SELECT id||'|'||cli||'|'||kind||'|'||ordinal||'|'||IFNULL(claudeSessionId,'NULL') FROM pane ORDER BY ordinal;"
        let codexRowsSQL = "SELECT paneId||'|'||typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction ORDER BY paneId;"
        var expectedSnapshot = ""
        var expectedCodexRows = ""
        if upgraded {
            try KlassTermSchema.migrateForTesting(fileURL: url, upTo: "v19_default_session_mcp_selection_empty")
            try await F.execute(url, """
                INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt)
                  VALUES('\(F.lower(workstream))','Before feature',0,0,'2026-01-01 00:00:00.000');
                INSERT INTO pane(id,workstreamId,folderPath,displayName,claudeSessionId,ordinal,createdAt,cli,kind) VALUES
                  ('\(F.lower(a))','\(F.lower(workstream))','/fixture/shared','A','\(F.lower(sessionA))',0,'2026-01-01 00:00:00.000','claude','terminal'),
                  ('\(F.lower(b))','\(F.lower(workstream))','/fixture/shared','B','\(F.lower(sessionB))',1,'2026-01-01 00:00:00.000','claude','terminal'),
                  ('\(F.lower(codex))','\(F.lower(workstream))','/fixture/shared','Codex','\(F.lower(sessionCodex))',2,'2026-01-01 00:00:00.000','codex','terminal'),
                  ('\(F.lower(shell))','\(F.lower(workstream))','/fixture/shared','Shell',NULL,3,'2026-01-01 00:00:00.000','shell','terminal'),
                  ('\(F.lower(chat))','\(F.lower(workstream))','/fixture/shared','Chat',NULL,4,'2026-01-01 00:00:00.000','claude','apiChat');
                INSERT INTO apiChatPane(paneId,providerId,model) VALUES('\(F.lower(chat))',NULL,'fixture-model');
                INSERT INTO paneCodexAutoCompaction(paneId,tokenLimit) VALUES('\(F.lower(codex))',3000);
                """)
            expectedSnapshot = """
                \(F.lower(a))|claude|terminal|0|\(F.lower(sessionA))
                \(F.lower(b))|claude|terminal|1|\(F.lower(sessionB))
                \(F.lower(codex))|codex|terminal|2|\(F.lower(sessionCodex))
                \(F.lower(shell))|shell|terminal|3|NULL
                \(F.lower(chat))|claude|apiChat|4|NULL
                """
            expectedCodexRows = "\(F.lower(codex))|integer|3000"
            try #require(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
            try #require(try await F.query(url, codexRowsSQL) == expectedCodexRows)
            try #require(try await F.migrationCount(url, F.v20) == "0", "premise: a genuine v19 database predates v20")
            try #require(try await F.query(url, "SELECT count(*) FROM sqlite_master WHERE name='paneClaudeAutoCompaction';") == "0")
        }

        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await F.migrationCount(url, F.v20) == "1", "v20_claude_auto_compaction must be registered before new-table fixture SQL")
        #expect(try await F.migrationCount(url, "v15_codex_auto_compaction") == "1")
        #expect(try await F.query(url, "SELECT count(*) FROM paneClaudeAutoCompaction;") == "0")
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
        #expect(try await F.query(url, codexRowsSQL) == expectedCodexRows)
        #expect(try await F.query(url, "SELECT name||'|'||type||'|'||\"notnull\"||'|'||pk FROM pragma_table_info('paneClaudeAutoCompaction') ORDER BY cid;")
                == "paneId|TEXT|1|1\nwindowTokens|INTEGER|1|0")
        #expect(try await F.query(url, "SELECT \"table\"||'|'||\"from\"||'|'||\"to\"||'|'||on_delete FROM pragma_foreign_key_list('paneClaudeAutoCompaction');")
                == "pane|paneId|id|CASCADE")

        let reopened = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(!reopened.isReadOnly && reopened.openWarning == nil)
        #expect(try await F.migrationCount(url, F.v20) == "1")
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
        #expect(try await F.query(url, codexRowsSQL) == expectedCodexRows)
        #expect(try await F.query(url, "SELECT count(*) FROM paneClaudeAutoCompaction;") == "0")

        // Constraints on the schema the real migrator created. The positive
        // row proves the DDL stores a valid integer before each refusal.
        let workstreams = GRDBWorkstreamStore(queue: reopened.queue)
        let controlWorkstream = try workstreams.createWorkstream(name: "Constraint control")
        let control = PaneRecord(workstreamId: controlWorkstream.id, projectId: nil,
                                 folderPath: "/fixture/claude-constraint-control", displayName: "Control", cli: .claude, ordinal: 0)
        _ = try workstreams.insertPane(control)
        let controlSQL = "SELECT typeof(windowTokens)||'|'||windowTokens FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(control.id))';"
        try await F.execute(url, "INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(F.lower(control.id))',200000);")
        try #require(try await F.query(url, controlSQL) == "integer|200000")
        for invalid in ["0", "-1", "'bad'", "1.5", "X'00'", "NULL"] {
            let refused = try await SQLite3CLI.run(url.path, "UPDATE paneClaudeAutoCompaction SET windowTokens=\(invalid) WHERE paneId='\(F.lower(control.id))';")
            #expect(refused.status != 0, "v20 must reject each invalid raw window value: \(invalid)")
            #expect(try await F.query(url, controlSQL) == "integer|200000")
        }
        let dangling = PaneID()
        let refusedOwner = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(F.lower(dangling))',200000);")
        #expect(refusedOwner.status != 0)
        #expect(try await F.query(url, "SELECT count(*) FROM paneClaudeAutoCompaction;") == "1")
        #expect(try await F.query(url, codexRowsSQL) == expectedCodexRows)
    }

    /// R7. Fails if GRDBClaudeAutoCompactionStore keys rows by folder,
    /// project or display name instead of PaneID (A and B share all three),
    /// or keeps values only in memory: a newly opened database and store
    /// must read literal 200000 and 500000.
    @Test func overridesArePerPaneAndDurable() async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        #expect(try await F.rows(f.url) == pairRows(f))
        let reopened = try KlassTermDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        try #require(!reopened.isReadOnly && reopened.openWarning == nil)
        let store = GRDBClaudeAutoCompactionStore(queue: reopened.queue, isReadOnly: reopened.isReadOnly)
        #expect(try store.readOverride(paneID: f.a.id) == 200_000)
        #expect(try store.readOverride(paneID: f.b.id) == 500_000)
        #expect(try GRDBWorkstreamStore(queue: reopened.queue).loadAll().panes == f.workstreams.loadAll().panes)
    }

    nonisolated enum UnsupportedOwner: String, CaseIterable, Sendable {
        case missing, codex, shell, apiChat
    }

    /// R8, SP10, SP11. Fails if GRDBClaudeAutoCompactionStore's owner check
    /// stops following the record decoder for `cli` in a way that accepts a
    /// recognised other CLI (raw `codex` and `shell` decode to themselves and
    /// must be refused), drops the exact raw `kind == 'terminal'` test (the
    /// Claude-tagged API chat would be accepted), or reports a missing owner
    /// as anything but paneGone. The saved pair is the permit; no row may
    /// change. Degraded `cli` values are owned (A2, A3).
    @Test(arguments: UnsupportedOwner.allCases)
    func unsupportedOwnersRefuseReadAndWrite(owner shape: UnsupportedOwner) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let baseline = try await F.rows(f.url)
        let owner: PaneRecord?
        let error: ClaudeAutoCompactionError
        switch shape {
        case .missing: owner = nil; error = .paneGone
        case .codex: owner = f.codex; error = .unsupportedPane
        case .shell: owner = f.shell; error = .unsupportedPane
        case .apiChat: owner = f.chat; error = .unsupportedPane
        }
        let id = owner?.id ?? PaneID()
        #expect(throws: error) { try f.store.readOverride(paneID: id) }
        #expect(throws: error) {
            try f.store.setOverride(paneID: id, windowTokens: 200_000, expectedWindowTokens: nil,
                                    expectedSessionID: owner?.claudeSessionId)
        }
        #expect(throws: error) {
            try f.store.setOverride(paneID: id, windowTokens: nil, expectedWindowTokens: nil,
                                    expectedSessionID: owner?.claudeSessionId)
        }
        #expect(try await F.rows(f.url) == baseline)
        #expect(try await F.query(f.url, "SELECT count(*) FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(id))';") == "0")
        #expect(try f.store.readOverride(paneID: f.a.id) == 200_000)
    }

    /// R9, SP1. Fails if GRDBClaudeAutoCompactionStore.setOverride accepts
    /// any positive value (Codex's `> 0`), widens the range by one
    /// (99999 = 100000 - 1, 1000001 = 1000000 + 1), or checks range after
    /// the owner SQL (the missing-owner call must still say outOfRange).
    /// The boundary saves fail if the range is exclusive at either end.
    @Test(arguments: [Int64(99_999), Int64(1_000_001), Int64(0)])
    func outOfRangeWritesRefuseBeforeSQL(value: Int64) async throws {
        let f = try F.makeDatabase()
        try F.requireSave(f.store, pane: f.a, value: 100_000, expected: nil)
        #expect(try await F.rows(f.url) == "\(F.lower(f.a.id))|integer|100000")
        try F.requireSave(f.store, pane: f.a, value: 1_000_000, expected: 100_000)
        #expect(try await F.rows(f.url) == "\(F.lower(f.a.id))|integer|1000000")

        #expect(throws: ClaudeAutoCompactionError.outOfRange) {
            try F.save(f, pane: f.a, value: value, expected: 1_000_000)
        }
        #expect(throws: ClaudeAutoCompactionError.outOfRange) {
            try f.store.setOverride(paneID: PaneID(), windowTokens: value, expectedWindowTokens: nil, expectedSessionID: nil)
        }
        #expect(try await F.rows(f.url) == "\(F.lower(f.a.id))|integer|1000000")
        #expect(try f.store.readOverride(paneID: f.a.id) == 1_000_000)
    }

    nonisolated enum StaleValue: String, CaseIterable, Sendable {
        case wrongValue, expectedAbsent, expectedPresentButCleared
    }

    /// R10. Fails if GRDBClaudeAutoCompactionStore.setOverride drops the
    /// `current == expectedWindowTokens` compare inside its transaction:
    /// the stale write would overwrite. A reloaded expectation then permits
    /// the same intended value.
    @Test(arguments: StaleValue.allCases)
    func staleExpectedValueRefuses(stale: StaleValue) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let expected: Int64?
        var retained: Int64? = 200_000
        switch stale {
        case .wrongValue:
            expected = 500_000
        case .expectedAbsent:
            expected = nil
        case .expectedPresentButCleared:
            try F.requireSave(f.store, pane: f.a, value: nil, expected: 200_000)
            try #require(try f.store.readOverride(paneID: f.a.id) == nil)
            expected = 200_000
            retained = nil
        }
        #expect(throws: ClaudeAutoCompactionError.staleTarget) {
            try F.save(f, pane: f.a, value: 300_000, expected: expected)
        }
        #expect(try f.store.readOverride(paneID: f.a.id) == retained)
        #expect(try f.store.readOverride(paneID: f.b.id) == 500_000)
        try F.requireSave(f.store, pane: f.a, value: 300_000, expected: retained)
        #expect(try f.store.readOverride(paneID: f.a.id) == 300_000)
    }

    nonisolated enum DurableConversation: String, CaseIterable, Sendable {
        case changed, cleared, malformed
    }

    /// R11, SP4. The owner's conversation ID is changed by direct SQL after
    /// the caller captured it, so only a compare inside the write transaction
    /// can see it. Fails if GRDBClaudeAutoCompactionStore.setOverride drops
    /// the `expectedSessionID` compare (changed and cleared would write), or
    /// decodes a malformed ID as nil or skips it (malformed must be
    /// invalidStoredValue). The changed and cleared arms then permit a write
    /// carrying the new durable ID.
    @Test(arguments: DurableConversation.allCases)
    func durableConversationChangeRefusesWrite(change: DurableConversation) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let captured = try #require(f.a.claudeSessionId)
        let replacement = UUID()
        try #require(replacement != captured)
        let literal: String
        let expectedRaw: String
        let error: ClaudeAutoCompactionError
        switch change {
        case .changed:
            literal = "'\(F.lower(replacement))'"; expectedRaw = F.lower(replacement); error = .staleTarget
        case .cleared:
            literal = "NULL"; expectedRaw = "NULL"; error = .staleTarget
        case .malformed:
            literal = "'not-a-uuid'"; expectedRaw = "not-a-uuid"; error = .invalidStoredValue
        }
        let ownerSQL = "SELECT IFNULL(claudeSessionId,'NULL') FROM pane WHERE id='\(F.lower(f.a.id))';"
        try await F.execute(f.url, "UPDATE pane SET claudeSessionId=\(literal) WHERE id='\(F.lower(f.a.id))';")
        try #require(try await F.query(f.url, ownerSQL) == expectedRaw)

        #expect(throws: error) {
            try f.store.setOverride(paneID: f.a.id, windowTokens: 300_000,
                                    expectedWindowTokens: 200_000, expectedSessionID: captured)
        }
        #expect(throws: error) {
            try f.store.setOverride(paneID: f.a.id, windowTokens: nil,
                                    expectedWindowTokens: 200_000, expectedSessionID: captured)
        }
        #expect(try await F.rows(f.url) == pairRows(f))
        #expect(try await F.query(f.url, ownerSQL) == expectedRaw)

        switch change {
        case .changed, .cleared:
            let current: UUID? = change == .changed ? replacement : nil
            try f.store.setOverride(paneID: f.a.id, windowTokens: 300_000,
                                    expectedWindowTokens: 200_000, expectedSessionID: current)
            #expect(try f.store.readOverride(paneID: f.a.id) == 300_000)
        case .malformed:
            break
        }
    }

    nonisolated enum ReadOnlySource: String, CaseIterable, Sendable {
        case constructedReadOnly, supersededDatabase
    }

    /// R12. Fails if GRDBClaudeAutoCompactionStore.setOverride omits its
    /// `isReadOnly` guard (both value and clear writes would succeed), or if
    /// readOverride refuses on a read-only store (it must still read 200000).
    @Test(arguments: ReadOnlySource.allCases)
    func readOnlyStoreRefusesWritesButReads(source: ReadOnlySource) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let store: GRDBClaudeAutoCompactionStore
        switch source {
        case .constructedReadOnly:
            store = GRDBClaudeAutoCompactionStore(queue: f.database.queue, isReadOnly: true)
        case .supersededDatabase:
            try await F.execute(f.url, "INSERT INTO grdb_migrations(identifier) VALUES('v999_claude_auto_compaction_readonly_fixture');")
            let database = try KlassTermDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
            try #require(database.isReadOnly, "fixture premise: a newer schema opens read-only")
            store = GRDBClaudeAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
        }
        #expect(try store.readOverride(paneID: f.a.id) == 200_000)
        #expect(throws: ClaudeAutoCompactionError.readOnly) {
            try store.setOverride(paneID: f.a.id, windowTokens: 300_000, expectedWindowTokens: 200_000, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(throws: ClaudeAutoCompactionError.readOnly) {
            try store.setOverride(paneID: f.a.id, windowTokens: nil, expectedWindowTokens: 200_000, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(try await F.rows(f.url) == pairRows(f))
    }

    /// R13. Fails if GRDBClaudeAutoCompactionStore.setOverride(nil) writes a
    /// sentinel row instead of deleting, deletes every row, or refuses the
    /// nil-versus-nil clear of an already-absent override. The default
    /// argv for a cleared pane is empty.
    @Test func useDefaultDeletesOnlyThatOverride() async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try F.requireSave(f.store, pane: f.a, value: nil, expected: 200_000)
        #expect(try f.store.readOverride(paneID: f.a.id) == nil)
        #expect(try f.store.readOverride(paneID: f.b.id) == 500_000)
        #expect(try await F.rows(f.url) == "\(F.lower(f.b.id))|integer|500000")
        try F.requireSave(f.store, pane: f.a, value: nil, expected: nil)
        #expect(try await F.rows(f.url) == "\(F.lower(f.b.id))|integer|500000")
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: f.store.readOverride(paneID: f.a.id)) == [])
    }

    nonisolated enum BrokenStorage: String, CaseIterable, Sendable {
        case missingTable, insertFailure, updateFailure, deleteFailure
    }

    /// R14. Fails if GRDBClaudeAutoCompactionStore swallows a SELECT or
    /// write error, maps it to nil, or rethrows GRDB's error instead of
    /// `.persistenceFailed`. Triggers fail every write form for A, so the
    /// fixture does not prescribe UPSERT versus UPDATE versus REPLACE; B and
    /// every pane row survive.
    @Test(arguments: BrokenStorage.allCases)
    func brokenStorageFailsClosed(shape: BrokenStorage) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let panes = try f.workstreams.loadAll().panes
        switch shape {
        case .missingTable:
            try await F.execute(f.url, "DROP TABLE paneClaudeAutoCompaction;")
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE name='paneClaudeAutoCompaction';") == "0")
            #expect(throws: ClaudeAutoCompactionError.persistenceFailed) { try f.store.readOverride(paneID: f.a.id) }
            #expect(throws: ClaudeAutoCompactionError.persistenceFailed) { try F.save(f, pane: f.a, value: 300_000, expected: 200_000) }
            #expect(throws: ClaudeAutoCompactionError.persistenceFailed) { try F.save(f, pane: f.a, value: nil, expected: 200_000) }
        case .insertFailure, .updateFailure, .deleteFailure:
            var current: Int64? = 200_000
            if shape == .insertFailure {
                try F.requireSave(f.store, pane: f.a, value: nil, expected: 200_000)
                current = nil
            }
            try await F.execute(f.url, """
                CREATE TRIGGER fail_claude_setting_insert BEFORE INSERT ON paneClaudeAutoCompaction
                WHEN NEW.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                CREATE TRIGGER fail_claude_setting_update BEFORE UPDATE ON paneClaudeAutoCompaction
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                CREATE TRIGGER fail_claude_setting_delete BEFORE DELETE ON paneClaudeAutoCompaction
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                """)
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name LIKE 'fail_claude_setting_%';") == "3")
            let value: Int64? = shape == .deleteFailure ? nil : 300_000
            #expect(throws: ClaudeAutoCompactionError.persistenceFailed) { try F.save(f, pane: f.a, value: value, expected: current) }
            #expect(try f.store.readOverride(paneID: f.a.id) == current)
            #expect(try f.store.readOverride(paneID: f.b.id) == 500_000)
        }
        #expect(try f.workstreams.loadAll().panes == panes)
    }

    nonisolated struct InvalidStored: Sendable, CustomTestStringConvertible {
        let literal: String
        let raw: String
        var testDescription: String { literal }
    }

    /// R15, SP1. Values are forced in with `PRAGMA ignore_check_constraints`
    /// where the DDL would refuse them. Fails if
    /// GRDBClaudeAutoCompactionStore's read omits the window-range check
    /// (99999 and 1000001 are valid integers to SQLite and to v20), the
    /// raw `typeof == 'integer'` check, or uses a coercing conversion
    /// (a real, text with trailing junk, or a blob decoded as a number or
    /// nil). Writes must refuse too, since the compare cannot read the
    /// current value; the raw row must be unchanged.
    @Test(arguments: [
        InvalidStored(literal: "99999", raw: "integer|99999"),
        InvalidStored(literal: "1000001", raw: "integer|1000001"),
        InvalidStored(literal: "0", raw: "integer|0"),
        InvalidStored(literal: "200000.5", raw: "real|200000.5"),
        InvalidStored(literal: "'200000x'", raw: "text|'200000x'"),
        InvalidStored(literal: "X'00'", raw: "blob|X'00'"),
    ])
    func invalidStoredValuesFailClosed(stored: InvalidStored) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let rawSQL = "SELECT typeof(windowTokens)||'|'||quote(windowTokens) FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(f.a.id))';"
        try await F.execute(f.url, "PRAGMA ignore_check_constraints=ON; UPDATE paneClaudeAutoCompaction SET windowTokens=\(stored.literal) WHERE paneId='\(F.lower(f.a.id))';")
        try #require(try await F.query(f.url, rawSQL) == stored.raw, "fixture premise: the raw stored type and value")
        #expect(throws: ClaudeAutoCompactionError.invalidStoredValue) { try f.store.readOverride(paneID: f.a.id) }
        #expect(throws: ClaudeAutoCompactionError.invalidStoredValue) { try F.save(f, pane: f.a, value: 300_000, expected: 200_000) }
        #expect(throws: ClaudeAutoCompactionError.invalidStoredValue) { try F.save(f, pane: f.a, value: nil, expected: 200_000) }
        #expect(try await F.query(f.url, rawSQL) == stored.raw)
        #expect(try f.store.readOverride(paneID: f.b.id) == 500_000)
    }

    /// R16, SP5. Fails if v20's `ON DELETE CASCADE` is removed (removePane
    /// or deleteWorkstream would fail on the FK or leave A's row) or if the
    /// cascade is broadened to sibling rows. B is moved to another
    /// workstream first and must survive either delete.
    @Test(arguments: [false, true])
    func paneAndWorkstreamDeletesCascade(deleteWorkstream: Bool) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try f.workstreams.movePane(id: f.b.id, toWorkstream: f.destinationID)
        try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.b.id })?.workstreamId == f.destinationID)
        if deleteWorkstream { try f.workstreams.deleteWorkstream(id: f.workstreamID) }
        else { try f.workstreams.removePane(id: f.a.id) }
        try #require(try f.workstreams.loadAll().panes.contains(where: { $0.id == f.a.id }) == false)
        #expect(try await F.query(f.url, "SELECT count(*) FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(f.a.id))';") == "0")
        #expect(try await F.rows(f.url) == "\(F.lower(f.b.id))|integer|500000")
        #expect(throws: ClaudeAutoCompactionError.paneGone) { try f.store.readOverride(paneID: f.a.id) }
    }

    /// R17, SP6, SP10. Fails if GRDBClaudeAutoCompactionStore writes into
    /// `paneCodexAutoCompaction` (or v20 reuses that table), or if either
    /// store's owner check accepts the other CLI's pane. The Codex row is
    /// seeded through the Codex store and compared as a literal.
    @Test func claudeAndCodexTablesAreIsolated() async throws {
        let f = try F.makeDatabase()
        let codexStore = GRDBCodexAutoCompactionStore(queue: f.database.queue, isReadOnly: false)
        try codexStore.setOverride(paneID: f.codex.id, tokenLimit: 3000, expectedTokenLimit: nil,
                                   expectedSessionID: f.codex.claudeSessionId)
        let codexRowsSQL = "SELECT paneId||'|'||typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction ORDER BY paneId;"
        let codexRows = "\(F.lower(f.codex.id))|integer|3000"
        try #require(try await F.query(f.url, codexRowsSQL) == codexRows)

        try F.requireSave(f.store, pane: f.a, value: 200_000, expected: nil)
        #expect(try await F.rows(f.url) == "\(F.lower(f.a.id))|integer|200000")
        #expect(try await F.query(f.url, codexRowsSQL) == codexRows)
        #expect(try codexStore.readOverride(paneID: f.codex.id) == 3000)
        #expect(throws: CodexAutoCompactionError.unsupportedPane) { try codexStore.readOverride(paneID: f.a.id) }
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) { try f.store.readOverride(paneID: f.codex.id) }
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) {
            try f.store.setOverride(paneID: f.codex.id, windowTokens: 200_000, expectedWindowTokens: nil,
                                    expectedSessionID: f.codex.claudeSessionId)
        }
        #expect(try await F.query(f.url, codexRowsSQL) == codexRows)
        #expect(try await F.rows(f.url) == "\(F.lower(f.a.id))|integer|200000")
    }

    // MARK: - Amendment 1

    nonisolated struct DegradedCLI: Sendable, CustomTestStringConvertible {
        let raw: String
        var testDescription: String { "[\(raw)]" }
    }

    nonisolated static let degradedCLIs = [DegradedCLI(raw: "CODEX"), DegradedCLI(raw: ""),
                                           DegradedCLI(raw: "codex "), DegradedCLI(raw: "future-cli")]

    /// Forces A's raw `cli` and proves the record decoder still loads it as
    /// a Claude pane, so the store and the launched runtime must agree.
    private func requireDegraded(_ f: F.DatabaseFixture, raw: String) async throws {
        try await F.setRawColumn(f.url, pane: f.a.id, column: "cli", to: raw)
        let loaded = try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id }))
        try #require(loaded.cli == .claude && loaded.kind == .terminal,
                     "fixture premise: the tolerant decoder loads the degraded row as a Claude terminal pane")
    }

    /// A2, SP11. Fails if GRDBClaudeAutoCompactionStore's owner check keeps
    /// the raw `cli == 'claude'` comparison instead of
    /// ClaudeAutoCompactionPolicy.ownsOverride (each read would throw
    /// unsupportedPane, and the spawn would refuse a pane that launches as
    /// Claude). With no row, readOverride is nil and readStoredSetting is
    /// `.none`. B (raw `claude`, 500000) is the permit.
    @Test(arguments: ClaudeAutoCompactionStoreTests.degradedCLIs)
    func degradedCLIOwnerReadsWithoutARow(cli: DegradedCLI) async throws {
        let f = try F.makeDatabase()
        try F.requireSave(f.store, pane: f.b, value: 500_000, expected: nil)
        try await requireDegraded(f, raw: cli.raw)
        try #require(try await F.cell(f.url, pane: f.a.id) == "", "fixture premise: A has no override row")
        let none: Result<Int64?, F.Caught> = .success(nil)
        let noneSetting: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(ClaudeAutoCompactionStoredSetting.none)
        let permit: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.valid(500_000))

        let read1 = F.result { try f.store.readStoredSetting(paneID: f.b.id) }
        #expect(read1 == permit)
        let read2 = F.result { try f.store.readOverride(paneID: f.a.id) }
        #expect(read2 == none)
        let read3 = F.result { try f.store.readStoredSetting(paneID: f.a.id) }
        #expect(read3 == noneSetting)
        #expect(try await F.rows(f.url) == "\(F.lower(f.b.id))|integer|500000")
    }

    /// A3, SP11. Fails if the owner rule refuses a degraded `cli` on the
    /// write path (setOverride would throw unsupportedPane, so the editor
    /// could never save for a pane that launches as Claude). The stored row
    /// is read back raw (`integer|200000`) and through readOverride.
    @Test(arguments: ClaudeAutoCompactionStoreTests.degradedCLIs)
    func degradedCLIOwnerSavesAndReadsBack(cli: DegradedCLI) async throws {
        let f = try F.makeDatabase()
        try await requireDegraded(f, raw: cli.raw)
        try #require(try await F.cell(f.url, pane: f.a.id) == "", "fixture premise: A has no override row")

        try F.requireSave(f.store, pane: f.a, value: 200_000, expected: nil)

        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|200000")
        let saved: Result<Int64?, F.Caught> = .success(200_000)
        let read4 = F.result { try f.store.readOverride(paneID: f.a.id) }
        #expect(read4 == saved)
    }

    nonisolated enum RefusedOwner: String, CaseIterable, Sendable {
        case codex, shell, apiChat, futureKind
    }

    /// A4 (amends R8), SP11. Fails if the new owner rule accepts a raw
    /// `codex` or `shell` (recognised other CLIs), the Claude-tagged API
    /// chat, or an unknown `kind` on a raw `claude` row (`kind` stays
    /// exact), on any of the four store entry points; or if a refused call
    /// changes a row. B's `.valid(500000)` from readStoredSetting is the
    /// permit, so a refuse-everything stub cannot pass.
    @Test(arguments: RefusedOwner.allCases)
    func recognisedOtherOwnersAreRefusedEverywhere(owner shape: RefusedOwner) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let owner: PaneRecord
        switch shape {
        case .codex: owner = f.codex
        case .shell: owner = f.shell
        case .apiChat: owner = f.chat
        case .futureKind:
            owner = f.a
            try await F.setRawColumn(f.url, pane: f.a.id, column: "kind", to: "future-kind")
        }
        let rawCLI = try await F.query(f.url, "SELECT cli||'|'||kind FROM pane WHERE id='\(F.lower(owner.id))';")
        let expectedRaw = ["codex": "codex|terminal", "shell": "shell|terminal",
                           "apiChat": "claude|apiChat", "futureKind": "claude|future-kind"][shape.rawValue]
        try #require(rawCLI == expectedRaw, "fixture premise: the owner's raw cli and kind")
        let baseline = try await F.rows(f.url)
        let permit: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.valid(500_000))
        let read5 = F.result { try f.store.readStoredSetting(paneID: f.b.id) }
        #expect(read5 == permit)

        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) { try f.store.readOverride(paneID: owner.id) }
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) {
            try f.store.setOverride(paneID: owner.id, windowTokens: 300_000, expectedWindowTokens: nil,
                                    expectedSessionID: owner.claudeSessionId)
        }
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) { try f.store.readStoredSetting(paneID: owner.id) }
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) {
            try f.store.replaceInvalidOverride(paneID: owner.id, windowTokens: 300_000,
                                               expectedStoredLiteral: "99999", expectedSessionID: owner.claudeSessionId)
        }
        #expect(try await F.rows(f.url) == baseline)
    }

    nonisolated struct InvalidCell: Sendable, CustomTestStringConvertible {
        let literal: String
        let raw: String
        /// SQLite `quote()` of the cell, written out by hand.
        let quoted: String
        var testDescription: String { literal }
    }

    nonisolated static let invalidCells = [
        InvalidCell(literal: "99999", raw: "integer|99999", quoted: "99999"),
        InvalidCell(literal: "1000001", raw: "integer|1000001", quoted: "1000001"),
        InvalidCell(literal: "0", raw: "integer|0", quoted: "0"),
        InvalidCell(literal: "200000.5", raw: "real|200000.5", quoted: "200000.5"),
        InvalidCell(literal: "'200000x'", raw: "text|'200000x'", quoted: "'200000x'"),
        InvalidCell(literal: "X'00'", raw: "blob|X'00'", quoted: "X'00'"),
    ]

    /// A8, SP13, SP15. Fails if GRDBClaudeAutoCompactionStore.readStoredSetting
    /// omits the range check or the raw `typeof == 'integer'` check (a cell
    /// would read as `.valid`), reports the literal through a coercing
    /// conversion or `CAST(... AS TEXT)` instead of `quote()` (text would
    /// lose its quotes, a blob would read as empty), or throws instead of
    /// returning `.invalid`. readOverride and setOverride must still refuse
    /// the same cell (launch stays fail-closed; the plain compare-and-set
    /// never overwrites what it could not read). B's `.valid(500000)` is the
    /// permit.
    @Test(arguments: ClaudeAutoCompactionStoreTests.invalidCells)
    func storedSettingReportsTheInvalidCellLiteral(cell: InvalidCell) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: cell.literal, raw: cell.raw)
        let permit: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.valid(500_000))
        let invalid: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.invalid(storedLiteral: cell.quoted))

        let read6 = F.result { try f.store.readStoredSetting(paneID: f.b.id) }
        #expect(read6 == permit)
        let read7 = F.result { try f.store.readStoredSetting(paneID: f.a.id) }
        #expect(read7 == invalid)
        #expect(throws: ClaudeAutoCompactionError.invalidStoredValue) { try f.store.readOverride(paneID: f.a.id) }
        #expect(throws: ClaudeAutoCompactionError.invalidStoredValue) { try F.save(f, pane: f.a, value: 300_000, expected: nil) }
        #expect(try await F.cell(f.url, pane: f.a.id) == cell.raw)
    }

    /// A8 permits. Fails if readStoredSetting reports a missing row as
    /// anything but `.none`, or a valid integer (including both inclusive
    /// bounds, 100000 and 1000000) as anything but `.valid` of that value.
    @Test func storedSettingReportsNoneAndValidValues() async throws {
        let f = try F.makeDatabase()
        try #require(try await F.cell(f.url, pane: f.a.id) == "", "fixture premise: A has no override row")
        let noneSetting: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(ClaudeAutoCompactionStoredSetting.none)
        let read8 = F.result { try f.store.readStoredSetting(paneID: f.a.id) }
        #expect(read8 == noneSetting)
        var previous: Int64?
        for value in [Int64(200_000), Int64(100_000), Int64(1_000_000)] {
            try F.requireSave(f.store, pane: f.a, value: value, expected: previous)
            try #require(try await F.cell(f.url, pane: f.a.id) == "integer|\(value)")
            let valid: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.valid(value))
            let read9 = F.result { try f.store.readStoredSetting(paneID: f.a.id) }
            #expect(read9 == valid)
            previous = value
        }
    }

    /// A9, SP12. Fails if GRDBClaudeAutoCompactionStore.replaceInvalidOverride
    /// cannot replace a cell of any type (it must match on `quote()`), writes
    /// another type than integer, or touches B's row. After the repair the
    /// plain read returns the new value.
    @Test(arguments: ClaudeAutoCompactionStoreTests.invalidCells)
    func replaceRepairsEachInvalidCell(cell: InvalidCell) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: cell.literal, raw: cell.raw)

        try F.requireReplace(f.store, pane: f.a, value: 300_000, literal: cell.quoted)

        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|300000")
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|500000")
        let repaired: Result<Int64?, F.Caught> = .success(300_000)
        let read10 = F.result { try f.store.readOverride(paneID: f.a.id) }
        #expect(read10 == repaired)
    }

    /// A10, SP12. Fails if replaceInvalidOverride(nil) writes a sentinel or
    /// leaves the invalid cell instead of deleting the row, or deletes B's.
    @Test(arguments: ClaudeAutoCompactionStoreTests.invalidCells)
    func replaceWithDefaultDeletesTheInvalidRow(cell: InvalidCell) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: cell.literal, raw: cell.raw)

        try F.requireReplace(f.store, pane: f.a, value: nil, literal: cell.quoted)

        #expect(try await F.query(f.url, "SELECT count(*) FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(f.a.id))';") == "0")
        let noneSetting: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(ClaudeAutoCompactionStoredSetting.none)
        let read11 = F.result { try f.store.readStoredSetting(paneID: f.a.id) }
        #expect(read11 == noneSetting)
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|500000")
    }

    nonisolated enum StaleCell: String, CaseIterable, Sendable {
        case otherLiteral, repairedToValid, removed, realSpelling
    }

    /// A11, SP12. The cell changes by direct SQL after the caller read its
    /// literal, so only a compare inside the write transaction sees it.
    /// Fails if replaceInvalidOverride compares only existence, skips the
    /// literal compare (`"1000001"` against a stored 99999), skips the
    /// invalidity check (a cell repaired to 300000 would be overwritten),
    /// upserts when the row is gone, or compares a numeric value instead of
    /// `quote()` (the realSpelling arm: `"99999.0"` would match the integer
    /// 99999 numerically). That arm does not catch `CAST(windowTokens AS
    /// TEXT)`, which gives "99999" and refuses "99999.0" as quote() does;
    /// the text and blob arms of A9 (replaceRepairsEachInvalidCell) catch
    /// that compare. Each arm then permits the honest write.
    @Test(arguments: StaleCell.allCases)
    func replaceRefusesAChangedCell(stale: StaleCell) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: "99999", raw: "integer|99999")
        let expectedLiteral: String
        let retained: String
        switch stale {
        case .otherLiteral:
            expectedLiteral = "1000001"; retained = "integer|99999"
        case .repairedToValid:
            try await F.execute(f.url, "UPDATE paneClaudeAutoCompaction SET windowTokens=300000 WHERE paneId='\(F.lower(f.a.id))';")
            expectedLiteral = "99999"; retained = "integer|300000"
        case .removed:
            try await F.execute(f.url, "DELETE FROM paneClaudeAutoCompaction WHERE paneId='\(F.lower(f.a.id))';")
            expectedLiteral = "99999"; retained = ""
        case .realSpelling:
            expectedLiteral = "99999.0"; retained = "integer|99999"
        }
        try #require(try await F.cell(f.url, pane: f.a.id) == retained, "fixture premise: the current cell")

        #expect(throws: ClaudeAutoCompactionError.staleTarget) {
            try F.replace(f, pane: f.a, value: 200_000, literal: expectedLiteral)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == retained)
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|500000")

        switch stale {
        case .otherLiteral, .realSpelling:
            try F.requireReplace(f.store, pane: f.a, value: 200_000, literal: "99999")
        case .repairedToValid:
            try F.requireSave(f.store, pane: f.a, value: 200_000, expected: 300_000)
        case .removed:
            try F.requireSave(f.store, pane: f.a, value: 200_000, expected: nil)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|200000")
    }

    nonisolated enum ReplaceRefusal: String, CaseIterable, Sendable {
        case changedConversation, readOnlyStore, belowRange, aboveRange
    }

    /// A12, SP4, SP12. Fails if replaceInvalidOverride drops the durable
    /// conversation compare (changed by direct SQL after capture), omits its
    /// `isReadOnly` guard or checks it after the range, or checks the new
    /// value's range after the owner SQL or not at all (99999 = 100000 - 1
    /// and 1000001 = 1000000 + 1 must say outOfRange even for a missing
    /// owner). The conversation arm then permits a repair with the new ID.
    @Test(arguments: ReplaceRefusal.allCases)
    func replaceRefusesStaleReadOnlyAndOutOfRange(refusal: ReplaceRefusal) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: "99999", raw: "integer|99999")
        switch refusal {
        case .changedConversation:
            let replacement = UUID()
            try #require(replacement != f.a.claudeSessionId)
            try await F.execute(f.url, "UPDATE pane SET claudeSessionId='\(F.lower(replacement))' WHERE id='\(F.lower(f.a.id))';")
            #expect(throws: ClaudeAutoCompactionError.staleTarget) {
                try F.replace(f, pane: f.a, value: 200_000, literal: "99999")
            }
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|99999")
            try F.requireReplace(f.store, pane: f.a, value: 200_000, literal: "99999", sessionID: replacement)
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|200000")
        case .readOnlyStore:
            let store = GRDBClaudeAutoCompactionStore(queue: f.database.queue, isReadOnly: true)
            let values: [Int64?] = [200_000, 99_999, nil]
            for value in values {
                #expect(throws: ClaudeAutoCompactionError.readOnly) {
                    try store.replaceInvalidOverride(paneID: f.a.id, windowTokens: value,
                                                     expectedStoredLiteral: "99999", expectedSessionID: f.a.claudeSessionId)
                }
            }
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|99999")
            try F.requireReplace(f.store, pane: f.a, value: 200_000, literal: "99999")
        case .belowRange, .aboveRange:
            let value: Int64 = refusal == .belowRange ? 99_999 : 1_000_001
            #expect(throws: ClaudeAutoCompactionError.outOfRange) {
                try F.replace(f, pane: f.a, value: value, literal: "99999")
            }
            #expect(throws: ClaudeAutoCompactionError.outOfRange) {
                try f.store.replaceInvalidOverride(paneID: PaneID(), windowTokens: value,
                                                   expectedStoredLiteral: "99999", expectedSessionID: nil)
            }
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|99999")
            try F.requireReplace(f.store, pane: f.a, value: 100_000, literal: "99999")
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|100000")
        }
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|500000")
    }

    /// A13, SP12. Fails if replaceInvalidOverride skips its "the current cell
    /// is invalid" check: the literal of a valid 200000 matches its own
    /// `quote()`, so only that check refuses. The plain compare-and-set is
    /// the permit for a valid cell.
    @Test func replaceRefusesAValidCell() async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try #require(try await F.cell(f.url, pane: f.a.id) == "integer|200000")

        #expect(throws: ClaudeAutoCompactionError.staleTarget) {
            try F.replace(f, pane: f.a, value: 300_000, literal: "200000")
        }
        #expect(throws: ClaudeAutoCompactionError.staleTarget) {
            try F.replace(f, pane: f.a, value: nil, literal: "200000")
        }
        #expect(try await F.rows(f.url) == pairRows(f))
        try F.requireSave(f.store, pane: f.a, value: 300_000, expected: 200_000)
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|300000")
    }

    /// A14. Fails if InMemoryClaudeAutoCompactionStore.readStoredSetting
    /// reports anything but `.none` or `.valid` of its value, or if its
    /// replaceInvalidOverride ever writes (it cannot hold an invalid cell,
    /// so every repair is stale and the value is unchanged).
    @Test func inMemoryStoreReportsSettingsAndRefusesRepairs() throws {
        let store = InMemoryClaudeAutoCompactionStore()
        let pane = PaneID()
        let noneSetting: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(ClaudeAutoCompactionStoredSetting.none)
        let read12 = F.result { try store.readStoredSetting(paneID: pane) }
        #expect(read12 == noneSetting)
        #expect(throws: ClaudeAutoCompactionError.staleTarget) {
            try store.replaceInvalidOverride(paneID: pane, windowTokens: 200_000, expectedStoredLiteral: "99999", expectedSessionID: nil)
        }
        try store.setOverride(paneID: pane, windowTokens: 200_000, expectedWindowTokens: nil, expectedSessionID: nil)
        let valid: Result<ClaudeAutoCompactionStoredSetting, F.Caught> = .success(.valid(200_000))
        let read13 = F.result { try store.readStoredSetting(paneID: pane) }
        #expect(read13 == valid)
        for literal in ["200000", "99999", "STUB"] {
            #expect(throws: ClaudeAutoCompactionError.staleTarget) {
                try store.replaceInvalidOverride(paneID: pane, windowTokens: nil, expectedStoredLiteral: literal, expectedSessionID: nil)
            }
        }
        let kept: Result<Int64?, F.Caught> = .success(200_000)
        let read14 = F.result { try store.readOverride(paneID: pane) }
        #expect(read14 == kept)
    }
}
