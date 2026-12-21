import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice C: release and auto-deliver through the
/// production workspace (plan section 3.5 as amended by Amendment 1, which
/// supersedes R1, R2 and R7). Rows R1', R2', R3, R4, R5, R6, R7', R8, R9,
/// R10, RG1-RG6, RG9, RG12, races X8, X9, X11, SP-2, SP-17's toggle, SP-19,
/// and the hop-reset rules O10 adds: a human-clicked release resets the
/// chain; an auto-deliver nudge, and the `UserPromptSubmit` answering it,
/// never do.
///
/// Bytes are read off each pane's `FakeChildProcessPort`; the expected
/// nudge is plan section 3.7's line written out in
/// `PeerReleaseFixture.nudgeLine`. The CR is `0x0d`. After `make()` every
/// test body is synchronous, so neither real continuation (150 ms, 2 s)
/// can run between its steps.
@MainActor
@Suite("Peer release and auto-deliver (Slice C)")
struct PeerReleaseTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture

    private static let carriageReturn: UInt8 = 0x0d

    private func release(_ fixture: P, _ session: PaneSession, at now: Date? = nil) -> PeerReleaseOutcome {
        fixture.workspace.releasePeerMessages(to: session.id, inWindow: fixture.window, at: now ?? Date())
    }

    private func state(_ fixture: P, _ id: PeerMessageID) -> PeerMessageState? {
        fixture.workspace.messages.record(id)?.state
    }

    // MARK: - R1' / SP-2 / SP-19

    /// **Row R1', SP-2.** Release on an idle, running, available Bert with
    /// "ZEBRA-41" waiting writes exactly the nudge line; the return
    /// continuation then writes exactly one CR. The body never reaches the
    /// PTY, and the message stays `queued` (it travels in the next
    /// `UserPromptSubmit`'s context, not the release).
    ///
    /// Production edit that makes this fail: interpolate the first queued
    /// body into the nudge (SP-2's falsifier); write the CR with the nudge.
    @Test func releaseWritesOnlyTheNudgeNeverTheBody() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "ZEBRA-41")
        #expect(try fixture.bytes(fixture.bert).isEmpty, "premise: nothing written yet")
        #expect(release(fixture, fixture.bert) == .released)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        let written = try fixture.bytes(fixture.bert)
        #expect(written == P.nudgeBytes + [Self.carriageReturn])
        #expect(!String(decoding: written, as: UTF8.self).contains("ZEBRA-41"))
        #expect(state(fixture, id) == .queued)
    }

    // MARK: - R2', R3, RG12

    /// **Rows R2' and RG12.** Nothing is written, and the block names why:
    /// a dormant pane (reads `.idle`, still `.notRunning`), a working one,
    /// and one whose child exited. Paired positive: an idle one releases.
    ///
    /// The amendment's R2' row says an exited pane reports `.exited`, while
    /// its own evaluation order puts `state != .running` first, which gives
    /// `.notRunning`; either is accepted here, and the zero-bytes property
    /// is pinned either way.
    ///
    /// Production edit that makes this fail: gate on attention alone (the
    /// dormant pane would release); let `.working` through.
    @Test func releaseIsRefusedUnlessTheGateIsOpen() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.dora, body: "for dormant dora")
        #expect(fixture.dora.attention == .idle, "premise: a dormant pane reads idle")
        #expect(release(fixture, fixture.dora) == .blocked(.notRunning))
        #expect(try fixture.bytes(fixture.dora).isEmpty)

        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "for working bert")
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "turn-1"))
        #expect(fixture.bert.attention == .working, "premise: Bert is mid-turn")
        #expect(release(fixture, fixture.bert) == .blocked(.working))
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "for exited cleo")
        let cleoPort = try fixture.port(fixture.cleo)
        cleoPort.simulateTermination(generation: cleoPort.currentGeneration, rawWaitStatus: 0)
        let exited = release(fixture, fixture.cleo)
        #expect(exited == .blocked(.notRunning) || exited == .blocked(.exited), "\(exited)")
        #expect(try fixture.bytes(fixture.cleo).isEmpty)

        let eve = try W.openRunningPane(fixture.workspace, "Eve", in: fixture.alpha)
        // Amendment 2 (F1, O13): Eve completes a turn before release, as
        // every fixture pane does. An input change; the expectation stands.
        try fixture.deliver("Stop", from: eve)
        _ = try fixture.queue(from: fixture.alice, to: eve, body: "for idle eve")
        #expect(release(fixture, eve) == .released, "paired positive")
    }

    /// **Row R2', the messaging half.** Bert's paired positive runs first,
    /// while the listener is live (his channel is current): `.released`,
    /// exactly the nudge. The listener then stops. A pane spawned while it
    /// is down has no MCP registration: `.blocked(.messagingUnavailable)`,
    /// nothing written. And Cleo, spawned earlier with a live port, now
    /// reads her channel as not current: `.blocked(.channelStale)`, nothing
    /// written (the nudge's `UserPromptSubmit` could not reach `/deliver`,
    /// so releasing would type a false "messages are attached").
    ///
    /// Production edits that make this fail: skip the messaging check;
    /// treat a not-ready listener as a current channel.
    @Test func releaseIsRefusedWithoutMessaging() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "channel")
        #expect(release(fixture, fixture.bert) == .released, "paired positive, while the listener is live")
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)

        fixture.workspace.attention.stop()
        let offline = try W.openRunningPane(fixture.workspace, "Offline", in: fixture.alpha)
        guard case .unavailable = offline.messagingState else {
            Issue.record("premise: a pane spawned with no listener has no messaging, got \(offline.messagingState)")
            return
        }
        _ = try fixture.queue(from: fixture.alice, to: offline, body: "no channel")
        #expect(release(fixture, offline) == .blocked(.messagingUnavailable))
        #expect(try fixture.bytes(offline).isEmpty)

        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "listener gone")
        #expect(release(fixture, fixture.cleo) == .blocked(.channelStale))
        #expect(try fixture.bytes(fixture.cleo).isEmpty)
    }

    /// **Row R3.** Nothing queued: `.nothingWaiting`, nothing written.
    /// Paired: once a message is queued, the same release goes through.
    ///
    /// Production edit that makes this fail: nudge with an empty queue.
    @Test func releaseWithNothingQueuedIsNothingWaiting() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        #expect(release(fixture, fixture.bert) == .nothingWaiting)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "now something")
        #expect(release(fixture, fixture.bert) == .released)
    }

    // MARK: - R4, R5

    /// **Row R4.** A second release while the nudge is pending is
    /// `.blocked(.nudgePending)` and writes nothing more.
    ///
    /// Production edit that makes this fail: no pending marker (a double
    /// click types the nudge twice).
    @Test func aSecondReleaseWhilePendingIsANoOp() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "once")
        let now = Date()
        #expect(release(fixture, fixture.bert, at: now) == .released)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        let afterFirst = try fixture.bytes(fixture.bert)
        #expect(afterFirst == P.nudgeBytes + [Self.carriageReturn], "premise: the first release completed")
        #expect(release(fixture, fixture.bert, at: now.addingTimeInterval(1)) == .blocked(.nudgePending))
        #expect(try fixture.bytes(fixture.bert) == afterFirst)
    }

    /// **Row R5.** The nudge was sent but no `UserPromptSubmit` followed:
    /// 10 s later the marker still blocks; 31 s later (past the 30 s window)
    /// release works again. The message stays `queued` throughout.
    ///
    /// Production edit that makes this fail: a marker that never expires;
    /// one that clears at once.
    @Test func anExpiredNudgeLeavesMessagesQueued() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "ignored nudge")
        let now = Date()
        #expect(release(fixture, fixture.bert, at: now) == .released)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(release(fixture, fixture.bert, at: now.addingTimeInterval(10)) == .blocked(.nudgePending))
        #expect(release(fixture, fixture.bert, at: now.addingTimeInterval(31)) == .released)
        #expect(state(fixture, id) == .queued)
    }

    // MARK: - R6 / X8

    /// **Row R6, race X8.** Between the nudge and the return, Bert is
    /// restarted and Cleo is closed: neither return writes a CR.
    ///
    /// Production edit that makes this fail: write the CR unconditionally.
    @Test func theDeferredReturnReReadsState() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "restart")
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "close")
        #expect(release(fixture, fixture.bert) == .released)
        #expect(release(fixture, fixture.cleo) == .released)
        fixture.bert.restart()
        fixture.workspace.closePane(id: fixture.cleo.id)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
        #expect(try fixture.bytes(fixture.cleo) == P.nudgeBytes)
    }

    // MARK: - R7'

    /// **Row R7', release half, AS INVERTED BY AMENDMENT 2 (F5, O14).** A
    /// human keystroke inside the gap is now a possible draft, and the CR
    /// continuation evaluates the full gate (Amendment 2, section 2: every
    /// write site): the CR is withheld, so the human's text is never
    /// submitted by KlassTerm, and the next release is
    /// `.blocked(.possibleDraft)`. (Amendment 1's R7' wrote the CR after
    /// the human's byte; Amendment 2 wins.)
    ///
    /// Production edit that makes this fail: leave `possibleDraft` out of
    /// the CR continuation's gate.
    @Test func aReleaseStillReturnsAfterAKeystrokeInTheGap() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "typed over")
        #expect(release(fixture, fixture.bert) == .released)
        fixture.bert.sendFromKeyboard([0x61])
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + [0x61])
        #expect(release(fixture, fixture.bert, at: Date().addingTimeInterval(31)) == .blocked(.possibleDraft))
    }

    // MARK: - RG1, RG3/X11, RG4, RG5, RG6

    /// **Row RG1, SP-19.** Release while Bert has a permission prompt up
    /// (`.needsYou`): `.blocked(.needsYou)` and ZERO bytes.
    ///
    /// Production edit that makes this fail: the plan-era `!= .working`
    /// gate.
    @Test func releaseIsRefusedWhileNeedsYou() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "not now")
        try W.raise(fixture.bert, promptID: "prompt-1")
        #expect(release(fixture, fixture.bert) == .blocked(.needsYou))
        #expect(try fixture.bytes(fixture.bert).isEmpty)
    }

    /// **Rows RG3 and X11, SP-19's second falsifier.** A genuine mid-turn
    /// permission prompt lands between the nudge and the CR, in the order the
    /// CLI sends it (`UserPromptSubmit`, `PreToolUse`, then `PermissionRequest`
    /// for the same turn): the recorded bytes are exactly the nudge (no
    /// `0x0d`) and the message stays `queued`. The turn then ends (`Stop`,
    /// the RG4 shape) and the visit clears needs-you, so Bert is `.idle`
    /// again, and the next release is `.blocked(.nudgeUnsent)`.
    ///
    /// Production edit that makes this fail: write the CR without
    /// re-evaluating the gate before it; replace the allowlist with the
    /// plan-era `attention != .working` (the pane reads `.needsYou`, which
    /// outranks `.working`, so that gate would let the CR through).
    @Test func aPermissionRequestInsideTheGapWithholdsTheReturn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "gap")
        #expect(release(fixture, fixture.bert) == .released)
        for eventName in ["UserPromptSubmit", "PreToolUse", "PermissionRequest"] {
            fixture.bert.applyHookEvent(HookEvent(hookEventName: eventName, promptID: "turn-gap"))
        }
        #expect(fixture.bert.attention == .needsYou, "premise: the permission prompt raised needs-you mid-turn")
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
        #expect(state(fixture, id) == .queued)
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "turn-gap"))
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(fixture.bert.attention == .idle, "premise: the turn ended and the visit cleared needs-you")
        #expect(release(fixture, fixture.bert) == .blocked(.nudgeUnsent))
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row RG4.** An autonomous turn starts inside the gap
    /// (`UserPromptSubmit`, `.working`): no CR; after the turn ends, the
    /// next release is `.blocked(.nudgeUnsent)`.
    ///
    /// Production edit that makes this fail: re-check only `.needsYou`.
    @Test func aTurnStartingInsideTheGapWithholdsTheReturn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "gap turn")
        #expect(release(fixture, fixture.bert) == .released)
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "auto-turn"))
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "auto-turn"))
        #expect(fixture.bert.attention == .done, "premise: the turn ended (a Stop with nothing in flight reads .done, which the release gate treats as at the input prompt)")
        #expect(release(fixture, fixture.bert) == .blocked(.nudgeUnsent))
    }

    /// **Row RG5, the keystroke clearer (rewritten for peer draft stall,
    /// row R76).** With a nudge left unsent, both release and auto-deliver
    /// write nothing more. The human's lone Return is not a draft keystroke,
    /// so it neither clears the unsent flag nor reads as a possible draft:
    /// release stays `.blocked(.nudgeUnsent)` until that Return's own
    /// `UserPromptSubmit` (the nudge line, `.klasstermNudge`) is processed,
    /// which clears the flag; the turn ends, and the next release goes
    /// through. (Expectation history: Amendment 2 changed the release right
    /// after the keystroke from `.released` to `.blocked(.possibleDraft)`;
    /// the peer draft stall change makes it `.blocked(.nudgeUnsent)`.)
    ///
    /// Production edit that makes this fail: let auto-deliver type a second
    /// nudge onto the same line; leave `isNudgeUnsent` on `lastKeystrokeAt`
    /// (the Return clears the flag and the release reads
    /// `.blocked(.possibleDraft)`); never clear the flag on a submitted
    /// nudge.
    @Test func anUnsentNudgeBlocksFurtherWritesUntilTheHumanActs() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "stuck")
        #expect(release(fixture, fixture.bert) == .released)
        try fixture.raiseIdleNeedsYou(fixture.bert)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(fixture.bert.attention == .idle, "premise: the visit cleared needs-you")
        #expect(release(fixture, fixture.bert) == .blocked(.nudgeUnsent), "premise: the nudge is unsent")
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes, "no second nudge from auto-deliver")

        fixture.bert.sendFromKeyboard([Self.carriageReturn])
        #expect(release(fixture, fixture.bert, at: Date().addingTimeInterval(31)) == .blocked(.nudgeUnsent), "a lone Return neither clears the unsent flag nor reads as a draft")
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: P.nudgeLine)
        try fixture.deliver("Stop", from: fixture.bert)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "after the submitted nudge")
        #expect(release(fixture, fixture.bert, at: Date().addingTimeInterval(31)) == .released)
    }

    /// **Row RG5, the prompt clearer.** With a nudge left unsent, the next
    /// main-session `UserPromptSubmit` through `/deliver` from Bert's token
    /// clears the flag.
    ///
    /// Production edit that makes this fail: clear only on a keystroke.
    @Test func anUnsentNudgeClearsOnTheNextPrompt() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "stuck again")
        #expect(release(fixture, fixture.bert) == .released)
        try fixture.raiseIdleNeedsYou(fixture.bert)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(fixture.bert.attention == .idle, "premise: the visit cleared needs-you")
        #expect(release(fixture, fixture.bert) == .blocked(.nudgeUnsent), "premise")
        try fixture.deliver("UserPromptSubmit", from: fixture.bert)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "after the prompt")
        #expect(release(fixture, fixture.bert, at: Date().addingTimeInterval(31)) == .released)
    }

    /// **Row RG6.** A stale needs-you (no prompt on screen) blocks release,
    /// and the log row says why in the amendment's words; visiting the pane
    /// (`selectPane(id:)`) clears it and release works.
    ///
    /// Production edit that makes this fail: release through a stale
    /// needs-you; leave `releaseBlockedReason` empty.
    @Test func aStaleNeedsYouBlocksReleaseUntilThePaneIsVisited() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "stale")
        try fixture.raiseIdleNeedsYou(fixture.bert)
        #expect(release(fixture, fixture.bert) == .blocked(.needsYou))
        let row = try #require(fixture.workspace.peerMessageLog(forWorkstream: fixture.alpha, inWindow: fixture.window).first { $0.id == id }, "the log lists the message")
        #expect(row.canRelease == false)
        #expect(row.releaseBlockedReason == "This pane is waiting for you. Open it to clear Needs you, then deliver.")
        #expect(fixture.workspace.peerReleaseGate(paneID: fixture.bert.id) == .closed(.needsYou))
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(fixture.workspace.peerReleaseGate(paneID: fixture.bert.id) == .open)
        #expect(release(fixture, fixture.bert) == .released)
    }

    // MARK: - Auto-deliver: R8, R9, X9, RG2, RG9

    /// **Row R8, SP-17.** Auto-deliver is off by default: a `Stop` with a
    /// message waiting and the scheduled continuation write nothing.
    /// Paired, same body: turned on, the same sequence writes the nudge.
    ///
    /// Production edit that makes this fail: default the toggle on.
    @Test func autoDeliverIsOffByDefault() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id) == false)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "auto")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        #expect(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.bert.id))
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row R9.** Turned off after a nudge was scheduled: the continuation
    /// re-reads the toggle and writes nothing. Paired: back on, it writes.
    ///
    /// Production edit that makes this fail: capture the toggle at schedule
    /// time.
    @Test func turningAutoDeliverOffCancelsTheScheduledNudge() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "toggled")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: false)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)

        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Race X9, row R7' (auto-deliver half).** A keystroke lands in the
    /// 2 s window: the continuation writes nothing (only the human's own
    /// byte is on the port). Control: Cleo, same schedule, no keystroke,
    /// gets the nudge.
    ///
    /// Production edit that makes this fail: skip the 10 s quiet period.
    @Test func autoDeliverAbortsOnRecentKeystroke() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        for session in [fixture.bert, fixture.cleo] {
            fixture.workspace.setAutoDeliverPeerMessages(paneID: session.id, enabled: true)
            _ = try fixture.queue(from: fixture.alice, to: session, body: "quiet period")
            try fixture.deliver("Stop", from: session)
        }
        fixture.bert.sendFromKeyboard([0x61])
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.cleo.id)
        #expect(try fixture.bytes(fixture.bert) == [0x61])
        #expect(try fixture.bytes(fixture.cleo) == P.nudgeBytes)
    }

    /// **Row RG2.** The scheduled continuation fires while Bert has a
    /// permission prompt up: zero bytes, the message still waits, and no
    /// unsent-nudge flag is left (after a visit, release is `.released`,
    /// not `.nudgeUnsent`).
    ///
    /// Production edit that makes this fail: nudge before the gate.
    @Test func autoDeliverIsRefusedWhileNeedsYou() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "prompt up")
        try fixture.deliver("Stop", from: fixture.bert)
        try fixture.raiseIdleNeedsYou(fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        #expect(state(fixture, id) == .queued)
        fixture.workspace.selectPane(id: fixture.bert.id)
        #expect(fixture.bert.attention == .idle, "premise: the visit cleared needs-you")
        #expect(release(fixture, fixture.bert) == .released)
    }

    // MARK: - Hop rules (plan 3.3, O10)

    /// **O10, the release half.** Bert holds hop 3; a human release resets
    /// his chain, so his next send is hop 1.
    ///
    /// Production edit that makes this fail: never reset on release.
    @Test func aHumanReleaseResetsTheHopChain() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try fixture.putBertAtHopThree()
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "wake bert")
        #expect(release(fixture, fixture.bert) == .released)
        #expect(try fixture.send(from: fixture.bert, to: fixture.cleo, body: "after release").hop == 1)
    }

    /// **O10, the auto-deliver half, and the pending-nudge exception.**
    /// Bert holds hop 3. Auto-deliver's nudge does not reset it, and the
    /// `UserPromptSubmit` answering that nudge does not either: that
    /// request offers Alice's hop-1 message and Bert's next send is hop 4
    /// (a reset would give 2). Paired, same body: a later human prompt with
    /// no nudge pending does reset (his next send is hop 1).
    ///
    /// Production edit that makes this fail: reset on every main-session
    /// `UserPromptSubmit` (Slice B's behaviour); reset on auto-deliver.
    @Test func anAutoDeliverNudgeNeverResetsTheHopChain() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try fixture.putBertAtHopThree()
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        let wake = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "auto wake")
        try fixture.deliver("Stop", from: fixture.bert)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes + [Self.carriageReturn], "premise: the auto nudge was submitted")
        // Amendment 2 (F6): the turn the nudge opens carries the nudge line
        // as its prompt, which classifies `.klasstermNudge` (no reset).
        let answer = try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: P.nudgeLine)
        #expect(answer.offered == [wake], "the nudge's turn carries the waiting message")
        #expect(try fixture.send(from: fixture.bert, to: fixture.cleo, body: "still chained").hop == 4)

        // The turn ends (confirming the wake message, which leaves the hop
        // at 3), then a human prompt with nothing pending resets it.
        try fixture.deliver("Stop", from: fixture.bert)
        try fixture.deliver("UserPromptSubmit", from: fixture.bert)
        #expect(try fixture.send(from: fixture.bert, to: fixture.alice, body: "human turn").hop == 1)
    }

    // MARK: - R10

    /// **Row R10.** The toggle persists in `panePeerMessaging` across a
    /// relaunch on the real database: set on in one workspace, read on in
    /// a second over the same file, and the row holds 1.
    ///
    /// Production edit that makes this fail: keep the toggle in memory only.
    @Test func autoDeliverPersistsAcrossReload() async throws {
        let directory = TestScratch.root.appendingPathComponent("klassterm-auto-deliver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("klassterm.sqlite")
        let paneID: PaneID
        do {
            let first = try Self.makeDatabaseWorkspace(url)
            first.loadPersistedState()
            let workstream = try W.createWorkstream(first, "Alpha")
            W.openWindow(first, hosting: [workstream])
            let pane = try W.openRunningPane(first, "Bert", in: workstream)
            first.setAutoDeliverPeerMessages(paneID: pane.id, enabled: true)
            #expect(first.autoDeliverPeerMessages(paneID: pane.id))
            paneID = pane.id
        }
        let second = try Self.makeDatabaseWorkspace(url)
        second.loadPersistedState()
        #expect(second.autoDeliverPeerMessages(paneID: paneID))
        let stored = try await SQLite3CLI.run(url.path, "SELECT autoDeliverWhenIdle FROM panePeerMessaging WHERE paneId = '\(PeerMessagingFixtures.lower(paneID))';").stdout
        #expect(stored == "1")
    }

    private static func makeDatabaseWorkspace(_ url: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: url,
            attentionNotifier: FakeAttentionNotifier()
        )
    }
}
