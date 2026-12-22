import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Claude auto-compaction fixtures (B2 store, B3 spawn). Production database,
/// workstream store and PaneWorkspace; fake child ports only. Every file is
/// under TestScratch; no real Claude configuration, credential or process.
@MainActor
enum ClaudeAutoCompactionFixture {
    private typealias Codex = CodexAutoCompactionFixture

    /// Amendment 1 (A4, A15) refusal texts, copied from the amendment's
    /// Signatures section, never from production. They replace the plan's
    /// single Step 3 text.
    static let invalidSettingRefusal = "This pane's saved auto-compaction window is not valid, so the pane was not started. Choose Set Auto-Compaction Threshold in this pane's sidebar menu to save a valid window or use Claude Default. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let readFailureRefusal = "Could not read this pane's auto-compaction setting, so the pane was not started. Choose Restart Pane to try again."

    /// A caught error as a comparable value, so a store call that throws
    /// becomes an assertion failure naming the error, never a test error.
    nonisolated struct Caught: Error, Equatable, Sendable {
        let description: String
    }

    static func result<T>(_ body: () throws -> T) -> Result<T, Caught> {
        do { return .success(try body()) } catch { return .failure(Caught(description: String(describing: error))) }
    }

    static let v20 = "v20_claude_auto_compaction"

    @MainActor
    struct DatabaseFixture {
        let database: KlassTermDatabase
        let url: URL
        let workstreams: GRDBWorkstreamStore
        let workstreamID: WorkstreamID
        let destinationID: WorkstreamID
        let project: ProjectRecord
        /// Claude terminal panes sharing folder, project and display name.
        let a: PaneRecord
        let b: PaneRecord
        let codex: PaneRecord
        let shell: PaneRecord
        /// A Claude-tagged API-chat record: isolates the kind check from cli.
        let chat: PaneRecord

        var store: GRDBClaudeAutoCompactionStore {
            GRDBClaudeAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
        }
    }

    static func lower(_ id: UUID) -> String { Codex.lower(id) }
    static func lower(_ id: PaneID) -> String { Codex.lower(id) }
    static func lower(_ id: WorkstreamID) -> String { Codex.lower(id) }

    static func query(_ url: URL, _ sql: String) async throws -> String {
        try await Codex.query(url, sql)
    }

    static func execute(_ url: URL, _ sql: String) async throws {
        try await Codex.execute(url, sql)
    }

    static func migrationCount(_ url: URL, _ identifier: String) async throws -> String {
        try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier='\(identifier)';")
    }

    /// `paneId|typeof|quote(value)` for every Claude override row, sorted.
    static func rows(_ url: URL) async throws -> String {
        try await query(url, "SELECT paneId||'|'||typeof(windowTokens)||'|'||quote(windowTokens) FROM paneClaudeAutoCompaction ORDER BY paneId;")
    }

    static func makeDatabase() throws -> DatabaseFixture {
        let url = try Codex.databaseURL()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let source = try workstreams.createWorkstream(name: "Source")
        let destination = try workstreams.createWorkstream(name: "Destination")
        let project = ProjectRecord(folderPath: "/fixture/shared-claude-folder", displayName: "Shared project", defaultBranch: "main")
        try GRDBProjectRegistryStore(queue: database.queue).save(
            ProjectRegistrySnapshot(schemaVersion: 1, projects: [project])
        )
        let a = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 1)
        let codex = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                               displayName: "Codex", claudeSessionId: UUID(), cli: .codex, ordinal: 2)
        let shell = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                               displayName: "Shell", cli: .shell, ordinal: 3)
        let chat = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                              displayName: "API chat", cli: .claude, kind: .apiChat, ordinal: 4)
        for pane in [a, b, codex, shell] { _ = try workstreams.insertPane(pane) }
        _ = try workstreams.insertAPIChatPane(
            pane: chat, chat: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "fixture-model")
        )
        let persisted = try workstreams.loadAll().panes
        try #require(persisted.map(\.id) == [a.id, b.id, codex.id, shell.id, chat.id])
        try #require(a.id != b.id && a.claudeSessionId != b.claudeSessionId)
        try #require(a.folderPath == b.folderPath && a.projectId == b.projectId && a.displayName == b.displayName)
        return DatabaseFixture(database: database, url: url, workstreams: workstreams,
                               workstreamID: source.id, destinationID: destination.id, project: project,
                               a: a, b: b, codex: codex, shell: shell, chat: chat)
    }

    /// A store write that must succeed: a thrown error becomes a `#require`
    /// failure naming the error, never an uncaught test error.
    static func requireSave(
        _ store: some ClaudeAutoCompactionStore, pane: PaneRecord, value: Int64?, expected: Int64?
    ) throws {
        let failure: String?
        do {
            try store.setOverride(paneID: pane.id, windowTokens: value,
                                  expectedWindowTokens: expected, expectedSessionID: pane.claudeSessionId)
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "Claude override save must succeed; error: \(failure ?? "none")")
    }

    /// Amendment 1: a repair that must succeed, mirroring `requireSave`.
    static func requireReplace(
        _ store: some ClaudeAutoCompactionStore, pane: PaneRecord, value: Int64?, literal: String,
        sessionID: UUID?? = nil
    ) throws {
        let failure: String?
        do {
            try store.replaceInvalidOverride(paneID: pane.id, windowTokens: value,
                                             expectedStoredLiteral: literal,
                                             expectedSessionID: sessionID ?? pane.claudeSessionId)
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "Claude invalid-cell repair must succeed; error: \(failure ?? "none")")
    }

    static func replace(_ f: DatabaseFixture, pane: PaneRecord, value: Int64?, literal: String) throws {
        try f.store.replaceInvalidOverride(paneID: pane.id, windowTokens: value,
                                           expectedStoredLiteral: literal, expectedSessionID: pane.claudeSessionId)
    }

    /// Amendment 1: rewrites a pane's raw `cli` (or `kind`) column by direct
    /// SQL, then proves the raw cell holds exactly that text. v5 declares
    /// `cli TEXT NOT NULL` with no CHECK, and `kind` has no CHECK either.
    static func setRawColumn(_ url: URL, pane: PaneID, column: String, to text: String) async throws {
        try await execute(url, "UPDATE pane SET \(column)='\(text)' WHERE id='\(lower(pane))';")
        try #require(try await query(url, "SELECT '['||\(column)||']' FROM pane WHERE id='\(lower(pane))';") == "[\(text)]",
                     "fixture premise: the raw pane column holds the forced text")
    }

    /// Amendment 1: forces a pane's override cell to a raw SQL literal with
    /// the CHECK bypassed (inserting the row when absent), then proves the
    /// stored `typeof|quote` pair.
    static func forceCell(_ url: URL, pane: PaneID, literal: String, raw: String) async throws {
        try await execute(url, """
            PRAGMA ignore_check_constraints=ON;
            INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(lower(pane))',\(literal))
              ON CONFLICT(paneId) DO UPDATE SET windowTokens=excluded.windowTokens;
            """)
        try #require(try await cell(url, pane: pane) == raw, "fixture premise: the raw stored type and value")
    }

    /// `typeof|quote` of one pane's override cell, or "" when absent.
    static func cell(_ url: URL, pane: PaneID) async throws -> String {
        try await query(url, "SELECT typeof(windowTokens)||'|'||quote(windowTokens) FROM paneClaudeAutoCompaction WHERE paneId='\(lower(pane))';")
    }

    static func save(_ f: DatabaseFixture, pane: PaneRecord, value: Int64?, expected: Int64?) throws {
        try f.store.setOverride(paneID: pane.id, windowTokens: value,
                                expectedWindowTokens: expected, expectedSessionID: pane.claudeSessionId)
    }

    // MARK: - B3 spawn support

    @MainActor
    struct Restored {
        let workspace: PaneWorkspace
        let spawn: CodexAutoCompactionSpawnFixture.Spawn
        let url: URL
        let record: PaneRecord
        let workstreamID: WorkstreamID
    }

    /// A real database with a Claude pane whose override 200000 is seeded by
    /// raw SQL (independent of the store under test), then the production
    /// PaneWorkspace initializer and restore path. The v20 premise keeps a
    /// missing migration red as an assertion before any new-table SQL.
    /// Amendment 1: `seed: nil` seeds no row; `rawCLI` rewrites the pane's
    /// raw `cli` column before the workspace loads it (A5, A6).
    static func makeRestored(seed: Int64? = 200_000, rawCLI: String? = nil) async throws -> Restored {
        let url = try Codex.databaseURL()
        let db = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!db.isReadOnly && db.openWarning == nil)
        try #require(try await migrationCount(url, v20) == "1", "B3 restore requires the real v20 migration before seeding its saved override")
        let store = GRDBWorkstreamStore(queue: db.queue)
        let workstream = try store.createWorkstream(name: "Restored Claude")
        let id = try CodexAutoCompactionSpawnFixture.sessionID()
        let record = PaneRecord(
            workstreamId: workstream.id, projectId: nil, folderPath: TestScratch.root.path,
            displayName: "Restored", claudeSessionId: id, cli: .claude, ordinal: 0
        )
        _ = try store.insertPane(record)
        if let seed {
            try await execute(url, "INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(lower(record.id))',\(seed));")
            try #require(try await rows(url) == "\(lower(record.id))|integer|\(seed)")
        } else {
            try #require(try await rows(url) == "")
        }
        if let rawCLI {
            try await setRawColumn(url, pane: record.id, column: "cli", to: rawCLI)
        }

        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("claude-b3-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), databaseFileURL: url,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil },
            mcpHomeDirectory: TestScratch.root.path
        )
        try #require(workspace.claudeAutoCompactionStore is GRDBClaudeAutoCompactionStore,
                     "premise: a real-database workspace selects the GRDB Claude store")
        workspace.loadPersistedState()
        let session = try #require(workspace.panes.first { $0.id == record.id })
        try #require(session.cli == .claude)
        let port = try #require(session.port as? FakeChildProcessPort)
        return Restored(workspace: workspace,
                        spawn: CodexAutoCompactionSpawnFixture.Spawn(session: session, port: port),
                        url: url, record: record, workstreamID: workstream.id)
    }

    /// Literal Claude launch-input oracle, independent of the argv writers:
    /// one `--settings <hook path>`, two `--mcp-config <path>` (user servers,
    /// then KlassTerm messaging), the fixture's user and MCP secret entries.
    static func requireClaudeLaunchInputs(
        _ f: CodexAutoCompactionSpawnFixture.Spawn, request: ChildSpawnRequest, attempt: Int = 1
    ) throws {
        let args = request.arguments
        let directory = HookConfigWriter.attemptDirectory(paneID: f.session.id, attempt: attempt).path
        try #require(args.filter { $0 == "--settings" }.count == 1, "premise: one Claude hook settings flag")
        let settings = try #require(args.firstIndex(of: "--settings"))
        let settingsPath = try #require(args.dropFirst(settings + 1).first)
        try #require(settingsPath.hasPrefix(directory), "premise: hook settings belong to this attempt")
        let mcpIndices = args.enumerated().filter { $0.element == "--mcp-config" }.map(\.offset)
        try #require(mcpIndices.count == 2, "premise: user MCP and messaging configs are both passed")
        for index in mcpIndices {
            let path = try #require(args.dropFirst(index + 1).first)
            try #require(path.hasPrefix(directory), "premise: MCP config belongs to this attempt")
        }
        try #require(request.environment.contains("B2_VISIBLE=retained"))
        try #require(request.environment.contains("KLASSTERM_MCP_SECRET_B2=synthetic-only"))
        try #require(f.session.messagingState == .available)
    }

    /// The `--autocompact` values in an argv, by position, without indexing.
    static func windowValues(_ args: [String]) -> [String] {
        args.enumerated().compactMap { index, arg in
            arg == "--autocompact" ? (args.dropFirst(index + 1).first ?? "<missing>") : nil
        }
    }

    /// M1: every `--mcp-config <path>` is followed by an element that starts
    /// with `--`, so the variadic flag never swallows a later value.
    static func expectMCPConfigNotSwallowing(_ args: [String]) throws {
        for (index, arg) in args.enumerated() where arg == "--mcp-config" {
            let next = try #require(args.dropFirst(index + 2).first, "an element must follow each --mcp-config path")
            #expect(next.hasPrefix("--"), "element after an --mcp-config path must start with --")
        }
    }

    static func preflightReason(_ session: PaneSession) -> String? {
        if case .preflightFailed(let text) = session.state { return text }
        return nil
    }
}
