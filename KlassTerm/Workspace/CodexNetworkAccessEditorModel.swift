import Foundation
import Observation

/// One draft and immutable target for each window's sheet presentation.
@MainActor
@Observable
final class CodexNetworkAccessEditorModel: Identifiable {
    let id: UUID
    let target: CodexNetworkAccessEditTarget
    var selection: CodexNetworkAccessPaneSetting
    private(set) var error: CodexNetworkAccessError?
    @ObservationIgnored private let apply: (CodexNetworkAccessPaneSetting) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError>

    init(
        target: CodexNetworkAccessEditTarget,
        apply: @escaping (CodexNetworkAccessPaneSetting) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError>
    ) {
        self.id = target.id
        self.target = target
        // A flagged target has no original setting: open at Default with the
        // repair message, so Save replaces the invalid cell (D8).
        self.selection = target.originalSetting ?? .useDefault
        self.error = target.originalSetting == nil ? .invalidStoredValue : nil
        self.apply = apply
    }

    /// What the running session started with; nil when it has not started.
    var currentSessionLine: String? {
        guard let launched = target.launched else { return nil }
        switch launched.mode {
        case .on: return "This session started with network access On."
        case .off: return "This session started with network access Off."
        case .codexSettings: return "This session started with network access following Codex settings."
        }
    }

    /// Applies the current selection exactly once, even when it is unchanged
    /// (saving Default is how a changed global reaches one pane now, D5).
    func save() -> Bool {
        switch apply(selection) {
        case .success:
            error = nil
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }
}

extension CodexNetworkAccessError {
    var editorMessage: String {
        switch self {
        case .paneGone:
            return "This pane is no longer available. Close this editor and choose an available Codex pane."
        case .unsupportedPane:
            return "Network access settings are available only for Codex terminal panes."
        case .staleTarget:
            return "This pane or its setting changed while the editor was open. Close and reopen the editor to try again."
        case .readOnly:
            return "Settings are read-only. The network access setting was not saved."
        case .persistenceFailed:
            return "The network access setting could not be saved. Try again."
        case .invalidStoredValue:
            return "The saved network access setting for this pane is not valid. Choose Default, On or Off and choose Save & Restart to replace it."
        case .invalidDefaultValue:
            return "The saved default for Codex network access is not valid. Choose a default in Settings > Codex."
        case .readOnlyInvalidDefault:
            return "The saved default for Codex network access is not valid, and Settings are read-only, so it cannot be replaced in this build."
        }
    }
}
