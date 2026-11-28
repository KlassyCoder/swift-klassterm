import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, the `PaneWorkspace` wiring (plan section 5.10):
/// live scope at spawn, project and workstream removal, the Codex clash
/// refusal, the load-failure banner, and the counts the delete
/// confirmations and the settings message read (rows R1, R7 to R9, R11,
/// R19, R28, R32, R33, R45; properties SP-M4, SP-M6, SP-M12, SP-M15,
/// SP-M16; fixtures X1 and X5).
///
/// Every pane runs against `FakeChildProcessPort`; every secure store is a
/// fake or the in-memory store; the Codex config reader is injected, so no
/// test reads the developer's real `~/.codex/config.toml`.
@MainActor
@Suite("MCP servers through the workspace (MCP Server Definitions)")
struct MCPServerWorkspaceWiringTests {
    private typealias F = PerWindowWorkspaceFixture
    private typealias X = MCPFixture

    /// The Codex paths the workspace asked for, in order.
    @MainActor
    final class ReaderLog {
        private(set) var paths: [String] = []
        func record(_ path: String) { paths.append(path) }
    }

    private func makeWorkspace(
        projects: [ProjectRecord] = [],
        workstreamStore: FakeWorkstreamStore? = nil,
        mcpStore: FakeMCPServerStore,
        mcpSecure: FakeSecureValueStore? = nil,
        environmentStore: FakeEnvironmentVariableStore? = nil,
        environmentSecure: FakeSecureValueStore? = nil,
        codexConfigReader: ((String) -> Data?)? = { _ in nil },
        mcpHomeDirectory: String? = nil
    ) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            environmentStore: environmentStore ?? FakeEnvironmentVariableStore(),
            secureValueStore: environmentSecure ?? FakeSecureValueStore(),
            mcpServerStore: mcpStore,
            mcpSecureValueStore: mcpSecure ?? FakeSecureValueStore(),
            codexConfigReader: codexConfigReader,
            mcpHomeDirectory: mcpHomeDirectory
        )
    }

    /// Amendment 1 finding 5's fixture: a real, empty directory standing in
    /// for the user's home, returned as its canonical path (`realpath(3)`,
    /// not `resolvingSymlinksInPath`, per the profile's `/tmp` hazard), so a
    /// pane folder under it never takes a `/private` detour. Never the
    /// developer's real home.
    private func makeFakeHome() throws -> String {
        let url = TestScratch.root.appendingPathComponent("fd-fakehome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let resolved = realpath(url.path, nil) else {
            Issue.record("setup: realpath failed for \(url.path)")
            return url.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func makeFolder(_ path: String) throws -> String {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A workspace through the production init path over a real database
    /// file (so project and workstream deletes really cascade), with the
    /// MCP secure store a fake and git scripted away.
    private func makeDatabaseWorkspace(mcpSecure: FakeSecureValueStore, databaseURL: URL? = nil) throws -> PaneWorkspace {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-mcp-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            secureValueStore: FakeSecureValueStore(),
            databaseFileURL: databaseURL ?? directory.appendingPathComponent("flightdeck.sqlite"),
            mcpSecureValueStore: mcpSecure
        )
    }

    private func open(_ workspace: PaneWorkspace, cli: CLIKind = .claude, projectID: UUID? = nil, folder: String? = nil, in workstream: WorkstreamID) -> PaneSession {
        workspace.openPane(projectID: projectID, folderPath: folder ?? F.makeTempDirectory(), displayName: "P", workstreamID: workstream, cli: cli, select: false)
    }

    /// Name to command, decoded from the `mcp-servers.json` named by the
    /// request's `--mcp-config`, or `nil` when the request has no such flag.
    private func mcpCommands(_ request: ChildSpawnRequest) throws -> [String: String]? {
        guard let flag = request.arguments.firstIndex(of: "--mcp-config") else { return nil }
        let path = try #require(request.arguments.dropFirst(flag + 1).first, "--mcp-config has no path")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let servers = try #require((object as? [String: Any])?["mcpServers"] as? [String: Any], "no mcpServers object")
        var result: [String: String] = [:]
        for (name, value) in servers {
            result[name] = (value as? [String: Any])?["command"] as? String ?? "?"
        }
        return result
    }

    private func awaitCondition(iterations: Int = 200, _ condition: () -> Bool) async {
        for _ in 0..<iterations {
            if condition() { return }
            await Task.yield()
        }
    }

    private func savedRecord(_ outcome: MCPServerMutationOutcome) -> MCPServerRecord? {
        if case .saved(let record) = outcome { return record }
        return nil
    }

    private static var defaultCodexConfigPath: String {
        FileManager.default.homeDirectoryForCurrentUser.path + "/.codex/config.toml"
    }

    // MARK: - X1, R11, SP-M16: scope is read live

    /// **Fixture X1, R11, SP-M16.** W1 holds server `a` (`/w1`), W2 holds
    /// `a` (`/w2`). A Claude pane spawned in W1 gets `/w1`; after
    /// `movePane` to W2 and a Restart, its new spawn's file carries `/w2`.
    ///
    /// Production edit that makes this fail (the plan's falsifier): capture
    /// `workstreamID` at wire time instead of reading `session.workstreamID`
    /// at call time.
    @Test func aMovedPaneResolvesItsNewWorkstream() async throws {
        let store = FakeMCPServerStore()
        let workspace = try makeWorkspace(mcpStore: store)
        workspace.loadPersistedState()
        let w1 = try F.createWorkstream(workspace, "W1")
        let w2 = try F.createWorkstream(workspace, "W2")
        F.openWindow(workspace, hosting: [w1, w2])
        store.seed(X.stdio("a", scope: .workstream(w1), command: "/w1"))
        store.seed(X.stdio("a", scope: .workstream(w2), command: "/w2"))
        workspace.mcpServers.load()

        let pane = open(workspace, in: w1)
        let port = try F.port(for: pane)
        let first = try #require(port.startedRequests.first, "premise: the pane spawned")
        #expect(try mcpCommands(first) == ["a": "/w1"])

        workspace.movePane(id: pane.id, toWorkstream: w2)
        try #require(pane.workstreamID == w2, "premise: the move applied")
        pane.restart()
        port.simulateTermination(generation: 1, rawWaitStatus: 0)
        await awaitCondition { port.startedRequests.count == 2 }

        let second = try #require(port.startedRequests.dropFirst().first, "the restart never respawned")
        #expect(try mcpCommands(second) == ["a": "/w2"])
    }

    /// **SP-M16, the project half.** A pane in project P gets P's `p` and
    /// the global `g`; after `deleteProject(P)` and a Restart it gets `g`
    /// only. The discriminating shape: the fake store keeps P's row (no
    /// cascade), so a stale captured project id WOULD still resolve it.
    ///
    /// Production edit that makes this fail: capture `projectID` at wire
    /// time.
    @Test func aPaneWhoseProjectWasDeletedDropsItsProjectServers() async throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let store = FakeMCPServerStore(rows: [
            X.stdio("g", command: "/g"),
            X.stdio("p", scope: .project(project.id), command: "/p"),
        ])
        let workspace = try makeWorkspace(projects: [project], mcpStore: store)
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let pane = open(workspace, projectID: project.id, folder: project.folderPath, in: workstream)
        let port = try F.port(for: pane)
        #expect(try mcpCommands(try #require(port.startedRequests.first, "premise: spawned")) == ["g": "/g", "p": "/p"])

        try #require(workspace.deleteProject(id: project.id) == .applied, "premise: the delete applied")
        try #require(pane.projectID == nil, "premise: the delete detached the pane")
        try #require(store.rows.contains { $0.scope == .project(project.id) }, "premise: the project's row is still stored, so a stale capture would see it")
        pane.restart()
        port.simulateTermination(generation: 1, rawWaitStatus: 0)
        await awaitCondition { port.startedRequests.count == 2 }

        #expect(try mcpCommands(try #require(port.startedRequests.dropFirst().first, "the restart never respawned")) == ["g": "/g"])
    }

    // MARK: - R7, R8, SP-M12: removal deletes definitions and Keychain items

    /// **R7, SP-M12's project half, over a real database.** Removing a
    /// project (the call the Projects window makes) tombstones its secure
    /// accounts, the cascade removes its definitions, and the sweep deletes
    /// exactly its Keychain item; the global definition and its item stay.
    ///
    /// Production edit that makes this fail: leave
    /// `mcp_project_cleanup` tombstone insertion, or the
    /// sweep out of `onDidRemoveProject`.
    @Test func deletingAProjectRemovesItsServersAndSecrets() throws {
        let secure = FakeSecureValueStore()
        let workspace = try makeDatabaseWorkspace(mcpSecure: secure)
        workspace.loadPersistedState()
        guard case .success(let project) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Doomed") else {
            Issue.record("setup: could not add the project")
            return
        }
        let doomed = try #require(savedRecord(workspace.mcpServers.add(X.stdioDraft("p", scope: .project(project.id), environment: [X.entryDraft("P_TOKEN", "project-secret", isSecure: true)]))), "setup: the project server was not saved")
        let kept = try #require(savedRecord(workspace.mcpServers.add(X.stdioDraft("g", environment: [X.entryDraft("G_TOKEN", "global-secret", isSecure: true)]))), "setup: the global server was not saved")
        let doomedAccount = X.account(try #require(doomed.environment.first?.id, "setup: no entry"))
        let keptAccount = X.account(try #require(kept.environment.first?.id, "setup: no entry"))
        try #require(secure.items.count == 2, "premise: both secrets are stored")

        workspace.registry.remove(id: project.id)

        #expect(workspace.mcpServers.servers.map(\.name) == ["g"])
        #expect(secure.items[doomedAccount] == nil)
        #expect(secure.items[keptAccount] == "global-secret")
    }

    /// Amendment A1-R1/R2 (R7): production mutation reintroduces a separate
    /// GRDB pre-hook tombstone write. The actual workspace callback must
    /// leave zero tombstones on failed deletion, then normal retry sweeps.
    /// The legacy singleton fixture deliberately runs before v14 exists.
    @Test func aRefusedProjectDeleteThroughWorkspaceCommitsNoMCPTombstone() async throws {
        let directory = TestScratch.root.appendingPathComponent("mcp-delete-refusal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        let secure = FakeSecureValueStore()
        let workspace = try makeDatabaseWorkspace(mcpSecure: secure, databaseURL: url)
        workspace.loadPersistedState()
        guard case .success(let project) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Doomed") else { Issue.record("Project setup failed"); return }
        let row = try #require(savedRecord(workspace.mcpServers.add(X.stdioDraft("single", scope: .project(project.id), environment: [X.entryDraft("TOKEN", "fixture", isSecure: true)]))))
        let global = try #require(savedRecord(workspace.mcpServers.add(X.stdioDraft("global", environment: [X.entryDraft("KEEP", "kept", isSecure: true)]))))
        let doomed = X.account(try #require(row.environment.first?.id))
        let kept = X.account(try #require(global.environment.first?.id))
        let store = GRDBMCPServerStore(queue: workspace.database.queue)
        // Registry add returns Date() at full precision; GRDB persists SSS.
        // Capture the durable dates before the deletion, while independently
        // requiring the intended IDs, scopes, names and complete entry values.
        let durableRows: [MCPServerRecord] = try store.loadAll()
        try #require(durableRows.count == 2)
        let durableRow = try #require(durableRows.first(where: { $0.id == row.id }))
        let durableGlobal = try #require(durableRows.first(where: { $0.id == global.id }))
        try #require(durableRow.scope == .project(project.id) && durableRow.name == "single" && durableRow.environment == row.environment)
        try #require(durableGlobal.scope == .global && durableGlobal.name == "global" && durableGlobal.environment == global.environment)
        for durable in [durableRow, durableGlobal] {
            try #require(durable.transport == .stdio && durable.isEnabled && durable.command == "/bin/echo")
            try #require(durable.arguments.isEmpty && durable.url == nil && durable.headers.isEmpty)
        }
        try #require(try store.loadTombstones().isEmpty && secure.items.count == 2)
        let refusal = try await SQLite3CLI.run(url.path, "CREATE TRIGGER fixture_refuse_project BEFORE DELETE ON project BEGIN SELECT RAISE(ABORT,'fixture refused'); END;")
        try #require(refusal.status == 0)
        guard case .saveFailed = workspace.registry.remove(id: project.id) else { Issue.record("Trigger did not refuse real workspace deletion"); return }
        #expect(workspace.registry.projects.contains(where: { $0.id == project.id }))
        #expect(try store.loadAll().first(where: { $0.id == row.id }) == durableRow)
        #expect(try store.loadTombstones().isEmpty, "Failed project transaction must leave no independently committed MCP tombstone")
        #expect(secure.items[doomed] == "fixture" && secure.items[kept] == "kept" && secure.deleteCount == 0)
        let drop = try await SQLite3CLI.run(url.path, "DROP TRIGGER fixture_refuse_project;")
        try #require(drop.status == 0)
        #expect(workspace.registry.remove(id: project.id) == .applied)
        #expect(try store.loadAll() == [durableGlobal])
        #expect(secure.items[doomed] == nil && secure.items[kept] == "kept")
        #expect(try store.loadTombstones().isEmpty)
    }

    /// R19. Production mutation: pass only the first assigned project through
    /// workspace resolution or skip MCP config delivery in either CLI.
    @Test(arguments: [CLIKind.claude, CLIKind.codex]) func secondProjectAssignmentReachesActualPaneSpawn(cli: CLIKind) throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let b = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Beta")
        let store = FakeMCPServerStore(rows: [X.stdio("shared", scope: .projects([a.id, b.id]), command: "/shared")])
        let workspace = try makeWorkspace(projects: [a, b], mcpStore: store)
        workspace.loadPersistedState()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w])
        let pane = open(workspace, cli: cli, projectID: b.id, folder: b.folderPath, in: w)
        let request = try #require(try F.port(for: pane).startedRequests.first, "Actual pane must spawn")
        try #require(pane.projectID == b.id && pane.cli == cli)
        if cli == .claude {
            #expect(try mcpCommands(request) == ["shared": "/shared"])
        } else {
            #expect(request.arguments.contains(#"mcp_servers.shared={command="/shared",enabled=true}"#))
            #expect(!request.arguments.contains(where: { $0.contains("STUB_MCP_MULTI_PROJECT") }))
        }
    }

    /// R9. Production mutation: automatically restart children on assignment
    /// edits, or retain a revoked project's configuration on explicit restart.
    @Test func assignmentEditsKeepRunningChildrenAndApplyRevocationOnlyOnRestart() async throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let b = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Beta")
        let row = X.stdio("shared", scope: .projects([a.id, b.id]), command: "/shared")
        let store = FakeMCPServerStore(rows: [row])
        let workspace = try makeWorkspace(projects: [a, b], mcpStore: store)
        workspace.loadPersistedState()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w])
        let pa = open(workspace, projectID: a.id, folder: a.folderPath, in: w)
        let pb = open(workspace, projectID: b.id, folder: b.folderPath, in: w)
        let portA = try F.port(for: pa), portB = try F.port(for: pb)
        let launchedA = try #require(portA.startedRequests.first)
        let launchedB = try #require(portB.startedRequests.first)
        try #require(pa.state == .running && pb.state == .running)
        #expect(try mcpCommands(launchedA) == ["shared": "/shared"])
        #expect(try mcpCommands(launchedB) == ["shared": "/shared"])
        let revoked = try #require(savedRecord(workspace.mcpServers.update(id: row.id, draft: X.stdioDraft("shared", scope: .project(b.id), command: "/shared"))))
        #expect(revoked.id == row.id && revoked.scope == .project(b.id))
        #expect(pa.state == .running && pb.state == .running)
        #expect(portA.startedRequests.count == 1 && portB.startedRequests.count == 1)
        #expect(try mcpCommands(launchedA) == ["shared": "/shared"])
        pa.restart()
        portA.simulateTermination(generation: 1, rawWaitStatus: 0)
        await awaitCondition { portA.startedRequests.count == 2 }
        let restarted = try #require(portA.startedRequests.dropFirst().first, "Explicit restart must respawn")
        #expect(try mcpCommands(restarted) == nil)
        let restored = try #require(savedRecord(workspace.mcpServers.update(id: row.id, draft: X.stdioDraft("shared", scope: .projects([a.id, b.id]), command: "/shared"))))
        #expect(restored.id == row.id && store.rows.count == 1)
        #expect(pa.state == .running && pb.state == .running)
        #expect(portA.startedRequests.count == 2 && portB.startedRequests.count == 1)
    }

    /// R20. Production mutation: warnings inspect one project, count duplicate
    /// panes twice, or include shell/dormant panes.
    @Test func sharedAssignmentsNameAllEligibleRunningPanesAndDeduplicate() throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let b = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Beta")
        let c = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Gamma")
        let workspace = try makeWorkspace(projects: [a, b, c], mcpStore: FakeMCPServerStore())
        workspace.loadPersistedState()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w])
        let pa = open(workspace, projectID: a.id, folder: a.folderPath, in: w)
        let pb = open(workspace, cli: .codex, projectID: b.id, folder: b.folderPath, in: w)
        let pc = open(workspace, projectID: c.id, folder: c.folderPath, in: w)
        let shell = open(workspace, cli: .shell, projectID: b.id, folder: b.folderPath, in: w)
        try #require([pa, pb, pc, shell].allSatisfy { $0.state == .running })
        let dormant = PaneSession(identity: PaneIdentity(folderPath: b.folderPath), port: FakeChildProcessPort(), spawnPermitted: true, workstreamID: w, projectID: b.id, claudeSessionID: UUID(), initialState: .dormant, locator: try F.succeedingLocator())
        try #require(dormant.state == .dormant && dormant.projectID == b.id)
        let old = workspace.mcpServers.affectedRunningPaneIDs(scope: .projects([a.id, b.id]), livePanes: workspace.panes + [pb, dormant])
        let new = workspace.mcpServers.affectedRunningPaneIDs(scope: .projects([b.id, c.id]), livePanes: workspace.panes)
        #expect(old == [pa.id, pb.id])
        #expect(new == [pb.id, pc.id])
        #expect(old.union(new) == [pa.id, pb.id, pc.id])
    }

    /// R5/R23. Production mutation: describe a shared assignment as a deleted
    /// definition or omit the shared-detachment sentence.
    @Test func sharedProjectDeletionImpactSeparatesDeletedAndDetachedDefinitions() throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let b = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Beta")
        let store = FakeMCPServerStore(rows: [X.stdio("only", scope: .project(a.id)), X.stdio("shared", scope: .projects([a.id, b.id])), X.stdio("global")])
        let workspace = try makeWorkspace(projects: [a, b], mcpStore: store)
        workspace.loadPersistedState()
        let impact = try #require(workspace.projectDeletionImpact(id: a.id))
        #expect(impact.mcpServerCount == 1 && impact.mcpSharedServerCount == 1)
        #expect(impact.confirmationMessage.contains("1 MCP server scoped to it is deleted."))
        #expect(impact.confirmationMessage.contains("1 shared MCP server is unassigned from this project and kept for its other projects."))
        var plural = impact
        plural.mcpSharedServerCount = 2
        #expect(plural.confirmationMessage.contains("2 shared MCP servers are unassigned from this project and kept for their other projects."))
        #expect(workspace.projectDeletionImpact(id: b.id)?.mcpServerCount == 0)
    }

    /// **R8, SP-M12's workstream half, over a real database.** Deleting a
    /// workstream removes its definition and its secure header's item; the
    /// global definition and item stay.
    ///
    /// Production edit that makes this fail (the plan's falsifier): remove
    /// the `prepareForWorkstreamRemoval` call from `deleteWorkstream`.
    @Test func deletingAWorkstreamRemovesItsServersAndSecrets() throws {
        let secure = FakeSecureValueStore()
        let workspace = try makeDatabaseWorkspace(mcpSecure: secure)
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "Doomed")
        let doomed = try #require(savedRecord(workspace.mcpServers.add(X.httpDraft("w", scope: .workstream(workstream), headers: [X.entryDraft("Authorization", "Bearer w", isSecure: true)]))), "setup: the workstream server was not saved")
        let kept = try #require(savedRecord(workspace.mcpServers.add(X.stdioDraft("g", environment: [X.entryDraft("G_TOKEN", "global-secret", isSecure: true)]))), "setup: the global server was not saved")
        let doomedAccount = X.account(try #require(doomed.headers.first?.id, "setup: no header"))
        let keptAccount = X.account(try #require(kept.environment.first?.id, "setup: no entry"))

        workspace.deleteWorkstream(id: workstream)

        #expect(workspace.mcpServers.servers.map(\.name) == ["g"])
        #expect(secure.items[doomedAccount] == nil)
        #expect(secure.items[keptAccount] == "global-secret")
    }

    /// **Fixture X5, R9.** The workstream row delete fails after the
    /// tombstone was written: the definition survives, its Keychain item is
    /// still readable, and the tombstone lingers (the sweep sees the row
    /// and leaves it).
    ///
    /// Production edit that makes this fail: tombstone AND delete the
    /// Keychain item before the row delete; or never tombstone.
    @Test func aFailedWorkstreamDeleteKeepsTheServerAndItsSecret() throws {
        let workstreamStore = FakeWorkstreamStore()
        let store = FakeMCPServerStore()
        let secure = FakeSecureValueStore()
        let workspace = try makeWorkspace(workstreamStore: workstreamStore, mcpStore: store, mcpSecure: secure)
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        let entry = X.secure(.environment, "TOKEN", valueBytes: 1)
        let server = X.stdio("w", scope: .workstream(workstream), environment: [entry])
        store.seed(server)
        secure.seed(account: X.account(entry.id), value: "kept")
        workspace.mcpServers.load()
        workstreamStore.deleteWorkstreamError = FakeEnvironmentStoreError(operation: "deleteWorkstream")

        workspace.deleteWorkstream(id: workstream)

        #expect(store.tombstones == [X.account(entry.id)])
        #expect(secure.items[X.account(entry.id)] == "kept")
        #expect(workspace.mcpServers.servers.map(\.id) == [server.id])
    }

    // MARK: - R28, SP-M15: the Codex clash refusal

    /// **R28, SP-M15, Q1.** Codex's own user config defines `dup`
    /// (`url = ...`, the M11 shape that makes Codex exit 1) and a global
    /// Flightdeck server is named `dup`: a Codex pane is refused naming that
    /// file; a Claude pane in the same workspace spawns with the server.
    /// Paired control: a user config defining only `other` lets the Codex
    /// pane spawn with the `-c mcp_servers.dup=` flag.
    ///
    /// Production edit that makes this fail (the plan's falsifier): skip
    /// the scan.
    @Test func aCodexNameClashRefusesTheSpawn() throws {
        let clashPath = Self.defaultCodexConfigPath
        let log = ReaderLog()
        let store = FakeMCPServerStore(rows: [X.stdio("dup", command: "/bin/true")])
        let workspace = try makeWorkspace(mcpStore: store, codexConfigReader: { path in
            log.record(path)
            return path == clashPath ? Data("[mcp_servers.dup]\nurl = \"https://x\"\n".utf8) : nil
        })
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let codex = open(workspace, cli: .codex, in: workstream)
        #expect(codex.state == .preflightFailed(reason: "Codex's own configuration also defines an MCP server named dup (\(clashPath)). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart."))
        #expect(try F.port(for: codex).startedRequests.isEmpty)
        #expect(log.paths.contains(clashPath))

        let claude = open(workspace, cli: .claude, in: workstream)
        #expect(claude.state == .running)
        #expect(try mcpCommands(try #require(try F.port(for: claude).startedRequests.first, "the Claude pane never started")) == ["dup": "/bin/true"])

        let controlWorkspace = try makeWorkspace(mcpStore: FakeMCPServerStore(rows: [X.stdio("dup", command: "/bin/true")]), codexConfigReader: { path in
            path == clashPath ? Data("[mcp_servers.other]\ncommand = \"/x\"\n".utf8) : nil
        })
        controlWorkspace.loadPersistedState()
        let controlWorkstream = try F.createWorkstream(controlWorkspace, "W")
        F.openWindow(controlWorkspace, hosting: [controlWorkstream])
        let control = open(controlWorkspace, cli: .codex, in: controlWorkstream)
        #expect(control.state == .running)
        #expect(try F.port(for: control).startedRequests.first?.arguments.contains(#"mcp_servers.dup={command="/bin/true",enabled=true}"#) == true)
    }

    /// **R32.** An oversized (over 1 MiB) or unreadable Codex config is
    /// treated as defining nothing: the Codex pane spawns. Paired positive:
    /// the same clash in a small file refuses.
    ///
    /// Production edit that makes this fail: scan without the size bound
    /// (the oversized file's clash would refuse); or refuse on a read
    /// failure.
    @Test func anOversizedOrUnreadableCodexConfigFailsOpen() throws {
        let clashPath = Self.defaultCodexConfigPath
        let clash = "[mcp_servers.dup]\nurl = \"https://x\"\n"
        func codexState(_ reader: @escaping (String) -> Data?) throws -> PaneSessionState {
            let workspace = try makeWorkspace(mcpStore: FakeMCPServerStore(rows: [X.stdio("dup")]), codexConfigReader: reader)
            workspace.loadPersistedState()
            let workstream = try F.createWorkstream(workspace, "W")
            F.openWindow(workspace, hosting: [workstream])
            return open(workspace, cli: .codex, in: workstream).state
        }

        let small = try codexState { $0 == clashPath ? Data(clash.utf8) : nil }
        guard case .preflightFailed = small else {
            Issue.record("positive: a small clashing config should refuse, got \(small)")
            return
        }
        let oversized = Data((clash + String(repeating: "#", count: 1_048_576)).utf8)
        let oversizedState = try codexState { $0 == clashPath ? oversized : nil }
        let unreadableState = try codexState { _ in nil }
        #expect(oversizedState == .running)
        #expect(unreadableState == .running)
    }

    /// **R33, rewritten by Amendment 1 finding 5 (A1-R11).** The pane
    /// folder sits UNDER a fake home (`<home>/proj`), which the old version
    /// of this test never did, so it could not fail. With `CODEX_HOME`
    /// SECURE in the pane's project, the scan never reads
    /// `<home>/.codex/config.toml` (neither as the user-level file nor as an
    /// ancestor's project layer) nor `<CODEX_HOME>/config.toml`, so a clash
    /// in either does not refuse. Positive twin: with `CODEX_HOME` unset the
    /// same home file IS read and its clash refuses, naming it.
    ///
    /// Production edit that makes this fail: emit `<home>/.codex/config.toml`
    /// from the ancestor walk (the code at 288695b), or use the
    /// secure value as a path.
    @Test func aSecureCodexHomeIsNeverReadAsAPath() throws {
        let home = try makeFakeHome()
        let folder = try makeFolder(home + "/proj")
        let homeFile = home + "/.codex/config.toml"
        let clashData = Data("[mcp_servers.dup]\n".utf8)
        let project = ProjectRecord(folderPath: folder, displayName: "Proj")

        func run(secureCodexHome: Bool) throws -> (state: PaneSessionState, paths: [String]) {
            var rows: [EnvironmentVariableRecord] = []
            let environmentSecure = FakeSecureValueStore()
            if secureCodexHome {
                let row = EnvironmentVariableRecord(projectId: project.id, name: "CODEX_HOME", value: nil, isSecure: true)
                environmentSecure.seed(account: row.id.environmentAccount, value: "/fixture/codex-home")
                rows.append(row)
            }
            let log = ReaderLog()
            let workspace = try makeWorkspace(
                projects: [project],
                mcpStore: FakeMCPServerStore(rows: [X.stdio("dup")]),
                environmentStore: FakeEnvironmentVariableStore(rows: rows),
                environmentSecure: environmentSecure,
                codexConfigReader: { path in
                    log.record(path)
                    return path == homeFile || path == "/fixture/codex-home/config.toml" ? clashData : nil
                },
                mcpHomeDirectory: home
            )
            workspace.loadPersistedState()
            let workstream = try F.createWorkstream(workspace, "W")
            F.openWindow(workspace, hosting: [workstream])
            return (open(workspace, cli: .codex, projectID: project.id, folder: folder, in: workstream).state, log.paths)
        }

        let secure = try run(secureCodexHome: true)
        #expect(!secure.paths.contains(homeFile), "the home file was read under a secure CODEX_HOME: \(secure.paths)")
        #expect(!secure.paths.contains("/fixture/codex-home/config.toml"))
        #expect(secure.state == .running)

        let unset = try run(secureCodexHome: false)
        #expect(unset.paths.contains(homeFile))
        #expect(unset.state == .preflightFailed(reason: "Codex's own configuration also defines an MCP server named dup (\(homeFile)). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart."))
    }

    /// **Amendment 1 finding 7, A1-R15.** Every candidate returns a
    /// 1,048,577-byte file (each over the 1 MiB per-file cap). Every read
    /// counts toward the 4 MiB budget: 3 x 1,048,577 = 3,145,731 fits,
    /// 4 x 1,048,577 = 4,194,308 exceeds 4,194,304, so the scan stops after
    /// EXACTLY 4 reads, and the pane still spawns (fail open). The folder
    /// `<home>/a/b/c/d/e` guarantees at least 7 candidates.
    ///
    /// Production edit that makes this fail: skip an oversized file with
    /// `continue` before adding it to the total (the code at 288695b), so
    /// every candidate is read.
    @Test func oversizedFilesCountTowardTheScanBudget() throws {
        let home = try makeFakeHome()
        let folder = try makeFolder(home + "/a/b/c/d/e")
        let log = ReaderLog()
        let oversized = Data(count: 1_048_577)
        let workspace = try makeWorkspace(
            mcpStore: FakeMCPServerStore(rows: [X.stdio("dup")]),
            codexConfigReader: { path in
                log.record(path)
                return oversized
            },
            mcpHomeDirectory: home
        )
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let pane = open(workspace, cli: .codex, folder: folder, in: workstream)

        #expect(log.paths.count == 4, "reads: \(log.paths.count)")
        #expect(pane.state == .running)
    }

    // MARK: - SP-M4, R45

    /// **SP-M4, R45 through the workspace.** A global server whose secure
    /// value is missing refuses a Claude pane but never a terminal pane,
    /// which spawns with no MCP flag or secret.
    ///
    /// Production edit that makes this fail: consult MCP servers for every
    /// pane kind.
    @Test func aBrokenSecretBlocksAClaudePaneButNeverATerminal() throws {
        let store = FakeMCPServerStore(rows: [X.stdio("gh", environment: [X.secure(.environment, "GITHUB_TOKEN", valueBytes: 3)])])
        let workspace = try makeWorkspace(mcpStore: store)
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let claude = open(workspace, cli: .claude, in: workstream)
        guard case .preflightFailed = claude.state else {
            Issue.record("a Claude pane with an unreadable MCP secret started: \(claude.state)")
            return
        }
        let shell = open(workspace, cli: .shell, in: workstream)
        #expect(shell.state == .running)
        let request = try #require(try F.port(for: shell).startedRequests.first, "the terminal pane never started")
        #expect(!request.arguments.contains("--mcp-config"))
        #expect(!request.environment.contains { $0.hasPrefix("FLIGHTDECK_MCP_") })
    }

    // MARK: - R19, SP-M6: the banner

    /// **R19, SP-M6 through the workspace.** A failed MCP load shows the
    /// plan's banner once in `registryBanners`, naming no server, and a
    /// pane opened afterwards still starts. Control: a healthy workspace
    /// shows no such banner.
    ///
    /// Production edit that makes this fail: leave `mcpServers.loadFailure`
    /// out of `registryBanners`; or never load the registry.
    @Test func aFailedMCPLoadShowsABannerAndPanesStillStart() throws {
        let banner = "MCP servers could not be loaded, so panes start without them."
        let store = FakeMCPServerStore(rows: [X.stdio("secret-server-name")])
        store.loadError = FakeEnvironmentStoreError(operation: "decode secret-server-name")
        let workspace = try makeWorkspace(mcpStore: store)
        workspace.loadPersistedState()

        #expect(workspace.registryBanners.filter { $0 == banner }.count == 1)
        #expect(!workspace.registryBanners.contains { $0.contains("secret-server-name") })
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        #expect(open(workspace, in: workstream).state == .running)

        let healthy = try makeWorkspace(mcpStore: FakeMCPServerStore())
        healthy.loadPersistedState()
        #expect(!healthy.registryBanners.contains(banner))
    }

    /// **Plan 5.10, the placeholder default.** A workspace over the
    /// in-memory placeholder database with NO MCP store injected loads
    /// cleanly (no banner, writable) and saves a definition.
    ///
    /// Production edit that makes this fail: default to
    /// `GRDBMCPServerStore` over the table-less placeholder.
    @Test func aPlaceholderWorkspaceGetsAWorkingInMemoryStore() throws {
        let workspace = try F.makeWorkspace()
        workspace.loadPersistedState()
        #expect(!workspace.registryBanners.contains("MCP servers could not be loaded, so panes start without them."))
        #expect(!workspace.mcpServers.isReadOnly)
        #expect(savedRecord(workspace.mcpServers.add(X.stdioDraft("s"))) != nil)
        #expect(workspace.mcpServers.servers.map(\.name) == ["s"])
    }

    // MARK: - Q5: which running panes a change reaches

    /// **Plan 5.7, Q5.** Running Claude and Codex panes are counted by
    /// scope (global: all; project: that project's; workstream: that
    /// workstream's); a terminal pane never is.
    ///
    /// Production edit that makes this fail: count terminal panes; or match
    /// the project scope by workstream.
    @Test func affectedRunningPanesFollowScopeAndSkipTerminals() throws {
        let project = UUID()
        let workspace = try makeWorkspace(mcpStore: FakeMCPServerStore())
        workspace.loadPersistedState()
        let w1 = try F.createWorkstream(workspace, "W1")
        let w2 = try F.createWorkstream(workspace, "W2")
        F.openWindow(workspace, hosting: [w1, w2])
        let claude = open(workspace, cli: .claude, projectID: project, in: w1)
        let codex = open(workspace, cli: .codex, in: w2)
        let shell = open(workspace, cli: .shell, in: w1)
        try #require([claude, codex, shell].allSatisfy { $0.state == .running }, "premise: every pane is running")

        let registry = workspace.mcpServers
        #expect(registry.affectedRunningPaneIDs(scope: .global, livePanes: workspace.panes) == [claude.id, codex.id])
        #expect(registry.affectedRunningPaneIDs(scope: .project(project), livePanes: workspace.panes) == [claude.id])
        #expect(registry.affectedRunningPaneIDs(scope: .workstream(w2), livePanes: workspace.panes) == [codex.id])
        #expect(registry.affectedRunningPaneIDs(scope: .workstream(w1), livePanes: workspace.panes) == [claude.id])
    }

    // MARK: - R7, R8: the confirmation counts

    /// **R7.** `projectDeletionImpact` counts that project's definitions
    /// only.
    ///
    /// Production edit that makes this fail: count every definition; or
    /// leave the field at its default.
    @Test func theProjectDeletionImpactCountsItsServers() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let store = FakeMCPServerStore(rows: [
            X.stdio("a", scope: .project(project.id)),
            X.stdio("b", scope: .project(project.id)),
            X.stdio("g"),
            X.stdio("c", scope: .project(UUID())),
        ])
        let workspace = try makeWorkspace(projects: [project], mcpStore: store)
        workspace.loadPersistedState()

        #expect(workspace.projectDeletionImpact(id: project.id)?.mcpServerCount == 2)
    }

    /// **R7, plan 5.6.** The confirmation names the count with its
    /// singular and plural forms, and says nothing when there are none.
    ///
    /// Production edit that makes this fail: omit the sentence; or pluralise
    /// "1 MCP servers".
    @Test func theProjectDeletionMessageNamesItsServers() {
        func impact(_ count: Int) -> ProjectDeletionImpact {
            ProjectDeletionImpact(projectName: "Alpha", savedPaneCount: 0, runningPaneCount: 0, variableCount: 0, secureVariableCount: 0, hasDisplayProfile: false, worktreeBranch: nil, mcpServerCount: count)
        }
        #expect(impact(2).confirmationMessage.contains("2 MCP servers scoped to it are deleted."))
        #expect(impact(1).confirmationMessage.contains("1 MCP server scoped to it is deleted."))
        #expect(!impact(0).confirmationMessage.contains("MCP server"))
    }

    /// **R8.** The rail section for each hosted workstream carries its own
    /// definition count (what its delete confirmation reads).
    ///
    /// Production edit that makes this fail: leave `mcpServerCount` at its
    /// default; or count global definitions per workstream.
    @Test func railSectionsCarryTheirWorkstreamsServerCounts() throws {
        let store = FakeMCPServerStore()
        let workspace = try makeWorkspace(mcpStore: store)
        workspace.loadPersistedState()
        let w1 = try F.createWorkstream(workspace, "W1")
        let w2 = try F.createWorkstream(workspace, "W2")
        let window = F.openWindow(workspace, hosting: [w1, w2])
        store.seed(X.stdio("a", scope: .workstream(w1)))
        store.seed(X.stdio("b", scope: .workstream(w1)))
        store.seed(X.stdio("g"))
        workspace.mcpServers.load()

        let sections = workspace.railModel(inWindow: window).sections
        try #require(sections.map(\.id) == [w1, w2], "premise: both workstreams are hosted in order")
        #expect(sections.map(\.mcpServerCount) == [2, 0])
    }
}
