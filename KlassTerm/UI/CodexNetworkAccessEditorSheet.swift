import SwiftUI

struct CodexNetworkAccessEditorSheet: View {
    let model: CodexNetworkAccessEditorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Text("Codex Network Access")
                .font(.headline)
            Text(model.target.displayName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.target.displayName)
            Picker("Network Access", selection: $model.selection) {
                Text(CodexNetworkAccessPolicy.defaultChoiceLabel(model.target.defaultMode))
                    .tag(CodexNetworkAccessPaneSetting.useDefault)
                Text("On")
                    .tag(CodexNetworkAccessPaneSetting.on)
                Text("Off")
                    .tag(CodexNetworkAccessPaneSetting.off)
            }
            .pickerStyle(.radioGroup)
            .accessibilityLabel("Network Access")
            if let line = model.currentSessionLine {
                Text(line)
                    .font(.callout)
            }
            Text("Applies only while Codex runs in its workspace-write sandbox. It has no effect in read-only mode, which Codex uses for folders you have not trusted, or in full-access mode, and Codex ignores it when your Codex configuration uses default_permissions.")
                .font(.callout)
            Text("On and Off override sandbox_workspace_write.network_access from your Codex config.toml and from a project's .codex/config.toml. Default follows the KlassTerm default in Settings > Codex.")
                .font(.callout)
            Text("On and Off start Codex with --no-daemon, so this pane does not use Codex's shared background server. If that server still owns this conversation, the first resume can be blocked until it releases it.")
                .font(.callout)
            Text("Saving restarts this session immediately, including during a turn. Inactive panes save for their next Resume; panes without a saved conversation ID save for their next start.")
                .font(.callout)
            if let error = model.error {
                Text(error.editorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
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
    }
}
