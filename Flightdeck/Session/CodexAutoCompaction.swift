import Foundation

/// Typed failures shared by persistence, launch validation and the editor.
nonisolated enum CodexAutoCompactionError: Error, Equatable, Sendable {
    case invalidInput, outOfRange, paneGone, unsupportedPane
    case staleTarget, readOnly, persistenceFailed, invalidStoredValue
}

nonisolated enum CodexAutoCompactionPolicy {
    static func parse(_ text: String) -> Result<Int64, CodexAutoCompactionError> {
        let decimal = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decimal.isEmpty,
              decimal.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            return .failure(.invalidInput)
        }
        guard let value = Int64(decimal), value > 0 else {
            return .failure(.outOfRange)
        }
        return .success(value)
    }

    static func arguments(tokenLimit: Int64?) throws -> [String] {
        guard let tokenLimit else { return [] }
        guard tokenLimit > 0 else { throw CodexAutoCompactionError.outOfRange }
        return ["--no-daemon", "-c", "model_auto_compact_token_limit=\(tokenLimit)"]
    }
}

nonisolated struct CodexAutoCompactionEditTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let generation: Int
    let sessionID: UUID?
    let originalTokenLimit: Int64?
    let displayName: String
}

nonisolated enum CodexAutoCompactionDeferredReason: Equatable, Sendable {
    case inactivePane, beforeFirstStart, missingConversationID
}

nonisolated enum CodexAutoCompactionApplyOutcome: Equatable, Sendable {
    case restarted
    case savedForNextStart(CodexAutoCompactionDeferredReason)
}
