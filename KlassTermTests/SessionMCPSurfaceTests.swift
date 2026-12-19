import Foundation
import GRDB
import Testing
@testable import KlassTerm

@MainActor
@Suite("Sidebar workstream chooser and session MCP surfaces")
struct SessionMCPSurfaceTests {
    private typealias W = PerWindowWorkspaceFixture
    private typealias S = AIProviderSettingsSourceScanTests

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

    /// B1. Seed the first project instead of the designated project, carry
    /// the previous workstream's seed across reselection, or ignore the
    /// originating window. An untargeted window (the plain "New Pane..."
    /// path) seeds the default of a workstream it hosts, and still never
    /// one hosted by another window: restore the chooser-target clause in
    /// `isChooserWorkstream` and the `differentWindow` seed goes nil.
    @Test func targetedChooserSeedsRegisteredDefaultsAndOpensTheDisplayedProject() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let first = try fixture.registerProject("First registry project")
        let second = try fixture.registerProject("Default for the selected workstream")
        let selected = try W.createWorkstream(workspace, "Selected")
        let another = try W.createWorkstream(workspace, "Another")
        let noDefault = try W.createWorkstream(workspace, "No default")
        let differentWindow = try W.createWorkstream(workspace, "Different window")
        let origin = W.openWindow(workspace, hosting: [selected, another, noDefault], key: true)
        let untargeted = W.openWindow(workspace, hosting: [differentWindow])
        workspace.setProjectChooserTarget(inWindow: origin, to: selected)
        workspace.setProjectChooserPresented(inWindow: origin, to: true)
        workspace.setProjectChooserPresented(inWindow: untargeted, to: true)
        try #require(workspace.registry.projects.first?.id == first.id && first.id != second.id)
        try #require(workspace.workstreams.setDefaultProject(id: selected, projectID: second.id))
        try #require(workspace.workstreams.setDefaultProject(id: another, projectID: first.id))
        try #require(workspace.workstreams.setDefaultProject(id: differentWindow, projectID: second.id))
        try #require(workspace.presentation(inWindow: origin).projectChooserTargetWorkstreamID == selected)
        try #require(workspace.presentation(inWindow: untargeted).projectChooserTargetWorkstreamID == nil)

        let displayed = workspace.defaultProjectForWorkstreamChooser(workstreamID: selected, inWindow: origin)
        #expect(displayed == second.id)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: another, inWindow: origin) == first.id)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: noDefault, inWindow: origin) == nil)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: selected, inWindow: untargeted) == nil)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: differentWindow, inWindow: untargeted) == second.id)
        #expect(workspace.canOpenProjectFromWorkstreamChooser(projectID: second.id, workstreamID: selected, inWindow: origin))

        let resolved = try #require(workspace.registry.projects.first { $0.id == displayed })
        let paneID = try requireOpened(open(resolved, in: selected, window: origin, workspace: workspace))
        let persisted = try #require(try fixture.persistedPanes().first { $0.id == paneID })
        #expect(persisted.projectId == second.id && persisted.folderPath == second.folderPath)
        #expect(persisted.workstreamId == selected)
        #expect(workspace.panes.first { $0.id == paneID }?.state == .running)
    }

    /// B1/B2. Leave Open enabled for a missing directory since its badge
    /// is stale. A still registered default remains seeded until deleted.
    @Test func missingDefaultStaysSelectedButMustBeReplacedBeforeOpen() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let missing = try fixture.registerProject("Disappears")
        let available = try fixture.registerProject("Remains")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        try #require(workspace.workstreams.setDefaultProject(id: workstream, projectID: missing.id))
        workspace.registry.rescanAvailability()
        try #require(workspace.registry.availability(for: missing.id) == .available)
        try FileManager.default.removeItem(atPath: missing.folderPath)
        try #require(workspace.registry.availability(for: missing.id) == .available)
        try #require(!FileManager.default.fileExists(atPath: missing.folderPath))

        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == missing.id)
        #expect(!workspace.canOpenProjectFromWorkstreamChooser(projectID: missing.id, workstreamID: workstream, inWindow: window))
        #expect(open(missing, in: workstream, window: window, workspace: workspace) == .failure(.missingFolder))
        #expect(try fixture.persistedPanes().isEmpty)
        workspace.registry.rescanAvailability()
        try #require(workspace.registry.availability(for: missing.id) == .missing)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == missing.id)
        try #require(workspace.deleteProject(id: missing.id) == .applied)
        try #require(workspace.registry.record(id: missing.id) == nil)
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == nil)
        #expect(workspace.canOpenProjectFromWorkstreamChooser(projectID: available.id, workstreamID: workstream, inWindow: window))
        let paneID = try requireOpened(open(available, in: workstream, window: window, workspace: workspace))
        #expect(try fixture.persistedPanes().first { $0.id == paneID }?.projectId == available.id)
    }

    private enum StaleContext: CaseIterable {
        case repointedProject, deletedProject, movedWorkstream, deletedWorkstream, changedDefinition, changedInheritedWinner

        var failure: PaneMCPSelectionError {
            switch self {
            case .repointedProject, .deletedProject: .staleProject
            case .movedWorkstream, .deletedWorkstream: .staleWorkstream
            case .changedDefinition, .changedInheritedWinner: .staleDraft
            }
        }
    }

    /// B2. Persist with a dead project path, fall back to a different
    /// hosting window, or accept a stale definition or inherited winner.
    @Test(arguments: StaleContext.allCases)
    private func staleChooserContextRefusesUntilExplicitReselection(arm: StaleContext) throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Original")
        let fallback = try fixture.registerProject("Explicit replacement")
        let target = try W.createWorkstream(workspace, "Original")
        let alternate = try W.createWorkstream(workspace, "Explicit replacement")
        let origin = W.openWindow(workspace, hosting: [target, alternate], key: true)
        let destination = W.openWindow(workspace, hosting: [])
        workspace.setProjectChooserTarget(inWindow: origin, to: target)
        workspace.setProjectChooserPresented(inWindow: origin, to: true)
        try #require(workspace.windows.window(hosting: target) == origin)

        let oldWinner = MCPFixture.stdio("winner", command: "/old")
        var choice = MCPFixture.stdio("choice", scope: .projects([]), command: "/choice")
        try fixture.addDefinitions([oldWinner, choice])
        let draft = SessionMCPSelectionDraft(
            selection: .explicit([choice.id]), inheritedBaseline: [oldWinner.id],
            selectedDefinitions: [.init(id: choice.id, name: "choice", scope: choice.scope, scopeLabel: "no projects assigned", isEligible: true, updatedAt: choice.updatedAt)]
        )
        let before = try fixture.persistedPanes()
        try #require(before.isEmpty)

        var nextProject = project
        var nextWorkstream = target
        var nextWinner = oldWinner.id
        switch arm {
        case .repointedProject:
            let moved = W.makeTempDirectory()
            try #require(workspace.changeProjectFolder(id: project.id, to: moved) == .applied)
            nextProject = try #require(workspace.registry.record(id: project.id))
            try #require(nextProject.folderPath != project.folderPath)
        case .deletedProject:
            try #require(workspace.deleteProject(id: project.id) == .applied)
            try #require(workspace.registry.record(id: project.id) == nil)
            nextProject = fallback
        case .movedWorkstream:
            workspace.windows.host(workstream: target, in: destination)
            try #require(workspace.windows.window(hosting: target) == destination)
            nextWorkstream = alternate
        case .deletedWorkstream:
            workspace.deleteWorkstream(id: target)
            try #require(!workspace.workstreams.workstreams.contains { $0.id == target })
            nextWorkstream = alternate
        case .changedDefinition:
            choice.name = "renamed"
            choice.updatedAt = choice.updatedAt.addingTimeInterval(60)
            try GRDBMCPServerStore(queue: fixture.queue).update(choice, tombstoning: [], checkpointWAL: false)
            try fixture.catalog.update(choice, tombstoning: [], checkpointWAL: false)
            workspace.mcpServers.load()
            try #require(workspace.mcpServers.servers.first { $0.id == choice.id }?.name == "renamed")
        case .changedInheritedWinner:
            let newer = MCPFixture.stdio("winner", scope: .workstream(target), command: "/nearer")
            try fixture.addDefinitions([newer])
            try #require(newer.id != oldWinner.id && newer.name == oldWinner.name)
            nextWinner = newer.id
        }

        #expect(open(project, in: target, window: origin, workspace: workspace, draft: draft) == .failure(arm.failure))
        #expect(try fixture.persistedPanes() == before)
        #expect(workspace.panes.isEmpty)
        let refreshed = SessionMCPSelectionDraft(
            selection: .explicit([choice.id]), inheritedBaseline: [nextWinner],
            selectedDefinitions: [.init(id: choice.id, name: choice.name, scope: choice.scope, scopeLabel: "no projects assigned", isEligible: true, updatedAt: choice.updatedAt)]
        )
        let permit = open(nextProject, in: nextWorkstream, window: origin, workspace: workspace, draft: refreshed)
        let paneID = try requireOpened(permit)
        let disk = try #require(try fixture.persistedPanes().first { $0.id == paneID })
        #expect(disk.projectId == nextProject.id && disk.folderPath == nextProject.folderPath)
        #expect(disk.workstreamId == nextWorkstream)
        #expect(try fixture.rawLinks(paneID) == [choice.id.uuidString.lowercased()])
        let running = try #require(workspace.panes.first { $0.id == paneID })
        #expect(try W.port(for: running).startedRequests.count == 1)
    }

    /// B2. Comparing the selected definition's revision alone misses a
    /// project deletion that changes its scope. Comparing display text
    /// would incorrectly reject a later project rename.
    @Test func deletingOneProjectMakesTheSurvivingServerPreviewStale() throws {
        let fixture = try SessionMCPWorkspaceFixture(useDatabaseCatalog: true)
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Open here")
        let removed = try fixture.registerProject("Another assigned project")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)

        let shared = MCPFixture.stdio("shared", scope: .projects([project.id, removed.id]), command: "/shared")
        let global = MCPFixture.stdio("global", command: "/global")
        let catalog = GRDBMCPServerStore(queue: fixture.queue)
        try catalog.insert(shared)
        try catalog.insert(global)
        workspace.mcpServers.load()
        let storedID = shared.id.uuidString.lowercased()
        let baseline = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .inherited)
        let baselineTarget = try workspace.beginSessionMCPEdit(paneID: baseline.id, inWindow: window).get()

        func selectingOnlyShared() throws -> SessionMCPSelectionDraft {
            var draft = workspace.sessionMCPInheritedDraft(for: baselineTarget)
            try #require(draft.inheritedBaseline == [shared.id, global.id])
            let globalChoice = try #require(draft.selectedDefinitions.first { $0.id == global.id })
            draft.setSelected(false, choice: globalChoice)
            try #require(draft.selection == .explicit([shared.id]))
            return draft
        }

        let staleDraft = try selectingOnlyShared()
        let priorPreview = try #require(staleDraft.selectedDefinitions.first)
        let initial = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: staleDraft))
        try #require(try fixture.rawLinks(initial) == [storedID])

        try #require(workspace.deleteProject(id: removed.id) == .applied)
        try #require(workspace.registry.record(id: removed.id) == nil)
        let surviving = try #require(try catalog.loadAll().first { $0.id == shared.id })
        try #require(surviving.scope == .projects([project.id]) && surviving.updatedAt == priorPreview.updatedAt)
        try #require(workspace.mcpServers.servers.first { $0.id == shared.id } == surviving)
        try #require(try fixture.rawLinks(initial) == [storedID])
        let beforeAttempt = try fixture.persistedPanes()
        try #require(Set(beforeAttempt.map(\.id)) == [baseline.id, initial])

        #expect(open(project, in: workstream, window: window, workspace: workspace, draft: staleDraft) == .failure(.staleDraft))
        #expect(try fixture.persistedPanes() == beforeAttempt)
        #expect(Set(workspace.panes.map(\.id)) == [baseline.id, initial])

        let refreshed = try selectingOnlyShared()
        let refreshedPreview = try #require(refreshed.selectedDefinitions.first)
        try #require(refreshedPreview.scopeLabel != priorPreview.scopeLabel)
        try #require(workspace.renameProject(id: project.id, to: "Renamed project") == .applied)
        let renamedProject = try #require(workspace.registry.record(id: project.id))
        let renamedChoice = try #require(workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
            .first { $0.id == shared.id })
        try #require(renamedChoice.scopeLabel != refreshedPreview.scopeLabel)
        try #require(try catalog.loadAll().first { $0.id == shared.id } == surviving)

        let opened = try requireOpened(open(renamedProject, in: workstream, window: window, workspace: workspace, draft: refreshed))
        #expect(try fixture.rawLinks(opened) == [storedID])
        #expect(try fixture.rawLinks(initial) == [storedID])
        let pane = try #require(workspace.panes.first { $0.id == opened })
        let port = try W.port(for: pane)
        #expect(pane.state == .running && port.startedRequests.count == 1)
    }

    /// A4. Use a different chooser project for the inherited preview, suppress
    /// that opt-in, or infer inheritance from manually matching all winners.
    @Test func chooserDistinguishesExplicitMatchesFromDeliberateInheritance() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let first = try fixture.registerProject("Initial project")
        let displayed = try fixture.registerProject("Displayed project")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        try #require(workspace.workstreams.setDefaultProject(id: workstream, projectID: first.id))
        try #require(workspace.defaultProjectForWorkstreamChooser(workstreamID: workstream, inWindow: window) == first.id)
        let firstTool = MCPFixture.stdio("first", scope: .project(first.id), command: "/fixture/first")
        let displayedTool = MCPFixture.stdio("displayed", scope: .project(displayed.id), command: "/fixture/displayed")
        try fixture.addDefinitions([firstTool, displayedTool])
        let choices = workspace.chooserMCPServerChoices(projectID: displayed.id, workstreamID: workstream)
        let choice = try #require(choices.first { $0.id == displayedTool.id && $0.isEligible })
        try #require(choices.contains { $0.id == firstTool.id })

        let inherited = workspace.chooserMCPInheritedDraft(projectID: displayed.id, workstreamID: workstream)
        #expect(inherited.selection == .inherited)
        #expect(inherited.inheritedBaseline == [displayedTool.id])
        #expect(inherited.checkedIDs == [displayedTool.id])
        let disk = GRDBWorkstreamStore(queue: fixture.queue)
        let inheritedResult = open(displayed, in: workstream, window: window, workspace: workspace, draft: inherited)
        switch inheritedResult {
        case .success(let inheritedID):
            #expect(try disk.readMCPSelection(paneID: inheritedID) == .inherited)
            #expect(try fixture.persistedPanes().first { $0.id == inheritedID }?.projectId == displayed.id)
        case .failure(let failure):
            Issue.record("Deliberate inheritance should open the displayed project: \(failure)")
        }

        var chosen = workspace.chooserMCPSelectionDraft(projectID: displayed.id, workstreamID: workstream)
        // Both implementations can uncheck then select the visible definition.
        // A redeployed automatic-inheritance policy still collapses this edit.
        chosen.setSelected(false, choice: choice)
        chosen.setSelected(true, choice: choice)
        #expect(chosen.selection == .explicit([displayedTool.id]))
        let selectedID = try requireOpened(open(displayed, in: workstream, window: window, workspace: workspace, draft: chosen))
        #expect(try disk.readMCPSelection(paneID: selectedID) == .explicit([displayedTool.id]))
        #expect(try fixture.rawLinks(selectedID) == [displayedTool.id.uuidString.lowercased()])
        let selectedPane = try #require(workspace.panes.first { $0.id == selectedID })
        try #require(try W.port(for: selectedPane).startedRequests.count == 1)
    }

    private enum InheritedChange: CaseIterable {
        case revision, rename, disable, replacement, rescope, emptyWinnerSet
    }

    /// A4. Accept a stale inherited preview after the resolved winner or its
    /// metadata changes, including an empty baseline that gains a winner.
    @Test(arguments: InheritedChange.allCases)
    private func chooserRefusesChangedInheritedPreviewAndAcceptsRefresh(change: InheritedChange) throws {
        let fixture = try SessionMCPWorkspaceFixture(useDatabaseCatalog: true)
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Displayed project")
        let other = try fixture.registerProject("Different scope")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        var tool = MCPFixture.stdio("winner", scope: .project(project.id), command: "/fixture/initial")
        if change == .emptyWinnerSet { tool.scope = .project(other.id) }
        try fixture.addDefinitions([tool])
        let sibling = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .explicit([]))
        let siblingPort = try W.port(for: sibling)
        let siblingTarget = try workspace.beginSessionMCPEdit(paneID: sibling.id, inWindow: window).get()
        // The editor and chooser use the same preview builder. The editor is
        // already available at the red checkpoint and supplies a real preview.
        let stale = workspace.sessionMCPInheritedDraft(for: siblingTarget)
        let winnerIDs: Set<UUID> = change == .emptyWinnerSet ? [] : [tool.id]
        try #require(stale.selection == .inherited && stale.inheritedBaseline == winnerIDs)
        try #require(Set(stale.selectedDefinitions.map(\.id)) == winnerIDs)
        try #require(siblingPort.startedRequests.count == 1 && siblingPort.signals.isEmpty)
        let first = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: stale))
        let disk = GRDBWorkstreamStore(queue: fixture.queue)
        try #require(try disk.readMCPSelection(paneID: first) == .inherited)
        let before = try fixture.persistedPanes()
        let catalog = GRDBMCPServerStore(queue: fixture.queue)
        let previous = tool
        var live = tool
        switch change {
        case .revision: live.command = "/fixture/new-revision"
        case .rename: live.name = "renamed"
        case .disable: live.isEnabled = false
        case .replacement:
            live = MCPFixture.stdio(tool.name, scope: tool.scope, command: "/fixture/same-name")
            try catalog.delete(id: tool.id, tombstoning: [])
            try catalog.insert(live)
        case .rescope: live.scope = .project(other.id)
        case .emptyWinnerSet: live.scope = .project(project.id)
        }
        if change != .replacement {
            live.updatedAt = previous.updatedAt.addingTimeInterval(60)
            try catalog.update(live, tombstoning: [], checkpointWAL: false)
        }
        workspace.mcpServers.load()
        let refreshed = workspace.sessionMCPInheritedDraft(for: siblingTarget)
        let latest = try #require(workspace.mcpServers.servers.first { $0.id == live.id })
        try #require(latest != previous)
        switch change {
        case .revision, .rename:
            try #require(refreshed.inheritedBaseline == winnerIDs && refreshed.selectedDefinitions != stale.selectedDefinitions)
        case .disable, .rescope:
            try #require(refreshed.inheritedBaseline == [])
        case .replacement:
            try #require(latest.name == previous.name && latest.id != previous.id)
            try #require(refreshed.inheritedBaseline == [latest.id])
        case .emptyWinnerSet:
            try #require(refreshed.inheritedBaseline == [tool.id])
        }

        #expect(open(project, in: workstream, window: window, workspace: workspace, draft: stale) == .failure(.staleDraft))
        #expect(try fixture.persistedPanes() == before)
        #expect(Set(workspace.panes.map(\.id)) == [sibling.id, first])
        #expect(try disk.readMCPSelection(paneID: sibling.id) == .explicit([]))
        #expect(siblingPort.startedRequests.count == 1 && siblingPort.signals.isEmpty)
        let retry = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: refreshed))
        #expect(try disk.readMCPSelection(paneID: retry) == .inherited)
        let retryPane = try #require(workspace.panes.first { $0.id == retry })
        #expect(try W.port(for: retryPane).startedRequests.count == 1)
    }

    /// A4. Treat an unavailable inherited preview as checked-and-current or
    /// block a fresh explicit empty pane on the same unavailable catalog.
    @Test func chooserCanOpenExplicitEmptyWhenCatalogBecomesUnavailable() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Catalog availability")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        let tool = MCPFixture.stdio("winner")
        try fixture.addDefinitions([tool])
        let sibling = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .explicit([]))
        let siblingTarget = try workspace.beginSessionMCPEdit(paneID: sibling.id, inWindow: window).get()
        let staged = workspace.sessionMCPInheritedDraft(for: siblingTarget)
        try #require(staged.selection == .inherited && staged.checkedIDs == [tool.id])
        let beforePanes = try fixture.persistedPanes()
        let port = try W.port(for: sibling)
        try #require(beforePanes.count == 1 && port.startedRequests.count == 1)
        fixture.catalog.loadError = CocoaError(.fileReadUnknown)
        workspace.mcpServers.load()
        try #require(workspace.sessionMCPCatalogIsUnavailable())
        let unavailable = workspace.sessionMCPInheritedDraft(for: siblingTarget)
        #expect(unavailable.selection == .inherited && unavailable.inheritedBaseline == nil)
        #expect(open(project, in: workstream, window: window, workspace: workspace, draft: staged) == .failure(.catalogUnavailable))
        #expect(open(project, in: workstream, window: window, workspace: workspace, draft: unavailable) == .failure(.catalogUnavailable))
        #expect(try fixture.persistedPanes() == beforePanes)

        let draft = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)
        #expect(draft.selection == .explicit([]) && draft.checkedIDs.isEmpty)
        let opened = try requireOpened(open(project, in: workstream, window: window, workspace: workspace, draft: draft))
        #expect(try GRDBWorkstreamStore(queue: fixture.queue).readMCPSelection(paneID: opened) == .explicit([]))
        let pane = try #require(workspace.panes.first { $0.id == opened })
        #expect(try W.port(for: pane).startedRequests.count == 1)
        #expect(port.startedRequests.count == 1 && port.signals.isEmpty)
    }

    /// B2 characterization, green by design. Dropping the second eligibility
    /// check registers through a nested native picker after the workstream
    /// moved to a different hosting window.
    @Test func folderPickerRechecksHostingBeforeRegistration() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let workstream = try W.createWorkstream(workspace, "Target")
        let origin = W.openWindow(workspace, hosting: [workstream], key: true)
        let destination = W.openWindow(workspace, hosting: [])
        let directory = W.makeTempDirectory()
        var chooserCalls = 0
        var registrationCalls = 0
        func eligible() -> Bool { workspace.chooserWorkstreams(inWindow: origin).contains { $0.id == workstream } }
        func register(_ path: String, _ name: String) -> Result<ProjectRecord, ProjectAddError> {
            registrationCalls += 1
            return workspace.registry.addProject(folderPath: path, displayName: name)
        }
        try #require(eligible())
        let refused = ProjectChooserSheet.prepareAddFolder(
            isEligible: eligible,
            chooseFolder: {
                chooserCalls += 1
                workspace.windows.host(workstream: workstream, in: destination)
                return directory
            },
            registerProject: register
        )
        try #require(workspace.windows.window(hosting: workstream) == destination && chooserCalls == 1)
        #expect(refused == .configurationInvalid)
        #expect(registrationCalls == 0)
        #expect(workspace.registry.projects.isEmpty)
        #expect(try fixture.persistedPanes().isEmpty)

        workspace.windows.host(workstream: workstream, in: origin)
        try #require(eligible())
        let reselected = ProjectChooserSheet.prepareAddFolder(
            isEligible: eligible, chooseFolder: { directory }, registerProject: register
        )
        guard case .registered(let project) = reselected else {
            Issue.record("Valid folder pick must register the project: \(reselected)")
            return
        }
        #expect(registrationCalls == 1)
        #expect(workspace.registry.projects.map(\.id) == [project.id])
        #expect(try fixture.persistedPanes().isEmpty)
    }

    /// B3. Attach a discarded MCP draft to a shell pane or classify an API
    /// Chat pane by its persisted Claude discriminator rather than its kind.
    @Test func chooserPersistsSelectionsOnlyForConversationalTerminalPanes() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Pane kinds")
        let workstream = try W.createWorkstream(workspace, "Target")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        let server = MCPFixture.stdio("fixture", scope: .projects([]), command: "/fixture")
        let fallback = MCPFixture.stdio("fixture", command: "/global")
        let disabled = MCPFixture.stdio("disabled", scope: .projects([]), isEnabled: false)
        let provider = AIProviderRecord(name: "Fixture", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "local-model")
        try fixture.addDefinitions([server, fallback, disabled])
        try GRDBAIProviderStore(queue: fixture.queue).insert(provider)
        workspace.aiProviders.load()
        try #require(workspace.canOpenAPIChatPane(providerID: provider.id, model: "local-model", systemPrompt: nil))
        let choices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        #expect(Set(choices.filter(\.isEligible).map(\.id)) == [server.id, fallback.id])
        #expect(choices.first { $0.id == server.id }?.name == "fixture")
        #expect(choices.first { $0.id == server.id }?.scopeLabel != choices.first { $0.id == fallback.id }?.scopeLabel)
        let draft = SessionMCPSelectionDraft(
            selection: .explicit([server.id]), inheritedBaseline: [fallback.id],
            selectedDefinitions: [.init(id: server.id, name: "fixture", scope: server.scope, scopeLabel: "no projects assigned", isEligible: true, updatedAt: server.updatedAt)]
        )
        let claude = open(project, in: workstream, window: window, workspace: workspace, draft: draft)
        let codex = open(project, in: workstream, window: window, workspace: workspace, cli: .codex, draft: draft)
        let shell = open(project, in: workstream, window: window, workspace: workspace, cli: .shell, draft: draft)
        let chat = workspace.openAPIChatFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            providerID: provider.id, model: "local-model", systemPrompt: nil, inWindow: window
        )
        let badChat = workspace.openAPIChatFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            providerID: UUID(), model: "local-model", systemPrompt: nil, inWindow: window
        )
        #expect(badChat == .failure(.openFailed))
        let claudeID = try requireOpened(claude)
        let codexID = try requireOpened(codex)
        let shellID = try requireOpened(shell)
        let chatID = try requireOpened(chat)
        let records = try fixture.persistedPanes()
        #expect(Set(records.map(\.id)) == [claudeID, codexID, shellID, chatID])
        #expect(records.first { $0.id == claudeID }?.cli == .claude)
        #expect(records.first { $0.id == codexID }?.cli == .codex)
        #expect(records.first { $0.id == shellID }?.cli == .shell)
        let chatRecord = try #require(records.first { $0.id == chatID })
        try #require(chatRecord.kind == .apiChat && chatRecord.cli == .claude)
        guard case .apiChat(let runtime)? = workspace.runtime(id: chatID) else {
            Issue.record("The current chat runtime must be an APIChatSession")
            return
        }
        #expect(runtime.state == .ready)
        #expect(!workspace.panes.contains { $0.id == chatID })
        #expect(try fixture.rawLinks(claudeID) == [server.id.uuidString.lowercased()])
        #expect(try fixture.rawLinks(codexID) == [server.id.uuidString.lowercased()])
        let disk = GRDBWorkstreamStore(queue: fixture.queue)
        #expect(try disk.readMCPSelection(paneID: shellID) == .inherited)
        #expect(try disk.readMCPSelection(paneID: chatID) == .inherited)
        let shellRuntime = try #require(workspace.panes.first { $0.id == shellID })
        let shellStart = try #require(try W.port(for: shellRuntime).startedRequests.first)
        #expect(!shellStart.arguments.contains("--mcp-config"))
    }

    private func declaration(_ name: String, in source: String) -> String? {
        S.bracedBody(after: "struct \(name): View", in: source)?.body
    }

    private func source(_ filename: String, declaring name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("KlassTerm/UI").appendingPathComponent(filename)
        try #require(FileManager.default.fileExists(atPath: file.path))
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: file, encoding: .utf8))
        return try #require(declaration(name, in: text), "Scan must locate the \(name) view declaration")
    }

    private func compact(_ source: String) -> String {
        source.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private func checklistToggle(in checklist: String) -> (implementation: String, label: String)? {
        guard let body = S.bracedBody(after: "var body: some View", in: checklist),
              let rows = S.bracedBody(after: "ForEach(choices)", in: body.body),
              S.balancedArguments(of: "choiceToggle(", in: rows.body).map(compact) == ["choice"],
              let toggle = S.bracedBody(after: "func choiceToggle(", in: checklist),
              let bindings = S.balancedArguments(of: "Toggle(", in: toggle.body).first,
              let label = S.bracedBody(after: "Toggle(" + bindings + ")", in: toggle.body) else { return nil }
        return (toggle.body, label.body)
    }

    private func rendersFullDefinitionID(model: String, in source: String) -> Bool {
        guard let optionalCaption = S.bracedBody(after: "if let definitionIDLabel = \(model).definitionIDLabel", in: source) else {
            return false
        }
        return S.balancedArguments(of: "Text(", in: optionalCaption.body).map(compact).contains("verbatim:definitionIDLabel")
    }

    /// V2 review finding 3. Truncate either rendered definition ID, or make
    /// a picker or Settings control announce only the shared server name.
    @Test func duplicateDefinitionLabelsAreRenderedAndSpokenInBothPickersAndSettings() throws {
        let sample = "if let definitionIDLabel = row.definitionIDLabel { Text(verbatim: definitionIDLabel) }"
        try #require(rendersFullDefinitionID(model: "row", in: sample))
        try #require(!rendersFullDefinitionID(model: "row", in: sample.replacingOccurrences(
            of: "verbatim: definitionIDLabel", with: "verbatim: String(definitionIDLabel.prefix(13))"
        )))
        try #require(declaration("SessionMCPServerChecklist", in: "struct MisnamedChecklist: View {}") == nil)
        try #require(checklistToggle(in: "var body: some View { ForEach(choices) { _ in Text(\"Unwired\") } }") == nil)

        let chooser = try source("ProjectChooserSheet.swift", declaring: "ProjectChooserSheet")
        let chooserControls = try #require(S.bracedBody(after: "var sessionMCPControls: some View", in: chooser))
        let reset = try #require(S.bracedBody(after: "func resetMCPDraft()", in: chooser))
        let chooserCall = try #require(S.balancedArguments(of: "SessionMCPServerChecklist(", in: chooserControls.body).first)
        try #require(compact(chooserCall).contains("choices:mcpChoices,draft:$mcpDraft"))
        try #require(reset.body.contains("workspace.chooserMCPServerChoices("))

        let editor = try source("SessionMCPServersEditorSheet.swift", declaring: "SessionMCPServersEditorSheet")
        let editorContent = try #require(S.bracedBody(after: "var editor: some View", in: editor))
        let initBody = try #require(S.bracedBody(after: "init(workspace: PaneWorkspace", in: editor))
        let refresh = try #require(S.bracedBody(after: "func refreshChoices()", in: editor))
        let editorCall = try #require(S.balancedArguments(of: "SessionMCPServerChecklist(", in: editorContent.body).first)
        try #require(compact(editorCall).contains("choices:choices,draft:$draft"))
        try #require(initBody.body.contains("workspace.sessionMCPServerChoices(for: target)"))
        try #require(refresh.body.contains("workspace.sessionMCPServerChoices(for: target)"))

        let checklist = try source("SessionMCPServersEditorSheet.swift", declaring: "SessionMCPServerChecklist")
        let toggle = try #require(checklistToggle(in: checklist))
        try #require(toggle.label.contains("Text(choice.name)") && toggle.label.contains("Text(choice.scopeLabel)"))
        #expect(rendersFullDefinitionID(model: "choice", in: toggle.label))
        #expect(S.balancedArguments(of: ".accessibilityLabel(", in: toggle.implementation).map(compact)
            == ["Text(verbatim:choice.accessibilityName)"])

        let settings = try source("MCPServerSettingsView.swift", declaring: "MCPServerRowView")
        let body = try #require(S.bracedBody(after: "var body: some View", in: settings))
        let enabled = try #require(S.bracedBody(after: "var enabledToggle: some View", in: settings))
        let actions = try #require(S.bracedBody(after: "var actionsMenu: some View", in: settings))
        try #require(body.body.contains("Text(row.name)") && body.body.contains("Text(row.detail)"))
        try #require(body.body.contains("enabledToggle") && body.body.contains("actionsMenu"))
        try #require(enabled.body.contains(#"Toggle("Enabled""#) && enabled.body.contains("settings.setEnabled(id: row.id"))
        try #require(actions.body.contains("Menu {") && actions.body.contains("editButton") && actions.body.contains("deleteButton"))
        #expect(rendersFullDefinitionID(model: "row", in: body.body))
        let enabledLabel = try #require(S.balancedArguments(of: ".accessibilityLabel(", in: enabled.body).first)
        let actionsLabel = try #require(S.balancedArguments(of: ".accessibilityLabel(", in: actions.body).first)
        #expect(enabledLabel.contains("row.accessibilityName"))
        #expect(actionsLabel.contains("row.accessibilityName"))
    }

    /// B3/V2 review finding 6 characterization, green by design. Bind
    /// checked state to a name or suppress the mutator in the actual
    /// Toggle setter. A disabled attachment must remain detachable.
    @Test func sharedChecklistToggleReadsAndMutatesTheDraftByDefinitionID() throws {
        let sample = """
        var body: some View { ForEach(choices) { choice in choiceToggle(choice) } }
        func choiceToggle(_ choice: SessionMCPServerChoice) -> some View {
            Toggle(isOn: Binding(get: { false }, set: { _ in })) { Text(choice.name) }
        }
        """
        try #require(checklistToggle(in: sample)?.label.contains("Text(choice.name)") == true)
        try #require(checklistToggle(in: sample.replacingOccurrences(of: "choiceToggle(choice)", with: "Text(choice.name)")) == nil)
        let checklist = try source("SessionMCPServersEditorSheet.swift", declaring: "SessionMCPServerChecklist")
        let toggle = try #require(checklistToggle(in: checklist))
        let bindings = try #require(S.balancedArguments(of: "Toggle(", in: toggle.implementation).first)
        let binding = try #require(S.balancedArguments(of: "Binding(", in: bindings).first)
        let getter = try #require(S.bracedBody(after: "get:", in: binding))
        let setter = try #require(S.bracedBody(after: "set:", in: binding))
        #expect(compact(getter.body) == "draft.checkedIDs.contains(choice.id)")
        #expect(compact(setter.body) == "draft.setSelected($0,choice:choice)")
        #expect(compact(toggle.implementation).contains("letisChecked=draft.checkedIDs.contains(choice.id)"))
        #expect(S.balancedArguments(of: ".disabled(", in: toggle.implementation).map(compact) == ["!choice.isEligible&&!isChecked"])
    }

    private func requestsRestart(_ action: String) -> Bool {
        let code = compact(action)
        let draftAndAuthorization = ",draft:draft,authorization:.request)"
        return code == "save(target:workspace.sessionMCPSaveTarget(forRequest:target)" + draftAndAuthorization
            || code == "letrequestTarget=workspace.sessionMCPSaveTarget(forRequest:target)save(target:requestTarget" + draftAndAuthorization
    }

    /// C1/C5/V2 review finding 6 characterization, green by design.
    /// Submit the original target or confirmed authorization from visible Save,
    /// make warning Cancel save or discard the draft, or confirm against mutable
    /// editor state instead of the target and draft shown in the warning.
    @Test func editorRoutesVisibleSaveAndConfirmationThroughSeparateAuthorizations() throws {
        let positive = """
        let requestTarget = workspace.sessionMCPSaveTarget(forRequest: target)
        save(target: requestTarget, draft: draft, authorization: .request)
        """
        let inlineRefresh = "save(target: workspace.sessionMCPSaveTarget(forRequest: target), draft: draft, authorization: .request)"
        let unrefreshed = "save(target: target, draft: draft, authorization: .request)"
        let bypass = positive.replacingOccurrences(of: ".request)", with: ".confirmed(hideWarning: hideRestartWarning))")
        try #require(requestsRestart(positive))
        try #require(requestsRestart(inlineRefresh))
        try #require(!requestsRestart(unrefreshed))
        try #require(!requestsRestart(bypass))
        try #require(!requestsRestart(""))

        let sheet = try source("SessionMCPServersEditorSheet.swift", declaring: "SessionMCPServersEditorSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet))
        let presentedWarning = try #require(S.bracedBody(after: "if let pendingRestart", in: body.body))
        try #require(presentedWarning.body.contains("restartConfirmation(pendingRestart)"))
        let editor = try #require(S.bracedBody(after: "var editor: some View", in: sheet))
        try #require(editor.body.contains("SessionMCPServerChecklist("))
        let request = try #require(S.bracedBody(after: #"Button("Save")"#, in: editor.body))
        #expect(requestsRestart(request.body))

        let warning = try #require(S.bracedBody(after: "func restartConfirmation(", in: sheet))
        try #require(warning.body.contains(#"Text("Restart this session?")"#))
        let checkbox = try #require(S.balancedArguments(of: "Toggle(", in: warning.body).first)
        #expect(compact(checkbox) == #""Hidethismessage",isOn:$hideRestartWarning"#)
        #expect(sheet.contains("@State private var hideRestartWarning = false"))
        #expect(!warning.body.contains(".onChange(") && !warning.body.contains("workspace.applySessionMCPSelection("))
        let cancel = try #require(S.bracedBody(after: #"Button("Cancel")"#, in: warning.body))
        #expect(compact(cancel.body) == "pendingRestart=nilhideRestartWarning=false")
        let confirm = try #require(S.bracedBody(after: #"Button("Save and Restart")"#, in: warning.body))
        #expect(compact(confirm.body) == "save(target:pending.target,draft:pending.draft,authorization:.confirmed(hideWarning:hideRestartWarning))")

        let save = try #require(S.bracedBody(after: "func save(", in: sheet))
        let apply = try #require(S.balancedArguments(of: "workspace.applySessionMCPSelection(", in: save.body).first)
        #expect(compact(apply) == "target,draft:draft,authorization:authorization")
        let warningResult = try #require(save.body.range(of: "case .success(.confirmationRequired):"))
        let afterResult = String(save.body[warningResult.upperBound...])
        let nextCase = try #require(afterResult.range(of: #"(?m)^\h*case\s"#, options: .regularExpression))
        let capture = compact(String(afterResult[..<nextCase.lowerBound]))
        #expect(capture.contains("pendingRestart=PendingRestart(target:target,draft:draft)"))
        #expect(capture.contains("hideRestartWarning=false"))
    }

    private func registeredFolderBranches(in sheet: String) -> (targeted: String, untargeted: String)? {
        let switchCall = "switch Self.prepareAddFolder("
        // Balance the arguments before looking for the switch body, since the call takes closures.
        guard let addFolder = S.bracedBody(after: "func addFolder()", in: sheet)?.body,
              let arguments = S.balancedArguments(of: switchCall, in: addFolder).first,
              let cases = S.bracedBody(after: switchCall + arguments + ")", in: addFolder)?.body,
              let registered = cases.range(of: "case .registered(let record):") else { return nil }

        let afterRegistration = String(cases[registered.upperBound...])
        let nextCase = afterRegistration.range(of: #"(?m)^\h*(?:case\h|default:)"#, options: .regularExpression)
        let arm = String(afterRegistration[..<(nextCase?.lowerBound ?? afterRegistration.endIndex)])
        guard let condition = arm.range(of: #"\bif\s+isTargetedWorkstreamChooser\s*(?=\{)"#, options: .regularExpression),
              let targeted = S.bracedBody(after: String(arm[condition]), in: String(arm[condition.lowerBound...]))
        else { return nil }

        // The remainder retains the condition and the text after its closing brace.
        let afterTargeted = String(targeted.remainder.dropFirst(arm[condition].count))
        guard afterTargeted.range(of: #"^\s*else\s*\{"#, options: .regularExpression) != nil,
              let untargeted = S.bracedBody(after: "else", in: afterTargeted) else { return nil }
        return (targeted.body, untargeted.body)
    }

    /// B1–B3/V2 wiring. Remove the targeted radio style, route both chooser
    /// modes through the same pane creation, or immediately open after
    /// targeted Add Folder. Renaming the qualified view anchor fails the
    /// scanner premise before an absence test can pass.
    @Test func targetedChooserWiresRadioSeedOpenAndFolderSelectionToTheSheet() throws {
        let sample = "struct ProjectChooserSheet: View { var body: some View { Text(\"anchor\") } }"
        try #require(declaration("ProjectChooserSheet", in: sample)?.contains(#"Text("anchor")"#) == true)
        try #require(declaration("ProjectChooserSheet", in: sample.replacingOccurrences(of: "ProjectChooserSheet:", with: "OtherChooser:")) == nil)

        let selectProject = "selectProject(selectedProjectID: record.id)"
        let openProject = "open(project: record, workstreamID: targetWorkstreamID)"
        let registeredArm = """
        case .registered(let record):
            if isTargetedWorkstreamChooser {
                \(selectProject)
            } else {
                \(openProject)
            }
        """
        let folderSample = """
        func addFolder() {
            switch Self.prepareAddFolder(isEligible: { true }) {
            case .configurationInvalid:
                if isTargetedWorkstreamChooser {
                    addFolderError = "Workstream changed"
                } else {
                    addFolderError = "Invalid configuration"
                }
            \(registeredArm)
            case .addFailed:
                return
            }
        }
        """
        let folderSampleBranches = try #require(registeredFolderBranches(in: folderSample))
        try #require(folderSampleBranches.targeted.contains(selectProject))
        try #require(!folderSampleBranches.targeted.contains("open("))
        try #require(folderSampleBranches.untargeted.contains(openProject))
        let sampleWithoutRegistration = folderSample.replacingOccurrences(of: registeredArm, with: "")
        try #require(registeredFolderBranches(in: sampleWithoutRegistration) == nil)

        let sheet = try source("ProjectChooserSheet.swift", declaring: "ProjectChooserSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet))
        try #require(body.body.contains("workstreamPicker") && body.body.contains("Add Folder"))
        #expect(sheet.contains(".pickerStyle(.radioGroup)"))
        #expect(sheet.contains("projectChooserTargetWorkstreamID"))
        #expect(sheet.contains("workspace.defaultProjectForWorkstreamChooser("))
        #expect(sheet.contains("workspace.canOpenProjectFromWorkstreamChooser("))
        #expect(sheet.contains("workspace.chooserMCPServerChoices("))
        #expect(sheet.contains("workspace.openPaneFromWorkstreamChooser("))
        #expect(sheet.contains("workspace.openAPIChatFromWorkstreamChooser("))
        #expect(sheet.contains("workspace.openPane(record:"))
        #expect(sheet.contains("workspace.openAPIChatPane("))
        let branches = try #require(registeredFolderBranches(in: sheet),
                                    "Add Folder must branch on targeting inside the registered case")
        #expect(branches.targeted.contains(selectProject))
        #expect(branches.untargeted.contains(openProject))
        #expect(!branches.targeted.contains("open("))
    }

    private func chooserInheritanceAction(in controls: String) -> (body: String, remainder: String)? {
        S.bracedBody(after: #"Button("Use Inherited Servers")"#, in: controls)
    }

    /// V1 chooser wiring. Remove or detach the inheritance button, send a
    /// different context to its handler, or bypass the edited draft at Open.
    @Test func targetedChooserRendersInheritanceForItsActualOpenContext() throws {
        let example = #"Button("Use Inherited Servers") { mcpDraft = sentinel }"#
        try #require(chooserInheritanceAction(in: example)?.body.contains("mcpDraft = sentinel") == true)
        try #require(chooserInheritanceAction(in: example.replacingOccurrences(of: "Button(", with: "Text(")) == nil)
        let sheet = try source("ProjectChooserSheet.swift", declaring: "ProjectChooserSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet)?.body)
        let controls = try #require(S.bracedBody(after: "var sessionMCPControls: some View", in: sheet)?.body)
        try #require(body.contains("sessionMCPControls") && controls.contains("SessionMCPServerChecklist("))
        let visible = try #require(S.bracedBody(after: "var showsSessionMCPServers: Bool", in: sheet)?.body)
        #expect(compact(visible).contains("isTargetedWorkstreamChooser&&!opensAPIChat&&selectedCLI.carriesConversation"))
        let reset = try #require(S.bracedBody(after: "func resetMCPDraft()", in: sheet)?.body)
        let projectPicker = try #require(S.bracedBody(after: "func selectProject(", in: sheet)?.body)
        let workstreamPicker = try #require(S.bracedBody(after: "func selectWorkstream(", in: sheet)?.body)
        #expect(projectPicker.contains("resetMCPDraft()") && workstreamPicker.contains("selectProject("))
        #expect(compact(reset).contains("mcpDraft=workspace.chooserMCPSelectionDraft(projectID:project.id,workstreamID:workstreamID)"))
        let openButton = try #require(S.bracedBody(after: "func targetedOpenButton(", in: sheet)?.body)
        let open = try #require(S.bracedBody(after: "func open(project: ProjectRecord,", in: sheet)?.body)
        #expect(compact(openButton).contains("open(project:project,workstreamID:workstreamID)"))
        #expect(compact(open).contains("workspace.openPaneFromWorkstreamChooser(projectID:project.id,"))
        #expect(compact(open).contains("cli:selectedCLI,draft:mcpDraft,inWindow:windowID"))

        let inherit = chooserInheritanceAction(in: controls)
        #expect(inherit != nil, "The targeted checklist must render the deliberate opt-in")
        guard let inherit else { return }
        let action = compact(inherit.body)
        #expect(action.contains("letproject=currentProject") && action.contains("letworkstreamID=effectiveSelection"))
        #expect(action.contains("mcpDraft=workspace.chooserMCPInheritedDraft(projectID:project.id,workstreamID:workstreamID)"))
        let tail = try #require(inherit.remainder.components(separatedBy: #"Button("Use Inherited Servers")"#).last)
        let modifiers = compact(try #require(tail.components(separatedBy: "if canReloadMCPServers").first))
        #expect(modifiers.contains(".disabled(mcpCatalogUnavailable||mcpDraft.selection==.inherited)")
                || modifiers.contains(".disabled(mcpDraft.selection==.inherited||mcpCatalogUnavailable)"))
    }

    /// V2 wiring. Route the editor through the active selection rather than
    /// the rail row, or open the sheet in the command target window.
    @Test func rowMenuRoutesItsOwnPaneToTheOriginatingWindowEditor() throws {
        let rail = try source("WorkstreamRailView.swift", declaring: "WorkstreamRailView")
        let railBody = try #require(S.bracedBody(after: "var body: some View", in: rail))
        let rows = try #require(S.bracedBody(after: "ForEach(section.rows)", in: railBody.body))
        let menu = try #require(S.bracedBody(after: ".contextMenu", in: rows.body))
        try #require(menu.body.contains("PaneActionMenuItems(workspace: workspace, paneID: row.id, windowID: windowID)"))
        let rowPattern = #"(SessionMCP\w*\s*\([^)]*\bpaneID:\s*row\.id\b|onEditSessionMCPServers\(row\.id\))"#
        let example = "SessionMCPMenuItem(workspace: workspace, paneID: row.id)"
        try #require(example.range(of: rowPattern, options: .regularExpression) != nil)
        try #require(example.replacingOccurrences(of: "row.id", with: "workspace.selectedPaneID").range(of: rowPattern, options: .regularExpression) == nil)
        #expect(menu.body.range(of: rowPattern, options: .regularExpression) != nil)

        let root = try source("ConsoleRootView.swift", declaring: "ConsoleRootView")
        let rootBody = try #require(S.bracedBody(after: "var body: some View", in: root))
        try #require(rootBody.body.contains("WorkstreamRailView(") && rootBody.body.contains("ProjectChooserSheet("))
        #expect(rootBody.body.range(of: #"workspace\.beginSessionMCPEdit\(\s*paneID:\s*paneID\s*,\s*inWindow:\s*windowID\s*\)"#,
                                    options: .regularExpression) != nil)
        #expect(rootBody.body.contains("SessionMCPServersEditorSheet("))
    }
}
