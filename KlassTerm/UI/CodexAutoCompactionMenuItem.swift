import SwiftUI

struct CodexAutoCompactionMenuItem: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let onOpen: (PaneID) -> Void

    var body: some View {
        if case .terminal(let session)? = workspace.runtime(id: paneID), session.cli == .codex {
            Button("Set Auto-Compaction Threshold…") {
                onOpen(paneID)
            }
        }
    }
}
