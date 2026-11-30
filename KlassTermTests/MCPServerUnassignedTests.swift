import Foundation
import Testing
@testable import KlassTerm

/// Project Settings Modal Plan Amendment 1, batch B1u: the unassigned
/// project-scoped server, `.projects([])` (rows U1-U7, U9-U15, U17; U4's
/// and U12's modal-row halves are B2's, U8 is B3's, U16 is doc only).
///
/// Test-first checkpoint: `MCPServerRegistry.setProjectAssignment` returns
/// `.saveFailed("STUB_PROJECT_ASSIGNMENT")`, `MCPServerEditorModel
/// .isAssignedToNoProject` returns `false`, and the branch's two empty-set
/// guards (`MCPServerValidation.validate`, `MCPServerEditorModel.save`)
/// are still in place, so the red tests here fail on those values.
/// Characterization tests are named as such in their doc comments.
@MainActor
@Suite("Unassigned MCP servers (Project Settings Modal B1u)")
struct MCPServerUnassignedTests {
    private typealias X = MCPFixture
    private typealias F = PerWindowWorkspaceFixture
    private typealias M = AIProviderSettingsSourceScanTests

    private struct IDs {
        let a: UUID, b: UUID, c: UUID, x: UUID, y: UUID, z: UUID, secureEntry: UUID, plainEntry: UUID
        init() throws {
            a = try #require(UUID(uuidString: "10000000-0000-0000-0000-00000000000A"))
            b = try #require(UUID(uuidString: "10000000-0000-0000-0000-00000000000B"))
            c = try #require(UUID(uuidString: "10000000-0000-0000-0000-00000000000C"))
            x = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000F1"))
            y = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000F2"))
            z = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000F3"))
            secureEntry = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000E1"))
            plainEntry = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000E2"))
        }
        /// `secureEntry`'s Keychain account, written as a literal.
        var secureAccount: String { "10000000-0000-0000-0000-0000000000e1" }
        var live: Set<UUID> { [a, b, c] }
    }

    private struct Rig {
        let registry: MCPServerRegistry
        let store: FakeMCPServerStore
        let secure: FakeSecureValueStore
    }

    private func rig(_ rows: [MCPServerRecord], readOnly: Bool = false) -> Rig {
        let secure = FakeSecureValueStore()
        let store = FakeMCPServerStore(rows: rows)
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: readOnly)
        registry.load()
        return Rig(registry: registry, store: store, secure: secure)
    }

    private func server(_ i: IDs, name: String = "x", scope: MCPServerScope, id: UUID? = nil) -> MCPServerRecord {
        X.stdio(
            name,
            scope: scope,
            environment: [
                X.secure(.environment, "TOKEN", valueBytes: 1, ordinal: 0, id: i.secureEntry),
                X.plain(.environment, "PLAIN", "literal", ordinal: 1, id: i.plainEntry)
            ],
            id: id ?? i.x
        )
    }

    private func requireSaved(_ outcome: MCPServerMutationOutcome, _ label: String) throws -> MCPServerRecord {
        if case .saved(let record) = outcome { return record }
        Issue.record("\(label): expected .saved, got \(String(describing: outcome))")
        return try #require(nil as MCPServerRecord?)
    }

    private func requireEditorSaved(_ result: MCPServerEditorSaveResult, _ label: String) throws -> MCPServerRecord {
        if case .saved(let record) = result { return record }
        Issue.record("\(label): expected .saved, got \(String(describing: result))")
        return try #require(nil as MCPServerRecord?)
    }

    // MARK: - U1, U2: secrets and identity survive; no memory of the old set

    /// U1, SP12. Unchecking X's only project keeps X, its entries and its
    /// Keychain item through a tombstone sweep; the seeded orphan proves the
    /// sweep actually ran. Production edit that makes this fail: on an
    /// empty result call `remove(id:)` (option b), or pass X's secure
    /// accounts as `tombstoning:`.
    @Test func uncheckingTheLastProjectKeepsTheDefinitionAndItsSecret() throws {
        let i = try IDs()
        let r = rig([server(i, scope: .project(i.a))])
        r.secure.seed(account: i.secureAccount, value: "s")
        r.secure.seed(account: "orphan-account", value: "o")
        r.store.seedTombstone("orphan-account")
        try #require(r.secure.items.count == 2 && r.registry.servers.map(\.id) == [i.x])
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "uncheck last")
        try #require(after.scope == .projects([]))
        r.registry.sweepTombstonedSecrets()
        #expect(r.secure.items[i.secureAccount] == "s")
        #expect(r.secure.items["orphan-account"] == nil, "the sweep ran: an unreferenced tombstoned account is deleted")
        #expect(r.secure.deleteCount == 1)
        #expect(try r.store.loadTombstones().isEmpty)
        #expect(r.store.deleteCount == 0)
        #expect(r.registry.servers.map(\.id) == [i.x])
        #expect(r.registry.servers.first?.environment.map(\.id) == [i.secureEntry, i.plainEntry])
        #expect(r.registry.servers.first?.scope == .projects([]))
    }

    /// U2, D5. Re-checking adds exactly the project checked, never the
    /// earlier set. Production edit that makes this fail: remember and
    /// restore a server's previous projects, or re-ID entries on re-check.
    @Test func reCheckingAnUnassignedServerAddsOnlyThatProject() throws {
        let i = try IDs()
        let r = rig([server(i, scope: .project(i.a))])
        r.secure.seed(account: i.secureAccount, value: "s")
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "uncheck A")
        let toB = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true), "check B")
        #expect(toB.scope == .projects([i.b]))
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: false), "uncheck B")
        let toA = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "check A")
        #expect(toA.scope == .projects([i.a]))
        #expect(toA.environment.map(\.id) == [i.secureEntry, i.plainEntry])
        #expect(r.secure.items == [i.secureAccount: "s"])
        #expect(r.secure.writeCount == 0 && r.secure.deleteCount == 0 && r.secure.reads.isEmpty)
        #expect(r.store.updateCount == 4)
    }

    // MARK: - U3: inherited selection excludes unassigned servers

    /// U3 pure half, SP3 (replaced). **Characterization** of inherited scope
    /// resolution, green before implementation. Pre-registered falsifier SP3'
    /// proves it load-bearing.
    /// Production edit that makes this fail: let `scopeRank` treat an empty
    /// set as matching (`ids.isEmpty || ids.contains(projectID)`), or treat
    /// it as global. The assigned twin proves X would otherwise win.
    @Test func anUnassignedServerResolvesNowhereAndNeverShadowsGlobal() throws {
        let i = try IDs()
        let unassigned = X.stdio("x", scope: .projects([]), id: i.x)
        let global = X.stdio("x", id: i.y)
        try #require(unassigned.isEnabled && unassigned.transport == .stdio)
        #expect(MCPServerResolution.effective([unassigned], projectID: i.a, workstreamID: nil).isEmpty)
        #expect(MCPServerResolution.effective([unassigned], projectID: nil, workstreamID: nil).isEmpty)
        #expect(MCPServerResolution.effective([unassigned, global], projectID: i.a, workstreamID: nil).map(\.id) == [i.y])
        var assigned = unassigned
        assigned.scope = .project(i.a)
        #expect(MCPServerResolution.effective([assigned, global], projectID: i.a, workstreamID: nil).map(\.id) == [i.x])
    }

    private func makeWorkspace(projects: [ProjectRecord], mcpStore: FakeMCPServerStore) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            environmentStore: FakeEnvironmentVariableStore(),
            secureValueStore: FakeSecureValueStore(),
            mcpServerStore: mcpStore,
            mcpSecureValueStore: FakeSecureValueStore(),
            codexConfigReader: { _ in nil },
            mcpHomeDirectory: nil
        )
    }

    /// Name to command from the `--mcp-config` file, as
    /// `MCPServerWorkspaceWiringTests.mcpCommands` decodes it.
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

    private func carriesX(_ request: ChildSpawnRequest, cli: CLIKind) throws -> Bool {
        if cli == .claude { return try mcpCommands(request)?["x"] != nil }
        return request.arguments.contains { $0.hasPrefix("mcp_servers.x=") }
    }

    /// U3 workspace half. After the modal unchecks X's only project, new
    /// panes using inherited selection start without X in either CLI, with
    /// or without a project. Before the uncheck, the project's pane had X.
    /// Production edit that makes this fail: the SP3' `scopeRank` edit, or
    /// a verb that writes the store but leaves the registry's in-memory
    /// record assigned.
    @Test(arguments: [CLIKind.claude, CLIKind.codex]) func aPaneStartedAfterTheLastUncheckGetsNoServer(cli: CLIKind) throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let serverID = try #require(UUID(uuidString: "10000000-0000-0000-0000-0000000000F1"))
        let store = FakeMCPServerStore(rows: [X.stdio("x", scope: .project(a.id), command: "/x", id: serverID)])
        let workspace = try makeWorkspace(projects: [a], mcpStore: store)
        workspace.loadPersistedState()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w])
        func spawnRequest(projectID: UUID?, folder: String) throws -> ChildSpawnRequest {
            let pane = workspace.openPane(projectID: projectID, folderPath: folder, displayName: "P",
                                          workstreamID: w, cli: cli, select: false, mcpSelection: .inherited)
            try #require(pane.projectID == projectID && pane.cli == cli)
            return try #require(try F.port(for: pane).startedRequests.first, "the pane must spawn")
        }
        try #require(try carriesX(spawnRequest(projectID: a.id, folder: a.folderPath), cli: cli), "premise: x reaches A before the uncheck")
        let after = try requireSaved(workspace.mcpServers.setProjectAssignment(serverID: serverID, projectID: a.id, assigned: false), "uncheck A")
        try #require(after.scope == .projects([]))
        #expect(try !carriesX(spawnRequest(projectID: a.id, folder: a.folderPath), cli: cli))
        #expect(try !carriesX(spawnRequest(projectID: nil, folder: F.makeTempDirectory()), cli: cli))
        #expect(workspace.mcpServers.servers.map(\.id) == [serverID])
    }

    // MARK: - U4, U14: name conflicts ignore unassigned servers

    /// U4 registry half, SP4. Two unassigned servers may share a name; one
    /// of them may then take A; the other is refused at A. Production edit
    /// that makes this fail: keep the `validate` empty-set guard (the first
    /// add is refused), treat an empty set as overlapping every set, or drop
    /// the verb's `wouldConflict` call (Y is stored at A beside X).
    @Test func unassignedServersShareANameUntilOneOfThemTakesTheProject() throws {
        let i = try IDs()
        let r = rig([X.stdio("x", scope: .projects([]), id: i.x)])
        let y = try requireSaved(r.registry.add(X.stdioDraft("x", scope: .projects([]))), "second unassigned x")
        #expect(y.scope == .projects([]))
        try #require(r.registry.servers.count == 2)
        let xAtA = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "X takes A")
        #expect(xAtA.scope == .projects([i.a]))
        let yBefore = try #require(r.registry.servers.first(where: { $0.id == y.id }))
        let writes = r.store.updateCount
        #expect(r.registry.setProjectAssignment(serverID: y.id, projectID: i.a, assigned: true) == .refused(.duplicateNameInScope))
        #expect(r.registry.servers.first(where: { $0.id == y.id }) == yBefore)
        #expect(r.store.updateCount == writes)
    }

    // MARK: - U5, U6: Settings saves and explains an empty selection

    /// U5, D2, SP16. Settings saves a new and an existing server with no
    /// project checked, and a deleted selection still refuses until it is
    /// cleared. Production edit that makes this fail: restore the editor's
    /// `guard !ids.isEmpty` (or the `validate` guard), or compute
    /// `isAssignedToNoProject` from anything but Projects-and-empty.
    @Test func theSettingsEditorSavesProjectsScopeWithNothingChecked() throws {
        let i = try IDs()
        let r = rig([])
        let live = i.live
        let fresh = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("x", scope: .projects([])), registry: r.registry, liveProjectIDs: { live })
        try #require(fresh.scopeKind == .projects && fresh.selectedProjectIDs.isEmpty)
        #expect(fresh.isAssignedToNoProject)
        let created = try requireEditorSaved(fresh.save(), "new unassigned server")
        #expect(created.scope == .projects([]))
        #expect(r.registry.servers.count == 1)

        let stored = server(i, name: "e", scope: .projects([]), id: i.y)
        let existing = rig([stored])
        let edit = MCPServerEditorModel(existingServerID: i.y, draft: MCPServerSettingsModel.draft(for: stored), registry: existing.registry, liveProjectIDs: { live }, baseline: stored)
        try #require(edit.isAssignedToNoProject && edit.draft.command == "/bin/echo")
        edit.draft.command = "/bin/cat"
        let edited = try requireEditorSaved(edit.save(), "existing unassigned server")
        #expect(edited.scope == .projects([]) && edited.command == "/bin/cat")
        #expect(edited.environment.map(\.id) == [i.secureEntry, i.plainEntry])

        var shrinking: Set<UUID> = [i.a]
        let deleted = rig([])
        let selection = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("d", scope: .projects([i.a, i.b])), registry: deleted.registry, liveProjectIDs: { shrinking })
        try #require(selection.selectedProjectIDs == [i.a, i.b] && !shrinking.contains(i.b) && !selection.isAssignedToNoProject)
        #expect(selection.save() == .stayOpen(message: "This server's project no longer exists. Choose another scope."))
        #expect(deleted.registry.servers.isEmpty)
        selection.setProjectSelected(i.b, false)
        selection.setProjectSelected(i.a, false)
        shrinking = []
        #expect(selection.isAssignedToNoProject)
        let cleared = try requireEditorSaved(selection.save(), "cleared selection")
        #expect(cleared.scope == .projects([]))
    }

    /// The `projectCheckboxes` helper of `MCPServerEditorSheet`.
    private static func checkboxHelper() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent("KlassTerm/UI/MCPServerSettingsView.swift"), encoding: .utf8)
        try #require(raw.utf8.count > 500, "premise: the settings view file was read")
        let source = LaunchWiringSourceScanTests.strippingComments(raw)
        let sheet = try #require(M.bracedBody(after: "struct MCPServerEditorSheet", in: source)?.body, "anti-vacuity: the editor sheet is declared")
        let helper = try #require(M.bracedBody(after: "private var projectCheckboxes: some View", in: sheet)?.body, "anti-vacuity: projectCheckboxes is declared")
        try #require(helper.contains("Toggle(") && helper.contains("ForEach("), "anti-vacuity: the helper found is the checkbox list")
        return helper
    }

    private static let emptyCaption = #"Text("No projects selected. Enabled servers can still be attached to individual sessions.")"#

    private static func explainsEmptySelection(_ helper: String) -> Bool {
        guard let branch = M.bracedBody(after: "if model.isAssignedToNoProject", in: helper)?.body else { return false }
        return branch.contains(emptyCaption)
    }

    /// U6 (rendering only; no behavioural test can see a SwiftUI body).
    /// The caption sits inside an `if model.isAssignedToNoProject` branch
    /// of the checkbox helper. Restore the claim that the server applies to
    /// no pane, drop the caption, or render it unconditionally to fail this test.
    @Test func theEditorExplainsAnEmptyProjectSelection() throws {
        let inside = "ForEach(choices) { Toggle(\"A\") } if model.isAssignedToNoProject { \(Self.emptyCaption).font(.caption) }"
        let outside = "ForEach(choices) { Toggle(\"A\") } if model.isAssignedToNoProject { Text(\"x\") } \(Self.emptyCaption)"
        let obsolete = #"ForEach(choices) { Toggle("A") } if model.isAssignedToNoProject { Text("No projects selected. The server is saved but applies to no pane until you check a project.") }"#
        try #require(Self.explainsEmptySelection(inside))
        try #require(!Self.explainsEmptySelection(outside))
        try #require(!Self.explainsEmptySelection(obsolete))
        try #require(!Self.explainsEmptySelection(""))
        let helper = try Self.checkboxHelper()
        #expect(Self.explainsEmptySelection(helper))
    }

    // MARK: - U7: the Settings editor across a modal uncheck

    /// U7 (fixture 7.1). **Characterization** of the branch baseline guard
    /// through the new state; red before implementation at its setup (the
    /// verb). The stale editor stays open; the reopened editor shows an
    /// empty selection and saves it unchanged. Production edit that makes
    /// this fail: drop the editor's `current == baseline` guard (the stale
    /// `{A}` re-assigns A), or keep the editor's empty-set guard (the
    /// reopened save is refused).
    @Test func aSettingsEditorOpenAcrossTheLastUncheckMustReopenAndThenSaves() throws {
        let i = try IDs()
        let r = rig([X.stdio("x", scope: .project(i.a), id: i.x)])
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [ProjectRecord(id: i.a, folderPath: "/fixture/a", displayName: "Alpha")])))
        projects.load()
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        let settings = MCPServerSettingsModel(registry: r.registry, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in [] })
        settings.presentEdit(id: i.x)
        let editor = try #require(settings.editor)
        try #require(editor.selectedProjectIDs == [i.a])
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "modal unchecks A")
        try #require(r.registry.servers.first?.scope == .projects([]))
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(settings.editor === editor)
        #expect(editor.saveMessage == "This server was changed while the editor was open. Cancel and reopen it to edit the current settings.")
        #expect(r.registry.servers.first?.scope == .projects([]))
        settings.dismissEditor(ifCurrentIs: editor.presentationID)
        settings.presentEdit(id: i.x)
        let reopened = try #require(settings.editor)
        #expect(reopened.selectedProjectIDs.isEmpty)
        #expect(reopened.isAssignedToNoProject)
        settings.saveEditor(ifCurrentIs: reopened.presentationID)
        #expect(settings.editor == nil)
        #expect(r.registry.servers.first?.scope == .projects([]))
    }

    // MARK: - U13: read-only

    /// U13. The verb on a read-only registry refuses with the read-only
    /// message and writes nothing; the Settings editor's read-only refusal
    /// of an empty selection is **characterization** (its read-only check
    /// already precedes the empty guard). The writable twin proves the verb
    /// is not simply inert. Production edit that makes this fail: remove
    /// the verb's read-only guard, or move the editor's read-only check
    /// after the scope checks.
    @Test func readOnlyRefusesTheLastUncheckAndAnEmptySettingsSave() throws {
        let i = try IDs()
        let before = server(i, scope: .project(i.a))
        let readOnly = rig([before], readOnly: true)
        try #require(readOnly.registry.isReadOnly && readOnly.registry.servers == [before])
        #expect(readOnly.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false) == .saveFailed("MCP server settings are read-only."))
        #expect(readOnly.registry.servers.first?.scope == .project(i.a))
        #expect(readOnly.store.updateCount == 0)
        let editor = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("n", scope: .projects([])), registry: readOnly.registry, liveProjectIDs: { i.live })
        #expect(editor.save() == .stayOpen(message: "MCP server settings are read-only."))
        #expect(readOnly.registry.servers == [before] && readOnly.store.insertCount == 0)

        let writable = rig([before])
        let after = try requireSaved(writable.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "writable twin")
        #expect(after.scope == .projects([]))
    }

    // MARK: - U15: budgets keep counting unassigned enabled servers

    /// U15 (a), D6, SP15. **Characterization**: green before
    /// implementation; pre-registered falsifier SP15 proves it. An enabled
    /// unassigned server still counts toward the save-time byte cap: 65536
    /// (s1: 32768 + 32702 + 66 framing bytes) plus 65537 (s2: one more
    /// argument byte) is 131073, refused; with s1 disabled the same draft
    /// saves. Production edit that makes this fail: skip `.projects([])`
    /// records in `saveTimeBytes`.
    @Test func anEnabledUnassignedServerStillCountsTowardTheByteCap() throws {
        let i = try IDs()
        let first = String(repeating: "a", count: 32_768)
        let second = String(repeating: "b", count: 32_702)
        let s1 = X.stdio("s1", scope: .projects([]), arguments: [first, second], id: i.x)
        let s2 = X.stdio("s2", scope: .project(i.a), arguments: [first, second + "b"], id: i.y)
        try #require(MCPServerValidation.saveTimeBytes([s1]) == 65_536)
        try #require(MCPServerValidation.saveTimeBytes([s1, s2]) == 131_073)
        let draft = X.stdioDraft("s2", scope: .project(i.a), arguments: [first, second + "b"])
        let enabled = rig([s1])
        #expect(enabled.registry.add(draft) == .refused(.totalTooLarge(limit: 131_072, measured: 131_073)))
        var disabledS1 = s1
        disabledS1.isEnabled = false
        let disabled = rig([disabledS1])
        let saved = try requireSaved(disabled.registry.add(draft), "with s1 disabled")
        #expect(saved.name == "s2")
    }

    /// U15 (b). An enabled unassigned s1 and s2 `{B}` measure exactly
    /// 131072; assigning both to A is permitted, the measure does not move,
    /// and A's spawn succeeds with both. Production edit that makes this
    /// fail: re-measure membership changes against a doubled set, or refuse
    /// at exactly the cap.
    @Test func assigningAnUnassignedServerAtExactlyTheCapIsPermitted() throws {
        let i = try IDs()
        let first = String(repeating: "a", count: 32_768)
        let second = String(repeating: "b", count: 32_702)
        let s1 = X.stdio("s1", scope: .projects([]), arguments: [first, second], id: i.x)
        let s2 = X.stdio("s2", scope: .project(i.b), arguments: [first, second], id: i.y)
        let r = rig([s1, s2])
        try #require(MCPServerValidation.saveTimeBytes(r.registry.servers) == 131_072)
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "s1 takes A")
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.y, projectID: i.a, assigned: true), "s2 adds A")
        #expect(MCPServerValidation.saveTimeBytes(r.registry.servers) == 131_072)
        let spawn = r.registry.resolveForSpawn(projectID: i.a, workstreamID: nil, describeScope: { _ in "Alpha" })
        guard case .success(let inputs) = spawn else {
            Issue.record("A spawn at exactly the cap must succeed, got \(String(describing: spawn))")
            return
        }
        #expect(inputs.servers.map(\.name) == ["s1", "s2"])
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: MCPLaunchConfig.codexArguments(inputs.servers), secretEntries: inputs.secretEntries) <= 131_072)
    }

    // MARK: - Real database rows (U9-U12, U14, U17)

    private struct DB {
        let database: KlassTermDatabase
        let url: URL
        let store: GRDBMCPServerStore
        let registry: MCPServerRegistry
        let secure: FakeSecureValueStore
    }

    private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func query(_ url: URL, _ sql: String) async throws -> String {
        let result = try await SQLite3CLI.run(url.path, sql)
        try #require(result.status == 0, "SQL query failed: \(result.stderr)")
        return result.stdout
    }

    private func execute(_ url: URL, _ sql: String) async throws {
        let result = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; " + sql)
        try #require(result.status == 0, "SQL fixture write failed: \(result.stderr)")
    }

    private func newDatabaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent("mcp-unassigned-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("klassterm.sqlite")
    }

    /// A fresh, fully migrated file (never migrated `upTo:` from a
    /// branch-shaped fixture, plan 1.2) with `projects` inserted as rows.
    private func database(projects: [UUID]) async throws -> DB {
        let url = try newDatabaseURL()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly)
        try #require(try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier='v14_mcp_server_projects';") == "1")
        for (index, id) in projects.enumerated() {
            try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(id))','/fixture/\(lower(id))','P\(index)','2026-01-01 00:00:00.000');")
        }
        try #require(try await query(url, "SELECT count(*) FROM project;") == "\(projects.count)")
        let store = GRDBMCPServerStore(queue: database.queue)
        let secure = FakeSecureValueStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        return DB(database: database, url: url, store: store, registry: registry, secure: secure)
    }

    /// U11. The unassigned state survives a relaunch as `scopeKind =
    /// 'projects'` with zero membership rows, and a registry over the
    /// reopened file can re-check it. Production edit that makes this
    /// fail: persist an empty set as global (or delete the row), or decode
    /// zero memberships as anything but `.projects([])`.
    @Test func anUnassignedServerRoundTripsAcrossARelaunch() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b])
        let added = try requireSaved(d.registry.add(X.stdioDraft("x", scope: .project(i.a), environment: [X.entryDraft("PLAIN", "literal")])), "setup")
        let after = try requireSaved(d.registry.setProjectAssignment(serverID: added.id, projectID: i.a, assigned: false), "uncheck last")
        try #require(after.scope == .projects([]))
        let reopened = try KlassTermDatabase.open(fileURL: d.url, legacyRegistryURL: nil)
        #expect(reopened.openWarning == nil && !reopened.isReadOnly)
        let store = GRDBMCPServerStore(queue: reopened.queue)
        let rows = try store.loadAll()
        #expect(rows.map(\.id) == [added.id])
        let row = try #require(rows.first)
        #expect(row.scope == .projects([]))
        #expect(row.transport == .stdio)
        #expect(row.environment == added.environment)
        #expect(try await query(d.url, "SELECT scopeKind FROM mcpServer WHERE id='\(lower(added.id))';") == "projects")
        #expect(try await query(d.url, "SELECT count(*) FROM mcpServerProject WHERE serverId='\(lower(added.id))';") == "0")
        let relaunched = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false)
        relaunched.load()
        let rechecked = try requireSaved(relaunched.setProjectAssignment(serverID: added.id, projectID: i.a, assigned: true), "re-check after relaunch")
        #expect(rechecked.scope == .projects([i.a]))
        #expect(try await query(d.url, "SELECT count(*) FROM mcpServerProject WHERE serverId='\(lower(added.id))';") == "1")
    }

    /// U12, SP14. A corrupt row decodes as `.projects([])` with transport
    /// `.unsupported("unreadable scope")`; the verb refuses it on transport
    /// before any scope arithmetic and writes nothing. Production edit that
    /// makes this fail: delete the verb's unsupported-transport guard (the
    /// write stores `transport = 'unreadable scope'` and rewrites the shape).
    @Test func aCorruptRowThatDecodesAsUnassignedIsNeverWritten() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b])
        let w = try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000001"))
        try await execute(d.url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(lower(w))','W',0,0,'2026-01-01 00:00:00.000');")
        let bad = X.stdio("bad", id: i.x)
        try d.store.insert(bad)
        try #require(try await query(d.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name='mcp_scope_shape_update';") == "1")
        try await execute(d.url, "DROP TRIGGER mcp_scope_shape_update;")
        try await execute(d.url, "UPDATE mcpServer SET workstreamId='\(lower(w))' WHERE id='\(lower(i.x))';")
        let rawSQL = "SELECT scopeKind||'|'||transport||'|'||IFNULL(workstreamId,'NULL')||'|'||updatedAt FROM mcpServer WHERE id='\(lower(i.x))';"
        let membershipSQL = "SELECT count(*) FROM mcpServerProject WHERE serverId='\(lower(i.x))';"
        let rawBefore = try await query(d.url, rawSQL)
        try #require(rawBefore.hasPrefix("global|stdio|\(lower(w))|"), "premise: exactly the global-with-workstream corruption")
        try #require(try await query(d.url, membershipSQL) == "0")
        d.registry.load()
        let decoded = try #require(d.registry.servers.first(where: { $0.id == i.x }))
        try #require(decoded.scope == .projects([]) && decoded.transport == .unsupported("unreadable scope"), "premise: the row decodes as an unreadable unassigned server")
        #expect(d.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true) == .refused(.unsupportedTransport))
        #expect(try await query(d.url, rawSQL) == rawBefore)
        #expect(try await query(d.url, membershipSQL) == "0")
        #expect(d.registry.servers.first(where: { $0.id == i.x }) == decoded)
    }

    /// U14. Settings may rename an unassigned server to a name another
    /// server uses at A (it applies nowhere, so it conflicts with nothing,
    /// in Swift or in `mcp_project_name_update`); the modal then refuses to
    /// put it at A and permits B. Production edit that makes this fail:
    /// keep the `validate` empty-set guard (the rename is refused), or
    /// drop the verb's `wouldConflict` call (SQL would abort with a
    /// different outcome).
    @Test func anUnassignedServerRenamedOntoATakenNameCannotTakeThatProject() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b])
        _ = try requireSaved(d.registry.add(X.stdioDraft("y", scope: .project(i.a))), "setup Y")
        try d.store.insert(X.stdio("x", scope: .projects([]), id: i.x))
        d.registry.load()
        try #require(d.registry.servers.count == 2)
        let renamed = try requireSaved(d.registry.update(id: i.x, draft: X.stdioDraft("y", scope: .projects([]))), "rename while unassigned")
        #expect(renamed.name == "y" && renamed.scope == .projects([]))
        let durable = try #require(try d.store.loadAll().first(where: { $0.id == i.x }))
        #expect(d.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true) == .refused(.duplicateNameInScope))
        #expect(d.registry.servers.first(where: { $0.id == i.x }) == renamed)
        #expect(try d.store.loadAll().first(where: { $0.id == i.x }) == durable)
        let atB = try requireSaved(d.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true), "take B")
        #expect(atB.scope == .projects([i.b]))
    }

    /// U17 (P17's delete-side twin: the last uncheck is the only update
    /// that deletes a membership and inserts none). A failed delete leaves
    /// memory and disk at `{A}`; the retry saves `[]`. Production edit that
    /// makes this fail: assign `servers[index]` before (or regardless of)
    /// the store write.
    @Test func aFailedMembershipDeleteLeavesTheServerAssignedThenRetrySaves() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a])
        let before = try requireSaved(d.registry.add(X.stdioDraft("x", scope: .project(i.a))), "setup")
        let durable = try #require(try d.store.loadAll().first(where: { $0.id == before.id }))
        try await execute(d.url, "CREATE TRIGGER fixture_refuse_unassign BEFORE DELETE ON mcpServerProject BEGIN SELECT RAISE(ABORT,'fixture unassign denied'); END;")
        try #require(try await query(d.url, "SELECT count(*) FROM sqlite_master WHERE name='fixture_refuse_unassign';") == "1")
        #expect(d.registry.setProjectAssignment(serverID: before.id, projectID: i.a, assigned: false) == .saveFailed("could not save the server"))
        #expect(d.registry.servers == [before])
        #expect(try d.store.loadAll() == [durable])
        #expect(try await query(d.url, "SELECT projectId FROM mcpServerProject;") == lower(i.a))
        try await execute(d.url, "DROP TRIGGER fixture_refuse_unassign;")
        let after = try requireSaved(d.registry.setProjectAssignment(serverID: before.id, projectID: i.a, assigned: false), "retry")
        #expect(after.scope == .projects([]))
        #expect(try await query(d.url, "SELECT count(*) FROM mcpServerProject;") == "0")
    }

    // MARK: - U9, U10: project deletion never touches an unassigned server

    private struct DeletionRig {
        let workspace: PaneWorkspace
        let store: GRDBMCPServerStore
        let secure: FakeSecureValueStore
        let a: UUID, b: UUID, folderA: String
        let unassignedID: UUID, assignedID: UUID
        let unassignedAccount: String, assignedAccount: String
    }

    /// A real GRDB workspace (so `mcp_project_cleanup` runs) with projects
    /// A and B, X unassigned through the verb (secure entry), and Y `{A}`
    /// (secure entry).
    private func deletionRig() throws -> DeletionRig {
        let directory = TestScratch.root.appendingPathComponent("mcp-unassigned-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let secure = FakeSecureValueStore()
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            secureValueStore: FakeSecureValueStore(),
            databaseFileURL: directory.appendingPathComponent("klassterm.sqlite"),
            mcpSecureValueStore: secure
        )
        workspace.loadPersistedState()
        let folderA = F.makeTempDirectory()
        guard case .success(let a) = workspace.registry.addProject(folderPath: folderA, displayName: "Alpha"),
              case .success(let b) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Beta")
        else {
            Issue.record("setup: could not add the projects")
            throw FakeEnvironmentStoreError(operation: "setup")
        }
        let x = try requireSaved(workspace.mcpServers.add(X.stdioDraft("xs", scope: .project(a.id), environment: [X.entryDraft("X_TOKEN", "x-secret", isSecure: true)])), "setup X")
        let y = try requireSaved(workspace.mcpServers.add(X.stdioDraft("ys", scope: .project(a.id), environment: [X.entryDraft("Y_TOKEN", "y-secret", isSecure: true)])), "setup Y")
        let unassigned = try requireSaved(workspace.mcpServers.setProjectAssignment(serverID: x.id, projectID: a.id, assigned: false), "unassign X")
        try #require(unassigned.scope == .projects([]))
        let xAccount = X.account(try #require(x.environment.first?.id))
        let yAccount = X.account(try #require(y.environment.first?.id))
        try #require(secure.items == [xAccount: "x-secret", yAccount: "y-secret"])
        return DeletionRig(
            workspace: workspace, store: GRDBMCPServerStore(queue: workspace.database.queue), secure: secure,
            a: a.id, b: b.id, folderA: folderA,
            unassignedID: x.id, assignedID: y.id, unassignedAccount: xAccount, assignedAccount: yAccount
        )
    }

    /// U9, D4, SP13. Deleting A deletes Y (its only project, D4,
    /// characterization) and leaves unassigned X byte-for-byte with its
    /// secret; deleting B leaves it too. Production edit that makes this
    /// fail: drop both `assignment.projectId = OLD.id` `EXISTS` clauses
    /// from `mcp_project_cleanup` (solo; SQL), or count unassigned servers
    /// in `projectDeletionImpact`.
    @Test func deletingProjectsNeverTouchesAnUnassignedServer() throws {
        let r = try deletionRig()
        let impact = try #require(r.workspace.projectDeletionImpact(id: r.a))
        #expect(impact.mcpServerCount == 1)
        #expect(impact.mcpSharedServerCount == 0)
        let durableX = try #require(try r.store.loadAll().first(where: { $0.id == r.unassignedID }))
        try #require(durableX.scope == .projects([]) && durableX.name == "xs")
        #expect(r.workspace.deleteProject(id: r.a) == .applied)
        let afterA = try r.store.loadAll()
        #expect(afterA.map(\.id) == [r.unassignedID])
        #expect(afterA.first == durableX)
        #expect(r.secure.items[r.unassignedAccount] == "x-secret")
        #expect(r.secure.items[r.assignedAccount] == nil)
        #expect(try r.store.loadTombstones().isEmpty)
        #expect(r.workspace.deleteProject(id: r.b) == .applied)
        #expect(try r.store.loadAll() == [durableX])
        #expect(r.secure.items[r.unassignedAccount] == "x-secret")
        #expect(r.workspace.mcpServers.servers.map(\.id) == [r.unassignedID])
    }

    /// U10. Re-adding a project at A's folder mints a new id; the unassigned
    /// X stays unassigned and resolves nowhere there until the modal checks
    /// the new project. Production edit that makes this fail: re-key
    /// membership by folder path, or restore memberships on re-add.
    @Test func reAddingADeletedProjectsFolderDoesNotReassignAnUnassignedServer() throws {
        let r = try deletionRig()
        #expect(r.workspace.deleteProject(id: r.a) == .applied)
        guard case .success(let again) = r.workspace.registry.addProject(folderPath: r.folderA, displayName: "Alpha again") else {
            Issue.record("setup: could not re-add the folder")
            return
        }
        #expect(again.id != r.a)
        #expect(r.workspace.mcpServers.servers.first(where: { $0.id == r.unassignedID })?.scope == .projects([]))
        #expect(MCPServerResolution.effective(r.workspace.mcpServers.servers, projectID: again.id, workstreamID: nil).isEmpty)
        let checked = try requireSaved(r.workspace.mcpServers.setProjectAssignment(serverID: r.unassignedID, projectID: again.id, assigned: true), "check the new project")
        #expect(checked.scope == .projects([again.id]))
        #expect(MCPServerResolution.effective(r.workspace.mcpServers.servers, projectID: again.id, workstreamID: nil).map(\.id) == [r.unassignedID])
    }
}
