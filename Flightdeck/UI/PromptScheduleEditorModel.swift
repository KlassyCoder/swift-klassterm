import Foundation
import Observation

@MainActor
@Observable
final class PromptScheduleEditorModel: Identifiable {
    let target: PromptScheduleEditTarget
    var id: UUID { target.id }
    var draft: PromptScheduleDraft
    private(set) var status: PromptScheduleStatus
    private(set) var error: PromptScheduleError?
    let canMutate: Bool
    @ObservationIgnored private let onSave: (PromptScheduleDraft) -> Result<PromptScheduleRecord, PromptScheduleError>
    @ObservationIgnored private let onCancelSchedule: () -> Result<PromptScheduleCancellation, PromptScheduleError>

    init(target: PromptScheduleEditTarget, draft: PromptScheduleDraft, status: PromptScheduleStatus,
         onSave: @escaping (PromptScheduleDraft) -> Result<PromptScheduleRecord, PromptScheduleError>,
         onCancelSchedule: @escaping () -> Result<PromptScheduleCancellation, PromptScheduleError>,
         canMutate: Bool = true) {
        self.target = target
        self.draft = draft
        self.status = status
        self.onSave = onSave
        self.onCancelSchedule = onCancelSchedule
        self.canMutate = canMutate
    }

    static func defaultDraft(at now: Date) -> PromptScheduleDraft {
        PromptScheduleDraft(body: "", startAt: now.addingTimeInterval(60), endAt: nil,
                            intervalValue: "5", intervalUnit: .minutes)
    }

    func save() -> Bool {
        guard canMutate else { error = .readOnly; return false }
        if case .failure(let failure) = PromptSchedulePolicy.validate(draft) {
            error = failure
            return false
        }
        switch onSave(draft) {
        case .success(let record):
            error = nil
            if let end = record.definition.endAt, Date() >= end {
                status = .ended(record)
            } else {
                status = .active(record: record, nextDueAt: record.definition.startAt, waitingState: nil, blockedReason: nil)
            }
            return true
        case .failure(let failure):
            error = failure
            return false
        }
    }

    func cancelSchedule() -> Bool {
        guard canMutate else { error = .readOnly; return false }
        switch onCancelSchedule() {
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

extension PromptScheduleError {
    var editorMessage: String {
        switch self {
        case .emptyPrompt: return "Enter a prompt before saving the schedule."
        case .invalidBody: return "Use a prompt of at most 4,000 UTF-16 units without unsupported control characters."
        case .invalidInterval: return "Enter a positive whole interval using decimal digits only."
        case .intervalOutOfRange: return "Choose an interval of at most 365 days (31,536,000 seconds)."
        case .invalidDates: return "Choose dates from 1970 through 9999, with the end later than the start."
        case .unsupportedPane: return "Prompt schedules are available for Claude and Codex terminal panes."
        case .paneGone: return "This pane is no longer available. Close this editor and choose an available pane."
        case .staleTarget: return "This pane moved or became unavailable. Close and reopen the editor to try again."
        case .staleRevision: return "The saved schedule changed while this editor was open. Close and reopen it to see the current schedule."
        case .readOnly: return "Schedules are read-only. Automatic prompts are paused and changes cannot be saved."
        case .unavailable: return "The saved schedule could not be read. Automatic prompts are paused. Reload or relaunch Flightdeck to try again."
        case .persistenceFailed: return "The schedule could not be saved or canceled. Your draft is unchanged. Try again. Automatic prompts remain paused until a successful edit or reload."
        }
    }
}
