import Foundation
import Testing
@testable import KlassTerm

/// Idle Reconcile Delivery (plan 2026-12-22), batch B1: the pure half of the
/// release gate's new attention input. Every row here drives
/// `PaneAttentionSignal.applying(_:kind:at:)` as a value with an explicit
/// clock and reads the three new questions the signal answers separately
/// (plan step 2): the pending background prompts (S1,
/// `pendingBackgroundPrompts` / `hasPendingBackgroundPrompt`), the
/// post-completion hold (S2, `lastBackgroundAgentStopAt` /
/// `isAwaitingTaskNotification(at:)`), and whether the main turn alone is
/// open (`isMainTurnWorking(at:)`). No `PaneSession`, no workspace, no
/// sleeps. A visit is `discharged()`, the production function
/// `PaneSession.dischargeAttention(reason:)` runs on the signal.
///
/// **Expected values have independent provenance.** Times are
/// `BackgroundAgentFixture.t0` plus a literal offset, the same `Date` handed
/// to `applying` as `now`, so an equality such as `pending[a1] == at(10)`
/// names the event that must have written it. Boundary arithmetic is in each
/// test's comment. Nothing expected is computed by the code under test.
///
/// **Premises are production behaviour that already ships** (the main turn
/// ending, an agent being tracked running, a raise setting `needsYouSince`,
/// capacity eviction), checked with `#require` before the row's assertion,
/// so a red here names the new behaviour, not a broken fixture.
@MainActor
@Suite("Pane attention signal: release gate inputs")
struct PaneAttentionSignalReleaseTests {
    typealias Fx = BackgroundAgentFixture

    /// The background agent of every row (the probe's literal id).
    static let a1 = Fx.a

    /// An agent's own `PermissionRequest`, carrying its `agent_id` (the IR4
    /// raise).
    static func agentPermission(_ agentID: String) -> HookEvent {
        HookEvent(hookEventName: "PermissionRequest", promptID: "p1", agentID: agentID, toolName: "Bash")
    }

    /// The `Notification` backstop with no agent id (IR8). `permission_prompt`
    /// is in `raisingNotificationTypes`.
    static func permissionNotification() -> HookEvent {
        HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "Claude needs your permission to use Bash")
    }

    /// Main turn `p1` ended on `/hook` at t0+2 while agent a1 (started at
    /// t0+1) runs: UPS(p1)@0, S(a1)@1, stop(p1, [run(a1)])@2.
    static func idleWithA1Running() throws -> PaneAttentionSignal {
        let signal = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.start(a1), at: 1)
            .then(Fx.stop("p1", [Fx.run(a1)]), at: 2)
        try #require(signal.activePromptID == nil, "premise: the main turn p1 ended")
        try #require(signal.agents[a1]?.isRunning == true, "premise: agent a1 is tracked running")
        try #require(signal.agents[a1]?.hasStarted == true, "premise: agent a1 has started")
        try #require(signal.needsYouSince == nil, "premise: nothing is raised before the row's event")
        return signal
    }

    /// `idleWithA1Running()`, then a1's own `PermissionRequest` at t0+10
    /// (plan row IR4's raise). Premise: the raise reaches needs-you (shipped
    /// N5 behaviour).
    static func raisedByA1() throws -> PaneAttentionSignal {
        let raised = try idleWithA1Running().then(agentPermission(a1), at: 10)
        try #require(raised.needsYouSince == Fx.at(10), "premise: the agent's PermissionRequest raised needs-you")
        try #require(raised.activePromptID == nil, "premise: an agent's PermissionRequest did not open the main turn")
        return raised
    }

    // MARK: - IR5, IR5b, IR5c: an agent prompt survives a visit until evidence

    /// **Row IR5, SP2b.** After a1's permission raise at t0+10 and a visit,
    /// a1's own `PreToolUse` at t0+19.999 (9.999 s after the raise, under
    /// `backgroundPromptClearSkew` 10) leaves the prompt pending, so the gate
    /// input stays busy. The visit premise: needs-you is gone, so only S1
    /// can keep the gate closed.
    ///
    /// Production edit that makes this fail: record nothing on an agent's
    /// raise; or clear a pending prompt on ANY later event from that agent
    /// (drop the `now - since >= 10` skew check); or clear S1 in
    /// `discharged()`.
    @Test func anAgentToolCallInsideTheSkewKeepsThePromptPending() throws {
        let raised = try Self.raisedByA1()
        #expect(raised.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "an agent's PermissionRequest recorded no pending background prompt")

        let visited = raised.discharged()
        try #require(visited.needsYouSince == nil, "premise: the visit discharged needs-you")
        #expect(visited.hasPendingBackgroundPrompt, "a visit cleared the pending background prompt")

        // 19.999 - 10 = 9.999 s, under the 10 s skew.
        let early = visited.then(Fx.tool(Self.a1), at: 19.999)
        #expect(early.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "an agent PreToolUse 9.999 s after the raise cleared its prompt")
        #expect(early.hasPendingBackgroundPrompt, "the gate input reads open 9.999 s after an agent's raise")
    }

    /// **Row IR5b, SP2b's permit.** The same `PreToolUse` at exactly t0+20
    /// (20 - 10 = 10.0 s, which meets `>= 10`) clears a1's prompt, and with
    /// needs-you discharged, no main turn, and no agent stop, every busy
    /// input reads open while a1 itself still runs.
    ///
    /// Production edit that makes this fail: never clear a pending prompt
    /// on agent activity (only on stop or snapshot); use `> 10` instead of
    /// `>= 10`; or leave `isMainTurnWorking(at:)` reading a running agent
    /// (the field symptom).
    @Test func anAgentToolCallAtTheSkewEdgeClearsThePrompt() throws {
        let visited = try Self.raisedByA1().discharged()
        #expect(visited.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1")

        let cleared = visited.then(Fx.tool(Self.a1), at: 20)
        try #require(cleared.agents[Self.a1]?.isRunning == true, "premise: a1 still runs, so only the new reads can open the input")
        #expect(cleared.pendingBackgroundPrompts[Self.a1] == nil, "an agent PreToolUse 10.0 s after the raise did not clear its prompt")
        #expect(!cleared.hasPendingBackgroundPrompt, "a cleared agent prompt still reads pending")
        #expect(!cleared.isMainTurnWorking(at: Fx.at(20)), "a running background agent reads as the main turn working")
        #expect(!cleared.isAwaitingTaskNotification(at: Fx.at(20)), "a hold is set with no agent stop")
        #expect(cleared.needsYouSince == nil)
    }

    /// **Row IR5c.** S1 has no time expiry: an hour after the raise
    /// (t0+3,610, 3,600 s after t0+10) with no further a1 event, the prompt
    /// still reads pending, both on a bare read and after an unrelated main
    /// event runs the staleness backstop and the agent prune (a1's
    /// `lastEventAt` t0+1 is 3,609 s old, past `workingStaleInterval`).
    ///
    /// Production edit that makes this fail: expire S1 by age (for example
    /// at `workingStaleInterval`, or in `pruneAgents(at:)` when the agent
    /// goes stale).
    @Test func aPendingAgentPromptNeverExpiresByTime() throws {
        let visited = try Self.raisedByA1().discharged()
        #expect(visited.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1")

        #expect(visited.hasPendingBackgroundPrompt, "a pending prompt read absent on a bare read an hour later")

        let later = visited.then(HookEvent(hookEventName: "SessionStart"), at: 3_610)
        try #require(later.agents[Self.a1]?.isRunning == false, "premise: the prune marked the stale agent not running")
        #expect(later.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "a pending agent prompt expired by time")
        #expect(later.hasPendingBackgroundPrompt, "a pending agent prompt reads absent after the stale prune")
    }

    // MARK: - IR6: the agent's stop clears its prompt and sets the hold

    /// **Row IR6, the signal half.** a1's `SubagentStop` at t0+15 (5 s after
    /// the raise, inside the skew, so only the stop rule can clear it)
    /// clears a1's prompt and sets the hold at t0+15. The hold reads busy at
    /// t0+24.999 (9.999 s) and open at t0+25 (10.0 s, not `< 10`).
    ///
    /// Production edit that makes this fail: leave a stopped agent's prompt
    /// pending (no clear on `SubagentStop`); set no hold on a started
    /// agent's stop; or use `<=` for the hold window.
    @Test func theAgentStopClearsItsPromptAndStartsTheHold() throws {
        let visited = try Self.raisedByA1().discharged()
        #expect(visited.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1")

        let stopped = visited.then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 15)
        try #require(stopped.agents[Self.a1]?.isRunning == false, "premise: the SubagentStop stopped a1")
        #expect(stopped.pendingBackgroundPrompts[Self.a1] == nil, "an agent's stop left its prompt pending")
        #expect(!stopped.hasPendingBackgroundPrompt)
        #expect(stopped.lastBackgroundAgentStopAt == Fx.at(15), "a started agent's stop set no hold")
        #expect(stopped.isAwaitingTaskNotification(at: Fx.at(15)), "the hold does not read at the stop itself")
        #expect(stopped.isAwaitingTaskNotification(at: Fx.at(24.999)), "the hold ended before 10 s")
        #expect(!stopped.isAwaitingTaskNotification(at: Fx.at(25)), "the hold still reads at exactly 10 s")
    }

    // MARK: - IR7, IR7b: a snapshot omitting the agent

    /// **Row IR7, UNVERIFIED premise (M2).** A snapshot that omits a1,
    /// carried by an event at t0+20 (10.0 s after the raise, meeting
    /// `>= 10`), clears a1's prompt. Arm A: a main `Stop` of a new turn
    /// p2 with `[]`. Arm B: another agent b's `SubagentStop` whose snapshot
    /// lists only b (excluded as the stopping agent, SP14), so a1 is absent.
    ///
    /// Production edit that makes this fail: never clear S1 from a
    /// snapshot; or read the snapshot only on a main `Stop` (arm B), or only
    /// on a `SubagentStop` (arm A).
    @Test func aSnapshotOmittingTheAgentClearsItsPromptAfterTheSkew() throws {
        // Arm A: UPS(p2)@12, stop(p2, [])@20.
        let raisedA = try Self.raisedByA1()
        #expect(raisedA.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1")
        let armA = raisedA
            .then(Fx.ups("p2"), at: 12)
            .then(Fx.stop("p2", []), at: 20)
        try #require(armA.activePromptID == nil, "premise: the main turn p2 ended")
        #expect(armA.pendingBackgroundPrompts[Self.a1] == nil, "a main Stop snapshot omitting a1 10 s after its raise did not clear the prompt")

        // Arm B: UPS(p1)@0, S(a1)@1, S(b)@1.5, stop(p1, [run(a1), run(b)])@2,
        // raise a1 @10, E(b, [run(b)])@20.
        let twoAgents = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.start(Self.a1), at: 1)
            .then(Fx.start(Fx.b), at: 1.5)
            .then(Fx.stop("p1", [Fx.run(Self.a1), Fx.run(Fx.b)]), at: 2)
            .then(Self.agentPermission(Self.a1), at: 10)
        try #require(twoAgents.agents[Fx.b]?.isRunning == true, "premise: agent b is tracked running")
        #expect(twoAgents.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1 (arm B)")
        let armB = twoAgents.then(Fx.agentStop(Fx.b, [Fx.run(Fx.b)]), at: 20)
        #expect(armB.pendingBackgroundPrompts[Self.a1] == nil, "another agent's SubagentStop snapshot omitting a1 did not clear the prompt")
    }

    /// **Row IR7b.** The same two snapshots at t0+15 (15 - 10 = 5 s, under
    /// the skew) leave a1's prompt pending: a snapshot that lags a raise by
    /// less than the skew is not evidence the prompt is gone.
    ///
    /// Production edit that makes this fail: clear S1 from a snapshot with
    /// no age check.
    @Test func aSnapshotInsideTheSkewLeavesThePromptPending() throws {
        // Arm A: UPS(p2)@12, stop(p2, [])@15.
        let armA = try Self.raisedByA1()
            .then(Fx.ups("p2"), at: 12)
            .then(Fx.stop("p2", []), at: 15)
        try #require(armA.activePromptID == nil, "premise: the main turn p2 ended")
        #expect(armA.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "a main Stop snapshot 5 s after the raise cleared a1's prompt")
        #expect(armA.hasPendingBackgroundPrompt)

        // Arm B: as in IR7, E(b, [run(b)])@15.
        let armB = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.start(Self.a1), at: 1)
            .then(Fx.start(Fx.b), at: 1.5)
            .then(Fx.stop("p1", [Fx.run(Self.a1), Fx.run(Fx.b)]), at: 2)
            .then(Self.agentPermission(Self.a1), at: 10)
            .then(Fx.agentStop(Fx.b, [Fx.run(Fx.b)]), at: 15)
        try #require(armB.agents[Fx.b]?.isRunning == false, "premise: b's SubagentStop stopped b")
        #expect(armB.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "another agent's snapshot 5 s after the raise cleared a1's prompt")
    }

    // MARK: - IR8, IR8b: the unattributed backstop

    /// **Row IR8.** A `Notification permission_prompt` with no agent id, on
    /// an idle main turn while a1 runs, records an unattributed pending
    /// prompt (`""`) at t0+10 that survives a visit and is cleared by the
    /// next main `UserPromptSubmit` (t0+12). Paired refusals: the same
    /// notification while the main turn is open (t0+3, the turn's own
    /// prompt), and with no tracked running agent (row IR9's shape), records
    /// nothing.
    ///
    /// Production edit that makes this fail: ignore agent-less raises; key
    /// them on anything but `unattributedBackgroundPromptKey`; clear `""` in
    /// `discharged()`; never clear `""` on a main `UserPromptSubmit`; or
    /// record `""` without the idle-main and running-agent conditions.
    @Test func anUnattributedPromptWithAnAgentRunningSurvivesAVisitUntilTheNextMainPrompt() throws {
        let raised = try Self.idleWithA1Running().then(Self.permissionNotification(), at: 10)
        try #require(raised.needsYouSince == Fx.at(10), "premise: the Notification raised needs-you")
        #expect(raised.pendingBackgroundPrompts[""] == Fx.at(10), "an agent-less raise with an agent running recorded no unattributed prompt")
        #expect(raised.hasPendingBackgroundPrompt)

        let visited = raised.discharged()
        try #require(visited.needsYouSince == nil, "premise: the visit discharged needs-you")
        #expect(visited.hasPendingBackgroundPrompt, "a visit opened the input with an unattributed prompt pending")

        let prompted = visited.then(Fx.ups("p2"), at: 12)
        try #require(prompted.activePromptID == "p2", "premise: the main UserPromptSubmit opened turn p2")
        #expect(prompted.pendingBackgroundPrompts[""] == nil, "a main UserPromptSubmit did not clear the unattributed prompt")
        #expect(!prompted.hasPendingBackgroundPrompt)

        // Refusal: the main turn p1 is open at t0+3.
        let midTurn = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.start(Self.a1), at: 1)
            .then(Self.permissionNotification(), at: 3)
        try #require(midTurn.activePromptID == "p1", "premise: the main turn p1 is open")
        #expect(midTurn.pendingBackgroundPrompts.isEmpty, "a main turn's own prompt was recorded as a background prompt")

        // Refusal: no tracked agent at all (IR9's shape).
        let noAgent = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.stop("p1", []), at: 2)
            .then(Self.permissionNotification(), at: 10)
        try #require(noAgent.agents.isEmpty, "premise: no agent is tracked")
        #expect(noAgent.pendingBackgroundPrompts.isEmpty, "an agent-less raise with no agent running was recorded as a background prompt")
        #expect(!noAgent.hasPendingBackgroundPrompt)
    }

    /// **Row IR8b.** After the IR8 raise, a1's stop at t0+15 leaves no
    /// tracked agent running, so the unattributed prompt reads absent, and
    /// the hold (t0+15 to t0+25) takes over. At t0+25 both read open.
    ///
    /// Production edit that makes this fail: read `""` as pending
    /// regardless of running agents; or set no hold on the agent's stop.
    @Test func anUnattributedPromptReadsAbsentOnceNoAgentRuns() throws {
        let raised = try Self.idleWithA1Running().then(Self.permissionNotification(), at: 10)
        #expect(raised.hasPendingBackgroundPrompt, "positive: the unattributed prompt reads pending while a1 runs")

        let stopped = raised.then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 15)
        try #require(stopped.agents.values.allSatisfy { !$0.isRunning }, "premise: no tracked agent runs")
        #expect(!stopped.hasPendingBackgroundPrompt, "an unattributed prompt still reads pending with no agent running")
        #expect(stopped.isAwaitingTaskNotification(at: Fx.at(15)), "the hold did not take over from the unattributed prompt")
        #expect(!stopped.isAwaitingTaskNotification(at: Fx.at(25)), "the hold still reads 10 s after the stop")
    }

    // MARK: - IR10: Codex

    /// **Row IR10.** A Codex `PermissionRequest` never records a pending
    /// background prompt, whatever its payload carries (here an `agent_id`
    /// the Codex kind gate resolves to none). Positive arm: the same event
    /// shape on a Claude pane with a1 running records one.
    ///
    /// Production edit that makes this fail: run the post-switch step for
    /// every kind (drop the `.claude` gate) and key it on the raw payload
    /// `agent_id`; or (positive arm) record nothing for Claude.
    @Test func aCodexPermissionRequestIsNeverPending() throws {
        // The request carries the ended turn's own id `t1`, so the
        // agent-less adopt branch (the Codex kind resolves no agent) finds it
        // stopped and does not reopen the main turn.
        let codexRequest = HookEvent(hookEventName: "PermissionRequest", promptID: "t1", agentID: "codex-agent", toolName: "Bash")
        let codex = PaneAttentionSignal()
            .then(Fx.ups("t1"), at: 0, kind: .codex)
            .then(Fx.stop("t1", nil), at: 2, kind: .codex)
            .then(codexRequest, at: 10, kind: .codex)
        try #require(codex.activePromptID == nil, "premise: the Codex turn stays ended")
        try #require(codex.needsYouSince == nil, "premise: a Codex PermissionRequest does not raise (S1)")
        #expect(codex.pendingBackgroundPrompts.isEmpty, "a Codex PermissionRequest recorded a pending background prompt")
        #expect(!codex.hasPendingBackgroundPrompt)

        let claude = try Self.idleWithA1Running().then(Self.agentPermission(Self.a1), at: 10)
        #expect(claude.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the same event on a Claude pane recorded no pending prompt")
    }

    // MARK: - IR11, IR11b: capacity

    /// **Row IR11.** With agent r running and an idle main turn, 32
    /// distinct agents `g0`...`g31` raise at t0+10...t0+41 (one per second,
    /// so `g0` is oldest), filling S1 to `pendingBackgroundPromptCapacity`
    /// 32. The 33rd, `g32` at t0+50, drops `g0` and sets `""` at t0+50
    /// instead of keying `g32`: 31 keyed + 1 unattributed = 32 entries. The
    /// input stays busy while r runs.
    ///
    /// Production edit that makes this fail: grow S1 unbounded; drop the
    /// newest instead of the oldest; key the overflow raise instead of
    /// setting `""`; or drop the oldest without setting `""`.
    @Test func the33rdAgentPromptDropsTheOldestAndSetsUnattributed() throws {
        let r = "running-agent-r"
        var signal = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.start(r), at: 1)
            .then(Fx.stop("p1", [Fx.run(r)]), at: 2)
        for index in 0..<32 {
            signal = signal.then(Self.agentPermission("g\(index)"), at: 10 + TimeInterval(index))
        }
        try #require(signal.pendingBackgroundPrompts.count == 32, "premise: 32 distinct agent raises fill S1")
        try #require(signal.pendingBackgroundPrompts["g0"] == Fx.at(10), "premise: g0 is the oldest entry")

        let overflow = signal.then(Self.agentPermission("g32"), at: 50)
        try #require(overflow.agents[r]?.isRunning == true, "premise: agent r still runs")
        #expect(overflow.pendingBackgroundPrompts.count == 32, "S1 exceeded its capacity of 32")
        #expect(overflow.pendingBackgroundPrompts["g0"] == nil, "the oldest entry g0 was not dropped at capacity")
        #expect(overflow.pendingBackgroundPrompts["g1"] == Fx.at(11), "an entry other than the oldest was dropped")
        #expect(overflow.pendingBackgroundPrompts["g32"] == nil, "the overflow raise was keyed instead of set unattributed")
        #expect(overflow.pendingBackgroundPrompts[""] == Fx.at(50), "the overflow raise did not set the unattributed entry")
        #expect(overflow.pendingBackgroundPrompts.keys.filter { $0 != "" }.count == 31, "the keyed entry count after overflow is not 31")
        #expect(overflow.hasPendingBackgroundPrompt, "the input reads open after an overflow while an agent runs")
    }

    /// **Row IR11b.** a1 raises at t0+10, then 32 more agents start
    /// (`b0`...`b31` at t0+11...t0+42). The 32nd start fills the agent map
    /// past `agentCapacity` and evicts a1 (all running; a1's `lastEventAt`
    /// t0+1 is the oldest, its raise at t0+10 being inside the 60 s refresh
    /// granularity). a1's S1 entry stays: losing the agent record is not
    /// evidence the prompt is gone.
    ///
    /// Production edit that makes this fail: remove an agent's S1 entry
    /// when `evictForCapacity()` (or any agent-map removal) drops it.
    @Test func anEvictedAgentKeepsItsPendingPrompt() throws {
        var signal = try Self.idleWithA1Running().then(Self.agentPermission(Self.a1), at: 10)
        #expect(signal.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "positive: the raise recorded a pending prompt for a1")
        for index in 0..<31 {
            signal = signal.then(Fx.start("b\(index)"), at: 11 + TimeInterval(index))
        }
        try #require(signal.agents.count == 32, "premise: a1 plus 31 agents fill the agent map")
        try #require(signal.agents[Self.a1] != nil, "premise: a1 is still tracked before the overflow start")

        let evicted = signal.then(Fx.start("b31"), at: 42)
        try #require(evicted.agents[Self.a1] == nil, "premise: the overflow start evicted a1")
        #expect(evicted.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "evicting a1 from the agent map dropped its pending prompt")
        #expect(evicted.hasPendingBackgroundPrompt)
    }

    // MARK: - IR14: only a started, running agent's stop holds

    /// **Row IR14, the signal half.** A helper's `SubagentStop` (never
    /// started, `agent_type: ""`) at t0+5 on an idle pane sets no hold.
    /// Positive arm: a1's stop at t0+5 does. Second refusal: a1's second
    /// stop at t0+30 (already stopped, not running) does not re-arm the hold
    /// that ended at t0+15.
    ///
    /// Production edit that makes this fail: hold on every `SubagentStop`;
    /// hold on `hasStarted` without `isRunning`; or (positive arm) never
    /// hold.
    @Test func onlyAStartedRunningAgentsStopHolds() throws {
        let helper = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: 0)
            .then(Fx.stop("p1", []), at: 2)
            .then(Fx.agentStop(Fx.h, [], agentType: ""), at: 5)
        try #require(helper.agents[Fx.h]?.hasStarted == false, "premise: the helper's record is a never-started stop")
        #expect(helper.lastBackgroundAgentStopAt == nil, "a never-started helper's stop set the hold")
        #expect(!helper.isAwaitingTaskNotification(at: Fx.at(5)), "a never-started helper's stop reads as the hold")

        let started = try Self.idleWithA1Running().then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 5)
        #expect(started.lastBackgroundAgentStopAt == Fx.at(5), "positive: a started agent's stop set no hold")
        #expect(started.isAwaitingTaskNotification(at: Fx.at(5)), "positive: a started agent's stop does not read as the hold")

        // 30 - 5 = 25 s: the first hold is over; a duplicate stop must not
        // start another.
        let again = started.then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 30)
        #expect(!again.isAwaitingTaskNotification(at: Fx.at(30)), "a stop of an already-stopped agent re-armed the hold")
    }

    // MARK: - IR15: the task-notification prompt ends the hold

    /// **Row IR15, the signal half.** a1 stops at t0+5 (hold to t0+15). The
    /// `<task-notification>` main `UserPromptSubmit` `tn` at t0+6 clears the
    /// hold at once, and its `Stop` at t0+8 (inside the original 10 s) leaves
    /// it cleared. Paired refusal: an agent-carrying `UserPromptSubmit` at
    /// t0+6 does not clear the hold.
    ///
    /// Production edit that makes this fail: never clear the hold on a main
    /// `UserPromptSubmit`; re-arm it on the main `Stop`; or clear it on an
    /// agent-carrying `UserPromptSubmit` too.
    @Test func aMainPromptEndsTheHold() throws {
        let held = try Self.idleWithA1Running().then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 5)
        #expect(held.isAwaitingTaskNotification(at: Fx.at(6)), "positive: the hold reads 1 s after a1's stop")

        let prompted = held.then(Fx.ups("tn"), at: 6)
        try #require(prompted.activePromptID == "tn", "premise: the task-notification turn opened")
        #expect(prompted.lastBackgroundAgentStopAt == nil, "a main UserPromptSubmit did not clear the hold")
        #expect(!prompted.isAwaitingTaskNotification(at: Fx.at(6)), "the hold still reads after the main prompt")

        let ended = prompted.then(Fx.stop("tn", []), at: 8)
        try #require(ended.activePromptID == nil, "premise: the task-notification turn ended")
        #expect(!ended.isAwaitingTaskNotification(at: Fx.at(8)), "the hold reads again after the task-notification turn's Stop")

        let agentPrompt = held.then(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p9", agentID: Fx.b), at: 6)
        #expect(agentPrompt.isAwaitingTaskNotification(at: Fx.at(6)), "an agent-carrying UserPromptSubmit cleared the hold")
    }

    // MARK: - IR16, IR16b: the hold across a clock step

    /// **Row IR16, range guard.** A hold stamped at t0+200 read at t0+100
    /// (100 s BEFORE the stamp, a clock stepped back) is not held:
    /// `abs(100 - 200) = 100`, not `< 10`. Premise: the stamp is set.
    ///
    /// Production edit that makes this fail: test `now - stop < 10` without
    /// `abs` (a negative elapsed then holds forever); or set no hold.
    @Test func aHoldReadLongBeforeItsStampIsNotHeld() throws {
        let held = try Self.idleWithA1Running().then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 200)
        try #require(held.lastBackgroundAgentStopAt == Fx.at(200), "premise: a1's stop stamped the hold at t0+200")
        #expect(!held.isAwaitingTaskNotification(at: Fx.at(100)), "a hold read 100 s before its stamp still holds")
    }

    /// **Row IR16b, IR16's permit.** The same hold read at t0+195 (5 s
    /// before the stamp, `abs(-5) = 5 < 10`) is held.
    ///
    /// Production edit that makes this fail: refuse any negative elapsed
    /// (`0 <= now - stop < 10`); or set no hold.
    @Test func aHoldReadShortlyBeforeItsStampIsHeld() throws {
        let held = try Self.idleWithA1Running().then(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]), at: 200)
        try #require(held.lastBackgroundAgentStopAt == Fx.at(200), "premise: a1's stop stamped the hold at t0+200")
        #expect(held.isAwaitingTaskNotification(at: Fx.at(195)), "a hold read 5 s before its stamp does not hold")
    }
}

extension PaneAttentionSignal {
    /// `applying(_:kind:at:)` at `BackgroundAgentFixture.t0 + offset`,
    /// Claude by default.
    fileprivate func then(_ event: HookEvent, at offset: TimeInterval, kind: CLIKind = .claude) -> PaneAttentionSignal {
        applying(event, kind: kind, at: BackgroundAgentFixture.at(offset))
    }
}
