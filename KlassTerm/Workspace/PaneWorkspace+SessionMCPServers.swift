import Foundation

extension PaneWorkspace {
    func defaultProjectForWorkstreamChooser(workstreamID: WorkstreamID, inWindow: WindowID) -> UUID? {
        nil
    }

    func canOpenProjectFromWorkstreamChooser(projectID: UUID, workstreamID: WorkstreamID, inWindow: WindowID) -> Bool {
        false
    }

    func chooserMCPServerChoices(projectID: UUID, workstreamID: WorkstreamID) -> [SessionMCPServerChoice] {
        []
    }

    func openPaneFromWorkstreamChooser(
        projectID: UUID,
        expectedFolderPath: String,
        workstreamID: WorkstreamID,
        cli: CLIKind,
        draft: SessionMCPSelectionDraft,
        inWindow: WindowID
    ) -> Result<PaneID, PaneMCPSelectionError> {
        .failure(.chooserStub)
    }

    func openAPIChatFromWorkstreamChooser(
        projectID: UUID,
        expectedFolderPath: String,
        workstreamID: WorkstreamID,
        providerID: UUID?,
        model: String,
        systemPrompt: String?,
        inWindow: WindowID
    ) -> Result<PaneID, PaneMCPSelectionError> {
        .failure(.chooserStub)
    }

    func beginSessionMCPEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<SessionMCPEditTarget, PaneMCPSelectionError> {
        .failure(.editorStub)
    }

    func applySessionMCPSelection(
        _ target: SessionMCPEditTarget,
        draft: SessionMCPSelectionDraft,
        authorization: SessionMCPRestartAuthorization
    ) -> Result<SessionMCPEditOutcome, PaneMCPSelectionError> {
        .failure(.editorStub)
    }

    func affectedRunningMCPPaneIDs(scope: MCPServerScope, serverID: UUID?) -> Set<PaneID>? {
        nil
    }
}
