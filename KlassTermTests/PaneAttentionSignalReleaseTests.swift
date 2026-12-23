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

    // MARK: - Amendment 1, batch B6: S8 (the unended stale turn) and the D10 clear

    /// The stored backstop's trigger in the S8 rows: an event that never opens
    /// or ends a turn (matrix row 11's default branch).
    static func sessionStart() -> HookEvent {
        HookEvent(hookEventName: "SessionStart")
    }

    /// AR5's shared state (AR4's Claude state plus a stopped id for the D13
    /// arm): UPS(o)@-20, Stop(o)@-10, UPS(p)@0, SessionStart@901. 901 - 0 =
    /// 901 s, at least `workingStaleInterval` 900, so the stored backstop
    /// drops p at t0+901. Premises: the drop happened and o is recorded
    /// stopped (both shipped behaviour), and S8 holds p set at t0+0 (the new
    /// behaviour; red on the stub, which never writes S8).
    static func claudeStaleDrop() throws -> PaneAttentionSignal {
        let signal = PaneAttentionSignal()
            .then(Fx.ups("o"), at: -20)
            .then(Fx.stop("o", nil), at: -10)
            .then(Fx.ups("p"), at: 0)
            .then(sessionStart(), at: 901)
        try #require(signal.activePromptID == nil, "premise: the stored backstop dropped p at t0+901")
        try #require(signal.stoppedPromptIDs.contains("o"), "premise: o is recorded stopped")
        try #require(signal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "premise: the stored drop recorded p and its setAt t0+0 in S8")
        return signal
    }

    /// **Row AR4 (RA2, RA10, SPA1b).** A Claude turn p set at t0 and dropped
    /// by a `SessionStart` at t0+901 (901 >= 900) is recorded in S8 as
    /// (p, t0), and `unendedMainPromptID` reads p. The same events on a Codex
    /// pane record nothing and read `nil` (D9: Codex keeps the 900 s read).
    /// Paired positive for the read: a fresh active turn reads its own id on
    /// both CLIs (`activePromptID ?? ...`).
    ///
    /// Production edit that makes this fail: do not record S8 at the stored
    /// drop in `applying(_:kind:at:)` (SPA1b); record it for every CLI (the
    /// Codex half); or have `unendedMainPromptID` read anything other than
    /// `activePromptID ?? unendedStaleTurn?.promptID`.
    @Test func aClaudeStoredStaleDropRecordsTheUnendedTurn() throws {
        let fresh = PaneAttentionSignal().then(Fx.ups("p"), at: 0)
        try #require(fresh.activePromptID == "p", "premise: turn p opened at t0")
        #expect(fresh.unendedMainPromptID == "p", "a fresh active turn does not read as the unended main prompt")
        let freshCodex = PaneAttentionSignal().then(Fx.ups("p"), at: 0, kind: .codex)
        #expect(freshCodex.unendedMainPromptID == "p", "a fresh active Codex turn does not read as the unended main prompt")

        let claude = fresh.then(Self.sessionStart(), at: 901)
        try #require(claude.activePromptID == nil, "premise: the stored backstop dropped p at t0+901")
        #expect(claude.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "a Claude stored stale drop did not record (p, t0) in S8")
        #expect(claude.unendedMainPromptID == "p", "a dropped but unended Claude turn does not read as the unended main prompt")

        let codex = freshCodex.then(Self.sessionStart(), at: 901, kind: .codex)
        try #require(codex.activePromptID == nil, "premise: the Codex stored backstop dropped p at t0+901")
        #expect(codex.unendedStaleTurn == nil, "a Codex stored stale drop recorded S8")
        #expect(codex.unendedMainPromptID == nil, "a dropped Codex turn reads as unended")
    }

    /// AR5's arms, applied at t0+902 to `claudeStaleDrop()`.
    nonisolated enum S8Arm: String, Sendable, CaseIterable {
        case newPrompt, nilPromptID, ignoredByD13, mainStop, mainReadopt, agentPrompt, agentStop, discharged, acknowledgedDone, interrupted, freshSignal

        /// Whether S8 must survive the arm (RA5, RA12, RA13), or be cleared
        /// (RA3, RA4, RA6, RA8, RA9).
        var keepsS8: Bool {
            switch self {
            case .ignoredByD13, .agentPrompt, .agentStop, .discharged, .acknowledgedDone: return true
            case .newPrompt, .nilPromptID, .mainStop, .mainReadopt, .interrupted, .freshSignal: return false
            }
        }

        /// The main prompt that must read as unended after the arm.
        var expectedUnendedID: String? {
            switch self {
            case .newPrompt: return "q"
            case .mainReadopt: return "p"
            case .ignoredByD13, .agentPrompt, .agentStop, .discharged, .acknowledgedDone: return "p"
            case .nilPromptID, .mainStop, .interrupted, .freshSignal: return nil
            }
        }
    }

    /// One AR5 arm's event or method at t0+902.
    static func apply(_ arm: S8Arm, to signal: PaneAttentionSignal) -> PaneAttentionSignal {
        switch arm {
        case .newPrompt:
            return signal.then(Fx.ups("q"), at: 902)
        case .nilPromptID:
            return signal.then(HookEvent(hookEventName: "UserPromptSubmit"), at: 902)
        case .ignoredByD13:
            return signal.then(Fx.ups("o"), at: 902)
        case .mainStop:
            return signal.then(Fx.stop("z", nil), at: 902)
        case .mainReadopt:
            return signal.then(HookEvent(hookEventName: "PreToolUse", promptID: "p", toolName: "Bash"), at: 902)
        case .agentPrompt:
            // No prompt_id: the UserPromptSubmit branch adopts any carried
            // prompt_id as the main turn whatever the agent id (an existing
            // quirk this row does not test), so the arm carries none.
            return signal.then(HookEvent(hookEventName: "UserPromptSubmit", agentID: a1), at: 902)
        case .agentStop:
            // The agent-carrying Stop shape (A31), named "Stop" so a clear
            // that ignores the agent id would fire on it.
            return signal.then(HookEvent(hookEventName: "Stop", agentID: a1), at: 902)
        case .discharged:
            return signal.discharged()
        case .acknowledgedDone:
            return signal.acknowledgingDone()
        case .interrupted:
            return signal.interrupted()
        case .freshSignal:
            return PaneAttentionSignal()
        }
    }

    /// **Row AR5 (RA3-RA6, RA8, RA9, RA12, RA13, SPA1c).** From AR4's Claude
    /// state, S8 is cleared by evidence the turn ended or a new one began: a
    /// new main prompt q, a main prompt with no id, a main `Stop` (any id), a
    /// main `PreToolUse` re-adopting p (p active again), `interrupted()`, and
    /// a fresh signal (the respawn reset). It is kept by a main prompt D13
    /// ignores (o was stopped earlier), an agent's prompt, an agent's `Stop`,
    /// `discharged()` and `acknowledgingDone()`.
    ///
    /// Production edit that makes this fail: clear S8 on any event, or on any
    /// UserPromptSubmit or Stop regardless of the agent id or D13 (SPA1c; the
    /// kept arms); clear it only when `activePromptID` changes (the main
    /// `Stop` z, nil-id and interrupt arms); or never clear it (every clearing
    /// arm). On the stub every arm is red at the premise in
    /// `claudeStaleDrop()`.
    @Test(arguments: S8Arm.allCases)
    func evidenceClearsTheUnendedTurnAndNothingElseDoes(arm: S8Arm) throws {
        let stale = try Self.claudeStaleDrop()
        let after = Self.apply(arm, to: stale)
        if arm.keepsS8 {
            #expect(after.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "an event that is not evidence of the turn ending cleared S8")
        } else {
            #expect(after.unendedStaleTurn == nil, "evidence that the turn ended or a new one began left S8 set")
        }
        #expect(after.unendedMainPromptID == arm.expectedUnendedID, "the unended main prompt after the arm is wrong")
        if arm == .mainReadopt {
            #expect(after.activePromptID == "p", "the main PreToolUse did not re-adopt p")
        }
    }

    /// **Row AR9 (RA11), range guard.** Turn p set at t0. An event at
    /// t0+899.999 (899.999 < 900) drops nothing and records nothing; one at
    /// exactly t0+900.0 (900 >= 900) drops p and records (p, t0); one at
    /// t0-100 (a clock stepped back, elapsed -100) drops nothing and records
    /// nothing. The no-drop arms are green on the stub by design: they guard
    /// against recording S8 without a drop.
    ///
    /// Production edit that makes this fail: record S8 anywhere other than at
    /// the stored drop (the 899.999 and t0-100 arms); use `> 900` for the
    /// drop (shipped `>=`; the 900.0 arm's premise); or never record S8 (the
    /// 900.0 arm, red on the stub).
    @Test func theUnendedTurnIsRecordedExactlyAtTheStoredDrop() throws {
        let open = PaneAttentionSignal().then(Fx.ups("p"), at: 0)

        let justUnder = open.then(Self.sessionStart(), at: 899.999)
        try #require(justUnder.activePromptID == "p", "premise: an event 899.999 s after the turn started dropped it")
        #expect(justUnder.unendedStaleTurn == nil, "S8 was recorded without a stored drop (899.999 s)")

        let atEdge = open.then(Self.sessionStart(), at: 900)
        try #require(atEdge.activePromptID == nil, "premise: an event exactly 900 s after the turn started did not drop it")
        #expect(atEdge.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "the stored drop at exactly 900 s recorded no S8")

        let stepBack = open.then(Self.sessionStart(), at: -100)
        try #require(stepBack.activePromptID == "p", "premise: an event stamped before setAt dropped the turn")
        #expect(stepBack.unendedStaleTurn == nil, "S8 was recorded for an event stamped before setAt")
    }

    /// **Row AR15 (D10, step A3).** `clearingKeyedBackgroundPrompts(
    /// submittedAt:)` at t0+20 over keyed entries a1@0 (20 s old), a3@10
    /// (exactly 10.0 s, meets `>= 10`) and a2@15 (5 s), the unattributed entry
    /// @0, and a hold stamped at t0+16: a1 and a3 are removed; a2, the
    /// unattributed entry, the hold, needs-you, the agent map and the main
    /// turn are untouched.
    ///
    /// Production edit that makes this fail: return `self` (the stub); drop
    /// the skew or use `> 10` (a2 or a3); clear the unattributed entry or the
    /// hold; or clear anything else on the signal.
    @Test func theHumanPromptClearRemovesOnlyOldKeyedEntries() throws {
        let a2 = Fx.b
        let a3 = "a3c0ffee000000003"
        let stopper = "a4c0ffee000000004"
        let tracked = [Fx.run(Self.a1), Fx.run(a2), Fx.run(a3), Fx.run(stopper)]
        let signal = PaneAttentionSignal()
            .then(Fx.ups("p1"), at: -10)
            .then(Fx.start(Self.a1), at: -9)
            .then(Fx.start(a2), at: -8)
            .then(Fx.start(a3), at: -7)
            .then(Fx.start(stopper), at: -6)
            .then(Fx.stop("p1", tracked), at: -5)
            .then(Self.permissionNotification(), at: 0)
            .then(Self.agentPermission(Self.a1), at: 0)
            .then(Self.agentPermission(a3), at: 10)
            .then(Self.agentPermission(a2), at: 15)
            .then(Fx.agentStop(stopper, tracked), at: 16)
        let expectedBefore: [String: Date] = [Self.a1: Fx.at(0), a2: Fx.at(15), a3: Fx.at(10), PaneAttentionSignal.unattributedBackgroundPromptKey: Fx.at(0)]
        try #require(signal.pendingBackgroundPrompts == expectedBefore, "premise: the four entries were recorded at their raise times")
        try #require(signal.lastBackgroundAgentStopAt == Fx.at(16), "premise: the stopper's stop set the hold at t0+16")
        try #require(signal.activePromptID == nil, "premise: no main turn is open")

        let cleared = signal.clearingKeyedBackgroundPrompts(submittedAt: Fx.at(20))
        let expectedAfter: [String: Date] = [a2: Fx.at(15), PaneAttentionSignal.unattributedBackgroundPromptKey: Fx.at(0)]
        #expect(cleared.pendingBackgroundPrompts == expectedAfter, "the clear did not remove exactly the keyed entries at least 10 s old")
        #expect(cleared.lastBackgroundAgentStopAt == Fx.at(16), "the clear touched the hold")
        #expect(cleared.needsYouSince == signal.needsYouSince, "the clear touched needs-you")
        #expect(cleared.agents == signal.agents, "the clear touched the agent map")
        #expect(cleared.activePromptID == nil, "the clear opened a main turn")
    }

    // MARK: - Review finding 11: StopFailure carries the S1/S2 evidence

    /// **Review finding 11, main arm (B09).** A main `StopFailure` (the event
    /// Claude Code fires instead of `Stop` on an API error) of turn p2 whose
    /// `background_tasks` snapshot omits a1 clears a1's keyed prompt raised
    /// at t0+10, at t0+20 (10.0 s, meets `>= 10`). Paired refusal: the same
    /// event at t0+15 (5 s, inside the skew) leaves it pending, so the
    /// positive arm clears because of the snapshot rule and age, not
    /// because StopFailure clears everything.
    ///
    /// Production edit that makes this fail: drop `StopFailure` from
    /// `isMainStop` in `applyBackgroundPromptStep` (the B09 mutation), so a
    /// ghost keyed prompt survives the failed turn's own snapshot.
    @Test func aMainStopFailureSnapshotOmittingTheAgentClearsItsPrompt() throws {
        let raised = try Self.raisedByA1()
        try #require(raised.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "premise: the raise recorded a pending prompt for a1")
        let failed = HookEvent(hookEventName: "StopFailure", promptID: "p2", backgroundTasks: [])

        let early = raised.then(Fx.ups("p2"), at: 12).then(failed, at: 15)
        try #require(early.activePromptID == nil, "premise: the StopFailure ended turn p2 (early arm)")
        #expect(early.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "a main StopFailure snapshot 5 s after the raise cleared the prompt")

        let late = raised.then(Fx.ups("p2"), at: 12).then(failed, at: 20)
        try #require(late.activePromptID == nil, "premise: the StopFailure ended turn p2")
        #expect(late.pendingBackgroundPrompts[Self.a1] == nil, "a main StopFailure snapshot omitting a1 10 s after its raise did not clear the prompt")
    }

    /// **Review finding 11, agent arm (B08).** a1's own agent-carrying
    /// `StopFailure` at t0+15 (5 s after the raise, inside the skew, so only
    /// the agent-stop rule can clear it) clears a1's prompt and sets the hold
    /// at t0+15, exactly as `SubagentStop` does (IR6). Premise: the event
    /// stopped a1 and left the main turn alone.
    ///
    /// Production edit that makes this fail: drop `StopFailure` from
    /// `isAgentStop` in `applyBackgroundPromptStep` (the B08 mutation): the
    /// prompt stays pending and no hold is set.
    @Test func anAgentStopFailureClearsItsPromptAndStartsTheHold() throws {
        let visited = try Self.raisedByA1().discharged()
        try #require(visited.pendingBackgroundPrompts[Self.a1] == Fx.at(10), "premise: the raise recorded a pending prompt for a1")
        try #require(visited.lastBackgroundAgentStopAt == nil, "premise: no hold before the stop")
        let failed = HookEvent(hookEventName: "StopFailure", promptID: "p1", agentID: Self.a1, backgroundTasks: [Fx.run(Self.a1)])

        let stopped = visited.then(failed, at: 15)
        try #require(stopped.agents[Self.a1]?.isRunning == false, "premise: the agent-carrying StopFailure stopped a1")
        #expect(stopped.pendingBackgroundPrompts[Self.a1] == nil, "an agent's StopFailure left its prompt pending")
        #expect(stopped.lastBackgroundAgentStopAt == Fx.at(15), "a started agent's StopFailure set no hold")
    }

    // MARK: - Amendment 2, D13: the idle_prompt evidence contract (pure)

    /// The main session id every contract arm uses unless the arm changes it.
    nonisolated static let mainSession = UUID(uuidString: "00000002-abcd-4000-8000-000000000002") ?? UUID()

    /// One arm of `idlePromptEndedTurnID`'s contract: each changes one input
    /// from the `ending` shape (Claude, `Notification` `idle_prompt`, no agent
    /// id, `sessionID == mainSessionID`, open turn p set at t0, received at
    /// t0+70).
    nonisolated enum EvidenceArm: String, Sendable, CaseIterable {
        case ending, emptyAgentID, staleRecorded, atSkew
        case justUnder, negativeElapsed, codex, otherEventName, otherType, nilType, agentID
        case nilEventSession, nilMainSession, bothSessionsNil, mismatchedSession, noOpenTurn

        /// The id the contract returns: p for the four ending arms, nil for
        /// every other.
        var expected: String? {
            switch self {
            case .ending, .emptyAgentID, .staleRecorded, .atSkew: return "p"
            default: return nil
            }
        }
    }

    /// **Amendment 2 signature contract for `idlePromptEndedTurnID` (rows
    /// AE1-AE7, pure half).** The function returns `unendedMainPromptID`
    /// exactly when kind is Claude, the event is a `Notification` of type
    /// `idle_prompt`, the agent id is nil or empty, the event's session id is
    /// non-nil and equals `mainSessionID`, an open turn has a setAt, and
    /// `now - setAt >= 10`; nil otherwise. Evaluated on the post-event
    /// signal, as step B3 calls it. Arithmetic: `ending` 70 - 0 = 70;
    /// `staleRecorded` S8 (p, t0) read at 961 - 0 = 961; `atSkew` 10.0 - 0 =
    /// 10.0 (inclusive); `justUnder` 9.999 < 10; `negativeElapsed` turn at
    /// t0+100, received at t0, -100. The constant is pinned at 10.
    ///
    /// Production edit that makes this fail: the I10 stub (every ending arm
    /// returns nil: red on `ending`, `emptyAgentID`, `staleRecorded`,
    /// `atSkew`, value `nil`); treat an empty agent id as an agent; read
    /// `activePromptID` instead of `unendedMainPromptID`; use `>`; drop any
    /// one guard (the matching nil arm returns p); let `nil == nil` count as
    /// a session match (`bothSessionsNil`).
    @Test(arguments: EvidenceArm.allCases)
    func theIdlePromptEvidenceContract(arm: EvidenceArm) throws {
        #expect(PaneAttentionSignal.idlePromptEvidenceSkew == 10, "the idle_prompt evidence skew is not 10 s")
        var signal = PaneAttentionSignal()
        var kind: CLIKind = .claude
        var name = "Notification"
        var type: String? = "idle_prompt"
        var agentID: String?
        var promptID: String?
        var eventSession: UUID? = Self.mainSession
        var mainSession: UUID? = Self.mainSession
        var receivedAt: TimeInterval = 70
        switch arm {
        case .ending: break
        case .emptyAgentID: agentID = ""
        case .staleRecorded:
            signal = signal.then(Fx.ups("p"), at: 0).then(HookEvent(hookEventName: "SessionStart"), at: 901)
            try #require(signal.activePromptID == nil, "premise: the stored backstop dropped p")
            try #require(signal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(0)), "premise: S8 recorded (p, t0)")
            receivedAt = 961
        case .atSkew: receivedAt = 10.0
        case .justUnder: receivedAt = 9.999
        case .negativeElapsed:
            signal = signal.then(Fx.ups("p"), at: 100)
            receivedAt = 0
        case .codex: kind = .codex
        case .otherEventName:
            // Same prompt id, so the post-event signal keeps turn p open and
            // only the event-name check can return nil.
            name = "PreToolUse"
            promptID = "p"
        case .otherType: type = "agent_completed"
        case .nilType: type = nil
        case .agentID: agentID = Self.a1
        case .nilEventSession: eventSession = nil
        case .nilMainSession: mainSession = nil
        case .bothSessionsNil:
            eventSession = nil
            mainSession = nil
        case .mismatchedSession: eventSession = UUID(uuidString: "00000003-abcd-4000-8000-000000000003")
        case .noOpenTurn:
            signal = signal.then(Fx.ups("p"), at: 0).then(Fx.stop("p", []), at: 5)
            try #require(signal.unendedMainPromptID == nil, "premise: no main turn is open")
        }
        if arm != .staleRecorded && arm != .negativeElapsed && arm != .noOpenTurn {
            signal = signal.then(Fx.ups("p"), at: 0, kind: kind)
        }
        if arm != .noOpenTurn {
            try #require(signal.unendedMainPromptID == "p", "premise: turn p is open")
            try #require(signal.openMainTurnSetAt != nil, "premise: the open turn has a setAt")
        }
        let event = HookEvent(hookEventName: name, sessionID: eventSession, promptID: promptID, agentID: agentID, notificationType: type)
        let post = signal.applying(event, kind: kind, at: Fx.at(receivedAt))
        if arm != .noOpenTurn {
            try #require(post.unendedMainPromptID == "p", "premise: the event itself did not end turn p")
        }
        #expect(post.idlePromptEndedTurnID(for: event, kind: kind, mainSessionID: mainSession, at: Fx.at(receivedAt)) == arm.expected, "idlePromptEndedTurnID broke its contract")
    }

    // MARK: - Merge fix M9 (row AR26): a stale main Stop touches neither S1 nor S8

    /// **Row AR26 arm (a), M9 (merged tree).** Turn q is active (UPS o@0,
    /// Stop o@1, UPS q@2), a1 starts at t0+3 and raises a `PermissionRequest`
    /// at t0+4, then a delayed main `Stop o` with snapshot `[]` arrives at
    /// t0+20. o is a known older prompt, so Delivery Input Safety's branch
    /// treats the Stop as stale; the S1 snapshot clear must skip it too.
    /// Expected `pendingBackgroundPrompts[a1] == at(4)`. Arithmetic: 20 - 4
    /// = 16 s, at least the 10 s skew, and a1 is absent from `[]`, so
    /// without the fix the entry is cleared (observed value nil).
    ///
    /// Predicted red at b22033e: the final `#expect` on
    /// `pendingBackgroundPrompts[a1]` fails with `nil` instead of `at(4)`;
    /// the stub predicate `#expect(!...)` also fails (stub returns true).
    ///
    /// Production edit that makes this fail: run the snapshot clear in
    /// `applyBackgroundPromptStep` for every main Stop, without the
    /// `mainStopBelongsToUnendedTurn` gate computed before the switch.
    @Test func aStaleMainStopSnapshotDoesNotClearAPendingAgentPrompt() throws {
        let before = PaneAttentionSignal()
            .then(Fx.ups("o"), at: 0)
            .then(Fx.stop("o", nil), at: 1)
            .then(Fx.ups("q"), at: 2)
            .then(Fx.start(Self.a1), at: 3)
            .then(Self.agentPermission(Self.a1), at: 4)
        try #require(before.activePromptID == "q", "premise: turn q is active")
        try #require(before.stoppedPromptIDs.contains("o"), "premise: o is a known older prompt")
        try #require(before.pendingBackgroundPrompts[Self.a1] == Fx.at(4), "premise: the raise recorded a pending prompt for a1 at t0+4")
        try #require(!before.mainStopBelongsToActiveTurn(promptID: "o"), "premise: Delivery Input Safety's predicate calls the Stop for o stale")
        #expect(!before.mainStopBelongsToUnendedTurn(promptID: "o"), "the merged predicate counted the Stop for o as belonging to the open turn q")

        let after = before.then(Fx.stop("o", []), at: 20)
        try #require(after.activePromptID == "q", "premise: the stale Stop left turn q active")
        #expect(after.pendingBackgroundPrompts[Self.a1] == Fx.at(4), "a stale main Stop's snapshot cleared a1's pending prompt")
    }

    /// **Row AR26 arm (b), M9 (merged tree).** UPS o@0, Stop o@1, UPS p@2,
    /// then a `SessionStart` at t0+903 (903 - 2 = 901, at least 900) drops p
    /// into S8 as (p, t0+2). A delayed main `Stop o` at t0+904 must leave S8
    /// as it was: o is known older than the open turn p
    /// (`activePromptID ?? unendedStaleTurn?.promptID`). Predicate premises:
    /// o does not belong, p, nil and a never-seen id do.
    ///
    /// Predicted red at b22033e: the `unendedStaleTurn` `#expect` fails with
    /// `nil` instead of `UnendedStaleTurn(p, t0+2)` (step A1 clears S8 on any
    /// main Stop); the stub predicate `#expect(!...)` also fails.
    ///
    /// Production edit that makes this fail: clear S8 on every main
    /// `Stop`/`StopFailure` regardless of `mainStopBelongsToUnendedTurn`; or
    /// compute the predicate after the switch (o is then in
    /// `stoppedPromptIDs` and the answer flips); or compare against
    /// `activePromptID` alone (nil here, so o would belong).
    @Test func aStaleMainStopDoesNotClearTheUnendedStaleTurn() throws {
        let before = PaneAttentionSignal()
            .then(Fx.ups("o"), at: 0)
            .then(Fx.stop("o", nil), at: 1)
            .then(Fx.ups("p"), at: 2)
            .then(Self.sessionStart(), at: 903)
        let s8 = UnendedStaleTurn(promptID: "p", setAt: Fx.at(2))
        try #require(before.activePromptID == nil, "premise: the stored backstop dropped p")
        try #require(before.unendedStaleTurn == s8, "premise: S8 holds (p, t0+2)")
        try #require(before.stoppedPromptIDs.contains("o"), "premise: o is recorded stopped")
        #expect(!before.mainStopBelongsToUnendedTurn(promptID: "o"), "the Stop for o was counted as belonging to the unended turn p")
        #expect(before.mainStopBelongsToUnendedTurn(promptID: "p"), "the Stop for p was counted as stale")
        #expect(before.mainStopBelongsToUnendedTurn(promptID: nil), "a Stop with no prompt id was counted as stale")
        #expect(before.mainStopBelongsToUnendedTurn(promptID: "never-seen"), "a Stop for an unseen id was counted as stale")

        let after = before.then(Fx.stop("o", nil), at: 904)
        #expect(after.unendedStaleTurn == s8, "a stale main Stop cleared the unended stale turn")
    }

    /// **Row AR26 arm (c), the positive.** The same pre-state as arm (b): a
    /// main `Stop p` at t0+904 ends the unended turn and clears S8; so does
    /// a `Stop` with no prompt id (liveness, the permit for the refusal).
    ///
    /// Green by design at b22033e: the current step A1 clears S8 on every
    /// main Stop. It proves the setup in arm (b) can clear, and fails if a
    /// fix over-skips.
    ///
    /// Production edit that makes this fail: skip the S8 clear for every
    /// main Stop (the over-fix), or treat the matching id as stale.
    @Test func aMainStopForTheUnendedTurnOrWithNoIdClearsIt() throws {
        let before = PaneAttentionSignal()
            .then(Fx.ups("o"), at: 0)
            .then(Fx.stop("o", nil), at: 1)
            .then(Fx.ups("p"), at: 2)
            .then(Self.sessionStart(), at: 903)
        try #require(before.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: Fx.at(2)), "premise: S8 holds (p, t0+2)")
        #expect(before.then(Fx.stop("p", nil), at: 904).unendedStaleTurn == nil, "a main Stop for p left S8 set")
        let noID = before.then(HookEvent(hookEventName: "Stop"), at: 904)
        #expect(noID.unendedStaleTurn == nil, "a main Stop with no prompt id left S8 set")
    }
}

extension PaneAttentionSignal {
    /// `applying(_:kind:at:)` at `BackgroundAgentFixture.t0 + offset`,
    /// Claude by default.
    fileprivate func then(_ event: HookEvent, at offset: TimeInterval, kind: CLIKind = .claude) -> PaneAttentionSignal {
        applying(event, kind: kind, at: BackgroundAgentFixture.at(offset))
    }
}
