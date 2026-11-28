import SwiftUI

struct PromptScheduleMenuItem: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let onOpen: (PaneID) -> Void

    var body: some View {
        if case .terminal(let session)? = workspace.runtime(id: paneID),
           session.cli == .claude || session.cli == .codex {
            let status = workspace.promptScheduleEditorStatus(paneID: paneID)
            Button(title(for: status)) {
                onOpen(paneID)
            }
        }
    }

    private func title(for status: PromptScheduleStatus) -> String {
        switch status {
        case .none: return "Prompt Schedule: None…"
        case .active: return "Prompt Schedule: Active…"
        case .ended: return "Prompt Schedule: Ended…"
        case .unavailable: return "Prompt Schedule: Unavailable…"
        }
    }
}
