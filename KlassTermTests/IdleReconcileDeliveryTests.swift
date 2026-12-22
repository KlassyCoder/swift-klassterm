import Foundation
import Testing
@testable import KlassTerm

/// Idle Reconcile Delivery (plan 2026-12-22), batch B3, groups A-D: the
/// workspace half. The release gate reads `releaseAttention(at:)` (a running
/// background agent alone no longer closes it), a main `/deliver` `Stop`
/// whose `prompt_id` matches the active turn ends it for the gate, every
/// busy-to-open change of that read re-arms through one entry point, and
/// `StopFailure` reaches `/deliver`. Group E (batch B3b, IR45-IR58): a
/// Claude nudge whose CR the continuation withheld is kept as a record and
/// resumed (CR only, 2 s after a main `Stop`/`StopFailure` or a
/// busy-to-open transition) when the keystroke count, the unsent stamp,
/// the generation, the authority and the full gate all still allow it.
/// IR59 is the manual check M6 and has no test.
///
/// **Harness** (the `AutoDeliverRetryTests` shape): a `PeerReleaseFixture`,
/// a `HeldPromptScheduleSleeper` installed as
/// `workspace.promptScheduleSleepForTesting`, and one clock installed as both
/// `workspace.attention.now` and `workspace.promptScheduleNowForTesting`.
/// Every `/deliver` passes `acceptedAt: clock.now`, and every `/hook` event
/// goes through `applyHookEvent(_:at: clock.now)`, never the one-argument
/// overload, so the hold and the skew read the gate's own clock (plan's
/// fixture rule). Each schedule's real Task enters the held sleeper; a test
/// reads the ACTUAL sleep request, releases it, and awaits the Task. Every
/// await on a held sleep is bounded by `entered(after:task:timerID:purpose:)`.
///
/// **Transition counting.** Rows that must prove the busy-to-open callback
/// ran (and then did nothing) wrap the workspace-wired
/// `onReleaseAttentionOpened`: the wrapper requires the wired closure exists,
/// counts, and forwards to it.
///
/// Literals: the first wake is 2 s; the retry table is 5, 15, 30, 60, 120 s;
/// the hold is 10 s. `nb` is `PeerReleaseFixture.nudgeBytes`, written out
/// independently of `PeerMessageText`; CR is `0x0d`. `a1` is the probe's
/// agent id.
@MainActor
@Suite("Idle reconcile delivery: release gate input, /deliver Stop evidence, reconcile, StopFailure")
struct IdleReconcileDeliveryTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture
    private typealias Fx = BackgroundAgentFixture
    private typealias Schedule = PaneWorkspace.PeerAutoDeliverSchedule
    private typealias Entry = HeldPromptScheduleSleeper.Entry
    private typealias Resume = PaneWorkspace.PeerWithheldReturnResume

    private static let a1 = Fx.a

    /// Shift-Tab: a non-draft key (it moves `keystrokeCount` but neither
    /// `draftKeystrokeAt` nor the gate's possible-draft read), so a row that
    /// types it is decided by the count rule alone.
    private static let shiftTab: [UInt8] = [0x1b, 0x5b, 0x5a]

    /// IR52's arms: the control (authority intact, so the resume writes the
    /// CR), the toggle turned off, and the waiting message dismissed.
    nonisolated enum AuthorityArm: Sendable, CaseIterable {
        case control, toggleOff, dismissed
    }

    /// The pane's pending resume slot and its real Task's held 2 s sleep.
    /// Purpose-filtered, not timer-filtered, so an implementation that keys
    /// the sleep by another id still matches instead of hanging the await.
    private static func resumeEntry(_ workspace: PaneWorkspace, _ sleeper: HeldPromptScheduleSleeper, _ session: PaneSession) async throws -> (slot: Resume, entry: Entry) {
        let slot = try #require(workspace.withheldReturnResumes[session.id], "no withheld-Return resume is pending")
        let entered = await sleeper.entered(after: 0, task: slot.task, purpose: .resumeReturn)
        let entry = try #require(entered, "the resume's real Task did not enter the held sleeper")
        return (slot, entry)
    }

    /// Cancels the resume Tasks of a fixture whose own `stop()` predates
    /// them (the scheduled and Codex fixtures).
    private static func cancelResumes(_ workspace: PaneWorkspace) {
        for resume in workspace.withheldReturnResumes.values { resume.task.cancel() }
    }

    @MainActor
    final class Counter {
        var value = 0
    }

    @MainActor
    private struct Harness {
        final class Clock { var now = Date() }
        let fixture: PeerReleaseFixture
        let sleeper: HeldPromptScheduleSleeper
        let clock: Clock
        var workspace: PaneWorkspace { fixture.workspace }
        var bert: PaneSession { fixture.bert }

        static func make() async throws -> Harness {
            let fixture = try await PeerReleaseFixture.make()
            let sleeper = HeldPromptScheduleSleeper()
            let clock = Clock()
            fixture.workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
            fixture.workspace.promptScheduleNowForTesting = { clock.now }
            fixture.workspace.attention.now = { clock.now }
            try #require(fixture.workspace.scheduledAutoDelivers.isEmpty, "harness premise: no wake exists before the test")
            return Harness(fixture: fixture, sleeper: sleeper, clock: clock)
        }

        /// Cancels every live Task before the drained sleeps can resume it.
        func stop() {
            sleeper.finish()
            for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
            for pending in workspace.pendingReleaseReturns.values { pending.task.cancel() }
            for resume in workspace.withheldReturnResumes.values { resume.task.cancel() }
            fixture.stop()
        }

        func live(_ session: PaneSession? = nil) -> Schedule? {
            workspace.scheduledAutoDelivers[(session ?? bert).id]
        }

        func wakeEntry(_ schedule: Schedule) async throws -> Entry {
            let entered = await sleeper.entered(after: 0, task: schedule.task, timerID: schedule.id, purpose: .wake)
            let entry = try #require(entered, "the schedule's real Task entered the held sleeper")
            try #require(entry.request.timerID == schedule.id && entry.request.purpose == .wake, "the entry is this schedule's wake")
            return entry
        }

        func release(_ entry: Entry, of schedule: Schedule) async {
            sleeper.release(entry)
            await schedule.task.value
        }

        func bytes(_ session: PaneSession? = nil) throws -> [UInt8] {
            try fixture.bytes(session ?? bert)
        }

        @discardableResult
        func deliver(_ name: String, from session: PaneSession? = nil, prompt: String? = nil, promptID: String? = nil, agentID: String? = nil, sessionID: UUID? = nil) throws -> DeliveryAnswer {
            try fixture.deliver(name, from: session ?? bert, prompt: prompt, acceptedAt: clock.now, sessionID: sessionID, agentID: agentID, promptID: promptID)
        }

        /// A `/hook` event on the gate's clock.
        func hook(_ event: HookEvent, on session: PaneSession? = nil) {
            (session ?? bert).applyHookEvent(event, at: clock.now)
        }

        /// A main-turn `/hook` event (no agent id) on the gate's clock.
        func hook(_ name: String, _ promptID: String = "p", on session: PaneSession? = nil) {
            hook(HookEvent(hookEventName: name, promptID: promptID), on: session)
        }

        func queue(to session: PaneSession? = nil, from sender: PaneSession? = nil, _ body: String = "reconcile me") throws -> PeerMessageID {
            let id = try fixture.queue(from: sender ?? fixture.alice, to: session ?? bert, body: body)
            try #require(workspace.messages.record(id)?.state == .queued, "premise: the message is queued")
            return id
        }

        func waiting(_ session: PaneSession? = nil) -> Int {
            let id = (session ?? bert).id
            return workspace.messages.waitingCounts(for: [id])[id] ?? 0
        }

        /// Wraps the workspace-wired busy-to-open callback with a counter.
        /// Premise: the workspace wired it (plan step 4).
        func countTransitions(on session: PaneSession? = nil) throws -> Counter {
            let target = session ?? bert
            let wired = try #require(target.onReleaseAttentionOpened, "the workspace did not wire onReleaseAttentionOpened")
            let counter = Counter()
            target.onReleaseAttentionOpened = {
                counter.value += 1
                wired()
            }
            return counter
        }

        /// Cancels and removes the live wake, leaving the pane with waiting
        /// messages and no schedule (a fixture shortcut: no production path
        /// reaches "queued, toggle on, no schedule" synchronously).
        func dropLiveWake(_ session: PaneSession? = nil) throws {
            let target = session ?? bert
            let wake = try #require(live(target), "premise: a wake exists to drop")
            wake.task.cancel()
            workspace.scheduledAutoDelivers[target.id] = nil
            try #require(live(target) == nil, "premise: the wake was dropped")
        }

        /// Main turn p (human prompt on both routes) with agent a1 started,
        /// then a message queued mid-turn, then p's `Stop` on both routes
        /// (`/deliver` carrying `prompt_id` p) at `c`, with a1 still running.
        /// Returns `c` and the Stop's replacing wake.
        func endTurnWithA1RunningAndAMessageQueued() throws -> (c: Date, wake: Schedule) {
            workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
            try deliver("UserPromptSubmit")
            hook("UserPromptSubmit")
            hook(Fx.start(IdleReconcileDeliveryTests.a1))
            _ = try queue()
            clock.now = clock.now.addingTimeInterval(1)
            let c = clock.now
            hook(Fx.stop("p", [Fx.run(IdleReconcileDeliveryTests.a1)]))
            try deliver("Stop", promptID: "p")
            try #require(bert.attentionSignal.activePromptID == nil, "premise: the main turn ended on /hook")
            try #require(bert.attentionSignal.agents[IdleReconcileDeliveryTests.a1]?.isRunning == true, "premise: a1 still runs")
            try #require(bert.attention(at: c) == .working, "premise: the rail reads the running agent as working")
            let wake = try #require(live(), "premise: the /deliver Stop scheduled a wake")
            return (c, wake)
        }

        /// The ladder held on a refusal: six releases (2, 5, 15, 30, 60,
        /// 120 s), no schedule left, nothing written. The block must hold
        /// throughout and the clock does not move.
        func exhaustLadder() async throws {
            var schedule = try #require(live(), "premise: a wake exists to exhaust")
            for attempt in 1...5 {
                let entry = try await wakeEntry(schedule)
                await release(entry, of: schedule)
                schedule = try #require(live(), "premise: re-evaluation \(attempt) was scheduled")
                try #require(schedule.retryAttempt == attempt, "premise: the chain advanced one attempt")
            }
            let last = try await wakeEntry(schedule)
            await release(last, of: schedule)
            try #require(live() == nil, "premise: the ladder is exhausted")
            try #require(try bytes().isEmpty, "premise: six refusals wrote nothing")
        }

        // MARK: Group E helpers

        /// A message queued and its nudge written (human "Deliver now" with
        /// the toggle off, or the send's own auto-deliver wake with it on),
        /// then main turn `g` started on `/hook` inside the 150 ms gap, so
        /// the CR continuation withholds (`.working`). This shape withholds
        /// on today's code too, so a row built on it fails on the record,
        /// not on the setup. Returns the message id.
        func withholdByATurnInTheGap(automatic: Bool) async throws -> PeerMessageID {
            if automatic {
                workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
            }
            let id = try queue()
            if automatic {
                let wake = try #require(live(), "premise: the send scheduled a wake")
                let entry = try await wakeEntry(wake)
                await release(entry, of: wake)
            } else {
                try #require(live() == nil, "premise: toggle off, no wake")
                try #require(workspace.releasePeerMessages(to: bert.id, inWindow: fixture.window, at: clock.now) == .released, "premise: Deliver now released")
            }
            try #require(try bytes() == P.nudgeBytes, "premise: the nudge was written")
            try #require(workspace.pendingReleaseReturns[bert.id] != nil, "premise: the CR is pending")
            hook("UserPromptSubmit", "g")
            workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
            try #require(try bytes() == P.nudgeBytes, "premise: the CR was withheld")
            try #require(workspace.unsentNudgeSetAt[bert.id] != nil, "premise: the withheld nudge is marked unsent")
            return id
        }

        /// The withheld-Return record, with every field checked against an
        /// independent read: the origin given, bert's generation, bert's
        /// keystroke count now (nothing typed since the write), and the
        /// unsent stamp the withhold just wrote.
        @discardableResult
        func requireRecord(origin: PaneWorkspace.PeerReleasePendingReturn.Origin) throws -> PaneWorkspace.PeerWithheldReturn {
            let record = try #require(workspace.withheldReturns[bert.id], "the withheld CR left no record")
            try #require(record.origin == origin, "the record carries the wrong origin")
            try #require(record.generation == bert.generation, "the record is not for the current generation")
            try #require(record.wakeReason == .peerMessages, "the record carries the wrong wake reason")
            try #require(record.keystrokeCountAtWrite == bert.keystrokeCount, "the record's keystroke count is not the count at the write")
            try #require(record.unsentStamp == workspace.unsentNudgeSetAt[bert.id], "the record's unsent stamp is not the one the withhold wrote")
            return record
        }

        /// Turn `g` ends 1 s later on both routes (`/deliver` carrying its
        /// `prompt_id`): the triggers that schedule the resume.
        func endGapTurn() throws {
            clock.now = clock.now.addingTimeInterval(1)
            hook("Stop", "g")
            try deliver("Stop", promptID: "g")
        }

        func resumeEntry() async throws -> (slot: Resume, entry: Entry) {
            try await IdleReconcileDeliveryTests.resumeEntry(workspace, sleeper, bert)
        }

        func release(_ resume: (slot: Resume, entry: Entry)) async {
            sleeper.release(resume.entry)
            await resume.slot.task.value
        }
    }

    // MARK: - A. Gate input

    /// **Row IR1, the positive control (field symptom).** Main turn p ended
    /// on both routes while a1 runs, one message queued, toggle on: the
    /// `/deliver` Stop's wake sleeps 2 s and its first evaluation writes
    /// exactly nb; no retry schedule exists after it.
    ///
    /// Production edit that makes this fail: in `releaseAttention(at:)`,
    /// read `isWorking(at:)` instead of `isMainTurnWorking(at:)` (the plan's
    /// positive-control mutation: `[]` and a 5 s retry); or revert the
    /// scheduled wake's gate call (`runScheduledAutoDeliver`) to
    /// `attention(at:)`.
    @Test func aRunningBackgroundAgentNoLongerHoldsTheStopWake() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        let entry = try await h.wakeEntry(setup.wake)
        try #require(entry.request.duration == .seconds(2), "premise: the Stop wake sleeps 2 s")
        h.clock.now = setup.c.addingTimeInterval(2)
        await h.release(entry, of: setup.wake)
        #expect(try h.bytes() == P.nudgeBytes, "the Stop wake wrote nothing while a background agent runs")
        #expect(h.live() == nil, "a retry was scheduled after the first evaluation")
    }

    /// **Row IR2.** The same state, human "Deliver now" (toggle off, so no
    /// wake competes): `.released` and exactly nb.
    ///
    /// Production edit that makes this fail: revert `releasePeerMessages`'
    /// gate call to `attention(at:)`.
    @Test func deliverNowIsAvailableWhileABackgroundAgentRuns() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        h.hook(Fx.start(Self.a1))
        _ = try h.queue()
        try #require(h.live() == nil, "premise: toggle off, no wake")
        h.clock.now = h.clock.now.addingTimeInterval(1)
        h.hook(Fx.stop("p", [Fx.run(Self.a1)]))
        try h.deliver("Stop", promptID: "p")
        try #require(h.bert.attentionSignal.agents[Self.a1]?.isRunning == true, "premise: a1 still runs")
        #expect(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "Deliver now was blocked while a background agent runs")
        #expect(try h.bytes() == P.nudgeBytes)
    }

    /// **Row IR4, SP2.** Main idle, a1 running: the gate is open (the
    /// paired positive, which also shows the closures below come from the
    /// prompt, not the agent). a1's own `PermissionRequest` closes it
    /// `.needsYou`; a visit leaves it `.closed(.working)` (the pending
    /// background prompt); a wake then writes nothing.
    ///
    /// Production edit that makes this fail: drop the pending-prompt clause
    /// from `releaseAttention(at:)` (nb after the visit, SP2's named
    /// falsifier); or (positive) read `isWorking(at:)` there.
    @Test func aVisitNeverOpensTheGateOverABackgroundAgentsPrompt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        h.hook(Fx.start(Self.a1))
        h.hook(Fx.stop("p", [Fx.run(Self.a1)]))
        try h.deliver("Stop", promptID: "p")
        _ = try h.queue()
        try #require(h.live() == nil, "premise: toggle off, no wake")
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .open, "positive: main idle with a1 running is not open")

        h.hook(HookEvent(hookEventName: "PermissionRequest", promptID: "p", agentID: Self.a1, toolName: "Bash"))
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.needsYou))

        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.working), "a visit opened the gate over a pending agent prompt")

        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let wake = try #require(h.live(), "premise: toggle-on scheduled a wake")
        let entry = try await h.wakeEntry(wake)
        await h.release(entry, of: wake)
        #expect(try h.bytes().isEmpty, "a wake typed into a background agent's permission prompt")
    }

    /// IR13/IR13b's shared setup: IR1's state, then a1's `SubagentStop` at
    /// c+1 (hold to c+11). The Stop wake at c+2 and its first retry at c+7
    /// are refused; the second retry (attempt 2, 15 s) is returned held.
    private func heldThroughSecondRetry(_ h: Harness) async throws -> (c: Date, s2: Schedule, e2: Entry) {
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        let c = setup.c
        let e0 = try await h.wakeEntry(setup.wake)
        try #require(e0.request.duration == .seconds(2), "premise: the Stop wake sleeps 2 s")
        h.clock.now = c.addingTimeInterval(1)
        h.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        try #require(h.bert.attentionSignal.agents[Self.a1]?.isRunning == false, "premise: a1 stopped at c+1")

        h.clock.now = c.addingTimeInterval(2)
        await h.release(e0, of: setup.wake)
        #expect(try h.bytes().isEmpty, "the wake at c+2, 1 s after the agent's stop, was not held")
        let s1 = try #require(h.live(), "the held wake at c+2 scheduled no retry")
        #expect(s1.retryAttempt == 1)
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(5))

        h.clock.now = c.addingTimeInterval(7)
        await h.release(e1, of: s1)
        #expect(try h.bytes().isEmpty, "the retry at c+7, 6 s after the agent's stop, was not held")
        let s2 = try #require(h.live(), "the held retry at c+7 scheduled no second retry")
        #expect(s2.retryAttempt == 2)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(15))
        return (c, s2, e2)
    }

    /// **Row IR13, SP3b.** a1 stops at c+1 with the main turn idle; the
    /// wake is evaluated at c+2 (refused), c+7 (refused) and c+11
    /// (11 - 1 = 10 s, the hold is over): nb. Sleeps 2, 5, 15 s.
    ///
    /// Production edit that makes this fail: delete the hold clause from
    /// `releaseAttention(at:)` (nb at c+2, SP3b's named falsifier); or hold
    /// for longer than 10 s.
    @Test func theHoldDelaysTheWakeUntilTenSecondsAfterTheAgentsStop() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let held = try await heldThroughSecondRetry(h)
        h.clock.now = held.c.addingTimeInterval(11)
        await h.release(held.e2, of: held.s2)
        #expect(try h.bytes() == P.nudgeBytes, "the wake 10 s after the agent's stop did not deliver")
    }

    /// **Row IR13b.** The same chain with its third evaluation at c+10.999
    /// (9.999 s after the stop): refused, and the chain continues at
    /// attempt 3 with a 30 s sleep.
    ///
    /// Production edit that makes this fail: a hold shorter than 10 s; or
    /// `<=`/`>=` confusion that ends it early.
    @Test func theHoldStillRefusesAMillisecondBeforeItEnds() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let held = try await heldThroughSecondRetry(h)
        h.clock.now = held.c.addingTimeInterval(10.999)
        await h.release(held.e2, of: held.s2)
        #expect(try h.bytes().isEmpty, "the wake 9.999 s after the agent's stop delivered")
        let s3 = try #require(h.live(), "the refusal at c+10.999 scheduled no retry")
        #expect(s3.retryAttempt == 3)
        let e3 = try await h.wakeEntry(s3)
        #expect(e3.request.duration == .seconds(30))
    }

    /// **Row IR14, the workspace half.** A helper's `SubagentStop` (never
    /// started, `agent_type: ""`) at c+1 sets no hold: the Stop wake at c+2
    /// writes nb. Paired positive (a second workspace): a started agent's
    /// stop at c+1 holds the same wake (nothing at c+2).
    ///
    /// Production edit that makes this fail: hold on every `SubagentStop`
    /// (the helper arm writes nothing); or (positive) never hold.
    @Test func aHelperStopDoesNotHoldTheWake() async throws {
        let helper = try await Harness.make()
        defer { helper.stop() }
        helper.workspace.setAutoDeliverPeerMessages(paneID: helper.bert.id, enabled: true)
        try helper.deliver("UserPromptSubmit")
        helper.hook("UserPromptSubmit")
        _ = try helper.queue()
        helper.clock.now = helper.clock.now.addingTimeInterval(1)
        let c = helper.clock.now
        helper.hook(Fx.stop("p", []))
        try helper.deliver("Stop", promptID: "p")
        let wake = try #require(helper.live(), "premise: the Stop scheduled a wake")
        let entry = try await helper.wakeEntry(wake)
        helper.clock.now = c.addingTimeInterval(1)
        helper.hook(Fx.agentStop(Fx.h, [], agentType: ""))
        try #require(helper.bert.attentionSignal.agents[Fx.h]?.hasStarted == false, "premise: the helper's record never started")
        helper.clock.now = c.addingTimeInterval(2)
        await helper.release(entry, of: wake)
        #expect(try helper.bytes() == P.nudgeBytes, "a never-started helper's stop held the wake")

        let started = try await Harness.make()
        defer { started.stop() }
        let setup = try started.endTurnWithA1RunningAndAMessageQueued()
        let startedEntry = try await started.wakeEntry(setup.wake)
        started.clock.now = setup.c.addingTimeInterval(1)
        started.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        started.clock.now = setup.c.addingTimeInterval(2)
        await started.release(startedEntry, of: setup.wake)
        #expect(try started.bytes().isEmpty, "positive: a started agent's stop did not hold the wake")
    }

    /// **Row IR15, the workspace half.** After a1's stop at c+1 holds the
    /// c+2 wake, the `<task-notification>` turn tn starts on `/hook` at c+3
    /// (clearing the hold) and ends at c+4 on both routes: its Stop's
    /// replacing wake (attempt 0, 2 s) delivers nb at c+6, inside the
    /// original hold window (c+1 to c+11).
    ///
    /// Production edit that makes this fail: never clear the hold on a main
    /// `UserPromptSubmit` (the c+6 wake is refused); or delete the hold
    /// (the c+2 wake already writes).
    @Test func theTaskNotificationTurnEndsTheHold() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        let c = setup.c
        let e0 = try await h.wakeEntry(setup.wake)
        h.clock.now = c.addingTimeInterval(1)
        h.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        h.clock.now = c.addingTimeInterval(2)
        await h.release(e0, of: setup.wake)
        #expect(try h.bytes().isEmpty, "the wake 1 s after the agent's stop was not held")
        _ = try #require(h.live(), "the held wake scheduled no retry")

        h.clock.now = c.addingTimeInterval(3)
        h.hook("UserPromptSubmit", "tn")
        h.clock.now = c.addingTimeInterval(4)
        h.hook(Fx.stop("tn", []))
        try h.deliver("Stop", promptID: "tn")
        let s2 = try #require(h.live(), "the task-notification Stop scheduled no wake")
        #expect(s2.retryAttempt == 0)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(2))
        h.clock.now = c.addingTimeInterval(6)
        await h.release(e2, of: s2)
        #expect(try h.bytes() == P.nudgeBytes, "the wake after the task-notification turn was still held")
    }

    // MARK: - B. /deliver Stop evidence

    /// **Row IR18, race X2.** `/deliver` `Stop` with `prompt_id` p arrives
    /// before the `/hook` `Stop` p: the first wake (2 s) writes nb, with no
    /// attempt-1 schedule. The late `/hook` Stop then types nothing more.
    ///
    /// Production edit that makes this fail: never record the `/deliver`
    /// Stop's id (`noteMainDeliverStop` not called, or the ring not read in
    /// `releaseAttention(at:)`): the wake reads `.working` and retries at
    /// 5 s; or (second half) let a late Stop re-nudge.
    @Test func aDeliverStopBeforeTheHookStopDeliversAtTheFirstWake() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        _ = try h.queue()
        try h.deliver("Stop", promptID: "p")
        try #require(h.bert.attention(at: h.clock.now) == .working, "premise: the /hook Stop has not arrived")
        let s1 = try #require(h.live(), "premise: the /deliver Stop scheduled a wake")
        let e1 = try await h.wakeEntry(s1)
        try #require(e1.request.duration == .seconds(2), "premise: the wake sleeps 2 s")
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(e1, of: s1)
        #expect(try h.bytes() == P.nudgeBytes, "the first wake after a matching /deliver Stop wrote nothing")
        #expect(h.live() == nil, "an attempt-1 retry was scheduled")

        h.hook("Stop")
        if let late = h.live() {
            let lateEntry = try await h.wakeEntry(late)
            await h.release(lateEntry, of: late)
        }
        #expect(try h.bytes() == P.nudgeBytes, "the late /hook Stop typed a second nudge")
    }

    /// **Row IR21.** The `/hook` `Stop` is lost; the `/deliver` `Stop` p
    /// arrived: the wake delivers at 2 s, while the rail (`attention(at:)`)
    /// still reads `.working` (D2: attention comes only from `/hook`).
    ///
    /// Production edit that makes this fail: never consult the ring (no
    /// delivery); or end the signal's main turn from `/deliver` (the rail
    /// half).
    @Test func aLostHookStopIsCoveredByTheDeliverStopForTheGateOnly() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        _ = try h.queue()
        try h.deliver("Stop", promptID: "p")
        let s1 = try #require(h.live(), "premise: the /deliver Stop scheduled a wake")
        let e1 = try await h.wakeEntry(s1)
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(e1, of: s1)
        #expect(try h.bytes() == P.nudgeBytes, "a /deliver Stop for the active turn did not open the gate")
        #expect(h.bert.attention(at: h.clock.now) == .working, "a /deliver Stop moved the rail")
        #expect(h.bert.attentionSignal.activePromptID == "p", "a /deliver Stop ended the signal's main turn")
    }

    /// **Row IR24, SP9.** Off-main `/deliver` Stops (an agent-carrying one,
    /// and one with an unintroduced session id) record no evidence: the
    /// ring stays empty and the gate input stays `.working`. Paired
    /// positive: the main `/deliver` Stop p records `["p"]`.
    ///
    /// Production edit that makes this fail: call `noteMainDeliverStop`
    /// before the `isMainDelivery` guard (SP9's named falsifier); or
    /// (positive) never call it.
    @Test func offMainDeliverStopsRecordNoEvidence() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        try h.deliver("Stop", promptID: "p", agentID: "agent-off-main")
        try h.deliver("Stop", promptID: "p", sessionID: UUID())
        #expect(h.bert.deliverStoppedPromptIDs.isEmpty, "an off-main /deliver Stop was recorded as evidence")
        #expect(h.bert.releaseAttention(at: h.clock.now) == .working)

        try h.deliver("Stop", promptID: "p")
        #expect(h.bert.deliverStoppedPromptIDs == ["p"], "positive: the main /deliver Stop was not recorded")
    }

    // MARK: - C. Busy-to-open reconcile

    /// **Row IR27.** A Codex wake refused `.working` returns with no
    /// schedule (Codex refusals are not retried). The `/hook` `Stop` for
    /// that turn is a busy-to-open transition: exactly one schedule, and
    /// exactly one native queue request when it runs; no PTY bytes.
    ///
    /// Production edit that makes this fail: wire no busy-to-open callback,
    /// or have `reconcileAutomaticWake` skip the scheduler.
    @Test func aCodexHookStopReArmsARefusedWake() async throws {
        let fixture = try await CodexPeerAutoDeliverFixture.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        fixture.workspace.setAutoDeliverPeerMessages(paneID: codex.id, enabled: true)
        codex.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "t1"))
        try #require(codex.attention == .working, "premise: the Codex turn is running")
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: the send scheduled a wake")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: codex.id)
        try #require(fixture.scheduleID() == nil, "premise: a Codex refusal leaves no schedule")
        try #require(fixture.recorder.requests.isEmpty, "premise: the refused wake made no native call")

        codex.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t1"))
        #expect(fixture.scheduleID() != nil, "the Codex /hook Stop did not re-arm the refused wake")
        let request = try await fixture.dispatch()
        #expect(request.paneID == codex.id)
        #expect(fixture.recorder.requests.count == 1)
        #expect(try fixture.base.bytes(codex).isEmpty)
    }

    /// **Row IR27b.** A Codex transition while a native queue child is in
    /// flight only sets `recheckRequested` (the existing flight rule):
    /// no schedule, no second native request.
    ///
    /// Production edit that makes this fail: have the transition bypass
    /// `scheduleAutoDeliverIfNeeded`'s flight check (a schedule or a second
    /// request); or (positive) never reconcile.
    @Test func aCodexTransitionDuringAQueueFlightOnlyRequestsARecheck() async throws {
        let fixture = try await CodexPeerAutoDeliverFixture.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        let codex = fixture.codex
        fixture.recorder.handler = { await held.run($0) }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: codex.id, enabled: true)
        _ = try fixture.queue()
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: codex.id)
        let entered = await StatusLineScriptTests.awaitCondition { held.enteredRequest != nil }
        try #require(entered, "premise: the continuation entered the held native runner")
        try #require(fixture.workspace.codexPeerQueueFlights[codex.id]?.recheckRequested == false, "premise: no recheck requested yet")

        codex.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "t2"))
        codex.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t2"))
        #expect(fixture.workspace.codexPeerQueueFlights[codex.id]?.recheckRequested == true, "the transition during a flight requested no recheck")
        #expect(fixture.scheduleID() == nil, "the transition scheduled a wake during a flight")
        #expect(fixture.recorder.requests.count == 1, "the transition made a second native request")
    }

    /// **Row IR28.** A Claude scheduled-prompt wake refused `.working`
    /// returns with no schedule (scheduled refusals are not retried); the
    /// `/hook` `Stop` re-arms the scheduled wake, which writes the scheduled
    /// nudge.
    ///
    /// Production edit that makes this fail: no busy-to-open reconcile; or
    /// a reconcile that schedules only peer-message wakes.
    @Test func aClaudeScheduledWakeIsReArmedByTheHookStop() async throws {
        let fixture = try await PromptScheduleFixture.make(cli: .claude)
        defer { fixture.stop() }
        let session = fixture.session
        _ = try fixture.arm()
        let id = try await fixture.due()
        let wake = try #require(fixture.workspace.scheduledAutoDelivers[session.id], "premise: the due occurrence scheduled a wake")
        let entered = await fixture.sleeper.entered(after: 0, task: wake.task, timerID: wake.id, purpose: .wake)
        let entry = try #require(entered, "premise: the wake entered the held sleeper")
        session.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p"), at: fixture.clock.now)
        try #require(session.attention(at: fixture.clock.now) == .working, "premise: the turn is running at the wake clock")
        fixture.sleeper.release(entry)
        await wake.task.value
        try #require(try fixture.base.bytes(session).isEmpty, "premise: the working refusal wrote nothing")
        try #require(fixture.workspace.scheduledAutoDelivers[session.id] == nil, "premise: a scheduled refusal is not retried")

        session.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "p"), at: fixture.clock.now)
        let next = try #require(fixture.workspace.scheduledAutoDelivers[session.id], "the /hook Stop did not re-arm the scheduled wake")
        #expect(next.wakeReason == wake.wakeReason)
        let nextEntered = await fixture.sleeper.entered(after: 0, task: next.task, timerID: next.id, purpose: .wake)
        let nextEntry = try #require(nextEntered, "the re-armed wake entered the held sleeper")
        fixture.sleeper.release(nextEntry)
        await next.task.value
        #expect(try fixture.base.bytes(session) == Array(PromptScheduleDeliveryFixture.nudge(id).utf8))
    }

    /// **Row IR29.** An idle needs-you refusal runs the ladder out (six
    /// evaluations, no schedule left); the visit that discharges it is a
    /// busy-to-open transition: an attempt-0 schedule with a 2 s sleep,
    /// which writes nb.
    ///
    /// Production edit that makes this fail: compute no transition in
    /// `dischargeAttention(reason:)`; or reconcile with a retry attempt.
    @Test func aVisitAfterAnExhaustedLadderReArmsTheWake() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        try h.fixture.raiseIdleNeedsYou(h.bert)
        try await h.exhaustLadder()

        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        let fresh = try #require(h.live(), "the visit after an exhausted ladder scheduled nothing")
        #expect(fresh.retryAttempt == 0)
        let entry = try await h.wakeEntry(fresh)
        #expect(entry.request.duration == .seconds(2))
        await h.release(entry, of: fresh)
        #expect(try h.bytes() == P.nudgeBytes)
    }

    /// **Row IR30, SP5.** A transition while ladder retry S1 is pending
    /// runs the callback once and keeps S1 (same id, attempt 1).
    ///
    /// Production edit that makes this fail: reconcile with
    /// `replacingPending: true` (S1 replaced, SP5's named falsifier); or
    /// wire no callback (the count premise).
    @Test func aTransitionKeepsAPendingLadderRetry() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "premise: the working refusal scheduled S1")
        try #require(s1.retryAttempt == 1, "premise: S1 is attempt 1")
        let counter = try h.countTransitions()

        h.hook("Stop")
        #expect(counter.value == 1, "the /hook Stop was not a busy-to-open transition")
        #expect(h.live()?.id == s1.id, "the transition replaced the pending ladder retry")
        #expect(h.live()?.retryAttempt == 1)
    }

    /// **Row IR31.** A transition schedules nothing when the toggle is off
    /// (cleo, a message queued), when nothing is waiting (bert, toggle on),
    /// or when no turn completed this generation (a pane opened after the
    /// fixture, toggle on, a message queued). Each arm counts exactly one
    /// callback, so the scheduler's own guards, not a missing trigger,
    /// decide.
    ///
    /// Production edit that makes this fail: a reconcile that bypasses
    /// `scheduleAutoDeliverIfNeeded`'s durable guards (toggle, waiting
    /// count, prompt readiness); or (count premise) no callback.
    @Test func aTransitionRespectsEveryDurableGuard() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let cleo = h.fixture.cleo
        try #require(!h.workspace.autoDeliverPeerMessages(paneID: cleo.id), "premise: cleo's toggle is off")
        _ = try h.queue(to: cleo)
        let cleoCount = try h.countTransitions(on: cleo)
        h.hook("UserPromptSubmit", "c1", on: cleo)
        h.hook("Stop", "c1", on: cleo)
        #expect(cleoCount.value == 1, "premise: cleo's Stop was a transition")
        #expect(h.live(cleo) == nil, "a transition scheduled with the toggle off")

        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try #require(h.waiting() == 0, "premise: nothing waits for bert")
        let bertCount = try h.countTransitions()
        h.hook("UserPromptSubmit", "b1")
        h.hook("Stop", "b1")
        #expect(bertCount.value == 1, "premise: bert's Stop was a transition")
        #expect(h.live() == nil, "a transition scheduled with nothing waiting")

        let dan = try W.openRunningPane(h.workspace, "Dan", in: h.fixture.alpha)
        try #require(dan.messagingState == .available, "premise: Dan is registered")
        h.workspace.setAutoDeliverPeerMessages(paneID: dan.id, enabled: true)
        _ = try h.queue(to: dan)
        try #require(h.live(dan) == nil, "premise: no completed turn, no schedule")
        let danCount = try h.countTransitions(on: dan)
        h.hook("UserPromptSubmit", "d1", on: dan)
        h.hook("Stop", "d1", on: dan)
        #expect(danCount.value == 1, "premise: Dan's Stop was a transition")
        #expect(h.live(dan) == nil, "a transition scheduled with no completed turn this generation")
        #expect(try h.bytes(dan).isEmpty)
    }

    /// **Row IR35, SP8.** The last agent's `SubagentStop` with a message
    /// queued and no schedule is not a trigger (it starts the hold, an
    /// open-to-busy change): no callback, no schedule. Paired positive: the
    /// task-notification turn's `Stop` afterwards is a transition and
    /// schedules.
    ///
    /// Production edit that makes this fail: call reconcile on
    /// `SubagentStop` (SP8's named falsifier); or (positive) no callback.
    @Test func theLastAgentsStopIsNotATrigger() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        try h.dropLiveWake()
        let counter = try h.countTransitions()

        h.clock.now = setup.c.addingTimeInterval(1)
        h.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        #expect(counter.value == 0, "the last agent's stop called back")
        #expect(h.live() == nil, "the last agent's stop scheduled a wake")

        h.clock.now = setup.c.addingTimeInterval(2)
        h.hook("UserPromptSubmit", "tn")
        h.clock.now = setup.c.addingTimeInterval(3)
        h.hook(Fx.stop("tn", []))
        #expect(counter.value == 1, "positive: the task-notification Stop did not call back")
        #expect(h.live() != nil, "positive: the task-notification Stop scheduled nothing")
    }

    /// **Row IR36.** The wired callback, invoked after quit or after the
    /// pane closed, schedules and writes nothing. Paired positive: the same
    /// callback before quit, with a message waiting and no schedule,
    /// schedules.
    ///
    /// Production edit that makes this fail: a reconcile that skips the
    /// scheduler's quitting or runtime guards; or (positive) a callback that
    /// does nothing.
    @Test func theCallbackActsOnNothingAfterQuitOrClose() async throws {
        let quit = try await Harness.make()
        defer { quit.stop() }
        quit.workspace.setAutoDeliverPeerMessages(paneID: quit.bert.id, enabled: true)
        _ = try quit.queue()
        try quit.dropLiveWake()
        let wired = try #require(quit.bert.onReleaseAttentionOpened, "the workspace did not wire onReleaseAttentionOpened")
        wired()
        #expect(quit.live() != nil, "positive: the callback with a message waiting scheduled nothing")
        try quit.dropLiveWake()
        let port = try quit.fixture.port(quit.bert)
        let before = port.sentData.flatMap { $0 }
        quit.workspace.terminateAllForApplicationQuit()
        wired()
        #expect(quit.workspace.scheduledAutoDelivers.isEmpty, "the callback scheduled after quit")
        #expect(port.sentData.flatMap { $0 } == before)

        let close = try await Harness.make()
        defer { close.stop() }
        close.workspace.setAutoDeliverPeerMessages(paneID: close.bert.id, enabled: true)
        _ = try close.queue()
        try close.dropLiveWake()
        let closeWired = try #require(close.bert.onReleaseAttentionOpened, "the workspace did not wire onReleaseAttentionOpened")
        let closePort = try close.fixture.port(close.bert)
        let closeBefore = closePort.sentData.flatMap { $0 }
        close.workspace.closePane(id: close.bert.id)
        closeWired()
        #expect(close.live() == nil, "the callback scheduled after close")
        #expect(closePort.sentData.flatMap { $0 } == closeBefore)
    }

    /// **Row IR37.** A pane spawned with old settings has no `/deliver`
    /// `StopFailure`, but its `/hook` `StopFailure` after an exhausted
    /// working ladder is a transition: an attempt-0 schedule (2 s) that
    /// writes nb.
    ///
    /// Production edit that makes this fail: no busy-to-open reconcile.
    @Test func aHookStopFailureReArmsAfterAnExhaustedLadder() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        _ = try h.queue()
        try await h.exhaustLadder()

        h.hook("StopFailure")
        let fresh = try #require(h.live(), "the /hook StopFailure after an exhausted ladder scheduled nothing")
        #expect(fresh.retryAttempt == 0)
        let entry = try await h.wakeEntry(fresh)
        #expect(entry.request.duration == .seconds(2))
        await h.release(entry, of: fresh)
        #expect(try h.bytes() == P.nudgeBytes)
    }

    // MARK: - D. StopFailure on /deliver

    /// **Row IR39.** A pane opened after the fixture (no main Stop yet,
    /// gate `.closed(.noCompletedTurn)`), toggle on, a message queued: its
    /// main `/deliver` `StopFailure` credits the turn (gate open) and
    /// schedules the replacing wake, which writes nb at 2 s.
    ///
    /// Production edit that makes this fail: leave `"StopFailure"` out of
    /// `endsTurn` in `handlePeerReleaseSideEffects` (no credit, no wake).
    @Test func aDeliverStopFailureCreditsTheTurnAndSchedules() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let dan = try W.openRunningPane(h.workspace, "Dan", in: h.fixture.alpha)
        try #require(dan.messagingState == .available, "premise: Dan is registered")
        h.workspace.setAutoDeliverPeerMessages(paneID: dan.id, enabled: true)
        _ = try h.queue(to: dan)
        try #require(h.live(dan) == nil, "premise: no completed turn, no schedule")
        try #require(h.workspace.peerReleaseGate(paneID: dan.id) == .closed(.noCompletedTurn), "premise: no turn completed this generation")

        try h.deliver("StopFailure", from: dan)
        #expect(h.workspace.peerReleaseGate(paneID: dan.id) == .open, "a main /deliver StopFailure did not credit the turn")
        let wake = try #require(h.live(dan), "a main /deliver StopFailure scheduled no wake")
        let entry = try await h.wakeEntry(wake)
        #expect(entry.request.duration == .seconds(2))
        await h.release(entry, of: wake)
        #expect(try h.bytes(dan) == P.nudgeBytes)
    }

    /// **Row IR40, characterisation (green by design).** The `/deliver`
    /// `StopFailure` answer is an empty 204 (`body == nil`) and an
    /// `offered` message stays `offered`: a failed turn is not proof the
    /// model saw it. `DeliveryResponder` and `deliveryResponse` are
    /// unchanged by the plan, which verified this at DR.swift:98-99 and
    /// MC.swift:1062-1077.
    ///
    /// Production edit that makes this fail: add `StopFailure` to
    /// `confirmingEvents` or `contentEvents` in `DeliveryResponder`.
    @Test func aDeliverStopFailureAnswersEmptyAndConfirmsNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let id = try h.queue()
        let offer = try h.deliver("UserPromptSubmit")
        try #require(offer.offered == [id], "premise: the human prompt offered the message")
        try #require(h.workspace.messages.record(id)?.state == .offered, "premise: the message is offered")

        let answer = try h.deliver("StopFailure")
        #expect(answer.body == nil, "a /deliver StopFailure answered with a body")
        #expect(answer.offered.isEmpty)
        #expect(h.workspace.messages.record(id)?.state == .offered, "a /deliver StopFailure confirmed an offer")
    }

    /// **Row IR41, SP9.** An off-main `/deliver` `StopFailure` (agent id)
    /// on a pane with no completed turn does nothing: the gate stays
    /// `.closed(.noCompletedTurn)` and nothing is scheduled. Paired
    /// positive: the main `StopFailure` then opens the gate.
    ///
    /// Production edit that makes this fail: credit the turn before the
    /// `isMainDelivery` guard; or (positive) ignore `StopFailure`.
    @Test func anOffMainDeliverStopFailureDoesNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let dan = try W.openRunningPane(h.workspace, "Dan", in: h.fixture.alpha)
        try #require(dan.messagingState == .available, "premise: Dan is registered")
        h.workspace.setAutoDeliverPeerMessages(paneID: dan.id, enabled: true)
        _ = try h.queue(to: dan)

        try h.deliver("StopFailure", from: dan, agentID: "agent-off-main")
        #expect(h.workspace.peerReleaseGate(paneID: dan.id) == .closed(.noCompletedTurn), "an off-main StopFailure credited the turn")
        #expect(h.live(dan) == nil, "an off-main StopFailure scheduled a wake")

        try h.deliver("StopFailure", from: dan)
        #expect(h.workspace.peerReleaseGate(paneID: dan.id) == .open, "positive: the main StopFailure did not credit the turn")
    }

    /// IR44/Q1's shared setup: a working refusal leaves retry S1 (attempt
    /// 1, 5 s) pending; turn p then ends in `StopFailure` on both routes,
    /// whose replacing wake (attempt 0, 2 s) writes nb; the CR follows; the
    /// nudge's own `UserPromptSubmit` offers the message (nothing waits) and
    /// opens turn n on `/hook`.
    private func nudgeAfterAStopFailure(_ h: Harness) async throws -> PeerMessageID {
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        let id = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "premise: the working refusal scheduled S1")
        try #require(s1.retryAttempt == 1, "premise: S1 is attempt 1")

        h.hook("StopFailure")
        try h.deliver("StopFailure", promptID: "p")
        let s2 = try #require(h.live(), "premise: a wake exists after the StopFailure")
        #expect(s2.retryAttempt == 0, "the /deliver StopFailure did not schedule a replacing wake")
        let e2 = try await h.wakeEntry(s2)
        try #require(e2.request.duration == .seconds(2), "the StopFailure's wake does not sleep 2 s")
        await h.release(e2, of: s2)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the wake wrote the nudge")
        let pending = try #require(h.workspace.pendingReleaseReturns[h.bert.id], "premise: the CR is pending")
        let entered = await h.sleeper.entered(after: 0, task: pending.task, timerID: pending.id, purpose: .returnKey)
        let crEntry = try #require(entered, "premise: the CR Task entered the held sleeper")
        h.sleeper.release(crEntry)
        await pending.task.value
        try #require(try h.bytes() == P.nudgeBytes + [0x0d], "premise: the CR was written")

        let offer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine)
        try #require(offer.offered == [id], "premise: the nudge's prompt offered the message")
        try #require(h.waiting() == 0, "premise: nothing waits")
        h.hook("UserPromptSubmit", "n")
        return id
    }

    /// **Row IR44.** The nudge's own turn n ends in `StopFailure` on both
    /// routes with nothing new queued: no wake, no second nudge.
    ///
    /// Production edit that makes this fail: schedule a `StopFailure`'s wake
    /// without the waiting-count guard (a second nb); or (setup positive)
    /// ignore `/deliver` `StopFailure` (S1 stays at attempt 1).
    @Test func aNudgeTurnEndingInStopFailureTypesNoSecondNudge() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await nudgeAfterAStopFailure(h)
        h.hook("StopFailure", "n")
        try h.deliver("StopFailure", promptID: "n")
        #expect(h.live() == nil, "a StopFailure with nothing waiting scheduled a wake")
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "a second nudge was typed")
    }

    /// **Row Q1 (approved 2026-12-22, no loop under a rate limit).** After
    /// the first `StopFailure`'s nudge, a second `StopFailure` with nothing
    /// newly queued, 31 s later (past the 30 s nudge-pending window, so no
    /// stamp masks the decision), types no further nudge and leaves no
    /// wake; the message stays offered, not re-queued.
    ///
    /// Production edit that makes this fail: re-queue an offered message on
    /// `StopFailure`, or schedule a wake on `StopFailure` regardless of the
    /// waiting count; or (setup positive) ignore `/deliver` `StopFailure`.
    @Test func aSecondStopFailureWithNothingNewQueuedDoesNotLoop() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let id = try await nudgeAfterAStopFailure(h)
        h.hook("StopFailure", "n")
        try h.deliver("StopFailure", promptID: "n")
        h.clock.now = h.clock.now.addingTimeInterval(31)
        h.hook("UserPromptSubmit", "r")
        h.hook("StopFailure", "r")
        try h.deliver("StopFailure", promptID: "r")
        if let wake = h.live() {
            let entry = try await h.wakeEntry(wake)
            await h.release(entry, of: wake)
        }
        #expect(h.live() == nil, "a second StopFailure left a wake")
        #expect(h.waiting() == 0, "a StopFailure re-queued the offered message")
        #expect(h.workspace.messages.record(id)?.state == .offered)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "a second StopFailure typed another nudge")
    }

    // MARK: - E. Withheld Return resume

    /// **Row IR45, race X1 (task notification inside the CR gap).** Main
    /// turn p ended on both routes at c while a1 runs; the Stop wake at c+2
    /// writes nb; a1's `SubagentStop` at c+2.05 falls inside the 150 ms gap
    /// by construction, so the CR continuation withholds (the hold reads
    /// `.working`) and records the write's keystroke count. The
    /// `<task-notification>` turn tn starts at c+3 (its `/deliver` prompt
    /// is classified `.taskNotification`, which clears nothing) and ends at
    /// c+5 on both routes: a held `.resumeReturn` sleep of 2 s, released at
    /// c+7, writes the CR alone. Bytes nb + CR, unsent cleared, the
    /// pending stamp at c+7, the record gone.
    ///
    /// Production edit that makes this fail: store no record at the
    /// gate-closed withhold site of `runPendingReleaseReturn`; or never call
    /// `scheduleWithheldReturnResume` from the main `/deliver` Stop or the
    /// transition; or omit the stamp or the unsent clear in
    /// `runWithheldReturnResume`; or delete the hold clause from
    /// `releaseAttention(at:)` (the CR is written inside the gap, SP3b).
    @Test func aTaskNotificationInsideTheReturnGapResumesTheReturn() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        let c = setup.c
        let e0 = try await h.wakeEntry(setup.wake)
        h.clock.now = c.addingTimeInterval(2)
        await h.release(e0, of: setup.wake)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the Stop wake at c+2 wrote the nudge while a1 runs")
        try #require(h.workspace.pendingReleaseReturns[h.bert.id] != nil, "premise: the CR is pending")

        h.clock.now = c.addingTimeInterval(2.05)
        h.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        try #require(h.bert.attentionSignal.agents[Self.a1]?.isRunning == false, "premise: a1 stopped inside the gap")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the hold withheld the CR")
        try h.requireRecord(origin: .autoDeliver)

        h.clock.now = c.addingTimeInterval(3)
        h.hook("UserPromptSubmit", "tn")
        try h.deliver("UserPromptSubmit", prompt: "<task-notification>x</task-notification>", promptID: "tn")
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] != nil, "premise: the task-notification prompt cleared the unsent mark")
        h.clock.now = c.addingTimeInterval(5)
        h.hook(Fx.stop("tn", []))
        try h.deliver("Stop", promptID: "tn")
        let resume = try await h.resumeEntry()
        #expect(resume.entry.request.duration == .seconds(2), "the resume does not sleep 2 s")

        h.clock.now = c.addingTimeInterval(7)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the resume did not write the withheld CR alone")
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "the resume left the unsent mark")
        #expect(h.workspace.nudgePendingSince[h.bert.id]?.at == c.addingTimeInterval(7), "the resume did not stamp the nudge pending at c+7")
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "the resume kept its record after writing")
    }

    /// **Row IR46, SP1 (keystroke inside the resume sleep).** A record
    /// exists (human origin) and the resume is held; the human types a lone
    /// Return, Shift-Tab or `a` before it runs: bytes are nb plus that
    /// slice only (no 0x0d of KlassTerm's own) and the record is gone. The
    /// control arm (nothing typed) is the paired positive: the same resume
    /// writes the CR.
    ///
    /// Production edit that makes this fail: delete the keystroke-count
    /// comparison in `runWithheldReturnResume` (SP1's named falsifier: an
    /// extra 0x0d on the Return and Shift-Tab arms; the record survives on
    /// the `a` arm, whose draft key closes the gate); or (control) never
    /// resume.
    @Test(arguments: [[], [0x0d], [0x1b, 0x5b, 0x5a], [0x61]] as [[UInt8]])
    func aKeystrokeDuringTheResumeSleepDropsTheRecord(slice: [UInt8]) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        if !slice.isEmpty {
            h.bert.sendFromKeyboard(slice[...])
        }
        await h.release(resume)
        if slice.isEmpty {
            #expect(try h.bytes() == P.nudgeBytes + [0x0d], "control: the resume with nothing typed did not write the CR")
        } else {
            #expect(try h.bytes() == P.nudgeBytes + slice, "KlassTerm added its own CR after a human keystroke")
        }
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "the record survived the resume")
    }

    /// **Row IR47.** After the withhold, the nudge's own `UserPromptSubmit`
    /// clears the unsent mark, on the main session or (the attribution-free
    /// clearer) with an unintroduced session id: the record is stale, the
    /// resume writes nothing and the record is gone.
    ///
    /// Production edit that makes this fail: drop the
    /// `unsentNudgeSetAt[paneID] != record.unsentStamp` check from
    /// `runWithheldReturnResume` (the gate is open, so a CR follows the
    /// already-submitted nudge); or keep a stale record.
    @Test(arguments: [false, true])
    func aSubmittedNudgeMakesTheRecordStale(offMain: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        if offMain {
            try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, sessionID: UUID())
        } else {
            try h.deliver("UserPromptSubmit", prompt: P.nudgeLine)
        }
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "premise: the nudge's own prompt cleared the unsent mark")
        try h.endGapTurn()
        if h.workspace.withheldReturnResumes[h.bert.id] != nil {
            let resume = try await h.resumeEntry()
            await h.release(resume)
        }
        #expect(try h.bytes() == P.nudgeBytes, "a resume wrote a CR after the nudge was already submitted")
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "a stale record was kept")
    }

    /// **Row IR48.** The resume finds a new main turn q running: no CR, the
    /// record kept and the slot released. q's `Stop` on both routes
    /// schedules a second resume, which writes the CR (the paired positive).
    ///
    /// Production edit that makes this fail: resume without the full gate
    /// (a CR into turn q); or drop the record on a closed gate (the second
    /// resume never comes).
    @Test func aResumeThatFindsANewTurnKeepsTheRecordForTheNextStop() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        let first = try await h.resumeEntry()
        h.clock.now = h.clock.now.addingTimeInterval(1)
        h.hook("UserPromptSubmit", "q")
        try #require(h.bert.releaseAttention(at: h.clock.now) == .working, "premise: turn q is running at the resume")
        await h.release(first)
        #expect(try h.bytes() == P.nudgeBytes, "the resume wrote its CR into a running turn")
        #expect(h.workspace.withheldReturns[h.bert.id] != nil, "a refused resume dropped the record")
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "the refused resume did not release its slot")

        h.clock.now = h.clock.now.addingTimeInterval(1)
        h.hook("Stop", "q")
        try h.deliver("Stop", promptID: "q")
        let second = try await h.resumeEntry()
        await h.release(second)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the next Stop did not resume the kept record")
    }

    /// **Row IR49, race X6, SP4.** An automatic-origin record, then one
    /// `/deliver` `Stop` with the turn's id schedules both the replacing
    /// wake and the resume. Wake first: refused `.nudgeUnsent` (not
    /// retried), then the resume writes the CR. Resume first: CR and stamp,
    /// then the wake is refused `.nudgePending`. Either order: bytes nb +
    /// CR, never a second nb.
    ///
    /// Production edit that makes this fail: have the resume write nb + CR,
    /// or omit its pending stamp (SP4's named falsifier: the wake then finds
    /// the gate open and types a second nb in the resume-first arm); or
    /// schedule no resume from the `/deliver` Stop.
    @Test(arguments: [true, false])
    func aResumeAndAWakeFromOneStopTypeOneNudge(wakeFirst: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: true)
        try h.requireRecord(origin: .autoDeliver)
        try #require(h.live() == nil, "premise: the wake that wrote the nudge is spent")
        h.clock.now = h.clock.now.addingTimeInterval(1)
        try h.deliver("Stop", promptID: "g")
        let wake = try #require(h.live(), "premise: the /deliver Stop scheduled the replacing wake")
        let wakeEntry = try await h.wakeEntry(wake)
        let resume = try await h.resumeEntry()
        h.clock.now = h.clock.now.addingTimeInterval(2)
        if wakeFirst {
            await h.release(wakeEntry, of: wake)
            #expect(try h.bytes() == P.nudgeBytes, "the wake typed over the unsent nudge")
            await h.release(resume)
        } else {
            await h.release(resume)
            #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the resume did not write the CR first")
            await h.release(wakeEntry, of: wake)
        }
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "one Stop produced other than one nudge and one CR")
    }

    /// **Row IR50.** A respawn while the resume sleeps: when the held sleep
    /// is released after the new generation runs, nothing is written.
    ///
    /// Production edit that makes this fail: drop the generation check from
    /// `runWithheldReturnResume` and leave the record and slot to survive the
    /// token retire (a CR into the new generation's composer).
    @Test func aRespawnDuringTheResumeSleepWritesNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        let g = h.bert.generation
        let port = try h.fixture.port(h.bert)
        h.bert.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        let restart = try #require(h.bert.restartTaskForTesting, "premise: the restart exposes its Task")
        await restart.value
        try #require(h.bert.generation == g + 1, "premise: a new generation spawned")
        try #require(h.bert.state == .running, "premise: the new generation is running")
        let before = try h.bytes()
        await h.release(resume)
        #expect(try h.bytes() == before, "a resume from the previous generation wrote into the new one")
    }

    /// **Row IR51.** Quit while the resume sleeps: the slot is emptied by
    /// the quit, and releasing the held sleep writes nothing.
    ///
    /// Production edit that makes this fail: leave `withheldReturnResumes`
    /// out of `terminateAllForApplicationQuit`'s invalidation union (the
    /// slot survives); or skip the quitting check in the resume.
    @Test func aQuitDuringTheResumeSleepWritesNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        let port = try h.fixture.port(h.bert)
        let before = port.sentData.flatMap { $0 }
        h.workspace.terminateAllForApplicationQuit()
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "quit left the resume slot")
        await h.release(resume)
        #expect(port.sentData.flatMap { $0 } == before, "a resume wrote after quit")
    }

    /// **Row IR51b.** Closing the pane, or retiring its token (the respawn's
    /// first half), with a record and a pending resume removes both.
    ///
    /// Production edit that makes this fail: leave the record or the slot
    /// out of the full branch of `invalidatePromptScheduleDelivery`.
    @Test(arguments: [true, false])
    func aCloseOrTokenRetireRemovesTheRecordAndTheSlot(close: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        _ = try await h.resumeEntry()
        if close {
            h.workspace.closePane(id: h.bert.id)
        } else {
            let port = try h.fixture.port(h.bert)
            h.bert.restart()
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        }
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "the record survived")
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "the resume slot survived")
        if !close, let restart = h.bert.restartTaskForTesting {
            await restart.value
        }
    }

    /// **Row IR52.** Automatic origin: with the toggle turned off, or the
    /// waiting message dismissed, before the resume runs, no CR is written,
    /// the record is kept and the slot released. The control arm (authority
    /// intact) is the paired positive: the same resume writes the CR.
    ///
    /// Production edit that makes this fail: skip the automatic origin's
    /// `wakeIsAuthorized` check in `runWithheldReturnResume` (a CR on the
    /// toggle-off and dismissed arms); or (control) never resume.
    @Test(arguments: AuthorityArm.allCases)
    func anAutomaticResumeNeedsItsAuthority(arm: AuthorityArm) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let id = try await h.withholdByATurnInTheGap(automatic: true)
        try h.requireRecord(origin: .autoDeliver)
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        switch arm {
        case .control:
            break
        case .toggleOff:
            h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: false)
            try #require(!h.workspace.autoDeliverPeerMessages(paneID: h.bert.id), "premise: the toggle is off")
        case .dismissed:
            h.workspace.dismissPeerMessage(id)
            try #require(h.workspace.messages.record(id)?.state == .dismissed, "premise: the message is dismissed")
        }
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        if arm == .control {
            #expect(try h.bytes() == P.nudgeBytes + [0x0d], "control: the authorized resume did not write the CR")
        } else {
            #expect(try h.bytes() == P.nudgeBytes, "an unauthorized automatic resume wrote the CR")
            #expect(h.workspace.withheldReturns[h.bert.id] != nil, "an unauthorized resume dropped the record")
            #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "the refused resume did not release its slot")
        }
    }

    /// **Row IR52b.** Scheduled origin: the scheduled Claude nudge's CR is
    /// withheld by needs-you raised in the gap (a record with the scheduled
    /// wake reason); the visit schedules the resume; the schedule is then
    /// cancelled (consent revoked) before the resume runs: no CR.
    ///
    /// Production edit that makes this fail: skip the authority check for a
    /// scheduled record and leave the record outside the scoped
    /// invalidation (a CR after the revoke); or (premise) store no record at
    /// the gate-closed withhold site for a scheduled wake.
    @Test func aRevokedScheduleIsNeverResumed() async throws {
        let f = try await PromptScheduleFixture.make()
        defer { Self.cancelResumes(f.workspace); f.stop() }
        let session = f.session
        let schedule = try f.arm()
        let id = try await f.due()
        f.workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        let nudge = Array(PromptScheduleDeliveryFixture.nudge(id).utf8)
        try #require(try f.base.bytes(session) == nudge, "premise: the scheduled wake wrote its nudge")
        try f.base.raiseIdleNeedsYou(session)
        f.workspace.performPendingReleaseReturnForTesting(paneID: session.id)
        try #require(try f.base.bytes(session) == nudge, "premise: needs-you withheld the CR")
        let record = try #require(f.workspace.withheldReturns[session.id], "the withheld scheduled CR left no record")
        let reason = PeerWakeReason.scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision)
        try #require(record.wakeReason == reason && record.origin == .autoDeliver, "the record does not carry the scheduled wake")

        f.workspace.selectPane(id: session.id)
        try #require(session.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        let resume = try await Self.resumeEntry(f.workspace, f.sleeper, session)
        try f.cancel(schedule)
        f.sleeper.release(resume.entry)
        await resume.slot.task.value
        #expect(try f.base.bytes(session) == nudge, "a resume typed a CR for a revoked schedule")
    }

    /// **Row IR53.** Scheduled origin with the quiet period active at the
    /// resume: no CR, the record kept. Construction: Shift-Tab is typed at
    /// k (before the nudge, so the count at the write includes it); the
    /// wake and the CR continuation run at k+20 (quiet over); needs-you in
    /// the gap withholds; the visit schedules the resume, which runs at k+5
    /// (5 s after the keystroke, inside the 10 s quiet period, and after the
    /// schedule's start, so its authority holds). Reaching that needs the
    /// clock to step back (in production, only a wall-clock step back can
    /// put the quiet period after an unchanged count). Paired positive: a
    /// main `/deliver` `Stop` at k+20 schedules a second resume, which
    /// writes the CR.
    ///
    /// Production edit that makes this fail: skip the scheduled quiet-period
    /// check in `runWithheldReturnResume` (a CR at k+5); or drop the record
    /// on it (the positive writes nothing).
    @Test func aScheduledResumeWaitsOutTheQuietPeriod() async throws {
        let f = try await PromptScheduleFixture.make()
        defer { Self.cancelResumes(f.workspace); f.stop() }
        let session = f.session
        f.clock.now = Date().addingTimeInterval(-120)
        let schedule = try f.arm()
        let id = try await f.due()
        try #require(schedule.definition.startAt < Date(), "premise: the schedule started before the keystroke")
        session.sendFromKeyboard(Self.shiftTab[...])
        let k = try #require(session.lastKeystrokeAt, "premise: the keystroke was stamped")
        try #require(session.draftKeystrokeAt == nil, "premise: Shift-Tab is not a draft key")
        f.clock.now = k.addingTimeInterval(20)
        f.workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        let written = Self.shiftTab + Array(PromptScheduleDeliveryFixture.nudge(id).utf8)
        try #require(try f.base.bytes(session) == written, "premise: the scheduled wake at k+20 wrote its nudge")
        try f.base.raiseIdleNeedsYou(session)
        f.workspace.performPendingReleaseReturnForTesting(paneID: session.id)
        try #require(try f.base.bytes(session) == written, "premise: needs-you withheld the CR")
        let record = try #require(f.workspace.withheldReturns[session.id], "the withheld scheduled CR left no record")
        try #require(record.keystrokeCountAtWrite == session.keystrokeCount, "premise: nothing was typed after the write")

        f.workspace.selectPane(id: session.id)
        let first = try await Self.resumeEntry(f.workspace, f.sleeper, session)
        f.clock.now = k.addingTimeInterval(5)
        f.sleeper.release(first.entry)
        await first.slot.task.value
        #expect(try f.base.bytes(session) == written, "a scheduled resume wrote inside the quiet period")
        #expect(f.workspace.withheldReturns[session.id] != nil, "the quiet period dropped the record")

        f.clock.now = k.addingTimeInterval(20)
        try f.base.deliver("Stop", from: session, acceptedAt: f.clock.now)
        let second = try await Self.resumeEntry(f.workspace, f.sleeper, session)
        f.sleeper.release(second.entry)
        await second.slot.task.value
        #expect(try f.base.bytes(session) == written + [0x0d], "positive: the resume after the quiet period did not write the CR")
    }

    /// **Row IR54 (the scoped revoke is a characterisation of today's
    /// PSch.swift:148-152; the positive arm is new).** Cancelling the
    /// schedule inside the 150 ms gap removes the pending CR and marks the
    /// nudge unsent, but stores no record, and a later main `Stop` resumes
    /// nothing. Paired positive (a second fixture): needs-you in the gap
    /// does store a record for the same scheduled wake.
    ///
    /// Production edit that makes this fail: store a withheld record from
    /// `invalidatePromptScheduleDelivery`'s pending-return branch (a resume
    /// after the revoke); or (positive) store no record at the gate-closed
    /// withhold site.
    @Test func aRevokeInsideTheGapLeavesNoRecord() async throws {
        let f = try await PromptScheduleFixture.make()
        defer { Self.cancelResumes(f.workspace); f.stop() }
        let session = f.session
        let schedule = try f.arm()
        let id = try await f.due()
        f.workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        let nudge = Array(PromptScheduleDeliveryFixture.nudge(id).utf8)
        try #require(try f.base.bytes(session) == nudge, "premise: the scheduled wake wrote its nudge")
        try #require(f.workspace.pendingReleaseReturns[session.id] != nil, "premise: the CR is pending")
        try f.cancel(schedule)
        #expect(f.workspace.pendingReleaseReturns[session.id] == nil, "the revoke left the pending CR")
        #expect(f.workspace.unsentNudgeSetAt[session.id] != nil, "the revoke did not mark the nudge unsent")
        #expect(f.workspace.withheldReturns[session.id] == nil, "the revoke stored a withheld record")
        try f.base.deliver("Stop", from: session, acceptedAt: f.clock.now)
        #expect(f.workspace.withheldReturnResumes[session.id] == nil, "a Stop after the revoke scheduled a resume")
        #expect(try f.base.bytes(session) == nudge)

        let p = try await PromptScheduleFixture.make()
        defer { Self.cancelResumes(p.workspace); p.stop() }
        let positiveSchedule = try p.arm()
        let positiveID = try await p.due()
        p.workspace.performScheduledAutoDeliverForTesting(paneID: p.session.id)
        try #require(try p.base.bytes(p.session) == Array(PromptScheduleDeliveryFixture.nudge(positiveID).utf8), "premise: the positive wake wrote its nudge")
        try p.base.raiseIdleNeedsYou(p.session)
        p.workspace.performPendingReleaseReturnForTesting(paneID: p.session.id)
        let reason = PeerWakeReason.scheduledPrompt(messageID: positiveID, scheduleID: positiveSchedule.id, revision: positiveSchedule.revision)
        #expect(p.workspace.withheldReturns[p.session.id]?.wakeReason == reason, "positive: a gate-closed scheduled withhold stored no record")
    }

    /// **Row IR55.** The human types `a` inside the 150 ms gap: the CR
    /// continuation cancels (the moved-count site) and stores no record,
    /// though it marks the nudge unsent. Paired positive (a second
    /// workspace): a turn starting in the gap does store one.
    ///
    /// Production edit that makes this fail: store a record at the
    /// moved-count site of `runPendingReleaseReturn`; or (positive) store
    /// none at the gate-closed site.
    @Test func aKeystrokeInsideTheGapLeavesNoRecord() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try h.queue()
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: Deliver now released")
        h.bert.sendFromKeyboard([0x61])
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes + [0x61], "premise: no CR after the keystroke")
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] != nil, "the moved count did not mark the nudge unsent")
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "the moved-count site stored a record")

        let p = try await Harness.make()
        defer { p.stop() }
        _ = try await p.withholdByATurnInTheGap(automatic: false)
        #expect(p.workspace.withheldReturns[p.bert.id] != nil, "positive: a turn in the gap stored no record")
    }

    /// **Row IR56.** A Codex pane's human release, withheld by a turn in the
    /// gap, stores no record (the resume is Claude only). Paired positive
    /// (bert, a Claude pane in the same workspace): the same sequence stores
    /// one.
    ///
    /// Production edit that makes this fail: store the record for any CLI;
    /// or (positive) store none.
    @Test func aCodexWithheldReleaseLeavesNoRecord() async throws {
        let f = try await CodexPeerAutoDeliverFixture.make()
        defer { Self.cancelResumes(f.workspace); f.stop() }
        let codex = f.codex
        _ = try f.queue()
        try #require(f.workspace.releasePeerMessages(to: codex.id, inWindow: f.base.window) == .released, "premise: Deliver now released on the Codex pane")
        try #require(try f.base.bytes(codex) == P.nudgeBytes, "premise: the nudge was written")
        codex.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "t1"))
        try #require(codex.attention == .working, "premise: a Codex turn started in the gap")
        f.workspace.performPendingReleaseReturnForTesting(paneID: codex.id)
        try #require(try f.base.bytes(codex) == P.nudgeBytes, "premise: the CR was withheld")
        #expect(f.workspace.withheldReturns[codex.id] == nil, "a Codex withhold stored a record")

        let bert = f.base.bert
        _ = try f.base.queue(from: f.base.alice, to: bert, body: "claude control")
        try #require(f.workspace.releasePeerMessages(to: bert.id, inWindow: f.base.window) == .released, "premise: Deliver now released on bert")
        bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "g"))
        f.workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
        try #require(try f.base.bytes(bert) == P.nudgeBytes, "premise: bert's CR was withheld")
        #expect(f.workspace.withheldReturns[bert.id] != nil, "positive: a Claude withhold stored no record")
    }

    /// **Row IR56b.** bert adopts a new conversation id between the withhold
    /// and the resume (generation unchanged): the count rule still governs.
    /// Nothing typed: the resume writes the CR. Shift-Tab typed (a
    /// non-draft key, so the gate stays open): no CR of KlassTerm's own.
    ///
    /// Production edit that makes this fail: key the record or the resume to
    /// the conversation id (the untyped arm writes nothing); or drop the
    /// count comparison (the typed arm gets an extra 0x0d).
    @Test(arguments: [false, true])
    func anAdoptedConversationLeavesTheCountRuleInCharge(typed: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        let g = h.bert.generation
        let newID = UUID()
        try #require(h.bert.adoptLiveConversationID(newID), "premise: the adoption persisted")
        try #require(h.bert.claudeSessionID == newID && h.bert.generation == g, "premise: a new conversation id in the same generation")
        if typed {
            h.bert.sendFromKeyboard(Self.shiftTab[...])
        }
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        await h.release(resume)
        if typed {
            #expect(try h.bytes() == P.nudgeBytes + Self.shiftTab, "KlassTerm added its own CR after a keystroke across an adoption")
        } else {
            #expect(try h.bytes() == P.nudgeBytes + [0x0d], "an adoption stopped an untouched resume")
        }
    }

    /// **Row IR57.** A second trigger (another main `/deliver` `Stop`) while
    /// a resume is pending leaves the slot's id unchanged; exactly one
    /// resume sleep exists, and releasing it writes the CR once.
    ///
    /// Production edit that makes this fail: replace a pending resume in
    /// `scheduleWithheldReturnResume` (a new id); or return a different id
    /// from `withheldReturnResumeIDForTesting`.
    @Test func aSecondTriggerKeepsThePendingResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try h.endGapTurn()
        let resume = try await h.resumeEntry()
        #expect(h.workspace.withheldReturnResumeIDForTesting(paneID: h.bert.id) == resume.slot.id, "the testing accessor does not report the pending resume")
        try h.deliver("Stop", promptID: "g")
        #expect(h.workspace.withheldReturnResumes[h.bert.id]?.id == resume.slot.id, "a second trigger replaced the pending resume")
        #expect(h.workspace.withheldReturnResumeIDForTesting(paneID: h.bert.id) == resume.slot.id)
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        #expect(h.sleeper.entries.filter { $0.request.purpose == .resumeReturn }.count == 1, "more than one resume sleep was started")
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the pending resume did not write the CR once")
    }

    /// **Row IR58, SP2.** Main idle, a1 running: "Deliver now" writes nb; a1's
    /// own `PermissionRequest` inside the gap withholds the CR
    /// (`.needsYou`). A visit discharges needs-you but the pending
    /// background prompt keeps the release read `.working`, so a resume
    /// (triggered by a main `/deliver` `Stop`) is refused: no CR, the record
    /// kept, the slot released.
    ///
    /// Production edit that makes this fail: resume through `attention(at:)`
    /// rather than `releaseAttention(at:)` while dropping the pending-prompt
    /// clause from the latter (SP2: the CR answers the agent's dialog); or
    /// drop the record on a closed gate.
    @Test func aVisitAloneNeverResumesOverABackgroundAgentsPrompt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        h.hook(Fx.start(Self.a1))
        h.hook(Fx.stop("p", [Fx.run(Self.a1)]))
        try h.deliver("Stop", promptID: "p")
        _ = try h.queue()
        try #require(h.live() == nil, "premise: toggle off, no wake")
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: Deliver now released with a1 running")
        h.hook(HookEvent(hookEventName: "PermissionRequest", promptID: "p", agentID: Self.a1, toolName: "Bash"))
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: needs-you withheld the CR")
        try h.requireRecord(origin: .human)

        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        try #require(h.bert.releaseAttention(at: h.clock.now) == .working, "premise: the pending agent prompt keeps the release read working")
        try h.deliver("Stop", promptID: "p")
        let resume = try await h.resumeEntry()
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes, "a resume typed into a background agent's permission prompt")
        #expect(h.workspace.withheldReturns[h.bert.id] != nil, "the refused resume dropped the record")
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "the refused resume did not release its slot")
    }
}
