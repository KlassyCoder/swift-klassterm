import SwiftUI

/// The New Pane sheet's MCP server picker: edits a copy of the sheet's
/// draft for one (project, workstream) context and hands it back on Done.
/// Persists nothing; Open in the New Pane sheet does.
///
/// Test-first stub: the real initialiser, storing its arguments, and an
/// empty body. The implementer replaces it with the picker.
struct NewPaneMCPServersSheet: View {
    let workspace: PaneWorkspace
    let seed: NewPaneMCPEditorSeed
    let projectName: String
    /// Why the edit can no longer be applied (context or catalog changed), or nil.
    let blockingMessage: String?
    /// Applies the copy; returns a refusal message, or nil when applied.
    let onDone: (SessionMCPSelectionDraft, [SessionMCPServerChoice]) -> String?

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
    }

    var body: some View {
        EmptyView()
    }
}
