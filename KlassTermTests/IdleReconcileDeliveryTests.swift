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
    /// Purpose-filtered when waiting, so a keying change cannot hang the
    /// await, then checked by value: the held entry must be the pending
    /// slot's own sleep (`timerID == slot.id`, both the production
    /// `resumeID`). Without that check a duplicate resume Task (the P30
    /// mutation) hands back the replaced Task's entry and the caller then
    /// awaits a sleep nobody releases, which hangs instead of failing.
    private static func resumeEntry(_ workspace: PaneWorkspace, _ sleeper: HeldPromptScheduleSleeper, _ session: PaneSession) async throws -> (slot: Resume, entry: Entry) {
        let slot = try #require(workspace.withheldReturnResumes[session.id], "no withheld-Return resume is pending")
        let entered = await sleeper.entered(after: 0, task: slot.task, purpose: .resumeReturn)
        let entry = try #require(entered, "the resume's real Task did not enter the held sleeper")
        try #require(entry.request.timerID == slot.id, "the held resume sleep is not the pending slot's own (a second resume Task was started)")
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
    ///
    /// Amendment 1 (AR24) adds requires before the resume release: bert's one
    /// peer message is `.delivered` with `offeredAt == c+3`, and the record's
    /// `nudgeWrittenAt == c+2`. The outcome is unchanged under D5' (c+3 is
    /// at or after c+2). Further edit that makes this fail: store any value
    /// other than the write's clock in `nudgeWrittenAt` (for example the
    /// withhold's c+2.05).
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
        let record = try h.requireRecord(origin: .autoDeliver)

        h.clock.now = c.addingTimeInterval(3)
        h.hook("UserPromptSubmit", "tn")
        try h.deliver("UserPromptSubmit", prompt: "<task-notification>x</task-notification>", promptID: "tn")
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] != nil, "premise: the task-notification prompt cleared the unsent mark")
        h.clock.now = c.addingTimeInterval(5)
        h.hook(Fx.stop("tn", []))
        try h.deliver("Stop", promptID: "tn")
        let resume = try await h.resumeEntry()
        #expect(resume.entry.request.duration == .seconds(2), "the resume does not sleep 2 s")

        // Amendment 1, row AR24 (D5'): the message the resume relies on was
        // offered at c+3 by the tn prompt, after the nudge write at c+2, so
        // D5' authorizes it.
        let bertPeerRecords = h.workspace.messages.records.values.filter { $0.origin == .peer && $0.recipientPaneID == h.bert.id }
        try #require(bertPeerRecords.count == 1, "premise: bert has exactly one peer message")
        let only = try #require(bertPeerRecords.first, "premise: bert's one peer message")
        try #require(only.state == .delivered, "premise: the tn turn's Stop confirmed the message delivered")
        try #require(only.offeredAt == c.addingTimeInterval(3), "premise: the tn prompt offered the message at c+3")
        try #require(record.nudgeWrittenAt == c.addingTimeInterval(2), "premise: the record carries the nudge write at c+2")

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

    /// **Row AM18, M18 (merged tree), IR45's shape on the human-origin
    /// withhold.** After the withhold and before the resume release, a
    /// labelled fixture write sets `nudgePendingOrigin[bert]` to nil, or to
    /// `.nativeQueue` (an earlier native dispatch in the same generation),
    /// modelling the stale-value dependency. The premise before the write is
    /// `.terminal` (the terminal nudge write set it). The resume then writes
    /// the CR (bytes nb + 0x0d) and the pending stamp, and the origin must
    /// read `.terminal` again.
    ///
    /// Predicted red at b22033e: the final `#expect` fails with `nil` (arm 1)
    /// and `.nativeQueue` (arm 2) instead of `.terminal`, because
    /// `runWithheldReturnResume` writes `nudgePendingSince` without the
    /// origin. The CR and stamp `#require`s are green at the head.
    ///
    /// Production edit that makes this fail: drop
    /// `nudgePendingOrigin[paneID] = .terminal` from the
    /// `nudgePendingSince` write in `runWithheldReturnResume`, or write
    /// `.nativeQueue` there.
    @Test(arguments: [nil, PeerNudgeOrigin.nativeQueue] as [PeerNudgeOrigin?])
    func theWithheldReturnResumeRecordsATerminalNudgeOrigin(staleOrigin: PeerNudgeOrigin?) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try await h.withholdByATurnInTheGap(automatic: false)
        try h.requireRecord(origin: .human)
        try #require(h.workspace.nudgePendingOrigin[h.bert.id] == .terminal, "premise: the terminal nudge write recorded its origin")
        try h.endGapTurn()
        let resume = try await h.resumeEntry()

        // Fixture write (labelled): a stale origin, as a prior native
        // dispatch or a cleared entry would leave behind.
        h.workspace.nudgePendingOrigin[h.bert.id] = staleOrigin
        try #require(h.workspace.nudgePendingOrigin[h.bert.id] == staleOrigin, "premise: the fixture write took")

        await h.release(resume)
        try #require(try h.bytes() == P.nudgeBytes + [0x0d], "premise: the resume wrote the CR")
        try #require(h.workspace.nudgePendingSince[h.bert.id] != nil, "premise: the resume stamped the nudge pending")
        #expect(h.workspace.nudgePendingOrigin[h.bert.id] == .terminal, "the resume's pending stamp left a stale nudge origin")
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
        // By value, before any await on a held sleeper: a second trigger that
        // replaced the slot (P30) must fail here, not hang the release below.
        try #require(h.workspace.withheldReturnResumes[h.bert.id]?.id == resume.slot.id, "a second trigger replaced the pending resume")
        for _ in 0..<10 { await Task.yield() }
        try #require(h.sleeper.entries.filter { $0.request.purpose == .resumeReturn }.count == 1, "a second trigger started a second resume sleep")
        #expect(h.workspace.withheldReturnResumeIDForTesting(paneID: h.bert.id) == resume.slot.id)
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        #expect(h.sleeper.entries.filter { $0.request.purpose == .resumeReturn }.count == 1, "more than one resume sleep was started")
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the pending resume did not write the CR once")
    }

    /// **Row 12 (review finding 12, SP6).** A main human `UserPromptSubmit`
    /// that opens a turn arms no wake, whatever is waiting. Setup: toggle on,
    /// turn p completed on both routes, three 3,500-unit messages queued (the
    /// send armed a wake, which the fixture drops so the slot is empty), then
    /// human prompt q on both routes. The prompt's own `/deliver` offers what
    /// fits the 8,000-unit budget (at most two of the three, 3 x 3,500 =
    /// 10,500 > 8,000), so at least one message is still waiting and every
    /// durable guard of `scheduleAutoDeliverIfNeeded` passes: only the
    /// absence of a schedule call keeps the slot empty.
    ///
    /// Production edit that makes this fail: in
    /// `handlePeerReleaseSideEffects`, after `reconcileWeeklyUsagePrompt`,
    /// call `scheduleAutoDeliverIfNeeded` for a `UserPromptSubmit` (the P16
    /// mutation).
    @Test func aMainPromptOpeningATurnArmsNoWake() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit", prompt: "first", promptID: "p")
        h.hook("UserPromptSubmit", "p")
        h.clock.now = h.clock.now.addingTimeInterval(1)
        h.hook("Stop", "p")
        try h.deliver("Stop", promptID: "p")
        try #require(h.bert.attentionSignal.activePromptID == nil, "premise: turn p ended")
        try #require(h.live() == nil, "premise: nothing waited at turn p's Stop, so no wake exists")

        let body = String(repeating: "x", count: 3_500)
        _ = try h.queue(body + "1")
        _ = try h.queue(body + "2")
        _ = try h.queue(body + "3")
        try #require(h.waiting() == 3, "premise: three messages wait")
        // The dropped wake's Task was cancelled before it ever ran; the held
        // sleeper ignores cancellation, so that Task still registers its
        // sleep late (during the yields below). Exclude it by timer id so
        // only a sleep armed by the prompt itself is counted.
        let droppedWakeID = try #require(h.live()?.id, "premise: the send armed a wake to drop")
        try h.dropLiveWake()

        h.clock.now = h.clock.now.addingTimeInterval(5)
        h.hook("UserPromptSubmit", "q")
        try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "q")
        try #require(h.bert.attentionSignal.activePromptID == "q", "premise: prompt q opened a main turn")
        try #require(h.waiting() >= 1, "premise: a message still waits after the prompt's own offer, so a schedule call would not be refused for emptiness")
        #expect(h.live() == nil, "a main UserPromptSubmit armed an auto-deliver schedule")
        for _ in 0..<10 { await Task.yield() }
        #expect(h.sleeper.entries.filter { $0.request.timerID != droppedWakeID }.isEmpty, "a main UserPromptSubmit started a held sleep")
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "a main UserPromptSubmit armed a resume")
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

    // MARK: - Amendment 1, batch B8: D9 (the release read ignores staleness for Claude)

    /// The `<task-notification>` prompt body (classified `.taskNotification`).
    private static let taskNotificationPrompt = "<task-notification>x</task-notification>"

    /// Amendment 1's `staleTurnSetup(V)`. Two production reads use the wall
    /// clock (`dischargeAttention`'s transition and `peerReleaseGate`), so
    /// `T = Date() - v`, where `v` is the row's visit offset; the harness
    /// clock is then moved to `T + v` before the visit. Steps: the human
    /// prompt p on `/deliver` and `/hook` at `T`; the toggle on; m1 queued at
    /// `T + 1`; the ladder exhausted at `T + 1` (the fresh turn reads
    /// `.working`: six refusals, no schedule, nothing written). Readiness (a
    /// completed turn this generation) comes from the fixture's own `Stop`,
    /// so the amendment's `p0` turn is not repeated.
    private func staleTurnSetup(_ h: Harness, visitOffset v: TimeInterval) async throws -> Date {
        let t = Date().addingTimeInterval(-v)
        h.clock.now = t
        try h.deliver("UserPromptSubmit", promptID: "p")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attentionSignal.activePromptID == "p", "premise: main turn p opened at T")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        h.clock.now = t.addingTimeInterval(1)
        _ = try h.queue()
        try await h.exhaustLadder()
        return t
    }

    /// The AR1 expectations after the visit at `T + v`: no schedule, the gate
    /// closed `.working`, and then m2's own wake (queued at `T + v`, released
    /// at `T + v + 2`) writes nothing. On a build that opens the gate, the
    /// visit's own attempt-0 schedule is the live wake here and writes nb.
    private func expectTheVisitOpenedNothing(_ h: Harness, t: Date, v: TimeInterval) async throws {
        #expect(h.live() == nil, "the visit scheduled a wake over an unended Claude turn")
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.working), "the gate is not closed .working after the visit")
        h.clock.now = t.addingTimeInterval(v)
        _ = try h.queue("second message")
        let wake = try #require(h.live(), "premise: a wake exists once m2 is queued")
        let entry = try await h.wakeEntry(wake)
        h.clock.now = t.addingTimeInterval(v + 2)
        await h.release(entry, of: wake)
        #expect(try h.bytes().isEmpty, "a wake typed into an unended Claude turn")
    }

    /// **Row AR1b, the amendment's positive control (SPA1).** A main
    /// `PermissionRequest` p at T+800 (still under 900 s, so nothing drops
    /// it) raises needs-you; the visit at T+902 discharges it. The turn has
    /// no evidence of ending, so the release read stays `.working`: no
    /// schedule, the gate `.closed(.working)`, and m2's wake at T+904 writes
    /// nothing.
    ///
    /// Production edit that makes this fail: in `releaseAttention(at:)`'s
    /// Claude branch, read `isMainTurnWorking(at:)` instead of
    /// `unendedMainPromptID` (the visit's wall-clock read is stale, so the
    /// read opens: an attempt-0 schedule and nb). A callback-only guard still
    /// fails the m2 half (its wake reads the stale-open gate).
    @Test func aVisitAfterAStaleTurnsPermissionRaiseOpensNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = try await staleTurnSetup(h, visitOffset: 902)
        h.clock.now = t.addingTimeInterval(800)
        h.hook("PermissionRequest")
        try #require(h.bert.attentionSignal.needsYouSince != nil, "premise: the main PermissionRequest raised needs-you")
        try #require(h.bert.attentionSignal.activePromptID == "p", "premise: 800 s is under the backstop, so p is still stored")
        h.clock.now = t.addingTimeInterval(902)
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        try await expectTheVisitOpenedNothing(h, t: t, v: 902)
    }

    /// **Row AR1c (SPA1b, SPA2).** As AR1b, plus agent a2 started at T+850
    /// and a2's `PreToolUse` at T+901, which runs the stored backstop and
    /// drops p (`activePromptID == nil`). The visit at T+902 opens nothing.
    ///
    /// Production edit that makes this fail: do not record S8 at the stored
    /// drop (SPA1b: `unendedMainPromptID` is nil after the drop); or keep the
    /// stale-open read with only a callback guard on `activePromptID == nil`
    /// (SPA2, finding 1's minimal fix: `activePromptID` is nil, so it calls
    /// back).
    @Test func aVisitAfterAStoredStaleDropByAnAgentEventOpensNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = try await staleTurnSetup(h, visitOffset: 902)
        h.clock.now = t.addingTimeInterval(800)
        h.hook("PermissionRequest")
        try #require(h.bert.attentionSignal.needsYouSince != nil, "premise: the main PermissionRequest raised needs-you")
        h.clock.now = t.addingTimeInterval(850)
        h.hook(Fx.start(Fx.b))
        h.clock.now = t.addingTimeInterval(901)
        h.hook(Fx.tool(Fx.b))
        try #require(h.bert.attentionSignal.activePromptID == nil, "premise: a2's event at T+901 ran the stored backstop")
        h.clock.now = t.addingTimeInterval(902)
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        try await expectTheVisitOpenedNothing(h, t: t, v: 902)
    }

    /// **Row AR1d (SPA1b, SPA2).** A main `PermissionRequest` p at T+897, then
    /// the `Notification permission_prompt` backstop at T+903, which drops p
    /// (`activePromptID == nil`) and re-raises; the visit at T+910 opens
    /// nothing.
    ///
    /// Production edit that makes this fail: do not record S8 at the stored
    /// drop (SPA1b); or the callback-only guard (SPA2).
    @Test func aVisitAfterTheNotificationBackstopDropsTheTurnOpensNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = try await staleTurnSetup(h, visitOffset: 910)
        h.clock.now = t.addingTimeInterval(897)
        h.hook("PermissionRequest")
        try #require(h.bert.attentionSignal.needsYouSince != nil, "premise: the main PermissionRequest raised needs-you")
        h.clock.now = t.addingTimeInterval(903)
        h.hook(HookEvent(hookEventName: "Notification", notificationType: "permission_prompt"))
        try #require(h.bert.attentionSignal.activePromptID == nil, "premise: the Notification at T+903 ran the stored backstop")
        h.clock.now = t.addingTimeInterval(910)
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        try await expectTheVisitOpenedNothing(h, t: t, v: 910)
    }

    /// **Row AR1a, characterisation (RA3): green on the stub by design.** A
    /// main `PreToolUse` p and `PermissionRequest` p at T+901: the first drops
    /// the stale turn and re-adopts p fresh (Signal.swift's adopt branch), so
    /// the visit at T+902 reads a fresh turn and opens nothing.
    ///
    /// Production edit that makes this fail: stop re-adopting a main
    /// `PreToolUse` after the stored drop while keeping the stale-open read;
    /// or clear S8 without re-adopting.
    @Test func aReAdoptedTurnIsFreshAtTheVisit() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = try await staleTurnSetup(h, visitOffset: 902)
        h.clock.now = t.addingTimeInterval(901)
        h.hook("PreToolUse")
        h.hook("PermissionRequest")
        try #require(h.bert.attentionSignal.activePromptID == "p", "premise: the main PreToolUse re-adopted p")
        try #require(h.bert.attentionSignal.needsYouSince != nil, "premise: the main PermissionRequest raised needs-you")
        h.clock.now = t.addingTimeInterval(902)
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        #expect(h.live() == nil, "the visit scheduled a wake over a re-adopted turn")
        #expect(try h.bytes().isEmpty)
    }

    /// **Row AR2 (SPA2).** A stale turn p (T = now - 1000) with agent a1
    /// started at T+1; a1's own `PermissionRequest` at T+600 and a visit. Then
    /// a1's `PreToolUse` at T+1000: 1000 - 600 = 400 s >= 10 clears a1's
    /// pending prompt, and the stored backstop drops p. The release read must
    /// stay `.working` (busy to busy): counter 0, no schedule, and m2's wake
    /// at T+1002 writes nothing. a1 is not pruned (its `lastEventAt` T+600 is
    /// 400 s old).
    ///
    /// Production edit that makes this fail: read `isMainTurnWorking(at:)` in
    /// the Claude branch (S1 clearing in a stale turn is then busy to open:
    /// counter 1 and nb); or do not record S8 at the stored drop.
    @Test func aBackgroundPromptClearingInAStaleTurnOpensNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = Date().addingTimeInterval(-1000)
        h.clock.now = t
        try h.deliver("UserPromptSubmit", promptID: "p")
        h.hook("UserPromptSubmit")
        h.clock.now = t.addingTimeInterval(1)
        h.hook(Fx.start(Self.a1))
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        h.clock.now = t.addingTimeInterval(2)
        _ = try h.queue()
        try await h.exhaustLadder()

        h.clock.now = t.addingTimeInterval(600)
        h.hook(HookEvent(hookEventName: "PermissionRequest", promptID: "p", agentID: Self.a1, toolName: "Bash"))
        try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == t.addingTimeInterval(600), "premise: a1's raise is pending at T+600")
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        let counter = try h.countTransitions()

        h.clock.now = t.addingTimeInterval(1000)
        h.hook(Fx.tool(Self.a1))
        try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == nil, "premise: a1's PreToolUse 400 s after its raise cleared the pending prompt")
        try #require(h.bert.attentionSignal.activePromptID == nil, "premise: the event at T+1000 ran the stored backstop")
        try #require(h.bert.attentionSignal.agents[Self.a1]?.isRunning == true, "premise: a1 still runs")
        #expect(counter.value == 0, "a background prompt clearing in a stale turn was a busy-to-open transition")
        try await expectTheVisitOpenedNothing(h, t: t, v: 1000)
    }

    /// **Row AR8, arms a and b (SPA4), guard: green on the stub by design.**
    /// Turn p opened at T; the `/hook` `Stop` is lost; the `/deliver` `Stop`
    /// p arrives at T+1000 and its wake, released at T+1002, writes nb. Arm b
    /// first runs the stored backstop with agent a2's `SubagentStart` at
    /// T+950 (`activePromptID == nil`), so only S8 holds p. Clock only: no
    /// visit, no wall-clock read.
    ///
    /// Production edit that makes this fail: check the `/deliver` ring
    /// against `activePromptID` only (SPA4, arm b: S8's p then reads
    /// `.working`); or let the Claude branch ignore the ring (both arms).
    @Test(arguments: [false, true])
    func aDeliverStopEndsAnUnendedTurnForTheGateAtAnyAge(afterStoredDrop: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = h.clock.now
        try h.deliver("UserPromptSubmit", promptID: "p")
        h.hook("UserPromptSubmit")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        h.clock.now = t.addingTimeInterval(1)
        _ = try h.queue()
        try await h.exhaustLadder()
        if afterStoredDrop {
            h.clock.now = t.addingTimeInterval(950)
            h.hook(Fx.start(Fx.b))
            try #require(h.bert.attentionSignal.activePromptID == nil, "premise: a2's SubagentStart at T+950 ran the stored backstop")
        } else {
            try #require(h.bert.attentionSignal.activePromptID == "p", "premise: p is still stored")
        }
        h.clock.now = t.addingTimeInterval(1000)
        try h.deliver("Stop", promptID: "p")
        let wake = try #require(h.live(), "premise: the /deliver Stop scheduled the replacing wake")
        let entry = try await h.wakeEntry(wake)
        try #require(entry.request.duration == .seconds(2), "premise: the Stop wake sleeps 2 s")
        h.clock.now = t.addingTimeInterval(1002)
        await h.release(entry, of: wake)
        #expect(try h.bytes() == P.nudgeBytes, "a /deliver Stop for the unended turn did not open the gate")
    }

    // MARK: - Amendment 1, batch B8: D10 (a human prompt clears a ghost background prompt)

    /// AR10-AR14's shared state, returning `r`. Main turn p ends on both
    /// routes while a1 runs; a1's own `PermissionRequest` at `r` (one second
    /// later) records S1; a visit discharges needs-you; the toggle goes on and
    /// m1 is queued; its ladder is exhausted at `r` (`.working` by S1 alone).
    private func ghostPromptSetup(_ h: Harness) async throws -> Date {
        try h.deliver("UserPromptSubmit", promptID: "p")
        h.hook("UserPromptSubmit")
        h.hook(Fx.start(Self.a1))
        h.hook(Fx.stop("p", [Fx.run(Self.a1)]))
        try h.deliver("Stop", promptID: "p")
        h.clock.now = h.clock.now.addingTimeInterval(1)
        let r = h.clock.now
        h.hook(HookEvent(hookEventName: "PermissionRequest", promptID: "p", agentID: Self.a1, toolName: "Bash"))
        try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "premise: a1's raise is pending at r")
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        try await h.exhaustLadder()
        try #require(h.bert.attentionSignal.activePromptID == nil, "premise: no main turn is open")
        try #require(h.bert.releaseAttention(at: r) == .working, "premise: S1 alone closes the release read")
        return r
    }

    /// The literal a human main prompt h noted at `acceptedAt` is stored as.
    private static func pending(_ promptID: String, _ acceptedAt: Date) -> PaneSession.PendingHumanPrompt {
        PaneSession.PendingHumanPrompt(promptID: promptID, acceptedAt: acceptedAt)
    }

    /// **Row AR10 (RB1 order A, RB2 order B, D10).** From the ghost state, the
    /// human prompt "carry on" (`prompt_id` h) at r+20 clears a1's pending
    /// prompt (raised 20 s before acceptance) at whichever route arrives
    /// second. Order A (`/deliver` first): the slot holds h and S1 stays
    /// until the `/hook` UPS h opens the turn, which clears it and empties the
    /// slot. Order B (`/hook` first): the `/deliver` request clears it and the
    /// slot stays empty. Then m2 is queued in turn h, h ends at r+25 on both
    /// routes (the `/hook` Stop still lists a1 running, so its snapshot cannot
    /// clear a1), and the Stop wake at r+27 writes nb.
    ///
    /// m2, not m1, is the message the wake delivers: the human prompt's own
    /// `/deliver` request offers m1 and h's `Stop` confirms it, so nothing
    /// else would be waiting (the amendment's literal fixture expected m1's nb,
    /// which cannot happen).
    ///
    /// Production edit that makes this fail: never call
    /// `noteHumanMainPromptSubmit` from the main `UserPromptSubmit` block of
    /// `handlePeerReleaseSideEffects`; drop the `applyHookEvent` join (order
    /// A); drop the immediate clear when turn h is already active (order B);
    /// or make `clearingKeyedBackgroundPrompts` a no-op. Each leaves S1 set:
    /// the wake reads `.working` and writes nothing.
    @Test(arguments: [true, false])
    func aHumanPromptClearsAGhostBackgroundPrompt(deliverFirst: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let r = try await ghostPromptSetup(h)
        h.clock.now = r.addingTimeInterval(20)
        if deliverFirst {
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h")
            #expect(h.bert.pendingHumanPrompt == Self.pending("h", r.addingTimeInterval(20)), "the /deliver human prompt was not held for its /hook turn")
            #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "the /deliver request cleared S1 before the /hook turn opened")
            h.hook("UserPromptSubmit", "h")
            try #require(h.bert.attentionSignal.activePromptID == "h", "premise: the /hook UPS h opened turn h")
        } else {
            h.hook("UserPromptSubmit", "h")
            try #require(h.bert.attentionSignal.activePromptID == "h", "premise: the /hook UPS h opened turn h")
            try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "premise: the /hook UPS alone left S1 set")
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h")
        }
        #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == nil, "a human main prompt did not clear the ghost background prompt")
        #expect(h.bert.pendingHumanPrompt == nil, "the slot was not emptied once the clear ran")

        _ = try h.queue("asked during turn h")
        h.clock.now = r.addingTimeInterval(25)
        h.hook(Fx.stop("h", [Fx.run(Self.a1)]))
        try h.deliver("Stop", promptID: "h")
        let wake = try #require(h.live(), "premise: the /deliver Stop scheduled a wake")
        let entry = try await h.wakeEntry(wake)
        h.clock.now = r.addingTimeInterval(27)
        await h.release(entry, of: wake)
        #expect(try h.bytes() == P.nudgeBytes, "the ghost background prompt still closed the gate after the human prompt")
    }

    /// AR11's arms: the `/deliver` request's `acceptedAt`, and the clock the
    /// two events are processed at (order B).
    nonisolated enum SkewArm: String, Sendable, CaseIterable {
        case justUnder, atSkew, lateProcessing, clockBack

        /// Seconds after r.
        var acceptedOffset: TimeInterval {
            switch self {
            case .justUnder: return 9.999
            case .atSkew: return 10
            case .lateProcessing: return 5
            case .clockBack: return -100
            }
        }

        var processedOffset: TimeInterval {
            switch self {
            case .justUnder: return 9.999
            case .atSkew: return 10
            case .lateProcessing: return 30
            case .clockBack: return 20
            }
        }

        var clears: Bool { self == .atSkew }
    }

    /// **Row AR11 (RB3, RB4, RB5, SPA5, SPA5d), range guard.** Order B with
    /// the raise at r. Accepted at r+9.999 (9.999 < 10): kept. At r+10.0
    /// (10 >= 10): cleared. Accepted at r+5 but processed at r+30: kept (the
    /// anchor is `acceptedAt`, 5 s). Accepted at r-100, processed at r+20
    /// (negative elapsed): kept. Only the r+10.0 arm is red on the stub; the
    /// kept arms are guards.
    ///
    /// Production edit that makes this fail: drop the skew (SPA5: the
    /// 9.999 arm); use `>` (the 10.0 arm); use the processing clock instead
    /// of `acceptedAt` (SPA5d: the late arm, 30 s, and the clock-back arm,
    /// 20 s); use `abs` of the elapsed (the clock-back arm); or never clear
    /// (the 10.0 arm).
    @Test(arguments: SkewArm.allCases)
    func theHumanPromptClearHonoursTheSkewFromAcceptance(arm: SkewArm) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let r = try await ghostPromptSetup(h)
        h.clock.now = r.addingTimeInterval(arm.processedOffset)
        h.hook("UserPromptSubmit", "h")
        try #require(h.bert.attentionSignal.activePromptID == "h", "premise: turn h is open")
        try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "premise: a1's pending prompt is set before the human prompt")
        try h.fixture.deliver("UserPromptSubmit", from: h.bert, prompt: "carry on", acceptedAt: r.addingTimeInterval(arm.acceptedOffset), promptID: "h")
        if arm.clears {
            #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == nil, "a human prompt accepted exactly 10 s after the raise kept it")
        } else {
            #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "a human prompt accepted under 10 s after the raise (or before it) cleared it")
        }
    }

    /// AR12's non-human prompt kinds, each with the `/deliver` body that
    /// classifies as it.
    nonisolated enum OtherKindArm: String, Sendable, CaseIterable {
        case taskNotification, klasstermNudge, scheduledPrompt, unknown
    }

    /// **Row AR12 (RB6, SPA5b), guard: green on the stub by design.** From
    /// the ghost state, a main `/deliver` UPS h of each non-human kind at
    /// r+20, then the `/hook` UPS h: S1 is kept and the slot stays empty. The
    /// paired positive is AR10 (the same sequence with a human prompt clears
    /// it). Premise: each body classifies as the arm names.
    ///
    /// Production edit that makes this fail: call
    /// `noteHumanMainPromptSubmit` for any prompt kind (SPA5b).
    @Test(arguments: OtherKindArm.allCases)
    func onlyAHumanPromptClearsAGhostBackgroundPrompt(arm: OtherKindArm) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let r = try await ghostPromptSetup(h)
        h.clock.now = r.addingTimeInterval(20)
        switch arm {
        case .taskNotification:
            let body = try JSONEncoder().encode(["prompt": Self.taskNotificationPrompt])
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: body) == .taskNotification, "premise: the body classifies as a task notification")
            try h.deliver("UserPromptSubmit", prompt: Self.taskNotificationPrompt, promptID: "h")
        case .klasstermNudge:
            let body = try JSONEncoder().encode(["prompt": P.nudgeLine])
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: body) == .klasstermNudge, "premise: the body classifies as a KlassTerm nudge")
            try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, promptID: "h")
        case .scheduledPrompt:
            let id = UUID()
            let text = "KlassTerm has a user-scheduled prompt waiting (message \(id.uuidString)). Read the attached scheduled request."
            let body = try JSONEncoder().encode(["prompt": text])
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: body) == .scheduledPrompt(PeerMessageID(rawValue: id)), "premise: the body classifies as a scheduled prompt")
            try h.deliver("UserPromptSubmit", prompt: text, promptID: "h")
        case .unknown:
            let raw = Data(#"{"hook_event_name":"UserPromptSubmit","prompt":5}"#.utf8)
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw) == .unknown, "premise: the body is unclassifiable")
            try h.fixture.deliver("UserPromptSubmit", from: h.bert, acceptedAt: h.clock.now, rawBody: raw, promptID: "h")
        }
        h.hook("UserPromptSubmit", "h")
        try #require(h.bert.attentionSignal.activePromptID == "h", "premise: the /hook UPS h opened turn h")
        #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "a non-human prompt cleared the ghost background prompt")
        #expect(h.bert.pendingHumanPrompt == nil, "a non-human prompt was held as a human prompt")
    }

    /// AR13's arms.
    nonisolated enum JoinRefusalArm: String, Sendable, CaseIterable {
        case offMainSession, offMainAgent, noPromptID, hookIDMismatch, ignoredByD13
    }

    /// **Row AR13 (RB7, RB8, RB9).** From the ghost state at r+20: an off-main
    /// human UPS (an unintroduced session id, or an agent id) and a human UPS
    /// with no `prompt_id` store nothing; a human UPS h followed by a `/hook`
    /// UPS k (a different id) keeps the slot at (h, r+20); a human UPS p (p
    /// stopped in the setup) followed by the `/hook` UPS p, which D13 ignores
    /// (no turn opens), keeps the slot at (p, r+20). S1 is kept in every arm
    /// (green on the stub); the two "slot kept" arms are red on the stub,
    /// which never stores.
    ///
    /// Production edit that makes this fail: note the human prompt before
    /// the `isMainDelivery` guard or for an agent-carrying event (the
    /// off-main arms); join on anything but the same `prompt_id` being the
    /// open main turn (the mismatch and D13 arms, where S1 would clear); or
    /// clear the slot on any `/hook` UPS (the two kept arms).
    @Test(arguments: JoinRefusalArm.allCases)
    func aHumanPromptThatCannotJoinItsTurnClearsNothing(arm: JoinRefusalArm) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let r = try await ghostPromptSetup(h)
        h.clock.now = r.addingTimeInterval(20)
        let expectedSlot: PaneSession.PendingHumanPrompt?
        switch arm {
        case .offMainSession:
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h", sessionID: UUID())
            h.hook("UserPromptSubmit", "h")
            try #require(h.bert.attentionSignal.activePromptID == "h", "premise: turn h opened on /hook")
            expectedSlot = nil
        case .offMainAgent:
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h", agentID: "agent-off-main")
            h.hook("UserPromptSubmit", "h")
            try #require(h.bert.attentionSignal.activePromptID == "h", "premise: turn h opened on /hook")
            expectedSlot = nil
        case .noPromptID:
            try h.deliver("UserPromptSubmit", prompt: "carry on")
            h.hook("UserPromptSubmit", "h")
            try #require(h.bert.attentionSignal.activePromptID == "h", "premise: turn h opened on /hook")
            expectedSlot = nil
        case .hookIDMismatch:
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h")
            h.hook("UserPromptSubmit", "k")
            try #require(h.bert.attentionSignal.activePromptID == "k", "premise: turn k opened on /hook")
            expectedSlot = Self.pending("h", r.addingTimeInterval(20))
        case .ignoredByD13:
            try #require(h.bert.attentionSignal.stoppedPromptIDs.contains("p"), "premise: p was stopped in the setup")
            try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "p")
            h.hook("UserPromptSubmit", "p")
            try #require(h.bert.attentionSignal.activePromptID == nil, "premise: D13 ignored the /hook UPS for stopped p")
            expectedSlot = Self.pending("p", r.addingTimeInterval(20))
        }
        #expect(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == r, "a human prompt that cannot join its turn cleared the ghost background prompt")
        #expect(h.bert.pendingHumanPrompt == expectedSlot, "the pending human prompt slot is wrong")
    }

    /// **Row AR14 (RB10, SPA5c), guard: green on the stub by design.** Order
    /// A with the transition counter installed before the `/deliver` UPS h:
    /// the clear runs inside the write that opens turn h (busy by S1, then
    /// busy by the main turn), so nothing calls back and nothing is
    /// scheduled. Premise: S1 alone closes the read before the prompt. The
    /// paired positive for the counter is AR2's and IR29's shape (a
    /// busy-to-open write counts).
    ///
    /// Production edit that makes this fail: clear at the `/deliver` request
    /// without waiting for the `/hook` turn (SPA5c: busy to open, counter 1).
    @Test func theHumanPromptClearIsNeverABusyToOpenTransition() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let r = try await ghostPromptSetup(h)
        let counter = try h.countTransitions()
        h.clock.now = r.addingTimeInterval(20)
        try h.deliver("UserPromptSubmit", prompt: "carry on", promptID: "h")
        h.hook("UserPromptSubmit", "h")
        try #require(h.bert.attentionSignal.activePromptID == "h", "premise: the /hook UPS h opened turn h")
        #expect(counter.value == 0, "the human prompt clear called back")
        #expect(h.live() == nil, "the human prompt clear scheduled a wake")
    }

    // MARK: - Amendment 1, batch B8: D5' (resume authority anchored at the nudge write)

    /// AR19 and AR22's shared start. Toggle off; m0 queued; the human prompt
    /// h0 on `/deliver` at `k` offers m0; the `/hook` UPS h0; at k+1 the
    /// `/hook` `Stop` h0, plus the `/deliver` `Stop` h0 when `confirmM0`
    /// (which confirms m0 delivered). At k+5, `withholdByATurnInTheGap(
    /// automatic: true)` writes the nudge (for m1) at k+5 and withholds it.
    /// Then `endGapTurn()` at k+6 (its `/deliver` `Stop` g confirms m0 when it
    /// was still offered); m1 is still queued, never offered. Returns `k`,
    /// m0, m1 and the record.
    private func m0ConsumedAroundTheWrite(_ h: Harness, confirmM0: Bool) async throws -> (k: Date, m0: PeerMessageID, m1: PeerMessageID, record: PaneWorkspace.PeerWithheldReturn) {
        let k = h.clock.now
        let m0 = try h.queue("before the write")
        try #require(h.live() == nil, "premise: toggle off, no wake")
        try h.deliver("UserPromptSubmit", promptID: "h0")
        try #require(h.workspace.messages.record(m0)?.state == .offered, "premise: the human prompt h0 offered m0")
        try #require(h.workspace.messages.record(m0)?.offeredAt == k, "premise: m0 was offered at k")
        h.hook("UserPromptSubmit", "h0")
        h.clock.now = k.addingTimeInterval(1)
        h.hook("Stop", "h0")
        if confirmM0 {
            try h.deliver("Stop", promptID: "h0")
            try #require(h.workspace.messages.record(m0)?.state == .delivered, "premise: h0's /deliver Stop confirmed m0 delivered")
            try #require(h.workspace.messages.record(m0)?.terminalAt == k.addingTimeInterval(1), "premise: m0 was delivered at k+1")
        } else {
            try #require(h.workspace.messages.record(m0)?.state == .offered, "premise: with no /deliver Stop, m0 is still offered")
        }
        h.clock.now = k.addingTimeInterval(5)
        let m1 = try await h.withholdByATurnInTheGap(automatic: true)
        let record = try h.requireRecord(origin: .autoDeliver)
        try #require(record.nudgeWrittenAt == k.addingTimeInterval(5), "premise: the record carries the nudge write at k+5")
        try h.endGapTurn()
        try #require(h.workspace.messages.record(m0)?.state == .delivered, "premise: m0 is delivered by k+6")
        try #require(h.workspace.messages.record(m1)?.state == .queued, "premise: m1 was never offered")
        return (k, m0, m1, record)
    }

    /// **Row AR19 (RC1, SPA6).** m0 was offered at k and delivered at k+1,
    /// before the nudge write at k+5; m1 (the nudge's own message) is then
    /// dismissed. The resume at k+8 is refused: bytes stay nb, the record is
    /// kept and the slot released. The paired positives (a message consumed
    /// after the write authorizes the resume) are AR21, AR23 and IR45.
    ///
    /// Production edit that makes this fail: drop the nudge-write anchor
    /// from `withheldResumeIsAuthorized` (SPA6; b7b6729's 7-day rule accepts
    /// m0 and writes the CR, so red on b7b6729 and on the stub).
    @Test func aMessageDeliveredBeforeTheWriteDoesNotAuthorizeTheResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try await m0ConsumedAroundTheWrite(h, confirmM0: true)
        h.workspace.dismissPeerMessage(setup.m1)
        try #require(h.workspace.messages.record(setup.m1)?.state == .dismissed, "premise: m1 is dismissed")
        let resume = try await h.resumeEntry()
        h.clock.now = setup.k.addingTimeInterval(8)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes, "a message delivered before the nudge write authorized the resume")
        #expect(h.workspace.withheldReturns[h.bert.id] != nil, "the refused resume dropped the record")
        #expect(h.workspace.withheldReturnResumes[h.bert.id] == nil, "the refused resume did not release its slot")
    }

    /// **Row AR22 (RC4, RC6's shape, SPA6, SPA6d).** m0 was offered at k
    /// (before the write at k+5) and delivered at k+6 (after it): `offeredAt`
    /// wins, so it does not authorize the resume; m1 dismissed; no CR.
    ///
    /// Production edit that makes this fail: read `terminalAt ?? offeredAt`
    /// (SPA6d: k+6 >= k+5 accepts); or drop the anchor (SPA6; red on
    /// b7b6729 and on the stub).
    @Test func aMessageOfferedBeforeTheWriteDoesNotAuthorizeTheResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try await m0ConsumedAroundTheWrite(h, confirmM0: false)
        try #require(h.workspace.messages.record(setup.m0)?.offeredAt == setup.k, "premise: m0's offeredAt is k")
        try #require(h.workspace.messages.record(setup.m0)?.terminalAt == setup.k.addingTimeInterval(6), "premise: m0's terminalAt is k+6, after the write")
        h.workspace.dismissPeerMessage(setup.m1)
        try #require(h.workspace.messages.record(setup.m1)?.state == .dismissed, "premise: m1 is dismissed")
        let resume = try await h.resumeEntry()
        h.clock.now = setup.k.addingTimeInterval(8)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes, "a message offered before the nudge write authorized the resume")
        #expect(h.workspace.withheldReturns[h.bert.id] != nil, "the refused resume dropped the record")
    }

    /// **Row AR20 (RC2, SPA6e), guard: green on the stub by design.** After
    /// the nudge write at w, a message m0 to cleo is offered and delivered on
    /// cleo at w+0.5; bert's m1 is dismissed. Nothing to bert was consumed, so
    /// the resume is refused: bytes stay nb.
    ///
    /// Production edit that makes this fail: drop the recipient filter from
    /// `withheldResumeIsAuthorized` (SPA6e: cleo's m0 authorizes bert's CR).
    @Test func aMessageDeliveredToAnotherPaneDoesNotAuthorizeTheResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let w = h.clock.now
        let m1 = try await h.withholdByATurnInTheGap(automatic: true)
        let record = try h.requireRecord(origin: .autoDeliver)
        try #require(record.nudgeWrittenAt == w, "premise: the record carries the nudge write at w")
        let cleo = h.fixture.cleo
        h.clock.now = w.addingTimeInterval(0.5)
        let m0 = try h.queue(to: cleo, "for cleo")
        try h.deliver("UserPromptSubmit", from: cleo, promptID: "c0")
        try h.deliver("Stop", from: cleo, promptID: "c0")
        try #require(h.workspace.messages.record(m0)?.state == .delivered, "premise: m0 was delivered on cleo")
        try #require(h.workspace.messages.record(m0)?.offeredAt == w.addingTimeInterval(0.5), "premise: m0 was offered at w+0.5, after the write")
        try h.endGapTurn()
        h.workspace.dismissPeerMessage(m1)
        try #require(h.workspace.messages.record(m1)?.state == .dismissed, "premise: m1 is dismissed")
        let resume = try await h.resumeEntry()
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes, "a message delivered to another pane authorized bert's resume")
        #expect(h.workspace.withheldReturns[h.bert.id] != nil, "the refused resume dropped the record")
    }

    /// **Row AR21, gap-offer X1 (RC3, SPA6b), guard: green on the stub by
    /// design.** The Stop wake at c+2 writes nb for m1. At c+2.05, a1 stops,
    /// and the task-notification turn tn's `/deliver` UPS offers m1 inside
    /// the 150 ms gap. At c+2.1 the continuation withholds (m1 is offered, no
    /// longer queued, so the authority check fails) with the stamp c+2.1,
    /// while the record keeps the write at c+2. tn ends at c+3 on both routes
    /// (m1 delivered); the resume at c+5 writes the CR: c+2.05 >= c+2.
    ///
    /// Production edit that makes this fail: anchor at `unsentStamp.at`
    /// (SPA6b, finding 2's formula: c+2.05 < c+2.1 refuses); store the
    /// withhold's clock in `nudgeWrittenAt` (the record premise); or delete
    /// the authority-fail site's `recordWithheldReturn` call (no record).
    @Test func aMessageOfferedInsideTheGapAuthorizesTheResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let setup = try h.endTurnWithA1RunningAndAMessageQueued()
        let c = setup.c
        let m1 = try #require(h.workspace.messages.records.values.first { $0.recipientPaneID == h.bert.id }?.id, "premise: bert's m1 exists")
        let e0 = try await h.wakeEntry(setup.wake)
        h.clock.now = c.addingTimeInterval(2)
        await h.release(e0, of: setup.wake)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the Stop wake at c+2 wrote the nudge")
        try #require(h.workspace.pendingReleaseReturns[h.bert.id] != nil, "premise: the CR is pending")

        h.clock.now = c.addingTimeInterval(2.05)
        h.hook(Fx.agentStop(Self.a1, [Fx.run(Self.a1)]))
        try h.deliver("UserPromptSubmit", prompt: Self.taskNotificationPrompt, promptID: "tn")
        try #require(h.workspace.messages.record(m1)?.state == .offered, "premise: the tn prompt offered m1 inside the gap")
        try #require(h.workspace.messages.record(m1)?.offeredAt == c.addingTimeInterval(2.05), "premise: m1 was offered at c+2.05")
        h.hook("UserPromptSubmit", "tn")

        h.clock.now = c.addingTimeInterval(2.1)
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the continuation withheld the CR")
        let record = try h.requireRecord(origin: .autoDeliver)
        try #require(record.unsentStamp.at == c.addingTimeInterval(2.1), "premise: the withhold stamped c+2.1")
        try #require(record.nudgeWrittenAt == c.addingTimeInterval(2), "premise: the record carries the nudge write at c+2")

        h.clock.now = c.addingTimeInterval(3)
        h.hook(Fx.stop("tn", []))
        try h.deliver("Stop", promptID: "tn")
        try #require(h.workspace.messages.record(m1)?.state == .delivered, "premise: tn's Stop confirmed m1 delivered")
        let resume = try await h.resumeEntry()
        h.clock.now = c.addingTimeInterval(5)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "a message offered inside the gap did not authorize the resume")
    }

    /// **Row AR23 (RC5, SPA6c), guard: green on the stub by design.** The
    /// wake writes nb at w; with the clock unmoved, the task-notification
    /// turn g's `/deliver` UPS offers m1 at exactly w; the `/hook` UPS g; the
    /// continuation withholds (authority: m1 is offered). `endGapTurn()`
    /// delivers m1; the resume writes the CR: w >= w.
    ///
    /// Production edit that makes this fail: compare with `>` instead of
    /// `>=` in `withheldResumeIsAuthorized` (SPA6c).
    @Test func aMessageOfferedAtTheWriteInstantAuthorizesTheResume() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let m1 = try h.queue()
        let wake = try #require(h.live(), "premise: the send scheduled a wake")
        let entry = try await h.wakeEntry(wake)
        await h.release(entry, of: wake)
        let w = h.clock.now
        try #require(try h.bytes() == P.nudgeBytes, "premise: the wake wrote the nudge at w")
        try #require(h.workspace.pendingReleaseReturns[h.bert.id] != nil, "premise: the CR is pending")
        try h.deliver("UserPromptSubmit", prompt: Self.taskNotificationPrompt, promptID: "g")
        try #require(h.workspace.messages.record(m1)?.offeredAt == w, "premise: g's prompt offered m1 at exactly w")
        h.hook("UserPromptSubmit", "g")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the continuation withheld the CR")
        let record = try h.requireRecord(origin: .autoDeliver)
        try #require(record.nudgeWrittenAt == w, "premise: the record carries the nudge write at w")
        try h.endGapTurn()
        try #require(h.workspace.messages.record(m1)?.state == .delivered, "premise: g's Stop confirmed m1 delivered")
        let resume = try await h.resumeEntry()
        h.clock.now = h.clock.now.addingTimeInterval(2)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "a message offered at the write instant did not authorize the resume")
    }

    /// **Review finding 5 (R5): the authority-fail withhold site keeps a
    /// record.** The send's wake writes nb at w; the toggle is turned off
    /// inside the 150 ms gap, so the continuation's authority check fails
    /// (first branch of `runPendingReleaseReturn`) and it withholds: the
    /// record has origin `.autoDeliver`, the unsent stamp (bert's generation,
    /// w) and `nudgeWrittenAt == w`. The toggle goes back on; a main
    /// `/deliver` `Stop` at w+1 schedules the resume, which at w+3 writes the
    /// CR alone (m1 is still queued, so `wakeIsAuthorized` passes) and
    /// removes the record.
    ///
    /// Production edit that makes this fail (green on the stub by design; the
    /// code exists): delete the `recordWithheldReturn` call at the
    /// authority-fail site, or its `!codexPeerQueueIsQuitting` guard's body.
    /// The exact mutation, unique in
    /// `KlassTerm/Workspace/PaneWorkspace+PeerRelease.swift`:
    ///
    ///     before:
    ///                 if !codexPeerQueueIsQuitting {
    ///                     recordWithheldReturn(paneID: paneID, session: session, pending: pending, unsentStamp: stamp)
    ///                 }
    ///     after:
    ///                 (the three lines removed)
    @Test func anAuthorityFailInsideTheGapKeepsARecordThatAStopResumes() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let m1 = try h.queue()
        let wake = try #require(h.live(), "premise: the send scheduled a wake")
        let entry = try await h.wakeEntry(wake)
        await h.release(entry, of: wake)
        let w = h.clock.now
        try #require(try h.bytes() == P.nudgeBytes, "premise: the wake wrote the nudge at w")
        try #require(h.workspace.pendingReleaseReturns[h.bert.id] != nil, "premise: the CR is pending")

        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: false)
        try #require(!h.workspace.autoDeliverPeerMessages(paneID: h.bert.id), "premise: the toggle is off inside the gap")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the authority failure withheld the CR")
        let stamp = PeerGenerationStamp(generation: h.bert.generation, at: w)
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] == stamp, "premise: the withhold marked the nudge unsent at w")
        let record = try h.requireRecord(origin: .autoDeliver)
        #expect(record.unsentStamp == stamp, "the record's unsent stamp is not (generation, w)")
        #expect(record.nudgeWrittenAt == w, "the record's nudge write is not w")
        try #require(h.workspace.withheldReturnResumes[h.bert.id] == nil, "premise: no trigger has scheduled a resume yet")

        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try #require(h.workspace.messages.record(m1)?.state == .queued, "premise: m1 is still queued")
        h.clock.now = w.addingTimeInterval(1)
        try h.deliver("Stop")
        let resume = try await h.resumeEntry()
        h.clock.now = w.addingTimeInterval(3)
        await h.release(resume)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d], "the record kept at the authority-fail site was not resumed")
        #expect(h.workspace.withheldReturns[h.bert.id] == nil, "the resume kept its record after writing")
    }

    // MARK: - Amendment 2, batch B12: D13 end to end (AE8, AE9), D14(b) (AL1, AL2, AL4)

    /// The gate's standard `.working` text (`PeerReleaseBlock.userFacingReason`),
    /// written out here.
    private static let workingText = "This pane is mid-turn; messages will attach at its next boundary."

    /// D14(b)'s stale-turn text, written out here (independent of
    /// `PaneWorkspace.peerUnendedTurnReason`).
    private static let unendedTurnText = "KlassTerm has not seen this pane's turn end in over 15 minutes. If the pane is idle, send a prompt there to resume delivery."

    /// A main `/hook` `Notification` of type `idle_prompt` carrying
    /// `sessionID`, no agent id.
    private static func idlePrompt(_ sessionID: UUID) -> HookEvent {
        HookEvent(hookEventName: "Notification", sessionID: sessionID, notificationType: "idle_prompt", message: "Claude is waiting for your input")
    }

    /// AE8 and AE9's shared state, returning `T` (the harness clock at the
    /// start). The human prompt p on `/deliver` and `/hook` at `T`; the toggle
    /// on; m1 queued at `T + 1`; the ladder exhausted at `T + 1` (six
    /// `.working` refusals, no schedule, nothing written). No `Stop` on either
    /// route. The amendment's completed turn `p0` is the fixture's own
    /// `/deliver` `Stop` (readiness), as in `staleTurnSetup`.
    private func unendedTurnWithAnExhaustedLadder(_ h: Harness) async throws -> Date {
        let t = h.clock.now
        try h.deliver("UserPromptSubmit", promptID: "p")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attentionSignal.activePromptID == "p", "premise: main turn p opened at T")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        h.clock.now = t.addingTimeInterval(1)
        _ = try h.queue()
        try await h.exhaustLadder()
        try #require(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.working), "premise: the unended turn closes the gate .working")
        return t
    }

    /// **Row AE8 (RK6, SPB7), end to end.** The unended turn p with m1's
    /// ladder exhausted; then the main `idle_prompt` with Bert's own session
    /// id at T+70 (70 >= 10). It is a busy-to-open change: the counter reads
    /// 1, an attempt-0 wake sleeps 2 s, and released at T+72 it writes nb.
    /// The rail still reads `.working` (gate only).
    ///
    /// Production edit that makes this fail: the I10 stub or never calling
    /// `idlePromptEndedTurnID` from `applyHookEvent(_:at:)` (red at the
    /// counter, value 0, then halts at the schedule, `nil`); append outside
    /// `assignAttentionSignal`'s before and after reads (SPB7: counter 0, no
    /// schedule); or clear the signal's turn (the rail moves).
    @Test func aMainIdlePromptReArmsDeliveryOverAnUnendedTurn() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let sid = try #require(h.bert.claudeSessionID, "premise: Bert has a main session id")
        let t = try await unendedTurnWithAnExhaustedLadder(h)
        let counter = try h.countTransitions()

        h.clock.now = t.addingTimeInterval(70)
        h.hook(Self.idlePrompt(sid))
        #expect(h.bert.attention(at: h.clock.now) == .working, "the idle_prompt moved the rail")
        #expect(counter.value == 1, "the idle_prompt was not a busy-to-open transition")
        let fresh = try #require(h.live(), "the idle_prompt after an exhausted ladder scheduled nothing")
        #expect(fresh.retryAttempt == 0)
        let entry = try await h.wakeEntry(fresh)
        #expect(entry.request.duration == .seconds(2))
        h.clock.now = t.addingTimeInterval(72)
        await h.release(entry, of: fresh)
        #expect(try h.bytes() == P.nudgeBytes, "the re-armed wake did not write the nudge")
    }

    /// **Row AE9 (RK12, SPB6), guard: green at the stub by design.** As AE8,
    /// but before the notification agent a1 starts (T+2), raises its own
    /// `PermissionRequest` (T+3) and a visit discharges it, so S1 holds a1's
    /// prompt. The `idle_prompt` at T+70 ends only the main-turn clause: the
    /// read stays busy, so nothing calls back, nothing is scheduled and
    /// nothing is written. The paired positive is AE8 (the same notification
    /// without S1 re-arms).
    ///
    /// Production edit that makes this fail: treat the evidence as open
    /// (SPB6: call `onReleaseAttentionOpened` or schedule a wake on the
    /// evidence alone, without re-reading the full release read).
    @Test func aMainIdlePromptDoesNotOpenAReadThatABackgroundPromptStillCloses() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let sid = try #require(h.bert.claudeSessionID, "premise: Bert has a main session id")
        let t = try await unendedTurnWithAnExhaustedLadder(h)
        h.clock.now = t.addingTimeInterval(2)
        h.hook(Fx.start(Self.a1))
        h.clock.now = t.addingTimeInterval(3)
        h.hook(HookEvent(hookEventName: "PermissionRequest", promptID: "p", agentID: Self.a1, toolName: "Bash"))
        try #require(h.bert.attentionSignal.needsYouSince != nil, "premise: a1's PermissionRequest raised needs-you")
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attentionSignal.needsYouSince == nil, "premise: the visit discharged needs-you")
        try #require(h.bert.attentionSignal.pendingBackgroundPrompts[Self.a1] == t.addingTimeInterval(3), "premise: S1 holds a1's prompt from T+3")
        try #require(h.live() == nil, "premise: the visit (busy to busy) scheduled nothing")
        let counter = try h.countTransitions()

        h.clock.now = t.addingTimeInterval(70)
        h.hook(Self.idlePrompt(sid))
        #expect(counter.value == 0, "the idle_prompt called back while S1 still closes the read")
        #expect(h.live() == nil, "the idle_prompt scheduled a wake while S1 still closes the read")
        #expect(try h.bytes().isEmpty, "something was typed while S1 still closes the read")
    }

    /// **Row AL1 (D14(b)).** `peerReleaseBlockedReason` on Bert with an S8
    /// turn (UPS p at T, `SessionStart` at T+901; read at T+905, cause
    /// `staleTurn age=905`): `.working` gives the unended-turn text, while
    /// `.possibleDraft` and `.needsYou` keep their own texts on the same pane.
    /// On Cleo with a fresh turn (UPS at T+900; read at T+905, cause
    /// `mainTurn age=5`) `.working` keeps the standard text. Each premise reads
    /// the cause first.
    ///
    /// Production edit that makes this fail: the I10 stub (red on the S8
    /// `.working` arm, value the standard text); give the constant for every
    /// `.working` (the Cleo arm); give it for any block on a stale pane (the
    /// `.possibleDraft` and `.needsYou` arms); or match `mainTurn`.
    @Test func theBlockedReasonNamesAnUnendedStaleTurn() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = h.clock.now
        h.hook("UserPromptSubmit")
        h.clock.now = t.addingTimeInterval(900)
        h.hook("UserPromptSubmit", "c", on: h.fixture.cleo)
        h.clock.now = t.addingTimeInterval(901)
        h.hook(HookEvent(hookEventName: "SessionStart"))
        try #require(h.bert.attentionSignal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: t), "premise: S8 recorded (p, T)")
        let readAt = t.addingTimeInterval(905)
        try #require(h.bert.releaseWorkingCause(at: readAt) == "staleTurn age=905", "premise: Bert's cause is a stale turn")
        try #require(h.fixture.cleo.releaseWorkingCause(at: readAt) == "mainTurn age=5", "premise: Cleo's cause is a fresh turn")

        #expect(h.workspace.peerReleaseBlockedReason(.working, paneID: h.bert.id, at: readAt) == Self.unendedTurnText, "a stale unended turn's reason is not the unended-turn text")
        #expect(h.workspace.peerReleaseBlockedReason(.possibleDraft, paneID: h.bert.id, at: readAt) == "Delivery is paused because this pane may have unsent typing. Submit a prompt there to resume delivery.", "a possible-draft reason changed on a stale pane")
        #expect(h.workspace.peerReleaseBlockedReason(.needsYou, paneID: h.bert.id, at: readAt) == "This pane is waiting for you. Open it to clear Needs you, then deliver.", "a needs-you reason changed on a stale pane")
        #expect(h.workspace.peerReleaseBlockedReason(.working, paneID: h.fixture.cleo.id, at: readAt) == Self.workingText, "a fresh turn's reason is not the standard working text")
    }

    /// **Row AL2 (D14(b), SPB8).** Both operator surfaces read the wall
    /// clock, so `T = Date() - 1000` for the stale arm (UPS p at T,
    /// `SessionStart` at T+901 records S8; the read is about 1000 s after
    /// setAt) and `T = Date()` for the fresh arm (UPS p at T). m1 is queued
    /// with the toggle off. The rail's `waitingBlockedReasons[bert]` and the
    /// log row's `releaseBlockedReason` are the unended-turn text in the
    /// stale arm and the standard `.working` text in the fresh arm (the
    /// paired positive, green at the stub by design). The harness clock is
    /// moved to T+1000 (stale) before the reads, so the rail's
    /// `attention.now()` agrees with the wall clock.
    ///
    /// Production edit that makes this fail: keep `block.userFacingReason`
    /// at either surface (SPB8: PR.swift's log row builder or PW.swift's
    /// rail loop; the stub leaves both, red at both `#expect`s in the stale
    /// arm, value the standard text).
    @Test(arguments: [true, false])
    func bothSurfacesNameAnUnendedStaleTurn(stale: Bool) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let t = stale ? Date().addingTimeInterval(-1000) : Date()
        h.clock.now = t
        h.hook("UserPromptSubmit")
        try #require(h.bert.attentionSignal.activePromptID == "p", "premise: turn p opened at T")
        if stale {
            h.clock.now = t.addingTimeInterval(901)
            h.hook(HookEvent(hookEventName: "SessionStart"))
            try #require(h.bert.attentionSignal.unendedStaleTurn == UnendedStaleTurn(promptID: "p", setAt: t), "premise: S8 recorded (p, T)")
            h.clock.now = t.addingTimeInterval(1000)
        }
        let m1 = try h.queue()
        try #require(h.live() == nil, "premise: toggle off, no wake")
        try #require(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.working), "premise: the gate is closed .working")
        let expected = stale ? Self.unendedTurnText : Self.workingText

        let rail = h.workspace.railModel(inWindow: h.fixture.window)
        #expect(rail.waitingBlockedReasons[h.bert.id] == expected, "the rail's blocked reason is wrong")
        let row = try #require(h.workspace.peerMessageLog(forWorkstream: h.fixture.alpha, inWindow: h.fixture.window).first { $0.id == m1 }, "the log lists m1")
        #expect(row.releaseBlockedReason == expected, "the log row's blocked reason is wrong")
    }

    /// **Row AL4 (D14(b)), a pin: red until the implementer rewords the constant
    /// (row 22; the stub still carries the old literal).** `PaneWorkspace.peerUnendedTurnReason` is D14's
    /// text exactly.
    ///
    /// Production edit that makes this fail: reword the constant (it then
    /// drifts from the operator text the amendment and the docs carry).
    @Test func theUnendedTurnReasonIsTheAmendmentsText() {
        #expect(PaneWorkspace.peerUnendedTurnReason == "KlassTerm has not seen this pane's turn end in over 15 minutes. If the pane is idle, send a prompt there to resume delivery.")
    }
}
