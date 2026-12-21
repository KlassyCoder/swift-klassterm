import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Amendment 3: scheduling on durable conditions
/// only (A3-1, rows AS1-AS4, SP-30), one accepted-session-id source for
/// delivery and the release side effects (A3-2, SP-31), and the falsifier
/// round 2 possible-draft boundary.
///
/// Attention is driven through the real `PaneSession.applyHookEvent` path
/// (what the `/hook` route calls), and `/deliver` requests go through the
/// closure the workspace wired onto `attention` - the two are separate
/// routes, exactly as in production, where their `Stop`s arrive 1-2 ms
/// apart in either order (M13). No earlier test held a pane `.working`
/// while its `/deliver` `Stop` was processed, which is how the A3-1
/// regression shipped.
@MainActor
@Suite("Amendment 3: durable scheduling, one main-session source, draft boundary")
struct Amendment3ReleaseTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture
    private typealias R = MCPToolRouterTests

    /// Bert with Alice's message queued while his toggle was OFF (so the
    /// send-side trigger scheduled nothing), the toggle then turned on (set
    /// through the center, which never schedules; the workspace setter
    /// would, Auto-Deliver Default D2), and a turn in progress through
    /// `applyHookEvent`. Premises: not scheduled, `.working`.
    private func bertMidTurnWithAMessageWaiting(_ fixture: P) throws {
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "while you work")
        fixture.workspace.messages.setAutoDeliverWhenIdle(paneID: fixture.bert.id, true)
        try #require(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id), "premise: nothing scheduled before the Stop")
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "t1"))
        try #require(fixture.bert.attention == .working, "premise: the attention route reads Bert as working")
    }

    // MARK: - A3-1 (AS1-AS4, SP-30)

    /// **Rows AS1 and AS2, SP-30.** Bert is mid-turn (attention `.working`
    /// through the `/hook` path) when his main-session `Stop` reaches
    /// `/deliver` first: the nudge is scheduled anyway. The attention `Stop`
    /// then lands, and the continuation writes exactly the nudge.
    ///
    /// Production edit that makes this fail: re-add the
    /// `PeerReleaseGate.evaluate` call, or any attention read, to
    /// `scheduleAutoDeliverIfNeeded`.
    @Test func aDeliverStopThatBeatsTheAttentionStopStillSchedules() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try bertMidTurnWithAMessageWaiting(fixture)
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))

        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t1"))
        try #require(fixture.bert.attention == .done, "premise: the attention Stop cleared working (a Stop with nothing in flight reads .done, at the input prompt for the release gate)")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Row AS3 (rewritten for peer draft stall, row R77).** Same, but the
    /// attention `Stop` never lands: the continuation (full gate) writes
    /// zero bytes, and the working refusal leaves a bounded re-evaluation:
    /// a schedule whose id differs from the Stop's, at retry attempt 1.
    /// Paired, same body: once the attention `Stop` lands, the next
    /// `/deliver` `Stop` replaces that retry and the continuation writes the
    /// nudge.
    ///
    /// Production edits that make this fail: drop attention from
    /// `runScheduledAutoDeliver`'s gate (the zero-byte row); return
    /// silently on a closed gate, or reuse the consumed schedule (the retry
    /// row). Red before A3-1 on the first `isAutoDeliverScheduledForTesting`
    /// expectation (nothing is scheduled while working).
    @Test func theContinuationStillRefusesWhileWorking() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try bertMidTurnWithAMessageWaiting(fixture)
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        let stopScheduleID = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id), "premise: the Stop scheduled a wake")

        try #require(fixture.bert.attention == .working, "premise: still working at the continuation")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty)
        let retry = fixture.workspace.scheduledAutoDelivers[fixture.bert.id]
        #expect(retry != nil, "the working refusal left a re-evaluation")
        #expect(retry.map { $0.id != stopScheduleID } == true, "the re-evaluation is a new schedule")
        #expect(retry?.retryAttempt == 1)

        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t1"))
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// `send_message` as `sender` through the workspace's `/mcp` closure,
    /// with the sender's real spawn token. Returns the tool's `status`.
    private func mcpSend(_ fixture: P, from sender: PaneSession, to recipient: PaneSession, body: String) throws -> String {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: sender.id, attempt: 1)
        let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(recipient.id.rawValue.uuidString)\",\"body\":\"\(body)\"}}}"
        let handler = try #require(fixture.workspace.attention.onMCPRequest, "the workspace wires /mcp")
        let response = handler(token, Data(request.utf8))
        try #require(response.status == 200, "premise: /mcp accepted the sender's token")
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(response.body, "answered"))
        let text = try #require(envelope.result?.content?.first?.text, "a tool result")
        return try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8)).status
    }

    /// **Row AS4.** A send reaches working Bert (toggle on): it schedules.
    /// The continuation while he is still working writes nothing. His turn
    /// ends (attention `Stop`, then `/deliver` `Stop`): scheduled again, and
    /// the continuation writes the nudge exactly once.
    ///
    /// Production edit that makes this fail: re-add the gate (or an
    /// attention read) to `scheduleAutoDeliverIfNeeded` - the send-side
    /// schedule is then refused while working.
    @Test func aMidTurnSendSchedulesAndTheTurnsStopDelivers() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "t2"))
        try #require(fixture.bert.attention == .working, "premise: Bert is working")
        try #require(!fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id), "premise: nothing scheduled yet")

        #expect(try mcpSend(fixture, from: fixture.alice, to: fixture.bert, body: "mid turn") == "queued")
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert).isEmpty, "still working: the continuation refuses")

        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t2"))
        try fixture.deliver("Stop", from: fixture.bert)
        #expect(fixture.workspace.isAutoDeliverScheduledForTesting(paneID: fixture.bert.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// Bert working (toggle on) with Alice's message just sent, which
    /// scheduled a nudge. Returns that schedule's id (premise: non-nil).
    private func bertWorkingWithASendScheduled(_ fixture: P, promptID: String) throws -> UUID {
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.bert.id, enabled: true)
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: promptID))
        try #require(fixture.bert.attention == .working, "premise: Bert is working")
        try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id) == nil, "premise: nothing scheduled yet")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "sent mid turn")
        return try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id), "premise: the mid-turn send scheduled")
    }

    /// **Re-review of Amendment 3: a turn's own `Stop` replaces a pending
    /// schedule.** A send reaches working Bert and schedules a nudge (id1).
    /// His turn's `/deliver` `Stop` arrives while he still reads `.working`
    /// (the `/hook` `Stop` not yet processed): the pending schedule is
    /// REPLACED, fresh from the `Stop` (id2, different). So in production
    /// the send's own 2 s continuation, which would refuse while working,
    /// is cancelled and the one that runs is timed from the turn's end.
    /// Once the attention `Stop` lands, the continuation writes the nudge.
    ///
    /// Production edit that makes this fail: keep the early return on an
    /// existing schedule (`guard self.scheduledAutoDelivers[paneID] == nil
    /// else { return }`) for a main-session `Stop`.
    @Test func aTurnsStopReplacesTheScheduleASendMadeMidTurn() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id1 = try bertWorkingWithASendScheduled(fixture, promptID: "t3")

        try fixture.deliver("Stop", from: fixture.bert)
        try #require(fixture.bert.attention == .working, "premise: the /hook Stop has not landed")
        let id2 = fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id)
        #expect(id2 != nil, "a schedule is pending after the Stop")
        #expect(id2 != id1, "the Stop replaced the send's schedule")

        fixture.bert.applyHookEvent(HookEvent(hookEventName: "Stop", promptID: "t3"))
        try #require(fixture.bert.attention == .done, "premise: the attention Stop cleared working (a Stop with nothing in flight reads .done, at the input prompt for the release gate)")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.bert.id)
        #expect(try fixture.bytes(fixture.bert) == P.nudgeBytes)
    }

    /// **Re-review of Amendment 3, the paired rule (coordinator default,
    /// for Corey): only a main-session `Stop` replaces.** With the send's
    /// schedule pending (id1), a SECOND send leaves it in place (id
    /// unchanged). Paired, same body: the turn's `/deliver` `Stop` then does
    /// replace it (a new id), so the unchanged id is not an artifact of the
    /// seam returning one id for every schedule.
    ///
    /// Production edits that make this fail: a send replacing a pending
    /// schedule (the unchanged-id row); the early return kept for a `Stop`
    /// (the replaced-id row).
    @Test func aSecondSendDoesNotReplaceAPendingSchedule() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id1 = try bertWorkingWithASendScheduled(fixture, promptID: "t4")

        _ = try fixture.queue(from: fixture.cleo, to: fixture.bert, body: "a second send")
        #expect(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id) == id1, "a send leaves the pending schedule alone")

        try fixture.deliver("Stop", from: fixture.bert)
        let afterStop = fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.bert.id)
        #expect(afterStop != nil)
        #expect(afterStop != id1, "the Stop replaced it")
    }

    // MARK: - A3-2 (SP-31)

    /// A main-session `/deliver` request from a Codex pane's own token
    /// carrying `sessionID`, through the workspace's closure.
    private func deliverCodex(_ fixture: P, _ eventName: String, from session: PaneSession, sessionID: UUID, prompt: String? = nil) throws {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        let event = HookEvent(hookEventName: eventName, sessionID: sessionID, cwd: session.identity.folderPath)
        var object: [String: String] = [
            "hook_event_name": eventName,
            "session_id": sessionID.uuidString,
            "cwd": session.identity.folderPath,
        ]
        if let prompt {
            object["prompt"] = prompt
        }
        let body = try JSONEncoder().encode(object)
        let handler = try #require(fixture.workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        _ = handler(token, event, body, Date())
    }

    /// **SP-31.** Dana (Codex) has stored session id A. Her `/deliver`
    /// `SessionStart` introduces id B, which is never adopted (a Codex id
    /// disagreement is refused by design). She types, submits "hello" and
    /// ends the turn, all under B: the release gate is `.open`, not
    /// `.noCompletedTurn` and not `.possibleDraft`. Paired, same body, before
    /// that: a `Stop` under a foreign id C (never introduced) still does not
    /// count as a completed turn.
    ///
    /// Production edit that makes this fail: rebuild the two-element
    /// `{knownSessionID, pendingClearSessionID}` set in
    /// `handlePeerReleaseSideEffects` instead of asking
    /// `MessageCenter.isMainDelivery`.
    @Test func anUnadoptedSessionIDStillAdvancesTurnAndDraftState() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let dana = fixture.workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Dana", workstreamID: fixture.alpha, cli: .codex, select: false)
        try #require(dana.state == .running, "premise: Dana (Codex) is running")
        try #require(dana.messagingState == .available, "premise: Dana is registered with the MCP server")
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        try #require(dana.noteDiscoveredSessionID(idA), "premise: Dana stores id A")
        try #require(dana.claudeSessionID == idA, "premise: A is her known id")
        try #require(fixture.workspace.peerReleaseGate(paneID: dana.id) == .closed(.noCompletedTurn), "premise: no turn completed yet")

        try deliverCodex(fixture, "SessionStart", from: dana, sessionID: idB)
        #expect(dana.claudeSessionID == idA, "premise: B is never adopted")
        try deliverCodex(fixture, "Stop", from: dana, sessionID: idC)
        #expect(fixture.workspace.peerReleaseGate(paneID: dana.id) == .closed(.noCompletedTurn), "a foreign id's Stop is not main")

        dana.sendFromKeyboard([0x61])
        try deliverCodex(fixture, "UserPromptSubmit", from: dana, sessionID: idB, prompt: "hello")
        try deliverCodex(fixture, "Stop", from: dana, sessionID: idB)
        try #require(dana.attention == .idle, "premise: Dana is idle")
        let gate = fixture.workspace.peerReleaseGate(paneID: dana.id)
        #expect(gate != .closed(.noCompletedTurn))
        #expect(gate != .closed(.possibleDraft))
        #expect(gate == .open)
    }

    /// **SP-31, the single source directly.** `isMainDelivery` accepts the
    /// known id, the pending-`/clear` id, and an id this token's own
    /// `SessionStart` introduced; a `SessionStart` passing placement is
    /// always main. Paired negatives: a foreign id, and the introduced id
    /// under a DIFFERENT token.
    ///
    /// Production edits that make this fail: omit any of the three set
    /// members; key the introduced id by pane instead of token; accept
    /// every id.
    @Test func isMainDeliveryIsTheUnionOfTheThreeSources() throws {
        let center = MessageCenter(store: InMemoryPeerMessageStore(), isReadOnly: false)
        center.load(now: PeerMessagingFixtures.t0)
        let folder = W.makeTempDirectory()
        let known = UUID()
        let pending = UUID()
        let introduced = UUID()
        let foreign = UUID()
        let endpoint = PeerMessagingFixtures.endpoint(name: "p")
        let pane = PeerDeliveryTarget(paneID: endpoint.paneID, cli: .codex, folder: folder, knownSessionID: known, displayName: "p", workstreamID: endpoint.workstreamID, workstreamName: endpoint.workstreamName, pendingClearSessionID: pending)
        let token = SpawnToken.mint()
        let other = SpawnToken.mint()
        func event(_ name: String, _ id: UUID) -> HookEvent {
            HookEvent(hookEventName: name, sessionID: id, cwd: folder)
        }

        #expect(center.isMainDelivery(event: event("Stop", known), token: token, pane: pane))
        #expect(center.isMainDelivery(event: event("Stop", pending), token: token, pane: pane))
        #expect(!center.isMainDelivery(event: event("Stop", foreign), token: token, pane: pane))
        #expect(!center.isMainDelivery(event: event("Stop", introduced), token: token, pane: pane), "premise: not yet introduced")
        #expect(center.isMainDelivery(event: event("SessionStart", introduced), token: token, pane: pane))
        #expect(center.isMainDelivery(event: event("Stop", introduced), token: token, pane: pane))
        #expect(!center.isMainDelivery(event: event("Stop", introduced), token: other, pane: pane))
    }

    // MARK: - Falsifier round 2: the possible-draft boundary

    /// **Falsifier round 2, the possible-draft boundary.** A keystroke at
    /// exactly the baseline instant, `max(spawnedAt, lastHumanPromptAt)`, is
    /// not a draft; one 1 s later is. Either input can be the baseline, and
    /// no keystroke is never a draft. Expected values are the plan's rule
    /// (F5: "later than the later of"), not production's output.
    ///
    /// The gate cannot reach the exact instant: `spawnedAt`,
    /// `lastKeystrokeAt` and `lastHumanPromptAt` are each stamped with a
    /// private `Date()`, so equality is not constructible through
    /// `peerReleaseGate`. Hence the pure seam, tied to the workspace by
    /// `theWorkspaceDraftPredicateIsTheGateSeam` below.
    ///
    /// Production edit that makes this fail: `>` to `>=` in the
    /// possible-draft comparison.
    @Test func aKeystrokeAtTheBaselineInstantIsNotADraft() {
        let t0 = PeerMessagingFixtures.t0
        let spawned = t0.addingTimeInterval(-60)
        #expect(!PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: t0, spawnedAt: spawned, lastHumanPromptAt: t0))
        #expect(PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: t0.addingTimeInterval(1), spawnedAt: spawned, lastHumanPromptAt: t0))
        #expect(!PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: t0, spawnedAt: t0, lastHumanPromptAt: nil))
        #expect(PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: t0.addingTimeInterval(1), spawnedAt: t0, lastHumanPromptAt: nil))
        #expect(!PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: t0.addingTimeInterval(-1), spawnedAt: t0, lastHumanPromptAt: t0.addingTimeInterval(-30)), "the later of the two is the baseline")
        #expect(!PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: nil, spawnedAt: spawned, lastHumanPromptAt: nil))
    }

    /// **The tie for the boundary row above (rewritten for peer draft
    /// stall, row R74, SP15).** The workspace's
    /// `possibleDraft(paneID:session:)` decides through
    /// `PeerReleaseGate.isPossibleDraft(` with the session's DRAFT clock as
    /// the keystroke argument, has no comparison of its own, and never reads
    /// `session.lastKeystrokeAt`. The combined spelling
    /// `isPossibleDraft(lastKeystrokeAt: session.draftKeystrokeAt` is pinned,
    /// so the argument label alone cannot satisfy it (the previous
    /// `body.contains("lastKeystrokeAt")` was satisfied by the label).
    /// Non-vacuity: the function is found, its body is non-empty, and the
    /// pinned call is in it.
    ///
    /// Production edit that makes this fail: pass `session.lastKeystrokeAt`
    /// again; keep a private `lastKeystroke > baseline` comparison in the
    /// workspace.
    @Test func theWorkspaceDraftPredicateIsTheGateSeam() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("KlassTerm/Workspace/PaneWorkspace+PeerRelease.swift")
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        let start = try #require(text.range(of: "func possibleDraft("), "possibleDraft is declared")
        let open = try #require(text[start.upperBound...].firstIndex(of: "{"), "possibleDraft has a body")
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
        let end = try #require(close, "possibleDraft's body closes")
        let body = text[open...end]
        try #require(body.count > 2, "possibleDraft's body is not empty")
        #expect(body.contains("PeerReleaseGate.isPossibleDraft(lastKeystrokeAt: session.draftKeystrokeAt"))
        #expect(!body.contains("session.lastKeystrokeAt"))
        #expect(!body.contains(" > "))
        #expect(!body.contains(" >= "))
    }
}
