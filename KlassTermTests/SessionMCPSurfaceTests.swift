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
    /// originating window and the targeted presentation.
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
        #expect(workspace.defaultProjectForWorkstreamChooser(workstreamID: differentWindow, inWindow: untargeted) == nil)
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
            selectedDefinitions: [.init(id: choice.id, name: "choice", scopeLabel: "no projects assigned", isEligible: true, updatedAt: choice.updatedAt)]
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
            selectedDefinitions: [.init(id: choice.id, name: choice.name, scopeLabel: "no projects assigned", isEligible: true, updatedAt: choice.updatedAt)]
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

        func selectingOnlyShared() throws -> SessionMCPSelectionDraft {
            var draft = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)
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
        try #require(beforeAttempt.map(\.id) == [initial])

        #expect(open(project, in: workstream, window: window, workspace: workspace, draft: staleDraft) == .failure(.staleDraft))
        #expect(try fixture.persistedPanes() == beforeAttempt)
        #expect(workspace.panes.map(\.id) == [initial])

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
            selectedDefinitions: [.init(id: server.id, name: "fixture", scopeLabel: "no projects assigned", isEligible: true, updatedAt: server.updatedAt)]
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
