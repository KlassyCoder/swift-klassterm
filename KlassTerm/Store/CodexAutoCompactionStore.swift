import Foundation
import GRDB

@MainActor
protocol CodexAutoCompactionStore {
    func readOverride(paneID: PaneID) throws -> Int64?
    func setOverride(
        paneID: PaneID,
        tokenLimit: Int64?,
        expectedTokenLimit: Int64?,
        expectedSessionID: UUID?
    ) throws
}

/// Owns validation and compare-and-set inside the same database transaction.
@MainActor
struct GRDBCodexAutoCompactionStore: CodexAutoCompactionStore {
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
        } catch let error as CodexAutoCompactionError {
            throw error
        } catch {
            throw CodexAutoCompactionError.persistenceFailed
        }
    }

    func setOverride(
        paneID: PaneID,
        tokenLimit: Int64?,
        expectedTokenLimit: Int64?,
        expectedSessionID: UUID?
    ) throws {
        guard !isReadOnly else { throw CodexAutoCompactionError.readOnly }
        if let tokenLimit, tokenLimit <= 0 {
            throw CodexAutoCompactionError.outOfRange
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
                        throw CodexAutoCompactionError.invalidStoredValue
                    }
                    sessionID = decoded
                }
                guard sessionID == expectedSessionID else {
                    throw CodexAutoCompactionError.staleTarget
                }
                let current = try Self.storedOverride(db, paneID: paneID)
                guard current == expectedTokenLimit else {
                    throw CodexAutoCompactionError.staleTarget
                }
                if let tokenLimit {
                    try db.execute(sql: """
                        INSERT INTO paneCodexAutoCompaction (paneId, tokenLimit) VALUES (?, ?)
                        ON CONFLICT(paneId) DO UPDATE SET tokenLimit = excluded.tokenLimit
                        """, arguments: [paneID, tokenLimit])
                } else {
                    try db.execute(sql: "DELETE FROM paneCodexAutoCompaction WHERE paneId = ?", arguments: [paneID])
                }
            }
        } catch let error as CodexAutoCompactionError {
            throw error
        } catch {
            throw CodexAutoCompactionError.persistenceFailed
        }
    }

    private static func owner(_ db: Database, paneID: PaneID) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT cli, kind, claudeSessionId FROM pane WHERE id = ?", arguments: [paneID]) else {
            throw CodexAutoCompactionError.paneGone
        }
        // Read raw discriminators rather than the record's tolerant CLI decoder.
        guard String.fromDatabaseValue(row["cli"]) == "codex",
              String.fromDatabaseValue(row["kind"]) == "terminal" else {
            throw CodexAutoCompactionError.unsupportedPane
        }
        return row
    }

    private static func storedOverride(_ db: Database, paneID: PaneID) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: "SELECT tokenLimit, typeof(tokenLimit) AS tokenType FROM paneCodexAutoCompaction WHERE paneId = ?", arguments: [paneID]) else {
            return nil
        }
        // GRDB conversions can coerce numeric storage types, so check SQLite's
        // raw type first and use a failable conversion rather than a row cast.
        guard String.fromDatabaseValue(row["tokenType"]) == "integer",
              let value = Int64.fromDatabaseValue(row["tokenLimit"]), value > 0 else {
            throw CodexAutoCompactionError.invalidStoredValue
        }
        return value
    }
}

@MainActor
final class InMemoryCodexAutoCompactionStore: CodexAutoCompactionStore {
    private var overrides: [PaneID: Int64] = [:]

    init() {}

    func readOverride(paneID: PaneID) throws -> Int64? {
        overrides[paneID]
    }

    func setOverride(
        paneID: PaneID,
        tokenLimit: Int64?,
        expectedTokenLimit: Int64?,
        expectedSessionID: UUID?
    ) throws {
        if let tokenLimit, tokenLimit <= 0 {
            throw CodexAutoCompactionError.outOfRange
        }
        guard overrides[paneID] == expectedTokenLimit else {
            throw CodexAutoCompactionError.staleTarget
        }
        // Placeholder workstreams have no database owners or session records.
        // Their workspace validates identity; real stores never fall back here.
        overrides[paneID] = tokenLimit
    }
}
