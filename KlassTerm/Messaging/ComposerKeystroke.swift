import Foundation

/// Classifies one keystroke slice from `PaneSession.sendFromKeyboard` by
/// whether it can leave unsent text in a Claude composer. Pure: it reads
/// only the user's own bytes, never terminal output (Rule 2).
///
/// Test-first placeholder: `classify(_:)` answers `.submit` for every
/// slice until the classifier is implemented, and nothing calls this type
/// yet, so no production path depends on the placeholder answer.
nonisolated enum ComposerKeystroke {
    nonisolated enum Kind: Equatable, Sendable, CaseIterable {
        /// Anything that can insert, remove or recall composer text.
        case draft
        /// A lone Return.
        case submit
        /// A lone Shift-Tab.
        case modeToggle
    }

    static func classify(_ slice: ArraySlice<UInt8>) -> Kind {
        .submit
    }

    /// Whether this slice stamps the session's draft clock. Exhaustive over
    /// `CLIKind`, no `default:`: only a Claude pane exempts any key; every
    /// Codex and shell keystroke is a draft keystroke, as before.
    static func isDraft(_ slice: ArraySlice<UInt8>, cli: CLIKind) -> Bool {
        switch cli {
        case .claude:
            return classify(slice) == .draft
        case .codex, .shell:
            return true
        }
    }
}
