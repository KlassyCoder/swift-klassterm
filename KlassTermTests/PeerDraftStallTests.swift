import Foundation
import Testing
@testable import KlassTerm

/// Peer draft stall, end to end through the production workspace: the
/// release gate's `possibleDraft` reads the draft clock (a lone Return or
/// Shift-Tab no longer stalls delivery, every other key still does), an
/// unsent nudge survives those two keys, and the 150 ms CR continuation
/// never writes after any human keystroke typed since the nudge.
///
/// Every test drives `PeerReleaseFixture` synchronously after `make()`, so
/// neither real continuation (150 ms, 2 s) runs between its steps; the
/// tests call the two `...ForTesting` entry points instead. Bytes are read
/// off the pane's `FakeChildProcessPort`; the nudge is
/// `PeerReleaseFixture.nudgeLine`, written out independently of
/// `PeerMessageText`. Where the 10 s quiet period would mask the gate, the
/// test reads back the keystroke instant `k` and sets
/// `workspace.attention.now` to `k + 11` (10 s quiet period plus 1).
@MainActor
@Suite("Peer draft stall: draft clock, unsent nudge, and the CR gap")
struct PeerDraftStallTests {
    private typealias P = PeerReleaseFixture

    private static let cr: [UInt8] = [0x0d]
    private static let st: [UInt8] = [0x1b, 0x5b, 0x5a]
    private static let stk: [UInt8] = [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75]

    private func release(_ fixture: P, _ session: PaneSession, at now: Date? = nil) -> PeerReleaseOutcome {
        fixture.workspace.releasePeerMessages(to: session.id, inWindow: fixture.window, at: now ?? Date())
    }

    private func gate(_ fixture: P, _ session: PaneSession) -> PeerReleaseGateResult {
        fixture.workspace.peerReleaseGate(paneID: session.id)
    }

    private func hook(_ session: PaneSession, _ name: String, _ promptID: String) {
        session.applyHookEvent(HookEvent(hookEventName: name, promptID: promptID))
    }

    /// Moves the injected attention clock past the quiet period measured
    /// from `session`'s last keystroke.
    private func passQuietPeriod(_ fixture: P, _ session: PaneSession) throws {
        let k = try #require(session.lastKeystrokeAt, "premise: the pane has a keystroke to measure the quiet period from")
        fixture.workspace.attention.now = { k.addingTimeInterval(11) }
    }

    /// The RG5 setup: a released nudge whose CR found the pane at a stale
    /// needs-you, so it was withheld and the nudge is left unsent; the
    /// visit then clears needs-you. Premise: release reads
    /// `.blocked(.nudgeUnsent)` and only the nudge is on the port.
    private func leaveAnUnsentNudge(_ fixture: P, on session: PaneSession) throws {
        _ = try fixture.queue(from: fixture.alice, to: session, body: "stuck")
        try #require(release(fixture, session) == .released, "premise: the release went through")
        try fixture.raiseIdleNeedsYou(session)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: session.id)
        fixture.workspace.selectPane(id: session.id)
        try #require(session.attention == .idle, "premise: the visit cleared needs-you")
        try #require(release(fixture, session) == .blocked(.nudgeUnsent), "premise: the nudge is unsent")
        try #require(try fixture.bytes(session) == P.nudgeBytes, "premise: only the nudge was written")
    }

    // MARK: - R15

    /// **Row R15, the range rule.** A letter typed BEFORE the human's own
    /// submitted prompt is below the baseline; a Return after the turn is
    /// not a draft; together they leave the gate `.open`. Premise: after the
    /// prompt and its `Stop`, before the Return, the gate is already open
    /// (the letter was lifted), so the Return alone decides the final
    /// reading.
    ///
    /// Production edit that makes this fail: let a non-draft keystroke
    /// re-stamp the draft clock (it would revive the earlier letter's
    /// evidence past the baseline); keep `possibleDraft` on
    /// `lastKeystrokeAt`.
    ///
    /// Rewritten for Delivery Input Safety: a Return now precedes the
    /// submit, because a prompt acknowledges only keys up to the newest
    /// keyboard Return (Claude: `a` = 1, Return boundary 1, acknowledgement
    /// 1). The trailing Return assertion is unchanged; under the new rule a
    /// Claude Return that counted as a draft would read 2 > 1 and fail it.
    /// Passes on base and after the change.
    @Test func aReturnAfterASubmittedPromptDoesNotReviveAnEarlierDraft() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.bert.sendFromKeyboard([0x61])
        try #require(gate(fixture, fixture.bert) == .closed(.possibleDraft), "premise: the letter is a draft before the prompt")
        fixture.bert.sendFromKeyboard(Self.cr[...])
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: "the human's own prompt")
        try fixture.deliver("Stop", from: fixture.bert)
        try #require(gate(fixture, fixture.bert) == .open, "premise: the submitted prompt lifted the letter")
        fixture.bert.sendFromKeyboard(Self.cr[...])
        #expect(gate(fixture, fixture.bert) == .open)
    }

    // MARK: - R37

    /// **Row R37.** After a turn, a lone Return leaves Bert's gate `.open`;
    /// the paired letter on Cleo closes hers as `.possibleDraft`. Premise:
    /// both gates are open before the key.
    ///
    /// Production edit that makes this fail: keep `possibleDraft` on
    /// `lastKeystrokeAt`; classify Return as a draft.
    @Test func aLoneReturnAfterATurnLeavesTheGateOpen() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(gate(fixture, fixture.bert) == .open, "premise: Bert's gate is open")
        try #require(gate(fixture, fixture.cleo) == .open, "premise: Cleo's gate is open")
        fixture.bert.sendFromKeyboard(Self.cr[...])
        fixture.cleo.sendFromKeyboard([0x61])
        #expect(gate(fixture, fixture.bert) == .open)
        #expect(gate(fixture, fixture.cleo) == .closed(.possibleDraft), "positive: a letter is still a draft")
    }

    // MARK: - R38, R39

    /// A permission prompt during a turn with a message queued mid-turn,
    /// answered with `answer`, then the turn's `Stop` on both routes and the
    /// quiet period passed. Returns after the scheduled continuation ran.
    private func answerAPermissionPrompt(_ fixture: P, with answer: [UInt8]) throws {
        let bert = fixture.bert
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        try fixture.deliver("UserPromptSubmit", from: bert)
        hook(bert, "UserPromptSubmit", "p")
        let id = try fixture.queue(from: fixture.alice, to: bert, body: "queued during the turn")
        try #require(fixture.workspace.messages.record(id)?.state == .queued, "premise: the message is queued")
        hook(bert, "PreToolUse", "p")
        hook(bert, "PermissionRequest", "p")
        try #require(bert.attention == .needsYou, "premise: the permission prompt raised needs-you")
        fixture.workspace.selectPane(id: bert.id)
        bert.sendFromKeyboard(answer[...])
        hook(bert, "Stop", "p")
        try fixture.deliver("Stop", from: bert)
        try #require(PeerReleaseGate.classify(bert.attention) == .atInputPrompt, "premise: the turn ended")
        try #require(fixture.workspace.scheduledAutoDelivers[bert.id] != nil, "premise: the Stop scheduled a wake")
        try passQuietPeriod(fixture, bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
    }

    /// **Row R38, the D2 residual pinned.** A permission prompt answered
    /// with the digit "2" still stalls: only the digit is on the port, the
    /// gate reads `.closed(.possibleDraft)`, and no retry is scheduled.
    /// Positive: R39 is the same sequence with Return and delivers.
    ///
    /// Production edit that makes this fail: exempt digits; retry a
    /// `possibleDraft` refusal (a schedule is left).
    @Test func aDigitPermissionAnswerStillStalls() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try answerAPermissionPrompt(fixture, with: [0x32])
        #expect(try fixture.bytes(fixture.bert) == [0x32])
        #expect(gate(fixture, fixture.bert) == .closed(.possibleDraft))
        #expect(fixture.workspace.scheduledAutoDelivers[fixture.bert.id] == nil)
    }

    /// **Row R39.** The same permission prompt confirmed with Return: after
    /// the turn's `Stop` and the quiet period, the nudge follows the
    /// Return, so the port holds `[0x0d] + nudge`.
    ///
    /// Production edit that makes this fail: keep `possibleDraft` on
    /// `lastKeystrokeAt` (only the Return is written).
    @Test func aPermissionPromptConfirmedWithReturnDelivers() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try answerAPermissionPrompt(fixture, with: Self.cr)
        #expect(try fixture.bytes(fixture.bert) == Self.cr + P.nudgeBytes)
    }

    // MARK: - R40

    /// **Row R40, SP9.** A genuine draft (`h`, `i`) typed after the turn
    /// blocks, unmasked by the quiet period: the port holds only the two
    /// letters, no retry is scheduled, and a release is
    /// `.blocked(.possibleDraft)`. Premise: the `Stop` had scheduled a wake.
    ///
    /// Production edit that makes this fail: retry `possibleDraft`
    /// (a schedule is left); exempt letters.
    @Test func aGenuineDraftBlocksAndIsNotRetried() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        _ = try fixture.queue(from: fixture.alice, to: bert, body: "draft")
        try fixture.deliver("Stop", from: bert)
        try #require(fixture.workspace.scheduledAutoDelivers[bert.id] != nil, "premise: the Stop scheduled a wake")
        bert.sendFromKeyboard([0x68])
        bert.sendFromKeyboard([0x69])
        try passQuietPeriod(fixture, bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert) == [0x68, 0x69])
        #expect(fixture.workspace.scheduledAutoDelivers[bert.id] == nil)
        #expect(release(fixture, bert) == .blocked(.possibleDraft))
    }

    // MARK: - R41

    /// **Row R41.** Shift-Tab after a turn, legacy on Bert and kitty on
    /// Cleo: both gates stay `.open`. Premise: both open before the key.
    /// Positive for the same panes: R37's letter on Cleo closes the gate.
    ///
    /// Production edit that makes this fail: drop either Shift-Tab form
    /// from the exempt set; keep `possibleDraft` on `lastKeystrokeAt`.
    @Test func shiftTabAfterATurnLeavesTheGateOpen() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(gate(fixture, fixture.bert) == .open, "premise: Bert's gate is open")
        try #require(gate(fixture, fixture.cleo) == .open, "premise: Cleo's gate is open")
        fixture.bert.sendFromKeyboard(Self.st[...])
        fixture.cleo.sendFromKeyboard(Self.stk[...])
        #expect(gate(fixture, fixture.bert) == .open)
        #expect(gate(fixture, fixture.cleo) == .open)
    }

    // MARK: - R42, R43, R44

    /// **Rows R42, R43, R44, residuals pinned.** Esc Esc Return (history
    /// restore), `/model` typed one byte per call then Return, and a letter
    /// then Backspace each close the gate as `.possibleDraft`: the Esc, the
    /// letters, and the Backspace are drafts, and the Return does not undo
    /// them. Premise: the gate is open before the keys. Positive: R37 shows
    /// the lone Return leaves it open.
    ///
    /// Production edit that makes this fail: exempt Esc; let a Return clear
    /// the draft clock; exempt Backspace.
    @Test(arguments: [
        ("Esc Esc Return", [[0x1b], [0x1b], [0x0d]] as [[UInt8]]),
        ("/model Return", [[0x2f], [0x6d], [0x6f], [0x64], [0x65], [0x6c], [0x0d]] as [[UInt8]]),
        ("a Backspace", [[0x61], [0x7f]] as [[UInt8]]),
    ])
    func residualKeySequencesStillBlock(_ name: String, _ slices: [[UInt8]]) async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try #require(gate(fixture, fixture.bert) == .open, "premise: the gate is open")
        for slice in slices {
            fixture.bert.sendFromKeyboard(slice[...])
        }
        #expect(try fixture.bytes(fixture.bert) == slices.flatMap { $0 }, "positive: every key reached the child")
        #expect(gate(fixture, fixture.bert) == .closed(.possibleDraft))
    }

    // MARK: - R45

    /// **Row R45, D8.** A human Return inside the 150 ms gap after a
    /// released nudge: KlassTerm writes no CR of its own, so the port holds
    /// the nudge and exactly one `0x0d` (the human's); the gate reads
    /// `.closed(.nudgeUnsent)`. When the Return's own `UserPromptSubmit`
    /// (the nudge line) arrives, the gate opens.
    ///
    /// Production edit that makes this fail: drop the keystroke-count check
    /// in the CR continuation (a second CR is written); test the draft
    /// clock instead of the counter (the Return slips through); keep
    /// `possibleDraft` on `lastKeystrokeAt` (the gate reads
    /// `.possibleDraft`).
    @Test func aHumanReturnInTheGapCancelsKlassTermsCR() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "gap return")
        try #require(release(fixture, fixture.bert) == .released, "premise: the nudge was written")
        fixture.bert.sendFromKeyboard(Self.cr[...])
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + Self.cr)
        #expect(gate(fixture, fixture.bert) == .closed(.nudgeUnsent))
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: P.nudgeLine)
        #expect(gate(fixture, fixture.bert) == .open, "positive: the submitted nudge acknowledges it")
    }

    // MARK: - R90

    /// **Row R90, SP5.** With a nudge left unsent, a lone Shift-Tab (legacy
    /// or kitty) does not clear it: the gate reads `.closed(.nudgeUnsent)`.
    /// Auto-deliver, past the quiet period, writes nothing more (no second
    /// nudge onto the first) and leaves no retry.
    ///
    /// Production edit that makes this fail: leave `isNudgeUnsent` on
    /// `lastKeystrokeAt` (the Shift-Tab clears it and a second nudge is
    /// typed after the first); retry a `nudgeUnsent` refusal.
    @Test(arguments: [
        ("legacy Shift-Tab", [0x1b, 0x5b, 0x5a] as [UInt8]),
        ("kitty Shift-Tab", [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75] as [UInt8]),
    ])
    func shiftTabDoesNotClearAnUnsentNudge(_ name: String, _ key: [UInt8]) async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        try leaveAnUnsentNudge(fixture, on: bert)
        bert.sendFromKeyboard(key[...])
        #expect(gate(fixture, bert) == .closed(.nudgeUnsent))
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        try fixture.deliver("Stop", from: bert)
        try #require(fixture.workspace.scheduledAutoDelivers[bert.id] != nil, "premise: the Stop scheduled a wake")
        try passQuietPeriod(fixture, bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert) == P.nudgeBytes + key)
        #expect(fixture.workspace.scheduledAutoDelivers[bert.id] == nil)
    }

    // MARK: - R91

    /// **Row R91, SP7.** The human's Return in the gap submits the composer,
    /// and its `UserPromptSubmit` (the nudge line) is processed before the
    /// CR continuation runs. KlassTerm writes no CR (port: nudge + the
    /// human's one `0x0d`), leaves no unsent mark, and the gate is open.
    ///
    /// Production edit that makes this fail: drop the keystroke-count check
    /// (the continuation finds an open gate and writes a second CR); set
    /// `unsentNudge` unconditionally on a cancelled CR (the gate reads
    /// `.closed(.nudgeUnsent)` over an empty composer).
    @Test func anAcknowledgedSubmissionCancelsTheCRWithoutMarkingUnsent() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "acknowledged")
        try #require(release(fixture, fixture.bert) == .released, "premise: the nudge was written")
        fixture.bert.sendFromKeyboard(Self.cr[...])
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: P.nudgeLine)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + Self.cr)
        #expect(fixture.workspace.unsentNudgeSetAt[fixture.bert.id] == nil)
        #expect(gate(fixture, fixture.bert) == .open)
    }

    // MARK: - R92

    /// **Row R92.** A Shift-Tab in the gap: no CR is written (port: nudge +
    /// Shift-Tab) and the nudge is marked unsent.
    ///
    /// Production edit that makes this fail: classify Shift-Tab as a draft
    /// (gate reads `.possibleDraft`); write the CR after a non-draft key.
    @Test func aShiftTabInTheGapMarksTheNudgeUnsent() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "gap shift-tab")
        try #require(release(fixture, fixture.bert) == .released, "premise: the nudge was written")
        fixture.bert.sendFromKeyboard(Self.st[...])
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + Self.st)
        #expect(gate(fixture, fixture.bert) == .closed(.nudgeUnsent))
    }

    // MARK: - R93

    /// **Row R93.** The same gap rule after an automatic nudge: the human's
    /// Return in the gap leaves the port at nudge + one `0x0d`, and the gate
    /// reads `.closed(.nudgeUnsent)`. Premise: auto-deliver wrote exactly
    /// the nudge.
    ///
    /// Production edit that makes this fail: apply the keystroke check only
    /// to human-origin releases (a second CR follows); keep
    /// `possibleDraft` on `lastKeystrokeAt`.
    @Test func aReturnInTheGapAfterAnAutomaticNudge() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        _ = try fixture.queue(from: fixture.alice, to: bert, body: "auto gap")
        try fixture.deliver("Stop", from: bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        try #require(try fixture.bytes(bert) == P.nudgeBytes, "premise: auto-deliver wrote the nudge")
        bert.sendFromKeyboard(Self.cr[...])
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert) == P.nudgeBytes + Self.cr)
        #expect(gate(fixture, bert) == .closed(.nudgeUnsent))
    }

    // MARK: - R101

    /// **Row R101, provenance premise.** A drop cannot deliver a bare CR or
    /// a bare `ESC [ Z` as text: the CR normalises to nothing
    /// (`.noUsableContent`) and ESC is a forbidden scalar
    /// (`.controlCharacter`). So the exempt forms reach `sendFromKeyboard`
    /// from a drag only through paths this suite already covers. This is a
    /// characterisation of existing behaviour (green before
    /// implementation by design).
    ///
    /// Production edit that makes this fail: let a drop normalise a CR into
    /// a delivered payload; strip rather than refuse control characters.
    @Test func aDropCannotDeliverABareReturnOrShiftTab() {
        #expect(PaneDropFormatter.normalizedText("\r", bracketedPaste: true) == .failure(.noUsableContent))
        #expect(PaneDropFormatter.normalizedText("\u{1b}[Z", bracketedPaste: true) == .failure(.controlCharacter))
        #expect(PaneDropFormatter.normalizedText("a", bracketedPaste: true) == .success("a"), "positive: ordinary text normalises")
    }

    // MARK: - R110

    /// R110's key forms (Idle Reconcile Delivery Amendment 2, row AK4): the
    /// original legacy Esc, then the kitty Esc `ESC [ 2 7 u` and kitty Ctrl-C
    /// `ESC [ 9 9 ; 5 u` that SwiftTerm 1.20.0 (`5d14406`) sends under Claude
    /// Code's kitty flags (`encodeCsiU(overrideKeyCode: 27)` and `(99)`, Ctrl
    /// bit 4 + 1 = field 5). Literal bytes, the same values
    /// `ComposerKeystrokeTests` R5 pins as drafts.
    nonisolated static let interruptKeys: [[UInt8]] = [
        [0x1b],
        [0x1b, 0x5b, 0x32, 0x37, 0x75],
        [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x75],
    ]

    /// **Row R110, the D4 residual pinned; Amendment 2 row AK4 (RK2,
    /// SPB1).** An interrupt with a message queued mid-turn: the interrupt
    /// ends the turn, but the key is a draft, so past the quiet period the
    /// port holds only the key's bytes, the gate reads
    /// `.closed(.possibleDraft)`, and no retry is scheduled. Premises: the
    /// message was queued during the turn, the key ended it, and a wake was
    /// scheduled. Renamed from `anEscInterruptWithAMessageQueuedStillStalls`
    /// (it now covers kitty Ctrl-C too). Before: legacy Esc only. After: the
    /// legacy arm unchanged plus the two kitty arms, which are red at the
    /// "interrupt ended the turn" premise until step B1 (value `.busy(.working)`).
    ///
    /// Production edit that makes this fail: exempt Esc or Ctrl-C in any
    /// form from the draft classifier (SPB1: a nudge follows the key); retry
    /// a `possibleDraft` refusal; or (kitty arms) leave
    /// `isInterruptKeystroke` one byte only.
    @Test(arguments: Self.interruptKeys)
    func anInterruptWithAMessageQueuedStillStalls(key: [UInt8]) async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let bert = fixture.bert
        fixture.workspace.setAutoDeliverPeerMessages(paneID: bert.id, enabled: true)
        try fixture.deliver("UserPromptSubmit", from: bert)
        hook(bert, "UserPromptSubmit", "p")
        try #require(bert.attention == .working, "premise: the turn is running")
        let id = try fixture.queue(from: fixture.alice, to: bert, body: "queued before the interrupt")
        try #require(fixture.workspace.messages.record(id)?.state == .queued, "premise: the message is queued")
        try #require(fixture.workspace.scheduledAutoDelivers[bert.id] != nil, "premise: the send scheduled a wake")
        bert.sendFromKeyboard(key[...])
        try #require(PeerReleaseGate.classify(bert.attention) == .atInputPrompt, "premise: the interrupt ended the turn")
        try passQuietPeriod(fixture, bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: bert.id)
        #expect(try fixture.bytes(bert) == key)
        #expect(gate(fixture, bert) == .closed(.possibleDraft))
        #expect(fixture.workspace.scheduledAutoDelivers[bert.id] == nil)
    }
}
