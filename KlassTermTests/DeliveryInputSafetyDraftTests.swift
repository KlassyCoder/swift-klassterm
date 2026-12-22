import Foundation
import Testing
@testable import KlassTerm

/// Delivery Input Safety, batch B1 (plan rows DN1-DN20, review row N): a
/// submitted prompt acknowledges the draft keystrokes typed up to the
/// newest keyboard Return recorded when the acknowledgement is processed,
/// never keystrokes after it (D1). The baseline is a per-session draft
/// sequence, not a processing-time `Date()`.
///
/// Every workspace row drives `PeerReleaseFixture` (or
/// `CodexPeerAutoDeliverFixture`, which wraps it) synchronously after
/// `make()`: no real continuation runs between steps, and "the
/// acknowledgement is processed after the draft" is constructed purely by
/// calling `deliver("UserPromptSubmit", ...)` after the keystrokes. Bytes
/// are read off the pane's `FakeChildProcessPort`. The nudge line is
/// `PeerReleaseFixture.nudgeLine`, written out independently of
/// `PeerMessageText`.
///
/// Sequence arithmetic in the doc comments follows the plan's rule:
/// Claude counts every key except a lone Return (`0x0d`, `ESC[13u`) or
/// Shift-Tab (`ESC[Z`, `ESC[9;2u`); Codex and shell count every key; the
/// boundary is the sequence value after the key at the newest lone Return.
/// `possibleDraft` is `draft > max(spawn ?? 0, acknowledged ?? 0)`;
/// the acknowledgement is `max(current, boundary)` with nil as "no value".
@MainActor
@Suite("Delivery input safety: draft acknowledgement up to the submit boundary")
struct DeliveryInputSafetyDraftTests {
    private typealias P = PeerReleaseFixture
    private typealias C = CodexPeerAutoDeliverFixture
    private typealias W = PerWindowWorkspaceFixture

    // Keystroke encodings, written out as bytes.
    private static let cr: [UInt8] = [0x0d]
    private static let kittyReturn: [UInt8] = [0x1b, 0x5b, 0x31, 0x33, 0x75]
    private static let shiftTab: [UInt8] = [0x1b, 0x5b, 0x5a]
    private static let kittyShiftTab: [UInt8] = [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75]
    /// `ESC[A`, cursor up: a draft key on every CLI.
    private static let arrowUp: [UInt8] = [0x1b, 0x5b, 0x41]
    /// `ESC[57414u`, kitty keypad Enter: ESC, `[`, `5`, `7`, `4`, `1`, `4`,
    /// `u` = 8 bytes, longer than the 6-byte exempt maximum, so a draft.
    private static let kittyKeypadEnter: [UInt8] = [0x1b, 0x5b, 0x35, 0x37, 0x34, 0x31, 0x34, 0x75]
    /// `ESC[1;1:3A`, kitty cursor-up release event: 8 bytes, a draft.
    private static let arrowUpRelease: [UInt8] = [0x1b, 0x5b, 0x31, 0x3b, 0x31, 0x3a, 0x33, 0x41]

    private func gate(_ fixture: P, _ session: PaneSession) -> PeerReleaseGateResult {
        fixture.workspace.peerReleaseGate(paneID: session.id)
    }

    private func release(_ fixture: P, _ session: PaneSession) -> PeerReleaseOutcome {
        fixture.workspace.releasePeerMessages(to: session.id, inWindow: fixture.window, at: Date())
    }

    private func hook(_ session: PaneSession, _ name: String, _ promptID: String) {
        session.applyHookEvent(HookEvent(hookEventName: name, promptID: promptID))
    }

    private func press(_ session: PaneSession, _ bytes: [UInt8]) {
        session.sendFromKeyboard(bytes[...])
    }

    /// One human turn on both routes, in the production order for a
    /// synchronous `/deliver` and an async `/hook`: `/deliver` UPS, `/hook`
    /// UPS, `/hook` Stop, `/deliver` Stop.
    private func humanTurn(_ fixture: P, _ session: PaneSession, promptID: String, prompt: String = "the human's own prompt") throws {
        try fixture.deliver("UserPromptSubmit", from: session, prompt: prompt)
        hook(session, "UserPromptSubmit", promptID)
        hook(session, "Stop", promptID)
        try fixture.deliver("Stop", from: session)
    }

    /// The classifier's reading of a `UserPromptSubmit` body carrying
    /// `prompt`, built the way the fixture builds it.
    private static func kind(ofPrompt prompt: String) throws -> DeliveryPromptKind {
        DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: try JSONEncoder().encode(["prompt": prompt]))
    }

    // MARK: - DN1, DN3: the race through the workspace (Claude)

    /// **Row DN1, SP1, the race.** Bert (Claude) finished a turn and is
    /// idle. He types `a`, presses Return (prompt A), and types `b` (draft
    /// B). Only then is A's main `UserPromptSubmit` processed, followed by
    /// `Stop` on both routes. Sequence: `a` = 1, Return boundary 1, `b` =
    /// 2; acknowledgement max(nil, 1) = 1; 2 > max(0, 1), so `b` is still a
    /// possible draft. Release refuses, and the only bytes on the port are
    /// the human's own three keys.
    ///
    /// Base stamps `lastHumanPromptAt = Date()` while processing A, which
    /// is later than `b`, and opens the gate.
    ///
    /// Production edit that makes this fail: acknowledge to
    /// `session.draftKeystrokeSequence` instead of the submit boundary
    /// (`acknowledgedDraftSequence = session.draftKeystrokeSequence`), or
    /// capture the boundary on every draft key.
    @Test func dn1ADraftTypedBeforeTheSubmitIsProcessedStaysBlocked() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(gate(fixture, fixture.bert) == .open, "premise: Bert completed a turn and is idle with no typing")
        press(fixture.bert, [0x61])
        press(fixture.bert, Self.cr)
        press(fixture.bert, [0x62])
        try humanTurn(fixture, fixture.bert, promptID: "A")
        try #require(fixture.bert.attention == .done || fixture.bert.attention == .idle, "premise: the /hook Stop ended the turn")

        #expect(gate(fixture, fixture.bert) == .closed(.possibleDraft))
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "after the race")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft))
        #expect(try fixture.bytes(fixture.bert) == [0x61, 0x0d, 0x62])
    }

    /// **Row DN3, SP1, the queued-prompt race.** `a`, Return (A), `b`,
    /// Return (B), `c` (draft C); then A's and B's turns are processed in
    /// order on both routes. Boundary after B's Return is 2; `c` = 3; 3 >
    /// 2, so C is still a possible draft.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; capture the boundary on every draft key.
    @Test func dn3AQueuedPromptsLateSubmitDoesNotCoverTheNextDraft() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(gate(fixture, fixture.bert) == .open, "premise: Bert is idle with no typing")
        press(fixture.bert, [0x61])
        press(fixture.bert, Self.cr)
        press(fixture.bert, [0x62])
        press(fixture.bert, Self.cr)
        press(fixture.bert, [0x63])
        try humanTurn(fixture, fixture.bert, promptID: "A")
        try humanTurn(fixture, fixture.bert, promptID: "B")

        #expect(gate(fixture, fixture.bert) == .closed(.possibleDraft))
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "after both turns")
        #expect(release(fixture, fixture.bert) == .blocked(.possibleDraft))
        #expect(try fixture.bytes(fixture.bert) == [0x61, 0x0d, 0x62, 0x0d, 0x63])
    }

    // MARK: - DN2: the race on the automatic path

    /// The `AutoDeliverRetryTests` harness shape: a held sleeper for every
    /// scheduler sleep and one clock for `attention.now` and
    /// `promptScheduleNowForTesting`.
    @MainActor
    private struct HeldHarness {
        final class Clock { var now = Date() }
        let fixture: PeerReleaseFixture
        let sleeper: HeldPromptScheduleSleeper
        let clock: Clock

        static func make() async throws -> HeldHarness {
            let fixture = try await PeerReleaseFixture.make()
            let sleeper = HeldPromptScheduleSleeper()
            let clock = Clock()
            fixture.workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
            fixture.workspace.promptScheduleNowForTesting = { clock.now }
            fixture.workspace.attention.now = { clock.now }
            try #require(fixture.workspace.scheduledAutoDelivers.isEmpty, "harness premise: no wake exists before the test")
            return HeldHarness(fixture: fixture, sleeper: sleeper, clock: clock)
        }

        /// Cancels every live Task before the drained sleeps can resume it.
        func stop() {
            sleeper.finish()
            for wake in fixture.workspace.scheduledAutoDelivers.values { wake.task.cancel() }
            for pending in fixture.workspace.pendingReleaseReturns.values { pending.task.cancel() }
            fixture.stop()
        }
    }

    /// **Row DN2, SP1, the race on the automatic path.** Bert's toggle is
    /// on. He types `a`, Return, `b`; A's turn is then processed on both
    /// routes (`/deliver` at `acceptedAt: clock.now`, on time). A message
    /// then arrives and the send schedules the 2 s wake, whose real Task
    /// enters the held sleeper. The clock moves to the last keystroke plus
    /// 11 s (quiet period 10 s, plus 1) and the wake is released: the gate
    /// reads `possibleDraft`, nothing is written over `b`, and no schedule
    /// is left (`possibleDraft` is not retryable).
    ///
    /// Deviation from the plan's DN2 fixture, on purpose: the plan holds the
    /// wake across the keys and the prompt. A message queued before A's
    /// `/deliver` `UserPromptSubmit` is offered by it and confirmed by the
    /// `Stop`, so the wake would find nothing waiting and write nothing on
    /// base too. Queuing after the turn keeps the row discriminating.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; retry `possibleDraft` (a schedule is left).
    @Test func dn2TheAutomaticWakeDoesNotTypeOverADraftTypedBeforeTheSubmit() async throws {
        let h = try await HeldHarness.make()
        defer { h.stop() }
        let bert = h.fixture.bert
        h.fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        press(bert, [0x61])
        press(bert, Self.cr)
        press(bert, [0x62])
        let k = try #require(bert.lastKeystrokeAt, "premise: the last keystroke was stamped")
        try h.fixture.deliver("UserPromptSubmit", from: bert, prompt: "the human's own prompt", acceptedAt: h.clock.now)
        hook(bert, "UserPromptSubmit", "A")
        hook(bert, "Stop", "A")
        try h.fixture.deliver("Stop", from: bert, acceptedAt: h.clock.now)
        try #require(bert.attention(at: h.clock.now) == .done || bert.attention(at: h.clock.now) == .idle, "premise: the turn ended on the attention route")
        try #require(h.fixture.workspace.scheduledAutoDelivers[bert.id] == nil, "premise: nothing was waiting at the Stop, so nothing is scheduled yet")

        let id = try h.fixture.queue(from: h.fixture.alice, to: bert, body: "wake me")
        let s0 = try #require(h.fixture.workspace.scheduledAutoDelivers[bert.id], "premise: the send scheduled the wake")
        let entered = await h.sleeper.entered(after: 0, task: s0.task, timerID: s0.id, purpose: .wake)
        let e0 = try #require(entered, "premise: the wake's real Task entered the held sleeper")
        try #require(e0.request.duration == .seconds(2), "premise: the first wake sleeps 2 s")
        h.clock.now = k.addingTimeInterval(11)
        h.sleeper.release(e0)
        await s0.task.value

        #expect(try h.fixture.bytes(bert) == [0x61, 0x0d, 0x62])
        #expect(h.fixture.workspace.scheduledAutoDelivers[bert.id] == nil)
        #expect(h.fixture.workspace.peerReleaseGate(paneID: bert.id) == .closed(.possibleDraft))
        #expect(h.fixture.workspace.messages.record(id)?.state == .queued)
    }

    // MARK: - DN4, DN5: Codex native nudge acknowledgements

    /// **Row DN4, SP1/SP2, Codex native nudge after a human prompt.** The
    /// Codex pane types `x`, Return; a human `UserPromptSubmit` and `Stop`
    /// follow (premise: the gate is open, so `x` was lifted). The human then
    /// types `b`. A native-queue nudge is submitted by Codex itself (no PTY
    /// write), and its `UserPromptSubmit` (the nudge line) and `Stop`
    /// arrive. Codex counts Return as a draft key: `x` = 1, Return = 2 and
    /// boundary 2, `b` = 3; the nudge acknowledges max(2, 2) = 2; 3 > 2. A
    /// manual "Deliver now" (a PTY write) is refused and the port holds only
    /// the human's keys.
    ///
    /// Base stamps `lastHumanPromptAt` on the nudge's processing and
    /// releases, typing the nudge onto `b`.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; stamp the boundary in `sendProgrammatically`.
    @Test func dn4ACodexNativeNudgeDoesNotAcknowledgeTypingAfterTheHumansReturn() async throws {
        let fixture = try await C.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        press(codex, [0x78])
        press(codex, Self.cr)
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: "the human's own prompt")
        try fixture.base.deliver("Stop", from: codex)
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .open, "premise: the human prompt lifted x and the Return")
        press(codex, [0x62])
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .closed(.possibleDraft), "premise: b is draft evidence before the nudge")
        try #require(try Self.kind(ofPrompt: P.nudgeLine) == .klasstermNudge, "premise: the nudge line classifies as a KlassTerm nudge")
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: P.nudgeLine)
        try fixture.base.deliver("Stop", from: codex)

        _ = try fixture.queue("after the native nudge")
        let outcome = fixture.workspace.releasePeerMessages(to: codex.id, inWindow: fixture.base.window, at: Date())
        #expect(outcome == .blocked(.possibleDraft))
        #expect(try fixture.base.bytes(codex) == [0x78, 0x0d, 0x62])
    }

    /// **Row DN5, SP1.** A Codex native nudge with no Return this
    /// generation: key `b`, then the nudge's `UserPromptSubmit` and `Stop`.
    /// Boundary nil, so the acknowledgement stays nil; `b` = 1 > max(0, 0).
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; treat a nil boundary as "everything typed".
    @Test func dn5ACodexNativeNudgeWithNoReturnAcknowledgesNothing() async throws {
        let fixture = try await C.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .open, "premise: the Codex pane is idle with no typing")
        press(codex, [0x62])
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .closed(.possibleDraft), "premise: b is draft evidence")
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: P.nudgeLine)
        try fixture.base.deliver("Stop", from: codex)
        #expect(fixture.workspace.peerReleaseGate(paneID: codex.id) == .closed(.possibleDraft))
        #expect(try fixture.base.bytes(codex) == [0x62])
    }

    // MARK: - DN6: the permit

    /// **Row DN6, Claude arm (the permit for DN1).** Draft `b`, then Return,
    /// then a human `UserPromptSubmit` and `Stop`: the gate opens. `b` = 1,
    /// boundary 1, acknowledgement 1; 1 > 1 is false. Regression guard,
    /// green on base and after the change.
    ///
    /// Production edit that makes this fail: never advance the
    /// acknowledgement; capture the boundary before incrementing for a
    /// Claude draft (impossible for Return, which Claude does not count, so
    /// in practice: ignore the boundary).
    @Test func dn6ClaudeADraftFollowedByReturnAndASubmitLiftsTheBlock() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        press(fixture.bert, [0x62])
        try #require(gate(fixture, fixture.bert) == .closed(.possibleDraft), "premise: b is draft evidence")
        press(fixture.bert, Self.cr)
        try humanTurn(fixture, fixture.bert, promptID: "B")
        #expect(gate(fixture, fixture.bert) == .open)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "permit")
        #expect(release(fixture, fixture.bert) == .released)
    }

    /// **Row DN6, Codex arm.** `b` = 1, Return = 2 and boundary 2,
    /// acknowledgement 2; 2 > 2 is false, so the gate opens. Regression
    /// guard, green on base and after the change.
    ///
    /// Production edit that makes this fail: capture the boundary for
    /// Claude panes only; capture it before incrementing (boundary 1 leaves
    /// Codex's own Return as a draft).
    @Test func dn6CodexADraftFollowedByReturnAndASubmitLiftsTheBlock() async throws {
        let fixture = try await C.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        press(codex, [0x62])
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .closed(.possibleDraft), "premise: b is draft evidence")
        press(codex, Self.cr)
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: "the human's own prompt")
        try fixture.base.deliver("Stop", from: codex)
        #expect(fixture.workspace.peerReleaseGate(paneID: codex.id) == .open)
    }

    // MARK: - DN7: unsent-nudge recovery

    /// **Row DN7, D3.** Release writes the nudge; an arrow key (`ESC[A`, a
    /// draft) arrives before the CR, so the CR is withheld and the nudge is
    /// unsent. The human presses Return; the nudge's `UserPromptSubmit` and
    /// `Stop` follow. Arrow = 1, Return boundary 1, the nudge acknowledges
    /// 1; 1 > 1 is false: the gate opens and the unsent mark is cleared. No
    /// programmatic CR was written. Regression guard, green on base too.
    ///
    /// Production edit that makes this fail: stop a `.klasstermNudge`
    /// prompt from acknowledging; stop it clearing `unsentNudgeSetAt`.
    @Test func dn7AHumanReturnOnAnUnsentNudgeLiftsTheArrowKeyPressedIntoIt() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "nudge me")
        try #require(release(fixture, fixture.bert) == .released, "premise: release wrote the nudge")
        press(fixture.bert, Self.arrowUp)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        try #require(fixture.workspace.unsentNudgeSetAt[fixture.bert.id] != nil, "premise: the arrow key withheld the CR and left the nudge unsent")
        try #require(gate(fixture, fixture.bert) == .closed(.possibleDraft), "premise: the arrow key is draft evidence")
        press(fixture.bert, Self.cr)
        try humanTurn(fixture, fixture.bert, promptID: "N", prompt: P.nudgeLine)

        #expect(gate(fixture, fixture.bert) == .open)
        #expect(fixture.workspace.unsentNudgeSetAt[fixture.bert.id] == nil)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + Self.arrowUp + Self.cr)
    }

    // MARK: - DN8, DN9: the counters

    /// **Row DN8, SP2.** Bert types `a`, Return, `b`: sequence 2, boundary
    /// 1 (the boundary differs from the sequence, so a stray stamp is
    /// visible). Then a programmatic CR, a programmatic nudge, and an
    /// emulator focus report (`ESC[I`) are written. Neither counter moves:
    /// only `sendFromKeyboard` counts.
    ///
    /// Production edit that makes this fail: stamp the boundary (or count a
    /// draft) in `sendProgrammatically` or `sendEmulatorReport`.
    @Test func dn8ProgrammaticWritesAndEmulatorReportsMoveNeitherCounter() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        let two: UInt64 = 2
        let one: UInt64? = 1
        press(bert, [0x61])
        press(bert, Self.cr)
        press(bert, [0x62])
        #expect(bert.draftKeystrokeSequence == two, "keyboard: a and b are drafts, Return is not (Claude)")
        #expect(bert.submitBoundaryDraftSequence == one, "keyboard: the Return recorded boundary 1")

        bert.sendProgrammatically(Self.cr[...])
        bert.sendProgrammatically(P.nudgeBytes[...])
        bert.sendEmulatorReport([0x1b, 0x5b, 0x49])
        let typed: [UInt8] = [0x61, 0x0d, 0x62]
        let focusReport: [UInt8] = [0x1b, 0x5b, 0x49]
        let written: [UInt8] = typed + Self.cr + P.nudgeBytes + focusReport
        #expect(try fixture.bytes(bert) == written, "premise: all three writes reached the port")
        #expect(bert.draftKeystrokeSequence == two, "programmatic and emulator writes count no draft")
        #expect(bert.submitBoundaryDraftSequence == one, "a programmatic CR records no boundary")
    }

    /// **Row DN9, Claude arm.** The counter table on a freshly spawned
    /// Claude pane (spawn sequence 0). Each step is sequence/boundary after
    /// the slice: `a` 1/nil; `0x0d` 1/1; `b` 2/1; `ESC[13u` 2/2; `ESC[Z`
    /// 2/2; `ESC[9;2u` 2/2; one slice `c\r` 3/2 (a two-byte slice is a
    /// draft, not a Return).
    ///
    /// Production edit that makes this fail: count Return or Shift-Tab as a
    /// Claude draft; record the boundary for Shift-Tab; record it for a
    /// slice that merely contains `0x0d`; skip the spawn stamp.
    @Test func dn9ClaudeCounterTable() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let s = fixture.bert
        let zero: UInt64? = 0
        let one: UInt64? = 1
        let two: UInt64? = 2
        #expect(s.draftSequenceAtSpawn == zero, "a fresh spawn stamps sequence 0")
        #expect(s.draftKeystrokeSequence == 0, "no key yet")
        #expect(s.submitBoundaryDraftSequence == nil, "no Return yet")

        press(s, [0x61])
        #expect(s.draftKeystrokeSequence == 1, "a: sequence 1")
        #expect(s.submitBoundaryDraftSequence == nil, "a: no boundary")
        press(s, Self.cr)
        #expect(s.draftKeystrokeSequence == 1, "CR: sequence stays 1")
        #expect(s.submitBoundaryDraftSequence == one, "CR: boundary 1")
        press(s, [0x62])
        #expect(s.draftKeystrokeSequence == 2, "b: sequence 2")
        #expect(s.submitBoundaryDraftSequence == one, "b: boundary stays 1")
        press(s, Self.kittyReturn)
        #expect(s.draftKeystrokeSequence == 2, "kitty Return: sequence stays 2")
        #expect(s.submitBoundaryDraftSequence == two, "kitty Return: boundary 2")
        press(s, Self.shiftTab)
        #expect(s.draftKeystrokeSequence == 2, "Shift-Tab: sequence stays 2")
        #expect(s.submitBoundaryDraftSequence == two, "Shift-Tab: boundary stays 2")
        press(s, Self.kittyShiftTab)
        #expect(s.draftKeystrokeSequence == 2, "kitty Shift-Tab: sequence stays 2")
        #expect(s.submitBoundaryDraftSequence == two, "kitty Shift-Tab: boundary stays 2")
        press(s, [0x63, 0x0d])
        #expect(s.draftKeystrokeSequence == 3, "c CR in one slice: sequence 3")
        #expect(s.submitBoundaryDraftSequence == two, "c CR in one slice: boundary stays 2")
    }

    /// **Review finding 8, Claude Shift-Tab records no boundary.** `a`, CR
    /// (boundary 1), `b` (sequence 2), then Shift-Tab: the boundary must stay
    /// 1, not move to 2. Unlike the `dn9ClaudeCounterTable` Shift-Tab step,
    /// the sequence here (2) differs from the boundary (1), so a recorded
    /// boundary is visible.
    ///
    /// Production edit that makes this fail (PaneSession.sendFromKeyboard):
    /// `if kind == .submit {` becomes `if kind == .submit || kind ==
    /// .modeToggle {`.
    @Test func dn9ClaudeShiftTabAfterADraftRecordsNoBoundary() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let s = fixture.bert
        let one: UInt64? = 1
        press(s, [0x61])
        press(s, Self.cr)
        press(s, [0x62])
        try #require(s.draftKeystrokeSequence == 2, "premise: a and b counted, Return did not")
        try #require(s.submitBoundaryDraftSequence == one, "premise: the Return recorded boundary 1")
        press(s, Self.shiftTab)
        #expect(s.draftKeystrokeSequence == 2, "Shift-Tab: sequence stays 2")
        #expect(s.submitBoundaryDraftSequence == one, "Shift-Tab: boundary stays 1, not 2")
    }

    /// **Row DN9, Codex arm.** A freshly spawned Codex pane (spawn sequence
    /// 0) counts every key, and the boundary includes the Return itself
    /// (increment first, then record): `a` 1/nil; `0x0d` 2/2; `ESC[13u`
    /// 3/3; `ESC[Z` 4/3.
    ///
    /// Production edit that makes this fail: record the boundary before
    /// incrementing; record it for Claude panes only; exempt Return or
    /// Shift-Tab from the Codex count.
    @Test func dn9CodexCounterTable() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let s = fixture.workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Dana", workstreamID: fixture.alpha, cli: .codex, select: false)
        try #require(s.state == .running, "premise: the Codex pane is running")
        try #require(s.cli == .codex, "premise: the pane is a Codex pane")
        let zero: UInt64? = 0
        let two: UInt64? = 2
        let three: UInt64? = 3
        #expect(s.draftSequenceAtSpawn == zero, "a fresh spawn stamps sequence 0")

        press(s, [0x61])
        #expect(s.draftKeystrokeSequence == 1, "a: sequence 1")
        #expect(s.submitBoundaryDraftSequence == nil, "a: no boundary")
        press(s, Self.cr)
        #expect(s.draftKeystrokeSequence == 2, "CR: sequence 2 (Codex counts Return)")
        #expect(s.submitBoundaryDraftSequence == two, "CR: boundary 2, including the Return")
        press(s, Self.kittyReturn)
        #expect(s.draftKeystrokeSequence == 3, "kitty Return: sequence 3")
        #expect(s.submitBoundaryDraftSequence == three, "kitty Return: boundary 3")
        press(s, Self.shiftTab)
        #expect(s.draftKeystrokeSequence == 4, "Shift-Tab: sequence 4 (Codex counts it)")
        #expect(s.submitBoundaryDraftSequence == three, "Shift-Tab: boundary stays 3")
    }

    // MARK: - DN10, DN11, DN12: unrecognised submits and generations

    /// **Row DN10, R-N2, behaviour change.** A submit made with kitty
    /// keypad Enter (`ESC[57414u`, 8 bytes, a draft by the length rule) is
    /// not a recognised Return. Key `a`, that slice, a human
    /// `UserPromptSubmit` and `Stop`: `a` = 1, keypad = 2, boundary nil,
    /// acknowledgement nil; 2 > 0, so the gate stays `possibleDraft`. The
    /// paired permit, same body: a later prompt submitted with a recognised
    /// Return (boundary 2, acknowledgement 2) opens it.
    ///
    /// Base lifts on any processed submit.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; treat any slice ending in `u` as a submit.
    @Test func dn10ASubmitWithoutARecognisedReturnKeepsTheBlockUntilOneIs() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(Self.kittyKeypadEnter.count == 8, "premise: keypad Enter is 8 bytes")
        try #require(ComposerKeystroke.classify(Self.kittyKeypadEnter[...]) == .draft, "premise: keypad Enter classifies as a draft")
        press(fixture.bert, [0x61])
        press(fixture.bert, Self.kittyKeypadEnter)
        try humanTurn(fixture, fixture.bert, promptID: "K")
        #expect(gate(fixture, fixture.bert) == .closed(.possibleDraft), "an unrecognised submit acknowledges nothing")

        press(fixture.bert, Self.cr)
        try humanTurn(fixture, fixture.bert, promptID: "R")
        #expect(gate(fixture, fixture.bert) == .open, "permit: a recognised Return and a submit lift it")
    }

    /// **Row DN11, generation.** Generation 1: `a`, Return, its prompt and
    /// `Stop`. Restart. Generation 2 completes a turn (premise: open, the
    /// spawn stamp covers generation 1's keys), then Bert types `b` and a
    /// human `UserPromptSubmit` arrives with no new Return, then the
    /// generation-2 `Stop`. Spawn sequence 1; acknowledgement max(nil,
    /// boundary 1) = 1; `b` = 2 > max(1, 1).
    ///
    /// Base lifts on any processed submit.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; reset the boundary to "everything" on respawn.
    @Test func dn11AGenerationOneReturnDoesNotCoverAGenerationTwoDraft() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        press(bert, [0x61])
        press(bert, Self.cr)
        try fixture.deliver("UserPromptSubmit", from: bert, prompt: "generation one")
        try fixture.deliver("Stop", from: bert)
        try #require(gate(fixture, bert) == .open, "premise: generation 1's prompt lifted a")

        let port = try fixture.port(bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        bert.restart()
        try #require(bert.state == .running, "premise: respawned")
        try fixture.deliver("Stop", from: bert, attempt: 2)
        try #require(gate(fixture, bert) == .open, "premise: generation 2 completed a turn and nothing is typed in it")

        press(bert, [0x62])
        try fixture.deliver("UserPromptSubmit", from: bert, prompt: "generation two, no Return seen", attempt: 2)
        try fixture.deliver("Stop", from: bert, attempt: 2)
        #expect(gate(fixture, bert) == .closed(.possibleDraft))
    }

    /// **Row DN12, D2, spawn baseline.** `a` in generation 1, never
    /// acknowledged (premise: `possibleDraft`). Restart; generation 2's
    /// `Stop`: 1 > max(spawn 1, nil) is false, so the gate opens.
    /// Regression guard, green on base too.
    ///
    /// Production edit that makes this fail: ignore the spawn sequence in
    /// `possibleDraft`; skip stamping `draftSequenceAtSpawn` at spawn.
    @Test func dn12ARespawnCoversTheEarlierGenerationsDraft() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        press(bert, [0x61])
        try #require(gate(fixture, bert) == .closed(.possibleDraft), "premise: a is draft evidence in generation 1")

        let port = try fixture.port(bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        bert.restart()
        try #require(bert.state == .running, "premise: respawned")
        try fixture.deliver("Stop", from: bert, attempt: 2)
        #expect(gate(fixture, bert) != .closed(.possibleDraft))
        #expect(gate(fixture, bert) == .open)
    }

    // MARK: - DN13, DN14, DN15: prompts that never acknowledge

    /// **Row DN13, SP5.** `/model` typed as six slices then Return (a local
    /// command, no `UserPromptSubmit`): sequence 6, boundary 6. A main
    /// scheduled-prompt `UserPromptSubmit` and `Stop` follow: scheduled
    /// prompts never acknowledge, so 6 > 0 keeps `possibleDraft`. Paired
    /// permit, same body: a human prompt then acknowledges boundary 6 and
    /// the gate opens. Green on base (base never stamps for a scheduled
    /// prompt); a mutation guard for the new rule.
    ///
    /// Production edit that makes this fail: drop `!scheduledSubmit` from
    /// the acknowledgement.
    @Test func dn13AScheduledSubmitDoesNotAcknowledgeTheBoundary() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        for byte in Array("/model".utf8) { press(bert, [byte]) }
        press(bert, Self.cr)
        let occurrence = PeerMessageID(rawValue: UUID())
        let scheduled = PromptScheduleDeliveryFixture.nudge(occurrence)
        try #require(try Self.kind(ofPrompt: scheduled) == .scheduledPrompt(occurrence), "premise: the prompt classifies as a scheduled prompt")
        try humanTurn(fixture, bert, promptID: "S", prompt: scheduled)
        #expect(gate(fixture, bert) == .closed(.possibleDraft), "a scheduled submit acknowledges nothing")

        try humanTurn(fixture, bert, promptID: "H")
        #expect(gate(fixture, bert) == .open, "permit: a human prompt acknowledges the same boundary")
    }

    /// **Row DN14, SP5.** `a`, Return, then a `UserPromptSubmit` that is a
    /// task notification (arm 1) or carries no `prompt` (arm 2, unknown),
    /// then `Stop`: neither acknowledges, so `a` = 1 > 0 keeps
    /// `possibleDraft`. Paired permit, same body: a human prompt opens it.
    /// Green on base; a mutation guard for the new rule.
    ///
    /// Production edit that makes this fail: let `.taskNotification` or
    /// `.unknown` acknowledge (widen the kind check).
    @Test(arguments: ["taskNotification", "unknown"])
    func dn14TaskNotificationAndUnknownPromptsDoNotAcknowledge(arm: String) async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        press(bert, [0x61])
        press(bert, Self.cr)
        if arm == "taskNotification" {
            let prompt = "<task-notification>agent finished</task-notification>"
            try #require(try Self.kind(ofPrompt: prompt) == .taskNotification, "premise: the prompt classifies as a task notification")
            try fixture.deliver("UserPromptSubmit", from: bert, prompt: prompt)
        } else {
            let sessionID = try #require(bert.claudeSessionID, "premise: Bert has a session id")
            let body = try JSONEncoder().encode([
                "hook_event_name": "UserPromptSubmit",
                "cwd": bert.identity.folderPath,
                "session_id": sessionID.uuidString,
            ])
            try #require(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: body) == .unknown, "premise: a body with no prompt classifies as unknown")
            try fixture.deliver("UserPromptSubmit", from: bert, rawBody: body)
        }
        try fixture.deliver("Stop", from: bert)
        #expect(gate(fixture, bert) == .closed(.possibleDraft))

        try fixture.deliver("UserPromptSubmit", from: bert, prompt: "the human's own prompt")
        try fixture.deliver("Stop", from: bert)
        #expect(gate(fixture, bert) == .open, "permit: a human prompt acknowledges the same boundary")
    }

    /// **Row DN15, SP5.** A human release writes the nudge and its CR. Bert
    /// then types `a` and Return. The nudge's `UserPromptSubmit` arrives
    /// off-main (worktree cwd, fresh session id): it clears the pending
    /// stamp (existing W23a behaviour) and acknowledges nothing, so `a` = 1
    /// > 0 keeps `possibleDraft`. Green on base; a mutation guard.
    ///
    /// Production edit that makes this fail: advance the acknowledgement in
    /// the off-main clearer.
    @Test func dn15AnOffMainNudgeSubmitDoesNotAcknowledge() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        let wt = try fixture.worktreeCWD(bert)
        _ = try fixture.queue(from: fixture.alice, to: bert, body: "nudge me")
        try #require(release(fixture, bert) == .released, "premise: release wrote the nudge")
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
        try #require(try fixture.bytes(bert) == P.nudgeBytes + Self.cr, "premise: the nudge and its CR were written")
        try #require(fixture.workspace.nudgePendingSince[bert.id] != nil, "premise: the nudge is pending")
        press(bert, [0x61])
        press(bert, Self.cr)
        try #require(gate(fixture, bert) == .closed(.possibleDraft), "premise: a is draft evidence")

        let answer = try fixture.deliver("UserPromptSubmit", from: bert, prompt: P.nudgeLine, cwd: wt, sessionID: UUID())
        #expect(answer.offered.isEmpty, "off-main offers nothing")
        #expect(fixture.workspace.nudgePendingSince[bert.id] == nil, "positive: the off-main clearer ran")
        #expect(gate(fixture, bert) == .closed(.possibleDraft))
    }

    // MARK: - DN16: the accepted residual

    /// **Row DN16, residual R-N1, pinned.** `a`, Return (A), `b`, Return
    /// (B), then a late `UserPromptSubmit` for A and its `Stop`. The
    /// newest Return (boundary 2) covers `b`: acknowledgement 2; 2 > 2 is
    /// false. A Return that did not submit still counts as a boundary.
    /// Green on base (base over-acknowledges) and after the change.
    ///
    /// RESIDUAL PIN, not a discriminating test: no edit of current code
    /// fails it short of the rejected per-prompt boundary queue. It pins the
    /// accepted residual R-N1 (a late acknowledgement is covered by the
    /// newest Return) so a change to it is a deliberate decision.
    ///
    /// Production edit that makes this fail: acknowledge only up to the
    /// boundary of the prompt being acknowledged (a per-prompt boundary
    /// queue), which this plan rejects.
    @Test func dn16TheNewestReturnCoversEarlierDraftsForALateAcknowledgement() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        press(bert, [0x61])
        press(bert, Self.cr)
        press(bert, [0x62])
        press(bert, Self.cr)
        try humanTurn(fixture, bert, promptID: "A")
        #expect(gate(fixture, bert) != .closed(.possibleDraft))
        #expect(gate(fixture, bert) == .open)
    }

    // MARK: - DN17, DN18: the pure rules

    /// **Row DN17, the pure predicate (rewrite of Amendment 3's
    /// `aKeystrokeAtTheBaselineInstantIsNotADraft`).** `draft > max(spawn
    /// ?? 0, acknowledged ?? 0)`, with both guarded inputs combining:
    /// (5,5,nil) false; (6,5,nil) true; (8,9,7) false (spawn is the larger);
    /// (6,5,7) false (acknowledged is the larger); (8,5,7) true; (0,nil,nil)
    /// false; (1,nil,nil) true; (3,nil,3) false (equal is not later).
    ///
    /// Production edit that makes this fail: `>` to `>=`; read only one of
    /// the two baselines; treat nil as a value other than 0.
    @Test func dn17IsPossibleDraftComparesAgainstTheLargerBaseline() {
        #expect(!PeerReleaseGate.isPossibleDraft(draftSequence: 5, spawnSequence: 5, acknowledgedSequence: nil))
        #expect(PeerReleaseGate.isPossibleDraft(draftSequence: 6, spawnSequence: 5, acknowledgedSequence: nil))
        #expect(!PeerReleaseGate.isPossibleDraft(draftSequence: 8, spawnSequence: 9, acknowledgedSequence: 7))
        #expect(!PeerReleaseGate.isPossibleDraft(draftSequence: 6, spawnSequence: 5, acknowledgedSequence: 7))
        #expect(PeerReleaseGate.isPossibleDraft(draftSequence: 8, spawnSequence: 5, acknowledgedSequence: 7))
        #expect(!PeerReleaseGate.isPossibleDraft(draftSequence: 0, spawnSequence: nil, acknowledgedSequence: nil))
        #expect(PeerReleaseGate.isPossibleDraft(draftSequence: 1, spawnSequence: nil, acknowledgedSequence: nil))
        #expect(!PeerReleaseGate.isPossibleDraft(draftSequence: 3, spawnSequence: nil, acknowledgedSequence: 3))
    }

    /// **Row DN18, SP3, the pure acknowledgement step.** `max(current,
    /// boundary)` with nil as "no value": (nil,nil) nil; (nil,4) 4; (3,nil)
    /// 3; (5,3) 5 (never moves back); (3,5) 5.
    ///
    /// Production edit that makes this fail: assign the boundary instead of
    /// taking the max; let a nil boundary clear the acknowledgement.
    @Test func dn18AdvancedAcknowledgementNeverMovesBackwards() {
        let none: UInt64? = nil
        let three: UInt64? = 3
        let four: UInt64? = 4
        let five: UInt64? = 5
        #expect(PeerReleaseGate.advancedAcknowledgement(current: nil, submitBoundary: nil) == none)
        #expect(PeerReleaseGate.advancedAcknowledgement(current: nil, submitBoundary: 4) == four)
        #expect(PeerReleaseGate.advancedAcknowledgement(current: 3, submitBoundary: nil) == three)
        #expect(PeerReleaseGate.advancedAcknowledgement(current: 5, submitBoundary: 3) == five)
        #expect(PeerReleaseGate.advancedAcknowledgement(current: 3, submitBoundary: 5) == five)
    }

    // MARK: - DN19: the source seam

    /// The body of the first `func <name>(` in `text`, braces matched.
    /// Throws when the function or its closing brace is missing.
    private static func body(ofFunction name: String, in text: String) throws -> Substring {
        let start = try #require(text.range(of: "func \(name)("), "the function is declared")
        let open = try #require(text[start.upperBound...].firstIndex(of: "{"), "the function has a body")
        var depth = 0
        var index = open
        var close: String.Index?
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 {
                    close = index
                    break
                }
            }
            index = text.index(after: index)
        }
        let end = try #require(close, "the function's body closes")
        return text[open...end]
    }

    /// **Row DN19, SP4 and SP1 (rewrite of Amendment 3's
    /// `theWorkspaceDraftPredicateIsTheGateSeam`).** In
    /// `PaneWorkspace+PeerRelease.swift`, comments stripped:
    /// `possibleDraft(paneID:session:)` decides through
    /// `PeerReleaseGate.isPossibleDraft(draftSequence:
    /// session.draftKeystrokeSequence` (the combined spelling, so a label
    /// alone cannot satisfy it), makes no comparison of its own, and reads
    /// neither the draft clock nor `keystrokeCount`.
    /// `handlePeerReleaseSideEffects` reads `session.submitBoundaryDraftSequence`
    /// and calls `PeerReleaseGate.advancedAcknowledgement(`, and never
    /// assigns `= session.draftKeystrokeSequence`. Non-vacuity: both bodies
    /// are found and non-empty, and the side-effects body is the one that
    /// handles `UserPromptSubmit`.
    ///
    /// Production edit that makes this fail: a private comparison in
    /// `possibleDraft`, or passing `session.keystrokeCount`; acknowledging
    /// with `= session.draftKeystrokeSequence`; assigning the boundary
    /// without `advancedAcknowledgement`.
    @Test func dn19TheWorkspaceDecidesThroughTheSequenceSeam() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("KlassTerm/Workspace/PaneWorkspace+PeerRelease.swift")
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))

        let draft = try Self.body(ofFunction: "possibleDraft", in: text)
        try #require(draft.count > 2, "possibleDraft's body is not empty")
        #expect(draft.contains("PeerReleaseGate.isPossibleDraft(draftSequence: session.draftKeystrokeSequence"))
        #expect(!draft.contains(" > "))
        #expect(!draft.contains(" >= "))
        #expect(!draft.contains("draftKeystrokeAt"))
        #expect(!draft.contains("keystrokeCount"))

        let effects = try Self.body(ofFunction: "handlePeerReleaseSideEffects", in: text)
        try #require(effects.count > 2, "handlePeerReleaseSideEffects's body is not empty")
        try #require(effects.contains("\"UserPromptSubmit\""), "premise: the scanned body handles UserPromptSubmit")
        #expect(effects.contains("session.submitBoundaryDraftSequence"))
        #expect(effects.contains("PeerReleaseGate.advancedAcknowledgement("))
        #expect(!effects.contains("= session.draftKeystrokeSequence"))
    }

    // MARK: - DN20: the unverified Codex release event (fail-safe pin)

    /// **Row DN20, UNVERIFIED (manual check MC-DI1), fail-safe pinned.** On
    /// a Codex pane a functional-key release report after Return
    /// (`ESC[1;1:3A`, 8 bytes) is a draft after the boundary: Return = 1
    /// and boundary 1, release = 2; a human `UserPromptSubmit` and `Stop`
    /// acknowledge 1; 2 > 1 keeps `possibleDraft`. If Codex sends such
    /// reports after every Return, its submits stall delivery, which is the
    /// fail-safe direction MC-DI1 decides.
    ///
    /// Base lifts on any processed submit.
    ///
    /// Production edit that makes this fail: acknowledge to the current
    /// draft sequence; exempt kitty release events from the draft count.
    @Test func dn20ACodexReleaseEventAfterReturnStaysADraft() async throws {
        let fixture = try await C.make()
        defer { fixture.stop() }
        let codex = fixture.codex
        try #require(ComposerKeystroke.classify(Self.arrowUpRelease[...]) == .draft, "premise: the release report classifies as a draft")
        try #require(fixture.workspace.peerReleaseGate(paneID: codex.id) == .open, "premise: the Codex pane is idle with no typing")
        press(codex, Self.cr)
        press(codex, Self.arrowUpRelease)
        try fixture.base.deliver("UserPromptSubmit", from: codex, prompt: "the human's own prompt")
        try fixture.base.deliver("Stop", from: codex)
        #expect(fixture.workspace.peerReleaseGate(paneID: codex.id) == .closed(.possibleDraft))
    }
}
