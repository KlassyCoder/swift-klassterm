import AppKit
import Darwin
import Foundation
import GRDB
import Testing
@testable import KlassTerm

@MainActor
@Suite("Session MCP editor and restart")
struct SessionMCPEditorTests {
    private typealias W = PerWindowWorkspaceFixture
    private typealias X = MCPFixture

    @MainActor
    private struct Fixture {
        let workspace: PaneWorkspace
        let project: ProjectRecord
        let workstream: WorkstreamID
        let window: WindowID
        let pane: PaneSession
        let port: FakeChildProcessPort
        let defaults: UserDefaults
        let suiteName: String
        let oldServer = X.stdio("old-tool", command: "/old-tool")
        let newServer = X.stdio("new-tool", scope: .projects([]), command: "/new-tool")
        var queue: DatabaseQueue { workspace.database.queue }

        init(cli: CLIKind = .claude, hasGeometry: Bool = true, restoredConversationID: UUID? = nil) throws {
            let suiteName = "session-mcp-editor-\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let databaseURL = TestScratch.root.appendingPathComponent(suiteName, isDirectory: true)
                .appendingPathComponent("klassterm.sqlite")
            let workspace = try PaneWorkspace(
                portFactory: { FakeChildProcessPort() },
                locator: W.succeedingLocator(),
                branchProbe: { _ in
                    GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
                },
                derivedDataRootOverride: W.makeDerivedDataRootOverride(),
                spawnPermittedOverride: true,
                secureValueStore: FakeSecureValueStore(),
                providerSecureValueStore: FakeSecureValueStore(),
                databaseFileURL: databaseURL,
                mcpSecureValueStore: FakeSecureValueStore(),
                codexConfigReader: { _ in nil },
                mcpHomeDirectory: W.makeTempDirectory(),
                sessionMCPRestartPreference: SessionMCPRestartPreference(defaults: defaults)
            )
            if restoredConversationID == nil { workspace.loadPersistedState() }
            try #require(!workspace.database.isReadOnly && workspace.database.openWarning == nil)
            let project = try workspace.registry.addProject(folderPath: W.makeTempDirectory(), displayName: "Editor project").get()
            let workstream = try W.createWorkstream(workspace, "Editor workstream")
            let restoredPane: PaneRecord?
            if let restoredConversationID {
                let record = PaneRecord(workstreamId: workstream, projectId: project.id, folderPath: project.folderPath,
                                        displayName: "Restored editor pane", claudeSessionId: restoredConversationID,
                                        cli: cli, ordinal: 0)
                _ = try GRDBWorkstreamStore(queue: workspace.database.queue).insertPane(record)
                workspace.loadPersistedState()
                restoredPane = record
            } else {
                restoredPane = nil
            }
            let size = hasGeometry ? CGSize(width: 900, height: 650) : CGSize.zero
            let window = W.openWindow(workspace, hosting: [workstream], size: size, key: true)
            let catalog = GRDBMCPServerStore(queue: workspace.database.queue)
            try catalog.insert(oldServer)
            try catalog.insert(newServer)
            workspace.mcpServers.load()
            try #require(Set(workspace.mcpServers.servers.map(\.id)) == [oldServer.id, newServer.id])
            let pane: PaneSession
            if let restoredPane {
                pane = try #require(workspace.panes.first { $0.id == restoredPane.id })
            } else {
                pane = workspace.openPane(record: project, workstreamID: workstream, cli: cli, select: false, mcpSelection: .inherited)
            }
            self.workspace = workspace
            self.project = project
            self.workstream = workstream
            self.window = window
            self.pane = pane
            self.port = try W.port(for: pane)
            self.defaults = defaults
            self.suiteName = suiteName
        }

        func finish() {
            for pane in workspace.panes {
                let port = pane.port as? FakeChildProcessPort
                pane.close()
                if let port, port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
            workspace.attention.stop()
            defaults.removePersistentDomain(forName: suiteName)
        }

        func storedPane(_ id: PaneID) throws -> PaneRecord? {
            try GRDBWorkstreamStore(queue: queue).loadAll().panes.first { $0.id == id }
        }

        func hasSelectionSchema() throws -> Bool {
            try queue.read { db in try db.tableExists("paneMCPSelection") && db.tableExists("paneMCPServer") }
        }

        /// Read the durable marker and links directly so comparison with the
        /// workspace result and signal recording does not reuse its store API.
        func storedSelection(_ id: PaneID) throws -> PaneMCPSelection {
            guard try hasSelectionSchema() else { return .inherited }
            let links = try queue.read { db -> [String]? in
                let marker = try Int.fetchOne(db, sql: "SELECT 1 FROM paneMCPSelection WHERE paneId = ?", arguments: [id])
                guard marker == 1 else { return nil }
                return try String.fetchAll(db, sql: "SELECT serverId FROM paneMCPServer WHERE paneId = ?", arguments: [id])
            }
            guard let links else { return .inherited }
            return .explicit(Set(try links.map { link in try #require(UUID(uuidString: link)) }))
        }

        func seedSelection(_ ids: Set<UUID>, for paneID: PaneID) throws {
            try #require(try storedPane(paneID) != nil)
            guard try hasSelectionSchema() else { return }
            try queue.write { db in
                try db.execute(sql: "DELETE FROM paneMCPSelection WHERE paneId = ?", arguments: [paneID])
                try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [paneID])
                for id in ids {
                    try db.execute(sql: "INSERT INTO paneMCPServer (paneId, serverId) VALUES (?, ?)",
                                   arguments: [paneID, id.uuidString.lowercased()])
                }
            }
            try #require(try storedSelection(paneID) == .explicit(ids))
        }

        func refuseSelectionWrites() throws {
            guard try hasSelectionSchema() else { return }
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuseEditorLink BEFORE INSERT ON paneMCPServer
                    BEGIN SELECT RAISE(ABORT, 'editor link write refused'); END
                    """)
            }
        }

        func allowSelectionWrites() throws {
            guard try hasSelectionSchema() else { return }
            try queue.write { db in try db.execute(sql: "DROP TRIGGER refuseEditorLink") }
        }

        func target(for targetPane: PaneSession? = nil, in targetWindow: WindowID? = nil) throws -> SessionMCPEditTarget {
            let pane = targetPane ?? self.pane
            let window = targetWindow ?? self.window
            let result = workspace.beginSessionMCPEdit(paneID: pane.id, inWindow: window)
            if case .success(let target) = result { return target }
            // Batch C precedes the migration and uses the real begin API once
            // v18 exists. The pre-migration fixture also exercises apply's stub.
            try #require(try !hasSelectionSchema(), "begin failed: \(result)")
            let persistedPane = try storedPane(pane.id)
            let record = try #require(persistedPane)
            return SessionMCPEditTarget(
                paneID: pane.id, windowID: window, workstreamID: record.workstreamId,
                projectID: record.projectId, folderPath: record.folderPath, generation: pane.generation,
                sessionID: record.claudeSessionId, lifecycle: pane.state, originalSelection: .inherited
            )
        }

        var replacementDraft: SessionMCPSelectionDraft { draft([newServer]) }

        func draft(_ selected: [MCPServerRecord], inherited: Bool = true) -> SessionMCPSelectionDraft {
            SessionMCPSelectionDraft(
                selection: .explicit(Set(selected.map(\.id))), inheritedBaseline: inherited ? [oldServer.id] : nil,
                selectedDefinitions: selected.map {
                    SessionMCPServerChoice(id: $0.id, name: $0.name, scope: $0.scope, scopeLabel: "Fixture scope",
                                           isEligible: $0.isEnabled, updatedAt: $0.updatedAt)
                }
            )
        }

        func apply(_ target: SessionMCPEditTarget, _ authorization: SessionMCPRestartAuthorization,
                   draft: SessionMCPSelectionDraft? = nil) -> Result<SessionMCPEditOutcome, PaneMCPSelectionError> {
            workspace.applySessionMCPSelection(target, draft: draft ?? replacementDraft, authorization: authorization)
        }

        func adoptCodexID(_ id: UUID) throws {
            let token = SpawnToken.mint()
            try #require(workspace.attention.register(token: token, paneID: pane.id))
            defer { workspace.attention.retire(token: token) }
            workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart", sessionID: id,
                                                                      cwd: pane.identity.folderPath, source: "startup"))
            try #require(pane.claudeSessionID == id)
            try #require(try storedPane(pane.id)?.claudeSessionId == id)
        }

        func finishRestart() async throws {
            try #require(pane.state == .terminating(intent: .restart) && port.isRunning)
            port.simulateTermination(generation: pane.generation, rawWaitStatus: 0)
            let task = try #require(pane.restartTaskForTesting)
            await task.value
        }
    }

    private struct ClaudeMCPFile: Decodable {
        struct Server: Decodable { let command: String? }
        let mcpServers: [String: Server]
    }

    private func claudeAppConfigPath(_ request: ChildSpawnRequest) -> String? {
        zip(request.arguments, request.arguments.dropFirst()).first { flag, path in
            flag == "--mcp-config" && URL(fileURLWithPath: path).lastPathComponent == "mcp-servers.json"
        }?.1
    }

    private func claudeCommands(_ request: ChildSpawnRequest?) throws -> [String: String] {
        let request = try #require(request)
        let path = try #require(claudeAppConfigPath(request))
        let config = try JSONDecoder().decode(ClaudeMCPFile.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return config.mcpServers.compactMapValues(\.command)
    }

    private func expectClaudeResume(_ f: Fixture, id: UUID, count: Int,
                                    commands: [String: String] = ["new-tool": "/new-tool"]) throws {
        #expect(f.pane.state == .running && f.port.startedRequests.count == count)
        #expect(f.pane.claudeSessionID == id)
        #expect(try f.storedPane(f.pane.id)?.claudeSessionId == id)
        let request = try #require(f.port.startedRequests.last)
        #expect(request.arguments.suffix(2).map { $0.lowercased() } == ["--resume", id.uuidString.lowercased()])
        #expect(try claudeCommands(request) == commands)
    }

    /// C1. Looking up the selected row or key window, dropping captured
    /// pane identity, or accepting the wrong window changes the edit target.
    @Test func beginCapturesClickedPaneAndItsHostingWindow() throws {
        let f = try Fixture()
        defer { f.finish() }
        let sibling = f.workspace.openPane(record: f.project, workstreamID: f.workstream, select: false, mcpSelection: .inherited)
        f.workspace.selectPane(id: sibling.id)
        let otherWindow = W.openWindow(f.workspace, hosting: [], key: true)
        try #require(f.workspace.windows.selectedPane(inWorkstream: f.workstream) == sibling.id)
        try #require(f.workspace.windows.window(hosting: f.workstream) == f.window)
        try #require(f.pane.state == .running && sibling.state == .running)
        try f.seedSelection([f.oldServer.id], for: f.pane.id)

        let result = f.workspace.beginSessionMCPEdit(paneID: f.pane.id, inWindow: f.window)

        if case .success(let target) = result {
            #expect(target.paneID == f.pane.id && target.paneID != sibling.id)
            #expect(target.windowID == f.window && target.workstreamID == f.workstream)
            #expect(target.projectID == f.project.id && target.folderPath == f.project.folderPath)
            #expect(target.generation == f.pane.generation && target.sessionID == f.pane.claudeSessionID)
            #expect(target.lifecycle == .running && target.originalSelection == .explicit([f.oldServer.id]))
        } else {
            Issue.record("clicked pane should open an editor; received \(result)")
        }
        #expect(f.workspace.beginSessionMCPEdit(paneID: f.pane.id, inWindow: otherWindow) == .failure(.staleTarget))
        let shell = f.workspace.openPane(record: f.project, workstreamID: f.workstream, cli: .shell, select: false)
        #expect(f.workspace.beginSessionMCPEdit(paneID: shell.id, inWindow: f.window) == .failure(.unsupportedPane))
    }

    /// C1. Persisting on warning or dismissal, signaling before commit,
    /// restarting the selected sibling, losing the resume ID, and relaunching
    /// after an unchanged Save each change a durable or port observation.
    @Test func warningCancelConfirmAndUnchangedSaveUseClickedPane() async throws {
        let f = try Fixture()
        defer { f.finish() }
        let sibling = f.workspace.openPane(record: f.project, workstreamID: f.workstream, select: false, mcpSelection: .inherited)
        let siblingPort = try W.port(for: sibling)
        f.workspace.selectPane(id: sibling.id)
        let conversation = try #require(f.pane.claudeSessionID)
        let generation = f.pane.generation
        try #require(f.workspace.windows.selectedPane(inWorkstream: f.workstream) == sibling.id)
        try #require(f.port.startedRequests.count == 1 && siblingPort.startedRequests.count == 1)
        try #require(try claudeCommands(f.port.startedRequests.last) == ["old-tool": "/old-tool"])
        try #require(try f.storedSelection(f.pane.id) == .inherited)
        try #require(try f.storedSelection(sibling.id) == .inherited)

        let cancelled = try f.target()
        try #require(f.apply(cancelled, .request) == .success(.confirmationRequired))
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.port.signals.isEmpty && siblingPort.signals.isEmpty)
        // Dismissing the warning makes no apply call. The same draft can be
        // requested again, with no configuration or process side effects.
        let target = try f.target()
        try #require(f.apply(target, .request) == .success(.confirmationRequired))
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.port.startedRequests.count == 1)
        var atSignal: [PaneMCPSelection] = []
        f.port.onSignal = { _ in
            do { atSignal.append(try f.storedSelection(f.pane.id)) }
            catch { Issue.record("read at restart signal: \(error)") }
        }
        defer { f.port.onSignal = nil }

        try #require(f.apply(target, .confirmed(hideWarning: false)) == .success(.restartRequested))
        #expect(atSignal == [.explicit([f.newServer.id])])
        #expect(f.port.signals.map(\.signal) == [SIGTERM] && f.port.signals.map(\.generation) == [generation])
        #expect(f.port.startedRequests.count == 1 && siblingPort.signals.isEmpty)
        try await f.finishRestart()
        try expectClaudeResume(f, id: conversation, count: 2)
        #expect(try f.storedSelection(sibling.id) == .inherited)
        #expect(try claudeCommands(siblingPort.startedRequests.last) == ["old-tool": "/old-tool"])

        let reopened = try f.target()
        let unchanged = f.draft([f.newServer], inherited: false)
        #expect(f.apply(reopened, .request, draft: unchanged) == .success(.unchanged))
        #expect(f.port.signals.count == 1 && siblingPort.startedRequests.count == 1)
    }

    /// C2. Omitting any non-live, resumable state from restart dispatch
    /// leaves the child absent after a confirmed, durable save.
    @Test(arguments: ["exited", "ioError", "preflightFailed"])
    func eligibleInactivePanesRestartWithTheirSavedConversation(arm: String) throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: arm == "ioError" ? nil : 0)
        try #require(f.pane.state == (arm == "ioError" ? .ioError : .exited(rawWaitStatus: 0)))
        let initialStartCount: Int
        if arm == "preflightFailed" {
            f.port.startOutcomes = [.forkFailed]
            f.pane.restart()
            guard case .preflightFailed = f.pane.state else {
                Issue.record("fixture: scripted fork failure must reach the pane preflight error")
                return
            }
            initialStartCount = 2
        } else {
            initialStartCount = 1
        }
        try #require(f.port.startedRequests.count == initialStartCount && !f.port.isRunning)
        let target = try f.target()
        try #require(f.apply(target, .request) == .success(.confirmationRequired))
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.port.startedRequests.count == initialStartCount)

        #expect(f.apply(target, .confirmed(hideWarning: false)) == .success(.restartRequested))
        #expect(f.port.signals.isEmpty)
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        try expectClaudeResume(f, id: conversation, count: initialStartCount + 1)
    }

    /// C2. Calling restart on a dormant or failed-resume pane changes its
    /// state and starts a child before the normal Resume or Start Fresh.
    @Test(arguments: ["dormant", "failedRetry", "failedFresh"])
    func dormantAndFailedResumeSaveForNextUserStart(arm: String) throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        if arm == "dormant" {
            f.pane.stop()
            f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: 0)
            try #require(f.pane.state == .dormant)
        } else {
            f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: 0)
            f.pane.restart()
            try #require(f.port.startedRequests.count == 2)
            f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: 256)
            try #require(f.pane.state == .resumeFailed(sessionID: conversation, rawWaitStatus: 256))
        }
        let initialState = f.pane.state
        let starts = f.port.startedRequests.count
        let signals = f.port.signals.count
        try #require(!f.port.isRunning)

        try #require(f.apply(try f.target(), .request) == .success(.savedForNextStart))
        #expect(f.port.startedRequests.count == starts && f.port.signals.count == signals)
        #expect(f.pane.state == initialState && f.pane.claudeSessionID == conversation)
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        if arm == "failedFresh" {
            f.pane.startFreshSession()
            let fresh = try #require(f.pane.claudeSessionID)
            #expect(fresh != conversation)
            #expect(f.pane.state == .running && f.port.startedRequests.count == starts + 1)
            #expect(try claudeCommands(f.port.startedRequests.last) == ["new-tool": "/new-tool"])
        } else {
            f.pane.resume()
            try expectClaudeResume(f, id: conversation, count: starts + 1)
        }
    }

    /// C2. Bypassing first geometry starts a child too early. Delaying the
    /// durable selection beyond geometry loses the first child's new server.
    @Test(arguments: [false, true])
    func prestartSaveWaitsForWindowGeometry(attachFirst: Bool) throws {
        let f = try Fixture(hasGeometry: false)
        defer { f.finish() }
        let view = NSView(frame: .zero)
        if attachFirst { f.pane.attach(to: view) }
        try #require(f.pane.state == (attachFirst ? .awaitingGeometry : .idle))
        try #require(f.port.startedRequests.isEmpty && f.pane.claudeSessionID == nil)

        try #require(f.apply(try f.target(), .request) == .success(.savedForNextStart))
        #expect(f.port.startedRequests.isEmpty && f.port.signals.isEmpty)
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))

        f.workspace.contentSizeDidChange(windowID: f.window, size: CGSize(width: 1150, height: 760))
        #expect(f.pane.state == .running && f.port.startedRequests.count == 1)
        #expect(try claudeCommands(f.port.startedRequests.last) == ["new-tool": "/new-tool"])
        withExtendedLifetime(view) {}
    }

    /// C2. Restarting exited or failed Codex without an ID starts a fresh
    /// conversation before the user requests it. The next explicit launch
    /// must use the saved MCP overrides without a resume argument.
    @Test(arguments: ["exited", "ioError", "preflightFailed"])
    func noIDInactivePanesWaitForUserLaunch(arm: String) throws {
        let f = try Fixture(cli: .codex)
        defer { f.finish() }
        f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: arm == "ioError" ? nil : 0)
        try #require(f.pane.state == (arm == "ioError" ? .ioError : .exited(rawWaitStatus: 0)))
        if arm == "preflightFailed" {
            f.port.startOutcomes = [.forkFailed]
            f.pane.restart()
            guard case .preflightFailed = f.pane.state else {
                Issue.record("fixture: scripted fork failure must reach the pane preflight error")
                return
            }
        }
        let initialState = f.pane.state
        let starts = f.port.startedRequests.count
        try #require(f.pane.claudeSessionID == nil && !f.port.isRunning)

        try #require(f.apply(try f.target(), .request) == .success(.savedForNextStart))
        #expect(f.pane.state == initialState && f.port.startedRequests.count == starts && f.port.signals.isEmpty)
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        f.pane.restart()
        #expect(f.pane.state == .running && f.port.startedRequests.count == starts + 1)
        let request = try #require(f.port.startedRequests.last)
        #expect(!request.arguments.contains("resume"))
        #expect(request.arguments.contains(#"mcp_servers.new-tool={command="/new-tool",enabled=true}"#))
        #expect(!request.arguments.contains { $0.hasPrefix("mcp_servers.old-tool=") })
    }

    /// C2, review finding 1. Requiring equality with the old stored ID hides the
    /// menu and makes begin return staleTarget after Start Fresh. Using that
    /// stored ID to authorize restart would signal the running no-ID child or
    /// spawn from an inactive editor save ahead of the user's next launch.
    @Test(arguments: ["running", "exited", "ioError", "preflightFailed"])
    func startFreshWithOldDurableCodexIDKeepsEditorAvailable(arm: String) throws {
        let oldID = UUID()
        let f = try Fixture(cli: .codex, restoredConversationID: oldID)
        defer { f.finish() }
        try #require(f.pane.state == .dormant && f.pane.claudeSessionID == oldID)
        try #require(try f.storedPane(f.pane.id)?.claudeSessionId == oldID)
        try #require(f.port.startedRequests.isEmpty && f.port.signals.isEmpty)
        try #require(f.workspace.canEditSessionMCPServers(paneID: f.pane.id, inWindow: f.window))
        try #require(try f.target().sessionID == oldID)

        if arm == "preflightFailed" { f.port.startOutcomes = [.forkFailed] }
        f.pane.startFreshSession()
        if arm == "preflightFailed" {
            guard case .preflightFailed(let reason) = f.pane.state else {
                Issue.record("fixture: Start Fresh must reach the scripted fork failure")
                return
            }
            try #require(reason.hasPrefix("forkpty failed:"))
        } else {
            try #require(f.pane.state == .running && f.port.isRunning)
            if arm != "running" {
                f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: arm == "ioError" ? nil : 0)
                try #require(f.pane.state == (arm == "ioError" ? .ioError : .exited(rawWaitStatus: 0)))
            }
        }
        let state = f.pane.state
        try #require(f.pane.claudeSessionID == nil && f.port.isRunning == (arm == "running"))
        try #require(try f.storedPane(f.pane.id)?.claudeSessionId == oldID)
        try #require(f.port.startedRequests.count == 1 && f.port.signals.isEmpty)
        let initialRequest = try #require(f.port.startedRequests.last)
        try #require(!initialRequest.arguments.contains("resume"))
        try #require(initialRequest.arguments.contains(#"mcp_servers.old-tool={command="/old-tool",enabled=true}"#))

        #expect(f.workspace.canEditSessionMCPServers(paneID: f.pane.id, inWindow: f.window))
        let opened = f.workspace.beginSessionMCPEdit(paneID: f.pane.id, inWindow: f.window)
        guard case .success(let target) = opened else {
            Issue.record("Start Fresh left the editor unavailable: \(opened)")
            return
        }
        #expect(target.sessionID == nil && target.lifecycle == state && target.generation == f.pane.generation)
        let outcome = f.apply(target, .request)
        #expect(f.pane.state == state && f.port.startedRequests.count == 1 && f.port.signals.isEmpty)
        if arm == "running" {
            #expect(outcome == .failure(.missingConversationID))
            #expect(try f.storedSelection(f.pane.id) == .inherited)
        } else {
            try #require(outcome == .success(.savedForNextStart))
            #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
            f.pane.restart()
            #expect(f.pane.state == .running && f.port.startedRequests.count == 2 && f.port.signals.isEmpty)
            let nextRequest = try #require(f.port.startedRequests.last)
            #expect(!nextRequest.arguments.contains("resume"))
            #expect(nextRequest.arguments.contains(#"mcp_servers.new-tool={command="/new-tool",enabled=true}"#))
            #expect(!nextRequest.arguments.contains { $0.hasPrefix("mcp_servers.old-tool=") })
        }
    }

    /// C2, review finding 2. Returning the original target after SessionStart
    /// sends Save to staleTarget instead of confirmationRequired. Refreshing
    /// confirmation after a separate restart would discard the warning's
    /// generation and allow its draft to signal the replacement child.
    @Test(arguments: [false, true])
    func runningCodexWithoutIDRefusesUntilSessionStart(supersedeWarning: Bool) async throws {
        let f = try Fixture(cli: .codex)
        defer { f.finish() }
        try #require(f.pane.state == .running && f.pane.claudeSessionID == nil)
        try #require(f.port.startedRequests.count == 1)
        try #require(try f.storedPane(f.pane.id)?.claudeSessionId == nil)

        let original = try f.target()
        var draft = f.workspace.sessionMCPSelectionDraft(for: original)
        try #require(draft.checkedIDs == [f.oldServer.id])
        let oldChoice = try #require(draft.selectedDefinitions.first { $0.id == f.oldServer.id })
        let newChoice = try #require(f.workspace.sessionMCPServerChoices(for: original).first { $0.id == f.newServer.id })
        draft.setSelected(false, choice: oldChoice)
        draft.setSelected(true, choice: newChoice)
        try #require(draft.selection == .explicit([f.newServer.id]))

        let initialTarget = f.workspace.sessionMCPSaveTarget(forRequest: original)
        #expect(initialTarget == original)
        #expect(f.apply(initialTarget, .request, draft: draft) == .failure(.missingConversationID))
        try #require(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        let adopted = UUID()
        try f.adoptCodexID(adopted)
        try #require(f.pane.generation == original.generation && f.pane.state == .running)
        let warningTarget = f.workspace.sessionMCPSaveTarget(forRequest: original)
        #expect(warningTarget.sessionID == adopted && warningTarget.generation == original.generation)
        try #require(f.apply(warningTarget, .request, draft: draft) == .success(.confirmationRequired))
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.apply(original, .confirmed(hideWarning: true), draft: draft) == .failure(.staleTarget))
        #expect(!SessionMCPRestartPreference(defaults: f.defaults).suppressWarning)

        let confirmationTarget: SessionMCPEditTarget
        if supersedeWarning {
            f.pane.restart()
            try await f.finishRestart()
            try #require(f.pane.state == .running && f.pane.generation != warningTarget.generation)
            try #require(f.pane.claudeSessionID == adopted && f.port.startedRequests.count == 2)
            try #require(f.port.signals.map(\.signal) == [SIGTERM])
            #expect(f.apply(warningTarget, .confirmed(hideWarning: true), draft: draft) == .failure(.staleTarget))
            #expect(f.port.signals.map(\.signal) == [SIGTERM] && f.port.startedRequests.count == 2)
            #expect(try f.storedSelection(f.pane.id) == .inherited)
            #expect(!SessionMCPRestartPreference(defaults: f.defaults).suppressWarning)
            confirmationTarget = try f.target()
            try #require(f.apply(confirmationTarget, .request, draft: draft) == .success(.confirmationRequired))
        } else {
            confirmationTarget = warningTarget
        }
        try #require(f.apply(confirmationTarget, .confirmed(hideWarning: false), draft: draft) == .success(.restartRequested))
        try await f.finishRestart()
        #expect(f.port.startedRequests.count == (supersedeWarning ? 3 : 2))
        #expect(f.port.signals.map(\.signal) == (supersedeWarning ? [SIGTERM, SIGTERM] : [SIGTERM]))
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        let request = try #require(f.port.startedRequests.last)
        let pairs = Array(zip(request.arguments, request.arguments.dropFirst()))
        #expect(pairs.contains { $0.0 == "resume" && $0.1.lowercased() == adopted.uuidString.lowercased() })
        #expect(request.arguments.contains(#"mcp_servers.new-tool={command="/new-tool",enabled=true}"#))
        #expect(!request.arguments.contains { $0.hasPrefix("mcp_servers.old-tool=") })
        #expect(try f.storedPane(f.pane.id)?.claudeSessionId == adopted)
    }

    /// C3, review finding 2. Refreshing just because an ID appeared can accept
    /// a different generation, workstream, window, lifecycle, or durable
    /// selection. Each stale request refuses without a signal or write, and
    /// opening a new editor for the current target still reaches the warning.
    /// This refusal control is green by design with the refresh stub.
    @Test(arguments: ["generation", "workstream", "window", "lifecycle", "selection"])
    func codexIDAdoptionDoesNotRefreshAnOtherwiseStaleRequest(arm: String) async throws {
        let f = try Fixture(cli: .codex)
        defer { f.finish() }
        let original = try f.target()
        try #require(original.sessionID == nil && original.lifecycle == .running)
        try #require(original.originalSelection == .inherited)
        var hostingWindow = f.window
        if arm == "generation" {
            f.pane.restart()
            try await f.finishRestart()
            try #require(f.pane.state == .running && f.pane.generation != original.generation)
            try #require(f.pane.claudeSessionID == nil && f.port.startedRequests.count == 2)
        }

        let adopted = UUID()
        try f.adoptCodexID(adopted)
        var storedSelection = PaneMCPSelection.inherited
        switch arm {
        case "workstream":
            let destination = try W.createWorkstream(f.workspace, "New workstream in the same window")
            f.workspace.windows.host(workstream: destination, in: f.window)
            f.workspace.movePane(id: f.pane.id, toWorkstream: destination)
            try #require(f.pane.workstreamID == destination && f.workspace.windows.window(hosting: destination) == f.window)
            try #require(try f.storedPane(f.pane.id)?.workstreamId == destination)
        case "window":
            hostingWindow = W.openWindow(f.workspace, hosting: [f.workstream], key: true)
            try #require(hostingWindow != f.window && f.workspace.windows.window(hosting: f.workstream) == hostingWindow)
            try #require(f.pane.workstreamID == original.workstreamID)
        case "lifecycle":
            f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: 0)
            try #require(f.pane.state == .exited(rawWaitStatus: 0) && f.pane.generation == original.generation)
        case "selection":
            storedSelection = .explicit([f.oldServer.id])
            try GRDBWorkstreamStore(queue: f.queue).replaceMCPSelection(
                paneID: f.pane.id, expected: .inherited, selection: storedSelection
            )
            try #require(try f.storedSelection(f.pane.id) == storedSelection)
        default:
            break
        }

        let starts = f.port.startedRequests.count
        let signals = f.port.signals.count
        let retry = f.workspace.sessionMCPSaveTarget(forRequest: original)
        #expect(retry == original)
        #expect(f.apply(retry, .request) == .failure(.staleTarget))
        #expect(try f.storedSelection(f.pane.id) == storedSelection)
        #expect(f.port.startedRequests.count == starts && f.port.signals.count == signals)
        let reopened = try f.target(in: hostingWindow)
        #expect(reopened.sessionID == adopted && reopened != original)
        let draft = f.draft([f.newServer], inherited: storedSelection == .inherited)
        #expect(f.apply(reopened, .request, draft: draft) == .success(.confirmationRequired))
    }

    /// C3. Confirmation must refuse each independent form of obsolete
    /// target even when the pane ID still resolves to a usable session.
    @Test(arguments: ["sameWindowMove", "otherWindowHost", "close", "conversation", "generation", "lifecycle", "selection"])
    func staleWarningsCannotWriteOrSignal(arm: String) async throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        let generation = f.pane.generation
        let target = try f.target()
        #expect(f.apply(target, .request) == .success(.confirmationRequired))

        var currentWindow = f.window
        var selection = PaneMCPSelection.inherited
        switch arm {
        case "sameWindowMove":
            let destination = try W.createWorkstream(f.workspace, "Same window destination")
            f.workspace.windows.host(workstream: destination, in: f.window)
            f.workspace.movePane(id: f.pane.id, toWorkstream: destination)
            try #require(f.pane.workstreamID == destination)
            try #require(try f.storedPane(f.pane.id)?.workstreamId == destination)
            try #require(f.workspace.windows.window(hosting: destination) == f.window)
        case "otherWindowHost":
            currentWindow = W.openWindow(f.workspace, hosting: [f.workstream], key: true)
            try #require(f.pane.workstreamID == f.workstream && currentWindow != f.window)
            try #require(f.workspace.windows.window(hosting: f.workstream) == currentWindow)
        case "close":
            f.workspace.closePane(id: f.pane.id)
            try #require(f.workspace.runtime(id: f.pane.id) == nil && f.pane.state == .terminating(intent: .close))
            try #require(try f.storedPane(f.pane.id) == nil)
        case "conversation":
            let newID = UUID()
            try #require(f.pane.adoptLiveConversationID(newID))
            try #require(f.pane.claudeSessionID == newID && f.pane.generation == generation && f.pane.state == .running)
            try #require(try f.storedPane(f.pane.id)?.claudeSessionId == newID)
        case "generation":
            f.pane.restart()
            try await f.finishRestart()
            try #require(f.pane.generation != generation && f.pane.claudeSessionID == conversation && f.pane.state == .running)
        case "lifecycle":
            f.port.simulateTermination(generation: generation, rawWaitStatus: 0)
            try #require(f.pane.generation == generation && f.pane.claudeSessionID == conversation)
            try #require(f.pane.state == .exited(rawWaitStatus: 0))
        default:
            // A competing row edit changes only the durable CAS value. The
            // same running generation, window and conversation all still match.
            if try f.hasSelectionSchema() {
                try GRDBWorkstreamStore(queue: f.queue).replaceMCPSelection(
                    paneID: f.pane.id, expected: .inherited, selection: .explicit([f.oldServer.id])
                )
                selection = .explicit([f.oldServer.id])
            }
            try #require(try f.storedSelection(f.pane.id) == selection)
            try #require(f.pane.generation == generation && f.pane.claudeSessionID == conversation && f.pane.state == .running)
        }
        let starts = f.port.startedRequests.count
        let signals = f.port.signals.count
        let failure: PaneMCPSelectionError = arm == "close" ? .unavailablePane : .staleTarget

        #expect(f.apply(target, .confirmed(hideWarning: true)) == .failure(failure))
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
        #expect(try f.storedSelection(f.pane.id) == selection)
        #expect(!SessionMCPRestartPreference(defaults: f.defaults).suppressWarning)
        if arm == "close" {
            f.port.simulateTermination(generation: generation, rawWaitStatus: 0)
            #expect(f.pane.state == .closed)
            let replacement = f.workspace.openPane(record: f.project, workstreamID: f.workstream, select: false)
            #expect(f.apply(try f.target(for: replacement), .request) == .success(.confirmationRequired))
        } else {
            let renewed = try f.target(in: currentWindow)
            let draft = f.draft([f.newServer], inherited: arm != "selection")
            #expect(f.apply(renewed, .request, draft: draft) == .success(.confirmationRequired))
        }
    }

    /// C4. A second request for a terminating pane must not replace the
    /// committed selection. Stop and Close then enter the existing deferred
    /// restart interval and take precedence, with restart as a control.
    @Test(arguments: ["restart", "stop", "close"])
    func laterIntentWinsBetweenExitAndReplacement(arm: String) async throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        let first = try f.target()
        let concurrent = try f.target()
        try #require(f.apply(first, .request) == .success(.confirmationRequired))
        try #require(f.apply(first, .confirmed(hideWarning: false)) == .success(.restartRequested))
        try #require(f.pane.state == .terminating(intent: .restart) && f.port.isRunning)
        try #require(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))

        #expect(f.apply(concurrent, .request, draft: f.draft([])) == .failure(.busyPane))
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        #expect(f.port.signals.map(\.signal) == [SIGTERM] && f.port.startedRequests.count == 1)

        f.port.simulateTermination(generation: f.pane.generation, rawWaitStatus: 0)
        try #require(f.pane.state == .terminating(intent: .restart) && !f.port.isRunning)
        let task = try #require(f.pane.restartTaskForTesting)
        if arm == "stop" { f.pane.stop() }
        if arm == "close" { f.workspace.closePane(id: f.pane.id) }
        await task.value

        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        switch arm {
        case "stop":
            #expect(f.pane.state == .dormant && f.port.startedRequests.count == 1)
            #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
            #expect(try f.storedPane(f.pane.id)?.claudeSessionId == conversation)
        case "close":
            #expect(f.pane.state == .closed && f.port.startedRequests.count == 1)
            #expect(try f.storedPane(f.pane.id) == nil)
            #expect(try f.storedSelection(f.pane.id) == .inherited)
        default:
            try expectClaudeResume(f, id: conversation, count: 2)
        }
    }

    /// B5/C2. Removing one ambiguous live definition in the pane editor must
    /// restart the original conversation with the surviving definition's ID.
    @Test func detachOneCollidingDefinitionRetriesFailedLaunch() async throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        try f.seedSelection([f.oldServer.id, f.newServer.id], for: f.pane.id)
        f.pane.restart()
        try await f.finishRestart()
        if try f.hasSelectionSchema() {
            try #require(try claudeCommands(f.port.startedRequests.last) == ["old-tool": "/old-tool", "new-tool": "/new-tool"])
        }

        var renamed = f.newServer
        renamed.name = "old-tool"
        try GRDBMCPServerStore(queue: f.queue).update(renamed, tombstoning: [], checkpointWAL: false)
        f.workspace.mcpServers.load()
        try #require(Set(f.workspace.mcpServers.servers.filter { $0.name == "old-tool" }.map(\.id)) == [f.oldServer.id, f.newServer.id])
        let beforeConflict = f.port.startedRequests.count
        f.pane.restart()
        try await f.finishRestart()
        let conflictState = PaneSessionState.preflightFailed(reason: "Multiple selected MCP servers use the name old-tool.")
        #expect(f.pane.state == conflictState && f.port.startedRequests.count == beforeConflict)
        #expect(f.pane.claudeSessionID == conversation)

        let target = try f.target()
        let correction = f.draft([f.oldServer], inherited: false)
        #expect(target.originalSelection == .explicit([f.oldServer.id, f.newServer.id]))
        try #require(f.apply(target, .request, draft: correction) == .success(.confirmationRequired))
        #expect(f.apply(target, .confirmed(hideWarning: false), draft: correction) == .success(.restartRequested))
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.oldServer.id]))
        try expectClaudeResume(f, id: conversation, count: beforeConflict + 1, commands: ["old-tool": "/old-tool"])
    }

    /// C1/B4. Detaching the last server must retain an explicit empty marker,
    /// and choosing inherited must restore the live project defaults.
    @Test func detachAllAndReturnToInheritedUseDifferentDurableValues() async throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        try #require(try claudeCommands(f.port.startedRequests.last) == ["old-tool": "/old-tool"])
        try f.seedSelection([f.oldServer.id], for: f.pane.id)
        let target = try f.target()
        let detachAll = f.draft([], inherited: false)
        try #require(f.apply(target, .request, draft: detachAll) == .success(.confirmationRequired))
        try #require(f.apply(target, .confirmed(hideWarning: false), draft: detachAll) == .success(.restartRequested))
        try await f.finishRestart()
        #expect(try f.storedSelection(f.pane.id) == .explicit([]))
        let detachedRequest = try #require(f.port.startedRequests.last)
        #expect(claudeAppConfigPath(detachedRequest) == nil)
        #expect(detachedRequest.arguments.suffix(2).map { $0.lowercased() } == ["--resume", conversation.uuidString.lowercased()])

        let reopened = try f.target()
        let useInherited = f.workspace.sessionMCPInheritedDraft(for: reopened)
        try #require(f.apply(reopened, .request, draft: useInherited) == .success(.confirmationRequired))
        try #require(f.apply(reopened, .confirmed(hideWarning: false), draft: useInherited) == .success(.restartRequested))
        try await f.finishRestart()
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        try expectClaudeResume(f, id: conversation, count: 3, commands: ["old-tool": "/old-tool"])
    }

    /// A4. Convert a checkbox edit back to inherited when its IDs return to
    /// the previewed set, or write and restart a sibling instead of the target.
    @Test func editorToggleOffAndBackOnKeepsTheMatchingIDsExplicit() async throws {
        let f = try Fixture()
        defer { f.finish() }
        let sibling = f.workspace.openPane(record: f.project, workstreamID: f.workstream, select: true,
                                          mcpSelection: .explicit([f.newServer.id]))
        let siblingPort = try W.port(for: sibling)
        let conversation = try #require(f.pane.claudeSessionID)
        let siblingConversation = try #require(sibling.claudeSessionID)
        try #require(siblingConversation != conversation)
        try #require(try claudeCommands(f.port.startedRequests.first) == ["old-tool": "/old-tool"])
        try #require(try claudeCommands(siblingPort.startedRequests.first) == ["new-tool": "/new-tool"])
        let target = try f.target()
        let choice = try #require(f.workspace.sessionMCPServerChoices(for: target).first { $0.id == f.oldServer.id })
        let inherited = f.workspace.sessionMCPSelectionDraft(for: target)
        try #require(inherited.selection == .inherited && inherited.checkedIDs == [f.oldServer.id])
        var edited = inherited
        edited.setSelected(true, choice: choice)
        #expect(edited == inherited)
        #expect(f.apply(target, .request, draft: edited) == .success(.unchanged))
        edited.setSelected(false, choice: choice)
        try #require(edited.selection == .explicit([]) && edited.inheritedBaseline == [f.oldServer.id])
        edited.setSelected(true, choice: choice)
        #expect(edited.selection == .explicit([f.oldServer.id]))
        #expect(edited.checkedIDs == [f.oldServer.id])

        #expect(f.apply(target, .request, draft: edited) == .success(.confirmationRequired))
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.port.signals.isEmpty && siblingPort.signals.isEmpty)
        let confirmation = f.apply(target, .confirmed(hideWarning: false), draft: edited)
        #expect(confirmation == .success(.restartRequested))
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.oldServer.id]))
        #expect(try f.storedSelection(sibling.id) == .explicit([f.newServer.id]))
        #expect(siblingPort.signals.isEmpty && siblingPort.startedRequests.count == 1)
        #expect(sibling.claudeSessionID == siblingConversation)
        guard confirmation == .success(.restartRequested) else { return }
        try await f.finishRestart()
        try expectClaudeResume(f, id: conversation, count: 2, commands: ["old-tool": "/old-tool"])
    }

    /// A4. Validate only the winner IDs or let a confirmation authorize a
    /// changed preview, including a preview that initially had zero winners.
    @Test(arguments: [false, true])
    func editorRevalidatesInheritedPreviewAtConfirmation(wasEmpty: Bool) async throws {
        let f = try Fixture()
        defer { f.finish() }
        let conversation = try #require(f.pane.claudeSessionID)
        let catalog = GRDBMCPServerStore(queue: f.queue)
        var server = f.oldServer
        if wasEmpty {
            server.isEnabled = false
            server.updatedAt = server.updatedAt.addingTimeInterval(60)
            try catalog.update(server, tombstoning: [], checkpointWAL: false)
            f.workspace.mcpServers.load()
        }
        try f.seedSelection([], for: f.pane.id)
        let target = try f.target()
        let inherited = f.workspace.sessionMCPInheritedDraft(for: target)
        let beforeWinners: Set<UUID> = wasEmpty ? [] : [server.id]
        try #require(inherited.selection == .inherited && inherited.inheritedBaseline == beforeWinners)
        try #require(try f.storedSelection(f.pane.id) == .explicit([]))
        try #require(f.port.startedRequests.count == 1 && f.port.signals.isEmpty)
        try #require(f.apply(target, .request, draft: inherited) == .success(.confirmationRequired))

        server.isEnabled = true
        server.command = "/fixture/new-revision"
        server.updatedAt = server.updatedAt.addingTimeInterval(60)
        try catalog.update(server, tombstoning: [], checkpointWAL: false)
        f.workspace.mcpServers.load()
        let fresh = f.workspace.sessionMCPInheritedDraft(for: target)
        try #require(fresh.selection == .inherited && fresh.inheritedBaseline == [server.id])
        try #require(fresh.selectedDefinitions != inherited.selectedDefinitions)
        let previousGeneration = f.pane.generation
        let result = f.apply(target, .confirmed(hideWarning: false), draft: inherited)
        #expect(result == .failure(.staleDraft))
        #expect(try f.storedSelection(f.pane.id) == .explicit([]))
        #expect(try f.storedPane(f.pane.id)?.claudeSessionId == conversation)
        #expect(f.port.startedRequests.count == 1 && f.port.signals.isEmpty)
        #expect(f.pane.generation == previousGeneration && f.pane.state == .running)
        guard result == .failure(.staleDraft) else { return }

        try #require(f.apply(target, .request, draft: fresh) == .success(.confirmationRequired))
        try #require(f.apply(target, .confirmed(hideWarning: false), draft: fresh) == .success(.restartRequested))
        try await f.finishRestart()
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        try expectClaudeResume(f, id: conversation, count: 2, commands: ["old-tool": "/fixture/new-revision"])
    }

    /// C5. Persisting suppression at warning, cancellation, an unchanged
    /// save, a failed SQL write, or unchecked confirm changes the suite.
    /// Successfully checked confirm suppresses future warnings across windows
    /// and rereads the value via a new UserDefaults instance for the suite.
    @Test func onlySuccessfulCheckedConfirmationSuppressesWarnings() async throws {
        let f = try Fixture()
        defer { f.finish() }
        let preference = SessionMCPRestartPreference(defaults: f.defaults)
        try #require(!preference.suppressWarning)
        try #require(try f.storedSelection(f.pane.id) == .inherited)
        let target = try f.target()
        #expect(f.apply(target, .request) == .success(.confirmationRequired))
        try f.refuseSelectionWrites()

        #expect(f.apply(target, .confirmed(hideWarning: true)) == .failure(.writeFailed))
        #expect(!preference.suppressWarning)
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        try f.allowSelectionWrites()

        // Cancel after failure discards this warning. Reopen and request
        // again with the original unchanged durable baseline.
        let retry = try f.target()
        try #require(f.apply(retry, .request) == .success(.confirmationRequired))
        try #require(f.apply(retry, .confirmed(hideWarning: false)) == .success(.restartRequested))
        try await f.finishRestart()
        #expect(!preference.suppressWarning)
        let unchanged = try f.target()
        #expect(f.apply(unchanged, .request, draft: f.draft([f.newServer], inherited: false)) == .success(.unchanged))
        #expect(!preference.suppressWarning && f.port.signals.count == 1)

        let otherWorkstream = try W.createWorkstream(f.workspace, "Other window workstream")
        let otherWindow = W.openWindow(f.workspace, hosting: [otherWorkstream], key: true)
        let otherPane = f.workspace.openPane(record: f.project, workstreamID: otherWorkstream, select: false, mcpSelection: .inherited)
        let otherPort = try W.port(for: otherPane)
        let otherTarget = try f.target(for: otherPane, in: otherWindow)
        try #require(otherPane.state == .running && otherPort.startedRequests.count == 1)
        try #require(f.apply(otherTarget, .request) == .success(.confirmationRequired))
        try #require(f.apply(otherTarget, .confirmed(hideWarning: true)) == .success(.restartRequested))
        #expect(otherPort.signals.map(\.signal) == [SIGTERM] && f.port.signals.count == 1)
        #expect(try f.storedSelection(otherPane.id) == .explicit([f.newServer.id]))
        let reopenedDefaults = try #require(UserDefaults(suiteName: f.suiteName))
        #expect(SessionMCPRestartPreference(defaults: reopenedDefaults).suppressWarning)

        #expect(f.apply(try f.target(), .request, draft: f.draft([f.newServer], inherited: false)) == .success(.unchanged))
        #expect(preference.suppressWarning && f.port.signals.count == 1)
        let returnTarget = try f.target()
        let returnDraft = f.workspace.sessionMCPInheritedDraft(for: returnTarget)
        #expect(f.apply(returnTarget, .request, draft: returnDraft) == .success(.restartRequested))
        #expect(f.port.signals.count == 2)
        #expect(try f.storedSelection(f.pane.id) == .inherited)
        let isolated = try Fixture()
        defer { isolated.finish() }
        #expect(!SessionMCPRestartPreference(defaults: isolated.defaults).suppressWarning)
        #expect(isolated.apply(try isolated.target(), .request) == .success(.confirmationRequired))
        #expect(isolated.port.signals.isEmpty)
    }

    /// C5. Suppression skips the warning. Stale owner, missing conversation,
    /// terminating child and transaction failure still refuse each save.
    @Test(arguments: ["stale", "noID", "busy", "writeFailure"])
    func suppressedWarningsKeepAllSaveGuards(arm: String) async throws {
        let f = try Fixture(cli: arm == "noID" ? .codex : .claude)
        defer { f.finish() }
        let preference = SessionMCPRestartPreference(defaults: f.defaults)
        preference.suppressWarning = true
        #expect(SessionMCPRestartPreference(defaults: f.defaults).suppressWarning)
        let target = try f.target()
        let failure: PaneMCPSelectionError
        var liveWindow = f.window
        switch arm {
        case "stale":
            liveWindow = W.openWindow(f.workspace, hosting: [f.workstream])
            try #require(f.workspace.windows.window(hosting: f.workstream) == liveWindow && liveWindow != f.window)
            failure = .staleTarget
        case "noID":
            try #require(f.pane.state == .running && f.pane.claudeSessionID == nil)
            failure = .missingConversationID
        case "busy":
            f.pane.restart()
            try #require(f.pane.state == .terminating(intent: .restart))
            failure = .busyPane
        default:
            try f.refuseSelectionWrites()
            failure = .writeFailed
        }
        let signals = f.port.signals.count
        let starts = f.port.startedRequests.count
        #expect(f.apply(target, .request) == .failure(failure))
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
        #expect(try f.storedSelection(f.pane.id) == .inherited)

        if arm == "noID" { try f.adoptCodexID(UUID()) }
        if arm == "busy" { try await f.finishRestart() }
        if arm == "writeFailure" { try f.allowSelectionWrites() }
        #expect(f.apply(try f.target(in: liveWindow), .request) == .success(.restartRequested))
        #expect(try f.storedSelection(f.pane.id) == .explicit([f.newServer.id]))
        #expect(f.port.signals.count == signals + 1)
    }

    @MainActor
    private struct ImpactFixture {
        let base: Fixture
        let server: MCPServerRecord
        let destinationProject: ProjectRecord
        let destinationPane: PaneSession
        let explicitOutside: PaneSession
        let explicitUnrelated: PaneSession
        var workspace: PaneWorkspace { base.workspace }

        init(_ base: Fixture) throws {
            self.base = base
            let workspace = base.workspace
            let destination = try workspace.registry.addProject(folderPath: W.makeTempDirectory(), displayName: "New scope").get()
            let outside = try workspace.registry.addProject(folderPath: W.makeTempDirectory(), displayName: "Outside both scopes").get()
            let server = X.stdio("scope-tool", scope: .project(base.project.id), command: "/scope-tool")
            try GRDBMCPServerStore(queue: base.queue).insert(server)
            workspace.mcpServers.load()
            let newPane = workspace.openPane(record: destination, workstreamID: base.workstream, select: false, mcpSelection: .inherited)
            let explicit = workspace.openPane(record: outside, workstreamID: base.workstream, select: false)
            let unassigned = workspace.openPane(record: base.project, workstreamID: base.workstream, select: false)
            try base.seedSelection([server.id], for: explicit.id)
            try base.seedSelection([base.oldServer.id], for: unassigned.id)
            try #require([base.pane, newPane, explicit, unassigned].allSatisfy { $0.state == .running })
            try #require(try base.storedPane(explicit.id)?.projectId == outside.id)
            try #require(try base.storedPane(unassigned.id)?.projectId == base.project.id)
            try #require(workspace.mcpServers.affectedRunningPaneIDs(scope: server.scope, livePanes: workspace.panes) == [base.pane.id, unassigned.id])
            self.server = server
            self.destinationProject = destination
            self.destinationPane = newPane
            self.explicitOutside = explicit
            self.explicitUnrelated = unassigned
        }

        func expectNoAutomaticRestarts() throws {
            for pane in [base.pane, destinationPane, explicitOutside, explicitUnrelated] {
                let port = try W.port(for: pane)
                #expect(port.startedRequests.count == 1 && port.signals.isEmpty && pane.state == .running)
            }
        }
    }

    /// C6. Definition edits must union inherited scope with selected explicit
    /// consumers, carry the definition ID, and estimate before delete cascades.
    /// A failed delete must retain the row and show its failure only.
    @Test(arguments: ["edit", "disable", "move", "delete", "failedDeleteRetry"])
    func settingsReportsExplicitUsersBeforeCatalogChangesCascade(arm: String) throws {
        let base = try Fixture()
        defer { base.finish() }
        let f = try ImpactFixture(base)
        let scope = f.server.scope
        let expected = Set([base.pane.id, f.explicitOutside.id])
        #expect(f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: f.server.id) == expected)
        #expect(f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil) == [base.pane.id])
        var estimates: [(scope: MCPServerScope, id: UUID?, linkedAtEstimate: PaneMCPSelection?)] = []
        let settings = MCPServerSettingsModel(
            registry: f.workspace.mcpServers, projects: f.workspace.registry, workstreams: f.workspace.workstreams,
            affectedRunningPaneIDs: { scope, serverID in
                let choice = try? base.storedSelection(f.explicitOutside.id)
                estimates.append((scope, serverID, choice))
                return f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: serverID)
            }
        )

        let expectedMessage: String
        switch arm {
        case "edit", "move":
            settings.presentEdit(id: f.server.id)
            let editor = try #require(settings.editor)
            editor.draft.command = "/changed-scope-tool"
            if arm == "move" { editor.draft.scope = .project(f.destinationProject.id) }
            settings.saveEditor(ifCurrentIs: editor.presentationID)
            let edited = try #require(f.workspace.mcpServers.servers.first { $0.id == f.server.id })
            #expect(edited.command == "/changed-scope-tool")
            if arm == "move" {
                #expect(edited.scope == .project(f.destinationProject.id))
                #expect(Set(estimates.map(\.scope)) == [scope, .project(f.destinationProject.id)])
                expectedMessage = "Saved scope-tool. Restart 3 running panes to apply."
            } else {
                #expect(edited.scope == scope)
                expectedMessage = "Saved scope-tool. Restart 2 running panes to apply."
            }
        case "disable":
            settings.setEnabled(id: f.server.id, false)
            #expect(f.workspace.mcpServers.servers.first { $0.id == f.server.id }?.isEnabled == false)
            expectedMessage = "Disabled scope-tool. Restart 2 running panes to apply."
        default:
            if arm == "failedDeleteRetry" {
                try base.queue.write { db in
                    try db.execute(sql: """
                        CREATE TRIGGER refuseDefinitionDelete BEFORE DELETE ON mcpServer
                        BEGIN SELECT RAISE(ABORT, 'fixture catalog delete refused'); END
                        """)
                }
                settings.requestDelete(id: f.server.id)
                settings.confirmDelete()
                let failure = try #require(settings.message)
                #expect(failure.hasPrefix("Could not delete:") && !failure.contains("Restart"))
                #expect(f.workspace.mcpServers.servers.contains { $0.id == f.server.id })
                if try base.hasSelectionSchema() {
                    #expect(try base.storedSelection(f.explicitOutside.id) == .explicit([f.server.id]))
                }
                try base.queue.write { db in try db.execute(sql: "DROP TRIGGER refuseDefinitionDelete") }
                estimates.removeAll()
            }
            settings.requestDelete(id: f.server.id)
            settings.confirmDelete()
            #expect(!f.workspace.mcpServers.servers.contains { $0.id == f.server.id })
            #expect(try base.storedSelection(f.explicitOutside.id) == .explicit([]))
            expectedMessage = "Deleted scope-tool. Restart 2 running panes to apply."
        }
        #expect(settings.message == expectedMessage)
        #expect(!estimates.isEmpty && estimates.allSatisfy { $0.id == f.server.id })
        #expect(estimates.allSatisfy { $0.linkedAtEstimate == .explicit([f.server.id]) })
        #expect(try base.storedSelection(f.explicitUnrelated.id) == .explicit([base.oldServer.id]))
        try f.expectNoAutomaticRestarts()
    }

    /// C6. A project membership edit must still advise the inherited pane.
    /// Counting a pane with an explicit selection misreports an unchanged set.
    @Test func projectMembershipChangeSkipsCustomizedPanes() throws {
        let base = try Fixture()
        defer { base.finish() }
        let f = try ImpactFixture(base)
        try base.seedSelection([f.server.id], for: f.explicitUnrelated.id)
        let projectSettings = ProjectSettingsModel(
            projectID: base.project.id, projects: f.workspace.registry,
            services: ProjectSettingsServices(
                environment: f.workspace.environment, displayProfiles: f.workspace.displayProfiles,
                mcpServers: f.workspace.mcpServers, workstreams: f.workspace.workstreams,
                affectedRunningPaneCount: { _, _ in 0 },
                affectedRunningMCPPaneIDs: { scope in f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil) }
            ), rename: { _, _ in .applied }, changeFolder: { _, _ in .applied }
        )

        projectSettings.setMCPServer(f.server.id, assigned: false)

        #expect(projectSettings.mcpMessage == "Removed from scope-tool. It is now assigned to no project. Restart 1 running pane in this project to apply.")
        #expect(f.workspace.mcpServers.servers.first { $0.id == f.server.id }?.scope == .projects([]))
        #expect(try base.storedSelection(f.explicitUnrelated.id) == .explicit([f.server.id]))
        #expect(try base.storedSelection(f.explicitOutside.id) == .explicit([f.server.id]))
        try f.expectNoAutomaticRestarts()
    }

    /// C6. Treating an unavailable estimate as zero drops the restart
    /// guidance despite saving the membership change. A retry can count again.
    @Test func projectMembershipChangeGuidesRestartWhenEstimateFails() throws {
        let base = try Fixture()
        defer { base.finish() }
        let f = try ImpactFixture(base)
        let scope = MCPServerScope.projects([base.project.id])
        let catalog = GRDBMCPServerStore(queue: base.queue)
        try #require(try catalog.loadAll().first { $0.id == f.server.id }?.scope == scope)
        try #require(f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil) == [base.pane.id])

        var estimatedScopes: [MCPServerScope] = []
        let projectSettings = ProjectSettingsModel(
            projectID: base.project.id, projects: f.workspace.registry,
            services: ProjectSettingsServices(
                environment: f.workspace.environment, displayProfiles: f.workspace.displayProfiles,
                mcpServers: f.workspace.mcpServers, workstreams: f.workspace.workstreams,
                affectedRunningPaneCount: { _, _ in 0 },
                affectedRunningMCPPaneIDs: { scope in
                    estimatedScopes.append(scope)
                    return f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil)
                }
            ), rename: { _, _ in .applied }, changeFolder: { _, _ in .applied }
        )
        try base.queue.write { db in
            try db.execute(sql: "ALTER TABLE paneMCPSelection RENAME TO unavailableMCPSelection")
        }
        try #require(f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil) == nil)

        projectSettings.setMCPServer(f.server.id, assigned: false)

        #expect(try catalog.loadAll().first { $0.id == f.server.id }?.scope == .projects([]))
        #expect(projectSettings.mcpMessage == "Removed from scope-tool. It is now assigned to no project. Restart affected running panes in this project to apply.")
        #expect(estimatedScopes == [scope])

        try base.queue.write { db in
            try db.execute(sql: "ALTER TABLE unavailableMCPSelection RENAME TO paneMCPSelection")
        }
        try #require(f.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil) == [base.pane.id])
        projectSettings.setMCPServer(f.server.id, assigned: false)
        #expect(projectSettings.mcpMessage == "Removed from scope-tool. It is now assigned to no project. Restart 1 running pane in this project to apply.")
        #expect(estimatedScopes == [scope, scope])
        #expect(try base.storedSelection(f.explicitOutside.id) == .explicit([f.server.id]))
        #expect(try base.storedSelection(f.explicitUnrelated.id) == .explicit([base.oldServer.id]))
        try f.expectNoAutomaticRestarts()
    }
}
