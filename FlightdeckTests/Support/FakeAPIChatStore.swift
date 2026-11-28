import Foundation
@testable import Flightdeck

@MainActor
final class FakeAPIChatStore: APIChatStore {
    enum Call: Equatable {
        case loadPane(PaneID)
        case loadTurns(PaneID)
        case recover
        case create(UUID)
        case retry(UUID)
        case complete(UUID, String)
        case fail(UUID, APIChatFailureCode)
        case interrupt(UUID)
        case updateSelection(PaneID, UUID?, String, String?)
    }

    var isReadOnly = false
    var pane: APIChatPaneRecord?
    var turns: [APIChatTurnRecord] = []
    var error: Error?
    var loadPaneError: Error?
    var loadTurnsError: Error?
    var recoverError: Error?
    var completeError: Error?
    var failTurnError: Error?
    var interruptError: Error?
    private(set) var calls: [Call] = []

    init(pane: APIChatPaneRecord? = nil, turns: [APIChatTurnRecord] = []) {
        self.pane = pane
        self.turns = turns
    }

    func loadPane(id: PaneID) throws -> APIChatPaneRecord? {
        calls.append(.loadPane(id))
        if let loadPaneError { throw loadPaneError }
        if let error { throw error }
        return pane
    }

    func loadTurns(paneID: PaneID) throws -> [APIChatTurnRecord] {
        calls.append(.loadTurns(paneID))
        if let loadTurnsError { throw loadTurnsError }
        if let error { throw error }
        return turns
    }

    func recoverInterruptedTurns() throws {
        calls.append(.recover)
        if let recoverError { throw recoverError }
        if let error { throw error }
    }

    func currentHistoryBytes(paneID: PaneID) throws -> Int {
        return pane?.historyBytes ?? 0
    }

    func createPendingTurn(_ turn: APIChatTurnRecord) throws -> Int {
        calls.append(.create(turn.id))
        if let error { throw error }
        let history = (pane?.historyBytes ?? 0) + turn.userBytes
        if history >= APIChatLimits.historyBytes { throw APIChatStoreError.limitExceeded }
        turns.append(turn)
        return history
    }

    func retryTurn(id: UUID, snapshot: APIChatSendSnapshot) throws -> Int {
        calls.append(.retry(id))
        if let error { throw error }
        let history = pane?.historyBytes ?? turns.reduce(0) { $0 + $1.userBytes + ($1.assistantBytes ?? 0) }
        if history >= APIChatLimits.historyBytes { throw APIChatStoreError.limitExceeded }
        if let index = turns.firstIndex(where: { $0.id == id }) {
            turns[index].state = .pending
            turns[index].failureCode = nil
            turns[index].providerIdAtSend = snapshot.providerID.uuidString.lowercased()
            turns[index].providerNameAtSend = snapshot.providerName
            turns[index].modelAtSend = snapshot.model
        }
        return history
    }

    func completeTurn(id: UUID, assistantText: String, completedAt: Date) throws {
        calls.append(.complete(id, assistantText))
        if let completeError { throw completeError }
        if let error { throw error }
        if let index = turns.firstIndex(where: { $0.id == id }) {
            turns[index].assistantText = assistantText
            turns[index].assistantBytes = assistantText.utf8.count
            turns[index].state = .complete
            turns[index].failureCode = nil
            turns[index].completedAt = completedAt
        }
    }

    func failTurn(id: UUID, code: APIChatFailureCode) throws {
        calls.append(.fail(id, code))
        if let failTurnError { throw failTurnError }
        if let error { throw error }
        if let index = turns.firstIndex(where: { $0.id == id }) {
            turns[index].state = .failed
            turns[index].failureCode = code
        }
    }

    func interruptTurn(id: UUID) throws {
        calls.append(.interrupt(id))
        if let interruptError { throw interruptError }
        if let error { throw error }
        if let index = turns.firstIndex(where: { $0.id == id }) {
            turns[index].state = .interrupted
            turns[index].failureCode = .interrupted
        }
    }

    func updateSelection(paneID: PaneID, providerID: UUID?, model: String, systemPrompt: String?) throws {
        calls.append(.updateSelection(paneID, providerID, model, systemPrompt))
        if let error { throw error }
    }
}
