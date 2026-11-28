import SwiftUI
import Foundation

struct WeeklyUsagePromptEditorSheet: View {
    let model: WeeklyUsagePromptEditorModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isPromptFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            Text("Weekly Usage Prompt").font(.headline)
            Text(model.target.displayName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.target.displayName)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(sourceDescription)
                        .font(.callout)
                        .textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Prompt")
                        TextEditor(text: $model.draft.body)
                            .accessibilityLabel("Prompt")
                            .focused($isPromptFocused)
                            .frame(height: 110)
                            .border(.secondary.opacity(0.4))
                        HStack {
                            Text("Weekly usage remaining at or below")
                            TextField("", text: $model.draft.remainingPercent)
                                .accessibilityLabel("Weekly usage remaining at or below")
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 70)
                            Text("%")
                        }
                        Toggle("Remove after delivery", isOn: $model.draft.removeAfterDelivery)
                    }
                    .disabled(!model.canMutate)
                    Group {
                        switch model.status {
                        case .none:
                            Text("No saved weekly usage prompt.")
                        case .armed(_, let evidence, let blockedReason):
                            Text("Armed")
                            if let evidence {
                                Text("Weekly usage remaining: \(max(0, 100 - evidence.usedPercent).formatted())%. Observed \(evidence.observedAt.formatted(date: .abbreviated, time: .standard)).")
                                if let resetsAt = evidence.resetsAt {
                                    Text("Reported reset: \(resetsAt.formatted(date: .abbreviated, time: .standard))")
                                }
                            } else {
                                Text("Waiting for current weekly usage")
                            }
                            if let blockedReason { Text(blockedReason) }
                        case .fired(_, let waitingState):
                            if waitingState == .queued {
                                Text("Pending prompt. This usage cycle has fired.")
                            } else if waitingState == .offered {
                                Text("Offered to context. Execution is unconfirmed.")
                            } else {
                                Text("Fired. Waiting for the next observed reset.")
                            }
                        case .unavailable(let failure):
                            Text(failure.editorMessage)
                        }
                        if !model.canMutate { Text(WeeklyUsagePromptError.readOnly.editorMessage) }
                    }
                    .font(.callout)
                    Text("Saving authorizes automatic prompts independently of peer auto-deliver and the interval schedule. Fresh usage already at or below the threshold may send immediately. Runs while Flightdeck is open and the pane is running and ready. Each observed usage cycle sends once. Edits preserve that cycle and dismiss old queued content; a fired prompt waits for the next observed reset. Remove and create again to authorize a new prompt.")
                        .font(.callout)
                    Text("Remove after delivery waits for confirmed delivery to context, not execution or a successful queue command. Pending and unconfirmed prompts remain saved. A possible draft pauses automatic delivery. Already-offered prompts cannot be recalled. Removing dismisses queued prompts; a request already accepted by Codex may still cause an empty notification turn. Delivery to context does not confirm execution.")
                        .font(.callout)
                    Text("Usage source identifies the provider and public configuration directory, not an account. Account changes in the same directory cannot be distinguished from a reset. Resets while Flightdeck is closed, missing telemetry, and ambiguous first samples may delay rearming until a provably new usage change. No prompt is sent from a guessed reset.")
                        .font(.callout)
                    if let error = model.error {
                        Text(error.editorMessage)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if model.target.originalVersion != nil {
                    Button("Remove") {
                        if model.remove() { dismiss() }
                    }
                    .disabled(!model.canMutate)
                }
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save Weekly Usage Prompt") {
                    if model.save() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canMutate)
            }
        }
        .padding(24)
        .frame(width: 640, height: 650)
        .onAppear { isPromptFocused = model.canMutate }
    }

    private var sourceDescription: String {
        switch model.target.source {
        case .claude(let configDir):
            return "Provider: Claude • Usage source: \(configDir ?? "Default Claude configuration directory")"
        case .codex(let sessionsRoot):
            return "Provider: Codex • Usage source: \(sessionsRoot)"
        }
    }
}
