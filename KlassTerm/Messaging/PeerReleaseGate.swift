import Foundation

// Inter-Session Messaging, Slice C: the release gate (Amendment 1, section
// 3.1). No byte is written to a pane's PTY by release or auto-deliver
// unless, immediately before that write, `PeerReleaseGate.evaluate` is
// `.open` (SP-19).

/// Whether a pane's attention reading puts its TUI at the input prompt.
nonisolated enum PeerReleaseAttentionClass: Equatable, Sendable {
    case atInputPrompt
    case busy(PeerReleaseBlock)
}

/// Why release (or auto-deliver) may not write to a pane right now.
nonisolated enum PeerReleaseBlock: Equatable, Sendable, CaseIterable {
    case notRunning
    case working
    case needsYou
    case exited
    case messagingUnavailable
    case nudgePending
    case nudgeUnsent
    /// Amendment 2 (F10): the listener moved to another port after this
    /// pane's spawn.
    case channelStale
    /// Amendment 2 (F1): no main-session `Stop` from this generation yet.
    case noCompletedTurn
    /// Amendment 2 (F5): the human typed since the last human prompt.
    case possibleDraft

    /// The exact text the log row and the badge show (Amendment 1, section
    /// 3.3's table). Exhaustive switch, no `default:`.
    var userFacingReason: String {
        switch self {
        case .needsYou:
            return "This pane is waiting for you. Open it to clear Needs you, then deliver."
        case .working:
            return "This pane is mid-turn; messages will attach at its next boundary."
        case .notRunning:
            return "This pane is not running. Resume it to deliver."
        case .exited:
            return "This pane has exited. Restart it to deliver."
        case .messagingUnavailable:
            return "Messaging is not connected for this pane."
        case .nudgePending:
            return "A delivery prompt was just sent."
        case .nudgeUnsent:
            return "A delivery prompt is waiting unsent in this pane's input. Press Return there, or clear it."
        case .channelStale:
            return "KlassTerm's listener restarted after this pane started. Restart the pane to deliver."
        case .noCompletedTurn:
            return "Deliver becomes available after this pane finishes a turn. It may still be showing a startup or trust prompt."
        case .possibleDraft:
            return "Delivery is paused because this pane may have unsent typing. Submit a prompt there to resume delivery."
        }
    }
}

nonisolated enum PeerReleaseGateResult: Equatable, Sendable {
    case open
    case closed(PeerReleaseBlock)
}

nonisolated enum PeerReleaseGate {
    /// The pure possible-draft predicate (Delivery Input Safety, N3): the
    /// session's draft-keystroke sequence is a possible draft when it is
    /// strictly past `max(spawnSequence, acknowledgedSequence)`. A `nil`
    /// input reads as 0, so a never-typed pane (sequence 0) never is. The
    /// comparison is clock-free: it counts draft keystrokes, so a wall-clock
    /// step or two keystrokes at an equal `Date` cannot move it. The
    /// workspace's `possibleDraft(paneID:session:)` calls this and makes no
    /// comparison of its own (a source scan checks this).
    static func isPossibleDraft(draftSequence: UInt64, spawnSequence: UInt64?, acknowledgedSequence: UInt64?) -> Bool {
        draftSequence > max(spawnSequence ?? 0, acknowledgedSequence ?? 0)
    }

    /// The acknowledgement step (Delivery Input Safety, N3): a submitted
    /// prompt acknowledges the draft keystrokes up to the newest keyboard
    /// Return (`submitBoundary`), never past it, and never moves the
    /// acknowledgement backwards. `nil` means "no value"; both `nil` stays
    /// `nil`.
    static func advancedAcknowledgement(current: UInt64?, submitBoundary: UInt64?) -> UInt64? {
        switch (current, submitBoundary) {
        case let (current?, boundary?): return max(current, boundary)
        case let (current?, nil): return current
        case let (nil, boundary?): return boundary
        case (nil, nil): return nil
        }
    }

    /// Delivery Input Safety, Amendment 1 (D3-A1): whether a main
    /// `.klasstermNudge` submit acknowledges draft keystrokes.
    /// Only a nudge KlassTerm typed into the terminal was in the composer
    /// with the human's keys. With a pending-nudge mark in this generation,
    /// the mark's recorded origin decides: `.terminal` acknowledges, a
    /// `.nativeQueue` or unrecorded origin does not (a native nudge never
    /// touches the composer, and a live native mark outweighs an unsent
    /// mark). With no pending mark, a raw unsent-nudge mark of this
    /// generation acknowledges (the human's Return in the recovery path).
    /// Both marks are read before the submit clears them.
    static func nudgeMayAcknowledge(unsentMarkInGeneration: Bool, pendingMarkInGeneration: Bool, pendingOrigin: PeerNudgeOrigin?) -> Bool {
        pendingMarkInGeneration ? pendingOrigin == .terminal : unsentMarkInGeneration
    }

    /// Exhaustive over `PaneAttention` with NO `default:` - a new attention
    /// case must fail to compile here until it is classified (RG10).
    /// `.idle` and `.done` are the allowlist today.
    ///
    /// `.done` (Background Agent Attention, 2026-09-25) is `.idle` plus an
    /// unread marker: it is set only when neither the main turn nor any
    /// tracked background agent is working, so every instant that reads
    /// `.done` read `.idle` before that case existed. Classifying it
    /// `.atInputPrompt` keeps this gate's decisions exactly what they were.
    static func classify(_ attention: PaneAttention) -> PeerReleaseAttentionClass {
        switch attention {
        case .idle, .done:
            return .atInputPrompt
        case .working:
            return .busy(.working)
        case .needsYou:
            return .busy(.needsYou)
        case .exited:
            return .busy(.exited)
        }
    }

    /// Amendment 2, section 2 (F1, F10, F5): the full gate. Order:
    /// `notRunning`, attention, `messagingUnavailable`, `channelStale`,
    /// `noCompletedTurn`, `possibleDraft`, `nudgeUnsent`, `nudgePending`.
    static func evaluate(state: PaneSessionState, attention: PaneAttention, messaging: PeerMessagingState, portIsCurrent: Bool, turnCompletedThisGeneration: Bool, possibleDraft: Bool, nudgePending: Bool, unsentNudge: Bool) -> PeerReleaseGateResult {
        guard state == .running else { return .closed(.notRunning) }
        if case .busy(let block) = classify(attention) {
            return .closed(block)
        }
        guard messaging == .available else { return .closed(.messagingUnavailable) }
        guard portIsCurrent else { return .closed(.channelStale) }
        guard turnCompletedThisGeneration else { return .closed(.noCompletedTurn) }
        guard !possibleDraft else { return .closed(.possibleDraft) }
        guard !unsentNudge else { return .closed(.nudgeUnsent) }
        guard !nudgePending else { return .closed(.nudgePending) }
        return .open
    }
}

/// The bounded re-evaluation policy for a refused Claude peer-message wake:
/// which gate blocks are transient, and how long to wait before each
/// re-evaluation. The quiet period is retried through its own path; only
/// the blocks that clear without a human act are retried here.
nonisolated enum PeerAutoDeliverRetry {
    /// Exhaustive, no `default:`: a new block fails to compile until it is
    /// classified. `.possibleDraft` and `.nudgeUnsent` lift only on a human
    /// act, and `.nudgePending` is excluded so a lost submit cannot be
    /// followed by a second nudge.
    static func isRetryable(_ block: PeerReleaseBlock) -> Bool {
        switch block {
        case .working, .needsYou:
            return true
        case .possibleDraft, .nudgePending, .nudgeUnsent:
            return false
        case .notRunning, .messagingUnavailable, .channelStale, .noCompletedTurn, .exited:
            return false
        }
    }

    /// The wait before re-evaluation `attempt` (1-based into
    /// `PeerMessageLimits.autoDeliverRetryDelays`); `nil` outside the table.
    static func delay(forAttempt attempt: Int) -> Duration? {
        let delays = PeerMessageLimits.autoDeliverRetryDelays
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

/// Amendment 2 (F15, O12): which CLIs auto-deliver may nudge. Exhaustive,
/// no `default:`.
nonisolated enum PeerAutoDeliverEligibility {
    static func isOffered(cli: CLIKind) -> Bool {
        switch cli {
        case .claude:
            return true
        case .codex:
            return true
        case .hermes:
            // STUB (ship batch 1): wrong value until implementation.
            return true
        case .shell:
            return false
        }
    }
}
