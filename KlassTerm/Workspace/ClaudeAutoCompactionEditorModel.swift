import Foundation
import Observation

/// One draft and immutable target for each window's sheet presentation.
@MainActor
@Observable
final class ClaudeAutoCompactionEditorModel: Identifiable {
    let id: UUID
    let target: ClaudeAutoCompactionEditTarget
    var tokenText: String
    private(set) var error: ClaudeAutoCompactionError?
    @ObservationIgnored private let apply: (Int64?) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError>

    init(
        target: ClaudeAutoCompactionEditTarget,
        apply: @escaping (Int64?) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError>
    ) {
        self.id = target.id
        self.target = target
        self.tokenText = target.originalWindowTokens.map { String($0) } ?? ""
        self.apply = apply
        // A flagged target opens empty with the repair message already shown.
        if target.invalidStoredLiteral != nil {
            self.tokenText = ""
            self.error = .invalidStoredValue
        }
    }

    func save() -> Bool {
        switch ClaudeAutoCompactionPolicy.parse(tokenText) {
        case .success(let windowTokens):
            return applyValue(windowTokens)
        case .failure(let failure):
            error = failure
            return false
        }
    }

    func useClaudeDefault() -> Bool {
        applyValue(nil)
    }

    private func applyValue(_ windowTokens: Int64?) -> Bool {
        switch apply(windowTokens) {
        case .success:
            error = nil
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }
}

extension ClaudeAutoCompactionError {
    var editorMessage: String {
        switch self {
        case .invalidInput:
            return "Enter a whole number of tokens from 100000 through 1000000 using decimal digits only."
        case .outOfRange:
            return "Enter a window from 100000 through 1000000 tokens."
        case .paneGone:
            return "This pane is no longer available. Close this editor and choose an available Claude Code pane."
        case .unsupportedPane:
            return "This auto-compaction setting is available only for Claude Code terminal panes."
        case .staleTarget:
            return "This pane or its setting changed while the editor was open. Close and reopen the editor to try again."
        case .readOnly:
            return "Settings are read-only. The auto-compaction setting was not saved."
        case .persistenceFailed:
            return "The auto-compaction setting could not be saved. Try again."
        case .invalidStoredValue:
            return "The saved auto-compaction window is not valid. Enter a window from 100000 through 1000000 tokens and choose Save & Restart, or choose Use Claude Default to remove it."
        }
    }
}
