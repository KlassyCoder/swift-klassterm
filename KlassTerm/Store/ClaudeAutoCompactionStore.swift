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
                try Self.requireSession(owner, expected: expectedSessionID)
                let current = try Self.storedOverride(db, paneID: paneID)
                guard current == expectedWindowTokens else {
                    throw ClaudeAutoCompactionError.staleTarget
                }
                try Self.writeCell(db, paneID: paneID, windowTokens: windowTokens)
            }
        } catch let error as ClaudeAutoCompactionError {
            throw error
        } catch {
            throw ClaudeAutoCompactionError.persistenceFailed
        }
    }

    func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
        do {
            return try queue.read { db in
                _ = try Self.owner(db, paneID: paneID)
                return try Self.classifiedCell(db, paneID: paneID)
            }
        } catch let error as ClaudeAutoCompactionError {
            throw error
        } catch {
            throw ClaudeAutoCompactionError.persistenceFailed
        }
    }

    /// Replaces a cell the plain path cannot read, only if it is still the
    /// same invalid cell (type-exact `quote()` literal) the caller saw.
    func replaceInvalidOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        guard !isReadOnly else { throw ClaudeAutoCompactionError.readOnly }
        if let windowTokens, !ClaudeAutoCompactionPolicy.windowRange.contains(windowTokens) {
            throw ClaudeAutoCompactionError.outOfRange
        }
        do {
            try queue.write { db in
                let owner = try Self.owner(db, paneID: paneID)
                try Self.requireSession(owner, expected: expectedSessionID)
                guard case .invalid(let literal) = try Self.classifiedCell(db, paneID: paneID),
                      literal == expectedStoredLiteral else {
                    throw ClaudeAutoCompactionError.staleTarget
                }
                try Self.writeCell(db, paneID: paneID, windowTokens: windowTokens)
            }
        } catch let error as ClaudeAutoCompactionError {
            throw error
        } catch {
            throw ClaudeAutoCompactionError.persistenceFailed
        }
    }

    private static func owner(_ db: Database, paneID: PaneID) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT cli, kind, claudeSessionId FROM pane WHERE id = ?", arguments: [paneID]) else {
            throw ClaudeAutoCompactionError.paneGone
        }
        // Ownership follows the record decoder, so a pane that launches as
        // Claude owns an override even when its raw `cli` is unrecognised.
        guard ClaudeAutoCompactionPolicy.ownsOverride(
            rawCLI: String.fromDatabaseValue(row["cli"]),
            rawKind: String.fromDatabaseValue(row["kind"])
        ) else {
            throw ClaudeAutoCompactionError.unsupportedPane
        }
        return row
    }

    private static func requireSession(_ owner: Row, expected: UUID?) throws {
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
        guard sessionID == expected else {
            throw ClaudeAutoCompactionError.staleTarget
        }
    }

    private static func writeCell(_ db: Database, paneID: PaneID, windowTokens: Int64?) throws {
        if let windowTokens {
            try db.execute(sql: """
                INSERT INTO paneClaudeAutoCompaction (paneId, windowTokens) VALUES (?, ?)
                ON CONFLICT(paneId) DO UPDATE SET windowTokens = excluded.windowTokens
                """, arguments: [paneID, windowTokens])
        } else {
            try db.execute(sql: "DELETE FROM paneClaudeAutoCompaction WHERE paneId = ?", arguments: [paneID])
        }
    }

    /// GRDB conversions can coerce reals, text and blobs, so check SQLite's
    /// raw type first and use a failable conversion rather than a row cast.
    /// `quote()` keeps the type, so the literal identifies the exact cell.
    private static func classifiedCell(_ db: Database, paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
        guard let row = try Row.fetchOne(db, sql: "SELECT windowTokens, typeof(windowTokens) AS windowType, quote(windowTokens) AS literal FROM paneClaudeAutoCompaction WHERE paneId = ?", arguments: [paneID]) else {
            return .none
        }
        if String.fromDatabaseValue(row["windowType"]) == "integer",
           let value = Int64.fromDatabaseValue(row["windowTokens"]),
           ClaudeAutoCompactionPolicy.windowRange.contains(value) {
            return .valid(value)
        }
        guard let literal = String.fromDatabaseValue(row["literal"]) else {
            throw ClaudeAutoCompactionError.invalidStoredValue
        }
        return .invalid(storedLiteral: literal)
    }

    private static func storedOverride(_ db: Database, paneID: PaneID) throws -> Int64? {
        switch try classifiedCell(db, paneID: paneID) {
        case .none: return nil
        case .valid(let value): return value
        case .invalid: throw ClaudeAutoCompactionError.invalidStoredValue
        }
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

    func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
        overrides[paneID].map { .valid($0) } ?? .none
    }

    /// Placeholder workstreams cannot hold an invalid cell, so any repair
    /// request is against a cell that is not there.
    func replaceInvalidOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw ClaudeAutoCompactionError.staleTarget
    }
}
