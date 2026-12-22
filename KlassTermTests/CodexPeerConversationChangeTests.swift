import Foundation
import Testing
@testable import KlassTerm

/// Codex New Thread Adoption, batch C: native Codex delivery after the
/// pane's conversation changes (rows CD1-CD13, CD15, CP5; CD14 is a
/// documented residual with no unit test).
///
/// Harness: `CodexPeerAutoDeliverFixture` (real workspace sends,
/// token-authenticated `/hook` and `/deliver` routes; only the child port
/// and the native runner are replaced) and, for the race rows,
/// `HeldCodexPeerQueueRunner`. The `begin`/`join` helpers are copied from
/// `CodexPeerAutoDeliverLifecycleTests` (they are private there).
///
/// Every adoption is driven through `workspace.attention.route` with the
/// current attempt's token, `cwd` = the pane folder and no `agent_id`, so
/// the main-session predicate passes and the production adoption path in
/// `route` is the only thing that can move the pane to B. The `/deliver`
/// copy of that `SessionStart` is deliberately not sent (plan CD3
/// derivation: a `/deliver` event would add its own scheduling trigger).
///
/// Literals: A is the fixture's thread `55555555-...`, B is
/// `66666666-...` (both synthetic). The nudge window is 30 s
/// (`PeerMessageLimits.nudgePendingWindow`); CD5 advances 10 s (inside
/// it, 10 < 30) and CD5b 31 s (outside it, 31 >= 30).
///
/// Clocks: `peerMessages` wakes, the native gate and the native stamp all
/// read `attention.now`; the scheduler's wake-reason check reads
/// `promptScheduleNowForTesting`. `installClock` points both at one
/// `Clock`, and every stamp a test compares is built from that clock.
/// `peerReleaseGate(paneID:)` reads real `Date()`, so no test asserts it
/// after moving the clock.
///
/// Hang bounds: `begin` waits for the held runner through
/// `StatusLineScriptTests.awaitCondition` (5 s); `join` resumes the held
/// continuation before awaiting the flight; every `defer` finishes the
/// held runner first; the restart wait in CD10 is `awaitCondition` (5 s).
@MainActor
@Suite("Codex New Thread Adoption: native delivery after a conversation change")
struct CodexPeerConversationChangeTests {
    private typealias F = CodexPeerAutoDeliverFixture

    static let b = "66666666-6666-4666-8666-666666666666"

    /// Nonisolated, as the existing fixture clocks are (nested types do
    /// not inherit the suite's actor isolation).
    final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func uuidB() throws -> UUID {
        try #require(UUID(uuidString: Self.b))
    }

    /// One clock for `attention.now` and the prompt-schedule clock.
    private func installClock(_ fixture: F) -> Clock {
        let clock = Clock(Date())
        fixture.workspace.attention.now = { clock.now }
        fixture.workspace.promptScheduleNowForTesting = { clock.now }
        return clock
    }

    /// Cancels every live schedule and return Task, then stops the fixture.
    private func finish(_ fixture: F) {
        for wake in fixture.workspace.scheduledAutoDelivers.values { wake.task.cancel() }
        for pending in fixture.workspace.pendingReleaseReturns.values { pending.task.cancel() }
        fixture.stop()
    }

    /// A main-session `SessionStart` naming `thread`, routed on `/hook`
    /// with the token of spawn `attempt`.
    private func routeStart(_ fixture: F, thread: UUID, source: String, attempt: Int = 1) throws {
        let session = fixture.codex
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: attempt)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: thread,
            cwd: session.identity.folderPath, source: source
        ))
    }

    /// The incident's shape: Codex reports a new thread B (`/clear`).
    private func adopt(_ fixture: F, to thread: UUID, attempt: Int = 1) throws {
        try #require(fixture.codex.claudeSessionID != thread, "premise: B differs from the pane's current conversation")
        try routeStart(fixture, thread: thread, source: "clear", attempt: attempt)
    }

    /// The pane holds B after the routed adoption. `#expect`, not
    /// `#require`, so the outcome assertions after it still run and report.
    private func expectAdopted(_ fixture: F, _ thread: UUID) {
        #expect(fixture.codex.claudeSessionID == thread, "the routed SessionStart must move the pane to the new conversation")
    }

    private func begin(_ fixture: F, held: HeldCodexPeerQueueRunner) async throws -> PeerMessageID {
        fixture.recorder.handler = { await held.run($0) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: real onQueued reserved the initial schedule")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        let entered = await StatusLineScriptTests.awaitCondition { held.enteredRequest != nil }
        try #require(entered, "eligible production continuation must enter the held native runner")
        try #require(fixture.recorder.requests.count == 1)
        try #require(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try #require(!held.returned, "premise: native child has not settled")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id]?.generation == fixture.codex.generation)
        try #require(held.enteredRequest?.threadID == fixture.threadID, "premise: the held flight targets A")
        return id
    }

    private func join(_ fixture: F, held: HeldCodexPeerQueueRunner, outcome: CodexPeerQueueOutcome) async throws {
        held.finish(outcome)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        try #require(held.returned, "production join must await the actual held leaf")
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
    }

    /// A native nudge to A settled `.queued(hasWarnings: true)` at clock
    /// `t0`; the message is still waiting and no schedule remains.
    /// Returns `t0`.
    private func settleQueuedNudgeToA(_ fixture: F, clock: Clock) async throws -> Date {
        fixture.recorder.handler = { _ in .queued(hasWarnings: true) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let t0 = clock.now
        let id = try fixture.queue(at: t0)
        let first = try await fixture.dispatch()
        try #require(first.threadID == fixture.threadID, "premise: the first nudge went to A")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == PeerGenerationStamp(generation: fixture.codex.generation, at: t0),
                     "premise: the settled .queued nudge kept its own stamp, taken from the fixture clock")
        try #require(fixture.scheduleID() == nil, "premise: no schedule survives the settle")
        try #require(fixture.workspace.messages.record(id)?.state == .queued, "premise: queueing never delivers the message")
        return t0
    }

    // MARK: - CD1, CD11: the request follows the adopted conversation

    /// CD1 (the incident). After the pane adopts B, a waiting message's
    /// native request names B. Production edit that makes this fail: drop
    /// the `applyCodexConversationAdoption` call from `AttentionCenter.route`
    /// (or have `codexPeerQueueRequest()` read the launch id instead of the
    /// live `claudeSessionID`): the request names A.
    @Test func cd1AWaitingMessageAfterAdoptionQueuesToTheNewThread() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let b = try uuidB()
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        _ = try fixture.queue()
        let request = try await fixture.dispatch()
        #expect(request.threadID == b)
        #expect(request.paneID == fixture.codex.id)
        #expect(request.generation == fixture.codex.generation)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// CD11. A scheduled-prompt wake after adoption queues to B with its
    /// own `.scheduledPrompt` wake reason. Production edit that makes this
    /// fail: drop the `route` call to `applyCodexConversationAdoption`, or
    /// build the scheduled request from anything but the live
    /// `claudeSessionID`: the request names the fixture's launch thread.
    @Test func cd11AScheduledPromptWakeAfterAdoptionQueuesToTheNewThread() async throws {
        let fixture = try await PromptScheduleFixture.make(cli: .codex)
        defer { fixture.stop() }
        let launch = try #require(UUID(uuidString: "ab333333-3333-4333-8333-333333333333"))
        let b = try uuidB()
        try #require(fixture.session.claudeSessionID == launch, "premise: the fixture discovered its launch thread")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.session.id, attempt: 1)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: b,
            cwd: fixture.session.identity.folderPath, source: "clear"
        ))
        #expect(fixture.session.claudeSessionID == b, "the routed SessionStart must move the pane to the new conversation")
        let schedule = try fixture.arm()
        let id = try await fixture.due()
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        let request = try #require(entered, "eligible scheduled Codex task must enter its native runner")
        #expect(request.threadID == b)
        #expect(request.wakeReason == .scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision))
        fixture.runner.finish(.queued(hasWarnings: false))
        await task.value
    }

    // MARK: - CD2, CD3, CD4, CD15: flights to the abandoned thread

    /// CD2 (race). The flight for A is reserved and its Task has not run
    /// when adoption is routed (no `await` between the two calls). Required:
    /// the runner is never called for A, the settle leaves a recheck
    /// schedule, and its dispatch targets B. Production edits that make
    /// this fail: remove `current.threadID == request.threadID` from
    /// `runCodexPeerQueue` (the runner records A); or keep the old
    /// `finishCodexPeerQueue` guard (`queued || generation changed`), so
    /// the cancelled flight leaves no schedule.
    @Test func cd2AdoptionBeforeTheFlightRunsCancelsItAndRechecksForTheNewThread() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let b = try uuidB()
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: real onQueued reserved the initial schedule")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        try #require(fixture.workspace.codexPeerQueueFlights[fixture.codex.id]?.request.threadID == fixture.threadID,
                     "premise: the reserved flight targets A")
        try #require(fixture.recorder.requests.isEmpty, "premise: the flight's Task has not run yet")
        try adopt(fixture, to: b)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        expectAdopted(fixture, b)
        #expect(fixture.recorder.requests.isEmpty, "a flight built for A must never reach the runner after adoption")
        #expect(fixture.scheduleID() != nil, "the cancelled flight to the abandoned thread must re-enter the scheduler")
        let request = try await fixture.dispatch()
        #expect(request.threadID == b)
    }

    /// CD3 (race). The runner is held mid-call for A; adoption is routed;
    /// the runner returns `.queued(hasWarnings: true)`. Required: the
    /// flight's own stamp is cleared, a schedule exists, and the second
    /// runner call targets B. No `Stop` is sent (it would add its own
    /// trigger). Production edits that make this fail: drop the
    /// stale-thread stamp clear in `finishCodexPeerQueue` (the gate reads
    /// `nudgePending`, the count stays 1); or omit the scheduler call in
    /// `codexConversationDidChange` and the thread-change recheck (no
    /// schedule).
    @Test func cd3AQueuedSettleForTheAbandonedThreadClearsItsStampAndRechecks() async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        let b = try uuidB()
        let id = try await begin(fixture, held: held)
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        try await join(fixture, held: held, outcome: .queued(hasWarnings: true))
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(fixture.scheduleID() != nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CD4 (race). As CD3 with a `.failed` or `.cancelled` settle. Today a
    /// same-generation failure never rechecks (`n12`); here the thread
    /// changed, so the recheck runs and targets B. Production edit that
    /// makes this fail: keep `finishCodexPeerQueue`'s old guard
    /// (`queued || generation changed`) so a thread change is not a reason
    /// to recheck: no schedule.
    @Test(arguments: ["failed", "cancelled"])
    func cd4AFailedSettleForTheAbandonedThreadStillRechecks(outcome: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        let b = try uuidB()
        _ = try await begin(fixture, held: held)
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        try await join(fixture, held: held, outcome: outcome == "failed" ? .failed : .cancelled)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(fixture.scheduleID() != nil, "a thread change must allow the recheck a same-thread failure does not")
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CD15. A flight to A settles after the pane moved to B with NO
    /// trigger recorded during the flight: the session's adoption callback
    /// is cleared (the plan's nil-callback state), so the workspace is not
    /// told and `recheckRequested` stays false. Required: the settle still
    /// clears the flight's stamp and rechecks, because the thread change
    /// itself is the trigger. Production edit that makes this fail: recheck
    /// only when `flight.recheckRequested` (drop the `!threadIsCurrent`
    /// recheck in `finishCodexPeerQueue`): no schedule. CD3 stays green
    /// under that edit, which is why this row exists.
    @Test(arguments: ["queued", "failed"])
    func cd15AThreadChangeAloneTriggersTheRecheck(outcome: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        let b = try uuidB()
        _ = try await begin(fixture, held: held)
        fixture.codex.onCodexConversationAdopted = nil
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        try #require(fixture.workspace.codexPeerQueueFlights[fixture.codex.id]?.recheckRequested == false,
                     "premise: no trigger was recorded during the flight")
        try await join(fixture, held: held, outcome: outcome == "queued" ? .queued(hasWarnings: false) : .failed)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(fixture.scheduleID() != nil, "a settle for a thread that is no longer current must recheck on its own")
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    // MARK: - CD5, CD5b, CD6: stamps at adoption

    /// CD5. A nudge to A settled `.queued` 10 s before adoption (inside the
    /// 30 s window: 10 < 30). Required: adoption clears that stamp, a
    /// schedule exists, and the next dispatch targets B. Production edit
    /// that makes this fail: remove the adoption-time clear in
    /// `codexConversationDidChange` (the gate reads `nudgePending` at
    /// t0 + 10 and the runner is not entered: count stays 1).
    @Test func cd5AdoptionClearsTheStampOfASettledNudgeToTheOldThread() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuidB()
        let t0 = try await settleQueuedNudgeToA(fixture, clock: clock)
        clock.now = t0.addingTimeInterval(10)
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil, "a stamp from a nudge to the abandoned thread must not block the new one")
        #expect(fixture.scheduleID() != nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CD5b. Same, with the stamp 31 s old (outside the window: 31 >= 30).
    /// The stamp no longer blocks; nothing re-triggers on its own (premise),
    /// and adoption's recheck is what dispatches to B. Production edit that
    /// makes this fail: omit the `scheduleAutoDeliverIfNeeded` call in
    /// `codexConversationDidChange`: no schedule.
    @Test func cd5bAnExpiredStampNeedsOnlyTheAdoptionRecheck() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuidB()
        let t0 = try await settleQueuedNudgeToA(fixture, clock: clock)
        clock.now = t0.addingTimeInterval(31)
        try #require(fixture.scheduleID() == nil, "premise: the lapsed window alone schedules nothing")
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.scheduleID() != nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CD6. A human "Deliver now" stamp present at adoption is unchanged.
    /// Shape: a native nudge to A settled `.queued` at t0 (so the workspace
    /// holds a queued-nudge record naming A), then at t0 + 31 the human
    /// release writes its own stamp; then adoption. Production edits that
    /// make this fail: clear `nudgePendingSince` unconditionally at
    /// adoption; or clear it whenever the record names the previous thread
    /// without comparing the record's stamp to the live one.
    @Test func cd6AdoptionLeavesAHumanReleaseStampAlone() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuidB()
        let t0 = try await settleQueuedNudgeToA(fixture, clock: clock)
        let releaseAt = t0.addingTimeInterval(31)
        clock.now = releaseAt
        let result = fixture.workspace.releasePeerMessages(to: fixture.codex.id, inWindow: fixture.base.window, at: releaseAt)
        try #require(result == .released, "premise: the human release went through once the native window lapsed")
        let human = PeerGenerationStamp(generation: fixture.codex.generation, at: releaseAt)
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == human, "premise: the human release wrote its own stamp")
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == human, "adoption must not clear a human release stamp")
    }

    // MARK: - CD7, CD8, CD9, CD10: adoption that must not queue

    /// CD7. Adoption with nothing waiting schedules nothing and calls no
    /// runner. The paired permit is CD5b (waiting work: adoption
    /// schedules). Production edit that makes this fail: have
    /// `codexConversationDidChange` create a schedule or a flight without
    /// going through the scheduler's waiting-count check.
    @Test func cd7AdoptionWithNothingWaitingSchedulesNothing() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let b = try uuidB()
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        try #require((fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] ?? 0) == 0,
                     "premise: nothing waits for the pane")
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.scheduleID() == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.isEmpty)
    }

    /// CD8. Adoption with auto-deliver off queues nothing; turning it on
    /// afterwards (the matching permit) dispatches to B. Production edit
    /// that makes this fail: have `codexConversationDidChange` dispatch
    /// without the scheduler's `autoDeliverMayNudge` check; or, for the
    /// permit, skip adoption (the request names A).
    @Test func cd8AdoptionWithAutoDeliverOffQueuesNothing() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let b = try uuidB()
        try #require(!fixture.workspace.autoDeliverPeerMessages(paneID: fixture.codex.id), "premise: auto-deliver is off")
        _ = try fixture.queue()
        try #require(fixture.scheduleID() == nil, "premise: a send with auto-deliver off schedules nothing")
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.scheduleID() == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.isEmpty)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let request = try await fixture.dispatch()
        #expect(request.threadID == b)
    }

    /// CD9. Adoption while quitting schedules nothing. Same shape as CD5
    /// (a settled nudge to A, the message still waiting, no schedule);
    /// `quitting: false` is the matching permit. The quit flag is set the
    /// way `terminateAllForApplicationQuit()` sets it first, modelling a
    /// hook that reaches `route` during the quit drain. Production edit
    /// that makes this fail: have `codexConversationDidChange` create its
    /// schedule without the scheduler's `codexPeerQueueIsQuitting` guard.
    @Test(arguments: [false, true])
    func cd9AdoptionWhileQuittingSchedulesNothing(quitting: Bool) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuidB()
        _ = try await settleQueuedNudgeToA(fixture, clock: clock)
        if quitting { fixture.workspace.codexPeerQueueIsQuitting = true }
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        if quitting {
            #expect(fixture.scheduleID() == nil)
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
            await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
            #expect(fixture.recorder.requests.count == 1)
        } else {
            #expect(fixture.scheduleID() != nil)
            let request = try await fixture.dispatch(expectedCount: 2)
            #expect(request.threadID == b)
        }
    }

    /// CD10. Adoption creates a recheck; a restart before it runs drops it
    /// through the existing generation guard, so no request carries the old
    /// generation. The new generation resumes B and its own turn
    /// dispatches to B (the permit). Production edit that makes this fail:
    /// skip adoption (the restart resumes A, so the launch argument and the
    /// request's thread name A). Dropping the generation comparison from
    /// `runScheduledAutoDeliver`'s guard (p59) is masked here and survives:
    /// when the old recheck runs, generation 2 has no readiness of its own
    /// (no `Stop` or matching `resume` has reached `/deliver` for it), so
    /// `autoDeliverPromptReady` closes the gate anyway; and a dispatch
    /// builds its request from the live session (`codexPeerQueueRequest()`),
    /// so no request could carry the old generation in any case. The first
    /// half is therefore a characterisation that the old recheck stays
    /// dropped, not a test of that guard.
    @Test func cd10ARestartBeforeTheRecheckDropsIt() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuidB()
        _ = try await settleQueuedNudgeToA(fixture, clock: clock)
        let oldGeneration = fixture.codex.generation
        try adopt(fixture, to: b)
        expectAdopted(fixture, b)
        #expect(fixture.scheduleID() != nil, "adoption with waiting work must leave a recheck schedule")
        let port = try fixture.base.port(fixture.codex)
        fixture.codex.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        let restarted = await StatusLineScriptTests.awaitCondition { port.startedRequests.count == 2 }
        try #require(restarted, "premise: production restart completed its respawn hop")
        try #require(fixture.codex.state == .running)
        try #require(fixture.codex.generation != oldGeneration)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1, "the old generation's recheck must not reach the runner")
        #expect(fixture.recorder.requests.allSatisfy { $0.generation == oldGeneration })
        let launch = try #require(port.startedRequests.last)
        #expect(Array(launch.arguments.suffix(2)) == ["resume", Self.b])
        let current = try #require(fixture.codex.claudeSessionID)
        try routeStart(fixture, thread: current, source: "resume", attempt: 2)
        try fixture.base.deliver("Stop", from: fixture.codex, attempt: 2)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.generation == fixture.codex.generation)
        #expect(request.threadID == b)
    }

    // MARK: - CD12: readiness belongs to the conversation that earned it

    /// CD12. A resume-launched generation is ready from its `resume A`
    /// hook (no `Stop` yet); then the TUI moves to B. Required: readiness
    /// earned by A does not carry to B, so the waiting message reaches no
    /// runner until B's first `Stop`, after which the dispatch targets B.
    /// Production edits that make this fail: make `autoDeliverPromptReady`
    /// accept any `resumedCodexThreadID` (or copy it to B at adoption): a
    /// request goes out before B's `Stop`; or skip adoption: the request
    /// names A.
    @Test func cd12ResumeReadinessForTheOldThreadDoesNotCarryToTheNewOne() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let b = try uuidB()
        let pane = fixture.codex
        let previousGeneration = pane.generation
        let port = try fixture.base.port(pane)
        pane.stop()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(pane.state == .dormant)
        pane.resume()
        try #require(pane.state == .running)
        try #require(pane.generation != previousGeneration)
        try #require(pane.claudeSessionID == fixture.threadID, "premise: the pane resumed A")
        try routeStart(fixture, thread: fixture.threadID, source: "resume", attempt: 2)
        try #require(pane.claudeSessionID == fixture.threadID, "premise: the confirming resume hook kept A")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: pane.id, attempt: 2)
        let deliver = try #require(fixture.workspace.attention.onDeliveryRequest)
        let body = try JSONEncoder().encode([
            "hook_event_name": "SessionStart",
            "session_id": fixture.threadID.uuidString,
            "cwd": pane.identity.folderPath,
            "source": "resume",
        ])
        let answer = deliver(token, HookEvent(hookEventName: "SessionStart", sessionID: fixture.threadID,
                                              cwd: pane.identity.folderPath, source: "resume"), body, Date())
        try #require(answer.body != nil, "premise: the resume hook reached the main-session delivery handler")
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: the resume of A made the generation ready")
        try routeStart(fixture, thread: b, source: "resume", attempt: 2)
        expectAdopted(fixture, b)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: pane.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: pane.id)
        #expect(fixture.recorder.requests.isEmpty, "no request to A or B before B's first Stop")
        try fixture.base.deliver("Stop", from: pane, attempt: 2)
        let request = try await fixture.dispatch()
        #expect(request.threadID == b)
        #expect(request.generation == pane.generation)
    }

    // MARK: - CD13: a current thread's warned success is unchanged

    /// CD13 (characterisation, green by design). `.queued(hasWarnings:
    /// true)` on the pane's CURRENT thread keeps its stamp, creates no
    /// receipt and schedules nothing. Production edit that makes this
    /// fail: clear the stamp on every `.queued` settle, or compute
    /// `threadIsCurrent` as false for a matching thread.
    @Test func cd13AWarnedQueueOnTheCurrentThreadIsUnchanged() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let t0 = clock.now
        fixture.recorder.handler = { _ in .queued(hasWarnings: true) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue(at: t0)
        let request = try await fixture.dispatch()
        #expect(request.threadID == fixture.threadID)
        #expect(fixture.codex.claudeSessionID == fixture.threadID)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == PeerGenerationStamp(generation: fixture.codex.generation, at: t0))
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(fixture.scheduleID() == nil)
        #expect(fixture.recorder.requests.count == 1)
    }

    // MARK: - CP5: an editor opened on the old conversation

    /// CP5. A Codex auto-compaction editor opened on A and applied after
    /// the pane adopted B refuses with `staleTarget` and writes nothing
    /// (no store attempt, no restart). The pane is resume-launched and
    /// unconfirmed, so the adopting source is `clear` (row CA5b). The
    /// matching permit is the fixture's own `requirePermit()`. Production
    /// edits that make this fail: drop `pane.claudeSessionID ==
    /// target.sessionID` from `applyCodexAutoCompaction`; or skip adoption
    /// (apply succeeds and restarts).
    @Test func cp5ACompactionEditorOpenedOnTheOldConversationRefusesAfterAdoption() throws {
        try CodexAutoCompactionWorkspaceFixture.requirePermit()
        let f = try CodexAutoCompactionWorkspaceFixture.make()
        defer { f.finish() }
        let b = try uuidB()
        let a = try #require(f.a.claudeSessionID)
        try #require(a != b, "premise: the stored id differs from B")
        let target = try f.begin()
        try #require(target.sessionID == a, "premise: the editor captured A")
        let token = SpawnToken.mint()
        try #require(f.workspace.attention.register(token: token, paneID: f.a.id))
        defer { f.workspace.attention.retire(token: token) }
        f.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: b,
            cwd: f.a.identity.folderPath, source: "clear"
        ))
        #expect(f.a.claudeSessionID == b, "the routed SessionStart must move the pane to the new conversation")
        let result = f.workspace.applyCodexAutoCompaction(target, tokenLimit: 3000)
        #expect(result == .failure(.staleTarget))
        #expect(f.settings.attempts.isEmpty)
        #expect(f.settings.writes.isEmpty)
        #expect(f.settings.values[f.a.id] == nil)
        #expect(f.port.signals.isEmpty)
    }
}
