import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// Workstream Close and Project Manager, slice C: close a workstream in a
/// window (plan sections 2.3, 3, 4.3 and 5.3, as changed by Amendment 1's
/// Q1 ruling: a close stops every live child after a confirmation, and
/// leaves every pane `.dormant` with its row and session id).
///
/// Every workspace here is the in-memory fixture
/// (`PerWindowWorkspaceFixture`: `FakeWorkstreamStore`, `FakeWindowStore`,
/// `FakeChildProcessPort` per pane), so a signal is a recorded
/// `FakeChildProcessPort.signals` entry and a store write is a recorded
/// `FakeWindowStore` call. Nothing here spawns a real process. The real
/// GRDB half (the marker surviving a reload, the `CHECK`, dormant restore)
/// is `WorkstreamClosedMigrationTests`.
///
/// **Expected values are the plan's and Amendment 1's text**, never read
/// back from production: the outcome cases and counts (Amendment 1
/// sections 4.2 and 6), the dialog literals (section 4.1), the reopen list
/// order (plan row C21's pinned example).
@MainActor
@Suite("Workstream close (slice C, Amendment 1)")
struct WorkstreamCloseTests {
    private typealias F = PerWindowWorkspaceFixture

    private struct InjectedFailure: Error {}

    private static let layoutSize = CGSize(width: 800, height: 600)

    /// One workspace with one workstream `W` hosted by one open window `A`.
    /// `laidOut` lays `A` out once (so every pane opened afterwards spawns
    /// at once against its fake port); `false` claims and hosts only, so a
    /// pane opened afterwards stays `.idle` (no geometry is known anywhere).
    private struct Hosted {
        let workspace: PaneWorkspace
        let windowStore: FakeWindowStore
        let workstreamStore: FakeWorkstreamStore
        let window: WindowID
        let workstream: WorkstreamID
    }

    private func makeHosted(_ name: String = "W", laidOut: Bool = true, workstreamStore: FakeWorkstreamStore? = nil, restoreFirst: Bool = false) throws -> Hosted {
        let windowStore = FakeWindowStore()
        let store = workstreamStore ?? FakeWorkstreamStore()
        let workspace = try F.makeWorkspace(windowStore: windowStore, workstreamStore: store)
        let workstream: WorkstreamID
        if restoreFirst {
            workspace.loadPersistedState()
            let loaded = workspace.workstreams.workstreams.first { record in record.name == name }
            workstream = try #require(loaded, "fixture premise: the seeded workstream loaded").id
        } else {
            workstream = try F.createWorkstream(workspace, name)
        }
        try #require(workspace.windows.window(hosting: workstream) == nil, "fixture premise: with no window open, W is hosted nowhere")
        let window: WindowID
        if laidOut {
            window = F.openWindow(workspace, hosting: [workstream], size: Self.layoutSize)
        } else {
            window = workspace.windows.claimWindow()
            workspace.windows.host(workstream: workstream, in: window)
            try #require(workspace.lastContentSize == nil, "fixture premise: nothing has laid out, so a new pane stays idle")
        }
        try #require(workspace.windows.window(hosting: workstream) == window, "fixture premise: A hosts W")
        return Hosted(workspace: workspace, windowStore: windowStore, workstreamStore: store, window: window, workstream: workstream)
    }

    private func signals(_ session: PaneSession) throws -> [Int32] {
        try F.port(for: session).signals.map { entry in entry.signal }
    }

    private func liveIDs(_ workspace: PaneWorkspace) -> [PaneID] {
        workspace.panes.map { session in session.id }
    }

    /// A handful of main-queue turns, so a respawn scheduled by the
    /// termination handler (the `.restart` arm hops one turn) would have
    /// run before the assertion that none did.
    private func yieldTurns(_ count: Int = 20) async {
        for _ in 0..<count {
            await Task.yield()
        }
    }

    // MARK: - K1, K2: a confirmed close stops every live child

    /// **Row K1, SP-1'b.** A confirmed close of W (hosted by A) holding a
    /// `.running` Claude pane and a `.running` Codex pane returns
    /// `.closed(stoppedPaneCount: 2)`; each pane gets exactly one SIGTERM
    /// and reads `.terminating(intent: .stop)` with its watchdog armed; the
    /// Claude pane keeps its session id; the rows are unchanged; both panes
    /// stay in `panes`. W is unhosted and closed, in memory and in the
    /// store, through ONE `closeWorkstream` write and no `host` write; A's
    /// rail has no section for W.
    ///
    /// Production edit that makes this fail: stop through `closePane(id:)`
    /// (the rows go and the panes leave `panes`, M-C1a); unhost through
    /// `host(nil)` plus a separate closed write; skip the store write.
    @Test func aConfirmedCloseStopsLivePanesAndKeepsTheirRowsAndSessionIDs() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let claude = try F.openRunningPane(workspace, "claude pane", in: hosted.workstream)
        let codex = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "codex pane", workstreamID: hosted.workstream, cli: .codex, select: false)
        try #require(codex.state == .running, "fixture premise: the Codex pane reached .running against its fake port")
        try #require(try signals(claude).isEmpty, "premise: nothing has signalled the Claude pane yet")
        try #require(try signals(codex).isEmpty, "premise: nothing has signalled the Codex pane yet")
        let claudeSessionID = try #require(claude.claudeSessionID, "premise: the fresh Claude spawn minted and persisted a session id")
        let rowsBefore = workspace.workstreams.panesByWorkstream[hosted.workstream] ?? []
        try #require(rowsBefore.count == 2, "premise: W holds exactly the two rows")
        let hostWritesBefore = hosted.windowStore.hostCallCount

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(outcome == .closed(stoppedPaneCount: 2))
        #expect(try signals(claude) == [SIGTERM])
        #expect(try signals(codex) == [SIGTERM])
        #expect(claude.state == .terminating(intent: .stop))
        #expect(codex.state == .terminating(intent: .stop))
        #expect(claude.isTerminationWatchdogArmed)
        #expect(codex.isTerminationWatchdogArmed)
        #expect(claude.claudeSessionID == claudeSessionID)
        let rowsAfter = workspace.workstreams.panesByWorkstream[hosted.workstream] ?? []
        #expect(rowsAfter == rowsBefore)
        let live = liveIDs(workspace)
        #expect(live.contains(claude.id))
        #expect(live.contains(codex.id))

        #expect(workspace.windows.window(hosting: hosted.workstream) == nil)
        #expect(workspace.windows.isClosed(hosted.workstream))
        #expect(hosted.windowStore.closeWorkstreamCallCount == 1)
        #expect(hosted.windowStore.hostCallCount == hostWritesBefore, "the close wrote hosting separately from the closed marker")
        #expect(hosted.windowStore.closedWorkstreams.contains(hosted.workstream))
        #expect(hosted.windowStore.hosting[hosted.workstream] == nil)
        let sectionIDs = workspace.railModel(inWindow: hosted.window).sections.map { section in section.id }
        #expect(!sectionIDs.contains(hosted.workstream))
    }

    /// **Row K2, SP-1'd.** A shell pane is stopped with SIGHUP and a Claude
    /// pane beside it with SIGTERM: each gets its own `cli.closeSignal`.
    ///
    /// Production edit that makes this fail: `stop()` sends a literal
    /// `SIGTERM` (M-C1e).
    @Test func stoppingAShellPaneSendsSIGHUP() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let shell = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "shell pane", workstreamID: hosted.workstream, cli: .shell, select: false)
        try #require(shell.state == .running, "fixture premise: the shell pane reached .running against its fake port")
        let claude = try F.openRunningPane(workspace, "claude pane", in: hosted.workstream)

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(outcome == .closed(stoppedPaneCount: 2))
        #expect(try signals(shell) == [SIGHUP])
        #expect(try signals(claude) == [SIGTERM])
        #expect(shell.state == .terminating(intent: .stop))
    }

    // MARK: - SP-1'a: never stop without a confirmation

    /// **SP-1'a, Amendment 1 section 4.1.** An unconfirmed close of a
    /// workstream with live children changes nothing and names the live
    /// panes, as the rail titles them (a ` #1`/` #2` suffix for two panes
    /// sharing a name), in stored order; a pane with no child (an exited
    /// one) is not named. No signal, W still hosted and not closed, no
    /// store write.
    ///
    /// Production edit that makes this fail: drop the `.needsConfirmation`
    /// early return (M-C1b); name every pane rather than the live ones;
    /// name panes by display name without the rail suffix.
    @Test func aCloseWithActivePanesAsksFirstAndChangesNothing() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let first = try F.openRunningPane(workspace, "api", in: hosted.workstream)
        let exited = try F.openRunningPane(workspace, "gone", in: hosted.workstream)
        let second = try F.openRunningPane(workspace, "api", in: hosted.workstream)
        let web = try F.openRunningPane(workspace, "web", in: hosted.workstream)
        let exitedPort = try F.port(for: exited)
        exitedPort.simulateTermination(generation: exitedPort.currentGeneration, rawWaitStatus: 256)
        try #require(exited.state == .exited(rawWaitStatus: 256), "fixture premise: one pane has no live child")

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)

        #expect(outcome == .needsConfirmation(activePaneNames: ["api #1", "api #2", "web"]))
        for session in [first, second, web] {
            #expect(try signals(session).isEmpty, "an unconfirmed close signalled a live pane")
            #expect(session.state == .running)
        }
        #expect(workspace.windows.window(hosting: hosted.workstream) == hosted.window)
        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(hosted.windowStore.closeWorkstreamCallCount == 0)
    }

    // MARK: - K3, SP-1'c: nothing live, nothing asked

    /// **Row K3.** W holds no live child: an `.idle` pane, an
    /// `.awaitingGeometry` pane, an `.exited`, an `.ioError` and a
    /// `.preflightFailed` pane, and two restored panes, one `.dormant` and
    /// one `.resumeFailed`. An UNconfirmed close closes at once with
    /// `.closed(stoppedPaneCount: 0)`; nothing is signalled; the first five
    /// become `.dormant`; `.dormant` and `.resumeFailed` are unchanged.
    ///
    /// Production edit that makes this fail: ask for confirmation whenever
    /// W has any pane; leave the no-child states alone (M-C1d); move
    /// `.resumeFailed` to `.dormant` (it loses "Start fresh session").
    @Test func aCloseWithNoLivePaneAsksNothingAndLeavesEveryPaneDormant() throws {
        let seeded = FakeWorkstreamStore()
        let seededWorkstream = try seeded.createWorkstream(name: "W")
        let dormantID = PaneID()
        let resumeFailedID = PaneID()
        let resumeFailedSessionID = UUID()
        try seeded.insertPane(PaneRecord(id: dormantID, workstreamId: seededWorkstream.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "dormant", claudeSessionId: UUID(), ordinal: 0))
        try seeded.insertPane(PaneRecord(id: resumeFailedID, workstreamId: seededWorkstream.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "resume failed", claudeSessionId: resumeFailedSessionID, ordinal: 1))
        let hosted = try makeHosted("W", laidOut: false, workstreamStore: seeded, restoreFirst: true)
        let workspace = hosted.workspace

        let dormant = try #require(workspace.sessionForTesting(id: dormantID), "fixture premise: the dormant row restored")
        let resumeFailed = try #require(workspace.sessionForTesting(id: resumeFailedID), "fixture premise: the second row restored")
        try #require(dormant.state == .dormant, "fixture premise: restore is dormant")
        resumeFailed.resume()
        let resumeFailedPort = try F.port(for: resumeFailed)
        resumeFailedPort.simulateTermination(generation: resumeFailedPort.currentGeneration, rawWaitStatus: 256)
        try #require(resumeFailed.state == .resumeFailed(sessionID: resumeFailedSessionID, rawWaitStatus: 256), "fixture premise: a fast non-zero exit after a resume reads as resumeFailed")

        let idle = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "idle", workstreamID: hosted.workstream, select: false)
        try #require(idle.state == .idle, "fixture premise: with no geometry known, a new pane stays idle")
        let awaiting = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "awaiting", workstreamID: hosted.workstream, select: false)
        awaiting.attach(to: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
        try #require(awaiting.state == .awaitingGeometry, "fixture premise: attaching an idle pane with no layout awaits geometry")
        let exited = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "exited", workstreamID: hosted.workstream, select: false)
        exited.applyGeometry(size: Self.layoutSize)
        let exitedPort = try F.port(for: exited)
        exitedPort.simulateTermination(generation: exitedPort.currentGeneration, rawWaitStatus: 256)
        try #require(exited.state == .exited(rawWaitStatus: 256), "fixture premise: exited")
        let ioError = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "io error", workstreamID: hosted.workstream, select: false)
        ioError.applyGeometry(size: Self.layoutSize)
        let ioErrorPort = try F.port(for: ioError)
        ioErrorPort.simulateTermination(generation: ioErrorPort.currentGeneration, rawWaitStatus: nil)
        try #require(ioError.state == .ioError, "fixture premise: ioError")
        let missingFolder = TestScratch.root.appendingPathComponent("klassterm-close-missing-\(UUID().uuidString)").path
        let preflightFailed = workspace.openPane(projectID: nil, folderPath: missingFolder, displayName: "preflight failed", workstreamID: hosted.workstream, select: false)
        preflightFailed.applyGeometry(size: Self.layoutSize)
        let preflightFailedIsFailed: Bool
        if case .preflightFailed = preflightFailed.state { preflightFailedIsFailed = true } else { preflightFailedIsFailed = false }
        try #require(preflightFailedIsFailed, "fixture premise: a missing working directory fails preflight")

        let everyPane = [dormant, resumeFailed, idle, awaiting, exited, ioError, preflightFailed]
        let signalCountsBefore = try everyPane.map { session in try signals(session).count }

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)

        #expect(outcome == .closed(stoppedPaneCount: 0))
        let signalCountsAfter = try everyPane.map { session in try signals(session).count }
        #expect(signalCountsAfter == signalCountsBefore, "a close with no live child sent a signal")
        #expect(idle.state == .dormant)
        #expect(awaiting.state == .dormant)
        #expect(exited.state == .dormant)
        #expect(ioError.state == .dormant)
        #expect(preflightFailed.state == .dormant)
        #expect(dormant.state == .dormant)
        #expect(resumeFailed.state == .resumeFailed(sessionID: resumeFailedSessionID, rawWaitStatus: 256))
        #expect(workspace.windows.isClosed(hosted.workstream))
        #expect(workspace.windows.window(hosting: hosted.workstream) == nil)
    }

    /// **SP-1'c.** A pane waiting for geometry in a closed workstream never
    /// spawns by itself: after the close, the geometry backstop firing
    /// starts nothing. Positive control in the same body: the same
    /// backstop on an awaiting pane of a workstream that stays open does
    /// spawn, so "starts nothing" is a measurement.
    ///
    /// Production edit that makes this fail: `stop()` leaves
    /// `.idle`/`.awaitingGeometry` alone (M-C1d).
    @Test func aPendingSpawnInAClosedWorkstreamNeverSpawns() throws {
        let hosted = try makeHosted(laidOut: false)
        let workspace = hosted.workspace
        let other = try F.createWorkstream(workspace, "Other")
        workspace.windows.host(workstream: other, in: hosted.window)

        let closing = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "closing", workstreamID: hosted.workstream, select: false)
        closing.attach(to: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
        let staying = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "staying", workstreamID: other, select: false)
        staying.attach(to: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
        try #require(closing.state == .awaitingGeometry, "fixture premise: the closing pane awaits geometry")
        try #require(staying.state == .awaitingGeometry, "fixture premise: the control pane awaits geometry")

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(outcome == .closed(stoppedPaneCount: 0))

        closing.spawnBackstopFired()
        staying.spawnBackstopFired()

        #expect(try F.port(for: closing).startedRequests.isEmpty, "a pane in a closed workstream spawned on its geometry backstop")
        #expect(closing.state == .dormant)
        #expect(try F.port(for: staying).startedRequests.count == 1, "control: the backstop spawns a pane in an open workstream")
    }

    // MARK: - K4-K6: the stop intent's termination

    /// **Row K4, SP-1'b.** The termination of a stopped pane lands
    /// `.dormant`: not `.closed`, and no respawn (still one start after
    /// several main-queue turns). The pane stays in `panes`, its row stays
    /// with the same session id, and it has no live child.
    ///
    /// Production edit that makes this fail: the `.stop` arm calls
    /// `markClosed()` (M-C1c); the `.stop` arm respawns like `.restart`.
    @Test func aStoppedPaneLandsDormantNotClosed() async throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        let sessionID = try #require(pane.claudeSessionID, "premise: the pane holds a minted session id")
        let port = try F.port(for: pane)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        try #require(pane.state == .terminating(intent: .stop), "premise: the confirmed close stopped the pane")

        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        await yieldTurns()

        #expect(pane.state == .dormant)
        #expect(port.startedRequests.count == 1, "a stopped pane respawned")
        #expect(!pane.hasLiveChild)
        #expect(liveIDs(workspace).contains(pane.id))
        let row = (workspace.workstreams.panesByWorkstream[hosted.workstream] ?? []).first { record in record.id == pane.id }
        #expect(row?.claudeSessionId == sessionID)
        #expect(pane.claudeSessionID == sessionID)
    }

    /// **Row K5.** A child that ignores the stop signal is SIGKILLed by the
    /// per-session watchdog (driven directly, the existing pattern), and
    /// the pane stays `.terminating(intent: .stop)` ("Stopping…").
    ///
    /// Production edit that makes this fail: `stop()` does not arm the
    /// watchdog, or sends no signal.
    @Test func aStopIgnorerIsSIGKILLedByTheWatchdog() throws {
        let hosted = try makeHosted()
        let pane = try F.openRunningPane(hosted.workspace, "p", in: hosted.workstream)
        let port = try F.port(for: pane)
        _ = hosted.workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        #expect(pane.isTerminationWatchdogArmed)
        try #require(port.isRunning, "premise: the fake child ignored the signal")

        pane.escalateIfStillTerminating(generation: port.currentGeneration)

        #expect(try signals(pane) == [SIGTERM, SIGKILL])
        #expect(pane.state == .terminating(intent: .stop))
    }

    /// **Row K6.** A pane already `.terminating(intent: .restart)` counts
    /// as active (it is named in the confirmation). The confirmed close
    /// replaces its intent with `.stop` in place, sends no second signal,
    /// and its termination lands `.dormant` with no respawn.
    ///
    /// Production edit that makes this fail: count only `.running` as live;
    /// `stop()` ignores a `.terminating(.restart)` pane (it respawns);
    /// `stop()` signals again.
    @Test func stopOverridesAPendingRestart() async throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "restarting", in: hosted.workstream)
        let port = try F.port(for: pane)
        pane.restart()
        try #require(pane.state == .terminating(intent: .restart), "premise: a restart is pending")
        try #require(try signals(pane).count == 1, "premise: the restart signalled once")

        let asked = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(asked == .needsConfirmation(activePaneNames: ["restarting"]))

        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(pane.state == .terminating(intent: .stop))
        #expect(try signals(pane).count == 1, "stop signalled a pane that was already terminating")

        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        await yieldTurns()

        #expect(pane.state == .dormant)
        #expect(port.startedRequests.count == 1, "the overridden restart still respawned")
    }

    // MARK: - K7: worktree panes

    /// **Row K7.** A worktree-owning pane is stopped like any other: no
    /// teardown prompt is raised in A, and after its termination the
    /// worktree record is still attached to the (now dormant) pane.
    /// Positive control in the same body: closing that pane afterwards
    /// through `closePane(id:)` DOES detach the record, so "still attached"
    /// discriminates a stop from a close.
    ///
    /// Production edit that makes this fail: stop through `closePane(id:)`
    /// (M-C1a) or through `closeDecision` (a prompt appears).
    @Test func stoppingAWorktreePaneRaisesNoTeardownPromptAndKeepsTheRecordAttached() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "worktree pane", in: hosted.workstream)
        let inserted = try #require(workspace.worktrees.insert(WorktreeRecord(repoPath: "/tmp/klassterm-close-repo", worktreePath: pane.identity.folderPath, branch: "feature", state: .active)), "fixture premise: the worktree record inserted")
        workspace.worktrees.attach(worktreeID: inserted.id, paneID: pane.id)
        try #require(workspace.worktrees.record(forPane: pane.id)?.id == inserted.id, "fixture premise: the record is attached to the pane")
        let port = try F.port(for: pane)

        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)

        #expect(workspace.presentedTeardownPrompt(inWindow: hosted.window) == nil)
        #expect(workspace.pendingCloseRequest(inWindow: hosted.window) == nil)
        #expect(workspace.worktrees.record(forPane: pane.id)?.id == inserted.id)
        #expect(pane.state == .dormant)

        workspace.closePane(id: pane.id)
        #expect(workspace.worktrees.record(forPane: pane.id) == nil, "control: closePane detaches the record, so the check above can tell a stop from a close")
    }

    // MARK: - K8: needs-you leaves every surface

    /// **Row K8.** A stopped needs-you pane leaves the needs-you count and
    /// the attention queue the moment the close runs, without a discharge
    /// (no ledger entry: nobody visited it). Control: a needs-you pane in a
    /// workstream that stays open is still counted and queued.
    ///
    /// The notification withdrawal half is
    /// `aConfirmedCloseWithdrawsTheNotificationOfExactlyTheNeedsYouPane`,
    /// through the `attentionNotifier` seam.
    ///
    /// Production edit that makes this fail: skip stopping a needs-you
    /// pane; clear it by `dischargeAttention` (writes the ledger).
    @Test func stoppingANeedsYouPaneClearsItFromTheQueueAndWithdrawsItsNotification() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let other = try F.createWorkstream(workspace, "Other")
        workspace.windows.host(workstream: other, in: hosted.window)
        let closing = try F.openRunningPane(workspace, "closing", in: hosted.workstream)
        let staying = try F.openRunningPane(workspace, "staying", in: other)
        try F.raise(closing, promptID: "p1")
        try F.raise(staying, promptID: "p2")
        let queuedBefore = workspace.attentionQueue.map { entry in entry.id }
        try #require(queuedBefore.contains(closing.id), "premise: the closing pane is queued")
        try #require(closing.lastDischargeReason == nil, "premise: no discharge has cleared the closing pane")

        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(closing.attention != .needsYou)
        let needingAttention = workspace.panesNeedingAttention.map { session in session.id }
        #expect(!needingAttention.contains(closing.id))
        #expect(needingAttention.contains(staying.id), "control: an open workstream's needs-you pane is still counted")
        let queuedAfter = workspace.attentionQueue.map { entry in entry.id }
        #expect(!queuedAfter.contains(closing.id))
        #expect(queuedAfter.contains(staying.id), "control: an open workstream's needs-you pane is still queued")
        #expect(closing.lastDischargeReason == nil, "the close was recorded as a discharge")
    }

    /// **Row K8, the withdrawal half (post-implementation, through
    /// `PaneWorkspace.init`'s `attentionNotifier` seam).** W holds a
    /// needs-you pane whose notification was delivered, and a running pane
    /// that never raised. A confirmed close stops both, and the notifier
    /// records a withdrawal for exactly the needs-you pane: the quiet pane,
    /// stopped by the same close, gets none (the paired positive), so the
    /// withdrawal is keyed on needs-you, not on "was stopped".
    ///
    /// Withdrawals are compared from a baseline taken just before the
    /// close, so one from any earlier path (a discharge on selection) could
    /// not satisfy the assertion.
    ///
    /// Production edit that makes this fail: drop the
    /// `attention.notifier.withdraw(paneID:)` call from `closeWorkstream`
    /// (the new withdrawals read `[]`); or withdraw every stopped pane
    /// rather than the needs-you ones (they read both ids); or read
    /// `session.attention` after `stop()` instead of before (a stopped pane
    /// no longer reads `.needsYou`, so the new withdrawals read `[]`).
    @Test func aConfirmedCloseWithdrawsTheNotificationOfExactlyTheNeedsYouPane() throws {
        let notifier = FakeAttentionNotifier()
        let workspace = try F.makeWorkspace(windowStore: FakeWindowStore(), attentionNotifier: notifier)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream], size: Self.layoutSize)
        try #require(workspace.windows.window(hosting: workstream) == window, "fixture premise: A hosts W")
        let needsYou = try F.openRunningPane(workspace, "needs you", in: workstream)
        let quiet = try F.openRunningPane(workspace, "quiet", in: workstream)
        try F.raise(needsYou, promptID: "p1")
        try #require(quiet.attention != .needsYou, "fixture premise: the quiet pane never raised")
        let noticeTitle = "Needs you"
        workspace.attention.notifier.post(paneID: needsYou.id, title: noticeTitle, body: "fixture")
        let postedIDs = notifier.posts.map { post in post.paneID }
        try #require(postedIDs == [needsYou.id], "fixture premise: the workspace's notifier is the fake, and it holds exactly the needs-you pane's notification")
        let baseline = notifier.withdrawals.count

        let outcome = workspace.closeWorkstream(workstream, inWindow: window, stoppingActivePanes: true)

        try #require(outcome == .closed(stoppedPaneCount: 2), "premise: the confirmed close stopped both panes")
        let newWithdrawals = Array(notifier.withdrawals.dropFirst(baseline))
        #expect(newWithdrawals == [needsYou.id])
        #expect(!newWithdrawals.contains(quiet.id), "a pane that was not needs-you had its notification withdrawn")
    }

    // MARK: - K9, R-C1: resolved at the moment of the click

    /// **Row K9, first half (recount at confirm).** The dialog named P1 and
    /// P2. Before the confirm, P2 exits and P3 (idle when asked) starts.
    /// The confirm stops what is live NOW: P1 and P3 are signalled
    /// (`stoppedPaneCount: 2`), P2 goes `.dormant` unsignalled.
    ///
    /// Production edit that makes this fail: stop the names captured at
    /// ask time; signal an exited pane.
    @Test func aConfirmationActsOnTheLiveSetAtConfirmTime() throws {
        let hosted = try makeHosted(laidOut: false)
        let workspace = hosted.workspace
        let p1 = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "P1", workstreamID: hosted.workstream, select: false)
        let p2 = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "P2", workstreamID: hosted.workstream, select: false)
        let p3 = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "P3", workstreamID: hosted.workstream, select: false)
        p1.applyGeometry(size: Self.layoutSize)
        p2.applyGeometry(size: Self.layoutSize)
        try #require(p1.state == .running && p2.state == .running, "fixture premise: P1 and P2 run")
        try #require(p3.state == .idle, "fixture premise: P3 has no child yet")

        let asked = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(asked == .needsConfirmation(activePaneNames: ["P1", "P2"]))

        let p2Port = try F.port(for: p2)
        p2Port.simulateTermination(generation: p2Port.currentGeneration, rawWaitStatus: 0)
        p3.applyGeometry(size: Self.layoutSize)
        try #require(p2.state == .exited(rawWaitStatus: 0), "premise: P2 exited between ask and confirm")
        try #require(p3.state == .running, "premise: P3 started between ask and confirm")

        let confirmed = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(confirmed == .closed(stoppedPaneCount: 2))
        #expect(try signals(p1) == [SIGTERM])
        #expect(try signals(p3) == [SIGTERM])
        #expect(try signals(p2).isEmpty, "an exited pane was signalled")
        #expect(p2.state == .dormant)
    }

    /// **Row K9, second half, and SP-3 gating every signal.** The dialog
    /// was shown in A; W then moved to B; the confirm from A stops nothing
    /// and writes nothing. Permit in the same body: the same confirm from B
    /// closes W and stops the pane.
    ///
    /// Production edit that makes this fail: delete the hosted-here guard
    /// (M-C3; the refusal then stops the pane); resolve hosting before the
    /// dialog rather than at the confirm.
    @Test func aConfirmationForAMovedWorkstreamStopsNothing() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        let asked = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(asked == .needsConfirmation(activePaneNames: ["p"]))
        let other = F.openWindow(workspace, hosting: [], size: Self.layoutSize)
        workspace.windows.host(workstream: hosted.workstream, in: other)

        let stale = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(stale == .refusedNotHostedHere)
        #expect(try signals(pane).isEmpty, "a confirm from a window that no longer hosts W stopped a pane")
        #expect(pane.state == .running)
        #expect(workspace.windows.window(hosting: hosted.workstream) == other)
        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(hosted.windowStore.closeWorkstreamCallCount == 0)

        let fromHost = workspace.closeWorkstream(hosted.workstream, inWindow: other, stoppingActivePanes: true)
        #expect(fromHost == .closed(stoppedPaneCount: 1), "permit: the hosting window's confirm closes")
        #expect(try signals(pane) == [SIGTERM])
    }

    /// **Row R-C1, SP-3, fixture 6.1.** A and B adopted through production's
    /// own entry; W hosted by A, then by B; A's stale header closes W:
    /// `.refusedNotHostedHere`, W stays in B, not closed, no store write.
    /// Permit: the close from B succeeds. **The refusal half alone is green
    /// at the stub** (the stub refuses everything); mutation M-C3 proves it.
    ///
    /// Production edit that makes this fail: delete the guard
    /// `window(hosting:) == windowID` (M-C3).
    @Test func aCloseFromAWindowThatNoLongerHostsItDoesNothing() throws {
        let windowStore = FakeWindowStore()
        let workspace = try F.makeWorkspace(windowStore: windowStore)
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w = try F.createWorkstream(workspace, "W")
        workspace.windows.host(workstream: w, in: a)
        workspace.windows.host(workstream: w, in: b)
        try #require(workspace.windows.window(hosting: w) == b, "fixture premise: W moved to B")

        let refused = workspace.closeWorkstream(w, inWindow: a, stoppingActivePanes: true)

        #expect(refused == .refusedNotHostedHere)
        #expect(workspace.windows.window(hosting: w) == b)
        #expect(!workspace.windows.isClosed(w))
        #expect(windowStore.closeWorkstreamCallCount == 0)

        let permitted = workspace.closeWorkstream(w, inWindow: b, stoppingActivePanes: true)
        #expect(permitted == .closed(stoppedPaneCount: 0), "permit: B hosts W, so B's close closes it")
        #expect(workspace.windows.isClosed(w))
    }

    // MARK: - C2, C3: what the window shows afterwards

    /// **Row C2.** A shows W1 (its selected pane P1) and hosts W2 (whose
    /// remembered pane is P2). Closing W1 moves A to W2's remembered pane.
    ///
    /// Production edit that makes this fail: leave W1 hosted; clear W2's
    /// remembered pane.
    @Test func theWindowFallsToItsNextWorkstream() throws {
        let hosted = try makeHosted("W1")
        let workspace = hosted.workspace
        let w2 = try F.createWorkstream(workspace, "W2")
        workspace.windows.host(workstream: w2, in: hosted.window)
        let p2 = try F.openRunningPane(workspace, "P2", in: w2, select: true)
        let p1 = try F.openRunningPane(workspace, "P1", in: hosted.workstream, select: true)
        try #require(workspace.presentedPane(inWindow: hosted.window)?.id == p1.id, "fixture premise: A presents P1")
        try #require(workspace.windows.selectedPane(inWorkstream: w2) == p2.id, "fixture premise: W2 remembers P2")

        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(workspace.presentedWorkstream(inWindow: hosted.window) == w2)
        #expect(workspace.presentedPane(inWindow: hosted.window)?.id == p2.id)
    }

    /// **Row C3.** Closing A's only workstream leaves A open, hosting
    /// nothing, with an empty rail and no presented pane; W still exists,
    /// so the rail's empty copy is "No workstreams in this window.".
    ///
    /// Production edit that makes this fail: close the window when its last
    /// workstream closes; delete W instead of closing it.
    @Test func closingTheLastWorkstreamLeavesTheWindowOpenAndEmpty() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        _ = try F.openRunningPane(workspace, "p", in: hosted.workstream, select: true)

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(outcome == .closed(stoppedPaneCount: 1))
        #expect(workspace.windows.openWindowIDs.contains(hosted.window))
        #expect(workspace.windows.hostedWorkstreams(in: hosted.window).isEmpty)
        #expect(workspace.railModel(inWindow: hosted.window).sections.isEmpty)
        #expect(workspace.presentedPane(inWindow: hosted.window) == nil)
        let total = workspace.workstreams.workstreams.count
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: total) == "No workstreams in this window.")
    }

    // MARK: - C4, SP-4: the adoption chooser skips closed workstreams

    /// **Row C4, SP-4, the `firstByOrdinal` arm.** W, first by ordinal, is
    /// closed and nothing else exists: `.emptyWindow`. Then a free W2 is
    /// created: `.firstByOrdinal(W2)`, never W.
    ///
    /// Production edit that makes this fail: remove the closed filter from
    /// the `firstByOrdinal` arm (M-C4c).
    @Test func theReopenChooserNeverPicksAClosedWorkstreamFirstByOrdinal() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(outcome == .closed(stoppedPaneCount: 0))

        #expect(workspace.reopenTarget() == .emptyWindow)

        let w2 = try F.createWorkstream(workspace, "W2")
        workspace.windows.host(workstream: w2, in: nil)
        try #require(workspace.windows.window(hosting: w2) == nil, "fixture premise: W2 is free")
        #expect(workspace.reopenTarget() == .firstByOrdinal(w2))
    }

    /// **Row C4, SP-4, the `oldestNeedsYou` arm.** A closed W (loaded
    /// closed from the store, the relaunch shape) holds the only needs-you
    /// pane, reached by resuming it programmatically; a free W2 comes
    /// FIRST by ordinal. The chooser must skip W's needs-you pane and pick
    /// `.firstByOrdinal(W2)`; without the filter it picks
    /// `.oldestNeedsYou(W)`.
    ///
    /// Production edit that makes this fail: remove the closed filter from
    /// the `oldestNeedsYou` arm (M-C4b); do not load `closedWorkstreams`
    /// from the store.
    @Test func theReopenChooserNeverPicksAClosedWorkstreamForItsNeedsYouPane() throws {
        let workstreamStore = FakeWorkstreamStore()
        let free = try workstreamStore.createWorkstream(name: "W2 free")
        let closed = try workstreamStore.createWorkstream(name: "W closed")
        let paneID = PaneID()
        try workstreamStore.insertPane(PaneRecord(id: paneID, workstreamId: closed.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "p", claudeSessionId: UUID(), ordinal: 0))
        let windowStore = FakeWindowStore()
        windowStore.seedClosed(workstream: closed.id)
        let workspace = try F.makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        workspace.loadPersistedState()
        #expect(workspace.windows.isClosed(closed.id), "the closed marker did not load from the store")

        let pane = try #require(workspace.sessionForTesting(id: paneID), "fixture premise: the pane restored")
        pane.resume()
        try #require(pane.state == .running, "fixture premise: the resumed pane runs")
        try F.raise(pane, promptID: "p1")

        #expect(workspace.reopenTarget() == .firstByOrdinal(free.id))
    }

    /// **Row C4, SP-4, the `lastClosed` arm.** W's window was closed with
    /// Cmd-W (so W is the last-closed hosted workstream), W was then shown
    /// in B and closed there. A free W2 exists after W by ordinal. The
    /// chooser must skip W in the `lastClosed` arm (and the `firstByOrdinal`
    /// arm) and pick `.firstByOrdinal(W2)`.
    ///
    /// Production edit that makes this fail: remove the closed filter from
    /// the `lastClosed` arm (M-C4a).
    @Test func theReopenChooserNeverPicksAClosedWorkstreamAsLastClosed() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        workspace.windows.closeWindow(hosted.window)
        try #require(workspace.windows.lastClosedHostedWorkstreamID == hosted.workstream, "fixture premise: W is the last-closed hosted workstream")
        let b = F.openWindow(workspace, hosting: [hosted.workstream], size: Self.layoutSize)
        let w2 = try F.createWorkstream(workspace, "W2")
        workspace.windows.host(workstream: w2, in: nil)

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: b, stoppingActivePanes: false)
        #expect(outcome == .closed(stoppedPaneCount: 0))
        try #require(workspace.windows.lastClosedHostedWorkstreamID == hosted.workstream, "premise: closing a workstream does not rewrite the last-closed pointer")

        #expect(workspace.reopenTarget() == .firstByOrdinal(w2))
    }

    /// **SP-6 companion, row C10's permit.** A window close alone (Cmd-W)
    /// marks nothing closed, so the chooser still picks `.lastClosed(W)`.
    ///
    /// Production edit that makes this fail: call `closeWorkstream` from
    /// `closeWindow` (SP-6).
    @Test func aWindowCloseMarksNothingClosed() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        workspace.windows.closeWindow(hosted.window)

        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(hosted.windowStore.closeWorkstreamCallCount == 0)
        #expect(workspace.reopenTarget() == .lastClosed(hosted.workstream))
    }

    // MARK: - C7: relaunch

    /// **Row C7, the case that made durability necessary.** Session 1
    /// closes A's only workstream W; a free W2 exists. Session 2 (a new
    /// workspace over the same stores) re-adopts A: A hosts no persisted
    /// workstream, the chooser skips closed W and picks W2, and W stays
    /// closed and hosted nowhere.
    ///
    /// Production edit that makes this fail: close in memory only (SP-5,
    /// M-C5); do not load `closedWorkstreams`; drop the chooser's filter.
    @Test func anEmptiedWindowDoesNotResurrectItsClosedWorkstream() throws {
        let hosted = try makeHosted()
        let first = hosted.workspace
        let w2 = try F.createWorkstream(first, "W2")
        first.windows.host(workstream: w2, in: nil)
        let outcome = first.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(outcome == .closed(stoppedPaneCount: 0))

        let second = try F.makeWorkspace(windowStore: hosted.windowStore, workstreamStore: hosted.workstreamStore)
        let adopted = second.adoptWindow(presented: hosted.window)
        try #require(adopted == hosted.window, "fixture premise: session 2 reclaims A's persisted row")

        #expect(second.windows.isClosed(hosted.workstream))
        #expect(second.windows.window(hosting: hosted.workstream) == nil)
        #expect(second.windows.hostedWorkstreams(in: adopted) == [w2])
    }

    // MARK: - C8, C9, SP-7: reopening

    /// **Row C8.** "Open Workstream" in window A hosts a closed W there and
    /// clears closed, in memory and in the store's one `host` write; a W2
    /// hosted by window B moves to A. Refusal: showing into a window that
    /// is not open does nothing.
    ///
    /// Production edit that makes this fail: host without clearing closed
    /// (SP-7); refuse a workstream another window hosts; host into a window
    /// that is not open.
    @Test func openWorkstreamHostsInThisWindowAndClearsClosed() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let w2 = try F.createWorkstream(workspace, "W2")
        let b = F.openWindow(workspace, hosting: [w2], size: Self.layoutSize)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(workspace.windows.isClosed(hosted.workstream))

        let gone = F.openWindow(workspace, hosting: [], size: Self.layoutSize)
        workspace.windows.closeWindow(gone)
        workspace.showWorkstream(hosted.workstream, inWindow: gone)
        #expect(workspace.windows.window(hosting: hosted.workstream) == nil, "shown into a window that is not open")
        #expect(workspace.windows.isClosed(hosted.workstream))

        workspace.showWorkstream(hosted.workstream, inWindow: hosted.window)
        #expect(workspace.windows.window(hosting: hosted.workstream) == hosted.window)
        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(hosted.windowStore.hosting[hosted.workstream] == hosted.window)
        #expect(!hosted.windowStore.closedWorkstreams.contains(hosted.workstream))

        workspace.showWorkstream(w2, inWindow: hosted.window)
        #expect(workspace.windows.window(hosting: w2) == hosted.window, "a workstream in window B did not move")
        #expect(!workspace.windows.hostedWorkstreams(in: b).contains(w2))
    }

    /// The re-hosting paths row C9 names, each of which must clear closed.
    enum RehostingPath: String, CaseIterable, Sendable {
        case showInFrontWindow
        case revealPane
        case openPaneInto
        case movePaneInto
        case openInNewWindow
    }

    /// **Row C9, SP-7.** Every path that hosts a closed workstream clears
    /// closed, in memory and in the store. W is closed from A first (a
    /// dormant pane stays in it for the reveal path); then one path runs.
    ///
    /// Production edit that makes this fail: `WindowRegistry.host` does not
    /// remove the id from `closedWorkstreams` (M-C7); a path hosts through
    /// something other than `WindowRegistry.host`.
    @Test(arguments: RehostingPath.allCases)
    func everyHostingPathClearsClosed(_ path: RehostingPath) throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        let elsewhere = try F.createWorkstream(workspace, "Elsewhere")
        workspace.windows.host(workstream: elsewhere, in: hosted.window)
        let mover = try F.openRunningPane(workspace, "mover", in: elsewhere)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        #expect(workspace.windows.isClosed(hosted.workstream), "the close did not mark W closed")
        #expect(workspace.windows.window(hosting: hosted.workstream) == nil)

        switch path {
        case .showInFrontWindow:
            workspace.showWorkstreamInFrontWindow(hosted.workstream)
        case .revealPane:
            workspace.revealPane(id: pane.id)
        case .openPaneInto:
            _ = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "new", workstreamID: hosted.workstream, select: false)
        case .movePaneInto:
            workspace.movePane(id: mover.id, toWorkstream: hosted.workstream)
        case .openInNewWindow:
            workspace.openWorkstreamInNewWindow(hosted.workstream)
            _ = workspace.adoptWindow(presented: nil)
        }

        #expect(workspace.windows.window(hosting: hosted.workstream) != nil, "the path did not host W")
        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(!hosted.windowStore.closedWorkstreams.contains(hosted.workstream))
    }

    /// **SP-7 (plan row C5's test name, kept by Amendment 1 for SP-7).**
    /// Revealing a (now dormant) pane of a closed workstream hosts W in the
    /// front window and clears closed; once W is free again (its window
    /// closed), the chooser may pick it.
    ///
    /// Production edit that makes this fail: `WindowRegistry.host` does not
    /// clear closed (M-C7).
    @Test func revealingAPaneInAClosedWorkstreamReopensIt() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        #expect(workspace.windows.isClosed(hosted.workstream))

        workspace.revealPane(id: pane.id)

        #expect(workspace.windows.window(hosting: hosted.workstream) == hosted.window)
        #expect(!workspace.windows.isClosed(hosted.workstream))
        workspace.windows.closeWindow(hosted.window)
        #expect(workspace.reopenTarget() == .lastClosed(hosted.workstream))
    }

    // MARK: - C11: delete

    /// **Row C11.** A reopened workstream that is deleted leaves no closed
    /// marker behind, in memory or in the store.
    ///
    /// Production edit that makes this fail: a reopen path that leaves the
    /// marker set (the delete then leaves a dangling id).
    @Test func deletingAReopenedWorkstreamLeavesNoMarker() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        #expect(workspace.windows.isClosed(hosted.workstream))
        workspace.showWorkstream(hosted.workstream, inWindow: hosted.window)

        workspace.deleteWorkstream(id: hosted.workstream)

        #expect(!workspace.windows.isClosed(hosted.workstream))
        #expect(!workspace.windows.closedWorkstreams.contains(hosted.workstream))
        #expect(!hosted.windowStore.closedWorkstreams.contains(hosted.workstream))
    }

    // MARK: - C12, C13, K10: read-only and failed writes

    /// A workspace whose window registry is read-only: `loadAll` throws, so
    /// `WindowRegistry.load()` fails closed (R11). A is an in-memory row
    /// hosting W in memory only.
    private func makeReadOnlyHosted(windowStore: FakeWindowStore, workstreamStore: FakeWorkstreamStore) throws -> (PaneWorkspace, WindowID, WorkstreamID) {
        windowStore.loadAllError = InjectedFailure()
        let workspace = try F.makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        workspace.loadPersistedState()
        try #require(workspace.windows.isReadOnly, "fixture premise: a failed window load leaves the registry read-only")
        let w = try F.createWorkstream(workspace, "W")
        let a = workspace.windows.claimWindow()
        workspace.windows.host(workstream: w, in: a)
        try #require(workspace.windows.window(hosting: w) == a, "fixture premise: A hosts W in memory")
        return (workspace, a, w)
    }

    /// **Row C12.** Under a read-only window registry the close applies in
    /// memory (unhosted and closed) and writes nothing, with
    /// `lastSaveError` set; a relaunch over the same (now readable) stores
    /// does not see W as closed.
    ///
    /// Production edit that makes this fail: refuse the close when
    /// read-only; write through a read-only registry.
    @Test func aReadOnlyCloseAppliesInMemoryAndWritesNothing() throws {
        let windowStore = FakeWindowStore()
        let workstreamStore = FakeWorkstreamStore()
        let (workspace, a, w) = try makeReadOnlyHosted(windowStore: windowStore, workstreamStore: workstreamStore)

        let outcome = workspace.closeWorkstream(w, inWindow: a, stoppingActivePanes: false)

        #expect(outcome == .closed(stoppedPaneCount: 0))
        #expect(workspace.windows.isClosed(w))
        #expect(workspace.windows.window(hosting: w) == nil)
        #expect(windowStore.closeWorkstreamCallCount == 0)
        #expect(workspace.windows.lastSaveError != nil)

        windowStore.loadAllError = nil
        let relaunched = try F.makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        relaunched.loadPersistedState()
        try #require(!relaunched.windows.isReadOnly, "premise: the relaunch reads the store")
        #expect(!relaunched.windows.isClosed(w))
    }

    /// **Row K10.** A read-only confirmed close still stops the live pane
    /// (a stop writes nothing: the id was persisted before spawn, and the
    /// row is untouched) and closes W in memory, writing nothing.
    ///
    /// Production edit that makes this fail: skip stopping when the window
    /// registry is read-only; write a pane row during the stop.
    @Test func aReadOnlyConfirmedCloseStopsPanesAndPersistsNothing() throws {
        let windowStore = FakeWindowStore()
        let workstreamStore = FakeWorkstreamStore()
        let (workspace, a, w) = try makeReadOnlyHosted(windowStore: windowStore, workstreamStore: workstreamStore)
        workspace.contentSizeDidChange(windowID: a, size: Self.layoutSize)
        let pane = try F.openRunningPane(workspace, "p", in: w)
        let rowsBefore = workstreamStore.panes
        let sessionIDWritesBefore = workstreamStore.updatePaneSessionIDCallCount

        let outcome = workspace.closeWorkstream(w, inWindow: a, stoppingActivePanes: true)

        #expect(outcome == .closed(stoppedPaneCount: 1))
        #expect(try signals(pane) == [SIGTERM])
        #expect(pane.state == .terminating(intent: .stop))
        #expect(workspace.windows.isClosed(w))
        #expect(windowStore.closeWorkstreamCallCount == 0)
        #expect(workstreamStore.panes == rowsBefore)
        #expect(workstreamStore.updatePaneSessionIDCallCount == sessionIDWritesBefore)
    }

    /// **Row C13.** The store's close write throws: the close stands in
    /// memory (unhosted and closed), `lastSaveError` is set, and the store
    /// still shows W hosted by A (nothing committed).
    ///
    /// Production edit that makes this fail: roll the in-memory close back
    /// on a failed write; swallow the error without `lastSaveError`.
    @Test func aFailedCloseWriteKeepsTheInMemoryClose() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        hosted.windowStore.closeWorkstreamError = InjectedFailure()

        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)

        #expect(outcome == .closed(stoppedPaneCount: 0))
        #expect(workspace.windows.isClosed(hosted.workstream))
        #expect(workspace.windows.window(hosting: hosted.workstream) == nil)
        #expect(workspace.windows.lastSaveError != nil)
        #expect(hosted.windowStore.closeWorkstreamCallCount == 1)
        #expect(hosted.windowStore.hosting[hosted.workstream] == hosted.window)
        #expect(!hosted.windowStore.closedWorkstreams.contains(hosted.workstream))
    }

    // MARK: - K11, K13, K15, K18: around the stop

    /// **Row K11.** Quit while a stopped pane is still terminating: the
    /// quit sweep reaches it (re-signal, SIGKILL, `.closed`), the pane row
    /// is kept, and the closed marker was already written before any
    /// signal.
    ///
    /// Production edit that makes this fail: write the closed marker only
    /// after every termination lands (the quit loses it); remove stopped
    /// panes from `panes` (the sweep misses them).
    @Test func quitDuringAStopClosesTheSessionsAndKeepsTheRows() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        #expect(pane.state == .terminating(intent: .stop))
        #expect(hosted.windowStore.closedWorkstreams.contains(hosted.workstream), "the closed marker was not written before the quit")

        workspace.terminateAllForApplicationQuit()

        #expect(pane.state == .closed)
        let recorded = try signals(pane)
        #expect(recorded.last == SIGKILL, "the quit sweep did not escalate the stopping pane")
        let rowIDs = hosted.workstreamStore.panes.map { record in record.id }
        #expect(rowIDs.contains(pane.id))
    }

    /// **Row K13.** Reopening a stopped (now dormant) workstream and laying
    /// its window out spawns nothing: a dormant pane ignores geometry.
    ///
    /// Production edit that makes this fail: resume panes on reopen; land
    /// a stopped pane anywhere but `.dormant` (an `.idle` pane spawns on
    /// geometry).
    @Test func reopeningAStoppedWorkstreamSpawnsNothing() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        let port = try F.port(for: pane)
        _ = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(port.startedRequests.count == 1, "premise: one spawn so far")

        workspace.showWorkstream(hosted.workstream, inWindow: hosted.window)
        workspace.contentSizeDidChange(windowID: hosted.window, size: CGSize(width: 900, height: 700))

        #expect(pane.state == .dormant)
        #expect(port.startedRequests.count == 1, "reopening spawned a stopped pane")
    }

    /// **Row K15.** A `/clear` adoption pending when W closes is dropped.
    ///
    /// Production edit that makes this fail: `stop()` leaves
    /// `pendingClearSessionID` set.
    @Test func stopDropsAPendingClear() throws {
        let hosted = try makeHosted()
        let pane = try F.openRunningPane(hosted.workspace, "p", in: hosted.workstream)
        let stored = try #require(pane.claudeSessionID, "premise: the pane holds a session id")
        let cleared = UUID()
        _ = pane.applyConversationAdoption(for: HookEvent(hookEventName: "SessionStart", sessionID: cleared, source: "clear"), isMainSession: true)
        try #require(pane.pendingClearSessionID == cleared, "premise: a clear is pending")
        try #require(pane.claudeSessionID == stored, "premise: a pending clear does not adopt")

        _ = hosted.workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: true)

        #expect(pane.pendingClearSessionID == nil)
    }

    /// **Row K18, and the per-state table's no-op rows.** `stop()` refuses
    /// a `.closed` session and leaves `.terminating(intent: .close)` alone.
    /// Permit in the same body: `stop()` on an `.idle` session moves it to
    /// `.dormant`.
    ///
    /// Production edit that makes this fail: `stop()` reopens a closed
    /// session to `.dormant`; `stop()` overrides a pending close (the pane
    /// would then survive its own close).
    @Test func stopRefusesAClosedSession() throws {
        let locator = try F.succeedingLocator()
        let closedPort = FakeChildProcessPort()
        let closed = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: closedPort, spawnPermitted: true, locator: locator)
        closed.close()
        try #require(closed.state == .closed, "premise: an idle close is immediate")
        closed.stop()
        #expect(closed.state == .closed)

        let closingPort = FakeChildProcessPort()
        let closing = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: closingPort, spawnPermitted: true, locator: locator)
        closing.applyGeometry(size: Self.layoutSize)
        try #require(closing.state == .running, "premise: the second session runs")
        closing.close()
        closing.stop()
        #expect(closing.state == .terminating(intent: .close))
        #expect(closingPort.signals.count == 1, "stop signalled a pane already closing")

        let idle = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: FakeChildProcessPort(), spawnPermitted: true, locator: locator)
        try #require(idle.state == .idle, "premise: a new session is idle")
        idle.stop()
        #expect(idle.state == .dormant, "permit: stop moves an idle session to dormant")
    }

    /// **Amendment 1 section 6, `hasLiveChild`.** True exactly for
    /// `.running` and `.terminating`; false for idle, exited and dormant.
    ///
    /// Production edit that makes this fail: count only `.running` (a
    /// pending restart would then be closed without asking, row K6).
    @Test func hasLiveChildIsTrueExactlyForRunningAndTerminating() throws {
        let locator = try F.succeedingLocator()
        let port = FakeChildProcessPort()
        let session = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: port, spawnPermitted: true, locator: locator)
        #expect(!session.hasLiveChild, "idle")
        session.applyGeometry(size: Self.layoutSize)
        try #require(session.state == .running, "premise: running")
        #expect(session.hasLiveChild, "running")
        session.restart()
        try #require(session.state == .terminating(intent: .restart), "premise: terminating")
        #expect(session.hasLiveChild, "terminating")
        session.close()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(session.state == .closed, "premise: closed")
        #expect(!session.hasLiveChild, "closed")

        let dormant = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: FakeChildProcessPort(), spawnPermitted: true, claudeSessionID: UUID(), initialState: .dormant, locator: locator)
        #expect(!dormant.hasLiveChild, "dormant")
        let exitedPort = FakeChildProcessPort()
        let exited = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: exitedPort, spawnPermitted: true, locator: locator)
        exited.applyGeometry(size: Self.layoutSize)
        exitedPort.simulateTermination(generation: exitedPort.currentGeneration, rawWaitStatus: 256)
        try #require(exited.state == .exited(rawWaitStatus: 256), "premise: exited")
        #expect(!exited.hasLiveChild, "exited")
    }

    /// **Amendment 1 section 6.** A stopping pane reads "Stopping…" in the
    /// state text and in the rail badge.
    ///
    /// Production edit that makes this fail: reuse "Closing…" for `.stop`.
    @Test func aStoppingPaneReadsStopping() {
        #expect(PaneSessionState.terminating(intent: .stop).displayText == "Stopping\u{2026}")
        #expect(RailPaneStatus(terminalState: .terminating(intent: .stop)).text == "Stopping\u{2026}")
    }

    // MARK: - C20, C21: the reopen list

    /// **Row C20.** With every workstream in this window, the reopen list
    /// is empty. Control: a second window's view of the same workstreams
    /// lists both, so the list is not simply always empty.
    ///
    /// Production edit that makes this fail: list this window's own
    /// workstreams.
    @Test func reopenableListIsEmptyWhenEverythingIsHere() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let w2 = try F.createWorkstream(workspace, "W2")
        workspace.windows.host(workstream: w2, in: hosted.window)
        let other = F.openWindow(workspace, hosting: [], size: Self.layoutSize)

        #expect(workspace.reopenableWorkstreams(inWindow: hosted.window).isEmpty)
        let fromOther = workspace.reopenableWorkstreams(inWindow: other).map { item in item.id }
        #expect(fromOther == [hosted.workstream, w2], "control: another window lists both")
    }

    /// **Row C21, the plan's pinned example (section 5.3).** Registry order
    /// A, B, C, D: A hosted here; B closed; C not shown; D hosted by the
    /// window with ordinal 1. The list is `[B .closed "B", C .notShown "C",
    /// D .otherWindow("Window 2") "D"]`.
    ///
    /// Production edit that makes this fail: registry order without the
    /// grouping; "Window 1" (the ordinal, not ordinal + 1); list A.
    @Test func reopenableListOrderAndLabels() throws {
        let windowStore = FakeWindowStore()
        let workspace = try F.makeWorkspace(windowStore: windowStore)
        let a = try F.createWorkstream(workspace, "A")
        let b = try F.createWorkstream(workspace, "B")
        let c = try F.createWorkstream(workspace, "C")
        let d = try F.createWorkstream(workspace, "D")
        let here = F.openWindow(workspace, hosting: [a, b], size: Self.layoutSize)
        let there = F.openWindow(workspace, hosting: [d], size: Self.layoutSize)
        let thereOrdinal = workspace.windows.windows.first { record in record.id == there }?.ordinal
        try #require(thereOrdinal == 1, "fixture premise: the other window's row has ordinal 1")
        try #require(workspace.windows.window(hosting: c) == nil, "fixture premise: C is shown nowhere")
        _ = workspace.closeWorkstream(b, inWindow: here, stoppingActivePanes: false)

        let list = workspace.reopenableWorkstreams(inWindow: here)

        #expect(list == [
            ReopenableWorkstream(id: b, title: "B", placement: .closed),
            ReopenableWorkstream(id: c, title: "C", placement: .notShown),
            ReopenableWorkstream(id: d, title: "D", placement: .otherWindow(label: "Window 2")),
        ])
    }

    /// **Row C21, the suffix half ("suffixes as in A2").** Two not-shown
    /// workstreams sharing a name, and no other of that name, read "Dup #1"
    /// and "Dup #2" in registry order. Deliberately built so the suffix
    /// scope question (the whole registry, or only the listed entries) has
    /// the same answer either way; the plan does not settle it.
    ///
    /// Production edit that makes this fail: titles without the suffix.
    @Test func reopenableListDisambiguatesSameNamedWorkstreams() throws {
        let workspace = try F.makeWorkspace(windowStore: FakeWindowStore())
        let here = try F.createWorkstream(workspace, "Here")
        let first = try F.createWorkstream(workspace, "Dup")
        let second = try F.createWorkstream(workspace, "Dup")
        let window = F.openWindow(workspace, hosting: [here], size: Self.layoutSize)

        let titles = workspace.reopenableWorkstreams(inWindow: window).map { item in item.title }
        let ids = workspace.reopenableWorkstreams(inWindow: window).map { item in item.id }

        #expect(ids == [first, second])
        #expect(titles == ["Dup #1", "Dup #2"])
    }

    /// **Amendment 4 finding 3 (R4-3a).** The row C21 fixture (A hosted
    /// here, B closed, C not shown, D in the window with ordinal 1). Each
    /// item's menu text names its placement: "B (closed)", "C (not shown)",
    /// "D (move from Window 2)".
    ///
    /// Production edit that makes this fail: `menuTitle` returns the bare
    /// title; "(move from Window 1)" (the ordinal, not ordinal + 1); "(in
    /// Window 2)" (does not say the item moves).
    @Test func reopenableMenuTitlesNameTheirPlacement() throws {
        let workspace = try F.makeWorkspace(windowStore: FakeWindowStore())
        let a = try F.createWorkstream(workspace, "A")
        let b = try F.createWorkstream(workspace, "B")
        let c = try F.createWorkstream(workspace, "C")
        let d = try F.createWorkstream(workspace, "D")
        let here = F.openWindow(workspace, hosting: [a, b], size: Self.layoutSize)
        let there = F.openWindow(workspace, hosting: [d], size: Self.layoutSize)
        let thereOrdinal = workspace.windows.windows.first { record in record.id == there }?.ordinal
        try #require(thereOrdinal == 1, "fixture premise: the other window's row has ordinal 1")
        try #require(workspace.windows.window(hosting: c) == nil, "fixture premise: C is shown nowhere")
        let closed = workspace.closeWorkstream(b, inWindow: here, stoppingActivePanes: false)
        try #require(closed == .closed(stoppedPaneCount: 0), "fixture premise: B is closed")
        let list = workspace.reopenableWorkstreams(inWindow: here)
        let placements = list.map { item in item.placement }
        try #require(placements == [.closed, .notShown, .otherWindow(label: "Window 2")], "fixture premise: the list is row C21's pinned example")

        let menuTitles = list.map { item in item.menuTitle }

        #expect(menuTitles == ["B (closed)", "C (not shown)", "D (move from Window 2)"])
    }

    // MARK: - Amendment 4 findings 1, 5, 7

    /// **Amendment 4 finding 1 (R4-1a).** A running session restarts; its
    /// termination lands, which queues the respawn and leaves the session
    /// `.terminating(intent: .restart)` with no child and no watchdog. A
    /// `stop()` in that gap must win: after 20 main-queue turns the session
    /// is `.dormant`, it started once only, and no signal was sent beyond
    /// the restart's own. Lives here, not in `PaneSessionLifecycleTests`
    /// (the amendment's location), because another stage is editing that
    /// file's neighbours in this worktree.
    ///
    /// Production edit that makes this fail: the restart arm's queued task
    /// calls `attemptSpawn()` unconditionally (M-R4-1a, today's code: the
    /// session reads `.running` with 2 starts); its `.stop` arm calls
    /// `markClosed()` (M-R4-1b: `.closed`).
    @Test func aStopInTheRestartGapLandsDormantAndNeverRespawns() async throws {
        let port = FakeChildProcessPort()
        let session = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: port, spawnPermitted: true, locator: try F.succeedingLocator())
        session.applyGeometry(size: Self.layoutSize)
        try #require(session.state == .running && port.startedRequests.count == 1, "premise: one running child")
        session.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(session.state == .terminating(intent: .restart), "premise: the gap - the respawn is queued, not run")
        try #require(!session.isTerminationWatchdogArmed, "premise: the delivered termination disarmed the watchdog")
        try #require(port.startedRequests.count == 1, "premise: the respawn has not run synchronously")
        let signalsBefore = port.signals.count

        session.stop()
        await yieldTurns()

        #expect(session.state == .dormant)
        #expect(port.startedRequests.count == 1, "a stop in the restart gap was overridden by the queued respawn")
        #expect(port.signals.count == signalsBefore, "a stop in the restart gap sent a signal with no child to receive it")
    }

    /// **Amendment 4 finding 1 (R4-1b).** The same gap with `close()`: the
    /// session reaches `.closed`, `onDidClose` fires exactly once, and it
    /// started once only.
    ///
    /// Production edit that makes this fail: the queued task calls
    /// `attemptSpawn()` unconditionally (M-R4-1a, today's code: `.running`,
    /// no `onDidClose`); its `.close` arm does nothing (M-R4-1c: stuck
    /// `.terminating(intent: .close)`).
    @Test func aCloseInTheRestartGapClosesAndNeverRespawns() async throws {
        let port = FakeChildProcessPort()
        let session = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: port, spawnPermitted: true, locator: try F.succeedingLocator())
        var didCloseCount = 0
        session.onDidClose = { _ in didCloseCount += 1 }
        session.applyGeometry(size: Self.layoutSize)
        try #require(session.state == .running, "premise: one running child")
        session.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(session.state == .terminating(intent: .restart), "premise: the gap - the respawn is queued, not run")

        session.close()
        await yieldTurns()

        #expect(session.state == .closed)
        #expect(didCloseCount == 1)
        #expect(port.startedRequests.count == 1, "a close in the restart gap was overridden by the queued respawn")
    }

    /// **Amendment 4 finding 1 (R4-1c), workspace level.** A pane closed
    /// through `closePane(id:)` in its restart gap is retired through
    /// `handleSessionDidClose` (so `sessionForTesting` finds it neither in
    /// `panes` nor in `closingPanes`) within a few main-queue turns, well
    /// inside the 10 s backstop, and never started a second child.
    /// Located here for the same reason as R4-1a (the amendment names
    /// `PaneWorkspaceTests`).
    ///
    /// Production edit that makes this fail: the queued task respawns
    /// unconditionally (M-R4-1a, today's code: a live second child held
    /// only by `closingPanes`, which the backstop later drops); its
    /// `.close` arm does nothing (M-R4-1c).
    @Test func closingAPaneInItsRestartGapLeavesNoLiveChild() async throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let pane = try F.openRunningPane(workspace, "p", in: hosted.workstream)
        let port = try F.port(for: pane)
        pane.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(pane.state == .terminating(intent: .restart), "premise: the gap - the respawn is queued, not run")

        workspace.closePane(id: pane.id)
        await yieldTurns()

        #expect(workspace.sessionForTesting(id: pane.id) == nil, "the pane closed in its restart gap is still held (live, or waiting on the backstop)")
        #expect(port.startedRequests.count == 1, "the pane closed in its restart gap started a second child")
        #expect(pane.state == .closed)
    }

    /// **Amendment 4 finding 1 (R4-1d), the positive control.** With
    /// nothing in the gap, a restart still respawns: `.running`, two
    /// starts. Green before and after the fix; it pins that the fix keeps
    /// the `.restart` arm.
    ///
    /// Production edit that makes this fail: the queued task's `.restart`
    /// arm stops calling `attemptSpawn()`.
    @Test func aRestartInTheGapStillRespawns() async throws {
        let port = FakeChildProcessPort()
        let session = PaneSession(identity: PaneIdentity(folderPath: F.makeTempDirectory()), port: port, spawnPermitted: true, locator: try F.succeedingLocator())
        session.applyGeometry(size: Self.layoutSize)
        try #require(session.state == .running, "premise: one running child")
        session.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(port.startedRequests.count == 1, "premise: the respawn has not run synchronously")

        for _ in 0..<200 where port.startedRequests.count < 2 {
            await Task.yield()
        }

        #expect(session.state == .running)
        #expect(port.startedRequests.count == 2)
    }

    /// **Amendment 4 finding 5 (R4-5): SP-3 at its own enforcement point.**
    /// `WindowRegistry.closeWorkstream` over a `FakeWindowStore`, with no
    /// `PaneWorkspace` in front of it (whose own check shadows this one).
    /// W is hosted by B; closing it in A returns `false`, leaves W in B and
    /// open, writes nothing and fires no hosting change. Permit: closing it
    /// in B returns `true`, marks it closed, writes once and fires once.
    /// **Green before its implementation** (the guard ships at `fa94fb0`);
    /// mutation M-R4-5 proves it. Located here, not in
    /// `WindowRegistryTests`, for the same reason as R4-1a.
    ///
    /// Production edit that makes this fail: delete `guard
    /// hosting[workstreamID] == id` from `WindowRegistry.closeWorkstream`
    /// (M-R4-5).
    @Test func closeWorkstreamRefusesAWindowThatDoesNotHostIt() {
        let store = FakeWindowStore()
        let registry = WindowRegistry(store: store)
        registry.load()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        let w = WorkstreamID()
        registry.host(workstream: w, in: b)
        var hostingChanges = 0
        registry.onHostingChanged = { hostingChanges += 1 }

        let refused = registry.closeWorkstream(w, in: a)

        #expect(!refused)
        #expect(registry.window(hosting: w) == b)
        #expect(!registry.isClosed(w))
        #expect(store.closeWorkstreamCallCount == 0)
        #expect(hostingChanges == 0)

        let permitted = registry.closeWorkstream(w, in: b)
        #expect(permitted, "permit: B hosts W")
        #expect(registry.isClosed(w))
        #expect(registry.window(hosting: w) == nil)
        #expect(store.closeWorkstreamCallCount == 1)
        #expect(hostingChanges == 1)
    }

    /// **Amendment 4 finding 7 (R4-7).** A closed workstream deleted
    /// through the model API (UI-unreachable: delete lives on a header, and
    /// only a hosted, so unclosed, workstream has one) leaves no marker:
    /// `isClosed` is false and `closedWorkstreams` stays a subset of the
    /// existing workstreams. **Green before its implementation**
    /// (`forgetClosed` ships at `fa94fb0`); mutation M-R4-7 proves it.
    ///
    /// Production edit that makes this fail: drop the `forgetClosed` call
    /// from `deleteWorkstream` (M-R4-7).
    @Test func deletingAClosedWorkstreamLeavesNoMarker() throws {
        let hosted = try makeHosted()
        let workspace = hosted.workspace
        let outcome = workspace.closeWorkstream(hosted.workstream, inWindow: hosted.window, stoppingActivePanes: false)
        try #require(outcome == .closed(stoppedPaneCount: 0), "premise: W closed with no live pane")
        try #require(workspace.windows.isClosed(hosted.workstream), "premise: W is marked closed")

        workspace.deleteWorkstream(id: hosted.workstream)

        #expect(!workspace.windows.isClosed(hosted.workstream))
        let existing = Set(workspace.workstreams.workstreams.map { record in record.id })
        let closedAreExisting = workspace.windows.closedWorkstreams.isSubset(of: existing)
        #expect(closedAreExisting, "a deleted workstream's id is still in closedWorkstreams")
    }

    // MARK: - The confirmation dialog's literals (Amendment 1 section 4.1)

    private static let fixedSentence = "Nothing is deleted. Reopen the workstream and choose Resume to continue; a pane with a saved conversation resumes it, and a terminal pane starts a new shell."

    /// **Amendment 1 section 4.1's pinned table, and its trailing-junk
    /// rows.** One, two, three and five names; a name containing a curly
    /// quote is not escaped; a trailing space stays inside the quotes.
    ///
    /// Production edit that makes this fail: "and 3 others"; an Oxford
    /// comma; trimming names; listing all five.
    @Test func theCloseConfirmationMessageLiterals() {
        let t = Self.fixedSentence
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["api"]) == "This stops 1 running pane: \u{201C}api\u{201D}. " + t)
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["api", "web"]) == "This stops 2 running panes: \u{201C}api\u{201D} and \u{201C}web\u{201D}. " + t)
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["a", "b", "c"]) == "This stops 3 running panes: \u{201C}a\u{201D}, \u{201C}b\u{201D} and \u{201C}c\u{201D}. " + t)
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["a", "b", "c", "d", "e"]) == "This stops 5 running panes: \u{201C}a\u{201D}, \u{201C}b\u{201D} and 3 more. " + t)
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["a\u{201D}b"]) == "This stops 1 running pane: \u{201C}a\u{201D}b\u{201D}. " + t)
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["api "]) == "This stops 1 running pane: \u{201C}api \u{201D}. " + t)
    }

    /// **Amendment 1 section 4.1's pinned button titles.**
    ///
    /// Production edit that makes this fail: "Stop 1 Panes and Close".
    @Test func theCloseConfirmationButtonTitles() {
        #expect(WorkstreamHeaderRowView.closeConfirmationButtonTitle(count: 1) == "Stop 1 Pane and Close")
        #expect(WorkstreamHeaderRowView.closeConfirmationButtonTitle(count: 5) == "Stop 5 Panes and Close")
    }

    // MARK: - Wiring scans (the observable boundary is the source text)

    private static func strippedSource(_ relativePath: String) throws -> String {
        try NewWorktreeTargetTests.strippedSource(relativePath)
    }

    /// The text between the first occurrence of `start` and the first
    /// occurrence of `end` after it, or `nil` when either is missing.
    private static func span(of source: String, from start: String, to end: String) -> String? {
        guard let lower = source.range(of: start) else { return nil }
        guard let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else { return nil }
        return String(source[lower.lowerBound..<upper.lowerBound])
    }

    /// The index of the `}` matching the `{` at `open`, or `nil`. Braces
    /// inside string literals are not skipped (a stated limit: the scanned
    /// header has none).
    private static func matchingBrace(in source: String, open: String.Index) -> String.Index? {
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return index
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    private static func isBlank<S: StringProtocol>(_ text: S) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Where the close dialog hangs, for Amendment 4 finding 2.
    /// `renameGroup` means: a `Group {` wraps exactly the `if isRenaming {
    /// ... } else { ... }` statement, and the `.confirmationDialog(` whose
    /// body calls `onCloseWorkstream(true)` is in that `Group`'s modifier
    /// chain (after its closing brace, with no view between) and still
    /// inside the enclosing `HStack`'s body (so it is not an `HStack`
    /// modifier, which is the delete dialog's carrier). Anything else is
    /// `other`, with the first reason found.
    enum CloseDialogCarrier: Equatable {
        case renameGroup
        case other(String)
    }

    static func closeDialogCarrier(in source: String) -> CloseDialogCarrier {
        guard let ifRange = source.range(of: "if isRenaming {") else { return .other("no `if isRenaming {`") }
        let ifOpen = source.index(before: ifRange.upperBound)
        guard let ifClose = matchingBrace(in: source, open: ifOpen) else { return .other("unbalanced if branch") }
        let afterIf = source[source.index(after: ifClose)...]
        guard let elseRange = afterIf.range(of: "else {"), isBlank(afterIf[afterIf.startIndex..<elseRange.lowerBound]) else { return .other("no else branch") }
        let elseOpen = source.index(before: elseRange.upperBound)
        guard let elseClose = matchingBrace(in: source, open: elseOpen) else { return .other("unbalanced else branch") }

        let beforeIf = source[source.startIndex..<ifRange.lowerBound]
        guard let groupRange = beforeIf.range(of: "Group {", options: .backwards) else { return .other("no Group before `if isRenaming`") }
        guard isBlank(source[groupRange.upperBound..<ifRange.lowerBound]) else { return .other("the Group does not open directly on `if isRenaming`") }
        let groupOpen = source.index(before: groupRange.upperBound)
        guard let groupClose = matchingBrace(in: source, open: groupOpen) else { return .other("unbalanced Group") }
        guard isBlank(source[source.index(after: elseClose)..<groupClose]) else { return .other("the Group wraps more than the rename if/else") }

        guard let confirmRange = source.range(of: "onCloseWorkstream(true") else { return .other("no confirmed close") }
        guard let dialogRange = source[source.startIndex..<confirmRange.lowerBound].range(of: ".confirmationDialog(", options: .backwards) else { return .other("no dialog before the confirmed close") }
        guard dialogRange.lowerBound > groupClose else { return .other("the close dialog is inside the Group (a branch), not on it") }
        let between = source[source.index(after: groupClose)..<dialogRange.lowerBound]
        for viewToken in ["Text(", "Button(", "Spacer(", "Menu", "HStack", "Group", "if "] where between.contains(viewToken) {
            return .other("a view (\(viewToken)) sits between the Group and the close dialog")
        }

        let beforeGroup = source[source.startIndex..<groupRange.lowerBound]
        guard let stackRange = beforeGroup.range(of: "HStack", options: .backwards) else { return .other("no HStack around the Group") }
        guard let stackOpen = source[stackRange.upperBound...].firstIndex(of: "{"), let stackClose = matchingBrace(in: source, open: stackOpen) else { return .other("unbalanced HStack") }
        guard dialogRange.lowerBound < stackClose else { return .other("the close dialog is on the HStack, the delete dialog's carrier") }
        return .renameGroup
    }

    /// **Amendment 4 finding 2 (R4-2), rewriting Amendment 1 section 4.1's
    /// wiring scan.** Every assertion of the old
    /// `theHeaderAsksBeforeClosingAndConfirmsOnTheTitleText` is kept except
    /// the carrier: the Close item asks first (`onCloseWorkstream(false)`),
    /// only the dialog's destructive button passes `true`, the dialog's
    /// title, message and button come from the pinned literals, and the
    /// rail wires the closure with its own window and section. The new
    /// carrier: a `Group` wrapping the `if isRenaming { ... } else { ... }`
    /// (present in both rename states), not `Text(title)` (which exists
    /// only when not renaming, so Close chosen during a rename had nothing
    /// to present on), and not the delete dialog's `HStack`.
    ///
    /// Production edit that makes this fail: move the dialog back onto
    /// `Text(title)` (M-R4-2); attach it to the `HStack`; end the Group
    /// before the else branch.
    @Test func theCloseDialogHangsOnACarrierPresentInBothRenameStates() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")

        // Hermes Agent Support Amendment 2 (batch B6): prefixes, so both
        // today's `onCloseWorkstream(false)` and I5's two-argument
        // `onCloseWorkstream(false, false)` match; the second argument is
        // pinned by `HermesTeardownAndStopTests` (row T7).
        #expect(NewWorktreeTargetTests.occurrences(of: "onCloseWorkstream(false", in: header) == 1, "the Close item does not ask first")
        #expect(NewWorktreeTargetTests.occurrences(of: "onCloseWorkstream(true", in: header) == 1, "the confirmed close is not called exactly once")
        #expect(NewWorktreeTargetTests.occurrences(of: ".confirmationDialog(", in: header) == 2, "the header does not carry both the delete and the close dialog")
        #expect(header.contains("\"Close \u{201C}\\(workstream.name)\u{201D}?\""), "the close dialog's title is not the pinned literal")
        #expect(header.contains("closeConfirmationMessage(activePaneNames:"), "the close dialog's message is not the pinned builder")
        #expect(header.contains("closeConfirmationButtonTitle(count:"), "the close dialog's button is not the pinned builder")

        #expect(Self.closeDialogCarrier(in: header) == .renameGroup)

        let rail = try Self.strippedSource("UI/WorkstreamRailView.swift")
        #expect(rail.contains("closeWorkstream(section.id, inWindow: windowID, stoppingActivePanes:"), "the rail does not close THIS section in THIS window")
    }

    /// **R4-2's trailing-junk row, and the matcher's own positive.** Three
    /// synthetic headers, each a Group around the rename if/else: the
    /// decided shape reads `.renameGroup`; the dialog inside the else
    /// branch after `Text(title)` (the shape that shipped, with a Group
    /// added around it) does not; the dialog moved onto the `HStack` does
    /// not. The header as shipped at `fa94fb0` (no Group) does not either.
    ///
    /// Production edit that makes this fail: none; this pins the matcher,
    /// so an edit that loosens it (accepting any dialog after the else
    /// brace) reds the second or third case.
    @Test func theCloseDialogCarrierMatcherRejectsTheElseBranchAndTheHStack() {
        let decided = """
            HStack(spacing: 6) {
                Group {
                    if isRenaming {
                        renameField
                    } else {
                        Text(title)
                    }
                }
                .confirmationDialog("Close", isPresented: $isConfirmingClose) {
                    Button("Stop") { _ = onCloseWorkstream(true) }
                }
                Spacer(minLength: 4)
            }
            .confirmationDialog("Delete", isPresented: $isConfirmingDelete) {
                Button("Delete", action: onDeleteWorkstream)
            }
            """
        let insideElse = """
            HStack(spacing: 6) {
                Group {
                    if isRenaming {
                        renameField
                    } else {
                        Text(title)
                            .confirmationDialog("Close", isPresented: $isConfirmingClose) {
                                Button("Stop") { _ = onCloseWorkstream(true) }
                            }
                    }
                }
            }
            .confirmationDialog("Delete", isPresented: $isConfirmingDelete) {
                Button("Delete", action: onDeleteWorkstream)
            }
            """
        let onTheStack = """
            HStack(spacing: 6) {
                Group {
                    if isRenaming {
                        renameField
                    } else {
                        Text(title)
                    }
                }
            }
            .confirmationDialog("Close", isPresented: $isConfirmingClose) {
                Button("Stop") { _ = onCloseWorkstream(true) }
            }
            .confirmationDialog("Delete", isPresented: $isConfirmingDelete) {
                Button("Delete", action: onDeleteWorkstream)
            }
            """
        let noGroup = """
            HStack(spacing: 6) {
                if isRenaming {
                    renameField
                } else {
                    Text(title)
                        .confirmationDialog("Close", isPresented: $isConfirmingClose) {
                            Button("Stop") { _ = onCloseWorkstream(true) }
                        }
                }
            }
            """

        #expect(Self.closeDialogCarrier(in: decided) == .renameGroup, "the matcher rejects the decided shape")
        #expect(Self.closeDialogCarrier(in: insideElse) != .renameGroup, "the matcher accepts a dialog inside the else branch")
        #expect(Self.closeDialogCarrier(in: onTheStack) != .renameGroup, "the matcher accepts a dialog on the HStack")
        #expect(Self.closeDialogCarrier(in: noGroup) != .renameGroup, "the matcher accepts the shape with no Group")
    }

    /// **Amendment 4 finding 6 (R4-6).** The dialog shows the names the
    /// model returned: the `.needsConfirmation(let activePaneNames)` arm
    /// stores exactly `activePaneNames`, and the message and the button
    /// read that store. Trailing-junk rows: no other assignment to the
    /// store anywhere in the file (an `= []` reset, or a literal array),
    /// and every CALL of either builder passes the store (so a literal
    /// array, `[]`, or a literal count at any call site fails).
    ///
    /// The call-site checks run on the header with the two builders'
    /// `static func` declaration lines removed: the declaration
    /// `closeConfirmationMessage(activePaneNames: [String])` itself
    /// contains `closeConfirmationMessage(activePaneNames: [`, which made
    /// the first version of this row fire on correct code (the `42e8e37`
    /// red run). A premise checks each declaration line was found and
    /// removed, so the removal cannot silently scan nothing.
    ///
    /// **Green before its implementation** (the chain already ships at
    /// `fa94fb0`); mutation M-R4-6 proves it. Hermes Agent Support
    /// (batch 5) widened the store-reading spelling to also accept a
    /// trailing `, includesHermesPane:` argument, which row T4
    /// (`HermesTeardownAndStopTests`) requires; the old exact spelling
    /// would have made T4 and this row unsatisfiable together.
    ///
    /// Production edit that makes this fail: assign `[]` in the arm
    /// (M-R4-6); pass a literal array to `closeConfirmationMessage`; count
    /// the button from anything but the store.
    @Test func theCloseDialogShowsTheNamesTheModelReturned() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")

        let arm = try #require(Self.span(of: header, from: "case .needsConfirmation(let activePaneNames):", to: "case "), "scan premise: the Close item handles .needsConfirmation")
        #expect(arm.contains("pendingCloseActivePaneNames = activePaneNames"), "the arm does not store the model's names")
        #expect(NewWorktreeTargetTests.occurrences(of: "pendingCloseActivePaneNames = ", in: header) == 1, "the stored names are assigned somewhere other than the arm")
        #expect(!header.contains("pendingCloseActivePaneNames = ["), "the stored names are assigned a literal array")

        let lines = header.components(separatedBy: "\n")
        let messageDeclarations = lines.filter { line in line.contains("func closeConfirmationMessage(") }
        let buttonDeclarations = lines.filter { line in line.contains("func closeConfirmationButtonTitle(") }
        try #require(messageDeclarations.count == 1, "scan premise: exactly one closeConfirmationMessage declaration line to remove")
        try #require(buttonDeclarations.count == 1, "scan premise: exactly one closeConfirmationButtonTitle declaration line to remove")
        let callSites = lines.filter { line in !line.contains("func closeConfirmationMessage(") && !line.contains("func closeConfirmationButtonTitle(") }.joined(separator: "\n")

        let messageCalls = NewWorktreeTargetTests.occurrences(of: "closeConfirmationMessage(activePaneNames:", in: callSites)
        // Hermes Agent Support Amendment 1, step 9: the call may also pass
        // `includesHermesPane:` (row T4 requires it), so a store-reading
        // call is the store followed by `)` or by `, includesHermesPane:`.
        let messageCallsReadingTheStore = NewWorktreeTargetTests.occurrences(of: "closeConfirmationMessage(activePaneNames: pendingCloseActivePaneNames)", in: callSites)
            + NewWorktreeTargetTests.occurrences(of: "closeConfirmationMessage(activePaneNames: pendingCloseActivePaneNames, includesHermesPane:", in: callSites)
        let buttonCalls = NewWorktreeTargetTests.occurrences(of: "closeConfirmationButtonTitle(count:", in: callSites)
        let buttonCallsCountingTheStore = NewWorktreeTargetTests.occurrences(of: "closeConfirmationButtonTitle(count: pendingCloseActivePaneNames.count)", in: callSites)
        #expect(messageCallsReadingTheStore >= 1, "the message does not read the stored names")
        #expect(messageCalls == messageCallsReadingTheStore, "a closeConfirmationMessage call site passes something other than the stored names (a literal array)")
        #expect(buttonCallsCountingTheStore >= 1, "the button does not count the stored names")
        #expect(buttonCalls == buttonCallsCountingTheStore, "a closeConfirmationButtonTitle call site counts something other than the stored names")
    }

    /// **Amendment 4 finding 3 (R4-3b).** The Open Workstream menu's items
    /// render `item.menuTitle` (the placement-naming text), never the bare
    /// `item.title`.
    ///
    /// Production edit that makes this fail: render `item.title` (M-R4-3).
    @Test func theOpenWorkstreamMenuRendersMenuTitle() throws {
        let root = try Self.strippedSource("UI/ConsoleRootView.swift")
        let listing = try #require(root.range(of: "reopenableWorkstreams(inWindow: windowID)"), "scan premise: the toolbar lists the reopenable workstreams")
        let menuStart = try #require(root[root.startIndex..<listing.lowerBound].range(of: "Menu {", options: .backwards), "scan premise: the listing sits in a Menu")
        let open = root.index(before: menuStart.upperBound)
        let close = try #require(Self.matchingBrace(in: root, open: open), "scan premise: the Menu's content is balanced")
        let menuBody = String(root[open...close])

        #expect(menuBody.contains("item.menuTitle"), "the Open Workstream items do not render menuTitle")
        #expect(!menuBody.contains("Button(item.title)"), "the Open Workstream items still render the bare title")
    }

    /// **Rows C8/C20, question 2's toolbar "Open Workstream" menu.** The
    /// toolbar lists `reopenableWorkstreams(inWindow: windowID)` and acts
    /// through `showWorkstream(_:inWindow: windowID)`, with a visible
    /// "Open Workstream" label and an explicit accessibility label, and
    /// carries the pinned empty-list item.
    ///
    /// Production edit that makes this fail: an icon-only label; list the
    /// front window's workstreams; drop the empty-list item.
    @Test func theToolbarOffersOpenWorkstreamWithAVisibleLabel() throws {
        let root = try Self.strippedSource("UI/ConsoleRootView.swift")
        try #require(root.contains(".toolbar {"), "scan premise: the console root has a toolbar")

        #expect(root.contains("reopenableWorkstreams(inWindow: windowID)"), "the toolbar does not list this window's reopenable workstreams")
        let showCall = Self.span(of: root, from: "showWorkstream(", to: ")")
        #expect(showCall?.contains("inWindow: windowID") == true, "the toolbar does not reopen through showWorkstream in its own window")
        #expect(root.contains("Label(\"Open Workstream\""), "the Open Workstream menu has no visible label")
        #expect(root.contains(".accessibilityLabel(\"Open Workstream\")"), "the Open Workstream menu has no accessibility label")
        #expect(root.contains("\"Every workstream is in this window\""), "the empty-list item is not the pinned literal")
    }
}
