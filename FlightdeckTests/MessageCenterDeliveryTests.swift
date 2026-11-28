import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice B: `MessageCenter.deliveryResponse`, the
/// `/deliver` hook path (plan section 3.4). Rows D1-D11, D13, D14, D19, D22,
/// X1, X2, X3 (hook), X4-X7, X10, T10, G8's `/deliver` reset, SP-3's event
/// set, SP-4, SP-5 (hook), SP-6, SP-7, S3 (hook half), and the tool-offer
/// confirmation by `tool_use_id` (M14).
///
/// Bert's pane folder is a REAL temporary directory, because
/// `deliveryResponse` gates on `MainSessionPredicate` through
/// `CanonicalPathGuard` (realpath on both sides); every main-session event
/// carries that folder as its `cwd`. Budgets and limits are the plan's
/// literals: 1.0 s response budget, 8,000 / 6,000 UTF-16 context budgets.
/// Hop remains diagnostic beyond the former depth cap (rate plan R14).
@MainActor
@Suite("MessageCenter hook delivery (Slice B)")
struct MessageCenterDeliveryTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private let t0 = PeerMessagingFixtures.t0

    struct World {
        let store: InMemoryPeerMessageStore
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let cleo: PeerEndpoint
        let bertTarget: PeerDeliveryTarget
    }

    struct HookOutput: Decodable {
        struct Specific: Decodable { let hookEventName: String; let additionalContext: String }
        let hookSpecificOutput: Specific
    }

    /// Alice, Bert and Cleo in one workstream. Bert's target carries a real
    /// folder, `bertSessionID` as his known session id, and `bertCLI`.
    private func makeWorld(bertSessionID: UUID? = nil, bertCLI: CLIKind = .claude, readOnly: Bool = false, seed: [PeerMessageRecord] = []) throws -> World {
        let store = InMemoryPeerMessageStore()
        for record in seed {
            _ = try store.insert(record)
        }
        let center = MessageCenter(store: store, isReadOnly: readOnly)
        center.load(now: t0)
        let directory = FakePeerDirectory()
        let workstream = WorkstreamID()
        let alice = F.endpoint(Self.aliceID, name: "alice", workstream: workstream)
        let bert = F.endpoint(Self.bertID, name: "bert", workstream: workstream, cli: bertCLI)
        let cleo = F.endpoint(Self.cleoID, name: "cleo", workstream: workstream)
        for endpoint in [alice, bert, cleo] {
            directory.add(endpoint)
        }
        let target = PeerDeliveryTarget(
            paneID: bert.paneID,
            cli: bertCLI,
            folder: W.makeTempDirectory(),
            knownSessionID: bertSessionID,
            displayName: "bert",
            workstreamID: workstream,
            workstreamName: "alpha"
        )
        return World(store: store, center: center, directory: directory, alice: alice, bert: bert, cleo: cleo, bertTarget: target)
    }

    /// Fixed ids, so a seeded record can address a pane before the world
    /// exists.
    private static let aliceID = PaneID()
    private static let bertID = PaneID()
    private static let cleoID = PaneID()

    @discardableResult
    private func send(_ world: World, from sender: PeerEndpoint, to recipient: PaneID, body: String = "hello", at now: Date? = nil) -> PeerSendResult {
        world.center.send(from: sender, toPaneID: recipient, body: body, inReplyTo: nil, directory: world.directory, at: now ?? t0)
    }

    private func queue(_ world: World, _ body: String, from sender: PeerEndpoint? = nil) throws -> PeerMessageID {
        try #require(send(world, from: sender ?? world.alice, to: world.bert.paneID, body: body).messageID, "fixture premise: the send queued")
    }

    /// Amendment 2 input changes (no expectation changes): `promptKind`
    /// defaults to `.human` (F6: only a human prompt resets the hop chain,
    /// and these fixtures' prompts stand for a human's), and `clock` is held
    /// at the build instant (F8a: the post-commit budget check reads it; the
    /// synthetic `t0` is days before the real `Date()`).
    @discardableResult
    private func deliver(_ world: World, _ eventName: String, token: SpawnToken, cwd: String? = nil, sessionID: UUID? = nil, agentID: String? = nil, toolUseID: String? = nil, acceptedAt: Date? = nil, at now: Date? = nil, promptKind: DeliveryPromptKind = .human) -> DeliveryAnswer {
        let when = now ?? t0
        let event = HookEvent(hookEventName: eventName, sessionID: sessionID, agentID: agentID, cwd: cwd ?? world.bertTarget.folder, toolUseID: toolUseID)
        return world.center.deliveryResponse(event: event, token: token, pane: world.bertTarget, acceptedAt: acceptedAt ?? when, at: when, promptKind: promptKind, clock: { when })
    }

    private func output(_ answer: DeliveryAnswer) throws -> HookOutput.Specific {
        let body = try #require(answer.body, "the answer carries a body")
        return try JSONDecoder().decode(HookOutput.self, from: body).hookSpecificOutput
    }

    private func state(_ world: World, _ id: PeerMessageID) -> PeerMessageState? {
        world.center.record(id)?.state
    }

    // MARK: - D1, D2: content boundaries

    /// **Row D1.** A main-session `PostToolUse` answers the exact hook
    /// output naming `PostToolUse`, whose context is the framed message
    /// (preamble for one, the lowercase id, the body); the answer lists it
    /// as offered and it is `offered` via `hook` at this instant, persisted.
    ///
    /// Production edit that makes this fail: answer `204` on `PostToolUse`;
    /// record `offeredVia = .tool`; return the body before persisting.
    @Test func aPostToolUseBoundaryOffersQueuedMessages() throws {
        let world = try makeWorld()
        let id = try queue(world, "zebra-41")
        let answer = deliver(world, "PostToolUse", token: SpawnToken.mint())
        let out = try output(answer)
        #expect(out.hookEventName == "PostToolUse")
        #expect(out.additionalContext.hasPrefix("Flightdeck delivered 1 message(s)"))
        #expect(out.additionalContext.contains("[Flightdeck peer message \(F.lower(id))]"))
        #expect(out.additionalContext.contains("zebra-41"))
        #expect(answer.offered == [id])
        let record = try #require(world.center.record(id))
        #expect(record.state == .offered)
        #expect(record.offeredVia == .hook)
        #expect(record.offeredAt == t0)
        #expect(try world.store.loadAll().first { $0.id == id }?.state == .offered, "persisted")
    }

    /// **Row D2.** `UserPromptSubmit` offers the same way and the output
    /// names `UserPromptSubmit` (SP-3's echo).
    ///
    /// Production edit that makes this fail: hard-code `PostToolUse` as the
    /// event name (Claude then rejects the output, M4).
    @Test func aUserPromptSubmitBoundaryOffersAndEchoesItsEvent() throws {
        let world = try makeWorld()
        let id = try queue(world, "okapi-7")
        let answer = deliver(world, "UserPromptSubmit", token: SpawnToken.mint())
        #expect(try output(answer).hookEventName == "UserPromptSubmit")
        #expect(answer.offered == [id])
    }

    // MARK: - D3, D4, D5

    /// **Rows D3 and D20.** `SessionStart` answers the pane's instructions
    /// with its waiting count (two) and no bodies; nothing is offered and
    /// both stay `queued`. The context is exactly
    /// `sessionStartInstructions` for this pane.
    ///
    /// Production edit that makes this fail: offer bodies at
    /// `SessionStart`; count offered messages as waiting.
    @Test func sessionStartCarriesInstructionsNeverBodies() throws {
        let world = try makeWorld()
        let first = try queue(world, "body-one")
        let second = try queue(world, "body-two")
        let answer = deliver(world, "SessionStart", token: SpawnToken.mint())
        let out = try output(answer)
        #expect(out.hookEventName == "SessionStart")
        #expect(!out.additionalContext.contains("body-one"))
        #expect(!out.additionalContext.contains("body-two"))
        #expect(out.additionalContext == PeerMessageText.sessionStartInstructions(paneID: world.bert.paneID, paneName: "bert", workstreamID: world.bertTarget.workstreamID, workstreamName: "alpha", waitingCount: 2))
        #expect(answer.offered.isEmpty)
        #expect(state(world, first) == .queued)
        #expect(state(world, second) == .queued)
    }

    /// **Rows D4, D5.** With a message waiting, `Stop` answers empty
    /// (Claude would inject a Stop block as a user turn, M5; Codex rejects
    /// `additionalContext` on Stop), as do `PreToolUse`,
    /// `PermissionRequest`, `Notification` and an unknown event; the message
    /// stays `queued`. Paired: a `PostToolUse` afterwards offers it.
    ///
    /// Production edit that makes this fail: put `Stop` in the content set.
    @Test func stopNeverCarriesContent() throws {
        let world = try makeWorld()
        let id = try queue(world, "waiting")
        let token = SpawnToken.mint()
        for eventName in ["Stop", "PreToolUse", "PermissionRequest", "Notification", "SubagentStop", "FutureEvent"] {
            let answer = deliver(world, eventName, token: token)
            #expect(answer.body == nil, "\(eventName) answers empty")
            #expect(answer.offered.isEmpty, "\(eventName) offers nothing")
        }
        #expect(state(world, id) == .queued)
        #expect(deliver(world, "PostToolUse", token: token).offered == [id], "paired positive")
    }

    // MARK: - D6 / X5 / SP-6

    /// **Row D6, race X5, SP-6.** The same request with `acceptedAt` 1.5 s
    /// and 1.001 s before the build answers empty and offers nothing (the
    /// message stays `queued`); 0.5 s before offers it (the positive
    /// control).
    ///
    /// Production edit that makes this fail: drop the budget comparison;
    /// compare with `>= 2`.
    @Test func aLateDeliveryAnswersEmptyAndOffersNothing() throws {
        let world = try makeWorld()
        let id = try queue(world, "late")
        let token = SpawnToken.mint()
        for lateness in [1.5, 1.001] {
            let answer = deliver(world, "PostToolUse", token: token, acceptedAt: t0.addingTimeInterval(-lateness))
            #expect(answer.body == nil, "\(lateness) s late")
            #expect(answer.offered.isEmpty)
            #expect(state(world, id) == .queued)
        }
        let onTime = deliver(world, "PostToolUse", token: token, acceptedAt: t0.addingTimeInterval(-0.5))
        #expect(onTime.offered == [id])
    }

    // MARK: - D7, D8, D13, D19 (SP-7 through the real gate)

    /// **Row D7.** A subagent's `PostToolUse` (`agent_id` set) gets nothing;
    /// a subagent's `Stop` confirms nothing. Paired: the main session's
    /// `PostToolUse` offers, and its `Stop` confirms.
    ///
    /// Production edit that makes this fail: skip the gate.
    @Test func subagentEventsNeverReceiveOrConfirm() throws {
        let world = try makeWorld()
        let id = try queue(world, "for the main session")
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token, agentID: "agent-7").body == nil)
        #expect(state(world, id) == .queued)
        #expect(deliver(world, "PostToolUse", token: token).offered == [id])
        deliver(world, "Stop", token: token, agentID: "agent-7")
        #expect(state(world, id) == .offered, "a subagent Stop confirms nothing")
        deliver(world, "Stop", token: token)
        #expect(state(world, id) == .delivered)
    }

    /// **Row D8.** A `cwd` under `<folder>/.claude/worktrees` (the directory
    /// exists, so the real path check resolves it) gets nothing. Paired:
    /// `<folder>/.claude` itself is inside and offers.
    ///
    /// Production edit that makes this fail: drop the worktrees exclusion.
    @Test func aWorktreeSubSessionIsNotMain() throws {
        let world = try makeWorld()
        let worktree = world.bertTarget.folder + "/.claude/worktrees/wt-1"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let id = try queue(world, "not for the worktree")
        #expect(deliver(world, "PostToolUse", token: SpawnToken.mint(), cwd: worktree).body == nil)
        #expect(state(world, id) == .queued)
        #expect(deliver(world, "PostToolUse", token: SpawnToken.mint(), cwd: world.bertTarget.folder + "/.claude").offered == [id])
    }

    /// **Row D13.** The agent `cd`s outside the pane folder: the hook gets
    /// nothing and the message waits, but `receive_messages` (not gated on
    /// `cwd`) still pulls it. Paired positive in the same body: once he is
    /// back inside the folder, the same `PostToolUse` IS main and offers
    /// the next message, so the test cannot pass on a gate that is never
    /// main.
    ///
    /// Production edit that makes this fail: gate the pull on the folder
    /// too; skip the `cwd` check at the hook; a gate that refuses every
    /// event.
    @Test func aCwdOutsideThePaneFolderIsNotMain() throws {
        let world = try makeWorld()
        let id = try queue(world, "outside")
        let elsewhere = W.makeTempDirectory()
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token, cwd: elsewhere).body == nil)
        #expect(state(world, id) == .queued)
        let pulled = world.center.receive(token: SpawnToken.mint(), pane: world.bertTarget, toolUseID: "toolu_1", at: t0)
        #expect(pulled.text?.contains("outside") == true)

        let next = try queue(world, "back inside", from: world.cleo)
        let inside = deliver(world, "PostToolUse", token: token, cwd: world.bertTarget.folder, at: t0.addingTimeInterval(1))
        #expect(inside.offered == [next])
        #expect(state(world, next) == .offered)
    }

    /// **Row D19.** Bert knows his session id: an event with another one
    /// gets nothing; with his own, it offers.
    ///
    /// Production edit that makes this fail: pass the gate an empty
    /// accepted-session set (dropping the pane's known id).
    @Test func aForeignSessionIDIsNotMain() throws {
        let known = UUID()
        let world = try makeWorld(bertSessionID: known)
        let id = try queue(world, "session gated")
        #expect(deliver(world, "PostToolUse", token: SpawnToken.mint(), sessionID: UUID()).body == nil)
        #expect(state(world, id) == .queued)
        #expect(deliver(world, "PostToolUse", token: SpawnToken.mint(), sessionID: known).offered == [id])
    }

    // MARK: - D9 / X3 (hook), SP-4

    /// **Row D9, race X3, SP-4 on the hook path.** Offered at `PostToolUse`
    /// under T1; T1 retires; the message is `unconfirmed`, and the new
    /// spawn's `UserPromptSubmit` under T2 does not carry it.
    ///
    /// Production edit that makes this fail: requeue on respawn.
    @Test func retiringATokenMakesItsHookOffersUnconfirmedNeverRequeued() throws {
        let world = try makeWorld()
        let id = try queue(world, "once only")
        let t1 = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: t1).offered == [id], "premise: offered under T1")
        world.center.noteTokenRetired(t1)
        #expect(state(world, id) == .unconfirmed)
        let answer = deliver(world, "UserPromptSubmit", token: SpawnToken.mint(), at: t0.addingTimeInterval(1))
        #expect(answer.body == nil)
        #expect(!answer.offered.contains(id))
    }

    // MARK: - D10, D22: confirmation

    /// **Row D10.** Each confirmer (`UserPromptSubmit`, `SessionStart`,
    /// `Stop`), main and from the offering token, turns the earlier
    /// `PostToolUse` offer `delivered`; and the offer raised Bert's hop, so
    /// his next send is hop 2.
    ///
    /// Production edit that makes this fail: drop a confirmer; confirm
    /// nothing; skip `noteOffered` on the hook path.
    @Test func aBoundaryConfirmsEarlierOffers() throws {
        for confirmer in ["UserPromptSubmit", "SessionStart", "Stop"] {
            let world = try makeWorld()
            let id = try queue(world, "confirm me")
            let token = SpawnToken.mint()
            #expect(deliver(world, "PostToolUse", token: token).offered == [id], "\(confirmer): premise")
            deliver(world, confirmer, token: token, at: t0.addingTimeInterval(1))
            #expect(state(world, id) == .delivered, "\(confirmer) confirms")
            #expect(send(world, from: world.bert, to: world.alice.paneID).hop == 2, "\(confirmer): the offer raised Bert's hop")
        }
    }

    /// A later `PostToolUse` is not a confirmer (parallel tool calls can
    /// issue it concurrently), and a confirmer from ANOTHER token confirms
    /// nothing.
    ///
    /// Production edit that makes this fail: confirm on any later request;
    /// confirm by pane rather than by token.
    @Test func onlyABoundaryFromTheOfferingTokenConfirms() throws {
        let world = try makeWorld()
        let id = try queue(world, "careful")
        let token = SpawnToken.mint()
        deliver(world, "PostToolUse", token: token)
        deliver(world, "PostToolUse", token: token, at: t0.addingTimeInterval(1))
        #expect(state(world, id) == .offered, "a later PostToolUse does not confirm")
        deliver(world, "Stop", token: SpawnToken.mint(), at: t0.addingTimeInterval(2))
        #expect(state(world, id) == .offered, "another token's Stop does not confirm")
        deliver(world, "Stop", token: token, at: t0.addingTimeInterval(3))
        #expect(state(world, id) == .delivered, "paired positive")
    }

    /// **Row D22.** A turn interrupted after a `PostToolUse` offer (no
    /// `Stop`): the next `UserPromptSubmit` confirms the earlier offer and,
    /// in the same request, offers the message queued since, which is
    /// `offered`, not `delivered`.
    ///
    /// Production edit that makes this fail: confirm after offering in the
    /// same request (the new offer would read `delivered`).
    @Test func anInterruptedTurnConfirmsAtTheNextPrompt() throws {
        let world = try makeWorld()
        let first = try queue(world, "before the interrupt")
        let token = SpawnToken.mint()
        deliver(world, "PostToolUse", token: token)
        let second = try queue(world, "after the interrupt", from: world.cleo)
        let answer = deliver(world, "UserPromptSubmit", token: token, at: t0.addingTimeInterval(5))
        #expect(state(world, first) == .delivered)
        #expect(answer.offered == [second])
        #expect(state(world, second) == .offered)
    }

    // MARK: - D11, SP-8 at the hook

    /// **Row D11.** Two 4,000-unit messages under the Claude budget of
    /// 8,000: the first boundary offers only the first, the next offers
    /// the second.
    ///
    /// Production edit that makes this fail: ignore the budget at the hook.
    @Test func packingStopsAtBudgetAndKeepsFIFOAtTheHook() throws {
        let world = try makeWorld()
        let first = try queue(world, String(repeating: "a", count: 4_000))
        let second = try queue(world, String(repeating: "b", count: 4_000), from: world.cleo)
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token).offered == [first])
        #expect(state(world, second) == .queued)
        #expect(deliver(world, "PostToolUse", token: token, at: t0.addingTimeInterval(1)).offered == [second])
    }

    /// The hook budget follows the pane's CLI: two 3,000-unit messages to a
    /// Codex Bert go one per boundary (6,000), where Claude would take both
    /// (the previous suite's pull fixture).
    ///
    /// Production edit that makes this fail: use the Claude budget for
    /// every CLI at the hook.
    @Test func theCodexBudgetAppliesAtTheHook() throws {
        let world = try makeWorld(bertCLI: .codex)
        let first = try queue(world, String(repeating: "a", count: 3_000))
        _ = try queue(world, String(repeating: "b", count: 3_000), from: world.cleo)
        #expect(deliver(world, "PostToolUse", token: SpawnToken.mint()).offered == [first])
    }

    // MARK: - X1, X2

    /// **Race X1, both orders.** Send then deliver: the response carries the
    /// message. Deliver (nothing queued: empty) then send: the next boundary
    /// carries it.
    ///
    /// Production edit that makes this fail: cache the queue per token.
    @Test func aSendAndADeliveryInEitherOrder() throws {
        let sendFirst = try makeWorld()
        let early = try queue(sendFirst, "send first")
        #expect(deliver(sendFirst, "PostToolUse", token: SpawnToken.mint()).offered == [early])

        let deliverFirst = try makeWorld()
        let token = SpawnToken.mint()
        #expect(deliver(deliverFirst, "PostToolUse", token: token).body == nil, "nothing queued yet")
        let late = try queue(deliverFirst, "deliver first")
        #expect(deliver(deliverFirst, "PostToolUse", token: token, at: t0.addingTimeInterval(1)).offered == [late])
    }

    /// **Race X2.** Two back-to-back `PostToolUse` requests from one token
    /// (parallel tool calls) with m1 and m2 at 4,000 units: the first body
    /// carries exactly m1, the second exactly m2; no id is in both.
    ///
    /// Production edit that makes this fail: read the queue before marking
    /// the first response's offers.
    @Test func twoConcurrentDeliveriesSplitTheQueue() throws {
        let world = try makeWorld()
        let m1 = try queue(world, String(repeating: "a", count: 4_000))
        let m2 = try queue(world, String(repeating: "b", count: 4_000), from: world.cleo)
        let token = SpawnToken.mint()
        let one = deliver(world, "PostToolUse", token: token)
        let two = deliver(world, "PostToolUse", token: token)
        #expect(one.offered == [m1])
        #expect(two.offered == [m2])
        let firstText = try output(one).additionalContext
        let secondText = try output(two).additionalContext
        #expect(!firstText.contains(F.lower(m2)))
        #expect(!secondText.contains(F.lower(m1)))
    }

    // MARK: - X4

    /// **Race X4, both orders.** Confirm then retire: `delivered` stays.
    /// Retire then a late confirm from the retired token: `unconfirmed`
    /// stays.
    ///
    /// Production edit that makes this fail: let a retired token's request
    /// confirm; let retirement demote a delivered message.
    @Test func confirmAndRetireInBothOrders() throws {
        let confirmFirst = try makeWorld()
        let a = try queue(confirmFirst, "a")
        let t1 = SpawnToken.mint()
        deliver(confirmFirst, "PostToolUse", token: t1)
        deliver(confirmFirst, "Stop", token: t1)
        confirmFirst.center.noteTokenRetired(t1)
        #expect(state(confirmFirst, a) == .delivered)

        let retireFirst = try makeWorld()
        let b = try queue(retireFirst, "b")
        let t2 = SpawnToken.mint()
        deliver(retireFirst, "PostToolUse", token: t2)
        retireFirst.center.noteTokenRetired(t2)
        deliver(retireFirst, "Stop", token: t2)
        #expect(state(retireFirst, b) == .unconfirmed)
    }

    // MARK: - G8 / X6

    /// Seeds Bert holding hop 4 (a hop-4 message from Cleo, offered at a
    /// hook and confirmed) and Alice holding hop 1 (a hop-1 message she
    /// pulled). A single probe checks diagnostic hop 5 and spends one
    /// token when queued; callers must count that probe in any burst.
    private func worldWithBertAtHopFour() throws -> (world: World, token: SpawnToken) {
        let world = try makeWorld(seed: [
            F.record(from: Self.cleoID, senderName: "cleo", to: Self.bertID, recipientName: "bert", body: "hop four", hop: 4, createdAt: t0.addingTimeInterval(-10)),
            F.record(from: Self.cleoID, senderName: "cleo", to: Self.aliceID, recipientName: "alice", body: "hop one", hop: 1, createdAt: t0.addingTimeInterval(-10)),
        ])
        let token = SpawnToken.mint()
        _ = world.center.receive(token: SpawnToken.mint(), pane: F.target(for: world.alice), toolUseID: nil, at: t0)
        let answer = deliver(world, "PostToolUse", token: token)
        #expect(answer.offered.count == 1, "premise: Bert was offered the hop-4 message")
        #expect(try output(answer).additionalContext.contains("hop four"))
        let offeredID = try #require(answer.offered.first)
        #expect(world.center.record(offeredID)?.hop == 4)
        #expect(state(world, offeredID) == .offered)
        deliver(world, "Stop", token: token)
        #expect(state(world, offeredID) == .delivered, "premise: Stop confirmed the hook offer")
        let reply = send(world, from: world.bert, to: world.cleo.paneID)
        #expect(reply.hop == 5, "premise: Bert holds diagnostic hop 4")
        return (world, token)
    }

    /// **R14.** A hop-4 hook offer confirmed by Stop permits a durable
    /// hop-5 reply. Production edit that makes this fail: restore the
    /// former hop guard, or fail to advance hop through the hook path.
    @Test func aHighHopHookOfferPermitsADurableReply() throws {
        let (world, _) = try worldWithBertAtHopFour()
        let reply = send(world, from: world.bert, to: world.cleo.paneID, body: "hook reply", at: t0.addingTimeInterval(1))
        #expect(reply.hop == 5)
        #expect(reply.status == "queued")
        #expect(reply.refusal == nil)
        let id = try #require(reply.messageID)
        let stored = try #require(world.store.loadAll().first { $0.id == id })
        #expect(stored.state == .queued)
        #expect(stored.hop == 5)
        #expect(stored.body == "hook reply")
    }

    /// **Race X6, row G8.** Bert holds hop 4. Alice (hop 1) sends him m at
    /// hop 2. His human `UserPromptSubmit` resets his hop to 0 BEFORE this
    /// request's own offer raises it to 2, so his next send is hop 3.
    /// Reset-after-offer would give 1; no reset gives diagnostic hop 5.
    ///
    /// Production edit that makes this fail: reset after the offer; never
    /// reset on `UserPromptSubmit`.
    @Test func aHumanTurnResetsHopBeforeItsOwnOffers() throws {
        let (world, token) = try worldWithBertAtHopFour()
        let m = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "hop two").messageID)
        #expect(world.center.record(m)?.hop == 2, "premise: Alice sent at hop 2")
        let answer = deliver(world, "UserPromptSubmit", token: token, at: t0.addingTimeInterval(1))
        #expect(answer.offered == [m])
        let reply = send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(2))
        #expect(reply.status == "queued")
        #expect(reply.hop == 3)
    }

    /// A subagent's `UserPromptSubmit` is not a human turn: Bert still
    /// holds hop 4.
    ///
    /// Production edit that makes this fail: reset on any
    /// `UserPromptSubmit`, gated or not.
    @Test func aSubagentPromptDoesNotResetHop() throws {
        let (world, token) = try worldWithBertAtHopFour()
        deliver(world, "UserPromptSubmit", token: token, agentID: "agent-2", at: t0.addingTimeInterval(1))
        let reply = send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(2))
        #expect(reply.status == "queued")
        #expect(reply.refusal == nil)
        #expect(reply.hop == 5)
    }

    /// **Row G8, the direct entry.** `noteHumanTurn(paneID:)` resets Bert's
    /// hop: his next send is hop 1.
    ///
    /// Production edit that makes this fail: leave `noteHumanTurn` a no-op.
    @Test func noteHumanTurnResetsHop() throws {
        let (world, _) = try worldWithBertAtHopFour()
        world.center.noteHumanTurn(paneID: world.bert.paneID)
        #expect(send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(1)).hop == 1)
    }

    /// **R6, characterization.** Real delivery paths for a human prompt,
    /// an auto-deliver nudge prompt and a subagent prompt leave Bert's
    /// drained bucket empty. Confirm the earlier hook offer before the
    /// prompt so confirmation cannot re-raise a human reset's diagnostic
    /// hop. Only the human resets hop; +20 s permits one send for every
    /// path. Production edit that makes this
    /// fail: reset rate on prompts, or reset hop for an auto/subagent turn.
    @Test(arguments: ["human", "autoNudge", "subagent"])
    func promptsDoNotRefillADrainedSender(_ prompt: String) throws {
        let world = try makeWorld(seed: [
            F.record(from: Self.cleoID, senderName: "cleo", to: Self.bertID, recipientName: "bert", body: "diagnostic hop two", hop: 2),
        ])
        let token = SpawnToken.mint()
        for _ in 1...6 {
            #expect(send(world, from: world.bert, to: world.cleo.paneID).status == "queued")
        }
        #expect(send(world, from: world.bert, to: world.cleo.paneID).refusal == .senderRateLimit, "premise: drained before any prompt")
        let offered = deliver(world, "PostToolUse", token: token)
        #expect(try output(offered).additionalContext.contains("diagnostic hop two"))
        #expect(offered.offered.count == 1)
        let offeredID = try #require(offered.offered.first)
        #expect(world.center.record(offeredID)?.hop == 2)
        #expect(state(world, offeredID) == .offered)
        let confirmed = deliver(world, "Stop", token: token)
        #expect(confirmed.body == nil)
        #expect(confirmed.offered.isEmpty)
        #expect(state(world, offeredID) == .delivered, "premise: Stop confirmed the earlier offer before the prompt")
        let beforePrompt = send(world, from: world.bert, to: world.cleo.paneID)
        #expect(beforePrompt.hop == 3, "premise: confirmed hop 2 remains diagnostic hop 2+1")
        #expect(beforePrompt.refusal == .senderRateLimit, "premise: confirmation left the sender drained")
        let kind: DeliveryPromptKind = prompt == "autoNudge" ? .flightdeckNudge : .human
        let agentID: String? = prompt == "subagent" ? "agent-2" : nil
        deliver(world, "UserPromptSubmit", token: token, agentID: agentID, promptKind: kind)
        let expectedHop = prompt == "human" ? 1 : 3 // 0+1 after reset; otherwise offered 2+1.
        let afterPrompt = send(world, from: world.bert, to: world.cleo.paneID)
        #expect(afterPrompt.hop == expectedHop)
        #expect(afterPrompt.refusal == .senderRateLimit)
        let refilled = send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(refilled.hop == expectedHop)
        #expect(refilled.status == "queued")
        #expect(refilled.refusal == nil)
        let spent = send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(spent.refusal == .senderRateLimit)
    }

    // MARK: - D14, X7

    /// **Row D14.** When the response carrying an offer could not be
    /// written, the message goes back to `queued` (persisted) and the next
    /// boundary offers it again.
    ///
    /// Production edit that makes this fail: leave it `offered`.
    @Test func aFailedResponseSendRequeuesItsOffers() throws {
        let world = try makeWorld()
        let id = try queue(world, "retry me")
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token).offered == [id], "premise")
        world.center.noteResponseSendFailed([id])
        #expect(state(world, id) == .queued)
        #expect(try world.store.loadAll().first { $0.id == id }?.state == .queued, "persisted")
        #expect(deliver(world, "PostToolUse", token: token, at: t0.addingTimeInterval(1)).offered == [id])
    }

    /// **Race X7.** A send failure reported after a confirmer changes
    /// nothing: `delivered` stays. Nor does it revive an `unconfirmed`.
    ///
    /// Production edit that makes this fail: requeue unconditionally.
    @Test func aSendFailureAfterAConfirmerChangesNothing() throws {
        let world = try makeWorld()
        let delivered = try queue(world, "confirmed first")
        let token = SpawnToken.mint()
        deliver(world, "PostToolUse", token: token)
        deliver(world, "Stop", token: token)
        world.center.noteResponseSendFailed([delivered])
        #expect(state(world, delivered) == .delivered)

        let retired = try queue(world, "retired first", from: world.cleo)
        let other = SpawnToken.mint()
        deliver(world, "PostToolUse", token: other, at: t0.addingTimeInterval(1))
        world.center.noteTokenRetired(other)
        world.center.noteResponseSendFailed([retired])
        #expect(state(world, retired) == .unconfirmed)
    }

    // MARK: - X10

    /// **Race X10.** Bert is removed while his message is `offered`; his
    /// still-registered token's `Stop` then answers empty and the message
    /// stays `recipientDeleted`.
    ///
    /// Production edit that makes this fail: confirm by token without
    /// checking the state.
    @Test func aDeliverForARemovedRecipientChangesNothing() throws {
        let world = try makeWorld()
        let id = try queue(world, "gone")
        let token = SpawnToken.mint()
        #expect(deliver(world, "PostToolUse", token: token).offered == [id], "premise")
        world.center.noteRecipientRemoved(world.bert.paneID)
        let stop = deliver(world, "Stop", token: token)
        #expect(stop.body == nil)
        #expect(state(world, id) == .recipientDeleted)
    }

    // MARK: - SP-5, S3

    /// **SP-5 on the hook path.** The fake store refuses the offer commit:
    /// the answer is empty and the message stays `queued`. Paired, in the
    /// same body: the next boundary (the one-shot failure spent) offers it.
    ///
    /// Production edit that makes this fail: build the body first and
    /// persist in the send completion.
    @Test func aFailedOfferCommitAnswersEmptyAndKeepsQueued() throws {
        let world = try makeWorld()
        let id = try queue(world, "commit first")
        world.store.failNextUpdate = true
        let token = SpawnToken.mint()
        let answer = deliver(world, "PostToolUse", token: token)
        #expect(answer.body == nil)
        #expect(answer.offered.isEmpty)
        #expect(state(world, id) == .queued)
        #expect(deliver(world, "PostToolUse", token: token, at: t0.addingTimeInterval(1)).offered == [id])
    }

    /// **Row S3, the hook half.** A read-only center offers nothing at a
    /// boundary, though a queued row loaded from the store is waiting.
    /// Paired: the same seed on a writable center is offered.
    ///
    /// Production edit that makes this fail: offer without checking
    /// writability.
    @Test func aReadOnlyCenterOffersNothingAtTheHook() throws {
        let seed = F.record(from: Self.aliceID, to: Self.bertID, recipientName: "bert", body: "read only", createdAt: t0.addingTimeInterval(-10))
        let readOnly = try makeWorld(readOnly: true, seed: [seed])
        #expect(readOnly.center.record(seed.id)?.state == .queued, "premise: loaded")
        #expect(deliver(readOnly, "PostToolUse", token: SpawnToken.mint()).body == nil)
        #expect(readOnly.center.record(seed.id)?.state == .queued)
        let writable = try makeWorld(seed: [seed])
        #expect(deliver(writable, "PostToolUse", token: SpawnToken.mint()).offered == [seed.id])
    }

    // MARK: - Tool offers: M14, T10

    /// **Plan M14.** A `receive_messages` offer with call id K is confirmed
    /// by the main-session `PostToolUse` whose `tool_use_id` is K. A
    /// `PostToolUse` with another id leaves it `offered`, and the next
    /// boundary confirms it as for a hook offer.
    ///
    /// Production edit that makes this fail: never match `tool_use_id`;
    /// match any `PostToolUse`.
    @Test func aToolOfferIsConfirmedByItsOwnPostToolUse() throws {
        let world = try makeWorld()
        let matched = try queue(world, "pulled one")
        let token = SpawnToken.mint()
        _ = world.center.receive(token: token, pane: world.bertTarget, toolUseID: "toolu_K", at: t0)
        #expect(state(world, matched) == .offered, "premise: pulled")
        deliver(world, "PostToolUse", token: token, toolUseID: "toolu_other")
        #expect(state(world, matched) == .offered, "another call id confirms nothing")
        deliver(world, "PostToolUse", token: token, toolUseID: "toolu_K")
        #expect(state(world, matched) == .delivered)

        let unmatched = try queue(world, "pulled two", from: world.cleo)
        _ = world.center.receive(token: token, pane: world.bertTarget, toolUseID: "toolu_L", at: t0.addingTimeInterval(1))
        deliver(world, "Stop", token: token, at: t0.addingTimeInterval(2))
        #expect(state(world, unmatched) == .delivered, "no matching PostToolUse: the next boundary confirms")
    }

    /// **Row T10.** The `PostToolUse` matching the tool offer's call id
    /// comes from a subagent (`agent_id` set): the message is
    /// `deliveredToSubagent`, and the answer is empty.
    ///
    /// Production edit that makes this fail: report `delivered`; ignore the
    /// subagent's `PostToolUse` entirely (it stays `offered`).
    @Test func aToolOfferToASubagentIsLabelledNotDelivered() throws {
        let world = try makeWorld()
        let id = try queue(world, "subagent pulled")
        let token = SpawnToken.mint()
        _ = world.center.receive(token: token, pane: world.bertTarget, toolUseID: "toolu_S", at: t0)
        let answer = deliver(world, "PostToolUse", token: token, agentID: "agent-9", toolUseID: "toolu_S")
        #expect(answer.body == nil)
        #expect(state(world, id) == .deliveredToSubagent)
    }
}
