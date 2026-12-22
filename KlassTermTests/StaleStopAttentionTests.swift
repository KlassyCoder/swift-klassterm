import Foundation
import Testing
@testable import KlassTerm

/// Delivery Input Safety, batch B2 (plan rows DO1-DO15, DO17, DO23, review
/// row O): a main `Stop`/`StopFailure` (no `agent_id`) whose prompt id is
/// non-nil, differs from the active id, and is a known older id (in
/// `stoppedPromptIDs` or `startedPromptIDs`) is stale: it changes no
/// main-turn state, Done or agent map, and records its id stopped (D4,
/// SP6). A nil or never-seen id still ends the turn (SP7, liveness).
///
/// Reducer rows build the reorder purely by call order on
/// `PaneAttentionSignal().applying(_:kind:at:)` with explicit instants
/// `t0 + n` seconds, so no real clock is read. Expected ids are literals.
/// The workspace row (DO15) drives `PeerReleaseFixture` synchronously:
/// `/hook` events through `PaneSession.applyHookEvent`, `/deliver` through
/// the closure the workspace wired, the scheduled wake through
/// `performScheduledAutoDeliverForTesting`.
@MainActor
@Suite("Stale Stop: a delayed or duplicate main Stop does not end a newer turn")
struct StaleStopAttentionTests {
    private typealias P = PeerReleaseFixture

    private static let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func at(_ offset: TimeInterval) -> Date {
        t0.addingTimeInterval(offset)
    }

    private static func ups(_ id: String?) -> HookEvent {
        HookEvent(hookEventName: "UserPromptSubmit", promptID: id)
    }

    private static func preToolUse(_ id: String?) -> HookEvent {
        HookEvent(hookEventName: "PreToolUse", promptID: id)
    }

    private static func stop(_ id: String?, name: String = "Stop", tasks: [HookBackgroundTask]? = nil) -> HookEvent {
        HookEvent(hookEventName: name, promptID: id, backgroundTasks: tasks)
    }

    /// UPS(A) at t0, UPS(B) at t0+1: B active, A started earlier.
    private static func aThenB() -> PaneAttentionSignal {
        PaneAttentionSignal()
            .staleStopStep(ups("A"), at: 0)
            .staleStopStep(ups("B"), at: 1)
    }

    // MARK: - DO1-DO3: stale and duplicate Stops

    /// **Row DO1, SP6, the race.** UPS(A) at t0, UPS(B) at t0+1, then A's
    /// delayed `Stop` at t0+2. B stays active and working, no Done is set,
    /// and A is recorded stopped. Before the `Stop`, the predicate says A's
    /// `Stop` does not belong to the active turn.
    ///
    /// Base clears `activePromptID` on every agent-less main `Stop` and
    /// sets Done at t0+2.
    ///
    /// Production edit that makes this fail: clear the turn
    /// unconditionally; make `mainStopBelongsToActiveTurn` return true; check
    /// only `stoppedPromptIDs` (A is only in the started ring here).
    @Test func do1ADelayedStopForAnOlderPromptLeavesTheNewerTurnWorking() throws {
        let beforeStop = Self.aThenB()
        try #require(beforeStop.activePromptID == "B", "premise: B is the active turn")
        #expect(!beforeStop.mainStopBelongsToActiveTurn(promptID: "A"), "A is a known older id")

        let after = beforeStop.staleStopStep(Self.stop("A"), at: 2)
        #expect(after.activePromptID == "B")
        #expect(after.isWorking(at: Self.at(2)))
        #expect(after.doneSince == nil)
        #expect(after.stoppedPromptIDs.contains("A"))
    }

    /// **Row DO2, SP6, duplicate Stop.** UPS(A), Stop(A), UPS(B), then a
    /// duplicate Stop(A): A is known through `stoppedPromptIDs`, so B stays
    /// active.
    ///
    /// Production edit that makes this fail: clear the turn
    /// unconditionally; check only `startedPromptIDs`.
    @Test func do2ADuplicateStopForAFinishedPromptLeavesTheNewerTurnWorking() throws {
        let s = PaneAttentionSignal()
            .staleStopStep(Self.ups("A"), at: 0)
            .staleStopStep(Self.stop("A"), at: 1)
            .staleStopStep(Self.ups("B"), at: 2)
        try #require(s.activePromptID == "B", "premise: B is the active turn")
        let after = s.staleStopStep(Self.stop("A"), at: 3)
        #expect(after.activePromptID == "B")
    }

    /// **Row DO3, SP6.** A `Stop` for A while idle (A never started, so A is
    /// known only through `stoppedPromptIDs`), UPS(B), then Stop(A) again:
    /// B stays active.
    ///
    /// Production edit that makes this fail: check only `startedPromptIDs`
    /// (A was never started); clear the turn unconditionally.
    @Test func do3AStopForAPromptKnownOnlyAsStoppedIsStale() throws {
        let s = PaneAttentionSignal()
            .staleStopStep(Self.stop("A"), at: 0)
            .staleStopStep(Self.ups("B"), at: 1)
        try #require(s.activePromptID == "B", "premise: B is the active turn")
        try #require(s.stoppedPromptIDs == ["A"], "premise: A is recorded stopped from the idle Stop")
        let after = s.staleStopStep(Self.stop("A"), at: 2)
        #expect(after.activePromptID == "B")
    }

    /// **Review finding 6, stopped ring dedupe on the stale path.** UPS(A),
    /// UPS(B), Stop(A), Stop(A): both Stops are stale, and A is recorded
    /// stopped once, not twice. B stays active.
    ///
    /// Production edit that makes this fail (PaneAttentionSignal.apply, stale
    /// branch): `if !next.stoppedPromptIDs.contains(promptID) { next.noteStoppedPrompt(promptID) }`
    /// becomes `next.noteStoppedPrompt(promptID)` (the ring is then
    /// `["A", "A"]`).
    @Test func do1bARepeatedStaleStopRecordsItsIDOnce() throws {
        let first = Self.aThenB().staleStopStep(Self.stop("A"), at: 2)
        try #require(first.stoppedPromptIDs == ["A"], "premise: the first stale Stop recorded A")
        let second = first.staleStopStep(Self.stop("A"), at: 3)
        #expect(second.stoppedPromptIDs == ["A"])
        #expect(second.activePromptID == "B")
    }

    /// **Review finding 7, started ring dedupe is membership, not newest.**
    /// UPS(A), UPS(B), UPS(A): A is already in the ring but is not the newest
    /// entry, so it is not appended again.
    ///
    /// Production edit that makes this fail (noteStartedPrompt): `guard
    /// !startedPromptIDs.contains(promptID) else { return }` becomes `guard
    /// startedPromptIDs.last != promptID else { return }` (the ring is then
    /// `["A", "B", "A"]`).
    @Test func do14bAnOlderIDRestartedIsNotAppendedAgain() throws {
        let s = Self.aThenB()
        try #require(s.startedPromptIDs == ["A", "B"], "premise: A then B started")
        let after = s.staleStopStep(Self.ups("A"), at: 2)
        #expect(after.startedPromptIDs == ["A", "B"])
        #expect(after.activePromptID == "A", "positive: the late UPS(A) was applied, so dedupe was exercised")
    }

    // MARK: - DO4-DO6: Stops that still end the turn (permits)

    /// **Row DO4, the matching permit.** UPS(A), UPS(B); B's own `Stop`
    /// belongs to the active turn and ends it, setting Done at its instant.
    /// Green at the stub (unchanged branch).
    ///
    /// Production edit that makes this fail: treat a matching id as stale;
    /// stop setting Done on a matching main `Stop`.
    @Test func do4TheActiveTurnsOwnStopEndsIt() {
        let s = Self.aThenB()
        #expect(s.mainStopBelongsToActiveTurn(promptID: "B"))
        let after = s.staleStopStep(Self.stop("B"), at: 2)
        #expect(after.activePromptID == nil)
        #expect(after.doneSince == Self.at(2))
    }

    /// **Row DO5, SP7, nil fallback.** UPS(B), then a `Stop` with no prompt
    /// id ends the turn (nothing attributes it; ending is liveness). Green
    /// at the stub.
    ///
    /// Production edit that makes this fail: treat every mismatch,
    /// including nil, as stale.
    @Test func do5AStopWithNoPromptIDStillEndsTheTurn() {
        let s = PaneAttentionSignal().staleStopStep(Self.ups("B"), at: 0)
        #expect(s.mainStopBelongsToActiveTurn(promptID: nil))
        let after = s.staleStopStep(Self.stop(nil), at: 1)
        #expect(after.activePromptID == nil)
        #expect(after.doneSince == Self.at(1))
    }

    /// **Row DO6, SP7, unseen-id fallback.** UPS(A), UPS(B), then a `Stop`
    /// for an id never seen: it is more likely newer than older (Claude
    /// replaces its current id on slash commands), so it ends the turn.
    /// Green at the stub.
    ///
    /// Production edit that makes this fail: treat every mismatch as stale.
    @Test func do6AStopForANeverSeenIDStillEndsTheTurn() {
        let s = Self.aThenB()
        #expect(s.mainStopBelongsToActiveTurn(promptID: "never-seen"))
        let after = s.staleStopStep(Self.stop("never-seen"), at: 2)
        #expect(after.activePromptID == nil)
    }

    // MARK: - DO7-DO10: what a stale Stop must and must not touch

    /// **Row DO7, SP6, the stopped record.** After DO1, a late UPS(A) and a
    /// late PreToolUse(A) arrive: A was recorded stopped by its stale
    /// `Stop`, so D13 and the adopt guard refuse it and B stays active.
    ///
    /// Production edit that makes this fail: skip the `stoppedPromptIDs`
    /// append on the stale path (the late UPS(A) would then make A active);
    /// clear the turn unconditionally.
    @Test func do7ALateStartForTheStalePromptCannotReopenIt() {
        let s = Self.aThenB()
            .staleStopStep(Self.stop("A"), at: 2)
            .staleStopStep(Self.ups("A"), at: 3)
            .staleStopStep(Self.preToolUse("A"), at: 4)
        #expect(s.activePromptID == "B")
    }

    /// **Row DO8, SP6, the snapshot.** DO1 with the stale Stop(A) carrying a
    /// `background_tasks` snapshot that lists subagent `x1` running: the
    /// agent map stays empty and no Done is set.
    ///
    /// Base applies the snapshot and adopts `x1`.
    ///
    /// Production edit that makes this fail: apply the stale `Stop`'s
    /// snapshot.
    @Test func do8AStaleStopsSnapshotIsNotApplied() throws {
        let s = Self.aThenB()
        try #require(s.agents.isEmpty, "premise: no agent tracked before the Stop")
        let tasks = [HookBackgroundTask(id: "x1", type: "subagent", status: "running")]
        let snapshot = try #require(PaneAttentionSignal.subagentSnapshot(tasks, excluding: nil), "premise: the tasks form a snapshot")
        let expectedRunning: Set<String> = ["x1"]
        try #require(snapshot.runningIDs == expectedRunning, "premise: the snapshot names x1 running")
        let after = s.staleStopStep(Self.stop("A", tasks: tasks), at: 2)
        #expect(after.agents["x1"] == nil)
        #expect(after.agents.isEmpty)
        #expect(after.doneSince == nil)
        #expect(after.activePromptID == "B")
    }

    /// **Row DO9, D5.** `StopFailure` shares the `Stop` rule: UPS(A),
    /// UPS(B), StopFailure(A) leaves B active.
    ///
    /// Production edit that makes this fail: apply the stale rule to `Stop`
    /// only (split the shared case label).
    @Test func do9AStaleStopFailureLeavesTheNewerTurnWorking() {
        let after = Self.aThenB().staleStopStep(Self.stop("A", name: "StopFailure"), at: 2)
        #expect(after.activePromptID == "B")
    }

    /// **Row DO10, Codex turn ids.** UPS(t1), UPS(t2), Stop(t1) on a
    /// `.codex` pane: t2 stays active.
    ///
    /// Production edit that makes this fail: gate the stale rule on
    /// `kind == .claude`.
    @Test func do10ACodexStaleStopLeavesTheNewerTurnWorking() {
        let after = PaneAttentionSignal()
            .staleStopStep(Self.ups("t1"), at: 0, kind: .codex)
            .staleStopStep(Self.ups("t2"), at: 1, kind: .codex)
            .staleStopStep(Self.stop("t1"), at: 2, kind: .codex)
        #expect(after.activePromptID == "t2")
    }

    // MARK: - DO11: the ring capacity

    /// **Row DO11, arm 1, the documented bound.** UPS(A), then UPS(p1) to
    /// UPS(p7): 1 + 7 = 8 entries, so A is still in `startedPromptIDs` and
    /// its `Stop` is stale; p7 stays active.
    ///
    /// Production edit that makes this fail: a ring capacity below 8; check
    /// only `stoppedPromptIDs`.
    @Test func do11AnOlderPromptWithinTheRingIsStillRecognised() {
        var s = PaneAttentionSignal().staleStopStep(Self.ups("A"), at: 0)
        for n in 1...7 {
            s = s.staleStopStep(Self.ups("p\(n)"), at: TimeInterval(n))
        }
        #expect(s.startedPromptIDs == ["A", "p1", "p2", "p3", "p4", "p5", "p6", "p7"])
        let after = s.staleStopStep(Self.stop("A"), at: 8)
        #expect(after.activePromptID == "p7")
    }

    /// **Row DO11, arm 2, past the bound.** UPS(A), then UPS(p1) to UPS(p8):
    /// 9 appended, `removeFirst(9 - 8 = 1)` evicts A, which is then in
    /// neither ring, so its `Stop` is treated as unseen and ends the turn.
    /// The behaviour assertion is green at the stub; the ring assertion is
    /// red at the stub (`["STUB"]`).
    ///
    /// Production edit that makes this fail: an unbounded ring (A would
    /// still be recognised); evict from the wrong end.
    @Test func do11AnOlderPromptEvictedFromTheRingIsTreatedAsUnseen() {
        var s = PaneAttentionSignal().staleStopStep(Self.ups("A"), at: 0)
        for n in 1...8 {
            s = s.staleStopStep(Self.ups("p\(n)"), at: TimeInterval(n))
        }
        #expect(s.startedPromptIDs == ["p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"])
        let after = s.staleStopStep(Self.stop("A"), at: 9)
        #expect(after.activePromptID == nil)
    }

    // MARK: - DO12: the staleness backstop

    /// **Row DO12, the backstop is not extended.** UPS(A) at t0-1, UPS(B) at
    /// t0, stale Stop(A) at t0+899: B active and working (899 < 900). A
    /// `SessionStart` at t0+900: the backstop, anchored at B's start,
    /// drops the turn (900 >= 900) and no Done appears.
    ///
    /// Production edit that makes this fail: reset `activePromptSetAt` on a
    /// stale `Stop` (the turn would survive to t0+1799); set Done on the
    /// stale path; clear the turn unconditionally.
    @Test func do12AStaleStopNeitherEndsNorExtendsTheWorkingBackstop() {
        let s = PaneAttentionSignal()
            .staleStopStep(Self.ups("A"), at: -1)
            .staleStopStep(Self.ups("B"), at: 0)
            .staleStopStep(Self.stop("A"), at: 899)
        #expect(s.activePromptID == "B")
        #expect(s.isWorking(at: Self.at(899)))

        let later = s.staleStopStep(HookEvent(hookEventName: "SessionStart"), at: 900)
        #expect(later.activePromptID == nil)
        #expect(later.doneSince == nil)
    }

    // MARK: - DO13, DO14: re-adoption and ring dedupe

    /// **Row DO13, interrupt recovery (unchanged design).** UPS(A);
    /// `interrupted()` clears the turn without recording A stopped;
    /// PreToolUse(A) re-adopts A; Stop(A) matches and ends it. Green at the
    /// stub.
    ///
    /// Production edit that makes this fail: record the interrupted id
    /// stopped; treat the re-adopted turn's own `Stop` as stale.
    @Test func do13AnInterruptedTurnReadoptedByItsToolUseIsEndedByItsStop() throws {
        let interrupted = PaneAttentionSignal().staleStopStep(Self.ups("A"), at: 0).interrupted()
        try #require(interrupted.activePromptID == nil, "premise: the interrupt cleared the turn")
        let readopted = interrupted.staleStopStep(Self.preToolUse("A"), at: 1)
        #expect(readopted.activePromptID == "A")
        let after = readopted.staleStopStep(Self.stop("A"), at: 2)
        #expect(after.activePromptID == nil)
        #expect(after.doneSince == Self.at(2))
    }

    /// **Row DO14, ring dedupe.** Three arms: the same PreToolUse(A) twice
    /// at one instant on an idle signal (the plan's arm); the same UPS(A)
    /// twice at one instant; and UPS(A), `interrupted()`, PreToolUse(A) (a
    /// re-adoption). Each second application leaves the ring `["A"]`, and
    /// the repeated event returns a signal equal to the first.
    ///
    /// The PreToolUse arm alone cannot catch a missing dedupe (the second
    /// PreToolUse finds A active and never reaches the adopt branch), so
    /// the UPS and re-adoption arms carry that guard. Equality assertions
    /// are green at the stub; ring assertions are red (`["STUB"]`).
    ///
    /// Production edit that makes this fail: append without the
    /// already-present check.
    @Test func do14TheStartedRingIsDeduplicated() {
        let ptu1 = PaneAttentionSignal().staleStopStep(Self.preToolUse("A"), at: 0)
        let ptu2 = ptu1.staleStopStep(Self.preToolUse("A"), at: 0)
        #expect(ptu2 == ptu1)
        #expect(ptu1.startedPromptIDs == ["A"])

        let ups1 = PaneAttentionSignal().staleStopStep(Self.ups("A"), at: 0)
        let ups2 = ups1.staleStopStep(Self.ups("A"), at: 0)
        #expect(ups2 == ups1)
        #expect(ups2.startedPromptIDs == ["A"])

        let readopted = ups1.interrupted().staleStopStep(Self.preToolUse("A"), at: 1)
        #expect(readopted.activePromptID == "A", "positive: the re-adoption happened")
        #expect(readopted.startedPromptIDs == ["A"])
    }

    // MARK: - DO15: through the workspace

    /// **Row DO15, the regression positive control.** Bert, auto-deliver on.
    /// `/hook` UPS(A); `/deliver` UPS and Stop for A; `/hook` UPS(B);
    /// `/deliver` UPS for B; Alice sends (the send-side trigger schedules
    /// the wake on durable conditions); then A's late `/hook` `Stop`; the
    /// scheduled continuation runs. Nothing is written, the gate reads
    /// `.working`, and B is still the active turn. Then B's own `/hook`
    /// `Stop` arrives and the re-evaluation the working refusal scheduled
    /// runs: the nudge is written.
    ///
    /// Base reads `.done` after Stop(A) and writes the nudge mid-turn.
    ///
    /// Production edit that makes this fail: make
    /// `mainStopBelongsToActiveTurn` return true; clear the turn
    /// unconditionally on an agent-less main `Stop`.
    @Test func do15ALateStopForAnOlderPromptDoesNotLetTheWakeTypeMidTurn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        try #require(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: bert.id), "premise: nothing scheduled before the send")

        bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "A"))
        try fixture.deliver("UserPromptSubmit", from: bert, prompt: "prompt A")
        try fixture.deliver("Stop", from: bert)
        bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "B"))
        try fixture.deliver("UserPromptSubmit", from: bert, prompt: "prompt B")
        try #require(bert.attentionSignal.activePromptID == "B", "premise: B is the active turn on the attention route")
        _ = try fixture.queue(from: fixture.alice, to: bert, body: "while B runs")
        try #require(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: bert.id), "premise: the send scheduled the wake")

        bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "A"))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert).isEmpty)
        #expect(fixture.workspace.peerReleaseGate(paneID: bert.id) == .closed(.working))
        #expect(bert.attentionSignal.activePromptID == "B")

        try #require(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: bert.id), "the working refusal scheduled a re-evaluation")
        bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "B"))
        try #require(bert.attentionSignal.activePromptID == nil, "premise: B's own Stop ended the turn")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert) == P.nudgeBytes, "positive: once B ends, the re-evaluation writes the nudge")
    }

    // MARK: - DO17: respawn

    /// **Row DO17.** `attemptSpawn` replaces the whole signal, so after a
    /// restart `startedPromptIDs` is empty. Positive, same body: before the
    /// restart it held A.
    ///
    /// Production edit that makes this fail: keep the started ring outside
    /// `PaneAttentionSignal` (for example on `PaneSession`) so a respawn
    /// does not reset it.
    @Test func do17ARespawnEmptiesTheStartedRing() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "A"))
        #expect(bert.attentionSignal.startedPromptIDs == ["A"], "positive: the started ring held A before the restart")

        let port = try fixture.port(bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        bert.restart()
        try #require(bert.state == .running, "premise: respawned")
        #expect(bert.attentionSignal.startedPromptIDs.isEmpty)
    }

    // MARK: - DO23: parser input

    /// **Row DO23, decode to apply.** A `Stop` body whose `prompt_id` is the
    /// number 42 decodes (the field is tolerant) with a nil prompt id, and
    /// applied while B is active it takes the nil fallback and ends the
    /// turn. Green at the stub.
    ///
    /// Production edit that makes this fail: treat a nil prompt id as stale
    /// in `mainStopBelongsToActiveTurn`; make `prompt_id` decoding strict so
    /// a non-string value drops the whole event (the decode premise fails).
    @Test func do23ANonStringPromptIDStopTakesTheNilFallback() throws {
        let body = Data(#"{"hook_event_name":"Stop","prompt_id":42}"#.utf8)
        let event = try #require(HookEvent.decode(body), "premise: the body decodes")
        try #require(event.hookEventName == "Stop", "premise: it is a Stop")
        try #require(event.promptID == nil, "premise: a non-string prompt_id decodes to nil")
        try #require(event.agentID == nil, "premise: a main Stop")
        let s = PaneAttentionSignal().staleStopStep(Self.ups("B"), at: 0)
        try #require(s.activePromptID == "B", "premise: B is active")
        let after = s.staleStopStep(event, at: 1)
        #expect(after.activePromptID == nil)
    }
}

fileprivate extension PaneAttentionSignal {
    /// `applying` at `t0 + offset` seconds, the suite's fixed epoch.
    func staleStopStep(_ event: HookEvent, at offset: TimeInterval, kind: CLIKind = .claude) -> PaneAttentionSignal {
        applying(event, kind: kind, at: Date(timeIntervalSinceReferenceDate: 800_000_000).addingTimeInterval(offset))
    }
}
