import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// B2-only support. All children are fake ports, all executable discovery is
/// scripted, and each config directory belongs to this fixture's unique PaneID.
@MainActor
enum CodexAutoCompactionSpawnFixture {
    @MainActor
    struct Spawn {
        let session: PaneSession
        let port: FakeChildProcessPort
    }

    @MainActor
    struct Restored {
        let workspace: PaneWorkspace
        let spawn: Spawn
        let settings: GRDBCodexAutoCompactionStore
        let url: URL
        let record: PaneRecord
        let workstreamID: WorkstreamID
    }

    static func sessionID() throws -> UUID {
        try #require(UUID(uuidString: "12345678-1234-4234-8234-123456789ABC"))
    }

    static func locator() throws -> CLIExecutableLocator {
        let name = "com.klassconcepts.Flightdeck.tests.compaction-spawn.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in kind == .shell ? ["/bin/zsh"] : ["/fixture/agent/bin/agent"] },
            isExecutable: { _ in true }
        )
    }

    static func make(
        cli: CLIKind = .codex,
        sessionID: UUID? = nil,
        initialState: PaneSessionState? = nil
    ) throws -> Spawn {
        let port = FakeChildProcessPort()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: sessionID,
            cli: cli,
            initialState: initialState ?? (sessionID == nil ? .idle : .dormant),
            locator: try locator()
        )
        return Spawn(session: session, port: port)
    }

    /// Uses the same real-database initializer branch and shared wire method
    /// as app restore. Its v15 premise keeps missing-schema red an assertion,
    /// before SQL or the intentionally unfinished B1 store can throw.
    static func makeRestored() async throws -> Restored {
        let url = try CodexAutoCompactionFixture.databaseURL()
        let db = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!db.isReadOnly && db.openWarning == nil)
        let migrationSQL = "SELECT count(*) FROM grdb_migrations WHERE identifier='v15_codex_auto_compaction';"
        try #require(try await CodexAutoCompactionFixture.query(url, migrationSQL) == "1", "B2 restore requires the real v15 migration before seeding its saved override")
        let store = GRDBWorkstreamStore(queue: db.queue)
        let workstream = try store.createWorkstream(name: "Restored Codex")
        let id = try sessionID()
        let record = PaneRecord(
            workstreamId: workstream.id, projectId: nil, folderPath: TestScratch.root.path,
            displayName: "Restored", claudeSessionId: id, cli: .codex, ordinal: 0
        )
        _ = try store.insertPane(record)
        let settings = GRDBCodexAutoCompactionStore(queue: db.queue, isReadOnly: false)
        try settings.setOverride(paneID: record.id, tokenLimit: 3000,
                                 expectedTokenLimit: nil, expectedSessionID: id)
        try #require(try await CodexAutoCompactionFixture.query(url,
            "SELECT tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(record.id.rawValue.uuidString.lowercased())';") == "3000")

        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() }, locator: locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("b2-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), databaseFileURL: url,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil },
            mcpHomeDirectory: TestScratch.root.path
        )
        workspace.loadPersistedState()
        let session = try #require(workspace.panes.first { $0.id == record.id })
        let port = try #require(session.port as? FakeChildProcessPort)
        return Restored(workspace: workspace, spawn: Spawn(session: session, port: port),
                        settings: settings, url: url, record: record, workstreamID: workstream.id)
    }

    static func layOut(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    /// No network listener or MCP process starts. These synthetic inputs still
    /// traverse the real hook, user-MCP and peer-messaging argv writers.
    static func enableLaunchInputs(_ session: PaneSession) {
        session.onNeedsHookListenerPort = { 51_234 }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.onNeedsUserEnvironment = {
            .success([EnvironmentEntry("B2_VISIBLE", "retained")])
        }
        session.onNeedsMCPServers = { _, _ in
            let server = MCPResolvedServer(
                name: "b2_scope", transport: .stdio, command: "/bin/true",
                arguments: [], url: nil, environment: [], headers: []
            )
            return .success(MCPSpawnInputs(
                servers: [server],
                secretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_B2", "synthetic-only")]
            ))
        }
    }

    static func requireRunningRequest(_ f: Spawn, count: Int = 1) throws -> ChildSpawnRequest {
        try #require(f.session.state == .running, "premise: fake port spawn reached running")
        try #require(f.port.isRunning, "premise: port accepted the start")
        try #require(f.port.startedRequests.count == count, "premise: exact request count")
        return try #require(f.port.startedRequests.last)
    }

    /// Literal protocol keys provide an oracle independent of the argv helper.
    /// The generated command paths are checked for this pane/attempt, never
    /// copied from another fixture or compared to the writer's own output.
    static func requireLaunchInputs(_ f: Spawn, request: ChildSpawnRequest, attempt: Int = 1) throws {
        let args = request.arguments
        try #require(args.contains("--dangerously-bypass-hook-trust"), "premise: real Codex hook flags")
        for (index, value) in args.enumerated()
        where value.hasPrefix("hooks.") || value.hasPrefix("mcp_servers.") {
            try #require(index > 0)
            try #require(args.dropFirst(index - 1).first == "-c", "premise: existing config values retain their paired flag")
        }
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "Stop", "PostToolUse"] {
            let values = args.filter { $0.hasPrefix("hooks.\(event)=") }
            try #require(values.count == 1, "premise: each existing hook segment appears once")
            let value = try #require(values.first)
            try #require(value.contains("http://127.0.0.1:51234/"))
            if ["SessionStart", "UserPromptSubmit", "Stop", "PostToolUse"].contains(event) {
                try #require(value.contains("/deliver"), "premise: synchronous delivery hook retained")
            }
        }
        let userMCP = #"mcp_servers.b2_scope={command="/bin/true",enabled=true}"#
        try #require(args.filter { $0 == userMCP }.count == 1, "premise: user MCP segment retained")
        try #require(args.contains(#"mcp_servers.flightdeck.url="http://127.0.0.1:51234/mcp""#))
        let helper = try #require(args.first { $0.hasPrefix("mcp_servers.flightdeck.http_headers_helper=") })
        let directory = HookConfigWriter.attemptDirectory(paneID: f.session.id, attempt: attempt)
        try #require(helper.contains(directory.appendingPathComponent("mcp-headers.sh").path))
        try #require(FileManager.default.fileExists(atPath: directory.appendingPathComponent("headers").path))
        try #require(FileManager.default.fileExists(atPath: directory.appendingPathComponent("mcp-headers.json").path))
        try #require(request.environment.contains("B2_VISIBLE=retained"))
        try #require(request.environment.contains("FLIGHTDECK_MCP_SECRET_B2=synthetic-only"))
        try #require(f.session.messagingState == .available)
    }

    static func thresholdValues(_ args: [String]) -> [String] {
        args.filter { $0.hasPrefix("model_auto_compact_token_limit=") }
    }

    static func expectOverride(_ args: [String], decimal: String) throws {
        #expect(thresholdValues(args) == ["model_auto_compact_token_limit=\(decimal)"])
        #expect(args.filter { $0 == "--no-daemon" }.count == 1)
        let valueIndex = try #require(args.firstIndex(of: "model_auto_compact_token_limit=\(decimal)"), "exact threshold value missing from production request")
        #expect(args.dropFirst(max(0, valueIndex - 2)).prefix(3).elementsEqual([
            "--no-daemon", "-c", "model_auto_compact_token_limit=\(decimal)"
        ]))
    }

    static func expectResume(_ args: [String], sessionID: UUID) throws {
        #expect(Array(args.suffix(2)) == ["resume", sessionID.uuidString])
        let resume = try #require(args.firstIndex(of: "resume"))
        for (index, arg) in args.enumerated() where arg == "-c" {
            #expect(index + 1 < resume, "all config flag/value pairs must precede resume")
        }
    }

    static func finish(_ f: Spawn) {
        f.session.close()
        if f.port.isRunning {
            f.port.simulateTermination(generation: f.port.currentGeneration, rawWaitStatus: 0)
        }
        // Exact, fixture-owned directories only. No process-wide sweep.
        for attempt in 1...3 { HookConfigWriter.remove(paneID: f.session.id, attempt: attempt) }
    }
}
