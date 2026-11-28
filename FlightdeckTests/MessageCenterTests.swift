import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: `MessageCenter` over the in-memory
/// store and a scripted `PeerDirectory`. Send rules in evaluation order
/// (plan section 3.3: rows M1-M6, M13, M14, G4-G7, G12, the backlog cap,
/// S3), the pull through `receive` (budget, FIFO, the tool offer, receipts),
/// token retirement (D9, X3, SP-4), recipient removal (M8), and load-time
/// recovery, expiry and retention (S1, S5, S6, S7).
///
/// Every limit is a literal from plan sections 3.3 and 7: body 4,000 UTF-16
/// units, burst 6 then one per 20 s, backlog 50, expiry and
/// retention 604,800 s, 2,000 retained terminal rows, receipts 50 per call.
///
/// Hook delivery (`deliveryResponse`, D1-D8, D10, D14, D19, D22, X1, X2,
/// X4-X7, X10, SP-5's hook half) is Slice B; dismiss (R15) is Slice C.
@MainActor
@Suite("MessageCenter (Slice A)")
struct MessageCenterTests {
    private typealias F = PeerMessagingFixtures
    private let t0 = PeerMessagingFixtures.t0

    /// One workstream with four addressable panes (`alice`, `bert`,
    /// `cleo` Claude; `dana` Codex), a shell pane, and a fresh center that
    /// has run its load.
    private struct World {
        let store: InMemoryPeerMessageStore
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let cleo: PeerEndpoint
        let dana: PeerEndpoint
        let shell: PeerEndpoint
    }

    private func makeWorld(readOnly: Bool = false) -> World {
        let store = InMemoryPeerMessageStore()
        let center = MessageCenter(store: store, isReadOnly: readOnly)
        center.load(now: t0)
        let directory = FakePeerDirectory()
        let workstream = WorkstreamID()
        let alice = F.endpoint(name: "alice", workstream: workstream)
        let bert = F.endpoint(name: "bert", workstream: workstream)
        let cleo = F.endpoint(name: "cleo", workstream: workstream)
        let dana = F.endpoint(name: "dana", workstream: workstream, cli: .codex)
        let shell = F.endpoint(name: "shelly", workstream: workstream, cli: .shell, addressable: false)
        for endpoint in [alice, bert, cleo, dana, shell] {
            directory.add(endpoint)
        }
        return World(store: store, center: center, directory: directory, alice: alice, bert: bert, cleo: cleo, dana: dana, shell: shell)
    }

    @discardableResult
    private func send(_ world: World, from sender: PeerEndpoint, to recipient: PaneID, body: String = "hello", inReplyTo: PeerMessageID? = nil, at now: Date? = nil) -> PeerSendResult {
        world.center.send(from: sender, toPaneID: recipient, body: body, inReplyTo: inReplyTo, directory: world.directory, at: now ?? t0)
    }

    @discardableResult
    private func receive(_ world: World, _ pane: PeerEndpoint, token: SpawnToken, toolUseID: String? = "toolu_fixture", at now: Date? = nil) -> (text: String?, more: Bool, receipts: [PeerMessageRecord]) {
        world.center.receive(token: token, pane: F.target(for: pane), toolUseID: toolUseID, at: now ?? t0)
    }

    // MARK: - M1, M2: queued

    /// **Row M1.** A send to a running pane is `queued`, reports the
    /// recipient `running` and hop 1, and is stored with a `seq` and with
    /// the sender's name and workstream name as snapshots.
    ///
    /// Production edit that makes this fail: not storing a queued send;
    /// reporting hop 0; snapshotting the recipient's name as the sender's.
    @Test func aSendToARunningPaneQueuesAndReportsRunning() throws {
        let world = makeWorld()
        let result = send(world, from: world.alice, to: world.bert.paneID, body: "the api moved")
        #expect(result.status == "queued")
        #expect(result.refusal == nil)
        #expect(result.recipientLifecycle == "running")
        #expect(result.hop == 1)
        let id = try #require(result.messageID, "a queued send names its message")
        let record = try #require(world.center.record(id), "the queued message is indexed")
        #expect(record.state == .queued)
        #expect(record.senderPaneID == world.alice.paneID)
        #expect(record.recipientPaneID == world.bert.paneID)
        #expect(record.senderName == "alice")
        #expect(record.senderWorkstreamName == "alpha")
        #expect(record.recipientName == "bert")
        #expect(record.body == "the api moved")
        #expect(record.hop == 1)
        let stored = try world.store.loadAll().filter { $0.id == id }
        #expect(stored.count == 1)
        #expect(stored.first?.seq != nil)
        #expect(stored.first?.state == .queued)
    }

    /// **Row M2.** A send to a dormant pane still queues, and says so.
    ///
    /// Production edit that makes this fail: refuse a non-running
    /// recipient; report `running` regardless.
    @Test func aSendToADormantPaneQueuesAndReportsPending() {
        let world = makeWorld()
        let dormant = F.endpoint(name: "dora", workstream: world.alice.workstreamID)
        world.directory.add(dormant, lifecycle: "dormant")
        let result = send(world, from: world.alice, to: dormant.paneID)
        #expect(result.status == "queued")
        #expect(result.recipientLifecycle == "dormant")
    }

    // MARK: - M3, M4, M5, M6: refusals, stored

    /// **Row M3.** A recipient no pane row has: `refused`/`unknownRecipient`,
    /// stored (the log shows tripped guards) with state `refused`.
    ///
    /// Production edit that makes this fail: silently drop the send; store
    /// it `queued`.
    @Test func aSendToAnUnknownPaneIsRefusedAndStored() throws {
        let world = makeWorld()
        let result = send(world, from: world.alice, to: PaneID())
        #expect(result.status == "refused")
        #expect(result.refusal == .unknownRecipient)
        let id = try #require(result.messageID, "a refused send is stored and named")
        #expect(world.center.record(id)?.state == .refused)
        #expect(world.center.record(id)?.refusal == .unknownRecipient)
        #expect(try world.store.loadAll().contains { $0.id == id && $0.state == .refused })
    }

    /// **Row M4.** A pane cannot message itself.
    ///
    /// Production edit that makes this fail: drop the self check.
    @Test func aPaneCannotMessageItself() {
        let world = makeWorld()
        #expect(send(world, from: world.alice, to: world.alice.paneID).refusal == .selfAddressed)
        #expect(send(world, from: world.alice, to: world.bert.paneID).status == "queued", "paired positive")
    }

    /// **Row M5, center half.** An existing but unaddressable pane (shell):
    /// `unsupportedRecipient`, distinct from `unknownRecipient`.
    ///
    /// Production edit that makes this fail: treat unaddressable as
    /// unknown; ignore `isAddressable`.
    @Test func anUnaddressablePaneIsRefusedAsUnsupported() {
        let world = makeWorld()
        #expect(send(world, from: world.alice, to: world.shell.paneID).refusal == .unsupportedRecipient)
    }

    /// **Row M6 through the send path.** Each body refusal is stored, with
    /// the plan's preview: an over-long body keeps its first 200 UTF-16
    /// units cut at a scalar boundary (199 ASCII then U+1F600 would split
    /// the pair at unit 200, so the preview is the 199 ASCII); an invalid
    /// body is stored as the literal "(not stored: invalid characters)".
    ///
    /// Production edit that makes this fail: store the whole over-long body
    /// (the schema CHECK would then reject it); store the invalid text.
    @Test func bodyRefusalsAreStoredWithTheirPreview() throws {
        let world = makeWorld()
        let empty = send(world, from: world.alice, to: world.bert.paneID, body: "")
        #expect(empty.refusal == .emptyBody)

        let overLong = String(repeating: "a", count: 199) + F.emoji(2_001)
        try #require(overLong.utf16.count == 199 + 4_002, "fixture premise: 4,201 units")
        let long = send(world, from: world.alice, to: world.bert.paneID, body: overLong)
        #expect(long.refusal == .bodyTooLong)
        let longID = try #require(long.messageID, "the refused send is stored")
        #expect(world.center.record(longID)?.body == String(repeating: "a", count: 199))

        let invalid = send(world, from: world.alice, to: world.bert.paneID, body: "red \u{1B}[31m text")
        #expect(invalid.refusal == .invalidCharacters)
        let invalidID = try #require(invalid.messageID, "the refused send is stored")
        #expect(world.center.record(invalidID)?.body == "(not stored: invalid characters)")
    }

    // MARK: - S3: read-only

    /// **Row S3.** A read-only store refuses every send as
    /// `storeUnavailable`, stores nothing and names no message. Paired: the
    /// same send on a writable center queues.
    ///
    /// Production edit that makes this fail: check writability after the
    /// insert; store the refusal.
    @Test func aReadOnlyStoreRefusesSendsAndStoresNothing() throws {
        let readOnly = makeWorld(readOnly: true)
        let refused = send(readOnly, from: readOnly.alice, to: readOnly.bert.paneID)
        #expect(refused.status == "refused")
        #expect(refused.refusal == .storeUnavailable)
        #expect(refused.messageID == nil)
        #expect(try readOnly.store.loadAll().isEmpty)

        let writable = makeWorld()
        #expect(send(writable, from: writable.alice, to: writable.bert.paneID).status == "queued")
    }

    // MARK: - Diagnostic hop through the send path (R1, R2, M13)

    /// **R1.** Seven exchanges with real tool offers, spaced 20 s apart,
    /// queue and persist at hops 1...7 without a human turn. Each sender
    /// sends at most once per 40 s, so rate capacity cannot bind.
    /// Production edit that makes this fail: restore the hop > 4 refusal,
    /// introduce a later depth stop, or stop advancing hop on offers.
    @Test func agentOnlyChainQueuesBeyondTheFormerFifthHopLimit() throws {
        let world = makeWorld()
        let aliceToken = SpawnToken.mint()
        let bertToken = SpawnToken.mint()
        for hop in 1...7 {
            let sender = hop.isMultiple(of: 2) ? world.bert : world.alice
            let recipient = hop.isMultiple(of: 2) ? world.alice : world.bert
            let token = hop.isMultiple(of: 2) ? aliceToken : bertToken
            let now = t0.addingTimeInterval(Double(hop - 1) * 20)
            let body = "exchange at hop \(hop)"
            let result = send(world, from: sender, to: recipient.paneID, body: body, at: now)
            #expect(result.hop == hop)
            #expect(result.status == "queued")
            #expect(result.refusal == nil)
            let id = try #require(result.messageID)
            #expect(world.center.record(id)?.state == .queued)
            let stored = try #require(world.store.loadAll().first { $0.id == id })
            #expect(stored.state == .queued)
            #expect(stored.hop == hop)
            let offered = receive(world, recipient, token: token, toolUseID: "exchange-\(hop)", at: now)
            #expect(offered.text?.contains(body) == true)
            #expect(world.center.record(id)?.state == .offered)
            #expect(world.center.record(id)?.hop == hop)
        }
    }

    /// **R2.** Alice pulls a hop-4 message and queues hop 5 to Cleo, a
    /// previously unused recipient, with no inReplyTo. Hop stays diagnostic.
    ///
    /// Production edit that makes this fail: restore a hop/pair stop, or
    /// derive diagnostic depth from the new recipient or inReplyTo.
    @Test func hopFollowsTheChainNotThePair() throws {
        let world = makeWorld()
        let aliceToken = SpawnToken.mint()
        let seeded = try world.store.insert(F.record(from: world.bert.paneID, to: world.alice.paneID, recipientName: "alice", body: "hop-four premise", hop: 4))
        let reloaded = MessageCenter(store: world.store, isReadOnly: false)
        reloaded.load(now: t0)
        let text = reloaded.receive(token: aliceToken, pane: F.target(for: world.alice), toolUseID: "toolu_1", at: t0).text
        #expect(text?.contains("hop-four premise") == true, "premise: Alice pulled the seeded message")
        #expect(reloaded.record(seeded.id)?.state == .offered)
        #expect(reloaded.record(seeded.id)?.hop == 4)
        #expect(try world.store.loadAll().allSatisfy { $0.recipientPaneID != world.cleo.paneID }, "premise: Cleo is a new recipient")
        let result = reloaded.send(from: world.alice, toPaneID: world.cleo.paneID, body: "new thread", inReplyTo: nil, directory: world.directory, at: t0)
        #expect(result.hop == 5)
        #expect(result.status == "queued")
        #expect(result.refusal == nil)
        let id = try #require(result.messageID)
        let stored = try #require(world.store.loadAll().first { $0.id == id })
        #expect(stored.state == .queued)
        #expect(stored.hop == 5)
        #expect(stored.inReplyTo == nil)
    }

    /// **Row M13.** `inReplyTo` is stored as given (even naming nothing)
    /// and never changes the hop: bert holds hop 1, so his reply is hop 2
    /// whether `inReplyTo` names the hop-1 message, a fabricated id, or
    /// nothing.
    ///
    /// Production edit that makes this fail: derive hop from `inReplyTo`;
    /// refuse an unknown `inReplyTo`.
    @Test func inReplyToNeverAffectsHop() throws {
        let world = makeWorld()
        let first = send(world, from: world.alice, to: world.bert.paneID)
        receive(world, world.bert, token: SpawnToken.mint())
        let fabricated = PeerMessageID()
        let replyToReal = send(world, from: world.bert, to: world.alice.paneID, inReplyTo: first.messageID)
        let replyToFake = send(world, from: world.bert, to: world.alice.paneID, inReplyTo: fabricated)
        let noReply = send(world, from: world.bert, to: world.alice.paneID)
        #expect(replyToReal.hop == 2)
        #expect(replyToFake.hop == 2)
        #expect(noReply.hop == 2)
        let fakeID = try #require(replyToFake.messageID, "the reply was queued")
        #expect(world.center.record(fakeID)?.inReplyTo == fabricated)
    }

    // MARK: - Rate (G5, G6, G12)

    /// **R3, characterization.** Six sends queue; the seventh at t0 and
    /// a probe at +19 s refuse. At +20 s exactly one new attempt queues,
    /// with its own durable ID; every refused attempt remains terminal.
    ///
    /// Production edit that makes this fail: no rate check; burst 7; a
    /// bucket per recipient; refill before 20 s; retry the old refused row.
    @Test func senderRateBurstThenRefill() throws {
        let world = makeWorld()
        for index in 1...6 {
            #expect(send(world, from: world.alice, to: world.bert.paneID).status == "queued", "send \(index) of 6")
        }
        let refused = send(world, from: world.alice, to: world.cleo.paneID)
        #expect(refused.status == "refused")
        #expect(refused.refusal == .senderRateLimit)
        #expect(refused.hop == 1, "rate exhaustion has no hop-chain premise")
        let refusedID = try #require(refused.messageID)
        let early = send(world, from: world.alice, to: world.cleo.paneID, at: t0.addingTimeInterval(19))
        #expect(early.refusal == .senderRateLimit)
        let earlyID = try #require(early.messageID)
        let retry = send(world, from: world.alice, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(retry.status == "queued")
        #expect(retry.refusal == nil)
        let retryID = try #require(retry.messageID)
        #expect(retryID != refusedID)
        #expect(retryID != earlyID)
        let spent = send(world, from: world.alice, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(spent.refusal == .senderRateLimit)
        for id in [refusedID, earlyID] {
            #expect(world.center.record(id)?.state == .refused)
            let stored = try #require(world.store.loadAll().first { $0.id == id })
            #expect(stored.state == .refused)
            #expect(stored.refusal == .senderRateLimit)
            #expect(stored.terminalAt != nil)
        }
        #expect(try world.store.loadAll().first { $0.id == retryID }?.state == .queued)
    }

    /// **R9/G6, characterization.** Pre-admission refusals consume no rate
    /// token: seven refusals of four kinds (self, invalid body, unknown recipient, unsupported),
    /// then six valid sends all queue, and only the seventh valid one is
    /// rate-limited.
    ///
    /// Production edit that makes this fail: consume the token before the
    /// earlier checks.
    @Test func aRefusedSendConsumesNoRateToken() {
        let world = makeWorld()
        #expect(send(world, from: world.alice, to: world.alice.paneID).refusal == .selfAddressed)
        #expect(send(world, from: world.alice, to: world.alice.paneID).refusal == .selfAddressed)
        #expect(send(world, from: world.alice, to: world.bert.paneID, body: "").refusal == .emptyBody)
        #expect(send(world, from: world.alice, to: world.bert.paneID, body: "bad \u{0000}").refusal == .invalidCharacters)
        #expect(send(world, from: world.alice, to: PaneID()).refusal == .unknownRecipient)
        #expect(send(world, from: world.alice, to: PaneID()).refusal == .unknownRecipient)
        #expect(send(world, from: world.alice, to: world.shell.paneID).refusal == .unsupportedRecipient)
        for index in 1...6 {
            #expect(send(world, from: world.alice, to: world.bert.paneID).status == "queued", "valid send \(index) of 6 after seven refusals")
        }
        #expect(send(world, from: world.alice, to: world.bert.paneID).refusal == .senderRateLimit)
    }

    /// **R6, characterization.** The direct human-release entry resets
    /// Bert's offered hop 1 to 0 while leaving six spent tokens spent.
    /// A fresh Alice bucket still queues; at +20 s Bert recovers one token.
    /// Production edit that makes this fail: refill or replace the rate
    /// bucket when noteHumanTurn resets diagnostic hop.
    @Test func aHumanTurnDoesNotRefillADrainedSender() throws {
        let world = makeWorld()
        let incoming = try #require(send(world, from: world.alice, to: world.bert.paneID).messageID)
        #expect(receive(world, world.bert, token: SpawnToken.mint()).text != nil)
        #expect(world.center.record(incoming)?.state == .offered)
        for _ in 1...6 {
            let result = send(world, from: world.bert, to: world.cleo.paneID)
            #expect(result.status == "queued")
            #expect(result.hop == 2)
        }
        #expect(send(world, from: world.bert, to: world.cleo.paneID).refusal == .senderRateLimit)
        world.center.noteHumanTurn(paneID: world.bert.paneID)
        let afterHuman = send(world, from: world.bert, to: world.cleo.paneID)
        #expect(afterHuman.hop == 1)
        #expect(afterHuman.refusal == .senderRateLimit)
        #expect(send(world, from: world.alice, to: world.cleo.paneID).status == "queued", "paired: a different sender retains capacity")
        let refilled = send(world, from: world.bert, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(refilled.hop == 1)
        #expect(refilled.status == "queued")
    }

    /// **Row G12.** alice drains her bucket (six sends at t0, the seventh
    /// rate-limited), then receives a hop-4 message from a chain she takes
    /// no part in (bert->cleo 1, cleo->dana 2, dana->bert 3, bert->alice 4),
    /// so her next send has hop 5 and no tokens. **R5:** depth does not
    /// override the rate refusal; after +20 s that same depth queues.
    ///
    /// Production edit that makes this fail: restore the old hop guard;
    /// waive rate admission for high-hop sends.
    @Test func refusalOrderIsDeterministic() throws {
        let world = makeWorld()
        for _ in 1...6 {
            #expect(send(world, from: world.alice, to: world.bert.paneID).status == "queued")
        }
        #expect(send(world, from: world.alice, to: world.bert.paneID).refusal == .senderRateLimit, "premise: alice is drained")
        #expect(send(world, from: world.bert, to: world.cleo.paneID).hop == 1)
        receive(world, world.cleo, token: SpawnToken.mint())
        #expect(send(world, from: world.cleo, to: world.dana.paneID).hop == 2)
        receive(world, world.dana, token: SpawnToken.mint())
        #expect(send(world, from: world.dana, to: world.bert.paneID).hop == 3)
        receive(world, world.bert, token: SpawnToken.mint())
        #expect(send(world, from: world.bert, to: world.alice.paneID).hop == 4, "premise: the chain reaches alice at hop 4")
        let offered = receive(world, world.alice, token: SpawnToken.mint())
        #expect(offered.text != nil, "premise: Alice really received hop 4")
        let refused = send(world, from: world.alice, to: world.cleo.paneID)
        #expect(refused.hop == 5)
        #expect(refused.refusal == .senderRateLimit)
        let retry = send(world, from: world.alice, to: world.cleo.paneID, at: t0.addingTimeInterval(20))
        #expect(retry.hop == 5)
        #expect(retry.status == "queued")
        let id = try #require(retry.messageID)
        #expect(try world.store.loadAll().first { $0.id == id }?.state == .queued)
    }

    // MARK: - Backlog

    /// **R9, characterization: backlog cap and the two values it combines.** Fifty sends to
    /// bert (spaced 20 s apart so the rate never binds) queue; the 51st is
    /// `recipientQueueFull` while cleo still accepts. Bert then pulls, so
    /// some become `offered`: still non-terminal, still counted, still
    /// full. Dana's refusal spends no token: six same-time sends to Cleo
    /// still queue. When Bert's token retires his offers become `unconfirmed`
    /// (terminal) and the next send queues.
    ///
    /// Production edit that makes this fail: cap 51; count only `queued`;
    /// count terminal rows; consume a rate token before the backlog check.
    @Test func theRecipientBacklogCountsQueuedAndOfferedOnly() {
        let world = makeWorld()
        for index in 0..<50 {
            let result = send(world, from: world.alice, to: world.bert.paneID, at: t0.addingTimeInterval(Double(index) * 20))
            #expect(result.status == "queued", "send \(index + 1) of 50")
        }
        let later = t0.addingTimeInterval(50 * 20)
        #expect(send(world, from: world.alice, to: world.bert.paneID, at: later).refusal == .recipientQueueFull)
        #expect(send(world, from: world.alice, to: world.cleo.paneID, at: later.addingTimeInterval(20)).status == "queued", "paired: another recipient is not full")

        let bertToken = SpawnToken.mint()
        let pulled = receive(world, world.bert, token: bertToken, at: later.addingTimeInterval(40))
        #expect(pulled.text != nil, "premise: bert pulled some of his queue")
        #expect(send(world, from: world.dana, to: world.bert.paneID, at: later.addingTimeInterval(60)).refusal == .recipientQueueFull, "offered messages still count")
        for _ in 1...6 {
            #expect(send(world, from: world.dana, to: world.cleo.paneID, at: later.addingTimeInterval(60)).status == "queued", "the backlog refusal spent no rate token")
        }
        #expect(send(world, from: world.dana, to: world.cleo.paneID, at: later.addingTimeInterval(60)).refusal == .senderRateLimit)

        world.center.noteTokenRetired(bertToken)
        #expect(send(world, from: world.dana, to: world.bert.paneID, at: later.addingTimeInterval(80)).status == "queued", "unconfirmed messages no longer count")
    }

    // MARK: - M14: ordering

    /// **Row M14.** alice->bert then dana->bert: `seq` is arrival order, and
    /// bert's pull presents alice's first.
    ///
    /// Production edit that makes this fail: order by sender or by id.
    @Test func seqIsArrivalOrder() throws {
        let world = makeWorld()
        let first = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "first").messageID)
        let second = try #require(send(world, from: world.dana, to: world.bert.paneID, body: "second").messageID)
        let firstSeq = try #require(world.center.record(first)?.seq)
        let secondSeq = try #require(world.center.record(second)?.seq)
        #expect(firstSeq < secondSeq)
        let text = try #require(receive(world, world.bert, token: SpawnToken.mint()).text)
        let firstAt = try #require(text.range(of: F.lower(first)))
        let secondAt = try #require(text.range(of: F.lower(second)))
        #expect(firstAt.lowerBound < secondAt.lowerBound)
    }

    // MARK: - receive

    /// A pull offers bert's queue: the text carries both bodies, `more` is
    /// false, and each message is `offered` via `tool` with the call id and
    /// the pull's time. alice's own queue is untouched by bert's pull.
    ///
    /// Production edit that makes this fail: not persisting the offer; not
    /// recording the call id; pulling another pane's queue.
    @Test func receiveOffersTheCallersQueueAndRecordsTheToolOffer() throws {
        let world = makeWorld()
        let toBert1 = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "zebra-41").messageID)
        let toBert2 = try #require(send(world, from: world.dana, to: world.bert.paneID, body: "okapi-7").messageID)
        let toAlice = try #require(send(world, from: world.dana, to: world.alice.paneID, body: "not for bert").messageID)
        let pulledAt = t0.addingTimeInterval(5)
        let pulled = receive(world, world.bert, token: SpawnToken.mint(), toolUseID: "toolu_abc", at: pulledAt)
        let text = try #require(pulled.text, "bert has two messages")
        #expect(text.contains("zebra-41"))
        #expect(text.contains("okapi-7"))
        #expect(!text.contains("not for bert"))
        #expect(pulled.more == false)
        for id in [toBert1, toBert2] {
            let record = try #require(world.center.record(id))
            #expect(record.state == .offered)
            #expect(record.offeredVia == .tool)
            #expect(record.toolUseID == "toolu_abc")
            #expect(record.offeredAt == pulledAt)
        }
        #expect(world.center.record(toAlice)?.state == .queued)
        #expect(try world.store.loadAll().filter { $0.state == .offered }.count == 2, "the offers were persisted")
    }

    /// **Row D11 and SP-8 through the pull.** Two 4,000-unit messages to a
    /// Claude pane: the first pull carries only the first and says `more`;
    /// the second pull carries the second.
    ///
    /// Production edit that makes this fail: pack everything; ignore the
    /// CLI's budget; report `more` false.
    @Test func receivePacksWithinTheClaudeBudgetAndKeepsFIFO() throws {
        let world = makeWorld()
        let first = try #require(send(world, from: world.alice, to: world.bert.paneID, body: String(repeating: "a", count: 4_000)).messageID)
        let second = try #require(send(world, from: world.dana, to: world.bert.paneID, body: String(repeating: "b", count: 4_000)).messageID)
        let token = SpawnToken.mint()
        let one = receive(world, world.bert, token: token)
        #expect(one.more == true)
        #expect(one.text?.contains(F.lower(first)) == true)
        #expect(one.text?.contains(F.lower(second)) == false)
        #expect(world.center.record(second)?.state == .queued)
        let two = receive(world, world.bert, token: token, at: t0.addingTimeInterval(1))
        #expect(two.text?.contains(F.lower(second)) == true)
        #expect(two.more == false)
    }

    /// The budget follows the recipient's CLI: two 3,000-unit bodies fit a
    /// Claude pull (8,000) in one go and a Codex pull (6,000) only one at a
    /// time (section 7's diverging fixture).
    ///
    /// Production edit that makes this fail: one budget for every CLI.
    @Test func theCodexBudgetIsSmallerThanClaudes() {
        let world = makeWorld()
        for body in [String(repeating: "a", count: 3_000), String(repeating: "b", count: 3_000)] {
            send(world, from: world.alice, to: world.bert.paneID, body: body)
            send(world, from: world.alice, to: world.dana.paneID, body: body)
        }
        #expect(receive(world, world.bert, token: SpawnToken.mint()).more == false, "Claude takes both")
        #expect(receive(world, world.dana, token: SpawnToken.mint()).more == true, "Codex takes one")
    }

    /// A refused send to bert is never offered to bert.
    ///
    /// Production edit that makes this fail: pull every row addressed to
    /// the pane regardless of state.
    @Test func aRefusedSendIsNeverOfferedByReceive() {
        let world = makeWorld()
        send(world, from: world.alice, to: world.bert.paneID, body: "")
        send(world, from: world.dana, to: world.bert.paneID, body: "valid one")
        let text = receive(world, world.bert, token: SpawnToken.mint()).text
        #expect(text?.contains("valid one") == true, "paired positive")
        #expect(text?.contains("Flightdeck delivered 1 message(s)") == true)
    }

    /// **SP-5 on the tool path.** When persisting the offer fails, the pull
    /// returns nothing and the message stays `queued`; the next pull
    /// offers it.
    ///
    /// Production edit that makes this fail: return the text before (or
    /// regardless of) the commit.
    @Test func aFailedReceiveCommitReturnsNothingAndKeepsQueued() throws {
        let world = makeWorld()
        let id = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "persist me first").messageID)
        world.store.failNextUpdate = true
        let failed = receive(world, world.bert, token: SpawnToken.mint())
        #expect(failed.text == nil)
        #expect(world.center.record(id)?.state == .queued)
        let retried = receive(world, world.bert, token: SpawnToken.mint(), at: t0.addingTimeInterval(1))
        #expect(retried.text?.contains("persist me first") == true)
        #expect(world.center.record(id)?.state == .offered)
    }

    // MARK: - Token retirement (D9, X3, SP-4)

    /// **Rows D9, X3, SP-4.** bert pulls under T1; T1 retires; the message
    /// is `unconfirmed`, and a pull under bert's new token T2 does not
    /// carry it. A reload keeps it `unconfirmed`.
    ///
    /// Production edit that makes this fail: requeue offered messages on
    /// retirement or respawn.
    @Test func retiringATokenMakesItsOffersUnconfirmedNeverRequeued() throws {
        let world = makeWorld()
        let id = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "at most once").messageID)
        let t1 = SpawnToken.mint()
        #expect(receive(world, world.bert, token: t1).text?.contains("at most once") == true, "premise: offered under T1")
        world.center.noteTokenRetired(t1)
        #expect(world.center.record(id)?.state == .unconfirmed)
        let second = receive(world, world.bert, token: SpawnToken.mint(), at: t0.addingTimeInterval(1))
        #expect(second.text?.contains(F.lower(id)) != true)
        #expect(try world.store.loadAll().first { $0.id == id }?.state == .unconfirmed, "persisted")
        let reloaded = MessageCenter(store: world.store, isReadOnly: false)
        reloaded.load(now: t0.addingTimeInterval(2))
        #expect(reloaded.record(id)?.state == .unconfirmed)
    }

    /// Retirement touches only that token's offers: cleo's offer under T3
    /// stays `offered`, and bert's message that arrived after his pull
    /// stays `queued`. Retiring an unknown token changes nothing.
    ///
    /// Production edit that makes this fail: retire by pane; retire every
    /// offer.
    @Test func retiringATokenTouchesOnlyItsOwnOffers() throws {
        let world = makeWorld()
        let toBert = try #require(send(world, from: world.alice, to: world.bert.paneID).messageID)
        let toCleo = try #require(send(world, from: world.alice, to: world.cleo.paneID).messageID)
        let t1 = SpawnToken.mint()
        let t3 = SpawnToken.mint()
        receive(world, world.bert, token: t1)
        receive(world, world.cleo, token: t3)
        let lateToBert = try #require(send(world, from: world.dana, to: world.bert.paneID).messageID)
        world.center.noteTokenRetired(SpawnToken.mint())
        #expect(world.center.record(toBert)?.state == .offered, "an unknown token changes nothing")
        world.center.noteTokenRetired(t1)
        #expect(world.center.record(toBert)?.state == .unconfirmed)
        #expect(world.center.record(toCleo)?.state == .offered)
        #expect(world.center.record(lateToBert)?.state == .queued)
    }

    // MARK: - M8: recipient removed

    /// **Row M8, center half.** Removing bert marks his `queued` and
    /// `offered` messages `recipientDeleted`; a refused row to him stays
    /// `refused`; cleo's queue is untouched.
    ///
    /// Production edit that makes this fail: only mark `queued`; mark every
    /// row; mark by sender.
    @Test func removingARecipientMarksItsQueuedAndOfferedMessages() throws {
        let world = makeWorld()
        let offered = try #require(send(world, from: world.alice, to: world.bert.paneID, body: "one").messageID)
        receive(world, world.bert, token: SpawnToken.mint())
        let queued = try #require(send(world, from: world.dana, to: world.bert.paneID, body: "two").messageID)
        let refused = try #require(send(world, from: world.dana, to: world.bert.paneID, body: "").messageID)
        let toCleo = try #require(send(world, from: world.alice, to: world.cleo.paneID).messageID)
        #expect(world.center.record(offered)?.state == .offered, "premise")
        world.center.noteRecipientRemoved(world.bert.paneID)
        #expect(world.center.record(offered)?.state == .recipientDeleted)
        #expect(world.center.record(queued)?.state == .recipientDeleted)
        #expect(world.center.record(refused)?.state == .refused)
        #expect(world.center.record(toCleo)?.state == .queued)
        #expect(try world.store.loadAll().filter { $0.state == .recipientDeleted }.count == 2, "persisted")
    }

    // MARK: - Receipts

    /// Receipts report the caller's own sent messages whose state changed
    /// since its last call, once each: after bert pulls, alice's pull
    /// carries `offered` for her message; her next pull does not repeat
    /// it; after bert's token retires, she gets `unconfirmed`.
    ///
    /// Production edit that makes this fail: report every sent message
    /// every call; report other senders' messages.
    @Test func receiptsReportStateChangesSinceTheCallersLastCall() throws {
        let world = makeWorld()
        let id = try #require(send(world, from: world.alice, to: world.bert.paneID).messageID)
        let others = try #require(send(world, from: world.dana, to: world.bert.paneID).messageID)
        let aliceToken = SpawnToken.mint()
        let bertToken = SpawnToken.mint()
        receive(world, world.alice, token: aliceToken)
        receive(world, world.bert, token: bertToken, at: t0.addingTimeInterval(1))
        let afterOffer = receive(world, world.alice, token: aliceToken, at: t0.addingTimeInterval(2)).receipts
        #expect(afterOffer.contains { $0.id == id && $0.state == .offered })
        #expect(!afterOffer.contains { $0.id == others }, "dana's message is not alice's receipt")
        let repeated = receive(world, world.alice, token: aliceToken, at: t0.addingTimeInterval(3)).receipts
        #expect(!repeated.contains { $0.id == id }, "an unchanged state is not reported twice")
        world.center.noteTokenRetired(bertToken)
        let afterRetire = receive(world, world.alice, token: aliceToken, at: t0.addingTimeInterval(4)).receipts
        #expect(afterRetire.contains { $0.id == id && $0.state == .unconfirmed })
    }

    /// Receipts are capped at 50 per call: 51 of alice's messages change
    /// state, and one call reports exactly 50.
    ///
    /// Production edit that makes this fail: no cap.
    @Test func receiptsAreCappedAtFifty() {
        let world = makeWorld()
        var now = t0
        for index in 0..<51 {
            let recipient = index < 26 ? world.bert.paneID : world.cleo.paneID
            send(world, from: world.alice, to: recipient, body: "m\(index)", at: now)
            now = now.addingTimeInterval(20)
        }
        let aliceToken = SpawnToken.mint()
        receive(world, world.alice, token: aliceToken, at: now)
        let bertToken = SpawnToken.mint()
        let cleoToken = SpawnToken.mint()
        for _ in 0..<5 {
            receive(world, world.bert, token: bertToken, at: now)
            receive(world, world.cleo, token: cleoToken, at: now)
        }
        world.center.noteTokenRetired(bertToken)
        world.center.noteTokenRetired(cleoToken)
        let receipts = receive(world, world.alice, token: aliceToken, at: now.addingTimeInterval(1)).receipts
        #expect(receipts.count == 50)
    }

    // MARK: - Load: S1, S5, S6, S7

    /// **Row S1.** A persisted `offered` row becomes `unconfirmed` at load
    /// (persisted, in one pass); a `queued` row stays `queued`; loading
    /// again changes nothing.
    ///
    /// Production edit that makes this fail: requeue offered rows at
    /// launch; leave them `offered` forever.
    @Test func relaunchRecoversOfferedAsUnconfirmed() throws {
        let store = InMemoryPeerMessageStore()
        let alice = PaneID()
        let bert = PaneID()
        let offered = try store.insert(F.record(from: alice, to: bert, state: .offered, createdAt: t0, offeredAt: t0, offeredVia: .tool, toolUseID: "toolu_x"))
        let queued = try store.insert(F.record(from: alice, to: bert, createdAt: t0))
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0.addingTimeInterval(60))
        #expect(center.record(offered.id)?.state == .unconfirmed)
        #expect(center.record(queued.id)?.state == .queued)
        #expect(try store.loadAll().first { $0.id == offered.id }?.state == .unconfirmed)
        let again = MessageCenter(store: store, isReadOnly: false)
        again.load(now: t0.addingTimeInterval(120))
        #expect(again.record(offered.id)?.state == .unconfirmed)
        #expect(again.record(queued.id)?.state == .queued)
    }

    /// **Row S5, at load.** `queued` for 604,800 + 60 s: `expired`. `queued`
    /// for 604,800 - 60 s: still `queued`.
    ///
    /// Production edit that makes this fail: expire at 8 days; never
    /// expire; expire by `offeredAt`.
    @Test func queuedMessagesExpireAfterSevenDays() throws {
        let store = InMemoryPeerMessageStore()
        let old = try store.insert(F.record(from: PaneID(), to: PaneID(), createdAt: t0.addingTimeInterval(-(F.sevenDays + 60))))
        let young = try store.insert(F.record(from: PaneID(), to: PaneID(), createdAt: t0.addingTimeInterval(-(F.sevenDays - 60))))
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.record(old.id)?.state == .expired)
        #expect(center.record(young.id)?.state == .queued)
    }

    /// **Row S5, lazily at packing.** A message 604,800 - 60 s old at load
    /// is past expiry by the time bert pulls 120 s later: it is `expired`,
    /// not offered.
    ///
    /// Production edit that makes this fail: expire only at load.
    @Test func aQueuedMessagePastExpiryIsNotOfferedByReceive() throws {
        let store = InMemoryPeerMessageStore()
        let bert = F.endpoint(name: "bert")
        let aging = try store.insert(F.record(from: PaneID(), to: bert.paneID, body: "stale by now", createdAt: t0.addingTimeInterval(-(F.sevenDays - 60))))
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.record(aging.id)?.state == .queued, "premise: not yet expired at load")
        let pulled = center.receive(token: SpawnToken.mint(), pane: F.target(for: bert), toolUseID: nil, at: t0.addingTimeInterval(120))
        #expect(pulled.text?.contains("stale by now") != true)
        #expect(center.record(aging.id)?.state == .expired)
    }

    /// **Row S6.** At load, terminal rows whose `terminalAt` is older than
    /// 604,800 s are deleted; a recent terminal row, a young `queued` row,
    /// an old `offered` row (now `unconfirmed`, terminal as of this load)
    /// and an old `queued` row (now `expired` as of this load) all survive.
    ///
    /// Production edit that makes this fail: purge by `createdAt`; purge
    /// non-terminal rows; stamp a recovered row's `terminalAt` with its old
    /// `offeredAt` instead of the load time.
    @Test func retentionPurgesOnlyTerminalRows() throws {
        let store = InMemoryPeerMessageStore()
        let a = PaneID()
        let b = PaneID()
        let oldDelivered = try store.insert(F.record(from: a, to: b, state: .delivered, createdAt: t0.addingTimeInterval(-9 * 86_400), terminalAt: t0.addingTimeInterval(-8 * 86_400)))
        let oldRefused = try store.insert(F.record(from: a, to: nil, state: .refused, refusal: .unknownRecipient, createdAt: t0.addingTimeInterval(-(F.sevenDays + 1)), terminalAt: t0.addingTimeInterval(-(F.sevenDays + 1))))
        let recentExpired = try store.insert(F.record(from: a, to: b, state: .expired, createdAt: t0.addingTimeInterval(-13 * 86_400), terminalAt: t0.addingTimeInterval(-6 * 86_400)))
        let youngQueued = try store.insert(F.record(from: a, to: b, createdAt: t0.addingTimeInterval(-86_400)))
        let oldOffered = try store.insert(F.record(from: a, to: b, state: .offered, createdAt: t0.addingTimeInterval(-10 * 86_400), offeredAt: t0.addingTimeInterval(-10 * 86_400), offeredVia: .tool))
        let oldQueued = try store.insert(F.record(from: a, to: b, createdAt: t0.addingTimeInterval(-8 * 86_400)))
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let remaining = Set(try store.loadAll().map(\.id))
        #expect(!remaining.contains(oldDelivered.id))
        #expect(!remaining.contains(oldRefused.id))
        #expect(remaining == [recentExpired.id, youngQueued.id, oldOffered.id, oldQueued.id])
        #expect(center.record(oldOffered.id)?.state == .unconfirmed)
        #expect(center.record(oldQueued.id)?.state == .expired)
    }

    /// **Row S7, two guarded values combining.** 41 recipients x 50 queued
    /// = 2,050 non-terminal rows, above the 2,000-row cap, plus 2,001
    /// recent terminal rows. At load every one of the 2,050 survives, and
    /// the terminal rows are cut to the newest 2,000: exactly the oldest
    /// one goes.
    ///
    /// Production edit that makes this fail: apply the cap to all rows;
    /// delete the newest instead of the oldest.
    @Test func theRowCapNeverDeletesQueuedEvenPastTwoThousand() throws {
        let store = InMemoryPeerMessageStore()
        let sender = PaneID()
        let recipients = (0..<41).map { _ in PaneID() }
        var queuedIDs: Set<PeerMessageID> = []
        for recipient in recipients {
            for _ in 0..<50 {
                queuedIDs.insert(try store.insert(F.record(from: sender, to: recipient, createdAt: t0.addingTimeInterval(-3_600))).id)
            }
        }
        try #require(queuedIDs.count == 2_050, "fixture premise: 41 x 50 = 2,050 queued rows")
        var terminal: [PeerMessageID] = []
        for index in 0..<2_001 {
            let at = t0.addingTimeInterval(-6 * 86_400 + Double(index))
            terminal.append(try store.insert(F.record(from: sender, to: recipients.first, state: .delivered, createdAt: at, terminalAt: at)).id)
        }
        let oldest = try #require(terminal.first)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let rows = try store.loadAll()
        #expect(rows.filter { $0.state == .queued }.count == 2_050)
        #expect(queuedIDs.isSubset(of: Set(rows.map(\.id))))
        #expect(rows.filter { $0.state == .delivered }.count == 2_000)
        #expect(!rows.contains { $0.id == oldest })
    }

    // MARK: - SP-15

    /// **SP-15 (declared characterisation).** The state set is exactly the
    /// nine planned states; nothing claims "read" or "acted". Green by
    /// declaration; it exists so adding such a state reads red by name.
    ///
    /// Production edit that makes this fail: add `.read` or `.acted`.
    @Test func theStateSetHasNoReadOrActedCase() {
        #expect(Set(PeerMessageState.allCases.map(\.rawValue)) == [
            "queued", "offered", "delivered", "deliveredToSubagent", "unconfirmed",
            "refused", "dismissed", "expired", "recipientDeleted",
        ])
    }
}
