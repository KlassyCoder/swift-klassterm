import Foundation

// STUB (I1): declarations from the Codex Network Access plan with sentinel
// bodies. Every sentinel is a value no correct implementation produces, so a
// test that reaches one fails on an assertion naming it. I2 replaces them.

/// Typed failures shared by persistence, launch resolution and the editor.
nonisolated enum CodexNetworkAccessError: Error, Equatable, Sendable {
    case paneGone, unsupportedPane, staleTarget, readOnly
    case persistenceFailed, invalidStoredValue, invalidDefaultValue
}

/// The global default and the effective value of one launch.
nonisolated enum CodexNetworkAccessMode: Equatable, Sendable, CaseIterable {
    case codexSettings, on, off
}

/// One pane's own choice; `useDefault` follows the global.
nonisolated enum CodexNetworkAccessPaneSetting: Equatable, Sendable, CaseIterable {
    case useDefault, on, off
}

/// What one Codex spawn resolved, recorded when the spawn starts.
nonisolated struct CodexNetworkAccessLaunch: Equatable, Sendable {
    let mode: CodexNetworkAccessMode
    let followedDefault: Bool

    init(mode: CodexNetworkAccessMode, followedDefault: Bool) {
        self.mode = mode
        self.followedDefault = followedDefault
    }
}

nonisolated enum CodexNetworkAccessStoredPaneSetting: Equatable, Sendable {
    case valid(CodexNetworkAccessPaneSetting)
    case invalid(storedLiteral: String)   // SQLite quote() of the raw cell
}

nonisolated enum CodexNetworkAccessStoredDefault: Equatable, Sendable {
    case valid(CodexNetworkAccessMode)
    case invalid(storedLiteral: String)   // SQLite quote() of the raw cell
}

nonisolated enum CodexNetworkAccessPolicy {
    static let configKey = "sandbox_workspace_write.network_access"

    /// STUB: `.off` for every input.
    static func effective(pane: CodexNetworkAccessPaneSetting, global: CodexNetworkAccessMode) -> CodexNetworkAccessMode {
        .off
    }

    /// STUB: `["STUB"]` for every input.
    static func arguments(mode: CodexNetworkAccessMode, isolationAlreadyPresent: Bool) -> [String] {
        ["STUB"]
    }

    /// STUB: `false` for every input.
    static func ownsSetting(rawCLI: String?, rawKind: String?) -> Bool {
        false
    }

    /// STUB: `"STUB"` for every input.
    static func defaultChoiceLabel(_ mode: CodexNetworkAccessMode?) -> String {
        "STUB"
    }

    static let invalidPaneSettingRefusal = "This pane's saved Codex network access setting is not valid, so the pane was not started. Choose Codex Network Access… in this pane's sidebar menu and save a setting. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let invalidDefaultRefusal = "The saved default for Codex network access is not valid, so this pane was not started. Choose a default in Settings > Codex, then choose Restart Pane."
    static let readOnlyInvalidRefusal = "This pane's Codex network access setting is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build to repair the setting."
    static let readFailureRefusal = "Could not read this pane's Codex network access setting, so the pane was not started. Choose Restart Pane to try again."

    /// STUB: `"STUB"` for every error.
    static func spawnRefusalReason(for error: any Error) -> String {
        "STUB"
    }
}

nonisolated struct CodexNetworkAccessEditTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let generation: Int
    let sessionID: UUID?
    let originalSetting: CodexNetworkAccessPaneSetting?   // nil only when flagged
    let invalidStoredLiteral: String?
    let defaultMode: CodexNetworkAccessMode?              // display only
    let launched: CodexNetworkAccessLaunch?
    let displayName: String

    init(id: UUID, paneID: PaneID, windowID: WindowID, generation: Int, sessionID: UUID?,
         originalSetting: CodexNetworkAccessPaneSetting?, displayName: String,
         invalidStoredLiteral: String? = nil, defaultMode: CodexNetworkAccessMode? = nil,
         launched: CodexNetworkAccessLaunch? = nil) {
        self.id = id
        self.paneID = paneID
        self.windowID = windowID
        self.generation = generation
        self.sessionID = sessionID
        self.originalSetting = originalSetting
        self.invalidStoredLiteral = invalidStoredLiteral
        self.defaultMode = defaultMode
        self.launched = launched
        self.displayName = displayName
    }
}

nonisolated enum CodexNetworkAccessDeferredReason: Equatable, Sendable {
    case inactivePane, beforeFirstStart, missingConversationID
}

nonisolated enum CodexNetworkAccessApplyOutcome: Equatable, Sendable {
    case restarted
    case savedForNextStart(CodexNetworkAccessDeferredReason)
}
