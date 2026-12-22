import Foundation

extension PaneWorkspace {
    /// Bootstrap, recovery and committed edits share one timer owner per pane.
    func reconcilePromptScheduleTimers() {
        guard !codexPeerQueueIsQuitting else { return }
        for paneID in Set(panes.map(\.id)).union(promptScheduleTimersForTesting.keys) {
            refreshPromptScheduleTimer(paneID: paneID)
        }
    }

    private func refreshPromptScheduleTimer(paneID: PaneID) {
        guard !codexPeerQueueIsQuitting else { return }
        let now = promptScheduleNowForTesting()
        guard !database.isReadOnly, !workstreams.isReadOnly, !messages.isReadOnly,
              case .active(let record, _, _, _) = messages.promptScheduleStatus(paneID: paneID, at: now),
              case .terminal(let session)? = runtime(id: paneID),
              session.cli == .claude || session.cli == .codex else {
            let previous = promptScheduleTimersForTesting.removeValue(forKey: paneID)
            previous?.task.cancel()
            let removed = previous.map { invalidatePromptScheduleDelivery(paneID: paneID, consentID: $0.version.scheduleID) } ?? false
            messages.expireScheduledPrompts(paneID: paneID, at: now)
            if removed { scheduleAutoDeliverIfNeeded(paneID: paneID, peerRetryAttempt: 0) }
            return
        }
        let version = PromptScheduleVersion(scheduleID: record.id, revision: record.revision)
        if promptScheduleTimersForTesting[paneID]?.version == version { return }
        promptScheduleTimersForTesting.removeValue(forKey: paneID)?.task.cancel()
        let timerID = UUID()
        let task = Task { [weak self] in
            // The owner is installed synchronously before this actor hop.
            // A past start/relaunch coalesces once, then waits only for a
            // strictly future slot rather than delaying a full interval.
            self?.reconcilePromptSchedule(paneID: paneID, timerID: timerID, version: version)
            while !Task.isCancelled {
                guard let request = self?.promptScheduleSleepRequest(paneID: paneID, timerID: timerID, version: version),
                      let sleep = self?.promptScheduleSleepForTesting else { return }
                do { try await sleep(request) } catch { return }
                guard !Task.isCancelled else { return }
                self?.reconcilePromptSchedule(paneID: paneID, timerID: timerID, version: version)
            }
        }
        promptScheduleTimersForTesting[paneID] = PromptScheduleTimer(id: timerID, version: version, task: task)
    }

    private func promptScheduleSleepRequest(paneID: PaneID, timerID: UUID, version: PromptScheduleVersion) -> PromptScheduleSleepRequest? {
        guard !codexPeerQueueIsQuitting, !database.isReadOnly, !workstreams.isReadOnly, !messages.isReadOnly,
              let owned = promptScheduleTimersForTesting[paneID], owned.id == timerID, owned.version == version,
              case .active(let record, _, _, _) = messages.promptScheduleStatus(paneID: paneID, at: promptScheduleNowForTesting()) else { return nil }
        let now = promptScheduleNowForTesting()
        guard let next = PromptSchedulePolicy.nextSlot(startAt: record.definition.startAt, intervalSeconds: record.definition.intervalSeconds, after: now) else { return nil }
        let deadline = record.definition.endAt.map { min(next, $0) } ?? next
        let seconds = min(60, deadline.timeIntervalSince(now))
        guard seconds > 0 else { return nil }
        return PromptScheduleSleepRequest(paneID: paneID, timerID: timerID, purpose: .timer, duration: .seconds(seconds))
    }

    func reconcilePromptSchedule(paneID: PaneID, timerID: UUID, version: PromptScheduleVersion) {
        guard !codexPeerQueueIsQuitting,
              let timer = promptScheduleTimersForTesting[paneID], timer.id == timerID, timer.version == version else { return }
        let now = promptScheduleNowForTesting()
        guard !database.isReadOnly, !workstreams.isReadOnly, !messages.isReadOnly,
              case .active(let record, _, _, _) = messages.promptScheduleStatus(paneID: paneID, at: now),
              record.id == version.scheduleID, record.revision == version.revision,
              runtime(id: paneID) != nil else {
            refreshPromptScheduleTimer(paneID: paneID)
            return
        }
        messages.expireScheduledPrompts(paneID: paneID, at: now)
        if PromptSchedulePolicy.latestDueOrdinal(startAt: record.definition.startAt, intervalSeconds: record.definition.intervalSeconds, at: now) != nil {
            _ = messages.admitScheduledPrompt(paneID: paneID, expected: version, directory: self, at: now)
        }
        scheduleAutoDeliverIfNeeded(paneID: paneID)
        // A failed store operation closes scheduled authority until reload.
        refreshPromptScheduleTimer(paneID: paneID)
    }

    func reloadPromptScheduleWorkForTesting() {
        messages.load(now: promptScheduleNowForTesting())
        reconcilePromptScheduleTimers()
        for paneID in messages.weeklyUsagePrompts.keys { reconcileWeeklyUsagePrompt(paneID: paneID) }
    }

    func applyPromptSchedule(_ target: PromptScheduleEditTarget, draft: PromptScheduleDraft) -> Result<PromptScheduleRecord, PromptScheduleError> {
        do {
            try validatePromptScheduleTarget(target)
            let record = try messages.savePromptSchedule(paneID: target.paneID, expected: target.originalVersion, draft: draft, at: promptScheduleNowForTesting()).get()
            if let version = target.originalVersion,
               invalidatePromptScheduleDelivery(paneID: target.paneID, consentID: version.scheduleID) {
                scheduleAutoDeliverIfNeeded(paneID: target.paneID, peerRetryAttempt: 0)
            }
            refreshPromptScheduleTimer(paneID: target.paneID)
            return .success(record)
        } catch { return .failure((error as? PromptScheduleError) ?? .persistenceFailed) }
    }

    func cancelPromptSchedule(_ target: PromptScheduleEditTarget) -> Result<PromptScheduleCancellation, PromptScheduleError> {
        do {
            try validatePromptScheduleTarget(target)
            guard let expected = target.originalVersion else { return .failure(.staleRevision) }
            let result = try messages.cancelPromptSchedule(paneID: target.paneID, expected: expected, at: promptScheduleNowForTesting()).get()
            if let version = target.originalVersion,
               invalidatePromptScheduleDelivery(paneID: target.paneID, consentID: version.scheduleID) {
                scheduleAutoDeliverIfNeeded(paneID: target.paneID, peerRetryAttempt: 0)
            }
            refreshPromptScheduleTimer(paneID: target.paneID)
            return .success(result)
        } catch { return .failure((error as? PromptScheduleError) ?? .persistenceFailed) }
    }

    private func validatePromptScheduleTarget(_ target: PromptScheduleEditTarget, requireWritable: Bool = true) throws {
        if requireWritable && (database.isReadOnly || workstreams.isReadOnly || messages.isReadOnly) { throw PromptScheduleError.readOnly }
        guard let runtime = runtime(id: target.paneID),
              let record = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first(where: { $0.id == target.paneID }) else { throw PromptScheduleError.paneGone }
        guard case .terminal(let session) = runtime, record.kind == .terminal,
              session.cli == .claude || session.cli == .codex else { throw PromptScheduleError.unsupportedPane }
        guard record.cli == session.cli, session.workstreamID == record.workstreamId,
              windows.openWindowIDs.contains(target.windowID), windows.window(hosting: record.workstreamId) == target.windowID else { throw PromptScheduleError.staleTarget }
        switch session.state {
        case .closed: throw PromptScheduleError.paneGone
        case .terminating: throw PromptScheduleError.staleTarget
        default: break
        }
    }

    /// Invalidation never releases a native slot before its child settles.
    ///
    /// Returns whether a scheduled wake was removed. Scoped callers hand
    /// delivery back to a waiting peer wake after their store mutation; it
    /// cannot happen in here, where a stale occurrence would still read as
    /// the wake reason.
    @discardableResult
    func invalidatePromptScheduleDelivery(paneID: PaneID, scheduledOnly: Bool = false, consentID: PromptScheduleID? = nil) -> Bool {
        func matches(_ reason: PeerWakeReason) -> Bool {
            if let consentID {
                if case .scheduledPrompt(_, let id, _) = reason { return id == consentID }
                return false
            }
            if !scheduledOnly { return true }
            if case .scheduledPrompt = reason { return true }
            return false
        }
        var removed = false
        if let wake = scheduledAutoDelivers[paneID], matches(wake.wakeReason) {
            scheduledAutoDelivers.removeValue(forKey: paneID)?.task.cancel()
            removed = true
        }
        if let pending = pendingReleaseReturns[paneID], matches(pending.wakeReason) {
            pendingReleaseReturns.removeValue(forKey: paneID)?.task.cancel()
            unsentNudgeSetAt[paneID] = PeerGenerationStamp(generation: pending.generation, at: promptScheduleNowForTesting())
            nudgePendingSince[paneID] = nil
        }
        if let record = withheldReturns[paneID], matches(record.wakeReason) {
            withheldReturns[paneID] = nil
        }
        if withheldReturns[paneID] == nil {
            withheldReturnResumes.removeValue(forKey: paneID)?.task.cancel()
        }
        if let flight = codexPeerQueueFlights[paneID], matches(flight.request.wakeReason) {
            cancelCodexPeerQueue(paneID: paneID)
            if nudgePendingSince[paneID] == flight.pendingStamp { nudgePendingSince[paneID] = nil }
        }
        if !scheduledOnly && consentID == nil { nudgePendingSince[paneID] = nil }
        return removed
    }
}

extension PaneWorkspace {
    func promptScheduleEditorStatus(paneID: PaneID) -> PromptScheduleStatus {
        messages.promptScheduleStatus(paneID: paneID, at: promptScheduleNowForTesting())
    }

    func promptScheduleEditingIsReadOnly() -> Bool {
        database.isReadOnly || workstreams.isReadOnly || messages.isReadOnly
    }

    func setPromptScheduleEditorNotice(inWindow windowID: WindowID, to message: String) {
        windows.setPaneActionNotice(inWindow: windowID, to: message)
    }

    func beginPromptScheduleEdit(paneID: PaneID, inWindow windowID: WindowID) -> Result<PromptScheduleEditTarget, PromptScheduleError> {
        do {
            let status = messages.promptScheduleStatus(paneID: paneID, at: promptScheduleNowForTesting())
            let record: PromptScheduleRecord?
            switch status {
            case .none: record = nil
            case .active(let saved, _, _, _), .ended(let saved): record = saved
            case .unavailable(let error): throw error
            }
            let owner = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first { $0.id == paneID }
            let target = PromptScheduleEditTarget(id: UUID(), paneID: paneID, windowID: windowID,
                displayName: owner?.displayName ?? "", originalVersion: record.map {
                    PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision)
                }, originalDefinition: record?.definition)
            try validatePromptScheduleTarget(target, requireWritable: false)
            return .success(target)
        } catch { return .failure((error as? PromptScheduleError) ?? .unavailable) }
    }
}
