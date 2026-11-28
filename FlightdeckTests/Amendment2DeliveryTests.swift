import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 2, slice R3: delivery correctness.
/// Rows RR8-RR10 (F6: only a human prompt resets the hop chain, and its
/// classifier), RD1-RD7 (F8a post-commit budget, F8b and D14 through the
/// real listener's failing write, F9 `/clear`/`/resume`), falsifier B3 (the
/// 1.0 s budget is inclusive), SP-23, SP-24, SP-25.
///
/// Center-level rows drive `MessageCenter.deliveryResponse` with a real pane
/// folder (the main-session gate resolves real paths) and an explicit
/// clock. Workspace rows go through the workspace's own listener or its
/// wired `/deliver` closure, so production must pass the clock and the
/// prompt kind itself.
@MainActor
@Suite("Amendment 2 R3: delivery correctness")
struct Amendment2DeliveryTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias L = Amendment2ListenerFixture
    private typealias P = PeerReleaseFixture
    private let t0 = PeerMessagingFixtures.t0

    struct HookOutput: Decodable {
        struct Specific: Decodable { let hookEventName: String; let additionalContext: String }
        let hookSpecificOutput: Specific
    }

    // MARK: - Center-level world

    struct World {
        let store: HookedPeerMessageStore
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let cleo: PeerEndpoint
        let target: PeerDeliveryTarget
    }

    private func makeWorld(known: UUID? = nil, pendingClear: UUID? = nil, seed: [PeerMessageRecord] = []) throws -> World {
        let store = HookedPeerMessageStore()
        for record in seed {
            _ = try store.insert(record)
        }
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let directory = FakePeerDirectory()
        let workstream = WorkstreamID()
        let alice = F.endpoint(Self.aliceID, name: "alice", workstream: workstream)
        let bert = F.endpoint(Self.bertID, name: "bert", workstream: workstream)
        let cleo = F.endpoint(Self.cleoID, name: "cleo", workstream: workstream)
        for endpoint in [alice, bert, cleo] {
            directory.add(endpoint)
        }
        let target = PeerDeliveryTarget(paneID: bert.paneID, cli: .claude, folder: W.makeTempDirectory(), knownSessionID: known, displayName: "bert", workstreamID: workstream, workstreamName: "alpha", pendingClearSessionID: pendingClear)
        return World(store: store, center: center, directory: directory, alice: alice, bert: bert, cleo: cleo, target: target)
    }

    private static let aliceID = PaneID()
    private static let bertID = PaneID()
    private static let cleoID = PaneID()

    private func queue(_ world: World, _ body: String, from sender: PeerEndpoint? = nil) throws -> PeerMessageID {
        let result = world.center.send(from: sender ?? world.alice, toPaneID: world.bert.paneID, body: body, inReplyTo: nil, directory: world.directory, at: t0)
        try #require(result.status == "queued", "fixture premise: queued")
        return try #require(result.messageID, "fixture premise: an id")
    }

    @discardableResult
    private func deliver(_ world: World, _ name: String, token: SpawnToken, sessionID: UUID? = nil, cwd: String? = nil, source: String? = nil, acceptedAt: Date? = nil, at now: Date? = nil, promptKind: DeliveryPromptKind = .human, clock: (() -> Date)? = nil) -> DeliveryAnswer {
        let when = now ?? t0
        let event = HookEvent(hookEventName: name, sessionID: sessionID, cwd: cwd ?? world.target.folder, source: source)
        return world.center.deliveryResponse(event: event, token: token, pane: world.target, acceptedAt: acceptedAt ?? when, at: when, promptKind: promptKind, clock: clock ?? { when })
    }

    private func state(_ world: World, _ id: PeerMessageID) -> PeerMessageState? {
        world.center.record(id)?.state
    }

    // MARK: - RR10: the classifier

    /// **Row RR10, the classifier.** A string prompt is `.human`; one whose
    /// trimmed text starts `<task-notification>` is `.taskNotification`;
    /// one ending with the nudge line is `.flightdeckNudge` (a draft may
    /// precede it); the nudge line mid-text is still `.human`. An absent or
    /// numeric prompt is `.unknown`, and so is a body with trailing junk
    /// (the parser's trailing-junk row; the listener already answers it
    /// 400).
    ///
    /// Production edit that makes this fail: match `<task-notification>`
    /// anywhere; match the nudge as a prefix; treat a missing prompt as
    /// human.
    @Test func promptClassifierRejectsEachMalformedShape() {
        func kind(_ json: String) -> DeliveryPromptKind {
            DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: Data(json.utf8))
        }
        let nudge = P.nudgeLine
        #expect(kind(#"{"hook_event_name":"UserPromptSubmit","prompt":"hello"}"#) == .human)
        #expect(kind(#"{"prompt":"  <task-notification>agent done</task-notification>"}"#) == .taskNotification)
        #expect(kind("{\"prompt\":\"a half-typed draft \(nudge)\"}") == .flightdeckNudge)
        #expect(kind("{\"prompt\":\"\(nudge)\"}") == .flightdeckNudge)
        #expect(kind("{\"prompt\":\"\(nudge) and then more\"}") == .human)
        #expect(kind(#"{"prompt":"see <task-notification> later"}"#) == .human)
        #expect(kind(#"{"hook_event_name":"UserPromptSubmit"}"#) == .unknown)
        #expect(kind(#"{"prompt":42}"#) == .unknown)
        #expect(kind(#"{"prompt":"hello"} junk"#) == .unknown)
        #expect(kind("not json") == .unknown)
    }

    // MARK: - RR8, RR9 (F6, SP-25)

    /// Bert holding hop 4 (a hop-4 message from Cleo offered and confirmed
    /// at a hook). His admitted hop-5 probe spends one of six burst tokens;
    /// either caller below uses at most two more, without requiring refill.
    private func worldWithBertAtHopFour() throws -> (world: World, token: SpawnToken) {
        let world = try makeWorld(seed: [
            F.record(from: Self.cleoID, senderName: "cleo", to: Self.bertID, recipientName: "bert", body: "hop four", hop: 4, createdAt: t0.addingTimeInterval(-10)),
        ])
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token).offered.count == 1, "premise: offered")
        deliver(world, "Stop", token: token)
        let premise = world.center.send(from: world.bert, toPaneID: world.cleo.paneID, body: "x", inReplyTo: nil, directory: world.directory, at: t0)
        try #require(premise.status == "queued", "premise: diagnostic hop does not refuse a send")
        try #require(premise.hop == 5, "premise: Bert holds hop 4")
        return (world, token)
    }

    /// **Row RR8, SP-25.** A main-session `UserPromptSubmit` that is an
    /// agent's task notification does not reset: Bert's next admitted send
    /// still carries diagnostic hop 5.
    ///
    /// Production edit that makes this fail: reset on any main-session
    /// `UserPromptSubmit`.
    @Test func aTaskNotificationPromptDoesNotResetTheHopChain() throws {
        let (world, token) = try worldWithBertAtHopFour()
        deliver(world, "UserPromptSubmit", token: token, at: t0.addingTimeInterval(1), promptKind: .taskNotification)
        let afterAgent = world.center.send(from: world.bert, toPaneID: world.cleo.paneID, body: "after agent", inReplyTo: nil, directory: world.directory, at: t0.addingTimeInterval(2))
        #expect(afterAgent.status == "queued")
        #expect(afterAgent.hop == 5)
        deliver(world, "UserPromptSubmit", token: token, at: t0.addingTimeInterval(3), promptKind: .unknown)
        let afterUnknown = world.center.send(from: world.bert, toPaneID: world.cleo.paneID, body: "after unknown", inReplyTo: nil, directory: world.directory, at: t0.addingTimeInterval(4))
        #expect(afterUnknown.status == "queued")
        #expect(afterUnknown.hop == 5, "an unclassifiable prompt does not reset either")
    }

    /// **Row RR9.** A human prompt still resets: Bert's next send is hop 1.
    ///
    /// Production edit that makes this fail: never reset.
    @Test func aHumanPromptStillResetsTheHopChain() throws {
        let (world, token) = try worldWithBertAtHopFour()
        deliver(world, "UserPromptSubmit", token: token, at: t0.addingTimeInterval(1), promptKind: .human)
        let afterHuman = world.center.send(from: world.bert, toPaneID: world.cleo.paneID, body: "after human", inReplyTo: nil, directory: world.directory, at: t0.addingTimeInterval(2))
        #expect(afterHuman.status == "queued")
        #expect(afterHuman.hop == 1)
    }

    /// **Rows RR8 and RR9 through the workspace.** Cleo holds hop 4 by a
    /// live chain. Her `/deliver` `UserPromptSubmit` whose body's prompt is
    /// a task notification leaves her next admitted send at diagnostic hop
    /// 5; a human prompt resets her to hop 1. The workspace must classify
    /// the raw body itself. Cleo spends four of six burst tokens: her chain
    /// send, the premise probe, after-agent send and after-human send.
    ///
    /// Production edit that makes this fail: the workspace not passing the
    /// classifier's result into `deliveryResponse`.
    @Test func theWorkspaceClassifiesThePromptBody() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try fixture.putBertAtHopThree()
        _ = try fixture.queue(from: fixture.bert, to: fixture.cleo, body: "hop four")
        try fixture.receive(as: fixture.cleo)
        let premise = try fixture.send(from: fixture.cleo, to: fixture.alice, body: "premise")
        try #require(premise.status == "queued")
        try #require(premise.hop == 5, "premise: Cleo holds hop 4")
        try fixture.deliver("UserPromptSubmit", from: fixture.cleo, prompt: "<task-notification>background agent finished</task-notification>")
        let afterAgent = try fixture.send(from: fixture.cleo, to: fixture.alice, body: "after agent")
        #expect(afterAgent.status == "queued")
        #expect(afterAgent.hop == 5)
        try fixture.deliver("UserPromptSubmit", from: fixture.cleo, prompt: "please continue")
        let afterHuman = try fixture.send(from: fixture.cleo, to: fixture.alice, body: "after human")
        #expect(afterHuman.status == "queued")
        #expect(afterHuman.hop == 1)
    }

    // MARK: - B3: the budget is inclusive

    /// **Falsifier B3.** A content request built exactly 1.0 s after accept
    /// is answered and offers (the budget is `<=`); 1.001 s is empty. A
    /// regression guard, declared: today's `<=` passes it; it exists because
    /// the `<` mutation survived the suite.
    ///
    /// Production edit that makes this fail: `<` for `<=` in the budget
    /// comparison (B3); a post-commit check with a strict `<`.
    @Test func theBudgetBoundaryIsInclusive() throws {
        let onTime = try makeWorld()
        let first = try queue(onTime, "exactly on time")
        let exact = t0.addingTimeInterval(1.0)
        let answered = deliver(onTime, "PostToolUse", token: SpawnToken.mint(), acceptedAt: t0, at: exact, clock: { exact })
        #expect(answered.offered == [first])

        let late = try makeWorld()
        let second = try queue(late, "just late")
        let past = t0.addingTimeInterval(1.001)
        let refused = deliver(late, "PostToolUse", token: SpawnToken.mint(), acceptedAt: t0, at: past, clock: { past })
        #expect(refused.body == nil)
        #expect(state(late, second) == .queued)
    }

    /// **Falsifier B3 through the real listener.** The shared clock returns
    /// T at accept and T + 1.0 s from then on: Bert's `PostToolUse` answers
    /// 200 and offers. With T + 1.001 s it answers 204. A regression guard,
    /// declared (passes on today's code).
    ///
    /// Production edit that makes this fail: `<` for `<=`.
    @Test func theBudgetBoundaryIsInclusiveThroughTheListener() async throws {
        let fixture = try await L.make(store: InMemoryPeerMessageStore())
        defer { fixture.stop() }
        let id = try fixture.send(to: fixture.bert, body: "boundary")
        let start = Date()
        fixture.clock.script([start, start.addingTimeInterval(1.0)])
        let exact = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: fixture.headers(fixture.bert), body: try fixture.bertEvent("PostToolUse"))
        #expect(exact.code == "200", "\(exact.diagnostic)")
        #expect(fixture.workspace.messages.record(id)?.state == .offered)

        let next = try fixture.send(to: fixture.bert, body: "past the boundary")
        let later = start.addingTimeInterval(10)
        fixture.clock.script([later, later.addingTimeInterval(1.001)])
        let past = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: fixture.headers(fixture.bert), body: try fixture.bertEvent("PostToolUse"))
        #expect(past.code == "204", "\(past.diagnostic)")
        #expect(fixture.workspace.messages.record(next)?.state == .queued)
    }

    // MARK: - RD1, RD2 (F8a, SP-23)

    /// **Row RD1, SP-23.** The offer's commit is slow: the store's update
    /// hook moves the shared clock 1.5 s forward, so the commit finishes
    /// after the budget. Through the workspace's `/deliver` closure: the
    /// answer is empty and the message is back to `queued`. Paired, same
    /// body: with the hook removed, the same request offers it.
    ///
    /// Production edit that makes this fail: remove the post-commit check,
    /// or the workspace not passing `attention.now` as `clock`.
    @Test func aCommitThatOutlastsTheBudgetIsRevertedThroughTheWorkspace() async throws {
        let store = HookedPeerMessageStore()
        let fixture = try await L.make(store: store)
        defer { fixture.stop() }
        let id = try fixture.send(to: fixture.bert, body: "slow commit")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.bert.id, attempt: 1)
        let sessionID = try #require(fixture.bert.claudeSessionID)
        let event = HookEvent(hookEventName: "PostToolUse", sessionID: sessionID, cwd: fixture.bert.identity.folderPath)
        let body = Data(try fixture.bertEvent("PostToolUse").utf8)
        let handler = try #require(fixture.workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        let clock = fixture.clock
        let acceptedAt = clock.current
        store.beforeUpdate = { count in
            if count == 1 { clock.current = clock.current.addingTimeInterval(1.5) }
        }
        let slow = handler(token, event, body, acceptedAt)
        #expect(slow.body == nil)
        #expect(slow.offered.isEmpty)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)

        store.beforeUpdate = nil
        let fast = handler(token, event, body, clock.current)
        #expect(fast.offered == [id], "paired positive: a commit inside the budget offers")
    }

    /// **Row RD2.** The commit outlasts the budget AND the revert write
    /// fails: the message stays `offered` but carries no token, so a later
    /// `Stop` from the same token does not confirm it, and a relaunch makes
    /// it `unconfirmed` (at most once).
    ///
    /// Production edit that makes this fail: keep the offer's token when the
    /// revert fails (the `Stop` would mark it `delivered`).
    @Test func aFailedRevertIsNeverConfirmedDelivered() throws {
        let world = try makeWorld()
        let id = try queue(world, "revert fails")
        let token = SpawnToken.mint()
        var clockNow = t0
        world.store.beforeUpdate = { count in
            if count == 1 { clockNow = t0.addingTimeInterval(1.5) }
            if count == 2 { throw HookedStoreFailure() }
        }
        let answer = deliver(world, "PostToolUse", token: token, acceptedAt: t0, at: t0, clock: { clockNow })
        #expect(answer.body == nil)
        #expect(state(world, id) == .offered, "the revert failed, so the row stays offered")
        world.store.beforeUpdate = nil
        deliver(world, "Stop", token: token, at: t0.addingTimeInterval(2))
        #expect(state(world, id) == .offered, "no token: the Stop confirms nothing")
        let relaunched = MessageCenter(store: world.store, isReadOnly: false)
        relaunched.load(now: t0.addingTimeInterval(3))
        #expect(relaunched.record(id)?.state == .unconfirmed)
    }

    // MARK: - RD3, RD4 (D14, F8b, SP-24)

    /// **Row RD3 (replaces both vacuous D14 tests).** The workspace's own
    /// listener is built over a response writer that fails at the socket.
    /// Bert's `/deliver` `PostToolUse` builds a 200 carrying the message
    /// (the writer saw it), the write fails, and the message is back to
    /// `queued`.
    ///
    /// Production edit that makes this fail: `/deliver` passing `[]` as
    /// `offeredOnFailure`; dropping the completion; the workspace not wiring
    /// `onResponseSendFailed`; `PaneWorkspace` ignoring `attentionListener`.
    @Test func aFailedDeliverWriteRequeuesThroughTheRealListener() async throws {
        let failing = FailingResponseSender()
        let fixture = try await L.make(store: InMemoryPeerMessageStore(), listener: HookListener(responseSender: failing.sender))
        defer { fixture.stop() }
        let id = try fixture.send(to: fixture.bert, body: "lost-in-the-write")
        _ = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: fixture.headers(fixture.bert), body: try fixture.bertEvent("PostToolUse"))
        #expect(failing.written.contains { String(decoding: $0, as: UTF8.self).contains("lost-in-the-write") }, "premise: the offer was built and handed to the writer")
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
    }

    /// **Row RD4, F8b, SP-24.** The same failing writer on `/mcp`: Bert's
    /// `receive_messages` result carried the message, the write failed, and
    /// the tool offer is back to `queued`.
    ///
    /// Production edit that makes this fail: `offeredOnFailure: []` on
    /// `/mcp`; `MCPToolRouter` not filling `MCPHTTPResponse.offered`.
    @Test func aFailedMCPWriteRequeuesToolOffersThroughTheRealListener() async throws {
        let failing = FailingResponseSender()
        let fixture = try await L.make(store: InMemoryPeerMessageStore(), listener: HookListener(responseSender: failing.sender))
        defer { fixture.stop() }
        let id = try fixture.send(to: fixture.bert, body: "lost-tool-result")
        let request = #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"receive_messages","arguments":{}}}"#
        _ = await MessagingRouteTests.curl(port: fixture.port, path: "/mcp", headersPath: fixture.headers(fixture.bert), body: request)
        #expect(failing.written.contains { String(decoding: $0, as: UTF8.self).contains("lost-tool-result") }, "premise: the tool result was built and handed to the writer")
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
    }

    // MARK: - RD5, RD7 (F9)

    /// **Row RD5.** After `/clear`, the `/deliver` `SessionStart` (source
    /// `clear`) carries a NEW session id before `/hook` has adopted it: it
    /// is answered with the instructions, and that turn's
    /// `UserPromptSubmit` with the new id offers. Also: an id held as the
    /// pane's `pendingClearSessionID` is accepted without a `SessionStart`.
    ///
    /// Production edit that makes this fail: accept only the known id
    /// (every post-clear event refused).
    @Test func aClearedConversationStillGetsInstructionsAndDelivery() throws {
        let known = UUID()
        let fresh = UUID()
        let world = try makeWorld(known: known)
        let id = try queue(world, "after clear")
        let token = SpawnToken.mint()
        let start = deliver(world, "SessionStart", token: token, sessionID: fresh, source: "clear")
        let body = try #require(start.body, "the post-clear SessionStart is answered")
        #expect(try JSONDecoder().decode(HookOutput.self, from: body).hookSpecificOutput.hookEventName == "SessionStart")
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: fresh, at: t0.addingTimeInterval(1)).offered == [id])

        let pending = UUID()
        let held = try makeWorld(known: known, pendingClear: pending)
        let heldID = try queue(held, "pending clear")
        #expect(deliver(held, "UserPromptSubmit", token: SpawnToken.mint(), sessionID: pending).offered == [heldID])
    }

    /// **Rows RD6, RD7.** A `SessionStart` from a cwd under
    /// `.claude/worktrees` cannot claim the token's main session: that id is
    /// still refused afterwards from the main folder. An id no `SessionStart`
    /// introduced stays refused (D19). Paired, same body: a main-folder
    /// `SessionStart` with a new id does claim it.
    ///
    /// Production edit that makes this fail: record the `SessionStart`'s id
    /// before (or without) the cwd half of the predicate.
    @Test func aWorktreeSessionStartCannotClaimTheMainSession() throws {
        let world = try makeWorld(known: UUID())
        let id = try queue(world, "main only")
        let token = SpawnToken.mint()
        let worktree = world.target.folder + "/.claude/worktrees/wt-9"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let worktreeSession = UUID()
        #expect(deliver(world, "SessionStart", token: token, sessionID: worktreeSession, cwd: worktree).body == nil)
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: worktreeSession).body == nil)
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: UUID()).body == nil, "D19: an unintroduced id is refused")
        #expect(state(world, id) == .queued)

        let mainSession = UUID()
        #expect(deliver(world, "SessionStart", token: token, sessionID: mainSession, at: t0.addingTimeInterval(1)).body != nil)
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: mainSession, at: t0.addingTimeInterval(2)).offered == [id])
    }

    // MARK: - DeliveryGate.isMain (the set form)

    /// The set form of the gate: an empty set accepts any session id; a
    /// member is accepted; a non-member is refused; an event with no
    /// session id is accepted; a subagent is refused whatever its id.
    ///
    /// Production edit that makes this fail: refuse on an empty set; ignore
    /// the set.
    @Test func theGateAcceptsExactlyTheAcceptedSessionIDs() {
        let folder = "/work/pane"
        let contained: (String, String) -> Bool? = { candidate, ancestor in candidate == ancestor || candidate.hasPrefix(ancestor + "/") }
        let member = UUID()
        func isMain(_ event: HookEvent, _ accepted: Set<UUID>) -> Bool {
            DeliveryGate.isMain(event, paneFolder: folder, acceptedSessionIDs: accepted, isContained: contained)
        }
        #expect(isMain(HookEvent(hookEventName: "Stop", sessionID: UUID(), cwd: folder), []))
        #expect(isMain(HookEvent(hookEventName: "Stop", sessionID: member, cwd: folder), [member, UUID()]))
        #expect(!isMain(HookEvent(hookEventName: "Stop", sessionID: UUID(), cwd: folder), [member]))
        #expect(isMain(HookEvent(hookEventName: "Stop", cwd: folder), [member]))
        #expect(!isMain(HookEvent(hookEventName: "Stop", sessionID: member, agentID: "agent", cwd: folder), [member]))
    }
}
