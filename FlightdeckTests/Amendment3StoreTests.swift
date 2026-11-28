import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 3, A3-3 (SP-32): a row carrying a
/// state this build does not recognise is never rewritten, and it ages out
/// from its `createdAt`. Plus the falsifier round 2 boundary row for
/// `waitingCounts`' overdue cut.
///
/// A3-3 rows run on REAL GRDB: a database opened through
/// `FlightdeckDatabase.open` (every migration, v12 included - the same
/// schema `migrateForTesting(upTo: "v13_peer_message")` would build, plus
/// the later ones production runs with), real `workstream`/`pane` rows
/// through `GRDBWorkstreamStore`, pane deletion through that store so
/// `ON DELETE SET NULL` is SQLite's own, and raw rows and read-backs
/// through `SQLite3CLI`.
@MainActor
@Suite("Amendment 3: unrecognised stored states and the overdue boundary")
struct Amendment3StoreTests {
    private typealias F = PeerMessagingFixtures

    private struct World {
        let url: URL
        let panes: GRDBWorkstreamStore
        let store: GRDBPeerMessageStore
        let sender: PaneID
        let recipient: PaneID
    }

    private func makeWorld() throws -> World {
        let directoryURL = TestScratch.root.appendingPathComponent("flightdeck-a3-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let url = directoryURL.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let panes = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try panes.createWorkstream(name: "Alpha")
        let sender = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/a3-s", displayName: "s", ordinal: 0)
        let recipient = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/a3-r", displayName: "r", ordinal: 1)
        _ = try panes.insertPane(sender)
        _ = try panes.insertPane(recipient)
        return World(url: url, panes: panes, store: GRDBPeerMessageStore(queue: database.queue), sender: sender.id, recipient: recipient.id)
    }

    /// GRDB's own `Date` storage text (UTC, millisecond precision), written
    /// here independently so raw rows can be seeded relative to now.
    private static func sqlDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private func insertSQL(_ world: World, id: PeerMessageID, state: String, createdAt: Date, terminalAt: Date? = nil) -> String {
        let terminal = terminalAt.map { "'\(Self.sqlDate($0))'" } ?? "NULL"
        return """
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt, terminalAt)
              VALUES ('\(F.lower(id))', '\(F.lower(world.sender))', 's', 'Alpha', '\(F.lower(world.recipient))', 'r', 'row \(state)', 1, '\(state)', '\(Self.sqlDate(createdAt))', \(terminal));
            """
    }

    private func query(_ world: World, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(world.url.path, sql).stdout
    }

    /// **SP-32, O15, finding 3b.** A raw `banana` row addressed to R, with
    /// NULL `terminalAt`, loads (as `unconfirmed`, carrying its raw state);
    /// R is removed (`noteRecipientRemoved`, then the row is deleted). On
    /// disk the row still reads `banana`, `terminalAt` NULL, and its
    /// recipient NULL (the database's own `ON DELETE SET NULL`). In memory
    /// the recipient is nil. Paired, same body: a `queued` row to R IS
    /// rewritten to `recipientDeleted`.
    ///
    /// Production edits that make this fail: drop the `writable` filter in
    /// `noteRecipientRemoved`; stop the decoder setting
    /// `unrecognisedRawState`.
    @Test func removingARecipientNeverRewritesAnUnrecognisedState() async throws {
        let world = try makeWorld()
        let now = Date()
        let strange = PeerMessageID()
        let normal = PeerMessageID()
        let seed = try await SQLite3CLI.run(world.url.path, insertSQL(world, id: strange, state: "banana", createdAt: now.addingTimeInterval(-86_400))
            + insertSQL(world, id: normal, state: "queued", createdAt: now.addingTimeInterval(-60)))
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        let center = MessageCenter(store: world.store, isReadOnly: false)
        center.load(now: now)
        try #require(center.record(strange)?.state == .unconfirmed, "premise: the unknown state loads as unconfirmed")
        #expect(center.record(strange)?.unrecognisedRawState == "banana")
        #expect(center.record(normal)?.unrecognisedRawState == nil)

        center.noteRecipientRemoved(world.recipient)
        try world.panes.removePane(id: world.recipient)
        #expect(center.record(strange)?.recipientPaneID == nil, "memory mirrors ON DELETE SET NULL")
        #expect(try await query(world, "SELECT state || '|' || IFNULL(terminalAt, 'NULL') || '|' || IFNULL(recipientPaneId, 'NULL') FROM peerMessage WHERE id = '\(F.lower(strange))';")
            == "banana|NULL|NULL")
        #expect(try await query(world, "SELECT state || '|' || IFNULL(recipientPaneId, 'NULL') FROM peerMessage WHERE id = '\(F.lower(normal))';")
            == "recipientDeleted|NULL")
    }

    /// **SP-32, finding 3a.** Raw `banana` rows created 8 days and 1 day
    /// ago, both with NULL `terminalAt`: `load(now:)` purges the 8-day row
    /// (7-day retention measured from `createdAt`); the 1-day row survives
    /// that load AND a second one, still `banana`. Paired control, same
    /// body: an 8-day-old recognised terminal row (`delivered`, stamped 8
    /// days ago) is purged by the same load, so retention ran at all.
    ///
    /// Production edit that makes this fail: restore the decoder's `Date()`
    /// synthesis for a NULL `terminalAt` (the 8-day row is then "newest"
    /// on every decode and never ages out).
    @Test func anUnrecognisedStateAgesOutFromCreatedAt() async throws {
        let world = try makeWorld()
        let now = Date()
        let day: TimeInterval = 86_400
        let old = PeerMessageID()
        let young = PeerMessageID()
        let control = PeerMessageID()
        let seed = try await SQLite3CLI.run(world.url.path, insertSQL(world, id: old, state: "banana", createdAt: now.addingTimeInterval(-8 * day))
            + insertSQL(world, id: young, state: "banana", createdAt: now.addingTimeInterval(-day))
            + insertSQL(world, id: control, state: "delivered", createdAt: now.addingTimeInterval(-8 * day), terminalAt: now.addingTimeInterval(-8 * day)))
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        try #require(try await query(world, "SELECT COUNT(*) FROM peerMessage;") == "3", "premise: three rows seeded")

        MessageCenter(store: world.store, isReadOnly: false).load(now: now)
        #expect(try await query(world, "SELECT COUNT(*) FROM peerMessage WHERE id = '\(F.lower(control))';") == "0", "control: retention ran")
        #expect(try await query(world, "SELECT COUNT(*) FROM peerMessage WHERE id = '\(F.lower(old))';") == "0")

        let second = MessageCenter(store: world.store, isReadOnly: false)
        second.load(now: Date())
        #expect(second.record(young)?.state == .unconfirmed)
        #expect(try await query(world, "SELECT state FROM peerMessage WHERE id = '\(F.lower(young))';") == "banana")
    }

    // MARK: - Falsifier round 2: the overdue boundary

    /// **Falsifier round 2, `waitingCounts`' overdue cut.** A queued message
    /// whose age is EXACTLY `PeerMessageLimits.queuedExpiry` (604,800 s,
    /// written here independently as `F.sevenDays`) still counts; at
    /// expiry + 1 s it does not. Premise: the limit is the plan's 7 days.
    ///
    /// `waitingCounts` read its own `Date()`, so the exact age was not
    /// constructible; it now takes `at now:` (defaulted to `Date()` for
    /// every production caller).
    ///
    /// Production edit that makes this fail: `<=` to `<` in the overdue
    /// comparison.
    @Test func aMessageExactlyAtExpiryStillCounts() throws {
        try #require(PeerMessageLimits.queuedExpiry == F.sevenDays, "premise: queued expiry is 604,800 s")
        let center = MessageCenter(store: InMemoryPeerMessageStore(), isReadOnly: false)
        center.load(now: F.t0)
        let directory = FakePeerDirectory()
        let a = F.endpoint(name: "a")
        let b = F.endpoint(name: "b")
        directory.add(a)
        directory.add(b)
        let sent = center.send(from: a, toPaneID: b.paneID, body: "boundary", inReplyTo: nil, directory: directory, at: F.t0)
        try #require(sent.status == "queued", "fixture premise: the send queued")

        #expect(center.waitingCounts(for: [b.paneID], at: F.t0.addingTimeInterval(F.sevenDays)) == [b.paneID: 1])
        #expect(center.waitingCounts(for: [b.paneID], at: F.t0.addingTimeInterval(F.sevenDays + 1)).isEmpty)
    }
}
