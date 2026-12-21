import Foundation

// I1 STUB (Claude auto-compaction plan, Step 1). Every body below returns a
// sentinel no correct implementation produces; increment I2 replaces them.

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

    /// STUB: parse never yields `.persistenceFailed` once implemented.
    static func parse(_ text: String) -> Result<Int64, ClaudeAutoCompactionError> {
        .failure(.persistenceFailed)
    }

    /// STUB: `"STUB"` is never a valid Claude argument.
    static func arguments(windowTokens: Int64?) throws -> [String] {
        ["STUB"]
    }

    /// STUB: appends an entry no correct filter adds.
    static func childUserVariables(_ entries: [EnvironmentEntry], windowTokens: Int64?) -> [EnvironmentEntry] {
        entries + [EnvironmentEntry("STUB", "STUB")]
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
