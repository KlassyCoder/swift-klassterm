import Foundation
import Testing
@testable import KlassTerm

/// B2: the v21 migration and the GRDB and in-memory Codex network access
/// stores (recovery rows N6-N19, N75). Every expected cell is a literal or
/// raw SQL; no expectation is read back through the store under test.
@MainActor
@Suite("Codex network access: real database store (B2)")
struct CodexNetworkAccessStoreTests {
    private typealias F = CodexNetworkAccessFixture
    private typealias PaneResult = Result<CodexNetworkAccessStoredPaneSetting, F.Caught>
    private typealias DefaultResult = Result<CodexNetworkAccessStoredDefault, F.Caught>
    private typealias LaunchResult = Result<CodexNetworkAccessLaunch, F.Caught>

    /// Seeds A = 1 (On) and B = 0 (Off) by raw SQL and proves both rows.
    private func seedPair(_ f: F.DatabaseFixture) async throws {
        try await F.seed(f.url, pane: f.a.id, value: 1)
        try await F.seed(f.url, pane: f.b.id, value: 0)
        try #require(try await F.rows(f.url) == pairRows(f))
    }

    private func pairRows(_ f: F.DatabaseFixture, a: String = "1", b: String = "0") -> String {
        F.expectedRows([(f.a.id, a), (f.b.id, b)])
    }

    private func launch(_ mode: CodexNetworkAccessMode, followed: Bool) -> LaunchResult {
        .success(CodexNetworkAccessLaunch(mode: mode, followedDefault: followed))
    }

    // MARK: - N6, N75 migration

    /// N6, N75, SP12, SP13. Fresh database, and a genuine v20 database (the
    /// shape a Flightdeck import or an older snapshot reaches) holding a
    /// Codex compaction row 3000, a Claude compaction row 200000, Codex,
    /// Claude, shell and API-chat panes and `autoDeliverWhenIdleDefault = 1`.
    /// Fails if KlassTermSchema omits or renames the `v21_codex_network_access`
    /// registration; if v21 seeds rows, sets a non-NULL global, rewrites
    /// panes or either compaction table, or resets `autoDeliverWhenIdleDefault`;
    /// if v15 or v20 re-run or are renamed; if column types, NOT NULL, the
    /// primary key, the column default or `ON DELETE CASCADE` change; if the
    /// pane CHECK drops `typeof = 'integer'` or `IN (0, 1)`, or the global
    /// CHECK drops either; or if the column loses INTEGER affinity (the
    /// coercion characterisation would then refuse `'0'`). The plan's `'1'`
    /// and `1.0` refusal arms are replaced: SQLite stores both as integer 1
    /// under INTEGER affinity, so the CHECK accepts them (asserted below).
    @Test(arguments: [false, true])
    func freshAndUpgradedDatabasesGainEmptyTableAndNullDefault(upgraded: Bool) async throws {
        let url = try F.databaseURL()
        let workstream = WorkstreamID()
        let codex = PaneID(), claude = PaneID(), shell = PaneID(), chat = PaneID()
        let sessionCodex = UUID(), sessionClaude = UUID()
        let paneSnapshotSQL = "SELECT id||'|'||cli||'|'||kind||'|'||ordinal||'|'||IFNULL(claudeSessionId,'NULL') FROM pane ORDER BY ordinal;"
        let codexCompactionSQL = "SELECT paneId||'|'||typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction ORDER BY paneId;"
        let claudeCompactionSQL = "SELECT paneId||'|'||typeof(windowTokens)||'|'||windowTokens FROM paneClaudeAutoCompaction ORDER BY paneId;"
        let autoDeliverSQL = "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id=1;"
        let columnSQL = "SELECT count(*) FROM pragma_table_info('appState') WHERE name='codexNetworkAccessDefault';"
        var expectedSnapshot = ""
        var expectedCodexCompaction = ""
        var expectedClaudeCompaction = ""
        var expectedAutoDeliver = "0"
        if upgraded {
            try KlassTermSchema.migrateForTesting(fileURL: url, upTo: F.v20)
            try await F.execute(url, """
                INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt)
                  VALUES('\(F.lower(workstream))','Before feature',0,0,'2026-01-01 00:00:00.000');
                INSERT INTO pane(id,workstreamId,folderPath,displayName,claudeSessionId,ordinal,createdAt,cli,kind) VALUES
                  ('\(F.lower(codex))','\(F.lower(workstream))','/fixture/shared','Codex','\(F.lower(sessionCodex))',0,'2026-01-01 00:00:00.000','codex','terminal'),
                  ('\(F.lower(claude))','\(F.lower(workstream))','/fixture/shared','Claude','\(F.lower(sessionClaude))',1,'2026-01-01 00:00:00.000','claude','terminal'),
                  ('\(F.lower(shell))','\(F.lower(workstream))','/fixture/shared','Shell',NULL,2,'2026-01-01 00:00:00.000','shell','terminal'),
                  ('\(F.lower(chat))','\(F.lower(workstream))','/fixture/shared','Chat',NULL,3,'2026-01-01 00:00:00.000','codex','apiChat');
                INSERT INTO apiChatPane(paneId,providerId,model) VALUES('\(F.lower(chat))',NULL,'fixture-model');
                INSERT INTO paneCodexAutoCompaction(paneId,tokenLimit) VALUES('\(F.lower(codex))',3000);
                INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(F.lower(claude))',200000);
                UPDATE appState SET autoDeliverWhenIdleDefault=1 WHERE id=1;
                """)
            expectedSnapshot = """
                \(F.lower(codex))|codex|terminal|0|\(F.lower(sessionCodex))
                \(F.lower(claude))|claude|terminal|1|\(F.lower(sessionClaude))
                \(F.lower(shell))|shell|terminal|2|NULL
                \(F.lower(chat))|codex|apiChat|3|NULL
                """
            expectedCodexCompaction = "\(F.lower(codex))|integer|3000"
            expectedClaudeCompaction = "\(F.lower(claude))|integer|200000"
            expectedAutoDeliver = "1"
            try #require(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
            try #require(try await F.query(url, codexCompactionSQL) == expectedCodexCompaction)
            try #require(try await F.query(url, claudeCompactionSQL) == expectedClaudeCompaction)
            try #require(try await F.query(url, autoDeliverSQL) == "1")
            try #require(try await F.migrationCount(url, F.v20) == "1", "premise: the genuine database reached v20")
            try #require(try await F.migrationCount(url, F.v21) == "0", "premise: a genuine v20 database predates v21")
            try #require(try await F.query(url, "SELECT count(*) FROM sqlite_master WHERE name='paneCodexNetworkAccess';") == "0")
            try #require(try await F.query(url, columnSQL) == "0", "premise: v20 appState has no network default column")
        }

        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await F.migrationCount(url, F.v21) == "1", "v21_codex_network_access must be registered before new-table fixture SQL")
        #expect(try await F.migrationCount(url, F.v15) == "1")
        #expect(try await F.migrationCount(url, F.v20) == "1")
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexNetworkAccess;") == "0")
        #expect(try await F.globalCell(url) == "null|NULL")
        #expect(try await F.query(url, autoDeliverSQL) == expectedAutoDeliver)
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)
        #expect(try await F.query(url, codexCompactionSQL) == expectedCodexCompaction)
        #expect(try await F.query(url, claudeCompactionSQL) == expectedClaudeCompaction)
        #expect(try await F.query(url, "SELECT name||'|'||type||'|'||\"notnull\"||'|'||pk FROM pragma_table_info('paneCodexNetworkAccess') ORDER BY cid;")
                == "paneId|TEXT|1|1\nnetworkAccess|INTEGER|1|0")
        #expect(try await F.query(url, "SELECT name||'|'||type||'|'||\"notnull\"||'|'||IFNULL(dflt_value,'NULL') FROM pragma_table_info('appState') WHERE name='codexNetworkAccessDefault';")
                == "codexNetworkAccessDefault|INTEGER|0|NULL")
        #expect(try await F.query(url, "SELECT \"table\"||'|'||\"from\"||'|'||\"to\"||'|'||on_delete FROM pragma_foreign_key_list('paneCodexNetworkAccess');")
                == "pane|paneId|id|CASCADE")

        let reopened = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(!reopened.isReadOnly && reopened.openWarning == nil)
        #expect(try await F.migrationCount(url, F.v21) == "1")
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexNetworkAccess;") == "0")
        #expect(try await F.globalCell(url) == "null|NULL")
        #expect(try await F.query(url, autoDeliverSQL) == expectedAutoDeliver)
        #expect(try await F.query(url, paneSnapshotSQL) == expectedSnapshot)

        // Pane-table constraints on the schema the real migrator created. The
        // control row proves the DDL stores a valid integer before each refusal.
        let workstreams = GRDBWorkstreamStore(queue: reopened.queue)
        let controlWorkstream = try workstreams.createWorkstream(name: "Constraint control")
        let control = PaneRecord(workstreamId: controlWorkstream.id, projectId: nil,
                                 folderPath: "/fixture/codex-network-constraint-control", displayName: "Control",
                                 cli: .codex, ordinal: 0)
        _ = try workstreams.insertPane(control)
        try await F.execute(url, "INSERT INTO paneCodexNetworkAccess(paneId,networkAccess) VALUES('\(F.lower(control.id))',1);")
        try #require(try await F.cell(url, pane: control.id) == "integer|1")
        for invalid in ["2", "-1", "'1x'", "1.5", "X'01'", "NULL"] {
            let refused = try await SQLite3CLI.run(url.path, "UPDATE paneCodexNetworkAccess SET networkAccess=\(invalid) WHERE paneId='\(F.lower(control.id))';")
            #expect(refused.status != 0, "v21 must reject each invalid raw pane value")
            #expect(try await F.cell(url, pane: control.id) == "integer|1")
        }
        // Coercion characterisation: INTEGER affinity turns these spellings
        // into integers before the CHECK runs, so they are stored, not refused.
        let coercedText = try await SQLite3CLI.run(url.path, "UPDATE paneCodexNetworkAccess SET networkAccess='0' WHERE paneId='\(F.lower(control.id))';")
        #expect(coercedText.status == 0)
        #expect(try await F.cell(url, pane: control.id) == "integer|0")
        let coercedReal = try await SQLite3CLI.run(url.path, "UPDATE paneCodexNetworkAccess SET networkAccess=1.0 WHERE paneId='\(F.lower(control.id))';")
        #expect(coercedReal.status == 0)
        #expect(try await F.cell(url, pane: control.id) == "integer|1")
        let dangling = PaneID()
        let refusedOwner = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; INSERT INTO paneCodexNetworkAccess(paneId,networkAccess) VALUES('\(F.lower(dangling))',1);")
        #expect(refusedOwner.status != 0)
        #expect(try await F.query(url, "SELECT count(*) FROM paneCodexNetworkAccess;") == "1")

        // Global-column constraints: a valid value is stored, each invalid
        // one refused, and NULL is accepted again.
        try await F.execute(url, "UPDATE appState SET codexNetworkAccessDefault=1 WHERE id=1;")
        try #require(try await F.globalCell(url) == "integer|1")
        for invalid in ["2", "-1", "'1x'", "1.5", "X'01'"] {
            let refused = try await SQLite3CLI.run(url.path, "UPDATE appState SET codexNetworkAccessDefault=\(invalid) WHERE id=1;")
            #expect(refused.status != 0, "v21 must reject each invalid raw global value")
            #expect(try await F.globalCell(url) == "integer|1")
        }
        let cleared = try await SQLite3CLI.run(url.path, "UPDATE appState SET codexNetworkAccessDefault=NULL WHERE id=1;")
        #expect(cleared.status == 0)
        #expect(try await F.globalCell(url) == "null|NULL")
        #expect(try await F.query(url, autoDeliverSQL) == expectedAutoDeliver)
        #expect(try await F.query(url, codexCompactionSQL) == expectedCodexCompaction)
        #expect(try await F.query(url, claudeCompactionSQL) == expectedClaudeCompaction)
    }

    // MARK: - N7, N10 per-pane values and valid reads

    /// N7, SP12. Fails if GRDBCodexNetworkAccessStore keys rows by folder,
    /// project or display name instead of PaneID (A and B share all three),
    /// writes something other than integer 1 and 0, or keeps values only in
    /// memory: a newly opened database and store must read On and Off.
    @Test func settingsArePerPaneAndDurable() async throws {
        let f = try await F.makeDatabase()
        try F.requireSave(f.store, pane: f.a, .on, expected: .useDefault)
        try F.requireSave(f.store, pane: f.b, .off, expected: .useDefault)
        #expect(try await F.rows(f.url) == pairRows(f))

        let reopened = try KlassTermDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        try #require(!reopened.isReadOnly && reopened.openWarning == nil)
        let store = GRDBCodexNetworkAccessStore(queue: reopened.queue, isReadOnly: reopened.isReadOnly)
        let on: PaneResult = .success(.valid(.on))
        let off: PaneResult = .success(.valid(.off))
        let readA = F.result { try store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == on)
        let readB = F.result { try store.readPaneSetting(paneID: f.b.id) }
        #expect(readB == off)
        #expect(try GRDBWorkstreamStore(queue: reopened.queue).loadAll().panes == f.workstreams.loadAll().panes)
    }

    /// N10. Cells are written by raw SQL with the CHECK active. Fails if
    /// readPaneSetting reports a missing row as anything but `.useDefault`,
    /// or maps integer 1 and 0 to anything but On and Off (swapped, or a
    /// truthiness read); or if readDefault maps NULL to anything but
    /// `.codexSettings`, or 1 and 0 to anything but On and Off.
    @Test func validCellsReadAsTheirSettings() async throws {
        let f = try await F.makeDatabase()
        let useDefault: PaneResult = .success(.valid(.useDefault))
        let read1 = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(read1 == useDefault)
        try await F.seed(f.url, pane: f.a.id, value: 1)
        let on: PaneResult = .success(.valid(.on))
        let read2 = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(read2 == on)
        try await F.seed(f.url, pane: f.a.id, value: 0)
        let off: PaneResult = .success(.valid(.off))
        let read3 = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(read3 == off)

        let codexSettings: DefaultResult = .success(.valid(.codexSettings))
        let read4 = F.result { try f.store.readDefault() }
        #expect(read4 == codexSettings)
        try await F.execute(f.url, "UPDATE appState SET codexNetworkAccessDefault=1 WHERE id=1;")
        try #require(try await F.globalCell(f.url) == "integer|1")
        let globalOn: DefaultResult = .success(.valid(.on))
        let read5 = F.result { try f.store.readDefault() }
        #expect(read5 == globalOn)
        try await F.execute(f.url, "UPDATE appState SET codexNetworkAccessDefault=0 WHERE id=1;")
        try #require(try await F.globalCell(f.url) == "integer|0")
        let globalOff: DefaultResult = .success(.valid(.off))
        let read6 = F.result { try f.store.readDefault() }
        #expect(read6 == globalOff)
    }

    nonisolated struct LaunchPair: Sendable, CustomTestStringConvertible {
        /// Raw pane cell; nil means no row.
        let paneCell: Int?
        /// Raw global cell; nil means NULL.
        let globalCell: Int?
        let paneSetting: CodexNetworkAccessPaneSetting
        let globalMode: CodexNetworkAccessMode
        let mode: CodexNetworkAccessMode
        let followed: Bool
        var testDescription: String {
            "pane \(paneCell.map { "\($0)" } ?? "none"), global \(globalCell.map { "\($0)" } ?? "NULL")"
        }
    }

    /// The plan's "Effective value" table, written out by hand.
    nonisolated static let launchPairs = [
        LaunchPair(paneCell: nil, globalCell: nil, paneSetting: .useDefault, globalMode: .codexSettings, mode: .codexSettings, followed: true),
        LaunchPair(paneCell: nil, globalCell: 1, paneSetting: .useDefault, globalMode: .on, mode: .on, followed: true),
        LaunchPair(paneCell: nil, globalCell: 0, paneSetting: .useDefault, globalMode: .off, mode: .off, followed: true),
        LaunchPair(paneCell: 1, globalCell: nil, paneSetting: .on, globalMode: .codexSettings, mode: .on, followed: false),
        LaunchPair(paneCell: 1, globalCell: 1, paneSetting: .on, globalMode: .on, mode: .on, followed: false),
        LaunchPair(paneCell: 1, globalCell: 0, paneSetting: .on, globalMode: .off, mode: .on, followed: false),
        LaunchPair(paneCell: 0, globalCell: nil, paneSetting: .off, globalMode: .codexSettings, mode: .off, followed: false),
        LaunchPair(paneCell: 0, globalCell: 1, paneSetting: .off, globalMode: .on, mode: .off, followed: false),
        LaunchPair(paneCell: 0, globalCell: 0, paneSetting: .off, globalMode: .off, mode: .off, followed: false),
    ]

    /// N10 through resolveLaunch, D1-D3, SP5. Fails if
    /// GRDBCodexNetworkAccessStore.resolveLaunch lets the global override an
    /// explicit pane value, ignores the global for a Default pane, reports
    /// `followedDefault` for an explicit pane (or omits it for a Default
    /// one), or reads the pane cell from another pane. Each arm also proves
    /// both raw cells through the plain reads. The resolveLaunch assertion
    /// is red against the I1 stub in every arm: the stub returns
    /// `(.codexSettings, followedDefault: false)`, which no explicit pane
    /// produces and no Default pane produces either (a Default pane always
    /// reports `followedDefault == true`). The read assertions are red too.
    @Test(arguments: CodexNetworkAccessStoreTests.launchPairs)
    func resolveLaunchFollowsTheGlobalOnlyForDefaultPanes(pair: LaunchPair) async throws {
        let f = try await F.makeDatabase()
        if let paneCell = pair.paneCell { try await F.seed(f.url, pane: f.a.id, value: paneCell) }
        try await F.seed(f.url, pane: f.b.id, value: pair.paneCell == 1 ? 0 : 1)
        try await F.execute(f.url, "UPDATE appState SET codexNetworkAccessDefault=\(pair.globalCell.map { "\($0)" } ?? "NULL") WHERE id=1;")
        try #require(try await F.globalCell(f.url) == (pair.globalCell.map { "integer|\($0)" } ?? "null|NULL"))

        let pane: PaneResult = .success(.valid(pair.paneSetting))
        let readPane = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(readPane == pane)
        let global: DefaultResult = .success(.valid(pair.globalMode))
        let readGlobal = F.result { try f.store.readDefault() }
        #expect(readGlobal == global)
        let resolved = F.result { try f.store.resolveLaunch(paneID: f.a.id) }
        #expect(resolved == launch(pair.mode, followed: pair.followed))
    }

    // MARK: - N8, N9 invalid cells

    nonisolated struct InvalidCell: Sendable, CustomTestStringConvertible {
        let literal: String
        let raw: String
        /// SQLite `quote()` of the stored cell, written out by hand.
        let quoted: String
        var testDescription: String { literal }
    }

    /// N8 pane cells. Each spelling was checked against SQLite 3.54's
    /// INTEGER affinity and is stored without coercion. The plan's `1.0`,
    /// `'1'` and `'0 '` are not here: affinity stores them as integer 1, 1
    /// and 0, which are valid cells. `1.5`, `'0x'` and `'true'` replace them.
    nonisolated static let invalidPaneCells = [
        InvalidCell(literal: "2", raw: "integer|2", quoted: "2"),
        InvalidCell(literal: "-1", raw: "integer|-1", quoted: "-1"),
        InvalidCell(literal: "1.5", raw: "real|1.5", quoted: "1.5"),
        InvalidCell(literal: "'1x'", raw: "text|'1x'", quoted: "'1x'"),
        InvalidCell(literal: "'0x'", raw: "text|'0x'", quoted: "'0x'"),
        InvalidCell(literal: "'true'", raw: "text|'true'", quoted: "'true'"),
        InvalidCell(literal: "X'01'", raw: "blob|X'01'", quoted: "X'01'"),
    ]

    /// N9 global cells, chosen by the same rule (the plan's `'1'` and `1.0`
    /// coerce to integer 1; `-1` and `1.5` replace them).
    nonisolated static let invalidDefaultCells = [
        InvalidCell(literal: "2", raw: "integer|2", quoted: "2"),
        InvalidCell(literal: "-1", raw: "integer|-1", quoted: "-1"),
        InvalidCell(literal: "1.5", raw: "real|1.5", quoted: "1.5"),
        InvalidCell(literal: "'1x'", raw: "text|'1x'", quoted: "'1x'"),
        InvalidCell(literal: "X'01'", raw: "blob|X'01'", quoted: "X'01'"),
    ]

    /// N8, SP5, SP11. Fails if GRDBCodexNetworkAccessStore's pane-cell
    /// classifier drops the raw `typeof == 'integer'` check (a real, text or
    /// blob decoded as a number or Bool), accepts integers outside 0 and 1
    /// (2 or -1 read as On by truthiness), reports the literal through
    /// `CAST(... AS TEXT)` instead of `quote()` (text loses its quotes, a
    /// blob reads as a control byte), throws from readPaneSetting instead of
    /// returning `.invalid`, lets resolveLaunch fall back to Default or the
    /// global, or lets setPaneSetting overwrite a cell it could not compare.
    /// B's `.valid(.off)` is the permit; the raw cell must be unchanged.
    @Test(arguments: CodexNetworkAccessStoreTests.invalidPaneCells)
    func invalidPaneCellsFailClosed(cell: InvalidCell) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: cell.literal, raw: cell.raw)

        let permit: PaneResult = .success(.valid(.off))
        let readB = F.result { try f.store.readPaneSetting(paneID: f.b.id) }
        #expect(readB == permit)
        let invalid: PaneResult = .success(.invalid(storedLiteral: cell.quoted))
        let readA = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == invalid)
        #expect(throws: CodexNetworkAccessError.invalidStoredValue) { try f.store.resolveLaunch(paneID: f.a.id) }
        #expect(throws: CodexNetworkAccessError.invalidStoredValue) {
            try f.store.setPaneSetting(paneID: f.a.id, .off, expected: .on, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(throws: CodexNetworkAccessError.invalidStoredValue) {
            try f.store.setPaneSetting(paneID: f.a.id, .useDefault, expected: .useDefault, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == cell.raw)
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")
    }

    /// N9, D7, SP5. Fails if GRDBCodexNetworkAccessStore's global classifier
    /// accepts a non-integer or out-of-domain cell, reports it without
    /// `quote()`, maps an invalid global to `.codexSettings` instead of
    /// refusing a Default pane with `.invalidDefaultValue`, or reads the
    /// global unconditionally (an On or Off pane would then be refused too).
    /// A's Default pane read and B's On and Off launches are the permits.
    @Test(arguments: CodexNetworkAccessStoreTests.invalidDefaultCells)
    func invalidDefaultCellsRefuseOnlyDefaultPanes(cell: InvalidCell) async throws {
        let f = try await F.makeDatabase()
        try await F.seed(f.url, pane: f.b.id, value: 1)
        try await F.forceDefault(f.url, literal: cell.literal, raw: cell.raw)
        try #require(try await F.cell(f.url, pane: f.a.id) == "", "fixture premise: A is a Default pane")

        let invalid: DefaultResult = .success(.invalid(storedLiteral: cell.quoted))
        let readGlobal = F.result { try f.store.readDefault() }
        #expect(readGlobal == invalid)
        let useDefault: PaneResult = .success(.valid(.useDefault))
        let readA = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == useDefault)
        #expect(throws: CodexNetworkAccessError.invalidDefaultValue) { try f.store.resolveLaunch(paneID: f.a.id) }

        let resolvedOn = F.result { try f.store.resolveLaunch(paneID: f.b.id) }
        #expect(resolvedOn == launch(.on, followed: false))
        try await F.seed(f.url, pane: f.b.id, value: 0)
        let resolvedOff = F.result { try f.store.resolveLaunch(paneID: f.b.id) }
        #expect(resolvedOff == launch(.off, followed: false))
        #expect(try await F.globalCell(f.url) == cell.raw)
    }

    // MARK: - N11 missing appState row

    /// N11, D7. Fails if GRDBCodexNetworkAccessStore treats a missing
    /// `appState` row as a read failure or as an invalid global (a Default
    /// pane must resolve `(.codexSettings, true)`), or if setDefault uses a
    /// bare UPDATE (no row would be recreated) or writes any other column
    /// (the recreated row keeps the column default 0 for auto-deliver).
    @Test func missingAppStateRowReadsCodexSettingsAndSetDefaultRecreatesIt() async throws {
        let f = try await F.makeDatabase()
        try await F.execute(f.url, "DELETE FROM appState;")
        try #require(try await F.query(f.url, "SELECT count(*) FROM appState;") == "0")

        let codexSettings: DefaultResult = .success(.valid(.codexSettings))
        let readGlobal = F.result { try f.store.readDefault() }
        #expect(readGlobal == codexSettings)
        let resolved = F.result { try f.store.resolveLaunch(paneID: f.a.id) }
        #expect(resolved == launch(.codexSettings, followed: true))

        try F.requireSetDefault(f.store, .on)
        #expect(try await F.query(f.url, "SELECT count(*) FROM appState;") == "1")
        #expect(try await F.query(f.url, "SELECT typeof(codexNetworkAccessDefault)||'|'||quote(codexNetworkAccessDefault)||'|'||autoDeliverWhenIdleDefault FROM appState WHERE id=1;")
                == "integer|1|0")
    }

    // MARK: - N12 owners

    nonisolated enum UnsupportedOwner: String, CaseIterable, Sendable {
        case missing, claude, shell, apiChat, degradedCodex
    }

    /// N12, D9, SP10. Each existing refused owner carries a leftover cell 1
    /// written by raw SQL, so a store that skips the owner check would read
    /// On instead of refusing. Fails if GRDBCodexNetworkAccessStore's owner
    /// check accepts a recognised other CLI (raw `claude`, `shell`), drops
    /// the exact `kind == 'terminal'` test (the Codex-tagged API chat),
    /// trims or case-folds `cli` (raw `'CODEX'` would be owned; it launches
    /// as Claude), reports a missing pane as anything but `.paneGone`, skips
    /// the check on any of the four entry points, or writes on refusal.
    /// A's `.valid(.on)` is the permit.
    @Test(arguments: UnsupportedOwner.allCases)
    func unsupportedOwnersAreRefusedEverywhere(owner shape: UnsupportedOwner) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        let owner: PaneRecord?
        let error: CodexNetworkAccessError
        let expectedRaw: String
        switch shape {
        case .missing: owner = nil; error = .paneGone; expectedRaw = ""
        case .claude: owner = f.claude; error = .unsupportedPane; expectedRaw = "claude|terminal"
        case .shell: owner = f.shell; error = .unsupportedPane; expectedRaw = "shell|terminal"
        case .apiChat: owner = f.chat; error = .unsupportedPane; expectedRaw = "codex|apiChat"
        case .degradedCodex: owner = f.degraded; error = .unsupportedPane; expectedRaw = "CODEX|terminal"
        }
        let id = owner?.id ?? PaneID()
        try #require(try await F.query(f.url, "SELECT cli||'|'||kind FROM pane WHERE id='\(F.lower(id))';") == expectedRaw,
                     "fixture premise: the owner's raw cli and kind")
        if owner != nil { try await F.seed(f.url, pane: id, value: 1) }
        let baseline = try await F.rows(f.url)

        let permit: PaneResult = .success(.valid(.on))
        let readA = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == permit)

        #expect(throws: error) { try f.store.readPaneSetting(paneID: id) }
        #expect(throws: error) { try f.store.resolveLaunch(paneID: id) }
        #expect(throws: error) {
            try f.store.setPaneSetting(paneID: id, .off, expected: .on, expectedSessionID: owner?.claudeSessionId)
        }
        #expect(throws: error) {
            try f.store.setPaneSetting(paneID: id, .useDefault, expected: .on, expectedSessionID: owner?.claudeSessionId)
        }
        #expect(throws: error) {
            try f.store.replaceInvalidPaneSetting(paneID: id, .off, expectedStoredLiteral: "1",
                                                  expectedSessionID: owner?.claudeSessionId)
        }
        #expect(try await F.rows(f.url) == baseline)
        #expect(try await F.cell(f.url, pane: id) == (owner == nil ? "" : "integer|1"))
    }

    // MARK: - N13 compare-and-set

    nonisolated enum StaleSetting: String, CaseIterable, Sendable {
        case expectedOff, expectedDefault, expectedOnButCleared
    }

    /// N13 (stale expected setting), SP7. Fails if
    /// GRDBCodexNetworkAccessStore.setPaneSetting drops the
    /// `current == expected` compare inside its transaction, so a stale
    /// write overwrites. A reloaded expectation then permits the same write.
    @Test(arguments: StaleSetting.allCases)
    func staleExpectedSettingRefuses(stale: StaleSetting) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        let expected: CodexNetworkAccessPaneSetting
        var retained: CodexNetworkAccessPaneSetting = .on
        var retainedCell = "integer|1"
        switch stale {
        case .expectedOff:
            expected = .off
        case .expectedDefault:
            expected = .useDefault
        case .expectedOnButCleared:
            try await F.execute(f.url, "DELETE FROM paneCodexNetworkAccess WHERE paneId='\(F.lower(f.a.id))';")
            expected = .on; retained = .useDefault; retainedCell = ""
        }
        try #require(try await F.cell(f.url, pane: f.a.id) == retainedCell)

        #expect(throws: CodexNetworkAccessError.staleTarget) {
            try f.store.setPaneSetting(paneID: f.a.id, .off, expected: expected, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == retainedCell)
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")
        try F.requireSave(f.store, pane: f.a, .off, expected: retained)
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|0")
    }

    nonisolated enum DurableConversation: String, CaseIterable, Sendable {
        case changed, cleared, malformed
        /// Amendment 1 row A18: captured with no conversation ID, then assigned one.
        case assigned
    }

    /// N13 (durable conversation), SP7. The owner's conversation ID is
    /// changed by direct SQL after the caller captured it, so only a compare
    /// inside the write transaction sees it. Fails if
    /// GRDBCodexNetworkAccessStore.setPaneSetting drops the
    /// `expectedSessionID` compare (changed and cleared would write), or
    /// decodes a malformed ID as nil or skips it (it must be
    /// `.invalidStoredValue`). Changed and cleared then permit a write that
    /// carries the new durable ID.
    ///
    /// Amendment 1 row A18 (finding 7), SP20. `assigned`: the target is
    /// captured while the owner has no conversation ID (`expectedSessionID`
    /// nil), then an ID is assigned by SQL. Fails if
    /// GRDBCodexNetworkAccessStore's `requireSession` accepts any stored ID
    /// when the expectation is nil (mutation b19), which would write over a
    /// conversation the caller never saw. Green on the correct code by
    /// design; its red is observed only with b19 applied.
    @Test(arguments: DurableConversation.allCases)
    func durableConversationChangeRefusesWrite(change: DurableConversation) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        let captured = try #require(f.a.claudeSessionId)
        let replacement = UUID()
        try #require(replacement != captured)
        let literal: String
        let expectedRaw: String
        let error: CodexNetworkAccessError
        switch change {
        case .changed: literal = "'\(F.lower(replacement))'"; expectedRaw = F.lower(replacement); error = .staleTarget
        case .cleared: literal = "NULL"; expectedRaw = "NULL"; error = .staleTarget
        case .malformed: literal = "'not-a-uuid'"; expectedRaw = "not-a-uuid"; error = .invalidStoredValue
        case .assigned: literal = "'\(F.lower(replacement))'"; expectedRaw = F.lower(replacement); error = .staleTarget
        }
        let ownerSQL = "SELECT IFNULL(claudeSessionId,'NULL') FROM pane WHERE id='\(F.lower(f.a.id))';"
        if change == .assigned {
            // The captured state: the owner has no conversation ID yet.
            try await F.execute(f.url, "UPDATE pane SET claudeSessionId=NULL WHERE id='\(F.lower(f.a.id))';")
            try #require(try await F.query(f.url, ownerSQL) == "NULL", "fixture premise: captured with no conversation ID")
        }
        let expectedSession: UUID? = change == .assigned ? nil : captured
        try await F.execute(f.url, "UPDATE pane SET claudeSessionId=\(literal) WHERE id='\(F.lower(f.a.id))';")
        try #require(try await F.query(f.url, ownerSQL) == expectedRaw)

        #expect(throws: error) {
            try f.store.setPaneSetting(paneID: f.a.id, .off, expected: .on, expectedSessionID: expectedSession)
        }
        #expect(throws: error) {
            try f.store.setPaneSetting(paneID: f.a.id, .useDefault, expected: .on, expectedSessionID: expectedSession)
        }
        #expect(try await F.rows(f.url) == pairRows(f))
        #expect(try await F.query(f.url, ownerSQL) == expectedRaw)

        switch change {
        case .changed, .cleared, .assigned:
            let current: UUID? = change == .cleared ? nil : replacement
            try F.requireSave(f.store, pane: f.a, .off, expected: .on, sessionID: .some(current))
            #expect(try await F.cell(f.url, pane: f.a.id) == "integer|0")
        case .malformed:
            break
        }
    }

    nonisolated enum ReadOnlySource: String, CaseIterable, Sendable {
        case constructedReadOnly, supersededDatabase
    }

    /// N13 (read-only), N15 (read-only), D8. B's cell is forced to 2 so the
    /// repair path has a real invalid cell to refuse. Fails if
    /// GRDBCodexNetworkAccessStore omits the `isReadOnly` guard on
    /// setPaneSetting, replaceInvalidPaneSetting or setDefault (each would
    /// write), maps it to another error, or refuses reads on a read-only
    /// store (A's On, B's invalid literal and the NULL global must read).
    @Test(arguments: ReadOnlySource.allCases)
    func readOnlyStoreRefusesWritesButReads(source: ReadOnlySource) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try await F.forceCell(f.url, pane: f.b.id, literal: "2", raw: "integer|2")
        let store: GRDBCodexNetworkAccessStore
        switch source {
        case .constructedReadOnly:
            store = GRDBCodexNetworkAccessStore(queue: f.database.queue, isReadOnly: true)
        case .supersededDatabase:
            try await F.execute(f.url, "INSERT INTO grdb_migrations(identifier) VALUES('v999_codex_network_access_readonly_fixture');")
            let database = try KlassTermDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
            try #require(database.isReadOnly, "fixture premise: a newer schema opens read-only")
            store = GRDBCodexNetworkAccessStore(queue: database.queue, isReadOnly: database.isReadOnly)
        }
        let on: PaneResult = .success(.valid(.on))
        let readA = F.result { try store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == on)
        let invalid: PaneResult = .success(.invalid(storedLiteral: "2"))
        let readB = F.result { try store.readPaneSetting(paneID: f.b.id) }
        #expect(readB == invalid)
        let codexSettings: DefaultResult = .success(.valid(.codexSettings))
        let readGlobal = F.result { try store.readDefault() }
        #expect(readGlobal == codexSettings)
        let resolved = F.result { try store.resolveLaunch(paneID: f.a.id) }
        #expect(resolved == launch(.on, followed: false))

        #expect(throws: CodexNetworkAccessError.readOnly) {
            try store.setPaneSetting(paneID: f.a.id, .off, expected: .on, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(throws: CodexNetworkAccessError.readOnly) {
            try store.setPaneSetting(paneID: f.a.id, .useDefault, expected: .on, expectedSessionID: f.a.claudeSessionId)
        }
        #expect(throws: CodexNetworkAccessError.readOnly) {
            try store.replaceInvalidPaneSetting(paneID: f.b.id, .off, expectedStoredLiteral: "2",
                                                expectedSessionID: f.b.claudeSessionId)
        }
        #expect(throws: CodexNetworkAccessError.readOnly) { try store.setDefault(.on) }
        #expect(try await F.rows(f.url) == pairRows(f, b: "2"))
        #expect(try await F.globalCell(f.url) == "null|NULL")
    }

    /// N13 (Default deletes A's row only). Fails if
    /// GRDBCodexNetworkAccessStore.setPaneSetting(.useDefault) writes a
    /// sentinel row instead of deleting, deletes every row, or refuses the
    /// Default-to-Default no-op delete (D5's "saving an unchanged value
    /// still restarts" needs that write to succeed).
    @Test func useDefaultDeletesOnlyThatRow() async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try F.requireSave(f.store, pane: f.a, .useDefault, expected: .on)
        #expect(try await F.rows(f.url) == F.expectedRows([(f.b.id, "0")]))
        let useDefault: PaneResult = .success(.valid(.useDefault))
        let readA = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
        #expect(readA == useDefault)
        try F.requireSave(f.store, pane: f.a, .useDefault, expected: .useDefault)
        #expect(try await F.rows(f.url) == F.expectedRows([(f.b.id, "0")]))
        let resolved = F.result { try f.store.resolveLaunch(paneID: f.a.id) }
        #expect(resolved == launch(.codexSettings, followed: true))
    }

    // MARK: - N14 replaceInvalidPaneSetting

    /// N14 permits, SP11. For every N8 cell: Fails if
    /// GRDBCodexNetworkAccessStore.replaceInvalidPaneSetting cannot match a
    /// cell of some storage class on its `quote()` literal (a
    /// `CAST(... AS TEXT)` compare misses the text and blob arms), writes a
    /// type other than integer, writes a sentinel instead of deleting for
    /// Default, or touches B's row. After each repair the plain read
    /// returns the new setting.
    @Test(arguments: CodexNetworkAccessStoreTests.invalidPaneCells)
    func replaceRepairsEachInvalidCell(cell: InvalidCell) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        let repairs: [(CodexNetworkAccessPaneSetting, String)] = [(.on, "integer|1"), (.off, "integer|0"), (.useDefault, "")]
        for (setting, raw) in repairs {
            try await F.forceCell(f.url, pane: f.a.id, literal: cell.literal, raw: cell.raw)
            try F.requireReplace(f.store, pane: f.a, setting, literal: cell.quoted)
            #expect(try await F.cell(f.url, pane: f.a.id) == raw)
            #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")
            let repaired: PaneResult = .success(.valid(setting))
            let readA = F.result { try f.store.readPaneSetting(paneID: f.a.id) }
            #expect(readA == repaired)
        }
    }

    nonisolated enum StaleCell: String, CaseIterable, Sendable {
        case otherLiteral, repairedToValid, removed, validCellLiteral, realSpelling
    }

    /// N14 refusals, SP11. A's cell starts as integer 2 and is then changed
    /// by direct SQL after the caller "read" its literal, so only a compare
    /// inside the write transaction sees it. Fails if
    /// replaceInvalidPaneSetting compares only existence, skips the literal
    /// compare (`"-1"` against a stored 2), skips the "current cell is
    /// invalid" check (a cell repaired to 1, or a valid 1 named by its own
    /// literal `"1"`, would be overwritten), upserts when the row is gone,
    /// or compares numerically instead of type-exact `quote()` (`"2.0"`
    /// would match integer 2). Each arm then permits the honest write.
    @Test(arguments: StaleCell.allCases)
    func replaceRefusesAChangedOrValidCell(stale: StaleCell) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: "2", raw: "integer|2")
        let expectedLiteral: String
        let retained: String
        switch stale {
        case .otherLiteral:
            expectedLiteral = "-1"; retained = "integer|2"
        case .repairedToValid:
            try await F.execute(f.url, "UPDATE paneCodexNetworkAccess SET networkAccess=1 WHERE paneId='\(F.lower(f.a.id))';")
            expectedLiteral = "2"; retained = "integer|1"
        case .removed:
            try await F.execute(f.url, "DELETE FROM paneCodexNetworkAccess WHERE paneId='\(F.lower(f.a.id))';")
            expectedLiteral = "2"; retained = ""
        case .validCellLiteral:
            try await F.execute(f.url, "UPDATE paneCodexNetworkAccess SET networkAccess=1 WHERE paneId='\(F.lower(f.a.id))';")
            expectedLiteral = "1"; retained = "integer|1"
        case .realSpelling:
            expectedLiteral = "2.0"; retained = "integer|2"
        }
        try #require(try await F.cell(f.url, pane: f.a.id) == retained, "fixture premise: the current cell")

        #expect(throws: CodexNetworkAccessError.staleTarget) {
            try f.store.replaceInvalidPaneSetting(paneID: f.a.id, .off, expectedStoredLiteral: expectedLiteral,
                                                  expectedSessionID: f.a.claudeSessionId)
        }
        #expect(throws: CodexNetworkAccessError.staleTarget) {
            try f.store.replaceInvalidPaneSetting(paneID: f.a.id, .useDefault, expectedStoredLiteral: expectedLiteral,
                                                  expectedSessionID: f.a.claudeSessionId)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == retained)
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")

        switch stale {
        case .otherLiteral, .realSpelling:
            try F.requireReplace(f.store, pane: f.a, .off, literal: "2")
        case .repairedToValid, .validCellLiteral:
            try F.requireSave(f.store, pane: f.a, .off, expected: .on)
        case .removed:
            try F.requireSave(f.store, pane: f.a, .off, expected: .useDefault)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|0")
    }

    /// N14 (durable conversation), SP7, SP11. Fails if
    /// replaceInvalidPaneSetting drops the `expectedSessionID` compare: the
    /// conversation is changed by direct SQL after capture, so only a
    /// compare inside the write transaction refuses. A repair carrying the
    /// new ID is the permit.
    @Test func replaceRefusesAChangedConversation() async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try await F.forceCell(f.url, pane: f.a.id, literal: "2", raw: "integer|2")
        let replacement = UUID()
        try #require(replacement != f.a.claudeSessionId)
        try await F.execute(f.url, "UPDATE pane SET claudeSessionId='\(F.lower(replacement))' WHERE id='\(F.lower(f.a.id))';")
        try #require(try await F.query(f.url, "SELECT claudeSessionId FROM pane WHERE id='\(F.lower(f.a.id))';") == F.lower(replacement))

        #expect(throws: CodexNetworkAccessError.staleTarget) {
            try f.store.replaceInvalidPaneSetting(paneID: f.a.id, .off, expectedStoredLiteral: "2",
                                                  expectedSessionID: f.a.claudeSessionId)
        }
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|2")
        try F.requireReplace(f.store, pane: f.a, .off, literal: "2", sessionID: .some(replacement))
        #expect(try await F.cell(f.url, pane: f.a.id) == "integer|0")
        #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")
    }

    // MARK: - N15 setDefault

    /// N15, D6. `autoDeliverWhenIdleDefault` and `selectedPaneId` are set
    /// first by raw SQL. Fails if GRDBCodexNetworkAccessStore.setDefault
    /// writes anything but NULL for Use Codex Settings, integer 1 for On and
    /// integer 0 for Off (a text `'on'`, a swapped pair, a 0 for Use Codex
    /// Settings), uses `INSERT OR REPLACE` (the row's other columns would
    /// reset to their defaults), or writes a second row.
    @Test func setDefaultWritesEachModeWithoutTouchingOtherColumns() async throws {
        let f = try await F.makeDatabase()
        let othersSQL = "SELECT count(*)||'|'||autoDeliverWhenIdleDefault||'|'||IFNULL(selectedPaneId,'NULL') FROM appState;"
        try await F.execute(f.url, "UPDATE appState SET autoDeliverWhenIdleDefault=1, selectedPaneId='\(F.lower(f.a.id))' WHERE id=1;")
        let others = "1|1|\(F.lower(f.a.id))"
        try #require(try await F.query(f.url, othersSQL) == others)
        let modes: [(CodexNetworkAccessMode, String)] = [(.on, "integer|1"), (.off, "integer|0"), (.codexSettings, "null|NULL")]
        for (mode, raw) in modes {
            try F.requireSetDefault(f.store, mode)
            #expect(try await F.globalCell(f.url) == raw)
            let expected: DefaultResult = .success(.valid(mode))
            let readGlobal = F.result { try f.store.readDefault() }
            #expect(readGlobal == expected)
            #expect(try await F.query(f.url, othersSQL) == others)
        }
    }

    /// N15 (repair), D8. Fails if setDefault reads the current global first
    /// and refuses or skips the write when it is invalid: Settings must be
    /// able to overwrite any invalid global by choosing a value.
    @Test(arguments: CodexNetworkAccessStoreTests.invalidDefaultCells)
    func setDefaultRepairsAnInvalidGlobal(cell: InvalidCell) async throws {
        let f = try await F.makeDatabase()
        try await F.forceDefault(f.url, literal: cell.literal, raw: cell.raw)
        try F.requireSetDefault(f.store, .off)
        #expect(try await F.globalCell(f.url) == "integer|0")
        let off: DefaultResult = .success(.valid(.off))
        let readGlobal = F.result { try f.store.readDefault() }
        #expect(readGlobal == off)
    }

    // MARK: - N16 broken storage

    nonisolated enum BrokenStorage: String, CaseIterable, Sendable {
        case missingTable, insertFailure, updateFailure, deleteFailure, defaultWriteFailure, missingDefaultColumn
    }

    /// N16, SP5. Fails if GRDBCodexNetworkAccessStore swallows a SELECT or
    /// write error, maps it to a value (`.useDefault`, `.codexSettings`),
    /// or rethrows GRDB's error instead of `.persistenceFailed`. Triggers
    /// fail every write form for A (and both forms on appState), so the
    /// fixture does not prescribe UPSERT versus UPDATE versus REPLACE. The
    /// missing-table arm's global read and the missing-column arm's On
    /// launch are permits: each read touches only what it needs, so an On
    /// pane still resolves while the global column is gone (SP5). Every
    /// pane row survives.
    @Test(arguments: BrokenStorage.allCases)
    func brokenStorageFailsClosed(shape: BrokenStorage) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        let panes = try f.workstreams.loadAll().panes
        switch shape {
        case .missingTable:
            try await F.execute(f.url, "DROP TABLE paneCodexNetworkAccess;")
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE name='paneCodexNetworkAccess';") == "0")
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.readPaneSetting(paneID: f.a.id) }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.resolveLaunch(paneID: f.a.id) }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) {
                try f.store.setPaneSetting(paneID: f.a.id, .off, expected: .on, expectedSessionID: f.a.claudeSessionId)
            }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) {
                try f.store.replaceInvalidPaneSetting(paneID: f.a.id, .off, expectedStoredLiteral: "2",
                                                      expectedSessionID: f.a.claudeSessionId)
            }
            let codexSettings: DefaultResult = .success(.valid(.codexSettings))
            let readGlobal = F.result { try f.store.readDefault() }
            #expect(readGlobal == codexSettings)
        case .insertFailure, .updateFailure, .deleteFailure:
            var current: CodexNetworkAccessPaneSetting = .on
            var currentCell = "integer|1"
            if shape == .insertFailure {
                try await F.execute(f.url, "DELETE FROM paneCodexNetworkAccess WHERE paneId='\(F.lower(f.a.id))';")
                current = .useDefault; currentCell = ""
            }
            try await F.execute(f.url, """
                CREATE TRIGGER fail_network_insert BEFORE INSERT ON paneCodexNetworkAccess
                WHEN NEW.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected network write failure'); END;
                CREATE TRIGGER fail_network_update BEFORE UPDATE ON paneCodexNetworkAccess
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected network write failure'); END;
                CREATE TRIGGER fail_network_delete BEFORE DELETE ON paneCodexNetworkAccess
                WHEN OLD.paneId='\(F.lower(f.a.id))' BEGIN SELECT RAISE(ABORT,'injected network write failure'); END;
                """)
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name LIKE 'fail_network_%';") == "3")
            let setting: CodexNetworkAccessPaneSetting = shape == .deleteFailure ? .useDefault : .off
            #expect(throws: CodexNetworkAccessError.persistenceFailed) {
                try f.store.setPaneSetting(paneID: f.a.id, setting, expected: current, expectedSessionID: f.a.claudeSessionId)
            }
            #expect(try await F.cell(f.url, pane: f.a.id) == currentCell)
            #expect(try await F.cell(f.url, pane: f.b.id) == "integer|0")
        case .defaultWriteFailure:
            try await F.execute(f.url, """
                CREATE TRIGGER fail_default_insert BEFORE INSERT ON appState
                BEGIN SELECT RAISE(ABORT,'injected default write failure'); END;
                CREATE TRIGGER fail_default_update BEFORE UPDATE ON appState
                BEGIN SELECT RAISE(ABORT,'injected default write failure'); END;
                """)
            try #require(try await F.query(f.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name LIKE 'fail_default_%';") == "2")
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.setDefault(.on) }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.setDefault(.codexSettings) }
            #expect(try await F.globalCell(f.url) == "null|NULL")
        case .missingDefaultColumn:
            try await F.execute(f.url, "ALTER TABLE appState RENAME COLUMN codexNetworkAccessDefault TO renamedNetworkDefaultFixture;")
            try #require(try await F.query(f.url, "SELECT count(*) FROM pragma_table_info('appState') WHERE name='codexNetworkAccessDefault';") == "0")
            try await F.execute(f.url, "DELETE FROM paneCodexNetworkAccess WHERE paneId='\(F.lower(f.b.id))';")
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.readDefault() }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.resolveLaunch(paneID: f.b.id) }
            #expect(throws: CodexNetworkAccessError.persistenceFailed) { try f.store.setDefault(.on) }
            let resolvedOn = F.result { try f.store.resolveLaunch(paneID: f.a.id) }
            #expect(resolvedOn == launch(.on, followed: false))
        }
        #expect(try f.workstreams.loadAll().panes == panes)
    }

    // MARK: - N17, N18 cascade and isolation

    /// N17, SP12. Fails if v21's `ON DELETE CASCADE` is removed (removePane
    /// or deleteWorkstream would fail on the FK or leave A's row), the
    /// cascade is broadened to sibling rows, or a pane delete clears the
    /// global. B is moved to another workstream first and must survive.
    @Test(arguments: [false, true])
    func paneAndWorkstreamDeletesCascade(deleteWorkstream: Bool) async throws {
        let f = try await F.makeDatabase()
        try await seedPair(f)
        try await F.execute(f.url, "UPDATE appState SET codexNetworkAccessDefault=1 WHERE id=1;")
        try #require(try await F.globalCell(f.url) == "integer|1")
        try f.workstreams.movePane(id: f.b.id, toWorkstream: f.destinationID)
        try #require(try f.workstreams.loadAll().panes.first(where: { $0.id == f.b.id })?.workstreamId == f.destinationID)
        if deleteWorkstream { try f.workstreams.deleteWorkstream(id: f.workstreamID) }
        else { try f.workstreams.removePane(id: f.a.id) }
        try #require(try f.workstreams.loadAll().panes.contains(where: { $0.id == f.a.id }) == false)

        #expect(try await F.query(f.url, "SELECT count(*) FROM paneCodexNetworkAccess WHERE paneId='\(F.lower(f.a.id))';") == "0")
        #expect(try await F.rows(f.url) == F.expectedRows([(f.b.id, "0")]))
        #expect(try await F.globalCell(f.url) == "integer|1")
        #expect(throws: CodexNetworkAccessError.paneGone) { try f.store.readPaneSetting(paneID: f.a.id) }
        let off: PaneResult = .success(.valid(.off))
        let readB = F.result { try f.store.readPaneSetting(paneID: f.b.id) }
        #expect(readB == off)
    }

    /// N18. Fails if GRDBCodexNetworkAccessStore writes into
    /// `paneCodexAutoCompaction` (or v21 reuses that table or column), or if
    /// a compaction write or clear touches `paneCodexNetworkAccess`. The
    /// compaction rows come from the shipped compaction store and are
    /// compared as literals.
    @Test func networkAndCompactionTablesAreIsolated() async throws {
        let f = try await F.makeDatabase()
        let compaction = GRDBCodexAutoCompactionStore(queue: f.database.queue, isReadOnly: false)
        let compactionSQL = "SELECT paneId||'|'||typeof(tokenLimit)||'|'||tokenLimit FROM paneCodexAutoCompaction ORDER BY paneId;"
        try compaction.setOverride(paneID: f.a.id, tokenLimit: 3000, expectedTokenLimit: nil, expectedSessionID: f.a.claudeSessionId)
        try #require(try await F.query(f.url, compactionSQL) == "\(F.lower(f.a.id))|integer|3000")

        try F.requireSave(f.store, pane: f.a, .on, expected: .useDefault)
        #expect(try await F.query(f.url, compactionSQL) == "\(F.lower(f.a.id))|integer|3000")
        #expect(try await F.rows(f.url) == F.expectedRows([(f.a.id, "1")]))

        try compaction.setOverride(paneID: f.a.id, tokenLimit: 4000, expectedTokenLimit: 3000, expectedSessionID: f.a.claudeSessionId)
        #expect(try await F.rows(f.url) == F.expectedRows([(f.a.id, "1")]))
        try compaction.setOverride(paneID: f.a.id, tokenLimit: nil, expectedTokenLimit: 4000, expectedSessionID: f.a.claudeSessionId)
        #expect(try await F.query(f.url, compactionSQL) == "")
        #expect(try await F.rows(f.url) == F.expectedRows([(f.a.id, "1")]))

        try F.requireSave(f.store, pane: f.a, .useDefault, expected: .on)
        #expect(try await F.rows(f.url) == "")
        #expect(try compaction.readOverride(paneID: f.a.id) == nil)
    }

    // MARK: - N19 in-memory store

    /// N19. Fails if InMemoryCodexNetworkAccessStore starts at anything but
    /// `.useDefault` and `.codexSettings`, loses a set value or leaks it to
    /// another pane, resolves without following its own global for a
    /// Default pane, or ever writes through replaceInvalidPaneSetting (it
    /// cannot hold an invalid cell, so every repair is stale and the value
    /// is unchanged).
    @Test func inMemoryStoreStartsAtDefaultsAndRoundTrips() throws {
        let store = InMemoryCodexNetworkAccessStore()
        let a = PaneID(), b = PaneID()
        let useDefault: PaneResult = .success(.valid(.useDefault))
        let codexSettings: DefaultResult = .success(.valid(.codexSettings))
        let read1 = F.result { try store.readPaneSetting(paneID: a) }
        #expect(read1 == useDefault)
        let read2 = F.result { try store.readDefault() }
        #expect(read2 == codexSettings)
        let resolved1 = F.result { try store.resolveLaunch(paneID: a) }
        #expect(resolved1 == launch(.codexSettings, followed: true))

        let saved1 = F.result { try store.setPaneSetting(paneID: a, .on, expected: .useDefault, expectedSessionID: nil) }
        try #require((try? saved1.get()) != nil, "in-memory save must succeed")
        let on: PaneResult = .success(.valid(.on))
        let read3 = F.result { try store.readPaneSetting(paneID: a) }
        #expect(read3 == on)
        let read4 = F.result { try store.readPaneSetting(paneID: b) }
        #expect(read4 == useDefault)
        let resolved2 = F.result { try store.resolveLaunch(paneID: a) }
        #expect(resolved2 == launch(.on, followed: false))

        let savedDefault = F.result { try store.setDefault(.off) }
        try #require((try? savedDefault.get()) != nil, "in-memory default write must succeed")
        let off: DefaultResult = .success(.valid(.off))
        let read5 = F.result { try store.readDefault() }
        #expect(read5 == off)
        let resolved3 = F.result { try store.resolveLaunch(paneID: b) }
        #expect(resolved3 == launch(.off, followed: true))

        for literal in ["1", "2", "'1x'", "STUB"] {
            #expect(throws: CodexNetworkAccessError.staleTarget) {
                try store.replaceInvalidPaneSetting(paneID: a, .off, expectedStoredLiteral: literal, expectedSessionID: nil)
            }
        }
        let read6 = F.result { try store.readPaneSetting(paneID: a) }
        #expect(read6 == on)

        let saved2 = F.result { try store.setPaneSetting(paneID: a, .useDefault, expected: .on, expectedSessionID: nil) }
        try #require((try? saved2.get()) != nil, "in-memory clear must succeed")
        let read7 = F.result { try store.readPaneSetting(paneID: a) }
        #expect(read7 == useDefault)
        let resolved4 = F.result { try store.resolveLaunch(paneID: a) }
        #expect(resolved4 == launch(.off, followed: true))
        let savedDefault2 = F.result { try store.setDefault(.codexSettings) }
        try #require((try? savedDefault2.get()) != nil, "in-memory default reset must succeed")
        let read8 = F.result { try store.readDefault() }
        #expect(read8 == codexSettings)
    }
}
