import Foundation
import GRDB
import Testing
@testable import KlassTerm

@MainActor
@Suite("Durable MCP server selections by pane")
struct SessionMCPSelectionStoreTests {
    private typealias W = PerWindowWorkspaceFixture
    private static let selectionMigration = "v18_pane_mcp_selection"
    private static let defaultMigration = "v19_default_session_mcp_selection_empty"

    private func makeDatabaseURL() -> URL {
        TestScratch.root
            .appendingPathComponent("pane-mcp-selection-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("klassterm.sqlite")
    }

    private func open(_ url: URL) throws -> KlassTermDatabase {
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        return database
    }

    private func pane(
        _ name: String,
        in workstream: WorkstreamID,
        folder: String = "/tmp/session-mcp-selection",
        projectID: UUID? = nil,
        conversationID: UUID? = nil,
        cli: CLIKind = .claude
    ) -> PaneRecord {
        PaneRecord(
            workstreamId: workstream, projectId: projectID, folderPath: folder,
            displayName: name, claudeSessionId: conversationID, cli: cli, ordinal: 0
        )
    }

    private func registry(_ store: GRDBWorkstreamStore, readOnly: Bool = false) throws -> WorkstreamRegistry {
        let registry = WorkstreamRegistry(store: store, isReadOnly: readOnly)
        registry.load()
        try #require(registry.loadFailure == nil)
        try #require(registry.isReadOnly == readOnly)
        return registry
    }

    private func selectionTables(_ queue: DatabaseQueue) throws -> Set<String> {
        try queue.read { db in
            try Set(String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name IN ('paneMCPSelection', 'paneMCPServer')
                """))
        }
    }

    private func markers(_ queue: DatabaseQueue) throws -> Set<String> {
        try queue.read { db in
            try Set(String.fetchAll(db, sql: "SELECT paneId FROM paneMCPSelection"))
        }
    }

    private func linkedServers(_ queue: DatabaseQueue, paneID: PaneID) throws -> Set<String> {
        try queue.read { db in
            try Set(String.fetchAll(db, sql: "SELECT serverId FROM paneMCPServer WHERE paneId = ?", arguments: [paneID]))
        }
    }

    private func appliedMigrations(_ queue: DatabaseQueue) throws -> Set<String> {
        try queue.read { db in
            try Set(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"))
        }
    }

    /// The identifiers the app's migrator registers after `identifier`, so a
    /// full-migrate assertion can name v19 without pinning it as the newest.
    private func migrationsRegistered(after identifier: String) throws -> Set<String> {
        let registered = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox()).migrations
        let index = try #require(registered.firstIndex(of: identifier), "premise: \(identifier) is registered")
        return Set(registered[registered.index(after: index)...])
    }

    private func rawPanes(_ queue: DatabaseQueue) throws -> [Row] {
        try queue.read { db in try Row.fetchAll(db, sql: "SELECT * FROM pane ORDER BY id") }
    }

    private func makeV18Database(_ url: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try KlassTermSchema.migrateForTesting(fileURL: url, upTo: Self.selectionMigration)
        let queue = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
        let applied = try appliedMigrations(queue)
        try #require(applied.contains(Self.selectionMigration) && !applied.contains(Self.defaultMigration))
        try #require(try selectionTables(queue) == ["paneMCPSelection", "paneMCPServer"])
        return queue
    }

    private func raw(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func requiredWrite(_ operation: () throws -> Void) throws {
        let failure: String?
        do {
            try operation()
            failure = nil
        } catch {
            failure = String(describing: error)
        }
        try #require(failure == nil, "the durable write must succeed")
    }

    private func capturedError(_ operation: () throws -> Void) -> (any Error)? {
        do {
            try operation()
            return nil
        } catch {
            return error
        }
    }

    /// A1 predecessor characterization, green by design. Omit v18's schema
    /// or conflate explicit empty and inherited within the v18 schema.
    @Test func genuineV17UpgradePreservesPanesAndReopensThreeSelectionShapes() throws {
        let url = makeDatabaseURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try KlassTermSchema.migrateForTesting(fileURL: url, upTo: "v17_weekly_usage_prompt_trigger")
        let oldQueue = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
        try #require(try oldQueue.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM grdb_migrations WHERE identifier = 'v17_weekly_usage_prompt_trigger'
                """)
        } == 1)
        try #require(try selectionTables(oldQueue).isEmpty)

        let old = GRDBWorkstreamStore(queue: oldQueue)
        let workstream = try old.createWorkstream(name: "Before upgrade")
        let inherited = pane("Inherited", in: workstream.id, conversationID: UUID())
        let customized = pane("Customizable", in: workstream.id, conversationID: UUID(), cli: .codex)
        let chat = pane("Chat", in: workstream.id)
        let chatRecord = APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "fixture-model")
        _ = try old.insertPane(inherited)
        _ = try old.insertPane(customized)
        _ = try old.insertAPIChatPane(pane: chat, chat: chatRecord)
        try old.setSelectedPane(id: inherited.id)
        let before = try old.loadAll()
        try #require(Set(before.panes.map(\.id)) == [inherited.id, customized.id, chat.id])
        try #require(before.panes.first { $0.id == chat.id }?.kind == .apiChat)

        let first = MCPFixture.stdio("first")
        let second = MCPFixture.stdio("second")
        let definitions = GRDBMCPServerStore(queue: oldQueue)
        try definitions.insert(first)
        try definitions.insert(second)
        let winners = try MCPServerResolution.effective(definitions.loadAll(), projectID: nil, workstreamID: workstream.id)
        try #require(winners.map(\.id) == [first.id, second.id])

        try KlassTermSchema.migrateForTesting(fileURL: url, upTo: Self.selectionMigration)
        let upgraded = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
        let store = GRDBWorkstreamStore(queue: upgraded)
        #expect(try store.loadAll() == before)
        #expect(try upgraded.read { db in try APIChatPaneRecord.fetchOne(db, key: chat.id) } == chatRecord)
        #expect(try store.readMCPSelection(paneID: inherited.id) == .inherited)
        #expect(try store.readMCPSelection(paneID: customized.id) == .inherited)
        #expect(try appliedMigrations(upgraded).contains(Self.selectionMigration))
        try #require(try selectionTables(upgraded) == ["paneMCPSelection", "paneMCPServer"])
        #expect(try markers(upgraded).isEmpty)

        let writer = try registry(store)
        let empty = pane("Empty selection", in: workstream.id)
        try #require(writer.insertPane(empty, mcpSelection: .explicit([])), "\(writer.lastSaveError ?? "missing write diagnostic")")
        try requiredWrite {
            try writer.replaceMCPSelection(paneID: customized.id, expected: .inherited, selection: .explicit([first.id, second.id]))
        }

        let reopened = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
        let disk = GRDBWorkstreamStore(queue: reopened)
        #expect(try disk.readMCPSelection(paneID: inherited.id) == .inherited)
        #expect(try disk.readMCPSelection(paneID: empty.id) == .explicit([]))
        #expect(try disk.readMCPSelection(paneID: customized.id) == .explicit([first.id, second.id]))
        #expect(try markers(reopened) == [raw(empty.id.rawValue), raw(customized.id.rawValue)])
        #expect(try linkedServers(reopened, paneID: empty.id).isEmpty)
        #expect(try linkedServers(reopened, paneID: customized.id) == [raw(first.id), raw(second.id)])
    }

    /// A1. Skip the v19 backfill, widen its raw kind or CLI filter, overwrite
    /// explicit links, or rerun it on open after the user selects inheritance.
    /// The applied-migration sets redden if v19 is unregistered or not
    /// recorded, or if any migration registered after it fails to apply.
    @Test(arguments: [false, true])
    func v19BackfillsOnlyUnmarkedV18AgentPanes(restoredCopy: Bool) throws {
        let sourceURL = makeDatabaseURL()
        let source = try makeV18Database(sourceURL)
        let store = GRDBWorkstreamStore(queue: source)
        let workstream = try store.createWorkstream(name: "v18 selections")
        let claude = pane("Unmarked Claude", in: workstream.id, conversationID: UUID())
        let codex = pane("Unmarked Codex", in: workstream.id, conversationID: UUID(), cli: .codex)
        let customized = pane("Explicit Codex", in: workstream.id, conversationID: UUID(), cli: .codex)
        let empty = pane("Explicit empty", in: workstream.id)
        let shell = pane("Shell", in: workstream.id, cli: .shell)
        let chat = pane("API Chat", in: workstream.id)
        let unknownKind = pane("Future kind", in: workstream.id)
        let unknownCLI = pane("Future CLI", in: workstream.id)
        let chatRecord = APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "fixture-model")
        let first = MCPFixture.stdio("first")
        let second = MCPFixture.stdio("second")
        let definitions = GRDBMCPServerStore(queue: source)
        try definitions.insert(first)
        try definitions.insert(second)
        for record in [claude, codex, shell, unknownKind, unknownCLI] {
            _ = try store.insertPane(record)
        }
        _ = try store.insertPane(customized, mcpSelection: .explicit([first.id, second.id]))
        _ = try store.insertPane(empty, mcpSelection: .explicit([]))
        _ = try store.insertAPIChatPane(pane: chat, chat: chatRecord)
        try store.setSelectedPane(id: claude.id)
        try source.write { db in
            try db.execute(sql: "UPDATE pane SET kind = 'future-kind' WHERE id = ?", arguments: [unknownKind.id])
            try db.execute(sql: "UPDATE pane SET cli = 'future-cli' WHERE id = ?", arguments: [unknownCLI.id])
        }

        let url = restoredCopy ? makeDatabaseURL() : sourceURL
        let legacy: DatabaseQueue
        if restoredCopy {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            legacy = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
            try source.backup(to: legacy)
        } else {
            legacy = source
        }
        let explicitMarkers = Set([raw(customized.id.rawValue), raw(empty.id.rawValue)])
        let expectedLinks = Set([raw(first.id), raw(second.id)])
        let before = try rawPanes(legacy)
        let applied = try appliedMigrations(legacy)
        try #require(applied.contains(Self.selectionMigration) && !applied.contains(Self.defaultMigration))
        let fullyMigrated = try applied.union([Self.defaultMigration]).union(migrationsRegistered(after: Self.defaultMigration))
        try #require(before.count == 8)
        let storedKinds: [String] = before.map { $0["kind"] }
        let storedCLIs: [String] = before.map { $0["cli"] }
        try #require(storedKinds.contains("future-kind") && storedCLIs.contains("future-cli"))
        try #require(try markers(legacy) == explicitMarkers)
        try #require(try linkedServers(legacy, paneID: customized.id) == expectedLinks)
        try #require(try linkedServers(legacy, paneID: empty.id).isEmpty)
        let winners = try MCPServerResolution.effective(
            GRDBMCPServerStore(queue: legacy).loadAll(), projectID: nil, workstreamID: workstream.id
        )
        try #require(winners.map(\.id) == [first.id, second.id])

        let upgraded = try open(url)
        let upgradedStore = GRDBWorkstreamStore(queue: upgraded.queue)
        let converted = try markers(upgraded.queue)
        #expect(converted == explicitMarkers.union([raw(claude.id.rawValue), raw(codex.id.rawValue)]))
        #expect(try upgradedStore.readMCPSelection(paneID: claude.id) == .explicit([]))
        #expect(try upgradedStore.readMCPSelection(paneID: codex.id) == .explicit([]))
        #expect(try linkedServers(upgraded.queue, paneID: claude.id).isEmpty)
        #expect(try linkedServers(upgraded.queue, paneID: codex.id).isEmpty)
        #expect(try linkedServers(upgraded.queue, paneID: customized.id) == expectedLinks)
        #expect(try linkedServers(upgraded.queue, paneID: empty.id).isEmpty)
        #expect(try rawPanes(upgraded.queue) == before)
        #expect(try upgraded.queue.read { db in try APIChatPaneRecord.fetchOne(db, key: chat.id) } == chatRecord)
        #expect(try appliedMigrations(upgraded.queue) == fullyMigrated)

        // Only exercise reopening after observing a successful conversion.
        // The registration-only checkpoint must report the missing markers.
        guard converted.contains(raw(claude.id.rawValue)) else { return }
        try upgradedStore.replaceMCPSelection(paneID: claude.id, expected: .explicit([]), selection: .inherited)
        let reopened = try open(url)
        #expect(try markers(reopened.queue) == explicitMarkers.union([raw(codex.id.rawValue)]))
        #expect(try GRDBWorkstreamStore(queue: reopened.queue).readMCPSelection(paneID: claude.id) == .inherited)
        #expect(try linkedServers(reopened.queue, paneID: customized.id) == expectedLinks)
        #expect(try rawPanes(reopened.queue) == before)
        #expect(try appliedMigrations(reopened.queue) == fullyMigrated)
    }

    /// A2. Commit the first v19 marker outside the migration transaction or
    /// swallow the second insert's failure and mark the migration applied.
    /// The retry's applied-migration set reddens if v19 is not recorded on
    /// retry or a migration registered after it fails to apply.
    @Test func v19MarkerFailureRollsBackBothPanesAndCanRetry() throws {
        let queue = try makeV18Database(makeDatabaseURL())
        let store = GRDBWorkstreamStore(queue: queue)
        let workstream = try store.createWorkstream(name: "v19 rollback")
        let claude = pane("First candidate", in: workstream.id)
        let codex = pane("Second candidate", in: workstream.id, cli: .codex)
        let explicit = pane("Paired explicit control", in: workstream.id)
        _ = try store.insertPane(claude)
        _ = try store.insertPane(codex)
        _ = try store.insertPane(explicit, mcpSelection: .explicit([]))
        let markerBefore = Set([raw(explicit.id.rawValue)])
        let paneRows = try rawPanes(queue)
        let applied = try appliedMigrations(queue)
        try #require(paneRows.count == 3)
        try #require(try markers(queue) == markerBefore)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_second_v19_marker BEFORE INSERT ON paneMCPSelection
                WHEN NEW.paneId IN ('\(raw(claude.id.rawValue))', '\(raw(codex.id.rawValue))')
                  AND EXISTS (
                    SELECT 1 FROM paneMCPSelection
                    WHERE paneId IN ('\(raw(claude.id.rawValue))', '\(raw(codex.id.rawValue))')
                  )
                BEGIN SELECT RAISE(ABORT, 'fixture refuses second v19 marker'); END
                """)
        }

        let triggerControl = capturedError {
            try queue.write { db in
                try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [claude.id])
                try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [codex.id])
            }
        }
        try #require(triggerControl.map { String(describing: $0).contains("fixture refuses second v19 marker") } == true)
        try #require(try markers(queue) == markerBefore)

        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        let error = capturedError { try migrator.migrate(queue) }
        #expect(error.map { String(describing: $0).contains("fixture refuses second v19 marker") } == true)
        #expect(try markers(queue) == markerBefore)
        #expect(try appliedMigrations(queue) == applied)
        #expect(try rawPanes(queue) == paneRows)
        try queue.write { db in try db.execute(sql: "DROP TRIGGER refuse_second_v19_marker") }
        try migrator.migrate(queue)
        #expect(try markers(queue) == markerBefore.union([raw(claude.id.rawValue), raw(codex.id.rawValue)]))
        #expect(try appliedMigrations(queue) == applied.union([Self.defaultMigration]).union(migrationsRegistered(after: Self.defaultMigration)))
        #expect(try rawPanes(queue) == paneRows)
    }

    /// A2. Commit the pane separately from its links, or swallow a refusal
    /// from the second SQL link insert and publish a successful pane.
    @Test func registryInsertRollsBackPaneMarkerAndFirstLinkWhenSecondLinkFails() throws {
        let database = try open(makeDatabaseURL())
        let queue = database.queue
        let store = GRDBWorkstreamStore(queue: queue)
        let workstream = try store.createWorkstream(name: "Atomic insert")
        let writer = try registry(store)
        let inherited = pane("Existing inherited pane", in: workstream.id)
        try #require(writer.insertPane(inherited))
        let before = try store.loadAll()
        try #require(before.panes.map(\.id) == [inherited.id])

        let first = MCPFixture.stdio("first")
        let second = MCPFixture.stdio("second")
        let definitions = GRDBMCPServerStore(queue: queue)
        try definitions.insert(first)
        try definitions.insert(second)
        try #require(Set(try definitions.loadAll().map(\.id)) == [first.id, second.id])
        let candidate = pane("Candidate", in: workstream.id)
        let selection = PaneMCPSelection.explicit([first.id, second.id])

        // The red checkpoint can call the stub before v18 exists. With v18
        // present the trigger refuses exactly after a prior link was written.
        let hasLinkTable = try selectionTables(queue).contains("paneMCPServer")
        if hasLinkTable {
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER reject_second_pane_mcp_link BEFORE INSERT ON paneMCPServer
                    WHEN EXISTS (SELECT 1 FROM paneMCPServer WHERE paneId = NEW.paneId)
                    BEGIN SELECT RAISE(ABORT, 'fixture refuses the second link'); END
                    """)
            }
        }
        #expect(!writer.insertPane(candidate, mcpSelection: selection))
        #expect(writer.lastSaveError?.contains("fixture refuses the second link") == true,
                "\(writer.lastSaveError ?? "missing write diagnostic")")
        #expect(try store.loadAll() == before)
        #expect(writer.panesByWorkstream[workstream.id]?.map(\.id) == [inherited.id])
        if hasLinkTable {
            #expect(try markers(queue).isEmpty)
            #expect(try linkedServers(queue, paneID: candidate.id).isEmpty)
            try queue.write { db in try db.execute(sql: "DROP TRIGGER reject_second_pane_mcp_link") }
        }

        try #require(writer.insertPane(candidate, mcpSelection: selection), "\(writer.lastSaveError ?? "missing write diagnostic")")
        #expect(writer.panesByWorkstream[workstream.id]?.map(\.id) == [inherited.id, candidate.id])
        #expect(try store.loadAll().panes.map(\.id) == [inherited.id, candidate.id])
        #expect(try markers(queue) == [raw(candidate.id.rawValue)])
        #expect(try linkedServers(queue, paneID: candidate.id) == [raw(first.id), raw(second.id)])
        #expect(try store.readMCPSelection(paneID: candidate.id) == selection)
    }

    /// A3. Key links by project, workstream or conversation ID, clear a
    /// marker with its last link, rebind by name, or remove links on close.
    @Test func stablePaneLinksSurviveMoveReopenAndPartialProjectRemoval() throws {
        let url = makeDatabaseURL()
        let database = try open(url)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let source = try store.createWorkstream(name: "Source")
        let destination = try store.createWorkstream(name: "Destination")
        let project = ProjectRecord(folderPath: W.makeTempDirectory(), displayName: "Original project")
        let otherProject = ProjectRecord(folderPath: W.makeTempDirectory(), displayName: "Other project")
        let projects = GRDBProjectRegistryStore(queue: database.queue)
        try projects.save(ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project, otherProject]))
        let shared = MCPFixture.stdio("shared", scope: .projects([project.id, otherProject.id]))
        let deletable = MCPFixture.stdio("recreated")
        let control = MCPFixture.stdio("control")
        let definitions = GRDBMCPServerStore(queue: database.queue)
        try definitions.insert(shared)
        try definitions.insert(deletable)
        try definitions.insert(control)
        try #require(Set(try definitions.loadAll().map(\.id)) == [shared.id, deletable.id, control.id])

        let moved = pane("Moved", in: source.id, folder: project.folderPath, projectID: project.id, conversationID: UUID())
        let peer = pane("Peer", in: source.id, folder: project.folderPath, projectID: project.id, conversationID: UUID())
        try #require(moved.projectId == peer.projectId && moved.id != peer.id && moved.claudeSessionId != peer.claudeSessionId)
        let writer = try registry(store)
        try #require(writer.insertPane(moved, mcpSelection: .explicit([shared.id, deletable.id])),
                     "\(writer.lastSaveError ?? "missing write diagnostic")")
        try #require(writer.insertPane(peer, mcpSelection: .explicit([control.id])),
                     "\(writer.lastSaveError ?? "missing write diagnostic")")
        try #require(try linkedServers(database.queue, paneID: moved.id) == [raw(shared.id), raw(deletable.id)])
        try #require(try linkedServers(database.queue, paneID: peer.id) == [raw(control.id)])

        writer.movePane(id: moved.id, toWorkstream: destination.id)
        let replacementConversation = UUID()
        try writer.updatePaneSessionID(id: moved.id, to: replacementConversation)
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: false,
            secureValueStore: FakeSecureValueStore(),
            databaseFileURL: url,
            mcpSecureValueStore: FakeSecureValueStore(),
            codexConfigReader: { _ in nil }
        )
        workspace.loadPersistedState()
        let window = W.openWindow(workspace, hosting: [destination.id])
        try #require(workspace.windows.window(hosting: destination.id) == window)
        let restored = try #require(workspace.workstreams.panesByWorkstream[destination.id]?.first { $0.id == moved.id })
        try #require(restored.claudeSessionId == replacementConversation)
        #expect(try workspace.workstreams.readMCPSelection(paneID: moved.id) == .explicit([shared.id, deletable.id]))
        #expect(try workspace.workstreams.readMCPSelection(paneID: peer.id) == .explicit([control.id]))
        #expect(workspace.closeWorkstream(destination.id, inWindow: window, stoppingActivePanes: false) == .closed(stoppedPaneCount: 0))
        #expect(workspace.windows.window(hosting: destination.id) == nil)
        #expect(try store.loadAll().panes.contains { $0.id == moved.id && $0.workstreamId == destination.id })
        #expect(try store.readMCPSelection(paneID: moved.id) == .explicit([shared.id, deletable.id]))

        try projects.save(ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [otherProject]))
        let survivingShared = try #require(try definitions.loadAll().first { $0.id == shared.id })
        try #require(survivingShared.scope == .projects([otherProject.id]))
        #expect(try store.readMCPSelection(paneID: moved.id) == .explicit([shared.id, deletable.id]))

        try definitions.delete(id: deletable.id, tombstoning: [])
        #expect(try store.readMCPSelection(paneID: moved.id) == .explicit([shared.id]))
        let sameName = MCPFixture.stdio(deletable.name)
        try definitions.insert(sameName)
        try #require(sameName.id != deletable.id)
        try #require(try definitions.loadAll().contains { $0.name == deletable.name && $0.id == sameName.id })
        #expect(try linkedServers(database.queue, paneID: moved.id) == [raw(shared.id)])
        try definitions.delete(id: shared.id, tombstoning: [])
        #expect(try store.readMCPSelection(paneID: moved.id) == .explicit([]))
        #expect(try markers(database.queue) == [raw(moved.id.rawValue), raw(peer.id.rawValue)])
        #expect(try linkedServers(database.queue, paneID: peer.id) == [raw(control.id)])

        try requiredWrite {
            try store.replaceMCPSelection(paneID: moved.id, expected: .explicit([]), selection: .explicit([sameName.id]))
        }
        try #require(try linkedServers(database.queue, paneID: moved.id) == [raw(sameName.id)])
        try store.removePane(id: moved.id)
        #expect(try markers(database.queue) == [raw(peer.id.rawValue)])
        #expect(try linkedServers(database.queue, paneID: moved.id).isEmpty)
        try store.deleteWorkstream(id: source.id)
        #expect(try store.loadAll().workstreams.map(\.id) == [destination.id])
        #expect(try store.loadAll().panes.isEmpty)
        #expect(try markers(database.queue).isEmpty)
        #expect(try linkedServers(database.queue, paneID: peer.id).isEmpty)
        #expect(try definitions.loadAll().contains { $0.id == control.id })
    }

    /// A4. Replace stale links without a compare, fail to refuse at a
    /// read-only registry, or commit old-link deletion on an insert failure.
    @Test func replacementRejectsStaleReadAndRollsBackAfterLinkDeletion() throws {
        let url = makeDatabaseURL()
        let database = try open(url)
        let queue = database.queue
        let store = GRDBWorkstreamStore(queue: queue)
        let secondConnection = try open(url)
        let otherStore = GRDBWorkstreamStore(queue: secondConnection.queue)
        let workstream = try store.createWorkstream(name: "Concurrent writes")
        let owner = pane("Owner", in: workstream.id)
        _ = try store.insertPane(owner)
        let shell = pane("Shell", in: workstream.id, cli: .shell)
        _ = try store.insertPane(shell)
        try #require(try store.loadAll().panes.first { $0.id == shell.id }?.cli == .shell)

        let original = MCPFixture.stdio("original")
        let advanced = MCPFixture.stdio("advanced")
        let replacement = MCPFixture.stdio("replacement")
        let definitions = GRDBMCPServerStore(queue: queue)
        for definition in [original, advanced, replacement] { try definitions.insert(definition) }
        try #require(Set(try definitions.loadAll().map(\.id)) == [original.id, advanced.id, replacement.id])
        let originalSelection = PaneMCPSelection.explicit([original.id])
        let advancedSelection = PaneMCPSelection.explicit([advanced.id])
        let newSelection = PaneMCPSelection.explicit([replacement.id])

        let writer = try registry(store)
        try #require(try writer.readMCPSelection(paneID: owner.id) == .inherited)
        try requiredWrite {
            try writer.replaceMCPSelection(paneID: owner.id, expected: .inherited, selection: originalSelection)
        }
        let unsupportedError = capturedError {
            try writer.replaceMCPSelection(paneID: shell.id, expected: .inherited, selection: originalSelection)
        }
        #expect(unsupportedError as? PaneMCPSelectionStoreError == .unsupportedPane)
        #expect(try markers(queue) == [raw(owner.id.rawValue)])
        let stale = try writer.readMCPSelection(paneID: owner.id)
        try #require(stale == originalSelection)
        try otherStore.replaceMCPSelection(paneID: owner.id, expected: originalSelection, selection: advancedSelection)
        try #require(try linkedServers(queue, paneID: owner.id) == [raw(advanced.id)])

        let staleError = capturedError {
            try writer.replaceMCPSelection(paneID: owner.id, expected: stale, selection: newSelection)
        }
        #expect(staleError as? PaneMCPSelectionStoreError == .stale)
        #expect(try linkedServers(queue, paneID: owner.id) == [raw(advanced.id)])

        let readOnly = try registry(store, readOnly: true)
        let readOnlyError = capturedError {
            try readOnly.replaceMCPSelection(paneID: owner.id, expected: advancedSelection, selection: newSelection)
        }
        #expect(readOnlyError as? WorkstreamRegistryError == .readOnly)
        #expect(try linkedServers(queue, paneID: owner.id) == [raw(advanced.id)])

        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_replacement_link_after_removal BEFORE INSERT ON paneMCPServer
                WHEN NOT EXISTS (SELECT 1 FROM paneMCPServer WHERE paneId = NEW.paneId)
                BEGIN SELECT RAISE(ABORT, 'fixture saw old links removed'); END
                """)
        }
        let triggerError = capturedError {
            try writer.replaceMCPSelection(paneID: owner.id, expected: advancedSelection, selection: newSelection)
        }
        #expect((triggerError as? DatabaseError)?.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER)
        #expect((triggerError as? DatabaseError)?.message == "fixture saw old links removed")
        #expect(try linkedServers(queue, paneID: owner.id) == [raw(advanced.id)])
        #expect(try markers(queue) == [raw(owner.id.rawValue)])
        try queue.write { db in try db.execute(sql: "DROP TRIGGER reject_replacement_link_after_removal") }

        try requiredWrite {
            try writer.replaceMCPSelection(paneID: owner.id, expected: advancedSelection, selection: newSelection)
        }
        #expect(try otherStore.readMCPSelection(paneID: owner.id) == newSelection)
        #expect(try linkedServers(queue, paneID: owner.id) == [raw(replacement.id)])
    }

    /// A5. Reject exactly 64, admit 65, or apply the limit after dropping a
    /// disabled definition. Both create and replace must check the full set.
    @Test func writeCapacityAllowsExactly64AndRefuses65BeforeFiltering() throws {
        let database = try open(makeDatabaseURL())
        let queue = database.queue
        let store = GRDBWorkstreamStore(queue: queue)
        let workstream = try store.createWorkstream(name: "Write capacity")
        let first = pane("At capacity", in: workstream.id)
        let candidate = pane("Over capacity", in: workstream.id)
        let replaceTarget = pane("Replace at capacity", in: workstream.id)
        let catalog = try makeCapacityCatalog(queue)
        let atLimit = PaneMCPSelection.explicit(catalog.enabled)
        let overLimit = PaneMCPSelection.explicit(catalog.enabled.union([catalog.disabled]))

        let writer = try registry(store)
        try #require(writer.insertPane(first, mcpSelection: atLimit), "\(writer.lastSaveError ?? "missing write diagnostic")")
        #expect(try linkedServers(queue, paneID: first.id) == Set(catalog.enabled.map(raw)))
        let insertError = capturedError {
            _ = try store.insertPane(candidate, mcpSelection: overLimit)
        }
        #expect(insertError as? PaneMCPSelectionStoreError == .selectionTooLarge)
        #expect(try store.loadAll().panes.map(\.id) == [first.id])
        #expect(try markers(queue) == [raw(first.id.rawValue)])
        #expect(try linkedServers(queue, paneID: candidate.id).isEmpty)

        _ = try store.insertPane(replaceTarget)
        try requiredWrite {
            try writer.replaceMCPSelection(paneID: replaceTarget.id, expected: .inherited, selection: atLimit)
        }
        try #require(try linkedServers(queue, paneID: replaceTarget.id) == Set(catalog.enabled.map(raw)))
        let replaceError = capturedError {
            try writer.replaceMCPSelection(paneID: replaceTarget.id, expected: atLimit, selection: overLimit)
        }
        #expect(replaceError as? PaneMCPSelectionStoreError == .selectionTooLarge)
        #expect(try linkedServers(queue, paneID: replaceTarget.id) == Set(catalog.enabled.map(raw)))
        #expect(try store.readMCPSelection(paneID: first.id) == atLimit)
    }

    /// A5. Truncate persisted choices to 64 or count after joining only
    /// enabled catalog records. A single orphan also still consumes a row.
    @Test func readCapacityRefusesThe65thPersistedLinkEvenWhenItCannotResolve() throws {
        let url = makeDatabaseURL()
        let database = try open(url)
        let queue = database.queue
        let store = GRDBWorkstreamStore(queue: queue)
        let workstream = try store.createWorkstream(name: "Read capacity")
        let owner = pane("Owner", in: workstream.id)
        _ = try store.insertPane(owner)
        let catalog = try makeCapacityCatalog(queue)
        let enabledIDs = Set(catalog.enabled.map(raw))
        let disabledID = raw(catalog.disabled)

        // Use real SQL where the production migration is available. With the
        // red stub, the read itself still reaches the assertion below.
        if try selectionTables(queue) == ["paneMCPSelection", "paneMCPServer"] {
            try queue.write { db in
                try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [owner.id])
                for serverID in enabledIDs {
                    try db.execute(sql: "INSERT INTO paneMCPServer (paneId, serverId) VALUES (?, ?)", arguments: [owner.id, serverID])
                }
            }
            try #require(try linkedServers(queue, paneID: owner.id) == enabledIDs)
        }
        try #require(try store.readMCPSelection(paneID: owner.id) == .explicit(catalog.enabled))

        try queue.write { db in
            try db.execute(sql: "INSERT INTO paneMCPServer (paneId, serverId) VALUES (?, ?)", arguments: [owner.id, disabledID])
        }
        try #require(try linkedServers(queue, paneID: owner.id).count == 65)
        let disabledError = capturedError { _ = try store.readMCPSelection(paneID: owner.id) }
        #expect(disabledError as? PaneMCPSelectionStoreError == .selectionTooLarge)

        // Normal definition deletion cascades. This separate connection
        // models an externally damaged database with one orphaned link.
        var configuration = KlassTermDatabase.makeConfiguration()
        configuration.foreignKeysEnabled = false
        let damageWriter = try DatabaseQueue(path: url.path, configuration: configuration)
        try damageWriter.write { db in
            try db.execute(sql: "DELETE FROM mcpServer WHERE id = ?", arguments: [disabledID])
        }
        try #require(try linkedServers(queue, paneID: owner.id).count == 65)
        try #require(try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM mcpServer WHERE id = ?", arguments: [disabledID])
        } == 0)
        let missingError = capturedError { _ = try store.readMCPSelection(paneID: owner.id) }
        #expect(missingError as? PaneMCPSelectionStoreError == .selectionTooLarge)

        try queue.write { db in
            try db.execute(sql: "DELETE FROM paneMCPServer WHERE paneId = ? AND serverId = ?", arguments: [owner.id, disabledID])
        }
        #expect(try store.readMCPSelection(paneID: owner.id) == .explicit(catalog.enabled))
    }

    private func makeCapacityCatalog(_ queue: DatabaseQueue) throws -> (enabled: Set<UUID>, disabled: UUID) {
        let definitions = GRDBMCPServerStore(queue: queue)
        let enabled = (1...64).map { MCPFixture.stdio("server-\($0)") }
        let disabled = MCPFixture.stdio("disabled-server", isEnabled: false)
        let ids = Set(enabled.map(\.id))
        for definition in enabled + [disabled] { try definitions.insert(definition) }
        let persisted = try definitions.loadAll()
        try #require(ids.count == 64)
        try #require(Set(persisted.filter(\.isEnabled).map(\.id)) == ids)
        try #require(persisted.count == 65 && persisted.contains { $0.id == disabled.id && !$0.isEnabled })
        return (ids, disabled.id)
    }
}
