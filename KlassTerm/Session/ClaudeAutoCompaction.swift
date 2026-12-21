import Foundation

/// Typed failures shared by persistence, launch validation and the editor.
nonisolated enum ClaudeAutoCompactionError: Error, Equatable, Sendable {
    case invalidInput, outOfRange, paneGone, unsupportedPane
    case staleTarget, readOnly, persistenceFailed, invalidStoredValue
}

nonisolated enum ClaudeAutoCompactionPolicy {
    static let minimumWindowTokens: Int64 = 100_000
    static let maximumWindowTokens: Int64 = 1_000_000
    static var windowRange: ClosedRange<Int64> { minimumWindowTokens...maximumWindowTokens }
    static let windowEnvironmentName = "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

    /// Decimal digits only after trimming, so Claude's thousands shorthand and
    /// its tolerance of trailing junk can never come from user text.
    static func parse(_ text: String) -> Result<Int64, ClaudeAutoCompactionError> {
        let decimal = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decimal.isEmpty,
              decimal.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            return .failure(.invalidInput)
        }
        guard let value = Int64(decimal), windowRange.contains(value) else {
            return .failure(.outOfRange)
        }
        return .success(value)
    }

    /// Emits KlassTerm's own canonical decimal, never the user's text.
    static func arguments(windowTokens: Int64?) throws -> [String] {
        guard let windowTokens else { return [] }
        guard windowRange.contains(windowTokens) else { throw ClaudeAutoCompactionError.outOfRange }
        return ["--autocompact", String(windowTokens)]
    }

    /// With an override the flag must win, so drop exactly the one inherited
    /// variable that would beat it; everything else keeps its order.
    static func childUserVariables(_ entries: [EnvironmentEntry], windowTokens: Int64?) -> [EnvironmentEntry] {
        guard windowTokens != nil else { return entries }
        return entries.filter { $0.name != windowEnvironmentName }
    }
}

nonisolated struct ClaudeAutoCompactionEditTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let generation: Int
    let sessionID: UUID?
    let originalWindowTokens: Int64?
    let displayName: String
}

nonisolated enum ClaudeAutoCompactionDeferredReason: Equatable, Sendable {
    case inactivePane, beforeFirstStart, missingConversationID
}

nonisolated enum ClaudeAutoCompactionApplyOutcome: Equatable, Sendable {
    case restarted
    case savedForNextStart(ClaudeAutoCompactionDeferredReason)
}
