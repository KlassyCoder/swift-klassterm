import Foundation
import Observation

/// Each presentation retains the clicked pane, window and original revision.
@MainActor
@Observable
final class WeeklyUsagePromptEditorModel: Identifiable {
    let target: WeeklyUsagePromptEditTarget
    var id: UUID { target.id }
    var draft: WeeklyUsagePromptDraft
    private(set) var status: WeeklyUsagePromptStatus
    private(set) var error: WeeklyUsagePromptError?
    let canMutate: Bool
    @ObservationIgnored private let onSave: (WeeklyUsagePromptDraft) -> Result<WeeklyUsagePromptRecord, WeeklyUsagePromptError>
    @ObservationIgnored private let onRemove: () -> Result<PromptScheduleCancellation, WeeklyUsagePromptError>

    init(target: WeeklyUsagePromptEditTarget, draft: WeeklyUsagePromptDraft,
         status: WeeklyUsagePromptStatus, canMutate: Bool = true,
         onSave: @escaping (WeeklyUsagePromptDraft) -> Result<WeeklyUsagePromptRecord, WeeklyUsagePromptError>,
         onRemove: @escaping () -> Result<PromptScheduleCancellation, WeeklyUsagePromptError>) {
        self.target = target
        self.draft = draft
        self.status = status
        self.canMutate = canMutate
        self.onSave = onSave
        self.onRemove = onRemove
    }

    static func defaultDraft() -> WeeklyUsagePromptDraft {
        WeeklyUsagePromptDraft(body: "", remainingPercent: "5", removeAfterDelivery: false)
    }

    func save() -> Bool {
        guard canMutate else { error = .readOnly; return false }
        if case .failure(let failure) = WeeklyUsagePromptPolicy.validate(draft, source: target.source) {
            error = failure
            return false
        }
        switch onSave(draft) {
        case .success(let record):
            error = nil
            if record.firedCycle == record.cycle {
                status = .fired(record: record, waitingState: nil)
            } else {
                status = .armed(record: record, evidence: nil, blockedReason: nil)
            }
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }

    func remove() -> Bool {
        guard canMutate else { error = .readOnly; return false }
        switch onRemove() {
        case .success:
            error = nil
            status = .none
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }
}

extension WeeklyUsagePromptError {
    var editorMessage: String {
        switch self {
        case .invalidThreshold: return "Enter a whole percentage from 0 through 100 using decimal digits only."
        case .invalidBody: return "Use a prompt of at most 4,000 UTF-16 units without unsupported control characters."
        case .emptyPrompt: return "Enter a prompt before saving."
        case .unsupportedPane: return "Weekly usage prompts are available for Claude and Codex terminal panes."
        case .paneGone: return "This pane is no longer available. Close this editor and choose an available pane."
        case .sourceUnknown: return "The pane's usage source is unavailable or has changed. Restore its source or restart the pane before saving. Saved prompts can still be removed."
        case .staleTarget: return "This pane moved or became unavailable. Close and reopen the editor to try again."
        case .staleRevision: return "The saved prompt changed while this editor was open. Close and reopen it to see the current prompt."
        case .readOnly: return "Weekly usage prompts are read-only. Automatic prompts are paused and changes cannot be saved."
        case .unavailable: return "The saved prompt could not be read. Automatic prompts are paused. Reload or relaunch Flightdeck to try again."
        case .persistenceFailed: return "The prompt could not be saved or removed. Your draft is unchanged. Try again. Automatic prompts remain paused until a successful edit or reload."
        }
    }
}
