import Foundation
import Testing
@testable import KlassTerm

/// Worktree Main Session Delivery, Batch B (rows W3, W13-W17, W35):
/// `MessageCenter.deliveryResponse` with a real pane folder and a real
/// worktree directory on disk, so the main-session gate resolves real paths
/// through `CanonicalPathGuard.contains`.
///
/// The rule under test: a `/deliver` event with no `agent_id` whose
/// `session_id` the pane accepts (the known id, the pending `/clear` id, or
/// the id this token's own root-cwd `SessionStart` introduced) is main even
/// when its `cwd` is under `<folder>/.claude/worktrees`. A worktree-cwd
/// `SessionStart` still cannot introduce an id, and an `agent_id` event is
/// still never main.
///
/// Every worktree cwd comes from `PeerReleaseFixture.worktreeCWD(inFolder:
/// name:)`, which creates the directory and requires (by `realpath(3)` and
/// by the production guard) that it sits inside the pane folder and under
/// `.claude/worktrees`. Without that, base would refuse these events for
/// the wrong reason.
@MainActor
@Suite("Worktree main session delivery (MessageCenter)")
struct WorktreeMainSessionDeliveryTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias P = PeerReleaseFixture
    private let t0 = PeerMessagingFixtures.t0

    struct HookOutput: Decodable {
        struct Specific: Decodable { let hookEventName: String; let additionalContext: String }
        let hookSpecificOutput: Specific
    }

    // MARK: - World (copied from Amendment2DeliveryTests.makeWorld, plus a CLI)

    struct World {
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let target: PeerDeliveryTarget
        let worktree: String
    }

    private func makeWorld(known: UUID?, cli: CLIKind = .claude) throws -> World {
        let store = HookedPeerMessageStore()
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let directory = FakePeerDirectory()
        let workstream = WorkstreamID()
        let alice = F.endpoint(PaneID(), name: "alice", workstream: workstream)
        let bert = F.endpoint(PaneID(), name: "bert", workstream: workstream, cli: cli)
        directory.add(alice)
        directory.add(bert)
        let folder = W.makeTempDirectory()
        let target = PeerDeliveryTarget(paneID: bert.paneID, cli: cli, folder: folder, knownSessionID: known, displayName: "bert", workstreamID: workstream, workstreamName: "alpha")
        let worktree = try P.worktreeCWD(inFolder: folder, name: "wt-1")
        return World(center: center, directory: directory, alice: alice, bert: bert, target: target, worktree: worktree)
    }

    private func queue(_ world: World, _ body: String, at now: Date? = nil) throws -> PeerMessageID {
        let result = world.center.send(from: world.alice, toPaneID: world.bert.paneID, body: body, inReplyTo: nil, directory: world.directory, at: now ?? t0)
        try #require(result.status == "queued", "fixture premise: queued")
        return try #require(result.messageID, "fixture premise: an id")
    }

    /// One `/deliver` request straight into the center. `cwd` defaults to
    /// the pane folder itself (the root).
    @discardableResult
    private func deliver(_ world: World, _ name: String, token: SpawnToken, sessionID: UUID?, cwd: String? = nil, agentID: String? = nil, source: String? = nil, toolUseID: String? = nil, at seconds: TimeInterval = 0, promptKind: DeliveryPromptKind = .human) -> DeliveryAnswer {
        let when = t0.addingTimeInterval(seconds)
        let event = HookEvent(hookEventName: name, sessionID: sessionID, agentID: agentID, cwd: cwd ?? world.target.folder, source: source, toolUseID: toolUseID)
        return world.center.deliveryResponse(event: event, token: token, pane: world.target, acceptedAt: when, at: when, promptKind: promptKind, clock: { when })
    }

    private func state(_ world: World, _ id: PeerMessageID) -> PeerMessageState? {
        world.center.record(id)?.state
    }

    // MARK: - W3: the id this token's own root SessionStart introduced (M3)

    /// **Row W3 (M3).** A root-cwd `SessionStart` on token T introduces id
    /// I (the pane knows K). The session then `cd`s under the worktree: a
    /// `UserPromptSubmit` with I on T offers the queued message. The same
    /// request on another token offers nothing (I was introduced only for
    /// T), checked FIRST so the message is still queued when T asks.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// accepted-id check in `DeliveryGate.isMain` (P1); drop
    /// `mainSessionIDByToken[token]` from the accepted set.
    @Test func w3TheTokensOwnIntroducedIDIsMainFromAWorktree() throws {
        let known = UUID()
        let introduced = UUID()
        try #require(known != introduced, "fixture premise: two distinct ids")
        let world = try makeWorld(known: known)
        let id = try queue(world, "for the introduced session")
        let token = SpawnToken.mint()
        let other = SpawnToken.mint()
        let start = deliver(world, "SessionStart", token: token, sessionID: introduced, source: "clear", at: 1)
        try #require(start.body != nil, "fixture premise: the root SessionStart is main and introduces its id on this token")

        let elsewhere = deliver(world, "UserPromptSubmit", token: other, sessionID: introduced, cwd: world.worktree, at: 2)
        #expect(elsewhere.body == nil, "W3: the id was introduced for token T only")
        #expect(elsewhere.offered.isEmpty)
        #expect(state(world, id) == .queued, "W3 premise for the positive: still queued after the refused token")

        let answer = deliver(world, "UserPromptSubmit", token: token, sessionID: introduced, cwd: world.worktree, at: 3)
        #expect(answer.offered == [id], "W3: the introduced id is main on its own token from a worktree cwd")
        #expect(state(world, id) == .offered)
    }

    // MARK: - W13: known id offers from a worktree (M1)

    /// **Row W13 (M1).** The pane knows K and a message is queued; a
    /// `UserPromptSubmit` with K from the worktree cwd offers it and the
    /// record reads `offered`.
    ///
    /// Production edit that makes this fail: restore the base gate body,
    /// placement before the id (P1: `[]` instead of `[m]`).
    @Test func w13TheKnownIDOffersFromAWorktreeCWD() throws {
        let known = UUID()
        let world = try makeWorld(known: known)
        let id = try queue(world, "while in a worktree")
        try #require(state(world, id) == .queued, "fixture premise: queued before the request")
        let answer = deliver(world, "UserPromptSubmit", token: SpawnToken.mint(), sessionID: known, cwd: world.worktree, at: 1)
        #expect(answer.offered == [id], "W13: a known-id UserPromptSubmit from a worktree cwd offers the queue")
        #expect(state(world, id) == .offered)
    }

    // MARK: - W14: auto-compaction SessionStart from a worktree (M16)

    /// **Row W14 (M16).** A message is offered at the root by a known-id
    /// `UserPromptSubmit` on token T. The session moves under the worktree
    /// and auto-compacts: `SessionStart source:"compact"` with K from the
    /// worktree cwd on T. It is main by id: answered with `SessionStart`
    /// instructions, and it confirms the earlier offer as `delivered`.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1); route every `SessionStart` only through the placement
    /// branch of `isMainDelivery`.
    @Test func w14ACompactSessionStartFromAWorktreeIsMain() throws {
        let known = UUID()
        let world = try makeWorld(known: known)
        let id = try queue(world, "offered before compaction")
        let token = SpawnToken.mint()
        let offer = deliver(world, "UserPromptSubmit", token: token, sessionID: known, at: 1)
        try #require(offer.offered == [id], "fixture premise: the root UserPromptSubmit offered the message")
        try #require(state(world, id) == .offered, "fixture premise: offered under T")

        let start = deliver(world, "SessionStart", token: token, sessionID: known, cwd: world.worktree, source: "compact", at: 2)
        let body = try #require(start.body, "W14: the compact SessionStart from a worktree cwd is answered")
        #expect(try JSONDecoder().decode(HookOutput.self, from: body).hookSpecificOutput.hookEventName == "SessionStart")
        #expect(state(world, id) == .delivered, "W14: the compact SessionStart confirms the earlier offer")
    }

    // MARK: - W15: a worktree SessionStart still cannot introduce an id (M8)

    /// **Row W15 (M8, WSP4).** The pane knows K. A worktree-cwd
    /// `SessionStart` with fresh id F (source `resume`, then `clear`) is
    /// not answered and introduces nothing: a later `UserPromptSubmit` with
    /// F is refused from the root and from the worktree, and the message
    /// stays queued. Paired positive in this body: a root `SessionStart`
    /// with id G is answered, and a `UserPromptSubmit` with G then offers.
    ///
    /// Green on base by design (plan section 9: the learning branch keeps
    /// placement). Production edit that makes this fail: let the
    /// `SessionStart` branch of `isMainDelivery` use the identity-first gate
    /// or record any `SessionStart` id (P3).
    @Test func w15AWorktreeSessionStartStillCannotIntroduceAnID() throws {
        let known = UUID()
        let fresh = UUID()
        let introduced = UUID()
        try #require(Set([known, fresh, introduced]).count == 3, "fixture premise: three distinct ids")
        let world = try makeWorld(known: known)
        let id = try queue(world, "main only")
        let token = SpawnToken.mint()

        #expect(deliver(world, "SessionStart", token: token, sessionID: fresh, cwd: world.worktree, source: "resume", at: 1).body == nil, "W15: worktree resume SessionStart is not answered")
        #expect(deliver(world, "SessionStart", token: token, sessionID: fresh, cwd: world.worktree, source: "clear", at: 2).body == nil, "W15: worktree clear SessionStart is not answered")
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: fresh, at: 3).body == nil, "W15: the fresh id is refused from the root")
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: fresh, cwd: world.worktree, at: 4).body == nil, "W15: the fresh id is refused from the worktree")
        #expect(state(world, id) == .queued)

        let start = deliver(world, "SessionStart", token: token, sessionID: introduced, at: 5)
        #expect(start.body != nil, "W15 paired positive: a root SessionStart is answered")
        #expect(deliver(world, "UserPromptSubmit", token: token, sessionID: introduced, at: 6).offered == [id], "W15 paired positive: the root-introduced id offers")
    }

    // MARK: - W16: a worktree Stop confirms a root offer (M30)

    /// **Row W16 (M30, the seq 5727 shape).** A message is offered at the
    /// root by a known-id `UserPromptSubmit` on token T; the session moves
    /// under the worktree and its `Stop` with K on T confirms it as
    /// `delivered`.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1: the record stays `offered`).
    @Test func w16AWorktreeStopConfirmsARootOffer() throws {
        let known = UUID()
        let world = try makeWorld(known: known)
        let id = try queue(world, "offered at the root")
        let token = SpawnToken.mint()
        let offer = deliver(world, "UserPromptSubmit", token: token, sessionID: known, at: 1)
        try #require(offer.offered == [id], "fixture premise: the root UserPromptSubmit offered the message")
        try #require(state(world, id) == .offered, "fixture premise: offered under T")

        deliver(world, "Stop", token: token, sessionID: known, cwd: world.worktree, at: 2)
        #expect(state(world, id) == .delivered, "W16: a known-id Stop from a worktree cwd confirms the offer")
    }

    // MARK: - W17: a worktree subagent's tool offer (M6)

    /// **Row W17 (M6, WSP1).** A message is pulled through
    /// `receive_messages` on token T with call id "toolu_9". A worktree
    /// subagent's `PostToolUse` (known id K, `agent_id` "a1", worktree cwd,
    /// same call id) confirms it as `deliveredToSubagent` and offers
    /// nothing new: a second message queued after the pull stays queued.
    /// Paired positive: the main session's own root `PostToolUse` with K
    /// then offers that second message.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: check the accepted id before `agent_id` (P4: the subagent
    /// request offers the second message); report `delivered` for a
    /// subagent's matching `PostToolUse`.
    @Test func w17AWorktreeSubagentConfirmsItsToolOfferAndGetsNothingElse() throws {
        let known = UUID()
        let world = try makeWorld(known: known)
        let pulled = try queue(world, "pulled by the subagent")
        let token = SpawnToken.mint()
        _ = world.center.receive(token: token, pane: world.target, toolUseID: "toolu_9", at: t0.addingTimeInterval(1))
        try #require(state(world, pulled) == .offered, "fixture premise: the pull offered the message")
        let waiting = try queue(world, "not for the subagent", at: t0.addingTimeInterval(2))
        try #require(state(world, waiting) == .queued, "fixture premise: the second message is queued")

        let answer = deliver(world, "PostToolUse", token: token, sessionID: known, cwd: world.worktree, agentID: "a1", toolUseID: "toolu_9", at: 3)
        #expect(state(world, pulled) == .deliveredToSubagent, "W17: the subagent's matching PostToolUse labels the pull")
        #expect(answer.body == nil)
        #expect(answer.offered.isEmpty, "W17: an agent_id request offers nothing")
        #expect(state(world, waiting) == .queued)

        let main = deliver(world, "PostToolUse", token: token, sessionID: known, at: 4)
        #expect(main.offered == [waiting], "W17 paired positive: the main session's own PostToolUse offers it")
    }

    // MARK: - W35: Codex, known thread id, worktree cwd (Codex consumer)

    /// **Row W35 (plan section 2, point 2, Codex).** A Codex pane that
    /// knows its thread id K: a `UserPromptSubmit` with K from the worktree
    /// cwd offers the queued message. Premise: the target really is Codex.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1); apply the identity-first rule to Claude targets only.
    @Test func w35ACodexKnownThreadIDOffersFromAWorktreeCWD() throws {
        let known = UUID()
        let world = try makeWorld(known: known, cli: .codex)
        try #require(world.target.cli == .codex, "fixture premise: a Codex target")
        let id = try queue(world, "for codex")
        let answer = deliver(world, "UserPromptSubmit", token: SpawnToken.mint(), sessionID: known, cwd: world.worktree, at: 1)
        #expect(answer.offered == [id], "W35: a Codex known thread id from a worktree cwd offers the queue")
        #expect(state(world, id) == .offered)
    }
}
