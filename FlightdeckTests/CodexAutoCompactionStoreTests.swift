import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Codex auto-compaction: real database policy (B1)")
struct CodexAutoCompactionStoreTests {
    private typealias F = CodexAutoCompactionFixture

    private func rows(_ f: F.DatabaseFixture) async throws -> String {
        try await F.query(f.url, "SELECT paneId||'|'||typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction ORDER BY paneId;")
    }

    private func requireSavedPair(_ f: F.DatabaseFixture) async throws {
        try F.save(f, pane: f.a, value: 3000, expected: nil)
        try F.save(f, pane: f.b, value: 95000, expected: nil)
        try #require(try f.store.readOverride(paneID: f.a.id) == 3000)
        try #require(try f.store.readOverride(paneID: f.b.id) == 95000)
        try #require(try await F.query(f.url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "2")
    }

    /// R1, fresh and genuine pre-feature v14 fixtures. Omitting the v15
    /// registration fails before any new-table SQL. Seeding an override in
    /// migration or rewriting pane IDs, ordinals or conversation IDs fails
    /// the literal empty-table/snapshot comparisons, including a second open.
    /// Removing tokenLimit's typeof/positive CHECK or its NOT NULL also
    /// permits a direct-SQL write that this test requires the DDL to refuse.
    @Test(arguments: [false, true])
    func freshAndUpgradedDatabasesPreservePanes(upgraded: Bool) async throws {
        let url = try F.databaseURL()
        let workstream = WorkstreamID()
        let a = PaneID(), b = PaneID(), claude = PaneID(), shell = PaneID(), chat = PaneID()
        let sessionA = UUID(), sessionB = UUID(), sessionClaude = UUID()
        let paneSnapshotSQL = "SELECT id||'|'||cli||'|'||kind||'|'||ordinal||'|'||IFNULL(claudeSessionId,'NULL') FROM pane ORDER BY ordinal;"
        var expectedSnapshot = ""
        if upgraded {
            try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v14_mcp_server_projects")
            try await F.execute(url, """
                INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt)
                  VALUES('\(F.lower(workstream))','Before feature',0,0,'2026-01-01 00:00:00.000');
                INSERT INTO pane(id,workstreamId,folderPath,displayName,claudeSessionId,ordinal,createdAt,cli,kind) VALUES
                  ('\(F.lower(a))','\(F.lower(workstream))','/fixture/shared','A','\(F.lower(sessionA))',0,'2026-01-01 00:00:00.000','codex','terminal'),
                  ('\(F.lower(b))','\(F.lower(workstream))','/fixture/shared','B','\(F.lower(sessionB))',1,'2026-01-01 00:00:00.000','codex','terminal'),
                  ('\(F.lower(claude))','\(F.lower(workstream))','/fixture/shared','Claude','\(F.lower(sessionClaude))',2,'2026-01-01 00:00:00.000','claude','terminal'),
                  ('\(F.lower(shell))','\(F.lower(workstream))','/fixture/shared','Shell',NULL,3,'2026-01-01 00:00:00.000','shell','terminal'),
                  ('\(F.lower(chat))','\(F.lower(workstream))','/fixture/shared','Chat',NULL,4,'2026-01-01 00:00:00.000','codex','apiChat');
                INSERT INTO apiChatPane(paneId,providerId,model) VALUES('\(F.lower(chat))',NULL,'fixture-model');
                """)
            expectedSnapshot = """
                \(F.lower(a))|codex|terminal|0|\(F.lower(sessionA))
                \(F.lower(b))|codex|terminal|1|\(F.lower(sessionB))
                \(F.lower(claude))|claude|terminal|2|\(F.lower(sessionClaude))
                \(F.lower(shell))|shell|terminal|3|NULL
                \(F.lower(chat))|codex|apiChat|4|NULL
                """
            try #require(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
            try #require(try await F.query(url, "SELECT count(*) FROM sqlite_master WHERE name='paneCodexAutoCompaction';") == "0")
        }

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        let migrationSQL = "SELECT count(*) FROM grdb_migrations WHERE identifier='v15_codex_auto_compaction';"
        try #require(try await F.query(url, migrationSQL) == "1", "v15_codex_auto_compaction must be registered before new-table fixture SQL")
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "0")
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
        #expect(try await F.query(url, "SELECT name||'|'||type||'|'||\"notnull\"||'|'||pk FROM pragma_table_info('paneCodexAutoCompaction') ORDER BY cid;")
                == "paneId|TEXT|1|1\ntokenLimit|INTEGER|1|0")
        #expect(try await F.query(url, "SELECT \"table\"||'|'||\"from\"||'|'||\"to\"||'|'||on_delete FROM pragma_foreign_key_list('paneCodexAutoCompaction');")
                == "pane|paneId|id|CASCADE")

        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(!reopened.isReadOnly && reopened.openWarning == nil)
        #expect(try await F.query(url, migrationSQL) == "1")
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "0")
        let restored = try GRDBWorkstreamStore(queue: reopened.queue).loadAll().panes
        #expect(restored.map(\.id) == (upgraded ? [a, b, claude, shell, chat] : []))

        // Exercise constraints on the schema created by the real migrator.
        // The positive row proves the DDL can store a valid integer before
        // refusing each malformed direct-SQL write and a dangling owner.
        let workstreams = GRDBWorkstreamStore(queue: reopened.queue)
        let controlWorkstream = try workstreams.createWorkstream(name: "Constraint control")
        let control = PaneRecord(workstreamId: controlWorkstream.id, projectId: nil,
                                 folderPath: "/fixture/constraint-control", displayName: "Control", cli: .codex, ordinal: 0)
        _ = try workstreams.insertPane(control)
        try await F.execute(url, "INSERT INTO paneCodexAutoCompaction(paneId,tokenLimit) VALUES('\(F.lower(control.id))',1);")
        try #require(try await F.query(url, "SELECT typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(F.lower(control.id))';") == "integer|1")
        for invalid in ["0", "-1", "'bad'", "1.5", "X'00'", "NULL"] {
            let refused = try await SQLite3CLI.run(url.path, "UPDATE paneCodexAutoCompaction SET tokenLimit=\(invalid) WHERE paneId='\(F.lower(control.id))';")
            #expect(refused.status != 0, "the migration must reject each invalid raw token value: \(invalid)")
            #expect(try await F.query(url, "SELECT typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(F.lower(control.id))';") == "integer|1")
        }
        let dangling = PaneID()
        let refusedOwner = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; INSERT INTO paneCodexAutoCompaction(paneId,tokenLimit) VALUES('\(F.lower(dangling))',3000);")
        #expect(refusedOwner.status != 0)
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "1")
    }

    /// R5. Keying by folder/project/name or retaining the value only in
    /// memory fails: A and B deliberately share all three mutable labels,
    /// but a newly opened database/store must read literal 3000 and 95000.
    @Test func overridesArePerPaneAndDurable() async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let expectedRows = ["\(F.lower(f.a.id))|integer|3000", "\(F.lower(f.b.id))|integer|95000"].sorted().joined(separator: "\n")
        #expect(try await rows(f) == expectedRows)
        let reopened = try FlightdeckDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        let store = GRDBCodexAutoCompactionStore(queue: reopened.queue, isReadOnly: reopened.isReadOnly)
        #expect(try store.readOverride(paneID: f.a.id) == 3000)
        #expect(try store.readOverride(paneID: f.b.id) == 95000)
        #expect(try GRDBWorkstreamStore(queue: reopened.queue).loadAll().panes == f.workstreams.loadAll().panes)
    }

    nonisolated enum IntegerEndpoint: String, CaseIterable, Sendable {
        case minimum, maximum
    }

    /// E1/E2, R5. Changing GRDBCodexAutoCompactionStore.setOverride's bind
    /// from arguments: [paneID, tokenLimit] to [paneID, Double(tokenLimit)]
    /// makes the maximum's valid save fail with persistenceFailed: rounding
    /// to 2^63 violates SQLite's integer CHECK. The minimum remains green
    /// because INTEGER affinity stores Double(1) as integer 1. Exact raw
    /// decimals and a reopened real store guard durable integer endpoints.
    @Test(arguments: IntegerEndpoint.allCases)
    func integerEndpointsAreDurable(endpoint: IntegerEndpoint) async throws {
        let value: Int64
        let expectedValue: Int64
        let expectedDecimal: String
        switch endpoint {
        case .minimum:
            value = 1
            expectedValue = 1
            expectedDecimal = "1"
        case .maximum:
            value = 9_223_372_036_854_775_807
            expectedValue = 9_223_372_036_854_775_807
            expectedDecimal = "9223372036854775807"
        }
        let f = try F.makeDatabase()
        try #require(!f.database.isReadOnly && f.database.openWarning == nil)
        let sessionA = try #require(f.a.claudeSessionId)
        let sessionB = try #require(f.b.claudeSessionId)
        let expectedOwners = [
            "\(F.lower(f.a.id))|codex|terminal|\(F.lower(sessionA))",
            "\(F.lower(f.b.id))|codex|terminal|\(F.lower(sessionB))"
        ].sorted().joined(separator: "\n")
        try #require(try await F.query(f.url, "SELECT id||'|'||cli||'|'||kind||'|'||claudeSessionId FROM pane WHERE id IN ('\(F.lower(f.a.id))','\(F.lower(f.b.id))') ORDER BY id;") == expectedOwners)
        try #require(try f.store.readOverride(paneID: f.a.id) == nil)
        try F.save(f, pane: f.b, value: 95000, expected: nil)
        try #require(try f.store.readOverride(paneID: f.b.id) == 95000)

        let saveError: String?
        do {
            try F.save(f, pane: f.a, value: value, expected: nil)
            saveError = nil
        } catch {
            saveError = String(describing: error)
        }
        try #require(saveError == nil, "valid \(endpoint.rawValue) endpoint \(expectedDecimal) save must succeed; error: \(saveError ?? "none")")
        let expectedRows = [
            "\(F.lower(f.a.id))|integer|\(expectedDecimal)",
            "\(F.lower(f.b.id))|integer|95000"
        ].sorted().joined(separator: "\n")
        #expect(try await rows(f) == expectedRows)
        #expect(try await F.query(f.url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "2")
        #expect(try f.store.readOverride(paneID: f.b.id) == 95000)

        let reopened = try FlightdeckDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        try #require(!reopened.isReadOnly && reopened.openWarning == nil)
        let store = GRDBCodexAutoCompactionStore(queue: reopened.queue, isReadOnly: reopened.isReadOnly)
        #expect(try store.readOverride(paneID: f.a.id) == expectedValue)
        #expect(try store.readOverride(paneID: f.b.id) == 95000)
    }

    /// R6. Changing setOverride(nil) to write zero or DELETE all rows
    /// fails the raw A absence/B survival checks. Clearing A twice also
    /// checks nil-versus-nil CAS. Serializing nil as a flag fails argv.
    @Test func defaultDeletesOnlyThatOverride() async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try F.save(f, pane: f.a, value: nil, expected: 3000)
        #expect(try f.store.readOverride(paneID: f.a.id) == nil)
        #expect(try f.store.readOverride(paneID: f.b.id) == 95000)
        #expect(try await rows(f) == "\(F.lower(f.b.id))|integer|95000")
        try F.save(f, pane: f.a, value: nil, expected: nil)
        #expect(try await rows(f) == "\(F.lower(f.b.id))|integer|95000")
        #expect(try CodexAutoCompactionPolicy.arguments(tokenLimit: f.store.readOverride(paneID: f.a.id)) == [])
    }

    nonisolated enum IdentityChange: String, CaseIterable, Sendable {
        case paneName, projectName, reorder, workstream, folder, branchLabel, sessionTitle
    }

    /// R7. Keying readOverride by a display label, folder, project or
    /// workstream instead of PaneID fails after the matching mutation.
    /// B's distinct saved value controls for a query returning any row.
    @Test(arguments: IdentityChange.allCases)
    func identitySurvivesRenameAndMove(change: IdentityChange) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        switch change {
        case .paneName:
            try f.workstreams.renamePanes([f.a.id: "Renamed pane"])
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.displayName == "Renamed pane")
        case .projectName, .branchLabel:
            var project = f.project
            if change == .projectName { project.displayName = "Renamed project" }
            else { project.defaultBranch = "feature/renamed-label" }
            let projects = GRDBProjectRegistryStore(queue: f.database.queue)
            try projects.save(ProjectRegistrySnapshot(schemaVersion: 1, projects: [project]))
            let persisted = try #require(try projects.load().projects.first)
            try #require(persisted.id == project.id && persisted.displayName == project.displayName
                         && persisted.defaultBranch == project.defaultBranch)
        case .reorder:
            try f.workstreams.reorderPanes(inWorkstream: f.workstreamID, orderedIDs: [f.b.id, f.a.id, f.claude.id, f.shell.id, f.chat.id])
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.ordinal == 1)
        case .workstream:
            try f.workstreams.movePane(id: f.a.id, toWorkstream: f.destinationID)
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.workstreamId == f.destinationID)
        case .folder:
            try await F.execute(f.url, "UPDATE pane SET folderPath='/fixture/changed-folder' WHERE id='\(F.lower(f.a.id))';")
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.folderPath == "/fixture/changed-folder")
        case .sessionTitle:
            try f.workstreams.updatePaneSessionTitle(id: f.a.id, to: "Changed conversation label")
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.sessionTitle == "Changed conversation label")
        }
        #expect(try f.store.readOverride(paneID: f.a.id) == 3000)
        #expect(try f.store.readOverride(paneID: f.b.id) == 95000)
        #expect(try await F.query(f.url, "SELECT count(*) FROM paneCodexAutoCompaction;") == "2")
    }

    /// R8. Removing the setting FK's ON DELETE CASCADE fails actual
    /// GRDBWorkstreamStore.removePane/deleteWorkstream, or leaves A's row.
    /// B moves to another workstream first and must survive either delete.
    @Test(arguments: [false, true])
    func paneAndWorkstreamDeletesCascade(deleteWorkstream: Bool) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        try f.workstreams.movePane(id: f.b.id, toWorkstream: f.destinationID)
        try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.b.id })?.workstreamId == f.destinationID)
        if deleteWorkstream { try f.workstreams.deleteWorkstream(id: f.workstreamID) }
        else { try f.workstreams.removePane(id: f.a.id) }
        try #require(try f.workstreams.loadAll().panes.contains(where: { $0.id == f.a.id }) == false)
        #expect(try await rows(f) == "\(F.lower(f.b.id))|integer|95000")
        #expect(try f.store.readOverride(paneID: f.b.id) == 95000)
        #expect(throws: CodexAutoCompactionError.paneGone) { try f.store.readOverride(paneID: f.a.id) }
    }

    nonisolated enum InvalidOwnerOrValue: String, CaseIterable, Sendable {
        case missing, claude, shell, apiChat, zero, negative
    }

    /// R9. Removing raw cli/kind ownership or positive-domain guards in
    /// GRDBCodexAutoCompactionStore makes the corresponding write succeed.
    /// A real Codex save/read precedes each refusal; all SQL rows must stay
    /// identical, including the original override during invalid updates.
    @Test(arguments: InvalidOwnerOrValue.allCases)
    func invalidOwnersAndValuesRefuse(shape: InvalidOwnerOrValue) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let baseline = try await rows(f)
        let owner: PaneRecord?
        let id: PaneID
        let value: Int64
        let expected: Int64?
        let error: CodexAutoCompactionError
        switch shape {
        case .missing: owner = nil; id = PaneID(); value = 3000; expected = nil; error = .paneGone
        case .claude: owner = f.claude; id = f.claude.id; value = 3000; expected = nil; error = .unsupportedPane
        case .shell: owner = f.shell; id = f.shell.id; value = 3000; expected = nil; error = .unsupportedPane
        case .apiChat: owner = f.chat; id = f.chat.id; value = 3000; expected = nil; error = .unsupportedPane
        case .zero: owner = f.a; id = f.a.id; value = 0; expected = 3000; error = .outOfRange
        case .negative: owner = f.a; id = f.a.id; value = -1; expected = 3000; error = .outOfRange
        }
        #expect(throws: error) {
            try f.store.setOverride(paneID: id, tokenLimit: value, expectedTokenLimit: expected,
                                    expectedSessionID: owner?.claudeSessionId)
        }
        if shape == .missing || shape == .claude || shape == .shell || shape == .apiChat {
            #expect(throws: error) { try f.store.readOverride(paneID: id) }
            #expect(throws: error) {
                try f.store.setOverride(paneID: id, tokenLimit: nil, expectedTokenLimit: nil,
                                        expectedSessionID: owner?.claudeSessionId)
            }
        }
        #expect(try await rows(f) == baseline)
        #expect(try f.store.readOverride(paneID: f.a.id) == 3000)
    }

    nonisolated enum BrokenStorage: String, CaseIterable, Sendable {
        case readOnly, updateFailure, deleteFailure, missingTable
        case zero, negative, text, real, blob
    }

    /// R10. Swallowing a SELECT/write error or decoding a malformed value
    /// as nil/default fails the typed errors. Each arm first saves and
    /// reads 3000/95000 through the real store; B and all pane rows survive.
    /// Omitting the readOnly guard fails the newer-schema database arm.
    @Test(arguments: BrokenStorage.allCases)
    func unreadableOrUnwritableSettingsFailClosed(shape: BrokenStorage) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let panes = try f.workstreams.loadAll().panes
        switch shape {
        case .readOnly:
            try await F.execute(f.url, "INSERT INTO grdb_migrations(identifier) VALUES('v999_codex_auto_compaction_readonly_fixture');")
            let database = try FlightdeckDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
            try #require(database.isReadOnly, "fixture premise: a newer schema opens read-only")
            let store = GRDBCodexAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
            #expect(try store.readOverride(paneID: f.a.id) == 3000)
            #expect(throws: CodexAutoCompactionError.readOnly) {
                try store.setOverride(paneID: f.a.id, tokenLimit: 95000, expectedTokenLimit: 3000, expectedSessionID: f.a.claudeSessionId)
            }
            #expect(throws: CodexAutoCompactionError.readOnly) {
                try store.setOverride(paneID: f.a.id, tokenLimit: nil, expectedTokenLimit: 3000, expectedSessionID: f.a.claudeSessionId)
            }
            #expect(try f.store.readOverride(paneID: f.a.id) == 3000)
        case .updateFailure, .deleteFailure:
            // All write forms fail, so the fixture does not prescribe
            // UPDATE versus UPSERT versus INSERT OR REPLACE.
            try await F.execute(f.url, """
                CREATE TRIGGER fail_codex_setting_insert BEFORE INSERT ON paneCodexAutoCompaction
                WHEN NEW.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                CREATE TRIGGER fail_codex_setting_update BEFORE UPDATE ON paneCodexAutoCompaction
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                CREATE TRIGGER fail_codex_setting_delete BEFORE DELETE ON paneCodexAutoCompaction
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected setting write failure'); END;
                """)
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name IN ('fail_codex_setting_insert','fail_codex_setting_update','fail_codex_setting_delete');") == "3")
            let value: Int64? = shape == .updateFailure ? 95000 : nil
            #expect(throws: CodexAutoCompactionError.persistenceFailed) { try F.save(f, pane: f.a, value: value, expected: 3000) }
            #expect(try f.store.readOverride(paneID: f.a.id) == 3000)
        case .missingTable:
            try await F.execute(f.url, "DROP TABLE paneCodexAutoCompaction;")
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE name='paneCodexAutoCompaction';") == "0")
            #expect(throws: CodexAutoCompactionError.persistenceFailed) { try f.store.readOverride(paneID: f.a.id) }
            #expect(throws: CodexAutoCompactionError.persistenceFailed) { try F.save(f, pane: f.a, value: 95000, expected: 3000) }
        case .zero, .negative, .text, .real, .blob:
            let literal: String
            let expectedRaw: String
            switch shape {
            case .zero: literal = "0"; expectedRaw = "integer|0"
            case .negative: literal = "-1"; expectedRaw = "integer|-1"
            case .text: literal = "'not-an-integer'"; expectedRaw = "text|'not-an-integer'"
            case .real: literal = "1.5"; expectedRaw = "real|1.5"
            case .blob: literal = "X'00'"; expectedRaw = "blob|X'00'"
            default: return
            }
            try await F.execute(f.url, "PRAGMA ignore_check_constraints=ON; UPDATE paneCodexAutoCompaction SET tokenLimit=\(literal) WHERE paneId='\(F.lower(f.a.id))';")
            try #require(try await F.query(f.url, "SELECT typeof(tokenLimit)||'|'||quote(tokenLimit) FROM paneCodexAutoCompaction WHERE paneId='\(F.lower(f.a.id))';") == expectedRaw)
            #expect(throws: CodexAutoCompactionError.invalidStoredValue) { try f.store.readOverride(paneID: f.a.id) }
            #expect(throws: CodexAutoCompactionError.invalidStoredValue) { try F.save(f, pane: f.a, value: 95000, expected: 3000) }
            #expect(throws: CodexAutoCompactionError.invalidStoredValue) { try F.save(f, pane: f.a, value: nil, expected: 3000) }
            #expect(try await F.query(f.url, "SELECT typeof(tokenLimit)||'|'||quote(tokenLimit) FROM paneCodexAutoCompaction WHERE paneId='\(F.lower(f.a.id))';") == expectedRaw)
        }
        if shape != .missingTable { #expect(try f.store.readOverride(paneID: f.b.id) == 95000) }
        #expect(try f.workstreams.loadAll().panes == panes)
    }

    nonisolated enum Conflict: String, CaseIterable, Sendable {
        case value, removedValue, addedValue, sessionChanged, sessionCleared, sessionDiscovered
    }

    /// R11. Removing either comparison inside setOverride's transaction
    /// makes the stale write overwrite 95000/absence. Literal values and
    /// separately persisted UUID changes supply independent expectations.
    /// Fresh permits establish both nil and present optional CAS branches.
    @Test(arguments: Conflict.allCases)
    func compareAndSetRefusesConcurrentChange(conflict: Conflict) async throws {
        let f = try F.makeDatabase()
        try await requireSavedPair(f)
        let originalSession = f.a.claudeSessionId
        var staleSession = originalSession
        var expectedValue: Int64? = 3000
        var retainedValue: Int64? = 3000
        switch conflict {
        case .value:
            let editorA = try f.store.readOverride(paneID: f.a.id)
            let editorB = try f.store.readOverride(paneID: f.a.id)
            try #require(editorA == 3000 && editorB == 3000)
            try F.save(f, pane: f.a, value: 95000, expected: editorA)
            expectedValue = editorB; retainedValue = 95000
        case .removedValue:
            try F.save(f, pane: f.a, value: nil, expected: 3000)
            retainedValue = nil
        case .addedValue:
            // Both editors opened while there was no override.
            try F.save(f, pane: f.a, value: nil, expected: 3000)
            try #require(try f.store.readOverride(paneID: f.a.id) == nil)
            try F.save(f, pane: f.a, value: 95000, expected: nil)
            expectedValue = nil; retainedValue = 95000
        case .sessionChanged:
            let replacement = UUID()
            try #require(replacement != originalSession)
            try f.workstreams.updatePaneSessionID(id: f.a.id, to: replacement)
        case .sessionCleared:
            try #require(originalSession != nil)
            try f.workstreams.updatePaneSessionID(id: f.a.id, to: nil)
        case .sessionDiscovered:
            // A captured nil must not authorize a now-known conversation.
            try f.workstreams.updatePaneSessionID(id: f.a.id, to: nil)
            try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.claudeSessionId == nil)
            staleSession = nil
            try f.workstreams.updatePaneSessionID(id: f.a.id, to: UUID())
        }
        let storedSession = try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })).claudeSessionId
        if conflict == .sessionChanged || conflict == .sessionCleared || conflict == .sessionDiscovered {
            try #require(storedSession != staleSession)
        }
        try #require(try f.store.readOverride(paneID: f.a.id) == retainedValue)
        #expect(throws: CodexAutoCompactionError.staleTarget) {
            try f.store.setOverride(paneID: f.a.id, tokenLimit: 4000,
                                    expectedTokenLimit: expectedValue, expectedSessionID: staleSession)
        }
        #expect(try f.store.readOverride(paneID: f.a.id) == retainedValue)
        #expect(try f.store.readOverride(paneID: f.b.id) == 95000)
        #expect(try f.workstreams.loadAll().panes.first(where: { $0.id == f.a.id })?.claudeSessionId == storedSession)
        // A reloaded editor permits the same intended value after refusal.
        try f.store.setOverride(paneID: f.a.id, tokenLimit: 4000,
                                expectedTokenLimit: retainedValue, expectedSessionID: storedSession)
        #expect(try f.store.readOverride(paneID: f.a.id) == 4000)
    }
}
