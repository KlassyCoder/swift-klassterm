import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: migration `v13_peer_message` and
/// `GRDBPeerMessageStore`. Rows S2 (a genuine v11 database upgrades with
/// every row intact), S8 and M8's database backstop (`SET NULL` on both
/// message pane columns, `CASCADE` on the per-pane setting), S11 (the
/// schema CHECK is looser than the Swift cap, never tighter), the store's
/// round trip with lowercase TEXT ids (the GRDB UUID gotcha), and
/// `deleteTerminal`'s terminal-only purge.
///
/// Expected SQL values are copied from the plan's section 8 DDL, never
/// derived from the migration. Raw SQL runs through `SQLite3CLI` (off the
/// main thread); pane deletion goes through `GRDBWorkstreamStore`, whose
/// connection enforces foreign keys the way production's does.
@MainActor
@Suite("v12 peer message schema and store (Slice A)")
struct PeerMessageMigrationTests {
    private typealias F = PeerMessagingFixtures
    private let t0 = PeerMessagingFixtures.t0

    private func makeDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-peer-message-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    private func query(_ path: String, _ sql: String) async throws -> String {
        try await SQLite3CLI.run(path, sql).stdout
    }

    /// A migrated database with one workstream and two panes, created
    /// through the production workstream store.
    private func openWithTwoPanes() throws -> (database: FlightdeckDatabase, url: URL, sender: PaneID, recipient: PaneID) {
        let url = try makeDatabaseURL()
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreams.createWorkstream(name: "Alpha")
        let sender = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/peer-sender", displayName: "Alice", ordinal: 0)
        let recipient = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/peer-recipient", displayName: "Bert", ordinal: 1)
        _ = try workstreams.insertPane(sender)
        _ = try workstreams.insertPane(recipient)
        return (database, url, sender.id, recipient.id)
    }

    // MARK: - S2

    /// **Row S2.** A genuine v11 database with a workstream and two panes
    /// (one Codex, one API chat) reaches an explicit `v13_peer_message`
    /// checkpoint with the exact historical column order and two indexes,
    /// then production open upgrades to v16 with the exact appended columns
    /// and four indexes. Both migrations are recorded once, and every
    /// pre-existing row reads back unchanged at both checkpoints.
    ///
    /// Production edit that makes this fail: omit or rename a migration;
    /// drop, rename or reorder an old column or index; omit a v16 column
    /// or index; change literal preserved data; edit the v11 migration instead.
    @Test func aV11DatabaseUpgradesToV12() async throws {
        let url = try makeDatabaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v11_api_chat")
        let workstream = UUID().uuidString.lowercased()
        let codexPane = UUID().uuidString.lowercased()
        let chatPane = UUID().uuidString.lowercased()
        let seed = try await SQLite3CLI.run(url.path, """
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt) VALUES ('\(workstream)', 'Alpha', 0, 0, '2026-01-01 00:00:00.000');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle, kind)
              VALUES ('\(codexPane)', '\(workstream)', NULL, '/tmp/v11 codex', 'V11 Codex', NULL, 0, '2026-01-01 00:00:00.000', 'codex', 'kept title', 'terminal');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle, kind)
              VALUES ('\(chatPane)', '\(workstream)', NULL, '/tmp/v11 chat', 'V11 Chat', NULL, 1, '2026-01-01 00:00:00.000', 'claude', NULL, 'apiChat');
            """)
        try #require(seed.status == 0, "fixture premise: v11 rows were not seeded: \(seed.stderr)")
        try #require(try await query(url.path, "SELECT count(*) FROM sqlite_master WHERE name = 'peerMessage';") == "0", "fixture premise: v11 has no peerMessage table")

        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v13_peer_message")
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v13_peer_message';") == "1")
        #expect(try await query(url.path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('peerMessage') ORDER BY cid);")
            == "seq,id,senderPaneId,senderName,senderWorkstreamName,recipientPaneId,recipientName,body,hop,inReplyTo,state,refusal,createdAt,offeredAt,offeredVia,toolUseID,terminalAt")
        #expect(try await query(url.path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('panePeerMessaging') ORDER BY cid);")
            == "paneId,autoDeliverWhenIdle")
        #expect(try await query(url.path, "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'peerMessage' AND name LIKE 'idx_%' ORDER BY name;")
            == "idx_peerMessage_recipient\nidx_peerMessage_sender")
        #expect(try await query(url.path, "SELECT id || '|' || displayName || '|' || cli || '|' || kind || '|' || IFNULL(sessionTitle, 'NULL') FROM pane ORDER BY ordinal;")
            == "\(codexPane)|V11 Codex|codex|terminal|kept title\n\(chatPane)|V11 Chat|claude|apiChat|NULL")
        #expect(try await query(url.path, "SELECT id || '|' || name FROM workstream;") == "\(workstream)|Alpha")

        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(database.openWarning == nil)
        #expect(!database.isReadOnly)
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v13_peer_message';") == "1")
        #expect(try await query(url.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v16_session_prompt_schedule';") == "1")
        #expect(try await query(url.path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('peerMessage') ORDER BY cid);")
            == "seq,id,senderPaneId,senderName,senderWorkstreamName,recipientPaneId,recipientName,body,hop,inReplyTo,state,refusal,createdAt,offeredAt,offeredVia,toolUseID,terminalAt,origin,scheduleId,scheduleRevision,occurrenceIndex,expiresAt")
        #expect(try await query(url.path, "SELECT group_concat(name, ',') FROM (SELECT name FROM pragma_table_info('panePeerMessaging') ORDER BY cid);")
            == "paneId,autoDeliverWhenIdle")
        #expect(try await query(url.path, "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'peerMessage' AND name LIKE 'idx_%' ORDER BY name;")
            == "idx_peerMessage_recipient\nidx_peerMessage_scheduleOccurrence\nidx_peerMessage_scheduleOutstanding\nidx_peerMessage_sender")
        #expect(try await query(url.path, "SELECT id || '|' || displayName || '|' || cli || '|' || kind || '|' || IFNULL(sessionTitle, 'NULL') FROM pane ORDER BY ordinal;")
            == "\(codexPane)|V11 Codex|codex|terminal|kept title\n\(chatPane)|V11 Chat|claude|apiChat|NULL")
        #expect(try await query(url.path, "SELECT id || '|' || name FROM workstream;") == "\(workstream)|Alpha")
    }

    /// The declared foreign keys: both message pane columns point at
    /// `pane.id` with `SET NULL` (a deleted pane leaves the row and its
    /// snapshots), and the per-pane setting cascades. The toggle defaults
    /// to 0 (SP-17's column half).
    ///
    /// Production edit that makes this fail: `CASCADE` on a message column
    /// (the log loses rows); `SET NULL` on the setting; default 1.
    @Test func theForeignKeysAndDefaultsAreThePlannedOnes() async throws {
        let (_, url, _, recipient) = try openWithTwoPanes()
        #expect(try await query(url.path, "SELECT \"table\" || ':' || \"from\" || ':' || \"to\" || ':' || on_delete FROM pragma_foreign_key_list('peerMessage') ORDER BY \"from\";")
            == "pane:recipientPaneId:id:SET NULL\npane:senderPaneId:id:SET NULL")
        #expect(try await query(url.path, "SELECT \"table\" || ':' || \"from\" || ':' || \"to\" || ':' || on_delete FROM pragma_foreign_key_list('panePeerMessaging');")
            == "pane:paneId:id:CASCADE")
        let insert = try await SQLite3CLI.run(url.path, "INSERT INTO panePeerMessaging (paneId) VALUES ('\(F.lower(recipient))');")
        try #require(insert.status == 0, "fixture premise: \(insert.stderr)")
        #expect(try await query(url.path, "SELECT autoDeliverWhenIdle FROM panePeerMessaging;") == "0")
    }

    // MARK: - S8, M8's backstop

    /// **Rows S8 and M8's database backstop.** Deleting the recipient pane
    /// through the production store nulls `recipientPaneId` on its message
    /// (the row and its snapshot survive) and removes its
    /// `panePeerMessaging` row; the sender column is untouched.
    ///
    /// Production edit that makes this fail: `ON DELETE CASCADE` on the
    /// message, or no foreign key at all.
    @Test func deletingAPaneNullsItsMessagesAndCascadesItsSetting() async throws {
        let (database, url, sender, recipient) = try openWithTwoPanes()
        let seed = try await SQLite3CLI.run(url.path, """
            INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
              VALUES ('\(UUID().uuidString.lowercased())', '\(F.lower(sender))', 'Alice', 'Alpha', '\(F.lower(recipient))', 'Bert', 'hello', 1, 'queued', '2026-09-21 00:00:00.000');
            INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES ('\(F.lower(recipient))', 1);
            """)
        try #require(seed.status == 0, "fixture premise: \(seed.stderr)")
        try GRDBWorkstreamStore(queue: database.queue).removePane(id: recipient)
        #expect(try await query(url.path, "SELECT IFNULL(senderPaneId, 'NULL') || '|' || IFNULL(recipientPaneId, 'NULL') || '|' || recipientName FROM peerMessage;")
            == "\(F.lower(sender))|NULL|Bert")
        #expect(try await query(url.path, "SELECT count(*) FROM panePeerMessaging;") == "0")
    }

    // MARK: - S11

    /// **Row S11.** SQLite's `length()` counts code points, Swift's cap
    /// counts UTF-16 units, so the CHECK is only a backstop: 4,000 U+1F600
    /// (4,000 code points, 8,000 units) passes it, 4,001 ASCII fails it, and
    /// `hop = 0` fails `hop >= 1`. Paired: 4,000 ASCII passes.
    ///
    /// Production edit that makes this fail: `length(body) <= 2000` (tighter
    /// than Swift's 4,000 units for ASCII) or no CHECK at all.
    @Test func theSchemaCheckIsLooserThanTheSwiftCap() async throws {
        let (_, url, _, _) = try openWithTwoPanes()
        func insert(body: String, hop: Int) async throws -> Int32 {
            try await SQLite3CLI.run(url.path, """
                INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
                  VALUES ('\(UUID().uuidString.lowercased())', NULL, 's', 'w', NULL, 'r', \(body), \(hop), 'refused', '2026-09-21 00:00:00.000');
                """).status
        }
        #expect(try await insert(body: "replace(hex(zeroblob(4000)), '00', '\u{1F600}')", hop: 1) == 0, "4,000 code points pass")
        #expect(try await insert(body: "replace(hex(zeroblob(4000)), '00', 'a')", hop: 1) == 0, "4,000 ASCII pass")
        #expect(try await insert(body: "replace(hex(zeroblob(4001)), '00', 'a')", hop: 1) != 0, "4,001 code points fail")
        #expect(try await insert(body: "'x'", hop: 0) != 0, "hop 0 fails")
        #expect(try await query(url.path, "SELECT max(length(body)) FROM peerMessage;") == "4000")
    }

    // MARK: - GRDBPeerMessageStore

    /// **Rate limiting R10, green by design.** A fresh app restores a
    /// queued hop-5 record and both historical refusal kinds unchanged.
    /// Its sender bucket starts with six permits, although the previous
    /// center exhausted that same pane's allowance. Loading never retries
    /// a refused row or fires the queued callback for an existing row.
    ///
    /// Production edit that makes this fail: cap stored hop at 4, discard
    /// the legacy refusal decoder, requeue refusals on load, replay
    /// onQueued during load, or persist/reconstruct the spent rate bucket.
    @Test func restartPreservesLegacyRefusalsAndHighHopWhileResettingTheAppBucket() throws {
        let (database, url, sender, recipient) = try openWithTwoPanes()
        let store = GRDBPeerMessageStore(queue: database.queue)
        let legacyHop = try store.insert(F.record(from: sender, to: recipient, body: "historical hop refusal", hop: 5, state: .refused, refusal: .hopLimit, createdAt: t0, terminalAt: t0))
        let legacyRate = try store.insert(F.record(from: sender, to: recipient, body: "historical rate refusal", state: .refused, refusal: .senderRateLimit, createdAt: t0, terminalAt: t0))
        let highHop = try store.insert(F.record(from: sender, to: recipient, body: "queued beyond the former cap", hop: 5, inReplyTo: legacyHop.id, createdAt: t0))
        try #require(try store.loadAll() == [legacyHop, legacyRate, highHop], "fixture premise: FK-valid records round-trip before restart")

        let directory = FakePeerDirectory()
        let alice = F.endpoint(sender, name: "Alice")
        let bert = F.endpoint(recipient, name: "Bert")
        directory.add(alice)
        directory.add(bert)
        let previous = MessageCenter(store: store, isReadOnly: false)
        previous.load(now: t0)
        for index in 0..<6 {
            let sent = previous.send(from: alice, toPaneID: recipient, body: "before restart \(index)", inReplyTo: nil, directory: directory, at: t0)
            try #require(sent.status == "queued", "fixture premise: the previous app consumed all six permits")
        }
        let spent = previous.send(from: alice, toPaneID: recipient, body: "previous seventh", inReplyTo: nil, directory: directory, at: t0)
        try #require(spent.refusal == .senderRateLimit, "fixture premise: the same pane exhausted its old app bucket")
        let spentID = try #require(spent.messageID)
        let beforeRestart = try store.loadAll()
        let spentRow = try #require(beforeRestart.first { $0.id == spentID })

        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let restoredStore = GRDBPeerMessageStore(queue: reopened.queue)
        let restored = MessageCenter(store: restoredStore, isReadOnly: reopened.isReadOnly)
        var queuedCallbacks: [PaneID] = []
        restored.onQueued = { queuedCallbacks.append($0) }
        restored.load(now: t0)
        #expect(try restoredStore.loadAll() == beforeRestart)
        #expect(restored.record(legacyHop.id) == legacyHop)
        #expect(restored.record(legacyRate.id) == legacyRate)
        #expect(restored.record(highHop.id) == highHop)
        #expect(restored.record(spentID) == spentRow)
        #expect(queuedCallbacks.isEmpty, "restoring rows does not enqueue them again")
        // One seeded queued row + six admitted before restart; refusals
        // contribute zero, so seven are actually waiting.
        #expect(restored.waitingCounts(for: [recipient], at: t0) == [recipient: 7])

        for index in 0..<6 {
            let sent = restored.send(from: alice, toPaneID: recipient, body: "after restart \(index)", inReplyTo: nil, directory: directory, at: t0)
            #expect(sent.status == "queued", "a fresh app restores six permits for the same pane")
            let id = try #require(sent.messageID)
            #expect(restored.record(id)?.state == .queued)
            #expect(id != spentID)
        }
        #expect(queuedCallbacks == Array(repeating: recipient, count: 6), "new explicit sends, unlike load, fire the callback")
        let seventh = restored.send(from: alice, toPaneID: recipient, body: "fresh seventh", inReplyTo: nil, directory: directory, at: t0)
        #expect(seventh.status == "refused")
        #expect(seventh.refusal == .senderRateLimit)
        #expect(restored.record(legacyHop.id) == legacyHop)
        #expect(restored.record(legacyRate.id) == legacyRate)
        #expect(restored.record(spentID) == spentRow)
        #expect(restored.waitingCounts(for: [recipient], at: t0) == [recipient: 13])
    }

    /// Insert assigns increasing `seq`s; `loadAll` returns exactly the
    /// inserted records (every field, whole-second dates) in `seq` order;
    /// every id column holds lowercase TEXT.
    ///
    /// Production edit that makes this fail: GRDB's default UUID encoding
    /// (a 16-byte BLOB, matching no foreign key); `PeerMessageID` encoded
    /// as a nested JSON object; `loadAll` unordered.
    @Test func theStoreRoundTripsRecordsWithLowercaseTextIDs() async throws {
        let (database, url, sender, recipient) = try openWithTwoPanes()
        let store = GRDBPeerMessageStore(queue: database.queue)
        let first = try store.insert(F.record(from: sender, senderName: "Alice", senderWorkstreamName: "Alpha", to: recipient, recipientName: "Bert", body: "one", hop: 1, createdAt: t0))
        let second = try store.insert(F.record(from: sender, senderName: "Alice", senderWorkstreamName: "Alpha", to: recipient, recipientName: "Bert", body: "two", hop: 2, inReplyTo: first.id, state: .offered, createdAt: t0.addingTimeInterval(1), offeredAt: t0.addingTimeInterval(2), offeredVia: .tool, toolUseID: "toolu_1"))
        let refused = try store.insert(F.record(from: sender, to: nil, recipientName: "", body: "(not stored: invalid characters)", hop: 1, state: .refused, refusal: .invalidCharacters, createdAt: t0.addingTimeInterval(3), terminalAt: t0.addingTimeInterval(3)))
        let firstSeq = try #require(first.seq, "insert assigns a seq")
        let secondSeq = try #require(second.seq, "insert assigns a seq")
        let refusedSeq = try #require(refused.seq, "insert assigns a seq")
        #expect(firstSeq < secondSeq)
        #expect(secondSeq < refusedSeq)
        #expect(try store.loadAll() == [first, second, refused])
        #expect(try await query(url.path, "SELECT id || '|' || senderPaneId || '|' || recipientPaneId || '|' || typeof(id) FROM peerMessage ORDER BY seq LIMIT 1;")
            == "\(F.lower(first.id))|\(F.lower(sender))|\(F.lower(recipient))|text")
        #expect(try await query(url.path, "SELECT inReplyTo FROM peerMessage WHERE seq = \(secondSeq);") == F.lower(first.id))
    }

    /// `update` writes every changed field of several records.
    ///
    /// Production edit that makes this fail: update only the first record;
    /// update `state` but not the timestamps.
    @Test func theStoreUpdatesSeveralRecords() throws {
        let (database, _, sender, recipient) = try openWithTwoPanes()
        let store = GRDBPeerMessageStore(queue: database.queue)
        var first = try store.insert(F.record(from: sender, to: recipient, body: "one", createdAt: t0))
        var second = try store.insert(F.record(from: sender, to: recipient, body: "two", state: .offered, createdAt: t0, offeredAt: t0, offeredVia: .tool))
        first.state = .offered
        first.offeredAt = t0.addingTimeInterval(5)
        first.offeredVia = .tool
        first.toolUseID = "exec-3"
        second.state = .unconfirmed
        second.terminalAt = t0.addingTimeInterval(6)
        try store.update([first, second])
        #expect(try store.loadAll() == [first, second])
    }

    /// `deleteTerminal` deletes terminal rows older than the cutoff and
    /// terminal rows beyond the newest `keepingNewest`, oldest first, and
    /// never a `queued` or `offered` row however old; it returns the count.
    ///
    /// Production edit that makes this fail: `WHERE createdAt < ?`; a
    /// `state NOT IN ('queued')` filter that forgets `offered`.
    @Test func theStoreDeletesOnlyTerminalRows() throws {
        let (database, _, _, _) = try openWithTwoPanes()
        let store = GRDBPeerMessageStore(queue: database.queue)
        let old = t0.addingTimeInterval(-10 * 86_400)
        let oldTerminal = try (0..<3).map { index in
            try store.insert(F.record(from: nil, to: nil, state: .delivered, createdAt: old, terminalAt: old.addingTimeInterval(Double(index))))
        }
        let oldQueued = try store.insert(F.record(from: nil, to: nil, createdAt: old))
        let oldOffered = try store.insert(F.record(from: nil, to: nil, state: .offered, createdAt: old, offeredAt: old, offeredVia: .hook))
        let recent = try (0..<3).map { index in
            try store.insert(F.record(from: nil, to: nil, state: .expired, createdAt: t0, terminalAt: t0.addingTimeInterval(Double(index))))
        }

        let cutoff = t0.addingTimeInterval(-F.sevenDays)
        #expect(try store.deleteTerminal(olderThan: cutoff, keepingNewest: 2_000) == 3)
        #expect(Set(try store.loadAll().map(\.id)) == Set([oldQueued.id, oldOffered.id] + recent.map(\.id)))
        #expect(oldTerminal.count == 3)

        #expect(try store.deleteTerminal(olderThan: cutoff, keepingNewest: 1) == 2)
        let newest = try #require(recent.last)
        #expect(Set(try store.loadAll().map(\.id)) == [oldQueued.id, oldOffered.id, newest.id])
    }
}
