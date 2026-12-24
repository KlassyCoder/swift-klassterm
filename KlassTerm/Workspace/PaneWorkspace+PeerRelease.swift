import Foundation
import os

// Inter-Session Messaging, Slice C: the human surfaces' workspace half (plan
// section 3.5 as amended by Amendment 1): the message log rows, release,
// dismiss, the auto-deliver toggle, and the two test continuations.
//
// A separate file, like `PaneWorkspace+PeerDirectory.swift`, so the
// `PaneWorkspace.swift` diff stays small for the sibling merge. Any stored
// state these members need (pending nudges, unsent-nudge flags, scheduled
// tasks) is private state the implementation adds to `PaneWorkspace`.
//
// `PeerReleaseSourceScanTests.sendProgrammaticallyCallersAreGatedAndCarryNoPeerText`
// requires that every function calling `sendProgrammatically(` also
// literally calls `PeerReleaseGate.evaluate(` in its own body (not through a
// helper) - `releasePeerMessages`, `runPendingReleaseReturn` and
// `runScheduledAutoDeliver` each inline that call for exactly this reason,
// even though the boolean inputs are shared through small private helpers.

/// What a release click did (Amendment 1, section 6).
nonisolated enum PeerReleaseOutcome: Equatable, Sendable {
    case released
    case nothingWaiting
    case blocked(PeerReleaseBlock)

    /// Amendment 2 (F14): what the popover shows after a click.
    var userFacingText: String {
        switch self {
        case .released:
            return "Delivery prompt sent."
        case .nothingWaiting:
            return "Nothing is waiting."
        case .blocked(let block):
            return block.userFacingReason
        }
    }
}

/// Amendment 2 (F12): a per-pane mark tied to the session generation that
/// set it; another generation's mark reads as absent.
nonisolated struct PeerGenerationStamp: Equatable, Sendable {
    let generation: Int
    let at: Date
}

/// Delivery Input Safety, Amendment 1 (D3-A1): which writer set the live
/// `nudgePendingSince` stamp. A nudge KlassTerm typed into the terminal was
/// in the composer with any keys the human added; a Codex native-queue
/// nudge never touches the composer.
nonisolated enum PeerNudgeOrigin: Equatable, Sendable {
    /// KlassTerm typed the nudge into the PTY.
    case terminal
    /// Codex native queue; the composer is untouched.
    case nativeQueue
}

/// Amendment 2 (F1, F5): what this generation's main session has done.
nonisolated struct PeerPaneTurnState: Equatable, Sendable {
    let generation: Int
    var completedTurn: Bool
    var resumedCodexThreadID: UUID?
    /// The draft-keystroke sequence this generation's human prompts and
    /// answers to terminal-typed nudges have acknowledged (`PaneSession
    /// .submitBoundaryDraftSequence` when the prompt was processed, never
    /// moved backwards). `nil` until one has.
    var acknowledgedDraftSequence: UInt64?
}

/// One row of a workstream's message log popover.
nonisolated struct PeerMessageLogRow: Equatable, Identifiable, Sendable {
    let id: PeerMessageID
    let createdAt: Date
    /// The live name when the pane exists, the snapshot otherwise (M17).
    let senderName: String
    let recipientName: String
    let recipientPaneID: PaneID?
    let stateLabel: String
    let hop: Int
    /// One line.
    let preview: String
    let body: String
    /// For a refused row, explains the refusal and any retry guidance.
    let refusalText: String?
    let canRelease: Bool
    let canDismiss: Bool
    /// Amendment 1: the gate's `userFacingReason` when release is blocked
    /// by the gate; `nil` otherwise.
    let releaseBlockedReason: String?
}

extension PaneWorkspace {
    /// Every message involving `id`'s panes in the last 24 hours, newest
    /// first, with live names.
    func peerMessageLog(forWorkstream id: WorkstreamID, inWindow windowID: WindowID) -> [PeerMessageLogRow] {
        let paneIDs = Set((workstreams.panesByWorkstream[id] ?? []).map(\.id))
        guard !paneIDs.isEmpty else { return [] }
        let now = Date()
        let since = now.addingTimeInterval(-24 * 3_600)
        return messages.messages(involving: paneIDs, since: since).map { peerMessageLogRow(for: $0) }
    }

    /// A human click on "Deliver now": gate, nudge line, and (150 ms later,
    /// through the pending return) the CR. `now` stamps the pending-nudge
    /// marker (30 s).
    func releasePeerMessages(to paneID: PaneID, inWindow windowID: WindowID, at now: Date = Date()) -> PeerReleaseOutcome {
        guard case .terminal(let session)? = runtime(id: paneID) else { return .blocked(.notRunning) }
        let gate = PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: turnCompletedThisGeneration(paneID: paneID, generation: session.generation),
            possibleDraft: possibleDraft(paneID: paneID, session: session),
            nudgePending: isNudgePending(paneID, at: now, generation: session.generation),
            unsentNudge: isNudgeUnsent(paneID, session: session)
        )
        guard case .open = gate else {
            if case .closed(let block) = gate {
                Log.attention.notice("peer release: deliver now refused: pane=\(paneID.rawValue.uuidString, privacy: .public) block=\(String(describing: block), privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
                return .blocked(block)
            }
            return .blocked(.notRunning)
        }
        guard (messages.waitingCounts(for: [paneID])[paneID] ?? 0) > 0 else { return .nothingWaiting }

        // O10: a human-clicked release resets the hop chain immediately -
        // never deferred to the `UserPromptSubmit` that eventually answers
        // it, unlike auto-deliver (see `runScheduledAutoDeliver`'s comment).
        messages.noteHumanTurn(paneID: paneID)

        session.sendProgrammatically(Array(PeerMessageText.releaseNudge.utf8)[...])
        self.nudgePendingSince[paneID] = PeerGenerationStamp(generation: session.generation, at: now)
        self.nudgePendingOrigin[paneID] = .terminal
        schedulePendingReleaseReturn(paneID: paneID, session: session, origin: .human, writtenAt: now)
        return .released
    }

    /// A human dismissed a `queued` message.
    func dismissPeerMessage(_ id: PeerMessageID) {
        messages.dismiss(id)
    }

    /// The effective auto-deliver value: the pane's own choice if it has
    /// one, else the global default. Eligibility is deliberately not folded
    /// in (D6); it is enforced at schedule and write time.
    func autoDeliverPeerMessages(paneID: PaneID) -> Bool {
        messages.autoDeliverWhenIdle(paneID: paneID)
    }

    /// Persists the toggle through the one setter
    /// `PeerReleaseSourceScanTests.onlyTheWorkspaceSetterWritesTheToggle`
    /// requires. Amendment 2 (F15): refuses (writes nothing) when turning
    /// the toggle ON for a pane that is not eligible - turning it off
    /// always goes through, whatever the pane's CLI. This stores an
    /// explicit override the global default no longer affects. A
    /// successful ON schedules through the durable-conditions scheduler
    /// (D2): an idle pane has no other trigger for waiting messages.
    func setAutoDeliverPeerMessages(paneID: PaneID, enabled: Bool) {
        guard !enabled || autoDeliverPeerMessagesIsOffered(paneID: paneID) else { return }
        guard messages.setAutoDeliverWhenIdle(paneID: paneID, enabled) else { return }
        if enabled {
            scheduleAutoDeliverIfNeeded(paneID: paneID)
        }
    }

    /// Whether the pane has no explicit choice and follows the global
    /// default. A pane whose stored choice could not be read is neither:
    /// it reads OFF and offers "Use Default" (Amendment 1, SP-AD11).
    func autoDeliverPeerMessagesFollowsDefault(paneID: PaneID) -> Bool {
        messages.autoDeliverOverride(paneID: paneID) == nil && !messages.autoDeliverChoiceIsUnknown(paneID: paneID)
    }

    /// Whether the global default is ON.
    func autoDeliverPeerMessagesDefaultIsOn() -> Bool {
        messages.autoDeliverWhenIdleDefault
    }

    /// "Use Default": clears the pane's override so it follows the global
    /// default live. Schedules through the same scheduler (D2); the
    /// scheduler's own guards decide whether anything is due.
    func followAutoDeliverDefault(paneID: PaneID) {
        guard messages.setAutoDeliverWhenIdle(paneID: paneID, nil) else { return }
        scheduleAutoDeliverIfNeeded(paneID: paneID)
    }

    /// The Settings switch's setter, and the only route the default takes
    /// to the store (SP-AD7). Turning it ON sweeps every pane through the
    /// scheduler with `replacingPending: false` (D2, AD11): the scheduler
    /// checks durable conditions only, so a pane mid-turn still schedules
    /// and the continuation's full gate decides at write time.
    func setAutoDeliverPeerMessagesDefault(_ enabled: Bool) {
        guard messages.setAutoDeliverWhenIdleDefault(enabled) else { return }
        guard enabled else { return }
        for session in panes {
            scheduleAutoDeliverIfNeeded(paneID: session.id)
        }
    }

    /// The release gate for a pane as it stands now.
    func peerReleaseGate(paneID: PaneID) -> PeerReleaseGateResult {
        guard case .terminal(let session)? = runtime(id: paneID) else { return .closed(.notRunning) }
        let now = Date()
        return PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: turnCompletedThisGeneration(paneID: paneID, generation: session.generation),
            possibleDraft: possibleDraft(paneID: paneID, session: session),
            nudgePending: isNudgePending(paneID, at: now, generation: session.generation),
            unsentNudge: isNudgeUnsent(paneID, session: session)
        )
    }

    /// Automatic delivery supports Claude's guarded PTY path and Codex's
    /// native queue path. Shell panes have no peer delivery channel.
    func autoDeliverPeerMessagesIsOffered(paneID: PaneID) -> Bool {
        guard case .terminal(let session)? = runtime(id: paneID) else { return false }
        return PeerAutoDeliverEligibility.isOffered(cli: session.cli)
    }

    /// Amendment 2 (F10): the pane's MCP config names the listener's current
    /// `.ready` port. The one comparison `messagingWireValue` and the gate
    /// share.
    ///
    /// **Coordinator decision: the listener not being `.ready` at all closes
    /// the gate, same as it naming a different port.** A release types the
    /// nudge and then relies on the pane's own `UserPromptSubmit` reaching
    /// `/deliver` to attach the queued messages - with no listener up,
    /// nothing answers that request, so the nudge line ("...are attached to
    /// this prompt...") would be typed with nothing actually attached.
    /// Refusing is the safe direction. (`releaseIsRefusedWithoutMessaging`'s
    /// premise - stopping the whole listener before the control release - is
    /// being corrected on the test side, not here.)
    func peerChannelIsCurrent(_ session: PaneSession) -> Bool {
        guard case .ready(let port) = attention.listenerState else { return false }
        return session.messagingPort == port
    }

    /// Amendment 2 (F14): the log popover's footer, "Messages cannot be
    /// saved right now; sending and delivery are paused." when the message
    /// store is read-only, `nil` otherwise. Depends only on the store, so
    /// any window id serves.
    func peerMessageLogFooter(inWindow windowID: WindowID) -> String? {
        messages.isReadOnly ? "Messages cannot be saved right now; sending and delivery are paused." : nil
    }

    /// Amendment 2 (F4): whether an auto-deliver continuation is scheduled
    /// for the pane (row RR12 asserts it before running the continuation).
    func isAutoDeliverScheduledForTesting(paneID: PaneID) -> Bool {
        self.scheduledAutoDelivers[paneID] != nil
    }

    /// Re-review of Amendment 3: an identity for the pane's live
    /// auto-deliver schedule, so a test can tell a replaced schedule from
    /// the original without real-time sleeps. `nil` when none is pending.
    func autoDeliverScheduleIDForTesting(paneID: PaneID) -> UUID? {
        self.scheduledAutoDelivers[paneID]?.id
    }

    /// Runs the release CR continuation now, instead of after 150 ms
    /// (races X8, X11).
    func performPendingReleaseReturnForTesting(paneID: PaneID) {
        runPendingReleaseReturn(paneID: paneID)
    }

    /// Runs the scheduled auto-deliver continuation now, instead of after
    /// 2 s (race X9).
    func performScheduledAutoDeliverForTesting(paneID: PaneID) {
        guard let scheduleID = self.scheduledAutoDelivers[paneID]?.id else { return }
        runScheduledAutoDeliver(paneID: paneID, scheduleID: scheduleID)
    }

    /// Joins the actual currently owned child without driving its work.
    func awaitCodexPeerQueueForTesting(paneID: PaneID) async {
        let task = codexPeerQueueFlights[paneID]?.task
        await task?.value
    }

    func isCodexPeerQueueInFlightForTesting(paneID: PaneID) -> Bool {
        codexPeerQueueFlights[paneID] != nil
    }

    // MARK: - `/deliver` side effects (called from `PaneWorkspace.init`'s
    // `attention.onDeliveryRequest`)

    /// What every main-session `/deliver` request also does, none of which
    /// changes the request's own answer: records a completed turn or confirmed Codex resume and (F5)
    /// a submitted human/nudge prompt for this generation (F1, F7), clears
    /// a stuck `unsentNudge` and the pending-nudge marker on that same
    /// submitted prompt (RG5's prompt clearer, F7), and schedules an
    /// auto-deliver nudge on a `Stop` that still finds messages waiting
    /// (F4). `promptKind` is the SAME classification `deliveryResponse`
    /// itself was given for this request - decoded once, by the caller.
    /// Amendment 3 (A3-2, SP-31): `token` lets this call
    /// `MessageCenter.isMainDelivery` - the ONE source of main-session-ness
    /// for a `/deliver` request, shared with `deliveryResponse` - rather
    /// than rebuilding an accepted-id set here that silently omitted
    /// `mainSessionIDByToken[token]` (the third member; finding 2's actual
    /// defect: an id introduced by this token's own `SessionStart` but
    /// never adopted by `/hook` was then treated as not-main by this
    /// method, even though `deliveryResponse` itself already accepted it).
    /// Worktree Main Session Delivery: a second, attribution-free clearer
    /// runs for an event that is NOT main - a Claude `UserPromptSubmit`
    /// with no `agent_id` classified as a KlassTerm nudge or scheduled
    /// prompt clears the pending-nudge and unsent marks and does nothing
    /// else, so a future attribution fault degrades to delivery through
    /// `receive_messages` rather than a stall.
    func handlePeerReleaseSideEffects(event: HookEvent, token: SpawnToken, target: PeerDeliveryTarget, paneID: PaneID, promptKind: DeliveryPromptKind, acceptedAt: Date) {
        guard messages.isMainDelivery(event: event, token: token, pane: target) else {
            // Worktree Main Session Delivery (point 3): a submitted
            // KlassTerm nudge is its own proof the composer was consumed,
            // so it clears the two marks even when the event cannot be
            // attributed to the main session. Nothing else changes (no
            // turn credit, hop reset, offer or draft acknowledgement).
            // Claude only, no `agent_id`; a human, task-notification or
            // unclassifiable prompt never clears off-main.
            let scheduledSubmit: Bool
            if case .scheduledPrompt = promptKind { scheduledSubmit = true } else { scheduledSubmit = false }
            if event.hookEventName == "UserPromptSubmit", event.agentID == nil, target.cli == .claude,
               promptKind == .klasstermNudge || scheduledSubmit {
                self.unsentNudgeSetAt[paneID] = nil
                self.nudgePendingSince[paneID] = nil
                Log.attention.notice("peer release: nudge acknowledged outside the main session pane=\(paneID.rawValue.uuidString, privacy: .public)")
            }
            return
        }
        guard case .terminal(let session)? = runtime(id: paneID) else { return }
        // D7: a main-session hook from the held thread is the structured
        // evidence the nudge reached the TUI, so it lifts the hold.
        if let hold = self.codexQueuedNudges[paneID], hold.threadID == event.sessionID {
            self.codexQueuedNudges[paneID] = nil
        }
        let generation = session.generation
        var state = self.peerTurnState[paneID]
        if state?.generation != generation {
            state = PeerPaneTurnState(generation: generation, completedTurn: false, resumedCodexThreadID: nil, acknowledgedDraftSequence: nil)
        }
        guard var resolvedState = state else { return }

        let endsTurn = event.hookEventName == "Stop" || event.hookEventName == "StopFailure"
        if endsTurn {
            resolvedState.completedTurn = true
            session.noteMainDeliverStop(promptID: event.promptID)
        }
        let resumedCodex = event.hookEventName == "SessionStart" && event.source == "resume"
            && session.cli == .codex && event.sessionID != nil && event.sessionID == session.claudeSessionID
        if resumedCodex {
            resolvedState.resumedCodexThreadID = event.sessionID
        }
        let scheduledSubmit: Bool
        if case .scheduledPrompt = promptKind { scheduledSubmit = true } else { scheduledSubmit = false }
        if event.hookEventName == "UserPromptSubmit", promptKind == .human || promptKind == .klasstermNudge || scheduledSubmit {
            // F5: a submitted human prompt, or the answer to a nudge
            // KlassTerm typed into the terminal, is what lifts a possible
            // draft (Delivery Input Safety, Amendment 1). The nudge's
            // evidence is read from both marks BEFORE the clears below, and
            // raw (not through `isNudgeUnsent`, which a Codex recovery
            // Return would already have erased). A Codex native-queue nudge
            // never touches the composer, so it acknowledges nothing. F7:
            // the SAME submitted prompt also clears a pending nudge marker
            // and an unsent one - a task-notification or unclassifiable
            // prompt does neither. The acknowledgement covers draft
            // keystrokes only up to the newest keyboard Return recorded now,
            // so keys typed after that Return (this prompt's hook is
            // processed later than its Return) stay a possible draft.
            let pendingInGeneration = self.nudgePendingSince[paneID]?.generation == generation
            let unsentInGeneration = self.unsentNudgeSetAt[paneID]?.generation == generation
            let acknowledges = promptKind == .human
                || (promptKind == .klasstermNudge && PeerReleaseGate.nudgeMayAcknowledge(
                    unsentMarkInGeneration: unsentInGeneration,
                    pendingMarkInGeneration: pendingInGeneration,
                    pendingOrigin: self.nudgePendingOrigin[paneID]))
            if acknowledges {
                resolvedState.acknowledgedDraftSequence = PeerReleaseGate.advancedAcknowledgement(
                    current: resolvedState.acknowledgedDraftSequence,
                    submitBoundary: session.submitBoundaryDraftSequence
                )
            }
            self.unsentNudgeSetAt[paneID] = nil
            self.nudgePendingSince[paneID] = nil
        }
        // Amendment 1 (D10): a human main prompt on a Claude pane may clear
        // stale pending background prompts once its `/hook` turn is open.
        if event.hookEventName == "UserPromptSubmit", promptKind == .human, event.agentID == nil, session.cli == .claude {
            session.noteHumanMainPromptSubmit(promptID: event.promptID, acceptedAt: acceptedAt)
        }
        self.peerTurnState[paneID] = resolvedState
        reconcileWeeklyUsagePrompt(paneID: paneID)

        if endsTurn {
            // Re-review of Amendment 3: a main-session Stop replaces any
            // schedule a mid-turn send already made, so the continuation
            // that runs is timed from THIS turn's end, not from whenever
            // the send happened to land. A send never replaces (the
            // default `replacingPending: false` below) - only a Stop does.
            scheduleAutoDeliverIfNeeded(paneID: paneID, replacingPending: true)
            scheduleWithheldReturnResume(paneID: paneID)
        } else if resumedCodex {
            // Waiting messages may predate this confirmed resume.
            scheduleAutoDeliverIfNeeded(paneID: paneID)
        }
    }

    /// Amendment 2 (F4): the send-side auto-deliver trigger - `MessageCenter
    /// .onQueued` calls this directly. Schedules 2 s after either this or a
    /// main-session `Stop` finds `queued > 0` for an eligible,
    /// auto-deliver-enabled pane. Only one schedule per pane at a time.
    /// Not private: `PaneWorkspace.init` wires `messages.onQueued` to this,
    /// from a different file.
    ///
    /// **Amendment 3 (A3-1, SP-30), correcting Amendment 2's "check the full
    /// gate at its own time" text.** Checks only DURABLE conditions - ones
    /// no concurrently-arriving hook can be about to flip: the toggle,
    /// eligibility, a non-overdue `queued > 0`, `state == .running`,
    /// `messagingState == .available`, `peerChannelIsCurrent`, and
    /// prompt readiness from this generation’s Stop or matching Codex
    /// resume. Deliberately never reads `attention`,
    /// `possibleDraft`, `nudgePending` or `unsentNudge`: `/deliver` never
    /// feeds attention (SP-18), so a pane can be mid-turn on the `/hook`
    /// route (attention `.working`) at the exact moment its main-session
    /// `Stop` reaches `/deliver` on the OTHER route, 1-2 ms apart in either
    /// order (M13) - checking attention here would then refuse to schedule
    /// at all, and nothing would ever retry (rows AS1/AS2). Every actual
    /// PTY write is still gated by the full `PeerReleaseGate.evaluate` at
    /// its own time regardless (SP-19/20/21): `runScheduledAutoDeliver`,
    /// 2 s later, unchanged.
    ///
    /// Re-review of Amendment 3: `replacingPending` distinguishes the two
    /// callers. The send-side trigger (`MessageCenter.onQueued`, default
    /// `false`) leaves an existing schedule alone - a second send while one
    /// is already pending changes nothing. The main-session `Stop` trigger
    /// (`handlePeerReleaseSideEffects`, `true`) CANCELS an existing
    /// schedule and starts fresh, so a schedule a mid-turn send made is
    /// replaced by one timed from the turn's actual end, not from whenever
    /// the send happened to land. Either way, each schedule gets its own
    /// `id`, checked by `runScheduledAutoDeliver` before it does anything,
    /// so a cancelled task's continuation - even if it slips past its own
    /// `Task.isCancelled` check - can never act on a schedule it no longer
    /// owns.
    ///
    /// `peerRetryAttempt` marks a peer-message re-evaluation request. With
    /// `nil` this behaves as above and the new schedule stores attempt 0.
    /// With a value it only ever fills an empty slot: it returns unless the
    /// recomputed reason is `.peerMessages`, returns if any schedule exists
    /// (whatever `replacingPending` says), and otherwise stores that attempt.
    func scheduleAutoDeliverIfNeeded(
        paneID: PaneID,
        replacingPending: Bool = false,
        delay: Duration = PeerMessageLimits.autoDeliverDelay,
        peerRetryAttempt: Int? = nil
    ) {
        guard !codexPeerQueueIsQuitting else { return }
        if codexPeerQueueFlights[paneID] != nil {
            codexPeerQueueFlights[paneID]?.recheckRequested = true
            return
        }
        guard let reason = messages.automaticWakeReason(paneID: paneID, at: promptScheduleNowForTesting()) else { return }
        if peerRetryAttempt != nil {
            guard case .peerMessages = reason else { return }
        }
        if case .peerMessages = reason {
            guard messages.autoDeliverMayNudge(paneID: paneID),
                  (messages.waitingCounts(for: [paneID])[paneID] ?? 0) > 0 else { return }
        }
        guard case .terminal(let session)? = runtime(id: paneID) else { return }
        guard PeerAutoDeliverEligibility.isOffered(cli: session.cli) else { return }
        guard session.state == .running else { return }
        guard session.messagingState == .available else { return }
        guard peerChannelIsCurrent(session) else { return }
        guard autoDeliverPromptReady(session) else { return }
        if let existing = self.scheduledAutoDelivers[paneID] {
            guard peerRetryAttempt == nil, replacingPending || existing.wakeReason != reason else { return }
            existing.task.cancel()
        }
        let generation = session.generation
        let scheduleID = UUID()
        let sleep = promptScheduleSleepForTesting
        let task = Task { [weak self] in
            do { try await sleep(PromptScheduleSleepRequest(paneID: paneID, timerID: scheduleID, purpose: .wake, duration: delay)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.runScheduledAutoDeliver(paneID: paneID, scheduleID: scheduleID)
        }
        self.scheduledAutoDelivers[paneID] = PeerAutoDeliverSchedule(id: scheduleID, generation: generation, task: task, wakeReason: reason, retryAttempt: peerRetryAttempt ?? 0)
    }

    // MARK: - Idle Reconcile Delivery (2026-12-22)

    /// Plan step 4: the one entry point a busy-to-open change of the release
    /// read runs (`PaneSession.onReleaseAttentionOpened`, wired in
    /// `wire(_:)`). Starts a withheld Return's resume, then fills an empty
    /// wake slot with the default `replacingPending: false`, so it never
    /// disturbs a ladder retry or a Stop's schedule. It inherits every
    /// durable guard of `scheduleAutoDeliverIfNeeded`.
    func reconcileAutomaticWake(paneID: PaneID) {
        scheduleWithheldReturnResume(paneID: paneID)
        scheduleAutoDeliverIfNeeded(paneID: paneID)
    }

    /// Plan step 6: keeps what a later resume needs after the CR continuation
    /// withheld the Return. Claude only; the moved-keystroke site never
    /// calls this (a human typed, so there is nothing to resume).
    private func recordWithheldReturn(paneID: PaneID, session: PaneSession, pending: PeerReleasePendingReturn, unsentStamp: PeerGenerationStamp) {
        guard session.cli == .claude else { return }
        withheldReturns[paneID] = PeerWithheldReturn(
            origin: pending.origin,
            generation: pending.generation,
            wakeReason: pending.wakeReason,
            keystrokeCountAtWrite: pending.keystrokeCountAtWrite,
            unsentStamp: unsentStamp,
            nudgeWrittenAt: pending.nudgeWrittenAt
        )
    }

    /// Plan step 6: starts the 2 s resume sleep for a withheld Return. Only
    /// when a record exists for the session's current generation and no
    /// resume is already pending. The 2 s matches the Stop wake so a CR is
    /// never written while the turn's synchronous Stop hook still runs.
    func scheduleWithheldReturnResume(paneID: PaneID) {
        guard !codexPeerQueueIsQuitting,
              let record = withheldReturns[paneID],
              withheldReturnResumes[paneID] == nil,
              case .terminal(let session)? = runtime(id: paneID),
              session.generation == record.generation else { return }
        let resumeID = UUID()
        let sleep = promptScheduleSleepForTesting
        let task = Task { [weak self] in
            do { try await sleep(PromptScheduleSleepRequest(paneID: paneID, timerID: resumeID, purpose: .resumeReturn, duration: PeerMessageLimits.autoDeliverDelay)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.runWithheldReturnResume(paneID: paneID, resumeID: resumeID)
        }
        withheldReturnResumes[paneID] = PeerWithheldReturnResume(id: resumeID, generation: session.generation, task: task)
    }

    /// Plan step 6: the resume continuation. Writes the CR alone (never a
    /// second nudge) when the human has not typed since the nudge write, the
    /// nudge is still unsent, and the full gate is open. Identity first, so a
    /// stale continuation never acts on a replacement.
    func runWithheldReturnResume(paneID: PaneID, resumeID: UUID) {
        guard let slot = withheldReturnResumes[paneID], slot.id == resumeID else { return }
        withheldReturnResumes[paneID] = nil
        slot.task.cancel()
        guard let record = withheldReturns[paneID] else { return }
        let paneUUID = paneID.rawValue.uuidString
        guard case .terminal(let session)? = runtime(id: paneID), session.cli == .claude,
              session.generation == record.generation, slot.generation == record.generation,
              unsentNudgeSetAt[paneID] == record.unsentStamp else {
            withheldReturns[paneID] = nil
            return
        }
        if session.keystrokeCount != record.keystrokeCountAtWrite {
            withheldReturns[paneID] = nil
            Log.attention.notice("peer release: resume dropped: pane=\(paneUUID, privacy: .public) reason=humanInput")
            return
        }
        guard !codexPeerQueueIsQuitting else {
            Log.attention.notice("peer release: resume kept: pane=\(paneUUID, privacy: .public) reason=quitting")
            return
        }
        let now = automaticWakeNow(record.wakeReason)
        if record.origin == .autoDeliver, !withheldResumeIsAuthorized(record, paneID: paneID, at: now) {
            Log.attention.notice("peer release: resume kept: pane=\(paneUUID, privacy: .public) reason=authority")
            return
        }
        if case .scheduledPrompt = record.wakeReason, autoDeliverQuietTimeRemaining(for: session, at: now) != nil {
            Log.attention.notice("peer release: resume kept: pane=\(paneUUID, privacy: .public) reason=quietPeriod")
            return
        }
        let gate = PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: turnCompletedThisGeneration(paneID: paneID, generation: session.generation),
            possibleDraft: possibleDraft(paneID: paneID, session: session),
            nudgePending: false,
            unsentNudge: false
        )
        guard case .open = gate else {
            if case .closed(let block) = gate {
                Log.attention.notice("peer release: resume kept: pane=\(paneUUID, privacy: .public) gate=\(String(describing: block), privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            }
            return
        }
        session.sendProgrammatically([0x0d][...])
        unsentNudgeSetAt[paneID] = nil
        nudgePendingSince[paneID] = PeerGenerationStamp(generation: session.generation, at: now)
        nudgePendingOrigin[paneID] = .terminal
        withheldReturns[paneID] = nil
        Log.attention.notice("peer release: withheld return resumed: pane=\(paneUUID, privacy: .public)")
    }

    /// The automatic-origin authority for a resume (Amendment 1, D5'). The
    /// nudge is already in the composer under an authorized wake, so the
    /// resume asks only whether it is still wanted. Either `wakeIsAuthorized`
    /// passes (a still-queued valid message), or, for a peer wake with the
    /// toggle on, some valid peer message to this pane created within
    /// `queuedExpiry` is `.offered`, `.delivered` or `.deliveredToSubagent`
    /// with `offeredAt ?? terminalAt` at or after the nudge write this record
    /// withheld. Anchoring at the write (not the withhold) keeps a message the
    /// task-notification turn offered inside the 150 ms gap. A message
    /// consumed before the write, another pane's message, a dismissed one, or
    /// the toggle off all refuse. The cost is a redundant model turn when the
    /// task-notification turn already delivered the message; that is
    /// preferred to an unsent nudge, which stops all auto-delivery to the pane.
    private func withheldResumeIsAuthorized(_ record: PeerWithheldReturn, paneID: PaneID, at now: Date) -> Bool {
        if messages.wakeIsAuthorized(record.wakeReason, paneID: paneID, at: now) { return true }
        guard case .peerMessages = record.wakeReason, messages.autoDeliverMayNudge(paneID: paneID) else { return false }
        return messages.records.values.contains {
            guard $0.origin == .peer, $0.hasValidSource, $0.recipientPaneID == paneID,
                  now.timeIntervalSince($0.createdAt) <= PeerMessageLimits.queuedExpiry,
                  let consumedAt = $0.offeredAt ?? $0.terminalAt, consumedAt >= record.nudgeWrittenAt else { return false }
            switch $0.state {
            case .offered, .delivered, .deliveredToSubagent: return true
            default: return false
            }
        }
    }

    /// Runs the pending resume continuation now, without waiting out its
    /// sleep.
    func performWithheldReturnResumeForTesting(paneID: PaneID) {
        guard let slot = withheldReturnResumes[paneID] else { return }
        runWithheldReturnResume(paneID: paneID, resumeID: slot.id)
    }

    /// The pending resume's identity, or `nil` when none is pending.
    func withheldReturnResumeIDForTesting(paneID: PaneID) -> UUID? {
        withheldReturnResumes[paneID]?.id
    }

    // MARK: - Private

    private func peerMessageLogRow(for record: PeerMessageRecord) -> PeerMessageLogRow {
        let senderName = livePeerName(paneID: record.senderPaneID, snapshot: record.senderName)
        let recipientName = livePeerName(paneID: record.recipientPaneID, snapshot: record.recipientName)
        var canRelease = false
        var releaseBlockedReason: String?
        if record.origin == .peer, record.state == .queued, let recipientID = record.recipientPaneID {
            switch peerReleaseGate(paneID: recipientID) {
            case .open:
                canRelease = true
            case .closed(let block):
                releaseBlockedReason = peerReleaseBlockedReason(block, paneID: recipientID, at: Date())
            }
        }
        return PeerMessageLogRow(
            id: record.id,
            createdAt: record.createdAt,
            senderName: senderName,
            recipientName: recipientName,
            recipientPaneID: record.recipientPaneID,
            stateLabel: record.state.rawValue,
            hop: record.hop,
            preview: record.body.components(separatedBy: "\n").first ?? record.body,
            body: record.body,
            refusalText: Self.refusalText(for: record.refusal),
            canRelease: canRelease,
            canDismiss: record.state == .queued,
            releaseBlockedReason: releaseBlockedReason
        )
    }

    private func livePeerName(paneID: PaneID?, snapshot: String) -> String {
        guard let paneID, let endpoint = peerEndpoint(for: paneID) else { return snapshot }
        return endpoint.displayName
    }

    /// Plan section 3.5's exact texts for the three guards a human is meant
    /// to recognise; every other refusal gets a plain, still-informative
    /// label (unspecified by the plan, so not pinned to exact wording).
    private static func refusalText(for refusal: PeerMessageRefusal?) -> String? {
        guard let refusal else { return nil }
        switch refusal {
        case .senderRateLimit:
            return "Refused: temporary sender rate limit (\(PeerMessageLimits.senderBurst), then 1 per \(Int(PeerMessageLimits.senderRefillInterval)) s). Wait at least \(Int(PeerMessageLimits.senderRefillInterval)) s and retry; this attempt will not be resent automatically."
        case .recipientQueueFull:
            return "Refused: recipient has \(PeerMessageLimits.maxPendingPerRecipient) waiting"
        case .hopLimit:
            return "Refused: legacy hop limit reached"
        case .emptyBody:
            return "Refused: empty body"
        case .bodyTooLong:
            return "Refused: body too long"
        case .invalidCharacters:
            return "Refused: invalid characters"
        case .selfAddressed:
            return "Refused: cannot message yourself"
        case .unknownRecipient:
            return "Refused: unknown recipient"
        case .unsupportedRecipient:
            return "Refused: recipient cannot receive messages"
        case .storeUnavailable:
            return "Refused: message store unavailable"
        }
    }

    /// Amendment 1, section 3.2 step 2: still within the 30 s window a
    /// nudge write opened, IN THIS generation (Amendment 2, F12) - a mark
    /// left by a previous generation (before a respawn) reads as absent.
    private func isNudgePending(_ paneID: PaneID, at now: Date, generation: Int) -> Bool {
        guard let stamp = self.nudgePendingSince[paneID], stamp.generation == generation else { return false }
        return now.timeIntervalSince(stamp.at) < PeerMessageLimits.nudgePendingWindow
    }

    /// RG5: `unsentNudge` clears itself once a draft keystroke (not a lone
    /// Return or Shift-Tab) lands after the flag was set - computed here
    /// rather than event-driven, so a read (release, the gate, a log row)
    /// always answers correctly without needing its own clearing call.
    /// Amendment 2 (F12): a mark from a previous generation reads as absent.
    private func isNudgeUnsent(_ paneID: PaneID, session: PaneSession) -> Bool {
        guard let stamp = self.unsentNudgeSetAt[paneID], stamp.generation == session.generation else { return false }
        if let keystroke = session.draftKeystrokeAt, keystroke > stamp.at { return false }
        return true
    }

    /// Amendment 2 (F1): has a main-session `Stop` reached `/deliver` for
    /// `paneID` in THIS generation - `handlePeerReleaseSideEffects` is the
    /// only writer.
    private func turnCompletedThisGeneration(paneID: PaneID, generation: Int) -> Bool {
        guard let state = self.peerTurnState[paneID], state.generation == generation else { return false }
        return state.completedTurn
    }

    /// A matching resume hook supplies readiness for native Codex queueing.
    /// The current generation and conversation must still match that hook.
    private func autoDeliverPromptReady(_ session: PaneSession) -> Bool {
        guard let state = peerTurnState[session.id], state.generation == session.generation else { return false }
        return state.completedTurn || (state.resumedCodexThreadID != nil
            && state.resumedCodexThreadID == session.claudeSessionID)
    }

    private func autoDeliverQuietTimeRemaining(for session: PaneSession, at now: Date) -> Duration? {
        guard let lastKeystroke = session.lastKeystrokeAt else { return nil }
        let remaining = PeerMessageLimits.autoDeliverQuietPeriod - now.timeIntervalSince(lastKeystroke)
        guard remaining > 0 else { return nil }
        return .seconds(remaining)
    }

    /// Amendment 2 (F5): the session's draft-keystroke sequence is past the
    /// later of this generation's spawn baseline and the sequence its
    /// human prompts and answers to terminal-typed nudges have acknowledged - the human may have
    /// typed something KlassTerm must never submit for them. Never typed
    /// (sequence 0) is never a draft.
    /// Amendment 3 (F5): decides entirely through `PeerReleaseGate
    /// .isPossibleDraft(` - no comparison of its own (a source scan checks
    /// this, so the pure predicate and the one production caller cannot
    /// drift).
    private func possibleDraft(paneID: PaneID, session: PaneSession) -> Bool {
        let turnState = self.peerTurnState[paneID].flatMap { $0.generation == session.generation ? $0 : nil }
        return PeerReleaseGate.isPossibleDraft(draftSequence: session.draftKeystrokeSequence, spawnSequence: session.draftSequenceAtSpawn, acknowledgedSequence: turnState?.acknowledgedDraftSequence)
    }

    private func schedulePendingReleaseReturn(paneID: PaneID, session: PaneSession, origin: PeerReleasePendingReturn.Origin, wakeReason: PeerWakeReason = .peerMessages, writtenAt: Date) {
        self.pendingReleaseReturns[paneID]?.task.cancel()
        let generation = session.generation
        let id = UUID()
        let sleep = promptScheduleSleepForTesting
        let task = Task { [weak self] in
            do { try await sleep(PromptScheduleSleepRequest(paneID: paneID, timerID: id, purpose: .returnKey, duration: PeerMessageLimits.releaseReturnDelay)) }
            catch { return }
            guard !Task.isCancelled else { return }
            guard self?.pendingReleaseReturns[paneID]?.id == id else { return }
            self?.runPendingReleaseReturn(paneID: paneID)
        }
        self.pendingReleaseReturns[paneID] = PeerReleasePendingReturn(origin: origin, generation: generation, task: task, id: id, wakeReason: wakeReason, keystrokeCountAtWrite: session.keystrokeCount, nudgeWrittenAt: writtenAt)
    }

    /// Amendment 1, section 3.2 step 3, amended by Amendment 2's wider gate:
    /// re-evaluates the FULL gate with the pane's OWN nudge-pending marker
    /// ignored (`nudgePending: false` - otherwise this check would always
    /// find its own marker and never write the CR); withholds the return
    /// and marks `unsentNudge` if anything else now closes it (RG3, RG4,
    /// X11, and Amendment 2's `possibleDraft` inversion of R7'). The hop
    /// reset for an auto-deliver nudge's own answering turn is handled
    /// entirely by `DeliveryPromptClassifier` now (F6: a `.klasstermNudge`
    /// classification never resets) - no acknowledgement flag needed here,
    /// unlike before Amendment 2.
    private func runPendingReleaseReturn(paneID: PaneID) {
        guard let pending = self.pendingReleaseReturns.removeValue(forKey: paneID) else { return }
        pending.task.cancel()
        guard case .terminal(let session)? = runtime(id: paneID), session.generation == pending.generation else { return }
        let now = automaticWakeNow(pending.wakeReason)
        // The human typed something (any keystroke, including a lone Return
        // or Shift-Tab) since the nudge was written: never add a CR of our
        // own. The nudge is unsent only if its own submission has not
        // already been acknowledged (an acknowledged one cleared the stamp).
        if session.keystrokeCount != pending.keystrokeCountAtWrite {
            let paneUUID = paneID.rawValue.uuidString
            if let stamp = nudgePendingSince[paneID], stamp.generation == session.generation {
                unsentNudgeSetAt[paneID] = PeerGenerationStamp(generation: session.generation, at: now)
                nudgePendingSince[paneID] = nil
                Log.attention.notice("peer release: return cancelled: pane=\(paneUUID, privacy: .public) reason=humanInput")
            } else {
                Log.attention.notice("peer release: return cancelled: pane=\(paneUUID, privacy: .public) reason=acknowledged")
            }
            return
        }
        let scheduled: Bool
        if case .scheduledPrompt = pending.wakeReason { scheduled = true } else { scheduled = false }
        let authorityRequired = pending.origin == .autoDeliver
        if codexPeerQueueIsQuitting || (authorityRequired && !messages.wakeIsAuthorized(pending.wakeReason, paneID: paneID, at: now)) || (scheduled && autoDeliverQuietTimeRemaining(for: session, at: now) != nil) {
            let stamp = PeerGenerationStamp(generation: session.generation, at: now)
            unsentNudgeSetAt[paneID] = stamp
            nudgePendingSince[paneID] = nil
            if !codexPeerQueueIsQuitting {
                recordWithheldReturn(paneID: paneID, session: session, pending: pending, unsentStamp: stamp)
            }
            return
        }
        let gate = PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: turnCompletedThisGeneration(paneID: paneID, generation: session.generation),
            possibleDraft: possibleDraft(paneID: paneID, session: session),
            nudgePending: false,
            unsentNudge: isNudgeUnsent(paneID, session: session)
        )
        guard case .open = gate else {
            if case .closed(let block) = gate {
                let stamp = PeerGenerationStamp(generation: session.generation, at: now)
                self.unsentNudgeSetAt[paneID] = stamp
                self.nudgePendingSince[paneID] = nil
                recordWithheldReturn(paneID: paneID, session: session, pending: pending, unsentStamp: stamp)
                Log.attention.notice("peer release: return withheld: pane=\(paneID.rawValue.uuidString, privacy: .public) block=\(String(describing: block), privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            }
            return
        }
        session.sendProgrammatically([0x0d][...])
    }

    /// Amendment 1, section 3.2 step 1 (auto-deliver half), amended by
    /// Amendment 2: re-reads every condition - the toggle, eligibility
    /// (F15), the pane's own generation, `queued > 0`, the 10 s keystroke
    /// quiet period, and (Amendment 2, F4) whether a schedule for this pane
    /// even still exists - before the gate, so a toggle flipped off, a
    /// keystroke landed, or the schedule was never real aborts with zero
    /// bytes and no `unsentNudge` flag (RG2). A refused Claude peer wake logs
    /// one line and re-schedules a transient refusal (see
    /// `deferClaudePeerWake`). Never resets the
    /// hop chain (O10) - see `runPendingReleaseReturn`'s own comment for the
    /// other half of that rule.
    func runScheduledAutoDeliver(paneID: PaneID, scheduleID: UUID) {
        // Re-review of Amendment 3: identity first, before anything else -
        // a Stop can have cancelled and replaced this exact schedule
        // between this Task's sleep ending and this closure running, and a
        // cancelled Task can still slip past its own `Task.isCancelled`
        // check in a race. Comparing ids (not just removing by pane id)
        // means a stale continuation can never remove, act on, or clear a
        // DIFFERENT (replacement) schedule for the same pane.
        guard self.scheduledAutoDelivers[paneID]?.id == scheduleID else { return }
        guard let scheduled = self.scheduledAutoDelivers.removeValue(forKey: paneID) else { return }
        scheduled.task.cancel()
        guard !codexPeerQueueIsQuitting,
              messages.wakeIsAuthorized(scheduled.wakeReason, paneID: paneID, at: automaticWakeNow(scheduled.wakeReason)) else { return }
        if case .peerMessages = scheduled.wakeReason {
            guard messages.autoDeliverMayNudge(paneID: paneID),
                  (messages.waitingCounts(for: [paneID])[paneID] ?? 0) > 0 else { return }
        }
        guard case .terminal(let session)? = runtime(id: paneID) else { return }
        guard PeerAutoDeliverEligibility.isOffered(cli: session.cli) else { return }
        guard session.generation == scheduled.generation else { return }
        let now = automaticWakeNow(scheduled.wakeReason)
        let isScheduled: Bool
        if case .scheduledPrompt = scheduled.wakeReason { isScheduled = true } else { isScheduled = false }
        if let remaining = autoDeliverQuietTimeRemaining(for: session, at: now) {
            if session.cli == .codex || isScheduled {
                scheduleAutoDeliverIfNeeded(paneID: paneID, delay: remaining)
            } else {
                deferClaudePeerWake(paneID: paneID, session: session, scheduled: scheduled, block: nil, quietRemaining: remaining)
            }
            return
        }
        let gate = PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: autoDeliverPromptReady(session),
            possibleDraft: (session.cli == .claude || isScheduled) && possibleDraft(paneID: paneID, session: session),
            nudgePending: isNudgePending(paneID, at: now, generation: session.generation),
            unsentNudge: isNudgeUnsent(paneID, session: session)
        )
        guard case .open = gate else {
            if case .closed(let block) = gate, session.cli == .claude, !isScheduled {
                deferClaudePeerWake(paneID: paneID, session: session, scheduled: scheduled, block: block, quietRemaining: nil)
            } else if case .closed(let block) = gate, isScheduled {
                Log.attention.notice("peer auto-deliver: scheduled refused pane=\(paneID.rawValue.uuidString, privacy: .public) block=\(String(describing: block), privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            }
            return
        }
        switch session.cli {
        case .claude:
            session.sendProgrammatically(Array(PeerMessageText.releaseNudge(for: scheduled.wakeReason).utf8)[...])
            self.nudgePendingSince[paneID] = PeerGenerationStamp(generation: session.generation, at: now)
            self.nudgePendingOrigin[paneID] = .terminal
            schedulePendingReleaseReturn(paneID: paneID, session: session, origin: .autoDeliver, wakeReason: scheduled.wakeReason, writtenAt: now)
        case .codex:
            guard !codexPeerQueueIsQuitting, codexPeerQueueFlights[paneID] == nil,
                  let liveRequest = session.codexPeerQueueRequest() else { return }
            // D7: one unconsumed nudge per thread between pieces of hook
            // evidence from it. Logged once per hold, ids only.
            if let hold = codexPickupHold(paneID: paneID) {
                if !hold.refusalLogged {
                    self.codexQueuedNudges[paneID]?.refusalLogged = true
                    Log.attention.notice("peer auto-deliver: held pane=\(paneID.rawValue.uuidString, privacy: .public) generation=\(hold.stamp.generation, privacy: .public) thread=\(hold.threadID, privacy: .public); waiting for a hook from that conversation")
                }
                return
            }
            let request = CodexPeerQueueRequest(paneID: liveRequest.paneID, generation: liveRequest.generation,
                threadID: liveRequest.threadID, context: liveRequest.context, wakeReason: scheduled.wakeReason)
            let flightID = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runCodexPeerQueue(paneID: paneID, flightID: flightID, request: request)
            }
            codexPeerQueueFlights[paneID] = CodexPeerQueueFlight(id: flightID, request: request, task: task)
        case .hermes:
            // STUB (ship batch 1): as `.shell`; no safe wrong value for a
            // Void arm.
            return
        case .shell:
            return
        }
    }

    /// Idle Reconcile Delivery, Amendment 2 (D14(b)): the reason an operator
    /// reads when a stale unended Claude turn closes the gate.
    static let peerUnendedTurnReason: String = "KlassTerm has not seen this pane's turn end in over 15 minutes. If the pane is idle, send a prompt there to resume delivery."

    /// Idle Reconcile Delivery, Amendment 2 (D14(b)): the blocked reason the
    /// message log row and the rail show. `peerUnendedTurnReason` for
    /// `.working` whose `releaseWorkingCause(at:)` starts with `staleTurn`,
    /// otherwise `block.userFacingReason`.
    func peerReleaseBlockedReason(_ block: PeerReleaseBlock, paneID: PaneID, at now: Date) -> String {
        guard block == .working, case .terminal(let session)? = runtime(id: paneID),
              let cause = session.releaseWorkingCause(at: now), cause.hasPrefix("staleTurn") else {
            return block.userFacingReason
        }
        return Self.peerUnendedTurnReason
    }

    /// Amendment 1 (D11): the suffix a `block=` or `gate=` refusal log line
    /// appends when the block is `.working`: ` cause=<clause> age=<s>` from
    /// `PaneSession.releaseWorkingCause(at:)`, otherwise empty.
    private func workingCause(_ session: PaneSession, _ block: PeerReleaseBlock?, at now: Date) -> String {
        guard block == .working, let cause = session.releaseWorkingCause(at: now) else { return "" }
        return " cause=" + cause
    }

    /// A Claude peer-message wake was refused, by the quiet period
    /// (`block == nil`, `quietRemaining` set) or by the gate. Never writes:
    /// it logs exactly one line naming the block (no message content) and,
    /// for a transient refusal, asks the scheduler for the next bounded
    /// re-evaluation. Retried: the quiet period (after its remaining time,
    /// at most the quiet period) and `isRetryable` gate blocks (after the
    /// table delay), at most five times per chain, and never while this
    /// generation's nudge stamp exists or the nudge is unsent, whatever
    /// block was reported. The scheduler never replaces an existing schedule
    /// for this request, so a `Stop` or send that got there first wins.
    private func deferClaudePeerWake(paneID: PaneID, session: PaneSession, scheduled: PeerAutoDeliverSchedule, block: PeerReleaseBlock?, quietRemaining: Duration?) {
        let pane = paneID.rawValue.uuidString
        let name = block.map { String(describing: $0) } ?? "quietPeriod"
        let now = automaticWakeNow(scheduled.wakeReason)
        let transient = block.map { PeerAutoDeliverRetry.isRetryable($0) } ?? (quietRemaining != nil)
        guard transient else {
            Log.attention.notice("peer auto-deliver: not retried pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            return
        }
        let outstanding: String?
        if let stamp = nudgePendingSince[paneID], stamp.generation == session.generation {
            outstanding = "nudgePending"
        } else if isNudgeUnsent(paneID, session: session) {
            outstanding = "nudgeUnsent"
        } else {
            outstanding = nil
        }
        if let outstanding {
            Log.attention.notice("peer auto-deliver: not retried pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public) outstanding=\(outstanding, privacy: .public)")
            return
        }
        // Overflow-safe: compare before adding, so any stored attempt is safe.
        let attempt = scheduled.retryAttempt
        guard attempt >= 0, attempt < PeerMessageLimits.autoDeliverRetryDelays.count else {
            Log.attention.notice("peer auto-deliver: retries exhausted pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            return
        }
        let next = attempt + 1
        let delay: Duration
        if block == nil, let quietRemaining {
            delay = min(quietRemaining, .seconds(PeerMessageLimits.autoDeliverQuietPeriod))
        } else if let tableDelay = PeerAutoDeliverRetry.delay(forAttempt: next) {
            delay = tableDelay
        } else {
            Log.attention.notice("peer auto-deliver: retries exhausted pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public)")
            return
        }
        scheduleAutoDeliverIfNeeded(paneID: paneID, delay: delay, peerRetryAttempt: next)
        if scheduledAutoDelivers[paneID]?.retryAttempt == next {
            Log.attention.notice("peer auto-deliver: deferred pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public) retry=\(next, privacy: .public)/\(PeerMessageLimits.autoDeliverRetryDelays.count, privacy: .public) delay=\(delay.components.seconds, privacy: .public)s")
        } else {
            Log.attention.notice("peer auto-deliver: not retried pane=\(pane, privacy: .public) block=\(name, privacy: .public)\(self.workingCause(session, block, at: now), privacy: .public) scheduler=declined")
        }
    }

    /// Called by the session after a Codex conversation adoption persisted.
    /// A native nudge that settled `.queued` to the abandoned thread leaves a
    /// pending stamp nothing will ever answer; it is cleared here, and only
    /// when the stamp is the one recorded for that thread, so a human
    /// "Deliver now" stamp survives. Waiting work is then re-checked, which
    /// records a recheck instead if a queue child is still running.
    func codexConversationDidChange(paneID: PaneID, from previousThreadID: UUID) {
        if let record = self.codexQueuedNudges[paneID],
           record.threadID == previousThreadID,
           nudgePendingSince[paneID] == record.stamp {
            nudgePendingSince[paneID] = nil
        }
        self.codexQueuedNudges[paneID] = nil
        Log.attention.notice("peer auto-deliver: codex conversation changed pane=\(paneID.rawValue.uuidString, privacy: .public); rechecking waiting work")
        scheduleAutoDeliverIfNeeded(paneID: paneID)
    }

    /// The record for `paneID` when it still describes a live hold: the
    /// session is Codex, in the record's generation, on the record's thread.
    /// Read-only; `codexPickupHold` is the variant that drops a stale record.
    private func liveCodexQueuedNudge(paneID: PaneID) -> CodexQueuedNudge? {
        guard let record = self.codexQueuedNudges[paneID],
              case .terminal(let session)? = runtime(id: paneID),
              session.cli == .codex,
              record.stamp.generation == session.generation,
              record.threadID == session.claudeSessionID else { return nil }
        return record
    }

    /// Amendment 1 D7: the pane's pickup hold. Time never lifts it; a
    /// main-session hook from its thread, an adoption, or a new generation
    /// does. A record that no longer matches is removed and reads as absent.
    func codexPickupHold(paneID: PaneID) -> CodexQueuedNudge? {
        if let record = liveCodexQueuedNudge(paneID: paneID) { return record }
        self.codexQueuedNudges[paneID] = nil
        return nil
    }

    /// The rail reads the D8 notice from the clock, which Observation cannot
    /// see, so a hold becoming overdue would never redraw it. One sleep to the
    /// end of the nudge window, then a write to the record, which makes
    /// Observation notify the rail's read of `codexQueuedNudges`. The write is
    /// a notification poke; the rail does not read `noticeDue`. Only the same,
    /// still live record is touched: a lifted, replaced or stale one is left
    /// alone.
    private func scheduleCodexPickupNoticeRedraw(paneID: PaneID, stamp: PeerGenerationStamp, threadID: UUID, now: Date) {
        let remaining = max(0, PeerMessageLimits.nudgePendingWindow - now.timeIntervalSince(stamp.at))
        let sleep = promptScheduleSleepForTesting
        Task { [weak self] in
            do { try await sleep(PromptScheduleSleepRequest(paneID: paneID, timerID: UUID(), purpose: .wake, duration: .seconds(remaining))) }
            catch { return }
            guard let self,
                  let record = self.liveCodexQueuedNudge(paneID: paneID),
                  record.stamp == stamp, record.threadID == threadID else { return }
            self.codexQueuedNudges[paneID]?.noticeDue = true
        }
    }

    /// Amendment 1 D8: the rail's reason while a hold has stood for at least
    /// the nudge-pending window and the pane has waiting messages.
    func codexPickupNotice(paneID: PaneID, at now: Date) -> String? {
        guard let record = liveCodexQueuedNudge(paneID: paneID),
              now.timeIntervalSince(record.stamp.at) >= PeerMessageLimits.nudgePendingWindow,
              (messages.waitingCounts(for: [paneID])[paneID] ?? 0) > 0 else { return nil }
        return PeerMessageText.codexPickupUnconfirmed
    }

    /// Retirement cancels the leaf Task but retains ownership until it settles.
    func cancelCodexPeerQueue(paneID: PaneID) {
        codexPeerQueueFlights[paneID]?.task.cancel()
    }

    private func runCodexPeerQueue(paneID: PaneID, flightID: UUID, request: CodexPeerQueueRequest) async {
        guard codexPeerQueueFlights[paneID]?.id == flightID else { return }
        // Task creation hops through the MainActor. Re-read every live gate
        // and the exact confirmed context after that hop, before dispatch.
        guard !Task.isCancelled, !codexPeerQueueIsQuitting,
              messages.wakeIsAuthorized(request.wakeReason, paneID: paneID, at: automaticWakeNow(request.wakeReason)),
              case .terminal(let session)? = runtime(id: paneID),
              let current = session.codexPeerQueueRequest(),
              current.paneID == request.paneID, current.generation == request.generation,
              current.threadID == request.threadID, current.context == request.context else {
            finishCodexPeerQueue(paneID: paneID, flightID: flightID, outcome: .cancelled)
            return
        }
        // A hold that appeared during the hop refuses the dispatch too.
        guard codexPickupHold(paneID: paneID) == nil else {
            finishCodexPeerQueue(paneID: paneID, flightID: flightID, outcome: .cancelled)
            return
        }
        let now = automaticWakeNow(request.wakeReason)
        let isScheduled: Bool
        if case .scheduledPrompt = request.wakeReason { isScheduled = true } else { isScheduled = false }
        if let remaining = autoDeliverQuietTimeRemaining(for: session, at: now) {
            finishCodexPeerQueue(paneID: paneID, flightID: flightID, outcome: .cancelled)
            scheduleAutoDeliverIfNeeded(paneID: paneID, delay: remaining)
            return
        }
        let gate = PeerReleaseGate.evaluate(
            state: session.state,
            attention: session.releaseAttention(at: now),
            messaging: session.messagingState,
            portIsCurrent: peerChannelIsCurrent(session),
            turnCompletedThisGeneration: autoDeliverPromptReady(session),
            // The native queue never types into or submits the TUI composer.
            possibleDraft: isScheduled && possibleDraft(paneID: paneID, session: session),
            nudgePending: isNudgePending(paneID, at: now, generation: request.generation),
            unsentNudge: isNudgeUnsent(paneID, session: session)
        )
        guard case .open = gate else {
            finishCodexPeerQueue(paneID: paneID, flightID: flightID, outcome: .cancelled)
            return
        }
        // No suspension between the final check, the owned stamp and calling
        // the runner. Queue success itself never changes delivery receipts.
        let stamp = PeerGenerationStamp(generation: request.generation, at: now)
        codexPeerQueueFlights[paneID]?.pendingStamp = stamp
        nudgePendingSince[paneID] = stamp
        nudgePendingOrigin[paneID] = .nativeQueue
        let outcome = await codexPeerQueueRunner(request)
        finishCodexPeerQueue(paneID: paneID, flightID: flightID, outcome: outcome)
    }

    private func finishCodexPeerQueue(paneID: PaneID, flightID: UUID, outcome: CodexPeerQueueOutcome) {
        guard let flight = codexPeerQueueFlights[paneID], flight.id == flightID else { return }
        codexPeerQueueFlights[paneID] = nil
        let queued: Bool
        if case .queued = outcome { queued = true }
        else { queued = false }

        // A flight whose thread is no longer the pane's conversation (an
        // adoption landed while the child ran) can never be answered, so its
        // stamp is cleared even on `.queued`.
        let liveSession: PaneSession?
        if case .terminal(let session)? = runtime(id: paneID) { liveSession = session } else { liveSession = nil }
        let threadIsCurrent = liveSession?.claudeSessionID == flight.request.threadID

        if (!queued || !threadIsCurrent), let stamp = flight.pendingStamp,
           let session = liveSession,
           session.generation == flight.request.generation,
           nudgePendingSince[paneID] == stamp {
            nudgePendingSince[paneID] = nil
        }
        if queued, threadIsCurrent, let stamp = flight.pendingStamp,
           nudgePendingSince[paneID] == stamp {
            self.codexQueuedNudges[paneID] = CodexQueuedNudge(stamp: stamp, threadID: flight.request.threadID)
            scheduleCodexPickupNoticeRedraw(paneID: paneID, stamp: stamp, threadID: flight.request.threadID,
                                            now: automaticWakeNow(flight.request.wakeReason))
        }

        // Only a real trigger received during the owned span can request a
        // recheck. Same-generation failure/cancellation is uncertain and
        // must wait for a later external event, rather than retrying here.
        // A different generation can proceed once the old child settles, and
        // so can a changed thread: the change itself is the trigger.
        guard !codexPeerQueueIsQuitting, let session = liveSession,
              (flight.recheckRequested && (queued || session.generation != flight.request.generation))
                || !threadIsCurrent else { return }
        // Re-enter the ordinary scheduler with no captured request or gate
        // values. It checks fresh waiting work and durable conditions; its
        // continuation checks the full gate, including any pending stamp.
        // Success never recreates a stamp already cleared by a real prompt.
        scheduleAutoDeliverIfNeeded(paneID: paneID)
    }

    private func automaticWakeNow(_ reason: PeerWakeReason) -> Date {
        switch reason {
        case .peerMessages: return attention.now()
        case .scheduledPrompt: return promptScheduleNowForTesting()
        }
    }
}
