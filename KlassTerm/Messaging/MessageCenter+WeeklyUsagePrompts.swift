import Foundation

nonisolated enum WeeklyUsagePromptSourceDisposition: Equatable, Sendable {
    case compatible
    case unavailable
    case revoked
}

extension MessageCenter {
    func weeklyUsageSourceDisposition(paneID: PaneID, source: UsageSourceKey) -> WeeklyUsagePromptSourceDisposition {
        if let usagePromptSourceDisposition { return usagePromptSourceDisposition(paneID, source) }
        // An affirmative live confirmation also proves compatibility for
        // standalone callers. Its absence never proves revocation.
        return usagePromptSourceIsCurrent?(paneID, source) == true ? .compatible : .unavailable
    }

    func replaceWeeklyUsagePrompts(_ loaded: [WeeklyUsagePromptRecord]) {
        weeklyUsagePrompts = Dictionary(uniqueKeysWithValues: loaded.map { ($0.paneID, $0) })
        weeklyUsageSourceIndex = [:]
        for record in loaded { weeklyUsageSourceIndex[record.definition.source, default: []].insert(record.paneID) }
    }

    private func mirrorWeekly(_ mutation: WeeklyUsagePromptMutation, paneID: PaneID) {
        if let old = weeklyUsagePrompts[paneID] { weeklyUsageSourceIndex[old.definition.source]?.remove(paneID) }
        weeklyUsagePrompts[paneID] = mutation.record
        if let record = mutation.record { weeklyUsageSourceIndex[record.definition.source, default: []].insert(paneID) }
        for record in mutation.changedMessages { records[record.id] = record }
        if let record = mutation.insertedMessage { records[record.id] = record }
        for id in mutation.removedTerminalIDs { records.removeValue(forKey: id) }
        weeklyUsagePromptFailure = nil
        bumpRevision()
    }

    func notifyWeeklyBacklogChanges(_ changed: [PeerMessageRecord]) {
        let panes = Set(changed.filter { $0.state.isTerminal }.compactMap(\.recipientPaneID))
        for paneID in panes { onRecipientBacklogChanged?(paneID) }
    }

    /// The store removes this exact binding in the same successful update.
    func mirrorDeliveredWeeklyUsagePrompts(_ changed: [PeerMessageRecord]) {
        for message in changed where message.state == .delivered || message.state == .deliveredToSubagent {
            guard let paneID = message.recipientPaneID, let record = weeklyUsagePrompts[paneID],
                  record.definition.removeAfterDelivery, record.boundMessageID == message.id,
                  record.id == message.scheduleID, record.revision == message.scheduleRevision else { continue }
            weeklyUsagePrompts.removeValue(forKey: paneID)
            weeklyUsageSourceIndex[record.definition.source]?.remove(paneID)
        }
    }

    private func weeklyError(_ error: Error) -> WeeklyUsagePromptError {
        let failure = (error as? WeeklyUsagePromptError) ?? .persistenceFailed
        if failure == .persistenceFailed || failure == .unavailable {
            weeklyUsagePromptFailure = failure
            scheduledTransitionPaused = true
            promptScheduleFailure = .persistenceFailed
        }
        return failure
    }

    func saveWeeklyUsagePrompt(paneID: PaneID, expected: PromptScheduleVersion?, draft: WeeklyUsagePromptDraft, source: UsageSourceKey, at now: Date) -> Result<WeeklyUsagePromptRecord, WeeklyUsagePromptError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        do {
            let definition = try WeeklyUsagePromptPolicy.validate(draft, source: source).get()
            guard prepareScheduledEdit(at: now) else { return .failure(.persistenceFailed) }
            let mutation = try store.applyWeeklyUsagePrompt(.save(paneID: paneID, expected: expected, definition: definition), at: now)
            guard let record = mutation.record else { throw WeeklyUsagePromptError.persistenceFailed }
            scheduledTransitionPaused = false
            promptScheduleFailure = nil
            mirrorWeekly(mutation, paneID: paneID)
            return .success(record)
        } catch { return .failure(weeklyError(error)) }
    }

    func removeWeeklyUsagePrompt(paneID: PaneID, expected: PromptScheduleVersion, at now: Date) -> Result<PromptScheduleCancellation, WeeklyUsagePromptError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        do {
            guard prepareScheduledEdit(at: now) else { return .failure(.persistenceFailed) }
            let offered = records.values.filter { $0.scheduleID == expected.scheduleID && $0.state == .offered }.count
            let mutation = try store.applyWeeklyUsagePrompt(.remove(paneID: paneID, expected: expected), at: now)
            scheduledTransitionPaused = false
            promptScheduleFailure = nil
            mirrorWeekly(mutation, paneID: paneID)
            return .success(PromptScheduleCancellation(dismissedQueuedCount: mutation.changedMessages.filter { $0.state == .dismissed }.count, alreadyOfferedCount: offered))
        } catch { return .failure(weeklyError(error)) }
    }

    func evaluateWeeklyUsagePrompt(paneID: PaneID, evidence: WeeklyUsageEvidence, directory: any PeerDirectory, admissionAllowed: Bool, at now: Date) -> Result<PeerMessageID?, WeeklyUsagePromptError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        guard !scheduledTransitionPaused else { return .failure(.persistenceFailed) }
        if let failure = weeklyUsagePromptFailure { return .failure(failure) }
        guard let record = weeklyUsagePrompts[paneID] else { return .success(nil) }
        guard let owner = directory.peerEndpoint(for: paneID), owner.isAddressable else { return .failure(.paneGone) }
        guard weeklyUsageSourceDisposition(paneID: paneID, source: record.definition.source) == .compatible,
              usagePromptSourceIsCurrent?(paneID, record.definition.source) == true,
              evidence.source == record.definition.source else {
            reconcileWeeklyUsagePromptAuthority(paneID: paneID, at: now)
            return .success(nil)
        }
        do {
            let version = PromptScheduleVersion(scheduleID: record.id, revision: record.revision)
            let mutation = try store.applyWeeklyUsagePrompt(.observe(version: version, evidence: evidence, admissionAllowed: admissionAllowed), at: now)
            mirrorWeekly(mutation, paneID: paneID)
            if mutation.insertedMessage != nil { onQueued?(paneID) }
            return .success(mutation.insertedMessage?.id)
        } catch { return .failure(weeklyError(error)) }
    }

    /// Source drift revokes queued exposure without inventing weekly evidence.
    func reconcileWeeklyUsagePromptAuthority(paneID: PaneID, at now: Date) {
        guard !isReadOnly, !scheduledTransitionPaused, weeklyUsagePromptFailure == nil,
              let trigger = weeklyUsagePrompts[paneID],
              weeklyUsageSourceDisposition(paneID: paneID, source: trigger.definition.source) == .revoked,
              let messageID = trigger.boundMessageID, var row = records[messageID],
              row.origin == .scheduledPrompt, row.scheduleID == trigger.id,
              row.scheduleRevision == trigger.revision, row.occurrenceIndex == trigger.cycle,
              row.recipientPaneID == paneID, row.state == .queued else { return }
        row.state = .dismissed
        row.terminalAt = now
        do {
            try store.update([row])
            records[row.id] = row
            bumpRevision()
        } catch { _ = weeklyError(error) }
    }

    func weeklyUsagePromptStatus(paneID: PaneID, at now: Date) -> WeeklyUsagePromptStatus {
        _ = revision
        if scheduledTransitionPaused { return .unavailable(.persistenceFailed) }
        if let failure = weeklyUsagePromptFailure { return .unavailable(failure) }
        if let failure = promptScheduleFailure { return .unavailable(failure == .persistenceFailed ? .persistenceFailed : .unavailable) }
        guard let record = weeklyUsagePrompts[paneID] else { return .none }
        if record.firedCycle == record.cycle || (record.definition.removeAfterDelivery && record.boundMessageID != nil) {
            return .fired(record: record, waitingState: record.boundMessageID.flatMap { records[$0]?.state })
        }
        let current = record.lastEvidence.flatMap { WeeklyUsagePromptPolicy.isCurrent($0, at: now) ? $0 : nil }
        let blocked = isReadOnly ? "Read-only: automatic prompts are paused." : (usagePromptSourceIsCurrent?(paneID, record.definition.source) == true ? nil : "The saved public usage source is unavailable.")
        return .armed(record: record, evidence: current, blockedReason: blocked)
    }

    func usagePromptPaneIDs(for source: UsageSourceKey) -> Set<PaneID> { weeklyUsageSourceIndex[source] ?? [] }
}
