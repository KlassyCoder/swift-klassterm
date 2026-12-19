import SwiftUI

/// The New Pane sheet's MCP server picker: edits a copy of the sheet's
/// draft for one (project, workstream) context and hands it back on Done.
/// Persists nothing; Open in the New Pane sheet does.
struct NewPaneMCPServersSheet: View {
    let workspace: PaneWorkspace
    let seed: NewPaneMCPEditorSeed
    let projectName: String
    /// Why the edit can no longer be applied (context or catalog changed), or nil.
    let blockingMessage: String?
    /// Applies the copy; returns a refusal message, or nil when applied.
    let onDone: (SessionMCPSelectionDraft, [SessionMCPServerChoice]) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var draft: SessionMCPSelectionDraft
    @State private var choices: [SessionMCPServerChoice]
    @State private var doneRefusal: String?

    init(
        workspace: PaneWorkspace,
        seed: NewPaneMCPEditorSeed,
        projectName: String,
        blockingMessage: String?,
        onDone: @escaping (SessionMCPSelectionDraft, [SessionMCPServerChoice]) -> String?
    ) {
        self.workspace = workspace
        self.seed = seed
        self.projectName = projectName
        self.blockingMessage = blockingMessage
        self.onDone = onDone
        _draft = State(initialValue: seed.draft)
        _choices = State(initialValue: seed.choices)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MCP Servers").font(.headline)
            Text(projectName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(projectName)
            SessionMCPServerChecklist(choices: choices, draft: $draft, catalogUnavailable: catalogUnavailable)
            if let message = NewPaneSheetModel.pickerRefusalLine(blockingMessage: blockingMessage, doneRefusal: doneRefusal, catalogUnavailable: catalogUnavailable) {
                Text(message)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Reset to Inherited") {
                    draft = workspace.chooserMCPInheritedDraft(projectID: seed.context.projectID, workstreamID: seed.context.workstreamID)
                    choices = workspace.chooserMCPServerChoices(projectID: seed.context.projectID, workstreamID: seed.context.workstreamID)
                }
                .disabled(!NewPaneSheetModel.canResetToInherited(draft: draft, catalogUnavailable: catalogUnavailable, isBlocked: blockingMessage != nil))
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") {
                    if let refusal = onDone(draft, choices) {
                        doneRefusal = refusal
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(blockingMessage != nil)
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private var catalogUnavailable: Bool {
        workspace.sessionMCPCatalogIsUnavailable()
    }
}
