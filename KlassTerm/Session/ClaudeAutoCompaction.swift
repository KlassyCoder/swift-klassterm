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

    static let invalidSettingRefusal = "This pane's saved auto-compaction window is not valid, so the pane was not started. Choose Set Auto-Compaction Threshold in this pane's sidebar menu to save a valid window or use Claude Default. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let readFailureRefusal = "Could not read this pane's auto-compaction setting, so the pane was not started. Choose Restart Pane to try again."

    /// Ownership follows the record decoder: an unrecognised `cli` degrades to
    /// Claude and launches as Claude, so it owns an override too. `kind` is
    /// exact, because anything else never spawns a terminal.
    static func ownsOverride(rawCLI: String?, rawKind: String?) -> Bool {
        (CLIKind.recognised(rawCLI) ?? .claude) == .claude && rawKind == "terminal"
    }

    /// The refusal names a remedy that works for the error that caused it.
    static func spawnRefusalReason(for error: any Error) -> String {
        switch error as? ClaudeAutoCompactionError {
        case .invalidStoredValue?, .outOfRange?:
            return invalidSettingRefusal
        default:
            return readFailureRefusal
        }
    }
}

/// Amendment 1: the three states of a stored override cell.
nonisolated enum ClaudeAutoCompactionStoredSetting: Equatable, Sendable {
    case none
    case valid(Int64)
    case invalid(storedLiteral: String)   // SQLite quote() of the raw cell
}

nonisolated struct ClaudeAutoCompactionEditTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let generation: Int
    let sessionID: UUID?
    let originalWindowTokens: Int64?
    let displayName: String
    let invalidStoredLiteral: String?

    init(id: UUID, paneID: PaneID, windowID: WindowID, generation: Int, sessionID: UUID?,
         originalWindowTokens: Int64?, displayName: String, invalidStoredLiteral: String? = nil) {
        self.id = id
        self.paneID = paneID
        self.windowID = windowID
        self.generation = generation
        self.sessionID = sessionID
        self.originalWindowTokens = originalWindowTokens
        self.displayName = displayName
        self.invalidStoredLiteral = invalidStoredLiteral
    }
}

nonisolated enum ClaudeAutoCompactionDeferredReason: Equatable, Sendable {
    case inactivePane, beforeFirstStart, missingConversationID
}

nonisolated enum ClaudeAutoCompactionApplyOutcome: Equatable, Sendable {
    case restarted
    case savedForNextStart(ClaudeAutoCompactionDeferredReason)
}
