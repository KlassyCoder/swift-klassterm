import Foundation
import GRDB
import os

/// Persistence for `peerMessage` and `panePeerMessaging` (migration
/// `v13_peer_message`). Every multi-row transition is one transaction. No
/// `FileManager` delete call: retention purges are SQL `DELETE`.
///
/// `import GRDB` is deliberately confined to this file and
/// `FlightdeckSchema.swift` (plan section 9's closing note) - nothing under
/// `Flightdeck/Messaging/` needs to know this is a SQL-backed store.
@MainActor
protocol PeerMessageStore: AnyObject {
    func loadAll() throws -> [PeerMessageRecord]
    /// Returns the record with its assigned `seq`.
    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord
    /// One transaction, including removal of an exact bound weekly consent
    /// when its message receives durable delivery confirmation.
    func update(_ records: [PeerMessageRecord]) throws
    /// Deletes terminal rows whose `terminalAt` is before `cutoff`, and any
    /// terminal rows beyond the newest `keepingNewest`, oldest first. Never
    /// a non-terminal row. Returns how many were deleted.
    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int
    /// Every pane's explicit auto-deliver choice (`panePeerMessaging` rows,
    /// 0 and 1 both). A pane absent here follows the global default.
    func loadAutoDeliverOverrides() throws -> [PaneID: Bool]
    /// Stores a pane's explicit choice; `nil` deletes its row so the pane
    /// follows the global default again.
    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws
    /// The global default (`appState.autoDeliverWhenIdleDefault`).
    func loadAutoDeliverDefault() throws -> Bool
    func setAutoDeliverDefault(_ enabled: Bool) throws
    func loadPromptSchedules() throws -> [PromptScheduleRecord]
    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation
    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord]
    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation
}

/// Dedicated, host-safe failure for the weekly store's test-first checkpoint.
nonisolated struct WeeklyUsagePromptStubNotImplemented: Error {}

/// Manual `DatabaseValueConvertible` conformance - see `PaneID.swift`'s own
/// conformance for the full reasoning (Swift's synthesized `Codable` for a
/// one-property struct encodes a nested keyed container, which GRDB's record
/// encoder would otherwise silently turn into a JSON-string column instead
/// of a bare UUID string). Encodes/decodes as a lowercase UUID string,
/// matching `peerMessage.id`/`inReplyTo`'s TEXT columns and every other id's
/// `databaseUUIDEncodingStrategy(for:) -> .lowercaseString`. Lives here
/// (not `Messaging/PeerMessage.swift`) so `import GRDB` stays out of that
/// file.
nonisolated extension PeerMessageID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> PeerMessageID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return PeerMessageID(rawValue: uuid)
    }
}

nonisolated extension PromptScheduleID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue { rawValue.uuidString.lowercased().databaseValue }
    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> PromptScheduleID? {
        UUID.fromDatabaseValue(dbValue).map { PromptScheduleID(rawValue: $0) }
    }
}

/// Thrown by `GRDBPeerMessageStore.update` when a record names a `seq` this
/// table does not have - F1's defensiveness (`WindowStore.swift`'s identical
/// reasoning): a write that would silently match zero rows becomes a real
/// thrown error.
enum PeerMessageStoreError: Error, Equatable {
    case recordNotFound(Int64)
    case missingSeq
    /// `setAutoDeliverDefault` matched no `appState` row.
    case appStateRowMissing
}

/// Amendment 3 (A3-3): a record's age anchor for retention. A row carrying
/// an unrecognised state (`unrecognisedRawState != nil`) ages from its
/// `createdAt` when it has no `terminalAt` of its own (it was never
/// actually transitioned to terminal by THIS build's own write paths, so
/// there is no terminal moment to read) - every other row keeps today's
/// `terminalAt ?? .distantPast`.
private func ageAnchor(for record: PeerMessageRecord) -> Date {
    if record.unrecognisedRawState != nil {
        return record.terminalAt ?? record.createdAt
    }
    return record.terminalAt ?? .distantPast
}

/// Shared by both conformers: which terminal rows a `deleteTerminal(olderThan:
/// keepingNewest:)` call removes, computed purely over an in-memory snapshot
/// so the two stores can never disagree about the algorithm. Age first (any
/// terminal row whose age anchor is before `cutoff`), then, among what
/// remains, the oldest excess over `keepingNewest` (ties broken by `seq`,
/// oldest first) - never a non-terminal row either way.
private func peerMessageIDsToDelete(among records: [PeerMessageRecord], olderThan cutoff: Date, keepingNewest: Int) -> Set<PeerMessageID> {
    let terminal = records.filter { $0.state.isTerminal }
    var toDelete = Set(terminal.filter { ageAnchor(for: $0) < cutoff }.map(\.id))
    let remaining = terminal.filter { !toDelete.contains($0.id) }
    guard remaining.count > keepingNewest else { return toDelete }
    let oldestFirst = remaining.sorted { lhs, rhs in
        let lhsAt = ageAnchor(for: lhs)
        let rhsAt = ageAnchor(for: rhs)
        if lhsAt != rhsAt { return lhsAt < rhsAt }
        return (lhs.seq ?? 0) < (rhs.seq ?? 0)
    }
    for record in oldestFirst.prefix(remaining.count - keepingNewest) {
        toDelete.insert(record.id)
    }
    return toDelete
}

/// The GRDB conformer, wrapping a `DatabaseQueue` already opened and
/// migrated by `FlightdeckDatabase.open(...)`. Raw SQL throughout (like
/// `GRDBWindowStore`'s two extra `workstream` columns): `peerMessage`'s
/// primary key is the `AUTOINCREMENT`ed `seq`, which a `PersistableRecord`
/// insert has no matching concept for, and every id column decodes through
/// the throwing `row.decode(_:forColumn:)`, never the trapping `row[...]`
/// subscript.
@MainActor
final class GRDBPeerMessageStore: PeerMessageStore {
    let queue: DatabaseQueue

    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] {
        try queue.read { db in try Self.weeklyTriggers(in: db) }
    }

    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
        try queue.write { db in
            let triggers: [WeeklyUsagePromptRecord]
            switch command {
            case let .save(pane, _, _), let .remove(pane, _), let .expire(pane):
                triggers = try Self.weeklyTriggers(in: db, whereSQL: " WHERE paneId = ?", arguments: [pane])
            case let .observe(version, _, _):
                triggers = try Self.weeklyTriggers(in: db, whereSQL: " WHERE id = ?", arguments: [version.scheduleID])
                guard triggers.first?.revision == version.revision else { throw WeeklyUsagePromptError.staleRevision }
            }
            let paneID: PaneID?
            switch command {
            case let .save(pane, _, _), let .remove(pane, _), let .expire(pane): paneID = pane
            case .observe: paneID = triggers.first?.paneID
            }
            let owner = try Row.fetchOne(db, sql: "SELECT kind, cli, displayName FROM pane WHERE id = ?", arguments: [paneID])
            switch command {
            case .save, .observe:
                guard let owner else { throw WeeklyUsagePromptError.paneGone }
                let kind = try owner.decode(String.self, forColumn: "kind")
                let rawCLI = try owner.decode(String.self, forColumn: "cli")
                guard kind == "terminal", rawCLI == "claude" || rawCLI == "codex" else { throw WeeklyUsagePromptError.unsupportedPane }
                let source: UsageSourceKey?
                if case let .save(_, _, definition) = command { source = definition.source }
                else { source = triggers.first?.definition.source }
                switch source {
                case .claude?: guard rawCLI == "claude" else { throw WeeklyUsagePromptError.unsupportedPane }
                case .codex?: guard rawCLI == "codex" else { throw WeeklyUsagePromptError.unsupportedPane }
                case nil: throw WeeklyUsagePromptError.sourceUnknown
                }
            case .remove, .expire: break
            }
            let pending = try Row.fetchAll(db, sql: "\(Self.selectSQL) WHERE recipientPaneId = ? AND state IN ('queued', 'offered') ORDER BY seq", arguments: [paneID]).map(Self.record(from:))
            let name = try owner?.decode(String.self, forColumn: "displayName") ?? ""
            let result = try weeklyUsagePromptMutation(command, triggers: triggers, messages: pending, at: now, recipientName: name)
            for record in result.changedMessages { try Self.updateState(record, in: db) }
            if case .remove = command {
                try db.execute(sql: "DELETE FROM paneUsagePromptTrigger WHERE paneId = ?", arguments: [paneID])
            } else if let record = result.record {
                // Persist the candidate fire/binding before insertion, in this
                // same transaction. Any insert failure rolls both back.
                try Self.persistWeekly(record, in: db)
            }
            var inserted: PeerMessageRecord?
            if let message = result.insertedMessage {
                let candidate = try Self.insert(message, in: db)
                // The legacy peer codec rounds dates to milliseconds. Publish
                // the exact durable row without changing that shared codec.
                guard let row = try Row.fetchOne(db, sql: "\(Self.selectSQL) WHERE id = ? AND seq = ?", arguments: [candidate.id, candidate.seq]) else {
                    throw PeerMessageStoreError.recordNotFound(candidate.seq ?? -1)
                }
                inserted = try Self.record(from: row)
            }
            let removed = inserted != nil || !result.changedMessages.isEmpty ? try Self.prune(in: db, at: now) : []
            return WeeklyUsagePromptMutation(record: result.record, changedMessages: result.changedMessages, insertedMessage: inserted, removedTerminalIDs: removed)
        }
    }

    init(queue: DatabaseQueue) {
        self.queue = queue
    }

    func loadPromptSchedules() throws -> [PromptScheduleRecord] {
        try queue.read { db in try Self.schedules(in: db) }
    }

    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
        try queue.write { db in
            let schedules: [PromptScheduleRecord]
            switch command {
            case let .save(pane, _, _), let .cancel(pane, _), let .expire(pane):
                schedules = try Self.schedules(in: db, whereSQL: " WHERE paneId = ?", arguments: [pane])
            case let .admit(version):
                schedules = try Self.schedules(in: db, whereSQL: " WHERE id = ?", arguments: [version.scheduleID])
                guard schedules.first?.revision == version.revision else { throw PromptScheduleError.staleRevision }
            }
            let paneID: PaneID?
            switch command {
            case let .save(id, _, _), let .cancel(id, _), let .expire(id): paneID = id
            case let .admit(version): paneID = schedules.first { $0.id == version.scheduleID }?.paneID
            }
            let owner = try Row.fetchOne(db, sql: "SELECT kind, cli, displayName FROM pane WHERE id = ?", arguments: [paneID])
            switch command {
            case .save, .admit:
                guard let owner else { throw PromptScheduleError.paneGone }
                let kind = try owner.decode(String.self, forColumn: "kind")
                let rawCLI = try owner.decode(String.self, forColumn: "cli")
                guard kind == "terminal", rawCLI == "claude" || rawCLI == "codex" else { throw PromptScheduleError.unsupportedPane }
            case .cancel, .expire: break
            }
            // Only the recipient's pending rows and this schedule's queued rows
            // are needed. Terminal bodies never enter the admission snapshot.
            let pending = try Row.fetchAll(db, sql: "\(Self.selectSQL) WHERE recipientPaneId = ? AND state IN ('queued', 'offered') ORDER BY seq", arguments: [paneID]).map(Self.record(from:))
            let recipientName = try owner?.decode(String.self, forColumn: "displayName") ?? ""
            let result = try promptScheduleMutation(command, schedules: schedules, messages: pending, at: now, recipientName: recipientName)
            for record in result.changedMessages { try Self.updateState(record, in: db) }
            switch command {
            case .save:
                if let schedule = result.schedule { try Self.persist(schedule, in: db) }
            case .admit:
                if result.insertedMessage != nil, let schedule = result.schedule { try Self.persist(schedule, in: db) }
            case .cancel:
                try db.execute(sql: "DELETE FROM panePromptSchedule WHERE paneId = ?", arguments: [paneID])
            case .expire: break
            }
            var inserted: PeerMessageRecord?
            if let record = result.insertedMessage { inserted = try Self.insert(record, in: db) }
            let removed = result.insertedMessage != nil || !result.changedMessages.isEmpty ? try Self.prune(in: db, at: now) : []
            return PromptScheduleMutation(schedule: result.schedule, changedMessages: result.changedMessages, insertedMessage: inserted, removedTerminalIDs: removed)
        }
    }

    private static func weeklyTriggers(in db: Database, whereSQL: String = "", arguments: StatementArguments = StatementArguments()) throws -> [WeeklyUsagePromptRecord] {
        try Row.fetchAll(db, sql: "SELECT * FROM paneUsagePromptTrigger\(whereSQL) ORDER BY paneId", arguments: arguments).map { row in
            let sourceText = try row.decode(String.self, forColumn: "source")
            let source = try JSONDecoder().decode(UsageSourceKey.self, from: Data(sourceText.utf8))
            let removal = try row.decode(Int.self, forColumn: "removeAfterDelivery")
            guard removal == 0 || removal == 1 else { throw WeeklyUsagePromptError.unavailable }
            let definition = WeeklyUsagePromptDefinition(body: try row.decode(String.self, forColumn: "body"), remainingPercent: try row.decode(Int.self, forColumn: "remainingPercent"), removeAfterDelivery: removal == 1, source: source)
            let used = try row.decode(Double?.self, forColumn: "evidenceUsed")
            let observed = try row.decode(Double?.self, forColumn: "evidenceObservedAt").map { try weeklyDate($0) }
            let reset = try row.decode(Double?.self, forColumn: "evidenceResetAt").map { try weeklyDate($0) }
            let provenance = try row.decode(String?.self, forColumn: "evidenceProvenance")
            let after = try row.decode(Double?.self, forColumn: "evidenceAfter").map { try weeklyDate($0) }
            let evidence: WeeklyUsageEvidence?
            if let used, let observed {
                evidence = WeeklyUsageEvidence(source: source, usedPercent: used, resetsAt: reset, observedAt: observed, provenanceID: provenance, after: after)
            } else {
                guard used == nil && observed == nil && reset == nil && provenance == nil && after == nil else { throw WeeklyUsagePromptError.unavailable }
                evidence = nil
            }
            let resetFloor = try row.decode(Double?.self, forColumn: "resetFloor").map { try weeklyDate($0) }
            let rateRefillAt = try weeklyDate(row.decode(Double.self, forColumn: "rateRefillAt"))
            let record = WeeklyUsagePromptRecord(id: try row.decode(PromptScheduleID.self, forColumn: "id"), paneID: try row.decode(PaneID.self, forColumn: "paneId"), revision: try row.decode(Int64.self, forColumn: "revision"), definition: definition, cycle: try row.decode(Int64.self, forColumn: "cycle"), firedCycle: try row.decode(Int64?.self, forColumn: "firedCycle"), lastEvidence: evidence, resetFloor: resetFloor, boundMessageID: try row.decode(PeerMessageID?.self, forColumn: "boundMessageId"), rateTokens: try row.decode(Double.self, forColumn: "rateTokens"), rateRefillAt: rateRefillAt)
            try validateWeeklyRecord(record)
            return record
        }
    }

    // GRDB's numeric Date decoder uses Unix seconds; v17 uses reference-date
    // seconds explicitly so every Double survives the SQLite round trip.
    private static func weeklyDate(_ seconds: Double) throws -> Date {
        let date = Date(timeIntervalSinceReferenceDate: seconds)
        guard seconds.isFinite, PromptSchedulePolicy.validDate(date) else { throw WeeklyUsagePromptError.unavailable }
        return date
    }

    private static func persistWeekly(_ record: WeeklyUsagePromptRecord, in db: Database) throws {
        try validateWeeklyRecord(record)
        let source = String(decoding: try JSONEncoder().encode(record.definition.source), as: UTF8.self)
        let evidence = record.lastEvidence
        let values: [(any DatabaseValueConvertible)?] = [record.id, record.paneID, record.revision, record.definition.body, record.definition.remainingPercent, record.definition.removeAfterDelivery ? 1 : 0, source, record.cycle, record.firedCycle, evidence?.usedPercent, evidence?.resetsAt?.timeIntervalSinceReferenceDate, evidence?.observedAt.timeIntervalSinceReferenceDate, evidence?.provenanceID, evidence?.after?.timeIntervalSinceReferenceDate, record.resetFloor?.timeIntervalSinceReferenceDate, record.boundMessageID, record.rateTokens, record.rateRefillAt.timeIntervalSinceReferenceDate]
        try db.execute(sql: """
            INSERT INTO paneUsagePromptTrigger (id, paneId, revision, body, remainingPercent, removeAfterDelivery, source, cycle, firedCycle, evidenceUsed, evidenceResetAt, evidenceObservedAt, evidenceProvenance, evidenceAfter, resetFloor, boundMessageId, rateTokens, rateRefillAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(paneId) DO UPDATE SET revision = excluded.revision, body = excluded.body,
              remainingPercent = excluded.remainingPercent, removeAfterDelivery = excluded.removeAfterDelivery,
              source = excluded.source, cycle = excluded.cycle, firedCycle = excluded.firedCycle,
              evidenceUsed = excluded.evidenceUsed, evidenceResetAt = excluded.evidenceResetAt,
              evidenceObservedAt = excluded.evidenceObservedAt, evidenceProvenance = excluded.evidenceProvenance,
              evidenceAfter = excluded.evidenceAfter, resetFloor = excluded.resetFloor,
              boundMessageId = excluded.boundMessageId, rateTokens = excluded.rateTokens, rateRefillAt = excluded.rateRefillAt
            """, arguments: StatementArguments(values))
    }

    private static func removeDeliveredWeeklyTrigger(_ record: PeerMessageRecord, in db: Database) throws {
        guard record.origin == .scheduledPrompt, record.state == .delivered || record.state == .deliveredToSubagent else { return }
        // Older v16 databases are used by upgrade fixtures; their interval
        // updates must remain valid before v17 exists.
        guard try db.tableExists("paneUsagePromptTrigger") else { return }
        try db.execute(sql: """
            DELETE FROM paneUsagePromptTrigger WHERE removeAfterDelivery = 1
              AND EXISTS (SELECT 1 FROM peerMessage AS receipt
                WHERE receipt.id = ? AND receipt.seq = ?
                  AND receipt.origin = 'scheduledPrompt'
                  AND receipt.state IN ('delivered', 'deliveredToSubagent')
                  AND receipt.id = paneUsagePromptTrigger.boundMessageId
                  AND receipt.scheduleId = paneUsagePromptTrigger.id
                  AND receipt.scheduleRevision = paneUsagePromptTrigger.revision
                  AND receipt.recipientPaneId = paneUsagePromptTrigger.paneId)
            """, arguments: [record.id, record.seq])
    }

    private static func schedules(in db: Database, whereSQL: String = "", arguments: StatementArguments = StatementArguments()) throws -> [PromptScheduleRecord] {
        try Row.fetchAll(db, sql: "SELECT * FROM panePromptSchedule\(whereSQL) ORDER BY paneId", arguments: arguments).map { row in
            PromptScheduleRecord(id: try row.decode(PromptScheduleID.self, forColumn: "id"), paneID: try row.decode(PaneID.self, forColumn: "paneId"), revision: try row.decode(Int64.self, forColumn: "revision"),
                definition: PromptScheduleDefinition(body: try row.decode(String.self, forColumn: "body"), startAt: try row.decode(Date.self, forColumn: "startAt"), endAt: try row.decode(Date?.self, forColumn: "endAt"), intervalSeconds: try row.decode(Int64.self, forColumn: "intervalSeconds")),
                lastAdmittedOrdinal: try row.decode(Int64?.self, forColumn: "lastAdmittedOrdinal"), rateTokens: try row.decode(Double.self, forColumn: "rateTokens"), rateRefillAt: try row.decode(Date.self, forColumn: "rateRefillAt"))
        }
    }

    private static func persist(_ record: PromptScheduleRecord, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO panePromptSchedule (id, paneId, revision, body, startAt, endAt, intervalSeconds, lastAdmittedOrdinal, rateTokens, rateRefillAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(paneId) DO UPDATE SET revision = excluded.revision, body = excluded.body,
              startAt = excluded.startAt, endAt = excluded.endAt, intervalSeconds = excluded.intervalSeconds,
              lastAdmittedOrdinal = excluded.lastAdmittedOrdinal, rateTokens = excluded.rateTokens, rateRefillAt = excluded.rateRefillAt
            """, arguments: [record.id, record.paneID, record.revision, record.definition.body, record.definition.startAt, record.definition.endAt, record.definition.intervalSeconds, record.lastAdmittedOrdinal, record.rateTokens, record.rateRefillAt])
    }

    private static func updateState(_ record: PeerMessageRecord, in db: Database) throws {
        try db.execute(sql: "UPDATE peerMessage SET state = ?, terminalAt = ? WHERE id = ?", arguments: [record.state.rawValue, record.terminalAt, record.id])
        guard db.changesCount == 1 else { throw PeerMessageStoreError.recordNotFound(record.seq ?? -1) }
        try removeDeliveredWeeklyTrigger(record, in: db)
    }

    private static func prune(in db: Database, at now: Date) throws -> [PeerMessageID] {
        // Read only identifiers and age anchors, never retained prompt bodies.
        let rows = try Row.fetchAll(db, sql: """
            SELECT id FROM peerMessage WHERE state NOT IN ('queued', 'offered') AND (
              COALESCE(terminalAt, CASE WHEN state NOT IN ('delivered', 'deliveredToSubagent', 'unconfirmed', 'refused', 'dismissed', 'expired', 'recipientDeleted') THEN createdAt ELSE '' END) < ?
              OR id IN (SELECT id FROM peerMessage WHERE state NOT IN ('queued', 'offered')
                ORDER BY COALESCE(terminalAt, CASE WHEN state NOT IN ('delivered', 'deliveredToSubagent', 'unconfirmed', 'refused', 'dismissed', 'expired', 'recipientDeleted') THEN createdAt ELSE '' END) DESC, seq DESC LIMIT -1 OFFSET ?))
            ORDER BY seq
            """, arguments: [now.addingTimeInterval(-PeerMessageLimits.terminalRetention), PeerMessageLimits.maxRetainedTerminalRows])
        let ids = try rows.map { try $0.decode(PeerMessageID.self, forColumn: "id") }
        for id in ids { try db.execute(sql: "DELETE FROM peerMessage WHERE id = ?", arguments: [id]) }
        return ids
    }

    private static let selectSQL = """
        SELECT seq, id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
               body, hop, inReplyTo, state, refusal, createdAt, offeredAt, offeredVia, toolUseID, terminalAt,
               origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt
        FROM peerMessage
        """

    func loadAll() throws -> [PeerMessageRecord] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "\(Self.selectSQL) ORDER BY seq").map(Self.record(from:))
        }
    }

    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord {
        try queue.write { db in try Self.insert(record, in: db) }
    }

    private static func insert(_ record: PeerMessageRecord, in db: Database) throws -> PeerMessageRecord {
            try db.execute(
                sql: """
                    INSERT INTO peerMessage
                        (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                         body, hop, inReplyTo, state, refusal, createdAt, offeredAt, offeredVia, toolUseID, terminalAt,
                         origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(Self.values(record) + Self.sourceValues(record))
            )
            var inserted = record
            inserted.seq = db.lastInsertedRowID
            return inserted
    }

    private static func sourceValues(_ record: PeerMessageRecord) -> [(any DatabaseValueConvertible)?] {
        let origin: String
        switch record.origin {
        case .peer: origin = "peer"
        case .scheduledPrompt: origin = "scheduledPrompt"
        case .unrecognised(let raw): origin = raw
        }
        return [origin, record.scheduleID, record.scheduleRevision, record.occurrenceIndex, record.expiresAt]
    }

    func update(_ records: [PeerMessageRecord]) throws {
        try queue.write { db in
            for record in records {
                guard let seq = record.seq else { throw PeerMessageStoreError.missingSeq }
                try db.execute(
                    sql: """
                        UPDATE peerMessage SET
                            senderPaneId = ?, senderName = ?, senderWorkstreamName = ?, recipientPaneId = ?,
                            recipientName = ?, body = ?, hop = ?, inReplyTo = ?, state = ?, refusal = ?,
                            createdAt = ?, offeredAt = ?, offeredVia = ?, toolUseID = ?, terminalAt = ?
                        WHERE seq = ?
                        """,
                    arguments: StatementArguments(Self.values(record, includingID: false) + [seq as (any DatabaseValueConvertible)?])
                )
                guard db.changesCount > 0 else { throw PeerMessageStoreError.recordNotFound(seq) }
                try Self.removeDeliveredWeeklyTrigger(record, in: db)
            }
        }
    }

    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
        try queue.write { db in
            let all = try Row.fetchAll(db, sql: Self.selectSQL).map(Self.record(from:))
            let ids = peerMessageIDsToDelete(among: all, olderThan: cutoff, keepingNewest: keepingNewest)
            guard !ids.isEmpty else { return 0 }
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            try db.execute(sql: "DELETE FROM peerMessage WHERE id IN (\(placeholders))", arguments: StatementArguments(ids.map { $0 as (any DatabaseValueConvertible)? }))
            return ids.count
        }
    }

    func loadAutoDeliverOverrides() throws -> [PaneID: Bool] {
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT paneId, autoDeliverWhenIdle FROM panePeerMessaging")
            var overrides: [PaneID: Bool] = [:]
            for row in rows {
                // `Int64.fromDatabaseValue` never traps on a junk stored
                // value; anything other than integer 1 reads as OFF.
                let value = Int64.fromDatabaseValue(row["autoDeliverWhenIdle"])
                // A row whose key is not a UUID cannot belong to any live
                // pane; skip it so one junk row never disables every pane.
                guard let paneID = PaneID.fromDatabaseValue(row["paneId"]) else {
                    Log.store.error("GRDBPeerMessageStore: skipping a panePeerMessaging row with an undecodable paneId")
                    continue
                }
                overrides[paneID] = (value == 1)
            }
            return overrides
        }
    }

    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws {
        try queue.write { db in
            guard let enabled else {
                try db.execute(sql: "DELETE FROM panePeerMessaging WHERE paneId = ?", arguments: [paneID])
                return
            }
            try db.execute(
                sql: """
                    INSERT INTO panePeerMessaging (paneId, autoDeliverWhenIdle) VALUES (?, ?)
                    ON CONFLICT(paneId) DO UPDATE SET autoDeliverWhenIdle = excluded.autoDeliverWhenIdle
                    """,
                arguments: [paneID, enabled ? 1 : 0]
            )
        }
    }

    func loadAutoDeliverDefault() throws -> Bool {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1") else {
                return false
            }
            return Int64.fromDatabaseValue(row["autoDeliverWhenIdleDefault"]) == 1
        }
    }

    func setAutoDeliverDefault(_ enabled: Bool) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE appState SET autoDeliverWhenIdleDefault = ? WHERE id = 1", arguments: [enabled ? 1 : 0])
            guard db.changesCount == 1 else { throw PeerMessageStoreError.appStateRowMissing }
        }
    }

    private static func values(_ record: PeerMessageRecord, includingID: Bool = true) -> [(any DatabaseValueConvertible)?] {
        var values: [(any DatabaseValueConvertible)?] = []
        if includingID {
            values.append(record.id)
        }
        values.append(record.senderPaneID)
        values.append(record.senderName)
        values.append(record.senderWorkstreamName)
        values.append(record.recipientPaneID)
        values.append(record.recipientName)
        values.append(record.body)
        values.append(record.hop)
        values.append(record.inReplyTo)
        values.append(record.state.rawValue)
        values.append(record.refusal?.rawValue)
        values.append(record.createdAt)
        values.append(record.offeredAt)
        values.append(record.offeredVia?.rawValue)
        values.append(record.toolUseID)
        values.append(record.terminalAt)
        return values
    }

    private static func record(from row: Row) throws -> PeerMessageRecord {
        let stateRaw = try row.decode(String.self, forColumn: "state")
        let refusalRaw = try row.decode(String?.self, forColumn: "refusal")
        let offeredViaRaw = try row.decode(String?.self, forColumn: "offeredVia")
        // Amendment 2 (F13, SP-27, O15), corrected by Amendment 3 (A3-3,
        // SP-32): a state a NEWER build wrote that this one does not
        // recognise loads as `.unconfirmed` - terminal and truthful ("we
        // cannot say it was delivered"), never `.queued` (which would make
        // it deliverable). `unrecognisedRawState` carries the raw value so
        // `MessageCenter` can exclude the row from every write batch
        // (`writable(_:)`) and age it from `createdAt` - never synthesise
        // `terminalAt` here: a `Date()` read on every decode made the row
        // look "newest" forever (finding 3a), which is worse than the
        // purge this exists to eventually let happen.
        var unrecognisedRawState: String?
        let state = PeerMessageState(rawValue: stateRaw) ?? {
            Log.store.error("GRDBPeerMessageStore: unrecognised peerMessage.state '\(stateRaw, privacy: .public)'; loading as unconfirmed")
            unrecognisedRawState = stateRaw
            return .unconfirmed
        }()
        // New provenance is decoded per row. Corrupt optional metadata must
        // quarantine its own row without hiding unrelated ordinary messages.
        let originRaw = (try? row.decode(String.self, forColumn: "origin")) ?? "unavailable"
        let scheduleID = try? row.decode(PromptScheduleID.self, forColumn: "scheduleId")
        let scheduleRevision = try? row.decode(Int64.self, forColumn: "scheduleRevision")
        let occurrence = try? row.decode(Int64.self, forColumn: "occurrenceIndex")
        let expires = try? row.decode(Date.self, forColumn: "expiresAt")
        let sourceColumns = ["scheduleId", "scheduleRevision", "occurrenceIndex", "expiresAt"]
        let sourceIsNull = sourceColumns.allSatisfy { column in
            let raw: DatabaseValue = row[column]
            return raw.isNull
        }
        let sender = try row.decode(PaneID?.self, forColumn: "senderPaneId")
        let validPeer = originRaw == "peer" && sourceIsNull
        let validSchedule = originRaw == "scheduledPrompt" && scheduleID != nil && (scheduleRevision ?? 0) > 0 && (occurrence ?? -1) >= 0 && expires.map(PromptSchedulePolicy.validDate) == true && sender == nil
        let origin: PeerMessageOrigin = validPeer ? .peer : (validSchedule ? .scheduledPrompt : .unrecognised(originRaw))
        if !validPeer && !validSchedule { unrecognisedRawState = stateRaw }
        return PeerMessageRecord(
            seq: try row.decode(Int64?.self, forColumn: "seq"),
            id: try row.decode(PeerMessageID.self, forColumn: "id"),
            senderPaneID: try row.decode(PaneID?.self, forColumn: "senderPaneId"),
            senderName: try row.decode(String.self, forColumn: "senderName"),
            senderWorkstreamName: try row.decode(String.self, forColumn: "senderWorkstreamName"),
            recipientPaneID: try row.decode(PaneID?.self, forColumn: "recipientPaneId"),
            recipientName: try row.decode(String.self, forColumn: "recipientName"),
            body: try row.decode(String.self, forColumn: "body"),
            hop: try row.decode(Int.self, forColumn: "hop"),
            inReplyTo: try row.decode(PeerMessageID?.self, forColumn: "inReplyTo"),
            state: (validPeer || validSchedule) ? state : .unconfirmed,
            refusal: refusalRaw.flatMap(PeerMessageRefusal.init(rawValue:)),
            createdAt: try row.decode(Date.self, forColumn: "createdAt"),
            offeredAt: try row.decode(Date?.self, forColumn: "offeredAt"),
            offeredVia: offeredViaRaw.flatMap(PeerDeliveryVia.init(rawValue:)),
            toolUseID: try row.decode(String?.self, forColumn: "toolUseID"),
            terminalAt: try row.decode(Date?.self, forColumn: "terminalAt"),
            unrecognisedRawState: unrecognisedRawState,
            origin: origin, scheduleID: scheduleID, scheduleRevision: scheduleRevision, occurrenceIndex: occurrence, expiresAt: expires
        )
    }
}

/// One transition algorithm for both stores. Callers commit the resulting
/// schedule and message changes together before publishing any mirror.
private func promptScheduleMutation(_ command: PromptScheduleCommand, schedules: [PromptScheduleRecord], messages: [PeerMessageRecord], at now: Date, recipientName: String) throws -> PromptScheduleMutation {
    guard PromptSchedulePolicy.validDate(now) else { throw PromptScheduleError.invalidDates }
    let current: PromptScheduleRecord?
    switch command {
    case let .save(pane, _, _), let .cancel(pane, _), let .expire(pane): current = schedules.first { $0.paneID == pane }
    case let .admit(version): current = schedules.first { $0.id == version.scheduleID }
    }
    var schedule = current
    var changed: [PeerMessageRecord] = []
    var inserted: PeerMessageRecord?
    func matching(_ version: PromptScheduleVersion) -> Bool {
        current?.id == version.scheduleID && current?.revision == version.revision
    }
    func dismissQueued() {
        for var message in messages where message.scheduleID == current?.id && message.origin == .scheduledPrompt && message.state == .queued {
            message.state = .dismissed
            message.terminalAt = now
            changed.append(message)
        }
    }
    switch command {
    case let .save(pane, expected, definition):
        if let expected { guard matching(expected) else { throw PromptScheduleError.staleRevision } }
        else if current != nil { throw PromptScheduleError.staleRevision }
        let draft = PromptScheduleDraft(body: definition.body, startAt: definition.startAt, endAt: definition.endAt, intervalValue: String(definition.intervalSeconds), intervalUnit: .seconds)
        _ = try PromptSchedulePolicy.validate(draft).get()
        guard (current?.revision ?? 0) < Int64.max else { throw PromptScheduleError.staleRevision }
        dismissQueued()
        schedule = PromptScheduleRecord(id: current?.id ?? PromptScheduleID(), paneID: pane, revision: (current?.revision ?? 0) + 1, definition: definition, lastAdmittedOrdinal: nil, rateTokens: current?.rateTokens ?? Double(PeerMessageLimits.senderBurst), rateRefillAt: current?.rateRefillAt ?? now)
    case let .cancel(_, expected):
        guard matching(expected) else { throw PromptScheduleError.staleRevision }
        dismissQueued()
        schedule = nil
    case let .expire(pane):
        for var message in messages where message.recipientPaneID == pane && message.origin == .scheduledPrompt && message.state == .queued && message.expiresAt.map({ now >= $0 }) == true {
            message.state = .expired
            message.terminalAt = now
            changed.append(message)
        }
    case let .admit(version):
        guard matching(version), let current else { throw PromptScheduleError.staleRevision }
        // Admission also expires the old queued occurrence, so a missed expiry
        // callback cannot leave a schedule blocked forever.
        for var message in messages where message.recipientPaneID == current.paneID && message.origin == .scheduledPrompt && message.state == .queued && message.expiresAt.map({ now >= $0 }) == true {
            message.state = .expired
            message.terminalAt = now
            changed.append(message)
        }
        let expiredIDs = Set(changed.map(\.id))
        let pending = messages.filter { !$0.state.isTerminal && !expiredIDs.contains($0.id) }
        let definition = current.definition
        if definition.endAt.map({ now >= $0 }) != true,
           let ordinal = PromptSchedulePolicy.latestDueOrdinal(startAt: definition.startAt, intervalSeconds: definition.intervalSeconds, at: now),
           ordinal > (current.lastAdmittedOrdinal ?? -1),
           !pending.contains(where: { $0.origin == .scheduledPrompt && $0.scheduleID == current.id }),
           pending.filter({ $0.recipientPaneID == current.paneID }).count < PeerMessageLimits.maxPendingPerRecipient {
            let elapsed = max(0, now.timeIntervalSince(current.rateRefillAt))
            let tokens = min(Double(PeerMessageLimits.senderBurst), current.rateTokens + elapsed / PeerMessageLimits.senderRefillInterval)
            // Repeated fractional refills can put an exact whole token a
            // few Double ulps below one. This tolerance is far below Date's
            // precision throughout the supported date range.
            if tokens >= 1 - 1e-12 {
                schedule = PromptScheduleRecord(id: current.id, paneID: current.paneID, revision: current.revision, definition: definition, lastAdmittedOrdinal: ordinal, rateTokens: max(0, tokens - 1), rateRefillAt: max(current.rateRefillAt, now))
                let expiry = min(now.addingTimeInterval(PeerMessageLimits.queuedExpiry), definition.endAt ?? .distantFuture)
                inserted = PeerMessageRecord(seq: nil, id: PeerMessageID(), senderPaneID: nil, senderName: "User scheduled prompt", senderWorkstreamName: "", recipientPaneID: current.paneID, recipientName: recipientName, body: definition.body, hop: 1, inReplyTo: nil, state: .queued, refusal: nil, createdAt: now, offeredAt: nil, offeredVia: nil, toolUseID: nil, terminalAt: nil, origin: .scheduledPrompt, scheduleID: current.id, scheduleRevision: current.revision, occurrenceIndex: ordinal, expiresAt: expiry)
            }
        }
    }
    return PromptScheduleMutation(schedule: schedule, changedMessages: changed, insertedMessage: inserted, removedTerminalIDs: [])
}

/// Reject inconsistent durable consent rather than guessing missing authority.
private func validateWeeklyRecord(_ record: WeeklyUsagePromptRecord) throws {
    let definition = record.definition
    _ = try WeeklyUsagePromptPolicy.validate(WeeklyUsagePromptDraft(body: definition.body, remainingPercent: String(definition.remainingPercent), removeAfterDelivery: definition.removeAfterDelivery), source: definition.source).get()
    guard record.revision > 0, record.cycle >= 0,
          record.firedCycle.map({ $0 >= 0 && $0 <= record.cycle }) ?? true,
          (record.firedCycle == nil) == (record.boundMessageID == nil),
          record.rateTokens.isFinite, record.rateTokens >= 0, record.rateTokens <= Double(PeerMessageLimits.senderBurst),
          PromptSchedulePolicy.validDate(record.rateRefillAt),
          record.resetFloor.map(PromptSchedulePolicy.validDate) ?? true else { throw WeeklyUsagePromptError.unavailable }
    if let evidence = record.lastEvidence {
        guard evidence.source == definition.source, evidence.usedPercent.isFinite, evidence.usedPercent >= 0,
              PromptSchedulePolicy.validDate(evidence.observedAt),
              evidence.resetsAt.map(PromptSchedulePolicy.validDate) ?? true,
              evidence.after.map({ PromptSchedulePolicy.validDate($0) && $0 <= evidence.observedAt }) ?? true,
              record.resetFloor.map({ $0 <= evidence.observedAt }) ?? true else { throw WeeklyUsagePromptError.unavailable }
    } else {
        guard record.resetFloor == nil, record.firedCycle == nil, record.cycle == 0 else { throw WeeklyUsagePromptError.unavailable }
    }
}

private func weeklyDeliveryRemoves(_ trigger: WeeklyUsagePromptRecord, message: PeerMessageRecord) -> Bool {
    trigger.definition.removeAfterDelivery && message.origin == .scheduledPrompt
        && (message.state == .delivered || message.state == .deliveredToSubagent)
        && trigger.boundMessageID == message.id && trigger.id == message.scheduleID
        && trigger.revision == message.scheduleRevision && trigger.paneID == message.recipientPaneID
}

/// Both stores use this pure candidate transition; neither publishes it before
/// the whole message/consent transaction commits.
private func weeklyUsagePromptMutation(_ command: WeeklyUsagePromptCommand, triggers: [WeeklyUsagePromptRecord], messages: [PeerMessageRecord], at now: Date, recipientName: String) throws -> WeeklyUsagePromptMutation {
    guard PromptSchedulePolicy.validDate(now) else { throw WeeklyUsagePromptError.unavailable }
    let current: WeeklyUsagePromptRecord?
    switch command {
    case let .save(pane, _, _), let .remove(pane, _), let .expire(pane): current = triggers.first { $0.paneID == pane }
    case let .observe(version, _, _): current = triggers.first { $0.id == version.scheduleID }
    }
    if let current { try validateWeeklyRecord(current) }
    var record = current
    var changed: [PeerMessageRecord] = []
    var inserted: PeerMessageRecord?
    func matches(_ version: PromptScheduleVersion) -> Bool {
        current?.id == version.scheduleID && current?.revision == version.revision
    }
    func dismissQueued() {
        guard let current else { return }
        for var message in messages where message.origin == .scheduledPrompt && message.scheduleID == current.id && message.state == .queued {
            message.state = .dismissed
            message.terminalAt = now
            changed.append(message)
        }
    }
    switch command {
    case let .save(pane, expected, definition):
        if let expected { guard matches(expected) else { throw WeeklyUsagePromptError.staleRevision } }
        else if current != nil { throw WeeklyUsagePromptError.staleRevision }
        _ = try WeeklyUsagePromptPolicy.validate(WeeklyUsagePromptDraft(body: definition.body, remainingPercent: String(definition.remainingPercent), removeAfterDelivery: definition.removeAfterDelivery), source: definition.source).get()
        guard (current?.revision ?? 0) < Int64.max else { throw WeeklyUsagePromptError.staleRevision }
        // A scope change requires explicit removal/new authorization; an edit
        // cannot transplant fired state or its accepted baseline to a source.
        if let current, current.definition.source != definition.source { throw WeeklyUsagePromptError.staleTarget }
        dismissQueued()
        record = WeeklyUsagePromptRecord(id: current?.id ?? PromptScheduleID(), paneID: pane, revision: (current?.revision ?? 0) + 1, definition: definition, cycle: current?.cycle ?? 0, firedCycle: current?.firedCycle, lastEvidence: current?.lastEvidence, resetFloor: current?.resetFloor, boundMessageID: current?.boundMessageID, rateTokens: current?.rateTokens ?? Double(PeerMessageLimits.senderBurst), rateRefillAt: current?.rateRefillAt ?? now)
    case let .remove(_, expected):
        guard matches(expected) else { throw WeeklyUsagePromptError.staleRevision }
        dismissQueued()
        record = nil
    case let .expire(pane):
        guard let current else { break }
        for var message in messages where message.recipientPaneID == pane && message.origin == .scheduledPrompt && message.scheduleID == current.id && message.state == .queued && message.expiresAt.map({ now >= $0 }) == true {
            message.state = .expired
            message.terminalAt = now
            changed.append(message)
        }
    case let .observe(version, evidence, admissionAllowed):
        guard matches(version), let current else { throw WeeklyUsagePromptError.staleRevision }
        let evaluation = try WeeklyUsagePromptPolicy.evaluate(record: current, evidence: evidence, at: now).get()
        // A reset dismisses stale queued content, while a one-shot's first
        // admitted occurrence remains its only occurrence.
        let singleFired = current.definition.removeAfterDelivery && current.firedCycle != nil
        if evaluation.cycle != current.cycle { dismissQueued() }
        for var message in messages where message.origin == .scheduledPrompt && message.scheduleID == current.id && message.state == .queued && message.expiresAt.map({ now >= $0 }) == true && !changed.contains(where: { $0.id == message.id }) {
            message.state = .expired
            message.terminalAt = now
            changed.append(message)
        }
        let changedIDs = Set(changed.map(\.id))
        let pending = messages.filter { !$0.state.isTerminal && !changedIDs.contains($0.id) }
        var tokens = current.rateTokens
        var refillAt = current.rateRefillAt
        var fired = current.firedCycle
        var bound = current.boundMessageID
        if evaluation.shouldAdmit && admissionAllowed && !singleFired,
           !pending.contains(where: { $0.origin == .scheduledPrompt && $0.scheduleID == current.id }),
           pending.filter({ $0.recipientPaneID == current.paneID }).count < PeerMessageLimits.maxPendingPerRecipient {
            let available = min(Double(PeerMessageLimits.senderBurst), current.rateTokens + max(0, now.timeIntervalSince(current.rateRefillAt)) / PeerMessageLimits.senderRefillInterval)
            if available >= 1 - 1e-12 {
                let id = PeerMessageID()
                let expiry = min(now.addingTimeInterval(PeerMessageLimits.queuedExpiry), evaluation.acceptedEvidence?.resetsAt ?? .distantFuture)
                inserted = PeerMessageRecord(seq: nil, id: id, senderPaneID: nil, senderName: "User weekly usage prompt", senderWorkstreamName: "", recipientPaneID: current.paneID, recipientName: recipientName, body: current.definition.body, hop: 1, inReplyTo: nil, state: .queued, refusal: nil, createdAt: now, offeredAt: nil, offeredVia: nil, toolUseID: nil, terminalAt: nil, origin: .scheduledPrompt, scheduleID: current.id, scheduleRevision: current.revision, occurrenceIndex: evaluation.cycle, expiresAt: expiry)
                tokens = max(0, available - 1)
                refillAt = max(current.rateRefillAt, now)
                fired = evaluation.cycle
                bound = id
            }
        }
        record = WeeklyUsagePromptRecord(id: current.id, paneID: current.paneID, revision: current.revision, definition: current.definition, cycle: evaluation.cycle, firedCycle: fired, lastEvidence: evaluation.acceptedEvidence, resetFloor: evaluation.resetFloor, boundMessageID: bound, rateTokens: tokens, rateRefillAt: refillAt)
    }
    return WeeklyUsagePromptMutation(record: record, changedMessages: changed, insertedMessage: inserted, removedTerminalIDs: [])
}

/// The in-memory conformer: the placeholder-database branch of
/// `PaneWorkspace.init`, and every test that does not need GRDB.
/// `failNextUpdate` makes exactly the next `update` throw without changing
/// anything.
@MainActor
final class InMemoryPeerMessageStore: PeerMessageStore {
    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] {
        weeklyTriggers.values.sorted { $0.paneID.rawValue.uuidString < $1.paneID.rawValue.uuidString }
    }

    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
        guard !failNextUpdate else {
            failNextUpdate = false
            throw PeerMessageStoreError.missingSeq
        }
        let result = try weeklyUsagePromptMutation(command, triggers: Array(weeklyTriggers.values), messages: Array(storage.values), at: now, recipientName: "")
        // All throwing validation precedes the in-memory commit.
        if let record = result.record { weeklyTriggers[record.paneID] = record }
        if case let .remove(pane, _) = command { weeklyTriggers.removeValue(forKey: pane) }
        for message in result.changedMessages {
            storage[message.id] = message
            removeDeliveredWeeklyTrigger(message)
        }
        var inserted: PeerMessageRecord?
        if let message = result.insertedMessage { inserted = try insert(message) }
        let removed = inserted != nil || !result.changedMessages.isEmpty
            ? peerMessageIDsToDelete(among: Array(storage.values), olderThan: now.addingTimeInterval(-PeerMessageLimits.terminalRetention), keepingNewest: PeerMessageLimits.maxRetainedTerminalRows) : []
        let ordered = storage.values.filter { removed.contains($0.id) }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }.map(\.id)
        for id in removed { storage.removeValue(forKey: id) }
        return WeeklyUsagePromptMutation(record: result.record, changedMessages: result.changedMessages, insertedMessage: inserted, removedTerminalIDs: ordered)
    }

    private func removeDeliveredWeeklyTrigger(_ message: PeerMessageRecord) {
        guard let pane = message.recipientPaneID, let trigger = weeklyTriggers[pane], weeklyDeliveryRemoves(trigger, message: message) else { return }
        weeklyTriggers.removeValue(forKey: pane)
    }

    var failNextUpdate = false
    /// Plan Amendment 1: makes exactly the next `loadAutoDeliverOverrides`
    /// throw (one-shot, like `failNextUpdate`).
    var failNextOverridesLoad = false

    private var storage: [PeerMessageID: PeerMessageRecord] = [:]
    private var nextSeq: Int64 = 1
    private var autoDeliverOverrides: [PaneID: Bool] = [:]
    private var autoDeliverDefault = false
    private var promptSchedules: [PaneID: PromptScheduleRecord] = [:]
    private var weeklyTriggers: [PaneID: WeeklyUsagePromptRecord] = [:]

    init() {}

    func loadPromptSchedules() throws -> [PromptScheduleRecord] {
        promptSchedules.values.sorted { $0.paneID.rawValue.uuidString < $1.paneID.rawValue.uuidString }
    }

    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
        guard !failNextUpdate else {
            failNextUpdate = false
            throw PeerMessageStoreError.missingSeq
        }
        let result = try promptScheduleMutation(command, schedules: Array(promptSchedules.values), messages: Array(storage.values), at: now, recipientName: "")
        // Everything above is pure and may throw. Everything below commits.
        if let record = result.schedule { promptSchedules[record.paneID] = record }
        if case let .cancel(pane, _) = command { promptSchedules.removeValue(forKey: pane) }
        for message in result.changedMessages { storage[message.id] = message }
        var inserted: PeerMessageRecord?
        if let message = result.insertedMessage { inserted = try insert(message) }
        let removed: Set<PeerMessageID> = inserted != nil || !result.changedMessages.isEmpty
            ? peerMessageIDsToDelete(among: Array(storage.values), olderThan: now.addingTimeInterval(-PeerMessageLimits.terminalRetention), keepingNewest: PeerMessageLimits.maxRetainedTerminalRows)
            : []
        let orderedRemoved = storage.values.filter { removed.contains($0.id) }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }.map(\.id)
        for id in removed { storage.removeValue(forKey: id) }
        return PromptScheduleMutation(schedule: result.schedule, changedMessages: result.changedMessages, insertedMessage: inserted, removedTerminalIDs: orderedRemoved)
    }

    func loadAll() throws -> [PeerMessageRecord] {
        storage.values.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
    }

    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord {
        var inserted = record
        inserted.seq = nextSeq
        nextSeq += 1
        storage[inserted.id] = inserted
        return inserted
    }

    func update(_ records: [PeerMessageRecord]) throws {
        guard !failNextUpdate else {
            failNextUpdate = false
            throw PeerMessageStoreError.missingSeq
        }
        for record in records {
            storage[record.id] = record
            removeDeliveredWeeklyTrigger(record)
        }
    }

    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
        let ids = peerMessageIDsToDelete(among: Array(storage.values), olderThan: cutoff, keepingNewest: keepingNewest)
        for id in ids {
            storage.removeValue(forKey: id)
        }
        return ids.count
    }

    func loadAutoDeliverOverrides() throws -> [PaneID: Bool] {
        guard !failNextOverridesLoad else {
            failNextOverridesLoad = false
            throw PeerMessageStoreError.missingSeq
        }
        return autoDeliverOverrides
    }

    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws {
        autoDeliverOverrides[paneID] = enabled
    }

    func loadAutoDeliverDefault() throws -> Bool {
        autoDeliverDefault
    }

    func setAutoDeliverDefault(_ enabled: Bool) throws {
        autoDeliverDefault = enabled
    }
}
