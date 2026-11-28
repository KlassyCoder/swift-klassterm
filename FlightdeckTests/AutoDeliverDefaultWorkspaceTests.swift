import Foundation
import Testing
@testable import Flightdeck

/// Auto-Deliver Default Setting, Batch B: the workspace half. Inherit-live
/// (a pane with no choice follows the global default, with no row written),
/// explicit overrides in both directions, "Use Default", turning anything
/// ON schedules through the durable-conditions scheduler (D2) and only
/// schedules (SP-AD4), the races in plan section 7, eligibility (SP-AD3),
/// restart, duplicate and relaunch. Rows AD3-AD13, AD21-AD23 and AD29 of
/// `Ship Runs/2026-11-24 Auto-Deliver Default Setting - Plan.md`.
///
/// Workspace rows use `PeerReleaseFixture` (in-memory store; Alice, Bert
/// and Cleo running, idle, messaging available, one main-session `Stop`
/// each). Ordering is deterministic through `performScheduledAutoDeliverForTesting`
/// and `autoDeliverScheduleIDForTesting`, never sleeps. Rows that count
/// `panePeerMessaging` rows or relaunch use a real GRDB-backed workspace
/// (`makeDatabaseWorkspace`, copied from `PeerReleaseTests`, where it is
/// `private static`) and read back through `SQLite3CLI`.
///
/// Expected PTY bytes are `PeerReleaseFixture.nudgeBytes`, the plan's nudge
/// line written out independently of `PeerMessageText.releaseNudge`.
@MainActor
@Suite("Auto-deliver default: workspace (Batch B)")
struct AutoDeliverDefaultWorkspaceTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture
    private typealias F = PeerMessagingFixtures

    private static func makeDatabaseWorkspace(_ url: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: url,
            attentionNotifier: FakeAttentionNotifier()
        )
    }

    private func makeDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-auto-deliver-default-ws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func query(_ url: URL, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(url.path, sql).stdout
    }

    /// A main-session `Stop` from a Codex pane, through the workspace's
    /// `/deliver` closure (copied from `Amendment2ReleaseGateTests`, where
    /// it is private).
    private func deliverCodexStop(_ fixture: P, _ session: PaneSession) throws {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        let event = HookEvent(hookEventName: "Stop", cwd: session.identity.folderPath)
        let body = try JSONEncoder().encode(["hook_event_name": "Stop", "cwd": session.identity.folderPath])
        let handler = try #require(fixture.workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        _ = handler(token, event, body, Date())
    }

    private func scheduleID(_ fixture: P, _ session: PaneSession) -> UUID? {
        fixture.workspace.autoDeliverScheduleIDForTesting(paneID: session.id)
    }

    // MARK: - AD3, AD4 (SP-AD2)

    /// **Rows AD3 and AD4, SP-AD2.** On a real database, Bert (no choice)
    /// follows the default live: default ON makes him read ON at once, OFF
    /// makes him read OFF, the stored default reads `1` then `0`, and
    /// `panePeerMessaging` stays EMPTY throughout. Paired positive: Bert's
    /// own toggle then writes exactly one row, so the zero count is a count
    /// the query can see change.
    ///
    /// Production edit that makes this fail: write a `panePeerMessaging`
    /// row in the default sweep (or at pane open); cache the default per
    /// pane; compute the effective value from the override alone.
    @Test func aPaneWithNoChoiceFollowsTheDefaultLive() async throws {
        let url = try makeDatabaseURL()
        let workspace = try Self.makeDatabaseWorkspace(url)
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        try #require(!workspace.messages.isReadOnly, "fixture premise: the database is writable")
        #expect(workspace.autoDeliverPeerMessages(paneID: bert.id) == false, "premise: off before any choice")
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: bert.id))

        workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(workspace.autoDeliverPeerMessagesDefaultIsOn())
        #expect(workspace.autoDeliverPeerMessages(paneID: bert.id))
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: bert.id))
        #expect(try await query(url, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1")
        #expect(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "0")

        workspace.setAutoDeliverPeerMessagesDefault(false)
        #expect(workspace.autoDeliverPeerMessagesDefaultIsOn() == false)
        #expect(workspace.autoDeliverPeerMessages(paneID: bert.id) == false)
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: bert.id))
        #expect(try await query(url, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "0")
        #expect(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "0")

        // Paired positive: the pane's own toggle writes a row.
        workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        #expect(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "1")
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: bert.id) == false)
    }

    // MARK: - AD5, AD6 (SP-AD1)

    /// **Row AD5, SP-AD1.** Bert turned ON then OFF holds an explicit OFF;
    /// the default then turned ON leaves him OFF: a queued message plus his
    /// main-session `Stop` schedules nothing and the continuation writes
    /// zero bytes. Paired positive, same body: Cleo (no choice) reads ON,
    /// and her queued message plus `Stop` nudges.
    ///
    /// Production edit that makes this fail: compute the effective value as
    /// `default || override`; make the default setter rewrite override rows.
    @Test func anExplicitOffOutlivesADefaultOn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: false)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id) == false, "premise: Bert is off")

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id))
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id) == false)
        #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.bert.id) == false)

        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "explicit off")
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(scheduleID(fixture, fixture.bert) == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        // Paired positive.
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "follows the default")
        try fixture.deliver("Stop", from: fixture.cleo)
        #expect(scheduleID(fixture, fixture.cleo) != nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.cleo) == P.nudgeBytes)
    }

    /// **Row AD6, SP-AD1.** Bert's explicit ON survives the default going ON
    /// then OFF: he still reads ON (and not as following the default), and
    /// a queued message plus `Stop` nudges. Paired, same body: Cleo (no
    /// choice) reads OFF after the default goes OFF, and ON while it was ON.
    ///
    /// Production edit that makes this fail: compute the effective value
    /// from the default alone, or `default && override`.
    @Test func anExplicitOnOutlivesADefaultOff() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id))
        fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn() == false)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id) == false)

        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id))
        #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.bert.id) == false)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "explicit on")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - AD7 (D3)

    /// **Row AD7, D3, the persistence half.** On a real database, Bert's
    /// toggle writes one row (premise), and "Use Default" deletes it: the
    /// row count goes back to `0`, Bert follows the default (OFF), and then
    /// reads ON when the default turns ON.
    ///
    /// Production edit that makes this fail: implement "Use Default" as
    /// writing the default's current value into the row (an override that
    /// no longer follows); delete in memory only.
    @Test func followingTheDefaultClearsTheOverride() async throws {
        let url = try makeDatabaseURL()
        let workspace = try Self.makeDatabaseWorkspace(url)
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        try #require(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "1", "fixture premise: Bert's override row exists")
        try #require(workspace.autoDeliverPeerMessages(paneID: bert.id), "fixture premise: Bert is on")

        workspace.followAutoDeliverDefault(paneID: bert.id)
        #expect(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "0")
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: bert.id))
        #expect(workspace.autoDeliverPeerMessages(paneID: bert.id) == false)

        workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(workspace.autoDeliverPeerMessages(paneID: bert.id))
        #expect(try await query(url, "SELECT count(*) FROM panePeerMessaging;") == "0")
    }

    /// **Row AD7, D2, the scheduling half.** Default ON, Bert overridden
    /// OFF, a message queued for him (no schedule, premise). "Use Default"
    /// schedules at once, writes zero bytes synchronously, and the
    /// continuation writes exactly the nudge.
    ///
    /// Production edit that makes this fail: `followAutoDeliverDefault` not
    /// calling `scheduleAutoDeliverIfNeeded` when the default is ON.
    @Test func followingAnOnDefaultSchedulesWhenMessagesWait() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: false)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "waiting under an explicit off")
        try #require(scheduleID(fixture, fixture.bert) == nil, "fixture premise: Bert's explicit off scheduled nothing")

        fixture.workspace.followAutoDeliverDefault(paneID: fixture.bert.id)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id))
        #expect(scheduleID(fixture, fixture.bert) != nil)
        #expect(try fixture.bytes(fixture.bert).isEmpty, "SP-AD4: nothing written synchronously")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - AD8, AD9 (D2, SP-AD4)

    /// **Row AD8, D2, SP-AD4.** A message waits for idle Bert (default OFF,
    /// so nothing scheduled, premise). Turning the default ON schedules at
    /// once with zero bytes written synchronously; the continuation writes
    /// exactly the nudge. Paired negative: Cleo, with nothing waiting, is
    /// not scheduled by the same sweep.
    ///
    /// Production edit that makes this fail: no sweep in
    /// `setAutoDeliverPeerMessagesDefault`; a sweep that writes the nudge
    /// directly instead of scheduling.
    @Test func turningTheDefaultOnSchedulesAnIdlePaneWithMessagesWaiting() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "backlog")
        try #require(scheduleID(fixture, fixture.bert) == nil, "fixture premise: nothing scheduled while the default is off")

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(scheduleID(fixture, fixture.bert) != nil)
        #expect(scheduleID(fixture, fixture.cleo) == nil, "nothing waits for Cleo")
        #expect(try fixture.bytes(fixture.bert).isEmpty, "SP-AD4: nothing written synchronously")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row AD9, D2 (behaviour change).** A message waits for idle Bert;
    /// turning his own toggle ON schedules at once, zero bytes
    /// synchronously, then the nudge. Paired negative: Cleo turned ON with
    /// nothing waiting is not scheduled.
    ///
    /// Production edit that makes this fail: `setAutoDeliverPeerMessages`
    /// not calling `scheduleAutoDeliverIfNeeded` after a successful ON.
    @Test func turningAPaneOnSchedulesWhenMessagesAreAlreadyWaiting() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "already waiting")
        try #require(scheduleID(fixture, fixture.bert) == nil, "fixture premise: nothing scheduled while Bert is off")

        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.cleo.id, enabled: true)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id), "premise: the toggle took")
        #expect(scheduleID(fixture, fixture.bert) != nil)
        #expect(scheduleID(fixture, fixture.cleo) == nil, "nothing waits for Cleo")
        #expect(try fixture.bytes(fixture.bert).isEmpty, "SP-AD4: nothing written synchronously")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - AD10-AD12, AD29 (plan section 7)

    /// **Row AD10 (SP-30 unchanged).** Default OFF, a message queued, Bert
    /// mid-turn (`.working` through the `/hook` route). Turning the default
    /// ON schedules anyway (S1; durable conditions only). The continuation
    /// finds `.working` and writes nothing. The turn's attention `Stop`
    /// lands, then its `/deliver` `Stop` replaces the schedule (S2 != S1),
    /// and that continuation writes exactly the nudge. Mirrors AS1.
    ///
    /// Production edit that makes this fail: the sweep (or the scheduler)
    /// reading attention; the sweep writing directly.
    @Test func aDefaultFlippedOnMidTurnDeliversAtTheTurnsStop() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "mid turn")
        try #require(scheduleID(fixture, fixture.bert) == nil, "fixture premise: nothing scheduled while the default is off")
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "d1"))
        try #require(fixture.bert.attention == .working, "fixture premise: Bert is working")

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let s1 = scheduleID(fixture, fixture.bert)
        #expect(s1 != nil)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty, "the gate is closed while working")

        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "d1"))
        try fixture.deliver("Stop", from: fixture.bert)
        let s2 = scheduleID(fixture, fixture.bert)
        #expect(s2 != nil)
        #expect(s2 != s1)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row AD11.** Default ON with nothing queued (no schedule, premise);
    /// a send schedules S1; the default goes OFF then ON: the pending
    /// schedule is kept with its id unchanged (the sweep never replaces).
    /// Paired positive: the continuation then writes the nudge, so S1 was a
    /// live schedule.
    ///
    /// Production edit that makes this fail: the sweep calling
    /// `scheduleAutoDeliverIfNeeded(paneID:replacingPending: true)`.
    @Test func turningTheDefaultOnNeverReplacesAPendingSchedule() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        try #require(scheduleID(fixture, fixture.bert) == nil, "fixture premise: nothing waits, nothing scheduled")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "send-made schedule")
        let s1 = scheduleID(fixture, fixture.bert)
        #expect(s1 != nil)

        fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())
        #expect(scheduleID(fixture, fixture.bert) == s1)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row AD12, SP-AD9.** Default ON, a send schedules; the default goes
    /// OFF before the continuation: it writes nothing and the message stays
    /// `queued`. Paired positive, same body: the default back ON schedules
    /// again (the backlog is still waiting) and that continuation nudges.
    ///
    /// Production edit that makes this fail: capture the effective value at
    /// schedule time instead of re-reading it in `runScheduledAutoDeliver`.
    @Test func turningTheDefaultOffBeforeTheContinuationWritesNothing() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "cancel me")
        #expect(scheduleID(fixture, fixture.bert) != nil)

        fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)

        // Paired positive.
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(scheduleID(fixture, fixture.bert) != nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row AD29.** Default ON with nothing queued; sends to Bert and Cleo
    /// schedule one each. The default flips OFF, ON inside the window: each
    /// pane keeps its one schedule (ids unchanged), and Bert's continuation
    /// reads the final ON and nudges. Paired, same body: the default then
    /// goes OFF once more, and Cleo's continuation reads that final OFF and
    /// writes nothing.
    ///
    /// Production edit that makes this fail: the sweep replacing pending
    /// schedules; the continuation reading a value captured at schedule
    /// time.
    @Test func rapidDefaultFlipsLeaveOneScheduleReadingTheFinalValue() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "flip bert")
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "flip cleo")
        let bertS1 = scheduleID(fixture, fixture.bert)
        let cleoS1 = scheduleID(fixture, fixture.cleo)
        #expect(bertS1 != nil)
        #expect(cleoS1 != nil)

        fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(scheduleID(fixture, fixture.bert) == bertS1)
        #expect(scheduleID(fixture, fixture.cleo) == cleoS1)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)

        fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        #expect(scheduleID(fixture, fixture.cleo) == cleoS1, "turning off cancels nothing; the continuation re-reads")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.cleo).isEmpty)
    }

    // MARK: - AD13 (SP-AD3)

    /// **Row AD13, updated by native Codex wake N1/N18.** The default ON
    /// permits one native Codex call with zero PTY bytes. Shell remains
    /// unsupported and Claude retains its fixed PTY nudge.
    ///
    /// Production edit that makes this fail: keep Codex excluded, submit a
    /// Codex nudge via PTY, or make shell eligible.
    @Test func theDefaultPermitsNativeCodexAndStillExcludesShell() async throws {
        let native = try await CodexPeerAutoDeliverFixture.make()
        defer { native.stop() }
        let fixture = native.base
        let dana = native.codex
        let shelly = fixture.workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Shelly", workstreamID: fixture.alpha, cli: .shell, select: false)
        try #require(shelly.state == .running, "fixture premise: Shelly (shell) is running")

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())
        #expect(fixture.workspace.autoDeliverPeerMessagesIsOffered(paneID: dana.id))
        #expect(!fixture.workspace.autoDeliverPeerMessagesIsOffered(paneID: shelly.id))

        _ = try fixture.queue(from: fixture.alice, to: dana, body: "codex waits")
        let request = try await native.dispatch()
        #expect(request.threadID == native.threadID)
        #expect(try fixture.bytes(dana).isEmpty)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: dana.id)
        #expect(try fixture.bytes(dana).isEmpty)

        let toShell = try fixture.send(from: fixture.alice, to: shelly, body: "shell never receives")
        #expect(toShell.status == "refused")
        #expect(toShell.reason == "unsupportedRecipient")
        #expect(scheduleID(fixture, shelly) == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: shelly.id)
        #expect(try fixture.bytes(shelly).isEmpty)

        // Paired positive.
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "claude follows")
        #expect(scheduleID(fixture, fixture.bert) != nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - AD21-AD23

    /// **Row AD21.** Default ON. Bert holds an explicit OFF and is
    /// restarted: he still reads OFF and not as following the default (the
    /// override is keyed by `PaneID`, not by generation). Cleo (following
    /// the default, ON) is restarted: a message queued for her new
    /// generation schedules nothing until that generation's own `Stop`
    /// (RR3), which schedules, and the continuation nudges.
    ///
    /// Production edit that makes this fail: drop overrides on restart, or
    /// key them by generation or spawn token.
    @Test func anOverrideSurvivesARestart() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: false)

        let bertPort = try fixture.port(fixture.bert)
        let bertGeneration = fixture.bert.generation
        bertPort.simulateTermination(generation: bertPort.currentGeneration, rawWaitStatus: 0)
        fixture.bert.restart()
        try #require(fixture.bert.state == .running && fixture.bert.generation > bertGeneration, "fixture premise: Bert respawned")
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id) == false)
        #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.bert.id) == false)
        #expect(fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())

        let cleoPort = try fixture.port(fixture.cleo)
        let cleoGeneration = fixture.cleo.generation
        cleoPort.simulateTermination(generation: cleoPort.currentGeneration, rawWaitStatus: 0)
        fixture.cleo.restart()
        try #require(fixture.cleo.state == .running && fixture.cleo.generation > cleoGeneration, "fixture premise: Cleo respawned")
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id))
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "after respawn")
        #expect(scheduleID(fixture, fixture.cleo) == nil, "the new generation has completed no turn")
        try fixture.deliver("Stop", from: fixture.cleo, attempt: 2)
        #expect(scheduleID(fixture, fixture.cleo) != nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.cleo) == P.nudgeBytes)
    }

    /// **Row AD22, D4.** Bert holds an explicit ON (default OFF); his
    /// duplicate has a new `PaneID`, no override, and follows the default:
    /// OFF now, ON once the default turns ON. The source keeps its
    /// override.
    ///
    /// Production edit that makes this fail: copy the source's override in
    /// `duplicatePane`.
    @Test func aDuplicatedPaneFollowsTheDefault() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        try #require(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id), "fixture premise: Bert is on")
        let duplicate = try #require(fixture.workspace.duplicatePane(id: fixture.bert.id), "fixture premise: Bert was duplicated")
        try #require(duplicate.id != fixture.bert.id, "fixture premise: the duplicate is a new pane")

        #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: duplicate.id))
        #expect(fixture.workspace.messages.autoDeliverOverride(paneID: duplicate.id) == nil)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: duplicate.id) == false)
        #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.bert.id) == false)
        #expect(fixture.workspace.messages.autoDeliverOverride(paneID: fixture.bert.id) == true)

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: duplicate.id))
    }

    /// **Row AD23.** On a real database: default ON, Alice explicit OFF,
    /// Bert explicit ON, Cleo with no choice. A second workspace over the
    /// same file reloads all of it (default ON; Alice OFF; Bert ON; Cleo ON
    /// by following), the rows read back `<alice>|0` and `<bert>|1`, and
    /// nothing is scheduled for any restored (dormant) pane.
    ///
    /// Production edit that makes this fail: keep the default in memory
    /// only; load overrides as only-the-ON panes (Alice would follow the
    /// default and read ON).
    @Test func theDefaultAndOverridesPersistAcrossReload() async throws {
        let url = try makeDatabaseURL()
        let alice: PaneID
        let bert: PaneID
        let cleo: PaneID
        do {
            let first = try Self.makeDatabaseWorkspace(url)
            first.loadPersistedState()
            let workstream = try W.createWorkstream(first, "Alpha")
            W.openWindow(first, hosting: [workstream])
            alice = try W.openRunningPane(first, "Alice", in: workstream).id
            bert = try W.openRunningPane(first, "Bert", in: workstream).id
            cleo = try W.openRunningPane(first, "Cleo", in: workstream).id
            first.setAutoDeliverPeerMessagesDefault(true)
            first.setAutoDeliverPeerMessages(paneID: alice, enabled: false)
            first.setAutoDeliverPeerMessages(paneID: bert, enabled: true)
        }
        #expect(try await query(url, "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1;") == "1")
        let rows = try await query(url, "SELECT paneId || '|' || autoDeliverWhenIdle FROM panePeerMessaging ORDER BY autoDeliverWhenIdle;")
        #expect(rows == "\(F.lower(alice))|0\n\(F.lower(bert))|1")

        let second = try Self.makeDatabaseWorkspace(url)
        second.loadPersistedState()
        #expect(second.autoDeliverPeerMessagesDefaultIsOn())
        #expect(second.autoDeliverPeerMessages(paneID: alice) == false)
        #expect(second.autoDeliverPeerMessages(paneID: bert))
        #expect(second.autoDeliverPeerMessages(paneID: cleo))
        #expect(second.autoDeliverPeerMessagesFollowsDefault(paneID: alice) == false)
        #expect(second.autoDeliverPeerMessagesFollowsDefault(paneID: bert) == false)
        #expect(second.autoDeliverPeerMessagesFollowsDefault(paneID: cleo))
        for paneID in [alice, bert, cleo] {
            #expect(second.autoDeliverScheduleIDForTesting(paneID: paneID) == nil)
        }
    }

    // MARK: - Plan Amendment 1: AD37 (SP-AD11)

    /// **Row AD37, SP-AD11 (a), (b) and (d).** Bert explicitly OFF, Cleo
    /// with no row, the default ON; the workspace's own store then fails
    /// one override read and the center reloads. Both panes read OFF and
    /// not as following the default (so the rail shows the toggle OFF and
    /// offers "Use Default"), while Settings still reads the default ON.
    /// With a message waiting for each and a main-session `Stop` from each,
    /// neither schedules and the continuation writes zero bytes to either.
    /// Paired positive, same body: "Use Default" on Cleo schedules her and
    /// the continuation writes exactly the nudge; Bert stays unscheduled
    /// and silent.
    ///
    /// Production edit that makes this fail: the override catch in
    /// `MessageCenter.load()` not setting the load-failed flag; the unknown
    /// branch of `autoDeliverWhenIdle` returning the default; folding the
    /// flag into `autoDeliverMayNudge` only (Bert's toggle would read ON);
    /// `autoDeliverPeerMessagesFollowsDefault` ignoring the unknown state;
    /// a per-pane "Use Default" write not resolving the pane.
    @Test func anExplicitOffPaneStaysOffWhenOverridesCannotBeRead() async throws {
        let store = InMemoryPeerMessageStore()
        let fixture = try await P.make(messages: store)
        defer { fixture.stop() }
        let workspace = fixture.workspace
        try #require(!workspace.messages.isReadOnly, "fixture premise: the workspace's store is writable")

        // Step 1.
        workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: false)
        workspace.setAutoDeliverPeerMessagesDefault(true)
        try #require(try store.loadAutoDeliverOverrides() == [fixture.bert.id: false], "fixture premise: the store the test holds is the workspace's, with Bert explicit OFF and Cleo no row")
        try #require(try store.loadAutoDeliverDefault(), "fixture premise: the stored default is ON")
        try #require(workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id), "fixture premise: Cleo follows the default ON before the failed read")

        // Step 2.
        store.failNextOverridesLoad = true
        workspace.messages.load()
        try #require(workspace.messages.autoDeliverOverridesUnavailable, "the failed override read was not reported as unavailable")

        // Step 3.
        #expect(workspace.autoDeliverPeerMessagesDefaultIsOn(), "Settings must still show the stored default ON")
        for session in [fixture.bert, fixture.cleo] {
            #expect(workspace.autoDeliverPeerMessages(paneID: session.id) == false, "\(session.displayName): the rail toggle must read OFF")
            #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: session.id) == false, "\(session.displayName): Use Default must be offered")
        }

        // Step 4.
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "explicit off")
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "unknown")
        try fixture.deliver("Stop", from: fixture.bert)
        try fixture.deliver("Stop", from: fixture.cleo)
        #expect(workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id) == false)
        #expect(workspace.isAutoDeliverScheduledForTesting(paneID: fixture.cleo.id) == false)
        workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        #expect(try fixture.bytes(fixture.cleo).isEmpty)

        // Paired positive: "Use Default" resolves Cleo.
        workspace.followAutoDeliverDefault(paneID: fixture.cleo.id)
        #expect(workspace.autoDeliverPeerMessages(paneID: fixture.cleo.id))
        #expect(workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.cleo.id))
        #expect(workspace.isAutoDeliverScheduledForTesting(paneID: fixture.cleo.id))
        workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.cleo) == P.nudgeBytes)
        #expect(workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id) == false)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
    }
}
