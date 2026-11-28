import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice C: `MessageCenter`'s human-surface reads
/// and writes, over the in-memory store and a scripted directory. Row R15
/// (dismiss only a `queued` message), the waiting counts the badge renders,
/// the log read (`messages(involving:since:)`), and the auto-deliver toggle
/// (R11, SP-17: persisted, off by default, refused on a read-only store).
@MainActor
@Suite("MessageCenter human surfaces (Slice C)")
struct MessageCenterSurfacesTests {
    private typealias F = PeerMessagingFixtures
    private let t0 = PeerMessagingFixtures.t0

    private struct World {
        let store: InMemoryPeerMessageStore
        let center: MessageCenter
        let directory: FakePeerDirectory
        let alice: PeerEndpoint
        let bert: PeerEndpoint
        let cleo: PeerEndpoint
        let dana: PeerEndpoint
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
        let dana = F.endpoint(name: "dana", workstream: workstream)
        for endpoint in [alice, bert, cleo, dana] {
            directory.add(endpoint)
        }
        return World(store: store, center: center, directory: directory, alice: alice, bert: bert, cleo: cleo, dana: dana)
    }

    private func queue(_ world: World, from sender: PeerEndpoint, to recipient: PeerEndpoint, body: String = "hello", at now: Date? = nil) throws -> PeerMessageID {
        let result = world.center.send(from: sender, toPaneID: recipient.paneID, body: body, inReplyTo: nil, directory: world.directory, at: now ?? t0)
        try #require(result.status == "queued", "fixture premise: the send queued")
        return try #require(result.messageID, "fixture premise: the send has an id")
    }

    // MARK: - R15

    /// **Row R15.** Dismiss turns a `queued` message `dismissed` (terminal,
    /// stamped, persisted) and returns `true`; an `offered` one, a refused
    /// one and an unknown id return `false` and change nothing. Alice's next
    /// pull reports the dismissal as a receipt.
    ///
    /// Production edit that makes this fail: dismiss any state; forget to
    /// persist; skip the receipt.
    @Test func dismissOnlyAffectsQueued() throws {
        let world = makeWorld()
        let aliceToken = SpawnToken.mint()
        _ = world.center.receive(token: aliceToken, pane: F.target(for: world.alice), toolUseID: nil, at: t0)
        let queued = try queue(world, from: world.alice, to: world.bert, body: "dismiss me")
        let offered = try queue(world, from: world.alice, to: world.cleo, body: "already offered")
        _ = world.center.receive(token: SpawnToken.mint(), pane: F.target(for: world.cleo), toolUseID: nil, at: t0)
        let refused = try #require(world.center.send(from: world.alice, toPaneID: world.alice.paneID, body: "self", inReplyTo: nil, directory: world.directory, at: t0).messageID)

        #expect(world.center.dismiss(queued))
        let record = try #require(world.center.record(queued))
        #expect(record.state == .dismissed)
        #expect(record.terminalAt != nil)
        #expect(try world.store.loadAll().first { $0.id == queued }?.state == .dismissed)

        #expect(!world.center.dismiss(offered))
        #expect(world.center.record(offered)?.state == .offered)
        #expect(!world.center.dismiss(refused))
        #expect(world.center.record(refused)?.state == .refused)
        #expect(!world.center.dismiss(PeerMessageID()))

        let receipts = world.center.receive(token: aliceToken, pane: F.target(for: world.alice), toolUseID: nil, at: t0.addingTimeInterval(1)).receipts
        #expect(receipts.contains { $0.id == queued && $0.state == .dismissed })
    }

    // MARK: - Waiting counts

    /// Only `queued` messages count, per recipient, and a pane with none is
    /// absent: Bert two, Cleo's one is `offered` (not waiting), Dana none.
    ///
    /// Production edit that makes this fail: count `offered` too; include
    /// zero entries.
    @Test func waitingCountsCountOnlyQueued() throws {
        let world = makeWorld()
        _ = try queue(world, from: world.alice, to: world.bert, body: "one")
        _ = try queue(world, from: world.alice, to: world.bert, body: "two")
        _ = try queue(world, from: world.alice, to: world.cleo, body: "pulled")
        _ = world.center.receive(token: SpawnToken.mint(), pane: F.target(for: world.cleo), toolUseID: nil, at: t0)
        let counts = world.center.waitingCounts(for: [world.bert.paneID, world.cleo.paneID, world.dana.paneID], at: t0)
        #expect(counts == [world.bert.paneID: 2])
        #expect(world.center.waitingCounts(for: [world.cleo.paneID], at: t0).isEmpty)
    }

    // MARK: - The log read

    /// `messages(involving:since:)`: sender OR recipient in the set, created
    /// at or after `since`, newest first.
    ///
    /// Production edit that makes this fail: match recipients only; sort
    /// oldest first; ignore `since`.
    @Test func messagesInvolvingPanesSinceNewestFirst() throws {
        let world = makeWorld()
        let older = try queue(world, from: world.alice, to: world.bert, body: "older", at: t0.addingTimeInterval(-100))
        let newer = try queue(world, from: world.alice, to: world.bert, body: "newer", at: t0.addingTimeInterval(-50))
        let other = try queue(world, from: world.cleo, to: world.dana, body: "other pair", at: t0.addingTimeInterval(-40))
        #expect(world.center.messages(involving: [world.bert.paneID], since: t0.addingTimeInterval(-75)).map(\.id) == [newer])
        #expect(world.center.messages(involving: [world.alice.paneID], since: t0.addingTimeInterval(-200)).map(\.id) == [newer, older])
        #expect(world.center.messages(involving: [world.dana.paneID], since: t0.addingTimeInterval(-200)).map(\.id) == [other])
    }

    // MARK: - R11, SP-17

    /// **Rows R11 and SP-17.** Off by default. On a writable store, setting
    /// it on returns `true`, reads back on, is persisted, and a reloaded
    /// center reads it. On a read-only store, setting it returns `false` and
    /// it stays off.
    ///
    /// Production edit that makes this fail: default on; keep the toggle in
    /// memory only; flip it in memory when the write is refused.
    @Test func theAutoDeliverToggleIsPersistedAndRefusedWhenReadOnly() throws {
        let world = makeWorld()
        #expect(world.center.autoDeliverWhenIdle(paneID: world.bert.paneID) == false)
        #expect(world.center.setAutoDeliverWhenIdle(paneID: world.bert.paneID, true))
        #expect(world.center.autoDeliverWhenIdle(paneID: world.bert.paneID))
        #expect(try world.store.loadAutoDeliverOverrides() == [world.bert.paneID: true])
        let reloaded = MessageCenter(store: world.store, isReadOnly: false)
        reloaded.load(now: t0)
        #expect(reloaded.autoDeliverWhenIdle(paneID: world.bert.paneID))

        let readOnly = makeWorld(readOnly: true)
        #expect(readOnly.center.setAutoDeliverWhenIdle(paneID: readOnly.bert.paneID, true) == false)
        #expect(readOnly.center.autoDeliverWhenIdle(paneID: readOnly.bert.paneID) == false)
        #expect(try readOnly.store.loadAutoDeliverOverrides().isEmpty)
    }
}
