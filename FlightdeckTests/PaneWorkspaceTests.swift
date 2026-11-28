import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// `PaneWorkspace`'s ownership/selection/close/quit bookkeeping (P1 plan
/// section 3's recovery matrix, section 4's falsifiability table). Every
/// pane in this suite is driven through `PaneWorkspace.openPane(...)` -
/// never `PaneSession(...)` directly - so these tests prove the WORKSPACE's
/// wiring, not just `PaneSession`'s own state machine (already covered by
/// `PaneSessionLifecycleTests`).
///
/// `PaneWorkspace.openPane` builds its `PaneSession`s with a `locator`
/// injected through `PaneWorkspace.init(locator:)` - never through the real
/// `FlightdeckClaudePath` `UserDefaults.standard` override key.
/// `makeWorkspace(...)` below hands every workspace a scripted locator,
/// built the same way `PaneSessionLifecycleTests.succeedingLocator()`
/// builds one, against a throwaway `UserDefaults` suite rather than
/// `.standard`. This matters for more than tidiness: `.standard` under the
/// test host IS the real user's `com.klassconcepts.Flightdeck` preferences,
/// so a `UserDefaults.standard`-mutating override left this suite one hard
/// failure away from permanently configuring the user's real app to exec
/// `/bin/ls` as `claude` (an early throw skips a `defer`). There is
/// therefore nothing process-wide to mutate and nothing to restore, so this
/// suite is not `.serialized`: every test body constructs its own workspace
/// and its own scripted locator, so there is no shared mutable state for
/// tests to race over regardless of interleaving.
@MainActor
@Suite("PaneWorkspace")
struct PaneWorkspaceTests {

    // MARK: - Fixtures

    /// A `CLIExecutableLocator` scripted to resolve to `/bin/ls`
    /// deterministically, backed by a throwaway `UserDefaults` suite with
    /// no override key ever set - mirrors
    /// `PaneSessionLifecycleTests.succeedingLocator()` one layer down.
    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.workspace-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A literal-index subscript that returns `nil` rather than trapping
    /// when `index` is out of `array`'s bounds - a mutation that empties a
    /// fake's recorded array (e.g. `fake.signals`) must fail the following
    /// `try #require` instead of crashing the whole test host and cutting
    /// off the rest of the suite.
    private static func element<T>(_ index: Int, of array: [T]) -> T? {
        array.indices.contains(index) ? array[index] : nil
    }

    /// `branchProbe` defaults to a fixed "not a repository" result rather
    /// than falling through to `PaneWorkspace`'s own default (the real
    /// `GitBranchProbe.probe`, which forks `git`) - every `openPane` call in
    /// this suite now triggers a branch probe (F1), and without this
    /// override every existing test in this file would fork a real,
    /// unbounded `git` subprocess in the background on every pane it opens.
    /// A test that actually cares about the probed result overrides this
    /// parameter.
    ///
    /// P2: also passes `workstreamStore: FakeWorkstreamStore()`, and creates and
    /// returns one default workstream - `PaneWorkspace.init` opens the REAL
    /// default (test-host-redirected, but still PID-shared) database
    /// whenever `workstreamStore` is left `nil`, even when `registryStore` is
    /// supplied; only supplying BOTH overrides routes to
    /// `FlightdeckDatabase.inMemoryPlaceholder()`, so every test in this
    /// suite gets its own fully isolated in-memory workstream store, never one
    /// shared across concurrently-running tests. `openPane` now REQUIRES a
    /// `workstreamID:` (`pane.workstreamId NOT NULL`), so every call site threads
    /// the returned workstream id through. A test that itself exercises
    /// workstream creation/rename/delete/move calls `workspace.createWorkstream`
    /// again for a SECOND workstream as needed; this default one exists purely
    /// so every pre-P2 test in this file keeps compiling with minimal churn.
    private func makeWorkspace(
        quitDrainDuration: TimeInterval = 0.05,
        branchProbe: ((String) async -> GitBranchProbe.Info)? = nil,
        workstreamStore: (any WorkstreamStore)? = nil
    ) -> (workspace: PaneWorkspace, workstream: WorkstreamID) {
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: branchProbe ?? { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            spawnPermittedOverride: true,
            quitDrainDuration: quitDrainDuration,
            windowStore: FakeWindowStore()
        )
        let workstream = workspace.createWorkstream(name: "M")!.id
        return (workspace, workstream)
    }

    /// P5.3: geometry is per window, and Cmd-N / Cmd-Shift-]/[ act on the
    /// KEY window's panes. Claims one window (or reuses the open one),
    /// hosts every workstream not yet hosted anywhere in it, broadcasts
    /// 800x600 to it, and makes it key unless told otherwise - the state
    /// production presents when one window shows the rail. Returns the
    /// window so a test that reasons about a second one can. Every
    /// pre-P5.3 `contentSizeDidChange(CGSize(...))` call in this file
    /// became a call to this.
    @discardableResult
    private func layOut(_ workspace: PaneWorkspace, key: Bool = true) -> WindowID {
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        for workstream in workspace.workstreams.workstreams where workspace.windows.window(hosting: workstream.id) == nil {
            workspace.windows.host(workstream: workstream.id, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        if key {
            workspace.windows.noteWindowBecameKey(window)
        }
        return window
    }

    private func port(for session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort)
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-workspace-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    // MARK: - Switching signals nothing

    /// Fails if `selectPane(id:)` ever called `close()`/`restart()`/signalled
    /// the session being switched away from, or if attach/detach around a
    /// selection change triggered a second spawn for either pane.
    @Test func switchingSelectionNeverSignalsTheProcessAndSpawnsExactlyOnce() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let sessionA = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream)
        let sessionB = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream)
        let fakeA = try port(for: sessionA)
        let fakeB = try port(for: sessionB)

        // Positive proof: both really running, both spawned exactly
        // once, before any switching happens.
        #expect(sessionA.state == .running)
        #expect(sessionB.state == .running)
        #expect(fakeA.startedRequests.count == 1)
        #expect(fakeB.startedRequests.count == 1)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        workspace.selectPane(id: sessionA.id)
        sessionA.attach(to: container)
        #expect(workspace.selectedPaneID == sessionA.id)

        workspace.selectPane(id: sessionB.id)
        sessionA.detach()
        sessionB.attach(to: container)
        #expect(workspace.selectedPaneID == sessionB.id)

        workspace.selectPane(id: sessionA.id)
        sessionB.detach()
        sessionA.attach(to: container)
        #expect(workspace.selectedPaneID == sessionA.id)

        #expect(fakeA.signals.isEmpty)
        #expect(fakeB.signals.isEmpty)
        #expect(fakeA.startedRequests.count == 1)
        #expect(fakeB.startedRequests.count == 1)
    }

    // MARK: - Scrollback survives a switch

    /// Reads a row OTHER than row 0 (`midRow`), which
    /// `visibleFirstLineForTesting` cannot reach (it is bounded to the
    /// visible viewport) - the exact trap the plan calls out: a test reading
    /// only row 0 would pass on a buffer that lost everything else. Fails if
    /// `detach()`/`attach(to:)` ever recreated `terminalView` (Rule 1
    /// violation), or if `PaneWorkspace` ever tore down and reopened a
    /// session on selection change instead of merely changing
    /// `selectedPaneID`.
    @Test func scrollbackSurvivesDetachAndReattachAcrossASwitchToAnotherPane() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let sessionA = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream)
        let sessionB = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        #expect(sessionA.state == .running)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        sessionA.attach(to: container)

        for lineNumber in 0..<200 {
            let text = "line-\(lineNumber)\r\n"
            sessionA.childProcessPort(sessionA.port, didReceive: ArraySlice(Array(text.utf8)))
        }
        let totalLines = sessionA.bufferLineCountForTesting
        // Positive proof: really wrote enough to exceed one screen.
        #expect(totalLines > 100)

        let row0Before = sessionA.lineTextForTesting(row: 0)
        let midRow = totalLines / 2
        let midRowBefore = sessionA.lineTextForTesting(row: midRow)
        #expect(row0Before.contains("line-0"))
        #expect(midRowBefore.contains("line-"))

        // Switch away: detach A, select and attach B.
        sessionA.detach()
        workspace.selectPane(id: sessionB.id)
        sessionB.attach(to: container)

        // Switch back: detach B, select and reattach A.
        sessionB.detach()
        workspace.selectPane(id: sessionA.id)
        sessionA.attach(to: container)

        #expect(sessionA.lineTextForTesting(row: 0) == row0Before)
        #expect(sessionA.lineTextForTesting(row: midRow) == midRowBefore)
    }

    // MARK: - Selection repair on close

    /// Fails if `closePane(id:)` stopped repairing selection SYNCHRONOUSLY
    /// inside itself (a gap there is a silently blank content area per the
    /// recovery matrix), if the clamped-index computation were wrong, or if
    /// `selectedPaneID` were left non-nil after the last pane closes.
    @Test func closingTheSelectedPaneRepairsSelectionToTheClampedNeighbourThenToNilWhenEmpty() {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        workspace.selectPane(id: b.id)
        // Positive proof: selection really landed on B before closing it.
        #expect(workspace.selectedPaneID == b.id)

        workspace.closePane(id: b.id)

        // b was at index 1 of [a, b, c]; after removal, panes = [a, c] and
        // the clamped index min(1, 1) = 1 -> c.
        #expect(workspace.selectedPaneID == c.id)
        #expect(workspace.panes.map(\.id) == [a.id, c.id])

        workspace.closePane(id: a.id)
        workspace.closePane(id: c.id)

        #expect(workspace.selectedPaneID == nil)
        #expect(workspace.panes.isEmpty)
    }

    // MARK: - Closing-set retention and its release

    /// Fails if `closePane(id:)` stopped inserting into `closingPanes`
    /// ENTIRELY (`sessionForTesting` would return `nil` immediately instead
    /// of the retained instance), or if `handleSessionDidClose(id:)` stopped
    /// clearing `closingPanes[id]` on termination delivery (the id would
    /// never leave `closingPaneIDsForTesting`).
    ///
    /// **Does NOT discriminate the relative order of `closingPanes[id] =
    /// session` and `panes.remove(at: index)` inside `closePane(id:)`.**
    /// Reversing those two lines would not redden this test: `closePane(id:)`
    /// binds `let session = panes[index]` before either of them runs, so a
    /// local strong reference spans the whole function regardless of
    /// statement order, and nothing can deallocate the session in the gap
    /// either ordering would create. That local binding, not the statement
    /// order, is the actual enforcement point - see its own comment in
    /// `closePane(id:)`.
    @Test func closingARunningPaneRetainsTheSessionUntilTerminationThenReleasesIt() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Closing", workstreamID: workstream)
        let fake = try port(for: session)
        // Positive proof: really running before close.
        #expect(session.state == .running)

        workspace.closePane(id: session.id)

        // Retention: gone from the rail, still strongly held.
        #expect(!workspace.panes.contains { $0.id == session.id })
        #expect(workspace.closingPaneIDsForTesting.contains(session.id))
        #expect(workspace.sessionForTesting(id: session.id) === session)
        #expect(fake.signals.count == 1)
        let firstSignal = try #require(fake.signals.first, "premise: exactly one signal was recorded")
        #expect(firstSignal.signal == SIGTERM)

        // Release: once the termination is delivered, the id leaves
        // `closingPanes`.
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        #expect(session.state == .closed)
        #expect(!workspace.closingPaneIDsForTesting.contains(session.id))
        #expect(workspace.sessionForTesting(id: session.id) == nil)
    }

    // MARK: - Closing backstop

    /// Fails if `closingBackstopFired(id:)` were deleted along with its call
    /// from the armed `Task` in `armClosingBackstop(id:)` - it is the SOLE
    /// clearer for a `closingPanes` entry whose termination never arrives
    /// (the fake here deliberately never calls `simulateTermination`, so
    /// nothing else in this test could release the reference), and without
    /// it `closingPanes` is a leak with no clearer at all (recovery matrix:
    /// "a closing pane's termination never arrives"). Driven through the
    /// internal hook rather than a real 10s sleep - same shape as
    /// `PaneSession`'s `spawnBackstopFired()`/
    /// `escalateIfStillTerminating(generation:)` test hooks.
    @Test func closingBackstopReleasesTheSessionWhenNoTerminationEverArrives() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Wedged", workstreamID: workstream)
        _ = try port(for: session)
        #expect(session.state == .running)

        workspace.closePane(id: session.id)
        // Positive proof: really moved into the closing set first, and the
        // fake never reports a termination (no `simulateTermination` call
        // anywhere in this test) - so without the backstop firing, nothing
        // here would ever release it.
        #expect(workspace.closingPaneIDsForTesting.contains(session.id))
        #expect(workspace.sessionForTesting(id: session.id) === session)

        workspace.closingBackstopFired(id: session.id)

        #expect(!workspace.closingPaneIDsForTesting.contains(session.id))
        #expect(workspace.sessionForTesting(id: session.id) == nil)
    }

    /// Firing `closingBackstopFired(id:)` for a stale id (already reaped by
    /// a real termination delivery) must be a harmless no-op, in particular
    /// one that never touches a DIFFERENT pane that is genuinely still
    /// closing at the same moment.
    ///
    /// This does NOT discriminate `closingBackstopFired(id:)`'s
    /// `guard closingPanes[id] != nil else { return }` in isolation -
    /// dropping only that guard is unfalsifiable here (and was unfalsifiable
    /// in an earlier, weaker version of this test too, contrary to what that
    /// version's doc comment claimed): Swift's dictionary subscript already
    /// treats assigning `nil` to an absent key as a no-op, so the two lines
    /// below the guard are harmless for a stale id whether or not the guard
    /// is present. What this DOES fail on is a plausible edit one level up -
    /// `closingBackstopFired(id:)` rewritten to clear `closingPanes`/
    /// `closingBackstops` wholesale (e.g. `.removeAll()`, mirroring
    /// `terminateAllForApplicationQuit()`'s own shape one MARK section down)
    /// instead of keying off the one `id` it was given - which would evict
    /// `survivor` below even though its own backstop never fired.
    @Test func closingBackstopFiringForAStaleIDDoesNotEvictAPaneStillGenuinelyClosing() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)

        // Reaped normally: closed, termination delivered, so its id is no
        // longer a key in `closingPanes` at all by the time the stray call
        // below happens.
        let reaped = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Reaped", workstreamID: workstream)
        let reapedPort = try port(for: reaped)
        workspace.closePane(id: reaped.id)
        reapedPort.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(workspace.sessionForTesting(id: reaped.id) == nil)

        // Opened after the first reaped, closed, but never given a
        // termination - genuinely still in `closingPanes`, with its own
        // live 10s backstop, when the stray call below fires.
        let survivor = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Survivor", workstreamID: workstream)
        _ = try port(for: survivor)
        workspace.closePane(id: survivor.id)
        #expect(workspace.closingPaneIDsForTesting.contains(survivor.id))

        // The stray call: `reaped.id` is no longer tracked anywhere.
        workspace.closingBackstopFired(id: reaped.id)

        #expect(!workspace.closingPaneIDsForTesting.contains(reaped.id))
        #expect(workspace.closingPaneIDsForTesting.contains(survivor.id))
        #expect(workspace.sessionForTesting(id: survivor.id) === survivor)
    }

    // MARK: - Stable rail order

    /// Fails if `panes` (or anything reading it) were ever sorted by state,
    /// attention, name, or recency - e.g. an accessor changed to
    /// `panes.sorted { ... }` instead of the raw append-order array.
    @Test func railOrderStaysStableAcrossAStateChangeAndIsNeverSorted() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)

        // Positive proof: append order, before any state diverges.
        #expect(workspace.panes.map(\.id) == [a.id, b.id, c.id])

        let fakeA = try port(for: a)
        fakeA.simulateTermination(generation: 1, rawWaitStatus: 9)
        // Positive proof the state really diverged.
        #expect(a.state == .exited(rawWaitStatus: 9))

        #expect(workspace.panes.map(\.id) == [a.id, b.id, c.id])
    }

    // MARK: - Quit sweeps every pane, including closing ones

    /// Fails if `terminateAllForApplicationQuit()` reverted to signalling
    /// only the selected pane, the session `selectedPaneID` names (the
    /// singular-vs-plural bug the plan names explicitly), or if it
    /// iterated only `panes` and skipped
    /// `closingPanes` - `fakeClosing`'s `terminateForQuitCount` is the
    /// discriminator for that second edit specifically, since a
    /// `panes`-only sweep would leave it at 0 while `fakeA`/`fakeB`/`fakeC`
    /// still pass.
    ///
    /// Each fake never marks itself `isRunning = false` on a signal (see
    /// `FakeChildProcessPort.signalProcessGroup`'s own doc comment - it
    /// deliberately acts as a SIGTERM-ignorer), so the bounded drain always
    /// times out and phase 2 always escalates: every session ends up with
    /// TWO signals (SIGTERM then SIGKILL), and `fakeClosing` - which already
    /// had one SIGTERM from its own `closePane(id:)` call before quit even
    /// starts - ends up with three. This is deterministic, not a timing
    /// race: `quitDrainDuration` is fixed at 0.05s and the fakes never
    /// report exiting, so the escalation always fires.
    @Test func quitSweepsEveryLivePaneAndEveryClosingPane() throws {
        let (workspace, workstream) = makeWorkspace(quitDrainDuration: 0.05)
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        workspace.selectPane(id: b.id)
        #expect(a.state == .running)
        #expect(b.state == .running)
        #expect(c.state == .running)

        // A fourth pane already mid-close (in `closingPanes`, not
        // `panes`) at the time quit happens.
        let closing = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Closing", workstreamID: workstream, select: false)
        let fakeClosing = try port(for: closing)
        workspace.closePane(id: closing.id)
        // Positive proof: really moved into the closing set, with its
        // own close-time SIGTERM already recorded.
        #expect(workspace.closingPaneIDsForTesting.contains(closing.id))
        #expect(fakeClosing.signals.count == 1)

        let fakeA = try port(for: a)
        let fakeB = try port(for: b)
        let fakeC = try port(for: c)

        workspace.terminateAllForApplicationQuit()

        // Quit's own SIGTERM (phase 1) then SIGKILL (phase 2, since the
        // fake never reports exiting during the drain).
        #expect(fakeA.signals.count == 2)
        let fakeAFirstSignal = try #require(fakeA.signals.first, "premise: fakeA recorded at least one signal")
        #expect(fakeAFirstSignal.signal == SIGTERM)
        let fakeASecondSignal = try #require(Self.element(1, of: fakeA.signals), "premise: fakeA recorded a second signal")
        #expect(fakeASecondSignal.signal == SIGKILL)
        #expect(fakeB.signals.count == 2)
        #expect(fakeC.signals.count == 2)
        // Closing's own close-time SIGTERM, plus quit's SIGTERM and
        // SIGKILL.
        #expect(fakeClosing.signals.count == 3)
        let fakeClosingSecondSignal = try #require(Self.element(1, of: fakeClosing.signals), "premise: fakeClosing recorded a second signal")
        #expect(fakeClosingSecondSignal.signal == SIGTERM)
        let fakeClosingThirdSignal = try #require(Self.element(2, of: fakeClosing.signals), "premise: fakeClosing recorded a third signal")
        #expect(fakeClosingThirdSignal.signal == SIGKILL)

        #expect(fakeA.terminateForQuitCount == 1)
        #expect(fakeB.terminateForQuitCount == 1)
        #expect(fakeC.terminateForQuitCount == 1)
        #expect(fakeClosing.terminateForQuitCount == 1)

        #expect(workspace.panes.isEmpty)
        #expect(workspace.closingPaneIDsForTesting.isEmpty)
        #expect(workspace.selectedPaneID == nil)
    }

    /// T6: discriminates two edits the test above (`fakeA.signals.count ==
    /// 2` etc.) never catches, BOTH silent there only because that test's
    /// fakes never clear `isRunning` on a signal. Uses
    /// `FakeChildProcessPort.terminatesAfterSignal` to make a session
    /// actually go not-running a short, real delay after SIGTERM - a
    /// COOPERATIVE child, unlike every other fake in this file. Fails (goes
    /// from 1 signal to 2, i.e. an unwanted SIGKILL) if EITHER: (1)
    /// `terminateAllForApplicationQuit()`'s entire bounded drain loop
    /// (`while ... RunLoop.current.run(...)`) were deleted - phase 2 would
    /// then run immediately after phase 1, before the delayed
    /// `isRunning = false` ever gets a run-loop turn to fire, so it would
    /// still see `isRunning == true` and SIGKILL a child that was actually
    /// already cooperating; or (2)
    /// `escalateApplicationQuitTermination()`'s `guard port.isRunning else
    /// { return }` were deleted - it would then unconditionally SIGKILL
    /// every session regardless of whether the drain already observed it
    /// exit.
    ///
    /// `quitDrainDuration` (0.3s) is chosen well above `terminatesAfterSignal`
    /// (50ms) so the drain's 0.05s-per-turn polling has several turns to
    /// observe the flip before its own deadline - not a real production
    /// wait, but the drain itself is inherently real-time-bounded
    /// (`RunLoop.current.run`), the same accepted real-timeout shape the
    /// test above already uses at 0.05s.
    @Test func quitSweepSkipsSigkillForASessionTheDrainActuallyObservedExit() throws {
        let (workspace, workstream) = makeWorkspace(quitDrainDuration: 0.3)
        layOut(workspace)
        let cooperative = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Cooperative", workstreamID: workstream, select: false)
        let fake = try port(for: cooperative)
        #expect(cooperative.state == .running)
        fake.terminatesAfterSignal = 0.05

        workspace.terminateAllForApplicationQuit()

        #expect(fake.signals.count == 1)
        let firstSignal = try #require(fake.signals.first, "premise: exactly one signal was recorded")
        #expect(firstSignal.signal == SIGTERM)
        #expect(!fake.isRunning)
    }

    // MARK: - Project rename propagation

    /// **Rewritten for Workstream Close and Project Manager slice D** (plan
    /// section 7): `projectDidRename(id:)` is deleted and
    /// `renameProject(id:to:)` replaces it. The three assertions and the
    /// removed-id case are kept; the removed id now expects
    /// `.refusedNotFound`, and the pane named after that project must stay
    /// unrenamed (under slice D's rule a non-refused rename WOULD rename it,
    /// so the name is what shows the refusal).
    ///
    /// Fails if `renameProject` stopped refreshing a live pane's
    /// `displayName` by `projectID` (recovery matrix: "project record
    /// renamed | panes hold `projectID`... live panes' `displayName`
    /// snapshots refreshed by id"), if it touched a DIFFERENT project's
    /// panes or a projectless one, or if a removed project id did anything
    /// but refuse.
    @Test func renameProjectPropagatesToLivePanesByIDOnly() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)

        let renamedFolder = makeTempDirectory()
        let untouchedFolder = makeTempDirectory()
        guard case .success(let renamedProject) = workspace.registry.addProject(folderPath: renamedFolder, displayName: "Old Name") else {
            Issue.record("expected addProject to succeed")
            return
        }
        guard case .success(let untouchedProject) = workspace.registry.addProject(folderPath: untouchedFolder, displayName: "Untouched") else {
            Issue.record("expected addProject to succeed")
            return
        }

        let renamedPane = workspace.openPane(record: renamedProject, workstreamID: workstream, select: false)
        let untouchedPane = workspace.openPane(record: untouchedProject, workstreamID: workstream, select: false)
        // A pane with no project at all (`projectID == nil`) - must also be
        // left alone.
        let projectlessPane = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "No Project", workstreamID: workstream, select: false)

        #expect(workspace.renameProject(id: renamedProject.id, to: "New Name") == .applied)

        #expect(renamedPane.displayName == "New Name")
        #expect(untouchedPane.displayName == "Untouched")
        #expect(projectlessPane.displayName == "No Project")

        // A removed/nonexistent id is refused, never a crash, and renames
        // nothing.
        workspace.registry.remove(id: untouchedProject.id)
        try #require(workspace.registry.record(id: untouchedProject.id) == nil, "premise: the project was removed")
        #expect(workspace.renameProject(id: untouchedProject.id, to: "Ghost") == .refusedNotFound)
        #expect(untouchedPane.displayName == "Untouched")
    }

    // MARK: - Ordinal selection

    /// **P5.3 (plan section 7, inverted test 6).** Cmd-N selects the Nth
    /// pane of `visiblePanes(inWindow: keyWindowID)`, matching the numbers
    /// that window's rail prints; out of range is a no-op; and - the NEW
    /// third case - with no key window the space is EMPTY and every ordinal
    /// is a no-op, never a fall-through to the global rail. The global
    /// `visiblePanes` is asserted to still hold three panes at that moment,
    /// so the fall-through this guards against would visibly select `b`.
    /// Fails if `selectPane(atOrdinal:)` used 0-based indexing without the
    /// `- 1`, dropped its range guard (a Cmd-9 with 3 panes would crash or
    /// select something), or indexed the global `visiblePanes` instead of
    /// the key window's (the state before implementation: Cmd-2 with no key
    /// window selects `b`).
    @Test func selectPaneByOrdinalSelectsTheNthRailRowOfTheKeyWindowAndNoOpsOutOfRangeOrWithNoKeyWindow() {
        let (workspace, workstream) = makeWorkspace()
        let window = layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        #expect(workspace.selectedPaneID == nil)
        #expect(workspace.windows.keyWindowID == window) // setup: the fixture's window is key
        #expect(workspace.visiblePanes(inWindow: window).map(\.id) == [a.id, b.id, c.id]) // setup: the window's own ordinal space

        workspace.selectPane(atOrdinal: 2)
        #expect(workspace.selectedPaneID == b.id)

        workspace.selectPane(atOrdinal: 1)
        #expect(workspace.selectedPaneID == a.id)

        workspace.selectPane(atOrdinal: 9)
        #expect(workspace.selectedPaneID == a.id)

        workspace.selectPane(atOrdinal: 0)
        #expect(workspace.selectedPaneID == a.id)

        // The third case: no key window, empty ordinal space.
        workspace.windows.noteWindowResignedKey(window)
        #expect(workspace.windows.keyWindowID == nil) // setup
        #expect(workspace.visiblePanes.map(\.id) == [a.id, b.id, c.id]) // the GLOBAL rail is unchanged: a fall-through would select from it
        #expect(workspace.visiblePanes(inWindow: nil).isEmpty)

        workspace.selectPane(atOrdinal: 2)
        #expect(workspace.selectedPaneID == a.id, "Cmd-2 with no key window selected a pane: the ordinal space fell back to the global rail")
        workspace.selectPane(atOrdinal: 3)
        #expect(workspace.selectedPaneID == a.id, "Cmd-3 with no key window selected a pane")
    }

    // MARK: - Cycle selection

    /// **P5.3 (plan section 7, inverted test 7).** Cycling wraps over the
    /// KEY window's panes in both directions; a no-op with zero panes AND
    /// a no-op with no key window (the space is empty even though the
    /// global rail still holds three). Fails if `cycleSelection(by:)`
    /// dropped its modulo-wrap arithmetic (`((currentIndex + delta) % count
    /// + count) % count`), if it stopped guarding the empty case (a crash
    /// on `[0]`), or if it iterated the global order instead of the key
    /// window's (the state before implementation: with no key window,
    /// Cmd-Shift-] moves from `c` to `a`).
    @Test func cycleSelectionWrapsInBothDirectionsWithinTheKeyWindowAndNoOpsWithZeroPanesOrNoKeyWindow() {
        let (workspace, workstream) = makeWorkspace()

        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == nil)
        workspace.selectPreviousPane()
        #expect(workspace.selectedPaneID == nil)

        let window = layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        #expect(workspace.windows.keyWindowID == window) // setup

        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == a.id)
        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == b.id)
        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == c.id)
        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == a.id)

        workspace.selectPreviousPane()
        #expect(workspace.selectedPaneID == c.id)

        // No key window: the cycle space is empty, selection stays put.
        workspace.windows.noteWindowResignedKey(window)
        #expect(workspace.windows.keyWindowID == nil) // setup
        #expect(workspace.visiblePanes.count == 3) // the global rail is unchanged
        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == c.id, "Cmd-Shift-] with no key window moved the selection: the cycle fell back to the global rail")
        workspace.selectPreviousPane()
        #expect(workspace.selectedPaneID == c.id)
    }

    // MARK: - Branch probe on open (F1)

    /// Fails if the `Task { [weak self] in await self?.refreshObservedBranch(for: session) }`
    /// call at the end of `openPane(projectID:folderPath:displayName:select:)`
    /// is ever removed - which is exactly what shipped before F1: the rail
    /// subtitle was blank for every pane opened through the ONLY normal
    /// entry point (`ProjectChooserSheet`'s "New Pane…"/"Open") and only
    /// filled in after the user Cmd-Tabbed away and back, since
    /// `refreshObservedBranches()` otherwise only ran from `bootstrap()` and
    /// the `didBecomeActive` observer. Uses an injected `branchProbe` (never
    /// `GitBranchProbe.probe` against a real `git`) so this is deterministic
    /// and forks no process. Polls with `Task.yield()`, not real time -
    /// `openPane`'s probe `Task` has no internal suspension besides the
    /// awaited `branchProbe` call itself, so it is ready to run on the next
    /// turn of this (also `@MainActor`) test's own actor, not gated on a
    /// wall-clock timer the way `quitDrainDuration` is.
    @Test func openPanePopulatesObservedBranchWithoutAnySeparateRefreshCall() async throws {
        let folder = makeTempDirectory()
        let scriptedInfo = GitBranchProbe.Info(isRepository: true, currentBranch: "feature-x", defaultBranch: "main", probeFailed: false)
        let (workspace, workstream) = makeWorkspace(branchProbe: { probedPath in
            probedPath == folder ? scriptedInfo : GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        })
        layOut(workspace)

        let session = workspace.openPane(projectID: nil, folderPath: folder, displayName: "Branchy", workstreamID: workstream)
        #expect(session.observedBranch == nil) // Not populated synchronously - openPane itself never awaits the probe.

        for _ in 0..<200 {
            if session.observedBranch != nil { break }
            await Task.yield()
        }

        #expect(session.observedBranch == "feature-x")
    }

    // MARK: - P2: bootstrap()/restorePanes() (D3 two-phase restore, F4)

    /// **F4 (P2 review): `restorePanes()`, the slice's DONE-WHEN, had zero
    /// test coverage.** Seeds a `FakeWorkstreamStore` directly (bypassing
    /// `WorkstreamRegistry` entirely, modelling "rows already on disk from a
    /// previous run") with two workstreams and panes in both, THEN
    /// constructs a fresh `PaneWorkspace` over that pre-seeded store and
    /// calls `bootstrap()` - the actual production restore path. Fails if:
    /// restore order stopped following `(workstream ordinal, pane ordinal)`;
    /// a restored pane's `claudeSessionID` were not threaded from
    /// `PaneRecord.claudeSessionId`; a restored pane's `initialState` were
    /// anything other than `.dormant` (which would spawn a child during
    /// `bootstrap()`, unacceptable since `bootstrap()` runs under the real
    /// test host too - see that method's own doc comment); or `spawnPermitted`
    /// stopped being threaded through (a `.dormant` pane never spawns
    /// regardless, so this is belt-and-suspenders, not the primary
    // MARK: - The CLI choice reaches the session, the row, and back again

    /// **The whole of property S2's practical value.** A pane's CLI is
    /// chosen once at creation and must reach two places that cannot
    /// disagree: the live `PaneSession`, which decides what gets exec'd,
    /// and the persisted `PaneRecord`, which is what a relaunch reads. If
    /// only the session got it, the pane would run Codex today and resume
    /// as Claude tomorrow, handing a Codex session id to `claude --resume`
    /// - a silent wrong-conversation resume rather than a failure.
    ///
    /// The Claude pane in the same test is the paired positive: an
    /// implementation hardcoding `.codex` in either place passes every
    /// Codex assertion here.
    ///
    /// Production edit that makes this fail: drop `cli:` from either the
    /// `PaneSession(...)` construction or the `PaneRecord(...)` insert in
    /// `openPane(projectID:folderPath:displayName:workstreamID:cli:select:)`.
    @Test func openPaneThreadsTheChosenCLIIntoBothTheSessionAndThePersistedRow() throws {
        let store = FakeWorkstreamStore()
        let (workspace, workstream) = makeWorkspace(workstreamStore: store)

        let codexPane = workspace.openPane(projectID: nil, folderPath: "/tmp/flightdeck-cli-codex", displayName: "Codex", workstreamID: workstream, cli: .codex)
        let claudePane = workspace.openPane(projectID: nil, folderPath: "/tmp/flightdeck-cli-claude", displayName: "Claude", workstreamID: workstream, cli: .claude)

        #expect(codexPane.cli == .codex)
        #expect(claudePane.cli == .claude)

        let rows = try store.loadAll().panes
        try #require(rows.count == 2, "premise: both panes were persisted")
        let byID = Dictionary(grouping: rows, by: { $0.id })
        #expect(byID[codexPane.id]?.first?.cli == .codex)
        #expect(byID[claudePane.id]?.first?.cli == .claude)
    }

    /// **The same property as `openPaneThreadsTheChosenCLIIntoBothTheSessionAndThePersistedRow`
    /// above, but through the overload production actually calls.** That
    /// test drives the primitive
    /// `openPane(projectID:folderPath:displayName:workstreamID:cli:select:)`
    /// directly, by its own doc comment. `Flightdeck/UI/ProjectChooserSheet.swift`
    /// never calls the primitive - both its call sites (the per-row "Open"
    /// button and `addFolder()`) call the convenience
    /// `openPane(record:workstreamID:cli:select:)`, which forwards to the
    /// primitive. A forwarding bug in that one line is invisible to the
    /// sibling test, which never goes through this overload at all. This
    /// test and the sibling above are deliberately kept separate rather than
    /// merged or deduplicated - they cover two different call shapes, and
    /// production only ever uses this one.
    ///
    /// The Claude record is the paired positive, for the same reason the
    /// sibling test keeps one: an implementation hardcoding `.codex` (or
    /// `.claude`) in the convenience overload's forwarding call would pass
    /// every assertion on the record that happens to match the hardcoded
    /// value.
    ///
    /// Production edit that makes this fail: hardcoding the `cli:` argument
    /// in `openPane(record:workstreamID:cli:select:)`'s forwarding call to
    /// the primitive, e.g.
    /// ```
    /// openPane(projectID: record.id, folderPath: record.folderPath, displayName: record.displayName, workstreamID: workstreamID, cli: .claude, select: select)
    /// ```
    /// regardless of the `cli` this overload itself received.
    @Test func openPaneRecordConvenienceOverloadForwardsTheChosenCLIIntoBothTheSessionAndThePersistedRow() throws {
        let store = FakeWorkstreamStore()
        let (workspace, workstream) = makeWorkspace(workstreamStore: store)
        let codexRecord = ProjectRecord(folderPath: "/tmp/flightdeck-cli-record-codex", displayName: "Codex Record")
        let claudeRecord = ProjectRecord(folderPath: "/tmp/flightdeck-cli-record-claude", displayName: "Claude Record")

        let codexPane = workspace.openPane(record: codexRecord, workstreamID: workstream, cli: .codex)
        let claudePane = workspace.openPane(record: claudeRecord, workstreamID: workstream, cli: .claude)

        #expect(codexPane.cli == .codex)
        #expect(claudePane.cli == .claude)

        let rows = try store.loadAll().panes
        try #require(rows.count == 2, "premise: both panes were persisted")
        let byID = Dictionary(grouping: rows, by: { $0.id })
        #expect(byID[codexPane.id]?.first?.cli == .codex)
        #expect(byID[claudePane.id]?.first?.cli == .claude)
    }

    /// The other end of the same property: a persisted `.codex` row must
    /// come back as a `.codex` session across a relaunch. Without this,
    /// `openPane` could thread the CLI perfectly and every restored pane
    /// would still resume as Claude, which is the failure the column exists
    /// to prevent and the one a user only discovers after the relaunch.
    ///
    /// Production edit that makes this fail: drop `cli: record.cli` from
    /// the `PaneSession(...)` construction in `PaneWorkspace.restorePanes`.
    @Test func bootstrapRestoresEachPanesPersistedCLINotADefault() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restore CLI")
        let codexRow = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-codex", displayName: "Codex", cli: .codex, ordinal: 0)
        let claudeRow = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-claude", displayName: "Claude", cli: .claude, ordinal: 1)
        try store.insertPane(codexRow)
        try store.insertPane(claudeRow)

        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: store,
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: false
        )
        workspace.bootstrap()

        let restored = workspace.panes.sorted { $0.displayName < $1.displayName }
        try #require(restored.count == 2, "premise: both rows restored")
        #expect(restored.map { $0.cli } == [CLIKind.claude, .codex])
    }

    /// **Property S3's other half, at the session rather than the view.**
    /// A Codex pane in Slice A reports work honestly and cannot report
    /// being blocked at all: its `PermissionRequest` fires where no human
    /// is waiting, it has no `Notification` event, and V-CX7 established
    /// it asks blocking questions as plain assistant text rather than
    /// through a tool call. So the pane must say so, on an axis SEPARATE
    /// from "the hook channel is broken", which it is not.
    ///
    /// The Claude pane is the paired positive and the reason the reason
    /// string is asserted non-empty rather than exact: a marker with no
    /// text renders as a blank badge, which reads as a rendering bug.
    ///
    /// Production edit that makes this fail: return `.available` for every
    /// pane, or return `.unavailable` for every pane (which would tell
    /// every Claude Code user their needs-you does not work).
    /// **Constructed directly rather than through `openPane`, on purpose.**
    /// Routing this through `openPane` would make it depend on the CLI
    /// threading that `openPaneThreadsTheChosenCLIIntoBothTheSessionAndThePersistedRow`
    /// above is the test FOR, so a failure there would halt this one on a
    /// premise and leave `needsYouAvailability` unobserved. Two defects,
    /// two independent tests.
    @Test func onlyACodexPaneReportsThatNeedsYouIsUnavailable() throws {
        func session(_ cli: CLIKind) -> PaneSession {
            PaneSession(
                identity: PaneIdentity(folderPath: "/tmp/flightdeck-nya-\(cli)"),
                port: FakeChildProcessPort(),
                spawnPermitted: false,
                cli: cli,
                locator: Self.succeedingLocator()
            )
        }
        let codexPane = session(.codex)
        let claudePane = session(.claude)
        try #require(codexPane.cli == .codex, "premise: the fixture built a Codex pane")

        #expect(claudePane.needsYouAvailability == .available)

        guard case .unavailable(let reason) = codexPane.needsYouAvailability else {
            Issue.record("expected .unavailable for a Codex pane, got \(codexPane.needsYouAvailability)")
            return
        }
        #expect(!reason.isEmpty, "an empty reason renders as a blank marker, which reads as a rendering bug")
    }

    /// assertion).
    @Test func bootstrapRestoresPersistedPanesAsDormantInWorkstreamThenPaneOrdinalOrderWithSessionIdsThreaded() throws {
        let store = FakeWorkstreamStore()
        let workstreamA = try store.createWorkstream(name: "A") // ordinal 0
        let workstreamB = try store.createWorkstream(name: "B") // ordinal 1
        let mintedID = UUID()
        let paneA1 = PaneRecord(workstreamId: workstreamA.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-a1", displayName: "A1", claudeSessionId: mintedID, ordinal: 0)
        let paneA2 = PaneRecord(workstreamId: workstreamA.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-a2", displayName: "A2", ordinal: 1)
        let paneB1 = PaneRecord(workstreamId: workstreamB.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-b1", displayName: "B1", ordinal: 0)
        try store.insertPane(paneA1)
        try store.insertPane(paneA2)
        try store.insertPane(paneB1)

        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: store,
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )

        workspace.bootstrap()

        // Restore order: workstream A (ordinal 0) before workstream B
        // (ordinal 1); within A, pane ordinal 0 before pane ordinal 1.
        #expect(workspace.panes.map(\.displayName) == ["A1", "A2", "B1"])
        // NO spawn happened during restore - every restored session is
        // `.dormant`, never `.idle`/`.awaitingGeometry`/`.running`.
        #expect(workspace.panes.allSatisfy { $0.state == .dormant })
        // `claudeSessionID` threaded from the row, not dropped or reset.
        #expect(workspace.panes.first(where: { $0.displayName == "A1" })?.claudeSessionID == mintedID)
        #expect(workspace.panes.first(where: { $0.displayName == "A2" })?.claudeSessionID == nil)
    }

    /// **F4, the selection half.** A persisted `selectedPaneId` that no
    /// longer names a live (restored) pane - a row deleted by hand, a
    /// corrupt partial restore - must be dropped silently, never crash and
    /// never leave `selectedPaneID` pointing at nothing meaningful. Fails if
    /// `restorePanes()`'s `panes.contains(where: { $0.id == restoredID })`
    /// guard were removed: `selectedPaneID` would then be set to the ghost
    /// id, an id no session in `panes` carries, and every reader of the
    /// cursor (`selectNextPaneNeedingAttention()`, and the persisted
    /// selection on the next launch) would resolve it to nothing forever
    /// with no way to tell that from "nothing was ever selected". The test
    /// reads `selectedPaneID` directly - the cursor itself, which is what
    /// `restorePanes()` writes - and asserts it is neither the ghost nor
    /// anything else. (P5.3 Amendment 2 deleted `PaneWorkspace.selectedPane`,
    /// the resolved-session view of this cursor this test used to read: its
    /// last production reader moved to `commandTargetPane`, and A2-P6
    /// correctly flagged it as held up by tests alone.)
    @Test func bootstrapDropsARestoredSelectionThatNoLongerNamesALivePane() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Only")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-only", displayName: "Only", ordinal: 0)
        try store.insertPane(pane)
        let ghost = PaneID() // never inserted as a pane row
        try store.setSelectedPane(id: ghost)

        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: store,
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )

        workspace.bootstrap()

        #expect(workspace.panes.map(\.displayName) == ["Only"])
        #expect(workspace.selectedPaneID == nil)
        #expect(workspace.selectedPaneID != ghost, "the restore kept a cursor naming a pane no session carries")
        #expect(!workspace.panes.contains(where: { $0.id == ghost }), "premise: the ghost id names no restored session")
    }

    /// The positive pairing: a persisted selection that DOES still name a
    /// live restored pane survives `bootstrap()` intact.
    @Test func bootstrapRestoresAPersistedSelectionThatStillNamesALivePane() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Only")
        let paneA = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-selA", displayName: "A", ordinal: 0)
        let paneB = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-restore-selB", displayName: "B", ordinal: 1)
        try store.insertPane(paneA)
        try store.insertPane(paneB)
        try store.setSelectedPane(id: paneB.id)

        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: store,
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )

        workspace.bootstrap()

        #expect(workspace.selectedPaneID == paneB.id)
    }

    // MARK: - P2: workstream rename never breaks a live pane (property P4)

    /// **Property P4, the plan's exact wording.** Falsifying edit: anything
    /// in `WorkstreamRegistry`/`PaneWorkspace` that looks a pane or workstream up
    /// by NAME instead of `WorkstreamID`/`PaneID` (a `first(where: { $0.name ==
    /// ... })`), or that recreates a `PaneSession` on a rename. Renames a
    /// workstream holding TWO live fake-port sessions and asserts both
    /// `PaneSession` object identities (`===`), both `PaneID`s, and both
    /// fake ports' `startedRequests.count` are UNCHANGED - Rule 1's payoff,
    /// a rename is a pure label change.
    @Test func renamingAWorkstreamWithTwoLivePanesTouchesNothingButTheName() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let fakeA = try port(for: a)
        let fakeB = try port(for: b)
        #expect(a.state == .running)
        #expect(b.state == .running)
        let startedBefore = (fakeA.startedRequests.count, fakeB.startedRequests.count)
        let signalsBefore = (fakeA.signals.count, fakeB.signals.count)

        workspace.renameWorkstream(id: workstream, to: "Renamed Workstream")

        #expect(workspace.workstreams.workstreams.first(where: { $0.id == workstream })?.name == "Renamed Workstream")
        // Object identity: the SAME `PaneSession` instances, not
        // recreated ones with coincidentally-equal ids, and still the live,
        // in-`panes` sessions (not moved into `closingPanes`).
        #expect(workspace.sessionForTesting(id: a.id) === a)
        #expect(workspace.sessionForTesting(id: b.id) === b)
        #expect(workspace.panes.map(\.id).contains(a.id))
        #expect(workspace.panes.map(\.id).contains(b.id))
        // No process was touched: no new signal, no new spawn.
        #expect(fakeA.startedRequests.count == startedBefore.0)
        #expect(fakeB.startedRequests.count == startedBefore.1)
        #expect(fakeA.signals.count == signalsBefore.0)
        #expect(fakeB.signals.count == signalsBefore.1)
        #expect(a.state == .running)
        #expect(b.state == .running)
    }

    // MARK: - P2: workstream delete closes its panes before deleting the row (matrix row 2)

    /// Fails if `deleteWorkstream(id:)` deleted the workstream ROW first (or
    /// deleted it directly via `workstreams.deleteWorkstream` without ever routing
    /// through `closePane(id:)`) - either edit would drop the pane rows via
    /// `ON DELETE CASCADE`/the fake store's cascade out from under a STILL
    /// LIVE `PaneSession` with no SIGTERM ever sent, exactly the "silent
    /// kill, silent reparent" matrix row 2 forbids.
    @Test func deletingAWorkstreamClosesItsLivePanesBeforeDeletingTheWorkstreamRow() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let fakeA = try port(for: a)
        let fakeB = try port(for: b)
        #expect(a.state == .running)
        #expect(b.state == .running)

        workspace.deleteWorkstream(id: workstream)

        // Each live pane went through the NORMAL close path - a real
        // SIGTERM, not a silent kill.
        #expect(fakeA.signals.count == 1)
        let fakeAFirstSignal = try #require(fakeA.signals.first, "premise: fakeA recorded exactly one signal")
        #expect(fakeAFirstSignal.signal == SIGTERM)
        #expect(fakeB.signals.count == 1)
        let fakeBFirstSignal = try #require(fakeB.signals.first, "premise: fakeB recorded exactly one signal")
        #expect(fakeBFirstSignal.signal == SIGTERM)
        #expect(a.state == .terminating(intent: .close))
        #expect(b.state == .terminating(intent: .close))
        // Retained in `closingPanes` exactly like any other close, not
        // dropped/leaked.
        #expect(workspace.closingPaneIDsForTesting.contains(a.id))
        #expect(workspace.closingPaneIDsForTesting.contains(b.id))
        // And the workstream row itself is gone.
        #expect(!workspace.workstreams.workstreams.contains { $0.id == workstream })
    }

    // MARK: - P2: a failed insertPane must not leave an orphaned live pane (F2)

    /// **F2 (P2 review).** Falsifying edit: remove the `guard
    /// (workstreams.panesByWorkstream[workstreamID] ?? []).contains(where: {
    /// $0.id == session.id })` check from `PaneWorkspace.openPane` (or keep
    /// it but drop the `panes.removeAll`/`session.close()` teardown). Either
    /// edit leaves a `PaneSession` appended to `workspace.panes` - reachable
    /// by the workspace's own quit sweep and geometry broadcast, so a real
    /// child could still be running - with NO row in
    /// `workstreams.panesByWorkstream`, which is what the rail actually
    /// renders from: no rail row, no close button, no ordinal, unreachable
    /// and unkillable from the UI.
    @Test func aFailedInsertPaneTearsDownTheSessionRatherThanLeavingAnOrphanedLivePane() throws {
        let store = FakeWorkstreamStore()
        let (workspace, workstream) = makeWorkspace(workstreamStore: store)
        layOut(workspace)
        struct InsertFailure: Error {}
        store.insertPaneError = InsertFailure()

        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Doomed", workstreamID: workstream)

        // Negative proof: no live rail row, no child left running.
        #expect(workspace.panes.isEmpty)
        #expect(workspace.sessionForTesting(id: session.id) == nil)
        #expect(workspace.workstreams.panesByWorkstream[workstream]?.isEmpty ?? true)
        #expect(session.state == .closed)
        #expect(workspace.selectedPaneID == nil)

        // Positive proof: a TARGETED banner exists, not just the generic
        // `workstreams.lastSaveError` alone - the finding's own point is
        // that the generic text does not say a pane specifically was lost.
        #expect(workspace.lastPaneOpenFailure != nil)
        #expect(workspace.registryBanners.contains { $0 == workspace.lastPaneOpenFailure })
    }

    // MARK: - P2: an empty workstream survives its last pane closing (matrix row 3)

    /// Fails if `closePane(id:)` ever auto-deleted an emptied workstream as a
    /// side effect - matrix row 3: "the workstream stays, empty. Auto-deleting
    /// a user-named container as a side effect of closing a pane destroys a
    /// name the user chose and cannot be undone."
    @Test func closingTheLastPaneInAWorkstreamLeavesTheWorkstreamInPlaceAndEmpty() throws {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let onlyPane = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Only", workstreamID: workstream, select: false)
        let fake = try port(for: onlyPane)
        #expect(onlyPane.state == .running)
        #expect(workspace.workstreams.panesByWorkstream[workstream]?.count == 1) // setup

        workspace.closePane(id: onlyPane.id)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        #expect(workspace.workstreams.workstreams.contains { $0.id == workstream })
        #expect(workspace.workstreams.panesByWorkstream[workstream]?.isEmpty ?? true)
    }

    // MARK: - P2: collapsed workstreams hold no ordinal (matrix row 24, F6)

    /// **P5.3 (plan section 7, inverted test 8).** Collapsing removes a
    /// workstream's panes from the KEY WINDOW's ordinal space. Both
    /// workstreams are hosted in ONE window (created before `layOut`, which
    /// hosts every workstream it finds), so this test keeps testing
    /// collapse and nothing else - the two-window case is
    /// `PaneWorkspaceWindowTests` (rows W7, W22). Fails if
    /// `visiblePanes(inWindow:)` stopped filtering out panes belonging to a
    /// COLLAPSED workstream, or if `selectPane(atOrdinal:)` fell back to an
    /// unfiltered order - either edit would let Cmd-N select (or print an
    /// ordinal number for) a pane the rail is not even showing. Two
    /// workstreams, panes in BOTH, so a naive "just skip the collapsed one"
    /// edit that happened to filter the wrong workstream would still be
    /// caught.
    @Test func collapsingAWorkstreamRemovesItsPanesFromVisiblePanesAndFromOrdinalSelection() throws {
        let (workspace, workstreamOne) = makeWorkspace()
        guard let workstreamTwo = workspace.createWorkstream(name: "Two")?.id else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let window = layOut(workspace)
        #expect(workspace.windows.hostedWorkstreams(in: window).count == 2) // setup: both hosted in the one key window
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstreamOne, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstreamOne, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstreamTwo, select: false)
        // Positive proof: all three visible before any collapse, in the
        // window's space and in the global one.
        #expect(workspace.visiblePanes(inWindow: window).map(\.id) == [a.id, b.id, c.id])
        #expect(workspace.visiblePanes.map(\.id) == [a.id, b.id, c.id])

        workspace.toggleCollapse(id: workstreamOne)

        // Negative proof: A and B are gone from the visible/ordinal space -
        // ONLY C (workstream two, never collapsed) remains.
        #expect(workspace.visiblePanes(inWindow: window).map(\.id) == [c.id])
        #expect(workspace.visiblePanes.map(\.id) == [c.id])

        workspace.selectPane(atOrdinal: 1)
        #expect(workspace.selectedPaneID == c.id)

        // Cmd-2 is now out of range (only one visible pane) - a no-op, not
        // a crash and not a fall-through to a hidden pane.
        workspace.selectPane(atOrdinal: 2)
        #expect(workspace.selectedPaneID == c.id)

        workspace.toggleCollapse(id: workstreamOne)
        #expect(workspace.visiblePanes(inWindow: window).map(\.id) == [a.id, b.id, c.id])
    }

    /// **P5.3 (plan section 7, inverted test 9).** Matrix row 24, scoped to
    /// the FRONT window: Cmd-Shift-] cycles every pane the key window hosts
    /// (collapsed or not) and EXPANDS the target's workstream when it lands
    /// on a hidden one. **The narrowing the plan names and understates,
    /// pinned here as a negative rather than a comment (user-approved):** a
    /// pane in a workstream hosted by ANOTHER window is no longer reachable
    /// by cycling at all - from `b` the cycle wraps to `a`, never to `d` in
    /// window B, in either direction. Fails if `cycleSelection(by:)` were
    /// changed to iterate the window's `visiblePanes` (it would skip the
    /// collapsed workstream's pane), if `selectTargetExpandingIfNeeded`
    /// stopped expanding (selection lands on an invisible pane), or if it
    /// still iterated the global `allPanesInWorkstreamOrder` (the state
    /// before implementation: the cycle reaches `d`).
    @Test func cycleSelectionReachesAPaneInACollapsedWorkstreamOfTheKeyWindowAndNeverAPaneInAnotherWindow() throws {
        let (workspace, workstreamOne) = makeWorkspace()
        guard let workstreamTwo = workspace.createWorkstream(name: "Two")?.id else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let window = layOut(workspace)
        guard let workstreamThree = workspace.createWorkstream(name: "Three")?.id else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let other = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstreamThree, in: other)
        workspace.contentSizeDidChange(windowID: other, size: CGSize(width: 800, height: 600))
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstreamOne, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstreamTwo, select: false)
        let d = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "D", workstreamID: workstreamThree, select: false)
        #expect(d.state == .running) // setup: hosted in the other window, laid out there
        workspace.selectPane(id: a.id)
        workspace.toggleCollapse(id: workstreamTwo)
        // Positive proof: B really is hidden now (workstream two collapsed),
        // and the key window hosts one and two but not three.
        #expect(workspace.visiblePanes(inWindow: window).map(\.id) == [a.id])
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == workstreamTwo })?.isCollapsed == true)
        #expect(workspace.windows.keyWindowID == window)
        #expect(workspace.windows.window(hosting: workstreamThree) == other)

        workspace.selectNextPane()

        #expect(workspace.selectedPaneID == b.id)
        // The landing pane's workstream was expanded so it is actually
        // visible now - selection is never left pointing at something the
        // rail is not showing.
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == workstreamTwo })?.isCollapsed == false)
        #expect(workspace.visiblePanes(inWindow: window).map(\.id).contains(b.id))

        // The negative: the next step wraps within the key window to `a`,
        // never to `d` in the other window; and the previous step from `a`
        // lands on `b`, never on `d`.
        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == a.id, "Cmd-Shift-] reached a pane hosted by another window")
        workspace.selectPreviousPane()
        #expect(workspace.selectedPaneID == b.id, "Cmd-Shift-[ reached a pane hosted by another window")
        #expect(workspace.selectedPaneID != d.id)
    }

    // MARK: - P2: a pane moved between workstreams keeps its session and child

    /// Fails if `movePane(id:toWorkstream:)` ever tore down and reopened the
    /// session (Rule 1 violation), or if it updated `session.workstreamID`
    /// SPECULATIVELY ahead of a successful store write. Positive proof the
    /// row-level move really happened (`panesByWorkstream` regrouping) is
    /// paired with the negative proof that nothing about the live object
    /// changed.
    @Test func movingAPaneBetweenWorkstreamsKeepsTheSameSessionObjectAndChildAlive() throws {
        let (workspace, workstreamOne) = makeWorkspace()
        layOut(workspace)
        guard let workstreamTwo = workspace.createWorkstream(name: "Destination")?.id else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Movable", workstreamID: workstreamOne, select: false)
        let fake = try port(for: session)
        #expect(session.state == .running)
        #expect(session.workstreamID == workstreamOne) // setup

        workspace.movePane(id: session.id, toWorkstream: workstreamTwo)

        // Same object, same port, no signal, no new spawn - Rule 1's payoff.
        #expect(workspace.sessionForTesting(id: session.id) === session)
        #expect(session.port as? FakeChildProcessPort === fake)
        #expect(fake.signals.isEmpty)
        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
        // The row-level move really happened.
        #expect(session.workstreamID == workstreamTwo)
        #expect(workspace.workstreams.panesByWorkstream[workstreamTwo]?.contains { $0.id == session.id } == true)
        #expect(workspace.workstreams.panesByWorkstream[workstreamOne]?.contains { $0.id == session.id } != true)
    }

    // MARK: - P3: attention wiring

    /// **Falsifiability property P3.** Raising needs-you on the LAST pane
    /// must not reorder `visiblePanes` (the rail's own rendering source) at
    /// all - fails if any ordering source were changed to sort by
    /// `attention`, e.g. `.sorted { $0.attention == .needsYou }`.
    @Test func railOrderIsInvariantWhenAPaneRaisesNeedsYou() {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        let c = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        let orderBefore = workspace.visiblePanes.map(\.id)
        #expect(orderBefore == [a.id, b.id, c.id]) // setup

        c.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(c.attention == .needsYou) // setup: the raise really happened

        #expect(workspace.visiblePanes.map(\.id) == orderBefore)
    }

    @Test func selectNextPaneNeedingAttentionIsAGuardedNoOpWithZeroCandidates() {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream)
        #expect(workspace.panesNeedingAttention.isEmpty) // setup

        workspace.selectNextPaneNeedingAttention()

        #expect(workspace.selectedPaneID == a.id)
    }

    /// Matrix rows 38/39. Fails if `selectNextPaneNeedingAttention()`
    /// dropped its wrap-around (`% candidates.count`) or picked the wrong
    /// starting point.
    @Test func selectNextPaneNeedingAttentionCyclesThroughCandidatesAndWraps() {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        let b = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: workstream, select: false)
        _ = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "C", workstreamID: workstream, select: false)
        a.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        b.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p2"))
        #expect(workspace.panesNeedingAttention.map(\.id) == [a.id, b.id]) // setup
        workspace.selectPane(id: b.id)
        // Selecting `b` discharges ITS needs-you (matrix row 23) - re-raise
        // it so this test genuinely has two live candidates to cycle
        // through, rather than accidentally relying on the one auto-cleared
        // by selection.
        b.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p2-again"))
        #expect(workspace.panesNeedingAttention.map(\.id) == [a.id, b.id]) // setup

        workspace.selectNextPaneNeedingAttention()
        #expect(workspace.selectedPaneID == a.id) // wrapped past b, back to a

        // `a`'s own needs-you was just discharged by the select above -
        // re-raise so the SECOND call still has two real candidates.
        a.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1-again"))
        workspace.selectNextPaneNeedingAttention()
        #expect(workspace.selectedPaneID == b.id)
    }

    /// Matrix row 39: landing on a pane inside a COLLAPSED workstream
    /// expands it, mirroring Cmd-]/[' own `selectTargetExpandingIfNeeded`.
    @Test func selectNextPaneNeedingAttentionExpandsACollapsedWorkstream() {
        let (workspace, workstream) = makeWorkspace()
        layOut(workspace)
        let a = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        a.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        workspace.toggleCollapse(id: workstream)
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == workstream })?.isCollapsed == true) // setup

        workspace.selectNextPaneNeedingAttention()

        #expect(workspace.workstreams.workstreams.first(where: { $0.id == workstream })?.isCollapsed == false)
        #expect(workspace.selectedPaneID == a.id)
    }

    /// **Falsifiability property P4's `PaneWorkspace`-level half - the
    /// POSITIVE, narrowed at P5.3 (plan section 7, inverted test 1).**
    /// Selecting a pane hosted in the KEY window while the app is active
    /// discharges it and records `.selected`. Fails if `setSelectedPaneID(_:)`
    /// stopped calling `session.dischargeAttention(reason: .selected)` for
    /// the newly-selected pane. The negative sibling is directly below.
    @Test func selectingAPaneInTheKeyWindowDischargesItsNeedsYou() {
        let (workspace, workstream) = makeWorkspace()
        let window = layOut(workspace)
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup
        #expect(workspace.windows.isKeyWindow(window)) // setup: the fixture's window is key
        #expect(workspace.attention.isAppActive) // setup

        workspace.selectPane(id: session.id)

        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .selected)
    }

    /// **T-D1b, P5.3 property S3.5 - the NEGATIVE sibling the plan requires
    /// beside the positive above.** The same fixture with the window NOT
    /// key (under the test host nothing is key unless a test says so, which
    /// is exactly the trap: this negative would pass on an empty registry
    /// for the wrong reason, so the positive control in the same body makes
    /// the window key and selects again). A selection in a non-key window
    /// changes the selection and discharges nothing; the ledger stays `nil`.
    /// Production edit that makes it fail: remove the
    /// `windows.isKeyWindow(...) && attention.isAppActive` condition from
    /// `setSelectedPaneID`'s discharge (`needsYouSince` reads `nil` and the
    /// ledger reads `.selected` after the first select - the state before
    /// implementation). The fuller two-window form is
    /// `PaneWorkspaceWindowTests.selectingAPaneInANonKeyWindowSelectsButDoesNotDischarge`.
    @Test func selectingAPaneInANonKeyWindowSelectsButDoesNotDischargeItsNeedsYou() {
        let (workspace, workstream) = makeWorkspace()
        let window = layOut(workspace, key: false)
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream, select: false)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup
        #expect(workspace.windows.keyWindowID == nil) // setup: nothing is key

        workspace.selectPane(id: session.id)

        #expect(workspace.selectedPaneID == session.id)
        #expect(session.attentionSignal.needsYouSince != nil, "a selection in a non-key window discharged")
        #expect(session.attention == .needsYou)
        #expect(session.lastDischargeReason == nil)

        // Positive control.
        workspace.windows.noteWindowBecameKey(window)
        workspace.selectPane(id: session.id)
        #expect(session.attention != .needsYou, "the positive control did not discharge: the fixture cannot tell the key gate from a broken clearer")
        #expect(session.lastDischargeReason == .selected)
    }

    /// **Falsifiability property P4's activation half - narrowed at P5.3
    /// (plan section 7, inverted test 2, D2).** `didBecomeActive`
    /// discharges the KEY window's presented pane, and only that one - NOT
    /// the global `selectedPaneID`. The fixture makes the two disagree:
    /// `session` (in the key window's workstream) is selected first, then
    /// `other` (in a workstream hosted by a second, non-key window) is
    /// selected, so the global selection is `other` while the key window
    /// presents `session`. Activation must discharge `session` and leave
    /// `other` raised. `bootstrap()` is what actually wires the observer,
    /// and `attention.start()` inside it is gated on
    /// `!AppRuntimeConfig.isRunningUnderTestHost`, so this never opens a
    /// real loopback listener. Fails if the observer stopped discharging
    /// (both stay raised), or if it discharged the global selection (the
    /// state before implementation: `other` clears, `session` stays
    /// raised). The three-window cardinality form is
    /// `PaneWorkspaceWindowTests.activationDischargesOnlyTheKeyWindowsPresentedPaneAcrossThreeWindows`.
    @Test func becomingActiveDischargesTheKeyWindowsPresentedPaneNotTheGlobalSelection() async {
        let (workspace, workstream) = makeWorkspace()
        workspace.bootstrap()
        let window = layOut(workspace)
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: workstream)
        guard let otherWorkstream = workspace.createWorkstream(name: "Other")?.id else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let otherWindow = workspace.windows.claimWindow()
        workspace.windows.host(workstream: otherWorkstream, in: otherWindow)
        workspace.contentSizeDidChange(windowID: otherWindow, size: CGSize(width: 800, height: 600))
        let other = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Other", workstreamID: otherWorkstream)
        #expect(other.state == .running) // setup
        #expect(workspace.selectedPaneID == other.id) // setup: the GLOBAL selection is the other window's pane
        #expect(workspace.windows.keyWindowID == window) // setup: the first window is key
        #expect(workspace.presentedPane(inWindow: window)?.id == session.id) // setup: the key window presents `session`
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        other.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p2"))
        #expect(session.attention == .needsYou) // setup
        #expect(other.attention == .needsYou) // setup

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        // `queue: .main` delivery is asynchronous relative to `post(...)`
        // even when called from the main thread - poll rather than assert
        // immediately, the same bounded-iteration shape
        // `PaneSessionLifecycleTests.awaitCondition` uses for its own
        // Notification-adjacent asynchronous hop.
        for _ in 0..<200 {
            if session.attention != .needsYou { break }
            await Task.yield()
        }

        #expect(session.attention != .needsYou, "activation did not discharge the key window's presented pane")
        #expect(session.lastDischargeReason == .appBecameActive)
        #expect(other.attention == .needsYou, "activation discharged the global selection, which lives in a window that is not key")
        #expect(other.lastDischargeReason == nil)
    }

    /// Matrix row 40's `HookListener` half. `FlightdeckTests` is hosted by
    /// the real app, so `bootstrap()` genuinely runs during `xcodebuild
    /// test` (as `becomingActiveDischargesTheCurrentlySelectedPanesNeedsYou`
    /// above already relies on) - this asserts the OTHER half of that same
    /// call never fires: `attention.start()` must stay behind the
    /// `!AppRuntimeConfig.isRunningUnderTestHost` guard. Falsifying edit:
    /// delete that guard in `bootstrap()` - this test would then see
    /// `listenerState` move off `.idle` (to `.starting`, and likely
    /// `.ready(port:)` moments later) the instant `bootstrap()` returns.
    @Test func bootstrapNeverStartsTheAttentionListenerUnderTheTestHost() {
        let (workspace, _) = makeWorkspace()

        workspace.bootstrap()

        #expect(workspace.attention.listenerState == .idle)
    }
}
