import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice D: the Projects window's
/// model verbs (plan section 2.4 rows P2-P27 and R-P1, safety properties
/// SP-9, SP-10 and SP-11, defects D1, D2 and D5).
///
/// **Every child here is `FakeChildProcessPort`**: nothing forks or
/// signals. Git is never run: branch probes are scripted closures and the
/// worktree service is `ScriptedGitWorktreeService`.
///
/// **Two fixture kinds, chosen per row.** Most rows use the in-memory
/// `PaneWorkspace.init` branch over `StubProjectRegistryStore` (whose
/// `saveError` scripts a failed save, and which enforces NO uniqueness, so
/// SP-11's in-memory check is the only thing between a folder edit and two
/// records with one path) and `FakeWorkstreamStore`. Rows whose defect
/// only a real foreign key or a real read-only database shows (P21, and
/// the workspace-level read-only row) open a real database file through
/// `PaneWorkspace(databaseFileURL:)`, the production init path.
///
/// **RED by design at the test-first commit.** Every slice D verb is a
/// stub returning `.saveFailed("STUB")`; `ProjectRegistry.rename/remove`
/// keep their pre-slice bodies (mutate memory, fire both hooks, never
/// refuse); `projectDeletionImpact` returns `Int.max` counts;
/// `clampedScope` returns an id no registry holds.
///
/// **Project Settings Modal (2026-11-24, batch B5) deleted
/// `environmentScopeClampsToGlobalWhenItsProjectIsGone`.** It called
/// `EnvironmentSettingsView.clampedScope`, which plan step 11 deletes (the
/// Settings Environment tab is global-only; a project's variables are
/// edited in the project modal, whose scope is never optional), so it
/// would stop compiling. Its replacements are
/// `ProjectSettingsSourceScanTests.settingsEnvironmentEditsOnlyGlobalVariables`
/// (P28) and the model's deleted-project refusal (P24, B3).
@MainActor
@Suite("Project management (Workstream Close and Project Manager, slice D)")
struct ProjectManagementTests {
    private typealias F = PerWindowWorkspaceFixture

    private static let notARepository = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)

    /// A save failure whose text a test can find inside `.saveFailed(_:)`'s
    /// reason: the stub's `"STUB"` never contains it, and a correct
    /// implementation that folds the thrown error into the reason always
    /// does.
    private static let diskFullText = "fixture: disk full"

    // MARK: - Fixtures

    private struct Fixture {
        let workspace: PaneWorkspace
        let projectStore: StubProjectRegistryStore
        let workstreamStore: FakeWorkstreamStore
    }

    /// The in-memory branch, with a pre-seeded project snapshot and
    /// workstream store, loaded (`loadPersistedState`, so a seeded pane row
    /// restores `.dormant`). `loadError` sends the registry read-only
    /// through `ProjectRegistry.load()`'s fail-closed catch (R11).
    private func makeFixture(
        projects: [ProjectRecord] = [],
        workstreamStore: FakeWorkstreamStore? = nil,
        branchProbe: ((String) async -> GitBranchProbe.Info)? = nil,
        loadError: Error? = nil
    ) throws -> Fixture {
        let projectStore = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects))
        projectStore.loadError = loadError
        let workstreamStore = workstreamStore ?? FakeWorkstreamStore()
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            worktreeStore: InMemoryWorktreeStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: branchProbe ?? { _ in Self.notARepository },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        return Fixture(workspace: workspace, projectStore: projectStore, workstreamStore: workstreamStore)
    }

    /// A hosted, laid-out workstream, so an opened pane spawns at once.
    private func hostedWorkstream(_ workspace: PaneWorkspace) throws -> (workstream: WorkstreamID, window: WindowID) {
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        return (workstream, window)
    }

    private func openRunning(_ workspace: PaneWorkspace, project: ProjectRecord, name: String? = nil, in workstream: WorkstreamID) throws -> PaneSession {
        let session = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: name ?? project.displayName, workstreamID: workstream, select: false)
        try #require(session.state == .running, "fixture premise: the pane did not reach .running against its fake port")
        return session
    }

    private func makeTempDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-project-management-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    /// The production init path over a real database file: no registry or
    /// workstream store injected, so foreign keys and `ON DELETE SET NULL`
    /// are SQLite's own. Git is scripted with no executable.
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

    private func makeFile() throws -> String {
        let path = F.makeTempDirectory() + "/plain-file.txt"
        try #require(FileManager.default.createFile(atPath: path, contents: Data("x".utf8)), "fixture premise: could not create the plain file")
        return path
    }

    /// A directory this process cannot read (mode 000). The premise check
    /// is what makes the `.unreadable` row discriminate: under a user that
    /// could still read it (root), the row would test nothing.
    private func makeUnreadableDirectory() throws -> String {
        let path = F.makeTempDirectory()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        try #require(!FileManager.default.isReadableFile(atPath: path), "fixture premise: a mode-000 directory is still readable by this process")
        return path
    }

    private func restoreReadable(_ path: String) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// Counts calls through a registry hook while calling the workspace's
    /// own installed closure through (fixture 6.2).
    private final class HookCounter {
        var willRemove = 0
        var didRemove = 0
    }

    private func countHooks(_ registry: ProjectRegistry) throws -> HookCounter {
        let counter = HookCounter()
        let installedWill = try #require(registry.onWillRemoveProject, "fixture premise: the workspace installs onWillRemoveProject, so the wrapper calls through to it")
        let installedDid = try #require(registry.onDidRemoveProject, "fixture premise: the workspace installs onDidRemoveProject, so the wrapper calls through to it")
        registry.onWillRemoveProject = { id in
            counter.willRemove += 1
            installedWill(id)
        }
        registry.onDidRemoveProject = { id in
            counter.didRemove += 1
            installedDid(id)
        }
        return counter
    }

    // MARK: - P2, P3, P4: create

    /// **Row P2, the permit.** Creating a project for a fresh folder
    /// registers it under the given name at its canonical path, persists
    /// it, and opens no pane (unlike the chooser's "Add Folder…").
    ///
    /// Production edit that makes this fail: `createProject` opening a
    /// pane; or skipping the persist.
    @Test func createAddsAFolderAndOpensNoPane() throws {
        let fixture = try makeFixture()
        let folder = F.makeTempDirectory()
        try #require(!folder.hasSuffix("/") && !folder.contains("/./"), "fixture premise: the folder is already written canonically, so it is its own expected value")

        let outcome = fixture.workspace.createProject(folderPath: folder, displayName: "App")

        #expect(outcome == .applied)
        let paths = fixture.workspace.registry.projects.map { $0.folderPath }
        let names = fixture.workspace.registry.projects.map { $0.displayName }
        #expect(paths == [folder])
        #expect(names == ["App"])
        let savedPaths = fixture.projectStore.snapshot.projects.map { $0.folderPath }
        #expect(savedPaths == [folder])
        #expect(fixture.workspace.panes.isEmpty)
    }

    /// **Row P2, the refusal.** Unlike `addProject` (which silently returns
    /// the existing record), `createProject` refuses an already-registered
    /// canonical path, naming the project that holds it, and writes
    /// nothing.
    ///
    /// Production edit that makes this fail: `createProject` forwarding to
    /// `addProject` and treating its `.success(existing)` as `.applied`.
    @Test func createRefusesAnAlreadyRegisteredFolderByName() throws {
        let folder = F.makeTempDirectory()
        let fixture = try makeFixture(projects: [ProjectRecord(folderPath: folder, displayName: "App")])
        try #require(fixture.workspace.registry.projects.count == 1, "fixture premise: the seeded project loaded")
        let savesBefore = fixture.projectStore.saveCallCount

        let outcome = fixture.workspace.createProject(folderPath: folder, displayName: "Other")

        #expect(outcome == .refusedAlreadyRegistered(existingDisplayName: "App"))
        let names = fixture.workspace.registry.projects.map { $0.displayName }
        #expect(names == ["App"])
        #expect(fixture.projectStore.saveCallCount == savesBefore)
    }

    /// **Row P2, validation.** A missing path, a plain file and an
    /// unreadable directory are each refused with `addProject`'s own error
    /// and the path, and nothing is registered or written.
    ///
    /// Production edit that makes this fail: dropping any of the three
    /// checks (the path would register).
    @Test func createRefusesAnInvalidFolder() throws {
        let fixture = try makeFixture()
        let missing = F.makeTempDirectory() + "/missing"
        let file = try makeFile()
        let unreadable = try makeUnreadableDirectory()
        defer { restoreReadable(unreadable) }

        #expect(fixture.workspace.createProject(folderPath: missing, displayName: "M") == .refusedFolder(.notFound, path: missing))
        #expect(fixture.workspace.createProject(folderPath: file, displayName: "F") == .refusedFolder(.notADirectory, path: file))
        #expect(fixture.workspace.createProject(folderPath: unreadable, displayName: "U") == .refusedFolder(.unreadable, path: unreadable))
        #expect(fixture.workspace.registry.projects.isEmpty)
        #expect(fixture.projectStore.saveCallCount == 0)
    }

    /// **Row P3 (D1's create half).** A read-only registry (here reached
    /// through `load()`'s fail-closed catch, R11) refuses a create before
    /// appending anything in memory. The permit is
    /// `createAddsAFolderAndOpensNoPane` on a writable registry.
    ///
    /// Production edit that makes this fail: `createProject` calling
    /// `addProject`, which appends in memory and whose `persist()` returns
    /// silently when read-only.
    @Test func createUnderReadOnlyChangesNothing() throws {
        let fixture = try makeFixture(loadError: StubStoreError("fixture: unreadable registry"))
        try #require(fixture.workspace.registry.isReadOnly, "fixture premise: a failed load leaves the registry read-only")

        let outcome = fixture.workspace.createProject(folderPath: F.makeTempDirectory(), displayName: "App")

        #expect(outcome == .refusedReadOnly)
        #expect(fixture.workspace.registry.projects.isEmpty)
        #expect(fixture.projectStore.saveCallCount == 0)
    }

    /// **Row P4, the canonical-path trailing-junk row.** `p/`, `./p` and
    /// `q/../p` all name the registered `p` and are refused as duplicates;
    /// `p ` (trailing space) is a different path, refused while it does
    /// not exist and created once it does. Expected paths are built from
    /// the root string by hand, never through the production canonicaliser.
    ///
    /// Production edit that makes this fail: comparing the raw path
    /// against the registry (the three spellings would register); or
    /// trimming whitespace from the path (`p ` would read as `p`).
    @Test func canonicalisationTrailingJunk() throws {
        let root = F.makeTempDirectory()
        try #require(!root.hasSuffix("/") && !root.contains("/./") && !root.contains("/../"), "fixture premise: the root is canonical, so root + \"/p\" is the canonical p")
        let p = root + "/p"
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/q", withIntermediateDirectories: true)
        let fixture = try makeFixture(projects: [ProjectRecord(folderPath: p, displayName: "P")])
        let seededPaths = fixture.workspace.registry.projects.map { $0.folderPath }
        try #require(seededPaths == [p], "fixture premise: p is registered at its canonical path")

        for spelling in [root + "/p/", root + "/./p", root + "/q/../p"] {
            #expect(fixture.workspace.createProject(folderPath: spelling, displayName: "Dup") == .refusedAlreadyRegistered(existingDisplayName: "P"), "a non-canonical spelling of a registered folder was not refused as a duplicate")
        }
        #expect(fixture.workspace.registry.projects.count == 1)

        let spaced = root + "/p "
        #expect(fixture.workspace.createProject(folderPath: spaced, displayName: "Spaced") == .refusedFolder(.notFound, path: spaced))
        try FileManager.default.createDirectory(atPath: spaced, withIntermediateDirectories: true)
        #expect(fixture.workspace.createProject(folderPath: spaced, displayName: "Spaced") == .applied)
        let paths = fixture.workspace.registry.projects.map { $0.folderPath }
        #expect(paths == [p, spaced])
    }

    // MARK: - P8, P9, P10: rename refusals

    /// **Row P8.** An empty or whitespace-only name is refused, and
    /// nothing is written to either store. The permit is
    /// `ProjectRenamePropagationTests.renamePersistsTheProjectAndItsPanes`.
    ///
    /// Production edit that makes this fail: renaming to the untrimmed
    /// input; or checking emptiness before trimming.
    @Test func anEmptyNameIsRefused() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let (workstream, _) = try hostedWorkstream(fixture.workspace)
        let pane = try openRunning(fixture.workspace, project: project, in: workstream)
        let savesBefore = fixture.projectStore.saveCallCount

        for name in ["", "   ", "\t\n"] {
            #expect(fixture.workspace.renameProject(id: project.id, to: name) == .refusedEmptyName, "an empty or whitespace name was not refused")
        }
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "App")
        #expect(pane.displayName == "App")
        #expect(fixture.projectStore.saveCallCount == savesBefore)
        #expect(fixture.workstreamStore.renamePanesCalls.isEmpty)
    }

    /// **Row P9 (defect D1), at the registry.** A read-only registry
    /// refuses a rename before mutating, and says so in `lastSaveError`
    /// (before this slice it renamed in memory, `persist()` returned
    /// silently, and the rename reverted at relaunch). Paired permit in the
    /// same body: a writable registry applies and persists.
    ///
    /// Production edit that makes this fail: mutating `projects` before
    /// the read-only guard; or refusing without setting `lastSaveError`.
    @Test func renameUnderReadOnlyChangesNothingInMemory() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let snapshot = ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])

        let readOnlyStore = StubProjectRegistryStore(snapshot: snapshot)
        let readOnly = ProjectRegistry(store: readOnlyStore, isReadOnly: true)
        readOnly.load()
        try #require(readOnly.isReadOnly && readOnly.record(id: project.id)?.displayName == "App" && readOnly.lastSaveError == nil, "fixture premise: a loaded, read-only registry holding App with no save error")

        #expect(readOnly.rename(id: project.id, to: "Core") == .refusedReadOnly)
        #expect(readOnly.record(id: project.id)?.displayName == "App")
        #expect(readOnly.lastSaveError != nil)
        #expect(readOnlyStore.saveCallCount == 0)

        let writableStore = StubProjectRegistryStore(snapshot: snapshot)
        let writable = ProjectRegistry(store: writableStore)
        writable.load()
        #expect(writable.rename(id: project.id, to: "Core") == .applied)
        #expect(writable.record(id: project.id)?.displayName == "Core")
        let savedNames = writableStore.snapshot.projects.map { $0.displayName }
        #expect(savedNames == ["Core"])
    }

    /// **Row P10, both layers.** When the project save fails, the
    /// registry rolls back to its pre-mutation snapshot and reports
    /// `.saveFailed` carrying the store's error; through the workspace, no
    /// pane is renamed, live or on disk.
    ///
    /// Production edit that makes this fail: no rollback in
    /// `ProjectRegistry.rename` (memory keeps "Core"); or `renameProject`
    /// renaming panes before, or regardless of, the project save.
    @Test func aFailedRenameRollsBackAndRenamesNoPane() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")

        let store = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project]))
        let registry = ProjectRegistry(store: store)
        registry.load()
        store.saveError = StubStoreError(Self.diskFullText)
        let registryOutcome = registry.rename(id: project.id, to: "Core")
        if case .saveFailed(let reason) = registryOutcome {
            #expect(reason.contains(Self.diskFullText), "the registry's saveFailed reason does not carry the store's error")
        } else {
            Issue.record("registry.rename under a failing save returned \(registryOutcome), not .saveFailed")
        }
        #expect(registry.record(id: project.id)?.displayName == "App")
        #expect(registry.lastSaveError != nil)

        let fixture = try makeFixture(projects: [project])
        let (workstream, _) = try hostedWorkstream(fixture.workspace)
        let pane = try openRunning(fixture.workspace, project: project, in: workstream)
        fixture.projectStore.saveError = StubStoreError(Self.diskFullText)

        let outcome = fixture.workspace.renameProject(id: project.id, to: "Core")

        if case .saveFailed(let reason) = outcome {
            #expect(reason.contains(Self.diskFullText), "renameProject's saveFailed reason does not carry the store's error")
        } else {
            Issue.record("renameProject under a failing save returned \(outcome), not .saveFailed")
        }
        #expect(fixture.workspace.registry.record(id: project.id)?.displayName == "App")
        #expect(pane.displayName == "App")
        #expect(fixture.workstreamStore.renamePanesCalls.isEmpty)
        let rowNames = fixture.workstreamStore.panes.map { $0.displayName }
        #expect(rowNames == ["App"])
    }

    // MARK: - P13-P18: folder edits

    /// **Row P13.** A folder edit changes only the project's `folderPath`,
    /// persisted. Panes keep their own folder (Rule 4), keep running, and
    /// their rows keep theirs. Availability is rescanned: the old folder was
    /// deleted, so the project read `.missing` before and `.available`
    /// after.
    ///
    /// Production edit that makes this fail: re-pointing the project's
    /// panes at the new folder; or skipping `rescanAvailability()`.
    @Test func changingTheFolderMovesNoPane() throws {
        let oldFolder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: oldFolder, displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let (workstream, _) = try hostedWorkstream(fixture.workspace)
        let pane = try openRunning(fixture.workspace, project: project, in: workstream)
        try FileManager.default.removeItem(atPath: oldFolder)
        fixture.workspace.registry.rescanAvailability()
        try #require(fixture.workspace.registry.availability(for: project.id) == .missing, "fixture premise: the old folder reads missing")

        let outcome = fixture.workspace.changeProjectFolder(id: project.id, to: newFolder)

        #expect(outcome == .applied)
        #expect(fixture.workspace.registry.record(id: project.id)?.folderPath == newFolder)
        let savedPaths = fixture.projectStore.snapshot.projects.map { $0.folderPath }
        #expect(savedPaths == [newFolder])
        #expect(fixture.workspace.registry.availability(for: project.id) == .available)
        #expect(pane.identity.folderPath == oldFolder)
        #expect(pane.state == .running)
        #expect(try F.port(for: pane).signals.isEmpty)
        let rowFolders = fixture.workstreamStore.panes.map { $0.folderPath }
        #expect(rowFolders == [oldFolder])
    }

    /// **Row P13, the branch.** After a folder edit, the project's
    /// `defaultBranch` is re-probed at the NEW folder. The probe is
    /// scripted (the new folder answers `trunk`), so the only way the old
    /// `old-branch` becomes `trunk` is a probe of the new path. Waits up to
    /// 5 s because the probe is async.
    ///
    /// Production edit that makes this fail: never re-probing after a
    /// folder change (the stale `old-branch` stays).
    @Test func changingTheFolderReprobesItsBranch() async throws {
        let oldFolder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let recorder = ProbeRecorder()
        recorder.answer(GitBranchProbe.Info(isRepository: true, currentBranch: "feature", defaultBranch: "trunk", probeFailed: false), for: newFolder)
        let project = ProjectRecord(folderPath: oldFolder, displayName: "App", defaultBranch: "old-branch")
        let fixture = try makeFixture(projects: [project], branchProbe: recorder.probe)
        try #require(fixture.workspace.registry.record(id: project.id)?.defaultBranch == "old-branch", "fixture premise: the seeded branch loaded")

        #expect(fixture.workspace.changeProjectFolder(id: project.id, to: newFolder) == .applied)

        let deadline = Date().addingTimeInterval(5)
        while fixture.workspace.registry.record(id: project.id)?.defaultBranch != "trunk", Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(fixture.workspace.registry.record(id: project.id)?.defaultBranch == "trunk")
        #expect(recorder.pathsAsked.contains(newFolder))
    }

    /// **Row P14, safety property SP-11.** Pointing a project at another
    /// project's folder, in any spelling, is refused naming that project,
    /// and nothing is written. The stub store enforces no uniqueness, so
    /// without the in-memory check the registry would hold two records with
    /// one path.
    ///
    /// Production edit that makes this fail (mutation M-D3): removing the
    /// duplicate check in `ProjectRegistry.changeFolder`.
    @Test func changingToAnotherProjectsFolderIsRefused() throws {
        let appFolder = F.makeTempDirectory()
        let libFolder = F.makeTempDirectory()
        let app = ProjectRecord(folderPath: appFolder, displayName: "App")
        let lib = ProjectRecord(folderPath: libFolder, displayName: "Lib")
        let store = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [app, lib]))
        let registry = ProjectRegistry(store: store)
        registry.load()

        #expect(registry.changeFolder(id: app.id, to: libFolder + "/") == .refusedAlreadyRegistered(existingDisplayName: "Lib"))

        #expect(registry.record(id: app.id)?.folderPath == appFolder)
        let paths = registry.projects.map { $0.folderPath }
        #expect(Set(paths).count == paths.count, "two projects share one folder path")
        #expect(store.saveCallCount == 0)
    }

    /// **Rows P15 and P16, with the permit.** A missing path, a file and an
    /// unreadable directory are refused with the path and nothing written
    /// (P15). The project's own folder in any canonical spelling is
    /// `.applied` with no write (P16). A missing id is `.refusedNotFound`.
    /// The permit: a real, free folder applies and persists.
    ///
    /// Production edit that makes this fail: skipping validation; writing
    /// on a no-op change; or comparing the no-op raw rather than
    /// canonically (`A/` would read as another project's folder, or as a
    /// change).
    @Test func changingToAnInvalidFolderIsRefused() throws {
        let folder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: folder, displayName: "App")
        let store = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project]))
        let registry = ProjectRegistry(store: store)
        registry.load()
        let missing = F.makeTempDirectory() + "/missing"
        let file = try makeFile()
        let unreadable = try makeUnreadableDirectory()
        defer { restoreReadable(unreadable) }

        #expect(registry.changeFolder(id: project.id, to: missing) == .refusedFolder(.notFound, path: missing))
        #expect(registry.changeFolder(id: project.id, to: file) == .refusedFolder(.notADirectory, path: file))
        #expect(registry.changeFolder(id: project.id, to: unreadable) == .refusedFolder(.unreadable, path: unreadable))
        #expect(registry.changeFolder(id: UUID(), to: newFolder) == .refusedNotFound)
        #expect(registry.record(id: project.id)?.folderPath == folder)
        #expect(store.saveCallCount == 0)

        for spelling in [folder + "/", folder + "/.", folder + "/./"] {
            #expect(registry.changeFolder(id: project.id, to: spelling) == .applied, "the project's own folder in another spelling was not a no-op")
        }
        #expect(store.saveCallCount == 0, "a no-op folder change wrote to the store")

        #expect(registry.changeFolder(id: project.id, to: newFolder) == .applied)
        #expect(registry.record(id: project.id)?.folderPath == newFolder)
        let savedPaths = store.snapshot.projects.map { $0.folderPath }
        #expect(savedPaths == [newFolder])
    }

    /// **Row P18 (D1 for folder edits).** Read-only: refused before
    /// mutating, with `lastSaveError` set. Failed save: rolled back, with
    /// the store's error in the reason.
    ///
    /// Production edit that makes this fail: mutating before the
    /// read-only guard; or no rollback after a failed save.
    @Test func aFolderChangeUnderReadOnlyOrAFailedSaveChangesNothing() throws {
        let folder = F.makeTempDirectory()
        let newFolder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: folder, displayName: "App")
        let snapshot = ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])

        let readOnlyStore = StubProjectRegistryStore(snapshot: snapshot)
        let readOnly = ProjectRegistry(store: readOnlyStore, isReadOnly: true)
        readOnly.load()
        #expect(readOnly.changeFolder(id: project.id, to: newFolder) == .refusedReadOnly)
        #expect(readOnly.record(id: project.id)?.folderPath == folder)
        #expect(readOnly.lastSaveError != nil)
        #expect(readOnlyStore.saveCallCount == 0)

        let failingStore = StubProjectRegistryStore(snapshot: snapshot)
        let failing = ProjectRegistry(store: failingStore)
        failing.load()
        failingStore.saveError = StubStoreError(Self.diskFullText)
        let outcome = failing.changeFolder(id: project.id, to: newFolder)
        if case .saveFailed(let reason) = outcome {
            #expect(reason.contains(Self.diskFullText), "changeFolder's saveFailed reason does not carry the store's error")
        } else {
            Issue.record("changeFolder under a failing save returned \(outcome), not .saveFailed")
        }
        #expect(failing.record(id: project.id)?.folderPath == folder)
        #expect(failing.lastSaveError != nil)
    }

    /// **Row P17, with its permit.** A project whose folder is a live
    /// worktree (a record in any state but `.removed` at that path) cannot
    /// be re-pointed: a worktree is moved with git. A project over a
    /// `.removed` worktree's old path can.
    ///
    /// Production edit that makes this fail: no worktree check (the edit
    /// applies); or checking every record including `.removed` ones (the
    /// permit is refused).
    @Test func aWorktreeProjectsFolderCannotBeChanged() throws {
        // Every path comes from one `StableScratch` root, whose raw,
        // standardized and canonical spellings are the same string (see
        // that type). The worktree record and its project therefore agree
        // however production canonicalises either side, before and after
        // Amendment 5's canonical comparison.
        let scratch = try StableScratch()
        let worktreeFolder = try scratch.directory("worktree")
        let staleFolder = try scratch.directory("stale")
        let destination = try scratch.directory("destination")
        let worktreeProject = ProjectRecord(folderPath: worktreeFolder, displayName: "App feature-x")
        let staleProject = ProjectRecord(folderPath: staleFolder, displayName: "Old wt")
        let fixture = try makeFixture(projects: [worktreeProject, staleProject])
        let repo = F.makeTempDirectory()
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: worktreeFolder, branch: "feature-x", state: .active)) != nil, "fixture premise: the active worktree record was stored")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: staleFolder, branch: "gone", state: .removed)) != nil, "fixture premise: the removed worktree record was stored")

        #expect(fixture.workspace.changeProjectFolder(id: worktreeProject.id, to: destination) == .refusedWorktreeFolder(branch: "feature-x"))
        #expect(fixture.workspace.registry.record(id: worktreeProject.id)?.folderPath == worktreeFolder)

        #expect(fixture.workspace.changeProjectFolder(id: staleProject.id, to: destination) == .applied)
        #expect(fixture.workspace.registry.record(id: staleProject.id)?.folderPath == destination)
    }

    // MARK: - Amendment 5 (slice D review)

    /// Scratch directories under one root whose three spellings coincide:
    /// the raw path, `standardizedFileURL.path` (what `ProjectRecord`
    /// stores) and `realpath(3)` (what `createWorktreePane` stores for a
    /// worktree) are the same string. A temporary directory cannot be used
    /// for this: `/var` is a symlink to `/private/var`, `realpath` adds
    /// `/private`, and `standardizedFileURL` strips it again, so a project
    /// and a worktree record for ONE directory end up spelled differently
    /// (the red at `8949c57`). The root is under the user's Caches folder,
    /// outside `/private`; both premises are checked, so a host where that
    /// is not true fails here by name rather than on a spelling mismatch
    /// deep in a test. The whole tree is removed when the value goes out
    /// of scope.
    private final class StableScratch {
        let root: String

        init() throws {
            let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first, "fixture premise: no user Caches directory")
            let candidate = caches
                .appendingPathComponent("com.klassconcepts.Flightdeck.tests", isDirectory: true)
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

        /// A new directory `<root>/<name>` (intermediate directories
        /// included).
        func directory(_ name: String) throws -> String {
            let path = root + "/" + name
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return path
        }

        deinit {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    /// **Row R5-1a (Amendment 5, finding 1).** A create whose save fails
    /// reports it and leaves nothing behind: the outcome is
    /// `.saveFailed(<store error>)` (never `.applied`, never
    /// `.refusedFolder`), the project list and availability keys are as
    /// before, and the message is the pinned literal. The permit is
    /// `createAddsAFolderAndOpensNoPane`.
    ///
    /// Production edit that makes this fail (mutation M-R5-1): no rollback
    /// in `addProject` (the create reads `.applied`); or mapping
    /// `.failure(.saveFailed)` to `.refusedFolder`.
    @Test func createUnderAFailingSaveRollsBackAndSaysSo() throws {
        let existing = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Existing")
        let fixture = try makeFixture(projects: [existing])
        let idsBefore = fixture.workspace.registry.projects.map { $0.id }
        let availabilityKeysBefore = Set(fixture.workspace.registry.availability.keys)
        try #require(idsBefore == [existing.id], "fixture premise: one seeded project")
        fixture.projectStore.saveError = StubStoreError(Self.diskFullText)

        let outcome = fixture.workspace.createProject(folderPath: F.makeTempDirectory(), displayName: "New")

        #expect(outcome == .saveFailed(Self.diskFullText))
        let idsAfter = fixture.workspace.registry.projects.map { $0.id }
        #expect(idsAfter == idsBefore)
        #expect(Set(fixture.workspace.registry.availability.keys) == availabilityKeysBefore)
        #expect(outcome.message == "The change could not be saved: fixture: disk full")
    }

    /// **Row R5-3a (Amendment 5, finding 3).** Pointing a project AT a live
    /// worktree's folder is refused with the target-side outcome, and the
    /// project keeps its folder. There is no project at the worktree's
    /// folder (the state P24 leaves behind). Before the fix only the source
    /// side was checked, so this applied. The paired permit is R5-3c.
    ///
    /// Production edit that makes this fail (mutation M-R5-3a): dropping
    /// the target check.
    @Test func changingAProjectOntoALiveWorktreesFolderIsRefused() throws {
        let scratch = try StableScratch()
        let worktreeFolder = try scratch.directory("worktree")
        let folder = try scratch.directory("project")
        let project = ProjectRecord(folderPath: folder, displayName: "App")
        try #require(project.folderPath == folder, "fixture premise: the project keeps the scratch spelling")
        let fixture = try makeFixture(projects: [project])
        let repo = try scratch.directory("repo")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: worktreeFolder, branch: "feat", state: .active)) != nil, "fixture premise: the active worktree record was stored")
        let worktreeProjects = fixture.workspace.registry.projects.filter { $0.folderPath == worktreeFolder }
        try #require(worktreeProjects.isEmpty, "fixture premise: no project is registered at the worktree's folder")

        #expect(fixture.workspace.changeProjectFolder(id: project.id, to: worktreeFolder) == .refusedTargetIsWorktree(branch: "feat"))
        #expect(fixture.workspace.registry.record(id: project.id)?.folderPath == folder)
    }

    /// **Row R5-3c (Amendment 5, finding 3), R5-3a's permit.** The same
    /// move onto the folder of a `.removed` worktree applies: only a live
    /// worktree refuses.
    ///
    /// Production edit that makes this fail: a target check over every
    /// record, including `.removed` ones.
    @Test func aRemovedWorktreesFolderIsNotRefused() throws {
        let scratch = try StableScratch()
        let worktreeFolder = try scratch.directory("worktree")
        let projectFolder = try scratch.directory("project")
        let project = ProjectRecord(folderPath: projectFolder, displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let repo = try scratch.directory("repo")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: worktreeFolder, branch: "feat", state: .removed)) != nil, "fixture premise: the removed worktree record was stored")

        #expect(fixture.workspace.changeProjectFolder(id: project.id, to: worktreeFolder) == .applied)
        #expect(fixture.workspace.registry.record(id: project.id)?.folderPath == worktreeFolder)
    }

    /// **Row R5-3b (Amendment 5, finding 3), with a real symlink.** The
    /// worktree record holds the canonical `<root>/real/wt`; the project
    /// was registered through `<root>/link/wt`, where `link` is a real
    /// symlink to `real`. `standardizedFileURL` does not resolve symlinks,
    /// so a string comparison misses the worktree. Paired permit in the
    /// same body: a plain folder reached through the same link moves
    /// freely, so the refusal is about the worktree and not about the
    /// symlink.
    ///
    /// Production edit that makes this fail (mutation M-R5-3b): comparing
    /// standardized strings rather than canonical forms.
    @Test func aWorktreeReachedThroughASymlinkIsStillRecognised() throws {
        let scratch = try StableScratch()
        let root = scratch.root
        let realWorktree = try scratch.directory("real/wt")
        _ = try scratch.directory("real/plain")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        let linkedWorktree = root + "/link/wt"
        let linkedPlain = root + "/link/plain"
        var isDirectory: ObjCBool = false
        try #require(FileManager.default.fileExists(atPath: linkedWorktree, isDirectory: &isDirectory) && isDirectory.boolValue, "fixture premise: the worktree is reachable through the symlink")
        let destinationType = try FileManager.default.attributesOfItem(atPath: root + "/link")[.type] as? FileAttributeType
        try #require(destinationType == .typeSymbolicLink, "fixture premise: link is a real symbolic link")

        let worktreeProject = ProjectRecord(folderPath: linkedWorktree, displayName: "App feat")
        let plainProject = ProjectRecord(folderPath: linkedPlain, displayName: "Plain")
        try #require(worktreeProject.folderPath == linkedWorktree, "fixture premise: the project keeps the symlinked spelling, so a plain string comparison cannot match the record")
        let fixture = try makeFixture(projects: [worktreeProject, plainProject])
        let repo = try scratch.directory("repo")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: realWorktree, branch: "feat", state: .active)) != nil, "fixture premise: the active worktree record was stored")

        let elsewhere = try scratch.directory("elsewhere")
        #expect(fixture.workspace.changeProjectFolder(id: worktreeProject.id, to: elsewhere) == .refusedWorktreeFolder(branch: "feat"))
        #expect(fixture.workspace.registry.record(id: worktreeProject.id)?.folderPath == linkedWorktree)

        let destination = try scratch.directory("destination")
        #expect(fixture.workspace.changeProjectFolder(id: plainProject.id, to: destination) == .applied)
        #expect(fixture.workspace.registry.record(id: plainProject.id)?.folderPath == destination)
    }

    /// **Row R5-3e (coordinator decision, from the Amendment 5 test-writer's
    /// wrong-claim 5).** The delete confirmation's worktree sentence finds a
    /// worktree reached through a symlink: a project registered at
    /// `<root>/link/wt` whose worktree record holds the canonical
    /// `<root>/real/wt` reports `worktreeBranch == "feat"`. Two permits in
    /// the same body: a plain folder reached through the same link reports
    /// no worktree (the match is about the worktree, not the link), and a
    /// worktree spelled directly reports its branch (the lookup works at
    /// all).
    ///
    /// Production edit that makes this fail: `projectDeletionImpact`
    /// comparing `worktreePath == folderPath` as plain strings (the state
    /// at `8949c57`), rather than through the same canonical lookup as
    /// `changeProjectFolder`.
    @Test func theDeletionImpactFindsAWorktreeReachedThroughASymlink() throws {
        let scratch = try StableScratch()
        let root = scratch.root
        let realWorktree = try scratch.directory("real/wt")
        _ = try scratch.directory("real/plain")
        let directWorktree = try scratch.directory("direct-wt")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        let linkedWorktree = root + "/link/wt"
        let linkedPlain = root + "/link/plain"
        var isDirectory: ObjCBool = false
        try #require(FileManager.default.fileExists(atPath: linkedWorktree, isDirectory: &isDirectory) && isDirectory.boolValue, "fixture premise: the worktree is reachable through the symlink")
        let linkType = try FileManager.default.attributesOfItem(atPath: root + "/link")[.type] as? FileAttributeType
        try #require(linkType == .typeSymbolicLink, "fixture premise: link is a real symbolic link")

        let linkedProject = ProjectRecord(folderPath: linkedWorktree, displayName: "Linked")
        let plainProject = ProjectRecord(folderPath: linkedPlain, displayName: "Plain")
        let directProject = ProjectRecord(folderPath: directWorktree, displayName: "Direct")
        try #require(linkedProject.folderPath == linkedWorktree && linkedProject.folderPath != realWorktree, "fixture premise: the project keeps the symlinked spelling, so a plain string comparison cannot match the record")
        let fixture = try makeFixture(projects: [linkedProject, plainProject, directProject])
        let repo = try scratch.directory("repo")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: realWorktree, branch: "feat", state: .active)) != nil, "fixture premise: the linked worktree's record was stored")
        try #require(fixture.workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: directWorktree, branch: "direct", state: .active)) != nil, "fixture premise: the direct worktree's record was stored")

        let linkedImpact = try #require(fixture.workspace.projectDeletionImpact(id: linkedProject.id), "no impact for a registered project")
        #expect(linkedImpact.worktreeBranch == "feat")

        let plainImpact = try #require(fixture.workspace.projectDeletionImpact(id: plainProject.id), "no impact for the plain project")
        #expect(plainImpact.worktreeBranch == nil)
        let directImpact = try #require(fixture.workspace.projectDeletionImpact(id: directProject.id), "no impact for the direct project")
        #expect(directImpact.worktreeBranch == "direct")
    }

    /// **Row R5-3d (Amendment 5, finding 3).** The target-side refusal's
    /// literal.
    ///
    /// Production edit that makes this fail: any wording change.
    @Test func theTargetIsWorktreeMessageLiteral() {
        #expect(ProjectMutationOutcome.refusedTargetIsWorktree(branch: "feat").message == "That folder is the worktree for branch feat. Open it from Manage Worktrees, or register it with Add Folder\u{2026}")
    }

    /// **Row R5-4 (Amendment 5, finding 4).** A created project is probed
    /// for its branch, as the chooser's Add Folder already does: nothing
    /// right after the create, then the scripted `main` after the probe
    /// task runs, from exactly one probe of the new folder.
    ///
    /// Production edit that makes this fail (mutation M-R5-4): dropping
    /// `createProject`'s `refreshBranch` task.
    @Test func aCreatedProjectIsProbedForItsBranch() async throws {
        let folder = F.makeTempDirectory()
        let recorder = ProbeRecorder()
        recorder.answer(GitBranchProbe.Info(isRepository: true, currentBranch: "main", defaultBranch: nil, probeFailed: false), for: folder)
        let fixture = try makeFixture(branchProbe: recorder.probe)

        try #require(fixture.workspace.createProject(folderPath: folder, displayName: "App") == .applied, "fixture premise: the create applied")
        let created = fixture.workspace.registry.projects.first { $0.folderPath == folder }
        let record = try #require(created, "fixture premise: the created project is registered at its folder")
        try #require(record.defaultBranch == nil, "fixture premise: no branch is known at the instant of creation")

        var yields = 0
        while fixture.workspace.registry.record(id: record.id)?.defaultBranch == nil, yields < 200 {
            await Task.yield()
            yields += 1
        }
        #expect(fixture.workspace.registry.record(id: record.id)?.defaultBranch == "main")
        let probesOfFolder = recorder.pathsAsked.filter { $0 == folder }.count
        #expect(probesOfFolder == 1)
    }

    /// **Row R5-8 (Amendment 5, finding 8), over a real database.** After a
    /// project delete, the in-memory pane rows agree with the database's
    /// `ON DELETE SET NULL`: the deleted project's pane row reads `nil`,
    /// while another project's pane row keeps its id (the paired positive:
    /// the reload did not blank every row).
    ///
    /// Production edit that makes this fail (mutation M-R5-8, SOLO: real
    /// GRDB): dropping `workstreams.load()` from `onDidRemoveProject`.
    @Test func deletingAProjectNullsItsPaneRowsInMemory() throws {
        let workspace = try makeDatabaseWorkspace(databaseURL: try makeTempDatabaseURL())
        workspace.loadPersistedState()
        try #require(!workspace.database.isReadOnly && workspace.database.openWarning == nil, "fixture premise: a fresh database opens clean and writable")
        let (workstream, _) = try hostedWorkstream(workspace)
        guard case .success(let doomed) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Doomed"),
              case .success(let kept) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Kept") else {
            Issue.record("fixture premise: addProject failed on a fresh database")
            return
        }
        let doomedPane = try openRunning(workspace, project: doomed, in: workstream)
        let keptPane = try openRunning(workspace, project: kept, in: workstream)
        let rowsBefore = workspace.workstreams.panesByWorkstream[workstream] ?? []
        let doomedBefore = rowsBefore.first { $0.id == doomedPane.id }
        try #require(doomedBefore?.projectId == doomed.id, "fixture premise: the in-memory row holds the project's id before the delete")

        try #require(workspace.deleteProject(id: doomed.id) == .applied, "fixture premise: the delete applied")

        let rowsAfter = workspace.workstreams.panesByWorkstream[workstream] ?? []
        let doomedAfter = rowsAfter.first { $0.id == doomedPane.id }
        let keptAfter = rowsAfter.first { $0.id == keptPane.id }
        #expect(doomedAfter != nil, "the pane row itself was lost")
        #expect(doomedAfter?.projectId == nil)
        #expect(keptAfter?.projectId == kept.id)
    }

    /// **Row R5-9 (Amendment 5, finding 9).** A save failure's message
    /// names the store error once: equality, not `contains`, at all three
    /// `.saveFailed` sites (rename, change folder, remove). Before the fix
    /// the reason was `lastSaveError`, so the message read "The change
    /// could not be saved: changes are not being saved: …".
    ///
    /// Production edit that makes this fail (mutation M-R5-9): carrying
    /// `lastSaveError` in `.saveFailed` again at any of the three sites.
    @Test func aSaveFailureMessageSaysItOnce() throws {
        let expected = "The change could not be saved: fixture: disk full"
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        fixture.projectStore.saveError = StubStoreError(Self.diskFullText)

        #expect(fixture.workspace.renameProject(id: project.id, to: "Core").message == expected)
        #expect(fixture.workspace.changeProjectFolder(id: project.id, to: F.makeTempDirectory()).message == expected)
        #expect(fixture.workspace.deleteProject(id: project.id).message == expected)
        #expect(fixture.workspace.registry.lastSaveError != nil, "the banner text is still set; only the window's message changed")
    }

    // MARK: - P19: the fixed texts

    /// **Row P19, section 5.4's four literals.** Plain `String` counts (no
    /// thousands separator); a sentence appears only when its count is
    /// non-zero or its flag is set; singular and plural agree.
    ///
    /// Production edit that makes this fail: any wording change; a
    /// sentence emitted for a zero count; "1 panes"; or the running
    /// parenthetical shown for zero running panes.
    @Test func theConfirmationMessageLiterals() {
        let full = ProjectDeletionImpact(projectName: "App", savedPaneCount: 4, runningPaneCount: 2, variableCount: 5, secureVariableCount: 2, hasDisplayProfile: true, worktreeBranch: "feature-x")
        #expect(full.confirmationMessage == "Removes \u{201C}App\u{201D} from Flightdeck. The folder on disk is not touched. 4 panes opened from it stay open (2 running) and keep their folder. 5 environment variables scoped to it are deleted. 2 are secure; their Keychain items are deleted too. Its display profile assignment is removed. Its worktree on branch feature-x is not removed; manage it from Manage Worktrees.")

        let singular = ProjectDeletionImpact(projectName: "One", savedPaneCount: 1, runningPaneCount: 1, variableCount: 1, secureVariableCount: 1, hasDisplayProfile: false, worktreeBranch: nil)
        #expect(singular.confirmationMessage == "Removes \u{201C}One\u{201D} from Flightdeck. The folder on disk is not touched. 1 pane opened from it stays open (1 running) and keeps its folder. 1 environment variable scoped to it is deleted. 1 is secure; its Keychain item is deleted too.")

        let dormant = ProjectDeletionImpact(projectName: "Dormant", savedPaneCount: 3, runningPaneCount: 0, variableCount: 0, secureVariableCount: 0, hasDisplayProfile: false, worktreeBranch: nil)
        #expect(dormant.confirmationMessage == "Removes \u{201C}Dormant\u{201D} from Flightdeck. The folder on disk is not touched. 3 panes opened from it stay open and keep their folder.")

        let empty = ProjectDeletionImpact(projectName: "Empty", savedPaneCount: 0, runningPaneCount: 0, variableCount: 0, secureVariableCount: 0, hasDisplayProfile: false, worktreeBranch: nil)
        #expect(empty.confirmationMessage == "Removes \u{201C}Empty\u{201D} from Flightdeck. The folder on disk is not touched.")
    }

    /// **Section 5.4's `ProjectMutationOutcome.message` table**, every case.
    /// The three folder strings are the chooser's existing ones.
    ///
    /// Production edit that makes this fail: any wording change; or a
    /// message for `.applied`.
    @Test func theOutcomeMessageLiterals() {
        #expect(ProjectMutationOutcome.applied.message == nil)
        #expect(ProjectMutationOutcome.refusedReadOnly.message == "Flightdeck's database is read-only; projects cannot be changed right now.")
        #expect(ProjectMutationOutcome.refusedNotFound.message == "That project no longer exists.")
        #expect(ProjectMutationOutcome.refusedEmptyName.message == "A project name cannot be empty.")
        #expect(ProjectMutationOutcome.refusedFolder(.notFound, path: "/x/p").message == "/x/p does not exist.")
        #expect(ProjectMutationOutcome.refusedFolder(.notADirectory, path: "/x/p").message == "/x/p is not a folder.")
        #expect(ProjectMutationOutcome.refusedFolder(.unreadable, path: "/x/p").message == "/x/p is not readable.")
        #expect(ProjectMutationOutcome.refusedAlreadyRegistered(existingDisplayName: "N").message == "That folder is already registered as \u{201C}N\u{201D}.")
        #expect(ProjectMutationOutcome.refusedWorktreeFolder(branch: "b").message == "This project is the worktree for branch b. Move a worktree with git, not here.")
        #expect(ProjectMutationOutcome.saveFailed("r").message == "The change could not be saved: r")
    }

    /// **Row P19, the counts.** Each field comes from its own source and
    /// counts only this project: pane ROWS (a dormant restored row counts),
    /// LIVE running panes (the dormant one does not), this project's
    /// variables and secure variables (not the global or another
    /// project's), its display-profile assignment, and a non-`.removed`
    /// worktree at its folder (the `.removed` record at the same path is
    /// ignored). An unregistered id has no impact.
    ///
    /// Production edit that makes this fail: counting live panes as saved
    /// panes (2, not 3); counting every running pane; counting global
    /// variables; or reading a `.removed` worktree's branch.
    @Test func theDeletionImpactCountsEachSource() throws {
        // Amendment 5 follow-up: the project and its worktree record share
        // one `StableScratch` spelling, so the worktree lookup matches
        // whether or not it canonicalises (R5-3e makes it canonical).
        let scratch = try StableScratch()
        let folder = try scratch.directory("app")
        let app = ProjectRecord(folderPath: folder, displayName: "App")
        let other = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Other")
        let seeded = FakeWorkstreamStore()
        let seededWorkstream = try seeded.createWorkstream(name: "W")
        let dormantID = PaneID()
        try seeded.insertPane(PaneRecord(id: dormantID, workstreamId: seededWorkstream.id, projectId: app.id, folderPath: folder, displayName: "App", ordinal: 0))
        let fixture = try makeFixture(projects: [app, other], workstreamStore: seeded)
        let workspace = fixture.workspace
        let dormant = try #require(workspace.sessionForTesting(id: dormantID), "fixture premise: the seeded row restored")
        try #require(dormant.state == .dormant, "fixture premise: a restored pane is dormant")
        F.openWindow(workspace, hosting: [seededWorkstream.id])
        _ = try openRunning(workspace, project: app, in: seededWorkstream.id)
        _ = try openRunning(workspace, project: app, in: seededWorkstream.id)
        _ = try openRunning(workspace, project: other, in: seededWorkstream.id)

        #expect(workspace.environment.add(name: "A_PLAIN", value: "1", isSecure: false, projectID: app.id) == nil)
        #expect(workspace.environment.add(name: "B_PLAIN", value: "2", isSecure: false, projectID: app.id) == nil)
        #expect(workspace.environment.add(name: "C_SECRET", value: "3", isSecure: true, projectID: app.id) == nil)
        #expect(workspace.environment.add(name: "GLOBAL", value: "4", isSecure: true, projectID: nil) == nil)
        #expect(workspace.environment.add(name: "OTHER", value: "5", isSecure: false, projectID: other.id) == nil)

        guard case .success(let profile) = workspace.displayProfiles.create(name: "Big", fontName: nil, fontSize: 16) else {
            Issue.record("fixture premise: could not create a display profile")
            return
        }
        #expect(workspace.displayProfiles.setProject(app.id, to: profile.id) == nil)

        let repo = F.makeTempDirectory()
        try #require(workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: folder, branch: "old-gone", state: .removed)) != nil, "fixture premise: the removed record was stored")
        try #require(workspace.worktrees.insert(WorktreeRecord(repoPath: repo, worktreePath: folder, branch: "feature-x", state: .active)) != nil, "fixture premise: the active record was stored")

        let impact = try #require(workspace.projectDeletionImpact(id: app.id), "no impact for a registered project")
        #expect(impact.projectName == "App")
        #expect(impact.savedPaneCount == 3)
        #expect(impact.runningPaneCount == 2)
        #expect(impact.variableCount == 3)
        #expect(impact.secureVariableCount == 1)
        #expect(impact.hasDisplayProfile)
        #expect(impact.worktreeBranch == "feature-x")

        let otherImpact = try #require(workspace.projectDeletionImpact(id: other.id), "no impact for the second registered project")
        #expect(!otherImpact.hasDisplayProfile, "positive control: a project with no assignment reports none")
        #expect(otherImpact.worktreeBranch == nil)

        #expect(workspace.projectDeletionImpact(id: UUID()) == nil)
    }

    // MARK: - P20, P21, P24: delete keeps panes

    /// **Row P20, property SP-10 (defect D2), in memory.** Deleting a
    /// project with a running and a dormant pane closes neither: both stay
    /// in `panes` in their state, nothing is signalled, folders are
    /// unchanged, and both lose their `projectID`. Another project's pane
    /// keeps its own (the detach is scoped).
    ///
    /// Production edit that makes this fail (mutation M-D2's in-memory
    /// half): dropping `detachLivePanes(fromRemovedProject:)` (the ids stay
    /// set); detaching every pane; or closing the project's panes.
    @Test func deletingKeepsPanesRunningAndDetachesThem() throws {
        let appFolder = F.makeTempDirectory()
        let app = ProjectRecord(folderPath: appFolder, displayName: "App")
        let other = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Other")
        let seeded = FakeWorkstreamStore()
        let seededWorkstream = try seeded.createWorkstream(name: "W")
        let dormantID = PaneID()
        try seeded.insertPane(PaneRecord(id: dormantID, workstreamId: seededWorkstream.id, projectId: app.id, folderPath: appFolder, displayName: "App", ordinal: 0))
        let fixture = try makeFixture(projects: [app, other], workstreamStore: seeded)
        let workspace = fixture.workspace
        let dormant = try #require(workspace.sessionForTesting(id: dormantID), "fixture premise: the seeded row restored")
        try #require(dormant.state == .dormant && dormant.projectID == app.id, "fixture premise: a dormant pane linked to App")
        F.openWindow(workspace, hosting: [seededWorkstream.id])
        let running = try openRunning(workspace, project: app, in: seededWorkstream.id)
        let otherPane = try openRunning(workspace, project: other, in: seededWorkstream.id)

        let outcome = workspace.deleteProject(id: app.id)

        #expect(outcome == .applied)
        #expect(workspace.registry.record(id: app.id) == nil)
        #expect(running.projectID == nil)
        #expect(dormant.projectID == nil)
        #expect(otherPane.projectID == other.id)
        #expect(running.state == .running)
        #expect(dormant.state == .dormant)
        #expect(try F.port(for: running).signals.isEmpty)
        #expect(running.identity.folderPath == appFolder)
        let liveIDs = Set(workspace.panes.map { $0.id })
        #expect(liveIDs.isSuperset(of: [running.id, dormant.id, otherPane.id]))
        #expect(fixture.workstreamStore.panes.count == 3)
    }

    /// **Row P21, property SP-10, over a real database.** After deleting
    /// the project of a running pane, Duplicate and Open in Terminal on
    /// that pane succeed with no project. Before D2's fix the pane kept the
    /// dead id, the new row's insert violated the `projectId` foreign key,
    /// and the user saw "Duplicate failed." The original row's `projectId`
    /// is `NULL` (`ON DELETE SET NULL`).
    ///
    /// Production edit that makes this fail (mutation M-D2, SOLO: real
    /// GRDB): not calling `forgetRemovedProject()` from the delete path
    /// (the outcome becomes `.duplicateFailed`).
    @Test func duplicateAfterDeletingItsProjectSucceeds() throws {
        let workspace = try makeDatabaseWorkspace(databaseURL: try makeTempDatabaseURL())
        workspace.loadPersistedState()
        try #require(!workspace.database.isReadOnly && workspace.database.openWarning == nil, "fixture premise: a fresh database opens clean and writable")
        let (workstream, window) = try hostedWorkstream(workspace)
        guard case .success(let project) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "App") else {
            Issue.record("fixture premise: addProject failed on a fresh database")
            return
        }
        let pane = try openRunning(workspace, project: project, in: workstream)
        let store = GRDBWorkstreamStore(queue: workspace.database.queue)
        let rowsBefore = try store.loadAll().panes
        let rowBefore = rowsBefore.first { $0.id == pane.id }
        try #require(rowBefore?.projectId == project.id, "fixture premise: the pane row references the project, so the foreign key is live")

        #expect(workspace.deleteProject(id: project.id) == .applied)
        #expect(workspace.registry.record(id: project.id) == nil)
        #expect(pane.projectID == nil)
        #expect(pane.state == .running)
        let rowsAfter = try store.loadAll().panes
        let rowAfter = rowsAfter.first { $0.id == pane.id }
        #expect(rowAfter != nil, "deleting the project deleted the pane row")
        #expect(rowAfter?.projectId == nil)

        let duplicated = workspace.performPaneAction(.duplicate, paneID: pane.id, inWindow: window)
        if case .duplicated(let newID) = duplicated {
            #expect(workspace.sessionForTesting(id: newID)?.projectID == nil)
        } else {
            Issue.record("Duplicate after deleting the pane's project returned \(duplicated), not .duplicated")
        }
        let terminal = workspace.performPaneAction(.openTerminalHere, paneID: pane.id, inWindow: window)
        if case .openedTerminal = terminal {
        } else {
            Issue.record("Open in Terminal after deleting the pane's project returned \(terminal), not .openedTerminal")
        }
    }

    /// **Row P24.** Deleting a worktree's project removes the project row
    /// only. The worktree record keeps its state and path, its directory
    /// stays on disk, and the confirmation names the worktree as kept.
    ///
    /// Production edit that makes this fail: deleting or retiring the
    /// worktree record from `deleteProject`; or removing the directory.
    @Test func deletingAWorktreeProjectLeavesTheWorktreeRecord() throws {
        // Amendment 5 follow-up: one `StableScratch` spelling for the
        // project and its worktree record (see `theDeletionImpactCountsEachSource`).
        let scratch = try StableScratch()
        let worktreeFolder = try scratch.directory("worktree")
        let project = ProjectRecord(folderPath: worktreeFolder, displayName: "App feature-x")
        let fixture = try makeFixture(projects: [project])
        let workspace = fixture.workspace
        let record = try #require(workspace.worktrees.insert(WorktreeRecord(repoPath: F.makeTempDirectory(), worktreePath: worktreeFolder, branch: "feature-x", state: .active)), "fixture premise: the worktree record was stored")
        let impact = try #require(workspace.projectDeletionImpact(id: project.id), "no impact for a registered worktree project")
        #expect(impact.worktreeBranch == "feature-x")
        #expect(impact.confirmationMessage.hasSuffix("Its worktree on branch feature-x is not removed; manage it from Manage Worktrees."))

        #expect(workspace.deleteProject(id: project.id) == .applied)

        #expect(workspace.registry.record(id: project.id) == nil)
        let kept = workspace.worktrees.record(id: record.id)
        #expect(kept?.state == .active)
        #expect(kept?.worktreePath == worktreeFolder)
        #expect(FileManager.default.fileExists(atPath: worktreeFolder))
    }

    // MARK: - P25, P26, R-P1: delete refusals

    /// **Row P25 (defect D1's delete half), at the registry.** A read-only
    /// registry refuses a removal before mutating, and neither hook fires
    /// (so no secure account is tombstoned and no pane detached). Permit in
    /// the same body: a writable registry removes, fires both, and returns
    /// `.applied`.
    ///
    /// Production edit that makes this fail: calling `onWillRemoveProject`
    /// or mutating before the read-only guard.
    @Test func deleteUnderReadOnlyChangesNothing() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let snapshot = ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])

        let readOnlyStore = StubProjectRegistryStore(snapshot: snapshot)
        let readOnly = ProjectRegistry(store: readOnlyStore, isReadOnly: true)
        readOnly.load()
        let readOnlyHooks = HookCounter()
        readOnly.onWillRemoveProject = { _ in readOnlyHooks.willRemove += 1 }
        readOnly.onDidRemoveProject = { _ in readOnlyHooks.didRemove += 1 }

        #expect(readOnly.remove(id: project.id) == .refusedReadOnly)
        let readOnlyIDs = readOnly.projects.map { $0.id }
        #expect(readOnlyIDs == [project.id])
        #expect(readOnlyHooks.willRemove == 0)
        #expect(readOnlyHooks.didRemove == 0)
        #expect(readOnlyStore.saveCallCount == 0)

        let writableStore = StubProjectRegistryStore(snapshot: snapshot)
        let writable = ProjectRegistry(store: writableStore)
        writable.load()
        let writableHooks = HookCounter()
        writable.onWillRemoveProject = { _ in writableHooks.willRemove += 1 }
        writable.onDidRemoveProject = { _ in writableHooks.didRemove += 1 }
        #expect(writable.remove(id: project.id) == .applied)
        #expect(writable.projects.isEmpty)
        #expect(writableHooks.willRemove == 1)
        #expect(writableHooks.didRemove == 1)
    }

    /// **Rows P3, P9, P18 and P25 through the workspace, over a real
    /// read-only database** (R11's superseded path: a migration this build
    /// does not know). Every verb refuses, the project and its dormant pane
    /// are exactly as loaded, and no removal hook fires.
    ///
    /// Production edit that makes this fail: any workspace verb doing work
    /// (detaching panes, renaming live panes) before the registry's
    /// read-only refusal.
    @Test func everyProjectMutationIsRefusedOnAReadOnlyDatabase() async throws {
        let url = try makeTempDatabaseURL()
        let folder = F.makeTempDirectory()
        let otherFolder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: folder, displayName: "App")
        let paneID = PaneID()
        do {
            let seed = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
            try GRDBProjectRegistryStore(queue: seed.queue).save(ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project]))
            let workstreamStore = GRDBWorkstreamStore(queue: seed.queue)
            let workstream = try workstreamStore.createWorkstream(name: "W")
            try workstreamStore.insertPane(PaneRecord(id: paneID, workstreamId: workstream.id, projectId: project.id, folderPath: folder, displayName: "App", ordinal: 0))
        }
        let supersede = try await SQLite3CLI.run(url.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")
        try #require(supersede.status == 0, "fixture premise: marking the database as a newer build's was rejected")

        let workspace = try makeDatabaseWorkspace(databaseURL: url)
        try #require(workspace.database.isReadOnly, "fixture premise: a newer build's database opens read-only")
        workspace.loadPersistedState()
        try #require(workspace.registry.isReadOnly && workspace.registry.record(id: project.id)?.displayName == "App", "fixture premise: the read-only registry loaded App")
        let dormant = try #require(workspace.sessionForTesting(id: paneID), "fixture premise: the seeded pane restored")
        try #require(dormant.projectID == project.id, "fixture premise: the dormant pane is linked to App")
        let hooks = try countHooks(workspace.registry)

        #expect(workspace.createProject(folderPath: otherFolder, displayName: "Other") == .refusedReadOnly)
        #expect(workspace.renameProject(id: project.id, to: "Core") == .refusedReadOnly)
        #expect(workspace.changeProjectFolder(id: project.id, to: otherFolder) == .refusedReadOnly)
        #expect(workspace.deleteProject(id: project.id) == .refusedReadOnly)

        let ids = workspace.registry.projects.map { $0.id }
        #expect(ids == [project.id])
        #expect(workspace.registry.record(id: project.id)?.displayName == "App")
        #expect(workspace.registry.record(id: project.id)?.folderPath == folder)
        #expect(dormant.displayName == "App")
        #expect(dormant.projectID == project.id)
        #expect(hooks.willRemove == 0)
        #expect(hooks.didRemove == 0)
        #expect(workspace.registry.lastSaveError != nil)
    }

    /// **Row P26, property SP-9, at the registry.** A removal whose save
    /// fails rolls memory back and does NOT fire `onDidRemoveProject`
    /// (`onWillRemoveProject` may already have tombstoned; the sweep never
    /// deletes an account a row still references).
    ///
    /// Production edit that makes this fail (mutation M-D1): no rollback in
    /// `remove`; or firing `onDidRemoveProject` regardless of the save.
    @Test func aFailedRemoveRollsBackAndFiresNoDidRemoveHook() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let store = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project]))
        let registry = ProjectRegistry(store: store)
        registry.load()
        let hooks = HookCounter()
        registry.onDidRemoveProject = { _ in hooks.didRemove += 1 }
        store.saveError = StubStoreError(Self.diskFullText)

        let outcome = registry.remove(id: project.id)

        if case .saveFailed(let reason) = outcome {
            #expect(reason.contains(Self.diskFullText), "remove's saveFailed reason does not carry the store's error")
        } else {
            Issue.record("remove under a failing save returned \(outcome), not .saveFailed")
        }
        let ids = registry.projects.map { $0.id }
        #expect(ids == [project.id])
        #expect(registry.availability(for: project.id) == .available)
        #expect(hooks.didRemove == 0)
        #expect(registry.lastSaveError != nil)
    }

    /// **Row P26, property SP-9, through the workspace.** A delete whose
    /// save fails leaves the project registered and its live pane linked
    /// (`onDidRemoveProject`, which detaches, never fired).
    ///
    /// Production edit that makes this fail (mutation M-D1): no rollback
    /// in `remove` (the project is gone from memory); or detaching panes
    /// before the save commits.
    @Test func aFailedDeleteDetachesNoPane() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let (workstream, _) = try hostedWorkstream(fixture.workspace)
        let pane = try openRunning(fixture.workspace, project: project, in: workstream)
        let hooks = try countHooks(fixture.workspace.registry)
        fixture.projectStore.saveError = StubStoreError(Self.diskFullText)

        let outcome = fixture.workspace.deleteProject(id: project.id)

        if case .saveFailed(let reason) = outcome {
            #expect(reason.contains(Self.diskFullText), "deleteProject's saveFailed reason does not carry the store's error")
        } else {
            Issue.record("deleteProject under a failing save returned \(outcome), not .saveFailed")
        }
        #expect(fixture.workspace.registry.record(id: project.id) != nil)
        #expect(pane.projectID == project.id)
        #expect(pane.state == .running)
        #expect(hooks.didRemove == 0)
    }

    /// **Race row R-P1 (fixture 6.2).** A confirmation confirmed twice (or
    /// after the project was deleted elsewhere) resolves by id at call
    /// time: the second call is `.refusedNotFound`, and no hook fires a
    /// second time. The wrapper calls through to the workspace's own hooks
    /// (premise in `countHooks`), so the first call's detach still runs.
    ///
    /// Production edit that makes this fail: `deleteProject` calling
    /// `registry.remove` without resolving the id first (the hooks fire
    /// again for a project that is already gone).
    @Test func deletingAnAlreadyDeletedProjectIsRefusedAndFiresNothing() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "App")
        let fixture = try makeFixture(projects: [project])
        let (workstream, _) = try hostedWorkstream(fixture.workspace)
        let pane = try openRunning(fixture.workspace, project: project, in: workstream)
        let hooks = try countHooks(fixture.workspace.registry)

        try #require(fixture.workspace.deleteProject(id: project.id) == .applied, "fixture premise: the first delete applied")
        try #require(hooks.willRemove == 1 && hooks.didRemove == 1, "fixture premise: the first delete fired each hook once through the wrapper")
        try #require(pane.projectID == nil, "fixture premise: the first delete detached the pane")

        #expect(fixture.workspace.deleteProject(id: project.id) == .refusedNotFound)
        #expect(hooks.willRemove == 1)
        #expect(hooks.didRemove == 1)
        #expect(pane.projectID == nil)
        #expect(pane.state == .running)
    }
}
