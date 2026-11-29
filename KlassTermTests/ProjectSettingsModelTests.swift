import Foundation
import Testing
@testable import KlassTerm

/// Project Settings Modal, batch B3: `ProjectSettingsModel`, the per-open
/// model behind the Projects window's project modal, over
/// `ProjectSettingsServices`. Plan rows P1-P6, P15 (model half), P19, P21
/// (as amended by Plan Amendment 1, with the last-project case), P24, P34,
/// P35 and Amendment 1's U8; safety properties SP1 (a deleted project
/// refuses rather than widening to global) and SP6 (read-only fails closed
/// in every section).
///
/// Two fixture kinds. `Rig` builds every registry standalone (project
/// registry over `StubProjectRegistryStore`, environment over
/// `FakeEnvironmentVariableStore` or `InMemoryEnvironmentVariableStore`,
/// display over `InMemoryDisplayProfileStore`, MCP over
/// `FakeMCPServerStore`), with the modal's rename and change-folder closures
/// calling the project registry directly. Rows whose outcome is the
/// workspace verb's (pane renames, folder refusals, P2/P4/P34/P35) use the
/// in-memory `PaneWorkspace` branch and pass `workspace.renameProject` /
/// `workspace.changeProjectFolder` as the closures, exactly as plan step 13
/// wires them. Every child is a `FakeChildProcessPort`; git never runs.
///
/// Every expected string is a literal copied from the plan, the amendment,
/// or the existing `ProjectMutationOutcome.message` table, never read back
/// from the code under test.
///
/// Test-first checkpoint: the model stub returns `"STUB_PROJECT_SETTINGS"`
/// for every message and label, `nameDraft` seeded `"STUB_PROJECT_SETTINGS"`,
/// `variables == []`, `globalVariableCount == Int.max`, an all-zero
/// `assignedDisplayProfileID`, one inert row named
/// `"STUB_PROJECT_SETTINGS_ROWS"`, `["STUB_PROJECT_SETTINGS"]` status lines,
/// `isFolderMissing == false`, `hasUnsavedName == false`, every
/// `is...ReadOnly == true`, and verbs that write nothing. `project` and
/// `isProjectDeleted` are real lookups (the plan's stub table), so premises
/// on them hold and every test is predicted red on an outcome assertion.
///
/// Amendment 2, B6 adds N1/N2/N4/N5/N6 below. Its only new production
/// surface is discardNameDraft(), whose STUB_DISCARD sentinel makes the
/// pending-name cases red. N3 and N5's nothing-pending/deleted arms are
/// unchanged characterizations, deliberately green before implementation.
@MainActor
@Suite("Project settings model (Project Settings Modal B3)")
struct ProjectSettingsModelTests {
    private typealias F = PerWindowWorkspaceFixture
    private typealias X = MCPFixture

    private static let notARepository = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)

    // Literals, written out (plan rows and `ProjectMutationOutcome.message`).
    private static let projectReadOnly = "KlassTerm's database is read-only; projects cannot be changed right now."
    private static let emptyName = "A project name cannot be empty."
    private static let projectGone = "That project no longer exists."
    private static let envProjectGone = "this project no longer exists"
    private static let displayReadOnly = "Display profiles cannot be changed while the database is read-only."
    private static let mcpReadOnly = "MCP server settings are read-only."
    private static let mcpLoadFailed = "MCP servers could not be loaded, so panes start without them."
    private static let staleEditor = "This server was changed while the editor was open. Cancel and reopen it to edit the current settings."

    private struct IDs {
        let a: UUID, b: UUID, g: UUID, x: UUID, y: UUID, w: UUID, pane1: UUID, pane2: UUID
        init() throws {
            a = try #require(UUID(uuidString: "30000000-0000-0000-0000-00000000000A"))
            b = try #require(UUID(uuidString: "30000000-0000-0000-0000-00000000000B"))
            g = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000F0"))
            x = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000F1"))
            y = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000F2"))
            w = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000F3"))
            pane1 = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000E1"))
            pane2 = try #require(UUID(uuidString: "30000000-0000-0000-0000-0000000000E2"))
        }
    }

    // MARK: - Standalone rig

    @MainActor
    private final class Rig {
        let projectStore: StubProjectRegistryStore
        let projects: ProjectRegistry
        let environment: EnvironmentRegistry
        let secure: FakeSecureValueStore
        let displayStore: InMemoryDisplayProfileStore
        let display: DisplayProfileRegistry
        let mcpStore: FakeMCPServerStore
        let mcp: MCPServerRegistry
        let workstreams: WorkstreamRegistry
        var affected: (MCPServerScope) -> Set<PaneID> = { _ in [] }
        private(set) var displayChangeCount = 0

        init(
            projects records: [ProjectRecord],
            projectsReadOnly: Bool = false,
            environmentStore: (any EnvironmentVariableStore)? = nil,
            displayStore: InMemoryDisplayProfileStore? = nil,
            displayReadOnly: Bool = false,
            servers: [MCPServerRecord] = [],
            mcpReadOnly: Bool = false,
            mcpStore: FakeMCPServerStore? = nil
        ) {
            let projectStore = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: records))
            let secure = FakeSecureValueStore()
            let mcpStore = mcpStore ?? FakeMCPServerStore(rows: servers)
            let environmentStore = environmentStore ?? FakeEnvironmentVariableStore()
            let displayStore = displayStore ?? InMemoryDisplayProfileStore()
            self.projectStore = projectStore
            self.projects = ProjectRegistry(store: projectStore, isReadOnly: projectsReadOnly)
            self.secure = secure
            self.environment = EnvironmentRegistry(store: environmentStore, secureStore: secure, isReadOnly: false, sweepPermitted: false)
            self.displayStore = displayStore
            self.display = DisplayProfileRegistry(store: displayStore, isReadOnly: displayReadOnly)
            self.mcpStore = mcpStore
            self.mcp = MCPServerRegistry(store: mcpStore, secureStore: FakeSecureValueStore(), isReadOnly: mcpReadOnly)
            self.workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
            projects.load()
            environment.load()
            display.load()
            mcp.load()
            workstreams.load()
            display.onDidChange = { [unowned self] in self.displayChangeCount += 1 }
        }

        var services: ProjectSettingsServices {
            ProjectSettingsServices(
                environment: environment,
                displayProfiles: display,
                mcpServers: mcp,
                workstreams: workstreams,
                affectedRunningPaneCount: { _, _ in 0 },
                affectedRunningMCPPaneIDs: { [unowned self] scope in self.affected(scope) }
            )
        }

        func model(for projectID: UUID) -> ProjectSettingsModel {
            ProjectSettingsModel(
                projectID: projectID,
                projects: projects,
                services: services,
                rename: { [projects] in projects.rename(id: $0, to: $1) },
                changeFolder: { [projects] in projects.changeFolder(id: $0, to: $1) }
            )
        }

        func settingsModel() -> MCPServerSettingsModel {
            MCPServerSettingsModel(registry: mcp, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in [] })
        }
    }

    private func requireProfile(_ registry: DisplayProfileRegistry, _ name: String) throws -> DisplayProfileRecord {
        let result = registry.create(name: name, fontName: nil, fontSize: 14)
        if case .success(let record) = result { return record }
        Issue.record("fixture premise: could not create a display profile")
        return try #require(nil as DisplayProfileRecord?)
    }

    private func row(_ rows: [ProjectMCPServerRow], _ id: UUID) throws -> ProjectMCPServerRow {
        try #require(rows.first(where: { $0.id == id }), "no row for the server; the model returned other rows")
    }

    // MARK: - Workspace fixture (the real project verbs)

    private struct WorkspaceFixture {
        let workspace: PaneWorkspace
        let projectStore: StubProjectRegistryStore
        let workstreamStore: FakeWorkstreamStore
    }

    private func makeWorkspace(projects: [ProjectRecord], workstreamStore: FakeWorkstreamStore? = nil) throws -> WorkspaceFixture {
        let projectStore = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects))
        let workstreamStore = workstreamStore ?? FakeWorkstreamStore()
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            worktreeStore: InMemoryWorktreeStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in Self.notARepository },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        return WorkspaceFixture(workspace: workspace, projectStore: projectStore, workstreamStore: workstreamStore)
    }

    /// Plan step 13's wiring: the modal's closures are the workspace verbs.
    private func workspaceModel(_ workspace: PaneWorkspace, _ projectID: UUID) -> ProjectSettingsModel {
        let services = ProjectSettingsServices(
            environment: workspace.environment,
            displayProfiles: workspace.displayProfiles,
            mcpServers: workspace.mcpServers,
            workstreams: workspace.workstreams,
            affectedRunningPaneCount: { _, _ in 0 },
            affectedRunningMCPPaneIDs: { _ in [] }
        )
        return ProjectSettingsModel(
            projectID: projectID,
            projects: workspace.registry,
            services: services,
            rename: { workspace.renameProject(id: $0, to: $1) },
            changeFolder: { workspace.changeProjectFolder(id: $0, to: $1) }
        )
    }

    private func openRunning(_ workspace: PaneWorkspace, project: ProjectRecord, name: String, in workstream: WorkstreamID) throws -> PaneSession {
        let session = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: name, workstreamID: workstream, select: false)
        try #require(session.state == .running, "fixture premise: the pane did not reach .running against its fake port")
        return session
    }

    /// Scratch directories whose raw, standardized and `realpath` spellings
    /// coincide, so a project and a worktree record for one directory agree
    /// however production canonicalises either side. Copied from
    /// `ProjectManagementTests.StableScratch` (private there); see that
    /// type for why a temporary directory cannot be used.
    private final class StableScratch {
        let root: String

        init() throws {
            let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first, "fixture premise: no user Caches directory")
            let candidate = caches
                .appendingPathComponent("com.klassconcepts.KlassTerm.tests", isDirectory: true)
                .appendingPathComponent("stable-scratch-\(UUID().uuidString)", isDirectory: true)
                .path
            try FileManager.default.createDirectory(atPath: candidate, withIntermediateDirectories: true)
            root = candidate
            let pointer = candidate.withCString { realpath($0, nil) }
            let resolvedPointer = try #require(pointer, "fixture premise: realpath failed on the scratch root")
            let resolved = String(cString: resolvedPointer)
            free(resolvedPointer)
            let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
            try #require(resolved == candidate, "fixture premise: the scratch root is reached through a symlink, so its spellings differ")
            try #require(standardized == candidate, "fixture premise: standardizing the scratch root changes its spelling")
        }

        func directory(_ name: String) throws -> String {
            let path = root + "/" + name
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return path
        }

        deinit {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    // MARK: - Amendment 2, B6: discard and the Esc path (SP17)

    /// N1. Discard after a refused whitespace name reseeds the draft,
    /// clears the refusal, and permits closing without any store write.
    /// Falsifying edit: only clear the message and leave the typed draft.
    @Test func discardingARefusedNameRestoresTheStoredNameAndAllowsClosing() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project])
        let model = rig.model(for: project.id)
        let savesBefore = rig.projectStore.saveCallCount
        model.nameDraft = "   "
        try #require(!model.finish())
        try #require(model.generalMessage == "A project name cannot be empty.")

        model.discardNameDraft()

        #expect(model.nameDraft == "App")
        #expect(!model.hasUnsavedName)
        #expect(model.generalMessage == nil)
        #expect(model.finish())
        #expect(rig.projects.record(id: project.id)?.displayName == "App")
        #expect(rig.projectStore.saveCallCount == savesBefore)
    }

    /// N2. A failed save is rolled back; discard clears the refusal and
    /// allows closing while the failing store stays installed.
    /// Falsifying edit: retry commitName() from discard (one extra save).
    @Test func discardingAfterASaveFailureDoesNotRetryTheSave() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project])
        let model = rig.model(for: project.id)
        rig.projectStore.saveError = StubStoreError("B6 scripted save failure")
        model.nameDraft = "Core"
        try #require(!model.finish())
        try #require(model.generalMessage == ProjectMutationOutcome.saveFailed("B6 scripted save failure").message)
        try #require(rig.projectStore.saveCallCount == 1, "premise: finish reached the failing store")
        let savesBefore = rig.projectStore.saveCallCount

        model.discardNameDraft()

        #expect(model.nameDraft == "App")
        #expect(!model.hasUnsavedName)
        #expect(model.generalMessage == nil)
        #expect(rig.projects.record(id: project.id)?.displayName == "App")
        #expect(rig.projectStore.saveCallCount == savesBefore)
        #expect(model.finish())
        #expect(rig.projectStore.saveCallCount == savesBefore)
    }

    /// N4, model half. Esc discards even a valid pending name; N3's
    /// existing Done characterization is the paired commit permit.
    /// Falsifying edit: discard calls commitName() and saves "Core".
    @Test func discardingAValidPendingNameNeverCommitsIt() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project])
        let model = rig.model(for: project.id)
        model.nameDraft = "Core"
        try #require(model.hasUnsavedName)
        let savesBefore = rig.projectStore.saveCallCount

        model.discardNameDraft()

        #expect(model.nameDraft == "App")
        #expect(!model.hasUnsavedName)
        #expect(model.generalMessage == nil)
        #expect(rig.projects.record(id: project.id)?.displayName == "App")
        #expect(rig.projectStore.snapshot.projects == [project])
        #expect(rig.projectStore.saveCallCount == savesBefore)
    }

    enum EscapeState: String, CaseIterable, Sendable {
        case nothingPending, validDraft, blankDraft, whitespaceDraft
        case saveFailure, readOnly, deletedProject
    }

    /// N5, SP17. Evaluate the same two Esc paths that the footer selects.
    /// Nothing pending and deleted are unchanged characterizations, green
    /// by design; the pending cases are red through the discard sentinel.
    /// Falsifying edits: discard commits, or finish commits even when no
    /// name is pending (a write, or refusal after deletion/read-only).
    @Test(arguments: EscapeState.allCases)
    func escapeClosesFromEveryStateWithoutWriting(_ state: EscapeState) throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project], projectsReadOnly: state == .readOnly)
        let model = rig.model(for: project.id)
        switch state {
        case .nothingPending:
            try #require(!model.hasUnsavedName)
        case .validDraft:
            model.nameDraft = "Core"
        case .blankDraft:
            model.nameDraft = ""
        case .whitespaceDraft:
            model.nameDraft = "   "
        case .saveFailure:
            rig.projectStore.saveError = StubStoreError("B6 scripted save failure")
            model.nameDraft = "Core"
            try #require(!model.finish())
            try #require(rig.projectStore.saveCallCount == 1)
            try #require(model.generalMessage == ProjectMutationOutcome.saveFailed("B6 scripted save failure").message)
        case .readOnly:
            model.nameDraft = "Core"
            try #require(!model.finish())
            try #require(model.generalMessage == Self.projectReadOnly)
        case .deletedProject:
            model.nameDraft = "Core"
            try #require(rig.projects.remove(id: project.id) == .applied)
            try #require(model.project == nil && !model.hasUnsavedName)
        }
        if state != .nothingPending && state != .deletedProject {
            try #require(model.hasUnsavedName, "premise: Esc selects discard")
        }
        let recordBefore = rig.projects.record(id: project.id)
        let persistedBefore = rig.projectStore.snapshot
        let savesBefore = rig.projectStore.saveCallCount

        let close: Bool
        if model.hasUnsavedName {
            model.discardNameDraft()
            close = true
        } else {
            close = model.finish()
        }

        #expect(close)
        #expect(rig.projects.record(id: project.id) == recordBefore)
        #expect(rig.projectStore.snapshot == persistedBefore)
        #expect(rig.projectStore.saveCallCount == savesBefore)
        if state != .deletedProject {
            #expect(model.nameDraft == "App")
            #expect(!model.hasUnsavedName)
            #expect(model.generalMessage == nil)
        }
    }

    /// N6. Other sections save immediately and survive discarding a name.
    /// An MCP assignment produces a non-nil message before the discard.
    /// Falsifying edit: reset sections to their init snapshots or clear
    /// their messages as part of a "revert everything" discard.
    @Test func discardingTheNamePreservesOtherSectionsAndTheirMessages() throws {
        let i = try IDs()
        let project = ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project], servers: [X.stdio("x", scope: .projects([]), id: i.x)])
        let profile = try requireProfile(rig.display, "Large")
        let model = rig.model(for: project.id)
        model.setDisplayProfile(profile.id)
        try #require(model.addVariable(name: "TOKEN", value: "v", isSecure: false) == nil)
        model.setMCPServer(i.x, assigned: true)
        try #require(model.assignedDisplayProfileID == profile.id)
        try #require(model.variables.map(\.name) == ["TOKEN"])
        try #require(model.mcpMessage == "Added to x.")
        let displayBefore = rig.display.snapshot
        let variablesBefore = rig.environment.variables
        let serversBefore = rig.mcp.servers
        let displayMessageBefore = model.displayMessage
        let mcpMessageBefore = model.mcpMessage
        model.nameDraft = "Core"

        model.discardNameDraft()

        #expect(model.nameDraft == "App")
        #expect(model.generalMessage == nil)
        #expect(model.assignedDisplayProfileID == profile.id)
        #expect(model.variables.map(\.name) == ["TOKEN"])
        #expect(rig.display.snapshot == displayBefore)
        #expect(rig.environment.variables == variablesBefore)
        #expect(rig.mcp.servers == serversBefore)
        #expect(model.displayMessage == displayMessageBefore)
        #expect(model.mcpMessage == mcpMessageBefore)
    }

    /// N6, the display refusal companion. A non-nil display message must
    /// survive discard too; the writable case above supplies its permit.
    /// Falsifying edit: clear displayMessage while discarding the name.
    @Test func discardingTheNamePreservesAnExistingDisplayRefusal() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let rig = Rig(projects: [project], displayReadOnly: true)
        let model = rig.model(for: project.id)
        model.setDisplayProfile(nil)
        try #require(model.displayMessage == Self.displayReadOnly)
        model.nameDraft = "Core"

        model.discardNameDraft()

        #expect(model.nameDraft == "App")
        #expect(model.generalMessage == nil)
        #expect(model.displayMessage == Self.displayReadOnly)
    }

    // MARK: - P1: opening the modal

    /// P1. The modal for A shows A's name, only A's variables (one global
    /// counted, B's excluded), A's display assignment (not B's), and the MCP
    /// rows for A with the workstream name wired through. Production edit
    /// that makes this fail: list variables with `projectId == nil` or any
    /// project's, count B's variable as global, read B's or the global
    /// display assignment, cache the rows from another project, or pass a
    /// `workstreamName` closure that never resolves the name.
    @Test func openingTheModalShowsOnlyThisProjectsSettings() throws {
        let i = try IDs()
        let envStore = FakeEnvironmentVariableStore()
        envStore.seed(EnvironmentVariableRecord(projectId: nil, name: "G", value: "1", isSecure: false))
        envStore.seed(EnvironmentVariableRecord(projectId: i.a, name: "X", value: "2", isSecure: false))
        envStore.seed(EnvironmentVariableRecord(projectId: i.b, name: "Y", value: "3", isSecure: false))
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")],
            environmentStore: envStore
        )
        let ws = try #require(rig.workstreams.createWorkstream(name: "W"), "fixture premise: the workstream was created")
        rig.mcpStore.seed(X.stdio("g", id: i.g))
        rig.mcpStore.seed(X.stdio("x", scope: .project(i.a), id: i.x))
        rig.mcpStore.seed(X.stdio("w", scope: .workstream(ws.id), id: i.w))
        rig.mcp.load()
        let p = try requireProfile(rig.display, "Large")
        let q = try requireProfile(rig.display, "Small")
        try #require(rig.display.setProject(i.a, to: p.id) == nil && rig.display.setProject(i.b, to: q.id) == nil)
        try #require(rig.environment.variables.count == 3 && rig.mcp.servers.count == 3)
        try #require(rig.display.snapshot.projectAssignments[i.a] == p.id && rig.display.snapshot.projectAssignments[i.b] == q.id)

        let model = rig.model(for: i.a)

        #expect(model.projectID == i.a)
        #expect(model.project?.id == i.a)
        #expect(!model.isProjectDeleted)
        #expect(model.nameDraft == "Alpha")
        #expect(!model.hasUnsavedName)
        #expect(model.variables.map(\.name) == ["X"])
        #expect(model.variables.allSatisfy { $0.projectId == i.a })
        #expect(model.globalVariableCount == 1)
        #expect(model.assignedDisplayProfileID == p.id)
        #expect(model.generalMessage == nil && model.displayMessage == nil && model.mcpMessage == nil)
        let rows = model.mcpRows
        #expect(rows.map(\.id) == [i.g, i.x, i.w])
        let xRow = try row(rows, i.x)
        #expect(xRow.isAssigned && xRow.otherProjectCount == 0 && xRow.canToggle)
        let wRow = try row(rows, i.w)
        #expect(wRow.detail == "Workstream: W. Edit it in Settings > MCP Servers.")
    }

    // MARK: - P2: rename

    /// P2. A padded name is trimmed and saved, a pane named "App Terminal"
    /// becomes "Core Terminal" (the existing rule, reached through the
    /// workspace verb), a pane named otherwise keeps its name, and no
    /// message is shown. Production edit that makes this fail: call
    /// `registry.rename` instead of the workspace verb (no pane renamed),
    /// save the untrimmed draft, or report a message on success.
    @Test func renamingThroughTheModalTrimsAndRenamesMatchingPanes() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeWorkspace(projects: [project])
        let workstream = try F.createWorkstream(fixture.workspace, "W")
        F.openWindow(fixture.workspace, hosting: [workstream])
        let terminal = try openRunning(fixture.workspace, project: project, name: "App Terminal", in: workstream)
        let other = try openRunning(fixture.workspace, project: project, name: "Scratch", in: workstream)
        let model = workspaceModel(fixture.workspace, project.id)
        try #require(model.project?.displayName == "App")

        model.nameDraft = "  Core "
        #expect(model.hasUnsavedName)
        #expect(model.commitName())

        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
        #expect(fixture.projectStore.snapshot.projects.map(\.displayName) == ["Core"])
        #expect(terminal.displayName == "Core Terminal")
        #expect(other.displayName == "Scratch")
        #expect(model.generalMessage == nil)
    }

    /// P2 refusal with its permit. A blank draft is refused with the empty
    /// name message and writes nothing; a valid draft afterwards saves and
    /// clears the message. Production edit that makes this fail: save a
    /// blank name, drop the outcome's message, or leave a stale message
    /// after a successful save.
    @Test func aBlankNameIsRefusedWithItsMessageAndAValidOneThenSaves() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeWorkspace(projects: [project])
        let model = workspaceModel(fixture.workspace, project.id)
        let savesBefore = fixture.projectStore.saveCallCount

        model.nameDraft = "   "
        #expect(!model.commitName())
        #expect(model.generalMessage == Self.emptyName)
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "App")
        #expect(fixture.projectStore.saveCallCount == savesBefore)

        model.nameDraft = "Core"
        #expect(model.commitName())
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
        #expect(model.generalMessage == nil)
    }

    /// P2, Done. With nothing pending, Done closes. With a pending valid
    /// draft it commits it first and closes; with a blank draft it stays
    /// open and keeps the refusal. Production edit that makes this fail:
    /// close without committing the draft, close on a refused name, or
    /// refuse to close when nothing is pending.
    @Test func doneCommitsAPendingValidNameAndStaysOpenOnABlankOne() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeWorkspace(projects: [project])

        let untouched = workspaceModel(fixture.workspace, project.id)
        #expect(untouched.finish())
        #expect(untouched.generalMessage == nil)

        let pending = workspaceModel(fixture.workspace, project.id)
        pending.nameDraft = "Core"
        #expect(pending.hasUnsavedName)
        #expect(pending.finish())
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
        #expect(!pending.hasUnsavedName)

        let blank = workspaceModel(fixture.workspace, project.id)
        blank.nameDraft = ""
        #expect(!blank.finish())
        #expect(blank.generalMessage == Self.emptyName)
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
    }

    // MARK: - P3: general read-only

    /// P3, SP6. A read-only project registry refuses the rename and the
    /// folder change with the read-only sentence, writes nothing, and
    /// reports `isGeneralReadOnly`; the writable twin is not read-only and
    /// saves. Production edit that makes this fail: report the flag from
    /// another registry, swallow the outcome's message, or write through.
    @Test func aReadOnlyProjectRegistryRefusesNameAndFolderEdits() throws {
        let i = try IDs()
        let folder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let record = ProjectRecord(id: i.a, folderPath: folder, displayName: "App")
        let readOnly = Rig(projects: [record], projectsReadOnly: true)
        try #require(readOnly.projects.isReadOnly && readOnly.projects.record(id: i.a)?.displayName == "App")

        let model = readOnly.model(for: i.a)
        #expect(model.isGeneralReadOnly)
        model.nameDraft = "Core"
        #expect(!model.commitName())
        #expect(model.generalMessage == Self.projectReadOnly)
        let renamed = readOnly.model(for: i.a)
        renamed.changeFolder(to: newFolder)
        #expect(renamed.generalMessage == Self.projectReadOnly)
        #expect(readOnly.projectStore.saveCallCount == 0)
        #expect(readOnly.projects.record(id: i.a) == record)

        let writable = Rig(projects: [record])
        let twin = writable.model(for: i.a)
        #expect(!twin.isGeneralReadOnly)
        twin.nameDraft = "Core"
        #expect(twin.commitName())
        #expect(writable.projects.record(id: i.a)?.displayName == "Core")
    }

    // MARK: - P4, P34, P35: folder

    /// P4 success. A folder change through the modal moves the project
    /// only: a live pane and a dormant pane keep their folders, and the
    /// earlier refusal message is cleared. Production edit that makes this
    /// fail: call `registry.changeFolder` with the panes re-pointed, ignore
    /// the outcome, or keep a stale message after success.
    @Test func changingTheFolderMovesNoPaneAndClearsTheMessage() throws {
        let oldFolder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: oldFolder, displayName: "App")
        let seeded = FakeWorkstreamStore()
        let seededWorkstream = try seeded.createWorkstream(name: "W")
        let dormantID = PaneID()
        _ = try seeded.insertPane(PaneRecord(id: dormantID, workstreamId: seededWorkstream.id, projectId: project.id, folderPath: oldFolder, displayName: "App", ordinal: 0))
        let fixture = try makeWorkspace(projects: [project], workstreamStore: seeded)
        let dormant = try #require(fixture.workspace.sessionForTesting(id: dormantID), "fixture premise: the seeded row restored")
        try #require(dormant.state == .dormant)
        F.openWindow(fixture.workspace, hosting: [seededWorkstream.id])
        let live = try openRunning(fixture.workspace, project: project, name: "App", in: seededWorkstream.id)
        let model = workspaceModel(fixture.workspace, project.id)

        let missing = F.makeTempDirectory() + "/missing"
        model.changeFolder(to: missing)
        #expect(model.generalMessage == "\(missing) does not exist.")

        model.changeFolder(to: newFolder)

        #expect(fixture.workspace.registry.record(id: project.id)?.folderPath == newFolder)
        #expect(model.project?.folderPath == newFolder)
        #expect(model.generalMessage == nil)
        #expect(live.identity.folderPath == oldFolder)
        #expect(dormant.identity.folderPath == oldFolder)
        #expect(fixture.workstreamStore.panes.map(\.folderPath).allSatisfy { $0 == oldFolder })
    }

    /// P4 refusals. The workspace verb's refusal text reaches
    /// `generalMessage` verbatim, for the worktree-source refusal and a
    /// missing folder, and the folder is unchanged. Production edit that
    /// makes this fail: call `registry.changeFolder` (it has no worktree
    /// guard, so the worktree project moves), or rewrite the message.
    @Test func folderRefusalsPassTheWorkspaceMessageThroughVerbatim() throws {
        let scratch = try StableScratch()
        let worktreeFolder = try scratch.directory("worktree")
        let destination = try scratch.directory("destination")
        let worktreeProject = ProjectRecord(folderPath: worktreeFolder, displayName: "App feature-x")
        let plainFolder = F.makeTempDirectory()
        let plain = ProjectRecord(folderPath: plainFolder, displayName: "Plain")
        let fixture = try makeWorkspace(projects: [worktreeProject, plain])
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: F.makeTempDirectory(), worktreePath: worktreeFolder, branch: "feature-x", state: .active)) != nil, "fixture premise: the active worktree record was stored")

        let worktreeModel = workspaceModel(fixture.workspace, worktreeProject.id)
        worktreeModel.changeFolder(to: destination)
        #expect(worktreeModel.generalMessage == "This project is the worktree for branch feature-x. Move a worktree with git, not here.")
        #expect(fixture.workspace.registry.record(id: worktreeProject.id)?.folderPath == worktreeFolder)

        let plainModel = workspaceModel(fixture.workspace, plain.id)
        let missing = F.makeTempDirectory() + "/missing"
        plainModel.changeFolder(to: missing)
        #expect(plainModel.generalMessage == "\(missing) does not exist.")
        #expect(fixture.workspace.registry.record(id: plain.id)?.folderPath == plainFolder)
    }

    /// P35. A folder another project already uses is refused with the
    /// registry's existing sentence naming that project. Production edit
    /// that makes this fail: drop the outcome's message, or clear the
    /// message before showing it.
    @Test func aFolderAnotherProjectUsesIsRefusedByName() throws {
        let appFolder = F.makeTempDirectory()
        let libFolder = F.makeTempDirectory()
        let app = ProjectRecord(folderPath: appFolder, displayName: "App")
        let lib = ProjectRecord(folderPath: libFolder, displayName: "Lib")
        let fixture = try makeWorkspace(projects: [app, lib])
        let model = workspaceModel(fixture.workspace, app.id)
        model.changeFolder(to: libFolder)
        #expect(model.generalMessage == "That folder is already registered as \u{201C}Lib\u{201D}.")
        #expect(fixture.workspace.registry.record(id: app.id)?.folderPath == appFolder)
    }

    /// P34. A project whose folder is gone reports `isFolderMissing`, its
    /// General section stays editable (the repair path), and pointing it at
    /// a real folder clears the warning; a project with its folder present
    /// is not missing. Production edit that makes this fail: read
    /// availability for another id, disable Change Folder when missing, or
    /// cache the availability at init.
    @Test func aMissingFolderIsReportedAndCanStillBeChanged() throws {
        let gone = F.makeTempDirectory()
        let present = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let lost = ProjectRecord(folderPath: gone, displayName: "Lost")
        let here = ProjectRecord(folderPath: present, displayName: "Here")
        let fixture = try makeWorkspace(projects: [lost, here])
        try FileManager.default.removeItem(atPath: gone)
        fixture.workspace.registry.rescanAvailability()
        try #require(fixture.workspace.registry.availability(for: lost.id) == .missing && fixture.workspace.registry.availability(for: here.id) == .available)

        #expect(!workspaceModel(fixture.workspace, here.id).isFolderMissing)
        let model = workspaceModel(fixture.workspace, lost.id)
        #expect(model.isFolderMissing)
        #expect(!model.isGeneralReadOnly)

        model.changeFolder(to: newFolder)
        #expect(fixture.workspace.registry.record(id: lost.id)?.folderPath == newFolder)
        #expect(!model.isFolderMissing)
        #expect(model.generalMessage == nil)
    }

    // MARK: - P5: display

    /// P5. Choosing a profile assigns it to this project only and fires the
    /// workspace's change hook once (that is what re-fonts open panes
    /// live); choosing the default clears it. Production edit that makes
    /// this fail: call `setGlobal` or another project's id, write twice, or
    /// bypass the registry (no `onDidChange`).
    @Test func settingTheDisplayProfileAssignsClearsAndFiresTheHookOncePerChange() throws {
        let i = try IDs()
        let rig = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")])
        let p = try requireProfile(rig.display, "Large")
        let q = try requireProfile(rig.display, "Small")
        try #require(rig.display.setProject(i.b, to: q.id) == nil)
        try #require(rig.display.setGlobal(q.id) == nil)
        let before = rig.displayChangeCount
        let model = rig.model(for: i.a)
        try #require(rig.display.snapshot.projectAssignments[i.a] == nil)

        model.setDisplayProfile(p.id)
        #expect(rig.display.snapshot.projectAssignments[i.a] == p.id)
        #expect(rig.displayChangeCount == before + 1)
        #expect(model.assignedDisplayProfileID == p.id)
        #expect(model.displayMessage == nil)
        #expect(rig.display.snapshot.projectAssignments[i.b] == q.id)
        #expect(rig.display.snapshot.globalProfileID == q.id)

        model.setDisplayProfile(nil)
        #expect(rig.display.snapshot.projectAssignments[i.a] == nil)
        #expect(rig.displayChangeCount == before + 2)
        #expect(model.assignedDisplayProfileID == nil)
        #expect(model.defaultDisplayProfileLabel == "Use the default (Small)")
        #expect(rig.display.snapshot.projectAssignments[i.b] == q.id)
        #expect(rig.display.snapshot.globalProfileID == q.id)

        // Clearing restores inheritance: later global changes must not
        // leave this project pinned to the global profile at clear time.
        try #require(rig.display.setGlobal(p.id) == nil)
        #expect(rig.display.snapshot.projectAssignments[i.a] == nil)
        #expect(model.assignedDisplayProfileID == nil)
        #expect(model.defaultDisplayProfileLabel == "Use the default (Large)")
        #expect(rig.display.snapshot.projectAssignments[i.b] == q.id)
        #expect(rig.displayChangeCount == before + 3)
    }

    /// P5, the picker's choices and default label. The label names the
    /// global profile when one is set, else the built-in font; the choices
    /// are every profile. Production edit that makes this fail: name this
    /// project's own profile in the default label, omit the built-in
    /// fallback, or filter the choices.
    @Test func theDefaultLabelNamesTheGlobalProfileOrTheBuiltInFont() throws {
        let i = try IDs()
        let rig = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha")])
        let p = try requireProfile(rig.display, "Large")
        let q = try requireProfile(rig.display, "Small")
        let model = rig.model(for: i.a)
        try #require(rig.display.snapshot.globalProfileID == nil)

        #expect(model.defaultDisplayProfileLabel == "Use the default (System Monospaced 12 pt)")
        #expect(model.displayProfileChoices.count == 2)
        #expect(Set(model.displayProfileChoices.map(\.id)) == [p.id, q.id])

        try #require(rig.display.setGlobal(q.id) == nil)
        try #require(rig.display.setProject(i.a, to: p.id) == nil)
        #expect(model.defaultDisplayProfileLabel == "Use the default (Small)")
    }

    /// P5, SP6. A read-only display registry refuses with its sentence and
    /// changes nothing; the writable twin is not read-only. Production edit
    /// that makes this fail: drop the read-only check or its message, or
    /// report the flag from another registry.
    @Test func aReadOnlyDisplayRegistryRefusesWithItsMessage() throws {
        let i = try IDs()
        let store = InMemoryDisplayProfileStore()
        let writable = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha")], displayStore: store)
        let p = try requireProfile(writable.display, "Large")
        #expect(!writable.model(for: i.a).isDisplayReadOnly)

        let readOnly = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha")], displayStore: store, displayReadOnly: true)
        try #require(readOnly.display.isReadOnly && readOnly.display.profiles.map(\.id) == [p.id])
        let snapshot = readOnly.display.snapshot
        let model = readOnly.model(for: i.a)
        #expect(model.isDisplayReadOnly)
        model.setDisplayProfile(p.id)
        #expect(model.displayMessage == Self.displayReadOnly)
        #expect(readOnly.display.snapshot == snapshot)
        #expect(readOnly.displayChangeCount == 0)
    }

    /// P5, profile deleted while the modal is up. The cascade clears the
    /// assignment and the choice disappears on the next read. Production
    /// edit that makes this fail: cache the assignment or the choices at
    /// init, or fall back to a deleted profile's id.
    @Test func deletingTheAssignedProfileClearsTheAssignmentAndTheChoice() throws {
        let i = try IDs()
        let rig = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha")])
        let p = try requireProfile(rig.display, "Large")
        let q = try requireProfile(rig.display, "Small")
        try #require(rig.display.setProject(i.a, to: p.id) == nil)
        let model = rig.model(for: i.a)
        #expect(model.assignedDisplayProfileID == p.id)
        #expect(model.displayProfileChoices.map(\.id).contains(p.id))

        try #require(rig.display.delete(id: p.id) == nil)
        try #require(rig.display.snapshot.projectAssignments[i.a] == nil, "fixture premise: the store cascaded the assignment")

        #expect(model.assignedDisplayProfileID == nil)
        #expect(model.displayProfileChoices.map(\.id) == [q.id])
    }

    // MARK: - P6: environment

    /// P6, SP1. Adds from the modal target this project only: a plain add
    /// creates one record with `projectId == A` and none global, a secure
    /// add writes the Keychain fake once, the list is sorted by name, and a
    /// registry refusal passes through. Production edit that makes this
    /// fail: add with `projectID: nil` or a clamped scope, skip the
    /// registry (no Keychain write), or swallow the refusal.
    @Test func addingAVariableTargetsThisProjectOnly() throws {
        let i = try IDs()
        let envStore = FakeEnvironmentVariableStore()
        let rig = Rig(projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")], environmentStore: envStore)
        let model = rig.model(for: i.a)
        try #require(rig.environment.variables.isEmpty && rig.secure.writeCount == 0)

        #expect(model.addVariable(name: "TOKEN", value: "v", isSecure: false) == nil)
        #expect(rig.environment.variables.count == 1)
        #expect(rig.environment.variables.first?.projectId == i.a)
        #expect(!rig.environment.variables.contains { $0.projectId == nil })
        #expect(rig.secure.writeCount == 0)

        #expect(model.addVariable(name: "API", value: "s", isSecure: true) == nil)
        #expect(rig.secure.writeCount == 1)
        #expect(envStore.insertCount == 2)
        #expect(model.variables.map(\.name) == ["API", "TOKEN"])
        #expect(model.variables.allSatisfy { $0.projectId == i.a })
        #expect(model.globalVariableCount == 0)

        #expect(model.addVariable(name: "1BAD", value: "v", isSecure: false) == .invalidName)
        #expect(model.addVariable(name: "TOKEN", value: "w", isSecure: false) == .duplicateInScope)
        #expect(rig.environment.variables.count == 2)
    }

    // MARK: - P15: MCP read-only (model half)

    /// P15 model half, SP6. A read-only MCP registry shows its status line,
    /// disables every row and writes nothing; a load-failed registry shows
    /// the load failure first; the writable twin shows no status and an
    /// enabled checkbox. Production edit that makes this fail: build rows
    /// with `isReadOnly: false`, omit a status line, or call the verb
    /// without the read-only check.
    @Test func aReadOnlyOrUnloadedMCPRegistryDisablesEveryRowAndWritesNothing() throws {
        let i = try IDs()
        let projects = [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")]
        let server = X.stdio("x", scope: .project(i.b), id: i.x)

        let writable = Rig(projects: projects, servers: [server])
        let twin = writable.model(for: i.a)
        #expect(!twin.isMCPReadOnly)
        #expect(twin.mcpStatusMessages.isEmpty)
        #expect(try row(twin.mcpRows, i.x).canToggle)

        let readOnly = Rig(projects: projects, servers: [server], mcpReadOnly: true)
        try #require(readOnly.mcp.isReadOnly && readOnly.mcp.servers == [server])
        let model = readOnly.model(for: i.a)
        #expect(model.isMCPReadOnly)
        #expect(model.mcpStatusMessages == [Self.mcpReadOnly])
        let rows = model.mcpRows
        #expect(rows.map(\.id) == [i.x])
        #expect(rows.allSatisfy { !$0.canToggle })
        model.setMCPServer(i.x, assigned: true)
        #expect(readOnly.mcpStore.updateCount == 0)
        #expect(readOnly.mcp.servers == [server])
        #expect(model.mcpMessage?.contains(Self.mcpReadOnly) == true)

        let failingStore = FakeMCPServerStore(rows: [server])
        failingStore.loadError = FakeEnvironmentStoreError(operation: "loadAll")
        let failed = Rig(projects: projects, mcpStore: failingStore)
        try #require(failed.mcp.isReadOnly && failed.mcp.loadFailure != nil)
        let unloaded = failed.model(for: i.a)
        #expect(unloaded.isMCPReadOnly)
        #expect(unloaded.mcpStatusMessages == [Self.mcpLoadFailed, Self.mcpReadOnly])
        #expect(unloaded.mcpRows.isEmpty)
    }

    // MARK: - P19, U8: Settings saves while the modal is up

    /// P19 (fixture 6.2). Settings adds A to X `{B}` while the modal is up;
    /// the next row read shows X assigned with one other project.
    /// Production edit that makes this fail: cache `mcpRows` (or the
    /// servers) at init or on first read.
    @Test func aSettingsSaveThatAssignsThisProjectIsReadOnTheNextRowRead() throws {
        let i = try IDs()
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")],
            servers: [X.stdio("x", scope: .project(i.b), id: i.x)]
        )
        let model = rig.model(for: i.a)
        let first = try row(model.mcpRows, i.x)
        #expect(!first.isAssigned && first.otherProjectCount == 1)

        let settings = rig.settingsModel()
        settings.presentEdit(id: i.x)
        let editor = try #require(settings.editor)
        editor.setProjectSelected(i.a, true)
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        try #require(settings.editor == nil && rig.mcp.servers.first?.scope == .projects([i.a, i.b]), "fixture premise: the Settings save committed {A,B}")

        let second = try row(model.mcpRows, i.x)
        #expect(second.isAssigned)
        #expect(second.otherProjectCount == 1)
        #expect(model.mcpMessage == nil)
    }

    /// U8 (Amendment 1 fixture 7.2). Settings unchecks X's only project
    /// while the modal is up; the next row read shows X unassigned and
    /// still checkable. Production edit that makes this fail: cache the
    /// rows, or describe an empty set as assigned or not toggleable. Its
    /// premise also needs Amendment 1 step 8b (the editor accepts an empty
    /// selection).
    @Test func aSettingsSaveThatUnassignsTheLastProjectShowsAsUnassigned() throws {
        let i = try IDs()
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha")],
            servers: [X.stdio("x", scope: .project(i.a), id: i.x)]
        )
        let model = rig.model(for: i.a)
        let first = try row(model.mcpRows, i.x)
        #expect(first.isAssigned && first.otherProjectCount == 0)

        let settings = rig.settingsModel()
        settings.presentEdit(id: i.x)
        let editor = try #require(settings.editor)
        editor.setProjectSelected(i.a, false)
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        try #require(settings.editor == nil && rig.mcp.servers.first?.scope == .projects([]), "fixture premise: the Settings save committed an empty set")

        let second = try row(model.mcpRows, i.x)
        #expect(!second.isAssigned)
        #expect(second.otherProjectCount == 0)
        #expect(second.detail == "No projects assigned")
        #expect(second.canToggle)
    }

    // MARK: - P21: the restart notice

    /// P21 as amended. After a check, an uncheck, and an uncheck of the
    /// last project, the message names the server, says when it is now
    /// assigned to no project, and counts the running panes in THIS
    /// project (the closure answers 2 only for `.projects([A])`). No pane is
    /// restarted (the fixture has none to restart; the closure only
    /// counts). Production edit that makes this fail: count from the
    /// server's new scope (`{A,B}`, `{B}` or `[]` answer 0 here), omit the
    /// unassigned sentence, or write nothing.
    @Test func aMembershipChangeSaysHowManyRunningPanesInThisProjectKeepTheOldSet() throws {
        let i = try IDs()
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")],
            servers: [X.stdio("x", scope: .project(i.b), id: i.x), X.stdio("y", scope: .project(i.a), id: i.y)]
        )
        let a = i.a
        let two: Set<PaneID> = [PaneID(i.pane1), PaneID(i.pane2)]
        rig.affected = { scope in scope == .projects([a]) ? two : [] }
        let model = rig.model(for: i.a)

        model.setMCPServer(i.x, assigned: true)
        #expect(rig.mcp.servers.first(where: { $0.id == i.x })?.scope == .projects([i.a, i.b]))
        #expect(model.mcpMessage == "Added to x. Restart 2 running panes in this project to apply.")

        model.setMCPServer(i.x, assigned: false)
        #expect(rig.mcp.servers.first(where: { $0.id == i.x })?.scope == .projects([i.b]))
        #expect(model.mcpMessage == "Removed from x. Restart 2 running panes in this project to apply.")

        model.setMCPServer(i.y, assigned: false)
        #expect(rig.mcp.servers.first(where: { $0.id == i.y })?.scope == .projects([]))
        #expect(model.mcpMessage == "Removed from y. It is now assigned to no project. Restart 2 running panes in this project to apply.")
        #expect(rig.mcpStore.updateCount == 3)
    }

    /// P21 neighbours. With no affected pane there is no restart sentence
    /// (for the add and the last-project removal); with one the noun is
    /// singular. The singular form is an inference from the plan's "the
    /// Settings `restartMessage` shape", which says "1 running pane".
    /// Production edit that makes this fail: always append the restart
    /// sentence, or pluralise unconditionally.
    @Test func theRestartSentenceIsOmittedForNoPanesAndSingularForOne() throws {
        let i = try IDs()
        let projects = [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")]

        let none = Rig(projects: projects, servers: [X.stdio("x", scope: .project(i.b), id: i.x), X.stdio("y", scope: .project(i.a), id: i.y)])
        let quiet = none.model(for: i.a)
        quiet.setMCPServer(i.x, assigned: true)
        #expect(quiet.mcpMessage == "Added to x.")
        quiet.setMCPServer(i.y, assigned: false)
        #expect(quiet.mcpMessage == "Removed from y. It is now assigned to no project.")

        let a = i.a
        let one = Rig(projects: projects, servers: [X.stdio("x", scope: .project(i.b), id: i.x)])
        let single: Set<PaneID> = [PaneID(i.pane1)]
        one.affected = { scope in scope == .projects([a]) ? single : [] }
        let model = one.model(for: i.a)
        model.setMCPServer(i.x, assigned: true)
        #expect(model.mcpMessage == "Added to x. Restart 1 running pane in this project to apply.")
    }

    /// Step 9's message rule for failures. A server deleted in Settings
    /// reports `"Could not save: <reason>."`; a name conflict reports the
    /// refusal's Settings sentence; neither writes. Production edit that
    /// makes this fail: report success, or show the raw outcome.
    @Test func aRefusedOrFailedMembershipChangeSaysWhyAndWritesNothing() throws {
        let i = try IDs()
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")],
            servers: [X.stdio("x", scope: .project(i.b), id: i.x), X.stdio("x", scope: .project(i.a), id: i.y), X.stdio("gone", scope: .project(i.b), id: i.w)]
        )
        let model = rig.model(for: i.a)
        try #require(rig.mcp.remove(id: i.w) == .saved(X.stdio("gone", scope: .project(i.b), id: i.w)))

        model.setMCPServer(i.w, assigned: true)
        #expect(model.mcpMessage == "Could not save: this server no longer exists.")

        model.setMCPServer(i.x, assigned: true)
        #expect(model.mcpMessage?.contains("A server with this name already exists in this scope.") == true)
        #expect(rig.mcpStore.updateCount == 0)
        #expect(rig.mcp.servers.first(where: { $0.id == i.x })?.scope == .projects([i.b]))
    }

    // MARK: - P24: project deleted while the modal is up

    /// P24, SP1 (fixture 6.4). A deleted project's modal refuses every
    /// verb with its literal and never widens to global: no environment
    /// record is added at all (none global, none for A), no Keychain
    /// write, no display assignment, no MCP write, no rename. The twin for
    /// B proves the verbs work on a live project. Production edit that
    /// makes this fail: resolve the scope `clampedScope`-style so a deleted
    /// project becomes `nil` (a global variable appears), or call the
    /// registries without the liveness check (a record for A appears).
    @Test func aDeletedProjectRefusesEveryVerbAndNeverWidensToGlobal() throws {
        let i = try IDs()
        let rig = Rig(
            projects: [ProjectRecord(id: i.a, folderPath: F.makeTempDirectory(), displayName: "Alpha"), ProjectRecord(id: i.b, folderPath: F.makeTempDirectory(), displayName: "Beta")],
            environmentStore: InMemoryEnvironmentVariableStore(),
            servers: [X.stdio("x", scope: .project(i.b), id: i.x)]
        )
        let p = try requireProfile(rig.display, "Large")
        let model = rig.model(for: i.a)
        let folderModel = rig.model(for: i.a)
        let twin = rig.model(for: i.b)
        try #require(model.project?.id == i.a && !model.isProjectDeleted)

        try #require(rig.projects.remove(id: i.a) == .applied)
        try #require(model.project == nil && model.isProjectDeleted, "premise: the modal sees the deletion")
        let displayBefore = rig.display.snapshot
        let changesBefore = rig.displayChangeCount

        #expect(model.addVariable(name: "TOKEN", value: "v", isSecure: false) == .saveFailed(Self.envProjectGone))
        #expect(model.addVariable(name: "SECRET", value: "s", isSecure: true) == .saveFailed(Self.envProjectGone))
        #expect(rig.environment.variables.isEmpty)
        #expect(!rig.environment.variables.contains { $0.projectId == nil || $0.projectId == i.a })
        #expect(rig.secure.writeCount == 0)

        model.setDisplayProfile(p.id)
        #expect(model.displayMessage == Self.projectGone)
        #expect(rig.display.snapshot == displayBefore)
        #expect(rig.displayChangeCount == changesBefore)

        model.setMCPServer(i.x, assigned: true)
        #expect(model.mcpMessage == Self.projectGone)
        #expect(rig.mcpStore.updateCount == 0)

        model.nameDraft = "Core"
        #expect(!model.commitName())
        #expect(model.generalMessage == Self.projectGone)
        folderModel.changeFolder(to: F.makeTempDirectory())
        #expect(folderModel.generalMessage == Self.projectGone)
        #expect(rig.projects.projects.map(\.id) == [i.b])

        #expect(twin.addVariable(name: "TOKEN", value: "v", isSecure: false) == nil)
        #expect(rig.environment.variables.map(\.projectId) == [i.b])
    }
}
