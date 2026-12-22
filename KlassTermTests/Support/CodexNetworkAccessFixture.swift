import Foundation
import Testing
@testable import KlassTerm

/// Codex network access fixtures. B1 (policy) needs only the refusal texts;
/// B2 (store) adds the production database, the Codex panes `a` and `b`,
/// the `claude`, `shell` and `chat` owners, a degraded raw `'CODEX'` pane,
/// raw-SQL cell helpers and the v20 upgrade seam. Every file is under
/// TestScratch; no real Codex home, credential or process is used.
@MainActor
enum CodexNetworkAccessFixture {
    /// Refusal texts copied from the plan's Signatures section, never from
    /// production, so a reworded constant fails against an independent copy.
    static let invalidPaneSettingRefusal = "This pane's saved Codex network access setting is not valid, so the pane was not started. Choose Codex Network Access… in this pane's sidebar menu and save a setting. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let invalidDefaultRefusal = "The saved default for Codex network access is not valid, so this pane was not started. Choose a default in Settings > Codex, then choose Restart Pane."
    static let readOnlyInvalidRefusal = "This pane's Codex network access setting is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build to repair the setting."
    /// Amendment 1 (E1) literal, copied from the amendment, never from production.
    static let readOnlyInvalidDefaultRefusal = "The saved default for Codex network access is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build and choose a default in Settings > Codex."
    static let readFailureRefusal = "Could not read this pane's Codex network access setting, so the pane was not started. Choose Restart Pane to try again."

    // MARK: - B2 store support

    static let v15 = "v15_codex_auto_compaction"
    static let v20 = "v20_claude_auto_compaction"
    static let v21 = "v21_codex_network_access"

    /// A caught error as a comparable value (the Claude fixture's technique),
    /// so a store call that throws becomes an assertion failure naming the
    /// error, never a test error.
    typealias Caught = ClaudeAutoCompactionFixture.Caught

    static func result<T>(_ body: () throws -> T) -> Result<T, Caught> {
        ClaudeAutoCompactionFixture.result(body)
    }

    @MainActor
    struct DatabaseFixture {
        let database: KlassTermDatabase
        let url: URL
        let workstreams: GRDBWorkstreamStore
        let workstreamID: WorkstreamID
        let destinationID: WorkstreamID
        let project: ProjectRecord
        /// Codex terminal panes sharing folder, project and display name.
        let a: PaneRecord
        let b: PaneRecord
        let claude: PaneRecord
        let shell: PaneRecord
        /// A Codex-tagged API-chat record: isolates the kind check from cli.
        let chat: PaneRecord
        /// Inserted as Codex, then its raw `cli` forced to `'CODEX'`, which
        /// the tolerant decoder loads as a Claude pane (D9).
        let degraded: PaneRecord

        var store: GRDBCodexNetworkAccessStore {
            GRDBCodexNetworkAccessStore(queue: database.queue, isReadOnly: database.isReadOnly)
        }
    }

    static func databaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent(
            "codex-network-access-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("klassterm.sqlite")
    }

    static func lower(_ id: UUID) -> String { CodexAutoCompactionFixture.lower(id) }
    static func lower(_ id: PaneID) -> String { CodexAutoCompactionFixture.lower(id) }
    static func lower(_ id: WorkstreamID) -> String { CodexAutoCompactionFixture.lower(id) }

    static func query(_ url: URL, _ sql: String) async throws -> String {
        try await CodexAutoCompactionFixture.query(url, sql)
    }

    /// Runs through the sqlite3 CLI with `PRAGMA foreign_keys=ON` prepended.
    static func execute(_ url: URL, _ sql: String) async throws {
        try await CodexAutoCompactionFixture.execute(url, sql)
    }

    static func migrationCount(_ url: URL, _ identifier: String) async throws -> String {
        try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier='\(identifier)';")
    }

    /// `paneId|typeof|quote(networkAccess)` for every row, sorted by paneId.
    static func rows(_ url: URL) async throws -> String {
        try await query(url, "SELECT paneId||'|'||typeof(networkAccess)||'|'||quote(networkAccess) FROM paneCodexNetworkAccess ORDER BY paneId;")
    }

    /// `typeof|quote` of one pane's cell, or "" when the pane has no row.
    static func cell(_ url: URL, pane: PaneID) async throws -> String {
        try await query(url, "SELECT typeof(networkAccess)||'|'||quote(networkAccess) FROM paneCodexNetworkAccess WHERE paneId='\(lower(pane))';")
    }

    /// `typeof|quote` of the global cell, or "" when the appState row is gone.
    static func globalCell(_ url: URL) async throws -> String {
        try await query(url, "SELECT typeof(codexNetworkAccessDefault)||'|'||quote(codexNetworkAccessDefault) FROM appState WHERE id=1;")
    }

    /// Lines `<lower id>|integer|<value>` sorted, built from literals.
    static func expectedRows(_ pairs: [(PaneID, String)]) -> String {
        pairs.map { "\(lower($0.0))|integer|\($0.1)" }.sorted().joined(separator: "\n")
    }

    /// Writes a valid cell (`0` or `1`) by raw SQL with the CHECK active,
    /// independent of the store under test, then proves the stored pair.
    static func seed(_ url: URL, pane: PaneID, value: Int) async throws {
        try await execute(url, """
            INSERT INTO paneCodexNetworkAccess(paneId,networkAccess) VALUES('\(lower(pane))',\(value))
              ON CONFLICT(paneId) DO UPDATE SET networkAccess=excluded.networkAccess;
            """)
        try #require(try await cell(url, pane: pane) == "integer|\(value)", "fixture premise: the seeded cell")
    }

    /// Forces a pane cell to a raw SQL literal past the v21 CHECK. The CHECK
    /// is bypassed with `PRAGMA ignore_check_constraints=ON` on the same
    /// sqlite3 connection (no table rebuild). Column affinity still applies,
    /// so `1.0`, `'1'` and `'0 '` would land as integer 1 or 0; the `raw`
    /// premise catches any spelling that SQLite coerced.
    static func forceCell(_ url: URL, pane: PaneID, literal: String, raw: String) async throws {
        try await execute(url, """
            PRAGMA ignore_check_constraints=ON;
            INSERT INTO paneCodexNetworkAccess(paneId,networkAccess) VALUES('\(lower(pane))',\(literal))
              ON CONFLICT(paneId) DO UPDATE SET networkAccess=excluded.networkAccess;
            """)
        try #require(try await cell(url, pane: pane) == raw, "fixture premise: the raw stored type and value")
    }

    /// Forces the global cell past its CHECK the same way, then proves it.
    static func forceDefault(_ url: URL, literal: String, raw: String) async throws {
        try await execute(url, "PRAGMA ignore_check_constraints=ON; UPDATE appState SET codexNetworkAccessDefault=\(literal) WHERE id=1;")
        try #require(try await globalCell(url) == raw, "fixture premise: the raw stored global type and value")
    }

    /// Rewrites a pane's raw `cli` (or `kind`) column and proves the text.
    /// v5 declares `cli TEXT NOT NULL` with no CHECK; `kind` has none either.
    static func setRawColumn(_ url: URL, pane: PaneID, column: String, to text: String) async throws {
        try await execute(url, "UPDATE pane SET \(column)='\(text)' WHERE id='\(lower(pane))';")
        try #require(try await query(url, "SELECT '['||\(column)||']' FROM pane WHERE id='\(lower(pane))';") == "[\(text)]",
                     "fixture premise: the raw pane column holds the forced text")
    }

    /// The production database at the latest schema with six panes. The v21
    /// premise runs first, so with the migration absent every test that
    /// needs the new table stops on one named assertion before any
    /// new-table SQL.
    static func makeDatabase() async throws -> DatabaseFixture {
        let url = try databaseURL()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await migrationCount(url, v21) == "1",
                     "v21_codex_network_access must be registered before new-table fixture SQL")
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let source = try workstreams.createWorkstream(name: "Source")
        let destination = try workstreams.createWorkstream(name: "Destination")
        let project = ProjectRecord(folderPath: "/fixture/shared-codex-network-folder", displayName: "Shared project", defaultBranch: "main")
        try GRDBProjectRegistryStore(queue: database.queue).save(
            ProjectRegistrySnapshot(schemaVersion: 1, projects: [project])
        )
        let a = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        let claude = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                                displayName: "Claude", claudeSessionId: UUID(), cli: .claude, ordinal: 2)
        let shell = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                               displayName: "Shell", cli: .shell, ordinal: 3)
        let chat = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                              displayName: "API chat", cli: .codex, kind: .apiChat, ordinal: 4)
        let degraded = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                                  displayName: "Degraded", claudeSessionId: UUID(), cli: .codex, ordinal: 5)
        for pane in [a, b, claude, shell] { _ = try workstreams.insertPane(pane) }
        _ = try workstreams.insertAPIChatPane(
            pane: chat, chat: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "fixture-model")
        )
        _ = try workstreams.insertPane(degraded)
        try await setRawColumn(url, pane: degraded.id, column: "cli", to: "CODEX")

        let persisted = try workstreams.loadAll().panes
        try #require(persisted.map(\.id) == [a.id, b.id, claude.id, shell.id, chat.id, degraded.id])
        try #require(a.id != b.id && a.claudeSessionId != b.claudeSessionId)
        try #require(a.folderPath == b.folderPath && a.projectId == b.projectId && a.displayName == b.displayName)
        let loadedDegraded = try #require(persisted.first { $0.id == degraded.id })
        try #require(loadedDegraded.cli == .claude && loadedDegraded.kind == .terminal,
                     "fixture premise: the tolerant decoder loads raw 'CODEX' as a Claude terminal pane")
        try #require(try await rows(url) == "", "fixture premise: no network rows yet")
        try #require(try await globalCell(url) == "null|NULL", "fixture premise: the global starts NULL")
        return DatabaseFixture(database: database, url: url, workstreams: workstreams,
                               workstreamID: source.id, destinationID: destination.id, project: project,
                               a: a, b: b, claude: claude, shell: shell, chat: chat, degraded: degraded)
    }

    /// A pane-setting save that must succeed; a thrown error becomes a
    /// `#require` failure naming it, never an uncaught test error.
    static func requireSave(
        _ store: some CodexNetworkAccessStore, pane: PaneRecord, _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting, sessionID: UUID?? = nil
    ) throws {
        let failure: String?
        do {
            try store.setPaneSetting(paneID: pane.id, setting, expected: expected,
                                     expectedSessionID: sessionID ?? pane.claudeSessionId)
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "Codex network access save must succeed; error: \(failure ?? "none")")
    }

    /// An invalid-cell repair that must succeed, mirroring `requireSave`.
    static func requireReplace(
        _ store: some CodexNetworkAccessStore, pane: PaneRecord, _ setting: CodexNetworkAccessPaneSetting,
        literal: String, sessionID: UUID?? = nil
    ) throws {
        let failure: String?
        do {
            try store.replaceInvalidPaneSetting(paneID: pane.id, setting, expectedStoredLiteral: literal,
                                                expectedSessionID: sessionID ?? pane.claudeSessionId)
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "Codex network access repair must succeed; error: \(failure ?? "none")")
    }

    // MARK: - B3 spawn support (real database, restored workspace)

    /// How a restored pane's `paneCodexNetworkAccess` cell is prepared.
    nonisolated enum RestoredCell: Sendable {
        case none
        case seeded(Int)
        case forced(literal: String, raw: String)
    }

    /// How the restored database's global cell is prepared.
    nonisolated enum RestoredGlobal: Sendable {
        case null
        case seeded(Int)
        case forced(literal: String, raw: String)
    }

    /// One pane in a restored workspace. Inserted as a Codex terminal pane
    /// with its own conversation ID; `rawCLI` rewrites the raw `cli` column
    /// after the cell is seeded (the FK only needs the pane row).
    nonisolated struct RestoredPane: Sendable {
        let cell: RestoredCell
        var rawCLI: String? = nil
    }

    @MainActor
    struct RestoredWorkspace {
        let workspace: PaneWorkspace
        let url: URL
        let records: [PaneRecord]
        let workstreamID: WorkstreamID

        /// The restored session and its fake port for `record`.
        func spawn(_ record: PaneRecord) throws -> CodexAutoCompactionSpawnFixture.Spawn {
            let session = try #require(workspace.panes.first { $0.id == record.id }, "premise: the pane was restored")
            let port = try #require(session.port as? FakeChildProcessPort)
            return CodexAutoCompactionSpawnFixture.Spawn(session: session, port: port)
        }

        func record(_ index: Int) throws -> PaneRecord {
            try #require(records.dropFirst(index).first, "premise: the fixture holds this pane")
        }
    }

    /// The production database at the latest schema, panes seeded by raw
    /// SQL (never through the store under test), optionally superseded by a
    /// newer migration so it reopens read-only, then a real-database
    /// `PaneWorkspace` restored through `loadPersistedState`, which wires
    /// every pane through the shared `wire(_:)`. The v21 premise runs first,
    /// so with the migration absent each caller stops on one named
    /// assertion before any new-table SQL.
    static func makeRestoredWorkspace(
        panes: [RestoredPane], global: RestoredGlobal = .null, supersede: Bool = false
    ) async throws -> RestoredWorkspace {
        let url = try databaseURL()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await migrationCount(url, v21) == "1",
                     "v21_codex_network_access must be registered before new-table fixture SQL")
        let owners = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try owners.createWorkstream(name: "Restored Codex network")
        var records: [PaneRecord] = []
        for (ordinal, pane) in panes.enumerated() {
            let record = PaneRecord(
                workstreamId: workstream.id, projectId: nil, folderPath: TestScratch.root.path,
                displayName: "Restored \(ordinal)", claudeSessionId: UUID(), cli: .codex, ordinal: ordinal
            )
            _ = try owners.insertPane(record)
            switch pane.cell {
            case .none:
                try #require(try await cell(url, pane: record.id) == "", "fixture premise: a Default pane has no row")
            case .seeded(let value):
                try await seed(url, pane: record.id, value: value)
            case .forced(let literal, let raw):
                try await forceCell(url, pane: record.id, literal: literal, raw: raw)
            }
            if let rawCLI = pane.rawCLI {
                try await setRawColumn(url, pane: record.id, column: "cli", to: rawCLI)
            }
            records.append(record)
        }
        switch global {
        case .null:
            try #require(try await globalCell(url) == "null|NULL", "fixture premise: the global starts NULL")
        case .seeded(let value):
            try await execute(url, "UPDATE appState SET codexNetworkAccessDefault=\(value) WHERE id=1;")
            try #require(try await globalCell(url) == "integer|\(value)", "fixture premise: the seeded global")
        case .forced(let literal, let raw):
            try await forceDefault(url, literal: literal, raw: raw)
        }
        if supersede {
            try await execute(url, "INSERT INTO grdb_migrations(identifier) VALUES('v999_codex_network_access_spawn_fixture');")
        }
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("network-b3-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), databaseFileURL: url,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil },
            mcpHomeDirectory: TestScratch.root.path
        )
        try #require(workspace.database.isReadOnly == supersede, "fixture premise: read-only exactly when superseded")
        try #require(workspace.codexNetworkAccessStore is GRDBCodexNetworkAccessStore,
                     "fixture premise: a real-database workspace selects the GRDB network store")
        workspace.loadPersistedState()
        for record in records {
            let session = try #require(workspace.panes.first { $0.id == record.id }, "fixture premise: the pane was restored")
            try #require(session.state == .dormant, "fixture premise: restore never auto-resumes")
            try #require(session.claudeSessionID == record.claudeSessionId, "fixture premise: the conversation ID was restored")
            let port = try #require(session.port as? FakeChildProcessPort)
            try #require(port.startedRequests.isEmpty, "fixture premise: nothing started during restore")
        }
        return RestoredWorkspace(workspace: workspace, url: url, records: records, workstreamID: workstream.id)
    }

    /// A global write that must succeed.
    static func requireSetDefault(_ store: some CodexNetworkAccessStore, _ mode: CodexNetworkAccessMode) throws {
        let failure: String?
        do {
            try store.setDefault(mode)
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "Codex network access default write must succeed; error: \(failure ?? "none")")
    }
}
