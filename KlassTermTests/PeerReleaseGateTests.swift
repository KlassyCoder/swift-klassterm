import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice C, pure: `PeerReleaseGate` (Amendment 1,
/// section 3.1: the exhaustive allowlist and the evaluation order, rows RG1,
/// RG12, SP-19's falsifier), `PeerReleaseBlock.userFacingReason` (section
/// 3.3's table, row RG11's text), `PeerMessageText.releaseNudge` (plan
/// section 3.7), and `PaneSession.lastKeystrokeAt` (stamped by a keystroke
/// only).
///
/// Expected strings are the amendment's and the plan's tables, written out.
@MainActor
@Suite("Release gate, nudge line, keystroke stamp (Slice C)")
struct PeerReleaseGateTests {
    private func evaluate(_ state: PaneSessionState, _ attention: PaneAttention, messaging: PeerMessagingState = .available, pending: Bool = false, unsent: Bool = false) -> PeerReleaseGateResult {
        // The full gate with Amendment 2's three inputs at their
        // non-blocking values (a current port, a completed turn, no draft),
        // so every row asserts exactly what it did against the old form.
        PeerReleaseGate.evaluate(state: state, attention: attention, messaging: messaging, portIsCurrent: true, turnCompletedThisGeneration: true, possibleDraft: false, nudgePending: pending, unsentNudge: unsent)
    }

    // MARK: - classify (RG1, RG10, SP-19)

    /// **The allowlist.** `.idle` and `.done` are the attention readings at
    /// the input prompt (`.done` is `.idle` plus an unread marker, added by
    /// Background Agent Attention); `.working`, `.needsYou` and `.exited`
    /// are each busy with their own block.
    ///
    /// Production edit that makes this fail: the plan-era `!= .working`
    /// (lets `.needsYou` through, SP-19's falsifier); classify everything
    /// as at-prompt; classify `.done` as busy (which would block delivery
    /// to every pane that just finished a turn, a change from pre-`.done`
    /// behaviour, where the same instant read `.idle`).
    @Test func onlyIdleIsAtInputPrompt() {
        #expect(PeerReleaseGate.classify(.idle) == .atInputPrompt)
        #expect(PeerReleaseGate.classify(.done) == .atInputPrompt)
        #expect(PeerReleaseGate.classify(.working) == .busy(.working))
        #expect(PeerReleaseGate.classify(.needsYou) == .busy(.needsYou))
        #expect(PeerReleaseGate.classify(.exited) == .busy(.exited))
    }

    // MARK: - evaluate: order

    /// A running, idle, available pane with no nudge in flight is open;
    /// each single condition then closes it with its own block.
    ///
    /// Production edit that makes this fail: skip the messaging check; skip
    /// either nudge flag.
    @Test func eachConditionClosesTheGateWithItsOwnBlock() {
        #expect(evaluate(.running, .idle) == .open)
        #expect(evaluate(.running, .working) == .closed(.working))
        #expect(evaluate(.running, .needsYou) == .closed(.needsYou))
        #expect(evaluate(.running, .idle, messaging: .unavailable("no listener")) == .closed(.messagingUnavailable))
        #expect(evaluate(.running, .idle, messaging: .notStarted) == .closed(.messagingUnavailable))
        #expect(evaluate(.running, .idle, pending: true) == .closed(.nudgePending))
        #expect(evaluate(.running, .idle, unsent: true) == .closed(.nudgeUnsent))
    }

    /// **Row RG12 and the first check.** Every state other than `.running`
    /// is `.notRunning`, even with an `.idle` attention reading (a dormant
    /// pane reads `.idle`, `PaneSession.attention(at:)`).
    ///
    /// Production edit that makes this fail: gate on attention alone.
    @Test func everyStateButRunningIsNotRunning() {
        let states: [PaneSessionState] = [
            .idle, .awaitingGeometry, .dormant, .closed, .ioError,
            .terminating(intent: .close), .terminating(intent: .restart), .terminating(intent: .stop),
            .exited(rawWaitStatus: 0), .preflightFailed(reason: "fixture"),
            .resumeFailed(sessionID: UUID(), rawWaitStatus: 256),
        ]
        for state in states {
            #expect(evaluate(state, .idle) == .closed(.notRunning), "\(state)")
        }
        #expect(evaluate(.running, .idle) == .open, "paired positive")
    }

    /// The amendment's order where conditions combine: not-running beats
    /// needs-you; needs-you beats unavailable messaging; unavailable beats
    /// an unsent nudge; an unsent nudge beats a pending one.
    ///
    /// Production edit that makes this fail: reorder the checks.
    @Test func combinedConditionsFollowTheAmendmentsOrder() {
        #expect(evaluate(.dormant, .needsYou) == .closed(.notRunning))
        #expect(evaluate(.running, .needsYou, messaging: .unavailable("x")) == .closed(.needsYou))
        #expect(evaluate(.running, .idle, messaging: .unavailable("x"), unsent: true) == .closed(.messagingUnavailable))
        #expect(evaluate(.running, .idle, pending: true, unsent: true) == .closed(.nudgeUnsent))
    }

    // MARK: - userFacingReason (RG11's text)

    /// The ten texts, exactly (Amendment 1, section 3.3; Amendment 2, section
    /// 2; the `possibleDraft` text is the peer draft stall's D6, row R73).
    ///
    /// Production edit that makes this fail: any wording change, including
    /// keeping the old `possibleDraft` text ("Manual delivery is paused...").
    @Test func eachBlockHasItsPlannedText() {
        let expected: [PeerReleaseBlock: String] = [
            .needsYou: "This pane is waiting for you. Open it to clear Needs you, then deliver.",
            .working: "This pane is mid-turn; messages will attach at its next boundary.",
            .notRunning: "This pane is not running. Resume it to deliver.",
            .exited: "This pane has exited. Restart it to deliver.",
            .messagingUnavailable: "Messaging is not connected for this pane.",
            .nudgePending: "A delivery prompt was just sent.",
            .nudgeUnsent: "A delivery prompt is waiting unsent in this pane's input. Press Return there, or clear it.",
            // Amendment 2, section 2 (F10, F1, F5): the three new blocks.
            .channelStale: "KlassTerm's listener restarted after this pane started. Restart the pane to deliver.",
            .noCompletedTurn: "Deliver becomes available after this pane finishes a turn. It may still be showing a startup or trust prompt.",
            // Peer draft stall, D6 (row R73).
            .possibleDraft: "Delivery is paused because this pane may have unsent typing. Submit a prompt there to resume delivery.",
        ]
        #expect(Set(expected.keys) == Set(PeerReleaseBlock.allCases))
        for block in PeerReleaseBlock.allCases {
            #expect(block.userFacingReason == expected[block], "\(block)")
        }
    }

    // MARK: - releaseNudge (plan 3.7)

    /// The nudge line is exactly the plan's text: ASCII, one line, no
    /// trailing newline, no peer content.
    ///
    /// Production edit that makes this fail: add a newline (the CR must be
    /// its own write, R13); interpolate a body.
    @Test func theNudgeLineIsThePlansASCIILine() {
        #expect(PeerMessageText.releaseNudge == PeerReleaseFixture.nudgeLine)
        #expect(PeerMessageText.releaseNudge.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F })
        #expect(!PeerMessageText.releaseNudge.isEmpty)
    }

    // MARK: - lastKeystrokeAt

    /// `sendFromKeyboard` stamps `lastKeystrokeAt` with the time of the
    /// keystroke; a programmatic write and an emulator report never do.
    ///
    /// Production edit that makes this fail: stamp in `sendProgrammatically`
    /// (every nudge would read as a human keystroke); never stamp.
    @Test func onlyAKeystrokeStampsLastKeystrokeAt() {
        let session = PaneSession(identity: PaneIdentity(folderPath: TestScratch.root.path), port: FakeChildProcessPort(), spawnPermitted: false, cli: .claude)
        #expect(session.lastKeystrokeAt == nil)
        session.sendProgrammatically([0x61])
        session.sendEmulatorReport([0x1B, 0x5B, 0x49])
        #expect(session.lastKeystrokeAt == nil, "a programmatic write and an emulator report are not keystrokes")
        let before = Date()
        session.sendFromKeyboard([0x62])
        let after = Date()
        let stamped = session.lastKeystrokeAt
        #expect(stamped != nil)
        #expect((stamped ?? .distantPast) >= before)
        #expect((stamped ?? .distantFuture) <= after)
    }
}
