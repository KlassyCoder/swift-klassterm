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

    /// The Step 3 refusal text, copied from the plan, never from production.
    static let spawnRefusalReason = "Could not read or validate this pane's auto-compaction setting. Reopen Set Auto-Compaction Threshold to save a valid window or use Claude Default, then Restart."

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
    static func makeRestored() async throws -> Restored {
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
        try await execute(url, "INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(lower(record.id))',200000);")
        try #require(try await rows(url) == "\(lower(record.id))|integer|200000")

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
