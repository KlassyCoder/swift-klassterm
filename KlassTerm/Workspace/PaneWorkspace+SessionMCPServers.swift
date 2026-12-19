import Foundation

extension PaneWorkspace {
    func setSessionMCPEditorNotice(inWindow windowID: WindowID, to message: String) {
        windows.setPaneActionNotice(inWindow: windowID, to: message)
    }

    func defaultProjectForWorkstreamChooser(workstreamID: WorkstreamID, inWindow: WindowID) -> UUID? {
        guard isChooserWorkstream(workstreamID, inWindow: inWindow),
              let projectID = workstreams.defaultProjectID(for: workstreamID),
              registry.record(id: projectID) != nil else { return nil }
        return projectID
    }

    func canOpenProjectFromWorkstreamChooser(projectID: UUID, workstreamID: WorkstreamID, inWindow: WindowID) -> Bool {
        guard let project = registry.record(id: projectID) else { return false }
        return (try? workstreamChooserProject(projectID, expectedFolderPath: project.folderPath,
                                             workstreamID: workstreamID, inWindow: inWindow)) != nil
    }

    func workstreamChooserIsReadOnly() -> Bool {
        database.isReadOnly || workstreams.isReadOnly
    }

    func sessionMCPCatalogIsUnavailable() -> Bool {
        mcpServers.loadFailure != nil
    }

    /// Whether the New Pane sheet has any KlassTerm MCP server to offer: the
    /// catalog loaded and holds at least one eligible definition. Independent
    /// of the project and workstream (the chooser offers every eligible server).
    ///
    /// STUB (Amendment 3, batch F): always `true`, which is wrong for an
    /// empty, all-ineligible or unavailable catalog. Increment 6 implements it.
    func chooserMCPCatalogHasChoices() -> Bool {
        true
    }

    func chooserMCPServerChoices(projectID: UUID, workstreamID: WorkstreamID) -> [SessionMCPServerChoice] {
        guard !sessionMCPCatalogIsUnavailable(),
              registry.record(id: projectID) != nil,
              workstreams.workstreams.contains(where: { $0.id == workstreamID }) else { return [] }
        return sessionMCPServerChoices(including: [])
    }

    func chooserMCPSelectionDraft(projectID: UUID, workstreamID: WorkstreamID) -> SessionMCPSelectionDraft {
        SessionMCPSelectionDraft()
    }

    func chooserMCPInheritedDraft(projectID: UUID, workstreamID: WorkstreamID) -> SessionMCPSelectionDraft {
        inheritedMCPSelectionDraft(projectID: projectID, workstreamID: workstreamID)
    }

    /// A workstream this window's New Pane sheet may open into: the window
    /// is open, hosts it, and it exists. Both entry points (targeted and
    /// plain) use it; the targeted sheet additionally checks its own target
    /// in `effectiveSelection`.
    func isChooserWorkstream(_ workstreamID: WorkstreamID, inWindow windowID: WindowID) -> Bool {
        windows.openWindowIDs.contains(windowID)
            && windows.window(hosting: workstreamID) == windowID
            && workstreams.workstreams.contains { $0.id == workstreamID }
    }

    func openPaneFromWorkstreamChooser(
        projectID: UUID,
        expectedFolderPath: String,
        workstreamID: WorkstreamID,
        cli: CLIKind,
        draft: SessionMCPSelectionDraft,
        inWindow: WindowID
    ) -> Result<PaneID, PaneMCPSelectionError> {
        do {
            let project = try workstreamChooserProject(projectID, expectedFolderPath: expectedFolderPath,
                                                       workstreamID: workstreamID, inWindow: inWindow)
            let selection = cli.carriesConversation ? draft.selection : .inherited
            if cli.carriesConversation {
                try validateMCPSelectionDraft(draft, original: .explicit([]), projectID: projectID, workstreamID: workstreamID)
            }
            let pane = openPane(record: project, workstreamID: workstreamID, cli: cli, mcpSelection: selection)
            guard panes.contains(where: { $0.id == pane.id }) else { return .failure(.openFailed) }
            return .success(pane.id)
        } catch let error as PaneMCPSelectionError {
            return .failure(error)
        } catch {
            return .failure(.openFailed)
        }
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
        do {
            let project = try workstreamChooserProject(projectID, expectedFolderPath: expectedFolderPath,
                                                       workstreamID: workstreamID, inWindow: inWindow)
            guard let chat = openAPIChatPane(projectID: project.id, folderPath: project.folderPath,
                                             displayName: project.displayName, workstreamID: workstreamID,
                                             providerID: providerID, model: model, systemPrompt: systemPrompt)
            else { return .failure(.openFailed) }
            return .success(chat.id)
        } catch let error as PaneMCPSelectionError {
            return .failure(error)
        } catch {
            return .failure(.openFailed)
        }
    }

    func canEditSessionMCPServers(paneID: PaneID, inWindow windowID: WindowID) -> Bool {
        (try? sessionMCPEditPane(paneID: paneID, inWindow: windowID)) != nil
    }

    func beginSessionMCPEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<SessionMCPEditTarget, PaneMCPSelectionError> {
        do {
            let (pane, record) = try sessionMCPEditPane(paneID: paneID, inWindow: windowID)
            let selection = try workstreams.readMCPSelection(paneID: paneID)
            return .success(SessionMCPEditTarget(
                paneID: paneID, windowID: windowID, workstreamID: record.workstreamId,
                projectID: record.projectId, folderPath: record.folderPath, generation: pane.generation,
                sessionID: pane.claudeSessionID, lifecycle: pane.state, originalSelection: selection
            ))
        } catch let error as PaneMCPSelectionError {
            return .failure(error)
        } catch {
            return .failure(.selectionUnavailable)
        }
    }

    func sessionMCPServerChoices(for target: SessionMCPEditTarget) -> [SessionMCPServerChoice] {
        switch target.originalSelection {
        case .inherited: sessionMCPServerChoices(including: [])
        case .explicit(let ids): sessionMCPServerChoices(including: ids)
        }
    }

    func sessionMCPSelectionDraft(for target: SessionMCPEditTarget) -> SessionMCPSelectionDraft {
        switch target.originalSelection {
        case .inherited:
            return sessionMCPInheritedDraft(for: target)
        case .explicit(let ids):
            return SessionMCPSelectionDraft(selection: target.originalSelection, selectedDefinitions:
                mcpServers.servers.filter { ids.contains($0.id) }.map { sessionMCPServerChoice($0) }
            )
        }
    }

    func sessionMCPInheritedDraft(for target: SessionMCPEditTarget) -> SessionMCPSelectionDraft {
        inheritedMCPSelectionDraft(projectID: target.projectID, workstreamID: target.workstreamID)
    }

    func sessionMCPSaveTarget(forRequest target: SessionMCPEditTarget) -> SessionMCPEditTarget {
        // A fresh Codex child only learns its ID after launch. Let Save
        // retry in the same editor once that child has persisted its ID.
        guard target.sessionID == nil, target.lifecycle == .running,
              let context = try? sessionMCPEditPane(paneID: target.paneID, inWindow: target.windowID),
              context.pane.cli == .codex, let sessionID = context.pane.claudeSessionID,
              sessionID == context.record.claudeSessionId,
              matchesSessionMCPEditContext(target, pane: context.pane, record: context.record),
              let selection = try? workstreams.readMCPSelection(paneID: target.paneID),
              selection == target.originalSelection else { return target }
        return SessionMCPEditTarget(
            paneID: target.paneID, windowID: target.windowID, workstreamID: target.workstreamID,
            projectID: target.projectID, folderPath: target.folderPath, generation: target.generation,
            sessionID: sessionID, lifecycle: target.lifecycle, originalSelection: selection
        )
    }

    func applySessionMCPSelection(
        _ target: SessionMCPEditTarget,
        draft: SessionMCPSelectionDraft,
        authorization: SessionMCPRestartAuthorization
    ) -> Result<SessionMCPEditOutcome, PaneMCPSelectionError> {
        do {
            let (pane, record) = try sessionMCPEditPane(paneID: target.paneID, inWindow: target.windowID)
            guard matchesSessionMCPEditContext(target, pane: pane, record: record),
                  pane.claudeSessionID == target.sessionID else { return .failure(.staleTarget) }
            guard let current = try? workstreams.readMCPSelection(paneID: target.paneID) else {
                return .failure(.selectionUnavailable)
            }
            guard current == target.originalSelection else { return .failure(.staleTarget) }
            guard draft.selection != current else { return .success(.unchanged) }
            try validateMCPSelectionDraft(draft, original: current, projectID: target.projectID,
                                          workstreamID: target.workstreamID)

            let shouldRestart: Bool
            switch pane.state {
            case .running:
                guard target.sessionID != nil else { return .failure(.missingConversationID) }
                shouldRestart = true
            case .exited, .ioError, .preflightFailed:
                shouldRestart = target.sessionID != nil
            case .idle, .awaitingGeometry, .dormant, .resumeFailed:
                shouldRestart = false
            case .terminating:
                return .failure(.busyPane)
            case .closed:
                return .failure(.unavailablePane)
            }

            if shouldRestart, authorization == .request, sessionMCPRestartPreference?.suppressWarning != true {
                return .success(.confirmationRequired)
            }

            // The store compares the selection again inside the transaction.
            // Save and ask the existing pane owner to restart in the same turn.
            try workstreams.replaceMCPSelection(paneID: target.paneID, expected: current, selection: draft.selection)
            guard shouldRestart else { return .success(.savedForNextStart) }
            if authorization == .confirmed(hideWarning: true) {
                sessionMCPRestartPreference?.suppressWarning = true
            }
            pane.restart()
            return .success(.restartRequested)
        } catch let error as PaneMCPSelectionError {
            return .failure(error)
        } catch PaneMCPSelectionStoreError.stale {
            return .failure(.staleTarget)
        } catch {
            return .failure(.writeFailed)
        }
    }

    func affectedRunningMCPPaneIDs(scope: MCPServerScope, serverID: UUID?) -> Set<PaneID>? {
        guard let impact = try? workstreams.readMCPSelectionImpact(serverID: serverID) else { return nil }
        return mcpServers.affectedRunningPaneIDs(scope: scope, livePanes: panes, selectionImpact: impact)
    }

    private func workstreamChooserProject(
        _ projectID: UUID, expectedFolderPath: String, workstreamID: WorkstreamID, inWindow windowID: WindowID
    ) throws -> ProjectRecord {
        guard !workstreamChooserIsReadOnly() else { throw PaneMCPSelectionError.readOnly }
        guard isChooserWorkstream(workstreamID, inWindow: windowID) else {
            throw PaneMCPSelectionError.staleWorkstream
        }
        guard let project = registry.record(id: projectID), project.folderPath == expectedFolderPath else {
            throw PaneMCPSelectionError.staleProject
        }
        guard folderExists(project.folderPath) else { throw PaneMCPSelectionError.missingFolder }
        return project
    }

    private func matchesSessionMCPEditContext(_ target: SessionMCPEditTarget, pane: PaneSession, record: PaneRecord) -> Bool {
        record.workstreamId == target.workstreamID && record.projectId == target.projectID
            && record.folderPath == target.folderPath
            && pane.generation == target.generation && pane.state == target.lifecycle
    }

    private func sessionMCPEditPane(paneID: PaneID, inWindow windowID: WindowID) throws -> (pane: PaneSession, record: PaneRecord) {
        guard !database.isReadOnly, !workstreams.isReadOnly else { throw PaneMCPSelectionError.readOnly }
        guard let runtime = runtime(id: paneID) else { throw PaneMCPSelectionError.unavailablePane }
        guard case .terminal(let pane) = runtime, pane.cli.carriesConversation else {
            throw PaneMCPSelectionError.unsupportedPane
        }
        guard let record = workstreams.panesByWorkstream[pane.workstreamID]?.first(where: { $0.id == paneID }) else {
            throw PaneMCPSelectionError.unavailablePane
        }
        guard record.kind == .terminal, record.cli == pane.cli else { throw PaneMCPSelectionError.unsupportedPane }
        guard windows.openWindowIDs.contains(windowID),
              windows.window(hosting: record.workstreamId) == windowID,
              pane.projectID == record.projectId,
              pane.identity.folderPath == record.folderPath else { throw PaneMCPSelectionError.staleTarget }
        switch pane.state {
        case .terminating: throw PaneMCPSelectionError.busyPane
        case .closed: throw PaneMCPSelectionError.unavailablePane
        default: break
        }
        if pane.claudeSessionID != record.claudeSessionId {
            // Codex Start Fresh clears the live ID. The old stored ID can
            // remain until SessionStart, including after a failed start or Stop.
            guard pane.cli == .codex, pane.claudeSessionID == nil else {
                throw PaneMCPSelectionError.staleTarget
            }
            switch pane.state {
            case .running, .exited, .ioError, .preflightFailed, .dormant: break
            default: throw PaneMCPSelectionError.staleTarget
            }
        }
        return (pane, record)
    }

    private func inheritedMCPSelectionDraft(projectID: UUID?, workstreamID: WorkstreamID) -> SessionMCPSelectionDraft {
        guard !sessionMCPCatalogIsUnavailable() else { return SessionMCPSelectionDraft(selection: .inherited) }
        let definitions = MCPServerResolution.effective(mcpServers.servers, projectID: projectID, workstreamID: workstreamID)
        return SessionMCPSelectionDraft(selection: .inherited, inheritedBaseline: Set(definitions.map(\.id)),
                                        selectedDefinitions: definitions.map { sessionMCPServerChoice($0) })
    }

    private func sessionMCPServerChoices(including attachedIDs: Set<UUID>) -> [SessionMCPServerChoice] {
        let definitionLabels = mcpServers.duplicateDefinitionLabels
        return mcpServers.servers.filter { MCPServerResolution.isEligible($0) || attachedIDs.contains($0.id) }
            .map { sessionMCPServerChoice($0, definitionIDLabel: definitionLabels[$0.id]) }
            .sorted { ($0.name, $0.scopeLabel, $0.id.uuidString) < ($1.name, $1.scopeLabel, $1.id.uuidString) }
    }

    private func sessionMCPServerChoice(
        _ record: MCPServerRecord, definitionIDLabel: String? = nil
    ) -> SessionMCPServerChoice {
        SessionMCPServerChoice(
            id: record.id, name: record.name, scope: record.scope, scopeLabel: describeMCPScope(record.scope),
            isEligible: MCPServerResolution.isEligible(record), updatedAt: record.updatedAt,
            definitionIDLabel: definitionIDLabel
        )
    }

    private func validateMCPSelectionDraft(
        _ draft: SessionMCPSelectionDraft, original: PaneMCPSelection, projectID: UUID?, workstreamID: WorkstreamID
    ) throws {
        if draft.selection == .inherited || draft.inheritedBaseline != nil {
            guard !sessionMCPCatalogIsUnavailable() else { throw PaneMCPSelectionError.catalogUnavailable }
            guard let expected = draft.inheritedBaseline else { throw PaneMCPSelectionError.staleDraft }
            let live = MCPServerResolution.effective(mcpServers.servers, projectID: projectID, workstreamID: workstreamID)
            guard Set(live.map(\.id)) == expected else { throw PaneMCPSelectionError.staleDraft }
            let preview = draft.selection == .inherited ? draft.selectedDefinitions : draft.inheritedDefinitions
            if let preview {
                try validateMCPDefinitionPreviews(preview, live: live)
            }
        }
        guard case .explicit(let ids) = draft.selection else { return }
        guard ids.count <= MCPServerLimits.maxServers else { throw PaneMCPSelectionError.ineligibleSelection }
        guard !ids.isEmpty else { return }
        guard !sessionMCPCatalogIsUnavailable() else { throw PaneMCPSelectionError.catalogUnavailable }

        let liveDefinitions = mcpServers.servers.filter { ids.contains($0.id) }
        guard liveDefinitions.count == ids.count else { throw PaneMCPSelectionError.staleDraft }
        try validateMCPDefinitionPreviews(draft.selectedDefinitions, live: liveDefinitions)
        let retained: Set<UUID>
        switch original {
        case .inherited: retained = []
        case .explicit(let attached): retained = attached
        }
        var names: Set<String> = []
        for record in liveDefinitions {
            guard MCPServerResolution.isEligible(record)
                    || (!record.isEnabled && retained.contains(record.id)
                        && MCPServerResolution.isSupportedDefinition(record)),
                  names.insert(record.name).inserted else { throw PaneMCPSelectionError.ineligibleSelection }
        }
    }

    private func validateMCPDefinitionPreviews(
        _ definitions: [SessionMCPServerChoice], live: [MCPServerRecord]
    ) throws {
        guard definitions.count == live.count, Set(definitions.map(\.id)).count == definitions.count else {
            throw PaneMCPSelectionError.staleDraft
        }
        let previews = Dictionary(uniqueKeysWithValues: definitions.map { ($0.id, $0) })
        for record in live {
            // Deleting a project can change membership without updating the
            // definition revision. Renaming a project only changes the label.
            guard let preview = previews[record.id], preview.name == record.name,
                  preview.scope == record.scope,
                  preview.updatedAt == record.updatedAt,
                  preview.isEligible == MCPServerResolution.isEligible(record) else {
                throw PaneMCPSelectionError.staleDraft
            }
        }
    }
}
