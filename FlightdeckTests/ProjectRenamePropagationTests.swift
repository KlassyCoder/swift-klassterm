import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice D: renaming a project
/// renames its panes (question 9 (a), rows P5, P6, P7, P11, P12; safety
/// property SP-12; defect D3).
///
/// The rule: a pane OF THAT PROJECT is renamed when its stored name equals
/// the old name (it becomes the new name) or starts with the old name plus
/// one space (that prefix is replaced). Any other name is untouched. Rows
/// are written in ONE `renamePanes` transaction, and live sessions change
/// only after it commits.
///
/// **Expected values are written out by hand** from plan section 5.4's
/// worked example, never computed by a copy of the rule.
///
/// **RED by design at the test-first commit:** `renameProject` returns
/// `.saveFailed("STUB")` and changes nothing; `WorkstreamRegistry
/// .renamePanes` and `GRDBWorkstreamStore.renamePanes` do nothing.
@MainActor
@Suite("Project rename propagates to panes (slice D)")
struct ProjectRenamePropagationTests {
    private typealias F = PerWindowWorkspaceFixture

    private static let notARepository = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)

    private struct Fixture {
        let workspace: PaneWorkspace
        let projectStore: StubProjectRegistryStore
        let workstreamStore: FakeWorkstreamStore
    }

    private func makeFixture(projects: [ProjectRecord], workstreamStore: FakeWorkstreamStore? = nil) throws -> Fixture {
        let workstreamStore = workstreamStore ?? FakeWorkstreamStore()
        let projectStore = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects))
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in Self.notARepository },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        return Fixture(workspace: workspace, projectStore: projectStore, workstreamStore: workstreamStore)
    }

    private func open(_ workspace: PaneWorkspace, projectID: UUID?, name: String, in workstream: WorkstreamID) throws -> PaneSession {
        let session = workspace.openPane(projectID: projectID, folderPath: F.makeTempDirectory(), displayName: name, workstreamID: workstream, select: false)
        try #require(session.state == .running, "fixture premise: the pane did not reach .running against its fake port")
        return session
    }

    private func rowName(_ store: FakeWorkstreamStore, _ id: PaneID) -> String? {
        store.panes.first { $0.id == id }?.displayName
    }

    // MARK: - P5

    /// **Row P5.** A rename to a padded name persists the trimmed name on
    /// the project, renames the matching pane's row, and updates its live
    /// session.
    ///
    /// Production edit that makes this fail: persisting the untrimmed
    /// name; skipping the pane-row write (D3: the rail reverts at
    /// relaunch); or skipping the live update.
    @Test func renamePersistsTheProjectAndItsPanes() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let workstream = try F.createWorkstream(fixture.workspace, "W")
        F.openWindow(fixture.workspace, hosting: [workstream])
        let pane = try open(fixture.workspace, projectID: project.id, name: "App", in: workstream)

        #expect(fixture.workspace.renameProject(id: project.id, to: "  Core  ") == .applied)

        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
        let savedNames = fixture.projectStore.snapshot.projects.map { $0.displayName }
        #expect(savedNames == ["Core"])
        #expect(rowName(fixture.workstreamStore, pane.id) == "Core")
        #expect(pane.displayName == "Core")
    }

    // MARK: - P6, P7

    /// **Rows P6 and P7, the match rule and its trailing-junk row.** Plan
    /// section 5.4's worked example, "App" to "Core", over live panes plus
    /// one dormant restored row: "App", "App Terminal" (dormant) and
    /// "App  X" are renamed; "Apple" (no space), "Custom" and "app"
    /// (case-sensitive) are not; another project's "App" and a projectless
    /// "App" are not (the rule is scoped to the project). Exactly one
    /// `renamePanes` call carries exactly the three renames.
    ///
    /// Production edit that makes this fail: matching `hasPrefix(old)`
    /// without the space ("Apple" becomes "Corele"); case-insensitive
    /// matching; renaming every pane of the project (today's
    /// `projectDidRename`, which erased " Terminal"); matching by name
    /// across projects; or renaming only live panes (the dormant row keeps
    /// "App Terminal").
    @Test func theMatchRuleAndItsTrailingJunk() throws {
        let app = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let other = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Other")
        let seeded = FakeWorkstreamStore()
        let seededWorkstream = try seeded.createWorkstream(name: "W")
        let dormantID = PaneID()
        try seeded.insertPane(PaneRecord(id: dormantID, workstreamId: seededWorkstream.id, projectId: app.id, folderPath: F.makeTempDirectory(), displayName: "App Terminal", cli: .shell, ordinal: 0))
        let fixture = try makeFixture(projects: [app, other], workstreamStore: seeded)
        let workspace = fixture.workspace
        let dormant = try #require(workspace.sessionForTesting(id: dormantID), "fixture premise: the seeded row restored")
        try #require(dormant.state == .dormant, "fixture premise: the restored pane is dormant, so only its row and snapshot can change")
        let workstream = seededWorkstream.id
        F.openWindow(workspace, hosting: [workstream])

        let exact = try open(workspace, projectID: app.id, name: "App", in: workstream)
        let apple = try open(workspace, projectID: app.id, name: "Apple", in: workstream)
        let custom = try open(workspace, projectID: app.id, name: "Custom", in: workstream)
        let twoSpaces = try open(workspace, projectID: app.id, name: "App  X", in: workstream)
        let lowercase = try open(workspace, projectID: app.id, name: "app", in: workstream)
        let otherProjects = try open(workspace, projectID: other.id, name: "App", in: workstream)
        let projectless = try open(workspace, projectID: nil, name: "App", in: workstream)

        #expect(workspace.renameProject(id: app.id, to: "Core") == .applied)

        #expect(exact.displayName == "Core")
        #expect(dormant.displayName == "Core Terminal")
        #expect(twoSpaces.displayName == "Core  X")
        #expect(apple.displayName == "Apple")
        #expect(custom.displayName == "Custom")
        #expect(lowercase.displayName == "app")
        #expect(otherProjects.displayName == "App")
        #expect(projectless.displayName == "App")

        #expect(rowName(fixture.workstreamStore, exact.id) == "Core")
        #expect(rowName(fixture.workstreamStore, dormantID) == "Core Terminal")
        #expect(rowName(fixture.workstreamStore, twoSpaces.id) == "Core  X")
        #expect(rowName(fixture.workstreamStore, apple.id) == "Apple")
        #expect(rowName(fixture.workstreamStore, otherProjects.id) == "App")

        let expected: [PaneID: String] = [exact.id: "Core", dormantID: "Core Terminal", twoSpaces.id: "Core  X"]
        #expect(fixture.workstreamStore.renamePanesCalls == [expected])
    }

    // MARK: - P11, SP-12

    /// **Row P11, property SP-12.** When the pane-row transaction fails
    /// after the project saved, the project stays renamed (the outcome is
    /// `.applied`, because that change committed), no pane is renamed live
    /// or on disk, and the failure reaches `workstreams.lastSaveError` (an
    /// existing banner).
    ///
    /// Production edit that makes this fail (mutation M-D4): updating
    /// `session.displayName` before, or regardless of, the row write; or
    /// swallowing the row failure without a banner.
    @Test func aFailedPaneRenameLeavesLivePanesUnchanged() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let workstream = try F.createWorkstream(fixture.workspace, "W")
        F.openWindow(fixture.workspace, hosting: [workstream])
        let pane = try open(fixture.workspace, projectID: project.id, name: "App", in: workstream)
        try #require(fixture.workspace.workstreams.lastSaveError == nil, "fixture premise: no save error before the rename")
        fixture.workstreamStore.renamePanesError = StubStoreError("fixture: pane rows locked")

        #expect(fixture.workspace.renameProject(id: project.id, to: "Core") == .applied)

        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "Core")
        #expect(fixture.workstreamStore.renamePanesCalls.count == 1, "the pane rows were never attempted, so this test did not reach the failure")
        #expect(pane.displayName == "App")
        #expect(rowName(fixture.workstreamStore, pane.id) == "App")
        let saveError = fixture.workspace.workstreams.lastSaveError
        #expect(saveError != nil)
        let banners = fixture.workspace.registryBanners
        let bannerShown = saveError.map { banners.contains($0) } ?? false
        #expect(bannerShown, "the pane-row failure reached no banner")
    }

    // MARK: - P12 (defect D3), real database

    private func makeTempDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-project-rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func makeDatabaseWorkspace(databaseURL: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in Self.notARepository },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: databaseURL
        )
    }

    /// **Row P12 (defect D3), over a real database.** After a rename, a
    /// second workspace over the same file (a relaunch) restores the new
    /// pane names: "App" became "Core", Open in Terminal's "App Terminal"
    /// became "Core Terminal", and "Custom" is unchanged. Before this
    /// slice only live sessions changed and `restorePanes` read the old
    /// `pane.displayName`.
    ///
    /// Production edit that makes this fail: a `renamePanes` that updates
    /// memory but writes no row; or `renameProject` skipping it.
    @Test func renamedPaneNamesSurviveAReload() throws {
        let url = try makeTempDatabaseURL()
        let first = try makeDatabaseWorkspace(databaseURL: url)
        first.loadPersistedState()
        try #require(!first.database.isReadOnly && first.database.openWarning == nil, "fixture premise: a fresh database opens clean and writable")
        let workstream = try F.createWorkstream(first, "W")
        let window = F.openWindow(first, hosting: [workstream])
        guard case .success(let project) = first.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "App") else {
            Issue.record("fixture premise: addProject failed on a fresh database")
            return
        }
        let main = first.openPane(record: project, workstreamID: workstream, select: false)
        try #require(main.state == .running, "fixture premise: the pane is running")
        guard case .openedTerminal(let terminalID) = first.performPaneAction(.openTerminalHere, paneID: main.id, inWindow: window) else {
            Issue.record("fixture premise: Open in Terminal did not open a pane")
            return
        }
        try #require(first.sessionForTesting(id: terminalID)?.displayName == "App Terminal", "fixture premise: the terminal pane is named from its source")
        let custom = first.openPane(projectID: project.id, folderPath: project.folderPath, displayName: "Custom", workstreamID: workstream, select: false)

        #expect(first.renameProject(id: project.id, to: "Core") == .applied)

        let second = try makeDatabaseWorkspace(databaseURL: url)
        second.loadPersistedState()
        #expect(second.registry.record(id: project.id)?.displayName == "Core")
        #expect(second.sessionForTesting(id: main.id)?.displayName == "Core")
        #expect(second.sessionForTesting(id: terminalID)?.displayName == "Core Terminal")
        #expect(second.sessionForTesting(id: custom.id)?.displayName == "Custom")
    }

    // MARK: - renamePanes itself

    /// **Section 5.4's `WorkstreamRegistry.renamePanes`.** One store call
    /// carrying every name, then a reload, so the registry's rows show the
    /// new names.
    ///
    /// Production edit that makes this fail: one store call per pane (not
    /// one transaction); or no reload after the write.
    @Test func theRegistryRenamesPanesInOneStoreCallAndReloads() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "W")
        let first = PaneID()
        let second = PaneID()
        let untouched = PaneID()
        try store.insertPane(PaneRecord(id: first, workstreamId: workstream.id, projectId: nil, folderPath: "/a", displayName: "A", ordinal: 0))
        try store.insertPane(PaneRecord(id: second, workstreamId: workstream.id, projectId: nil, folderPath: "/b", displayName: "B", ordinal: 1))
        try store.insertPane(PaneRecord(id: untouched, workstreamId: workstream.id, projectId: nil, folderPath: "/c", displayName: "C", ordinal: 2))
        let registry = WorkstreamRegistry(store: store)
        registry.load()

        try registry.renamePanes([first: "A2", second: "B2"])

        let expected: [PaneID: String] = [first: "A2", second: "B2"]
        #expect(store.renamePanesCalls == [expected])
        let rows = registry.panesByWorkstream[workstream.id] ?? []
        let names = rows.map { $0.displayName }
        #expect(names == ["A2", "B2", "C"])
    }

    /// **Section 5.4: read-only throws `.readOnly`** and reaches no store.
    /// The permit is the test above.
    ///
    /// Production edit that makes this fail: returning silently when
    /// read-only (the caller would believe the rows were written).
    @Test func aReadOnlyRegistryRefusesRenamePanes() throws {
        let store = FakeWorkstreamStore()
        let registry = WorkstreamRegistry(store: store, isReadOnly: true)
        registry.load()

        do {
            try registry.renamePanes([PaneID(): "X"])
            Issue.record("expected WorkstreamRegistryError.readOnly to be thrown")
        } catch WorkstreamRegistryError.readOnly {
            // expected
        } catch {
            Issue.record("expected WorkstreamRegistryError.readOnly, got \(error)")
        }
        #expect(store.renamePanesCalls.isEmpty)
    }

    /// **Section 5.4's `GRDBWorkstreamStore.renamePanes`, over a real
    /// database.** The named rows change and the others do not.
    ///
    /// Production edit that makes this fail: an `UPDATE` keyed on the
    /// wrong column, or none.
    @Test func theDatabaseStoreRenamesExactlyTheNamedRows() throws {
        let database = try FlightdeckDatabase.open(fileURL: try makeTempDatabaseURL(), legacyRegistryURL: nil)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "W")
        let renamed = PaneID()
        let kept = PaneID()
        try store.insertPane(PaneRecord(id: renamed, workstreamId: workstream.id, projectId: nil, folderPath: "/a", displayName: "App", ordinal: 0))
        try store.insertPane(PaneRecord(id: kept, workstreamId: workstream.id, projectId: nil, folderPath: "/b", displayName: "Custom", ordinal: 1))

        try store.renamePanes([renamed: "Core"])

        let rows = try store.loadAll().panes
        let renamedRow = rows.first { $0.id == renamed }
        let keptRow = rows.first { $0.id == kept }
        #expect(renamedRow?.displayName == "Core")
        #expect(keptRow?.displayName == "Custom")
    }
}
