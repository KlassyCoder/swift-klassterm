import Foundation

extension PaneWorkspace {
    /// Opening failures belong to the window that requested the editor.
    func setCodexNetworkAccessEditorNotice(inWindow windowID: WindowID, to message: String) {
        windows.setPaneActionNotice(inWindow: windowID, to: message)
    }

    func beginCodexNetworkAccessEdit(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) -> Result<CodexNetworkAccessEditTarget, CodexNetworkAccessError> {
        do {
            let (pane, record) = try codexNetworkAccessTarget(paneID: paneID, inWindow: windowID)
            // An invalid stored cell opens a flagged target so it can be repaired.
            let setting: CodexNetworkAccessPaneSetting?
            let invalidLiteral: String?
            switch try codexNetworkAccessStore.readPaneSetting(paneID: paneID) {
            case .valid(let value):
                (setting, invalidLiteral) = (value, nil)
            case .invalid(let literal):
                (setting, invalidLiteral) = (nil, literal)
            }
            // The global is display only, so an invalid or unreadable one
            // never refuses the editor (D7).
            let defaultMode: CodexNetworkAccessMode?
            if case .valid(let mode)? = try? codexNetworkAccessStore.readDefault() {
                defaultMode = mode
            } else {
                defaultMode = nil
            }
            return .success(CodexNetworkAccessEditTarget(
                id: UUID(),
                paneID: paneID,
                windowID: windowID,
                generation: pane.generation,
                sessionID: record.claudeSessionId,
                originalSetting: setting,
                displayName: record.displayName,
                invalidStoredLiteral: invalidLiteral,
                defaultMode: defaultMode,
                // The record survives exit and stop for the count; the sheet's
                // launched line describes a live child only.
                launched: pane.state == .running ? pane.launchedCodexNetworkAccess : nil
            ))
        } catch let error as CodexNetworkAccessError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    func applyCodexNetworkAccess(
        _ target: CodexNetworkAccessEditTarget,
        setting: CodexNetworkAccessPaneSetting
    ) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError> {
        do {
            let (pane, record) = try codexNetworkAccessTarget(
                paneID: target.paneID, inWindow: target.windowID
            )
            guard pane.generation == target.generation,
                  pane.claudeSessionID == target.sessionID,
                  record.claudeSessionId == target.sessionID else {
                throw CodexNetworkAccessError.staleTarget
            }

            let outcome: CodexNetworkAccessApplyOutcome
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
                throw CodexNetworkAccessError.staleTarget
            }

            // The transaction compares both durable identities. Keep validation,
            // persistence and the existing restart request synchronous, so no
            // feature-owned task can revive a pane after a later close or stop.
            if let literal = target.invalidStoredLiteral {
                try codexNetworkAccessStore.replaceInvalidPaneSetting(
                    paneID: target.paneID,
                    setting,
                    expectedStoredLiteral: literal,
                    expectedSessionID: target.sessionID
                )
            } else if let original = target.originalSetting {
                // An unflagged target saw a readable cell, so an invalid one now
                // means it changed while the editor was open: reopen, not repair.
                do {
                    try codexNetworkAccessStore.setPaneSetting(
                        paneID: target.paneID,
                        setting,
                        expected: original,
                        expectedSessionID: target.sessionID
                    )
                } catch CodexNetworkAccessError.invalidStoredValue {
                    throw CodexNetworkAccessError.staleTarget
                }
            } else {
                // A target is flagged or carries an original setting; neither
                // means it was not built by begin.
                throw CodexNetworkAccessError.staleTarget
            }

            let notice: String?
            switch outcome {
            case .restarted:
                pane.restart()
                notice = nil
            case .savedForNextStart(.inactivePane):
                notice = "Codex network access saved for the next Resume."
            case .savedForNextStart(.beforeFirstStart):
                notice = "Codex network access saved for this pane's first start."
            case .savedForNextStart(.missingConversationID):
                notice = "Codex network access saved for the next start. This pane has no saved conversation ID, so it was not restarted."
            }
            windows.setPaneActionNotice(inWindow: target.windowID, to: notice)
            return .success(outcome)
        } catch let error as CodexNetworkAccessError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed)
        }
    }

    /// Resolve the active runtime and its authoritative owner independently;
    /// neither a captured session nor another window's selection is authority.
    private func codexNetworkAccessTarget(
        paneID: PaneID,
        inWindow windowID: WindowID
    ) throws -> (PaneSession, PaneRecord) {
        guard !database.isReadOnly, !workstreams.isReadOnly else {
            throw CodexNetworkAccessError.readOnly
        }
        guard let runtime = runtime(id: paneID) else {
            throw CodexNetworkAccessError.paneGone
        }
        guard case .terminal(let pane) = runtime, pane.cli == .codex else {
            throw CodexNetworkAccessError.unsupportedPane
        }
        guard let record = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 })
            .first(where: { $0.id == paneID }) else {
            throw CodexNetworkAccessError.paneGone
        }
        guard record.kind == .terminal, record.cli == .codex else {
            throw CodexNetworkAccessError.unsupportedPane
        }
        switch pane.state {
        case .closed:
            throw CodexNetworkAccessError.paneGone
        case .terminating:
            throw CodexNetworkAccessError.staleTarget
        default:
            break
        }
        guard windows.openWindowIDs.contains(windowID),
              windows.window(hosting: record.workstreamId) == windowID,
              pane.workstreamID == record.workstreamId,
              pane.claudeSessionID == record.claudeSessionId else {
            throw CodexNetworkAccessError.staleTarget
        }
        return (pane, record)
    }
}
