import Foundation
import Observation
import os

/// The pane a delivery or a pull is for, as `MessageCenter` needs it.
nonisolated struct PeerDeliveryTarget: Equatable, Sendable {
    let paneID: PaneID
    let cli: CLIKind
    let folder: String
    let knownSessionID: UUID?
    let displayName: String
    let workstreamID: WorkstreamID
    let workstreamName: String
    /// Amendment 2 (F9): the id a `/clear` minted, held until the first
    /// main-session `Stop` adopts it (`PaneSession.pendingClearSessionID`).
    var pendingClearSessionID: UUID? = nil
}

/// Owns every peer message: the send rules (plan section 3.3), the pull
/// through `receive_messages`, token retirement, recipient removal, and
/// load-time recovery, expiry and retention (section 5.5).
///
/// Slice B adds `deliveryResponse`/`noteResponseSendFailed`/`noteHumanTurn`;
/// Slice C adds dismiss, the waiting counts, the log read and auto-deliver.
@MainActor
@Observable
final class MessageCenter {
    @ObservationIgnored let store: any PeerMessageStore
    private(set) var isReadOnly: Bool

    /// Amendment 2 (F3): bumped once per public mutating call, and read by
    /// every view-facing reader, so a view reading `waitingCounts`,
    /// `messages(involving:since:)` or `autoDeliverWhenIdle` re-renders on
    /// a change.
    private(set) var revision: Int = 0

    /// Amendment 2 (F4): fired after a successful `queued` insert, with the
    /// recipient. `PaneWorkspace` wires it to its auto-deliver scheduler.
    @ObservationIgnored var onQueued: ((PaneID) -> Void)?

    /// Nil has no authority to resolve a running child's public usage source.
    @ObservationIgnored var usagePromptSourceIsCurrent: ((PaneID, UsageSourceKey) -> Bool)?

    /// Unavailable configuration fences exposure without revoking saved work.
    @ObservationIgnored var usagePromptSourceDisposition: ((PaneID, UsageSourceKey) -> WeeklyUsagePromptSourceDisposition)?

    /// Bumps `revision` - called after every in-memory change to `records`
    /// or the auto-deliver mirrors, always AFTER the matching store write
    /// actually succeeded (SP-5's own rule, applied to observation too: an
    /// un-persisted change is not a change that happened).
    func bumpRevision() {
        revision += 1
    }

    /// Every known message, keyed by id - the in-memory index every read
    /// method serves from. Rebuilt from `store.loadAll()` on `load()` and
    /// updated in place by every mutating method below, always AFTER the
    /// matching store write (or, for a failed write, not at all - SP-5/SP-4).
    @ObservationIgnored var records: [PeerMessageID: PeerMessageRecord] = [:]

    /// Hop bookkeeping and per-sender rate buckets (plan section 3.3, SP-12).
    @ObservationIgnored private var sendGuard = PeerSendGuard()

    /// The last state a message's own SENDER has been told about, via
    /// `send`'s synchronous return or a prior `receive` call's `receipts` -
    /// so a later `receive` reports only what changed since then, never the
    /// same state twice.
    @ObservationIgnored private var lastReportedState: [PeerMessageID: PeerMessageState] = [:]

    /// Section 3.4/4's in-memory "offered token" map: which `SpawnToken`
    /// offered each currently-`offered` message, so `noteTokenRetired` can
    /// find exactly that token's own offers. Never persisted (rebuilt empty
    /// at every launch, row S1) - `PeerMessageRecord` carries no token
    /// column, deliberately (a token is a spawn's identity, not a message's).
    @ObservationIgnored private var offeredToken: [PeerMessageID: SpawnToken] = [:]

    /// A scheduled turn remains occurrence-only through its later tool hooks,
    /// including when the UUID no longer names an available queued message.
    @ObservationIgnored private var scheduledDeliveryByToken: [SpawnToken: PeerMessageID] = [:]

    /// Slice C: each pane's explicit auto-deliver choice, mirroring
    /// `panePeerMessaging` (0 and 1 both) - rebuilt from
    /// `store.loadAutoDeliverOverrides()` at `load()`. A pane absent here
    /// follows `autoDeliverDefault`.
    @ObservationIgnored private var autoDeliverOverrides: [PaneID: Bool] = [:]

    /// Plan Amendment 1 (SP-AD11): set when `load()` could not read the
    /// overrides, so an empty `autoDeliverOverrides` means "unknown", not
    /// "every pane follows the default". Cleared by the next successful
    /// `load()` only; a default write never touches it.
    @ObservationIgnored private var autoDeliverOverridesLoadFailed = false

    /// Panes a successful per-pane write has resolved since a failed load:
    /// each write establishes exactly what that pane's row now holds.
    @ObservationIgnored private var autoDeliverResolvedPanes: Set<PaneID> = []

    /// The global default, mirroring `appState.autoDeliverWhenIdleDefault` -
    /// rebuilt from `store.loadAutoDeliverDefault()` at `load()`; OFF when
    /// that read fails.
    @ObservationIgnored private var autoDeliverDefault: Bool = false

    /// Amendment 2 (F9): which main session id `/deliver`'s own
    /// `SessionStart` introduced for a token, so a `/clear`'s brand-new id
    /// (which no prior `knownSessionID`/`pendingClearSessionID` names) is
    /// still accepted by every later event on the SAME token, from the
    /// moment its `SessionStart` is seen. Cleared by `noteTokenRetired`.
    @ObservationIgnored private var mainSessionIDByToken: [SpawnToken: UUID] = [:]

    init(store: any PeerMessageStore, isReadOnly: Bool) {
        self.store = store
        self.isReadOnly = isReadOnly
    }

    @ObservationIgnored private var promptSchedules: [PaneID: PromptScheduleRecord] = [:]
    var promptScheduleFailure: PromptScheduleError? = .unavailable
    /// Transition uncertainty survives automatic work; only canonical recovery
    /// followed by a successful explicit operation can release it.
    @ObservationIgnored var scheduledTransitionPaused = false
    @ObservationIgnored var weeklyUsagePrompts: [PaneID: WeeklyUsagePromptRecord] = [:]
    @ObservationIgnored var weeklyUsageSourceIndex: [UsageSourceKey: Set<PaneID>] = [:]
    var weeklyUsagePromptFailure: WeeklyUsagePromptError? = .unavailable
    @ObservationIgnored var onRecipientBacklogChanged: ((PaneID) -> Void)?

    /// Ownership remains a faithful snapshot even when a lost response or a
    /// retired spawn makes that ownership insufficient evidence to confirm.
    @ObservationIgnored private var ineligibleConfirmations: Set<PeerMessageID> = []
    @ObservationIgnored private var retiredDeliveryTokens: Set<SpawnToken> = []

    /// A mixed cohort shares the scheduled occurrence's transaction and failure
    /// contract. Callers must assemble rows without publishing any side effects.
    private func commitScheduledTransition(_ changed: [PeerMessageRecord], fenceOnFailure: Bool = false, publish: () -> Void) -> Bool {
        guard !scheduledTransitionPaused else { return false }
        do {
            try store.update(writable(changed))
            publish()
            mirrorDeliveredWeeklyUsagePrompts(changed)
            bumpRevision()
            notifyWeeklyBacklogChanges(changed)
            return true
        } catch {
            if fenceOnFailure { ineligibleConfirmations.formUnion(changed.map(\.id)) }
            scheduledTransitionPaused = true
            promptScheduleFailure = .persistenceFailed
            bumpRevision()
            return false
        }
    }

    private func containsScheduled(_ changed: [PeerMessageRecord]) -> Bool {
        changed.contains { $0.origin == .scheduledPrompt }
    }

    /// Reconcile uncertain offers without treating other live deliveries as a
    /// relaunch. Their ownership, receipts and scheduled turn scope stay live.
    private func reconcileScheduledTransitions(at now: Date) -> Bool {
        guard !isReadOnly else { return false }
        do {
            let loaded = try store.loadAll()
            let schedules = try store.loadPromptSchedules()
            let weekly = try store.loadWeeklyUsagePromptTriggers()
            let affected = ineligibleConfirmations.union(loaded.compactMap { record in
                record.origin == .scheduledPrompt && record.state == .offered && offeredToken[record.id] == nil ? record.id : nil
            })
            let changed = loaded.compactMap { original -> PeerMessageRecord? in
                guard affected.contains(original.id), original.state == .offered else { return nil }
                var record = original
                record.state = record.recipientPaneID == nil ? .recipientDeleted : .unconfirmed
                record.terminalAt = now
                return record
            }
            if !changed.isEmpty { try store.update(writable(changed)) }
            // Publish the committed recovery even if its subsequent read fails;
            // failure health remains sticky until the whole reconcile succeeds.
            for record in changed { records[record.id] = record }
            for id in affected { leaveOffered(id) }
            let survivors = try store.loadAll()
            let refreshed = Dictionary(uniqueKeysWithValues: survivors.map { ($0.id, $0) })
            for id in affected { records[id] = refreshed[id] }
            let removedScheduled = records.values.filter { $0.origin == .scheduledPrompt && refreshed[$0.id] == nil }.map(\.id)
            for id in removedScheduled { records.removeValue(forKey: id) }
            for record in survivors where record.origin == .scheduledPrompt {
                records[record.id] = record
            }
            promptSchedules = Dictionary(uniqueKeysWithValues: schedules.map { ($0.paneID, $0) })
            replaceWeeklyUsagePrompts(weekly)
            weeklyUsagePromptFailure = nil
            ineligibleConfirmations.subtract(affected)
            retiredDeliveryTokens = retiredDeliveryTokens.filter { token in
                offeredToken.contains { ineligibleConfirmations.contains($0.key) && $0.value == token }
            }
            bumpRevision()
            return true
        } catch {
            promptScheduleFailure = .persistenceFailed
            return false
        }
    }

    /// Keep the pause until the explicit consent transaction also succeeds.
    func prepareScheduledEdit(at now: Date) -> Bool {
        guard scheduledTransitionPaused else { return true }
        return reconcileScheduledTransitions(at: now)
    }

    private func mirrorPromptSchedule(_ mutation: PromptScheduleMutation, paneID: PaneID) {
        let changed = promptSchedules[paneID] != mutation.schedule || !mutation.changedMessages.isEmpty || mutation.insertedMessage != nil || !mutation.removedTerminalIDs.isEmpty || promptScheduleFailure != nil
        promptSchedules[paneID] = mutation.schedule
        for message in mutation.changedMessages { records[message.id] = message }
        if let message = mutation.insertedMessage { records[message.id] = message }
        for id in mutation.removedTerminalIDs {
            records.removeValue(forKey: id)
            lastReportedState.removeValue(forKey: id)
            offeredToken.removeValue(forKey: id)
        }
        if !scheduledTransitionPaused { promptScheduleFailure = nil }
        if changed { bumpRevision() }
    }

    private func scheduleError(_ error: Error) -> PromptScheduleError {
        let failure = (error as? PromptScheduleError) ?? .persistenceFailed
        if failure == .persistenceFailed || failure == .unavailable { promptScheduleFailure = failure }
        return failure
    }

    /// Consent edits and admission use the same owned store as ordinary messages.
    func savePromptSchedule(paneID: PaneID, expected: PromptScheduleVersion?, draft: PromptScheduleDraft, at now: Date) -> Result<PromptScheduleRecord, PromptScheduleError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        do {
            let definition = try PromptSchedulePolicy.validate(draft).get()
            guard prepareScheduledEdit(at: now) else { return .failure(.persistenceFailed) }
            let mutation = try store.applyPromptSchedule(.save(paneID: paneID, expected: expected, definition: definition), at: now)
            guard let record = mutation.schedule else { throw PromptScheduleError.persistenceFailed }
            scheduledTransitionPaused = false
            mirrorPromptSchedule(mutation, paneID: paneID)
            return .success(record)
        } catch { return .failure(scheduleError(error)) }
    }

    func cancelPromptSchedule(paneID: PaneID, expected: PromptScheduleVersion, at now: Date) -> Result<PromptScheduleCancellation, PromptScheduleError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        do {
            guard prepareScheduledEdit(at: now) else { return .failure(.persistenceFailed) }
            let offered = records.values.filter { $0.scheduleID == expected.scheduleID && $0.state == .offered }.count
            let mutation = try store.applyPromptSchedule(.cancel(paneID: paneID, expected: expected), at: now)
            scheduledTransitionPaused = false
            mirrorPromptSchedule(mutation, paneID: paneID)
            return .success(PromptScheduleCancellation(dismissedQueuedCount: mutation.changedMessages.filter { $0.state == .dismissed }.count, alreadyOfferedCount: offered))
        } catch { return .failure(scheduleError(error)) }
    }

    func admitScheduledPrompt(paneID: PaneID, expected: PromptScheduleVersion, directory: any PeerDirectory, at now: Date) -> Result<PeerMessageID?, PromptScheduleError> {
        guard !isReadOnly else { return .failure(.readOnly) }
        if let failure = promptScheduleFailure { return .failure(failure) }
        guard let owner = directory.peerEndpoint(for: paneID) else { return .failure(.paneGone) }
        guard owner.isAddressable, owner.cli == .claude || owner.cli == .codex else { return .failure(.unsupportedPane) }
        guard let schedule = promptSchedules[paneID], schedule.id == expected.scheduleID, schedule.revision == expected.revision else { return .failure(.staleRevision) }
        do {
            let mutation = try store.applyPromptSchedule(.admit(version: expected), at: now)
            mirrorPromptSchedule(mutation, paneID: paneID)
            if mutation.insertedMessage != nil { onQueued?(paneID) }
            return .success(mutation.insertedMessage?.id)
        } catch { return .failure(scheduleError(error)) }
    }

    func promptScheduleStatus(paneID: PaneID, at now: Date) -> PromptScheduleStatus {
        _ = revision
        if let failure = promptScheduleFailure { return .unavailable(failure) }
        guard let record = promptSchedules[paneID] else { return .none }
        let definition = record.definition
        let validation = PromptSchedulePolicy.validate(PromptScheduleDraft(body: definition.body, startAt: definition.startAt, endAt: definition.endAt, intervalValue: String(definition.intervalSeconds), intervalUnit: .seconds))
        guard case .success = validation, PromptSchedulePolicy.validDate(now) else { return .unavailable(.unavailable) }
        if record.definition.endAt.map({ now >= $0 }) == true { return .ended(record) }
        let pending = records.values.first { $0.scheduleID == record.id && !$0.state.isTerminal }
        let next = now < record.definition.startAt ? record.definition.startAt : PromptSchedulePolicy.nextSlot(startAt: record.definition.startAt, intervalSeconds: record.definition.intervalSeconds, after: now)
        guard next != nil else { return .ended(record) }
        return .active(record: record, nextDueAt: next.flatMap { date in record.definition.endAt.map { date < $0 } == false ? nil : date }, waitingState: pending?.state, blockedReason: isReadOnly ? "Read-only: automatic prompts are paused." : nil)
    }

    func schedule(paneID: PaneID) -> PromptScheduleRecord? {
        _ = revision
        return promptSchedules[paneID]
    }

    /// Peer dates retain their legacy codec. Exact weekly ownership also
    /// carries the precise accepted reset deadline, which may be earlier.
    private func scheduledOccurrenceDeadline(_ record: PeerMessageRecord) -> Date? {
        guard let deadline = record.expiresAt else { return nil }
        guard record.origin == .scheduledPrompt, let paneID = record.recipientPaneID,
              let usage = weeklyUsagePrompts[paneID], usage.id == record.scheduleID,
              usage.revision == record.scheduleRevision, usage.cycle == record.occurrenceIndex,
              usage.boundMessageID == record.id, let reset = usage.lastEvidence?.resetsAt else { return deadline }
        return min(deadline, reset)
    }

    /// Nil means ownership cannot currently be resolved, rather than revoked.
    private func scheduledOwnershipIsValid(_ record: PeerMessageRecord, paneID: PaneID, at now: Date) -> Bool? {
        guard !isReadOnly, promptScheduleFailure == nil, record.hasValidSource,
              record.origin == .scheduledPrompt, record.recipientPaneID == paneID,
              let deadline = scheduledOccurrenceDeadline(record), now < deadline,
              PromptSchedulePolicy.validDate(now) else { return false }
        if let usage = weeklyUsagePrompts[paneID], usage.id == record.scheduleID {
            guard usage.revision == record.scheduleRevision, usage.cycle == record.occurrenceIndex,
                  usage.firedCycle == usage.cycle, usage.boundMessageID == record.id else { return false }
            guard weeklyUsagePromptFailure == nil, !scheduledTransitionPaused else { return nil }
            switch weeklyUsageSourceDisposition(paneID: paneID, source: usage.definition.source) {
            case .compatible: return true
            case .revoked: return false
            case .unavailable: return nil
            }
        }
        guard let consent = promptSchedules[paneID], consent.id == record.scheduleID,
              consent.revision == record.scheduleRevision,
              PromptSchedulePolicy.validDate(now), now >= consent.definition.startAt,
              consent.definition.endAt.map({ now < $0 }) ?? true else { return false }
        let definition = consent.definition
        let validation = PromptSchedulePolicy.validate(PromptScheduleDraft(
            body: definition.body, startAt: definition.startAt, endAt: definition.endAt,
            intervalValue: String(definition.intervalSeconds), intervalUnit: .seconds))
        guard case .success = validation else { return false }
        return true
    }

    private func scheduledAuthorityIsValid(_ record: PeerMessageRecord, paneID: PaneID, at now: Date) -> Bool {
        guard scheduledOwnershipIsValid(record, paneID: paneID, at: now) == true else { return false }
        if let usage = weeklyUsagePrompts[paneID], usage.id == record.scheduleID {
            return usagePromptSourceIsCurrent?(paneID, usage.definition.source) == true
        }
        return true
    }

    private func mayOffer(_ record: PeerMessageRecord, paneID: PaneID, at now: Date) -> Bool {
        guard record.recipientPaneID == paneID, record.state == .queued, record.hasValidSource else { return false }
        switch record.origin {
        case .peer: return true
        case .scheduledPrompt: return scheduledAuthorityIsValid(record, paneID: paneID, at: now)
        case .unrecognised: return false
        }
    }

    /// Schedule consent takes priority without changing the peer preference.
    func automaticWakeReason(paneID: PaneID, at now: Date) -> PeerWakeReason? {
        _ = revision
        guard !isReadOnly else { return nil }
        if let scheduled = records.values.filter({
            $0.state == .queued && scheduledAuthorityIsValid($0, paneID: paneID, at: now)
        }).min(by: { ($0.seq ?? 0) < ($1.seq ?? 0) }),
           let scheduleID = scheduled.scheduleID, let revision = scheduled.scheduleRevision {
            return .scheduledPrompt(messageID: scheduled.id, scheduleID: scheduleID, revision: revision)
        }
        return wakeIsAuthorized(.peerMessages, paneID: paneID, at: now) ? .peerMessages : nil
    }

    /// Revalidate the captured reason immediately before its transport acts.
    func wakeIsAuthorized(_ reason: PeerWakeReason, paneID: PaneID, at now: Date) -> Bool {
        _ = revision
        guard !isReadOnly else { return false }
        switch reason {
        case .peerMessages:
            return autoDeliverWhenIdle(paneID: paneID) && records.values.contains {
                $0.origin == .peer && mayOffer($0, paneID: paneID, at: now)
                    && now.timeIntervalSince($0.createdAt) <= PeerMessageLimits.queuedExpiry
            }
        case .scheduledPrompt(let messageID, let scheduleID, let revision):
            guard let record = records[messageID], record.state == .queued,
                  record.scheduleID == scheduleID, record.scheduleRevision == revision else { return false }
            return scheduledAuthorityIsValid(record, paneID: paneID, at: now)
        }
    }

    /// Loads every row; `offered` becomes `unconfirmed` (a relaunch cannot
    /// have kept the curl connection that would have confirmed it), `queued`
    /// older than `PeerMessageLimits.queuedExpiry` becomes `expired`, both
    /// stamped `terminalAt = now` (the moment they were RECOVERED as
    /// terminal, never a stale earlier timestamp), and only then are
    /// terminal rows past retention purged.
    func load(now: Date = Date()) {
        if scheduledTransitionPaused {
            if reconcileScheduledTransitions(at: now) {
                scheduledTransitionPaused = false
                promptScheduleFailure = nil
                weeklyUsagePromptFailure = nil
                bumpRevision()
            }
            return
        }
        var schedulesLoaded = false
        let loaded: [PeerMessageRecord]
        do {
            loaded = try store.loadAll()
        } catch {
            promptScheduleFailure = .unavailable
            weeklyUsagePromptFailure = .unavailable
            return
        }
        do {
            let schedules = try store.loadPromptSchedules()
            promptSchedules = Dictionary(uniqueKeysWithValues: schedules.map { ($0.paneID, $0) })
            schedulesLoaded = true
            if !scheduledTransitionPaused { promptScheduleFailure = nil }
        } catch {
            promptScheduleFailure = .unavailable
        }
        do {
            replaceWeeklyUsagePrompts(try store.loadWeeklyUsagePromptTriggers())
            weeklyUsagePromptFailure = nil
        } catch { weeklyUsagePromptFailure = .unavailable }
        records = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
        if !scheduledTransitionPaused {
            offeredToken = [:]
            scheduledDeliveryByToken = [:]
        }
        lastReportedState = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0.state) })
        // Each read has its own do/catch: one failing read never discards
        // the other, and a failed default reads OFF (fail-safe).
        do {
            autoDeliverOverrides = try store.loadAutoDeliverOverrides()
            autoDeliverOverridesLoadFailed = false
        } catch {
            Log.store.error("MessageCenter: could not load auto-deliver overrides; auto-deliver is off for every pane until each is set again or KlassTerm relaunches: \(String(describing: error), privacy: .public)")
            autoDeliverOverrides = [:]
            autoDeliverOverridesLoadFailed = true
        }
        autoDeliverResolvedPanes = []
        do {
            autoDeliverDefault = try store.loadAutoDeliverDefault()
        } catch {
            Log.store.error("MessageCenter: could not load the auto-deliver default; reading OFF: \(String(describing: error), privacy: .public)")
            autoDeliverDefault = false
        }

        var changed: [PeerMessageRecord] = []
        for original in loaded {
            var record = original
            // Amendment 2 (F2b): a `queued`/`offered` row whose recipient
            // was nulled on disk (`ON DELETE SET NULL`) but never repaired
            // in memory (an older build, or a row this build never touched)
            // is never deliverable and never counted - checked first, ahead
            // of the ordinary offered/expiry repairs below.
            if (record.state == .queued || record.state == .offered), record.recipientPaneID == nil {
                record.state = .recipientDeleted
                record.terminalAt = now
            } else if record.state == .offered {
                record.state = .unconfirmed
                record.terminalAt = now
            } else if record.state == .queued,
                      (record.origin == .scheduledPrompt ? record.expiresAt.map({ now >= $0 }) == true : now.timeIntervalSince(record.createdAt) > PeerMessageLimits.queuedExpiry) {
                record.state = .expired
                record.terminalAt = now
            } else {
                continue
            }
            // `lastReportedState` above was seeded from the LOADED
            // (pre-transition) state and is deliberately left there - a
            // relaunch recovery is exactly the kind of change a sender was
            // never told about, so it must still read as new on the next
            // `receive` call, the same reasoning `noteTokenRetired`/
            // `noteRecipientRemoved` document.
            changed.append(record)
        }
        guard !isReadOnly else { return }
        do {
            if !changed.isEmpty {
                try store.update(writable(changed))
                for record in changed { records[record.id] = record }
            }
            let cutoff = now.addingTimeInterval(-PeerMessageLimits.terminalRetention)
            _ = try store.deleteTerminal(olderThan: cutoff, keepingNewest: PeerMessageLimits.maxRetainedTerminalRows)
            let survivors = try store.loadAll()
            records = Dictionary(uniqueKeysWithValues: survivors.map { ($0.id, $0) })
            if schedulesLoaded {
                offeredToken = [:]
                scheduledDeliveryByToken = [:]
                scheduledTransitionPaused = false
                ineligibleConfirmations = []
                retiredDeliveryTokens = []
                promptScheduleFailure = nil
                bumpRevision()
            }
        } catch {
            promptScheduleFailure = .persistenceFailed
        }
    }

    /// The send rules, in evaluation order (plan section 3.3). The first
    /// failing check refuses. Pre-admission refusals consume no rate token;
    /// a store-insert failure after admission still spends that token.
    /// Every refusal is still stored (constraint 4's "tripped guard in the
    /// log"), except `storeUnavailable`, which the store itself cannot take.
    func send(from sender: PeerEndpoint, toPaneID: PaneID, body: String, inReplyTo: PeerMessageID?, directory: any PeerDirectory, at now: Date) -> PeerSendResult {
        let hop = sendGuard.nextHop(for: sender.paneID)

        guard !isReadOnly else {
            return PeerSendResult(messageID: nil, status: "refused", refusal: .storeUnavailable, recipientLifecycle: nil, hop: hop)
        }

        func refuse(_ refusal: PeerMessageRefusal, body storedBody: String, recipientLifecycle: String?) -> PeerSendResult {
            // Amendment 2 (F2a): a refusal's `recipientPaneID` is a real,
            // live pane id only when a row for it actually exists - never
            // `toPaneID` blindly, since `.unknownRecipient` (and every
            // `validateBody` refusal, which runs before the recipient is
            // even looked up) can name a pane that was never real. Writing
            // a dead id fails the `REFERENCES pane(id)` foreign key on real
            // GRDB and the `try?` below drops the row silently.
            let recipientRow = directory.peerEndpoint(for: toPaneID)
            let recipientPaneID: PaneID? = recipientRow != nil ? toPaneID : nil
            let recipientName = recipientRow?.displayName ?? "(unknown pane \(toPaneID.rawValue.uuidString.lowercased()))"
            let record = PeerMessageRecord(
                seq: nil,
                id: PeerMessageID(),
                senderPaneID: sender.paneID,
                senderName: sender.displayName,
                senderWorkstreamName: sender.workstreamName,
                recipientPaneID: recipientPaneID,
                recipientName: recipientName,
                body: storedBody,
                hop: hop,
                inReplyTo: inReplyTo,
                state: .refused,
                refusal: refusal,
                createdAt: now,
                offeredAt: nil,
                offeredVia: nil,
                toolUseID: nil,
                terminalAt: now
            )
            var messageID: PeerMessageID?
            if let inserted = try? store.insert(record) {
                records[inserted.id] = inserted
                lastReportedState[inserted.id] = .refused
                messageID = inserted.id
                bumpRevision()
            } else {
                Log.store.error("MessageCenter: refusal insert failed for pane=\(toPaneID.rawValue.uuidString, privacy: .public) refusal=\(refusal.rawValue, privacy: .public)")
            }
            return PeerSendResult(messageID: messageID, status: "refused", refusal: refusal, recipientLifecycle: recipientLifecycle, hop: hop)
        }

        if let refusal = PeerMessageText.validateBody(body) {
            let storedBody: String
            switch refusal {
            case .bodyTooLong:
                storedBody = PeerMessageText.overLongBodyPreview(body)
            case .invalidCharacters:
                storedBody = PeerMessageText.invalidCharactersPreview
            default:
                storedBody = body
            }
            return refuse(refusal, body: storedBody, recipientLifecycle: nil)
        }

        guard toPaneID != sender.paneID else {
            return refuse(.selfAddressed, body: body, recipientLifecycle: nil)
        }

        guard let recipient = directory.peerEndpoint(for: toPaneID) else {
            return refuse(.unknownRecipient, body: body, recipientLifecycle: nil)
        }
        guard recipient.isAddressable else {
            return refuse(.unsupportedRecipient, body: body, recipientLifecycle: directory.peerLifecycle(for: toPaneID))
        }

        let backlog = records.values.filter { $0.recipientPaneID == toPaneID && !$0.state.isTerminal }.count
        guard backlog < PeerMessageLimits.maxPendingPerRecipient else {
            return refuse(.recipientQueueFull, body: body, recipientLifecycle: directory.peerLifecycle(for: toPaneID))
        }

        guard sendGuard.consumeRateToken(sender: sender.paneID, at: now) else {
            return refuse(.senderRateLimit, body: body, recipientLifecycle: directory.peerLifecycle(for: toPaneID))
        }

        let record = PeerMessageRecord(
            seq: nil,
            id: PeerMessageID(),
            senderPaneID: sender.paneID,
            senderName: sender.displayName,
            senderWorkstreamName: sender.workstreamName,
            recipientPaneID: toPaneID,
            recipientName: recipient.displayName,
            body: body,
            hop: hop,
            inReplyTo: inReplyTo,
            state: .queued,
            refusal: nil,
            createdAt: now,
            offeredAt: nil,
            offeredVia: nil,
            toolUseID: nil,
            terminalAt: nil
        )
        guard let inserted = try? store.insert(record) else {
            return PeerSendResult(messageID: nil, status: "refused", refusal: .storeUnavailable, recipientLifecycle: directory.peerLifecycle(for: toPaneID), hop: hop)
        }
        records[inserted.id] = inserted
        lastReportedState[inserted.id] = .queued
        bumpRevision()
        // Amendment 2 (F4): the send-side auto-deliver trigger - fired
        // AFTER the insert actually committed, with the recipient, so
        // `PaneWorkspace` can schedule a nudge without waiting for a `Stop`.
        onQueued?(toPaneID)
        return PeerSendResult(messageID: inserted.id, status: "queued", refusal: nil, recipientLifecycle: directory.peerLifecycle(for: toPaneID), hop: hop)
    }

    /// `receive_messages`: expires anything now past `queuedExpiry` lazily,
    /// packs the caller's remaining queue within its CLI's budget, persists
    /// the offer under `token` BEFORE returning it (SP-5), and reports the
    /// caller's own sent messages whose state changed since its last call.
    /// The public return shape is kept EXACTLY as it was before Amendment 2
    /// (three fields) - `KlassTermTests/MessageCenterTests.swift`'s own
    /// test helper declares this method's return type explicitly as that
    /// three-field tuple, so widening it here is a compile break in a file
    /// this pass may not edit, not a red test. `receiveTrackingOffers(...)`
    /// below is the real implementation and the one the `/mcp` route calls
    /// for the fourth field (F8b); this wraps it and drops that field.
    func receive(token: SpawnToken, pane: PeerDeliveryTarget, toolUseID: String?, at now: Date) -> (text: String?, more: Bool, receipts: [PeerMessageRecord]) {
        let result = receiveTrackingOffers(token: token, pane: pane, toolUseID: toolUseID, at: now)
        return (result.text, result.more, result.receipts)
    }

    /// Amendment 2 (F8b): same pull as `receive(token:pane:toolUseID:at:)`,
    /// but also names exactly the ids this call itself just offered (empty
    /// when nothing was), so the `/mcp` route can requeue them if the
    /// response carrying them never reaches the client.
    func receiveTrackingOffers(token: SpawnToken, pane: PeerDeliveryTarget, toolUseID: String?, at now: Date) -> (text: String?, more: Bool, receipts: [PeerMessageRecord], offered: [PeerMessageID]) {
        guard !retiredDeliveryTokens.contains(token) else { return (nil, false, [], []) }
        expireOverdueQueued(for: pane.paneID, at: now)

        let ordered = records.values
            .filter { mayOffer($0, paneID: pane.paneID, at: now) }
            .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        let budget = PeerMessageLimits.contextBudget(for: pane.cli)
        let packed = PeerMessageText.pack(ordered, budgetUTF16: budget)
        let more = packed.included.count < ordered.count

        guard !packed.included.isEmpty else {
            return (nil, more, receiptsForCaller(pane.paneID), [])
        }

        var toCommit: [PeerMessageRecord] = []
        for id in packed.included {
            guard var record = records[id] else { continue }
            record.state = .offered
            record.offeredAt = now
            record.offeredVia = .tool
            record.toolUseID = toolUseID
            toCommit.append(record)
        }
        let publish = {
            for record in toCommit {
                self.records[record.id] = record
                self.offeredToken[record.id] = token
                self.sendGuard.noteOffered(hop: record.hop, to: pane.paneID)
            }
        }
        if containsScheduled(toCommit) {
            guard commitScheduledTransition(toCommit, publish: publish) else {
                return (nil, more, receiptsForCaller(pane.paneID), [])
            }
            return (packed.text, more, receiptsForCaller(pane.paneID), packed.included)
        }
        guard (try? store.update(writable(toCommit))) != nil else {
            // SP-5's tool half: persistence failed, so nothing is offered
            // and every one of these messages stays `queued`.
            return (nil, more, receiptsForCaller(pane.paneID), [])
        }
        for record in toCommit {
            records[record.id] = record
            offeredToken[record.id] = token
            // Plan section 3.3: "offering a message to pane P sets
            // P.peerHop = max(P.peerHop, message.hop)", by hook or by tool -
            // this is the tool half.
            sendGuard.noteOffered(hop: record.hop, to: pane.paneID)
        }
        bumpRevision()
        return (packed.text, more, receiptsForCaller(pane.paneID), packed.included)
    }

    /// Every message still `offered` under `token` becomes `unconfirmed`
    /// (D9, SP-4). Touches only offers made under exactly this token - a
    /// different token for the same pane, or a message that has since
    /// confirmed, is untouched.
    ///
    /// **Never touches `lastReportedState` here.** That map is exclusively
    /// `receiptsForCaller`'s bookkeeping of what the SENDER has already been
    /// told; a state MUTATION (this method, `noteRecipientRemoved`, `load`)
    /// must leave it alone so the next `receive` call still sees this
    /// transition as a change worth reporting. Updating it here would mark
    /// the transition as already-reported before the sender ever heard
    /// about it - the defect that made `receiptsReportStateChangesSinceTheCallersLastCall`
    /// and `receiptsAreCappedAtFifty` both under-report.
    func noteTokenRetired(_ token: SpawnToken) {
        // Amendment 2 (F9): a retiring token's own claimed main session id
        // goes with it - a later spawn mints a fresh token and, if it
        // clears again, must earn its own new id.
        mainSessionIDByToken.removeValue(forKey: token)
        scheduledDeliveryByToken.removeValue(forKey: token)
        let affectedIDs = Array(offeredToken.filter { $0.value == token }.keys)
        guard !affectedIDs.isEmpty else { return }
        let candidates = affectedIDs.compactMap { id -> PeerMessageRecord? in
            guard var record = records[id], record.state == .offered else { return nil }
            record.state = .unconfirmed
            record.terminalAt = Date()
            return record
        }
        if containsScheduled(candidates) {
            let committed = commitScheduledTransition(candidates, fenceOnFailure: true) {
                for record in candidates { self.records[record.id] = record }
                for id in affectedIDs { self.leaveOffered(id) }
            }
            if !committed {
                retiredDeliveryTokens.insert(token)
                ineligibleConfirmations.formUnion(affectedIDs)
            }
            return
        }
        var changed: [PeerMessageRecord] = []
        for id in affectedIDs {
            // Amendment 2 (F16c): clears `offeredToken` REGARDLESS of the
            // record's current state - a row `noteRecipientRemoved` already
            // moved to `recipientDeleted` (or any other transition out of
            // `.offered`) must not leave this token pointing at it forever.
            // The old code's `continue` (below) used to skip straight past
            // this line whenever the state guard failed, which is exactly
            // the leak.
            leaveOffered(id)
            guard var record = records[id], record.state == .offered else { continue }
            record.state = .unconfirmed
            record.terminalAt = Date()
            records[id] = record
            changed.append(record)
        }
        if !changed.isEmpty {
            let committed = (try? store.update(writable(changed))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(changed) }
        }
    }

    /// Amendment 2 (F2b, F16c): the one place `offeredToken` is ever
    /// cleared - called from every transition out of `.offered` (a
    /// confirmation, a token retiring, a recipient being removed), so no
    /// entry can ever outlive the offer it names.
    private func leaveOffered(_ id: PeerMessageID) {
        offeredToken.removeValue(forKey: id)
    }

    /// Amendment 3 (A3-3, SP-32): the one filter every write batch passes
    /// through before reaching `store.update` - a record carrying an
    /// unrecognised stored state (`unrecognisedRawState != nil`) is never
    /// rewritten by this build, whichever mutator assembled the batch. The
    /// in-memory `records[id]` mirror (recipient/sender FK nulling
    /// included) is set independently of this filter; only the DISK write
    /// is skipped, and the database's own `ON DELETE SET NULL` still nulls
    /// a nulled-in-memory-only recipient column once that pane's row is
    /// actually removed.
    private func writable(_ records: [PeerMessageRecord]) -> [PeerMessageRecord] {
        records.filter { $0.unrecognisedRawState == nil }
    }

    /// Every `queued`/`offered` message addressed to `paneID` becomes
    /// `recipientDeleted` (M8); a message this pane SENT keeps its state but
    /// has its `senderPaneID` cleared, its name snapshot kept (M9's database
    /// backstop, applied here rather than left to the GRDB `ON DELETE SET
    /// NULL` alone, so the in-memory index and a persisted read agree).
    ///
    /// **Never touches `lastReportedState`** - see `noteTokenRetired`'s own
    /// comment for why.
    ///
    /// Amendment 2 (F2b, SP-22): `recipientPaneID` is nulled here on EVERY
    /// record addressed to `paneID`, not only non-terminal ones - memory
    /// must mirror `ON DELETE SET NULL` for a row this method leaves alone
    /// otherwise (a `.delivered` row, say), or a LATER batch touching that
    /// row would still carry the dead id and fail the foreign key on real
    /// GRDB, rolling back everything else in that same transaction with it.
    func noteRecipientRemoved(_ paneID: PaneID) {
        // Mirror the disk's `ON DELETE CASCADE` of the pane's setting row
        // before the write batch below (AD20).
        autoDeliverOverrides.removeValue(forKey: paneID)
        autoDeliverResolvedPanes.remove(paneID)
        var changed: [PeerMessageRecord] = []
        for original in records.values {
            var record = original
            var didChange = false
            if record.recipientPaneID == paneID {
                record.recipientPaneID = nil
                didChange = true
                if !record.state.isTerminal {
                    if record.state == .offered {
                        leaveOffered(record.id)
                    }
                    record.state = .recipientDeleted
                    record.terminalAt = Date()
                }
            }
            if record.senderPaneID == paneID {
                record.senderPaneID = nil
                didChange = true
            }
            guard didChange else { continue }
            records[record.id] = record
            changed.append(record)
        }
        if !changed.isEmpty {
            let committed = (try? store.update(writable(changed))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(changed) }
        }
    }

    func record(_ id: PeerMessageID) -> PeerMessageRecord? {
        records[id]
    }

    // MARK: - Slice C: human surfaces

    /// A human dismissed a `queued` message (row R15): `dismissed`,
    /// terminal, persisted; `false` (and no change) for any other state.
    @discardableResult
    func dismiss(_ id: PeerMessageID) -> Bool {
        guard !isReadOnly, var record = records[id], record.state == .queued else { return false }
        record.state = .dismissed
        record.terminalAt = Date()
        guard (try? store.update(writable([record]))) != nil else { return false }
        records[id] = record
        bumpRevision()
        if let paneID = record.recipientPaneID { onRecipientBacklogChanged?(paneID) }
        return true
    }

    /// Ordinary peer `queued` messages per pane, for the waiting badge; a pane with none
    /// is absent. Amendment 2 (F16b): a `queued` row past
    /// `PeerMessageLimits.queuedExpiry` is excluded here, at READ time, with
    /// no write - the state itself still flips only at the next boundary,
    /// pull or load.
    /// Amendment 3 (falsifier round 2): `now` is the caller's own clock,
    /// read here rather than an independent `Date()`, so a test can drive
    /// the overdue boundary exactly; every production caller defaults it
    /// to `Date()`.
    func waitingCounts(for paneIDs: some Sequence<PaneID>, at now: Date = Date()) -> [PaneID: Int] {
        // Amendment 2 (F3): registers this read with Observation, so a
        // view holding this call re-renders on the next `bumpRevision()`.
        _ = revision
        let idSet = Set(paneIDs)
        var counts: [PaneID: Int] = [:]
        for record in records.values where record.state == .queued {
            guard record.origin == .peer, record.hasValidSource else { continue }
            guard now.timeIntervalSince(record.createdAt) <= PeerMessageLimits.queuedExpiry else { continue }
            guard let recipientID = record.recipientPaneID, idSet.contains(recipientID) else { continue }
            counts[recipientID, default: 0] += 1
        }
        return counts
    }

    /// Every message whose sender or recipient is in `paneIDs`, created at
    /// or after `since`, newest first.
    func messages(involving paneIDs: Set<PaneID>, since: Date) -> [PeerMessageRecord] {
        _ = revision
        return records.values
            .filter { record in
                guard record.createdAt >= since else { return false }
                if let senderID = record.senderPaneID, paneIDs.contains(senderID) { return true }
                if let recipientID = record.recipientPaneID, paneIDs.contains(recipientID) { return true }
                return false
            }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                return (lhs.seq ?? 0) > (rhs.seq ?? 0)
            }
    }

    /// The effective auto-deliver value: the pane's own choice if it has
    /// one, else the global default.
    func autoDeliverWhenIdle(paneID: PaneID) -> Bool {
        _ = revision
        if let choice = autoDeliverOverrides[paneID] { return choice }
        // SP-AD11: an unknown choice is OFF, never the default.
        if autoDeliverChoiceIsUnknown(paneID: paneID) { return false }
        return autoDeliverDefault
    }

    /// The global default (`appState.autoDeliverWhenIdleDefault`).
    var autoDeliverWhenIdleDefault: Bool {
        _ = revision
        return autoDeliverDefault
    }

    /// A pane's explicit choice (`panePeerMessaging`), or `nil` when it
    /// follows the default.
    func autoDeliverOverride(paneID: PaneID) -> Bool? {
        _ = revision
        return autoDeliverOverrides[paneID]
    }

    /// Plan Amendment 1 (SP-AD11): whether the last `load()` could not read
    /// the per-pane overrides.
    var autoDeliverOverridesUnavailable: Bool {
        _ = revision
        return autoDeliverOverridesLoadFailed
    }

    /// Plan Amendment 1 (SP-AD11): whether `paneID`'s own choice is unknown
    /// (overrides unreadable at `load()`, no in-memory override, and no
    /// successful per-pane write since).
    func autoDeliverChoiceIsUnknown(paneID: PaneID) -> Bool {
        _ = revision
        return autoDeliverOverridesLoadFailed
            && autoDeliverOverrides[paneID] == nil
            && !autoDeliverResolvedPanes.contains(paneID)
    }

    /// Whether auto-deliver may schedule or write for `paneID`: the
    /// effective value, and never while the store is read-only (SP-AD6;
    /// a read-only `/deliver` attaches nothing, so a nudge would be empty).
    func autoDeliverMayNudge(paneID: PaneID) -> Bool {
        !isReadOnly && autoDeliverWhenIdle(paneID: paneID)
    }

    /// Persists a pane's choice (`nil` clears it so the pane follows the
    /// default) and returns whether it took; a read-only store or a failed
    /// write leaves everything unchanged and returns `false` (R11).
    @discardableResult
    func setAutoDeliverWhenIdle(paneID: PaneID, _ enabled: Bool?) -> Bool {
        guard !isReadOnly, (try? store.setAutoDeliver(paneID: paneID, enabled)) != nil else { return false }
        if let enabled {
            autoDeliverOverrides[paneID] = enabled
        } else {
            autoDeliverOverrides.removeValue(forKey: paneID)
        }
        autoDeliverResolvedPanes.insert(paneID)
        bumpRevision()
        return true
    }

    /// Persists the global default; same refusal rules as the per-pane
    /// setter. Touches no override (SP-AD1).
    @discardableResult
    func setAutoDeliverWhenIdleDefault(_ enabled: Bool) -> Bool {
        guard !isReadOnly, (try? store.setAutoDeliverDefault(enabled)) != nil else { return false }
        autoDeliverDefault = enabled
        bumpRevision()
        return true
    }

    // MARK: - Slice B: hook delivery

    /// One `/deliver` request from `token` for `pane` (plan section 3.4).
    ///
    /// Order, and why: (1) row T10's tool-offer confirmation by
    /// `tool_use_id` runs FIRST and unconditionally - it is a cheap,
    /// token+id-keyed lookup, never "building a response," so it is exempt
    /// from both the main-session gate (a subagent's own `PostToolUse`
    /// confirms the offer IT received, labelled `deliveredToSubagent`) and
    /// the response-time budget. (2) the main-session gate (SP-7):
    /// anything else exits here, unchanged. Then the bookkeeping, for an
    /// authenticated main request of ANY age: the overdue-queued sweep, the
    /// scheduled-scope set or clear, the human hop reset and boundary
    /// confirmation (steps (4) and (5) below). (3) the response-time budget
    /// (SP-6), which gates content only: a request built more than
    /// `deliveryResponseBudget` after `acceptedAt` answers no body and
    /// offers nothing; every message stays queued.
    ///
    /// **Late requests still settle bookkeeping** (Delivery Input Safety,
    /// P). A late `Stop`, `UserPromptSubmit` or `SessionStart` is a later,
    /// independent signal that an earlier response was consumed, and its own
    /// lateness says nothing about that earlier offer. Skipping the
    /// bookkeeping left offers `offered` and the scheduled scope set, which
    /// blocked the next scheduled occurrence. The late request itself
    /// answers empty and offers nothing new.
    ///
    /// (4) a main-session `UserPromptSubmit` unconditionally resets the
    /// pane's hop chain (row G8) - Slice B has no "pending nudge" concept
    /// yet (that is Slice C's release feature), so every main-session human
    /// prompt counts as a fresh turn. (5) `confirmingEvents` (UserPromptSubmit,
    /// SessionStart, Stop) confirm every message still `offered` under this
    /// token, turning it `delivered` and re-raising the pane's hop to that
    /// message's own hop (this is what reconciles "reset before this
    /// request's own offers" with "the offer raised Bert's hop" - the
    /// re-raise happens whether a message is confirmed here or freshly
    /// offered below, so a `UserPromptSubmit`/`SessionStart`/`Stop` that
    /// only confirms an EARLIER offer, with nothing new to send, leaves the
    /// hop exactly where that earlier offer put it). (6) `SessionStart`
    /// answers the pane's instructions, counting only `queued` messages as
    /// "waiting" - never a body. (7) every other event that is not a
    /// `contentEvents` member (`Stop` included, M5) answers empty. (8) a
    /// content event (`UserPromptSubmit`/`PostToolUse`) packs and persists
    /// the caller's queued messages before returning them (SP-5); a
    /// read-only store or a failed commit offers nothing.
    ///
    /// Amendment 2: `promptKind` (F6: only `.human` resets the hop chain,
    /// classified by the caller from the raw `UserPromptSubmit` body - this
    /// method never sees the body itself) and `clock` (F8a: read again
    /// after the offer commits; past the budget the offer is reverted).
    /// Amendment 3 (A3-2, SP-31): the single source of main-session-ness
    /// for a `/deliver` request - `deliveryResponse` and
    /// `PaneWorkspace+PeerRelease.handlePeerReleaseSideEffects` both call
    /// this rather than each rebuilding the accepted set, so they can never
    /// disagree (finding 2: rebuilding a two-element set in the side
    /// effects silently dropped `mainSessionIDByToken[token]`, the third
    /// member). A `SessionStart` that passes the agent/cwd half of the
    /// main-session predicate is ALWAYS main, whatever session id it
    /// carries - that is how a `/clear`'s brand-new id is learned in the
    /// first place, and it is recorded here, as a side effect, into
    /// `mainSessionIDByToken[token]` (Amendment 2, F9). Every other event
    /// needs its id, when it has one, in the accepted set: the known id,
    /// the pane's own pending-`/clear` id, or the id this token's own
    /// `SessionStart` already introduced. An id in that set is main whatever
    /// its `cwd` (Worktree Main Session Delivery); the `SessionStart` branch
    /// above still uses placement, so a worktree-`cwd` `SessionStart` cannot
    /// introduce an id.
    func isMainDelivery(event: HookEvent, token: SpawnToken, pane: PeerDeliveryTarget) -> Bool {
        let isMainByPlacement = MainSessionPredicate.isMainSession(
            event,
            paneFolder: pane.folder,
            isContained: { candidate, ancestor in CanonicalPathGuard.contains(ancestor, candidate) }
        )
        if event.hookEventName == "SessionStart", isMainByPlacement {
            if let sessionID = event.sessionID {
                mainSessionIDByToken[token] = sessionID
            }
            return true
        }
        let acceptedSessionIDs = Set([pane.knownSessionID, pane.pendingClearSessionID, mainSessionIDByToken[token]].compactMap { $0 })
        return DeliveryGate.isMain(event, paneFolder: pane.folder, acceptedSessionIDs: acceptedSessionIDs, isContained: { candidate, ancestor in CanonicalPathGuard.contains(ancestor, candidate) })
    }

    func deliveryResponse(event: HookEvent, token: SpawnToken, pane: PeerDeliveryTarget, acceptedAt: Date, at now: Date, promptKind: DeliveryPromptKind = .unknown, clock: () -> Date = Date.init) -> DeliveryAnswer {
        guard !retiredDeliveryTokens.contains(token) else { return DeliveryAnswer(body: nil, offered: []) }
        if event.hookEventName == "PostToolUse", let toolUseID = event.toolUseID {
            confirmToolOffers(token: token, toolUseID: toolUseID, isSubagent: event.agentID != nil, at: now)
        }

        guard isMainDelivery(event: event, token: token, pane: pane) else {
            return DeliveryAnswer(body: nil, offered: [])
        }

        expireOverdueQueued(for: pane.paneID, at: now)

        if event.hookEventName == "UserPromptSubmit" {
            if case .scheduledPrompt(let id) = promptKind {
                scheduledDeliveryByToken[token] = id
            } else {
                scheduledDeliveryByToken.removeValue(forKey: token)
            }
        } else if event.hookEventName == "Stop" || event.hookEventName == "SessionStart" {
            scheduledDeliveryByToken.removeValue(forKey: token)
        }

        if event.hookEventName == "UserPromptSubmit", promptKind == .human {
            // Amendment 2 (F6, SP-25): only a genuinely human prompt resets
            // the hop chain now - a task-notification (an agent's own turn)
            // and an unclassifiable prompt both leave it alone, and an
            // auto-deliver nudge's OWN answering turn classifies
            // `.klasstermNudge`, which also does not reset (it already did,
            // at release time, if it was a human release at all).
            sendGuard.noteHumanTurn(for: pane.paneID)
        }

        if DeliveryResponder.confirmingEvents.contains(event.hookEventName) {
            confirmBoundaryOffers(token: token, paneID: pane.paneID, at: now)
        }

        // Content is budgeted; bookkeeping above is not. A request older than
        // the budget answers no body and offers nothing.
        guard now.timeIntervalSince(acceptedAt) <= PeerMessageLimits.deliveryResponseBudget else {
            return DeliveryAnswer(body: nil, offered: [])
        }

        if event.hookEventName == "SessionStart" {
            let waiting = records.values.filter { $0.origin == .peer && mayOffer($0, paneID: pane.paneID, at: now) }.count
            let text = PeerMessageText.sessionStartInstructions(
                paneID: pane.paneID,
                paneName: pane.displayName,
                workstreamID: pane.workstreamID,
                workstreamName: pane.workstreamName,
                waitingCount: waiting
            )
            return DeliveryAnswer(body: DeliveryResponder.responseBody(eventName: event.hookEventName, additionalContext: text), offered: [])
        }

        guard DeliveryResponder.contentEvents.contains(event.hookEventName) else {
            return DeliveryAnswer(body: nil, offered: [])
        }

        guard !isReadOnly else {
            return DeliveryAnswer(body: nil, offered: [])
        }

        let ordered = records.values
            .filter { record in
                guard mayOffer(record, paneID: pane.paneID, at: now) else { return false }
                if let scheduledID = scheduledDeliveryByToken[token] {
                    return record.origin == .scheduledPrompt && record.id == scheduledID
                }
                return record.origin == .peer
            }
            .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        let budget = PeerMessageLimits.contextBudget(for: pane.cli)
        let packed = PeerMessageText.pack(ordered, budgetUTF16: budget)
        guard !packed.included.isEmpty else {
            return DeliveryAnswer(body: nil, offered: [])
        }

        var toCommit: [PeerMessageRecord] = []
        for id in packed.included {
            guard var record = records[id] else { continue }
            record.state = .offered
            record.offeredAt = now
            record.offeredVia = .hook
            record.toolUseID = nil
            toCommit.append(record)
        }
        let publish = {
            for record in toCommit {
                self.records[record.id] = record
                self.offeredToken[record.id] = token
                self.sendGuard.noteOffered(hop: record.hop, to: pane.paneID)
            }
        }
        if containsScheduled(toCommit) {
            guard commitScheduledTransition(toCommit, publish: publish) else {
                return DeliveryAnswer(body: nil, offered: [])
            }
        } else {
            guard (try? store.update(writable(toCommit))) != nil else {
                return DeliveryAnswer(body: nil, offered: [])
            }
            publish()
            bumpRevision()
        }

        // Amendment 2 (F8a, SP-23): the budget is checked again AFTER the
        // commit - a slow write (a WAL busy wait, say) can land the offer
        // past `deliveryResponseBudget` even though the check above passed
        // before the write started. Failed scheduled reverts fence their
        // ownership; ordinary reverts drop it, so neither can later confirm
        // `delivered`. The revert write itself may still fail (row RD2), in
        // which case the row stays `offered` on disk - a later relaunch's
        // `load()` still recovers it to `unconfirmed`, at-most-once.
        let afterCommit = clock()
        if afterCommit.timeIntervalSince(acceptedAt) > PeerMessageLimits.deliveryResponseBudget {
            if containsScheduled(toCommit) {
                noteResponseSendFailed(toCommit.map(\.id), at: afterCommit)
                return DeliveryAnswer(body: nil, offered: [])
            }
            for record in toCommit {
                leaveOffered(record.id)
            }
            var reverted: [PeerMessageRecord] = []
            for original in toCommit {
                guard var record = records[original.id], record.state == .offered else { continue }
                record.state = .queued
                record.offeredAt = nil
                record.offeredVia = nil
                record.toolUseID = nil
                reverted.append(record)
            }
            if (try? store.update(writable(reverted))) != nil {
                for record in reverted {
                    records[record.id] = record
                }
                bumpRevision()
            }
            return DeliveryAnswer(body: nil, offered: [])
        }

        let body = DeliveryResponder.responseBody(eventName: event.hookEventName, additionalContext: packed.text ?? "")
        return DeliveryAnswer(body: body, offered: packed.included)
    }

    /// Row T10 / plan M14: every message still `offered` via `.tool` whose
    /// stored `toolUseID` equals this `PostToolUse` request's own, offered
    /// under exactly this token, confirms - `delivered` normally, or
    /// `deliveredToSubagent` when the request itself carries an `agent_id`
    /// (the SAME PostToolUse a subagent's own tool call produces). Runs
    /// regardless of the main-session gate (see `deliveryResponse`'s own
    /// comment): a subagent's `PostToolUse` is never main, but it still
    /// confirms the offer it received.
    private func confirmToolOffers(token: SpawnToken, toolUseID: String, isSubagent: Bool, at now: Date) {
        guard !retiredDeliveryTokens.contains(token) else { return }
        let matchingIDs = records.values
            .filter { $0.state == .offered && $0.toolUseID == toolUseID && offeredToken[$0.id] == token && !ineligibleConfirmations.contains($0.id) && !(scheduledTransitionPaused && $0.origin == .scheduledPrompt) }
            .map(\.id)
        guard !matchingIDs.isEmpty else { return }
        let candidates = matchingIDs.compactMap { id -> PeerMessageRecord? in
            guard var record = records[id] else { return nil }
            record.state = isSubagent ? .deliveredToSubagent : .delivered
            record.terminalAt = now
            return record
        }
        if containsScheduled(candidates) {
            _ = commitScheduledTransition(candidates, fenceOnFailure: true) {
                for record in candidates {
                    self.records[record.id] = record
                    self.leaveOffered(record.id)
                    if let recipientID = record.recipientPaneID {
                        self.sendGuard.noteOffered(hop: record.hop, to: recipientID)
                    }
                }
            }
            return
        }
        var changed: [PeerMessageRecord] = []
        for id in matchingIDs {
            guard var record = records[id] else { continue }
            let recipientID = record.recipientPaneID
            record.state = isSubagent ? .deliveredToSubagent : .delivered
            record.terminalAt = now
            records[id] = record
            leaveOffered(id)
            changed.append(record)
            if let recipientID {
                sendGuard.noteOffered(hop: record.hop, to: recipientID)
            }
        }
        if !changed.isEmpty {
            let committed = (try? store.update(writable(changed))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(changed) }
        }
    }

    /// Every message still `offered` under `token` (hook or tool alike -
    /// "with no matching PostToolUse, the next boundary confirmer confirms
    /// it as for a hook offer," plan section 3.4) becomes `delivered`, and
    /// re-raises `paneID`'s hop to that message's own hop - see
    /// `deliveryResponse`'s own comment for why a confirm-time raise is
    /// what a reset-then-confirm-only request needs to end up at the right
    /// hop.
    private func confirmBoundaryOffers(token: SpawnToken, paneID: PaneID, at now: Date) {
        guard !retiredDeliveryTokens.contains(token) else { return }
        let candidateIDs = offeredToken.filter { $0.value == token && !ineligibleConfirmations.contains($0.key) }.keys.filter {
            !(scheduledTransitionPaused && records[$0]?.origin == .scheduledPrompt)
        }
        let candidates = candidateIDs.compactMap { id -> PeerMessageRecord? in
            guard var record = records[id], record.state == .offered else { return nil }
            record.state = .delivered
            record.terminalAt = now
            return record
        }
        if containsScheduled(candidates) {
            _ = commitScheduledTransition(candidates, fenceOnFailure: true) {
                for record in candidates {
                    self.records[record.id] = record
                    self.leaveOffered(record.id)
                    self.sendGuard.noteOffered(hop: record.hop, to: paneID)
                }
            }
            return
        }
        var changed: [PeerMessageRecord] = []
        for id in candidateIDs {
            guard var record = records[id], record.state == .offered else { continue }
            record.state = .delivered
            record.terminalAt = now
            records[id] = record
            leaveOffered(id)
            changed.append(record)
            sendGuard.noteOffered(hop: record.hop, to: paneID)
        }
        if !changed.isEmpty {
            let committed = (try? store.update(writable(changed))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(changed) }
        }
    }

    /// The listener could not write a response carrying these offers
    /// (row D14): current, unexpired consent goes back to `queued`; expired
    /// or obsolete scheduled consent becomes terminal. Only still-`offered`
    /// rows can change
    /// (X7's guard - a message already confirmed `delivered`, or already
    /// `unconfirmed` from a token retirement that raced the send, is
    /// untouched).
    func noteResponseSendFailed(_ ids: [PeerMessageID], at now: Date = Date()) {
        let offered = ids.compactMap { records[$0] }.filter { $0.state == .offered }
        let ownershipUnavailable = offered.contains { record in
            guard record.origin == .scheduledPrompt, let paneID = record.recipientPaneID,
                  scheduledOccurrenceDeadline(record).map({ now >= $0 }) != true else { return false }
            return scheduledOwnershipIsValid(record, paneID: paneID, at: now) == nil
        }
        if containsScheduled(offered), scheduledTransitionPaused || promptScheduleFailure != nil || ownershipUnavailable {
            ineligibleConfirmations.formUnion(offered.map(\.id))
            scheduledTransitionPaused = true
            if promptScheduleFailure == nil { promptScheduleFailure = .persistenceFailed }
            bumpRevision()
            return
        }
        let candidates = ids.compactMap { id -> PeerMessageRecord? in
            guard var record = records[id], record.state == .offered else { return nil }
            if record.origin == .scheduledPrompt {
                if scheduledOccurrenceDeadline(record).map({ now >= $0 }) == true {
                    record.state = .expired
                    record.terminalAt = now
                    return record
                }
                if record.recipientPaneID.flatMap({ scheduledOwnershipIsValid(record, paneID: $0, at: now) }) != true {
                    record.state = .dismissed
                    record.terminalAt = now
                    return record
                }
            }
            record.state = .queued
            record.offeredAt = nil
            record.offeredVia = nil
            record.toolUseID = nil
            return record
        }
        if containsScheduled(candidates) {
            ineligibleConfirmations.formUnion(candidates.map(\.id))
            _ = commitScheduledTransition(candidates, fenceOnFailure: true) {
                for record in candidates {
                    self.records[record.id] = record
                    self.leaveOffered(record.id)
                    self.ineligibleConfirmations.remove(record.id)
                }
            }
            return
        }
        var changed: [PeerMessageRecord] = []
        for id in ids {
            guard var record = records[id], record.state == .offered else { continue }
            record.state = .queued
            record.offeredAt = nil
            record.offeredVia = nil
            record.toolUseID = nil
            records[id] = record
            leaveOffered(id)
            changed.append(record)
        }
        if !changed.isEmpty {
            let committed = (try? store.update(writable(changed))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(changed) }
        }
    }

    /// Row G8's direct entry: a human turn for `paneID` resets its hop
    /// chain to 0.
    func noteHumanTurn(paneID: PaneID) {
        sendGuard.noteHumanTurn(for: paneID)
    }

    /// Timers and delivery boundaries share the same transactional scheduled expiry.
    func expireScheduledPrompts(paneID: PaneID, at now: Date) {
        if !isReadOnly, promptScheduleFailure == nil,
           records.values.contains(where: {
               $0.recipientPaneID == paneID && $0.origin == .scheduledPrompt
                   && $0.state == .queued && $0.expiresAt.map({ now >= $0 }) == true
           }) {
            do {
                let mutation = try store.applyPromptSchedule(.expire(paneID: paneID), at: now)
                mirrorPromptSchedule(mutation, paneID: paneID)
            } catch {
                _ = scheduleError(error)
            }
        }
    }

    /// Shared by explicit receive and hook delivery before either offers content.
    private func expireOverdueQueued(for paneID: PaneID, at now: Date) {
        expireScheduledPrompts(paneID: paneID, at: now)
        var expiredNow: [PeerMessageRecord] = []
        for original in records.values where original.recipientPaneID == paneID && original.state == .queued {
            guard original.origin == .peer, original.hasValidSource else { continue }
            guard now.timeIntervalSince(original.createdAt) > PeerMessageLimits.queuedExpiry else { continue }
            var record = original
            record.state = .expired
            record.terminalAt = now
            records[record.id] = record
            // Deliberately not touched here either - see
            // `noteTokenRetired`'s comment: the sender has not been told
            // about this expiry yet, so it must still surface as a receipt.
            expiredNow.append(record)
        }
        if !expiredNow.isEmpty {
            let committed = (try? store.update(writable(expiredNow))) != nil
            bumpRevision()
            if committed { notifyWeeklyBacklogChanges(expiredNow) }
        }
    }

    /// The caller's own sent messages whose state changed since its last
    /// `receive` call (or since it was sent, for a message never yet
    /// reported), capped at `PeerMessageLimits.receiptsPerCall`, oldest
    /// first.
    private func receiptsForCaller(_ paneID: PaneID) -> [PeerMessageRecord] {
        let candidates = records.values
            .filter { $0.senderPaneID == paneID && lastReportedState[$0.id] != $0.state }
            .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        let capped = Array(candidates.prefix(PeerMessageLimits.receiptsPerCall))
        for record in capped {
            lastReportedState[record.id] = record.state
        }
        return capped
    }
}
