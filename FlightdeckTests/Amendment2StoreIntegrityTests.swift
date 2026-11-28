import Foundation
import Observation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 2, slice R1: store integrity under a
/// REAL migrated GRDB store (the in-memory store has no foreign keys, which
/// is how F2 shipped), and observation (F3). Rows RS1-RS5, RO1-RO3, SP-22,
/// SP-27, SP-28.
///
/// Every foreign-key row runs on a database opened through
/// `FlightdeckDatabase.open` (all migrations, v12 included) with real
/// `workstream`/`pane` rows inserted through `GRDBWorkstreamStore`; pane
/// deletion goes through that store too, so `ON DELETE SET NULL` and
/// foreign-key enforcement are SQLite's own. Raw rows and read-backs go
/// through `SQLite3CLI`.
@MainActor
@Suite("Amendment 2 R1: store integrity and observation")
struct Amendment2StoreIntegrityTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias R = MCPToolRouterTests
    private let t0 = PeerMessagingFixtures.t0

    struct GRDBWorld {
        let url: URL
        let database: FlightdeckDatabase
        let panes: GRDBWorkstreamStore
        let store: GRDBPeerMessageStore
        let center: MessageCenter
        let directory: FakePeerDirectory
        let a: PeerEndpoint
        let b: PeerEndpoint
        let c: PeerEndpoint
        let d: PeerEndpoint
    }

    /// A migrated database with four real pane rows (A-D) in one
    /// workstream, a GRDB-backed center, and a directory naming the four.
    private func makeGRDBWorld() throws -> GRDBWorld {
        let directoryURL = TestScratch.root.appendingPathComponent("flightdeck-a2-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let url = directoryURL.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let panes = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try panes.createWorkstream(name: "Alpha")
        let directory = FakePeerDirectory()
        var endpoints: [PeerEndpoint] = []
        for (index, name) in ["a", "b", "c", "d"].enumerated() {
            let record = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/a2-\(name)", displayName: name, ordinal: index)
            _ = try panes.insertPane(record)
            let endpoint = F.endpoint(record.id, name: name, workstream: workstream.id)
            directory.add(endpoint)
            endpoints.append(endpoint)
        }
        let store = GRDBPeerMessageStore(queue: database.queue)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: t0)
        let a = try #require(F.element(endpoints, 0))
        let b = try #require(F.element(endpoints, 1))
        let c = try #require(F.element(endpoints, 2))
        let d = try #require(F.element(endpoints, 3))
        return GRDBWorld(url: url, database: database, panes: panes, store: store, center: center, directory: directory, a: a, b: b, c: c, d: d)
    }

    private func query(_ world: GRDBWorld, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(world.url.path, sql).stdout
    }

    private func queue(_ world: GRDBWorld, from sender: PeerEndpoint, to recipient: PeerEndpoint, body: String) throws -> PeerMessageID {
        let result = world.center.send(from: sender, toPaneID: recipient.paneID, body: body, inReplyTo: nil, directory: world.directory, at: t0)
        try #require(result.status == "queued", "fixture premise: the send queued (\(String(describing: result.refusal)))")
        return try #require(result.messageID, "fixture premise: a queued id")
    }

    // MARK: - RS1 (F2a)

    /// **Row RS1, F2a.** A send to a pane no row has is refused and STORED
    /// on real GRDB: the row exists, its `recipientPaneId` is NULL (a dead
    /// id would fail the foreign key), and its recipient name is
    /// "(unknown pane <lowercase uuid>)". Paired, same body: a refusal whose
    /// recipient row exists (self-addressed) keeps that id.
    ///
    /// Production edit that makes this fail: store `recipientPaneID =
    /// toPaneID` for every refusal (the insert fails the foreign key and the
    /// `try?` drops it).
    @Test func aRefusalToAnUnknownPaneIsStoredInGRDB() async throws {
        let world = try makeGRDBWorld()
        let ghost = PaneID()
        let refused = world.center.send(from: world.a, toPaneID: ghost, body: "to nobody", inReplyTo: nil, directory: world.directory, at: t0)
        #expect(refused.refusal == .unknownRecipient)
        let id = try #require(refused.messageID, "the refusal was stored")
        #expect(try await query(world, "SELECT IFNULL(recipientPaneId, 'NULL') || '|' || recipientName || '|' || state FROM peerMessage WHERE id = '\(F.lower(id))';")
            == "NULL|(unknown pane \(F.lower(ghost)))|refused")

        let selfRefused = try #require(world.center.send(from: world.a, toPaneID: world.a.paneID, body: "to me", inReplyTo: nil, directory: world.directory, at: t0).messageID, "paired: a self-addressed refusal is stored")
        #expect(try await query(world, "SELECT recipientPaneId FROM peerMessage WHERE id = '\(F.lower(selfRefused))';") == F.lower(world.a.paneID))
    }

    // MARK: - RS2 (F2b, SP-22)

    /// **Row RS2, F2b, SP-22.** m1 A->B and m3 D->A are queued. B is removed
    /// (`noteRecipientRemoved`, then the row is deleted, so the database
    /// nulls m1's recipient); then A is removed. The second removal's batch
    /// (m1's sender cleared, m3 marked) must commit: m3 is
    /// `recipientDeleted` on disk and m1's recipient is NULL. In memory, m1's
    /// recipient is nil from the first removal on. Before the fix the second
    /// batch carries m1's dead recipient id, fails the foreign key, and rolls
    /// back m3's mark with it.
    ///
    /// Production edit that makes this fail: keep `recipientPaneID` in
    /// `noteRecipientRemoved`.
    @Test func aLaterRemovalBatchCommitsAfterAnEarlierSetNull() async throws {
        let world = try makeGRDBWorld()
        let m1 = try queue(world, from: world.a, to: world.b, body: "m1")
        let m3 = try queue(world, from: world.d, to: world.a, body: "m3")
        world.center.noteRecipientRemoved(world.b.paneID)
        try world.panes.removePane(id: world.b.paneID)
        #expect(world.center.record(m1)?.recipientPaneID == nil, "memory mirrors ON DELETE SET NULL")
        #expect(world.center.record(m1)?.state == .recipientDeleted)

        world.center.noteRecipientRemoved(world.a.paneID)
        try world.panes.removePane(id: world.a.paneID)
        #expect(try await query(world, "SELECT state FROM peerMessage WHERE id = '\(F.lower(m3))';") == "recipientDeleted")
        #expect(try await query(world, "SELECT IFNULL(recipientPaneId, 'NULL') || '|' || IFNULL(senderPaneId, 'NULL') || '|' || state FROM peerMessage WHERE id = '\(F.lower(m1))';")
            == "NULL|NULL|recipientDeleted")
    }

    // MARK: - Removal, then retirement of the same offering token (B9, F16c)

    /// **Falsifier B9 and F16c, the production order.** `closePane` calls
    /// `noteRecipientRemoved` at once, and the closing pane's token retires
    /// later, on process exit. Here: B pulls m under token T (offered);
    /// B is removed (m `recipientDeleted`, the row deleted); then T retires.
    /// m stays `recipientDeleted` in memory and on disk. This is a
    /// regression guard (declared: it passes on today's code, which has the
    /// state guard); it was added because no test chained the two.
    ///
    /// Production edits that make this fail: drop `record.state ==
    /// .offered` from `noteTokenRetired`'s guard (B9: m would be demoted to
    /// `unconfirmed`); not clearing `offeredToken` on removal while also
    /// dropping that guard (the leak F16c fixes is what lets retirement
    /// reach m at all).
    @Test func aRemovedRecipientsOfferStaysDeletedWhenItsTokenRetires() async throws {
        let world = try makeGRDBWorld()
        let m = try queue(world, from: world.a, to: world.b, body: "offered then orphaned")
        let token = SpawnToken.mint()
        _ = world.center.receive(token: token, pane: F.target(for: world.b), toolUseID: "toolu_b9", at: t0)
        #expect(world.center.record(m)?.state == .offered, "premise: offered under T")
        world.center.noteRecipientRemoved(world.b.paneID)
        try world.panes.removePane(id: world.b.paneID)
        #expect(world.center.record(m)?.state == .recipientDeleted, "premise: removal marked it")
        world.center.noteTokenRetired(token)
        #expect(world.center.record(m)?.state == .recipientDeleted)
        #expect(try await query(world, "SELECT state FROM peerMessage WHERE id = '\(F.lower(m))';") == "recipientDeleted")
    }

    // MARK: - RS3 (F2b load repair)

    /// **Row RS3.** A raw `queued` row with a NULL recipient (the database
    /// nulled it) loads as `recipientDeleted`: not waiting, never offered.
    /// Paired, same body: a raw `queued` row for a live pane stays `queued`
    /// and is counted.
    ///
    /// Production edit that makes this fail: skip `load()`'s repair.
    @Test func aNullRecipientQueuedRowIsNeverOffered() async throws {
        let world = try makeGRDBWorld()
        let orphan = PeerMessageID()
        let live = PeerMessageID()
        let seed = try await SQLite3CLI.run(world.url.path, """
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
              VALUES ('\(F.lower(orphan))', NULL, 'gone', 'Alpha', NULL, 'gone too', 'orphaned', 1, 'queued', '2026-09-21 00:00:00.000');
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
              VALUES ('\(F.lower(live))', '\(F.lower(world.a.paneID))', 'a', 'Alpha', '\(F.lower(world.b.paneID))', 'b', 'alive', 1, 'queued', '2026-09-21 00:00:00.000');
            """)
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        let center = MessageCenter(store: world.store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.record(orphan)?.state == .recipientDeleted)
        #expect(center.record(orphan)?.terminalAt != nil)
        #expect(center.record(live)?.state == .queued)
        #expect(center.waitingCounts(for: [world.b.paneID], at: t0) == [world.b.paneID: 1])
    }

    // MARK: - RS4 (F13, SP-27)

    /// **Row RS4, F13, SP-27, O15.** A row whose stored state is `banana`
    /// (a newer build's value) loads as `unconfirmed`, is not counted or
    /// offered, and is NOT rewritten on disk. Paired, same body: a `queued`
    /// row to the same pane is counted and offered.
    ///
    /// Production edit that makes this fail: decode an unknown state as
    /// `.queued`; rewrite it at load.
    @Test func anUnknownStoredStateLoadsTerminalAndIsNotRewritten() async throws {
        let world = try makeGRDBWorld()
        let strange = PeerMessageID()
        let normal = PeerMessageID()
        let seed = try await SQLite3CLI.run(world.url.path, """
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
              VALUES ('\(F.lower(strange))', '\(F.lower(world.a.paneID))', 'a', 'Alpha', '\(F.lower(world.b.paneID))', 'b', 'from the future', 1, 'banana', '2026-09-21 00:00:00.000');
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
              VALUES ('\(F.lower(normal))', '\(F.lower(world.a.paneID))', 'a', 'Alpha', '\(F.lower(world.b.paneID))', 'b', 'from today', 1, 'queued', '2026-09-21 00:00:01.000');
            """)
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        let center = MessageCenter(store: world.store, isReadOnly: false)
        center.load(now: t0)
        #expect(center.record(strange)?.state == .unconfirmed)
        #expect(center.waitingCounts(for: [world.b.paneID], at: t0) == [world.b.paneID: 1], "only the queued row counts")
        let pulled = center.receive(token: SpawnToken.mint(), pane: F.target(for: world.b), toolUseID: nil, at: t0)
        #expect(pulled.text?.contains("from the future") != true)
        #expect(pulled.text?.contains("from today") == true)
        #expect(try await query(world, "SELECT state FROM peerMessage WHERE id = '\(F.lower(strange))';") == "banana")
    }

    // MARK: - RS5 (F16b)

    /// **Row RS5, F16b.** A `queued` message older than 604,800 s, before any
    /// boundary has expired it, is not counted as waiting; a fresh one is.
    ///
    /// Production edit that makes this fail: count every `queued` row
    /// regardless of age.
    @Test func anOverdueMessageIsNotCountedAsWaiting() throws {
        let store = InMemoryPeerMessageStore()
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: Date())
        let directory = FakePeerDirectory()
        let a = F.endpoint(name: "a")
        let b = F.endpoint(name: "b")
        directory.add(a)
        directory.add(b)
        let old = center.send(from: a, toPaneID: b.paneID, body: "overdue", inReplyTo: nil, directory: directory, at: Date().addingTimeInterval(-(F.sevenDays + 60)))
        try #require(old.status == "queued", "fixture premise: the old send queued")
        #expect(center.waitingCounts(for: [b.paneID]).isEmpty, "an overdue message is not waiting")
        _ = center.send(from: a, toPaneID: b.paneID, body: "fresh", inReplyTo: nil, directory: directory, at: Date())
        #expect(center.waitingCounts(for: [b.paneID]) == [b.paneID: 1])
    }

    // MARK: - RO1-RO3 (F3, SP-28)

    final class Fired {
        var count = 0
    }

    private func observedWorkspace() throws -> (workspace: PaneWorkspace, window: WindowID, workstream: WorkstreamID, alice: PaneSession, bert: PaneSession, router: MCPToolRouter) {
        let workspace = try R.makeWorkspace(seed: FakeWorkstreamStore(), messages: InMemoryPeerMessageStore())
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "Alpha")
        let window = W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        return (workspace, window, workstream, alice, bert, MCPToolRouter(directory: workspace, messages: workspace.messages))
    }

    private func routerSend(_ router: MCPToolRouter, from sender: PaneID, to recipient: PaneID, body: String) throws -> PeerMessageID {
        let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(recipient.rawValue.uuidString)\",\"body\":\"\(body)\"}}}"
        let response = router.handle(callerPane: sender, callerToken: SpawnToken.mint(), body: Data(request.utf8), at: Date())
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(response.body, "answered"))
        let text = try #require(envelope.result?.content?.first?.text, "a tool result")
        let output = try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8))
        return PeerMessageID(rawValue: try #require(output.messageId.flatMap(UUID.init(uuidString:)), "queued"))
    }

    /// **Row RO1, SP-28.** A send made while a `railModel` read is tracked
    /// fires `onChange` (the badge re-renders). Premise: the send made Bert's
    /// waiting count 1.
    ///
    /// Production edit that makes this fail: `@ObservationIgnored` on
    /// `revision`, or `waitingCounts` not reading it.
    @Test func theRailModelObservesASend() throws {
        let world = try observedWorkspace()
        let fired = Fired()
        withObservationTracking {
            _ = world.workspace.railModel(inWindow: world.window)
        } onChange: {
            MainActor.assumeIsolated { fired.count += 1 }
        }
        _ = try routerSend(world.router, from: world.alice.id, to: world.bert.id, body: "observed")
        #expect(world.workspace.railModel(inWindow: world.window).waitingMessages[world.bert.id] == 1, "premise: the send is waiting")
        #expect(fired.count >= 1)
    }

    /// **Row RO2, SP-28.** A dismiss made while a `peerMessageLog` read is
    /// tracked fires `onChange`.
    ///
    /// Production edit that makes this fail: `messages(involving:since:)`
    /// not reading `revision`.
    @Test func theMessageLogObservesADismiss() throws {
        let world = try observedWorkspace()
        let id = try routerSend(world.router, from: world.alice.id, to: world.bert.id, body: "dismiss me")
        let fired = Fired()
        withObservationTracking {
            _ = world.workspace.peerMessageLog(forWorkstream: world.workstream, inWindow: world.window)
        } onChange: {
            MainActor.assumeIsolated { fired.count += 1 }
        }
        world.workspace.dismissPeerMessage(id)
        #expect(world.workspace.messages.record(id)?.state == .dismissed, "premise: dismissed")
        #expect(fired.count >= 1)
    }

    /// **Row RO3, SP-28.** Setting the toggle while an
    /// `autoDeliverPeerMessages` read is tracked fires `onChange`.
    ///
    /// Production edit that makes this fail: `autoDeliverWhenIdle` not
    /// reading `revision`, or the toggle write not bumping it.
    @Test func theToggleIsObserved() throws {
        let world = try observedWorkspace()
        let fired = Fired()
        withObservationTracking {
            _ = world.workspace.autoDeliverPeerMessages(paneID: world.bert.id)
        } onChange: {
            MainActor.assumeIsolated { fired.count += 1 }
        }
        world.workspace.setAutoDeliverPeerMessages(paneID: world.bert.id, enabled: true)
        #expect(world.workspace.autoDeliverPeerMessages(paneID: world.bert.id), "premise: the toggle took")
        #expect(fired.count >= 1)
    }
}
