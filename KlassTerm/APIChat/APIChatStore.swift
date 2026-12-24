import Foundation
import GRDB

@MainActor
protocol APIChatStore: AnyObject {
    var isReadOnly: Bool { get }
    func loadPane(id: PaneID) throws -> APIChatPaneRecord?
    func loadTurns(paneID: PaneID) throws -> [APIChatTurnRecord]
    func recoverInterruptedTurns() throws
    func currentHistoryBytes(paneID: PaneID) throws -> Int
    func createPendingTurn(_ turn: APIChatTurnRecord) throws -> Int
    func retryTurn(id: UUID, snapshot: APIChatSendSnapshot) throws -> Int
    func completeTurn(id: UUID, assistantText: String, completedAt: Date) throws
    func failTurn(id: UUID, code: APIChatFailureCode) throws
    func interruptTurn(id: UUID) throws
    func updateSelection(paneID: PaneID, providerID: UUID?, model: String, systemPrompt: String?) throws
}

nonisolated enum APIChatStoreError: Error, Equatable, Sendable {
    case stubNotImplemented
    case paneNotFound
    case turnNotFound
    case limitExceeded
    case invalidRetry
}

@MainActor
final class GRDBAPIChatStore: APIChatStore {
    let queue: DatabaseQueue
    let isReadOnly: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool = false) {
        self.queue = queue
        self.isReadOnly = isReadOnly
    }

    func loadPane(id: PaneID) throws -> APIChatPaneRecord? { try queue.read { db in try APIChatPaneRecord.fetchOne(db, key: id) } }
    func loadTurns(paneID: PaneID) throws -> [APIChatTurnRecord] { try queue.read { db in try APIChatTurnRecord.filter(Column("paneId") == paneID).order(Column("ordinal")).fetchAll(db) } }
    func recoverInterruptedTurns() throws {
        try queue.write { db in try db.execute(sql: "UPDATE apiChatTurn SET state = 'interrupted', failureCode = 'interrupted' WHERE state != 'complete' AND state != 'failed' AND state != 'interrupted'") }
    }
    func currentHistoryBytes(paneID: PaneID) throws -> Int {
        guard let pane = try loadPane(id: paneID) else { throw APIChatStoreError.paneNotFound }
        return pane.historyBytes
    }
    func createPendingTurn(_ turn: APIChatTurnRecord) throws -> Int {
        try queue.write { db in
            guard turn.userText.utf8.count <= APIChatLimits.userMessageBytes else { throw APIChatStoreError.limitExceeded }
            guard let pane = try APIChatPaneRecord.fetchOne(db, key: turn.paneId) else { throw APIChatStoreError.paneNotFound }
            let count = try APIChatTurnRecord.filter(Column("paneId") == turn.paneId).fetchCount(db)
            guard count < APIChatLimits.turnsPerPane,
                  case .accepted(let history) = CheckedByteBudget.adding(current: pane.historyBytes, increment: turn.userBytes, limit: APIChatLimits.historyBytes) else { throw APIChatStoreError.limitExceeded }
            guard history < APIChatLimits.historyBytes else { throw APIChatStoreError.limitExceeded }
            var turn = turn
            turn.ordinal = count
            try turn.insert(db)
            try db.execute(sql: "UPDATE apiChatPane SET historyBytes = ? WHERE paneId = ?", arguments: [history, turn.paneId])
            return history
        }
    }
    func retryTurn(id: UUID, snapshot: APIChatSendSnapshot) throws -> Int {
        try queue.write { db in
            guard let turn = try APIChatTurnRecord.fetchOne(db, key: id) else { throw APIChatStoreError.turnNotFound }
            let later = try APIChatTurnRecord.filter(Column("paneId") == turn.paneId && Column("ordinal") > turn.ordinal).fetchCount(db)
            guard later == 0, turn.state == .failed || turn.state == .interrupted else { throw APIChatStoreError.invalidRetry }
            guard let pane = try APIChatPaneRecord.fetchOne(db, key: turn.paneId) else { throw APIChatStoreError.paneNotFound }
            guard pane.historyBytes < APIChatLimits.historyBytes else { throw APIChatStoreError.limitExceeded }
            try db.execute(sql: "UPDATE apiChatTurn SET state = 'pending', failureCode = NULL, providerIdAtSend = ?, providerNameAtSend = ?, modelAtSend = ? WHERE id = ?", arguments: [snapshot.providerID.uuidString.lowercased(), snapshot.providerName, snapshot.model, id.uuidString.lowercased()])
            return pane.historyBytes
        }
    }
    func completeTurn(id: UUID, assistantText: String, completedAt: Date) throws {
        try queue.write { db in
            guard let turn = try APIChatTurnRecord.fetchOne(db, key: id) else { throw APIChatStoreError.turnNotFound }
            let bytes = assistantText.utf8.count
            guard case .accepted(let history) = CheckedByteBudget.adding(current: (try APIChatPaneRecord.fetchOne(db, key: turn.paneId))?.historyBytes ?? 0, increment: bytes, limit: APIChatLimits.historyBytes) else { throw APIChatStoreError.limitExceeded }
            try db.execute(sql: "UPDATE apiChatTurn SET assistantText = ?, assistantBytes = ?, state = 'complete', failureCode = NULL, completedAt = ? WHERE id = ?", arguments: [assistantText, bytes, completedAt, id.uuidString.lowercased()])
            try db.execute(sql: "UPDATE apiChatPane SET historyBytes = ? WHERE paneId = ?", arguments: [history, turn.paneId])
        }
    }
    func failTurn(id: UUID, code: APIChatFailureCode) throws { try updateState(id: id, state: "failed", code: code) }
    func interruptTurn(id: UUID) throws { try updateState(id: id, state: "interrupted", code: .interrupted) }
    func updateSelection(paneID: PaneID, providerID: UUID?, model: String, systemPrompt: String?) throws {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.utf8.count <= APIChatLimits.modelIdentifierBytes,
              (systemPrompt?.utf8.count ?? 0) <= APIChatLimits.systemPromptBytes else {
            throw APIChatStoreError.limitExceeded
        }
        try queue.write { db in try db.execute(sql: "UPDATE apiChatPane SET providerId = ?, model = ?, systemPrompt = ? WHERE paneId = ?", arguments: [providerID?.uuidString.lowercased(), model, systemPrompt, paneID]) }
    }

    private func updateState(id: UUID, state: String, code: APIChatFailureCode) throws {
        try queue.write { db in try db.execute(sql: "UPDATE apiChatTurn SET state = ?, failureCode = ? WHERE id = ?", arguments: [state, code.rawValue, id.uuidString.lowercased()]) }
    }
}
