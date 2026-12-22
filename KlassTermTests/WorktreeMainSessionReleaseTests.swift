import Foundation
import Testing
@testable import KlassTerm

/// Worktree Main Session Delivery, Batch C (rows W19-W28, W30, W33, W34,
/// W36; races X1-X4): the workspace's release and auto-deliver side effects when
/// the pane's own main session works from a `cwd` under
/// `<folder>/.claude/worktrees`.
///
/// Two production changes are under test:
/// - I1, identity first: a `/deliver` event with no `agent_id` whose
///   `session_id` the pane accepts is main whatever its `cwd`, so a
///   worktree-cwd `Stop` credits the turn and schedules, and a worktree-cwd
///   nudge `UserPromptSubmit` offers and clears the stamp.
/// - I2, the off-main clearer: a Claude `/deliver` `UserPromptSubmit` from
///   the live token, no `agent_id`, classified `.klasstermNudge` or
///   `.scheduledPrompt`, clears `nudgePendingSince` and `unsentNudgeSetAt`
///   even when it is not main, and changes nothing else.
///
/// Harness: a private copy of `AutoDeliverRetryTests.Harness`, forwarding
/// the new `PeerReleaseFixture.deliver` parameters and taking an optional
/// session. One clock is installed as both `attention.now` and
/// `promptScheduleNowForTesting`, and every `/deliver` passes
/// `acceptedAt: clock.now`.
///
/// Clocks, checked against the code paths these tests drive:
/// - The automatic wake (`runScheduledAutoDeliver`), its stamp, the CR
///   continuation and `deliveryResponse` all read `attention.now`, which is
///   the harness clock.
/// - A human release stamps the `at:` it is given; every call here passes
///   `h.clock.now`.
/// - `peerReleaseGate(paneID:)` reads a real `Date()`. It is only read here
///   where no stamp it could compare is live, or where `possibleDraft`
///   (which compares two real `Date()` values) decides first.
/// - `applyHookEvent`, `lastKeystrokeAt` and `draftKeystrokeAt` are real
///   `Date()` values (the draft acknowledgement sequence, which replaced the
///   deleted `lastHumanPromptAt` timestamp, is a counter, not a clock). No test advances the
///   clock and then relies on a keystroke's quiet period.
///
/// Bounded waits: every await on a held sleep goes through
/// `HeldPromptScheduleSleeper.entered(...)`, which returns `nil` (and the
/// `#require` fails) when the Task completes without entering. A Task is
/// awaited only after its own entry was released, and its continuation
/// never sleeps again in the same Task. The CR continuation always runs
/// synchronously through `performPendingReleaseReturnForTesting`. W26
/// awaits a Codex flight whose runner returns at once. Nothing here waits
/// on a sleeper that is never released.
///
/// Literals: `nb` is `PeerReleaseFixture.nudgeBytes`, CR is `0x0d`, the
/// first wake is 2 s, the retry table starts at 5 s, the pending-nudge
/// window is 30 s.
@MainActor
@Suite("Worktree main session release and auto-deliver")
struct WorktreeMainSessionReleaseTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture
    private typealias Schedule = PaneWorkspace.PeerAutoDeliverSchedule
    private typealias Entry = HeldPromptScheduleSleeper.Entry

    private static let carriageReturn: UInt8 = 0x0d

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

        func stop() {
            sleeper.finish()
            for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
            for pending in workspace.pendingReleaseReturns.values { pending.task.cancel() }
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
        func deliver(
            _ name: String,
            from session: PaneSession? = nil,
            prompt: String? = nil,
            cwd: String? = nil,
            sessionID: UUID? = nil,
            omitSessionID: Bool = false,
            agentID: String? = nil,
            source: String? = nil,
            rawBody: Data? = nil
        ) throws -> DeliveryAnswer {
            try fixture.deliver(name, from: session ?? bert, prompt: prompt, acceptedAt: clock.now, cwd: cwd, sessionID: sessionID, omitSessionID: omitSessionID, agentID: agentID, source: source, rawBody: rawBody)
        }

        func hook(_ name: String, _ promptID: String = "p", on session: PaneSession? = nil) {
            (session ?? bert).applyHookEvent(HookEvent(hookEventName: name, promptID: promptID))
        }

        @discardableResult
        func press(_ slice: [UInt8]) throws -> Date {
            bert.sendFromKeyboard(slice[...])
            return try #require(bert.lastKeystrokeAt, "premise: the keystroke was stamped")
        }

        func queue(to session: PaneSession? = nil, _ body: String = "worktree wake") throws -> PeerMessageID {
            let id = try fixture.queue(from: fixture.alice, to: session ?? bert, body: body)
            try #require(workspace.messages.record(id)?.state == .queued, "premise: the message is queued")
            return id
        }

        func state(_ id: PeerMessageID) -> PeerMessageState? {
            workspace.messages.record(id)?.state
        }

        /// Bert's worktree cwd, created on disk with containment premises.
        func worktree(_ session: PaneSession? = nil) throws -> String {
            try fixture.worktreeCWD(session ?? bert, name: "wt-1")
        }

        /// A human release of one queued message at `clock.now` and its CR,
        /// run synchronously. Premises: the release wrote `nb`, the CR
        /// followed, and the stamp was written at `clock.now`.
        func releaseAndReturn() throws -> (message: PeerMessageID, stamp: PeerGenerationStamp) {
            let id = try queue()
            try #require(workspace.releasePeerMessages(to: bert.id, inWindow: fixture.window, at: clock.now) == .released, "premise: the release wrote the nudge")
            workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
            try #require(try bytes() == P.nudgeBytes + [WorktreeMainSessionReleaseTests.carriageReturn], "premise: the CR followed the nudge")
            let stamp = try #require(workspace.nudgePendingSince[bert.id], "premise: the release wrote the stamp")
            try #require(stamp.at == clock.now, "premise: the stamp was written at the harness clock")
            return (id, stamp)
        }

        /// W23c's real path to an unsent mark: a human release of one
        /// queued message at `clock.now` whose CR is withheld (the turn
        /// starts on the attention route first, so the CR continuation finds
        /// `.working`), then the turn ends. Premises: no CR was written, the
        /// stamp was cleared, and the unsent mark is still set after the
        /// `/hook` `Stop`. Returns the unsent mark as written.
        func withheldReturn() throws -> PeerGenerationStamp {
            _ = try queue()
            try #require(workspace.releasePeerMessages(to: bert.id, inWindow: fixture.window, at: clock.now) == .released, "premise: the release wrote the nudge")
            hook("UserPromptSubmit", "p2")
            workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
            try #require(try bytes() == P.nudgeBytes, "premise: the CR was withheld")
            try #require(workspace.nudgePendingSince[bert.id] == nil, "premise: the withheld CR cleared the stamp")
            hook("Stop", "p2")
            return try #require(workspace.unsentNudgeSetAt[bert.id], "premise: the withheld CR set the unsent mark and the /hook Stop left it")
        }

        /// The automatic path: toggle on, one queued message (S0 from the
        /// send, 2 s), S0 released at `clock.now` writes `nb`, then the CR
        /// runs synchronously. Returns the stamp and the message.
        func autoNudgeAndReturn() async throws -> (message: PeerMessageID, stamp: PeerGenerationStamp) {
            workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
            try #require(live() == nil, "premise: nothing waits, so the toggle scheduled nothing")
            let id = try queue()
            let s0 = try #require(live(), "premise: the send scheduled S0")
            let e0 = try await wakeEntry(s0)
            try #require(e0.request.duration == .seconds(2), "premise: S0 sleeps 2 s")
            await release(e0, of: s0)
            try #require(try bytes() == P.nudgeBytes, "premise: S0 wrote the nudge")
            workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
            try #require(try bytes() == P.nudgeBytes + [WorktreeMainSessionReleaseTests.carriageReturn], "premise: the CR followed the nudge")
            let stamp = try #require(workspace.nudgePendingSince[bert.id], "premise: the automatic nudge wrote the stamp")
            try #require(stamp.at == clock.now, "premise: the stamp was written at the harness clock")
            return (id, stamp)
        }
    }

    private static func body(_ object: [String: String]) throws -> Data {
        try JSONEncoder().encode(object)
    }

    private static func requireKind(_ prompt: String, _ expected: DeliveryPromptKind) throws {
        let kind = DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: try body(["prompt": prompt]))
        try #require(kind == expected, "fixture premise: the prompt classifies as the row needs")
    }

    private static func scheduledPromptText(_ uuidText: String) -> String {
        "KlassTerm has a user-scheduled prompt waiting (message \(uuidText)). Read the attached scheduled request."
    }

    /// The four W24 request shapes, each with its classification premise:
    /// a human prompt, a task notification and a body with no prompt, each
    /// off-main by a fresh id from the worktree cwd; and the nudge text
    /// carrying `agent_id` "a1" (known id, worktree cwd).
    private static func deliverW24Shape(_ arm: String, _ h: Harness, cwd wt: String) throws {
        switch arm {
        case "human":
            try requireKind("hello", .human)
            try h.deliver("UserPromptSubmit", prompt: "hello", cwd: wt, sessionID: UUID())
        case "taskNotification":
            let prompt = "<task-notification>x</task-notification>"
            try requireKind(prompt, .taskNotification)
            try h.deliver("UserPromptSubmit", prompt: prompt, cwd: wt, sessionID: UUID())
        case "noPrompt":
            let raw = try body(["hook_event_name": "UserPromptSubmit"])
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw) == .unknown, "fixture premise: a body with no prompt classifies unknown")
            try h.deliver("UserPromptSubmit", cwd: wt, sessionID: UUID(), rawBody: raw)
        default:
            try requireKind(P.nudgeLine, .klasstermNudge)
            try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, agentID: "a1")
        }
    }

    // MARK: - W19 (X3): nudge acknowledged from a worktree, then a full chain

    /// **Row W19, race X3 (M1, M17, M33).** An automatic nudge and its CR
    /// are written. Its `/deliver` `UserPromptSubmit` arrives with the known
    /// id from the worktree cwd, before (arm `deliverFirst`) or after (arm
    /// `hookFirst`) the `/hook` `UserPromptSubmit`: in both orders that
    /// request offers m1 and clears the stamp. A send while `.working` (m2,
    /// S1 at 2 s) is refused as working and retried (S2 at attempt 1, 5 s),
    /// not refused as an outstanding nudge. After the `/hook` `Stop` and a
    /// worktree-cwd `/deliver` `Stop`, the Stop's own schedule (attempt 0,
    /// 2 s) writes the second nudge: total bytes `nb + [0x0d] + nb`.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check in `DeliveryGate.isMain` (P1: offered `[]`, stamp kept, no
    /// retry, no Stop schedule).
    @Test(arguments: ["deliverFirst", "hookFirst"])
    func w19AWorktreeNudgeSubmitOffersClearsAndTheChainContinues(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        let (m1, _) = try await h.autoNudgeAndReturn()

        let answer: DeliveryAnswer
        if arm == "deliverFirst" {
            answer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt)
            h.hook("UserPromptSubmit", "p2")
        } else {
            h.hook("UserPromptSubmit", "p2")
            answer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt)
        }
        try #require(h.bert.attention == .working, "premise: the nudge's turn runs on the attention route")
        #expect(answer.offered == [m1], "W19 \(arm): the worktree nudge submit offers the waiting message")
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W19 \(arm): the worktree nudge submit clears the stamp")

        _ = try h.queue("sent while working")
        let s1 = try #require(h.live(), "premise: the send while working scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        try #require(e1.request.duration == .seconds(2), "premise: S1 sleeps 2 s")
        await h.release(e1, of: s1)
        #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn], "W19: the working refusal wrote nothing")
        let s2 = try #require(h.live(), "W19: the working refusal is retried, not refused as an outstanding nudge")
        #expect(s2.retryAttempt == 1)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(5), "W19: the first retry sleeps the first table delay")

        h.hook("Stop", "p2")
        try h.deliver("Stop", cwd: wt)
        let s3 = try #require(h.live(), "W19: the worktree Stop scheduled a fresh wake")
        #expect(s3.id != s2.id, "W19: the Stop replaced the retry")
        #expect(s3.retryAttempt == 0)
        let e3 = try await h.wakeEntry(s3)
        #expect(e3.request.duration == .seconds(2))
        await h.release(e3, of: s3)
        #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn] + P.nudgeBytes, "W19: the Stop's wake wrote the second nudge")
    }

    // MARK: - W20: first completed turn from a worktree (M36)

    /// **Row W20 (M36).** Eve is opened with no make-time `Stop`, so her
    /// gate reads `noCompletedTurn`. Her first `/deliver` `Stop` comes from
    /// her worktree cwd with her known id: the gate opens.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1: the `Stop` is non-main and credits no turn).
    @Test func w20AFirstStopFromAWorktreeCreditsTheTurn() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let eve = try W.openRunningPane(h.workspace, "Eve", in: h.fixture.alpha)
        try #require(eve.messagingState == .available, "premise: Eve is registered with the MCP server")
        try #require(h.workspace.peerReleaseGate(paneID: eve.id) == .closed(.noCompletedTurn), "premise: Eve has completed no turn")
        let wt = try h.worktree(eve)
        try h.deliver("Stop", from: eve, cwd: wt)
        #expect(h.workspace.peerReleaseGate(paneID: eve.id) == .open, "W20: a known-id Stop from a worktree cwd credits the turn")
    }

    // MARK: - W21 (X1), W22 (X2): Stop ordering from a worktree (M31, M32)

    /// **Row W21, race X1 (M31).** As R46, on Eve (no make-time `Stop`, so
    /// no send can schedule before her first main `Stop`) and with the
    /// worktree cwd on both `/deliver` requests. The `/deliver` `Stop`
    /// arrives before the `/hook` `Stop`: S1 exists immediately (2 s); its
    /// continuation finds `.working`, writes nothing and schedules S2
    /// (attempt 1, 5 s); after the `/hook` `Stop`, S2 writes exactly `nb`.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1: no S1, the `#require` halts).
    @Test func w21AWorktreeDeliverStopBeforeTheHookStopRetriesAndDelivers() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let eve = try W.openRunningPane(h.workspace, "Eve", in: h.fixture.alpha)
        try #require(eve.messagingState == .available, "premise: Eve is registered with the MCP server")
        let wt = try h.worktree(eve)
        h.workspace.setAutoDeliverPeerMessages(paneID: eve.id, enabled: true)
        try h.deliver("UserPromptSubmit", from: eve, cwd: wt)
        h.hook("UserPromptSubmit", "p2", on: eve)
        try #require(eve.attention == .working, "premise: Eve's turn is running")
        _ = try h.queue(to: eve)
        try #require(h.live(eve) == nil, "premise: with no completed turn the send scheduled nothing")

        try h.deliver("Stop", from: eve, cwd: wt)
        let s1 = try #require(h.live(eve), "W21: the worktree /deliver Stop scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(2))
        try #require(eve.attention == .working, "premise: the /hook Stop has not arrived")
        await h.release(e1, of: s1)
        #expect(try h.bytes(eve).isEmpty, "W21: the working refusal wrote nothing")
        let s2 = try #require(h.live(eve), "W21: the working refusal scheduled S2")
        #expect(s2.id != s1.id)
        #expect(s2.retryAttempt == 1)
        let e2 = try await h.wakeEntry(s2)
        #expect(e2.request.duration == .seconds(5))
        h.hook("Stop", "p2", on: eve)
        await h.release(e2, of: s2)
        #expect(try h.bytes(eve) == P.nudgeBytes, "W21: S2 wrote exactly the nudge")
    }

    /// **Row W22, race X2 (M32).** On Eve: the `/hook` `Stop` arrives
    /// first, then the worktree-cwd `/deliver` `Stop` schedules S1 (2 s),
    /// whose continuation writes exactly `nb`.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1: no S1).
    @Test func w22AHookStopThenAWorktreeDeliverStopDelivers() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let eve = try W.openRunningPane(h.workspace, "Eve", in: h.fixture.alpha)
        try #require(eve.messagingState == .available, "premise: Eve is registered with the MCP server")
        let wt = try h.worktree(eve)
        h.workspace.setAutoDeliverPeerMessages(paneID: eve.id, enabled: true)
        h.hook("UserPromptSubmit", "p2", on: eve)
        _ = try h.queue(to: eve)
        try #require(h.live(eve) == nil, "premise: with no completed turn the send scheduled nothing")
        h.hook("Stop", "p2", on: eve)
        try #require(eve.attention != .working, "premise: the /hook Stop ended the turn")

        try h.deliver("Stop", from: eve, cwd: wt)
        let s1 = try #require(h.live(eve), "W22: the worktree /deliver Stop scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(2))
        await h.release(e1, of: s1)
        #expect(try h.bytes(eve) == P.nudgeBytes, "W22: S1 wrote exactly the nudge")
    }

    // MARK: - W23: the off-main clearer (M18, WSP6, WSP7)

    /// **Row W23 arm (a) (M18, WSP7).** Bert holds hop 3; an automatic
    /// nudge (no hop reset) and its CR are written; then he types `a`
    /// (draft evidence). The nudge's `UserPromptSubmit` arrives off-main
    /// (fresh id, worktree cwd). It clears the stamp and nothing else: no
    /// unsent mark appears (there was none before, since the CR was
    /// written; clearing a set mark is W23c's and the W24/W33 "unsent
    /// armed" rows'), nothing is offered, m stays queued, the gate still
    /// reads `possibleDraft` (so the draft acknowledgement sequence did not
    /// advance), and
    /// Bert's next send is hop 3 + 1 = 4 (no reset, which would give 1).
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2: the stamp is kept); let it also advance the draft acknowledgement sequence
    /// (gate opens), reset the hop (hop 1), or offer (offered `[m]`).
    @Test func w23aAnOffMainNudgeSubmitClearsOnlyTheStamp() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        try h.fixture.putBertAtHopThree()
        let (m, _) = try await h.autoNudgeAndReturn()
        try h.press([0x61])
        try #require(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.possibleDraft), "premise: the typed `a` is draft evidence")
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "premise: the CR was written, so no unsent mark exists before the event")

        let answer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W23a: the off-main nudge submit clears the stamp")
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "W23a: the off-main nudge submit writes no unsent mark")
        #expect(answer.offered.isEmpty, "W23a: off-main offers nothing")
        #expect(h.state(m) == .queued)
        #expect(h.workspace.peerReleaseGate(paneID: h.bert.id) == .closed(.possibleDraft), "W23a: the off-main submit did not lift the draft")
        let probe = try h.fixture.send(from: h.bert, to: h.fixture.cleo, body: "hop probe")
        #expect(probe.status == "queued")
        #expect(probe.hop == 4, "W23a: hop 3 + 1, the chain was not reset")
    }

    /// **Row W23 arm (b) (M18).** A human release and its CR; the nudge's
    /// `UserPromptSubmit` arrives with no `session_id` from the worktree
    /// cwd (placement decides, so it is off-main). The stamp clears; no
    /// unsent mark appears (none existed, since the CR was written);
    /// nothing is offered; m stays queued.
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2); require a `session_id` for the clearer.
    @Test func w23bAnOffMainNudgeSubmitWithNoSessionIDClearsTheStamp() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        let (m, _) = try h.releaseAndReturn()
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "premise: the CR was written, so no unsent mark exists before the event")
        let answer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, omitSessionID: true)
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W23b: the no-id worktree nudge submit clears the stamp")
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "W23b: the off-main nudge submit writes no unsent mark")
        #expect(answer.offered.isEmpty)
        #expect(h.state(m) == .queued)
    }

    /// **Row W23 arm (c) (M18).** A human release whose CR is withheld
    /// (the turn started on the attention route, so the CR continuation
    /// finds `.working`): the unsent mark is set and the stamp cleared. A
    /// scheduled-prompt `UserPromptSubmit` with a fresh id from the root
    /// (off-main by id) then clears the unsent mark; nothing is offered.
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2: the unsent mark is kept); let the clearer accept only
    /// `.klasstermNudge`.
    @Test func w23cAnOffMainScheduledSubmitClearsTheUnsentMark() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let uuidText = "01234567-89ab-4def-8123-456789abcdef"
        let scheduledID = try #require(UUID(uuidString: uuidText))
        let prompt = Self.scheduledPromptText(uuidText)
        try Self.requireKind(prompt, .scheduledPrompt(PeerMessageID(rawValue: scheduledID)))
        let m = try h.queue()
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: the release wrote the nudge")
        h.hook("UserPromptSubmit", "p2")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the CR was withheld")
        try #require(h.workspace.unsentNudgeSetAt[h.bert.id] != nil, "premise: the withheld CR set the unsent mark")
        try #require(h.workspace.nudgePendingSince[h.bert.id] == nil, "premise: the withheld CR cleared the stamp")
        h.hook("Stop", "p2")

        let answer = try h.deliver("UserPromptSubmit", prompt: prompt, sessionID: UUID())
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "W23c: the off-main scheduled submit clears the unsent mark")
        #expect(answer.offered.isEmpty)
        #expect(h.state(m) == .queued)
    }

    /// **Row W23, the fresh-pane clause (WSP7).** Eve has completed no
    /// turn; an off-main nudge `UserPromptSubmit` (fresh id, worktree cwd)
    /// leaves her gate at `noCompletedTurn`. Paired positive: W20, where a
    /// main `Stop` opens the same gate.
    ///
    /// Green on base by design (no `UserPromptSubmit` credits a turn, main
    /// or not). Production edit that makes this fail: let the off-main
    /// clearer also set `completedTurn`.
    @Test func w23AnOffMainNudgeSubmitCreditsNoTurn() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let eve = try W.openRunningPane(h.workspace, "Eve", in: h.fixture.alpha)
        try #require(eve.messagingState == .available, "premise: Eve is registered with the MCP server")
        let wt = try h.worktree(eve)
        try #require(h.workspace.peerReleaseGate(paneID: eve.id) == .closed(.noCompletedTurn), "premise: Eve has completed no turn")
        try h.deliver("UserPromptSubmit", from: eve, prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        #expect(h.workspace.peerReleaseGate(paneID: eve.id) == .closed(.noCompletedTurn))
    }

    // MARK: - W24: what the off-main clearer must not accept (M19, M20)

    /// **Row W24 (M19, M20, WSP6).** With the stamp set by a release and
    /// its CR, an off-main `UserPromptSubmit` leaves the stamp exactly as
    /// written (same `at`) when its prompt is human (`hello`), a task
    /// notification, absent (`.unknown`), or the nudge text carrying
    /// `agent_id` "a1" (known id, worktree cwd). The first three are
    /// off-main by a fresh id from the worktree cwd. Paired positive: W23b,
    /// the same request shape with the nudge text and no `agent_id`, clears.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: the off-main clearer accepts `.human` or any
    /// classification (P5); it ignores `agent_id`.
    @Test(arguments: ["human", "taskNotification", "noPrompt", "agentNudge"])
    func w24OffMainSubmitsThatAreNotNudgesKeepTheStamp(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        let (_, stamp) = try h.releaseAndReturn()
        try Self.deliverW24Shape(arm, h, cwd: wt)
        #expect(h.workspace.nudgePendingSince[h.bert.id] == stamp, "W24 \(arm): the stamp is unchanged")
    }

    /// **Row W24, unsent armed (M19, WSP6; review finding 1).** The same
    /// four request shapes, after W23c's withheld CR has set the unsent mark
    /// (and cleared the stamp): each leaves the unsent mark exactly as
    /// written and writes no stamp. The stamp-armed W24 above cannot see the
    /// unsent half of the off-main clearer, because there the unsent mark is
    /// already nil. Paired positive: W23c, a scheduled-prompt submit off-main
    /// after the same setup, clears the mark.
    ///
    /// Green on base by design. Production edit that makes this fail: move
    /// the off-main clearer's `unsentNudgeSetAt` clear out of its
    /// classification check but keep the `agent_id` guard (arms `human`,
    /// `taskNotification` and `noPrompt` read nil; `agentNudge` stays
    /// green); move it outside the `agent_id` guard as well, so any
    /// off-main Claude `UserPromptSubmit` clears it (all four arms read
    /// nil); keep it inside the check but drop `agent_id` from the
    /// condition (arm `agentNudge` only).
    @Test(arguments: ["human", "taskNotification", "noPrompt", "agentNudge"])
    func w24UnsentArmedOffMainSubmitsThatAreNotNudgesKeepTheUnsentMark(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        let unsent = try h.withheldReturn()
        try Self.deliverW24Shape(arm, h, cwd: wt)
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == unsent, "W24 unsent armed \(arm): the unsent mark is unchanged")
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W24 unsent armed \(arm): no stamp was written")
    }

    // MARK: - W25: a send after the off-main clear is retried (M35)

    /// **Row W25 (M35).** A release and its CR, then the nudge's
    /// `UserPromptSubmit` arrives off-main (fresh id, worktree cwd) and
    /// clears the stamp. The agent works (`/hook` `UserPromptSubmit`); the
    /// toggle turns on with m1 waiting (S0, 2 s) and a send while working
    /// (m2) leaves S0 in place. S0's continuation finds `.working` and
    /// schedules S1 at attempt 1 with the first table delay, 5 s, instead
    /// of refusing as an outstanding nudge.
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2: `deferClaudePeerWake` finds the stamp, logs
    /// `outstanding=nudgePending`, no S1).
    @Test func w25ASendAfterTheOffMainClearIsRetried() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        _ = try h.releaseAndReturn()
        try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        h.hook("UserPromptSubmit", "p3")
        try #require(h.bert.attention == .working, "premise: the agent works")
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        let s0 = try #require(h.live(), "premise: the toggle scheduled S0 for the waiting message")
        _ = try h.queue("sent while working")
        try #require(h.live()?.id == s0.id, "premise: the send left S0 in place")
        let e0 = try await h.wakeEntry(s0)
        try #require(e0.request.duration == .seconds(2), "premise: S0 sleeps 2 s")
        await h.release(e0, of: s0)
        let s1 = try #require(h.live(), "W25: the working refusal is retried")
        #expect(s1.retryAttempt == 1)
        let e1 = try await h.wakeEntry(s1)
        #expect(e1.request.duration == .seconds(5))
        #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn])
    }

    // MARK: - W26: Codex stamps are not the clearer's (M21, M38)

    /// **Row W26 (M21, M38, WSP6).** A Codex pane's stamp set by a queued
    /// native flight stays exactly as written after an off-main nudge
    /// `UserPromptSubmit` (fresh id, worktree cwd). Paired positive: W23b,
    /// the same request on a Claude pane, clears.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: run the off-main clearer for Codex (P6).
    @Test func w26AnOffMainNudgeSubmitLeavesACodexStamp() async throws {
        let fixture = try await CodexPeerAutoDeliverFixture.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        let wt = try fixture.base.worktreeCWD(codex, name: "wt-1")
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: codex.id, enabled: true)
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: the send scheduled the Codex wake")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: codex.id)
        try #require(fixture.recorder.requests.count == 1, "premise: the native runner ran once")
        let stamp = try #require(fixture.workspace.nudgePendingSince[codex.id], "premise: the queued flight left its stamp")
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        #expect(fixture.workspace.nudgePendingSince[codex.id] == stamp, "W26: a Codex stamp is not the off-main clearer's")
    }

    // MARK: - W27: SP10 unchanged for a worktree main session (M24, WSP8)

    /// **Row W27 (M24, WSP8).** R97 with the worktree cwd on every
    /// `/deliver` and no `UserPromptSubmit` delivered: an automatic nudge
    /// and its CR are written, a short turn runs on the attention route,
    /// and 5 s later a worktree-cwd `/deliver` `Stop` schedules S1 (the
    /// premise that keeps this from passing vacuously). S1's continuation
    /// finds the stamp 5 s old (inside the 30 s window, 5 < 30): no retry,
    /// and the nudge and CR were written once.
    ///
    /// Red on base only at the premise (no S1, because the `Stop` is
    /// non-main); after I1 it holds for the SP10 reason. Production edit
    /// that makes it fail after I1: `isRetryable(.nudgePending)` true AND
    /// the SP10 stamp clause removed (a retry schedules). Not caught here:
    /// SP10 expiring with the 30 s window (the stamp clause replaced by
    /// `isNudgePending`, mutation P24), since this stamp is only 5 s old;
    /// R96, `AutoDeliverRetryTests.anOutstandingNudgeSuppressesRetryUnderAMaskingBlock`,
    /// owns that edit with a stamp older than the window.
    @Test func w27ALostSubmitInAWorktreeDoesNotRetryIntoASecondNudge() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        h.workspace.setAutoDeliverPeerMessages(paneID: h.bert.id, enabled: true)
        _ = try h.queue()
        try h.deliver("Stop", cwd: wt)
        let s0 = try #require(h.live(), "premise: a wake for the waiting message exists")
        let e0 = try await h.wakeEntry(s0)
        await h.release(e0, of: s0)
        try #require(try h.bytes() == P.nudgeBytes, "premise: the nudge was written")
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        try #require(try h.bytes() == P.nudgeBytes + [Self.carriageReturn], "premise: the CR was written")
        try #require(h.workspace.nudgePendingSince[h.bert.id] != nil, "premise: no UserPromptSubmit cleared the stamp")
        h.hook("UserPromptSubmit", "p2")
        h.hook("Stop", "p2")
        h.clock.now = h.clock.now.addingTimeInterval(5)
        try h.deliver("Stop", cwd: wt)
        let s1 = try #require(h.live(), "W27 premise: the worktree Stop scheduled S1")
        let e1 = try await h.wakeEntry(s1)
        await h.release(e1, of: s1)
        #expect(h.live() == nil, "W27: no retry while the stamp exists")
        #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn])
    }

    // MARK: - W28 (X4): human Return in the CR window, then the off-main ack (M34)

    /// **Row W28, race X4 (M34).** A release writes the nudge; the human
    /// presses Return inside the 150 ms CR window; then (arm
    /// `acknowledged`) the nudge's `UserPromptSubmit` arrives off-main
    /// (fresh id, worktree cwd) before the CR continuation runs. The
    /// continuation logs `acknowledged`, writes no CR and sets no unsent
    /// mark; the bytes are `nb` plus only the human's Return. Paired
    /// positive (arm `unacknowledged`): without that request, the same
    /// continuation sets the unsent mark.
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2: the stamp is still present when the continuation runs, so it
    /// marks the nudge unsent).
    @Test(arguments: ["acknowledged", "unacknowledged"])
    func w28AHumanReturnThenAnOffMainAckLeavesNoUnsentMark(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        _ = try h.queue()
        try #require(h.workspace.releasePeerMessages(to: h.bert.id, inWindow: h.fixture.window, at: h.clock.now) == .released, "premise: the release wrote the nudge")
        try #require(h.workspace.pendingReleaseReturns[h.bert.id] != nil, "premise: the CR continuation is pending")
        try h.press([Self.carriageReturn])
        try #require(try h.bytes() == P.nudgeBytes + [Self.carriageReturn], "premise: the human Return reached the PTY")
        if arm == "acknowledged" {
            try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        }
        h.workspace.performPendingReleaseReturnForTesting(paneID: h.bert.id)
        if arm == "acknowledged" {
            #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == nil, "W28: an acknowledged nudge is not marked unsent")
        } else {
            #expect(h.workspace.unsentNudgeSetAt[h.bert.id] != nil, "W28 paired positive: an unacknowledged nudge is marked unsent")
        }
        #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn], "W28: no CR of KlassTerm's own")
    }

    // MARK: - W30: /clear while in a worktree (M14, residual RW1)

    /// **Row W30 (M14, residual RW1).** After an automatic nudge and its CR,
    /// a worktree-cwd `SessionStart source:"clear"` with new id N is not
    /// answered (N is not introduced). A nudge `UserPromptSubmit` with N
    /// from the worktree cwd clears the stamp through the off-main clearer.
    /// A `Stop` with N from the worktree cwd schedules nothing (the
    /// residual, pinned). Positive control: a `Stop` with the known id from
    /// the same cwd does schedule, so the waiting message and the toggle
    /// could have produced a wake.
    ///
    /// Production edit that makes this fail: remove the off-main clearer
    /// (P2: the stamp is kept); restore placement ahead of the id check
    /// (P1: the positive control schedules nothing).
    @Test func w30AClearInsideAWorktreeDegradesWithoutAStall() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        let newID = UUID()
        try #require(newID != h.bert.claudeSessionID, "fixture premise: the cleared conversation has a new id")
        let (m, _) = try await h.autoNudgeAndReturn()
        try #require(h.live() == nil, "premise: no wake is pending after the nudge")

        let start = try h.deliver("SessionStart", cwd: wt, sessionID: newID, source: "clear")
        #expect(start.body == nil, "W30: a worktree clear SessionStart is not answered")
        try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, sessionID: newID)
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W30: the nudge submit under the new id clears the stamp")
        #expect(h.state(m) == .queued)
        try h.deliver("Stop", cwd: wt, sessionID: newID)
        #expect(h.live() == nil, "W30: a Stop under the unintroduced id schedules nothing (residual RW1)")

        try h.deliver("Stop", cwd: wt)
        #expect(h.live() != nil, "W30 positive control: the known id's worktree Stop schedules")
    }

    // MARK: - W33: parser rows (M22, M23)

    /// **Row W33 (M22, M23, WSP6).** With the stamp set by a release and
    /// its CR: (arm `junk`) a body with trailing junk after the nudge JSON
    /// classifies `.unknown`, so an off-main request keeps the stamp; (arm
    /// `mixedOffMain`) the nudge text followed by human text classifies
    /// `.human`, so an off-main request keeps the stamp; (arm `mixedMain`)
    /// the same mixed prompt from the main session clears it.
    ///
    /// Green on base by design (plan section 9: guards for P5). Production
    /// edit that makes this fail: the off-main clearer accepts `.human` or
    /// `.unknown`; the classifier tolerates trailing junk; the main branch
    /// stops clearing on `.human`.
    @Test(arguments: ["junk", "mixedOffMain", "mixedMain"])
    func w33ParserRowsDecideTheClear(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        let mixed = P.nudgeLine + " and also this"
        let (_, stamp) = try h.releaseAndReturn()
        switch arm {
        case "junk":
            try Self.requireKind(P.nudgeLine, .klasstermNudge)
            let raw = try Self.body(["prompt": P.nudgeLine]) + Data(" junk".utf8)
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw) == .unknown, "fixture premise: trailing junk classifies unknown")
            try h.deliver("UserPromptSubmit", cwd: wt, sessionID: UUID(), rawBody: raw)
            #expect(h.workspace.nudgePendingSince[h.bert.id] == stamp, "W33 junk: the stamp is kept")
        case "mixedOffMain":
            try Self.requireKind(mixed, .human)
            try h.deliver("UserPromptSubmit", prompt: mixed, cwd: wt, sessionID: UUID())
            #expect(h.workspace.nudgePendingSince[h.bert.id] == stamp, "W33 mixed off-main: the stamp is kept")
        default:
            try Self.requireKind(mixed, .human)
            try h.deliver("UserPromptSubmit", prompt: mixed)
            #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W33 mixed main: a main human submit clears the stamp")
        }
    }

    /// **Row W33, unsent armed (M22, M23, WSP6; review finding 1).** After
    /// W23c's withheld CR has set the unsent mark (and cleared the stamp):
    /// (arm `junk`) the nudge JSON with trailing junk, classified
    /// `.unknown`, and (arm `mixedOffMain`) the nudge text followed by human
    /// text, classified `.human`, each off-main by a fresh id from the
    /// worktree cwd, leave the unsent mark exactly as written and write no
    /// stamp. Paired positive: W23c clears the same mark off-main with a
    /// scheduled-prompt submit.
    ///
    /// Green on base by design. Production edit that makes this fail: move
    /// the off-main clearer's `unsentNudgeSetAt` clear out of its
    /// classification check (both arms read nil); let the off-main clearer
    /// accept `.unknown` (arm `junk`) or `.human` (arm `mixedOffMain`).
    @Test(arguments: ["junk", "mixedOffMain"])
    func w33UnsentArmedParserRowsKeepTheUnsentMark(_ arm: String) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        let unsent = try h.withheldReturn()
        if arm == "junk" {
            try Self.requireKind(P.nudgeLine, .klasstermNudge)
            let raw = try Self.body(["prompt": P.nudgeLine]) + Data(" junk".utf8)
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw) == .unknown, "fixture premise: trailing junk classifies unknown")
            try h.deliver("UserPromptSubmit", cwd: wt, sessionID: UUID(), rawBody: raw)
        } else {
            let mixed = P.nudgeLine + " and also this"
            try Self.requireKind(mixed, .human)
            try h.deliver("UserPromptSubmit", prompt: mixed, cwd: wt, sessionID: UUID())
        }
        #expect(h.workspace.unsentNudgeSetAt[h.bert.id] == unsent, "W33 unsent armed \(arm): the unsent mark is unchanged")
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W33 unsent armed \(arm): no stamp was written")
    }

    // MARK: - W34: the 30 s window, both sides (M25)

    /// **Row W34 (M25), range rule.** An automatic nudge and its CR are
    /// written at harness time t; its `UserPromptSubmit` is lost. A short
    /// turn runs on the attention route; a worktree-cwd `/deliver` `Stop`
    /// arrives at t + s and its 2 s wake is run with the clock at
    /// t + s + 2:
    /// - arm 29: 29 + 2 = 31 >= 30, the stamp no longer reads pending, the
    ///   gate opens and the second nudge is written (`nb + [0x0d] + nb`).
    /// - arm 27: 27 + 2 = 29 < 30, `.nudgePending`, not retried: bytes stay
    ///   `nb + [0x0d]` and no schedule is left.
    /// Both arms require that the `Stop` scheduled (red on base, where the
    /// `Stop` is non-main), so arm 27 cannot pass vacuously after I1.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1: no schedule); widen the window past 31 s (arm 29
    /// writes nothing); shrink it to 29 s or less (arm 27 writes a second
    /// nudge); make `.nudgePending` retryable with SP10 removed (arm 27
    /// leaves a schedule). The exact 30 s boundary is not exercised.
    @Test(arguments: [29, 27])
    func w34TheWindowBoundsTheSecondNudge(_ stopOffset: Int) async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        let t = h.clock.now
        _ = try await h.autoNudgeAndReturn()
        let stamp = try #require(h.workspace.nudgePendingSince[h.bert.id], "premise: the stamp is outstanding")
        try #require(stamp.at == t, "premise: the stamp was written at t")
        h.hook("UserPromptSubmit", "p2")
        h.hook("Stop", "p2")
        try #require(h.bert.attention != .working, "premise: the short turn ended")

        h.clock.now = t.addingTimeInterval(TimeInterval(stopOffset))
        try h.deliver("Stop", cwd: wt)
        let s1 = try #require(h.live(), "W34 premise: the worktree Stop scheduled a wake")
        let e1 = try await h.wakeEntry(s1)
        try #require(e1.request.duration == .seconds(2), "premise: the Stop's wake sleeps 2 s")
        h.clock.now = t.addingTimeInterval(TimeInterval(stopOffset + 2))
        await h.release(e1, of: s1)
        if stopOffset == 29 {
            #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn] + P.nudgeBytes, "W34 arm 29: 31 s >= 30 s, the second nudge is written")
        } else {
            #expect(try h.bytes() == P.nudgeBytes + [Self.carriageReturn], "W34 arm 27: 29 s < 30 s, no second nudge")
            #expect(h.live() == nil, "W34 arm 27: nudgePending is not retried")
        }
    }

    // MARK: - W36: an existing offer stays offered off-main (WSP7)

    /// **Row W36 (WSP7; review finding 2).** m is offered by a main
    /// `UserPromptSubmit` (known id, pane folder), so it is `.offered` under
    /// Bert's token. A human release of a second message m2 and its CR then
    /// set the stamp, and m is still `.offered` (premise). The nudge's
    /// `UserPromptSubmit` arrives off-main (fresh id, worktree cwd): it
    /// clears the stamp, offers nothing, leaves m `.offered` (neither
    /// confirmed `.delivered` nor re-queued) and m2 `.queued`. Positive
    /// control: a main `Stop` from the same token then confirms m, so the
    /// off-main request carried a token that could have confirmed it.
    ///
    /// Production edit that makes this fail: let the off-main clearer also
    /// confirm this token's offers (m reads `.delivered`) or hand them back
    /// to the queue (m reads `.queued`); remove the off-main clearer (P2:
    /// the stamp is kept).
    @Test func w36AnOffMainNudgeSubmitLeavesAnExistingOfferOffered() async throws {
        let h = try await Harness.make()
        defer { h.stop() }
        let wt = try h.worktree()
        try Self.requireKind(P.nudgeLine, .klasstermNudge)
        let m = try h.queue("offered first")
        let offer = try h.deliver("UserPromptSubmit")
        try #require(offer.offered == [m], "premise: the main submit offered m")
        try #require(h.state(m) == .offered, "premise: m is offered under Bert's token")

        let (m2, _) = try h.releaseAndReturn()
        try #require(h.state(m) == .offered, "premise: m was still offered before the off-main event")

        let answer = try h.deliver("UserPromptSubmit", prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        #expect(h.workspace.nudgePendingSince[h.bert.id] == nil, "W36: the off-main nudge submit clears the stamp")
        #expect(answer.offered.isEmpty, "W36: off-main offers nothing")
        #expect(h.state(m) == .offered, "W36: the existing offer is neither confirmed nor re-queued off-main")
        #expect(h.state(m2) == .queued, "W36: the waiting message stays queued")

        try h.deliver("Stop")
        #expect(h.state(m) == .delivered, "W36 positive control: a main Stop from the same token confirms m")
    }
}
