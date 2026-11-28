import Foundation
import Testing
@testable import Flightdeck

/// B1 fixtures use the production database and workstream store. All files
/// stay under TestScratch; no real Codex home, credentials or process is used.
@MainActor
enum CodexAutoCompactionFixture {
    @MainActor
    struct DatabaseFixture {
        let database: FlightdeckDatabase
        let url: URL
        let workstreams: GRDBWorkstreamStore
        let workstreamID: WorkstreamID
        let destinationID: WorkstreamID
        let project: ProjectRecord
        let a: PaneRecord
        let b: PaneRecord
        let claude: PaneRecord
        let shell: PaneRecord
        let chat: PaneRecord

        var store: GRDBCodexAutoCompactionStore {
            GRDBCodexAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
        }
    }

    static func databaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent(
            "codex-auto-compaction-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    static func lower(_ id: UUID) -> String { id.uuidString.lowercased() }
    static func lower(_ id: PaneID) -> String { lower(id.rawValue) }
    static func lower(_ id: WorkstreamID) -> String { lower(id.rawValue) }

    static func query(_ url: URL, _ sql: String) async throws -> String {
        let result = try await SQLite3CLI.run(url.path, sql)
        try #require(result.status == 0, "SQL query fixture failed: \(result.stderr)")
        return result.stdout
    }

    static func execute(_ url: URL, _ sql: String) async throws {
        let result = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; " + sql)
        try #require(result.status == 0, "SQL write fixture failed: \(result.stderr)")
    }

    static func makeDatabase() throws -> DatabaseFixture {
        let url = try databaseURL()
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let source = try workstreams.createWorkstream(name: "Source")
        let destination = try workstreams.createWorkstream(name: "Destination")
        let project = ProjectRecord(folderPath: "/fixture/shared-codex-folder", displayName: "Shared project", defaultBranch: "main")
        try GRDBProjectRegistryStore(queue: database.queue).save(
            ProjectRegistrySnapshot(schemaVersion: 1, projects: [project])
        )
        let a = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        let claude = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                                displayName: "Claude", claudeSessionId: UUID(), cli: .claude, ordinal: 2)
        let shell = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                               displayName: "Shell", cli: .shell, ordinal: 3)
        // A Codex-tagged API-chat record isolates the kind check from cli.
        let chat = PaneRecord(workstreamId: source.id, projectId: project.id, folderPath: project.folderPath,
                              displayName: "API chat", cli: .codex, kind: .apiChat, ordinal: 4)
        for pane in [a, b, claude, shell] { _ = try workstreams.insertPane(pane) }
        _ = try workstreams.insertAPIChatPane(
            pane: chat, chat: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "fixture-model")
        )
        let persisted = try workstreams.loadAll().panes
        try #require(persisted.map(\.id) == [a.id, b.id, claude.id, shell.id, chat.id])
        try #require(a.id != b.id && a.claudeSessionId != b.claudeSessionId)
        try #require(a.folderPath == b.folderPath && a.projectId == b.projectId && a.displayName == b.displayName)
        return DatabaseFixture(database: database, url: url, workstreams: workstreams,
                               workstreamID: source.id, destinationID: destination.id, project: project,
                               a: a, b: b, claude: claude, shell: shell, chat: chat)
    }

    static func save(_ f: DatabaseFixture, pane: PaneRecord, value: Int64?, expected: Int64?) throws {
        try f.store.setOverride(paneID: pane.id, tokenLimit: value,
                                expectedTokenLimit: expected, expectedSessionID: pane.claudeSessionId)
    }
}
