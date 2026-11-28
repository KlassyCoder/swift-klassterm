import Foundation

/// Workstream Close and Project Manager, slice D (plan section 5.4, row
/// P19): what deleting one project does, counted when the confirmation is
/// presented. `PaneWorkspace.projectDeletionImpact(id:)` builds it.
///
/// Its own file rather than `PaneWorkspace.swift` (where section 5.4 lists
/// it): `PaneWorkspaceMemberLivenessScanTests` reads every 4-space-indented
/// declaration in that file as a `PaneWorkspace` member, so these stored
/// properties would each need a dotted use elsewhere.
///
/// What deleting a project would do, for the confirmation dialog. Every
/// count is scoped to THIS project only (never global, never another
/// project's).
struct ProjectDeletionImpact: Equatable {
    let projectName: String
    /// Pane ROWS with this `projectId` - a dormant restored pane counts.
    let savedPaneCount: Int
    /// LIVE panes with this `projectID` in `.running` - a dormant one does
    /// not count here even though it counts in `savedPaneCount`.
    let runningPaneCount: Int
    let variableCount: Int
    let secureVariableCount: Int
    let hasDisplayProfile: Bool
    /// The branch of a non-`.removed` worktree record at this project's
    /// folder, or `nil` when none exists (a `.removed` record at the same
    /// path is ignored - a worktree it used to be, not one it still is).
    let worktreeBranch: String?
    /// Definitions whose last project assignment is removed, deleting them.
    var mcpServerCount: Int = 0
    /// Shared definitions detached here and retained for their other projects.
    var mcpSharedServerCount: Int = 0

    /// Plan section 5.4's four worked examples, pinned verbatim by
    /// `ProjectManagementTests.theConfirmationMessageLiterals`. A plain
    /// `String` (no thousands separator); each sentence appears only when
    /// its count is non-zero or its flag is set, joined by one space.
    var confirmationMessage: String {
        var sentences: [String] = [
            "Removes \u{201C}\(projectName)\u{201D} from Flightdeck.",
            "The folder on disk is not touched.",
        ]
        if savedPaneCount > 0 {
            let paneWord = savedPaneCount == 1 ? "pane" : "panes"
            let stayVerb = savedPaneCount == 1 ? "stays" : "stay"
            let keepVerb = savedPaneCount == 1 ? "keeps" : "keep"
            let possessive = savedPaneCount == 1 ? "its" : "their"
            let runningClause = runningPaneCount > 0 ? " (\(runningPaneCount) running)" : ""
            sentences.append("\(savedPaneCount) \(paneWord) opened from it \(stayVerb) open\(runningClause) and \(keepVerb) \(possessive) folder.")
        }
        if variableCount > 0 {
            let variableWord = variableCount == 1 ? "variable" : "variables"
            let verb = variableCount == 1 ? "is" : "are"
            sentences.append("\(variableCount) environment \(variableWord) scoped to it \(verb) deleted.")
        }
        if secureVariableCount > 0 {
            let verb = secureVariableCount == 1 ? "is" : "are"
            let possessive = secureVariableCount == 1 ? "its" : "their"
            let itemWord = secureVariableCount == 1 ? "item" : "items"
            sentences.append("\(secureVariableCount) \(verb) secure; \(possessive) Keychain \(itemWord) \(verb) deleted too.")
        }
        if mcpServerCount > 0 {
            let serverWord = mcpServerCount == 1 ? "MCP server" : "MCP servers"
            let verb = mcpServerCount == 1 ? "is" : "are"
            sentences.append("\(mcpServerCount) \(serverWord) scoped to it \(verb) deleted.")
        }
        if mcpSharedServerCount > 0 {
            let serverWord = mcpSharedServerCount == 1 ? "server" : "servers"
            let verb = mcpSharedServerCount == 1 ? "is" : "are"
            let possessive = mcpSharedServerCount == 1 ? "its" : "their"
            sentences.append("\(mcpSharedServerCount) shared MCP \(serverWord) \(verb) unassigned from this project and kept for \(possessive) other projects.")
        }
        if hasDisplayProfile {
            sentences.append("Its display profile assignment is removed.")
        }
        if let worktreeBranch {
            sentences.append("Its worktree on branch \(worktreeBranch) is not removed; manage it from Manage Worktrees.")
        }
        return sentences.joined(separator: " ")
    }
}
