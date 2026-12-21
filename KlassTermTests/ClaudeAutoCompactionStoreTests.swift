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

    /// R8, SP10. Fails if GRDBClaudeAutoCompactionStore's owner check drops
    /// the raw `cli == 'claude'` test (Codex and shell would be accepted),
    /// the raw `kind == 'terminal'` test (the Claude-tagged API chat would
    /// be accepted), or reports a missing owner as anything but paneGone.
    /// The saved pair is the permit; no row may change.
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
}
