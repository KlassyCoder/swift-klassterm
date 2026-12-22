import Foundation

extension PaneWorkspace {
    /// Opening failures belong to the window that requested the editor.
    func setClaudeAutoCompactionEditorNotice(inWindow windowID: WindowID, to message: String) {
        windows.setPaneActionNotice(inWindow: windowID, to: message)
    }

    func beginClaudeAutoCompactionEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<ClaudeAutoCompactionEditTarget, ClaudeAutoCompactionError> {
        do {
            let (pane, record) = try claudeAutoCompactionTarget(paneID: paneID, inWindow: windowID)
            // An invalid stored cell opens a flagged target so it can be repaired.
            let windowTokens: Int64?
            let invalidLiteral: String?
            switch try claudeAutoCompactionStore.readStoredSetting(paneID: paneID) {
            case .none:
                (windowTokens, invalidLiteral) = (nil, nil)
            case .valid(let value):
                (windowTokens, invalidLiteral) = (value, nil)
            case .invalid(let literal):
                (windowTokens, invalidLiteral) = (nil, literal)
            }
            return .success(ClaudeAutoCompactionEditTarget(
                id: UUID(),
                paneID: paneID,
                windowID: windowID,
                generation: pane.generation,
                sessionID: record.claudeSessionId,
                originalWindowTokens: windowTokens,
                displayName: record.displayName,
                invalidStoredLiteral: invalidLiteral
            ))
        } catch let error as ClaudeAutoCompactionError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    func applyClaudeAutoCompaction(
        _ target: ClaudeAutoCompactionEditTarget,
        windowTokens: Int64?
    ) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError> {
        do {
            let (pane, record) = try claudeAutoCompactionTarget(
                paneID: target.paneID, inWindow: target.windowID
            )
            guard pane.generation == target.generation,
                  pane.claudeSessionID == target.sessionID,
                  record.claudeSessionId == target.sessionID else {
                throw ClaudeAutoCompactionError.staleTarget
            }
            if let windowTokens, !ClaudeAutoCompactionPolicy.windowRange.contains(windowTokens) {
                throw ClaudeAutoCompactionError.outOfRange
            }

            let outcome: ClaudeAutoCompactionApplyOutcome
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
                throw ClaudeAutoCompactionError.staleTarget
            }

            // The transaction compares both durable identities. Keep validation,
            // persistence and the existing restart request synchronous, so no
            // feature-owned task can revive a pane after a later close or stop.
            if let literal = target.invalidStoredLiteral {
                try claudeAutoCompactionStore.replaceInvalidOverride(
                    paneID: target.paneID,
                    windowTokens: windowTokens,
                    expectedStoredLiteral: literal,
                    expectedSessionID: target.sessionID
                )
            } else {
                // An unflagged target saw a readable cell, so an invalid one now
                // means it changed while the editor was open: reopen, not repair.
                do {
                    try claudeAutoCompactionStore.setOverride(
                        paneID: target.paneID,
                        windowTokens: windowTokens,
                        expectedWindowTokens: target.originalWindowTokens,
                        expectedSessionID: target.sessionID
                    )
                } catch ClaudeAutoCompactionError.invalidStoredValue {
                    throw ClaudeAutoCompactionError.staleTarget
                }
            }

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
        } catch let error as ClaudeAutoCompactionError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    /// Resolve the active runtime and its authoritative owner independently;
    /// neither a captured session nor another window's selection is authority.
    private func claudeAutoCompactionTarget(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) throws -> (PaneSession, PaneRecord) {
        guard !database.isReadOnly, !workstreams.isReadOnly else {
            throw ClaudeAutoCompactionError.readOnly
        }
        guard let runtime = runtime(id: paneID) else {
            throw ClaudeAutoCompactionError.paneGone
        }
        guard case .terminal(let pane) = runtime, pane.cli == .claude else {
            throw ClaudeAutoCompactionError.unsupportedPane
        }
        guard let record = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 })
            .first(where: { $0.id == paneID }) else {
            throw ClaudeAutoCompactionError.paneGone
        }
        guard record.kind == .terminal, record.cli == .claude else {
            throw ClaudeAutoCompactionError.unsupportedPane
        }
        switch pane.state {
        case .closed:
            throw ClaudeAutoCompactionError.paneGone
        case .terminating:
            throw ClaudeAutoCompactionError.staleTarget
        default:
            break
        }
        guard windows.openWindowIDs.contains(windowID),
              windows.window(hosting: record.workstreamId) == windowID,
              pane.workstreamID == record.workstreamId,
              pane.claudeSessionID == record.claudeSessionId else {
            throw ClaudeAutoCompactionError.staleTarget
        }
        return (pane, record)
    }
}
