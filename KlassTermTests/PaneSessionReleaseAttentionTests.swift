import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Idle Reconcile Delivery (plan 2026-12-22), batch B2: the session half of
/// the release gate's new attention input. The subjects are
/// `PaneSession.releaseAttention(at:)` (D1), the `/deliver` `Stop` evidence
/// ring `deliverStoppedPromptIDs` / `noteMainDeliverStop(promptID:)` (D2,
/// S3), the respawn reset, and the busy-to-open callback
/// `onReleaseAttentionOpened` (S4). Sessions run against
/// `FakeChildProcessPort` in the `BackgroundAgentAttentionSessionTests`
/// shape; nothing sleeps.
///
/// **Clock.** Every hook event goes through `applyHookEvent(_:at:)` on
/// `BackgroundAgentFixture.t0` plus a literal offset, and every read uses
/// the same clock, so the hold and the skew read one clock (plan's fixture
/// rule). Expected attention values are literals; the rail read
/// `attention(at:)` is asserted beside the release read where the plan says
/// the rail is unchanged.
///
/// **Callback counts.** Each counting test installs the callback after its
/// setup, so only the row's own events are counted, and pairs every
/// zero-count assertion with a transition that must count one.
@MainActor
@Suite("Pane session: release attention")
struct PaneSessionReleaseAttentionTests {
    typealias Fx = BackgroundAgentFixture

    static let a1 = Fx.a

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.release-attention-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A `.running` Claude session. `generations` start outcomes are
    /// scripted so a test can respawn.
    private func makeRunningSession(generations: Int = 1) throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = (1...generations).map { ChildStartOutcome.started(generation: $0, pid: pid_t($0), childFileDescriptor: Int32(4 + $0)) }
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: .claude, locator: try Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "fixture premise: the session did not reach .running")
        return (session, fake)
    }

    /// UPS(p1)@0, S(a1)@1, stop(p1, [run(a1)])@2 on `/hook`: the main turn
    /// ended while a1 runs.
    private func endTurnWithA1Running(_ session: PaneSession) throws {
        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        session.applyHookEvent(Fx.start(Self.a1), at: Fx.at(1))
        session.applyHookEvent(Fx.stop("p1", [Fx.run(Self.a1)]), at: Fx.at(2))
        try #require(session.attentionSignal.activePromptID == nil, "premise: the main turn p1 ended")
        try #require(session.attentionSignal.agents[Self.a1]?.isRunning == true, "premise: a1 is tracked running")
    }

    /// An agent's own `PermissionRequest`, carrying its `agent_id`.
    static func agentPermission(_ agentID: String) -> HookEvent {
        HookEvent(hookEventName: "PermissionRequest", promptID: "p1", agentID: agentID, toolName: "Bash")
    }

    /// A raising `Notification` with no agent id and no `prompt_id`, so it
    /// cannot open a main turn.
    static func permissionNotification() -> HookEvent {
        HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "Claude needs your permission to use Bash")
    }

    /// A counter the callback increments. A class so the closure can
    /// capture it.
    final class Counter {
        var value = 0
    }

    private func installCounter(on session: PaneSession) -> Counter {
        let counter = Counter()
        session.onReleaseAttentionOpened = { counter.value += 1 }
        return counter
    }

    // MARK: - IR3: the main turn decides, a running agent alone does not

    /// **Row IR3, with its D1 permit.** Main turn p1 open with a1 running:
    /// the release read is `.working`, which the gate classifies
    /// `.busy(.working)`. Once p1's `/hook` `Stop` ends the turn while a1
    /// keeps running, the release read is `.idle` (no Done: an agent still
    /// runs), the gate class is `.atInputPrompt`, and the rail read stays
    /// `.working`.
    ///
    /// Production edit that makes this fail: read `isWorking(at:)` instead
    /// of `isMainTurnWorking(at:)` in `releaseAttention(at:)` (the plan's
    /// positive-control mutation, the field symptom); or make
    /// `attention(at:)` itself read the main turn only (the rail half).
    @Test func aRunningAgentAloneDoesNotCloseTheReleaseRead() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        session.applyHookEvent(Fx.start(Self.a1), at: Fx.at(1))
        #expect(session.releaseAttention(at: Fx.at(1)) == .working, "an open main turn does not close the release read")
        #expect(PeerReleaseGate.classify(session.releaseAttention(at: Fx.at(1))) == .busy(.working))

        session.applyHookEvent(Fx.stop("p1", [Fx.run(Self.a1)]), at: Fx.at(2))
        try #require(session.attentionSignal.agents[Self.a1]?.isRunning == true, "premise: a1 still runs after the main Stop")
        #expect(session.releaseAttention(at: Fx.at(2)) == .idle, "a running background agent alone closes the release read")
        #expect(PeerReleaseGate.classify(session.releaseAttention(at: Fx.at(2))) == .atInputPrompt)
        #expect(session.attention(at: Fx.at(2)) == .working, "the rail stopped reading a running agent as working")
    }

    // MARK: - IR6: the session half of the agent stop and the hold

    /// **Row IR6, the session half (with IR4's visit).** a1's permission
    /// raise at t0+10 reads `.needsYou`; after a visit the pending prompt
    /// keeps the release read `.working` while the rail also reads
    /// `.working` (a1 runs). a1's `SubagentStop` at t0+15 clears the prompt
    /// and starts the hold: the release read is `.working` at t0+15 and
    /// t0+24.999 (9.999 s) and `.done` at t0+25 (10.0 s; the last agent's
    /// stop set Done at t0+15), while the rail reads `.done` from t0+15.
    ///
    /// Production edit that makes this fail: omit the hold clause
    /// (`isAwaitingTaskNotification(at:)`) from `releaseAttention(at:)`
    /// (SP3b); omit the pending-prompt clause (SP2); or return `.idle`
    /// instead of `.done` once the hold ends.
    @Test func theAgentStopHoldsTheReleaseReadForTenSeconds() throws {
        let (session, _) = try makeRunningSession()
        try endTurnWithA1Running(session)
        session.applyHookEvent(Self.agentPermission(Self.a1), at: Fx.at(10))
        #expect(session.releaseAttention(at: Fx.at(10)) == .needsYou, "an agent's permission raise does not close the release read")

        session.dischargeAttention(reason: .selected)
        try #require(session.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        #expect(session.releaseAttention(at: Fx.at(11)) == .working, "a visit opened the release read over a pending agent prompt")
        #expect(session.attentionSignal.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "the raise recorded no pending prompt")

        session.applyHookEvent(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: Fx.at(15))
        try #require(session.attentionSignal.doneSince == Fx.at(15), "premise: the last agent's stop set Done")
        #expect(session.attention(at: Fx.at(15)) == .done, "the rail does not read Done after the last agent's stop")
        #expect(session.releaseAttention(at: Fx.at(15)) == .working, "the release read opened at the agent's stop (no hold)")
        #expect(session.releaseAttention(at: Fx.at(24.999)) == .working, "the hold ended before 10 s")
        #expect(session.releaseAttention(at: Fx.at(25)) == .done, "the release read is not Done once the hold ends")
    }

    // MARK: - IR12: respawn

    /// **Row IR12.** With a pending agent prompt (a1 raised at t0+10) and a
    /// hold (agent b stopped at t0+12) both set, a respawn resets both and
    /// the release read is `.idle` in the new generation.
    ///
    /// Production edit that makes this fail: keep S1 or S2 outside the
    /// signal (so the `attentionSignal = PaneAttentionSignal()` reset at the
    /// top of `attemptSpawn()` misses them); or (premises) never set them.
    @Test func aRespawnResetsPendingPromptsAndTheHold() throws {
        let (session, port) = try makeRunningSession(generations: 2)
        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        session.applyHookEvent(Fx.start(Self.a1), at: Fx.at(1))
        session.applyHookEvent(Fx.start(Fx.b), at: Fx.at(1.5))
        session.applyHookEvent(Fx.stop("p1", [Fx.run(Self.a1), Fx.run(Fx.b)]), at: Fx.at(2))
        session.applyHookEvent(Self.agentPermission(Self.a1), at: Fx.at(10))
        session.applyHookEvent(Fx.agentStop(Fx.b, [Fx.run(Self.a1), Fx.run(Fx.b)]), at: Fx.at(12))
        #expect(session.attentionSignal.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: a1's raise recorded a pending prompt")
        #expect(session.attentionSignal.lastBackgroundAgentStopAt == Fx.at(12), "positive: b's stop set the hold")

        port.simulateTermination(generation: 1, rawWaitStatus: 9)
        session.restart()
        try #require(session.state == .running, "fixture premise: the restart respawned")
        #expect(session.attentionSignal.pendingBackgroundPrompts.isEmpty, "a pending background prompt survived the respawn")
        #expect(session.attentionSignal.lastBackgroundAgentStopAt == nil, "the hold survived the respawn")
        #expect(session.releaseAttention(at: Fx.at(12)) == .idle, "the release read is not idle after the respawn")
    }

    // MARK: - IR20, IR22: /deliver Stop evidence matched by id

    /// **Row IR20, SP3.** With main turn q open on `/hook`, a `/deliver`
    /// `Stop` for a different id p leaves the release read `.working`.
    /// Permit: a `/deliver` `Stop` for q itself ends q for the gate only:
    /// the release read is `.idle` (no `/hook` Stop, so no Done) while the
    /// rail still reads `.working` (D2: attention comes only from `/hook`).
    ///
    /// Production edit that makes this fail: match the ring on any
    /// `/deliver` Stop, ignoring the id (SP3's named falsifier); or never
    /// consult the ring (permit); or let the ring move `attention(at:)`.
    @Test func aDeliverStopEndsTheMainTurnForTheGateOnlyWhenItsIdMatches() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("q"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "q", "premise: main turn q is open")

        session.noteMainDeliverStop(promptID: "p")
        #expect(session.releaseAttention(at: Fx.at(1)) == .working, "a /deliver Stop for another id ended the active turn for the gate")

        session.noteMainDeliverStop(promptID: "q")
        #expect(session.deliverStoppedPromptIDs == ["p", "q"], "the ring does not hold both ids in arrival order")
        #expect(session.releaseAttention(at: Fx.at(1)) == .idle, "a /deliver Stop for the active turn did not end it for the gate")
        #expect(session.attention(at: Fx.at(1)) == .working, "a /deliver Stop moved the rail")
        #expect(session.attentionSignal.activePromptID == "q", "a /deliver Stop ended the signal's main turn")
    }

    /// **Row IR22, range guard.** The active turn p0's `/deliver` Stop is
    /// noted first (release read `.idle`), then eight more distinct ids
    /// d1...d8. Nine entries in a ring of `deliverStoppedPromptIDsCapacity`
    /// 8 evict p0, so the release read falls back to `/hook` attention,
    /// `.working` (the safe direction). A nil id records nothing.
    ///
    /// Production edit that makes this fail: grow the ring unbounded (p0
    /// then still opens the read); evict the newest; or record a nil id.
    @Test func theNinthDeliverStopEvictsTheOldestId() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p0"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "p0", "premise: main turn p0 is open")

        session.noteMainDeliverStop(promptID: "p0")
        #expect(session.releaseAttention(at: Fx.at(1)) == .idle, "positive: the active turn's /deliver Stop opens the read")

        session.noteMainDeliverStop(promptID: nil)
        for index in 1...8 {
            session.noteMainDeliverStop(promptID: "d\(index)")
        }
        #expect(session.deliverStoppedPromptIDs == ["d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8"], "the ring after nine ids is not the newest eight")
        #expect(session.releaseAttention(at: Fx.at(1)) == .working, "an evicted /deliver Stop id still opens the read")
    }

    // MARK: - IR23, IR23b: the ring's lifetime

    /// **Row IR23.** A respawn empties the ring. Behavioural half: the new
    /// generation's turn reusing the id p1 reads `.working`.
    ///
    /// Production edit that makes this fail: omit the ring reset from
    /// `attemptSpawn()`; or (premise) never record an id.
    @Test func aRespawnEmptiesTheDeliverStopRing() throws {
        let (session, port) = try makeRunningSession(generations: 2)
        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        session.noteMainDeliverStop(promptID: "p1")
        #expect(session.deliverStoppedPromptIDs == ["p1"], "positive: the /deliver Stop id was recorded")

        port.simulateTermination(generation: 1, rawWaitStatus: 9)
        session.restart()
        try #require(session.state == .running, "fixture premise: the restart respawned")
        #expect(session.deliverStoppedPromptIDs.isEmpty, "the /deliver Stop ring survived the respawn")

        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(5))
        try #require(session.attentionSignal.activePromptID == "p1", "premise: the new generation's turn p1 is open")
        #expect(session.releaseAttention(at: Fx.at(5)) == .working, "an old generation's /deliver Stop id ended the new generation's turn")
    }

    /// **Row IR23b.** A `/clear` (a `SessionStart` with `source: "clear"`
    /// and a new session id, the signal-level shape) after turn p's
    /// `/deliver` Stop: the next turn r reads `.working`, because the ring
    /// matches by prompt id, not session id. Positive: p's own entry opened
    /// the read before the clear.
    ///
    /// Production edit that makes this fail: match the ring on anything
    /// broader than the active prompt id (for example "any entry recorded
    /// since the last session change"); or (positive) never consult it.
    @Test func ringEntriesFromAnOldConversationDoNotEndANewTurn() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        session.noteMainDeliverStop(promptID: "p")
        #expect(session.releaseAttention(at: Fx.at(1)) == .idle, "positive: p's /deliver Stop opens the read")

        let clear = HookEvent(hookEventName: "SessionStart", sessionID: UUID(), source: "clear")
        session.applyHookEvent(clear, at: Fx.at(2))
        session.applyHookEvent(Fx.ups("r"), at: Fx.at(3))
        try #require(session.attentionSignal.activePromptID == "r", "premise: the new conversation's turn r is open")
        #expect(session.releaseAttention(at: Fx.at(3)) == .working, "an old conversation's /deliver Stop ended the new turn r")
    }

    // MARK: - IR32, IR33, IR34: the busy-to-open callback

    /// **Row IR32, cost (SP5).** Arm A: with the release read already open
    /// (main idle, a1 running), 50 agent `PreToolUse` events at t0+3...t0+101
    /// (every 2 s, so one crosses the 60 s refresh and changes the signal)
    /// call back 0 times. Arm B: 50 main `PreToolUse` events inside open
    /// turn p1 (busy to busy) call back 0 times; then p1's `/hook` `Stop`
    /// (busy to open) calls back exactly once.
    ///
    /// Production edit that makes this fail: call the callback on every
    /// routed event or every signal change instead of only on a busy-to-open
    /// change; or (positive) never call it.
    @Test func hookFloodsThatDoNotOpenTheReadNeverCallBack() throws {
        let (openSession, _) = try makeRunningSession()
        try endTurnWithA1Running(openSession)
        #expect(openSession.releaseAttention(at: Fx.at(2)) == .idle, "positive: the release read is open with only a1 running")
        let openCounter = installCounter(on: openSession)
        let before = openSession.attentionSignal
        for index in 0..<50 {
            openSession.applyHookEvent(Fx.tool(Self.a1), at: Fx.at(3 + 2 * TimeInterval(index)))
        }
        try #require(openSession.attentionSignal != before, "premise: the flood changed the signal at least once (the 60 s refresh)")
        #expect(openCounter.value == 0, "agent PreToolUse events on an open read called back")

        let (busySession, _) = try makeRunningSession()
        busySession.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        let busyCounter = installCounter(on: busySession)
        for index in 0..<50 {
            busySession.applyHookEvent(HookEvent(hookEventName: "PreToolUse", promptID: "p1", toolName: "Bash"), at: Fx.at(1 + TimeInterval(index)))
        }
        try #require(busySession.attentionSignal.activePromptID == "p1", "premise: turn p1 is still open")
        #expect(busyCounter.value == 0, "main PreToolUse events in an open turn called back")

        busySession.applyHookEvent(Fx.stop("p1", []), at: Fx.at(60))
        #expect(busyCounter.value == 1, "positive: the main Stop (busy to open) did not call back exactly once")
    }

    /// **Row IR33.** From idle: UPS(p1)@0 is open to busy (0), stop(p1)@5
    /// is busy to open (1), UPS(p2)@6 is open to busy (still 1).
    ///
    /// Production edit that makes this fail: call back on any class change
    /// (open to busy too); or never call back.
    @Test func onlyABusyToOpenChangeCallsBack() throws {
        let (session, _) = try makeRunningSession()
        let counter = installCounter(on: session)

        session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        #expect(counter.value == 0, "open to busy called back")

        session.applyHookEvent(Fx.stop("p1", []), at: Fx.at(5))
        #expect(counter.value == 1, "busy to open did not call back exactly once")

        session.applyHookEvent(Fx.ups("p2"), at: Fx.at(6))
        #expect(counter.value == 1, "open to busy after an open called back")
    }

    /// **Row IR34.** A visit on an idle pane (discharge changes nothing)
    /// calls back 0 times, and so does a visit that clears only Done (the
    /// signal changes, open to open). Positive: a visit that discharges an
    /// idle pane's needs-you (busy to open) calls back exactly once.
    ///
    /// Production edit that makes this fail: call back unconditionally from
    /// `dischargeAttention(reason:)`, or on the Done-only change; or
    /// (positive) compute the transition in `applyHookEvent` only.
    @Test func aVisitCallsBackOnlyWhenItOpensTheRead() throws {
        let (session, _) = try makeRunningSession()
        let counter = installCounter(on: session)
        session.dischargeAttention(reason: .selected)
        #expect(counter.value == 0, "a visit on an idle pane called back")

        let (doneSession, _) = try makeRunningSession()
        doneSession.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
        doneSession.applyHookEvent(Fx.stop("p1", []), at: Fx.at(1))
        try #require(doneSession.attentionSignal.doneSince != nil, "premise: the pane is Done")
        let doneCounter = installCounter(on: doneSession)
        doneSession.dischargeAttention(reason: .selected)
        try #require(doneSession.attentionSignal.doneSince == nil, "premise: the visit cleared Done")
        #expect(doneCounter.value == 0, "a Done-only visit called back")

        let (raisedSession, _) = try makeRunningSession()
        raisedSession.applyHookEvent(Self.permissionNotification(), at: Date())
        try #require(raisedSession.attentionSignal.needsYouSince != nil, "premise: the Notification raised needs-you")
        try #require(raisedSession.attentionSignal.activePromptID == nil, "premise: no main turn is open")
        let raisedCounter = installCounter(on: raisedSession)
        raisedSession.dischargeAttention(reason: .selected)
        #expect(raisedCounter.value == 1, "positive: a visit that opened the read did not call back exactly once")
    }
}
