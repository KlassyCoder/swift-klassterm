import Foundation
import Testing
@testable import KlassTerm

/// Delivery Input Safety, batch B3 (plan rows DP1-DP7, DP9-DP11, DP14,
/// DP16, review row P): an authenticated main `/deliver` request older
/// than `deliveryResponseBudget` (1.0 s) still settles bookkeeping (expiry
/// sweep, scheduled scope, human hop reset, boundary confirmation) and
/// answers empty: content stays budgeted (D8, SP8, SP9, SP10).
///
/// Lateness is always explicit: `acceptedAt` versus the build instant `at`
/// (unit rows), or `acceptedAt: Date() - 1.5` against the workspace's real
/// `attention.now()` (DP5, DP14). No real clock decides an ordering.
///
/// The unit world mirrors `MessageCenterDeliveryTests`: Alice, Bert and
/// Cleo in one workstream, Bert's target folder a real temporary
/// directory (the main-session gate canonicalises it), every main event
/// carrying that folder as `cwd`.
@MainActor
@Suite("Late boundary: a late main request still settles bookkeeping")
struct LateBoundaryDeliveryTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias P = PeerReleaseFixture
    private typealias RF = PromptScheduleRecoveryFixture
    private let t0 = PeerMessagingFixtures.t0

    private struct World {
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let bertTarget: PeerDeliveryTarget
    }

    private func makeWorld() -> World {
        let center = MessageCenter(store: InMemoryPeerMessageStore(), isReadOnly: false)
        center.load(now: t0)
        let directory = FakePeerDirectory()
        let workstream = WorkstreamID()
        let alice = F.endpoint(PaneID(), name: "alice", workstream: workstream)
        let bert = F.endpoint(PaneID(), name: "bert", workstream: workstream, cli: .claude)
        let cleo = F.endpoint(PaneID(), name: "cleo", workstream: workstream)
        for endpoint in [alice, bert, cleo] {
            directory.add(endpoint)
        }
        let target = PeerDeliveryTarget(
            paneID: bert.paneID,
            cli: .claude,
            folder: W.makeTempDirectory(),
            knownSessionID: nil,
            displayName: "bert",
            workstreamID: workstream,
            workstreamName: "alpha"
        )
        return World(center: center, directory: directory, alice: alice, bert: bert, bertTarget: target)
    }

    /// A queued Alice-to-Bert message created at `at` (default `t0`).
    private func queue(_ world: World, _ body: String, at: Date? = nil) throws -> PeerMessageID {
        let result = world.center.send(from: world.alice, toPaneID: world.bert.paneID, body: body, inReplyTo: nil, directory: world.directory, at: at ?? t0)
        return try #require(result.messageID, "fixture premise: the send queued")
    }

    /// One `/deliver` request built at `at` (default `t0`) for a request
    /// accepted at `acceptedAt` (default `at`, on time). `clock` is held at
    /// the build instant so the post-commit recheck reads the same time.
    @discardableResult
    private func deliver(_ world: World, _ eventName: String, token: SpawnToken, agentID: String? = nil, acceptedAt: Date? = nil, at: Date? = nil, promptKind: DeliveryPromptKind = .human) -> DeliveryAnswer {
        let when = at ?? t0
        let event = HookEvent(hookEventName: eventName, agentID: agentID, cwd: world.bertTarget.folder)
        return world.center.deliveryResponse(event: event, token: token, pane: world.bertTarget, acceptedAt: acceptedAt ?? when, at: when, promptKind: promptKind, clock: { when })
    }

    private func state(_ world: World, _ id: PeerMessageID) -> PeerMessageState? {
        world.center.record(id)?.state
    }

    /// m queued at `t0` and offered by an on-time main `PostToolUse` under
    /// `token`. Premise: m is `.offered`.
    private func offerOnTime(_ world: World, token: SpawnToken, body: String = "m") throws -> PeerMessageID {
        let id = try queue(world, body)
        let answer = deliver(world, "PostToolUse", token: token)
        try #require(answer.offered == [id], "fixture premise: the on-time PostToolUse offered m")
        try #require(state(world, id) == .offered, "fixture premise: m is offered")
        return id
    }

    // MARK: - DP1, DP6, DP7: a late confirming event confirms

    /// **Row DP1, SP8, the race.** m offered by an on-time main
    /// `PostToolUse`; the turn's main `Stop` is accepted 1.5 s before it is
    /// built (1.5 > 1.0). It answers no body and offers nothing, and m is
    /// `.delivered`.
    ///
    /// Base returns at the budget guard before `confirmBoundaryOffers`, so
    /// m stays `.offered`.
    ///
    /// Production edit that makes this fail: move the budget guard back
    /// above `confirmBoundaryOffers` (directly after the main-session gate,
    /// or between the scope update and the confirmation).
    @Test func dp1ALateStopConfirmsTheEarlierOffer() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        let answer = deliver(world, "Stop", token: token, acceptedAt: t0.addingTimeInterval(-1.5))
        #expect(answer.body == nil)
        #expect(answer.offered.isEmpty)
        #expect(state(world, id) == .delivered)
    }

    /// **Row DP6, SP8.** m offered on time; a human `UserPromptSubmit`
    /// accepted 1.5 s late confirms m and offers nothing.
    ///
    /// Production edit that makes this fail: guard back above
    /// `confirmBoundaryOffers`.
    @Test func dp6ALateHumanPromptConfirmsTheEarlierOffer() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        let answer = deliver(world, "UserPromptSubmit", token: token, acceptedAt: t0.addingTimeInterval(-1.5))
        #expect(answer.offered.isEmpty)
        #expect(state(world, id) == .delivered)
    }

    /// **Row DP7, SP8 and SP9.** m offered on time; a main `SessionStart`
    /// accepted 1.5 s late confirms m, and answers no body (the
    /// instructions are content, still budgeted).
    ///
    /// Production edit that makes this fail: guard back above
    /// `confirmBoundaryOffers` (m stays offered); move it below the
    /// `SessionStart` branch (a body is answered).
    @Test func dp7ALateSessionStartConfirmsButAnswersNoInstructions() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        let answer = deliver(world, "SessionStart", token: token, acceptedAt: t0.addingTimeInterval(-1.5))
        #expect(state(world, id) == .delivered)
        #expect(answer.body == nil)
    }

    // MARK: - DP9, DP10, DP11: content stays budgeted; the main gate stays first

    /// **Row DP9, SP9.** A human `UserPromptSubmit` accepted 1.5 s late,
    /// with a peer message queued: offers nothing and the message stays
    /// `.queued`. Paired positive, same world: the same request on time
    /// offers it. Green on base (regression guard).
    ///
    /// Production edit that makes this fail: drop the budget guard.
    @Test func dp9ALatePromptOffersNothing() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try queue(world, "waiting")
        let late = deliver(world, "UserPromptSubmit", token: token, acceptedAt: t0.addingTimeInterval(-1.5))
        #expect(late.offered.isEmpty)
        #expect(late.body == nil)
        #expect(state(world, id) == .queued)
        let onTime = deliver(world, "UserPromptSubmit", token: token)
        #expect(onTime.offered == [id], "positive: on time, the same prompt offers it")
    }

    /// **Row DP10, `Stop` arm at exactly the budget.** m offered; a main
    /// `Stop` built exactly 1.0 s after its accept (1.0 <= 1.0) confirms m.
    /// Green on base too (inside the budget either way).
    ///
    /// REGRESSION PIN, not a discriminating test: no edit of current code
    /// fails it, because a main `Stop` confirms regardless of age (the
    /// budget guard no longer sits above the confirmation). It pins only
    /// that a `Stop` at the budget edge still confirms, so a future guard
    /// added there must treat 1.0 as inside.
    ///
    /// Production edit that makes this fail: `<` for `<=` in a guard placed
    /// above the confirmation.
    @Test func dp10AStopExactlyAtTheBudgetConfirms() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        deliver(world, "Stop", token: token, acceptedAt: t0, at: t0.addingTimeInterval(1.0))
        #expect(state(world, id) == .delivered)
    }

    /// **Row DP10, `Stop` arm just past the budget.** m offered; a main
    /// `Stop` built 1.001 s after its accept still confirms m: bookkeeping
    /// ignores age.
    ///
    /// Production edit that makes this fail: guard back above
    /// `confirmBoundaryOffers`.
    @Test func dp10AStopJustPastTheBudgetStillConfirms() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        deliver(world, "Stop", token: token, acceptedAt: t0, at: t0.addingTimeInterval(1.001))
        #expect(state(world, id) == .delivered)
    }

    /// **Row DP10, `PostToolUse` arms (content).** A queued n: a
    /// `PostToolUse` built exactly 1.0 s after accept offers it; in a
    /// second world, 1.001 s offers nothing and n stays `.queued`. Green on
    /// base (regression guard): the moved guard still bounds content.
    ///
    /// Production edit that makes this fail: drop the guard (1.001 offers);
    /// `<` for `<=` (1.0 offers nothing).
    @Test func dp10ContentIsBudgetedAtTheSameBoundary() throws {
        let onTime = makeWorld()
        let n = try queue(onTime, "n")
        let answered = deliver(onTime, "PostToolUse", token: SpawnToken.mint(), acceptedAt: t0, at: t0.addingTimeInterval(1.0))
        #expect(answered.offered == [n])

        let late = makeWorld()
        let n2 = try queue(late, "n")
        let refused = deliver(late, "PostToolUse", token: SpawnToken.mint(), acceptedAt: t0, at: t0.addingTimeInterval(1.001))
        #expect(refused.offered.isEmpty)
        #expect(state(late, n2) == .queued)
    }

    /// **Row DP11, SP10.** m offered; a late `Stop` carrying an `agent_id`
    /// (not main) leaves m `.offered`. Paired positive, same world: an
    /// on-time main `Stop` then confirms m. Green on base (regression
    /// guard).
    ///
    /// Production edit that makes this fail: move the bookkeeping above the
    /// `isMainDelivery` gate.
    @Test func dp11ALateNonMainStopConfirmsNothing() throws {
        let world = makeWorld()
        let token = SpawnToken.mint()
        let id = try offerOnTime(world, token: token)
        deliver(world, "Stop", token: token, agentID: "agent-1", acceptedAt: t0.addingTimeInterval(-1.5))
        #expect(state(world, id) == .offered)
        deliver(world, "Stop", token: token)
        #expect(state(world, id) == .delivered, "positive: a main Stop confirms the same offer")
    }

    // MARK: - DP16: the expiry sweep

    /// **Row DP16, SP8.** A peer message created at `t0`; a main
    /// `PostToolUse` built at `t0 + 604_801` s (one second past the
    /// 604,800 s queued expiry) and accepted 1.5 s before that. The sweep
    /// still runs: the message is `.expired`, and nothing is offered.
    ///
    /// Base returns at the budget guard before `expireOverdueQueued`.
    ///
    /// Production edit that makes this fail: guard back above
    /// `expireOverdueQueued`.
    @Test func dp16ALateRequestStillRunsTheExpirySweep() throws {
        let world = makeWorld()
        let id = try queue(world, "old")
        try #require(state(world, id) == .queued, "premise: queued")
        let build = t0.addingTimeInterval(604_801)
        let answer = deliver(world, "PostToolUse", token: SpawnToken.mint(), acceptedAt: build.addingTimeInterval(-1.5), at: build)
        #expect(answer.offered.isEmpty)
        #expect(state(world, id) == .expired)
    }

    // MARK: - DP2, DP3, DP4: scheduled occurrences and scope

    /// **Row DP2, SP8, scheduled.** The occurrence is offered by an on-time
    /// scheduled `UserPromptSubmit` (RF6a's shape). The turn's main `Stop`
    /// at `next = now + 60` is accepted 1.5 s late. Disk and memory read
    /// `.delivered`, and admission at `next` returns a new occurrence,
    /// index 1, `.queued`.
    ///
    /// Base: the occurrence stays `.offered` and admission returns
    /// `.success(nil)`.
    ///
    /// Production edit that makes this fail: guard back above
    /// `confirmBoundaryOffers`.
    @Test func dp2ALateStopConfirmsAScheduledOccurrenceAndUnblocksTheNext() throws {
        let f = try RF.make()
        let world = f.world
        try #require(try f.hook("UserPromptSubmit", scheduled: true).offered == [f.message.id], "premise: the scheduled prompt offered the occurrence")
        try #require(try f.disk().state == .offered, "premise: offered on disk")
        let next = RF.now.addingTimeInterval(60)
        _ = try f.hook("Stop", at: next, acceptedAt: next.addingTimeInterval(-1.5))
        #expect(try f.disk().state == .delivered)
        #expect(world.center.record(f.message.id)?.state == .delivered)

        let admitted = world.center.admitScheduledPrompt(paneID: f.saved.paneID, expected: PromptScheduleStoreFixture.version(f.saved), directory: world.directory, at: next)
        let laterID = try #require(try? admitted.get(), "the next occurrence is admitted (base returns success(nil))")
        let later = try #require(world.center.record(laterID), "the admitted occurrence exists")
        #expect(later.id != f.message.id)
        #expect(later.state == .queued)
        let secondIndex: Int64? = 1
        #expect(later.occurrenceIndex == secondIndex)
    }

    /// **Row DP3, SP8, scope cleared.** An older peer message P is queued;
    /// an on-time scheduled `UserPromptSubmit` offers occurrence X only
    /// (scope X). A late `Stop` clears the scope (and confirms X). An
    /// on-time `PostToolUse` then offers P.
    ///
    /// Base leaves scope X in place, and X is no longer offerable, so the
    /// `PostToolUse` offers nothing.
    ///
    /// Production edit that makes this fail: guard back above the scope
    /// update.
    @Test func dp3ALateStopClearsTheScheduledScope() throws {
        let f = try RF.make(olderPeer: true)
        let peer = try #require(try f.world.store.loadAll().first { $0.origin == .peer }, "premise: an older peer message exists")
        try #require(peer.state == .queued, "premise: P is queued")
        try #require(try f.hook("UserPromptSubmit", scheduled: true).offered == [f.message.id], "premise: the scheduled prompt offered X only")
        let next = RF.now.addingTimeInterval(60)
        _ = try f.hook("Stop", at: next, acceptedAt: next.addingTimeInterval(-1.5))
        let answer = try f.hook("PostToolUse", at: next)
        #expect(answer.offered == [peer.id])
    }

    /// **Row DP4, SP8, scope set.** Occurrence Y (scheduled) and an older
    /// peer message P are queued. Y's scheduled `UserPromptSubmit` is
    /// accepted 1.5 s late: it offers nothing and both stay queued, but it
    /// sets scope Y. An on-time `PostToolUse` then offers Y, not P.
    ///
    /// Base sets no scope on the late request, so the `PostToolUse` offers
    /// P.
    ///
    /// Production edit that makes this fail: guard back above the scope
    /// update; drop the guard (the late UPS would offer Y itself).
    @Test func dp4ALateScheduledPromptSetsTheScope() throws {
        let f = try RF.make(olderPeer: true)
        let peer = try #require(try f.world.store.loadAll().first { $0.origin == .peer }, "premise: an older peer message exists")
        let late = try f.hook("UserPromptSubmit", scheduled: true, acceptedAt: RF.now.addingTimeInterval(-1.5))
        #expect(late.offered.isEmpty)
        #expect(f.world.center.record(f.message.id)?.state == .queued)
        #expect(f.world.center.record(peer.id)?.state == .queued)
        let answer = try f.hook("PostToolUse")
        #expect(answer.offered == [f.message.id])
    }

    // MARK: - DP5, DP14: through the workspace

    /// **Row DP5, SP8, hop reset.** Bert holds hop 3 by a live chain. His
    /// main human `UserPromptSubmit` reaches `/deliver` accepted 1.5 s
    /// before the workspace builds the answer. Bert's next send is hop 1
    /// (reset, then + 1), not 3 + 1 = 4.
    ///
    /// Production edit that makes this fail: guard back above the human
    /// hop reset (`noteHumanTurn`).
    @Test func dp5ALateHumanPromptResetsTheHopChain() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        try fixture.putBertAtHopThree()
        try fixture.deliver("UserPromptSubmit", from: fixture.bert, prompt: "the human's own prompt", acceptedAt: Date().addingTimeInterval(-1.5))
        let probe = try fixture.send(from: fixture.bert, to: fixture.cleo, body: "hop probe")
        #expect(probe.status == "queued")
        #expect(probe.hop == 1)
    }

    /// **Row DP14, SP8, through the workspace closure.** Alice's m is
    /// offered by Bert's on-time `/deliver` `PostToolUse`; Bert's `/deliver`
    /// `Stop` is accepted 1.5 s late. The answer carries no body and m is
    /// `.delivered`.
    ///
    /// Production edit that makes this fail: guard back above
    /// `confirmBoundaryOffers`.
    @Test func dp14ALateStopThroughTheWorkspaceConfirms() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "m")
        let offered = try fixture.deliver("PostToolUse", from: fixture.bert)
        try #require(offered.offered == [id], "premise: the on-time PostToolUse offered m")
        let answer = try fixture.deliver("Stop", from: fixture.bert, acceptedAt: Date().addingTimeInterval(-1.5))
        #expect(answer.body == nil)
        #expect(fixture.workspace.messages.record(id)?.state == .delivered)
    }
}
