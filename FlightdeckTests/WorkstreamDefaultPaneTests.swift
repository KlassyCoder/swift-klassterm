import Foundation
import Testing
@testable import Flightdeck

/// Click-time default-project resolution and quick pane creation. Every
/// child process is a `FakeChildProcessPort`; no test forks a real CLI.
@MainActor
@Suite("Workstream default project quick panes")
struct WorkstreamDefaultPaneTests {
    private typealias F = PerWindowWorkspaceFixture

    @MainActor
    private final class PortLog {
        private(set) var ports: [FakeChildProcessPort] = []
        func make() -> FakeChildProcessPort {
            let port = FakeChildProcessPort()
            ports.append(port)
            return port
        }
    }

    private struct Fixture {
        let workspace: PaneWorkspace
        let projectStore: StubProjectRegistryStore
        let workstreamStore: FakeWorkstreamStore
        let ports: PortLog
        let project: ProjectRecord
        let workstream: WorkstreamID
        let window: WindowID
    }

    private func locator(succeeds: Bool) throws -> CLIExecutableLocator {
        let name = "com.klassconcepts.Flightdeck.tests.default-pane.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in succeeds ? ["/bin/ls"] : ["/missing/flightdeck-cli"] },
            isExecutable: { _ in succeeds }
        )
    }

    private func makeFixture(preflightSucceeds: Bool = true) throws -> Fixture {
        let folder = F.makeTempDirectory()
        let project = ProjectRecord(folderPath: folder, displayName: "Default Project")
        let projectStore = StubProjectRegistryStore(
            snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
                projects: [project]
            )
        )
        let workstreamStore = FakeWorkstreamStore()
        let ports = PortLog()
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            portFactory: { ports.make() },
            locator: locator(succeeds: preflightSucceeds),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        try workstreamStore.setDefaultProject(workstreamID: workstream, projectID: project.id)
        workspace.workstreams.load()
        let window = F.openWindow(workspace, hosting: [workstream])
        try #require(workspace.workstreams.defaultProjectIDs == [workstream: project.id], "fixture premise: the fake store's default did not load")
        try #require(workspace.registry.record(id: project.id)?.folderPath == folder, "fixture premise: the registered project did not load")
        return Fixture(
            workspace: workspace,
            projectStore: projectStore,
            workstreamStore: workstreamStore,
            ports: ports,
            project: project,
            workstream: workstream,
            window: window
        )
    }

    /// **R19, SP10.** Each quick title creates exactly its corresponding
    /// CLI kind, in the selected project and workstream, using the current
    /// project folder, then selects it in the originating window.
    ///
    /// Production edit that makes this fail: keep the temporary outcome
    /// sentinel, map two actions to one kind, drop the project id, or skip
    /// selection.
    @Test(arguments: [CLIKind.claude, .codex, .shell])
    func eachCLIKindOpensAndSelectsExactlyThatKind(_ cli: CLIKind) throws {
        let fixture = try makeFixture()
        let panesBefore = fixture.workspace.panes.count
        let portsBefore = fixture.ports.ports.count

        let outcome = fixture.workspace.openPaneInDefaultProject(
            workstreamID: fixture.workstream,
            cli: cli,
            inWindow: fixture.window
        )

        guard case .opened(let paneID) = outcome else {
            Issue.record("expected .opened for \(cli), got \(outcome)")
            return
        }
        let pane = try #require(fixture.workspace.panes.first { $0.id == paneID }, "the opened outcome names no live pane")
        #expect(fixture.workspace.panes.count == panesBefore + 1)
        #expect(fixture.ports.ports.count == portsBefore + 1)
        #expect(pane.cli == cli)
        #expect(pane.projectID == fixture.project.id)
        #expect(pane.workstreamID == fixture.workstream)
        #expect(pane.identity.folderPath == fixture.project.folderPath)
        #expect(fixture.workspace.presentedPane(inWindow: fixture.window)?.id == paneID)
    }

    /// **R7, SP7.** A project folder changed after menu construction is
    /// resolved at click time; the new pane uses the new path and never the
    /// captured old one.
    ///
    /// Production edit that makes this fail: capture `ProjectRecord` in the
    /// menu closure instead of resolving its UUID on click.
    @Test func folderChangeBeforeClickUsesTheNewFolder() throws {
        let fixture = try makeFixture()
        let oldFolder = fixture.project.folderPath
        let newFolder = F.makeTempDirectory()
        let outcome = fixture.workspace.changeProjectFolder(id: fixture.project.id, to: newFolder)
        try #require(outcome == .applied, "premise: Change Folder did not apply")
        try #require(fixture.workspace.registry.record(id: fixture.project.id)?.folderPath == newFolder, "premise: the registry did not expose the changed folder")
        try #require(newFolder != oldFolder)

        let quick = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .claude, inWindow: fixture.window)

        guard case .opened(let paneID) = quick else {
            Issue.record("expected .opened after Change Folder, got \(quick)")
            return
        }
        let pane = try #require(fixture.workspace.panes.first { $0.id == paneID })
        #expect(pane.identity.folderPath == newFolder)
        #expect(pane.identity.folderPath != oldFolder)
    }

    /// **R14, cleared-default half.** A default cleared after menu
    /// construction refuses without creating a pane or port and posts a
    /// notice in the originating window.
    ///
    /// Production edit that makes this fail: trust the menu-time default or
    /// call `openPane` before resolving current state.
    @Test func defaultClearedBeforeClickRefusesWithoutCreatingAnything() throws {
        let fixture = try makeFixture()
        try fixture.workstreamStore.setDefaultProject(workstreamID: fixture.workstream, projectID: nil)
        fixture.workspace.workstreams.load()
        try #require(fixture.workspace.workstreams.defaultProjectIDs[fixture.workstream] == nil, "premise: the default was cleared")
        let panesBefore = fixture.workspace.panes.map(\.id)
        let portsBefore = fixture.ports.ports.count

        let outcome = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .codex, inWindow: fixture.window)

        #expect(outcome == .refusedNoDefault)
        #expect(fixture.workspace.panes.map(\.id) == panesBefore)
        #expect(fixture.ports.ports.count == portsBefore)
        #expect(fixture.workspace.presentation(inWindow: fixture.window).paneActionNotice != nil)
    }

    /// **R15, SP8.** A workstream moved to another window before an old
    /// menu click cannot act in either window; the exact refusal notice is
    /// scoped to the old window only.
    ///
    /// Production edit that makes this fail: omit the originating-window
    /// hosting guard or post through a global notice.
    @Test func movedWorkstreamRefusesTheOldWindowOnly() throws {
        let fixture = try makeFixture()
        let newWindow = F.openWindow(fixture.workspace, hosting: [])
        fixture.workspace.windows.host(workstream: fixture.workstream, in: newWindow)
        try #require(fixture.workspace.windows.window(hosting: fixture.workstream) == newWindow, "premise: the workstream did not move")
        let panesBefore = fixture.workspace.panes.count

        let outcome = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .claude, inWindow: fixture.window)

        #expect(outcome == .refusedNotHostedHere)
        #expect(fixture.workspace.panes.count == panesBefore)
        #expect(fixture.workspace.presentation(inWindow: fixture.window).paneActionNotice == "That workstream is no longer in this window.")
        #expect(fixture.workspace.presentation(inWindow: newWindow).paneActionNotice == nil)
    }

    /// **R16, SP9.** A missing default folder is refused before pane-row or
    /// port creation, and the own-window notice names that exact path.
    ///
    /// Production edit that makes this fail: move the filesystem check
    /// after `openPane` or report a generic notice that omits the folder.
    @Test func missingDefaultFolderCreatesNoPaneRowOrPort() throws {
        let fixture = try makeFixture()
        try FileManager.default.removeItem(atPath: fixture.project.folderPath)
        try #require(!FileManager.default.fileExists(atPath: fixture.project.folderPath), "premise: the default folder still exists")
        let rowsBefore = fixture.workspace.workstreams.panesByWorkstream[fixture.workstream] ?? []
        let portsBefore = fixture.ports.ports.count

        let outcome = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .codex, inWindow: fixture.window)

        #expect(outcome == .refusedFolderMissing(fixture.project.folderPath))
        #expect((fixture.workspace.workstreams.panesByWorkstream[fixture.workstream] ?? []) == rowsBefore)
        #expect(fixture.ports.ports.count == portsBefore)
        #expect(fixture.workspace.presentation(inWindow: fixture.window).paneActionNotice?.contains(fixture.project.folderPath) == true)
    }

    /// **R17, SP11.** A failed pane-row insert leaves no live pane or port
    /// owner, returns the exact `lastPaneOpenFailure`, and posts that reason
    /// verbatim in the originating window.
    ///
    /// Production edit that makes this fail: treat `openPane`'s returned
    /// provisional session as success without checking live membership.
    @Test func paneInsertFailureReturnsTheTornDownOpenFailure() throws {
        let fixture = try makeFixture()
        fixture.workstreamStore.insertPaneError = StubStoreError("fixture insert refused")
        let panesBefore = fixture.workspace.panes.map(\.id)
        let rowsBefore = fixture.workspace.workstreams.panesByWorkstream[fixture.workstream] ?? []
        let portsBefore = fixture.ports.ports.count

        let outcome = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .shell, inWindow: fixture.window)

        let reason = try #require(fixture.workspace.lastPaneOpenFailure, "openPane did not publish its insert failure")
        let provisionalPort = try #require(fixture.ports.ports.last, "openPane never allocated its provisional port")
        #expect(outcome == .openFailed(reason))
        #expect(fixture.workspace.panes.map(\.id) == panesBefore)
        #expect((fixture.workspace.workstreams.panesByWorkstream[fixture.workstream] ?? []) == rowsBefore)
        #expect(fixture.ports.ports.count == portsBefore + 1)
        #expect(provisionalPort.startedRequests.isEmpty, "the torn-down provisional pane started a child process")
        #expect(fixture.workspace.presentation(inWindow: fixture.window).paneActionNotice == reason)
    }

    /// **R42, SP11.** If the pane row append succeeds but construction of
    /// its authoritative snapshot fails, the quick action reports failure,
    /// tears down the provisional session before spawn, and rolls the fake
    /// store back so a later registry load cannot resurrect the pane. The
    /// ordinary insert-stage refusal is paired above; successful quick opens
    /// are covered by `eachCLIKindOpensAndSelectsExactlyThatKind`.
    ///
    /// Production edit that makes this fail: commit `insertPane` before a
    /// separate `loadAll`, or let the fake retain the appended row when its
    /// scripted snapshot construction throws.
    @Test func paneInsertReloadFailureRollsBackTheDurableRow() throws {
        let fixture = try makeFixture()
        let baseline = PaneRecord(
            workstreamId: fixture.workstream,
            projectId: nil,
            folderPath: F.makeTempDirectory(),
            displayName: "Existing",
            ordinal: 0
        )
        try fixture.workstreamStore.insertPane(baseline)
        fixture.workspace.workstreams.load()
        let storeRowsBefore = fixture.workstreamStore.panes
        let registryRowsBefore = fixture.workspace.workstreams.panesByWorkstream[fixture.workstream] ?? []
        let livePaneIDsBefore = fixture.workspace.panes.map(\.id)
        let portsBefore = fixture.ports.ports.count
        try #require(storeRowsBefore == [baseline], "premise: the fake store baseline was not installed")
        try #require(registryRowsBefore == [baseline], "premise: the registry did not load the baseline row")
        fixture.workstreamStore.nextLoadAllError = StubStoreError("fixture post-insert snapshot failed")

        let outcome = fixture.workspace.openPaneInDefaultProject(
            workstreamID: fixture.workstream,
            cli: .shell,
            inWindow: fixture.window
        )

        guard case .openFailed(let reason) = outcome else {
            Issue.record("expected post-insert snapshot failure, got \(outcome)")
            return
        }
        let provisionalPort = try #require(fixture.ports.ports.last, "openPane never allocated its provisional port")
        #expect(fixture.workspace.lastPaneOpenFailure == reason)
        #expect(fixture.workspace.presentation(inWindow: fixture.window).paneActionNotice == reason)
        #expect(fixture.workspace.panes.map(\.id) == livePaneIDsBefore)
        #expect(fixture.ports.ports.count == portsBefore + 1)
        #expect(provisionalPort.startedRequests.isEmpty, "the rolled-back provisional pane started a child process")
        #expect(fixture.workstreamStore.panes == storeRowsBefore, "the fake retained the pane row after snapshot failure")
        #expect(fixture.workspace.workstreams.workstreams.isEmpty)
        #expect(fixture.workspace.workstreams.panesByWorkstream.isEmpty)
        #expect(fixture.workspace.workstreams.defaultProjectIDs.isEmpty)
        #expect(fixture.workspace.workstreams.isReadOnly)
        #expect(fixture.workspace.workstreams.loadFailure?.contains("fixture post-insert snapshot failed") == true)

        let relaunched = WorkstreamRegistry(store: fixture.workstreamStore)
        relaunched.load()
        #expect(relaunched.workstreams.map(\.id) == [fixture.workstream], "permit premise: the later store load did not recover the workstream")
        #expect((relaunched.panesByWorkstream[fixture.workstream] ?? []) == storeRowsBefore, "the refused pane resurrected on a later successful load")
    }

    /// **R18, the refusal's paired permit.** CLI preflight failure occurs
    /// after a committed row, so the pane remains live, selected and in its
    /// existing recovery state rather than being mistaken for insert
    /// failure and torn down.
    ///
    /// Production edit that makes this fail: require `.running` for quick
    /// success or delete every non-running pane after `openPane` returns.
    @Test func preflightFailureKeepsTheCommittedPaneSelected() throws {
        let fixture = try makeFixture(preflightSucceeds: false)
        let rowsBefore = fixture.workspace.workstreams.panesByWorkstream[fixture.workstream]?.count ?? 0

        let outcome = fixture.workspace.openPaneInDefaultProject(workstreamID: fixture.workstream, cli: .claude, inWindow: fixture.window)

        guard case .opened(let paneID) = outcome else {
            Issue.record("expected committed preflight-failed pane, got \(outcome)")
            return
        }
        let pane = try #require(fixture.workspace.panes.first { $0.id == paneID })
        guard case .preflightFailed = pane.state else {
            Issue.record("expected preflightFailed, got \(pane.state)")
            return
        }
        #expect((fixture.workspace.workstreams.panesByWorkstream[fixture.workstream]?.count ?? 0) == rowsBefore + 1)
        #expect(fixture.workspace.presentedPane(inWindow: fixture.window)?.id == paneID)
        #expect(fixture.workspace.lastPaneOpenFailure == nil)
    }
}
