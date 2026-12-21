import Foundation
import GRDB

@MainActor
protocol ClaudeAutoCompactionStore {
    func readOverride(paneID: PaneID) throws -> Int64?
    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws
    func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting
    func replaceInvalidOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws
}

/// Owns validation and compare-and-set inside the same database transaction.
@MainActor
struct GRDBClaudeAutoCompactionStore: ClaudeAutoCompactionStore {
    private let queue: DatabaseQueue
    private let isReadOnly: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool) {
        self.queue = queue
        self.isReadOnly = isReadOnly
    }

    func readOverride(paneID: PaneID) throws -> Int64? {
        do {
            return try queue.read { db in
                _ = try Self.owner(db, paneID: paneID)
                return try Self.storedOverride(db, paneID: paneID)
            }
        } catch let error as ClaudeAutoCompactionError {
            throw error
        } catch {
            throw ClaudeAutoCompactionError.persistenceFailed
        }
    }

    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws {
        guard !isReadOnly else { throw ClaudeAutoCompactionError.readOnly }
        if let windowTokens, !ClaudeAutoCompactionPolicy.windowRange.contains(windowTokens) {
            throw ClaudeAutoCompactionError.outOfRange
        }
        do {
            try queue.write { db in
                let owner = try Self.owner(db, paneID: paneID)
                let storedSession: DatabaseValue = owner["claudeSessionId"]
                let sessionID: UUID?
                if storedSession.isNull {
                    sessionID = nil
                } else {
                    guard let raw = String.fromDatabaseValue(storedSession),
                          let decoded = UUID(uuidString: raw) else {
                        throw ClaudeAutoCompactionError.invalidStoredValue
                    }
                    sessionID = decoded
                }
                guard sessionID == expectedSessionID else {
                    throw ClaudeAutoCompactionError.staleTarget
                }
                let current = try Self.storedOverride(db, paneID: paneID)
                guard current == expectedWindowTokens else {
                    throw ClaudeAutoCompactionError.staleTarget
                }
                if let windowTokens {
                    try db.execute(sql: """
                        INSERT INTO paneClaudeAutoCompaction (paneId, windowTokens) VALUES (?, ?)
                        ON CONFLICT(paneId) DO UPDATE SET windowTokens = excluded.windowTokens
                        """, arguments: [paneID, windowTokens])
                } else {
                    try db.execute(sql: "DELETE FROM paneClaudeAutoCompaction WHERE paneId = ?", arguments: [paneID])
                }
            }
        } catch let error as ClaudeAutoCompactionError {
            throw error
        } catch {
            throw ClaudeAutoCompactionError.persistenceFailed
        }
    }

    // Amendment 1 AI1 stub: sentinel.
    func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
        .invalid(storedLiteral: "STUB")
    }

    // Amendment 1 AI1 stub: always fails.
    func replaceInvalidOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw ClaudeAutoCompactionError.persistenceFailed
    }

    private static func owner(_ db: Database, paneID: PaneID) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT cli, kind, claudeSessionId FROM pane WHERE id = ?", arguments: [paneID]) else {
            throw ClaudeAutoCompactionError.paneGone
        }
        // Read raw discriminators rather than the record's tolerant CLI decoder.
        guard String.fromDatabaseValue(row["cli"]) == "claude",
              String.fromDatabaseValue(row["kind"]) == "terminal" else {
            throw ClaudeAutoCompactionError.unsupportedPane
        }
        return row
    }

    private static func storedOverride(_ db: Database, paneID: PaneID) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: "SELECT windowTokens, typeof(windowTokens) AS windowType FROM paneClaudeAutoCompaction WHERE paneId = ?", arguments: [paneID]) else {
            return nil
        }
        // GRDB conversions can coerce reals, text and blobs, so check SQLite's
        // raw type first and use a failable conversion rather than a row cast.
        guard String.fromDatabaseValue(row["windowType"]) == "integer",
              let value = Int64.fromDatabaseValue(row["windowTokens"]),
              ClaudeAutoCompactionPolicy.windowRange.contains(value) else {
            throw ClaudeAutoCompactionError.invalidStoredValue
        }
        return value
    }
}

@MainActor
final class InMemoryClaudeAutoCompactionStore: ClaudeAutoCompactionStore {
    private var overrides: [PaneID: Int64] = [:]

    init() {}

    func readOverride(paneID: PaneID) throws -> Int64? {
        overrides[paneID]
    }

    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws {
        if let windowTokens, !ClaudeAutoCompactionPolicy.windowRange.contains(windowTokens) {
            throw ClaudeAutoCompactionError.outOfRange
        }
        guard overrides[paneID] == expectedWindowTokens else {
            throw ClaudeAutoCompactionError.staleTarget
        }
        // Placeholder workstreams have no database owners or session records.
        // Their workspace validates identity; real stores never fall back here.
        overrides[paneID] = windowTokens
    }

    // Amendment 1 AI1 stub: sentinel.
    func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
        .invalid(storedLiteral: "STUB")
    }

    // Amendment 1 AI1 stub: always fails.
    func replaceInvalidOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw ClaudeAutoCompactionError.persistenceFailed
    }
}
