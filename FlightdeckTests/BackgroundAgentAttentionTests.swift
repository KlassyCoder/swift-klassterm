import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Background Agent Attention (plan 2026-09-25), the pure half: every
/// agent (A), Done (D), notification (N) and parser (P) row of the plan's
/// section 3 whose subject is `PaneAttentionSignal`, `HookEvent` or the
/// rail indicator values, driven as values with an explicit clock. No
/// `PaneSession`, no router, no sleeps; the ordering and race rows (3.6,
/// R1-R12) apply their events in the adversarial order directly.
///
/// **Expected values have independent provenance.** Times are `t0` plus a
/// literal offset (the same `Date` the test hands `applying` as `now`, so a
/// `doneSince`/`lastEventAt` equality names the event that must have
/// written it). Agent ids are the probe's literal ids. Snapshots are typed
/// `SubagentSnapshot` literals with the arithmetic in a comment. Nothing
/// expected is computed by the function under test.
///
/// **The probe facts these fixtures encode** ([V probe], Claude Code
/// 2.1.280, plan section 0.1): a `background_tasks` entry's `id` equals the
/// agent's own `agent_id`; a `SubagentStop`'s snapshot still lists the
/// STOPPING agent itself as `running`; a helper `SubagentStop` carries
/// `agent_type: ""`; `[]` once every agent finished.
@MainActor
@Suite("Background agent attention")
struct BackgroundAgentAttentionTests {
    typealias Fx = BackgroundAgentFixture

    // MARK: - A1, A2: Working from agents

    /// **Row A1.** A `SubagentStart` alone, with no main turn, reads
    /// Working and tracks exactly that agent.
    ///
    /// Production edit that makes this fail: leave `SubagentStart` in the
    /// `default:` arm (no tracking); or make `isWorking(at:)` read the main
    /// turn only.
    @Test func subagentStartAloneReadsWorking() throws {
        let signal = PaneAttentionSignal().step(Fx.start(Fx.a), at: 0)

        #expect(signal.isWorking(at: Fx.at(0)), "a running subagent alone does not read Working")
        #expect(signal.runningAgentIDs(at: Fx.at(0)) == [Fx.a])
        #expect(signal.activePromptID == nil, "SubagentStart opened the main turn")
        let tracked = try #require(signal.agents[Fx.a], "SubagentStart did not track the agent")
        #expect(tracked.isRunning)
        #expect(tracked.hasStarted)
        #expect(tracked.lastEventAt == Fx.at(0))
        #expect(tracked.stoppedAt == nil)
    }

    /// **Row A2, fixtures R1 and R2.** The main `Stop` of the turn that
    /// launched agent A, whose snapshot lists A running, keeps the pane
    /// Working with no Done, in either delivery order of A's `SubagentStart`
    /// and that `Stop`. In R1 (Stop first) the snapshot adopts A; the late
    /// Start then finds A already running and adds no second entry.
    ///
    /// Production edit that makes this fail: skip *apply snapshot* on a
    /// main `Stop` (R1 then reads idle and Done); or set Done on a main
    /// `Stop` regardless of the snapshot.
    @Test func mainStopWithARunningAgentStaysWorkingInEitherOrder() {
        // R1: UPS(p1)@t0, stop(p1,[run(A)])@t0+1, S(A)@t0+2.
        let r1Stopped = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 1)
        #expect(r1Stopped.activePromptID == nil, "premise: the main turn ended")
        #expect(r1Stopped.isWorking(at: Fx.at(1)), "R1: the snapshot did not adopt the running agent")
        #expect(r1Stopped.runningAgentIDs(at: Fx.at(1)) == [Fx.a])
        #expect(r1Stopped.doneSince == nil, "R1: Done was set while an agent runs")

        let r1Started = r1Stopped.step(Fx.start(Fx.a), at: 2)
        #expect(r1Started.agents.count == 1, "R1: the late Start added a second entry")
        #expect(r1Started.runningAgentIDs(at: Fx.at(2)) == [Fx.a])
        #expect(r1Started.doneSince == nil)

        // R2: UPS(p1)@t0, S(A)@t0+0.5, stop(p1,[run(A)])@t0+1.
        let r2 = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 0.5)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 1)
        #expect(r2.isWorking(at: Fx.at(1)), "R2: the main Stop ended Working with an agent running")
        #expect(r2.runningAgentIDs(at: Fx.at(1)) == [Fx.a])
        #expect(r2.doneSince == nil, "R2: Done was set while an agent runs")
    }

    /// **Row A3, SP5.** An agent's `PreToolUse` never opens the main turn:
    /// not when its `prompt_id` is un-stopped and nothing is active (the
    /// shape the old adopt branch WOULD take), and not for the stopped
    /// parent turn. It refreshes the agent instead, quantised to 60 s:
    /// S(A)@t0+1, then T(A)@t0+70 is 69 s later, so `lastEventAt` moves.
    ///
    /// Production edit that makes this fail: remove the `A == nil` gate on
    /// the `PreToolUse`/`PermissionRequest` adopt branch (SP5's named
    /// falsifier); or stop refreshing an agent on its own tool calls.
    @Test func agentPreToolUseNeverAdoptsTheMainTurn() {
        // Un-stopped prompt id, nothing active: the discriminating shape.
        let fresh = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.tool(Fx.a, prompt: "p9"), at: 1)
        #expect(fresh.activePromptID == nil, "an agent's PreToolUse adopted its prompt id as the main turn")
        #expect(fresh.isWorking(at: Fx.at(1)), "positive: the agent itself keeps the pane Working")

        // The stopped parent turn.
        let parent = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 2)
            .step(Fx.tool(Fx.a, prompt: "p1"), at: 70)
        #expect(parent.activePromptID == nil)
        #expect(parent.agents[Fx.a]?.lastEventAt == Fx.at(70), "the agent's PreToolUse did not refresh it after 69 s")
    }

    // MARK: - R10: the probe's exact shape (A4, A36, A37, SP14)

    /// **Row A4, fixture R10, SP14.** The probe's exact sequence: two
    /// agents launched, the main `Stop` lists both running; A's own stop
    /// lists A and B running; B's own stop lists only B. Working holds
    /// through A's stop and ends at B's, which is Done at t0+90.
    ///
    /// Snapshot arithmetic: at A's stop, entries {A, B} minus A's own = {B},
    /// unfinished 1 (no Done). At B's stop, {B} minus B's own = {},
    /// unfinished 0 (Done).
    ///
    /// Production edit that makes this fail: compute the snapshot with
    /// `excluding: nil` in the `SubagentStop` case (unfinished stays 1 at
    /// B's stop, so Done is never set, and B is re-adopted from its own
    /// stop so it keeps spinning).
    @Test func theLastAgentsStopIsDoneDespiteListingItself() {
        let launched = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .step(Fx.start(Fx.b), at: 1.2)
            .step(Fx.stop("p1", [Fx.run(Fx.a), Fx.run(Fx.b)]), at: 2)
        #expect(launched.isWorking(at: Fx.at(2)))
        #expect(launched.runningAgentIDs(at: Fx.at(2)) == [Fx.a, Fx.b])
        #expect(launched.doneSince == nil)

        let aStopped = launched.step(Fx.agentStop(Fx.a, [Fx.run(Fx.a), Fx.run(Fx.b)]), at: 60)
        #expect(aStopped.runningAgentIDs(at: Fx.at(60)) == [Fx.b])
        #expect(aStopped.isWorking(at: Fx.at(60)))
        #expect(aStopped.doneSince == nil, "Done was set with B still running")

        let bStopped = aStopped.step(Fx.agentStop(Fx.b, [Fx.run(Fx.b)]), at: 90)
        #expect(bStopped.runningAgentIDs(at: Fx.at(90)) == [])
        #expect(bStopped.isWorking(at: Fx.at(90)) == false, "B's own snapshot entry kept it Working")
        #expect(bStopped.doneSince == Fx.at(90), "the last agent's stop, listing itself, did not set Done")

        // The pure half, with the same probe entries.
        #expect(PaneAttentionSignal.subagentSnapshot([Fx.run(Fx.a), Fx.run(Fx.b)], excluding: Fx.a) == SubagentSnapshot(runningIDs: [Fx.b], unfinishedCount: 1))
        #expect(PaneAttentionSignal.subagentSnapshot([Fx.run(Fx.b)], excluding: Fx.b) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))
    }

    /// **Row A36, SP14.** A single agent's own stop lists itself running:
    /// the entry is excluded, the agent is not re-adopted, and (it was the
    /// only thing running, main idle) the pane is Done at the stop.
    ///
    /// Production edit that makes this fail: pass `excluding: nil` in the
    /// `SubagentStop` case; or run *adopt* before *stop* so the stopping
    /// agent is refreshed from its own entry.
    @Test func aStopsOwnSnapshotEntryIsIgnored() {
        let started = PaneAttentionSignal().step(Fx.start(Fx.a), at: 0)
        #expect(started.runningAgentIDs(at: Fx.at(0)) == [Fx.a], "premise: A is running")

        let stopped = started.step(Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), at: 5)
        #expect(stopped.agents[Fx.a]?.isRunning == false, "A was re-adopted from its own stop's snapshot")
        #expect(stopped.agents[Fx.a]?.stoppedAt == Fx.at(5))
        #expect(stopped.runningAgentIDs(at: Fx.at(5)) == [])
        #expect(stopped.doneSince == Fx.at(5))

        // {A} minus A's own entry: nothing running, nothing unfinished.
        #expect(PaneAttentionSignal.subagentSnapshot([Fx.run(Fx.a)], excluding: Fx.a) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))
    }

    /// **Row A37.** The earlier agent's stop (the probe's af526f6f stop,
    /// listing both) stops A, keeps B, and withholds Done.
    ///
    /// Production edit that makes this fail: have a `SubagentStop` clear
    /// every tracked agent; or set Done on any agent stop with the main
    /// turn idle regardless of the snapshot.
    @Test func anEarlierAgentsStopKeepsTheOtherRunning() {
        let signal = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.start(Fx.b), at: 1)
            .step(Fx.agentStop(Fx.a, [Fx.run(Fx.a), Fx.run(Fx.b)]), at: 60)

        #expect(signal.runningAgentIDs(at: Fx.at(60)) == [Fx.b])
        #expect(signal.isWorking(at: Fx.at(60)))
        #expect(signal.agents[Fx.a]?.isRunning == false)
        #expect(signal.doneSince == nil, "Done was set while B still runs")
    }

    // MARK: - A5, A6, A7

    /// **Row A5, fixture R6.** The `<task-notification>` turn's `Stop`
    /// (snapshot `[]`) is delivered BEFORE the agent's own late
    /// `SubagentStop`. The `[]` reconciles A away and sets Done at t0+101;
    /// the late stop (listing only A itself) finds nothing running, writes
    /// no second Done, and leaves the pane Done.
    ///
    /// Production edit that makes this fail: skip the reconcile step of
    /// *apply snapshot* (A stays running, no Done); or let a stop for an
    /// agent that was not running rewrite `doneSince`.
    @Test func theNotificationTurnEndsInDone() {
        let launched = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 2)
        #expect(launched.isWorking(at: Fx.at(2)), "premise: A keeps the pane Working after the launching turn")

        let notified = launched
            .step(Fx.ups("p2"), at: 100)
            .step(Fx.stop("p2", []), at: 101)
        #expect(notified.runningAgentIDs(at: Fx.at(101)) == [], "the [] snapshot did not reconcile A away")
        #expect(notified.isWorking(at: Fx.at(101)) == false)
        #expect(notified.doneSince == Fx.at(101))

        let late = notified.step(Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), at: 102)
        #expect(late.doneSince == Fx.at(101), "the late SubagentStop rewrote or cleared Done")
        #expect(late.runningAgentIDs(at: Fx.at(102)) == [])
        #expect(late.isWorking(at: Fx.at(102)) == false)
    }

    /// **Row A6.** An older CLI (no `background_tasks` field): the last
    /// running agent's stop, main idle, is Done from the tracked set alone.
    ///
    /// Production edit that makes this fail: require a snapshot to set
    /// Done on `SubagentStop` (treating `nil` as "unknown, withhold").
    @Test func lastAgentStopIsDoneWhenNoSnapshotExists() {
        let started = PaneAttentionSignal().step(Fx.start(Fx.a), at: 0)
        #expect(started.isWorking(at: Fx.at(0)), "premise: A is running")

        let stopped = started.step(Fx.agentStop(Fx.a, nil), at: 30)
        #expect(stopped.isWorking(at: Fx.at(30)) == false)
        #expect(stopped.doneSince == Fx.at(30))
    }

    /// **Row A7.** An agent's stop while the main turn is open is not Done;
    /// the main turn's own `Stop` then is.
    ///
    /// Production edit that makes this fail: drop D1 (no Done at the main
    /// `Stop`, the last assertion); skip recording the stop for a running
    /// agent (`stoppedAt` stays nil); or let an agent's `SubagentStop` end
    /// the main turn (`isWorking` false at t0+5). Corrected at Amendment 1
    /// F5: dropping "main not fresh-active" from D2 alone does NOT fail
    /// this, because step 3 ("Working clears Done") clears a Done written
    /// while the main turn is open in the same call; only that edit AND
    /// dropping step 3 together make `doneSince == nil` at t0+5 fail.
    @Test func anAgentStopMidTurnIsNotDone() {
        let midTurn = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .step(Fx.agentStop(Fx.a, nil), at: 5)
        #expect(midTurn.isWorking(at: Fx.at(5)), "the main turn is still open")
        #expect(midTurn.doneSince == nil, "an agent's stop set Done mid-turn")
        #expect(midTurn.agents[Fx.a]?.stoppedAt == Fx.at(5), "positive: A's stop was recorded")

        let ended = midTurn.step(Fx.stop("p1", []), at: 10)
        #expect(ended.doneSince == Fx.at(10))
    }

    // MARK: - A8: helper stops (R11)

    /// **Row A8, fixture R11.** A helper's `SubagentStop` (never started,
    /// `agent_type: ""`) whose snapshot lists the real agents running:
    /// the helper is recorded stopped (so its own late Start is refused),
    /// A and B keep running, no Done. Second variant: with A and B not yet
    /// tracked, the helper's snapshot adopts both.
    ///
    /// Production edit that makes this fail: skip *apply snapshot* on a
    /// `SubagentStop` (variant two stays idle); set Done on any agent stop
    /// (the helper was never running); or gate agent handling on a
    /// non-empty `agent_type`.
    @Test func aHelperStopKeepsTheRealAgentsRunning() throws {
        let launched = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .step(Fx.start(Fx.b), at: 1.2)
            .step(Fx.stop("p1", [Fx.run(Fx.a), Fx.run(Fx.b)]), at: 2)
        let helped = launched.step(Fx.agentStop(Fx.h, [Fx.run(Fx.a), Fx.run(Fx.b)], agentType: ""), at: 30)

        #expect(helped.runningAgentIDs(at: Fx.at(30)) == [Fx.a, Fx.b])
        #expect(helped.doneSince == nil, "a helper that never ran set Done")
        let helper = try #require(helped.agents[Fx.h], "the helper's stop was not recorded")
        #expect(helper.isRunning == false)
        #expect(helper.hasStarted == false)
        #expect(helper.stoppedAt == Fx.at(30))

        // Variant: nothing tracked beforehand.
        let adopted = PaneAttentionSignal().step(Fx.agentStop(Fx.h, [Fx.run(Fx.a), Fx.run(Fx.b)], agentType: ""), at: 0)
        #expect(adopted.runningAgentIDs(at: Fx.at(0)) == [Fx.a, Fx.b], "the helper's snapshot did not adopt the listed agents")
        #expect(adopted.isWorking(at: Fx.at(0)))
        #expect(adopted.doneSince == nil)
    }

    // MARK: - A9-A12, A29, A38: the stop grace

    /// **Row A9, fixture R5, SP3.** A Monitor wake reuses the agent id: a
    /// `SubagentStart` 30 s after the stop re-tracks it.
    ///
    /// Production edit that makes this fail: refuse a start for any id with
    /// a recorded stop, regardless of age.
    @Test func aMonitorWakeRetracksTheAgent() {
        let stopped = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 10)
        #expect(stopped.isWorking(at: Fx.at(10)) == false, "premise: A stopped")

        let woke = stopped.step(Fx.start(Fx.a), at: 40)
        #expect(woke.isWorking(at: Fx.at(40)), "the wake 30 s after the stop was refused")
        #expect(woke.runningAgentIDs(at: Fx.at(40)) == [Fx.a])
        #expect(woke.doneSince == nil, "Working did not clear Done")
    }

    /// **Row A10, SP3.** A wake inside the grace (Start at stop+5) is
    /// refused; A's next evidence at stop+10 re-tracks it.
    ///
    /// Production edit that makes this fail: refuse regardless of age
    /// (the second half); or drop the grace check from *start* (the first).
    @Test func aWakeInsideTheGraceIsRefusedAndTheNextEventAfterItRetracks() {
        let refused = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 10)
            .step(Fx.start(Fx.a), at: 15)
        #expect(refused.isWorking(at: Fx.at(15)) == false, "a Start 5 s after the stop re-tracked the agent")
        #expect(refused.agents[Fx.a]?.stoppedAt == Fx.at(10), "positive: the stop record the refusal rests on")

        let retracked = refused.step(Fx.tool(Fx.a), at: 20)
        #expect(retracked.isWorking(at: Fx.at(20)), "A's first event 10 s after the stop did not re-track it")
        #expect(retracked.runningAgentIDs(at: Fx.at(20)) == [Fx.a])
    }

    /// **Row A11, fixture R3, SP2.** A late `PreToolUse` 1 s after the
    /// agent's stop does not resurrect it; one 10 s after does.
    ///
    /// Production edit that makes this fail: drop the grace check from
    /// *note activity*; or (under today's machine) let the agent's
    /// `PreToolUse` adopt `p1` as the main turn.
    @Test func aLatePreToolUseInsideTheGraceDoesNotResurrect() {
        let late = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 5)
            .step(Fx.tool(Fx.a), at: 6)
        #expect(late.isWorking(at: Fx.at(6)) == false, "a PreToolUse inside the grace resurrected Working")
        #expect(late.activePromptID == nil)

        let after = late.step(Fx.tool(Fx.a), at: 15)
        #expect(after.isWorking(at: Fx.at(15)), "positive: evidence after the grace re-tracks A")
    }

    /// **Row A12, fixture R4, SP2.** A `SubagentStop` delivered before its
    /// own `SubagentStart`: the late Start (1 s later) is refused. The stop
    /// record is kept for the grace; a Start after it is accepted.
    ///
    /// Production edit that makes this fail: drop the grace check from
    /// *start*; or skip recording a stop for an untracked id.
    @Test func aLateStartInsideTheGraceDoesNotResurrect() {
        let stopFirst = PaneAttentionSignal().step(Fx.agentStop(Fx.a, nil), at: 5)
        #expect(stopFirst.agents[Fx.a]?.stoppedAt == Fx.at(5), "an untracked agent's stop was not recorded")
        #expect(stopFirst.agents[Fx.a]?.hasStarted == false)
        #expect(stopFirst.doneSince == nil, "a stop for an agent that never ran set Done")

        let lateStart = stopFirst.step(Fx.start(Fx.a), at: 6)
        #expect(lateStart.isWorking(at: Fx.at(6)) == false, "a Start 1 s after its own stop resurrected the agent")

        let afterGrace = stopFirst.step(Fx.start(Fx.a), at: 16)
        #expect(afterGrace.isWorking(at: Fx.at(16)), "positive: a Start after the grace is accepted")
    }

    /// **Row A29.** The grace boundary is inclusive at 10 s: evidence at
    /// stoppedAt+9.999 is refused, at stoppedAt+10 re-tracks.
    ///
    /// Production edit that makes this fail: compare `>` instead of `>=`
    /// (the t0+15 arm), or use a grace other than 10 s.
    @Test func theGraceBoundaryIsInclusiveAtTen() {
        let stopped = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 5)
        #expect(PaneAttentionSignal.agentStopGrace == 10, "premise: the plan's grace")

        let justInside = stopped.step(Fx.tool(Fx.a), at: 14.999)
        #expect(justInside.isWorking(at: Fx.at(14.999)) == false, "evidence at stop+9.999 s re-tracked")

        let atBoundary = stopped.step(Fx.tool(Fx.a), at: 15)
        #expect(atBoundary.isWorking(at: Fx.at(15)), "evidence at exactly stop+10 s was refused")
    }

    /// **Gap 1 (mutation B8).** The grace boundary in `start(_:at:)` is
    /// inclusive at exactly `agentStopGrace` (10 s), matching the edge
    /// `theGraceBoundaryIsInclusiveAtTen` already pins for `noteActivity`'s
    /// tool-event path: a `SubagentStart` exactly stop+10 re-tracks the
    /// agent. Paired negative: a `SubagentStart` at stop+9.999 is refused.
    ///
    /// Production edit that makes this fail: compare `<=` instead of `<`
    /// against `agentStopGrace` in `start(_:at:)`'s grace check (mutation
    /// B8) - the exact boundary is then refused and `atBoundary` stays not
    /// running.
    @Test func aSubagentStartExactlyAtTheGraceEdgeRetracks() {
        let stopped = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 5)
        #expect(stopped.agents[Fx.a]?.stoppedAt == Fx.at(5), "premise: A's stop is recorded at t0+5")
        #expect(PaneAttentionSignal.agentStopGrace == 10, "premise: the plan's grace")

        let atBoundary = stopped.step(Fx.start(Fx.a), at: 15)
        #expect(atBoundary.isWorking(at: Fx.at(15)), "a SubagentStart exactly at the grace edge (stop+10) was refused")
        #expect(atBoundary.runningAgentIDs(at: Fx.at(15)) == [Fx.a])

        let insideGrace = stopped.step(Fx.start(Fx.a), at: 14.999)
        #expect(insideGrace.isWorking(at: Fx.at(14.999)) == false, "a SubagentStart 9.999 s after the stop retracked the agent")
        #expect(insideGrace.runningAgentIDs(at: Fx.at(14.999)) == [])
    }

    /// **Row A38, fixture R12 (adjusted, see the report), SP2.** A's stop
    /// lands mid-turn, then the OLDER main-`Stop` snapshot that still lists
    /// A running arrives 1 s later: A is not re-adopted inside the grace,
    /// but the stale entry still counts as unfinished, so Done is withheld
    /// and the pane reads neither Working nor Done. A later `[]` Stop is
    /// Done. The conservative direction: a stale snapshot can delay Done,
    /// never fabricate Working inside the grace.
    ///
    /// Fixture adjustment: the plan's R12 has no `UserPromptSubmit`, so
    /// A's stop (main idle, A the only agent) would itself set Done at
    /// t0+5 by D2 and the "`.idle`" it claims could not hold. The stale
    /// snapshot is a launching turn's `Stop`, which implies an open turn,
    /// so `UPS(p1)@t0` is added.
    ///
    /// Production edit that makes this fail: let *adopt* bypass the grace
    /// check (A runs again); or compute unfinished from the adopted set
    /// rather than the snapshot's entries (Done at t0+6).
    @Test func aSnapshotInsideTheGraceDoesNotResurrect() {
        let stale = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), at: 5)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 6)
        #expect(stale.runningAgentIDs(at: Fx.at(6)) == [], "the stale snapshot re-adopted A inside the grace")
        #expect(stale.isWorking(at: Fx.at(6)) == false)
        #expect(stale.doneSince == nil, "the stale snapshot's unfinished entry did not withhold Done")

        let later = stale.step(Fx.stop("p2", []), at: 100)
        #expect(later.doneSince == Fx.at(100))
    }

    // MARK: - A13, A14: lost Start, lost Stop

    /// **Row A13.** A lost `SubagentStart`: the agent's own `PreToolUse`
    /// never adds an unknown id (with the main turn idle it also does not
    /// open the turn); the next snapshot that lists it adopts it.
    ///
    /// Production edit that makes this fail: let *note activity* insert an
    /// unknown id; or skip *adopt* in *apply snapshot*.
    @Test func anAgentWithNoStartIsAdoptedByTheNextSnapshotOnly() {
        let idleTool = PaneAttentionSignal().step(Fx.tool(Fx.a, prompt: "px"), at: 0)
        #expect(idleTool.agents[Fx.a] == nil, "an unknown agent's PreToolUse added it")
        #expect(idleTool.isWorking(at: Fx.at(0)) == false, "an unknown agent's PreToolUse made the pane Working")

        let midTurn = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.tool(Fx.a), at: 1)
        #expect(midTurn.agents[Fx.a] == nil)

        let adopted = midTurn.step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 2)
        #expect(adopted.runningAgentIDs(at: Fx.at(2)) == [Fx.a], "the launching turn's snapshot did not adopt A")
        #expect(adopted.isWorking(at: Fx.at(2)))
        #expect(adopted.doneSince == nil)
    }

    /// **Row A14, SP16.** A lost `SubagentStop`: A runs until the next
    /// snapshot that omits it, which reconciles it to not running with NO
    /// grace (so a genuine later event re-tracks at once), and that Stop is
    /// Done.
    ///
    /// Production edit that makes this fail: skip the reconcile step (SP16's
    /// named falsifier); or record a grace `stoppedAt` on reconcile (the
    /// T(A) at t0+102 is then refused).
    @Test func aLostAgentStopIsReconciledByTheNextSnapshot() {
        let running = PaneAttentionSignal().step(Fx.start(Fx.a), at: 0)
        #expect(running.runningAgentIDs(at: Fx.at(50)) == [Fx.a], "premise: A runs")

        let reconciled = running
            .step(Fx.ups("p2"), at: 100)
            .step(Fx.stop("p2", []), at: 101)
        #expect(reconciled.runningAgentIDs(at: Fx.at(101)) == [])
        #expect(reconciled.agents[Fx.a]?.isRunning == false)
        #expect(reconciled.agents[Fx.a]?.stoppedAt == nil, "reconcile recorded a grace stop")
        #expect(reconciled.doneSince == Fx.at(101))

        let retracked = reconciled.step(Fx.tool(Fx.a), at: 102)
        #expect(retracked.isWorking(at: Fx.at(102)), "a reconciled agent's next event was refused")
    }

    // MARK: - A18-A20: foreground agents, Codex, shell

    /// **Row A18 (UNVERIFIED shape, [I]).** A foreground Agent-tool
    /// subagent inside one turn: Working throughout, no Done at the agent's
    /// stop (main open), exactly one Done, at the main `Stop`.
    ///
    /// Production edit that makes this fail: never set Done at a main
    /// `Stop` (`doneWrites` is empty); let the agent's `SubagentStop` end
    /// the main turn (not Working after it). Corrected at Amendment 1 F5: setting Done
    /// on the agent's stop without checking the main turn does NOT fail
    /// this on its own, because step 3 ("Working clears Done") clears it in
    /// the same call while the main turn is open; it fails only together
    /// with dropping step 3 (then `doneWrites` records t0+3 twice).
    @Test func aForegroundSubagentYieldsOneDoneAtTheMainStop() {
        var signal = PaneAttentionSignal()
        var doneWrites: [Date] = []
        let script: [(HookEvent, TimeInterval)] = [
            (Fx.ups("p1"), 0),
            (Fx.start(Fx.a), 1),
            (Fx.tool(Fx.a), 2),
            (Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), 3),
        ]
        for (event, offset) in script {
            signal = signal.step(event, at: offset)
            #expect(signal.isWorking(at: Fx.at(offset)), "not Working after \(event.hookEventName) at +\(offset)")
            if let done = signal.doneSince { doneWrites.append(done) }
        }
        signal = signal.step(Fx.stop("p1", []), at: 4)
        if let done = signal.doneSince { doneWrites.append(done) }

        #expect(doneWrites == [Fx.at(4)], "expected exactly one Done, at the main Stop")
    }

    /// **Rows A19 and D19, SP8.** On a Codex pane an `agent_id` and a
    /// `background_tasks` snapshot are both ignored: no agent is tracked,
    /// an agent-carrying tool call does not disturb the turn, the snapshot
    /// listing a running subagent does not withhold Done, an agent-carrying
    /// `Stop` is still the main `Stop` (A31 is Claude-only), and the next
    /// `UserPromptSubmit` clears Done.
    ///
    /// Production edit that makes this fail: drop the `kind == .claude`
    /// gate (the snapshot adopts `cx-1` and Done is withheld; the
    /// agent-carrying Stop is treated as an agent's stop); or restrict Done
    /// to Claude panes.
    @Test func codexIgnoresAgentIDAndStillGetsDone() {
        let codex = PaneAttentionSignal()
            .step(Fx.ups("t1"), at: 0, kind: .codex)
            .step(HookEvent(hookEventName: "SubagentStart", promptID: "t1", agentID: "cx-1"), at: 1, kind: .codex)
            .step(HookEvent(hookEventName: "PreToolUse", promptID: "t1", agentID: "cx-1"), at: 1, kind: .codex)
        #expect(codex.agents.isEmpty, "a Codex agent id was tracked")
        #expect(codex.activePromptID == "t1")

        let stopped = codex.step(Fx.stop("t1", [Fx.run("cx-1")]), at: 2, kind: .codex)
        #expect(stopped.doneSince == Fx.at(2), "a Codex Stop did not set Done")
        #expect(stopped.agents.isEmpty, "a Codex snapshot adopted an agent")
        #expect(stopped.isWorking(at: Fx.at(2)) == false)

        let next = stopped.step(Fx.ups("t2"), at: 3, kind: .codex)
        #expect(next.doneSince == nil, "a Codex UserPromptSubmit did not clear Done")

        let agentStop = PaneAttentionSignal()
            .step(Fx.ups("t5"), at: 0, kind: .codex)
            .step(HookEvent(hookEventName: "Stop", promptID: "t5", agentID: "cx-2"), at: 1, kind: .codex)
        #expect(agentStop.activePromptID == nil, "a Codex agent-carrying Stop did not end the turn")
        #expect(agentStop.doneSince == Fx.at(1))
    }

    /// **Row A20, SP8.** A `.shell` pane never gets Done and tracks no
    /// agents. Paired positive: the identical script on `.claude` is Done.
    ///
    /// Production edit that makes this fail: drop `kind != .shell` from D1
    /// (the shell arm), or never set Done (the Claude arm).
    @Test func aShellKindNeverGetsDone() {
        let shell = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0, kind: .shell)
            .step(Fx.stop("p1", []), at: 1, kind: .shell)
            .step(Fx.start(Fx.a), at: 2, kind: .shell)
        #expect(shell.doneSince == nil, "a shell pane got Done")
        #expect(shell.agents.isEmpty)

        let claude = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1)
        #expect(claude.doneSince == Fx.at(1), "positive: the same script on Claude is Done")
    }

    // MARK: - A23, A24: capacity

    /// **Row A23, SP10.** 32 running agents; one stops; a 33rd id evicts
    /// the non-running entry first. Second fixture: 32 running, a 33rd id
    /// evicts the running entry with the oldest `lastEventAt` (`id_0`,
    /// started at t0).
    ///
    /// Production edit that makes this fail: skip eviction (count 33);
    /// evict by insertion order or by id instead of by the rule.
    @Test func theAgentMapIsBoundedAndEvictsStoppedFirst() {
        #expect(PaneAttentionSignal.agentCapacity == 32, "premise: the plan's capacity")
        var full = PaneAttentionSignal()
        for i in 0..<32 {
            full = full.step(Fx.start("id_\(i)"), at: TimeInterval(i))
        }
        #expect(full.agents.count == 32, "premise: 32 agents tracked")

        let stopFirst = full
            .step(Fx.agentStop("id_3", nil), at: 40)
            .step(Fx.start("new"), at: 41)
        #expect(stopFirst.agents.count == 32)
        #expect(stopFirst.agents["id_3"] == nil, "the stopped entry was not the one evicted")
        #expect(stopFirst.agents["new"]?.isRunning == true)
        #expect(stopFirst.agents["id_0"]?.isRunning == true, "a running entry was evicted while a stopped one existed")

        let allRunning = full.step(Fx.start("new"), at: 41)
        #expect(allRunning.agents.count == 32)
        #expect(allRunning.agents["id_0"] == nil, "the oldest running entry was not the one evicted")
        #expect(allRunning.agents["id_1"]?.isRunning == true)
        #expect(allRunning.agents["new"]?.isRunning == true)
    }

    /// **Row A24 (accepted residual).** A stop record evicted inside its
    /// grace no longer refuses a late Start: the id comes back running.
    /// Pinned so the residual is a decision, not an accident.
    ///
    /// Production edit that makes this fail: keep evicted ids in a separate
    /// refusal list (a design change this row would then need updating
    /// for); or skip eviction.
    @Test func anEvictedStopRecordLetsALateStartBackAsDocumented() {
        var signal = PaneAttentionSignal()
        for i in 0..<32 {
            signal = signal.step(Fx.start("id_\(i)"), at: TimeInterval(i))
        }
        signal = signal
            .step(Fx.agentStop("id_3", nil), at: 40)
            .step(Fx.start("new"), at: 41)
        #expect(signal.agents["id_3"] == nil, "premise: id_3's stop record was evicted")

        let back = signal.step(Fx.start("id_3"), at: 42)
        #expect(back.agents["id_3"]?.isRunning == true)
        #expect(back.agents.count == 32)
    }

    // MARK: - A25-A28: staleness and refresh granularity

    /// **Row A25, SP4.** An agent silent for 900 s is pruned by the next
    /// event of any kind: not running, no grace, and NO Done. Paired
    /// positive: a real stop of a running agent is Done.
    ///
    /// Production edit that makes this fail: skip the agent prune step (A
    /// stays running); or set `doneSince` in the prune step (SP4's named
    /// falsifier).
    @Test func aStaleAgentIsPrunedWithoutDone() {
        let pruned = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 900)
        #expect(pruned.agents[Fx.a]?.isRunning == false, "the stale agent was not pruned")
        #expect(pruned.agents[Fx.a]?.stoppedAt == nil, "pruning recorded a grace stop")
        #expect(pruned.doneSince == nil, "staleness fabricated Done")

        let realStop = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 10)
        #expect(realStop.doneSince == Fx.at(10), "positive: a real stop is Done")
    }

    /// **Row A26.** With no event arriving at all, a stale agent reads not
    /// Working at read time: working at t0+899, not at t0+900.
    ///
    /// Production edit that makes this fail: have `isWorking(at:)` /
    /// `runningAgentIDs(at:)` read `isRunning` without the staleness check.
    @Test func aStaleAgentReadsIdleAtReadTime() {
        let signal = PaneAttentionSignal().step(Fx.start(Fx.a), at: 0)
        #expect(PaneAttentionSignal.workingStaleInterval == 900, "premise: the stale interval")
        #expect(signal.isWorking(at: Fx.at(899)))
        #expect(signal.runningAgentIDs(at: Fx.at(899)) == [Fx.a])
        #expect(signal.isWorking(at: Fx.at(900)) == false, "a stale agent still reads Working")
        #expect(signal.runningAgentIDs(at: Fx.at(900)) == [])
    }

    /// **Row A27, SP9.** Refresh granularity and staleness combine: a tool
    /// call 59 s after the start does NOT move `lastEventAt` (59 < 60), so
    /// the agent is stale at t0+900, 841 s after its last real event.
    ///
    /// Production edit that makes this fail: refresh on every event
    /// (`lastEventAt` becomes t0+59, SP9's named falsifier).
    @Test func refreshGranularityAndStalenessCombine() {
        let signal = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.tool(Fx.a), at: 59)
        #expect(PaneAttentionSignal.agentRefreshGranularity == 60, "premise: the plan's granularity")
        #expect(signal.agents[Fx.a]?.lastEventAt == Fx.at(0), "a refresh 59 s after the last write was not quantised")
        #expect(signal.isWorking(at: Fx.at(899)))
        #expect(signal.isWorking(at: Fx.at(900)) == false)
    }

    /// **Row A28.** A tool call at exactly 60 s after the last write does
    /// refresh.
    ///
    /// Production edit that makes this fail: compare `>` instead of `>=`
    /// in the refresh check.
    @Test func refreshAtExactlyTheGranularityWrites() {
        let signal = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.tool(Fx.a), at: 60)
        #expect(signal.agents[Fx.a]?.lastEventAt == Fx.at(60))
    }

    // MARK: - A30, A31: agent id edge cases

    /// **Row A30.** `agent_id == ""` is no agent: its `PreToolUse` opens
    /// the main turn as a main-session event does, its `SubagentStart`
    /// tracks nothing, and its `Stop` is the main `Stop` (Done).
    ///
    /// Production edit that makes this fail: treat any non-nil `agentID`
    /// as an agent (the `""` PreToolUse then leaves the turn closed).
    @Test func anEmptyAgentIDIsTheMainSession() {
        let tool = PaneAttentionSignal().step(HookEvent(hookEventName: "PreToolUse", promptID: "p1", agentID: ""), at: 0)
        #expect(tool.activePromptID == "p1", "an empty agent_id PreToolUse did not open the main turn")

        let start = tool.step(HookEvent(hookEventName: "SubagentStart", promptID: "p1", agentID: ""), at: 0)
        #expect(start.agents.isEmpty, "an empty agent_id was tracked")

        let stop = start.step(HookEvent(hookEventName: "Stop", promptID: "p1", agentID: ""), at: 1)
        #expect(stop.activePromptID == nil)
        #expect(stop.doneSince == Fx.at(1), "an empty agent_id Stop was not the main Stop")
    }

    /// **Row A31, SP5.** A `Stop` or `StopFailure` carrying an `agent_id`
    /// is that agent's stop: the main turn stays open, the agent stops, no
    /// Done; the main turn's own `Stop` is then Done.
    ///
    /// Production edit that makes this fail: route an agent-carrying `Stop`
    /// through the main-`Stop` arm (the main turn ends at t0+2).
    @Test func anAgentCarryingStopIsThatAgentsStop() {
        for name in ["Stop", "StopFailure"] {
            let agentStop = PaneAttentionSignal()
                .step(Fx.ups("p1"), at: 0)
                .step(Fx.start(Fx.a), at: 1)
                .step(HookEvent(hookEventName: name, promptID: "p1", agentID: Fx.a, backgroundTasks: [Fx.run(Fx.a)]), at: 2)
            #expect(agentStop.activePromptID == "p1", "an agent-carrying \(name) ended the main turn")
            #expect(agentStop.agents[Fx.a]?.isRunning == false, "an agent-carrying \(name) did not stop its agent")
            #expect(agentStop.doneSince == nil)

            let mainStop = agentStop.step(Fx.stop("p1", []), at: 3)
            #expect(mainStop.doneSince == Fx.at(3))
        }
    }

    // MARK: - R9: interrupt then an agent's tool call

    /// **Fixture R9, SP5 (the unreported defect, plan section 1).** After
    /// an interrupt (`activePromptID == nil`, `p1` NOT stopped), a
    /// background agent's `PreToolUse` carrying `p1` must not re-adopt it
    /// as the main turn; the pane is Working via the agent alone and Done
    /// at the agent's stop.
    ///
    /// Production edit that makes this fail: remove the `A == nil` gate on
    /// the adopt branch (`p1` is re-adopted and pinned Working for 15 min).
    @Test func anInterruptedTurnIsNotReadoptedByAnAgentsToolCall() {
        let interrupted = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.start(Fx.a), at: 1)
            .interrupted()
        #expect(interrupted.activePromptID == nil, "premise: the interrupt cleared the main turn")

        let tool = interrupted.step(Fx.tool(Fx.a), at: 2)
        #expect(tool.activePromptID == nil, "the agent's PreToolUse re-adopted the interrupted turn")
        #expect(tool.isWorking(at: Fx.at(2)), "positive: A keeps the pane Working")

        let stopped = tool.step(Fx.agentStop(Fx.a, nil), at: 3)
        #expect(stopped.isWorking(at: Fx.at(3)) == false)
        #expect(stopped.doneSince == Fx.at(3))
    }

    // MARK: - A39, A40, P7, P9: snapshot matching

    /// **Row A39, SP12.** A `subagent` entry whose status is not
    /// running/pending (`paused`, unknown, absent) never starts a spinner
    /// but counts as unfinished, withholding Done; `completed`, `failed`
    /// and `killed` count as finished.
    ///
    /// Production edit that makes this fail: count only `running` as
    /// unfinished (Done at the `paused` Stop); adopt any status as running;
    /// or treat an absent status as finished.
    @Test func unknownStatusesHoldDoneButStartNoSpinner() {
        for status in ["paused", "weird", nil] as [String?] {
            let entry = HookBackgroundTask(id: "x", type: "subagent", status: status)
            // One entry, not excluded, not finished: 0 running, 1 unfinished.
            #expect(PaneAttentionSignal.subagentSnapshot([entry], excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 1), "status \(status ?? "absent")")

            let applied = PaneAttentionSignal()
                .step(Fx.ups("p1"), at: 0)
                .step(Fx.stop("p1", [entry]), at: 1)
            #expect(applied.agents["x"] == nil, "status \(status ?? "absent") adopted an agent")
            #expect(applied.isWorking(at: Fx.at(1)) == false)
            #expect(applied.doneSince == nil, "status \(status ?? "absent") did not withhold Done")
        }
        for status in ["completed", "failed", "killed"] {
            let entry = HookBackgroundTask(id: "x", type: "subagent", status: status)
            #expect(PaneAttentionSignal.subagentSnapshot([entry], excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0), "status \(status)")

            let applied = PaneAttentionSignal()
                .step(Fx.ups("p1"), at: 0)
                .step(Fx.stop("p1", [entry]), at: 1)
            #expect(applied.doneSince == Fx.at(1), "a \(status) subagent withheld Done")
        }
        // `pending` is running for adoption, per the plan's snapshot rule.
        let pending = HookBackgroundTask(id: "q", type: "subagent", status: "pending")
        #expect(PaneAttentionSignal.subagentSnapshot([pending], excluding: nil) == SubagentSnapshot(runningIDs: ["q"], unfinishedCount: 1))
    }

    /// **Row A40 (Amendment 1 section 2, replaces the plan's Q2 rule),
    /// SP12.** `shell` and unknown-type entries are ignored for Working and
    /// Done (a Monitor is `type: "shell"` [V probe2], indistinguishable from
    /// a dev server). `monitor` and `workflow` entries are never adopted
    /// but count as unfinished unless finished, so they withhold Done.
    /// Type matching is exact bytes. A `subagent` entry with no `id` cannot
    /// be adopted but holds Done (unchanged).
    ///
    /// Snapshot arithmetic: {shell, monitor running, workflow running,
    /// gizmo} counts monitor + workflow = 2 unfinished, 0 running.
    ///
    /// Production edit that makes this fail: drop `monitor`/`workflow`
    /// from the hold-back set (the plan's shipped Q2 rule: unfinished 0,
    /// Done at t0+1); adopt monitor ids as running (`agents` non-empty);
    /// case-fold or trim `type` (the exactness half counts 2); count
    /// `shell` (the D4 and R13 tests, and here the `shell`-only arm).
    @Test func shellAndUnknownEntriesAreIgnoredButMonitorsAndWorkflowsHoldDone() {
        func mon2(_ id: String, _ status: String?) -> HookBackgroundTask { HookBackgroundTask(id: id, type: "monitor", status: status) }
        func wf(_ id: String, _ status: String?) -> HookBackgroundTask { HookBackgroundTask(id: id, type: "workflow", status: status) }

        let mixed = [
            HookBackgroundTask(id: "s", type: "shell", status: "running"),
            mon2("m", "running"),
            wf("w", "running"),
            HookBackgroundTask(id: "u", type: "gizmo", status: "running"),
        ]
        #expect(PaneAttentionSignal.subagentSnapshot(mixed, excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 2))
        let mixedApplied = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", mixed), at: 1)
        #expect(mixedApplied.doneSince == nil, "a running monitor or workflow did not withhold Done")
        #expect(mixedApplied.agents.isEmpty, "a monitor or workflow entry was adopted")
        #expect(mixedApplied.isWorking(at: Fx.at(1)) == false, "a monitor or workflow entry made the pane Working")

        // Permit: shell and unknown types alone never withhold Done.
        let shellOnly = [
            HookBackgroundTask(id: "s", type: "shell", status: "running"),
            HookBackgroundTask(id: "u", type: "gizmo", status: "running"),
        ]
        let shellApplied = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", shellOnly), at: 1)
        #expect(shellApplied.doneSince == Fx.at(1), "a shell or unknown-type entry withheld Done")

        // Exactness: case and whitespace variants are not monitors.
        let variants = [
            HookBackgroundTask(id: "x", type: "Monitor", status: "running"),
            HookBackgroundTask(id: "y", type: "monitor ", status: "running"),
        ]
        #expect(PaneAttentionSignal.subagentSnapshot(variants, excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))
        #expect(PaneAttentionSignal.subagentSnapshot([mon2("m", "completed"), wf("w", "killed")], excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))
        #expect(PaneAttentionSignal.subagentSnapshot([mon2("m", "paused"), wf("w", nil)], excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 2))

        let idless = [HookBackgroundTask(id: nil, type: "subagent", status: "running")]
        #expect(PaneAttentionSignal.subagentSnapshot(idless, excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 1))
        let idlessApplied = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", idless), at: 1)
        #expect(idlessApplied.doneSince == nil, "an id-less subagent entry did not withhold Done")
        #expect(idlessApplied.isWorking(at: Fx.at(1)) == false)
    }

    /// **Rows P7 and P9, and P2's snapshot half.** Matching is exact bytes:
    /// `"subagent "` and `"Subagent"` are not subagents; `"running\n"` is
    /// not running (but, being no finished status, is unfinished). A
    /// duplicated id is one running id (a `Set`) but two unfinished
    /// entries. `nil` tasks is no snapshot; `[]` is an empty one.
    ///
    /// Production edit that makes this fail: trim or case-fold `type` or
    /// `status`; count unfinished from the running `Set`; or return an
    /// empty snapshot for `nil`.
    @Test func snapshotMatchingIsExact() {
        #expect(PaneAttentionSignal.subagentSnapshot(nil, excluding: nil) == nil)
        #expect(PaneAttentionSignal.subagentSnapshot([], excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))

        let typeJunk = [
            HookBackgroundTask(id: "t1", type: "subagent ", status: "running"),
            HookBackgroundTask(id: "t2", type: "Subagent", status: "running"),
        ]
        #expect(PaneAttentionSignal.subagentSnapshot(typeJunk, excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 0))

        let statusJunk = [HookBackgroundTask(id: "s1", type: "subagent", status: "running\n")]
        #expect(PaneAttentionSignal.subagentSnapshot(statusJunk, excluding: nil) == SubagentSnapshot(runningIDs: [], unfinishedCount: 1))

        // Two entries for one id: 1 running id, 2 unfinished entries.
        let duplicated = [Fx.run("d"), Fx.run("d")]
        #expect(PaneAttentionSignal.subagentSnapshot(duplicated, excluding: nil) == SubagentSnapshot(runningIDs: ["d"], unfinishedCount: 2))
    }

    // MARK: - D1-D4: when a Stop is Done

    /// **Row D1.** A main `Stop` with nothing tracked, snapshot absent or
    /// `[]`, is Done at that Stop.
    ///
    /// Production edit that makes this fail: never write `doneSince`; or
    /// withhold Done when the snapshot is absent.
    @Test func aMainStopWithNothingInFlightIsDone() {
        for tasks in [nil, []] as [[HookBackgroundTask]?] {
            let signal = PaneAttentionSignal()
                .step(Fx.ups("p1"), at: 0)
                .step(Fx.stop("p1", tasks), at: 1)
            #expect(signal.doneSince == Fx.at(1), "tasks \(tasks == nil ? "absent" : "[]")")
            #expect(signal.isWorking(at: Fx.at(1)) == false)
        }
    }

    /// **Row D2.** `StopFailure` (no snapshot field) ends the turn in Done
    /// too.
    ///
    /// Production edit that makes this fail: set Done only for
    /// `hook_event_name == "Stop"`.
    @Test func stopFailureIsDoneToo() {
        let signal = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(HookEvent(hookEventName: "StopFailure", promptID: "p1"), at: 1)
        #expect(signal.activePromptID == nil)
        #expect(signal.doneSince == Fx.at(1))
    }

    /// **Row D3, SP12.** A main `Stop` whose snapshot has an unfinished
    /// subagent withholds Done; the same Stop with that subagent
    /// `completed` is Done.
    ///
    /// Production edit that makes this fail: ignore the snapshot's
    /// unfinished count in D1.
    @Test func aSnapshotWithAnUnfinishedSubagentWithholdsDone() {
        let busy = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", [Fx.run(Fx.a)]), at: 1)
        #expect(busy.doneSince == nil, "Done set with a subagent running")
        #expect(busy.isWorking(at: Fx.at(1)), "positive: the running subagent was adopted")

        let finished = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", [HookBackgroundTask(id: Fx.a, type: "subagent", status: "completed")]), at: 1)
        #expect(finished.doneSince == Fx.at(1))
    }

    /// **Row D4 (Amendment 1 section 2, replaces the plan's D4).** A
    /// snapshot holding only shell and unknown-type entries plus FINISHED
    /// subagents, monitors and workflows is Done.
    ///
    /// Production edit that makes this fail: count `shell` or unknown-type
    /// running entries (the dev-server regression); or count a `completed`/
    /// `failed`/`killed` subagent, monitor or workflow as unfinished.
    @Test func onlyUnfinishedContinuationsWithholdDone() {
        let tasks = [
            HookBackgroundTask(id: "s", type: "shell", status: "running"),
            HookBackgroundTask(id: "u", type: "gizmo", status: "running"),
            HookBackgroundTask(id: "c", type: "subagent", status: "completed"),
            HookBackgroundTask(id: "f", type: "subagent", status: "failed"),
            HookBackgroundTask(id: "k", type: "subagent", status: "killed"),
            HookBackgroundTask(id: "m", type: "monitor", status: "completed"),
            HookBackgroundTask(id: "w", type: "workflow", status: "failed"),
        ]
        let signal = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", tasks), at: 1)
        #expect(signal.doneSince == Fx.at(1))
        #expect(signal.agents.isEmpty)
    }

    // MARK: - D7, D8, D12-D15: Done's lifecycle

    /// **Row D7.** A new turn clears Done; its own `Stop` sets it again at
    /// the new time.
    ///
    /// Production edit that makes this fail: drop step 3 ("Working clears
    /// Done"); or keep the first `doneSince` (`doneSince ?? now` without
    /// the clear).
    @Test func aNewTurnClearsDoneAndItsStopSetsItAgain() {
        let first = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1)
        #expect(first.doneSince == Fx.at(1))

        let second = first.step(Fx.ups("p2"), at: 2)
        #expect(second.doneSince == nil, "a new turn did not clear Done")
        #expect(second.isWorking(at: Fx.at(2)))

        let secondStop = second.step(Fx.stop("p2", []), at: 3)
        #expect(secondStop.doneSince == Fx.at(3))
    }

    /// **Row D8, SP6.** An agent starting on a Done pane clears Done; so
    /// does one adopted from a helper's snapshot.
    ///
    /// Production edit that makes this fail: drop step 3 ("Working clears
    /// Done", SP6's second named falsifier).
    @Test func anAgentStartClearsDone() {
        let done = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1)
        #expect(done.doneSince == Fx.at(1), "premise: Done")

        let started = done.step(Fx.start(Fx.a), at: 2)
        #expect(started.doneSince == nil, "an agent start did not clear Done")
        #expect(started.isWorking(at: Fx.at(2)))

        let adopted = done.step(Fx.agentStop(Fx.h, [Fx.run(Fx.b)], agentType: ""), at: 2)
        #expect(adopted.doneSince == nil, "an adopted agent did not clear Done")
        #expect(adopted.runningAgentIDs(at: Fx.at(2)) == [Fx.b])
    }

    /// **Row D12, fixture R8, SP13.** A duplicate `Stop(p1)` after the
    /// visit that acknowledged Done does not re-raise it.
    /// `acknowledgingDone()` clears Done and nothing else.
    ///
    /// Production edit that makes this fail: compute `wasDuplicate` after
    /// the append to `stoppedPromptIDs` (the FIRST Stop then never sets
    /// Done), or not at all (the duplicate re-raises); or have
    /// `acknowledgingDone()` leave Done set.
    @Test func aDuplicateStopAfterAVisitDoesNotReraiseDone() {
        let done = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1)
        #expect(done.doneSince == Fx.at(1), "the first Stop did not set Done")

        let visited = done.acknowledgingDone()
        #expect(visited.doneSince == nil, "acknowledgingDone() did not clear Done")
        #expect(visited.stoppedPromptIDs == done.stoppedPromptIDs, "acknowledgingDone() touched the stop ring")

        let duplicate = visited.step(Fx.stop("p1", []), at: 2)
        #expect(duplicate.doneSince == nil, "a duplicate Stop re-raised a visited Done")
    }

    /// **Gap 2 (mutation B11).** `applyAgentStop`'s Done gate must read
    /// whether the agent WAS RUNNING (`isRunning`), never merely whether it
    /// `hasStarted` - a duplicate or late `SubagentStop` for an agent that
    /// is no longer running (already stopped, or reconciled away by a
    /// snapshot) must not re-raise a Done the user already acknowledged.
    /// Covers both shapes D12 covers only for the main `Stop`: (a) a
    /// duplicate stop for an agent this signal itself stopped, (b) a late
    /// stop for an agent a main Stop's snapshot reconciled away. Paired
    /// positive, asserted as a premise both shapes build on: the FIRST stop
    /// of a genuinely running agent does set Done.
    ///
    /// Production edit that makes this fail: read `hasStarted` instead of
    /// `isRunning` for `wasRunning` in `applyAgentStop` (mutation B11) -
    /// `hasStarted` stays `true` long after an agent stops running, so both
    /// (a) and (b) then re-raise Done at the duplicate/late stop.
    @Test func aDuplicateAgentStopAfterAVisitDoesNotReraiseDone() {
        // (a) A duplicate SubagentStop for an agent this signal itself
        // stopped.
        let firstStop = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 5)
        #expect(firstStop.doneSince == Fx.at(5), "positive: the first stop of a genuinely running agent did not set Done")
        #expect(firstStop.agents[Fx.a]?.isRunning == false, "premise: A is no longer running after its first stop")

        let visitedA = firstStop.acknowledgingDone()
        #expect(visitedA.doneSince == nil, "premise: acknowledgingDone() did not clear Done")

        let duplicate = visitedA.step(Fx.agentStop(Fx.a, nil), at: 6)
        #expect(duplicate.doneSince == nil, "a duplicate SubagentStop for an already-stopped agent re-raised Done")

        // (b) A late SubagentStop for an agent reconciled away by a main
        // Stop's snapshot (not running, stoppedAt == nil).
        let reconciled = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.ups("p2"), at: 100)
            .step(Fx.stop("p2", []), at: 101)
        #expect(reconciled.agents[Fx.a]?.isRunning == false, "premise: the snapshot reconciled A away")
        #expect(reconciled.agents[Fx.a]?.stoppedAt == nil, "premise: reconcile recorded no grace stop")
        #expect(reconciled.doneSince == Fx.at(101), "premise: the reconciling Stop set Done")

        let visitedB = reconciled.acknowledgingDone()
        #expect(visitedB.doneSince == nil, "premise: acknowledgingDone() did not clear Done")

        let lateStop = visitedB.step(Fx.agentStop(Fx.a, nil), at: 102)
        #expect(lateStop.doneSince == nil, "a late SubagentStop for a reconciled agent re-raised Done")
    }

    /// **Row D13, fixture R7.** A `UserPromptSubmit` delivered after its
    /// own `Stop` is ignored for the main turn, so it neither pins Working
    /// nor eats the Done. A fresh prompt id still opens a turn (permit).
    ///
    /// Production edit that makes this fail: let `UserPromptSubmit` adopt
    /// an id already in `stoppedPromptIDs` (today's behaviour).
    @Test func aLateUserPromptSubmitAfterItsOwnStopIsIgnored() {
        let late = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1)
            .step(Fx.ups("p1"), at: 2)
        #expect(late.activePromptID == nil, "a late UserPromptSubmit re-opened its stopped turn")
        #expect(late.doneSince == Fx.at(1), "a late UserPromptSubmit ate the Done")

        let fresh = late.step(Fx.ups("p2"), at: 3)
        #expect(fresh.activePromptID == "p2", "permit: a new prompt id opens a turn")
    }

    /// **Row D14, SP4.** A main turn that goes stale drops to idle, never
    /// Done. Paired positive in the same body: the same turn's real `Stop`
    /// is Done.
    ///
    /// Production edit that makes this fail: set `doneSince` in the
    /// staleness backstop (step 0).
    @Test func stalenessNeverFabricatesDone() {
        let stale = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 900)
        #expect(stale.activePromptID == nil, "premise: the stale backstop dropped the turn")
        #expect(stale.doneSince == nil, "staleness fabricated Done")

        let real = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 10)
        #expect(real.doneSince == Fx.at(10), "positive: the real Stop is Done")
    }

    /// **Row D15.** A real `Stop` after the turn went stale (the backstop
    /// already cleared it, and in the second arm runs in the same call) is
    /// still Done.
    ///
    /// Production edit that makes this fail: skip D1 when `activePromptID`
    /// was already `nil` before the Stop.
    @Test func aRealStopAfterStalenessIsStillDone() {
        let afterBackstop = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 900)
            .step(Fx.stop("p1", []), at: 901)
        #expect(afterBackstop.doneSince == Fx.at(901))

        let sameCall = PaneAttentionSignal()
            .step(Fx.ups("p1"), at: 0)
            .step(Fx.stop("p1", []), at: 1000)
        #expect(sameCall.doneSince == Fx.at(1000))
    }

    // MARK: - N1-N3: idle_prompt

    /// **Rows N1, N2, N3, SP7.** `idle_prompt` no longer raises: it moved
    /// to `nonRaisingNotificationTypes` (removing it from the raising set
    /// alone would still raise it as an unknown type). `permission_prompt`,
    /// an unknown type and an absent type still raise. An `idle_prompt`
    /// carrying a tracked agent's id refreshes that agent (69 s after its
    /// start, past the 60 s granularity) and raises nothing.
    ///
    /// Production edit that makes this fail: leave `idle_prompt` raising;
    /// remove it from `raisingNotificationTypes` without adding it to
    /// `nonRaisingNotificationTypes` (SP7's named falsifier); or stop
    /// raising unknown/absent types.
    @Test func idlePromptNoLongerRaises() {
        #expect(PaneAttentionSignal.nonRaisingNotificationTypes.contains("idle_prompt"))
        #expect(!PaneAttentionSignal.raisingNotificationTypes.contains("idle_prompt"))

        let idle = HookEvent(hookEventName: "Notification", notificationType: "idle_prompt", message: "Claude is waiting for your input")
        #expect(PaneAttentionSignal.raiseReason(for: idle, kind: .claude) == nil)
        #expect(PaneAttentionSignal().step(idle, at: 0).needsYouSince == nil, "idle_prompt raised needs-you")

        for raising in [
            HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "m"),
            HookEvent(hookEventName: "Notification", notificationType: "brand_new_type_2027", message: "m"),
            HookEvent(hookEventName: "Notification", message: "m"),
        ] {
            #expect(PaneAttentionSignal().step(raising, at: 0).needsYouSince == Fx.at(0), "permit: \(raising.notificationType ?? "absent") still raises")
        }

        let agentIdle = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 1)
            .step(HookEvent(hookEventName: "Notification", agentID: Fx.a, notificationType: "idle_prompt"), at: 70)
        #expect(agentIdle.needsYouSince == nil)
        #expect(agentIdle.agents[Fx.a]?.lastEventAt == Fx.at(70), "an agent's idle_prompt did not refresh it")
    }

    // MARK: - P1-P6, P8: the parser

    /// **Rows P1-P5.** `background_tasks` decodes tolerantly: absent or
    /// wrong-shaped is a per-field `nil` with the rest of the event intact;
    /// `[]` is `[]`; an element with a missing or non-string field keeps
    /// the element with that field `nil`.
    ///
    /// Production edit that makes this fail: leave the field undecoded;
    /// decode with a throwing `decode`/`decodeIfPresent` outside `try?`
    /// (the whole event is lost on `"x"`); or decode entries with a
    /// synthesized, non-tolerant `init(from:)` (the P5 element is lost).
    @Test func backgroundTasksDecodesTolerantly() throws {
        func decode(_ extra: String) throws -> HookEvent {
            let json = #"{"hook_event_name":"Stop","prompt_id":"p1""# + extra + "}"
            return try #require(HookEvent.decode(Data(json.utf8)), "premise: the body decodes: \(json)")
        }

        // P1: absent.
        let absent = try decode("")
        #expect(absent.backgroundTasks == nil)

        // P2: [].
        let empty = try decode(#","background_tasks":[]"#)
        #expect(empty.backgroundTasks == [])

        // P3: wrong top-level shapes.
        for shape in [#""x""#, "3", "{}", "null"] {
            let event = try decode(#","background_tasks":"# + shape)
            #expect(event.backgroundTasks == nil, "shape \(shape)")
            #expect(event.hookEventName == "Stop")
            #expect(event.promptID == "p1")
        }

        // P4: an array containing a non-object.
        let mixed = try decode(#","background_tasks":[{"id":"a","type":"subagent","status":"running"},3]"#)
        #expect(mixed.backgroundTasks == nil)
        #expect(mixed.promptID == "p1")

        // P5: bad or missing fields inside an object.
        let partial = try decode(#","background_tasks":[{"id":5,"type":"subagent","status":"running"},{"type":"subagent","status":"running"},{"id":"c","type":["x"],"status":true}]"#)
        #expect(partial.backgroundTasks == [
            HookBackgroundTask(id: nil, type: "subagent", status: "running"),
            HookBackgroundTask(id: nil, type: "subagent", status: "running"),
            HookBackgroundTask(id: "c", type: nil, status: nil),
        ])
    }

    /// **Row P6.** Trailing junk after the top-level object rejects the
    /// whole event (the listener answers 400); trailing whitespace does
    /// not. Pre-existing `JSONDecoder` behaviour, confirmed with a scratch
    /// `swift` run on this Mac before this test was written (junk: `nil`,
    /// whitespace: decoded). The positive arm also reads the snapshot, so
    /// the test covers the new field on an accepted body.
    ///
    /// Production edit that makes this fail: decode leniently (for example
    /// by scanning for the first balanced object); or leave
    /// `background_tasks` undecoded (the positive arm).
    @Test func trailingJunkAfterTheBodyRejectsTheWholeEvent() throws {
        let body = Fx.mainStopBody(promptID: "p1", tasks: [Fx.a, Fx.b])
        #expect(HookEvent.decode(Data((body + " junk").utf8)) == nil, "a body with trailing junk decoded")
        #expect(HookEvent.decode(Data((body + #"{"x":1}"#).utf8)) == nil, "a body followed by a second object decoded")

        let padded = try #require(HookEvent.decode(Data((body + "  \n").utf8)), "positive: trailing whitespace is accepted")
        #expect(padded.backgroundTasks == [Fx.run(Fx.a), Fx.run(Fx.b)])
    }

    /// **Row P8.** The probe's bodies verbatim in shape (every key the real
    /// payloads carry, including the fields Flightdeck does not model and
    /// unknown extras) decode, and each entry's `id` equals the agent's own
    /// `agent_id` on its `SubagentStop`.
    ///
    /// Production edit that makes this fail: leave `background_tasks`
    /// undecoded; key it under another name; or read `agent_type` from the
    /// entry as its `type`.
    @Test func theProbeShapedStopBodiesDecode() throws {
        let mainStop = try #require(HookEvent.decode(Data(Fx.mainStopBody(promptID: "p1", tasks: [Fx.a, Fx.b]).utf8)), "premise: the main Stop body decodes")
        #expect(mainStop.hookEventName == "Stop")
        #expect(mainStop.agentID == nil)
        #expect(mainStop.backgroundTasks == [Fx.run(Fx.a), Fx.run(Fx.b)])

        let aStop = try #require(HookEvent.decode(Data(Fx.subagentStopBody(agentID: Fx.a, agentType: "general-purpose", tasks: [Fx.a, Fx.b]).utf8)), "premise: A's stop decodes")
        #expect(aStop.hookEventName == "SubagentStop")
        #expect(aStop.agentID == Fx.a)
        #expect(aStop.backgroundTasks == [Fx.run(Fx.a), Fx.run(Fx.b)])
        #expect(aStop.backgroundTasks?.first?.id == aStop.agentID, "the stopping agent's own entry id is its agent_id")

        let helper = try #require(HookEvent.decode(Data(Fx.subagentStopBody(agentID: Fx.h, agentType: "", tasks: [Fx.a, Fx.b]).utf8)), "premise: the helper stop decodes")
        #expect(helper.agentType == "")
        #expect(helper.backgroundTasks == [Fx.run(Fx.a), Fx.run(Fx.b)])

        let finished = try #require(HookEvent.decode(Data(Fx.mainStopBody(promptID: "p2", tasks: []).utf8)), "premise: the [] Stop decodes")
        #expect(finished.backgroundTasks == [])
    }

    // MARK: - Amendment 1: R13 (A41), A42, A43/A44, A45

    /// **Row A41 (accepted, measured residual), fixture R13.** Probe2's
    /// real Monitor-wait sequence, pure: a background agent parks on a
    /// Monitor (a `type: "shell"` entry), so its stop entering the wait is
    /// Done; the notification turn goes Working then Done; a helper's stop
    /// changes nothing; the wake's `SubagentStart` 26.193 s after the stop
    /// (past the 10 s grace) is Working with Done cleared; the final stop
    /// and the final notification turn are Done again. Offsets, ids and
    /// prompt ids are the log's (Amendment 1 section 2 table); each
    /// expected `doneSince` is `t0 +` the step's own logged offset.
    ///
    /// Production edit that makes this fail: drop the own-id exclusion
    /// (steps 5 and 10 never Done); count `shell` entries (steps 5 and 7
    /// never Done, the dev-server regression); let A42's adoption refusal
    /// also block `SubagentStart` (step 9 not Working); make the grace
    /// longer than 26 s (step 9 refused); let a helper's stop clear or
    /// rewrite Done (step 8 or 13).
    @Test func aMonitorWaitShowsDoneAndTheWakeReturnsToWorking() {
        let r = Fx.R13.self
        var signal = PaneAttentionSignal()
        for (index, step) in r.steps().enumerated() {
            signal = signal.step(step.event, at: step.offset)
            let now = Fx.at(step.offset)
            switch index + 1 {
            case 1:
                #expect(signal.isWorking(at: now), "step 1: the prompt is not Working")
            case 2:
                #expect(signal.runningAgentIDs(at: now) == [r.a], "step 2")
            case 3, 4:
                #expect(signal.isWorking(at: now), "step \(index + 1): A no longer keeps the pane Working")
                #expect(signal.runningAgentIDs(at: now) == [r.a], "step \(index + 1)")
                #expect(signal.doneSince == nil, "step \(index + 1): Done while A runs")
            case 5:
                #expect(signal.runningAgentIDs(at: now) == [], "step 5: A was re-adopted from its own stop")
                #expect(signal.doneSince == Fx.at(9.770), "step 5: the residual Done at A's stop entering the wait")
            case 6:
                #expect(signal.isWorking(at: now), "step 6: the notification turn is not Working")
                #expect(signal.doneSince == nil, "step 6: the new turn did not clear Done")
            case 7:
                #expect(signal.doneSince == Fx.at(12.042), "step 7: two shell entries withheld Done")
            case 8:
                #expect(signal.doneSince == Fx.at(12.042), "step 8: a helper's stop changed Done")
                #expect(signal.isWorking(at: now) == false, "step 8")
            case 9:
                #expect(signal.runningAgentIDs(at: now) == [r.a], "step 9: the wake 26 s after the stop was refused")
                #expect(signal.doneSince == nil, "step 9: the wake did not clear Done")
            case 10:
                #expect(signal.runningAgentIDs(at: now) == [], "step 10")
                #expect(signal.doneSince == Fx.at(39.461), "step 10: the final stop is not Done")
            case 11:
                #expect(signal.isWorking(at: now), "step 11")
                #expect(signal.doneSince == nil, "step 11")
            case 12:
                #expect(signal.doneSince == Fx.at(43.117), "step 12: the final notification turn is not Done")
            case 13:
                #expect(signal.doneSince == Fx.at(43.117), "step 13: a helper's stop changed Done")
            default:
                Issue.record("R13 has more steps than the table")
            }
        }
        #expect(r.steps().count == 13, "premise: probe2's thirteen logged events")
    }

    /// **Row A42 (Amendment 1 section 3), SP2.** A snapshot that still
    /// lists a really-stopped agent `running`, at ANY age (here 15 s and
    /// 20 s after the stop, both past the 10 s grace), never re-adopts it:
    /// a helper's stop does not bring it back or disturb the Done its own
    /// stop earned, and a main `Stop` carrying the lagging list withholds
    /// a NEW Done (A still counted unfinished) until a list omits it. A
    /// genuine wake (`SubagentStart` past the grace) still re-tracks.
    ///
    /// Production edit that makes this fail: route *adopt* through
    /// `start(_:at:)`'s time-bounded grace (the shipped code: the helper's
    /// list re-adopts A at t0+20, clearing Done); or refuse `SubagentStart`
    /// too (the wake half).
    @Test func aLaggingSnapshotNeverReadoptsAStoppedAgent() {
        let helped = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), at: 5)
            .step(Fx.agentStop(Fx.h, [Fx.run(Fx.a)], agentType: ""), at: 20)
        #expect(helped.runningAgentIDs(at: Fx.at(20)) == [], "a lagging helper list re-adopted a stopped agent")
        #expect(helped.isWorking(at: Fx.at(20)) == false)
        #expect(helped.doneSince == Fx.at(5), "the helper's stop disturbed the Done A's stop earned")

        let reconciled = helped.step(Fx.stop("p2", []), at: 30)
        #expect(reconciled.doneSince == Fx.at(5), "a later [] Stop rewrote Done")

        let mainLag = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, [Fx.run(Fx.a)]), at: 5)
            .acknowledgingDone()
            .step(Fx.ups("p2"), at: 20)
            .step(Fx.stop("p2", [Fx.run(Fx.a)]), at: 25)
        #expect(mainLag.runningAgentIDs(at: Fx.at(25)) == [], "a lagging main Stop re-adopted a stopped agent")
        #expect(mainLag.doneSince == nil, "the lagging entry did not withhold Done")
        let caughtUp = mainLag
            .step(Fx.ups("p3"), at: 30)
            .step(Fx.stop("p3", []), at: 31)
        #expect(caughtUp.doneSince == Fx.at(31))

        let woke = reconciled.step(Fx.start(Fx.a), at: 40)
        #expect(woke.runningAgentIDs(at: Fx.at(40)) == [Fx.a], "permit: a real wake past the grace re-tracks")
    }

    /// **Rows A43 and A44 (UNVERIFIED, MP11).** A `SessionStart` (`clear`
    /// or `resume`) leaves tracked agents alone; the next main `Stop` whose
    /// snapshot omits the agent reconciles it and is Done.
    ///
    /// Characterisation of documented behaviour: the shipped code already
    /// does this (`SessionStart` falls to `default:`), so this is green on
    /// the current tree by design.
    ///
    /// Production edit that makes this fail: reset the agent map (or the
    /// whole signal) on `SessionStart`, which would wipe the main session's
    /// agents on a worktree sub-session's `SessionStart`.
    @Test func aSessionStartLeavesTrackedAgentsAlone() {
        for source in ["clear", "resume"] {
            let signal = PaneAttentionSignal()
                .step(Fx.start(Fx.a), at: 0)
                .step(HookEvent(hookEventName: "SessionStart", source: source), at: 5)
            #expect(signal.runningAgentIDs(at: Fx.at(5)) == [Fx.a], "SessionStart(\(source)) dropped the tracked agent")
            #expect(signal.isWorking(at: Fx.at(5)))

            let next = signal
                .step(Fx.ups("p1"), at: 6)
                .step(Fx.stop("p1", []), at: 7)
            #expect(next.runningAgentIDs(at: Fx.at(7)) == [], "source \(source)")
            #expect(next.doneSince == Fx.at(7), "source \(source)")
        }
    }

    /// **Row A45(b) (Amendment 1 section 5).** A non-running entry with a
    /// REAL stop ages out once `stoppedAt` is `workingStaleInterval` old
    /// (inclusive: 910 - 10 = 900); after that the agent's own events do
    /// not re-track it (unknown id), a `SubagentStart` does. Control: a
    /// stale-pruned entry (`stoppedAt == nil`) is NOT aged out.
    ///
    /// Production edit that makes this fail: never age out stopped entries
    /// (the shipped code: `agents[A]` still present at t0+910, and the
    /// t0+920 tool call re-tracks it); use `>` for the boundary (present at
    /// t0+910); or age out on `stoppedAt ?? lastEventAt` (the control's
    /// stale-pruned B disappears).
    @Test func stoppedEntriesAgeOutAfterTheStaleInterval() {
        let stopped = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 10)
        let justBefore = stopped.step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 909)
        #expect(justBefore.agents[Fx.a] != nil, "the stop record aged out before 900 s")

        let aged = justBefore.step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 910)
        #expect(aged.agents[Fx.a] == nil, "a stop record 900 s old did not age out")

        let ownEvent = aged.step(Fx.tool(Fx.a), at: 920)
        #expect(ownEvent.agents[Fx.a] == nil, "an aged-out agent's own event re-tracked it")

        let started = ownEvent.step(Fx.start(Fx.a), at: 930)
        #expect(started.runningAgentIDs(at: Fx.at(930)) == [Fx.a], "permit: SubagentStart re-tracks an aged-out id")

        let staleControl = PaneAttentionSignal()
            .step(Fx.start(Fx.b), at: 0)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 900)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 1900)
        #expect(staleControl.agents[Fx.b] != nil, "a stale-pruned entry (stoppedAt nil) was aged out")
        #expect(staleControl.agents[Fx.b]?.isRunning == false)
        #expect(staleControl.agents[Fx.b]?.stoppedAt == nil)
    }

    // MARK: - U2, U6: the indicator's values and the spinner

    /// **Row U2, SP15.** Each indicator carries its text, symbol and
    /// colour: Needs you orange with `exclamationmark.circle.fill`, Working
    /// purple with no symbol (the spinner is drawn), Done green with
    /// `checkmark.circle.fill`. `init?(attention:)` maps idle/exited to no
    /// indicator.
    ///
    /// Production edit that makes this fail: tint Working with anything but
    /// `.purple` (the Q3 decision); give Working a symbol; reuse
    /// `ellipsis.circle` or no symbol for Done.
    @Test func attentionIndicatorsCarryTheirTextSymbolAndColour() {
        #expect(PaneRowView.attentionColor(for: .needsYou) == Color.orange)
        #expect(PaneRowView.attentionColor(for: .working) == Color.purple)
        #expect(PaneRowView.attentionColor(for: .done) == Color.green)

        #expect(RailAttentionIndicator.needsYou.badgeText == "Needs you")
        #expect(RailAttentionIndicator.working.badgeText == "Working")
        #expect(RailAttentionIndicator.done.badgeText == "Done")

        #expect(RailAttentionIndicator.needsYou.symbolName == "exclamationmark.circle.fill")
        #expect(RailAttentionIndicator.working.symbolName == nil)
        #expect(RailAttentionIndicator.done.symbolName == "checkmark.circle.fill")

        #expect(PaneAttention.done.badgeText == "Done")
        #expect(PaneAttention.done.symbolName == "checkmark.circle.fill")

        #expect(RailAttentionIndicator(attention: .needsYou) == .needsYou)
        #expect(RailAttentionIndicator(attention: .working) == .working)
        #expect(RailAttentionIndicator(attention: .done) == .done)
        #expect(RailAttentionIndicator(attention: .idle) == nil)
        #expect(RailAttentionIndicator(attention: .exited) == nil)
    }

    /// **Row U6, SP15.** The spinner rotates only when Reduce Motion is
    /// off.
    ///
    /// Production edit that makes this fail: ignore
    /// `accessibilityReduceMotion` (always animate), or invert it.
    @Test func theSpinnerAnimatesOnlyWithoutReduceMotion() {
        #expect(WorkingSpinner.shouldAnimate(reduceMotion: false) == true)
        #expect(WorkingSpinner.shouldAnimate(reduceMotion: true) == false)
    }

    /// **Row U6, SP15, and U1's view half.** Source scan, comment-stripped:
    /// `WorkingSpinner.swift` builds a repeating animation and reads Reduce
    /// Motion (positives), and contains no ticker (`TimelineView(`,
    /// `Timer`, `Task {`) and no `ProgressView`. `PaneRowView.swift`
    /// renders `WorkingSpinner(` and no longer contains `ProgressView`
    /// (the old glyph-slot spinner), and still renders the kind glyph.
    ///
    /// Production edit that makes this fail: draw the spinner with
    /// `ProgressView`; drive it with a `TimelineView`/`Timer`/`Task` loop;
    /// drop the Reduce Motion read; or keep the old spinner in the kind
    /// glyph's slot.
    @Test func theSpinnerUsesNoTickerOrProgressView() throws {
        let spinner = try Fx.strippedSource("Flightdeck/UI/WorkingSpinner.swift")
        let row = try Fx.strippedSource("Flightdeck/UI/PaneRowView.swift")
        try #require(row.contains("struct PaneRowView"), "premise: the scan read PaneRowView.swift's code")
        try #require(spinner.contains("struct WorkingSpinner"), "premise: the scan read WorkingSpinner.swift's code")

        #expect(spinner.contains("repeatForever"), "WorkingSpinner does not build a repeating animation")
        #expect(spinner.contains("accessibilityReduceMotion"), "WorkingSpinner does not read Reduce Motion")
        #expect(spinner.contains("rotationEffect"), "WorkingSpinner does not rotate")
        for token in ["TimelineView(", "Timer", "Task {", "Task{", "ProgressView"] {
            #expect(!spinner.contains(token), "WorkingSpinner.swift contains \(token)")
        }

        #expect(row.contains("WorkingSpinner("), "PaneRowView does not render WorkingSpinner")
        #expect(!row.contains("ProgressView"), "PaneRowView still contains a ProgressView")
        #expect(row.contains("Image(systemName: row.kindSymbol)"), "positive: the kind glyph is still rendered")
    }

    /// Scanner self-test for `theSpinnerUsesNoTickerOrProgressView`: the
    /// stripper removes a token that appears only in a comment and keeps
    /// it in code, so the scan's negatives cannot pass because stripping
    /// ate everything, nor fail on prose. Green by design; no production
    /// edit makes this fail.
    @Test func theSpinnerScanFindsATokenInCodeButNotInAComment() {
        let commented = LaunchWiringSourceScanTests.strippingComments("let x = 1 // ProgressView()\n/* Timer */ let y = 2\n")
        #expect(!commented.contains("ProgressView"))
        #expect(!commented.contains("Timer"))
        #expect(commented.contains("let y = 2"))
        let code = LaunchWiringSourceScanTests.strippingComments("ProgressView().controlSize(.small)\n")
        #expect(code.contains("ProgressView"))
    }

    // MARK: - Amendment 1 review findings F1, F3, F6: what the row and spinner draw

    /// **Finding F1 (row U4).** VoiceOver must read "Working" once: the
    /// badge's `Text(indicator.badgeText)` carries the word, so the
    /// `WorkingSpinner(...)` call in `PaneRowView.swift` must be followed
    /// immediately by `.accessibilityHidden(true)` (next token after the
    /// call's closing parenthesis, whitespace skipped). Positive: the badge
    /// `Text` is still there.
    ///
    /// Production edit that makes this fail: leave the spinner visible to
    /// accessibility under the badge's `.combine` (the shipped call site),
    /// so its own `.accessibilityLabel("Working")` doubles the read.
    @Test func theRowHidesTheSpinnerFromAccessibility() throws {
        let row = try Fx.strippedSource("Flightdeck/UI/PaneRowView.swift")
        let call = try #require(Fx.balanced(after: "WorkingSpinner(", in: row), "premise: PaneRowView calls WorkingSpinner(")
        let next = call.after.drop(while: { $0.isWhitespace })
        #expect(next.hasPrefix(".accessibilityHidden(true)"), "WorkingSpinner(...) is not followed by .accessibilityHidden(true)")
        #expect(row.contains("Text(indicator.badgeText)"), "positive: the badge text still carries the label")
    }

    /// **Finding F3 (SP15, what the row draws).** `PaneRowView` passes the
    /// indicator colour into both the spinner and the badge's foreground
    /// style, and `WorkingSpinner` routes Reduce Motion through its tested
    /// seam in both places it decides motion (`onAppear` and the
    /// `.animation(` argument); the `@Environment` declaration alone no
    /// longer satisfies the check.
    ///
    /// Green on the current tree (every clause already holds): a
    /// regression guard, declared as such.
    ///
    /// Production edit that makes this fail: hard-code `.purple` in the
    /// spinner call or the badge style; or decide motion from
    /// `reduceMotion` directly instead of `shouldAnimate(reduceMotion:)` in
    /// either place.
    @Test func theRowAndSpinnerUseTheTestedColourAndMotionSeams() throws {
        let row = try Fx.strippedSource("Flightdeck/UI/PaneRowView.swift")
        let spinner = try Fx.strippedSource("Flightdeck/UI/WorkingSpinner.swift")
        #expect(row.contains("WorkingSpinner(color: Self.attentionColor(for: .working))"), "the spinner is not tinted through attentionColor(for:)")
        #expect(row.contains(".foregroundStyle(Self.attentionColor(for:"), "the badge is not tinted through attentionColor(for:)")

        let onAppear = try #require(Fx.balanced(after: ".onAppear {", in: spinner), "premise: WorkingSpinner has an onAppear closure")
        #expect(onAppear.body.contains("shouldAnimate(reduceMotion:"), "onAppear does not decide motion through shouldAnimate(reduceMotion:)")
        let animation = try #require(Fx.balanced(after: ".animation(", in: spinner), "premise: WorkingSpinner has an .animation( modifier")
        #expect(animation.body.contains("shouldAnimate(reduceMotion:"), ".animation( does not decide motion through shouldAnimate(reduceMotion:)")
    }

    /// **Finding F6 (row U6), rewritten for Amendment 2 section 1.** The
    /// two `isRotating` resets need DIFFERENT transactions.
    /// `.animation(_:value:)` overrides a transaction's own `animation`
    /// (including `nil`) unless `disablesAnimations == true` [I doc], so
    /// `Transaction(animation: nil)` does not stop the repeat-forever
    /// animation from driving a reset; and disabling the Reduce-Motion-OFF
    /// direction would leave the arc sitting still. Required shape,
    /// comment-stripped, per closure (exact tokens):
    /// - `.onDisappear {`: contains `disablesAnimations = true` and
    ///   `withTransaction(`, no `Transaction(animation: nil)`, and its first
    ///   `isRotating = false` comes after `disablesAnimations = true`.
    /// - `.onChange(of: reduceMotion) {`: contains `if reduced {` and
    ///   `else {`; the `if reduced {` body holds `disablesAnimations =
    ///   true`, then `withTransaction(`, then `isRotating = false`, in that
    ///   order; the `else {` body holds `isRotating = true` and no
    ///   `withTransaction(`; no `Transaction(animation: nil)` anywhere in
    ///   the closure.
    ///
    /// This inverts the previous version's "either token is acceptable"
    /// rule. The scan checks shape only; MP2 confirms the visual result.
    ///
    /// Production edit that makes this fail: `Transaction(animation: nil)`
    /// in either closure (the code at 61ec9e7); `disablesAnimations = true`
    /// wrapping the `else` branch; a plain assignment in `onDisappear`; a
    /// single `isRotating = !reduced` in `onChange`.
    @Test func theSpinnerResetsRotationWithoutAnimating() throws {
        let spinner = try Fx.strippedSource("Flightdeck/UI/WorkingSpinner.swift")
        try #require(spinner.contains("struct WorkingSpinner"), "premise: the scan read WorkingSpinner.swift's code")

        // onDisappear.
        let disappear = try #require(Fx.balanced(after: ".onDisappear {", in: spinner), "premise: WorkingSpinner has an onDisappear closure").body
        try #require(disappear.contains("isRotating"), "premise: the extracted onDisappear body writes isRotating")
        #expect(disappear.contains("disablesAnimations = true"), "onDisappear does not set disablesAnimations = true")
        #expect(disappear.contains("withTransaction("), "onDisappear does not reset inside withTransaction(")
        #expect(!disappear.contains("Transaction(animation: nil)"), "onDisappear uses Transaction(animation: nil), which .animation(_:value:) overrides")
        if let disable = disappear.range(of: "disablesAnimations = true"), let reset = disappear.range(of: "isRotating = false") {
            #expect(reset.lowerBound > disable.lowerBound, "onDisappear resets isRotating before disabling animations")
        } else {
            #expect(disappear.contains("isRotating = false"), "onDisappear does not reset isRotating = false")
        }

        // onChange(of: reduceMotion).
        let change = try #require(Fx.balanced(after: ".onChange(of: reduceMotion) {", in: spinner), "premise: WorkingSpinner has an onChange(of: reduceMotion) closure").body
        try #require(change.contains("isRotating"), "premise: the extracted onChange body writes isRotating")
        #expect(!change.contains("Transaction(animation: nil)"), "onChange uses Transaction(animation: nil), which .animation(_:value:) overrides")
        #expect(change.contains("if reduced {"), "onChange does not branch on if reduced {")
        #expect(change.contains("else {"), "onChange has no else { branch for Reduce Motion turning off")

        if let reducedArm = Fx.balanced(after: "if reduced {", in: change) {
            let body = reducedArm.body
            let disable = body.range(of: "disablesAnimations = true")
            let transaction = body.range(of: "withTransaction(")
            let reset = body.range(of: "isRotating = false")
            #expect(disable != nil, "the reduced arm does not set disablesAnimations = true")
            #expect(transaction != nil, "the reduced arm does not use withTransaction(")
            #expect(reset != nil, "the reduced arm does not reset isRotating = false")
            if let disable, let transaction, let reset {
                #expect(disable.lowerBound < transaction.lowerBound && transaction.lowerBound < reset.lowerBound, "the reduced arm is not ordered disable, withTransaction(, reset")
            }
        }
        if let offArm = Fx.balanced(after: "else {", in: change) {
            #expect(offArm.body.contains("isRotating = true"), "the else arm does not set isRotating = true")
            #expect(!offArm.body.contains("withTransaction("), "the else arm wraps isRotating = true in a transaction; the arc would not spin")
        }
    }

    /// **Amendment 2 section 2 (regression): unstarted stop records leave
    /// after the grace.** A never-started stop record (a helper's
    /// `SubagentStop`, `hasStarted == false`) is removed once its stop is
    /// `agentStopGrace` (10 s) old, inclusive: present after an event at
    /// t0+9.999, gone after one at t0+10. So a helper per turn never
    /// crowds the map: 40 helper stops 11 s apart leave only the latest.
    /// Control: a STARTED agent's stop record keeps the 900 s rule and is
    /// still present at t0+11.
    ///
    /// Production edit that makes this fail: leave the 10 s unstarted
    /// removal out of `pruneAgents(at:)` (the code at 61ec9e7: the helper
    /// is still present at t0+10, and the loop ends with 32 entries); use
    /// `>` for the boundary (present at t0+10); or apply the 10 s rule to
    /// started records too (the control disappears at t0+11).
    @Test func unstartedStopRecordsLeaveAfterTheGrace() {
        let helped = PaneAttentionSignal().step(Fx.agentStop(Fx.h, [], agentType: ""), at: 0)
        #expect(helped.agents[Fx.h]?.hasStarted == false, "premise: the helper's stop is an unstarted record")

        let justInside = helped.step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 9.999)
        #expect(justInside.agents[Fx.h] != nil, "the unstarted record left before the grace")
        let atGrace = helped.step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 10)
        #expect(atGrace.agents[Fx.h] == nil, "the unstarted record outlived the 10 s grace")

        var crowded = PaneAttentionSignal()
        for k in 0..<40 {
            crowded = crowded.step(Fx.agentStop("h\(k)", [], agentType: ""), at: TimeInterval(11 * k))
        }
        #expect(crowded.agents.count == 1, "helper stop records accumulated in the map")
        #expect(crowded.agents["h39"] != nil, "positive: the latest helper's record is the one kept")

        let started = PaneAttentionSignal()
            .step(Fx.start(Fx.a), at: 0)
            .step(Fx.agentStop(Fx.a, nil), at: 1)
            .step(HookEvent(hookEventName: "SessionStart", source: "startup"), at: 11)
        #expect(started.agents[Fx.a] != nil, "a started agent's stop record was removed on the 10 s rule")
        #expect(started.agents[Fx.a]?.hasStarted == true)
    }

    /// Scanner self-test for `Fx.balanced(after:in:)`: it returns the text
    /// between a token's opening delimiter and its matching closer, nested
    /// pairs included, plus what follows; and `nil` for an absent token or
    /// an unbalanced one. Green by design; no production edit fails it.
    @Test func theBalancedScannerFindsNestedBodies() throws {
        let sample = "a.onAppear { if x { y() } }.next WorkingSpinner(color: f(g(1))) .accessibilityHidden(true)"
        let appear = try #require(Fx.balanced(after: ".onAppear {", in: sample))
        #expect(appear.body == " if x { y() } ")
        #expect(appear.after.hasPrefix(".next"))
        let call = try #require(Fx.balanced(after: "WorkingSpinner(", in: sample))
        #expect(call.body == "color: f(g(1))")
        #expect(call.after.drop(while: { $0.isWhitespace }).hasPrefix(".accessibilityHidden(true)"))
        #expect(Fx.balanced(after: ".onDisappear {", in: sample)?.body == nil)
        #expect(Fx.balanced(after: "open(", in: "open(a(b)")?.body == nil)
    }
}

// MARK: - Fixture

/// Shared by `BackgroundAgentAttentionTests` and
/// `BackgroundAgentAttentionSessionTests`. Plan section 3.6's vocabulary:
/// `S(x)` is `start`, `E(x, tasks)` is `agentStop`, `T(x)` is `tool`,
/// `stop(p, tasks)` is `stop`, `run(x)` is `run`.
enum BackgroundAgentFixture {
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    /// The probe's two agent ids ([V probe], Claude Code 2.1.280).
    static let a = "af526f6f9ee6282bd"
    static let b = "aa5738767a5c9c265"
    static let h = "helperdeadbeef001"

    static func at(_ offset: TimeInterval) -> Date {
        t0.addingTimeInterval(offset)
    }

    static func run(_ id: String) -> HookBackgroundTask {
        HookBackgroundTask(id: id, type: "subagent", status: "running")
    }

    static func ups(_ promptID: String) -> HookEvent {
        HookEvent(hookEventName: "UserPromptSubmit", promptID: promptID)
    }

    static func start(_ agentID: String) -> HookEvent {
        HookEvent(hookEventName: "SubagentStart", promptID: "p1", agentID: agentID, agentType: "general-purpose")
    }

    static func agentStop(_ agentID: String, _ tasks: [HookBackgroundTask]?, agentType: String = "general-purpose") -> HookEvent {
        HookEvent(hookEventName: "SubagentStop", promptID: "p1", agentID: agentID, agentType: agentType, backgroundTasks: tasks)
    }

    static func tool(_ agentID: String, prompt: String = "p1") -> HookEvent {
        HookEvent(hookEventName: "PreToolUse", promptID: prompt, agentID: agentID, toolName: "Bash")
    }

    static func stop(_ promptID: String, _ tasks: [HookBackgroundTask]?) -> HookEvent {
        HookEvent(hookEventName: "Stop", promptID: promptID, backgroundTasks: tasks)
    }

    // MARK: Probe-shaped JSON bodies

    static let probeSessionID = "00000004-abcd-4000-8000-000000000004"

    /// One `background_tasks` entry exactly as the probe saw it: every key
    /// the real entry carries, running, general-purpose.
    static func taskJSON(_ id: String) -> String {
        #"{"id":"\#(id)","type":"subagent","status":"running","description":"Probe background agent","agent_type":"general-purpose"}"#
    }

    static func tasksJSON(_ ids: [String]) -> String {
        "[" + ids.map(taskJSON).joined(separator: ",") + "]"
    }

    static func userPromptSubmitBody(promptID: String, sessionID: String = probeSessionID, cwd: String = "/private/tmp/fd-probe") -> String {
        #"{"session_id":"\#(sessionID)","transcript_path":"/Users/test/.claude/projects/fd-probe/\#(sessionID).jsonl","cwd":"\#(cwd)","prompt_id":"\#(promptID)","hook_event_name":"UserPromptSubmit","permission_mode":"default","prompt":"launch two background agents"}"#
    }

    static func subagentStartBody(agentID: String, promptID: String = "p1", sessionID: String = probeSessionID, cwd: String = "/private/tmp/fd-probe") -> String {
        #"{"session_id":"\#(sessionID)","transcript_path":"/Users/test/.claude/projects/fd-probe/\#(sessionID).jsonl","cwd":"\#(cwd)","prompt_id":"\#(promptID)","hook_event_name":"SubagentStart","agent_id":"\#(agentID)","agent_type":"general-purpose"}"#
    }

    /// A main `Stop`: no `agent_id`, the snapshot, and the unmodelled extras
    /// the real payload carries (`stop_hook_active`, `last_assistant_message`,
    /// `session_crons`).
    static func mainStopBody(promptID: String, tasks: [String], sessionID: String = probeSessionID, cwd: String = "/private/tmp/fd-probe") -> String {
        let snapshot = tasksJSON(tasks)
        return #"{"session_id":"\#(sessionID)","transcript_path":"/Users/test/.claude/projects/fd-probe/\#(sessionID).jsonl","cwd":"\#(cwd)","prompt_id":"\#(promptID)","hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"Launched both agents.","background_tasks":\#(snapshot),"session_crons":[]}"#
    }

    /// A `SubagentStop`: the stopping agent's own id and type, and a
    /// snapshot that (per the probe) still lists the stopping agent.
    static func subagentStopBody(agentID: String, agentType: String, tasks: [String], promptID: String = "p1", sessionID: String = probeSessionID, cwd: String = "/private/tmp/fd-probe") -> String {
        let snapshot = tasksJSON(tasks)
        return #"{"session_id":"\#(sessionID)","transcript_path":"/Users/test/.claude/projects/fd-probe/\#(sessionID).jsonl","cwd":"\#(cwd)","prompt_id":"\#(promptID)","hook_event_name":"SubagentStop","agent_id":"\#(agentID)","agent_type":"\#(agentType)","agent_transcript_path":"/Users/test/.claude/projects/fd-probe/subagents/agent-\#(agentID).jsonl","stop_hook_active":false,"last_assistant_message":"Agent finished.","background_tasks":\#(snapshot),"session_crons":[]}"#
    }

    // MARK: R13 (Amendment 1): probe2's Monitor-wait sequence

    /// Probe2's logged sequence (Claude Code 2.1.280, 2026-09-25 14:17),
    /// Amendment 1 section 2's table. Each step carries both the value
    /// (`event`) and the wire body (`json`), built from the same inputs.
    enum R13 {
        static let a = "a78c61a8f5df2d034"
        static let bwm = "bwm1v0yvu"
        static let mon = "b5uo9903l"
        static let helper1 = "a659326a"
        static let helper2 = "a0b10b17"
        static let helper3 = "ae1c2b30"
        static let prompt1 = "6392f006"
        static let prompt2 = "e1231c4d"
        static let prompt3 = "7ebcae20"

        enum Entry {
            case run(String)
            case shell(String, String)

            var task: HookBackgroundTask {
                switch self {
                case .run(let id): return HookBackgroundTask(id: id, type: "subagent", status: "running")
                case .shell(let id, _): return HookBackgroundTask(id: id, type: "shell", status: "running")
                }
            }

            var json: String {
                switch self {
                case .run(let id):
                    return BackgroundAgentFixture.taskJSON(id)
                case .shell(let id, let description):
                    return #"{"id":"\#(id)","type":"shell","status":"running","description":"\#(description)","command":"while pgrep -x sleep >/dev/null; do sleep 1; done"}"#
                }
            }
        }

        static let bwmShell = Entry.shell(bwm, "background sleep 30")
        static let monShell = Entry.shell(mon, "wait for background sleep 30 to exit")

        struct Step {
            let event: HookEvent
            let json: String
            let offset: TimeInterval
        }

        static func steps(sessionID: String = BackgroundAgentFixture.probeSessionID, cwd: String = "/private/tmp/fd-probe2") -> [Step] {
            let head = #""session_id":"\#(sessionID)","transcript_path":"/Users/test/.claude/projects/fd-probe2/\#(sessionID).jsonl","cwd":"\#(cwd)""#
            func tasks(_ entries: [Entry]) -> String { "[" + entries.map(\.json).joined(separator: ",") + "]" }
            func ups(_ prompt: String, _ offset: TimeInterval) -> Step {
                Step(event: HookEvent(hookEventName: "UserPromptSubmit", promptID: prompt),
                     json: #"{\#(head),"prompt_id":"\#(prompt)","hook_event_name":"UserPromptSubmit","permission_mode":"default","prompt":"<task-notification>"}"#,
                     offset: offset)
            }
            func start(_ prompt: String, _ offset: TimeInterval) -> Step {
                Step(event: HookEvent(hookEventName: "SubagentStart", promptID: prompt, agentID: a, agentType: "general-purpose"),
                     json: #"{\#(head),"prompt_id":"\#(prompt)","hook_event_name":"SubagentStart","agent_id":"\#(a)","agent_type":"general-purpose"}"#,
                     offset: offset)
            }
            func mainStop(_ prompt: String, _ entries: [Entry], _ offset: TimeInterval) -> Step {
                Step(event: HookEvent(hookEventName: "Stop", promptID: prompt, backgroundTasks: entries.map(\.task)),
                     json: #"{\#(head),"prompt_id":"\#(prompt)","hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"ok","background_tasks":\#(tasks(entries)),"session_crons":[]}"#,
                     offset: offset)
            }
            func agentStop(_ agentID: String, _ agentType: String, _ prompt: String, _ entries: [Entry], _ offset: TimeInterval) -> Step {
                Step(event: HookEvent(hookEventName: "SubagentStop", promptID: prompt, agentID: agentID, agentType: agentType, backgroundTasks: entries.map(\.task)),
                     json: #"{\#(head),"prompt_id":"\#(prompt)","hook_event_name":"SubagentStop","agent_id":"\#(agentID)","agent_type":"\#(agentType)","stop_hook_active":false,"last_assistant_message":"ok","background_tasks":\#(tasks(entries)),"session_crons":[]}"#,
                     offset: offset)
            }
            return [
                ups(prompt1, 0),
                start(prompt1, 2.980),
                mainStop(prompt1, [.run(a)], 4.147),
                agentStop(helper1, "", prompt1, [.run(a), bwmShell], 7.512),
                agentStop(a, "general-purpose", prompt1, [.run(a), bwmShell, monShell], 9.770),
                ups(prompt2, 9.822),
                mainStop(prompt2, [bwmShell, monShell], 12.042),
                agentStop(helper2, "", prompt2, [bwmShell, monShell], 13.363),
                start(prompt2, 35.963),
                agentStop(a, "general-purpose", prompt2, [.run(a)], 39.461),
                ups(prompt3, 39.521),
                mainStop(prompt3, [], 43.117),
                agentStop(helper3, "", prompt3, [], 44.624),
            ]
        }
    }

    // MARK: Balanced-delimiter scanner (Amendment 1 F1, F3, F6)

    /// For `token` ending in `(` or `{`: the text between that opening
    /// delimiter and its matching closer (nested pairs of the same kind
    /// counted), and the text after the closer. `nil` when the token is
    /// absent or never closes. Operates on comment-stripped source.
    static func balanced(after token: String, in source: String) -> (body: String, after: String)? {
        guard let open = token.last, open == "(" || open == "{" else { return nil }
        let close: Character = open == "(" ? ")" : "}"
        guard let range = source.range(of: token) else { return nil }
        var depth = 1
        var index = range.upperBound
        while index < source.endIndex {
            let character = source[index]
            if character == open {
                depth += 1
            } else if character == close {
                depth -= 1
                if depth == 0 {
                    return (String(source[range.upperBound..<index]), String(source[source.index(after: index)...]))
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    // MARK: Source scan

    static func strippedSource(_ repoRelativePath: String) throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let url = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent(repoRelativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        return LaunchWiringSourceScanTests.strippingComments(raw)
    }
}

extension PaneAttentionSignal {
    /// `applying(_:kind:at:)` at `t0 + offset`, Claude by default.
    fileprivate func step(_ event: HookEvent, at offset: TimeInterval, kind: CLIKind = .claude) -> PaneAttentionSignal {
        applying(event, kind: kind, at: BackgroundAgentFixture.at(offset))
    }
}
