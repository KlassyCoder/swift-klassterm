import SwiftUI

struct CodexAutoCompactionEditorSheet: View {
    let model: CodexAutoCompactionEditorModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isTokenFieldFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Auto-Compaction Threshold")
                .font(.headline)
            Text(model.target.displayName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.target.displayName)
            HStack {
                Text("Tokens")
                TextField("", text: $model.tokenText)
                    .accessibilityLabel("Tokens")
                    .textFieldStyle(.roundedBorder)
                    .focused($isTokenFieldFocused)
            }
            Text("Use Codex Default follows Codex configuration and model defaults, without a Flightdeck override.")
                .font(.callout)
            Text("Saving restarts this session immediately, including during a turn. Inactive panes save for their next Resume; panes without a saved conversation ID save for their next start.")
                .font(.callout)
            Text("Codex may still have this conversation open in its background server. If Codex asks you to close it elsewhere, the saved limit will apply after that owner releases it.")
                .font(.callout)
            if let error = model.error {
                Text(error.editorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Use Codex Default") {
                    if model.useCodexDefault() { dismiss() }
                }
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save & Restart") {
                    if model.save() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { isTokenFieldFocused = true }
    }
}
