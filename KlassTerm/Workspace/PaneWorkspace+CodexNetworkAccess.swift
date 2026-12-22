import Foundation

// STUB (I1): signatures from the Codex Network Access plan. `begin` returns a
// sentinel target without reading anything, `apply` reports a deferred save
// without writing, and the notice setter does nothing. I4 replaces them.

extension PaneWorkspace {
    /// Opening failures belong to the window that requested the editor.
    /// STUB: sets nothing.
    func setCodexNetworkAccessEditorNotice(inWindow windowID: WindowID, to message: String) {
    }

    /// STUB: `.success` with `generation: Int.max`, `displayName: "STUB"`,
    /// `originalSetting: .off`, and no store or registry reads.
    func beginCodexNetworkAccessEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<CodexNetworkAccessEditTarget, CodexNetworkAccessError> {
        .success(CodexNetworkAccessEditTarget(
            id: UUID(),
            paneID: paneID,
            windowID: windowID,
            generation: Int.max,
            sessionID: nil,
            originalSetting: .off,
            displayName: "STUB"
        ))
    }

    /// STUB: `.success(.savedForNextStart(.missingConversationID))` with no
    /// write, no signal and no spawn.
    func applyCodexNetworkAccess(
        _ target: CodexNetworkAccessEditTarget,
        setting: CodexNetworkAccessPaneSetting
    ) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError> {
        .success(.savedForNextStart(.missingConversationID))
    }
}
