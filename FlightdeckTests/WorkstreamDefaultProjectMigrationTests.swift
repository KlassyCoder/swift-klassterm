import Foundation
import Testing
@testable import Flightdeck

/// The v10 raw-column contract for one default project per workstream.
/// Expected SQL values are copied from the approved plan, never derived
/// from the production migration or store.
@MainActor
@Suite("v10 workstream default project")
struct WorkstreamDefaultProjectMigrationTests {
    private func makeDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-default-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func query(_ path: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(path, sql).stdout
    }

    private func insertProject(_ database: FlightdeckDatabase, id: UUID, path: String = "/tmp/default-project") throws {
        let store = GRDBProjectRegistryStore(queue: database.queue)
        var snapshot = try store.load()
        snapshot.projects.append(ProjectRecord(id: id, folderPath: path, displayName: "Default"))
        try store.save(snapshot)
    }

    private func openFreshWithManualColumn() async throws -> (database: FlightdeckDatabase, url: URL) {
        let url = try makeDatabaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v9_workstream_closed")

        // This helper prepares the exact schema owned by v10 so store tests
        // can exercise that column independently of the production migration.
        let add = try await SQLite3CLI.run(
            url.path,
            "ALTER TABLE workstream ADD COLUMN defaultProjectId TEXT REFERENCES project(id) ON DELETE SET NULL;"
        )
        try #require(add.status == 0, "fixture premise: could not add the planned v10 column: \(add.stderr)")

        let recordMigration = try await SQLite3CLI.run(
            url.path,
            """
            INSERT INTO grdb_migrations (identifier)
            VALUES ('v10_workstream_default_project');
            """
        )
        try #require(recordMigration.status == 0, "fixture premise: could not record the prepared v10 migration: \(recordMigration.stderr)")

        try #require(
            try await query(url.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name = 'defaultProjectId';") == "1",
            "fixture premise: the prepared database does not contain exactly one defaultProjectId column"
        )
        try #require(
            try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v10_workstream_default_project';") == "1",
            "fixture premise: the prepared database does not contain exactly one v10 migration marker"
        )

        // Normal open must now skip v10; the genuine-v9 test below remains
        // the only path that exercises the registered production migration.
        return (try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil), url)
    }

    /// **R1, SP1.** A genuine v9 database upgrades in place: all rows
    /// survive, v10 is recorded, and every historical row reads NULL.
    ///
    /// Production edit that makes this fail: leave the registered v10
    /// migration empty, add the field to `WorkstreamRecord`, or backfill a
    /// fabricated default instead of NULL.
    @Test func aV9DatabaseUpgradesWithNullDefaultsAndNoLostRows() async throws {
        let url = try makeDatabaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v9_workstream_closed")
        let first = UUID().uuidString.lowercased()
        let second = UUID().uuidString.lowercased()
        let seed = try await SQLite3CLI.run(url.path, """
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt, windowId, selectedPaneId, isClosed)
            VALUES ('\(first)', 'One', 0, 0, '2026-01-01 00:00:00.000', NULL, NULL, 0);
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt, windowId, selectedPaneId, isClosed)
            VALUES ('\(second)', 'Two', 1, 1, '2026-01-01 00:00:00.000', NULL, NULL, 1);
            """)
        try #require(seed.status == 0, "fixture premise: v9 rows were not seeded: \(seed.stderr)")
        try #require(try await query(url.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name = 'defaultProjectId';") == "0")

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)

        #expect(database.openWarning == nil)
        #expect(!database.isReadOnly)
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v10_workstream_default_project';") == "1")
        #expect(try await query(url.path, "SELECT name || ':' || upper(type) || ':' || \"notnull\" || ':' || IFNULL(dflt_value, 'NULL') FROM pragma_table_info('workstream') WHERE name = 'defaultProjectId';") == "defaultProjectId:TEXT:0:NULL")
        #expect(try await query(url.path, "SELECT id || ':' || IFNULL(defaultProjectId, 'NULL') FROM workstream ORDER BY ordinal;") == "\(first):NULL\n\(second):NULL")
    }

    /// **R8, SP2.** The declared foreign key points at `project.id` and
    /// clears, rather than cascades, when the project is deleted.
    ///
    /// Production edit that makes this fail: omit the column or foreign
    /// key, target another table, or use an action other than SET NULL.
    @Test func theColumnHasThePlannedSetNullForeignKey() async throws {
        let url = try makeDatabaseURL()
        _ = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)

        let descriptor = try await query(
            url.path,
            "SELECT \"table\" || ':' || \"from\" || ':' || \"to\" || ':' || on_delete FROM pragma_foreign_key_list('workstream') WHERE \"from\" = 'defaultProjectId';"
        )
        #expect(descriptor == "project:defaultProjectId:id:SET NULL")
    }

    /// **R2.** Setting from nil writes exactly the chosen UUID as lowercase
    /// TEXT and the store reload resolves the same independently-created id.
    ///
    /// Production edit that makes this fail: leave the setter stubbed,
    /// encode a UUID BLOB, or update a different workstream.
    @Test func settingADefaultStoresLowercaseTextAndReloadsIt() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
        } catch {
            Issue.record("setDefaultProject unexpectedly threw \(error)")
            return
        }

        #expect(try store.loadAll().defaultProjectIDs == [workstream.id: projectID])
        #expect(try await query(url.path, "SELECT typeof(defaultProjectId) || ':' || defaultProjectId FROM workstream WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';") == "text:\(projectID.uuidString.lowercased())")
    }

    /// **R3.** Replacing a default persists the second UUID and creates no
    /// pane row as a side effect.
    ///
    /// Production edit that makes this fail: keep the first assignment,
    /// append state instead of replacing it, or open a pane while setting.
    @Test func replacingADefaultMakesTheLastCommittedProjectWin() async throws {
        let (database, _) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let first = UUID()
        let second = UUID()
        try insertProject(database, id: first, path: "/tmp/default-first")
        try insertProject(database, id: second, path: "/tmp/default-second")

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: first)
            try store.setDefaultProject(workstreamID: workstream.id, projectID: second)
        } catch {
            Issue.record("replacement unexpectedly threw \(error)")
            return
        }

        let snapshot = try store.loadAll()
        #expect(snapshot.defaultProjectIDs == [workstream.id: second])
        #expect(snapshot.panes.isEmpty)
    }

    /// **R4.** Assigning None clears the raw column and reload omits the
    /// workstream from the sparse default map.
    ///
    /// Production edit that makes this fail: ignore nil or encode the text
    /// "nil" instead of SQL NULL.
    @Test func clearingADefaultWritesNullAndRemovesTheMapEntry() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
            try store.setDefaultProject(workstreamID: workstream.id, projectID: nil)
        } catch {
            Issue.record("clear unexpectedly threw \(error)")
            return
        }

        #expect(try store.loadAll().defaultProjectIDs.isEmpty)
        #expect(try await query(url.path, "SELECT defaultProjectId IS NULL FROM workstream WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';") == "1")
    }

    /// **R5.** Ordinary workstream mutations leave its default UUID alone.
    ///
    /// Production edit that makes this fail: rewrite the full row from a
    /// `WorkstreamRecord` that does not own the raw default column.
    @Test func renameAndCollapsePreserveTheDefault() async throws {
        let (database, _) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Before")
        let projectID = UUID()
        try insertProject(database, id: projectID)

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
        } catch {
            Issue.record("assignment unexpectedly threw \(error)")
            return
        }
        try store.rename(workstreamID: workstream.id, to: "After")
        try store.setCollapsed(workstreamID: workstream.id, true)

        let snapshot = try store.loadAll()
        #expect(snapshot.workstreams.first?.name == "After")
        #expect(snapshot.workstreams.first?.isCollapsed == true)
        #expect(snapshot.defaultProjectIDs == [workstream.id: projectID])
    }

    /// **R5, close/reopen half.** Window hosting changes and the durable
    /// closed marker never rewrite the independent raw default column.
    ///
    /// Production edit that makes this fail: include defaultProjectId in a
    /// window-state row rewrite or clear it when unhosting.
    @Test func closeAndReopenPreserveTheDefault() async throws {
        let (database, _) = try await openFreshWithManualColumn()
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)
        do {
            try workstreamStore.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
        } catch {
            Issue.record("assignment unexpectedly threw \(error)")
            return
        }
        let windows = WindowRegistry(store: GRDBWindowStore(queue: database.queue))
        windows.load()
        let window = windows.claimWindow()
        windows.host(workstream: workstream.id, in: window)
        try #require(windows.window(hosting: workstream.id) == window, "premise: the workstream was hosted")

        #expect(windows.closeWorkstream(workstream.id, in: window))
        windows.host(workstream: workstream.id, in: window)

        #expect(windows.window(hosting: workstream.id) == window)
        #expect(try workstreamStore.loadAll().defaultProjectIDs == [workstream.id: projectID])
    }

    /// **R8.** Deleting the referenced project lets SQLite set only the
    /// default column to NULL; the workstream itself survives and reload no
    /// longer exposes a default.
    ///
    /// Production edit that makes this fail: bypass the project-store DELETE,
    /// disable foreign-key enforcement for that delete, or make
    /// `GRDBWorkstreamStore.loadAll()` preserve the cleared default as a map
    /// entry. The migration descriptor's separate R8/SP2 test covers the
    /// declared SET NULL action itself.
    @Test func deletingTheDefaultProjectClearsTheDefaultAndKeepsTheWorkstream() async throws {
        let (database, _) = try await openFreshWithManualColumn()
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)
        do {
            try workstreamStore.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
        } catch {
            Issue.record("assignment unexpectedly threw \(error)")
            return
        }
        let projects = ProjectRegistry(store: GRDBProjectRegistryStore(queue: database.queue))
        projects.load()
        try #require(projects.record(id: projectID) != nil, "premise: the referenced project loaded")

        #expect(projects.remove(id: projectID) == .applied)

        let snapshot = try workstreamStore.loadAll()
        #expect(snapshot.workstreams.map(\.id) == [workstream.id])
        #expect(snapshot.defaultProjectIDs.isEmpty)
    }

    /// **R8/R14, workspace delete half.** A project delete through the
    /// production workspace hook reloads the SQLite-cleared default into
    /// memory, so the three quick actions disappear while Set Default
    /// Project remains, and an already-open menu click refuses before
    /// creating a pane or port.
    ///
    /// Production edit that makes this fail: omit `workstreams.load()`
    /// from `onDidRemoveProject`, retain quick actions after the sparse
    /// default map no longer contains the workstream, or resolve the
    /// deleted `ProjectRecord` captured by the menu.
    @Test func workspaceProjectDeleteReloadsTheClearedDefaultAndQuickActions() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)
        let seed = try await SQLite3CLI.run(
            url.path,
            "UPDATE workstream SET defaultProjectId = '\(projectID.uuidString.lowercased())' WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';"
        )
        try #require(seed.status == 0, "fixture premise: raw default assignment failed: \(seed.stderr)")
        var ports: [FakeChildProcessPort] = []

        let workspace = try PaneWorkspace(
            portFactory: {
                let port = FakeChildProcessPort()
                ports.append(port)
                return port
            },
            locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            databaseFileURL: url
        )
        workspace.loadPersistedState()
        try #require(workspace.registry.record(id: projectID) != nil, "premise: the project did not reload")
        try #require(workspace.workstreams.defaultProjectIDs == [workstream.id: projectID], "premise: the stored default did not reload")
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id])
        let panesBefore = workspace.panes.map(\.id)
        let portsBefore = ports.count

        #expect(workspace.deleteProject(id: projectID) == .applied)

        #expect(workspace.workstreams.defaultProjectIDs[workstream.id] == nil)
        let actions = WorkstreamMenuAction.groups(hasDormantPane: false, hasDefaultProject: false).flatMap { $0 }
        #expect(actions.contains(.defaultProject), "Set Default Project disappeared with its previous selection")
        #expect(!actions.contains(.newClaudePane))
        #expect(!actions.contains(.newCodexPane))
        #expect(!actions.contains(.newTerminalPane))
        #expect(workspace.openPaneInDefaultProject(workstreamID: workstream.id, cli: .shell, inWindow: window) == .refusedNoDefault)
        #expect(workspace.panes.map(\.id) == panesBefore)
        #expect(ports.count == portsBefore)
    }

    /// **R9.** Deleting a workstream removes the row carrying its default
    /// while the referenced project survives.
    ///
    /// Production edit that makes this fail: orphan a side-table default,
    /// or delete the project with the workstream.
    @Test func deletingAWorkstreamDeletesItsDefaultOnly() async throws {
        let (database, _) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let projectID = UUID()
        try insertProject(database, id: projectID)
        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: projectID)
        } catch {
            Issue.record("assignment unexpectedly threw \(error)")
            return
        }

        try store.deleteWorkstream(id: workstream.id)

        #expect(try store.loadAll().defaultProjectIDs.isEmpty)
        #expect(try GRDBProjectRegistryStore(queue: database.queue).load().projects.map(\.id) == [projectID])
    }

    /// **R13, refusal plus permit.** A live project accepts assignment; a
    /// project removed before a stale picker click does not become a
    /// phantom default.
    ///
    /// Production edit that makes this fail: disable foreign keys or accept
    /// a dangling project id in `setDefaultProject`.
    @Test func assignmentRefusesAProjectDeletedBeforeTheClick() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let live = UUID()
        let deleted = UUID()
        try insertProject(database, id: live, path: "/tmp/default-live")
        try insertProject(database, id: deleted, path: "/tmp/default-deleted")

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: live)
        } catch {
            Issue.record("permit: assigning the live project threw \(error)")
            return
        }
        let remove = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys = ON; DELETE FROM project WHERE id = '\(deleted.uuidString.lowercased())';")
        try #require(remove.status == 0, "premise: the stale project was not deleted: \(remove.stderr)")

        do {
            try store.setDefaultProject(workstreamID: workstream.id, projectID: deleted)
            Issue.record("a deleted project was accepted as the default")
        } catch WorkstreamStoreError.defaultProjectNotFound(let id, let projectID) {
            #expect(id == workstream.id)
            #expect(projectID == deleted)
        } catch {
            Issue.record("expected defaultProjectNotFound, got \(error)")
        }
        #expect(try store.loadAll().defaultProjectIDs == [workstream.id: live])
    }

    /// **R42, SP11, real-store atomicity.** Pane insertion and construction
    /// of the authoritative post-insert snapshot are one transaction: a
    /// malformed stored default makes snapshot construction throw, so the
    /// candidate pane row rolls back while an earlier permitted row remains.
    ///
    /// Production edit that makes this fail: return from the insert write
    /// transaction before snapshot construction and call `loadAll()` as a
    /// second operation.
    @Test func paneInsertSnapshotFailureRollsBackTheRealDatabaseRow() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let baseline = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/default-project-atomic-baseline",
            displayName: "Baseline",
            ordinal: 0
        )
        _ = try store.insertPane(baseline)
        try #require(
            try await query(url.path, "SELECT count(*) FROM pane WHERE id = '\(baseline.id.rawValue.uuidString.lowercased())';") == "1",
            "permit premise: an ordinary pane insert did not commit"
        )

        let corrupt = try await SQLite3CLI.run(
            url.path,
            "PRAGMA foreign_keys = OFF; UPDATE workstream SET defaultProjectId = 'not-a-uuid' WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';"
        )
        try #require(corrupt.status == 0, "fixture premise: malformed raw value was not written: \(corrupt.stderr)")
        try #require(
            try await query(url.path, "SELECT defaultProjectId FROM workstream WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';") == "not-a-uuid",
            "fixture premise: snapshot construction would not encounter the malformed default"
        )
        let candidate = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/default-project-atomic-candidate",
            displayName: "Candidate",
            ordinal: 1
        )

        var insertionThrew = false
        do {
            _ = try store.insertPane(candidate)
        } catch {
            insertionThrew = true
        }

        #expect(insertionThrew, "pane insertion returned before the malformed post-insert snapshot was constructed")
        #expect(
            try await query(url.path, "SELECT count(*) FROM pane WHERE id = '\(candidate.id.rawValue.uuidString.lowercased())';") == "0",
            "the candidate pane row survived its snapshot failure"
        )
        #expect(
            try await query(url.path, "SELECT count(*) FROM pane WHERE id = '\(baseline.id.rawValue.uuidString.lowercased())';") == "1",
            "the rollback removed the previously committed permit row"
        )
    }

    /// **SP4, present-but-invalid.** A malformed UUID in the raw column
    /// fails load instead of being silently omitted from the map. Its public
    /// error identifies only the affected workstream; it must not retain or
    /// render the malformed database text.
    ///
    /// Production edit that makes this fail: use `compactMap` or `try?` for
    /// UUID decoding; or add the raw malformed value to
    /// `invalidDefaultProjectID`'s public error payload or description.
    @Test func malformedStoredUUIDFailsClosed() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let seed = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys = OFF; UPDATE workstream SET defaultProjectId = 'not-a-uuid' WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';")
        try #require(seed.status == 0, "fixture premise: malformed raw value was not written: \(seed.stderr)")

        do {
            _ = try store.loadAll()
            Issue.record("a malformed default UUID loaded successfully")
        } catch {
            let description = String(describing: error)
            #expect(description.hasPrefix("invalidDefaultProjectID(workstreamID: "), "the malformed-default failure lost its stable identifier-only case")
            #expect(description.contains(workstream.id.rawValue.uuidString), "the malformed-default failure does not identify its workstream")
            #expect(!description.contains("value:"), "the malformed raw value remains a public error payload")
            #expect(!description.contains("not-a-uuid"), "the malformed raw database text is rendered by the public error")
        }
    }

    /// **SP4, dangling reference.** A syntactically valid UUID that names
    /// no registered project also fails load instead of enabling a stale
    /// quick-action surface.
    ///
    /// Production edit that makes this fail: validate only UUID syntax and
    /// never resolve the project row.
    @Test func danglingStoredProjectFailsClosed() async throws {
        let (database, url) = try await openFreshWithManualColumn()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let missing = UUID()
        let seed = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys = OFF; UPDATE workstream SET defaultProjectId = '\(missing.uuidString.lowercased())' WHERE id = '\(workstream.id.rawValue.uuidString.lowercased())';")
        try #require(seed.status == 0, "fixture premise: dangling raw value was not written: \(seed.stderr)")

        do {
            _ = try store.loadAll()
            Issue.record("a dangling default project loaded successfully")
        } catch WorkstreamStoreError.defaultProjectNotFound(let id, let projectID) {
            #expect(id == workstream.id)
            #expect(projectID == missing)
        } catch {
            Issue.record("expected defaultProjectNotFound, got \(error)")
        }
    }
}
