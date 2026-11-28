import SwiftUI
import Foundation

struct PromptScheduleEditorSheet: View {
    let model: PromptScheduleEditorModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isPromptFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            Text("Prompt Schedule").font(.headline)
            Text(model.target.displayName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.target.displayName)
            VStack(alignment: .leading, spacing: 8) {
                Text("Prompt")
                TextEditor(text: $model.draft.body)
                    .accessibilityLabel("Prompt")
                    .focused($isPromptFocused)
                    .frame(minHeight: 100, maxHeight: 180)
                    .border(.secondary.opacity(0.4))
                DatePicker("Start", selection: $model.draft.startAt, displayedComponents: [.date, .hourAndMinute])
                    .accessibilityLabel("Start")
                Toggle("End date", isOn: Binding(
                    get: { model.draft.endAt != nil },
                    set: { model.draft.endAt = $0 ? model.draft.startAt.addingTimeInterval(3600) : nil }
                ))
                .accessibilityLabel("End date")
                DatePicker("End", selection: Binding(
                    get: { model.draft.endAt ?? model.draft.startAt.addingTimeInterval(3600) },
                    set: { model.draft.endAt = $0 }
                ), displayedComponents: [.date, .hourAndMinute])
                .accessibilityLabel("End")
                .disabled(model.draft.endAt == nil)
                HStack {
                    Text("Interval")
                    TextField("", text: $model.draft.intervalValue)
                        .accessibilityLabel("Interval")
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    Picker("Unit", selection: $model.draft.intervalUnit) {
                        Text("Seconds").tag(PromptIntervalUnit.seconds)
                        Text("Minutes").tag(PromptIntervalUnit.minutes)
                        Text("Hours").tag(PromptIntervalUnit.hours)
                    }
                    .accessibilityLabel("Unit")
                }
            }
            .disabled(!model.canMutate)
            Group {
                switch model.status {
                case .none:
                    Text("No saved schedule.")
                case .active(_, let nextDueAt, let waitingState, let blockedReason):
                    Text("Active schedule")
                    if let nextDueAt {
                        Text("Next slot: \(nextDueAt.formatted(date: .abbreviated, time: .standard))")
                    }
                    if let waitingState {
                        Text(waitingState == .offered ? "Offered to context. Execution is unconfirmed." : "Pending prompt. Missed intervals combine while it is waiting.")
                    }
                    if let blockedReason { Text(blockedReason) }
                case .ended:
                    Text("Ended schedule. Save new dates to schedule future prompts.")
                case .unavailable(let failure):
                    Text(failure.editorMessage)
                }
                if !model.canMutate { Text(PromptScheduleError.readOnly.editorMessage) }
            }
            .font(.callout)
            Text("Saving authorizes this schedule's automatic prompts independently of peer auto-deliver. Runs while Flightdeck is open and this pane is running and ready. Missed intervals combine into one pending prompt. Delivery respects Flightdeck rate limits. This schedule follows the pane across restarts and fresh sessions.")
                .font(.callout)
            Text("A possible draft pauses automatic prompts. Already-offered prompts cannot be recalled. Canceling removes queued prompts. A request already accepted by Codex may still cause an empty notification turn. Delivery to context does not confirm execution.")
                .font(.callout)
            if let error = model.error {
                Text(error.editorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.target.originalVersion != nil {
                    Button("Cancel Schedule") {
                        if model.cancelSchedule() { dismiss() }
                    }
                    .disabled(!model.canMutate)
                }
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save Schedule") {
                    if model.save() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canMutate)
            }
        }
        .padding(24)
        .frame(width: 600)
        .onAppear { isPromptFocused = model.canMutate }
    }
}
