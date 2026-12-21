import Foundation
import Testing
@testable import KlassTerm

/// Codex New Thread Adoption, Amendment 1, batch D: the native pickup hold
/// (D7) and its rail notice (D8), rows CH1-CH22 and CH14b.
///
/// Harness: `CodexPeerAutoDeliverFixture` (real workspace sends,
/// token-authenticated `/hook` and `/deliver`; only the child port and the
/// native runner are replaced), `HeldCodexPeerQueueRunner` for the settle
/// races, and `PromptScheduleFixture(cli: .codex)` for the scheduled-prompt
/// row. `begin`/`join` are copied from `CodexPeerAutoDeliverLifecycleTests`.
///
/// "Hold for A": a native nudge to the fixture's thread A settled
/// `.queued` while its own stamp was still the pane's, with no `/deliver`
/// evidence from A since. Every hold here is produced by that production
/// path (`settleToA`); no test writes `codexQueuedNudges` itself.
///
/// "Trigger at t": set the clock to t, send one more peer message at t
/// (the real `onQueued` reserves a schedule), run that schedule and join
/// any flight. A held trigger leaves the runner count unchanged.
///
/// `/deliver` events go through the workspace's own `onDeliveryRequest`
/// with a raw JSON body that the production `HookEvent` decoder turns into
/// the event (`deliverRaw`), so CH19's trailing-junk id is decoded the way
/// the listener decodes it.
///
/// Literals: A `55555555-...` (the fixture's thread), B `66666666-...`,
/// U `77777777-...`, a Start Fresh thread `88888888-...` (all synthetic).
/// The nudge window is 30 s; a trigger at t0 + 31 is outside it
/// (31 >= 30), so the only thing that can still hold the wake is D7. The D8
/// text is written out here from Amendment 1, independent of
/// `PeerMessageText`. CH15's boundary follows
/// `PeerMessageLimits.nudgePendingWindow`, as Amendment 1 directs (the
/// concurrent Worktree Main Session Delivery run may move that bound).
///
/// Clocks: native stamps, `peerMessages` wakes and the native gate read
/// `attention.now`; the scheduler's wake-reason check reads
/// `promptScheduleNowForTesting`. `installClock` points both at one clock
/// whose start is a whole second, so `t0 + 30` minus `t0` is exactly 30 in
/// `Double`. Every `/deliver` passes `acceptedAt: clock.now`. The rail
/// reads real `Date()` (Step 8 and `peerReleaseGate`), so CH15's rail arms
/// place the stamp either at the current second or 60 s before it.
///
/// Log lines are not observable in tests; the one-time refusal `.notice`
/// is pinned through the record's `refusalLogged` flag (CH1, CH2, CH20).
///
/// Hang bounds: `begin` waits through `StatusLineScriptTests
/// .awaitCondition` (5 s); `join` resumes the held runner before awaiting;
/// every `defer` finishes the held runner first; restart waits use
/// `awaitCondition`; every other join awaits a flight whose runner returns
/// immediately.
@MainActor
@Suite("Codex New Thread Adoption: native pickup hold")
struct CodexPeerPickupHoldTests {
    private typealias F = CodexPeerAutoDeliverFixture
    private typealias P = PeerReleaseFixture

    static let a = "55555555-5555-4555-8555-555555555555"
    static let b = "66666666-6666-4666-8666-666666666666"
    static let u = "77777777-7777-4777-8777-777777777777"
    static let freshThread = "88888888-8888-4888-8888-888888888888"
    static let d8 = "Codex has not picked up KlassTerm's delivery prompt for this pane's saved conversation. If you switched conversations inside Codex (for example with /resume), KlassTerm cannot follow the switch: messages stay queued and Needs you is not tracked. Ask the agent to check its messages, or restart the pane to return to the saved conversation."
    static let nudgePendingReason = "A delivery prompt was just sent."

    /// Nonisolated, as the existing fixture clocks are.
    final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func uuid(_ text: String) throws -> UUID {
        try #require(UUID(uuidString: text))
    }

    /// One clock for `attention.now` and the prompt-schedule clock, starting
    /// at the current whole second minus `back` seconds.
    private func installClock(_ fixture: F, back: TimeInterval = 0) -> Clock {
        let start = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down) - back)
        let clock = Clock(start)
        fixture.workspace.attention.now = { clock.now }
        fixture.workspace.promptScheduleNowForTesting = { clock.now }
        return clock
    }

    private func finish(_ fixture: F) {
        for wake in fixture.workspace.scheduledAutoDelivers.values { wake.task.cancel() }
        for pending in fixture.workspace.pendingReleaseReturns.values { pending.task.cancel() }
        fixture.stop()
    }

    /// A native nudge to A settles `.queued(hasWarnings: false)` at `t0`.
    /// Premises: one request to A, its own stamp `(generation, t0)` kept,
    /// no schedule left, the message still waiting.
    private func settleToA(_ fixture: F, clock: Clock) async throws -> (t0: Date, id: PeerMessageID) {
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let t0 = clock.now
        let id = try fixture.queue(at: t0)
        let first = try await fixture.dispatch()
        try #require(first.threadID == fixture.threadID, "premise: the first nudge went to A")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == PeerGenerationStamp(generation: fixture.codex.generation, at: t0),
                     "premise: the settled nudge kept its own stamp, taken from the fixture clock")
        try #require(fixture.scheduleID() == nil, "premise: no schedule survives the settle")
        try #require(fixture.workspace.messages.record(id)?.state == .queued, "premise: queueing never delivers the message")
        return (t0, id)
    }

    /// The hold for A exists (the paired positive for every row that then
    /// asserts a held or lifted wake). `#expect`, so later steps still run.
    private func expectHeldForA(_ fixture: F) {
        #expect(fixture.workspace.codexPickupHold(paneID: fixture.codex.id)?.threadID == fixture.threadID,
                "a native nudge settled .queued with its own stamp must leave a pickup hold for its thread")
    }

    /// One more send at `at`, then run its schedule and join any flight.
    private func trigger(_ fixture: F, clock: Clock, at: Date) async throws {
        clock.now = at
        _ = try fixture.queue("trigger after the settled nudge", at: at)
        _ = try #require(fixture.scheduleID(), "premise: the trigger reserved a schedule")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
    }

    /// A `/deliver` request from the Codex pane's spawn `attempt`, its event
    /// decoded from `fields` by the production `HookEvent` decoder.
    @discardableResult
    private func deliverRaw(_ fixture: F, clock: Clock, _ fields: [String: String], attempt: Int = 1) throws -> DeliveryAnswer {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.codex.id, attempt: attempt)
        let body = try JSONEncoder().encode(fields)
        let event = try JSONDecoder().decode(HookEvent.self, from: body)
        let handler = try #require(fixture.workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        return handler(token, event, body, clock.now)
    }

    /// A main-placement `/deliver` body (pane `cwd`, no `agent_id`).
    private func fields(_ fixture: F, _ name: String, sessionID: String?, extra: [String: String] = [:]) -> [String: String] {
        var result = ["hook_event_name": name, "cwd": fixture.codex.identity.folderPath]
        if let sessionID { result["session_id"] = sessionID }
        for (key, value) in extra { result[key] = value }
        return result
    }

    private func routeStart(_ fixture: F, thread: UUID, source: String, attempt: Int = 1) throws {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.codex.id, attempt: attempt)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: thread,
            cwd: fixture.codex.identity.folderPath, source: source
        ))
    }

    /// `restart()`, the simulated exit, the respawn, then generation 2's
    /// discovery of A and its first `Stop`. Returns the old generation.
    private func restartAndDiscover(_ fixture: F, clock: Clock) async throws -> Int {
        let old = fixture.codex.generation
        let port = try fixture.base.port(fixture.codex)
        fixture.codex.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        let restarted = await StatusLineScriptTests.awaitCondition { port.startedRequests.count == 2 }
        try #require(restarted, "premise: production restart completed its respawn hop")
        try #require(fixture.codex.state == .running && fixture.codex.generation != old)
        try routeStart(fixture, thread: fixture.threadID, source: "resume", attempt: 2)
        try fixture.base.deliver("Stop", from: fixture.codex, attempt: 2, acceptedAt: clock.now)
        return old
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
        return id
    }

    private func join(_ fixture: F, held: HeldCodexPeerQueueRunner, outcome: CodexPeerQueueOutcome) async throws {
        held.finish(outcome)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        try #require(held.returned, "production join must await the actual held leaf")
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
    }

    // MARK: - CH1, CH2, CH20: the hold and its one-time refusal

    /// CH1. Hold for A, no hook from A, a trigger at t0 + 31 (outside the
    /// 30 s window): the runner is not called, the record is kept and marks
    /// its refusal logged. Production edit that makes this fail: remove the
    /// hold check from `runScheduledAutoDeliver`'s `.codex` case (count 2).
    @Test func ch1AHeldWakeIsRefusedAfterTheNudgeWindow() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1, "a held pane must not queue a second native nudge")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == true)
    }

    /// CH2 (the incident: ten rows in ten minutes). Hold for A, then ten
    /// triggers 61 s apart. Expected count 1. Discriminators: old code
    /// queues every time (61 > 30), 1 + 10 = 11; a lift at the 30 s window
    /// also gives 11; a lift at 120 s gives 1 + 5 = 6 (triggers at 122,
    /// 244, 366, 488, 610 s each find the hold expired). Production edits
    /// that make this fail: drop the hold check; or lift the hold by time.
    @Test func ch2TenTriggersOneMinuteApartQueueNothingMore() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        for index in 1...10 {
            try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(61 * Double(index)))
        }
        #expect(fixture.recorder.requests.count == 1)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == true)
    }

    /// CH20. The refusal flag is set by the first refused wake and stays set
    /// (no second log line); after a lift and a new `.queued` settle, the
    /// new record starts unlogged and is marked by its own first refusal.
    /// Production edits that make this fail: never set `refusalLogged`;
    /// or carry it across records (the new record would start `true`).
    @Test func ch20TheRefusalIsLoggedOncePerRecord() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == false, "a fresh record has not logged a refusal")
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == true)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(62))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == true)
        #expect(fixture.recorder.requests.count == 1)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine, acceptedAt: clock.now)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil, "the answering prompt from A lifts the hold")
        let secondAt = t0.addingTimeInterval(93)
        try await trigger(fixture, clock: clock, at: secondAt)
        #expect(fixture.recorder.requests.count == 2)
        let second = fixture.workspace.codexQueuedNudges[fixture.codex.id]
        #expect(second?.stamp == PeerGenerationStamp(generation: fixture.codex.generation, at: secondAt))
        #expect(second?.refusalLogged == false, "a new record starts unlogged")
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(124))
        #expect(fixture.recorder.requests.count == 2)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.refusalLogged == true)
    }

    // MARK: - CH3, CH4, CH4b: evidence from A lifts the hold

    /// CH3. A main-session `/deliver` `UserPromptSubmit` naming A (the
    /// nudge consumed) removes the record; a later trigger queues (count
    /// 2). Production edit that makes this fail: drop the lift from
    /// `handlePeerReleaseSideEffects` (the trigger stays held, count 1).
    @Test func ch3TheAnsweringPromptFromTheThreadLiftsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine, acceptedAt: clock.now)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 2)
    }

    /// CH4. A main-session `/deliver` `Stop` naming A removes the record;
    /// the next wake outside the window queues. Production edit that makes
    /// this fail: lift only on `UserPromptSubmit` (count stays 1).
    @Test func ch4AStopFromTheThreadLiftsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try fixture.base.deliver("Stop", from: fixture.codex, acceptedAt: clock.now)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 2)
    }

    /// CH4b. A main-session `/deliver` `SessionStart source:resume` or
    /// `PostToolUse` naming A removes the record. Production edit that
    /// makes this fail: lift only on `UserPromptSubmit` and `Stop`.
    @Test(arguments: ["SessionStart", "PostToolUse"])
    func ch4bOtherMainSessionEvidenceFromTheThreadLiftsTheHold(event: String) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        let extra = event == "SessionStart" ? ["source": "resume"] : [:]
        try deliverRaw(fixture, clock: clock, fields(fixture, event, sessionID: Self.a, extra: extra))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 2)
    }

    // MARK: - CH5, CH6, CH7, CH18, CH19: events that must not lift it

    /// CH5 (generation-1 shape). A main-session `/deliver` prompt naming
    /// U, which this token's own `/deliver` `SessionStart` introduced (so
    /// `isMainDelivery` accepts it) but which the pane never adopted. The
    /// record stays and the next wake is held. Paired positive: CH3.
    /// Production edit that makes this fail: lift on any main-session
    /// event, without comparing `event.sessionID` to the record's thread.
    @Test func ch5MainSessionEvidenceFromAnotherConversationKeepsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try deliverRaw(fixture, clock: clock, fields(fixture, "SessionStart", sessionID: Self.u, extra: ["source": "startup"]))
        try deliverRaw(fixture, clock: clock, fields(fixture, "UserPromptSubmit", sessionID: Self.u, extra: ["prompt": P.nudgeLine]))
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil, "premise: the prompt naming U was accepted as main-session")
        try #require(fixture.codex.claudeSessionID == fixture.threadID, "premise: /deliver alone never adopts U")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1)
    }

    /// CH6. A non-main `/deliver` prompt naming A (`agent_id` set, or `cwd`
    /// outside the pane folder) keeps the hold. Paired positive: CH3.
    /// Production edit that makes this fail: run the lift before the
    /// `isMainDelivery` guard.
    @Test(arguments: ["agentID", "outsideCwd"])
    func ch6ANonMainEventFromTheThreadKeepsTheHold(shape: String) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        var body = fields(fixture, "UserPromptSubmit", sessionID: Self.a, extra: ["prompt": P.nudgeLine])
        if shape == "agentID" { body["agent_id"] = "subagent-1" }
        else { body["cwd"] = PerWindowWorkspaceFixture.makeTempDirectory() }
        try deliverRaw(fixture, clock: clock, body)
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == PeerGenerationStamp(generation: fixture.codex.generation, at: t0),
                     "premise: the request was not main-session (a main prompt clears the stamp)")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1)
    }

    /// CH7. `/hook`-only events naming A (`PreToolUse`, `PermissionRequest`,
    /// no prompt id, so attention stays at the input prompt) keep the hold.
    /// Production edit that makes this fail: lift from
    /// `AttentionCenter.route` (or any `/hook` path) instead of `/deliver`.
    @Test(arguments: ["PreToolUse", "PermissionRequest"])
    func ch7HookOnlyEventsKeepTheHold(event: String) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.codex.id, attempt: 1)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: event, sessionID: fixture.threadID, cwd: fixture.codex.identity.folderPath
        ))
        try #require(PeerReleaseGate.classify(fixture.codex.attention(at: t0.addingTimeInterval(31))) == .atInputPrompt,
                     "premise: the /hook event left the pane at its input prompt, so only the hold can refuse")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1)
    }

    /// CH18. A main-placement `/deliver` prompt with no `session_id` cannot
    /// be attributed to A and keeps the hold. Production edit that makes
    /// this fail: treat a missing id as a match (for example compare with
    /// `?? record.threadID`).
    @Test func ch18AnEventWithNoSessionIDKeepsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try deliverRaw(fixture, clock: clock, fields(fixture, "UserPromptSubmit", sessionID: nil, extra: ["prompt": P.nudgeLine]))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1)
    }

    /// CH19. `session_id` with trailing junk (`"<A>x"`) decodes to `nil`
    /// and keeps the hold. Production edit that makes this fail: match the
    /// raw string by prefix, or loosen the decoder to strip junk.
    @Test func ch19ATrailingJunkSessionIDKeepsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        let body = fields(fixture, "UserPromptSubmit", sessionID: Self.a + "x", extra: ["prompt": P.nudgeLine])
        let decoded = try JSONDecoder().decode(HookEvent.self, from: try JSONEncoder().encode(body))
        try #require(decoded.sessionID == nil, "premise: the production decoder turns a junk id into nil")
        try deliverRaw(fixture, clock: clock, body)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID)
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 1)
    }

    // MARK: - CH8, CH9, CH16, CH17: the hold never blocks another conversation or generation

    /// CH8. Adoption to B while held for A removes the record (through
    /// `codexConversationDidChange`) and the next dispatch targets B.
    /// Production edit that makes this fail: compare only the hold's
    /// generation, not its thread, and keep the record at adoption.
    @Test func ch8AdoptionRemovesTheHoldAndQueuesToTheNewThread() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuid(Self.b)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        clock.now = t0.addingTimeInterval(31)
        try routeStart(fixture, thread: b, source: "clear")
        #expect(fixture.codex.claudeSessionID == b, "the routed SessionStart must move the pane to the new conversation")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CH9. Restart or Start Fresh while held: the new generation reads the
    /// record as absent and its first wake after readiness queues.
    /// Production edit that makes this fail: drop the generation comparison
    /// from `codexPickupHold` (generation 2 stays held, count 1).
    @Test(arguments: ["restart", "fresh"])
    func ch9ANewGenerationIsNotHeld(route: String) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        _ = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        let old = fixture.codex.generation
        if route == "restart" {
            _ = try await restartAndDiscover(fixture, clock: clock)
        } else {
            let port = try fixture.base.port(fixture.codex)
            fixture.codex.stop()
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(fixture.codex.state == .dormant)
            fixture.codex.startFreshSession()
            try #require(fixture.codex.state == .running && fixture.codex.claudeSessionID == nil)
            let fresh = try uuid(Self.freshThread)
            try routeStart(fixture, thread: fresh, source: "startup", attempt: 2)
            try #require(fixture.codex.claudeSessionID == fresh, "premise: first sight minted the fresh thread")
            try fixture.base.deliver("Stop", from: fixture.codex, attempt: 2, acceptedAt: clock.now)
        }
        #expect(fixture.workspace.codexPickupHold(paneID: fixture.codex.id) == nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.generation == fixture.codex.generation)
        #expect(request.generation != old)
    }

    /// CH16. A record from an older generation shows no notice and blocks
    /// nothing. Paired positive: the same record shows the D8 notice at
    /// t0 + 30 before the restart. Production edit that makes this fail:
    /// build `codexPickupNotice` from the raw record without the
    /// generation check.
    @Test func ch16AnOlderGenerationsRecordShowsNoNotice() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: t0.addingTimeInterval(30)) == Self.d8)
        _ = try await restartAndDiscover(fixture, clock: clock)
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: t0.addingTimeInterval(31)) == nil)
        _ = try await fixture.dispatch(expectedCount: 2)
    }

    /// CH17 (combine). Record generation current, record thread A, live id
    /// B: the adoption callback is cleared, so the session moves to B
    /// without the workspace removing the record. The hold is not applied,
    /// no notice shows, the record is removed on read, and the next wake
    /// queues to B. Production edit that makes this fail: drop the
    /// `record.threadID == session.claudeSessionID` comparison from
    /// `codexPickupHold`.
    @Test func ch17ARecordForAThreadThatIsNoLongerCurrentIsIgnoredAndRemoved() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let b = try uuid(Self.b)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        fixture.codex.onCodexConversationAdopted = nil
        try routeStart(fixture, thread: b, source: "clear")
        #expect(fixture.codex.claudeSessionID == b, "the routed SessionStart must move the pane to the new conversation")
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id]?.threadID == fixture.threadID, "the record for A survives when the workspace is not told")
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: t0.addingTimeInterval(31)) == nil)
        #expect(fixture.workspace.codexPickupHold(paneID: fixture.codex.id) == nil)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil, "a stale record is removed on read")
        try await trigger(fixture, clock: clock, at: t0.addingTimeInterval(31))
        #expect(fixture.recorder.requests.count == 2)
        #expect(fixture.recorder.requests.last?.threadID == b)
    }

    // MARK: - CH10, CH11, CH12, CH21, CH22: other paths

    /// CH10. A human "Deliver now" while held is not blocked and writes the
    /// nudge line; its answering prompt naming A lifts the hold. Production
    /// edit that makes this fail: add the hold to `releasePeerMessages` or
    /// `PeerReleaseGate.evaluate` (the release is refused).
    @Test func ch10AHumanReleaseIsNotBlockedAndItsPromptLiftsTheHold() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        try #require(try fixture.base.bytes(fixture.codex).isEmpty, "premise: the native path wrote nothing")
        let releaseAt = t0.addingTimeInterval(31)
        clock.now = releaseAt
        let result = fixture.workspace.releasePeerMessages(to: fixture.codex.id, inWindow: fixture.base.window, at: releaseAt)
        #expect(result == .released)
        #expect(try fixture.base.bytes(fixture.codex) == P.nudgeBytes)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine, acceptedAt: clock.now)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
    }

    /// CH11. A scheduled-prompt wake while held is not queued: after the
    /// first scheduled nudge settles `.queued`, the next interval's wake
    /// never reaches the runner. Production edit that makes this fail:
    /// apply the hold only to `.peerMessages` wakes (count 2).
    @Test func ch11AScheduledPromptWakeIsHeldToo() async throws {
        let fixture = try await PromptScheduleFixture.make(cli: .codex)
        defer { fixture.stop() }
        _ = try fixture.arm()
        let id = try await fixture.due()
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        _ = try #require(entered, "premise: the first scheduled wake entered the native runner")
        fixture.runner.finish(.queued(hasWarnings: false))
        await task.value
        #expect(fixture.workspace.codexPickupHold(paneID: fixture.session.id) != nil,
                "a scheduled nudge settled .queued must leave a pickup hold")
        let timer = try fixture.timer()
        fixture.clock.now = fixture.clock.now.addingTimeInterval(60)
        fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: timer.id, version: timer.version)
        _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "premise: the next interval reserved a wake")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.count == 1)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
    }

    /// CH12. A Claude pane never has a record. Paired positive: the Codex
    /// pane in the same workspace does, after its native settle. Production
    /// edit that makes this fail: record a hold from the Claude PTY path.
    @Test func ch12AClaudePaneNeverHasARecord() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] != nil, "the Codex settle records a hold")
        let claude = fixture.base.bert
        _ = try fixture.queue("to the Claude pane", to: claude, at: t0)
        _ = try #require(fixture.scheduleID(claude), "premise: the Claude pane reserved a wake")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: claude.id)
        try #require(try fixture.base.bytes(claude) == P.nudgeBytes, "premise: the Claude wake wrote its nudge line")
        #expect(fixture.workspace.codexQueuedNudges[claude.id] == nil)
        #expect(fixture.workspace.codexPickupHold(paneID: claude.id) == nil)
        #expect(fixture.workspace.codexPickupNotice(paneID: claude.id, at: t0.addingTimeInterval(31)) == nil)
    }

    /// CH21. While quitting, a held pane schedules and queues nothing (the
    /// existing quit guard runs first). Production edit that makes this
    /// fail: move the hold or the scheduler ahead of the quit guard in a
    /// way that creates a schedule.
    @Test func ch21QuittingSchedulesNothing() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        expectHeldForA(fixture)
        fixture.workspace.codexPeerQueueIsQuitting = true
        clock.now = t0.addingTimeInterval(31)
        _ = try fixture.queue("sent during quit", at: clock.now)
        #expect(fixture.scheduleID() == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
    }

    /// CH22 (characterisation, green by design). A ready Codex pane with no
    /// conversation id (Start Fresh, a main-placement `Stop` with no
    /// `session_id`) builds no native request: nothing queued, no record,
    /// no notice. Production edit that makes this fail: build a request
    /// or a record without a thread id.
    @Test func ch22APaneWithNoConversationQueuesNothingAndHoldsNothing() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let port = try fixture.base.port(fixture.codex)
        fixture.codex.stop()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(fixture.codex.state == .dormant)
        fixture.codex.startFreshSession()
        try #require(fixture.codex.state == .running && fixture.codex.claudeSessionID == nil)
        try deliverRaw(fixture, clock: clock, fields(fixture, "Stop", sessionID: nil), attempt: 2)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue(at: clock.now)
        _ = try #require(fixture.scheduleID(), "premise: the pane is ready and its wake reached the scheduler")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.isEmpty)
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: clock.now.addingTimeInterval(31)) == nil)
    }

    // MARK: - CH13, CH14, CH14b: when a settle records a hold

    /// CH13. A `.queued` settle for a flight whose thread is no longer
    /// current records nothing (checked on the dictionary before any read
    /// that could heal it); the recheck dispatches to B. Production edit
    /// that makes this fail: drop `threadIsCurrent` from the settle's
    /// record condition.
    @Test func ch13ASettleForAnAbandonedThreadRecordsNoHold() async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        let b = try uuid(Self.b)
        _ = try await begin(fixture, held: held)
        try routeStart(fixture, thread: b, source: "clear")
        #expect(fixture.codex.claudeSessionID == b, "the routed SessionStart must move the pane to the new conversation")
        try await join(fixture, held: held, outcome: .queued(hasWarnings: false))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        let request = try await fixture.dispatch(expectedCount: 2)
        #expect(request.threadID == b)
    }

    /// CH14. Only a `.queued` settle records a hold; `.failed` and
    /// `.cancelled` record none, and a later real send queues again (count
    /// 2). The `queued` arm is the paired positive and is red before the
    /// implementation; the other two arms are green by design (no path
    /// records a hold today). Production edit that makes this fail: record
    /// on every settle (the failure arms stay held).
    @Test(arguments: ["queued", "failed", "cancelled"])
    func ch14OnlyAQueuedSettleRecordsAHold(outcome: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        _ = try await begin(fixture, held: held)
        let stamp = try #require(fixture.workspace.nudgePendingSince[fixture.codex.id])
        let result: CodexPeerQueueOutcome = outcome == "queued" ? .queued(hasWarnings: false) : (outcome == "failed" ? .failed : .cancelled)
        try await join(fixture, held: held, outcome: result)
        if outcome == "queued" {
            #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == PaneWorkspace.CodexQueuedNudge(stamp: stamp, threadID: fixture.threadID))
        } else {
            #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
            _ = try fixture.queue("later real send")
            _ = try await fixture.dispatch(expectedCount: 2)
        }
    }

    /// CH14b (race, green by design per Amendment 1: old code passes it).
    /// The answering prompt and `Stop` arrive while the runner is held, so
    /// the flight's stamp is already cleared at settle: no hold, and the
    /// recorded recheck dispatches fresh work (count 2). Production edit
    /// that makes this fail: drop `nudgePendingSince[paneID] == stamp`
    /// from the settle's record condition (SP16), leaving a hold that
    /// refuses the recheck.
    @Test func ch14bASettleAfterTheAnsweringPromptRecordsNoHold() async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); finish(fixture) }
        _ = try await begin(fixture, held: held)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine)
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil, "premise: the real prompt cleared the flight's stamp")
        let fresh = try fixture.queue("fresh work after answering prompt")
        try fixture.base.deliver("Stop", from: fixture.codex)
        try await join(fixture, held: held, outcome: .queued(hasWarnings: false))
        #expect(fixture.workspace.codexQueuedNudges[fixture.codex.id] == nil)
        #expect(fixture.workspace.codexPickupHold(paneID: fixture.codex.id) == nil)
        try #require(fixture.workspace.messages.record(fresh)?.state == .queued)
        _ = try await fixture.dispatch(expectedCount: 2)
    }

    // MARK: - CH15: the D8 notice

    /// CH15 (range). Hold for A with one message waiting: no notice at
    /// window minus 1 ms, the D8 text at exactly the window. The text
    /// constant is checked against Amendment 1's string (the stub's
    /// sentinel shows here). Production edits that make this fail: compare
    /// with `>` instead of `>=`; or change the D8 text.
    @Test func ch15TheNoticeStartsExactlyAtTheNudgeWindow() async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture)
        let (t0, _) = try await settleToA(fixture, clock: clock)
        let window = PeerMessageLimits.nudgePendingWindow
        #expect(PeerMessageText.codexPickupUnconfirmed == Self.d8)
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: t0.addingTimeInterval(window - 0.001)) == nil)
        #expect(fixture.workspace.codexPickupNotice(paneID: fixture.codex.id, at: t0.addingTimeInterval(window)) == Self.d8)
    }

    /// CH15 (rail). The rail's waiting-badge reason, read at real time:
    /// with the hold fresh (stamped this second) it is the gate's
    /// `nudgePending` text; with the hold 60 s old it is the D8 text; with
    /// nothing waiting there is no reason at all. Production edit that
    /// makes this fail: leave `railModel` on the gate's reason only (the
    /// aged arm reads the gate text or none).
    @Test(arguments: ["fresh", "aged"])
    func ch15TheRailShowsTheNoticeOnlyWhileTheHoldIsOverdue(age: String) async throws {
        let fixture = try await F.make()
        defer { finish(fixture) }
        let clock = installClock(fixture, back: age == "aged" ? 60 : 0)
        let (_, id) = try await settleToA(fixture, clock: clock)
        let before = fixture.workspace.railModel(inWindow: fixture.base.window)
        try #require(before.waitingMessages[fixture.codex.id] == 1, "premise: one message waits for the pane")
        let expected = age == "aged" ? Self.d8 : Self.nudgePendingReason
        #expect(before.waitingBlockedReasons[fixture.codex.id] == expected)
        fixture.workspace.dismissPeerMessage(id)
        let after = fixture.workspace.railModel(inWindow: fixture.base.window)
        try #require((after.waitingMessages[fixture.codex.id] ?? 0) == 0, "premise: nothing waits after the dismissal")
        #expect(after.waitingBlockedReasons[fixture.codex.id] == nil)
    }
}
