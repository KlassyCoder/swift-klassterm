import AppKit
import Foundation
import GRDB
import Testing
@testable import KlassTerm

@MainActor
struct SessionMCPWorkspaceFixture {
    typealias W = PerWindowWorkspaceFixture

    let workspace: PaneWorkspace
    let catalog: FakeMCPServerStore
    let secure: FakeSecureValueStore
    let databasePath: String
    var queue: DatabaseQueue { workspace.database.queue }

    init(
        codexConfigReader: @escaping (String) -> Data? = { _ in nil },
        mcpHomeDirectory: String? = nil,
        useDatabaseCatalog: Bool = false
    ) throws {
        let directory = TestScratch.root.appendingPathComponent("session-mcp-\(UUID().uuidString)", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("klassterm.sqlite")
        let catalog = FakeMCPServerStore()
        let secure = FakeSecureValueStore()
        self.catalog = catalog
        self.secure = secure
        self.databasePath = databaseURL.path
        workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            secureValueStore: FakeSecureValueStore(),
            providerSecureValueStore: FakeSecureValueStore(),
            databaseFileURL: databaseURL,
            mcpServerStore: useDatabaseCatalog ? nil : catalog,
            mcpSecureValueStore: secure,
            codexConfigReader: codexConfigReader,
            mcpHomeDirectory: mcpHomeDirectory ?? W.makeTempDirectory()
        )
        workspace.loadPersistedState()
        try #require(!workspace.database.isReadOnly && workspace.database.openWarning == nil)
        try #require(workspace.workstreams.loadFailure == nil)
    }

    func registerProject(_ name: String) throws -> ProjectRecord {
        try workspace.registry.addProject(folderPath: W.makeTempDirectory(), displayName: name).get()
    }

    func addDefinitions(_ definitions: [MCPServerRecord]) throws {
        let diskCatalog = GRDBMCPServerStore(queue: queue)
        for definition in definitions {
            try diskCatalog.insert(definition)
            catalog.seed(definition)
        }
        workspace.mcpServers.load()
        try #require(workspace.mcpServers.loadFailure == nil)
        try #require(Set(definitions.map(\.id)).isSubset(of: Set(workspace.mcpServers.servers.map(\.id))))
    }

    func open(_ project: ProjectRecord, in workstream: WorkstreamID, cli: CLIKind = .claude) -> PaneSession {
        workspace.openPane(record: project, workstreamID: workstream, cli: cli, select: false)
    }

    func persistedPanes() throws -> [PaneRecord] {
        try GRDBWorkstreamStore(queue: queue).loadAll().panes
    }

    func hasSelectionSchema() throws -> Bool {
        try queue.read { db in try db.tableExists("paneMCPSelection") && db.tableExists("paneMCPServer") }
    }

    func rawLinks(_ paneID: PaneID) throws -> Set<String> {
        try queue.read { db in
            try Set(String.fetchAll(db, sql: "SELECT serverId FROM paneMCPServer WHERE paneId = ?", arguments: [paneID]))
        }
    }

    /// Set up persisted state independently of the production read and the
    /// checklist. The old checkpoint has no v18 tables and still reaches
    /// each production spawn assertion through its inherited stub.
    func seedSelection(_ selection: PaneMCPSelection, for paneID: PaneID) throws {
        try #require(try persistedPanes().contains { $0.id == paneID })
        guard try hasSelectionSchema() else { return }
        try queue.write { db in
            try db.execute(sql: "DELETE FROM paneMCPSelection WHERE paneId = ?", arguments: [paneID])
            if case .explicit(let ids) = selection {
                try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [paneID])
                for id in ids {
                    try db.execute(sql: "INSERT INTO paneMCPServer (paneId, serverId) VALUES (?, ?)",
                                   arguments: [paneID, id.uuidString.lowercased()])
                }
            }
        }
        let markerCount = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM paneMCPSelection WHERE paneId = ?", arguments: [paneID])
        }
        switch selection {
        case .inherited:
            try #require(markerCount == 0)
            try #require(try rawLinks(paneID).isEmpty)
        case .explicit(let ids):
            try #require(markerCount == 1)
            try #require(try rawLinks(paneID) == Set(ids.map { $0.uuidString.lowercased() }))
        }
    }

    func closeAll() {
        for pane in workspace.panes {
            let port = pane.port as? FakeChildProcessPort
            pane.close()
            if let port, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
        workspace.attention.stop()
    }
}

@MainActor
@Suite("Session MCP servers through child launch")
struct SessionMCPSpawnTests {
    private typealias W = PerWindowWorkspaceFixture
    private typealias X = MCPFixture

    private struct ClaudeConfig: Decodable {
        struct Server: Decodable, Equatable {
            var command: String?
            var url: String?
        }
        let mcpServers: [String: Server]
    }

    private func claudeFiles(_ request: ChildSpawnRequest) throws -> [(index: Int, path: String, config: ClaudeConfig)] {
        try request.arguments.enumerated().compactMap { index, flag in
            guard flag == "--mcp-config" else { return nil }
            let path = try #require(request.arguments.dropFirst(index + 1).first)
            let config = try JSONDecoder().decode(ClaudeConfig.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            return (index, path, config)
        }
    }

    private func servers(_ request: ChildSpawnRequest?) throws -> [String: ClaudeConfig.Server]? {
        guard let request else { return nil }
        let files = try claudeFiles(request)
        return files.first { URL(fileURLWithPath: $0.path).lastPathComponent == "mcp-servers.json" }?.config.mcpServers
    }

    private func restart(_ pane: PaneSession, port: FakeChildProcessPort) async {
        let wasRunning = port.isRunning
        let generation = pane.generation
        pane.restart()
        if wasRunning {
            port.simulateTermination(generation: generation, rawWaitStatus: 0)
            await pane.restartTaskForTesting?.value
        }
    }

    /// A3. Restore the old implicit inheritance in either Open overload,
    /// Duplicate, the targeted chooser, or the existing-pane editor.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func conversationalOpensDefaultToEmptyAndPreserveExplicitRequests(cli: CLIKind) throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("MCP defaults")
        let workstream = try W.createWorkstream(workspace, "Catalog consumers")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        let global = X.stdio("globaltool", command: "/fixture/global")
        let shadowed = X.stdio("shared", command: "/fixture/shadowed")
        let projectTool = X.stdio("projecttool", scope: .project(project.id), command: "/fixture/project")
        let workstreamTool = X.stdio("shared", scope: .workstream(workstream), command: "/fixture/workstream")
        try fixture.addDefinitions([global, shadowed, projectTool, workstreamTool])
        let disk = GRDBWorkstreamStore(queue: fixture.queue)
        let choices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        try #require(Set(choices.filter(\.isEligible).map(\.id)) == [global.id, shadowed.id, projectTool.id, workstreamTool.id])

        func launched(_ pane: PaneSession) throws -> ChildSpawnRequest {
            let port = try W.port(for: pane)
            try #require(pane.state == .running && port.startedRequests.count == 1)
            try #require(try fixture.persistedPanes().contains { $0.id == pane.id && $0.cli == cli })
            return try #require(port.startedRequests.first)
        }

        let selected = workspace.openPane(record: project, workstreamID: workstream, cli: cli,
                                          mcpSelection: .explicit([shadowed.id]))
        let inherited = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: "Inherited",
                                           workstreamID: workstream, cli: cli, mcpSelection: .inherited)
        let inheritedCommands = ["globaltool": "/fixture/global", "projecttool": "/fixture/project", "shared": "/fixture/workstream"]
        func codexOverrides(_ request: ChildSpawnRequest) -> [String] {
            request.arguments.filter { argument in
                inheritedCommands.keys.contains { argument.hasPrefix("mcp_servers.\($0)=") }
            }.sorted()
        }
        func requireCommands(_ request: ChildSpawnRequest, _ commands: [String: String]) throws {
            if cli == .claude {
                let decoded = try #require(try servers(request))
                try #require(decoded == commands.mapValues { ClaudeConfig.Server(command: $0) })
            } else {
                let expected = commands.map { name, command in
                    #"mcp_servers.\#(name)={command="\#(command)",enabled=true}"#
                }.sorted()
                try #require(codexOverrides(request) == expected)
            }
        }
        let selectedRequest = try launched(selected)
        let inheritedRequest = try launched(inherited)
        try requireCommands(selectedRequest, ["shared": "/fixture/shadowed"])
        try requireCommands(inheritedRequest, inheritedCommands)
        try #require(try disk.readMCPSelection(paneID: selected.id) == .explicit([shadowed.id]))
        try #require(try disk.readMCPSelection(paneID: inherited.id) == .inherited)

        let typedDefault = SessionMCPSelectionDraft()
        #expect(typedDefault.selection == .explicit([]))
        let chooser = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)
        #expect(chooser.selection == .explicit([]))
        #expect(chooser.checkedIDs.isEmpty)
        let chosenID = try workspace.openPaneFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            cli: cli, draft: chooser, inWindow: window
        ).get()
        let chosen = try #require(workspace.panes.first { $0.id == chosenID })
        let projectOpen = workspace.openPane(record: project, workstreamID: workstream, cli: cli)
        let pathOpen = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: "Untargeted",
                                          workstreamID: workstream, cli: cli)
        let duplicate = try #require(workspace.duplicatePane(id: selected.id))
        let defaults = [chosen, projectOpen, pathOpen, duplicate]
        try #require(Set(defaults.map(\.id)).count == defaults.count && duplicate.id != selected.id)
        for pane in defaults {
            let request = try launched(pane)
            #expect(try disk.readMCPSelection(paneID: pane.id) == .explicit([]))
            #expect(try fixture.rawLinks(pane.id).isEmpty)
            if cli == .claude {
                #expect(try servers(request) == nil)
                #expect(pane.claudeSessionID != nil && pane.claudeSessionID != selected.claudeSessionID)
            } else {
                #expect(codexOverrides(request).isEmpty)
            }
            let target = try workspace.beginSessionMCPEdit(paneID: pane.id, inWindow: window).get()
            let editor = workspace.sessionMCPSelectionDraft(for: target)
            #expect(target.originalSelection == .explicit([]))
            #expect(editor.checkedIDs.isEmpty)
        }
        #expect(try disk.readMCPSelection(paneID: selected.id) == .explicit([shadowed.id]))
    }

    /// B3 review finding 3. Return an empty duplicate-label projection or
    /// truncate the distinguishing UUID suffix. The two rows have the same
    /// name and scope while their child payloads are observably different.
    @Test func duplicateUnassignedDefinitionsCorrelateWithSettingsAndLaunchTheirOwnPayload() throws {
        let fixture = try SessionMCPWorkspaceFixture(useDatabaseCatalog: true)
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Duplicate definitions")
        let workstream = try W.createWorkstream(workspace, "Consumers")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        let firstID = try #require(UUID(uuidString: "12345678-1234-4123-8123-123456789AB1"))
        let secondID = try #require(UUID(uuidString: "12345678-1234-4123-8123-123456789AB2"))
        let first = X.stdio("shared", scope: .projects([]), command: "/fixture/first", id: firstID)
        let second = X.stdio("shared", scope: .projects([]), command: "/fixture/second", id: secondID)
        let unique = X.stdio("unique", scope: .projects([]), command: "/fixture/unique")
        try fixture.addDefinitions([first, second, unique])
        let firstLabel = "Definition ID 12345678-1234-4123-8123-123456789AB1"
        let secondLabel = "Definition ID 12345678-1234-4123-8123-123456789AB2"
        let loaded = workspace.mcpServers.servers.filter { $0.name == "shared" }
        try #require(Set(loaded.map(\.id)) == [firstID, secondID])
        try #require(loaded.allSatisfy { $0.scope == .projects([]) && $0.isEnabled })
        try #require(Set(loaded.compactMap(\.command)) == ["/fixture/first", "/fixture/second"])
        let settings = MCPServerSettingsModel(
            registry: workspace.mcpServers, projects: workspace.registry, workstreams: workspace.workstreams,
            affectedRunningPaneIDs: { _, _ in [] }
        )
        let rows = settings.rows
        let picker = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        let firstChoice = try #require(picker.first { $0.id == firstID })
        let secondChoice = try #require(picker.first { $0.id == secondID })
        let uniqueChoice = try #require(picker.first { $0.id == unique.id })
        let uniqueRow = try #require(rows.first { $0.id == unique.id })
        try #require(firstChoice.name == "shared" && secondChoice.name == "shared")
        try #require(firstChoice.scope == .projects([]) && secondChoice.scope == firstChoice.scope)
        try #require(firstChoice.scopeLabel == "no projects assigned" && secondChoice.scopeLabel == firstChoice.scopeLabel)
        try #require(firstChoice.isEligible && secondChoice.isEligible && uniqueChoice.isEligible)
        #expect(workspace.mcpServers.duplicateDefinitionLabels == [firstID: firstLabel, secondID: secondLabel])
        #expect(uniqueChoice.definitionIDLabel == nil && uniqueRow.definitionIDLabel == nil)
        #expect(uniqueChoice.accessibilityName == "unique, no projects assigned")
        #expect(uniqueRow.accessibilityName == "unique")

        func openPane(_ draft: SessionMCPSelectionDraft) throws -> PaneID {
            try workspace.openPaneFromWorkstreamChooser(
                projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
                cli: .claude, draft: draft, inWindow: window
            ).get()
        }

        let baseline = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstream)
        try #require(MCPServerResolution.effective(workspace.mcpServers.servers, projectID: project.id, workstreamID: workstream).isEmpty)
        try #require(baseline.checkedIDs.isEmpty)
        let expected: [(choice: SessionMCPServerChoice, label: String, command: String)] = [
            (firstChoice, firstLabel, "/fixture/first"), (secondChoice, secondLabel, "/fixture/second")
        ]
        var paneIDs: [PaneID] = []
        for (choice, label, command) in expected {
            let row = try #require(rows.first { $0.id == choice.id })
            try #require(row.name == "shared" && row.detail == command && row.canToggleEnabled)
            #expect(choice.definitionIDLabel == label)
            #expect(choice.accessibilityName == "shared, no projects assigned, \(label)")
            #expect(row.definitionIDLabel == label)
            #expect(row.accessibilityName == "shared, \(label)")

            var draft = baseline
            if choice.id == secondID {
                draft.setSelected(true, choice: firstChoice)
                try #require(draft.checkedIDs == [firstID])
            }
            draft.setSelected(true, choice: choice)
            let paneID = try openPane(draft)
            paneIDs.append(paneID)
            try #require(draft.checkedIDs == [choice.id])
            #expect(try fixture.rawLinks(paneID) == [choice.id.uuidString.lowercased()])
            let pane = try #require(workspace.panes.first { $0.id == paneID && $0.state == .running })
            let request = try #require(try W.port(for: pane).startedRequests.first)
            #expect(try servers(request) == ["shared": .init(command: command)])

            let target = try workspace.beginSessionMCPEdit(paneID: paneID, inWindow: window).get()
            let editorChoices = workspace.sessionMCPServerChoices(for: target)
            let editorRow = try #require(editorChoices.first { $0.id == choice.id })
            #expect(editorRow.definitionIDLabel == label)
            #expect(editorRow.accessibilityName == "shared, no projects assigned, \(label)")
        }
        let secondPaneID = try #require(paneIDs.last)
        try #require(paneIDs.count == 2)
        // The active picker no longer offers the disabled alternative,
        // but the same complete-catalog labels stay in Settings and in
        // the attachment shown by the second pane's editor.
        settings.setEnabled(id: secondID, false)
        let disabledRecord = try #require(workspace.mcpServers.servers.first { $0.id == secondID })
        try #require(!disabledRecord.isEnabled)
        let activeChoices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        try #require(Set(activeChoices.map(\.id)) == [firstID, unique.id])
        #expect(activeChoices.first { $0.id == firstID }?.definitionIDLabel == firstLabel)
        #expect(settings.rows.first { $0.id == secondID }?.definitionIDLabel == secondLabel)
        let target = try workspace.beginSessionMCPEdit(paneID: secondPaneID, inWindow: window).get()
        let disabledChoice = try #require(workspace.sessionMCPServerChoices(for: target).first { $0.id == secondID })
        try #require(!disabledChoice.isEligible)
        #expect(disabledChoice.definitionIDLabel == secondLabel)
        #expect(disabledChoice.accessibilityName == "shared, no projects assigned, \(secondLabel), Disabled")
    }

    /// B3/C1 review finding 6 characterization, green by design. Make
    /// setSelected a no-op, retain two choices with one name, or allow a
    /// disabled attachment to be rechecked. The draft must produce the
    /// matching durable links and child configuration after Open and Save.
    @Test func checklistDraftChangesReachOpenAndRestartThenRestoreInheritance() async throws {
        let fixture = try SessionMCPWorkspaceFixture(useDatabaseCatalog: true)
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Checklist changes")
        let workstream = try W.createWorkstream(workspace, "Consumers")
        let window = W.openWindow(workspace, hosting: [workstream])
        workspace.setProjectChooserTarget(inWindow: window, to: workstream)
        workspace.setProjectChooserPresented(inWindow: window, to: true)
        let inherited = X.stdio("shared", command: "/fixture/inherited")
        let alternate = X.stdio("shared", scope: .projects([]), command: "/fixture/alternate")
        let removable = X.stdio("removable", scope: .projects([]), command: "/fixture/removable")
        try fixture.addDefinitions([inherited, alternate, removable])
        let choices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstream)
        let inheritedChoice = try #require(choices.first { $0.id == inherited.id })
        let alternateChoice = try #require(choices.first { $0.id == alternate.id })
        let removableChoice = try #require(choices.first { $0.id == removable.id })
        try #require(inheritedChoice.name == "shared" && alternateChoice.name == "shared")
        try #require(inheritedChoice.isEligible && alternateChoice.isEligible && removableChoice.isEligible)
        let baselinePane = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .inherited)
        let baselineTarget = try workspace.beginSessionMCPEdit(paneID: baselinePane.id, inWindow: window).get()
        var draft = workspace.sessionMCPInheritedDraft(for: baselineTarget)
        try #require(draft.selection == .inherited && draft.checkedIDs == [inherited.id])
        draft.setSelected(true, choice: alternateChoice)
        #expect(draft.checkedIDs == [alternate.id])
        #expect(draft.selectedDefinitions.map(\.id) == [alternate.id])

        var revertedBeforeOpening = draft
        revertedBeforeOpening.setSelected(true, choice: inheritedChoice)
        #expect(revertedBeforeOpening.selection == .explicit([inherited.id]))
        #expect(revertedBeforeOpening.checkedIDs == [inherited.id])
        draft.setSelected(true, choice: removableChoice)
        #expect(draft.selection == .explicit([alternate.id, removable.id]))
        #expect(draft.checkedIDs == [alternate.id, removable.id])
        let paneID = try workspace.openPaneFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            cli: .claude, draft: draft, inWindow: window
        ).get()
        let pane = try #require(workspace.panes.first { $0.id == paneID && $0.state == .running })
        let port = try W.port(for: pane)
        let originalConversation = try #require(pane.claudeSessionID)
        try #require(port.startedRequests.count == 1)
        #expect(try fixture.rawLinks(paneID) == [alternate.id.uuidString.lowercased(), removable.id.uuidString.lowercased()])
        #expect(try servers(port.startedRequests.first) == [
            "shared": .init(command: "/fixture/alternate"), "removable": .init(command: "/fixture/removable")
        ])

        let disable = workspace.mcpServers.setEnabled(id: removable.id, false)
        guard case .saved(let disabledRecord) = disable else {
            Issue.record("Disabling the attached definition must persist: \(disable)")
            return
        }
        try #require(disabledRecord.id == removable.id && !disabledRecord.isEnabled)
        try #require(pane.state == .running && port.startedRequests.count == 1 && port.signals.isEmpty)
        let target = try workspace.beginSessionMCPEdit(paneID: paneID, inWindow: window).get()
        let attached = try #require(workspace.sessionMCPServerChoices(for: target).first { $0.id == removable.id })
        var editorDraft = workspace.sessionMCPSelectionDraft(for: target)
        try #require(!attached.isEligible)
        try #require(editorDraft.checkedIDs == [alternate.id, removable.id])
        editorDraft.setSelected(false, choice: attached)
        #expect(editorDraft.checkedIDs == [alternate.id])
        editorDraft.setSelected(true, choice: attached)
        #expect(editorDraft.checkedIDs == [alternate.id])
        #expect(editorDraft.selectedDefinitions.map(\.id) == [alternate.id])
        #expect(workspace.applySessionMCPSelection(target, draft: editorDraft, authorization: .request) == .success(.confirmationRequired))
        #expect(port.signals.isEmpty)
        #expect(try fixture.rawLinks(paneID) == [alternate.id.uuidString.lowercased(), removable.id.uuidString.lowercased()])
        #expect(workspace.applySessionMCPSelection(target, draft: editorDraft, authorization: .confirmed(hideWarning: false)) == .success(.restartRequested))
        #expect(try fixture.rawLinks(paneID) == [alternate.id.uuidString.lowercased()])
        try #require(port.signals.count == 1)
        port.simulateTermination(generation: pane.generation, rawWaitStatus: 0)
        await pane.restartTaskForTesting?.value
        try #require(port.startedRequests.count == 2)
        #expect(try servers(port.startedRequests.last) == ["shared": .init(command: "/fixture/alternate")])
        #expect(pane.claudeSessionID == originalConversation)

        let reloaded = try workspace.beginSessionMCPEdit(paneID: paneID, inWindow: window).get()
        let restored = workspace.sessionMCPInheritedDraft(for: reloaded)
        try #require(restored.selection == .inherited && restored.checkedIDs == [inherited.id])
        #expect(workspace.applySessionMCPSelection(reloaded, draft: restored, authorization: .request) == .success(.confirmationRequired))
        #expect(port.signals.count == 1)
        #expect(workspace.applySessionMCPSelection(reloaded, draft: restored, authorization: .confirmed(hideWarning: false)) == .success(.restartRequested))
        #expect(try GRDBWorkstreamStore(queue: fixture.queue).readMCPSelection(paneID: paneID) == .inherited)
        try #require(port.signals.count == 2)
        port.simulateTermination(generation: pane.generation, rawWaitStatus: 0)
        await pane.restartTaskForTesting?.value
        #expect(port.startedRequests.count == 3)
        #expect(try servers(port.startedRequests.last) == ["shared": .init(command: "/fixture/inherited")])
        #expect(pane.claudeSessionID == originalConversation)
    }

    /// A2. Open a child after the explicit link transaction failed, leave a
    /// partial row or marker, or bypass the selection when retrying Open.
    @Test func failedLinkWriteKeepsWorkspaceAndPortEmptyThenOpenRetries() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Atomic project")
        let workstream = try W.createWorkstream(workspace, "Atomic open")
        W.openWindow(workspace, hosting: [workstream])
        let first = X.stdio("first", command: "/first")
        let second = X.http("second", url: "https://second.test/mcp")
        try fixture.addDefinitions([first, second])
        let baseline = workspace.openPane(record: project, workstreamID: workstream)
        try #require(baseline.state == .running)
        try #require(try fixture.persistedPanes().map(\.id) == [baseline.id])

        let hasSchema = try fixture.hasSelectionSchema()
        if hasSchema {
            try fixture.queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_second_open_link BEFORE INSERT ON paneMCPServer
                    WHEN EXISTS (SELECT 1 FROM paneMCPServer WHERE paneId = NEW.paneId)
                    BEGIN SELECT RAISE(ABORT, 'fixture refuses second Open link'); END
                    """)
            }
        }
        let selection = PaneMCPSelection.explicit([first.id, second.id])
        let refused = workspace.openPane(record: project, workstreamID: workstream, mcpSelection: selection)
        #expect(refused.state == .closed)
        #expect(try W.port(for: refused).startedRequests.isEmpty)
        #expect(try fixture.persistedPanes().map(\.id) == [baseline.id])
        #expect(workspace.panes.map(\.id) == [baseline.id])
        #expect(workspace.workstreams.selectedPaneID == baseline.id)
        #expect(workspace.lastPaneOpenFailure?.contains("fixture refuses second Open link") == true)
        if hasSchema {
            let marker = try fixture.queue.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM paneMCPSelection WHERE paneId = ?", arguments: [refused.id])
            }
            #expect(marker == 0)
            #expect(try fixture.rawLinks(refused.id).isEmpty)
            try fixture.queue.write { db in try db.execute(sql: "DROP TRIGGER refuse_second_open_link") }
        }
        let retry = workspace.openPane(record: project, workstreamID: workstream, mcpSelection: selection)
        let retryPort = try W.port(for: retry)
        #expect(retry.state == .running)
        #expect(retryPort.startedRequests.count == 1)
        #expect(Set(try fixture.persistedPanes().map(\.id)) == [baseline.id, retry.id])
        if hasSchema {
            #expect(try fixture.rawLinks(retry.id) == [first.id.uuidString.lowercased(), second.id.uuidString.lowercased()])
        }
        #expect(try servers(retryPort.startedRequests.first) == [
            "first": .init(command: "/first"), "second": .init(url: "https://second.test/mcp")
        ])
    }

    /// B4. Merge defaults into the explicit set, substitute by name, cache
    /// configuration across launches, or read a sibling's selection.
    @Test func siblingUsesInheritedWinnersWhileExplicitPaneEmitsOnlyItsIDs() async throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Shared project")
        let workstream = try W.createWorkstream(workspace, "Shared workstream")
        let other = try W.createWorkstream(workspace, "Outside scope")
        let outside = X.http("shared", scope: .workstream(other), url: "https://outside.test/mcp")
        let global = X.stdio("shared", command: "/global")
        let projectDefinition = X.stdio("project", scope: .project(project.id), command: "/project")
        let workstreamDefinition = X.stdio("shared", scope: .workstream(workstream), command: "/workstream")
        let globalOnly = X.stdio("global", command: "/global-only")
        try fixture.addDefinitions([outside, global, projectDefinition, workstreamDefinition, globalOnly])

        let sibling = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .inherited)
        let customized = fixture.open(project, in: workstream)
        try #require(sibling.id != customized.id && sibling.projectID == customized.projectID)
        try fixture.seedSelection(.explicit([outside.id]), for: customized.id)
        let siblingPort = try W.port(for: sibling)
        let customizedPort = try W.port(for: customized)
        try #require(siblingPort.startedRequests.isEmpty && customizedPort.startedRequests.isEmpty)
        W.openWindow(workspace, hosting: [workstream, other])

        let inherited: [String: ClaudeConfig.Server] = [
            "shared": .init(command: "/workstream"), "global": .init(command: "/global-only"),
            "project": .init(command: "/project")
        ]
        try #require(try servers(siblingPort.startedRequests.first) == inherited)
        #expect(try servers(customizedPort.startedRequests.first) == ["shared": .init(url: "https://outside.test/mcp")])
        let conversation = try #require(customized.claudeSessionID)

        try fixture.seedSelection(.explicit([]), for: customized.id)
        await restart(customized, port: customizedPort)
        #expect(customizedPort.startedRequests.count == 2)
        #expect(try servers(customizedPort.startedRequests.last) == nil)
        #expect(customized.claudeSessionID == conversation)

        try fixture.seedSelection(.inherited, for: customized.id)
        await restart(customized, port: customizedPort)
        #expect(customizedPort.startedRequests.count == 3)
        #expect(try servers(customizedPort.startedRequests.last) == inherited)
        #expect(siblingPort.startedRequests.count == 1)
        #expect(try servers(siblingPort.startedRequests.first) == inherited)
    }

    /// B5. Use the definitions from the first launch, fall back by name on
    /// disable, or silently choose a winner among colliding selected IDs.
    @Test func liveRenameAndDisableFollowIDsAndExactNameConflictRefuses() async throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Live definitions")
        let workstream = try W.createWorkstream(workspace, "Consumers")
        let other = try W.createWorkstream(workspace, "Outside")
        var moving = X.stdio("original", scope: .workstream(other), command: "/moving")
        let remaining = X.stdio("keep", scope: .projects([]), command: "/keep")
        let unselected = X.stdio("original", command: "/fallback")
        try fixture.addDefinitions([moving, remaining, unselected])
        let pane = fixture.open(project, in: workstream)
        let port = try W.port(for: pane)
        try fixture.seedSelection(.explicit([moving.id, remaining.id]), for: pane.id)
        W.openWindow(workspace, hosting: [workstream, other])
        try #require(port.startedRequests.count == 1 && pane.state == .running)
        #expect(try servers(port.startedRequests.last) == ["original": .init(command: "/moving"), "keep": .init(command: "/keep")])
        let conversation = try #require(pane.claudeSessionID)

        func publish(_ record: MCPServerRecord) throws {
            try GRDBMCPServerStore(queue: fixture.queue).update(record, tombstoning: [], checkpointWAL: false)
            try fixture.catalog.update(record, tombstoning: [], checkpointWAL: false)
            workspace.mcpServers.load()
            try #require(workspace.mcpServers.servers.first { $0.id == record.id } == record)
        }
        moving.name = "renamed"
        try publish(moving)
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 2)
        #expect(try servers(port.startedRequests.last) == ["renamed": .init(command: "/moving"), "keep": .init(command: "/keep")])

        moving.isEnabled = false
        try publish(moving)
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 3)
        #expect(try servers(port.startedRequests.last) == ["keep": .init(command: "/keep")])

        moving.isEnabled = true
        try publish(moving)
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 4)
        #expect(try servers(port.startedRequests.last) == ["renamed": .init(command: "/moving"), "keep": .init(command: "/keep")])

        moving.name = "keep"
        try publish(moving)
        try #require(Set(workspace.mcpServers.servers.filter { $0.name == "keep" }.map(\.id)) == [moving.id, remaining.id])
        await restart(pane, port: port)
        #expect(pane.state == .preflightFailed(reason: "Multiple selected MCP servers use the name keep."))
        #expect(port.startedRequests.count == 4)
        #expect(pane.claudeSessionID == conversation)

        try fixture.seedSelection(.explicit([remaining.id]), for: pane.id)
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 5)
        #expect(try servers(port.startedRequests.last) == ["keep": .init(command: "/keep")])
        #expect(pane.claudeSessionID == conversation)
        #expect(port.startedRequests.last?.arguments.suffix(2).map { $0.lowercased() } == ["--resume", conversation.uuidString.lowercased()])
    }

    /// B6. A general load banner cannot promise a successful start. Treating
    /// the catalog as empty for a nonempty selection or requiring it for an
    /// explicit empty selection also fails.
    @Test func catalogLoadFailureRefusesExplicitNonemptyAndAllowsEmptyOrInherited() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Catalog failure")
        let workstream = try W.createWorkstream(workspace, "Candidates")
        let server = X.stdio("availability", command: "/available")
        try fixture.addDefinitions([server])
        let inherited = workspace.openPane(record: project, workstreamID: workstream, select: false, mcpSelection: .inherited)
        let empty = fixture.open(project, in: workstream)
        let selected = fixture.open(project, in: workstream)
        try fixture.seedSelection(.explicit([]), for: empty.id)
        try fixture.seedSelection(.explicit([server.id]), for: selected.id)
        fixture.catalog.loadError = CocoaError(.fileReadUnknown)
        workspace.mcpServers.load()
        try #require(workspace.mcpServers.loadFailure != nil && workspace.mcpServers.servers.isEmpty)
        W.openWindow(workspace, hosting: [workstream])

        let banner = "Could not load MCP servers."
        #expect(workspace.registryBanners.filter { $0 == banner }.count == 1)
        #expect(selected.state == .preflightFailed(reason: "Could not load the selected MCP servers."))
        #expect(try W.port(for: selected).startedRequests.isEmpty)
        for permitted in [inherited, empty] {
            let request = try #require(try W.port(for: permitted).startedRequests.first)
            #expect(permitted.state == .running)
            #expect(try servers(request) == nil)
        }
        fixture.catalog.loadError = nil
        workspace.mcpServers.load()
        try #require(workspace.mcpServers.servers.map(\.id) == [server.id])
        #expect(!workspace.registryBanners.contains(banner))
        selected.restart()
        #expect(try servers(try W.port(for: selected).startedRequests.last) == ["availability": .init(command: "/available")])
    }

    /// B6. Treat an unavailable selection query or trailing junk in a link
    /// UUID as inheritance. Restore the same database and retry each input.
    @Test(arguments: [false, true])
    func selectionReadFailureDoesNotStartChild(corruptLink: Bool) throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Selection failure")
        let workstream = try W.createWorkstream(workspace, "Consumer")
        let server = X.stdio("control", command: "/control")
        try fixture.addDefinitions([server])
        let pane = fixture.open(project, in: workstream)
        let port = try W.port(for: pane)
        try fixture.seedSelection(.explicit([server.id]), for: pane.id)
        let valid = server.id.uuidString.lowercased()
        let invalid = valid + "trailing-junk"
        let hasSchema = try fixture.hasSelectionSchema()
        if hasSchema {
            if corruptLink {
                var configuration = KlassTermDatabase.makeConfiguration()
                configuration.foreignKeysEnabled = false
                let damage = try DatabaseQueue(path: fixture.databasePath, configuration: configuration)
                try damage.write { db in
                    try db.execute(sql: "UPDATE paneMCPServer SET serverId = ? WHERE paneId = ?", arguments: [invalid, pane.id])
                }
                try #require(try fixture.rawLinks(pane.id) == [invalid])
            } else {
                try fixture.queue.write { db in
                    try db.execute(sql: "ALTER TABLE paneMCPServer RENAME TO temporarilyUnavailableLinkTable")
                }
                try #require(try !fixture.hasSelectionSchema())
            }
        }
        W.openWindow(workspace, hosting: [workstream])
        #expect(pane.state == .preflightFailed(reason: "Could not read this pane's MCP server selection."))
        #expect(port.startedRequests.isEmpty)
        #expect(pane.claudeSessionID == nil)

        if hasSchema {
            if corruptLink {
                try fixture.queue.write { db in
                    try db.execute(sql: "UPDATE paneMCPServer SET serverId = ? WHERE paneId = ?", arguments: [valid, pane.id])
                }
            } else {
                try fixture.queue.write { db in
                    try db.execute(sql: "ALTER TABLE temporarilyUnavailableLinkTable RENAME TO paneMCPServer")
                }
            }
            try #require(try fixture.rawLinks(pane.id) == [valid])
        }
        if case .preflightFailed = pane.state { pane.restart() }
        #expect(pane.state == .running)
        #expect(port.startedRequests.count == 1)
        #expect(try servers(port.startedRequests.last) == ["control": .init(command: "/control")])
    }

    /// B7. Fetch secrets for unselected IDs, start after the selected
    /// credential was revoked, or lose the persisted ID on preflight failure.
    @Test func revokedSelectedCredentialRefusesRestartAndPreservesItsSelection() async throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Credentials project")
        let workstream = try W.createWorkstream(workspace, "Consumer")
        let selectedEntry = X.secure(.header, "TOKEN", valueBytes: 1)
        let otherEntry = X.secure(.header, "OTHER", valueBytes: 1)
        let selected = X.http("selected", scope: .projects([]), headers: [selectedEntry])
        let unselected = X.http("unused", scope: .projects([]), headers: [otherEntry])
        let account = selectedEntry.id.uuidString.lowercased()
        let unusedAccount = otherEntry.id.uuidString.lowercased()
        let token = "synthetic-authorized-launch-value"
        try fixture.addDefinitions([selected, unselected])
        fixture.secure.seed(account: account, value: token)
        fixture.secure.readFailures[unusedAccount] = .interactionRequired
        let pane = fixture.open(project, in: workstream)
        let port = try W.port(for: pane)
        try fixture.seedSelection(.explicit([selected.id]), for: pane.id)
        W.openWindow(workspace, hosting: [workstream])
        let first = try #require(port.startedRequests.first)
        #expect(first.environment.contains("KLASSTERM_MCP_SECRET_1=\(token)"))
        #expect(!first.arguments.contains { $0.contains(token) })
        #expect(fixture.secure.reads.map(\.account) == [account])
        #expect(fixture.secure.reads.map(\.allowUserInteraction) == [false])
        let conversation = try #require(pane.claudeSessionID)
        if try fixture.hasSelectionSchema() {
            #expect(try fixture.rawLinks(pane.id) == [selected.id.uuidString.lowercased()])
        }

        fixture.secure.readFailures[account] = .notFound
        try #require(fixture.secure.readFailures[account] == .notFound && fixture.secure.readFailures[unusedAccount] == .interactionRequired)
        await restart(pane, port: port)
        #expect(pane.state == .preflightFailed(reason: "Could not read the secure header TOKEN of MCP server selected (no projects assigned) from the Keychain: not found. Re-enter it or disable the server in Settings > MCP Servers, then Restart."))
        #expect(port.startedRequests.count == 1)
        #expect(pane.claudeSessionID == conversation)
        #expect(fixture.secure.reads.map(\.account) == [account, account])
        #expect(try fixture.persistedPanes().first { $0.id == pane.id }?.claudeSessionId == conversation)
        if try fixture.hasSelectionSchema() {
            #expect(try fixture.rawLinks(pane.id) == [selected.id.uuidString.lowercased()])
        }

        fixture.secure.readFailures[account] = nil
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 2)
        #expect(port.startedRequests.last?.environment.contains("KLASSTERM_MCP_SECRET_1=\(token)") == true)
        #expect(fixture.secure.reads.map(\.account) == [account, account, account])
    }

    /// B8. Use metadata sizes, only one record, or inherited records for
    /// the argv and environment budget instead of both actual secrets.
    @Test func resolvedSecretBytesCombineAgainstBudgetAndAllowOneServer() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Byte budget")
        let workstream = try W.createWorkstream(workspace, "Consumers")
        let outside = try W.createWorkstream(workspace, "Out of scope")
        let alphaEntry = X.secure(.header, "TOKEN", valueBytes: 1)
        let betaEntry = X.secure(.header, "TOKEN", valueBytes: 1)
        let alpha = X.http("alpha", scope: .projects([]), url: "https://a.test/mcp", headers: [alphaEntry])
        let beta = X.http("beta", scope: .workstream(outside), url: "https://b.test/mcp", headers: [betaEntry])
        let first = String(repeating: "a", count: 66_000)
        let second = String(repeating: "b", count: 66_000)
        fixture.secure.seed(account: alphaEntry.id.uuidString.lowercased(), value: first)
        fixture.secure.seed(account: betaEntry.id.uuidString.lowercased(), value: second)
        try fixture.addDefinitions([alpha, beta])
        try #require(first.utf8.count == 66_000 && second.utf8.count == 66_000)
        try #require(workspace.mcpServers.servers.flatMap(\.headers).map(\.valueBytes) == [1, 1])
        let pane = fixture.open(project, in: workstream)
        let port = try W.port(for: pane)
        try fixture.seedSelection(.explicit([alpha.id, beta.id]), for: pane.id)
        W.openWindow(workspace, hosting: [workstream, outside])

        // Two -c elements are 6 bytes with terminators. Their fixed ASCII
        // tables are 109 and 108 bytes, plus two terminators. The env
        // entries each add a 22-byte name, '=' and a terminator.
        #expect(pane.state == .preflightFailed(reason: "This pane's MCP servers need 132273 bytes on the command line and in the environment, over the 131072-byte limit. Remove or shorten servers in Settings > MCP Servers, then Restart."))
        #expect(port.startedRequests.isEmpty)
        #expect(fixture.secure.reads.map(\.account) == [alphaEntry.id.uuidString.lowercased(), betaEntry.id.uuidString.lowercased()])
        try fixture.seedSelection(.explicit([alpha.id]), for: pane.id)
        if case .preflightFailed = pane.state { pane.restart() }
        #expect(pane.state == .running)
        #expect(port.startedRequests.count == 1)
        let emittedSecret = port.startedRequests.last?.environment.first { $0.hasPrefix("KLASSTERM_MCP_SECRET_1=") }
        let hasExpectedSecret = emittedSecret == "KLASSTERM_MCP_SECRET_1=\(first)"
        #expect(hasExpectedSecret)
        #expect(try servers(port.startedRequests.last) == ["alpha": .init(url: "https://a.test/mcp")])
    }

    /// B9. Omit explicit emitted names from the Codex clash scan or keep
    /// scanning a same-name native row after its app attachment is removed.
    @Test func codexScansEmittedExplicitNamesAndAllowsNativeAfterDetach() throws {
        let home = W.makeTempDirectory()
        let path = home + "/.codex/config.toml"
        var nativeName = "collides"
        var reads: [String] = []
        let fixture = try SessionMCPWorkspaceFixture(codexConfigReader: { requestedPath in
            reads.append(requestedPath)
            guard requestedPath == path else { return nil }
            return Data("[mcp_servers.\(nativeName)]\ncommand = \"/native\"\n".utf8)
        }, mcpHomeDirectory: home)
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Native MCP")
        let workstream = try W.createWorkstream(workspace, "Consumer")
        let selected = X.stdio("collides", scope: .projects([]), command: "/app")
        try fixture.addDefinitions([selected])
        let conflicted = fixture.open(project, in: workstream, cli: .codex)
        let distinct = fixture.open(project, in: workstream, cli: .codex)
        let clashPort = try W.port(for: conflicted)
        let distinctPort = try W.port(for: distinct)
        try fixture.seedSelection(.explicit([selected.id]), for: conflicted.id)
        try fixture.seedSelection(.explicit([selected.id]), for: distinct.id)
        // Each explicit candidate receives geometry separately so the
        // native config fixture can change between spawn attempts.
        conflicted.applyGeometry(size: CGSize(width: 800, height: 600))
        #expect(conflicted.state == .preflightFailed(reason: "Codex's own configuration also defines an MCP server named collides (\(path)). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart."))
        #expect(clashPort.startedRequests.isEmpty)
        #expect(reads.contains(path))

        nativeName = "native_only"
        distinct.applyGeometry(size: CGSize(width: 800, height: 600))
        let emitted = try #require(distinctPort.startedRequests.first)
        #expect(emitted.arguments.contains(#"mcp_servers.collides={command="/app",enabled=true}"#))
        #expect(!emitted.arguments.contains { $0.hasPrefix("mcp_servers.native_only") })

        nativeName = "collides"
        try fixture.seedSelection(.explicit([]), for: conflicted.id)
        if case .preflightFailed = conflicted.state { conflicted.restart() }
        let detached = try #require(clashPort.startedRequests.first)
        #expect(clashPort.startedRequests.count == 1 && conflicted.state == .running)
        #expect(!detached.arguments.contains { $0.hasPrefix("mcp_servers.collides") })
    }

    /// B9. Drop the user config on resume, change the order of hook, user
    /// config, peer config and resume args, or use user selection for peers.
    @Test func claudeResumesWithIndependentHookUserAndPeerConfiguration() async throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("Claude MCP")
        let workstream = try W.createWorkstream(workspace, "Consumer")
        let server = X.http("user", scope: .projects([]), url: "https://user.test/mcp")
        try fixture.addDefinitions([server])
        let pane = fixture.open(project, in: workstream)
        let port = try W.port(for: pane)
        pane.onNeedsHookListenerPort = { 45_785 }
        W.openWindow(workspace, hosting: [workstream])
        let first = try #require(port.startedRequests.first)
        let initial = try claudeFiles(first)
        try #require(first.arguments.contains("--settings"))
        try #require(initial.count == 1 && Set(initial.flatMap { $0.config.mcpServers.keys }) == ["klassterm"])
        let conversation = try #require(pane.claudeSessionID)

        try fixture.seedSelection(.explicit([server.id]), for: pane.id)
        await restart(pane, port: port)
        #expect(port.startedRequests.count == 2)
        let request = try #require(port.startedRequests.last)
        let flags = request.arguments
        let files = try claudeFiles(request)
        let settings = try #require(flags.firstIndex(of: "--settings"))
        let resume = try #require(flags.firstIndex(of: "--resume"))
        #expect(files.count == 2)
        #expect(files.first?.config.mcpServers == ["user": .init(url: "https://user.test/mcp")])
        #expect(files.last.map { Set($0.config.mcpServers.keys) } == ["klassterm"])
        if let user = files.first, let peer = files.dropFirst().first {
            #expect(settings < user.index && user.index < peer.index && peer.index < resume)
            #expect(flags.dropFirst(user.index + 2).first == "--mcp-config")
            #expect(flags.dropFirst(peer.index + 2).first == "--resume")
            #expect(user.path != peer.path)
        }
        #expect(flags.dropFirst(resume + 1).first?.lowercased() == conversation.uuidString.lowercased())
    }
}
