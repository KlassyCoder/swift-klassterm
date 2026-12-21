import Foundation
import Testing
@testable import KlassTerm

/// The Claude peer retry stays isolated: scheduled-prompt and Codex wakes
/// keep their own quiet handling (unclamped), a peer-only scheduler request
/// never creates a scheduled-prompt wake, and removing schedule consent
/// hands a displaced peer wake back.
///
/// `PromptScheduleFixture` owns one clock installed as both
/// `workspace.attention.now` and `workspace.promptScheduleNowForTesting`,
/// and a `HeldPromptScheduleSleeper`; every timer and wake is a real Task
/// whose ACTUAL sleep request (duration, `timerID`, purpose) is read off the
/// sleeper. Every await on a held sleep is bounded by the owning Task's
/// completion. Literals: the quiet period is 10 s; the first wake is 2 s.
@MainActor
@Suite("Auto-deliver retry isolation: scheduled, Codex, and the hand-back")
struct AutoDeliverRetryIsolationTests {
    private typealias F = PromptScheduleFixture
    private typealias Schedule = PaneWorkspace.PeerAutoDeliverSchedule
    private typealias Entry = HeldPromptScheduleSleeper.Entry

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func near(_ duration: Duration, _ expected: Double) -> Bool {
        abs(seconds(duration) - expected) < 0.01
    }

    private func live(_ fixture: F) -> Schedule? {
        fixture.workspace.scheduledAutoDelivers[fixture.session.id]
    }

    private func wakeEntry(_ fixture: F, _ schedule: Schedule) async throws -> Entry {
        let entered = await fixture.sleeper.entered(after: 0, task: schedule.task, timerID: schedule.id, purpose: .wake)
        let entry = try #require(entered, "the wake's real Task entered the held sleeper")
        try #require(entry.request.timerID == schedule.id && entry.request.purpose == .wake, "the entry is this wake's")
        return entry
    }

    // MARK: - R47

    /// **Row R47, Codex finding 9, split clocks.** A due scheduled-prompt
    /// wake on a Claude pane meets a letter typed after it. Arm 1: the wake
    /// clock reads `k + 3`, so the replacement sleeps 10 - 3 = 7 s. Arm 2:
    /// it reads `k - 100`, so the remainder is 10 + 100 = 110 s and is NOT
    /// clamped (the 10 s clamp is Claude peer-only). The replacement keeps
    /// the same `.scheduledPrompt` reason; only the letter is written. Green
    /// before implementation by design (the scheduled path is unchanged).
    ///
    /// The fixture clock starts 300 s behind real time so the consent's start
    /// (clock + 60) precedes the real keystroke instant and both arms stay
    /// inside the occurrence's 600 s expiry.
    ///
    /// Production edit that makes this fail: move the clamp into
    /// `autoDeliverQuietTimeRemaining` (arm 2 reads 10 s); route scheduled
    /// quiet refusals through the Claude peer helper.
    @Test(arguments: [(3.0, 7.0), (-100.0, 110.0)])
    func aScheduledQuietDelayIsUnchanged(offset: Double, expected: Double) async throws {
        let fixture = try await F.make(cli: .claude)
        defer { fixture.stop() }
        fixture.clock.now = Date().addingTimeInterval(-300)
        let schedule = try fixture.arm()
        let id = try await fixture.due()
        let reason = PeerWakeReason.scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision)
        let wake = try #require(live(fixture), "premise: the due occurrence scheduled a wake")
        try #require(wake.wakeReason == reason, "premise: the wake is the scheduled occurrence's")
        let entry = try await wakeEntry(fixture, wake)
        fixture.session.sendFromKeyboard([0x61])
        let k = try #require(fixture.session.lastKeystrokeAt, "premise: the letter was stamped")
        fixture.clock.now = k.addingTimeInterval(offset)
        try #require(fixture.workspace.messages.wakeIsAuthorized(reason, paneID: fixture.session.id, at: fixture.clock.now), "premise: the occurrence is authorized at the wake clock")
        fixture.sleeper.release(entry)
        await wake.task.value
        let replacement = try #require(live(fixture), "the scheduled quiet refusal rescheduled")
        #expect(replacement.id != wake.id)
        #expect(replacement.wakeReason == reason)
        let next = try await wakeEntry(fixture, replacement)
        #expect(Self.near(next.request.duration, expected), "10 s quiet period minus the clock offset, unclamped")
        #expect(try fixture.base.bytes(fixture.session) == [0x61])
    }

    // MARK: - R64

    /// **Row R64, Codex unchanged.** A Codex peer wake with auto-deliver on.
    /// Arm 1: a letter, the wake clock at `k + 3`, so the replacement sleeps
    /// 7 s. Arm 2: the clock at `k - 100`, so 110 s, unclamped. Arm 3: a
    /// `.working` refusal leaves no schedule and makes no native call. Green
    /// before implementation by design. The turn is stamped on the fixture
    /// clock (1,000 s ahead of real time), because the wake reads attention
    /// at that clock and a real-time stamp would be past the 900 s working
    /// staleness there. The runner never holds, so a wrongly opened gate
    /// fails on `runner.requests` instead of hanging.
    ///
    /// Production edit that makes this fail: drop the `cli == .claude`
    /// check in the retry helper (arm 3 leaves a schedule); clamp the shared
    /// quiet remainder (arm 2 reads 10 s).
    @Test(arguments: ["quietAhead", "quietBehind", "working"])
    func codexPeerWakeHandlingIsUnchanged(arm: String) async throws {
        let fixture = try await F.make(cli: .codex)
        defer { fixture.stop() }
        let session = fixture.session
        // Never hold a native dispatch: if the gate wrongly opens, the runner
        // returns at once and `runner.requests` records it, instead of the
        // awaited flight blocking forever on a held runner.
        fixture.runner.holdFirst = false
        fixture.workspace.setAutoDeliverPeerMessages(paneID: session.id, enabled: true)
        try #require(fixture.workspace.autoDeliverPeerMessages(paneID: session.id), "premise: peer auto-deliver is on")
        if arm == "working" {
            // Stamped on the fixture clock, which runs 1,000 s ahead of real
            // time: a real-time stamp would read stale (900 s) at the wake.
            session.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "native-turn"), at: fixture.clock.now)
            try #require(session.attention(at: fixture.clock.now) == .working, "premise: the Codex turn is running at the wake clock")
        }
        _ = try fixture.base.queue(from: fixture.base.alice, to: session, body: "codex peer")
        let wake = try #require(live(fixture), "premise: the send scheduled a peer wake")
        try #require(wake.wakeReason == .peerMessages, "premise: a peer wake")
        let entry = try await wakeEntry(fixture, wake)
        var expectedBytes: [UInt8] = []
        if arm != "working" {
            session.sendFromKeyboard([0x61])
            expectedBytes = [0x61]
            let k = try #require(session.lastKeystrokeAt, "premise: the letter was stamped")
            fixture.clock.now = k.addingTimeInterval(arm == "quietAhead" ? 3 : -100)
        } else {
            try #require(session.attention(at: fixture.clock.now) == .working, "premise: still working at the wake clock")
            try #require(fixture.workspace.peerReleaseGate(paneID: session.id) == .closed(.working), "premise: working is the block")
        }
        fixture.sleeper.release(entry)
        await wake.task.value
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: session.id)
        if arm == "working" {
            #expect(live(fixture) == nil)
        } else {
            let replacement = try #require(live(fixture), "the Codex quiet refusal rescheduled")
            #expect(replacement.id != wake.id)
            #expect(replacement.wakeReason == .peerMessages)
            let next = try await wakeEntry(fixture, replacement)
            #expect(Self.near(next.request.duration, arm == "quietAhead" ? 7 : 110), "10 s quiet period minus the clock offset, unclamped")
        }
        #expect(fixture.runner.requests.isEmpty)
        #expect(try fixture.base.bytes(session) == expectedBytes)
    }

    // MARK: - R98, R99

    /// R98's setup: peer auto-deliver on, a peer message queued (P0, a
    /// `.peerMessages` wake), then a scheduled occurrence armed and due.
    private func displacePeerWake(_ fixture: F, record: PromptScheduleRecord? = nil) async throws -> (schedule: PromptScheduleRecord, p0: Schedule, scheduled: Schedule) {
        let session = fixture.session
        fixture.workspace.setAutoDeliverPeerMessages(paneID: session.id, enabled: true)
        _ = try fixture.base.queue(from: fixture.base.alice, to: session, body: "displaced")
        let p0 = try #require(live(fixture), "premise: the send scheduled P0")
        try #require(p0.wakeReason == .peerMessages, "premise: P0 is a peer wake")
        let schedule = try fixture.arm(record)
        _ = try await fixture.due()
        let scheduled = try #require(live(fixture), "premise: a wake exists after the occurrence is due")
        return (schedule, p0, scheduled)
    }

    /// **Row R98, premise.** A due scheduled occurrence displaces a pending
    /// peer wake: the live wake has the `.scheduledPrompt` reason and a new
    /// id, and P0's Task is cancelled. Characterisation of existing priority
    /// (green before implementation by design); R99 builds on it.
    ///
    /// Production edit that makes this fail: let a pending peer wake block a
    /// scheduled occurrence (same id kept).
    @Test func aScheduledOccurrenceDisplacesAPendingPeerWake() async throws {
        let fixture = try await F.make(cli: .claude)
        defer { fixture.stop() }
        let setup = try await displacePeerWake(fixture)
        if case .scheduledPrompt = setup.scheduled.wakeReason {} else {
            Issue.record("the live wake has the scheduled-prompt reason")
        }
        #expect(setup.scheduled.id != setup.p0.id)
        #expect(setup.p0.task.isCancelled)
    }

    /// **Row R99, SP14.** Cancelling the consent removes the scheduled wake
    /// that displaced peer delivery; with a peer message still waiting, a
    /// fresh `.peerMessages` wake is handed back at attempt 0, and its real
    /// Task sleeps 2 s under its own `timerID`.
    ///
    /// Production edit that makes this fail: omit the hand-back after the
    /// scoped invalidation (no wake); do the hand-back inside
    /// `invalidatePromptScheduleDelivery` before the occurrence is dismissed
    /// (the recomputed reason is the stale occurrence).
    @Test func cancellingConsentHandsBackAPeerWake() async throws {
        let fixture = try await F.make(cli: .claude)
        defer { fixture.stop() }
        let setup = try await displacePeerWake(fixture)
        if case .scheduledPrompt = setup.scheduled.wakeReason {} else {
            Issue.record("premise: the scheduled occurrence displaced P0")
        }
        try fixture.cancel(setup.schedule)
        #expect(setup.scheduled.task.isCancelled, "positive: the scheduled wake was removed")
        #expect(live(fixture)?.wakeReason == .peerMessages)
        let handed = try #require(live(fixture), "a peer wake was handed back")
        #expect(handed.id != setup.scheduled.id && handed.id != setup.p0.id)
        #expect(handed.retryAttempt == 0)
        let entry = try await wakeEntry(fixture, handed)
        #expect(entry.request.duration == .seconds(2))
        #expect(entry.request.timerID == handed.id)
    }

    // MARK: - R100

    /// **Row R100, SP13.** With the scheduled occurrence still queued (and
    /// a peer message waiting, peer auto-deliver on), the scoped
    /// invalidation removes the scheduled wake and reports it; a peer-only
    /// request at attempt 0 then creates nothing (the recomputed reason is
    /// the occurrence, not `.peerMessages`). Control: an ordinary request
    /// creates the `.scheduledPrompt` wake. A second invalidation with
    /// nothing to remove reports `false`.
    ///
    /// Production edit that makes this fail: ignore the reason on a peer
    /// request (a scheduled wake is created through the peer path); never
    /// report a removal (the hand-back never runs).
    @Test func aPeerOnlyRequestNeverCreatesAScheduledWake() async throws {
        let fixture = try await F.make(cli: .claude)
        defer { fixture.stop() }
        let setup = try await displacePeerWake(fixture)
        let session = fixture.session
        guard case .scheduledPrompt = setup.scheduled.wakeReason else {
            Issue.record("premise: the occurrence owns the wake")
            return
        }
        let removed = fixture.workspace.invalidatePromptScheduleDelivery(paneID: session.id, scheduledOnly: true)
        #expect(removed)
        try #require(live(fixture) == nil, "premise: the scheduled wake was removed")
        try #require(fixture.workspace.messages.automaticWakeReason(paneID: session.id, at: fixture.clock.now) == setup.scheduled.wakeReason, "premise: the occurrence is still queued and authorized")
        #expect(!fixture.workspace.invalidatePromptScheduleDelivery(paneID: session.id, scheduledOnly: true), "nothing left to remove")
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: session.id, peerRetryAttempt: 0)
        #expect(live(fixture) == nil)
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: session.id)
        let control = try #require(live(fixture), "control: an ordinary request schedules")
        #expect(control.wakeReason == setup.scheduled.wakeReason)
    }

    // MARK: - R99b, R99c

    /// **Row R99b, SP14, the schedule-expiry hand-back site.** A prompt
    /// schedule reaches its exclusive end (`endAt` = fixture clock + 90 s,
    /// start + 30 s) after its due occurrence displaced a pending peer wake.
    /// The timer's held sleep is released with the clock at `endAt`; the
    /// timer's reconcile finds the schedule ended, drops the timer, expires
    /// the occurrence and hands delivery back: the scheduled wake is
    /// cancelled and a fresh `.peerMessages` wake exists at attempt 0, a new
    /// id, whose real Task sleeps 2 s under its own `timerID`.
    ///
    /// Production edit that makes this fail: in `refreshPromptScheduleTimer`'s
    /// expiry branch replace `if removed { scheduleAutoDeliverIfNeeded(paneID:
    /// paneID, peerRetryAttempt: 0) }` with `_ = removed` (mutation P67; no
    /// wake, `#require` on the live wake halts) or with `peerRetryAttempt: 5`
    /// (mutation B42; the handed-back wake reads `retryAttempt` 5, not 0).
    @Test func aScheduleReachingItsEndHandsBackAPeerWake() async throws {
        let fixture = try await F.make(cli: .claude)
        defer { fixture.stop() }
        let end = fixture.clock.now.addingTimeInterval(90)
        let setup = try await displacePeerWake(fixture, record: fixture.record(end: end))
        guard case .scheduledPrompt = setup.scheduled.wakeReason else {
            Issue.record("premise: the occurrence owns the wake")
            return
        }
        let timer = try fixture.timer()
        let timerSleep = await fixture.sleeper.entered(after: 0, task: timer.task, timerID: timer.id, purpose: .timer)
        let timerEntry = try #require(timerSleep, "premise: the schedule's timer holds a sleep")
        fixture.clock.now = end
        // Bound on the await below: an ended schedule makes the released
        // timer cancel itself, so its Task completes; an active one would
        // re-enter the held sleeper and never finish.
        guard case .ended = fixture.workspace.messages.promptScheduleStatus(paneID: fixture.session.id, at: end) else {
            Issue.record("premise: the schedule is ended at its exclusive end")
            return
        }
        fixture.sleeper.release(timerEntry)
        await timer.task.value
        #expect(setup.scheduled.task.isCancelled, "positive: the scheduled wake was removed when the schedule ended")
        let handed = try #require(live(fixture), "a peer wake was handed back")
        #expect(handed.wakeReason == .peerMessages)
        #expect(handed.id != setup.scheduled.id && handed.id != setup.p0.id)
        #expect(handed.retryAttempt == 0)
        let entry = try await wakeEntry(fixture, handed)
        #expect(entry.request.duration == .seconds(2))
        #expect(entry.request.timerID == handed.id)
    }
}

/// R99c: the weekly-usage remove hand-back site (SP14), on the real SQLite
/// pipeline fixture. Literals: the first wake is 2 s.
@MainActor
@Suite("Auto-deliver retry isolation: weekly usage prompt removal hand-back")
struct AutoDeliverRetryWeeklyRemovalTests {
    private typealias F = WeeklyUsagePipelineFixture

    /// **Row R99c, SP14, the weekly-remove hand-back site.** A weekly usage
    /// prompt occurrence (admitted at 95 % used against the 5 % threshold)
    /// displaced a pending peer wake; peer auto-deliver is turned ON through
    /// the workspace setter (the weekly fixture defaults it off, and the
    /// fixture premise says so). Removing the weekly prompt removes the
    /// scheduled wake and hands delivery back: a fresh `.peerMessages` wake
    /// at attempt 0, a new id, whose real Task sleeps 2 s under its own
    /// `timerID`, read off the held sleeper's actual request.
    ///
    /// Production edit that makes this fail: in `removeWeeklyUsagePrompt`
    /// replace the `if invalidatePromptScheduleDelivery(paneID: ..., consentID:
    /// ...) { scheduleAutoDeliverIfNeeded(paneID: ..., peerRetryAttempt: 0) }`
    /// block with `_ = invalidatePromptScheduleDelivery(...)` (mutation P44;
    /// no wake, the `#require` on the live wake halts), or pass
    /// `peerRetryAttempt: 5` (the wake reads `retryAttempt` 5).
    @Test func removingAWeeklyPromptHandsBackAPeerWake() async throws {
        let f = try await F.make(cli: .claude)
        defer { f.stop() }
        let id = f.session.id
        try #require(!f.workspace.messages.autoDeliverMayNudge(paneID: id), "premise: the weekly fixture starts with peer auto-deliver off")
        f.workspace.setAutoDeliverPeerMessages(paneID: id, enabled: true)
        try #require(f.workspace.messages.autoDeliverMayNudge(paneID: id), "premise: peer auto-deliver is now on")
        _ = try f.base.queue(from: f.base.alice, to: f.session, body: "displaced by the weekly prompt")
        let p0 = try #require(f.workspace.scheduledAutoDelivers[id], "premise: the send scheduled P0")
        try #require(p0.wakeReason == .peerMessages, "premise: P0 is a peer wake")
        let (saved, _) = try f.arm()
        f.workspace.scheduleAutoDeliverIfNeeded(paneID: id)
        let scheduled = try #require(f.workspace.scheduledAutoDelivers[id], "premise: a wake exists after the occurrence was admitted")
        guard case .scheduledPrompt = scheduled.wakeReason else {
            Issue.record("premise: the weekly occurrence displaced the peer wake")
            return
        }
        try #require(scheduled.id != p0.id, "premise: the occurrence's wake replaced P0")
        try f.remove(saved)
        #expect(scheduled.task.isCancelled, "positive: the scheduled wake was removed")
        let handed = try #require(f.workspace.scheduledAutoDelivers[id], "a peer wake was handed back")
        #expect(handed.wakeReason == .peerMessages)
        #expect(handed.id != scheduled.id && handed.id != p0.id)
        #expect(handed.retryAttempt == 0)
        let entered = await f.sleeper.entered(after: 0, task: handed.task, timerID: handed.id, purpose: .wake)
        let entry = try #require(entered, "the handed-back wake's real Task entered the held sleeper")
        #expect(entry.request.duration == .seconds(2))
        #expect(entry.request.timerID == handed.id)
    }
}
