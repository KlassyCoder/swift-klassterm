import Foundation

extension PaneWorkspace {
    /// Readable public configuration supports editing and retention. Admission
    /// also requires the source confirmed by the running child's launch.
    private func configuredWeeklyUsageSource(cli: CLIKind, projectID: UUID?) -> UsageSourceKey? {
        guard environment.loadFailure == nil else { return nil }
        let variables = environment.variables
        switch cli {
        case .claude:
            let effective = UserEnvironment.effective(global: variables.filter { $0.projectId == nil }, project: variables.filter { projectID != nil && $0.projectId == projectID })
            let entry = effective.first { $0.name == "CLAUDE_CONFIG_DIR" }
            guard entry?.isSecure != true else { return nil }
            let configured = entry?.value.flatMap { $0.isEmpty ? nil : $0 }
            return .claude(configDir: configured)
        case .codex:
            guard let root = CodexSessionTails.sessionsRoot(forProject: projectID, homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path, variables: variables)?.path else { return nil }
            return .codex(sessionsRoot: root)
        default: return nil
        }
    }

    private func weeklyUsageSource(_ session: PaneSession, confirmed: Bool) -> UsageSourceKey? {
        guard let source = configuredWeeklyUsageSource(cli: session.cli, projectID: session.projectID) else { return nil }
        if confirmed {
            switch source {
            case .claude(let configDir):
                guard session.claudeConfigDir == configDir else { return nil }
            case .codex(let root):
                guard let index = session.codexSessionIndexPath,
                      URL(fileURLWithPath: index).deletingLastPathComponent().appendingPathComponent("sessions").path == root else { return nil }
            }
        }
        return source
    }

    /// Retention depends on readable configuration and durable ownership,
    /// independently of whether a child or its channel is ready to deliver.
    func weeklyUsagePromptSourceDisposition(paneID: PaneID, source: UsageSourceKey) -> WeeklyUsagePromptSourceDisposition {
        guard workstreams.loadFailure == nil, environment.loadFailure == nil else { return .unavailable }
        guard let owner = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first(where: { $0.id == paneID }),
              owner.kind == .terminal, owner.cli == .claude || owner.cli == .codex else { return .revoked }
        return configuredWeeklyUsageSource(cli: owner.cli, projectID: owner.projectId) == source ? .compatible : .revoked
    }

    func weeklyUsagePromptSourceIsCurrent(paneID: PaneID, source: UsageSourceKey) -> Bool {
        guard !codexPeerQueueIsQuitting, case .terminal(let session)? = runtime(id: paneID),
              session.state == .running, session.messagingState == .available,
              peerChannelIsCurrent(session) else { return false }
        return weeklyUsagePromptSourceDisposition(paneID: paneID, source: source) == .compatible
            && weeklyUsageSource(session, confirmed: true) == source
    }

    private func validateWeeklyTarget(_ target: WeeklyUsagePromptEditTarget, writable: Bool, checkSource: Bool) throws {
        if writable && weeklyUsagePromptEditingIsReadOnly() { throw WeeklyUsagePromptError.readOnly }
        guard case .terminal(let session)? = runtime(id: target.paneID),
              let owner = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first(where: { $0.id == target.paneID }) else { throw WeeklyUsagePromptError.paneGone }
        guard owner.kind == .terminal, session.cli == .claude || session.cli == .codex else { throw WeeklyUsagePromptError.unsupportedPane }
        guard owner.cli == session.cli, session.workstreamID == owner.workstreamId,
              windows.openWindowIDs.contains(target.windowID), windows.window(hosting: owner.workstreamId) == target.windowID else { throw WeeklyUsagePromptError.staleTarget }
        switch session.state {
        case .closed: throw WeeklyUsagePromptError.paneGone
        case .terminating: throw WeeklyUsagePromptError.staleTarget
        default: break
        }
        if let expected = target.originalVersion, let saved = messages.weeklyUsagePrompts[target.paneID],
           saved.id == expected.scheduleID, saved.revision == expected.revision, saved.definition.source != target.source {
            throw WeeklyUsagePromptError.staleTarget
        }
        if checkSource && weeklyUsageSource(session, confirmed: false) != target.source { throw WeeklyUsagePromptError.staleTarget }
    }

    func beginWeeklyUsagePromptEdit(paneID: PaneID, inWindow windowID: WindowID) -> Result<WeeklyUsagePromptEditTarget, WeeklyUsagePromptError> {
        do {
            guard case .terminal(let session)? = runtime(id: paneID) else { throw WeeklyUsagePromptError.unsupportedPane }
            guard session.cli == .claude || session.cli == .codex else { throw WeeklyUsagePromptError.unsupportedPane }
            let saved = messages.weeklyUsagePrompts[paneID]
            guard let source = saved?.definition.source ?? weeklyUsageSource(session, confirmed: false) else { throw WeeklyUsagePromptError.sourceUnknown }
            let owner = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first { $0.id == paneID }
            let target = WeeklyUsagePromptEditTarget(id: UUID(), paneID: paneID, windowID: windowID, displayName: owner?.displayName ?? "",
                source: source, originalVersion: saved.map { PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision) }, originalDefinition: saved?.definition)
            try validateWeeklyTarget(target, writable: false, checkSource: false)
            return .success(target)
        } catch { return .failure((error as? WeeklyUsagePromptError) ?? .unavailable) }
    }

    func applyWeeklyUsagePrompt(_ target: WeeklyUsagePromptEditTarget, draft: WeeklyUsagePromptDraft) -> Result<WeeklyUsagePromptRecord, WeeklyUsagePromptError> {
        do {
            try validateWeeklyTarget(target, writable: true, checkSource: target.originalVersion == nil)
            let record = try messages.saveWeeklyUsagePrompt(paneID: target.paneID, expected: target.originalVersion, draft: draft, source: target.source, at: promptScheduleNowForTesting()).get()
            if let version = target.originalVersion,
               invalidatePromptScheduleDelivery(paneID: target.paneID, consentID: version.scheduleID) {
                scheduleAutoDeliverIfNeeded(paneID: target.paneID, peerRetryAttempt: 0)
            }
            reconcileWeeklyUsagePrompt(paneID: target.paneID)
            return .success(record)
        } catch { return .failure((error as? WeeklyUsagePromptError) ?? .persistenceFailed) }
    }

    func removeWeeklyUsagePrompt(_ target: WeeklyUsagePromptEditTarget) -> Result<PromptScheduleCancellation, WeeklyUsagePromptError> {
        do {
            try validateWeeklyTarget(target, writable: true, checkSource: false)
            guard let version = target.originalVersion else { throw WeeklyUsagePromptError.staleRevision }
            let result = try messages.removeWeeklyUsagePrompt(paneID: target.paneID, expected: version, at: promptScheduleNowForTesting()).get()
            if invalidatePromptScheduleDelivery(paneID: target.paneID, consentID: version.scheduleID) {
                scheduleAutoDeliverIfNeeded(paneID: target.paneID, peerRetryAttempt: 0)
            }
            return .success(result)
        } catch { return .failure((error as? WeeklyUsagePromptError) ?? .persistenceFailed) }
    }

    func reconcileWeeklyUsagePrompts(for source: UsageSourceKey) {
        for paneID in messages.usagePromptPaneIDs(for: source) { reconcileWeeklyUsagePrompt(paneID: paneID) }
    }

    func reconcileWeeklyUsagePrompt(paneID: PaneID) {
        guard !codexPeerQueueIsQuitting, !weeklyUsagePromptEditingIsReadOnly(), let record = messages.weeklyUsagePrompts[paneID] else { return }
        let now = promptScheduleNowForTesting()
        messages.reconcileWeeklyUsagePromptAuthority(paneID: paneID, at: now)
        guard weeklyUsagePromptSourceIsCurrent(paneID: paneID, source: record.definition.source),
              let evidence = usageMonitor.weeklyEvidence(for: record.definition.source) else { return }
        _ = messages.evaluateWeeklyUsagePrompt(paneID: paneID, evidence: evidence, directory: self, admissionAllowed: true, at: now)
        scheduleAutoDeliverIfNeeded(paneID: paneID)
    }

    func weeklyUsagePromptEditorStatus(paneID: PaneID) -> WeeklyUsagePromptStatus {
        messages.weeklyUsagePromptStatus(paneID: paneID, at: promptScheduleNowForTesting())
    }

    func weeklyUsagePromptEditingIsReadOnly() -> Bool { database.isReadOnly || workstreams.isReadOnly || messages.isReadOnly }
}
