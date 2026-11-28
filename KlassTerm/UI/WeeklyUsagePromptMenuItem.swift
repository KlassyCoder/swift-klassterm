import SwiftUI

struct WeeklyUsagePromptMenuItem: View {
    let paneID: PaneID
    let cli: CLIKind?
    let status: WeeklyUsagePromptStatus
    let onOpen: (PaneID) -> Void

    var body: some View {
        if cli == .claude || cli == .codex {
            Button(title) {
                onOpen(paneID)
            }
        }
    }

    private var title: String {
        switch status {
        case .none: return "Weekly Usage Prompt: None…"
        case .armed: return "Weekly Usage Prompt: Armed…"
        case .fired: return "Weekly Usage Prompt: Fired…"
        case .unavailable: return "Weekly Usage Prompt: Unavailable…"
        }
    }
}
