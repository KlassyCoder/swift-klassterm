import Foundation
import Testing
@testable import KlassTerm

/// Bounded re-evaluation of a refused Claude peer-message wake, driven
/// through the real scheduler Tasks.
///
/// Harness: a `PeerReleaseFixture` plus a `HeldPromptScheduleSleeper`
/// installed as `workspace.promptScheduleSleepForTesting`, and one clock
/// installed as both `workspace.attention.now` and
/// `workspace.promptScheduleNowForTesting`. Every `/deliver` passes
/// `acceptedAt: clock.now`. Each schedule's real Task enters the held
/// sleeper; a test reads the ACTUAL sleep request it recorded (duration,
/// `timerID`, purpose `.wake`), never stored delay metadata, then releases
/// it and awaits the Task, so the production continuation runs.
///
/// "Release eN": `sleeper.release(entry)`, then `await schedule.task.value`,
/// then read the live schedule and await its own sleep entry. Every await on
/// a held sleep is bounded: `entered(after:task:timerID:purpose:)` returns
/// `nil` when the Task completes without entering, and a Task is awaited
/// only after its entry was released.
///
/// Literals: the quiet period is 10 s, the first wake is 2 s, the retry
/// table is 5, 15, 30, 60, 120 s (sum 230 s). `k` is the instant of the most
/// recent keystroke, read back from `lastKeystrokeAt`. `nb` is
/// `PeerReleaseFixture.nudgeBytes`, written out independently of
/// `PeerMessageText`.
@MainActor
@Suite("Auto-deliver retry: bounded re-evaluation of refused Claude peer wakes")
struct AutoDeliverRetryTests {
    private typealias P = PeerReleaseFixture
    private typealias Schedule = PaneWorkspace.PeerAutoDeliverSchedule
    private typealias Entry = HeldPromptScheduleSleeper.Entry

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

        /// Cancels every live Task before the drained sleeps can resume it,
        /// so nothing acts after the test.
        func stop() {
            sleeper.finish()
            for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
            for pending in workspace.pendingReleaseReturns.values { pending.task.cancel() }
            fixture.stop()
        }

        func live() -> Schedule? { workspace.scheduledAutoDelivers[bert.id] }

        /// The schedule's own held `.wake` sleep.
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

        /// Durations of every `.wake` sleep recorded, in order.
        var wakeSleeps: [Duration] {
            sleeper.entries.filter { $0.request.purpose == .wake }.map(\.request.duration)
        }

        func bytes() throws -> [UInt8] { try fixture.bytes(bert) }

        @discardableResult
        func deliver(_ name: String, prompt: String? = nil) throws -> DeliveryAnswer {
            try fixture.deliver(name, from: bert, prompt: prompt, acceptedAt: clock.now)
        }

        func hook(_ name: String, _ promptID: String = "p") {
            bert.applyHookEvent(HookEvent(hookEventName: name, promptID: promptID))
        }

        /// Types `slice` and returns its instant `k`.
        @discardableResult
        func press(_ slice: [UInt8]) throws -> Date {
            bert.sendFromKeyboard(slice[...])
            return try #require(bert.lastKeystrokeAt, "premise: the keystroke was stamped")
        }

        func queue(from sender: PaneSession? = nil, _ body: String = "retry me") throws -> PeerMessageID {
            let id = try fixture.queue(from: sender ?? fixture.alice, to: bert, body: body)
            try #require(workspace.messages.record(id)?.state == .queued, "premise: the message is queued")
            return id
        }

        /// R52's setup through S1: toggle on, a human prompt on both routes
        /// (attention `.working`), a send (S0, 2 s), S0 released into the
        /// working refusal, and the re-evaluation S1 (attempt 1, 5 s) held.
        func toFirstRetry() async throws -> (message: PeerMessageID, s0: Schedule, s1: Schedule, e1: Entry) {
            workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
            try deliver("UserPromptSubmit")
            hook("UserPromptSubmit")
            try #require(bert.attention == .working, "premise: the turn is running on the attention route")
            let id = try queue()
            let s0 = try #require(live(), "premise: the send scheduled S0")
            let e0 = try await wakeEntry(s0)
            try #require(e0.request.duration == .seconds(2), "premise: S0 sleeps 2 s")
            await release(e0, of: s0)
            try #require(try bytes().isEmpty, "premise: the working refusal wrote nothing")
            let s1 = try #require(live(), "a working refusal schedules a re-evaluation")
            try #require(s1.id != s0.id && s1.retryAttempt == 1, "S1 is a new schedule at attempt 1")
            let e1 = try await wakeEntry(s1)
            try #require(e1.request.duration == .seconds(5), "S1 sleeps the first table delay, 5 s")
            return (id, s0, s1, e1)
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func near(_ duration: Duration, _ expected: Double) -> Bool {
        abs(seconds(duration) - expected) < 0.01
    }

    // MARK: - R46 (race X1')

    /// **Row R46, race X1'.** `/deliver` `Stop` arrives before the `/hook`
    /// `Stop`: the Stop's wake S1 (2 s) runs while attention is still
    /// `.working`, writes nothing, and schedules S2 (a new id, attempt 1,
    /// an actual 5 s sleep). The attention `Stop` then lands and S2's
    /// continuation writes exactly the nudge.
    ///
    /// Production edit that makes this fail: return silently on a closed
    /// gate (no S2); retry with the 2 s default delay instead of the table
    /// (sleep reads 2 s); mark `.working` not retryable.
    @Test func aDeliverStopBeforeTheHookStopRetriesAndThenDelivers() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attention == .working, "premise: the turn is running")
        _ = try h.queue()
        try h.deliver("Stop")
        let s1 = try #require(h.live(), "premise: the /deliver Stop scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        try #require(e1.request.duration == .seconds(2), "premise: S1 sleeps 2 s")
        try #require(h.bert.attention == .working, "premise: the /hook Stop has not landed")
        await h.release(e1, of: s1)
        #expect(try h.bytes().isEmpty)
        let s2 = try #require(h.live(), "the working refusal scheduled a re-evaluation")
        #expect(s2.id != s1.id)
        #expect(s2.retryAttempt == 1)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(5))
        h.hook("Stop")
        await h.release(e2, of: s2)
        #expect(try h.bytes() == P.nudgeBytes)
    }

    // MARK: - R50, R51

    /// **Row R50.** A lone Return 3 s before the wake: the Claude quiet
    /// refusal schedules S1 at attempt 1 with an actual sleep of 10 - 3 = 7 s
    /// (within 0.01 s). Past the quiet period (`k + 11`), S1 writes the
    /// nudge after the Return.
    ///
    /// Production edit that makes this fail: keep the silent return on a
    /// Claude quiet refusal (no S1); sleep the 2 s default or a table value
    /// instead of the quiet remainder; classify Return as a draft (the final
    /// write is refused).
    @Test func aClaudeQuietRefusalReschedulesForTheRemainder() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        let k = try h.press([0x0d])
        h.clock.now = k.addingTimeInterval(3)
        await h.release(e0, of: s0)
        #expect(try h.bytes() == [0x0d])
        let s1 = try #require(h.live(), "the quiet refusal scheduled a re-evaluation")
        #expect(s1.id != s0.id)
        #expect(s1.retryAttempt == 1)
        let e1 = try await h.wakeEntry(s1)
        #expect(Self.near(e1.request.duration, 7), "10 s quiet period - 3 s elapsed")
        h.clock.now = k.addingTimeInterval(11)
        await h.release(e1, of: s1)
        #expect(try h.bytes() == [0x0d] + P.nudgeBytes)
    }

    /// **Row R51, the range rule for two clocks.** The wake clock reads
    /// `k - 100` (the keystroke's real `Date()` is 100 s ahead of the
    /// injected clock), so the raw remainder is 10 + 100 = 110 s; the Claude
    /// peer delay is clamped to the 10 s quiet period.
    ///
    /// Production edit that makes this fail: remove the `min` in the Claude
    /// peer helper (sleep reads 110 s); keep the silent return (no schedule).
    @Test func aClaudeQuietDelayIsClampedToTheQuietPeriod() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        let k = try h.press([0x0d])
        h.clock.now = k.addingTimeInterval(-100)
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "the quiet refusal scheduled a re-evaluation")
        let e1 = try await h.wakeEntry(s1)
        #expect(Self.near(e1.request.duration, 10), "min(110 s, 10 s)")
        #expect(try h.bytes() == [0x0d])
    }

    // MARK: - R52, R53

    /// **Row R52.** A working refusal: zero bytes, and S1 with a distinct
    /// id, attempt 1, and an actual 5 s sleep.
    ///
    /// Production edit that makes this fail: return silently on a closed
    /// gate; sleep 2 s for a retry; reuse the old schedule's id.
    @Test func aWorkingRefusalSchedulesTheFirstRetry() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attention == .working, "premise: the turn is running")
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        #expect(try h.bytes().isEmpty)
        let s1 = try #require(h.live(), "the working refusal scheduled a re-evaluation")
        #expect(s1.id != s0.id)
        #expect(s1.retryAttempt == 1)
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(5))
    }

    /// **Row R53.** A needs-you refusal recovers: S1 sleeps 5 s; the visit
    /// clears needs-you, and S1's continuation writes exactly the nudge.
    ///
    /// Production edit that makes this fail: mark `.needsYou` not
    /// retryable (no S1).
    @Test func aNeedsYouRefusalRetriesAndRecoversAfterTheVisit() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        try h.fixture.raiseIdleNeedsYou(h.bert)
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "the needs-you refusal scheduled a re-evaluation")
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(5))
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attention == .idle, "premise: the visit cleared needs-you")
        await h.release(e1, of: s1)
        #expect(try h.bytes() == P.nudgeBytes)
    }

    // MARK: - R54

    /// **Row R54, Codex finding 4.** A nudge-pending refusal is not retried:
    /// after a release and its CR, the toggle-on wake (2 s) finds the 30 s
    /// marker and leaves no schedule. The only `.wake` sleep recorded is the
    /// 2 s one. Characterisation test: `.nudgePending` is refused twice
    /// over, by `PeerAutoDeliverRetry.isRetryable` (not retryable) and by the
    /// SP10 outstanding-nudge check in `deferClaudePeerWake` (the live stamp),
    /// so no single edit turns it red. Positive: R52 shows a retryable block
    /// does schedule.
    ///
    /// Production edit pair that makes this fail: `isRetryable(.nudgePending)`
    /// true AND the SP10 stamp clause (`nudgePendingSince[paneID]` with the
    /// current generation) removed from `deferClaudePeerWake`. Either edit
    /// alone leaves it green (the SP10 half is owned by R96).
    @Test func aNudgePendingRefusalIsNotRetried() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try h.queue()
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: the release wrote the nudge")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes + [0x0d], "premise: the CR followed")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let s0 = try #require(h.live(), "premise: toggle-on scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d])
        #expect(h.live() == nil)
        #expect(h.wakeSleeps == [.seconds(2)])
    }

    // MARK: - R55

    /// **Row R55, SP8, by actual sleeps; rewritten as row IR26 (Idle
    /// Reconcile Delivery).** Held working, the chain makes six
    /// evaluations: sleeps exactly 2, 5, 15, 30, 60, 120 s, each entry's
    /// `timerID` equal to its schedule's id, six distinct ids. After the
    /// sixth evaluation no schedule remains and the sleeper holds exactly 6
    /// entries; zero bytes. Then the `/hook` `Stop` p (on the gate's clock)
    /// is a busy-to-open transition: a fresh schedule at attempt 0 with a
    /// 2 s sleep, which writes nb. The wake sleeps are then exactly seven,
    /// and nothing else but the nudge's own CR sleep entered the sleeper (no
    /// timer aimed at the 900 s staleness read, SP6). A later send still
    /// starts a fresh chain at attempt 0 (2 s), not released here.
    /// (Before this run the `Stop` line asserted "an attention Stop is not a
    /// trigger" and the delivery came from the send.)
    ///
    /// Production edit that makes this fail: `attempt <= count` off by one
    /// (a seventh refusal sleep); store the right attempt but sleep 2 s;
    /// restart the chain from a refusal; wire no busy-to-open reconcile, or
    /// reconcile with a retry attempt (the `Stop` half); arm a deadline wake
    /// at `activePromptSetAt + 900` (an eighth non-CR sleep, SP6).
    @Test func theChainStopsAfterFiveReEvaluations() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attention == .working, "premise: held working")
        _ = try h.queue()
        var schedule = try #require(h.live(), "premise: the send scheduled S0")
        var ids: [UUID] = []
        for attempt in 1...5 {
            let entry = try await h.wakeEntry(schedule)
            ids.append(schedule.id)
            await h.release(entry, of: schedule)
            schedule = try #require(h.live(), "re-evaluation \(attempt) was scheduled")
            #expect(schedule.retryAttempt == attempt)
        }
        let last = try await h.wakeEntry(schedule)
        ids.append(schedule.id)
        await h.release(last, of: schedule)
        #expect(h.live() == nil)
        #expect(h.wakeSleeps == [.seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120)])
        #expect(h.sleeper.entries.map(\.request.timerID) == ids)
        #expect(Set(ids).count == 6)
        #expect(h.sleeper.entries.count == 6)
        #expect(try h.bytes().isEmpty)

        h.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "p"), at: h.clock.now)
        let reArmed = try #require(h.live(), "the /hook Stop after an exhausted ladder did not re-arm the wake")
        #expect(reArmed.retryAttempt == 0, "the transition's wake is not a fresh chain")
        let reEntry = try await h.wakeEntry(reArmed)
        #expect(reEntry.request.duration == .seconds(2), "the transition's wake does not sleep 2 s")
        await h.release(reEntry, of: reArmed)
        #expect(try h.bytes() == P.nudgeBytes, "the re-armed wake did not write the nudge")
        #expect(h.wakeSleeps == [.seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(2)])
        #expect(h.sleeper.entries.filter { $0.request.purpose != .returnKey }.count == 7, "a sleep other than the seven wakes and the CR was started")

        _ = try h.queue(from: h.fixture.cleo, "a fresh trigger")
        let fresh = try #require(h.live(), "a send starts a fresh chain")
        #expect(fresh.retryAttempt == 0)
        let freshEntry = try await h.wakeEntry(fresh)
        #expect(freshEntry.request.duration == .seconds(2))
    }

    // MARK: - R56

    /// **Row R56.** Quiet and working refusals share one counter: three
    /// quiet refusals (7 s each, 10 - 3), then two working refusals take
    /// table entries 4 and 5 (60 s, 120 s), and the sixth evaluation ends the
    /// chain. Sleeps 2, 7, 7, 7, 60, 120 s; bytes are the three Returns.
    ///
    /// Production edit that makes this fail: keep separate counters for
    /// quiet and gate refusals (working would restart at 5 s); never count a
    /// quiet refusal (a seventh sleep).
    @Test func quietAndWorkingRefusalsShareOneCounter() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        var schedule = try #require(h.live(), "premise: the send scheduled S0")
        var k = Date.distantPast
        for attempt in 1...3 {
            let entry = try await h.wakeEntry(schedule)
            k = try h.press([0x0d])
            h.clock.now = k.addingTimeInterval(3)
            await h.release(entry, of: schedule)
            schedule = try #require(h.live(), "quiet refusal \(attempt) was scheduled")
        }
        h.hook("UserPromptSubmit")
        try #require(h.bert.attention == .working, "premise: now held working")
        h.clock.now = k.addingTimeInterval(11)
        for attempt in 4...5 {
            let entry = try await h.wakeEntry(schedule)
            await h.release(entry, of: schedule)
            schedule = try #require(h.live(), "working refusal \(attempt) was scheduled")
        }
        let last = try await h.wakeEntry(schedule)
        await h.release(last, of: schedule)
        #expect(h.live() == nil)
        let sleeps = h.wakeSleeps
        try #require(sleeps.count == 6, "six evaluations")
        #expect(sleeps.first == .seconds(2))
        for index in 1...3 {
            let sleep = try #require(sleeps.dropFirst(index).first)
            #expect(Self.near(sleep, 7), "quiet remainder 10 - 3")
        }
        #expect(Array(sleeps.suffix(2)) == [.seconds(60), .seconds(120)])
        #expect(try h.bytes() == [0x0d, 0x0d, 0x0d])
    }

    /// **Row R56b, SP8 on the quiet path.** A chain whose every refusal is a
    /// quiet-period refusal ends like the gate chain: six evaluations (S0 and
    /// five re-evaluations), each refused by a fresh Return 3 s before the
    /// harness clock, so each re-evaluation sleeps the 7 s remainder
    /// (10 - 3). The sixth evaluation (attempt 5) schedules nothing, the
    /// sleeper holds exactly six wake entries (2, 7, 7, 7, 7, 7 s), and the
    /// bytes are the six Returns. Positive: the first five refusals each
    /// scheduled the next evaluation, so the quiet path does retry.
    ///
    /// Production edit that makes this fail: in `deferClaudePeerWake` change
    /// the bounds guard `attempt < PeerMessageLimits.autoDeliverRetryDelays
    /// .count` to `attempt <= ...count` (mutation P26): the sixth quiet
    /// refusal schedules a seventh sleep, so `h.live() == nil` reads a
    /// Schedule and `wakeSleeps` has a seventh 7 s entry.
    @Test func aQuietOnlyChainStopsAfterFiveReEvaluations() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        var schedule = try #require(h.live(), "premise: the send scheduled S0")
        for attempt in 1...5 {
            let entry = try await h.wakeEntry(schedule)
            let k = try h.press([0x0d])
            h.clock.now = k.addingTimeInterval(3)
            await h.release(entry, of: schedule)
            schedule = try #require(h.live(), "quiet refusal \(attempt) scheduled the next evaluation")
            #expect(schedule.retryAttempt == attempt)
        }
        let last = try await h.wakeEntry(schedule)
        let k = try h.press([0x0d])
        h.clock.now = k.addingTimeInterval(3)
        await h.release(last, of: schedule)
        #expect(h.live() == nil, "the sixth evaluation does not schedule a seventh")
        let sleeps = h.wakeSleeps
        #expect(sleeps.count == 6)
        #expect(sleeps.first == .seconds(2))
        for sleep in sleeps.dropFirst() {
            #expect(Self.near(sleep, 7), "quiet remainder 10 - 3")
        }
        #expect(try h.bytes() == [0x0d, 0x0d, 0x0d, 0x0d, 0x0d, 0x0d])
    }

    // MARK: - R57

    /// **Row R57.** A draft masked by `.working` is retried (S1, 5 s); once
    /// the turn ends the draft is unmasked, the gate reads `possibleDraft`,
    /// nothing is written over the letter, and the chain ends.
    ///
    /// Production edit that makes this fail: retry `possibleDraft` (a
    /// schedule is left); mark `.working` not retryable (no S1).
    @Test func aDraftMaskedByWorkingEndsTheChainOnceUnmasked() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("UserPromptSubmit")
        h.hook("UserPromptSubmit")
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        let k = try h.press([0x61])
        h.clock.now = k.addingTimeInterval(11)
        try #require(h.bert.attention == .working, "premise: working masks the draft")
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "the working refusal scheduled a re-evaluation")
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(5))
        h.hook("Stop")
        await h.release(e1, of: s1)
        #expect(try h.bytes() == [0x61])
        #expect(h.live() == nil)
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.possibleDraft), "positive: the draft is what refused")
    }

    // MARK: - R58

    /// The RG5 unsent setup on the harness clock: a released nudge whose CR
    /// met a stale needs-you, the visit cleared it, and release reads
    /// `.blocked(.nudgeUnsent)`; toggle on and a `/deliver` `Stop` (S0).
    private func leaveAnUnsentNudgeWithAStopWake(_ h: Harness) throws -> Schedule {
        _ = try h.queue()
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: the release wrote the nudge")
        try h.fixture.raiseIdleNeedsYou(h.bert)
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        h.workspace.selectPane(id: h.bert.id)
        try #require(h.bert.attention == .idle, "premise: the visit cleared needs-you")
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .blocked(.nudgeUnsent), "premise: the nudge is unsent")
        try #require(try h.bytes() == P.nudgeBytes, "premise: only the nudge was written")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        try h.deliver("Stop")
        return try #require(h.live(), "premise: the Stop scheduled S0")
    }

    /// **Row R58, SP10.** An unsent nudge is not retried, unmasked (arm 1:
    /// the gate reports `.nudgeUnsent`) or masked by needs-you (arm 2: the
    /// gate reports `.needsYou`, which is retryable on its own). Both: bytes
    /// are the one nudge and no schedule remains. Positive: R53 shows
    /// needs-you alone retries.
    ///
    /// Arm "maskedByNeedsYou" is guarded by the SP10 check alone (the reported
    /// block, `.needsYou`, is retryable): it fails when the `isNudgeUnsent`
    /// clause is removed from the `outstanding` check in `deferClaudePeerWake`
    /// (a schedule is left). Arm "unmasked" is a characterisation test guarded
    /// twice, by `PeerAutoDeliverRetry.isRetryable(.nudgeUnsent)` (false) and
    /// by that same SP10 clause, so it fails only under the edit PAIR:
    /// `isRetryable(.nudgeUnsent)` true AND the `isNudgeUnsent` clause removed.
    @Test(arguments: ["unmasked", "maskedByNeedsYou"])
    func anUnsentNudgeIsNotRetried(arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let s0 = try leaveAnUnsentNudgeWithAStopWake(h)
        if arm == "unmasked" {
            h.workspace.performScheduledAutoDeliverForTesting(paneID: h.bert.id)
        } else {
            let e0 = try await h.wakeEntry(s0)
            try h.fixture.raiseIdleNeedsYou(h.bert)
            try #require(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.needsYou), "premise: needs-you masks the unsent nudge")
            await h.release(e0, of: s0)
        }
        #expect(try h.bytes() == P.nudgeBytes)
        #expect(h.live() == nil)
    }

    // MARK: - R59, R60, R61, R62, R63

    /// **Row R59, SP11.** A main-session `Stop` during a retry resets the
    /// chain: S2 replaces S1 with a distinct id, attempt 0, and an actual
    /// 2 s sleep; S1's Task is cancelled.
    ///
    /// Production edit that makes this fail: carry the attempt across a
    /// Stop replacement; let a Stop keep an existing retry.
    @Test func aStopDuringARetryResetsTheChain() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.hook("Stop")
        try h.deliver("Stop")
        let s2 = try #require(h.live(), "the Stop scheduled a wake")
        #expect(s2.id != first.s1.id)
        #expect(s2.retryAttempt == 0)
        #expect(first.s1.task.isCancelled)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(2))
    }

    /// **Row R60, SP11.** A send during a retry keeps it: the live schedule
    /// is still S1 at attempt 1. Releasing S1 (still working) continues the
    /// same chain to attempt 2 with an actual 15 s sleep, and that is the
    /// only new `.wake` sleep.
    ///
    /// Production edit that makes this fail: reset the chain on a send (a
    /// new schedule at attempt 0 with a 2 s sleep).
    @Test func aSendDuringARetryKeepsIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        let sleepsBefore = h.wakeSleeps.count
        _ = try h.queue(from: h.fixture.cleo, "a second send")
        let kept = try #require(h.live(), "a schedule still exists")
        #expect(kept.id == first.s1.id)
        #expect(kept.retryAttempt == 1)
        await h.release(first.e1, of: first.s1)
        let s2 = try #require(h.live(), "the chain continued")
        #expect(s2.retryAttempt == 2)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(15))
        #expect(h.wakeSleeps.count == sleepsBefore + 1)
    }

    /// **Row R61.** The toggle turned off during the retry sleep: the turn
    /// ends, S1 is released, and nothing is written or rescheduled.
    /// Positive: R46 shows the same release with the toggle on delivers.
    ///
    /// Production edit that makes this fail: retry before the toggle check;
    /// skip the authority re-read in the continuation.
    @Test func turningTheToggleOffDuringTheRetrySleepStopsIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: false)
        try #require(!h.workspace.autoDeliverPeerMessages(paneID: h.bert.id), "premise: the toggle is off")
        h.hook("Stop")
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes().isEmpty)
        #expect(h.live() == nil)
    }

    /// **Row R62, Codex finding 10.** A respawn during the retry sleep:
    /// restart, the child's termination, the token retired (the schedule is
    /// gone), the restart Task awaited (generation g + 1, `.running`). The
    /// held S1 is released and writes nothing; no schedule appears.
    ///
    /// Production edit that makes this fail: drop the generation or identity
    /// check in the continuation; keep the schedule across a token
    /// retirement.
    @Test func aRespawnDuringTheRetrySleepInvalidatesIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        let g = h.bert.generation
        let port = try h.fixture.port(h.bert)
        h.bert.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(h.live() == nil, "premise: the retired token invalidated the schedule")
        let restart = try #require(h.bert.restartTaskForTesting, "premise: the restart exposes its Task")
        await restart.value
        try #require(h.bert.generation == g + 1, "premise: a new generation spawned")
        try #require(h.bert.state == .running, "premise: the new generation is running")
        let before = try h.bytes()
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes() == before)
        #expect(h.live() == nil)
    }

    /// **Row R63, race X2.** A stale retry continuation: S1 is replaced by
    /// a Stop's S2, then S1's continuation runs by id. It writes nothing and
    /// leaves S2 (attempt 0) in place.
    ///
    /// Production edit that makes this fail: look the schedule up by pane
    /// only in `runScheduledAutoDeliver` (the stale call consumes S2).
    @Test func aStaleRetryContinuationNeverActs() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.hook("Stop")
        try h.deliver("Stop")
        let s2 = try #require(h.live(), "premise: the Stop scheduled S2")
        try #require(s2.id != first.s1.id, "premise: S2 replaced S1")
        h.workspace.runScheduledAutoDeliver(paneID: h.bert.id, scheduleID: first.s1.id)
        #expect(try h.bytes().isEmpty)
        #expect(h.live()?.id == s2.id)
        #expect(h.live()?.retryAttempt == 0)
    }

    // MARK: - R65, R66, R67

    /// **Row R65.** Quit during the retry sleep: every schedule is
    /// invalidated, the held S1 is released, its continuation is called by
    /// id, and a fresh scheduler request is made; nothing is written and no
    /// schedule ever reappears.
    ///
    /// Production edit that makes this fail: drop the quitting guard from
    /// the scheduler or the continuation; skip invalidation at quit.
    @Test func quitDuringTheRetrySleepActsOnNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        let port = try h.fixture.port(h.bert)
        h.workspace.terminateAllForApplicationQuit()
        #expect(h.workspace.scheduledAutoDelivers.isEmpty)
        let before = port.sentData.flatMap { $0 }
        await h.release(first.e1, of: first.s1)
        #expect(h.workspace.scheduledAutoDelivers.isEmpty)
        h.workspace.runScheduledAutoDeliver(paneID: h.bert.id, scheduleID: first.s1.id)
        #expect(h.workspace.scheduledAutoDelivers.isEmpty)
        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id)
        #expect(h.workspace.scheduledAutoDelivers.isEmpty)
        #expect(port.sentData.flatMap { $0 } == before)
    }

    /// **Row R66.** A retry that succeeds writes once: after S1 delivers the
    /// nudge (R53's path), running the scheduled continuation again writes
    /// nothing more.
    ///
    /// Production edit that makes this fail: schedule a retry after a
    /// successful write.
    @Test func aRetryThatDeliversWritesOnce() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        let s0 = try #require(h.live(), "premise: the send scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        try h.fixture.raiseIdleNeedsYou(h.bert)
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "the needs-you refusal scheduled a re-evaluation")
        let e1 = try await h.wakeEntry(s1)
        h.workspace.selectPane(id: h.bert.id)
        await h.release(e1, of: s1)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the retry delivered")
        #expect(h.live() == nil)
        h.workspace.performScheduledAutoDeliverForTesting(paneID: h.bert.id)
        #expect(try h.bytes() == P.nudgeBytes)
    }

    /// **Row R67.** A retry with nothing waiting: the human prompt's
    /// `/deliver` offers the message during the retry sleep, the turn ends,
    /// and S1's continuation writes nothing and schedules nothing.
    ///
    /// Production edit that makes this fail: retry before the waiting-count
    /// check; skip the authority re-read.
    @Test func aRetryWithNothingWaitingStops() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        let answer = try h.deliver("UserPromptSubmit")
        try #require(answer.offered == [first.message], "premise: the prompt offered the waiting message")
        h.hook("Stop")
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes().isEmpty)
        #expect(h.live() == nil)
    }

    // MARK: - R96

    /// The R96 setup: a nudge released and its CR written with the stamp
    /// aged past the 30 s window (the release is made at `stampAt`, 40 s
    /// before the harness clock), no `UserPromptSubmit` so the stamp stays,
    /// the toggle on (S0 held), and the masking block raised: needs-you
    /// (arm "needsYou") or a Return keystroke 3 s before the harness clock
    /// (arm "quiet", 7 s of the 10 s quiet period left). At the retry decision
    /// the stamp is therefore more than 30 s old (40 s, or 43 s in the quiet
    /// arm), so `isNudgePending` reads false and only the stamp's existence
    /// is left to refuse the retry.
    private func agedNudgeUnderAMask(_ h: Harness, arm: String) async throws -> (s0: Schedule, e0: Entry, expected: [UInt8]) {
        _ = try h.queue()
        let stampAt = h.clock.now.addingTimeInterval(-40)
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: stampAt) == .released, "premise: the release wrote the nudge")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes + [0x0d], "premise: the CR followed")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let s0 = try #require(h.live(), "premise: toggle-on scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        var expected = P.nudgeBytes + [0x0d]
        if arm == "needsYou" {
            try h.fixture.raiseIdleNeedsYou(h.bert)
            try #require(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.needsYou), "premise: needs-you is the reported block (the aged stamp no longer reads as nudgePending)")
        } else {
            let k = try h.press([0x0d])
            h.clock.now = k.addingTimeInterval(3)
            expected += [0x0d]
        }
        try #require(h.workspace.nudgePendingSince[h.bert.id]?.at == stampAt, "premise: the stamp is still outstanding, written at stampAt")
        try #require(h.clock.now.timeIntervalSince(stampAt) > 30, "premise: the stamp is older than the 30 s window at the decision")
        return (s0, e0, expected)
    }

    /// **Row R96, SP10.** An outstanding nudge (released, CR written, its
    /// `UserPromptSubmit` never processed, so the stamp stays) suppresses a
    /// retry under a masking block at ANY age: the stamp is over 30 s old at
    /// the decision (see `agedNudgeUnderAMask`), under needs-you (arm 1) or
    /// the quiet period (arm 2). The decision runs when e0 is released, and
    /// no schedule exists immediately after it; only the one nudge and CR
    /// (plus the arm's Return) were written. Positive control:
    /// `theSameAgedDecisionRetriesWithoutTheStamp` runs the identical setup
    /// with the stamp cleared and schedules.
    ///
    /// Production edit that makes this fail: expire the SP10 check with the
    /// 30 s marker, i.e. in `deferClaudePeerWake` replace the stamp-existence
    /// condition `if let stamp = nudgePendingSince[paneID], stamp.generation
    /// == session.generation {` with `if isNudgePending(paneID, at:
    /// automaticWakeNow(.peerMessages), generation: session.generation) {`
    /// (mutation P24): both arms leave a live schedule, so `h.live() == nil`
    /// reads a Schedule. Also fails if SP10 is applied only when the reported
    /// block is `nudgePending`.
    @Test(arguments: ["needsYou", "quiet"])
    func anOutstandingNudgeSuppressesRetryUnderAMaskingBlock(arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let (s0, e0, expected) = try await agedNudgeUnderAMask(h, arm: arm)
        await h.release(e0, of: s0)
        #expect(h.live() == nil)
        #expect(h.wakeSleeps == [.seconds(2)], "only S0's own sleep was ever requested")
        #expect(try h.bytes() == expected)
    }

    /// **Positive control for R96.** The identical aged setup with the stamp
    /// cleared just before the decision does schedule a re-evaluation: after
    /// needs-you (arm 1) S1 at attempt 1 sleeping the first table delay, 5 s;
    /// after the quiet refusal (arm 2) S1 at attempt 1 sleeping the 7 s
    /// remainder (10 s quiet period - 3 s). This proves the block alone is
    /// retryable and the stamp is the only thing R96 asserts away.
    ///
    /// Production edit that makes this fail: make `needsYou` or the quiet
    /// refusal not retryable (`isRetryable(.needsYou)` false, or the
    /// quiet path's `transient` false): no S1 and the `#require` halts.
    @Test(arguments: ["needsYou", "quiet"])
    func theSameAgedDecisionRetriesWithoutTheStamp(arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let (s0, e0, expected) = try await agedNudgeUnderAMask(h, arm: arm)
        h.workspace.nudgePendingSince[h.bert.id] = nil
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "without the stamp the masked refusal schedules a re-evaluation")
        #expect(s1.id != s0.id)
        #expect(s1.retryAttempt == 1)
        let e1 = try await h.wakeEntry(s1)
        #expect(Self.near(e1.request.duration, arm == "needsYou" ? 5 : 7))
        #expect(try h.bytes() == expected)
    }

    // MARK: - R97

    /// **Row R97, Codex finding 4 regression.** An automatic nudge and its
    /// CR are written, the `UserPromptSubmit` is lost, a short turn runs on
    /// the attention route, and 5 s later a new `/deliver` `Stop` (S1,
    /// attempt 0) finds the 30 s marker: no retry; the nudge and CR were
    /// written exactly once. Characterisation test: `.nudgePending` is
    /// refused twice over, by `PeerAutoDeliverRetry.isRetryable` and by the
    /// SP10 outstanding-nudge check, so no single edit turns it red (R96
    /// owns SP10 at any age).
    ///
    /// Production edit pair that makes this fail: `isRetryable(.nudgePending)`
    /// true AND the SP10 stamp clause removed from `deferClaudePeerWake`
    /// (a retry then schedules and could type a second nudge).
    @Test func aLostSubmitAndAShortTurnDoNotRetryIntoASecondNudge() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        try h.deliver("Stop")
        let s0 = try #require(h.live(), "premise: the Stop scheduled S0")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the nudge was written")
        let pending = try #require(h.workspace.pendingReleaseReturns[h.bert.id], "premise: the CR is pending")
        let entered = await h.sleeper.entered(after: 0, task: pending.task, timerID: pending.id, purpose: .returnKey)
        let crEntry = try #require(entered, "premise: the CR Task entered the held sleeper")
        h.sleeper.release(crEntry)
        await pending.task.value
        try #require(try h.bytes() == P.nudgeBytes + [0x0d], "premise: the CR was written")
        try #require(h.workspace.nudgePendingSince[h.bert.id] != nil, "premise: no UserPromptSubmit cleared the stamp")
        h.hook("UserPromptSubmit", "p2")
        h.hook("Stop", "p2")
        h.clock.now = h.clock.now.addingTimeInterval(5)
        try h.deliver("Stop")
        let s1 = try #require(h.live(), "premise: the new Stop scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        await h.release(e1, of: s1)
        #expect(h.live() == nil)
        #expect(try h.bytes() == P.nudgeBytes + [0x0d])
    }

    // MARK: - R107

    /// **Row R107, SP13.** A peer retry request never replaces an existing
    /// schedule: with a send-made schedule S (attempt 0) live, a request at
    /// attempt 3 leaves S, and so does the same request with
    /// `replacingPending: true`.
    ///
    /// Production edit that makes this fail: honour `replacingPending` on a
    /// peer request (the second call replaces S); store a peer attempt on
    /// an existing schedule.
    @Test func aPeerRetryRequestNeverReplacesAnExistingSchedule() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        let s = try #require(h.live(), "premise: the send scheduled S")
        #expect(s.retryAttempt == 0, "a trigger's own schedule is attempt 0")
        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id, peerRetryAttempt: 3)
        #expect(h.live()?.id == s.id)
        #expect(h.live()?.retryAttempt == s.retryAttempt)
        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id, replacingPending: true, peerRetryAttempt: 3)
        #expect(h.live()?.id == s.id)
        #expect(h.live()?.retryAttempt == s.retryAttempt)
        #expect(!s.task.isCancelled)
    }

    // MARK: - R111, R112, R113, R114

    /// **Row R111, Codex finding 11.** Close during the retry sleep: the
    /// pane is closed, the held S1 is released, and its continuation is
    /// called by id; the port gains no bytes and no schedule exists.
    ///
    /// Production edit that makes this fail: skip invalidation on close and
    /// look the runtime up through a closing pane in the continuation.
    @Test func closeDuringTheRetrySleepActsOnNothing() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        let port = try h.fixture.port(h.bert)
        h.workspace.closePane(id: h.bert.id)
        let before = port.sentData.flatMap { $0 }
        await h.release(first.e1, of: first.s1)
        h.workspace.runScheduledAutoDeliver(paneID: h.bert.id, scheduleID: first.s1.id)
        #expect(port.sentData.flatMap { $0 } == before)
        #expect(h.live() == nil)
    }

    /// **Row R112.** The messaging channel changes during the retry sleep
    /// (the listener stops): the turn ends and S1 is released, but the gate
    /// is closed on the channel; nothing is written or rescheduled.
    /// Positive: R46 shows the same release on a live channel delivers.
    ///
    /// Production edit that makes this fail: retry a channel block; write
    /// without re-reading `portIsCurrent` after the sleep.
    @Test func aChannelChangeDuringTheRetrySleepStopsIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.hook("Stop")
        h.workspace.attention.stop()
        if case .open = h.workspace.peerReleaseGate(paneID: h.bert.id) {
            Issue.record("premise: the stopped listener closes the gate")
        }
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes().isEmpty)
        #expect(h.live() == nil)
    }

    /// **Row R113.** A draft typed during the retry sleep: the turn ends, a
    /// letter is typed, the quiet period passes, and S1's continuation
    /// writes nothing over it and leaves no schedule.
    ///
    /// Production edit that makes this fail: retry `possibleDraft`; skip
    /// the full gate after the sleep.
    @Test func aDraftTypedDuringTheRetrySleepStopsIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.hook("Stop")
        let k = try h.press([0x61])
        h.clock.now = k.addingTimeInterval(11)
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes() == [0x61])
        #expect(h.live() == nil)
    }

    /// **Row R114.** Authority revoked during the retry sleep (the human
    /// dismisses the only waiting message): S1's continuation writes nothing
    /// and leaves no schedule.
    ///
    /// Production edit that makes this fail: retry before the authority
    /// re-read; cache the authority at schedule time.
    @Test func dismissingTheMessageDuringTheRetrySleepStopsIt() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let first = try await h.toFirstRetry()
        h.hook("Stop")
        h.workspace.dismissPeerMessage(first.message)
        try #require(h.workspace.messages.record(first.message)?.state == .dismissed, "premise: the message was dismissed")
        await h.release(first.e1, of: first.s1)
        #expect(try h.bytes().isEmpty)
        #expect(h.live() == nil)
    }

    // MARK: - R115

    /// **Row R115, the range rule for the counter.** Held working with a
    /// message waiting and the toggle on (set through the center, which
    /// schedules nothing). Positive control: a peer request at attempt 4
    /// stores 4, and its refusal schedules attempt 5 with the 120 s table
    /// delay; that refusal ends the chain. Then requests at `Int.max` and
    /// `-1`: each is stored, its refusal neither traps nor schedules. Zero
    /// bytes throughout. No arithmetic is done on any attempt here.
    ///
    /// Production edit that makes this fail: compute the successor as
    /// `attempt + 1` before the bounds check (`Int.max` traps the host);
    /// index the table with a negative attempt; ignore `peerRetryAttempt`
    /// (the stored attempts are wrong).
    @Test func outOfRangeAttemptsNeitherTrapNorRetry() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        _ = try h.queue()
        h.workspace.messages.setAutoDeliverWhenIdle(paneID: h.bert.id, true)
        try #require(h.workspace.autoDeliverPeerMessages(paneID: h.bert.id), "premise: the toggle is on")
        try #require(h.live() == nil, "premise: nothing is scheduled")
        h.hook("UserPromptSubmit")
        try #require(h.bert.attention == .working, "premise: held working")

        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id, peerRetryAttempt: 4)
        let fourth = try #require(h.live(), "a peer request with no schedule creates one")
        #expect(fourth.retryAttempt == 4)
        let fourthEntry = try await h.wakeEntry(fourth)
        await h.release(fourthEntry, of: fourth)
        let fifth = try #require(h.live(), "positive: attempt 4's refusal schedules attempt 5")
        #expect(fifth.retryAttempt == 5)
        let fifthEntry = try await h.wakeEntry(fifth)
        #expect(fifthEntry.request.duration == .seconds(120))
        await h.release(fifthEntry, of: fifth)
        #expect(h.live() == nil, "attempt 5 is the last")

        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id, peerRetryAttempt: Int.max)
        let maxed = try #require(h.live(), "premise: the Int.max request created a schedule")
        #expect(maxed.retryAttempt == Int.max)
        let maxedEntry = try await h.wakeEntry(maxed)
        await h.release(maxedEntry, of: maxed)
        #expect(h.live() == nil)

        h.workspace.scheduleAutoDeliverIfNeeded(paneID: h.bert.id, peerRetryAttempt: -1)
        let negative = try #require(h.live(), "premise: the -1 request created a schedule")
        #expect(negative.retryAttempt == -1)
        let negativeEntry = try await h.wakeEntry(negative)
        await h.release(negativeEntry, of: negative)
        #expect(h.live() == nil)
        #expect(try h.bytes().isEmpty)
    }
}
