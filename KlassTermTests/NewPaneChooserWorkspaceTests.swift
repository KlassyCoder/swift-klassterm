import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// Pins the chooser verbs on the plain "New Pane..." path: a window whose
/// New Pane sheet was presented with no chooser target. Since the sheet now
/// opens every pane through these verbs, an untargeted window must seed the
/// workstream default, carry the MCP draft, and refuse exactly what the
/// targeted path refuses (a workstream hosted elsewhere, a missing folder,
/// a stale draft).
///
/// Every window here is presented through
/// `presentProjectChooserInFrontWindow(target: nil)`, the menu's own entry,
/// after a stale target was set, so each test also proves the plain path
/// clears it.
@MainActor
@Suite("New Pane chooser workspace verbs on an untargeted window")
struct NewPaneChooserWorkspaceTests {
    private typealias W = PerWindowWorkspaceFixture

    private func requireOpened(_ result: Result<PaneID, PaneMCPSelectionError>) throws -> PaneID {
        try #require(try? result.get(), "Chooser Open must succeed: \(result)")
    }

    private func open(
        _ project: ProjectRecord,
        in workstream: WorkstreamID,
        window: WindowID,
        workspace: PaneWorkspace,
        cli: CLIKind = .claude,
        draft: SessionMCPSelectionDraft = .init()
    ) -> Result<PaneID, PaneMCPSelectionError> {
        workspace.openPaneFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath,
            workstreamID: workstream, cli: cli, draft: draft, inWindow: window
        )
    }

    /// Opens a key window hosting `workstreams` and presents its chooser the
    /// way the menu's "New Pane..." does. Premise: the presentation has no
    /// target, although one was set first.
    private func plainChooserWindow(_ workspace: PaneWorkspace, hosting workstreams: [WorkstreamID]) throws -> WindowID {
        let window = W.openWindow(workspace, hosting: workstreams, key: true)
        workspace.setProjectChooserTarget(inWindow: window, to: workstreams.first)
        workspace.presentProjectChooserInFrontWindow(target: nil)
        try #require(workspace.commandTargetWindowID == window, "premise: the new key window is the command target")
        try #require(workspace.presentation(inWindow: window).isProjectChooserPresented, "premise: the chooser is presented")
        try #require(
            workspace.presentation(inWindow: window).projectChooserTargetWorkstreamID == nil,
            "premise: the plain path presents with no chooser target"
        )
        return window
    }

    /// Row W1 (plan B7). Production edit that makes this fail: keep the
    /// `projectChooserTargetWorkstreamID != nil` clause in
    /// `isChooserWorkstream` (the plain path seeds nothing), or drop the
    /// hosting check (a workstream hosted by another window seeds here).
    @Test func untargetedWindowSeedsTheWorkstreamDefault() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Default")
        let hosted = try W.createWorkstream(workspace, "Hosted")
        let noDefault = try W.createWorkstream(workspace, "No default")
        let elsewhere = try W.createWorkstream(workspace, "Elsewhere")
        W.openWindow(workspace, hosting: [elsewhere])
        let window = try plainChooserWindow(workspace, hosting: [hosted, noDefault])
        try #require(workspace.workstreams.setDefaultProject(id: hosted, projectID: project.id))
        try #require(workspace.workstreams.setDefaultProject(id: elsewhere, projectID: project.id))
        try #require(workspace.windows.window(hosting: elsewhere) != window, "premise: Elsewhere is hosted by another window")

        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: hosted, inWindow: window) == project.id)
        #expect(workspace.canOpenProjectFromWorkstreamChooser(projectID: project.id, workstreamID: hosted, inWindow: window))
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: noDefault, inWindow: window) == nil)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: elsewhere, inWindow: window) == nil)
    }

    /// Row W2 (plan B2, safety property S6). The draft edited in the sheet
    /// reaches the pane's persisted selection on the plain path.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream` (Open returns `.staleWorkstream`), or have
    /// `openPaneFromWorkstreamChooser` persist the default selection
    /// instead of `draft.selection`.
    @Test func untargetedOpenCarriesTheEditedDraft() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Carries")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])
        let server = MCPFixture.stdio("fixture", scope: .projects([]), command: "/fixture")
        try fixture.addDefinitions([server])

        let choices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        let choice = try #require(choices.first { $0.id == server.id }, "premise: the server is offered")
        try #require(choice.isEligible, "premise: the server is selectable")
        var draft = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)
        draft.setSelected(true, choice: choice)
        try #require(draft.selection == .explicit([server.id]), "premise: the edit checked the server")

        let paneID = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: draft))
        let disk = try #require(try fixture.persistedPanes().first { $0.id == paneID })
        #expect(disk.projectId == project.id && disk.workstreamId == workstream)
        #expect(try GRDBWorkstreamStore(queue: fixture.queue).readMCPSelection(paneID: paneID) == .explicit([server.id]))
        #expect(try fixture.rawLinks(paneID) == [server.id.uuidString.lowercased()])
    }

    /// Row W3 (R35, plan B8; safety property S5). An untouched plain Open
    /// persists what the plain path persisted before this change: an
    /// explicit empty selection for a conversation CLI, inherited for
    /// Terminal.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream`, pass `draft.selection` for a Terminal pane,
    /// or change `chooserMCPSelectionDraft` to return the inherited set.
    @Test func untargetedUntouchedOpenPersistsTodaysDefaults() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Defaults")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])
        let untouched = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)

        let claudeID = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: untouched))
        let codexID = try requireOpened(
            open(project, in: workstream, window: window, workspace: workspace, cli: .codex, draft: untouched)
        )
        let shellID = try requireOpened(
            open(project, in: workstream, window: window, workspace: workspace, cli: .shell, draft: untouched)
        )
        let disk = GRDBWorkstreamStore(queue: fixture.queue)
        #expect(try disk.readMCPSelection(paneID: claudeID) == .explicit([]))
        #expect(try disk.readMCPSelection(paneID: codexID) == .explicit([]))
        #expect(try disk.readMCPSelection(paneID: shellID) == .inherited)
        #expect(try fixture.rawLinks(claudeID).isEmpty)
        #expect(try fixture.rawLinks(shellID).isEmpty)
    }

    /// Row W4 (R2, Q3; safety property S6). A workstream moved to another
    /// window while the plain sheet is open is refused, with nothing
    /// persisted; the window that now hosts it may open into it.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream` (the first open is refused), or drop its
    /// `windows.window(hosting:) == windowID` clause (the moved workstream
    /// still opens from the old window).
    @Test func untargetedOpenRefusesAWorkstreamHostedElsewhere() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Moved")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])
        let destination = W.openWindow(workspace, hosting: [])
        workspace.setProjectChooserPresented(inWindow: destination, to: true)
        try #require(workspace.workstreams.setDefaultProject(id: workstream, projectID: project.id))

        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == project.id)
        _ = try requireOpened(open(project, in: workstream, window: window, workspace: workspace))

        workspace.windows.host(workstream: workstream, in: destination)
        try #require(workspace.windows.window(hosting: workstream) == destination, "premise: the workstream moved")
        let before = try fixture.persistedPanes()

        #expect(open(project, in: workstream, window: window, workspace: workspace) == .failure(.staleWorkstream))
        #expect(try fixture.persistedPanes() == before)
        #expect(!workspace.canOpenProjectFromWorkstreamChooser(projectID: project.id, workstreamID: workstream, inWindow: window))
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == nil)

        let movedID = try requireOpened(open(project, in: workstream, window: destination, workspace: workspace))
        #expect(try fixture.persistedPanes().first { $0.id == movedID }?.workstreamId == workstream)
    }

    /// Row W5 (R17, Q3; safety property S6). A project whose folder is gone
    /// is refused on the plain path, while another project still opens.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream` (the permit is refused), or drop the
    /// `folderExists` guard from `workstreamChooserProject`.
    @Test func untargetedOpenRefusesAMissingFolder() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let available = try fixture.registerProject("Remains")
        let missing = try fixture.registerProject("Disappears")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])

        #expect(workspace.canOpenProjectFromWorkstreamChooser(projectID: missing.id, workstreamID: workstream, inWindow: window))
        #expect(workspace.canOpenProjectFromWorkstreamChooser(projectID: available.id, workstreamID: workstream, inWindow: window))
        _ = try requireOpened(open(available, in: workstream, window: window, workspace: workspace))

        try FileManager.default.removeItem(atPath: missing.folderPath)
        try #require(!FileManager.default.fileExists(atPath: missing.folderPath), "premise: the folder is gone")
        let before = try fixture.persistedPanes()

        #expect(!workspace.canOpenProjectFromWorkstreamChooser(projectID: missing.id, workstreamID: workstream, inWindow: window))
        #expect(open(missing, in: workstream, window: window, workspace: workspace) == .failure(.missingFolder))
        #expect(try fixture.persistedPanes() == before)
    }

    /// Row W6 (Q3). API Chat on the plain path opens through the chooser
    /// verb, and now also requires the project's folder to exist.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream` (the chat open is refused), or route
    /// `openAPIChatFromWorkstreamChooser` around `workstreamChooserProject`
    /// (the missing folder opens).
    @Test func untargetedAPIChatOpensThroughTheChooserVerb() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Chat")
        let missing = try fixture.registerProject("Chat folder gone")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])
        let provider = AIProviderRecord(
            name: "Fixture", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "local-model"
        )
        try GRDBAIProviderStore(queue: fixture.queue).insert(provider)
        workspace.aiProviders.load()
        try #require(workspace.canOpenAPIChatPane(providerID: provider.id, model: "local-model", systemPrompt: nil))

        let chat = workspace.openAPIChatFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            providerID: provider.id, model: "local-model", systemPrompt: nil, inWindow: window
        )
        let chatID = try requireOpened(chat)
        #expect(workspace.apiChatPanes[chatID] != nil)
        let record = try #require(try fixture.persistedPanes().first { $0.id == chatID })
        #expect(record.kind == .apiChat && record.workstreamId == workstream)

        try FileManager.default.removeItem(atPath: missing.folderPath)
        try #require(!FileManager.default.fileExists(atPath: missing.folderPath), "premise: the folder is gone")
        let refused = workspace.openAPIChatFromWorkstreamChooser(
            projectID: missing.id, expectedFolderPath: missing.folderPath, workstreamID: workstream,
            providerID: provider.id, model: "local-model", systemPrompt: nil, inWindow: window
        )
        #expect(refused == .failure(.missingFolder))
    }

    /// Row W7 (R18; safety property S6). A draft whose inherited baseline
    /// changed while the plain sheet was open is refused; the refreshed
    /// draft opens and persists its explicit server.
    ///
    /// Production edit that makes this fail: keep the target clause in
    /// `isChooserWorkstream` (the positive control is refused), or skip
    /// `validateMCPSelectionDraft` on the plain path (the stale draft
    /// opens).
    @Test func untargetedStaleInheritedDraftRefusesThenRefreshedOpens() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Inherited")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = try plainChooserWindow(workspace, hosting: [workstream])
        let oldWinner = MCPFixture.stdio("winner", command: "/old")
        let choice = MCPFixture.stdio("choice", scope: .projects([]), command: "/choice")
        try fixture.addDefinitions([oldWinner, choice])
        func draft(baseline: UUID) -> SessionMCPSelectionDraft {
            SessionMCPSelectionDraft(
                selection: .explicit([choice.id]), inheritedBaseline: [baseline],
                selectedDefinitions: [.init(id: choice.id, name: "choice", scope: choice.scope,
                                            scopeLabel: "no projects assigned", isEligible: true,
                                            updatedAt: choice.updatedAt)]
            )
        }

        let firstID = try requireOpened(
            open(project, in: workstream, window: window, workspace: workspace, draft: draft(baseline: oldWinner.id))
        )
        #expect(try fixture.rawLinks(firstID) == [choice.id.uuidString.lowercased()])

        let newer = MCPFixture.stdio("winner", scope: .workstream(workstream), command: "/nearer")
        try fixture.addDefinitions([newer])
        try #require(newer.id != oldWinner.id && newer.name == oldWinner.name, "premise: the nearer server shadows the old one")
        let before = try fixture.persistedPanes()

        #expect(
            open(project, in: workstream, window: window, workspace: workspace, draft: draft(baseline: oldWinner.id))
                == .failure(.staleDraft)
        )
        #expect(try fixture.persistedPanes() == before)

        let refreshedID = try requireOpened(
            open(project, in: workstream, window: window, workspace: workspace, draft: draft(baseline: newer.id))
        )
        #expect(try fixture.rawLinks(refreshedID) == [choice.id.uuidString.lowercased()])
    }

    /// Row W8 (R19, R50, R51, R52; Amendment 3, finding 14). Whether the
    /// New Pane sheet has any MCP server to offer is a catalog fact,
    /// independent of the project, and agrees with the chooser's own
    /// choices: false with no definitions, still false with only a disabled
    /// one (ineligible servers do not count), true once an enabled one
    /// exists (for both projects, whose choices are that one server), and
    /// false again when the catalog fails to load.
    ///
    /// Production edit that makes this fail: drop the
    /// `MCPServerResolution.isEligible` filter from
    /// `chooserMCPCatalogHasChoices()` (step 2 turns true), drop its
    /// `sessionMCPCatalogIsUnavailable()` check (step 4 turns true), or
    /// return a constant.
    @Test func chooserCatalogHasChoicesIsProjectIndependentAndMatchesTheChoices() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let p = try fixture.registerProject("P")
        let q = try fixture.registerProject("Q")
        let w = try W.createWorkstream(workspace, "W")
        try #require(p.id != q.id, "premise: two distinct projects")

        // Step 1: no definitions.
        try #require(workspace.mcpServers.servers.isEmpty, "premise: the catalog starts empty")
        #expect(workspace.chooserMCPCatalogHasChoices() == false)
        #expect(workspace.chooserMCPServerChoices(projectID: p.id, workstreamID: w).isEmpty)

        // Step 2: one disabled definition only.
        try fixture.addDefinitions([MCPFixture.stdio("off", isEnabled: false)])
        try #require(workspace.mcpServers.servers.count == 1, "premise: the disabled definition was loaded")
        #expect(workspace.chooserMCPCatalogHasChoices() == false)
        #expect(workspace.chooserMCPServerChoices(projectID: p.id, workstreamID: w).isEmpty)

        // Step 3: an enabled definition.
        try fixture.addDefinitions([MCPFixture.stdio("on")])
        #expect(workspace.chooserMCPCatalogHasChoices() == true)
        #expect(workspace.chooserMCPServerChoices(projectID: p.id, workstreamID: w).map(\.name) == ["on"])
        #expect(workspace.chooserMCPServerChoices(projectID: q.id, workstreamID: w).map(\.name) == ["on"])

        // Step 4: the catalog fails to load.
        fixture.catalog.loadError = CocoaError(.fileReadUnknown)
        workspace.mcpServers.load()
        try #require(workspace.sessionMCPCatalogIsUnavailable(), "premise: the catalog is unavailable")
        #expect(workspace.chooserMCPCatalogHasChoices() == false)
        #expect(workspace.chooserMCPServerChoices(projectID: p.id, workstreamID: w).isEmpty)
    }
}
