import Foundation
import GRDB

@MainActor
protocol CodexNetworkAccessStore {
    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting
    func readDefault() throws -> CodexNetworkAccessStoredDefault
    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch
    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws
    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws
    func setDefault(_ mode: CodexNetworkAccessMode) throws
}

/// Owns validation and compare-and-set inside the same database transaction.
/// The pane cell is read before the global, and the global only for a Default
/// pane, so an invalid global never blocks an On or Off pane.
@MainActor
struct GRDBCodexNetworkAccessStore: CodexNetworkAccessStore {
    private let queue: DatabaseQueue
    private let isReadOnly: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool) {
        self.queue = queue
        self.isReadOnly = isReadOnly
    }

    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
        do {
            return try queue.read { db in
                _ = try Self.owner(db, paneID: paneID)
                return try Self.classifiedPaneCell(db, paneID: paneID)
            }
        } catch let error as CodexNetworkAccessError {
            throw error
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    func readDefault() throws -> CodexNetworkAccessStoredDefault {
        do {
            return try queue.read { db in try Self.classifiedDefault(db) }
        } catch let error as CodexNetworkAccessError {
            throw error
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch {
        do {
            return try queue.read { db -> CodexNetworkAccessLaunch in
                _ = try Self.owner(db, paneID: paneID)
                switch try Self.classifiedPaneCell(db, paneID: paneID) {
                case .invalid:
                    throw CodexNetworkAccessError.invalidStoredValue
                case .valid(.on):
                    return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
                case .valid(.off):
                    return CodexNetworkAccessLaunch(mode: .off, followedDefault: false)
                case .valid(.useDefault):
                    switch try Self.classifiedDefault(db) {
                    case .invalid:
                        throw CodexNetworkAccessError.invalidDefaultValue
                    case .valid(let mode):
                        return CodexNetworkAccessLaunch(mode: mode, followedDefault: true)
                    }
                }
            }
        } catch let error as CodexNetworkAccessError {
            throw error
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws {
        guard !isReadOnly else { throw CodexNetworkAccessError.readOnly }
        do {
            try queue.write { db in
                let owner = try Self.owner(db, paneID: paneID)
                try Self.requireSession(owner, expected: expectedSessionID)
                switch try Self.classifiedPaneCell(db, paneID: paneID) {
                case .invalid:
                    throw CodexNetworkAccessError.invalidStoredValue
                case .valid(let current):
                    guard current == expected else { throw CodexNetworkAccessError.staleTarget }
                }
                try Self.writeCell(db, paneID: paneID, setting)
            }
        } catch let error as CodexNetworkAccessError {
            throw error
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    /// Replaces a cell the plain path cannot read, only if it is still the
    /// same invalid cell (type-exact `quote()` literal) the caller saw.
    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        guard !isReadOnly else { throw CodexNetworkAccessError.readOnly }
        do {
            try queue.write { db in
                let owner = try Self.owner(db, paneID: paneID)
                try Self.requireSession(owner, expected: expectedSessionID)
                guard case .invalid(let literal) = try Self.classifiedPaneCell(db, paneID: paneID),
                      literal == expectedStoredLiteral else {
                    throw CodexNetworkAccessError.staleTarget
                }
                try Self.writeCell(db, paneID: paneID, setting)
            }
        } catch let error as CodexNetworkAccessError {
            throw error
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    /// Upserts only this column, so a missing `appState` row is recreated
    /// with the other columns' defaults and an invalid global is overwritten
    /// without being read first.
    func setDefault(_ mode: CodexNetworkAccessMode) throws {
        guard !isReadOnly else { throw CodexNetworkAccessError.readOnly }
        let cell: Int?
        switch mode {
        case .codexSettings: cell = nil
        case .on: cell = 1
        case .off: cell = 0
        }
        do {
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO appState (id, codexNetworkAccessDefault) VALUES (1, ?)
                    ON CONFLICT(id) DO UPDATE SET codexNetworkAccessDefault = excluded.codexNetworkAccessDefault
                    """, arguments: [cell])
            }
        } catch {
            throw CodexNetworkAccessError.persistenceFailed
        }
    }

    private static func owner(_ db: Database, paneID: PaneID) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT cli, kind, claudeSessionId FROM pane WHERE id = ?", arguments: [paneID]) else {
            throw CodexNetworkAccessError.paneGone
        }
        // Ownership uses the record decoder's own recognition, so a raw
        // `CODEX` (which launches as Claude) owns no Codex setting.
        guard CodexNetworkAccessPolicy.ownsSetting(
            rawCLI: String.fromDatabaseValue(row["cli"]),
            rawKind: String.fromDatabaseValue(row["kind"])
        ) else {
            throw CodexNetworkAccessError.unsupportedPane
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
                throw CodexNetworkAccessError.invalidStoredValue
            }
            sessionID = decoded
        }
        guard sessionID == expected else {
            throw CodexNetworkAccessError.staleTarget
        }
    }

    private static func writeCell(_ db: Database, paneID: PaneID, _ setting: CodexNetworkAccessPaneSetting) throws {
        let cell: Int
        switch setting {
        case .useDefault:
            try db.execute(sql: "DELETE FROM paneCodexNetworkAccess WHERE paneId = ?", arguments: [paneID])
            return
        case .on: cell = 1
        case .off: cell = 0
        }
        try db.execute(sql: """
            INSERT INTO paneCodexNetworkAccess (paneId, networkAccess) VALUES (?, ?)
            ON CONFLICT(paneId) DO UPDATE SET networkAccess = excluded.networkAccess
            """, arguments: [paneID, cell])
    }

    /// GRDB conversions can coerce reals, text and blobs, so check SQLite's
    /// raw type first and use a failable conversion rather than a row cast.
    /// `quote()` keeps the type, so the literal identifies the exact cell.
    private static func classifiedPaneCell(_ db: Database, paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
        guard let row = try Row.fetchOne(db, sql: "SELECT networkAccess, typeof(networkAccess) AS cellType, quote(networkAccess) AS literal FROM paneCodexNetworkAccess WHERE paneId = ?", arguments: [paneID]) else {
            return .valid(.useDefault)
        }
        if String.fromDatabaseValue(row["cellType"]) == "integer",
           let value = Int64.fromDatabaseValue(row["networkAccess"]) {
            if value == 1 { return .valid(.on) }
            if value == 0 { return .valid(.off) }
        }
        guard let literal = String.fromDatabaseValue(row["literal"]) else {
            throw CodexNetworkAccessError.invalidStoredValue
        }
        return .invalid(storedLiteral: literal)
    }

    /// No `appState` row and NULL both mean Use Codex Settings.
    private static func classifiedDefault(_ db: Database) throws -> CodexNetworkAccessStoredDefault {
        guard let row = try Row.fetchOne(db, sql: "SELECT codexNetworkAccessDefault, typeof(codexNetworkAccessDefault) AS cellType, quote(codexNetworkAccessDefault) AS literal FROM appState WHERE id = 1") else {
            return .valid(.codexSettings)
        }
        let cellType = String.fromDatabaseValue(row["cellType"])
        if cellType == "null" { return .valid(.codexSettings) }
        if cellType == "integer",
           let value = Int64.fromDatabaseValue(row["codexNetworkAccessDefault"]) {
            if value == 1 { return .valid(.on) }
            if value == 0 { return .valid(.off) }
        }
        guard let literal = String.fromDatabaseValue(row["literal"]) else {
            throw CodexNetworkAccessError.invalidStoredValue
        }
        return .invalid(storedLiteral: literal)
    }
}

/// Placeholder workstreams have no database owners or session records. Their
/// workspace validates identity; real stores never fall back here.
@MainActor
final class InMemoryCodexNetworkAccessStore: CodexNetworkAccessStore {
    private var settings: [PaneID: CodexNetworkAccessPaneSetting] = [:]
    private var defaultMode: CodexNetworkAccessMode = .codexSettings

    init() {}

    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
        .valid(settings[paneID] ?? .useDefault)
    }

    func readDefault() throws -> CodexNetworkAccessStoredDefault {
        .valid(defaultMode)
    }

    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch {
        switch settings[paneID] ?? .useDefault {
        case .on: return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        case .off: return CodexNetworkAccessLaunch(mode: .off, followedDefault: false)
        case .useDefault: return CodexNetworkAccessLaunch(mode: defaultMode, followedDefault: true)
        }
    }

    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws {
        guard (settings[paneID] ?? .useDefault) == expected else {
            throw CodexNetworkAccessError.staleTarget
        }
        settings[paneID] = setting == .useDefault ? nil : setting
    }

    /// Placeholder workstreams cannot hold an invalid cell, so any repair
    /// request is against a cell that is not there.
    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw CodexNetworkAccessError.staleTarget
    }

    func setDefault(_ mode: CodexNetworkAccessMode) throws {
        defaultMode = mode
    }
}
