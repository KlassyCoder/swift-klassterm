import Foundation
import Observation

/// One draft and immutable target for each window's sheet presentation.
@MainActor
@Observable
final class CodexAutoCompactionEditorModel: Identifiable {
    let id: UUID
    let target: CodexAutoCompactionEditTarget
    var tokenText: String
    private(set) var error: CodexAutoCompactionError?
    @ObservationIgnored private let apply: (Int64?) -> Result<CodexAutoCompactionApplyOutcome, CodexAutoCompactionError>

    init(
        target: CodexAutoCompactionEditTarget,
        apply: @escaping (Int64?) -> Result<CodexAutoCompactionApplyOutcome, CodexAutoCompactionError>
    ) {
        self.id = target.id
        self.target = target
        self.tokenText = target.originalTokenLimit.map { String($0) } ?? ""
        self.apply = apply
    }

    func save() -> Bool {
        switch CodexAutoCompactionPolicy.parse(tokenText) {
        case .success(let tokenLimit):
            return applyValue(tokenLimit)
        case .failure(let failure):
            error = failure
            return false
        }
    }

    func useCodexDefault() -> Bool {
        applyValue(nil)
    }

    private func applyValue(_ tokenLimit: Int64?) -> Bool {
        switch apply(tokenLimit) {
        case .success:
            error = nil
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }
}

extension CodexAutoCompactionError {
    var editorMessage: String {
        switch self {
        case .invalidInput:
            return "Enter a positive whole number of tokens using decimal digits only."
        case .outOfRange:
            return "Enter a token count from 1 through 9223372036854775807."
        case .paneGone:
            return "This pane is no longer available. Close this editor and choose an available Codex pane."
        case .unsupportedPane:
            return "Auto-compaction thresholds are available only for Codex terminal panes."
        case .staleTarget:
            return "This pane or its setting changed while the editor was open. Close and reopen the editor to try again."
        case .readOnly:
            return "Settings are read-only. The auto-compaction setting was not saved."
        case .persistenceFailed:
            return "The auto-compaction setting could not be saved. Try again."
        case .invalidStoredValue:
            return "The saved auto-compaction setting could not be read. Reopen the editor after the stored setting is repaired."
        }
    }
}
