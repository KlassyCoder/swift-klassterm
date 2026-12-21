import SwiftUI

struct ClaudeAutoCompactionEditorSheet: View {
    let model: ClaudeAutoCompactionEditorModel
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
            Text("Claude Code auto-compact window, from 100000 through 1000000 tokens. Claude Code compacts shortly before the window fills: a 400000-token window compacts at about 367000 tokens. The window is capped at the model's context window.")
                .font(.callout)
            Text("Use Claude Default follows Claude Code's own settings, such as /autocompact and autoCompactWindow, without a KlassTerm override.")
                .font(.callout)
            Text("Saving restarts this session immediately, including during a turn. Inactive panes save for their next Resume; panes without a saved conversation ID save for their next start.")
                .font(.callout)
            Text("While this override is set, a CLAUDE_CODE_AUTO_COMPACT_WINDOW variable from KlassTerm's Environment settings is not passed to this pane. The same variable set in Claude Code's own settings still takes precedence, and the window has no effect when Claude Code's auto-compact is turned off. Requires Claude Code 2.1.221 or later.")
                .font(.callout)
            Text("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, set in KlassTerm's Environment settings or in Claude Code's own settings, still applies and can make Claude Code compact earlier inside this window, even below 100000 tokens.")
                .font(.callout)
            if let error = model.error {
                Text(error.editorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Use Claude Default") {
                    if model.useClaudeDefault() { dismiss() }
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
