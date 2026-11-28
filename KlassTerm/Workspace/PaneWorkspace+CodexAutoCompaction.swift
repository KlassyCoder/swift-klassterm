import Foundation

extension PaneWorkspace {
    /// Opening failures belong to the window that requested the editor.
    func setCodexAutoCompactionEditorNotice(inWindow windowID: WindowID, to message: String) {
        windows.setPaneActionNotice(inWindow: windowID, to: message)
    }

    func beginCodexAutoCompactionEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<CodexAutoCompactionEditTarget, CodexAutoCompactionError> {
        do {
            let (pane, record) = try codexAutoCompactionTarget(paneID: paneID, inWindow: windowID)
            let tokenLimit = try codexAutoCompactionStore.readOverride(paneID: paneID)
            return .success(CodexAutoCompactionEditTarget(
                id: UUID(),
                paneID: paneID,
                windowID: windowID,
                generation: pane.generation,
                sessionID: record.claudeSessionId,
                originalTokenLimit: tokenLimit,
                displayName: record.displayName
            ))
        } catch let error as CodexAutoCompactionError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    func applyCodexAutoCompaction(
        _ target: CodexAutoCompactionEditTarget,
        tokenLimit: Int64?
    ) -> Result<CodexAutoCompactionApplyOutcome, CodexAutoCompactionError> {
        do {
            let (pane, record) = try codexAutoCompactionTarget(
                paneID: target.paneID, inWindow: target.windowID
            )
            guard pane.generation == target.generation,
                  pane.claudeSessionID == target.sessionID,
                  record.claudeSessionId == target.sessionID else {
                throw CodexAutoCompactionError.staleTarget
            }
            if let tokenLimit, tokenLimit <= 0 {
                throw CodexAutoCompactionError.outOfRange
            }

            let outcome: CodexAutoCompactionApplyOutcome
            switch pane.state {
            case .dormant, .resumeFailed:
                outcome = .savedForNextStart(.inactivePane)
            case .idle, .awaitingGeometry:
                outcome = .savedForNextStart(.beforeFirstStart)
            case .running, .exited, .ioError, .preflightFailed:
                outcome = target.sessionID == nil
                    ? .savedForNextStart(.missingConversationID)
                    : .restarted
            case .terminating, .closed:
                // The shared resolver refuses these before any setting write.
                throw CodexAutoCompactionError.staleTarget
            }

            // The transaction compares both durable identities. Keep validation,
            // persistence and the existing restart request synchronous, so no
            // feature-owned task can revive a pane after a later close or stop.
            try codexAutoCompactionStore.setOverride(
                paneID: target.paneID,
                tokenLimit: tokenLimit,
                expectedTokenLimit: target.originalTokenLimit,
                expectedSessionID: target.sessionID
            )

            let notice: String?
            switch outcome {
            case .restarted:
                pane.restart()
                notice = nil
            case .savedForNextStart(.inactivePane):
                notice = "Auto-compaction setting saved for the next Resume."
            case .savedForNextStart(.beforeFirstStart):
                notice = "Auto-compaction setting saved for this pane's first start."
            case .savedForNextStart(.missingConversationID):
                notice = "Auto-compaction setting saved for the next start. This pane has no saved conversation ID, so it was not restarted."
            }
            windows.setPaneActionNotice(inWindow: target.windowID, to: notice)
            return .success(outcome)
        } catch let error as CodexAutoCompactionError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    /// Resolve the active runtime and its authoritative owner independently;
    /// neither a captured session nor another window's selection is authority.
    private func codexAutoCompactionTarget(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) throws -> (PaneSession, PaneRecord) {
        guard !database.isReadOnly, !workstreams.isReadOnly else {
            throw CodexAutoCompactionError.readOnly
        }
        guard let runtime = runtime(id: paneID) else {
            throw CodexAutoCompactionError.paneGone
        }
        guard case .terminal(let pane) = runtime, pane.cli == .codex else {
            throw CodexAutoCompactionError.unsupportedPane
        }
        guard let record = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 })
            .first(where: { $0.id == paneID }) else {
            throw CodexAutoCompactionError.paneGone
        }
        guard record.kind == .terminal, record.cli == .codex else {
            throw CodexAutoCompactionError.unsupportedPane
        }
        switch pane.state {
        case .closed:
            throw CodexAutoCompactionError.paneGone
        case .terminating:
            throw CodexAutoCompactionError.staleTarget
        default:
            break
        }
        guard windows.openWindowIDs.contains(windowID),
              windows.window(hosting: record.workstreamId) == windowID,
              pane.workstreamID == record.workstreamId,
              pane.claudeSessionID == record.claudeSessionId else {
            throw CodexAutoCompactionError.staleTarget
        }
        return (pane, record)
    }
}
