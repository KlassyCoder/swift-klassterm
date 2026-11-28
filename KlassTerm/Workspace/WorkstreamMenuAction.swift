import Foundation

/// Workstream Close and Project Manager, slice B (plan section 4.2, Amendment
/// 1 section 11.3): the one action model a workstream header's ellipsis menu
/// and its right-click menu both render (the `PaneAction` precedent).
///
/// Slice B emits every case but `close` from `groups(hasDormantPane:)`;
/// slice C adds `close` to the middle group, beside `moveToNewWindow`.
nonisolated enum WorkstreamMenuAction: CaseIterable, Equatable, Sendable {
    case rename, defaultProject, newPane, newWorktreePane, resume
    case newClaudePane, newCodexPane, newTerminalPane
    case moveToNewWindow, close, delete

    /// The decided title (plan section 4.2, Amendment 1 section 11.3).
    var title: String {
        switch self {
        case .rename: return "Rename\u{2026}"
        case .defaultProject: return "Default Project"
        case .newPane: return "New Pane\u{2026}"
        case .newWorktreePane: return "New Worktree Pane\u{2026}"
        case .resume: return "Resume Workstream"
        case .newClaudePane: return "New Claude Pane"
        case .newCodexPane: return "New Codex Pane"
        case .newTerminalPane: return "New Terminal Pane"
        case .moveToNewWindow: return "Move to New Window"
        case .close: return "Close Workstream"
        case .delete: return "Delete Workstream"
        }
    }

    /// The header menu's groups, in order, with a divider between
    /// consecutive groups. `resume` appears only when the workstream holds a
    /// dormant or resume-failed pane.
    ///
    /// Slice C adds `.close` to the middle group, beside `.moveToNewWindow`.
    static func groups(hasDormantPane: Bool, hasDefaultProject: Bool = false) -> [[WorkstreamMenuAction]] {
        var first: [WorkstreamMenuAction] = [.rename, .defaultProject, .newPane, .newWorktreePane]
        if hasDormantPane {
            first.append(.resume)
        }
        var groups = [first]
        if hasDefaultProject {
            groups.append([.newClaudePane, .newCodexPane, .newTerminalPane])
        }
        groups.append([.moveToNewWindow, .close])
        groups.append([.delete])
        return groups
    }
}
