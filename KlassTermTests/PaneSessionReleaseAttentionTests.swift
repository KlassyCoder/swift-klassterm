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

    /// A `.running` session, Claude by default (Amendment 1 adds `cli:`,
    /// additive). `generations` start outcomes are scripted so a test can
    /// respawn.
    private func makeRunningSession(cli: CLIKind = .claude, generations: Int = 1) throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = (1...generations).map { ChildStartOutcome.started(generation: $0, pid: pid_t($0), childFileDescriptor: Int32(4 + $0)) }
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: cli, locator: try Self.succeedingLocator())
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

    // MARK: - Amendment 1, batch B7: D9 on the session, the interrupt, S9, D11

    /// **Row AR3 (RA1, SPA1's second line).** A Claude turn p opened at t0
    /// with no event since: at t0+901 (901 >= 900) the release read is still
    /// `.working` (D9: staleness never opens it for Claude), while the rail
    /// reads `.idle` (the 900 s backstop is unchanged). Paired positive: at
    /// t0+899 both read `.working`.
    ///
    /// Production edit that makes this fail: the amendment's positive-control
    /// mutation, reading `isMainTurnWorking(at:)` in `releaseAttention(at:)`'s
    /// Claude branch instead of `unendedMainPromptID`; or let the rail read
    /// S8 / ignore staleness (the rail half).
    @Test func aLongClaudeTurnStaysWorkingForTheGateWhileTheRailReadsIdle() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "p", "premise: turn p opened at t0")
        #expect(session.releaseAttention(at: Fx.at(899)) == .working, "positive: a fresh turn does not close the release read")
        #expect(session.attention(at: Fx.at(899)) == .working, "positive: the rail does not read a fresh turn as working")

        #expect(session.releaseAttention(at: Fx.at(901)) == .working, "a Claude turn with no evidence of ending opened the release read at 901 s")
        #expect(session.attention(at: Fx.at(901)) == .idle, "the rail's 900 s backstop changed")
    }

    /// Amendment 2 (D12): the interrupt forms a Claude pane recognises, as
    /// literal bytes. Provenance: SwiftTerm 1.20.0 at `5d14406`
    /// (`KittyKeyboardEncoder.encodeCsiU`, modifier field = bits + 1, Ctrl 4,
    /// Caps Lock 64; see `InterruptKeystrokeTests`' header for the full
    /// derivation). The two legacy forms come first.
    nonisolated static let interruptForms: [[UInt8]] = [
        [0x1b],                                                             // legacy Esc
        [0x03],                                                             // legacy Ctrl-C
        [0x1b, 0x5b, 0x32, 0x37, 0x75],                                     // ESC[27u
        [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36, 0x35, 0x75],                   // ESC[27;65u
        [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x75],                         // ESC[99;5u
        [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x36, 0x39, 0x75],                   // ESC[99;69u
        [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x3b, 0x35, 0x75],       // ESC[99::105;5u
        [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x32, 0x36, 0x3b, 0x36, 0x39, 0x75], // ESC[99::126;69u
    ]

    /// Kitty Esc, `ESC [ 2 7 u` (SwiftTerm `encodeCsiU(overrideKeyCode: 27)`).
    nonisolated static let kittyEsc: [UInt8] = [0x1b, 0x5b, 0x32, 0x37, 0x75]

    /// **Row AR6 (RA8), parameterised by Amendment 2 as row AK2 (RK1).** AR4's
    /// state on a Claude session (UPS p@0, SessionStart@901, so p is dropped
    /// and recorded in S8): the release read is `.working`. A lone interrupt
    /// key in any D12 form clears S8, the release read is `.idle`, and, as
    /// with today's interrupt, nothing calls back. Renamed from
    /// `aLoneEscEndsAnUnendedStaleTurn` (it now covers Ctrl-C forms too);
    /// the legacy `[0x1b]` arm is the original test, unchanged. Before: Esc
    /// `0x1b` only. After: every D12 accept form.
    ///
    /// Production edit that makes this fail: leave `isInterruptKeystroke`
    /// matching one byte only (every kitty arm: S8 kept, red at the first
    /// `#expect`, value `UnendedStaleTurn(p, t0)`); leave
    /// `noteInterruptKeystroke`'s guard at `activePromptID != nil`; or leave
    /// S8 untouched in `interrupted()`.
    @Test(arguments: Self.interruptForms)
    func aLoneInterruptKeystrokeEndsAnUnendedStaleTurn(slice: [UInt8]) throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        session.applyHookEvent(HookEvent(hookEventName: "SessionStart"), at: Fx.at(901))
        try #require(session.attentionSignal.activePromptID == nil, "premise: the stored backstop dropped p at t0+901")
        try #require(session.attentionSignal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "premise: S8 recorded (p, t0)")
        #expect(session.releaseAttention(at: Fx.at(902)) == .working, "positive: S8 alone does not close the release read")

        let counter = installCounter(on: session)
        session.sendFromKeyboard(slice[...])
        #expect(session.attentionSignal.unendedStaleTurn == nil, "a lone interrupt key left the unended stale turn set")
        #expect(session.releaseAttention(at: Fx.at(902)) == .idle, "the release read stayed closed after a lone interrupt key")
        #expect(counter.value == 0, "the interrupt called back")
    }

    /// **Row AR7 (RA10, SPA3), guard: green on the stub by design.** A Codex
    /// turn t opened at t0: the release read is `.working` at t0+899 (paired
    /// positive) and `.idle` at t0+901 (Codex keeps the 900 s read). An event
    /// at t0+901 drops the turn and records no S8; the release read stays
    /// `.idle`.
    ///
    /// Production edit that makes this fail: apply the Claude branch of
    /// `releaseAttention(at:)` to every CLI (SPA3); or record S8 for Codex.
    @Test func aCodexTurnKeepsTheNineHundredSecondRead() throws {
        let (session, _) = try makeRunningSession(cli: .codex)
        session.applyHookEvent(Fx.ups("t"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "t", "premise: Codex turn t opened at t0")
        #expect(session.releaseAttention(at: Fx.at(899)) == .working, "positive: a fresh Codex turn does not close the release read")
        #expect(session.releaseAttention(at: Fx.at(901)) == .idle, "a stale Codex turn kept the release read closed")

        session.applyHookEvent(HookEvent(hookEventName: "SessionStart"), at: Fx.at(901))
        try #require(session.attentionSignal.activePromptID == nil, "premise: the Codex stored backstop dropped t")
        #expect(session.attentionSignal.unendedStaleTurn == nil, "a Codex stored drop recorded S8")
        #expect(session.releaseAttention(at: Fx.at(901)) == .idle, "a dropped Codex turn kept the release read closed")
    }

    /// **Row AR16 (RA9, S9 lifetime).** A human prompt h noted at t0+5 with
    /// no turn h open is stored as (h, t0+5); a respawn resets the slot.
    ///
    /// Production edit that makes this fail: omit the `pendingHumanPrompt`
    /// reset from `attemptSpawn()`; or (premise, red on the stub) never store
    /// the prompt in `noteHumanMainPromptSubmit`.
    @Test func aRespawnResetsThePendingHumanPrompt() throws {
        let (session, port) = try makeRunningSession(generations: 2)
        session.noteHumanMainPromptSubmit(promptID: "h", acceptedAt: Fx.at(5))
        try #require(session.pendingHumanPrompt == PaneSession.PendingHumanPrompt(promptID: "h", acceptedAt: Fx.at(5)), "premise: the human prompt h was stored at t0+5")

        port.simulateTermination(generation: 1, rawWaitStatus: 9)
        session.restart()
        try #require(session.state == .running, "fixture premise: the restart respawned")
        #expect(session.pendingHumanPrompt == nil, "the pending human prompt survived the respawn")
    }

    /// **Guard beside AR16 (step A4's `cli == .claude`), green on the stub by
    /// design.** A Codex session never stores a human prompt. The paired
    /// positive is AR16's Claude premise.
    ///
    /// Production edit that makes this fail: store the human prompt for any
    /// CLI in `noteHumanMainPromptSubmit`.
    @Test func aCodexSessionNeverStoresAHumanPrompt() throws {
        let (session, _) = try makeRunningSession(cli: .codex)
        session.noteHumanMainPromptSubmit(promptID: "h", acceptedAt: Fx.at(5))
        #expect(session.pendingHumanPrompt == nil, "a Codex session stored a human prompt")
    }

    /// AR17's arms. Each names the session state, the read time, the
    /// expected release read, and the expected cause literal.
    nonisolated enum CauseArm: String, Sendable, CaseIterable {
        case freshTurn, claudeStaleActive, claudeStaleRecorded, backgroundPrompts, mainTurnBeforeBackgroundPrompt, hold, open, needsYou, codexFreshTurn, codexStaleTurn

        var expectedCause: String? {
            switch self {
            // 5.9 - 0 = 5.9 s, floor 5.
            case .freshTurn: return "mainTurn age=5"
            // 901 - 0 = 901 s, the turn still stored but stale.
            case .claudeStaleActive: return "staleTurn age=901"
            // 905 - 0 = 905 s, measured from S8's setAt t0.
            case .claudeStaleRecorded: return "staleTurn age=905"
            // Entries a1@10 and b@20, read at 35: oldest 35 - 10 = 25, two entries.
            case .backgroundPrompts: return "backgroundPrompt age=25 entries=2"
            // Turn p@0 open, a1's raise at 2 pending, read at 7: the main turn is checked first, 7 - 0 = 7.
            case .mainTurnBeforeBackgroundPrompt: return "mainTurn age=7"
            // a1 stopped at 15, read at 18: 18 - 15 = 3.
            case .hold: return "taskNotificationHold age=3"
            case .open, .needsYou: return nil
            // Any CLI: Codex turn t@0, read at 5.
            case .codexFreshTurn: return "mainTurn age=5"
            // Codex at 901 reads idle (the 900 s read), so no cause.
            case .codexStaleTurn: return nil
            }
        }
    }

    /// **Row AR17 (D11).** `releaseWorkingCause(at:)` returns exactly one of
    /// the four literals, from the release read's first closing clause in
    /// `releaseAttention(at:)`'s order, with `age` floored, and `nil` whenever
    /// the release read is not `.working` (open, needs-you, a stale Codex
    /// turn). Each arm first requires the release read the cause describes.
    ///
    /// Production edit that makes this fail: return `nil` (the stub; the four
    /// working arms); check S1 before the main turn (the
    /// `mainTurnBeforeBackgroundPrompt` arm); round instead of floor (5.9);
    /// count every S1 entry or measure from the newest (`backgroundPrompts`);
    /// return a cause when the read is not `.working` (`open`, `needsYou`,
    /// `codexStaleTurn`); or call a stale Claude turn `mainTurn`.
    @Test(arguments: CauseArm.allCases)
    func theWorkingCauseNamesTheFirstClosingClause(arm: CauseArm) throws {
        let readAt: Date
        let expectedRead: PaneAttention
        let session: PaneSession
        switch arm {
        case .freshTurn:
            session = try makeRunningSession().session
            session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
            readAt = Fx.at(5.9)
            expectedRead = .working
        case .claudeStaleActive:
            session = try makeRunningSession().session
            session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
            readAt = Fx.at(901)
            expectedRead = .working
        case .claudeStaleRecorded:
            session = try makeRunningSession().session
            session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
            session.applyHookEvent(HookEvent(hookEventName: "SessionStart"), at: Fx.at(901))
            try #require(session.attentionSignal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "premise: S8 recorded (p, t0)")
            readAt = Fx.at(905)
            expectedRead = .working
        case .backgroundPrompts:
            session = try makeRunningSession().session
            session.applyHookEvent(Fx.ups("p1"), at: Fx.at(0))
            session.applyHookEvent(Fx.start(Self.a1), at: Fx.at(1))
            session.applyHookEvent(Fx.start(Fx.b), at: Fx.at(1.5))
            session.applyHookEvent(Fx.stop("p1", [Fx.run(Self.a1), Fx.run(Fx.b)]), at: Fx.at(2))
            session.applyHookEvent(Self.agentPermission(Self.a1), at: Fx.at(10))
            session.applyHookEvent(Self.agentPermission(Fx.b), at: Fx.at(20))
            session.dischargeAttention(reason: .selected)
            try #require(session.attentionSignal.pendingBackgroundPrompts == [Self.a1: Fx.at(10), Fx.b: Fx.at(20)], "premise: two keyed entries at t0+10 and t0+20")
            readAt = Fx.at(35)
            expectedRead = .working
        case .mainTurnBeforeBackgroundPrompt:
            session = try makeRunningSession().session
            session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
            session.applyHookEvent(Fx.start(Self.a1), at: Fx.at(1))
            session.applyHookEvent(Self.agentPermission(Self.a1), at: Fx.at(2))
            session.dischargeAttention(reason: .selected)
            try #require(session.attentionSignal.pendingBackgroundPrompts[Self.a1] == Fx.at(2), "premise: a1's raise is pending inside the open turn")
            try #require(session.attentionSignal.activePromptID == "p", "premise: turn p is open")
            readAt = Fx.at(7)
            expectedRead = .working
        case .hold:
            session = try makeRunningSession().session
            try endTurnWithA1Running(session)
            session.applyHookEvent(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: Fx.at(15))
            try #require(session.attentionSignal.lastBackgroundAgentStopAt == Fx.at(15), "premise: a1's stop set the hold at t0+15")
            try #require(session.attentionSignal.pendingBackgroundPrompts.isEmpty, "premise: no background prompt is pending")
            readAt = Fx.at(18)
            expectedRead = .working
        case .open:
            session = try makeRunningSession().session
            readAt = Fx.at(5)
            expectedRead = .idle
        case .needsYou:
            session = try makeRunningSession().session
            session.applyHookEvent(Self.permissionNotification(), at: Fx.at(0))
            readAt = Fx.at(5)
            expectedRead = .needsYou
        case .codexFreshTurn:
            session = try makeRunningSession(cli: .codex).session
            session.applyHookEvent(Fx.ups("t"), at: Fx.at(0))
            readAt = Fx.at(5)
            expectedRead = .working
        case .codexStaleTurn:
            session = try makeRunningSession(cli: .codex).session
            session.applyHookEvent(Fx.ups("t"), at: Fx.at(0))
            readAt = Fx.at(901)
            expectedRead = .idle
        }
        try #require(session.releaseAttention(at: readAt) == expectedRead, "premise: the release read is not the state the cause describes")
        #expect(session.releaseWorkingCause(at: readAt) == arm.expectedCause, "the working cause is wrong")
    }

    // MARK: - Amendment 2, batch B11: D12 on the session (AK3, AK5), D13 (AE1-AE7)

    /// **Row AK3 (RK1).** A fresh Claude turn p (UPS at t0) and a kitty Esc
    /// `ESC[27u`: the turn is cleared, the rail and the release read are both
    /// `.idle` at t0+5. Premise: the rail read `.working` at t0+5 before the
    /// key.
    ///
    /// Production edit that makes this fail: leave `isInterruptKeystroke`
    /// matching one byte only (red at the first `#expect`, value `"p"`).
    @Test func aKittyEscEndsAFreshClaudeTurn() throws {
        let (session, _) = try makeRunningSession()
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "p", "premise: turn p is open")
        try #require(session.attention(at: Fx.at(5)) == .working, "premise: the rail reads the fresh turn as working")

        session.sendFromKeyboard(Self.kittyEsc[...])
        #expect(session.attentionSignal.activePromptID == nil, "a kitty Esc did not end the Claude turn")
        #expect(session.attention(at: Fx.at(5)) == .idle, "the rail still reads working after a kitty Esc")
        #expect(session.releaseAttention(at: Fx.at(5)) == .idle, "the release read still reads working after a kitty Esc")
    }

    /// **Row AK5 (RK4), guard: green at the stub by design.** A Codex turn p
    /// (UPS at t0) is unchanged by every D12 form: `activePromptID` stays p
    /// and the rail reads `.working` at t0+5. The paired positive is AK3 (the
    /// same key ends a Claude turn).
    ///
    /// Production edit that makes this fail: drop the `cli == .claude` guard
    /// from `noteInterruptKeystroke`.
    @Test(arguments: Self.interruptForms)
    func aCodexTurnIgnoresEveryInterruptForm(slice: [UInt8]) throws {
        let (session, _) = try makeRunningSession(cli: .codex)
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.attentionSignal.activePromptID == "p", "premise: Codex turn p is open")

        session.sendFromKeyboard(slice[...])
        #expect(session.attentionSignal.activePromptID == "p", "an interrupt key ended a Codex turn")
        #expect(session.attention(at: Fx.at(5)) == .working, "an interrupt key moved a Codex pane's rail")
    }

    /// A `/hook` `Notification`. `idle_prompt` by default, which is in
    /// `nonRaisingNotificationTypes`, so it never raises needs-you.
    static func idlePrompt(sessionID: UUID?, agentID: String? = nil, type: String = "idle_prompt") -> HookEvent {
        HookEvent(hookEventName: "Notification", sessionID: sessionID, agentID: agentID, notificationType: type, message: "Claude is waiting for your input")
    }

    /// The shared "ignored" expectation for AE3's under-skew arm and AE4-AE7:
    /// the gate-ended ring is still empty, the release read is still
    /// `.working` at `readAt`, and nothing called back. Then the paired
    /// positive: a main `/hook` `Stop` for `promptID` at `stopAt` is busy to
    /// open and calls back exactly once, which proves the turn was open and
    /// the counter wired.
    private func expectIgnoredThenStopCountsOne(_ session: PaneSession, _ counter: Counter, promptID: String, readAt: Date, stopAt: Date) {
        #expect(session.deliverStoppedPromptIDs.isEmpty, "the notification put an id into the gate-ended ring")
        #expect(session.releaseAttention(at: readAt) == .working, "the notification opened the release read")
        #expect(counter.value == 0, "the notification called back")
        session.applyHookEvent(Fx.stop(promptID, []), at: stopAt)
        #expect(counter.value == 1, "positive: the main Stop did not call back once (the turn was not open, or the counter is not wired)")
    }

    /// **Row AE1 (RK6, SPB7).** A Claude turn p (UPS at t0) and a main
    /// `idle_prompt` carrying the pane's own session id at t0+70 (70 >= 10):
    /// p enters the gate-ended ring, the release read at t0+71 is `.idle`, the
    /// rail still reads `.working` (gate only), the signal keeps p, and the
    /// busy-to-open change calls back once.
    ///
    /// Production edit that makes this fail: leave `idlePromptEndedTurnID`
    /// returning nil, or never call it from `applyHookEvent(_:at:)` (the
    /// stub: red at the ring, value `[]`); append outside
    /// `assignAttentionSignal`'s before and after reads (SPB7: counter 0); or
    /// clear the signal's turn (the rail moves).
    @Test func aMainIdlePromptEndsTheOpenTurnForTheGateOnly() throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.releaseAttention(at: Fx.at(70)) == .working, "premise: turn p closes the release read before the notification")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(70))
        #expect(session.deliverStoppedPromptIDs == ["p"], "the idle_prompt did not put p into the gate-ended ring")
        #expect(session.releaseAttention(at: Fx.at(71)) == .idle, "the idle_prompt did not open the release read")
        #expect(session.attention(at: Fx.at(71)) == .working, "the idle_prompt moved the rail")
        #expect(session.attentionSignal.activePromptID == "p", "the idle_prompt ended the signal's main turn")
        #expect(counter.value == 1, "the idle_prompt's busy-to-open change did not call back once")
    }

    /// **Row AE2 (RK6).** UPS p at t0, `SessionStart` at t0+901 (the stored
    /// backstop drops p into S8), then the main `idle_prompt` at t0+961
    /// (961 - 0 >= 10): the S8 turn p enters the ring, the release read at
    /// t0+962 is `.idle`, and it calls back once.
    ///
    /// Production edit that makes this fail: read only `activePromptID`
    /// instead of `unendedMainPromptID` in `idlePromptEndedTurnID` (S8 is
    /// missed); or measure from `activePromptSetAt` instead of
    /// `openMainTurnSetAt`; or the stub (red at the ring, value `[]`).
    @Test func aMainIdlePromptEndsAnUnendedStaleTurnForTheGate() throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        session.applyHookEvent(HookEvent(hookEventName: "SessionStart"), at: Fx.at(901))
        try #require(session.attentionSignal.activePromptID == nil, "premise: the stored backstop dropped p at t0+901")
        try #require(session.attentionSignal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "premise: S8 recorded (p, t0)")
        try #require(session.releaseAttention(at: Fx.at(961)) == .working, "premise: S8 closes the release read before the notification")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(961))
        #expect(session.deliverStoppedPromptIDs == ["p"], "the idle_prompt did not put the S8 turn into the gate-ended ring")
        #expect(session.releaseAttention(at: Fx.at(962)) == .idle, "the idle_prompt did not open the release read over S8")
        #expect(counter.value == 1, "the idle_prompt's busy-to-open change did not call back once")
    }

    /// AE3's arms: received 9.999 s after `setAt` (under the 10 s skew) or
    /// exactly 10.0 s after it.
    nonisolated enum SkewArm: String, Sendable, CaseIterable {
        case justUnder, atSkew

        var offset: TimeInterval {
            switch self {
            case .justUnder: return 9.999
            case .atSkew: return 10.0
            }
        }
    }

    /// **Row AE3 (RK8, SPB4).** UPS p at t0. An `idle_prompt` at t0+9.999
    /// (9.999 < 10) is ignored (with the `Stop` positive); one at t0+10.0
    /// (10.0 >= 10, inclusive) ends p for the gate and calls back once. Each
    /// arm is its own session.
    ///
    /// Production edit that makes this fail: drop the skew (SPB4: the
    /// `justUnder` arm ends p); compare with `>` instead of `>=` (the
    /// `atSkew` arm stays open); or the stub (red on the `atSkew` arm at the
    /// ring, value `[]`; `justUnder` green).
    @Test(arguments: SkewArm.allCases)
    func theIdlePromptHonoursTheTenSecondSkew(arm: SkewArm) throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.attentionSignal.openMainTurnSetAt == Fx.at(0), "premise: turn p's setAt is t0")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(arm.offset))
        switch arm {
        case .justUnder:
            expectIgnoredThenStopCountsOne(session, counter, promptID: "p", readAt: Fx.at(11), stopAt: Fx.at(12))
        case .atSkew:
            #expect(session.deliverStoppedPromptIDs == ["p"], "an idle_prompt exactly 10 s after setAt did not end the turn")
            #expect(session.releaseAttention(at: Fx.at(11)) == .idle, "an idle_prompt exactly 10 s after setAt did not open the release read")
            #expect(counter.value == 1, "an idle_prompt exactly 10 s after setAt did not call back once")
        }
    }

    /// AE4's arms: each changes one input from AE1's ending shape.
    nonisolated enum IgnoredNotificationArm: String, Sendable, CaseIterable {
        case agentID, nilSessionID, otherSessionID, codex, agentCompleted, authSuccess
    }

    /// **Row AE4 (RK9, SPB5), guard: green at the stub by design.** UPS p at
    /// t0, then at t0+70 a `Notification` that differs from AE1's in one
    /// input: an agent id; a nil session id; another session id; a Codex
    /// pane (with its own session id); or a non-raising type other than
    /// `idle_prompt` (`agent_completed`, `auth_success`). Each is ignored:
    /// ring empty, release read `.working`, no callback; then the `Stop`
    /// positive. The paired ending positive is AE1.
    ///
    /// Production edit that makes this fail: drop the agent-id check;
    /// accept a nil or mismatched session id (SPB5); drop the
    /// `kind == .claude` check; or match any non-raising notification type.
    @Test(arguments: IgnoredNotificationArm.allCases)
    func anIdlePromptThatIsNotMainSessionEvidenceIsIgnored(arm: IgnoredNotificationArm) throws {
        let (session, _) = try makeRunningSession(cli: arm == .codex ? .codex : .claude)
        if arm == .codex {
            _ = session.noteDiscoveredSessionID(UUID())
        }
        let sid = try #require(session.claudeSessionID, "premise: the pane has a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        try #require(session.releaseAttention(at: Fx.at(70)) == .working, "premise: turn p closes the release read before the notification")
        let counter = installCounter(on: session)

        let event: HookEvent
        switch arm {
        case .agentID: event = Self.idlePrompt(sessionID: sid, agentID: Self.a1)
        case .nilSessionID: event = Self.idlePrompt(sessionID: nil)
        case .otherSessionID:
            let other = UUID()
            try #require(other != sid, "premise: the other session id differs from the pane's")
            event = Self.idlePrompt(sessionID: other)
        case .codex: event = Self.idlePrompt(sessionID: sid)
        case .agentCompleted: event = Self.idlePrompt(sessionID: sid, type: "agent_completed")
        case .authSuccess: event = Self.idlePrompt(sessionID: sid, type: "auth_success")
        }
        session.applyHookEvent(event, at: Fx.at(70))
        expectIgnoredThenStopCountsOne(session, counter, promptID: "p", readAt: Fx.at(71), stopAt: Fx.at(80))
    }

    /// **Row AE5 (RK10), guard: green at the stub by design.** UPS p at t0,
    /// `/hook` `Stop` p at t0+5 (no open turn), then the main `idle_prompt`
    /// at t0+70: the ring stays empty and nothing calls back. Paired
    /// positive: a new turn q (UPS t0+80, `Stop` t0+85) calls back once.
    ///
    /// Production edit that makes this fail: end the last stopped or last
    /// seen prompt id when no turn is open (anything but
    /// `unendedMainPromptID`); call back on evidence with no open turn.
    @Test func anIdlePromptWithNoOpenTurnIsIgnored() throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(0))
        session.applyHookEvent(Fx.stop("p", []), at: Fx.at(5))
        try #require(session.attentionSignal.unendedMainPromptID == nil, "premise: no main turn is open")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(70))
        #expect(session.deliverStoppedPromptIDs.isEmpty, "an idle_prompt with no open turn put an id into the ring")
        #expect(counter.value == 0, "an idle_prompt with no open turn called back")

        session.applyHookEvent(Fx.ups("q"), at: Fx.at(80))
        session.applyHookEvent(Fx.stop("q", []), at: Fx.at(85))
        #expect(counter.value == 1, "positive: turn q's Stop did not call back once")
    }

    /// **Row AE6 (RK8), guard: green at the stub by design.** Turn p0 ends
    /// (UPS t0, `Stop` t0+5); turn q opens at t0+100; a late `idle_prompt`
    /// (generated before q's submit) arrives at t0+103 (103 - 100 = 3 < 10):
    /// q is not ended and still reads `.working` on both reads. Then the
    /// `Stop` positive.
    ///
    /// Production edit that makes this fail: drop the skew (SPB4); or
    /// measure from the previous turn's setAt.
    @Test func aLateIdlePromptDoesNotEndTheNextTurn() throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p0"), at: Fx.at(0))
        session.applyHookEvent(Fx.stop("p0", []), at: Fx.at(5))
        session.applyHookEvent(Fx.ups("q"), at: Fx.at(100))
        try #require(session.attentionSignal.activePromptID == "q", "premise: turn q opened at t0+100")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(103))
        #expect(session.attention(at: Fx.at(104)) == .working, "a late idle_prompt moved the rail")
        expectIgnoredThenStopCountsOne(session, counter, promptID: "q", readAt: Fx.at(104), stopAt: Fx.at(110))
    }

    /// **Row AE7 (RK11), guard: green at the stub by design.** UPS p at
    /// t0+100, then an `idle_prompt` received at t0 (a clock step back:
    /// elapsed 0 - 100 = -100 s): p is not ended. Then the `Stop` positive.
    ///
    /// Production edit that makes this fail: compare the absolute elapsed
    /// time (`abs(...) >= 10`); or drop the skew.
    @Test func anIdlePromptReceivedBeforeTheTurnStartedIsIgnored() throws {
        let (session, _) = try makeRunningSession()
        let sid = try #require(session.claudeSessionID, "premise: the Claude spawn minted a main session id")
        session.applyHookEvent(Fx.ups("p"), at: Fx.at(100))
        try #require(session.attentionSignal.openMainTurnSetAt == Fx.at(100), "premise: turn p's setAt is t0+100")
        let counter = installCounter(on: session)

        session.applyHookEvent(Self.idlePrompt(sessionID: sid), at: Fx.at(0))
        expectIgnoredThenStopCountsOne(session, counter, promptID: "p", readAt: Fx.at(101), stopAt: Fx.at(110))
    }
}
