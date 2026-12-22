import Foundation

/// Typed failures shared by persistence, launch resolution and the editor.
nonisolated enum CodexNetworkAccessError: Error, Equatable, Sendable {
    case paneGone, unsupportedPane, staleTarget, readOnly
    case persistenceFailed, invalidStoredValue, invalidDefaultValue, readOnlyInvalidDefault
    // STUB (B7): `readOnlyInvalidDefault` is declared only. Nothing throws it
    // yet and `spawnRefusalReason(for:)` does not map it (it falls to
    // `readFailureRefusal`). I6 wires both.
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

    /// A Default pane follows the global; On and Off win over any global.
    static func effective(pane: CodexNetworkAccessPaneSetting, global: CodexNetworkAccessMode) -> CodexNetworkAccessMode {
        switch pane {
        case .useDefault: return global
        case .on: return .on
        case .off: return .off
        }
    }

    /// Use Codex Settings emits nothing, so a launch with no explicit value is
    /// unchanged. On and Off emit the bare TOML booleans Codex accepts, and
    /// `--no-daemon` only when the compaction segment has not already added
    /// it (Codex exits 2 on a second one).
    static func arguments(mode: CodexNetworkAccessMode, isolationAlreadyPresent: Bool) -> [String] {
        let value: String
        switch mode {
        case .codexSettings: return []
        case .on: value = "true"
        case .off: value = "false"
        }
        let pair = ["-c", "\(configKey)=\(value)"]
        return isolationAlreadyPresent ? pair : ["--no-daemon"] + pair
    }

    /// Ownership follows the record decoder's own recognition, so a raw
    /// `CODEX` (which decodes and launches as Claude) owns no Codex setting.
    static func ownsSetting(rawCLI: String?, rawKind: String?) -> Bool {
        CLIKind.recognised(rawCLI) == .codex && rawKind == "terminal"
    }

    static func defaultChoiceLabel(_ mode: CodexNetworkAccessMode?) -> String {
        switch mode {
        case nil: return "Default (not available)"
        case .codexSettings?: return "Default (Use Codex Settings)"
        case .on?: return "Default (On)"
        case .off?: return "Default (Off)"
        }
    }

    static let invalidPaneSettingRefusal = "This pane's saved Codex network access setting is not valid, so the pane was not started. Choose Codex Network Access… in this pane's sidebar menu and save a setting. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let invalidDefaultRefusal = "The saved default for Codex network access is not valid, so this pane was not started. Choose a default in Settings > Codex, then choose Restart Pane."
    static let readOnlyInvalidRefusal = "This pane's Codex network access setting is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build to repair the setting."
    static let readOnlyInvalidDefaultRefusal = "The saved default for Codex network access is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build and choose a default in Settings > Codex."
    static let readFailureRefusal = "Could not read this pane's Codex network access setting, so the pane was not started. Choose Restart Pane to try again."

    /// The refusal names a remedy that works for the error that caused it.
    static func spawnRefusalReason(for error: any Error) -> String {
        switch error as? CodexNetworkAccessError {
        case .invalidStoredValue?: return invalidPaneSettingRefusal
        case .invalidDefaultValue?: return invalidDefaultRefusal
        case .readOnly?: return readOnlyInvalidRefusal
        default: return readFailureRefusal
        }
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
