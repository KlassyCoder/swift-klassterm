import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Amendment 2, slice R4: the release gate's three
/// new inputs (F1 completed turn, F10 current channel, F5 possible draft),
/// the nudge's own prompt clearing the pending marker (F7), the send-side
/// auto-deliver trigger and no schedule-less continuation (F4),
/// per-generation nudge state (F12), and enforced eligibility (F15).
/// Rows RR1-RR7, RR11-RR15, SP-20, SP-21, SP-29.
///
/// Workspace rows use `PeerReleaseFixture`, whose `make()` now delivers one
/// main-session `Stop` per spawned pane (O13). A pane opened afterwards
/// (Nell, Eve, Dana) has completed no turn until a test delivers one.
@MainActor
@Suite("Amendment 2 R4: release gate")
struct Amendment2ReleaseGateTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture

    private static let carriageReturn: UInt8 = 0x0d

    private func release(_ fixture: P, _ session: PaneSession, at now: Date? = nil) -> PeerReleaseOutcome {
        fixture.workspace.releasePeerMessages(to: session.id, inWindow: fixture.window, at: now ?? Date())
    }

    // MARK: - The pure gate

    /// `state` is optional so no main-actor-isolated value appears in a
    /// default argument; `nil` means `.running`.
    private func evaluate(state: PaneSessionState? = nil, attention: PaneAttention = .idle, messaging: PeerMessagingState = .available, port: Bool = true, turn: Bool = true, draft: Bool = false, pending: Bool = false, unsent: Bool = false) -> PeerReleaseGateResult {
        PeerReleaseGate.evaluate(state: state ?? .running, attention: attention, messaging: messaging, portIsCurrent: port, turnCompletedThisGeneration: turn, possibleDraft: draft, nudgePending: pending, unsentNudge: unsent)
    }

    /// **SP-20, SP-21, the gate's order (Amendment 2, section 2).** Open
    /// when every input is good; each new input closes it with its own
    /// block; and where they combine, the order is `messagingUnavailable`,
    /// `channelStale`, `noCompletedTurn`, `possibleDraft`, `nudgeUnsent`,
    /// `nudgePending`, with `notRunning` and the attention class first.
    ///
    /// Production edit that makes this fail: drop `turnCompletedThisGeneration`
    /// or `portIsCurrent` from `evaluate` (SP-20's falsifier); drop
    /// `possibleDraft` (SP-21's); reorder.
    @Test func theFullGateFollowsTheAmendedOrder() {
        #expect(evaluate() == .open)
        #expect(evaluate(port: false) == .closed(.channelStale))
        #expect(evaluate(turn: false) == .closed(.noCompletedTurn))
        #expect(evaluate(draft: true) == .closed(.possibleDraft))
        #expect(evaluate(messaging: .unavailable("x"), port: false) == .closed(.messagingUnavailable))
        #expect(evaluate(port: false, turn: false) == .closed(.channelStale))
        #expect(evaluate(turn: false, draft: true) == .closed(.noCompletedTurn))
        #expect(evaluate(draft: true, unsent: true) == .closed(.possibleDraft))
        #expect(evaluate(pending: true, unsent: true) == .closed(.nudgeUnsent))
        #expect(evaluate(pending: true) == .closed(.nudgePending))
        #expect(evaluate(attention: .needsYou, port: false, turn: false, draft: true) == .closed(.needsYou))
        #expect(evaluate(state: .dormant, port: false) == .closed(.notRunning))
    }

    /// **F15, updated by native Codex wake.** Claude and Codex are eligible;
    /// shell remains unsupported.
    ///
    /// Production edit that makes this fail: retain Codex exclusion or
    /// widen the exhaustive eligibility switch to shell.
    @Test func claudeAndCodexAreEligibleButShellIsNot() {
        #expect(PeerAutoDeliverEligibility.isOffered(cli: .claude))
        #expect(PeerAutoDeliverEligibility.isOffered(cli: .codex))
        #expect(!PeerAutoDeliverEligibility.isOffered(cli: .shell))
    }

    // MARK: - RR1-RR3 (F1, SP-20)

    /// **Rows RR1 and RR2, SP-20, O13.** Nell spawns with a live listener
    /// but has completed no turn (as a pane in an untrusted folder, which
    /// emits no hooks, would be): release is `.blocked(.noCompletedTurn)`
    /// with zero bytes, and auto-deliver is never scheduled. After her main
    /// `Stop` reaches `/deliver`, release goes through.
    ///
    /// Production edit that makes this fail: drop `turnCompletedThisGeneration`
    /// from the gate.
    @Test func releaseIsBlockedUntilTheSpawnCompletesATurn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let nell = try W.openRunningPane(fixture.workspace, "Nell", in: fixture.alpha)
        #expect(nell.messagingState == .available, "premise: Nell has a channel")
        _ = try fixture.queue(from: fixture.alice, to: nell, body: "before any turn")
        #expect(release(fixture, nell) == .blocked(.noCompletedTurn))
        fixture.workspace.setAutoDeliverPeerMessages(paneID: nell.id, enabled: true)
        _ = try fixture.queue(from: fixture.alice, to: nell, body: "still before")
        #expect(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: nell.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: nell.id)
        #expect(try fixture.bytes(nell).isEmpty)

        try fixture.deliver("Stop", from: nell)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: nell.id, enabled: false)
        #expect(release(fixture, nell) == .released)
    }

    /// **Row RR3, SP-20.** Bert completed a turn, then respawns: the new
    /// generation must complete its own turn before release goes through.
    ///
    /// Production edit that makes this fail: track the completed turn per
    /// pane rather than per generation.
    @Test func aRespawnRequiresANewCompletedTurn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let port = try fixture.port(fixture.bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        fixture.bert.restart()
        #expect(fixture.bert.state == .running, "premise: respawned")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "after respawn")
        #expect(release(fixture, fixture.bert) == .blocked(.noCompletedTurn))
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        try fixture.deliver("Stop", from: fixture.bert, attempt: 2)
        #expect(release(fixture, fixture.bert) == .released)
    }

    // MARK: - RR4 (F10)

    /// **Row RR4, SP-20.** The listener restarts onto a new port: Bert's MCP
    /// config names the dead one, so release is `.blocked(.channelStale)`.
    /// Paired, same body: Eve, spawned after the move and past a turn,
    /// releases.
    ///
    /// Production edit that makes this fail: drop `portIsCurrent` from the
    /// gate.
    @Test func aStalePortClosesTheGate() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        guard case .ready(let firstPort) = fixture.workspace.attention.listenerState else {
            Issue.record("premise: the listener is ready")
            return
        }
        fixture.workspace.attention.retryListener()
        let moved = await StatusLineScriptTests.awaitCondition {
            if case .ready(let port) = fixture.workspace.attention.listenerState, port != firstPort { return true }
            return false
        }
        try #require(moved, "premise: the listener came up on another port")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "stale channel")
        #expect(release(fixture, fixture.bert) == .blocked(.channelStale))
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        let eve = try W.openRunningPane(fixture.workspace, "Eve", in: fixture.alpha)
        try fixture.deliver("Stop", from: eve)
        _ = try fixture.queue(from: fixture.alice, to: eve, body: "current channel")
        #expect(release(fixture, eve) == .released)
    }

    // MARK: - RR5-RR7 (F5, SP-21)

    /// **Row RR5, SP-21, O14.** The human typed into Bert since his last
    /// prompt: release is `.blocked(.possibleDraft)` and auto-deliver
    /// writes nothing; only the human's own byte is on the port.
    ///
    /// Production edit that makes this fail: drop `possibleDraft` from the
    /// gate.
    @Test func releaseRefusesWhenTheHumanTypedSinceTheLastPrompt() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.bert.sendFromKeyboard([0x61])
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "draft present")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft))
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == [0x61])
    }

    /// **Row RR6.** After typing, a human prompt submitted with Return lifts
    /// the draft block. Premise, same body: before the prompt, release was
    /// refused.
    ///
    /// Rewritten for Delivery Input Safety (row DN1's permit): the human
    /// presses Return before the prompt is processed, because a submit
    /// acknowledges only the keys up to the newest keyboard Return. Passes
    /// on base (any processed submit lifts) and after the change (Claude:
    /// `a` = 1, Return boundary 1, acknowledgement 1, 1 > 1 is false).
    ///
    /// Production edit that makes this fail: never lift `possibleDraft`.
    @Test func aSubmittedPromptLiftsThePossibleDraftBlock() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.bert.sendFromKeyboard([0x61])
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "first")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft), "premise: blocked while the draft may be there")
        fixture.bert.sendFromKeyboard([0x0d])
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: "the human's own prompt")
        try fixture.deliver("Stop", from: fixture.bert)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "second")
        #expect(release(fixture, fixture.bert) == .released)
    }

    /// **Row RR7.** After typing, a task-notification turn (an agent, not
    /// the human) does not lift the draft block.
    ///
    /// Production edit that makes this fail: lift on any `UserPromptSubmit`.
    @Test func aTaskNotificationTurnDoesNotLiftThePossibleDraftBlock() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.bert.sendFromKeyboard([0x61])
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "first")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft), "premise")
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: "<task-notification>agent finished</task-notification>")
        try fixture.deliver("Stop", from: fixture.bert)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "second")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft))
    }

    // MARK: - RR11 (F7)

    /// **Row RR11.** Auto-deliver's nudge is answered (a `UserPromptSubmit`
    /// whose prompt is the nudge line), the short turn ends with a new
    /// message waiting, and the `Stop` schedules again: the second nudge is
    /// written, because the nudge's own prompt cleared the pending marker.
    ///
    /// Production edit that makes this fail: clear `nudgePendingSince` only
    /// on the withheld-return path.
    @Test func aShortNudgeTurnThatEndsWithMoreWaitingReschedules() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        let first = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "first wave")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + [Self.carriageReturn], "premise: the first nudge was submitted")
        let answer = try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: P.nudgeLine)
        #expect(answer.offered == [first], "premise: the nudge's turn carried the first message")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "second wave")
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + [Self.carriageReturn] + P.nudgeBytes)
    }

    // MARK: - RR12, RR13 (F4)

    /// **Row RR12.** A send to an idle, eligible Bert (toggle on, turn
    /// completed) schedules the nudge by itself, with no `Stop`.
    ///
    /// Production edit that makes this fail: no send-side trigger
    /// (`onQueued` unwired).
    @Test func aSendToAnIdleAutoDeliverPaneSchedulesTheNudge() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        #expect(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id), "premise: nothing scheduled yet")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "schedule me")
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row RR13.** A message waits (sent before the toggle, so nothing was
    /// scheduled) and the toggle is on: running the continuation with no
    /// schedule writes nothing. Paired, same body: after a `Stop` schedules
    /// it, the continuation writes the nudge.
    ///
    /// Auto-Deliver Default (D2): the toggle is set through the center
    /// (`messages.setAutoDeliverWhenIdle`), which never schedules; the
    /// workspace setter now schedules on ON when messages already wait,
    /// which would remove this test's "no schedule" state. The subject (a
    /// continuation with no schedule writes nothing) is unchanged.
    ///
    /// Production edit that makes this fail: let `runScheduledAutoDeliver`
    /// proceed when no schedule exists.
    @Test func runScheduledAutoDeliverDoesNothingWithoutASchedule() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "unscheduled")
        fixture.workspace.messages.setAutoDeliverWhenIdle(paneID: fixture.bert.id, true)
        #expect(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id), "premise: no schedule")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - RR14 (F15, SP-29)

    /// A main-session `Stop` from a Codex pane (which has no session id
    /// until its own `SessionStart`), through the workspace's `/deliver`
    /// closure.
    private func deliverCodexStop(_ fixture: P, _ session: PaneSession) throws {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        let event = HookEvent(hookEventName: "Stop", cwd: session.identity.folderPath)
        let body = try JSONEncoder().encode(["hook_event_name": "Stop", "cwd": session.identity.folderPath])
        let handler = try #require(fixture.workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        _ = handler(token, event, body, Date())
    }

    /// **RR14/SP-29, updated by native Codex wake.** The setter permits a
    /// real Codex spawn and schedules its native call. Automatic delivery
    /// still writes zero bytes to its PTY; Claude retains its nudge.
    ///
    /// Production edit that makes this fail: retain the setter's Codex
    /// refusal or route native automatic delivery through PTY input.
    @Test func theSchedulerUsesNativeCodexWithoutTerminalInput() async throws {
        let native = try await CodexPeerAutoDeliverFixture.make()
        defer { native.stop() }
        let fixture = native.base
        let dana = native.codex
        #expect(fixture.workspace.autoDeliverPeerMessagesIsOffered(paneID: dana.id))
        fixture.workspace.setAutoDeliverPeerMessages(paneID: dana.id, enabled: true)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: dana.id), "the setter permits Codex")
        _ = try fixture.queue(from: fixture.alice, to: dana, body: "codex waits")
        let request = try await native.dispatch()
        #expect(request.threadID == native.threadID)
        #expect(try fixture.bytes(dana).isEmpty)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: dana.id)
        #expect(try fixture.bytes(dana).isEmpty)

        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "claude nudged")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    // MARK: - RR15 (F12)

    /// **Row RR15.** A withheld CR leaves an unsent nudge; Bert then
    /// respawns (a new process, an empty input box) and completes a turn:
    /// release goes through, because the old generation's marks are absent.
    ///
    /// Production edit that makes this fail: key `unsentNudgeSetAt` and
    /// `nudgePendingSince` by pane only.
    @Test func anUnsentNudgeDoesNotSurviveARespawn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "withheld")
        #expect(release(fixture, fixture.bert) == .released)
        try fixture.raiseIdleNeedsYou(fixture.bert)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(release(fixture, fixture.bert) == .blocked(.nudgeUnsent), "premise: the nudge is unsent")

        let port = try fixture.port(fixture.bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        fixture.bert.restart()
        try fixture.deliver("Stop", from: fixture.bert, attempt: 2)
        #expect(release(fixture, fixture.bert) == .released)
    }
}
