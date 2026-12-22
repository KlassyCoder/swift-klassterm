import SwiftUI

struct CodexNetworkAccessMenuItem: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let onOpen: (PaneID) -> Void

    var body: some View {
        if case .terminal(let session)? = workspace.runtime(id: paneID), session.cli == .codex {
            Button("Codex Network Access…") {
                onOpen(paneID)
            }
        }
    }
}
