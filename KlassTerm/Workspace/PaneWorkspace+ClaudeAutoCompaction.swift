import Foundation

// I1 STUB (Claude auto-compaction plan, Step 5). No reads, no writes, no
// notices; increment I4 replaces these bodies.

extension PaneWorkspace {
    /// STUB: no-op.
    func setClaudeAutoCompactionEditorNotice(inWindow windowID: WindowID, to message: String) {}

    /// STUB: a target built from sentinel fields, with no resolver or store read.
    func beginClaudeAutoCompactionEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<ClaudeAutoCompactionEditTarget, ClaudeAutoCompactionError> {
        .success(ClaudeAutoCompactionEditTarget(
            id: UUID(),
            paneID: paneID,
            windowID: windowID,
            generation: Int.max,
            sessionID: nil,
            originalWindowTokens: Int64.max,
            displayName: "STUB"
        ))
    }

    /// STUB: no write, no restart, no notice.
    func applyClaudeAutoCompaction(
        _ target: ClaudeAutoCompactionEditTarget,
        windowTokens: Int64?
    ) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError> {
        .success(.savedForNextStart(.missingConversationID))
    }
}
