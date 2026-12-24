import Foundation
import os

/// The entire "hooks only ever raise" state machine, as one pure value type.
/// P3 plan section 1.2 in full. No I/O, no `PaneSession`, no wall clock read
/// internally - `applying(_:kind:at:)` takes "now" as a parameter specifically so
/// every transition in this file, including the `workingStaleInterval`
/// backstop, is testable without a real sleep.
///
/// **This machine is total and order-insensitive by construction**, which
/// matters because `"async": true` (measured fact F, falsifiability
/// property P6) gives Claude Code's hook delivery NO ordering guarantee.
/// `prompt_id` plus `stoppedPromptIDs` and `startedPromptIDs` (bounded
/// rings) are the ONLY defence against a late `PreToolUse` arriving after
/// its own `Stop`, and against a late `Stop` for an older prompt ending a
/// newer turn (`mainStopBelongsToActiveTurn(promptID:)`) - see
/// `applying(_:kind:at:)`'s `PreToolUse`/`PermissionRequest` case below. Do not
/// add a transition anywhere in this file that depends on two hook events
/// arriving in a particular order.
///
/// **Hooks only ever RAISE `needsYou`.** Measured fact C: pressing Esc at a
/// permission prompt fires NO hook at all, so no hook event can be this
/// signal's clearer. `discharged()` below is the only way `needsYouSince`/
/// `needsYouReason` are cleared, and it is called from `PaneSession
/// .dischargeAttention()` - the user visiting the pane while the app is
/// active, or the pane's child dying (which bypasses this type entirely via
/// `PaneSession.attention`'s state-first switch) - never from a hook.
///
/// **Background Agent Attention (2026-09-25).** Two more facts hold
/// alongside the ones above: a background agent's own hook events
/// (`SubagentStart`/`SubagentStop`, and any `PreToolUse`/`PermissionRequest`/
/// `Notification` carrying that agent's `agent_id`) never open or end the
/// MAIN turn (SP5) - `agentPreToolUseNeverAdoptsTheMainTurn` and fixture R9
/// pin this; and a `SubagentStop`'s own `background_tasks` snapshot still
/// lists the STOPPING agent itself as `running` ([V probe], plan section
/// 0.1), so every snapshot read on a stop excludes that agent's own id
/// (SP14) or the last agent's own stop would never read Done. `doneSince`
/// is the one hook-set piece of state that is NOT attention (`PaneAttention
/// .done`'s own doc comment) - it never raises, notifies, or queues - and it
/// is cleared only by a visit (`acknowledgingDone()`, called from
/// `discharged()`'s sibling inside `PaneSession.dischargeAttention(reason:)`)
/// or by the pane working again (this type's own `applying(_:kind:at:)`,
/// step 3).
nonisolated struct PaneAttentionSignal: Equatable, Sendable {
    /// The `prompt_id` of the turn currently believed in-flight. `nil` means
    /// `PaneSession.attention` reads `.idle` (for a `.running` pane with no
    /// needs-you raised) rather than `.working`.
    private(set) var activePromptID: String?

    /// When `activePromptID` was last SET (not merely re-confirmed) - the
    /// anchor `applying(_:kind:at:)` checks against `workingStaleInterval` on
    /// every call, so a dropped `Stop` cannot pin a pane at `.working`
    /// forever (matrix row 25). Not part of this type's public "key
    /// members" per the plan's file table, but load-bearing internal state;
    /// kept private since nothing outside this file needs to read a raw
    /// timestamp, only the derived `activePromptID`.
    private var activePromptSetAt: Date?

    /// Non-`nil` exactly when needs-you is currently raised - the plan's
    /// exact wording ("Attention is discharged by the user visiting the
    /// pane, or by the pane's child dying") is enforced by there being no
    /// method in this file that clears this except `discharged()`.
    private(set) var needsYouSince: Date?

    /// Human-readable reason for the CURRENT raise, shown by the UI
    /// alongside the badge. Cleared alongside `needsYouSince` by
    /// `discharged()`, never independently - the two are always either both
    /// `nil` or both set.
    private(set) var needsYouReason: String?

    /// Bounded ring of `prompt_id`s whose `Stop` has already been seen -
    /// matrix row 26's entire defence against `"async": true` reordering.
    /// Capacity 8: generous for any realistic in-flight/just-finished prompt
    /// count for one pane, and small enough that checking membership is
    /// never a measurable cost even at hook-flood cadence.
    private(set) var stoppedPromptIDs: [String] = []

    static let stoppedPromptIDsCapacity = 8

    /// Bounded ring (capacity `stoppedPromptIDsCapacity`) of prompt ids that
    /// became the active turn, oldest first, no duplicates. With
    /// `stoppedPromptIDs` it lets a main `Stop` tell a known older prompt's
    /// late or duplicate `Stop` from one for a prompt never seen (see
    /// `mainStopBelongsToActiveTurn(promptID:)`). Replaced with the whole
    /// signal on respawn.
    private(set) var startedPromptIDs: [String] = []

    /// Whether a main `Stop`/`StopFailure` carrying `promptID` ends the
    /// active turn. Pure and read-only. `false` only when a turn is active,
    /// the id is non-nil and differs from it, and the id is a known older
    /// prompt (in `stoppedPromptIDs` or `startedPromptIDs`): a delayed or
    /// duplicate `Stop` for a previous turn must not end the current one.
    /// A nil id, a matching id, nothing active, or an id never seen all end
    /// the turn: Claude replaces its current prompt id on inputs that fire
    /// no `UserPromptSubmit` (slash commands), so an unseen id is more
    /// likely newer than older, and treating it as stale would pin the pane
    /// `.working` until `workingStaleInterval`.
    func mainStopBelongsToActiveTurn(promptID: String?) -> Bool {
        guard let activePromptID, let promptID, promptID != activePromptID else { return true }
        return !(stoppedPromptIDs.contains(promptID) || startedPromptIDs.contains(promptID))
    }

    /// Merge fix M9: whether a main `Stop`/`StopFailure` carrying `promptID`
    /// belongs to the turn the pane's S1 and S8 state is about. Pure and
    /// read-only, and `mainStopBelongsToActiveTurn`'s rule read against
    /// `activePromptID ?? unendedStaleTurn?.promptID`: `false` only for a
    /// non-nil id that differs from that turn and is a known older prompt.
    /// Must be read before the `Stop` branch records the id as stopped.
    func mainStopBelongsToUnendedTurn(promptID: String?) -> Bool {
        guard let active = activePromptID ?? unendedStaleTurn?.promptID,
              let promptID, promptID != active else { return true }
        return !(stoppedPromptIDs.contains(promptID) || startedPromptIDs.contains(promptID))
    }

    private mutating func noteStartedPrompt(_ promptID: String) {
        guard !startedPromptIDs.contains(promptID) else { return }
        startedPromptIDs.append(promptID)
        if startedPromptIDs.count > Self.stoppedPromptIDsCapacity {
            startedPromptIDs.removeFirst(startedPromptIDs.count - Self.stoppedPromptIDsCapacity)
        }
    }

    private mutating func noteStoppedPrompt(_ promptID: String) {
        stoppedPromptIDs.append(promptID)
        if stoppedPromptIDs.count > Self.stoppedPromptIDsCapacity {
            stoppedPromptIDs.removeFirst(stoppedPromptIDs.count - Self.stoppedPromptIDsCapacity)
        }
    }

    /// Background Agent Attention (2026-09-25): when the pane's work last
    /// ended with nobody having looked since - set by D1/D2 in
    /// `applying(_:kind:at:)` (a main `Stop`/`StopFailure`, or the last
    /// running agent's `SubagentStop`, that leaves nothing unfinished) and
    /// nowhere else (SP4: staleness never fabricates it). Cleared by
    /// `acknowledgingDone()` (a visit) or by step 3 of `applying(_:kind:at:)`
    /// (the pane working again) - never by a hook directly.
    private(set) var doneSince: Date?

    /// Background Agent Attention: the subagents this pane's Claude session
    /// has evidence of, keyed by `agent_id` - by `SubagentStart`, by any
    /// agent-carrying event once `hasStarted`, or adopted straight from a
    /// `background_tasks` snapshot (A13/SP16). Bounded at `agentCapacity`;
    /// never persisted (D17) and always reset at the top of every spawn
    /// attempt alongside `doneSince` (SP11, `PaneSession.attemptSpawn()`).
    /// `kind != .claude` never populates this map at all (SP8): `applying
    /// (_:kind:at:)` resolves an event's agent id to `nil` for Codex and
    /// shell panes regardless of what the payload carries.
    private(set) var agents: [String: TrackedAgent] = [:]

    /// The per-pane agent map's bound (memory, and the O(n) eviction scan) -
    /// `evictForCapacity()`'s enforcement point.
    static let agentCapacity = 32

    /// How long a recorded agent stop refuses evidence that the agent runs -
    /// the longest a genuine Monitor wake can be ignored, chosen above one
    /// hook's own delivery skew (Claude kills a hook at `timeout: 5`, curl
    /// gives up at `--max-time 4`). **Corrected (Amendment 2 section 4): the
    /// enforcement list here used to include `adopt(_:at:)` as "also used
    /// as *adopt*" - that stopped being true at A42.** `adopt(_:at:)`
    /// refuses any id with a real stop at ANY age and does not read this
    /// constant at all. Enforced in `start(_:at:)` and `noteActivity(_:
    /// at:)`; never bypassed there regardless of an entry's age (SP3) -
    /// only time, never a permanent refusal list, lets a wake back in. Also
    /// bounds how long a never-started stop record (a helper's own
    /// `SubagentStop`, `hasStarted == false`) is kept at all before
    /// `pruneAgents(at:)` removes it outright (Amendment 2 section 2) -
    /// unlike a real agent's, which stays until `workingStaleInterval`.
    static let agentStopGrace: TimeInterval = 10

    /// An agent's `lastEventAt` is refreshed at most this often (SP9).
    /// **Corrected (Amendment 1 F10): the doc comment this used to carry
    /// named the wrong mechanism.** The actual reason: `PaneSession
    /// .applyHookEvent(_:at:)` only reassigns its `@Observable
    /// attentionSignal` when the freshly-computed value differs from the
    /// old one (this file's own header comment) - a busy agent's
    /// `PreToolUse` at hook-flood cadence would, without this quantisation,
    /// change `lastEventAt` on every single event, making `next !=
    /// attentionSignal` true every time and invalidating every view
    /// observing that session on every one of them, defeating that gate
    /// entirely rather than merely making it less effective. Effective
    /// staleness is 841-900 s after the last REAL event, not exactly
    /// `workingStaleInterval` (A27).
    static let agentRefreshGranularity: TimeInterval = 60

    /// Matrix row 25: a `.running` pane with an `activePromptID` set more
    /// than this long ago, with no intervening event, drops back to `.idle`
    /// and logs `.error` - the backstop for a `Stop` that is lost entirely
    /// (not merely reordered, which `stoppedPromptIDs` already handles).
    /// 15 minutes: long enough that no realistic single tool call or prompt
    /// turn trips it, short enough that a genuinely stuck badge is still
    /// noticed well inside a working session.
    static let workingStaleInterval: TimeInterval = 900

    // MARK: - Idle Reconcile Delivery (2026-12-22): release-gate inputs

    /// How long a started background agent's stop holds the release gate
    /// closed, waiting for its `<task-notification>` turn (plan D3, S2).
    static let taskNotificationHold: TimeInterval = 10

    /// How old a pending background prompt must be before a later
    /// non-raising event from the same agent may clear it (plan SP2b). Same
    /// value as `agentStopGrace`, separate name.
    static let backgroundPromptClearSkew: TimeInterval = 10

    /// The bound on `pendingBackgroundPrompts` (plan S1).
    static let pendingBackgroundPromptCapacity = 32

    /// The `pendingBackgroundPrompts` key for a raise with no agent id.
    static let unattributedBackgroundPromptKey = ""

    /// Plan S1: background prompts possibly still on screen, keyed by agent
    /// id (`unattributedBackgroundPromptKey` for an unattributed raise), each
    /// valued with when it was raised. Written and cleared only by
    /// `applyBackgroundPromptStep(...)`; `discharged()` never touches it, so a
    /// visit (which answers nothing) cannot open the release gate.
    private(set) var pendingBackgroundPrompts: [String: Date] = [:]

    /// Plan S2: when a started, running background agent last stopped, until
    /// a main `UserPromptSubmit` (its `<task-notification>` turn) clears it.
    /// Read through `isAwaitingTaskNotification(at:)`, which bounds it to
    /// `taskNotificationHold`.
    private(set) var lastBackgroundAgentStopAt: Date?

    /// Idle Reconcile Delivery, Amendment 1 (S8, D9): a Claude main turn the
    /// stored staleness backstop dropped with no evidence that it ended,
    /// kept for the release gate only. Recorded at the stored backstop drop
    /// (Claude only), cleared by `clearingUnendedStaleTurnIfEnded(...)`, and
    /// non-nil only while `activePromptID` is nil. The rail's 900 s backstop
    /// is unchanged.
    private(set) var unendedStaleTurn: UnendedStaleTurn?

    /// `notification_type` values (measured fact D) that RAISE needs-you.
    /// Matches plan section 1.2's raising set exactly, MINUS `idle_prompt`
    /// (Background Agent Attention, N1, decision 1): 14 of the last 3 days'
    /// needs-you raises were `idle_prompt`, none carrying an `agent_id` -
    /// the complaint this phase exists to fix is `idle_prompt` firing about
    /// 60 s after a turn that launched background agents, mistaking "the
    /// main turn went idle waiting on its own agents" for "a human is
    /// blocked." Moving it here, rather than only deleting it from this set,
    /// is load-bearing: removing it from `raisingNotificationTypes` alone
    /// would still raise it as an unrecognised type (matrix row 12, SP7).
    static let raisingNotificationTypes: Set<String> = [
        "permission_prompt",
        "elicitation_dialog",
        "elicitation_url_dialog",
        "agent_needs_input",
        "worker_permission_prompt",
    ]

    /// `notification_type` values (measured fact D, plus `idle_prompt` per
    /// N1 above) that do NOT raise needs-you - informational/completion
    /// notices. Any type in neither this set nor `raisingNotificationTypes`
    /// (including a future, currently-unknown value, and a `Notification`
    /// event with no `notification_type` at all) is treated as RAISING, per
    /// matrix row 12 and the plan's explicit "defaulting an unknown type
    /// toward raising is deliberate: a false raise is discharged by looking
    /// at the pane; a missed raise is the exact failure this phase exists to
    /// prevent."
    static let nonRaisingNotificationTypes: Set<String> = [
        "idle_prompt",
        "agent_completed",
        "auth_success",
        "elicitation_complete",
        "elicitation_response",
        "computer_use_enter",
        "computer_use_exit",
        "push_notification",
    ]

    init() {}

    /// Pane Actions slice 1: the one raising predicate. Non-`nil` exactly
    /// when `applying(_:kind:at:)` would raise (or re-raise) needs-you for
    /// `event` on a pane of `kind`, and then equal to the reason it records.
    ///
    /// Pure and state-free by construction: every raising decision in
    /// `applying(_:kind:at:)` below depends only on `event` and `kind`, never
    /// on `self` - `applying` is refactored onto this method (never the
    /// other way around) so the two cannot drift, per the plan's "the one
    /// predicate" framing (section 4.1).
    static func raiseReason(for event: HookEvent, kind: CLIKind) -> String? {
        switch event.hookEventName {
        case "PermissionRequest":
            switch kind {
            case .claude:
                // Measured fact B: fires ~19ms after `PreToolUse`, with no 6s
                // gate - this is the phase's real needs-you signal.
                return "Needs your permission"
            case .codex:
                // Safety property S1 / V-CX7: Codex runs `PermissionRequest`
                // as its own decider #1, ahead of both its own review agent
                // and the user, so the event alone never means a human is
                // blocked.
                return nil
            case .hermes:
                // STUB (ship batch 1): sentinel until implementation.
                return "STUB"
            case .shell:
                // Pane Actions slice 3: a terminal pane registers no hook
                // token, so no event can reach it (row T17).
                return nil
            }
        case "Notification":
            let type = event.notificationType
            if let type, Self.nonRaisingNotificationTypes.contains(type) {
                return nil
            }
            // Matrix row 12: a recognised raising type, or an unrecognised
            // (or entirely absent) `notification_type`, both raise.
            return event.message ?? "Claude needs your attention"
        default:
            // `UserPromptSubmit`, `PreToolUse` (without `PermissionRequest`),
            // `Stop`, `SessionStart`, and any other event this machine does
            // not switch on - none raise.
            return nil
        }
    }

    /// Pane Actions slice 1: the one-line `.notice` diagnostic a raise logs,
    /// naming the pane, event, notification type, agent presence and type,
    /// tool, `permission_mode` and session. Never the Notification
    /// `message`, which can carry user content (plan section 5.1 literal).
    /// Absent fields render as `-`; `permission_mode` is logged verbatim,
    /// never parsed.
    static func raiseDiagnostic(event: HookEvent, paneID: PaneID) -> String {
        // Presence only - the raw `agent_id` is never logged, only whether
        // one is present and, if so, its type.
        let agent = event.agentID != nil ? "present(\(event.agentType ?? "-"))" : "absent"
        let session = event.sessionID.map { $0.uuidString.lowercased() } ?? "-"
        return "needs-you raised: pane=\(paneID.rawValue.uuidString)"
            + " event=\(event.hookEventName)"
            + " notification_type=\(event.notificationType ?? "-")"
            + " agent=\(agent)"
            + " tool=\(event.toolName ?? "-")"
            + " permission_mode=\(event.permissionMode ?? "-")"
            + " session=\(session)"
    }

    /// The whole machine. `now` is ALWAYS the caller's clock reading, never
    /// `Date()` read from inside this method - see this type's own header
    /// comment for why.
    ///
    /// **Safety property S1: a Codex `PermissionRequest` never raises
    /// needs-you.** V-CX7 measured that Codex runs `PermissionRequest` as
    /// its own decider #1, ahead of both its own review agent and the user,
    /// so the event alone never means a human is blocked - see the
    /// `PermissionRequest` case below for where `kind` is actually read.
    ///
    /// `kind` is a parameter, never stored on this value: the signal is
    /// per-pane state and the CLI is a per-pane CONSTANT, so threading it
    /// through the one method that branches on it keeps this type's
    /// equality semantics untouched (which `applyHookEvent`'s
    /// change-detection guard depends on, `PaneSession.swift:340`).
    /// Deliberately NOT defaulted, unlike `PaneSession.init`'s `cli:`: a
    /// default would let a future call site silently get Claude semantics
    /// for a Codex pane, which is precisely what S1 forbids.
    func applying(_ event: HookEvent, kind: CLIKind, at now: Date) -> PaneAttentionSignal {
        var next = self

        // The staleness backstop runs FIRST, unconditionally, before this
        // event is even switched on - so a `.working` pane that has been
        // silent past `workingStaleInterval` drops to idle regardless of
        // what (if anything) just arrived, not only on the next `Stop` that
        // may never come.
        if let setAt = next.activePromptSetAt, now.timeIntervalSince(setAt) >= Self.workingStaleInterval {
            Log.attention.error("PaneAttentionSignal: activePromptID \(next.activePromptID ?? "?", privacy: .public) has been stale for >= \(Self.workingStaleInterval, privacy: .public)s with no Stop; dropping to idle")
            if kind == .claude, let droppedID = next.activePromptID {
                next.unendedStaleTurn = UnendedStaleTurn(promptID: droppedID, setAt: setAt)
            }
            next.activePromptID = nil
            next.activePromptSetAt = nil
        }

        // Amendment 1 (S8): whether D13 ignores this prompt, read before the
        // switch so the post-switch clear sees the same answer the switch did.
        let upsIgnoredByD13 = event.hookEventName == "UserPromptSubmit"
            && event.promptID.map { next.stoppedPromptIDs.contains($0) } == true

        // Merge fix M9: read before the switch, whose stale `Stop` branch
        // records the id as stopped. A stale main `Stop` must not clear S1
        // snapshot entries or the unended stale turn.
        let mainStopBelongs = next.mainStopBelongsToUnendedTurn(promptID: event.promptID)

        // Background Agent Attention, step 1: prune agents that have gone
        // stale (a running entry silent past `workingStaleInterval`, same
        // backstop as the main turn's above - A25/A26/SP4), whose never-
        // started stop record is `agentStopGrace` old (a helper that never
        // ran, or a stop that beat its own Start), or whose REAL stop is
        // `workingStaleInterval` old (A45(b)) - see `pruneAgents(at:)`'s own
        // comment for which of the two `stoppedAt`-based bounds applies to
        // which entry. Runs before the switch so a stale/aged-out entry can
        // never be read as fresh by anything below, and never touches
        // `doneSince` (SP4's own falsifier: setting it here would fabricate
        // a Done nobody earned).
        next.pruneAgents(at: now)

        // Background Agent Attention: `kind` gates both agent semantics and
        // the snapshot (SP8) - an empty `agent_id` is "no agent" (A30), and
        // a Codex or shell event never resolves one regardless of what the
        // payload carries.
        let agentID: String? = {
            guard kind == .claude, let raw = event.agentID, !raw.isEmpty else { return nil }
            return raw
        }()
        let backgroundTasks = kind == .claude ? event.backgroundTasks : nil
        // Idle Reconcile Delivery: read before the switch, since an agent's
        // own stop flips the stored flag the hold decision needs.
        let agentWasStartedAndRunning = agentID.flatMap { next.agents[$0] }.map { $0.hasStarted && $0.isRunning } ?? false

        switch event.hookEventName {
        case "UserPromptSubmit":
            // D13: a `UserPromptSubmit` for a `prompt_id` already recorded
            // stopped is a late duplicate under `"async": true` reordering -
            // adopting it here would both resurrect `.working` for a turn
            // that already ended AND eat a Done that turn's `Stop` set.
            // Otherwise, a fresh turn starts and overwrites whatever was
            // there before - `UserPromptSubmit` is the one event that
            // should always win, since it is the user-visible start of new
            // work.
            if let promptID = event.promptID, next.stoppedPromptIDs.contains(promptID) {
                Log.attention.info("PaneAttentionSignal: UserPromptSubmit for already-stopped prompt_id \(promptID, privacy: .public); ignoring for the main turn (D13)")
            } else {
                next.activePromptID = event.promptID
                next.activePromptSetAt = event.promptID != nil ? now : nil
                if let promptID = event.promptID { next.noteStartedPrompt(promptID) }
            }
            // Not gated on whether the main turn actually adopted this id
            // (keeps `AttentionCenterTests
            // .aMismatchedSessionIDWithAnAgentIDStillApplies` true): an
            // agent-carrying `UserPromptSubmit` still refreshes that agent.
            if let agentID {
                next.noteActivity(agentID, at: now)
            }

        case "PreToolUse", "PermissionRequest":
            // SP5: an agent-carrying event never opens (or, below, ends) the
            // main turn - it only refreshes that agent's own record. Row
            // 26's defence stays exactly as before for the NON-agent case:
            // only adopt this `prompt_id` as the active one when nothing is
            // currently active AND this id has not already been marked
            // stopped - a `PreToolUse` that arrives late, after its own
            // `Stop` already landed (a real possibility under `"async":
            // true`), must not resurrect `.working` for a turn that has
            // already finished.
            if let agentID {
                next.noteActivity(agentID, at: now)
            } else if next.activePromptID == nil,
               let promptID = event.promptID,
               !next.stoppedPromptIDs.contains(promptID) {
                next.activePromptID = promptID
                next.activePromptSetAt = now
                next.noteStartedPrompt(promptID)
            }
            if event.hookEventName == "PermissionRequest" {
                // Pane Actions slice 1: raising itself now goes through the
                // shared predicate, so `applying` and `raiseReason` cannot
                // drift - see `raiseReason(for:kind:)`'s own comment. Runs
                // unchanged whether or not this event carries an agent id -
                // a background agent's own permission prompt still raises
                // needs-you (N5), it just never touches the main turn above.
                if let reason = Self.raiseReason(for: event, kind: kind) {
                    // Measured fact B: fires ~19ms after `PreToolUse`, with
                    // no 6s gate - this is the phase's real needs-you signal.
                    next = next.raisingNeedsYou(reason: reason, at: now)
                } else {
                    // V-CX7 (Codex CLI Support plan, section 4.7): measured
                    // that Codex runs `PermissionRequest` as its own decider
                    // #1, ahead of its own review agent and ahead of the
                    // user, so the event alone never means a human is
                    // blocked. Suppressing the raise here is the honest
                    // behaviour, not a stopgap - Slice A has no Codex
                    // needs-you signal at all, and S3's "attention
                    // unavailable" marker is the whole of what tells the
                    // user that. `raiseReason` returns `nil` for a
                    // `PermissionRequest` only on a Codex pane (S1), so this
                    // branch is the Codex case.
                    Log.attention.info("PaneAttentionSignal: Codex PermissionRequest received; not treated as needs-you (V-CX7)")
                }
            }

        case "SubagentStart":
            // A30: an empty (or Codex/shell-gated) agent id tracks nothing.
            if let agentID {
                next.start(agentID, at: now)
            }

        case "SubagentStop":
            // A31 handles the agent-carrying `Stop`/`StopFailure` shape the
            // real binary never actually builds; this is the shape it does.
            // An agent-less `SubagentStop` (unmeasured, and not something
            // the binary is known to send) changes nothing here - there is
            // no main turn for it to end and no agent for it to stop.
            if let agentID {
                next.applyAgentStop(agentID, tasks: backgroundTasks, kind: kind, at: now)
            }

        case "Stop", "StopFailure":
            if let agentID {
                // A31, SP5: a `Stop`/`StopFailure` carrying an `agent_id` is
                // that agent's own stop, not the main turn's - the main
                // turn (and `stoppedPromptIDs`) is untouched.
                next.applyAgentStop(agentID, tasks: backgroundTasks, kind: kind, at: now)
            } else {
                // `StopFailure` (Claude Code 2.1.280) fires INSTEAD of `Stop`
                // when an API error (rate limit, overload, auth failure)
                // ends the turn, so it ends the turn here exactly as `Stop`
                // does. Before it was registered, such a turn stayed
                // `.working` until `workingStaleInterval`.
                //
                // SP13: `wasDuplicate` is computed BEFORE the append below -
                // a duplicate/late `Stop` for a `prompt_id` already stopped
                // (and possibly already visited) must never re-raise a
                // Done a visit already cleared.
                //
                // Delivery Input Safety (O): a `Stop` for a known OLDER
                // prompt while a different turn is active (a delayed or
                // duplicate `Stop` under `"async": true`) is stale. It
                // records its id as stopped, so a late start for it cannot
                // reopen it, and changes nothing else: no clear, no
                // snapshot, no Done.
                if !next.mainStopBelongsToActiveTurn(promptID: event.promptID) {
                    if let promptID = event.promptID {
                        if !next.stoppedPromptIDs.contains(promptID) { next.noteStoppedPrompt(promptID) }
                        Log.attention.info("PaneAttentionSignal: stale Stop for prompt_id \(promptID, privacy: .public) while \(next.activePromptID ?? "none", privacy: .public) is active; ignoring for the main turn")
                    }
                } else {
                    let wasDuplicate = event.promptID.map { next.stoppedPromptIDs.contains($0) } ?? false
                    next.activePromptID = nil
                    next.activePromptSetAt = nil
                    if let promptID = event.promptID {
                        next.noteStoppedPrompt(promptID)
                    }
                    // SP14: the snapshot excludes nothing here (there is no
                    // stopping agent on a MAIN Stop), but a `SubagentStop`'s own
                    // snapshot always excludes that agent - see
                    // `applyAgentStop(_:tasks:kind:at:)`.
                    let snapshot = Self.subagentSnapshot(backgroundTasks, excluding: nil)
                    next.applySnapshot(snapshot, at: now)
                    // D1, SP12: Done only when nothing tracked by the snapshot
                    // is unfinished AND nothing this signal tracks is still
                    // running and fresh - either alone could disagree with the
                    // other (a lost `SubagentStart` the snapshot has not caught
                    // up on yet, or a stale tracked entry the snapshot no longer
                    // mentions), and D1 must not fire on either disagreement.
                    if kind != .shell, !wasDuplicate, (snapshot?.unfinishedCount ?? 0) == 0, !next.hasFreshRunningAgent(at: now) {
                        next.doneSince = next.doneSince ?? now
                    }
                }
            }

        case "Notification":
            let type = event.notificationType
            if let reason = Self.raiseReason(for: event, kind: kind) {
                if let type, Self.raisingNotificationTypes.contains(type) {
                    // A recognised raising type - no separate log line here;
                    // the raise diagnostic (Pane Actions slice 1) names it.
                } else {
                    // Matrix row 12: an unrecognised (or entirely absent)
                    // `notification_type` on a `Notification` event RAISES,
                    // logged `.notice` - not `.error`, since this is an
                    // expected forward-compatibility path, not a bug, but
                    // loud enough to notice a real Claude Code hook-surface
                    // change.
                    Log.attention.notice("PaneAttentionSignal: unrecognised notification_type \(type ?? "<none>", privacy: .public); raising needs-you rather than dropping it")
                }
                next = next.raisingNeedsYou(reason: reason, at: now)
            } else if let type {
                Log.attention.info("PaneAttentionSignal: non-raising notification_type \(type, privacy: .public)")
            }
            // N3: an `idle_prompt` (or any other non-raising type) carrying
            // a tracked agent's id still refreshes that agent.
            if let agentID {
                next.noteActivity(agentID, at: now)
            }

        default:
            // Matrix row 11: a valid event this machine does not otherwise
            // switch on (`SessionStart`, or a genuinely unknown future
            // `hook_event_name`) - 204, log `.info`, no state change beyond
            // whatever the staleness backstop and agent prune above already
            // applied.
            Log.attention.info("PaneAttentionSignal: no state transition for hook_event_name \(event.hookEventName, privacy: .public)")
            if let agentID {
                next.noteActivity(agentID, at: now)
            }
        }

        // Idle Reconcile Delivery: pending background prompts and the
        // task-notification hold. After the switch and before step 3, so it
        // reads the post-event agent map and main turn.
        if kind == .claude {
            next.applyBackgroundPromptStep(
                event: event,
                agentID: agentID,
                backgroundTasks: backgroundTasks,
                agentWasStartedAndRunning: agentWasStartedAndRunning,
                mainStopBelongs: mainStopBelongs,
                at: now
            )
        }

        // Amendment 1 (S8): evidence that the unended stale turn ended, or
        // that a turn is open again, clears it. An ignored (D13) prompt, an
        // agent's event, a visit and a Done acknowledgement are not evidence.
        if next.unendedStaleTurn != nil {
            let isMainEvent = agentID == nil
            let endsOrReplaces = next.activePromptID != nil
                || (isMainEvent && mainStopBelongs && (event.hookEventName == "Stop" || event.hookEventName == "StopFailure"))
                || (isMainEvent && event.hookEventName == "UserPromptSubmit" && !upsIgnoredByD13)
            if endsOrReplaces {
                next.unendedStaleTurn = nil
            }
        }

        // Step 3: the pane working again - via its own main turn OR any
        // tracked agent - clears Done (SP6's second named falsifier is
        // dropping this step entirely). Checked last, after every branch
        // above, so a `SubagentStart`/adopted agent on an already-Done pane
        // clears it in the very call that starts the agent (D8), not one
        // call later.
        if next.isWorking(at: now) {
            next.doneSince = nil
        }

        return next
    }

    /// **P3 review F2's fix.** `applying(_:kind:at:)`'s own staleness backstop
    /// above only runs when a NEW hook event arrives - so a pane whose
    /// `Stop` was lost and which then goes quiet FOREVER (no further event
    /// of any kind ever arrives to trigger it) never actually drops to
    /// `.idle`, which is matrix row 25's literal scenario. `PaneSession
    /// .attention(at:)` reads THIS, at every READ, instead of
    /// `activePromptID` directly - pure, read-only, no `Log.attention.error`
    /// here (that still happens the moment a next event DOES eventually
    /// land and `applying(_:kind:at:)` runs for real; this accessor only decides
    /// what the CURRENT read should show).
    func isActivePromptStale(at now: Date) -> Bool {
        guard let activePromptSetAt else { return false }
        return now.timeIntervalSince(activePromptSetAt) >= Self.workingStaleInterval
    }

    /// Whether the pane reads `.working` at `now`: its main turn is open and
    /// fresh, or any tracked agent is running and fresh (A1). Read-time, not
    /// event-time: an agent whose only record is a stale `TrackedAgent`
    /// (A26) reads not-running here even though `pruneAgents(at:)` has not
    /// yet run to update its STORED `isRunning` flag - the same read/write
    /// staleness split `isActivePromptStale(at:)` already keeps for the main
    /// turn.
    func isWorking(at now: Date) -> Bool {
        if activePromptID != nil, !isActivePromptStale(at: now) {
            return true
        }
        return hasFreshRunningAgent(at: now)
    }

    /// Idle Reconcile Delivery: whether the MAIN turn alone is open and fresh
    /// (the first clause of `isWorking(at:)`). A running background agent
    /// does not count; the release gate reads this instead of `isWorking(at:)`
    /// so a long-running agent no longer starves delivery.
    func isMainTurnWorking(at now: Date) -> Bool {
        activePromptID != nil && !isActivePromptStale(at: now)
    }

    /// Idle Reconcile Delivery, Amendment 1 (D9): the Claude main turn
    /// KlassTerm saw start and has no evidence of ending, at any age
    /// (`activePromptID ?? unendedStaleTurn?.promptID`).
    var unendedMainPromptID: String? {
        activePromptID ?? unendedStaleTurn?.promptID
    }

    /// Idle Reconcile Delivery, Amendment 1 (D10, step A3): removes every
    /// keyed pending background prompt raised at least
    /// `backgroundPromptClearSkew` before `submittedAt`, never the
    /// unattributed entry or the hold. A negative elapsed (an entry raised
    /// after `submittedAt`) never clears.
    func clearingKeyedBackgroundPrompts(submittedAt: Date) -> PaneAttentionSignal {
        var next = self
        for (key, since) in pendingBackgroundPrompts
        where key != Self.unattributedBackgroundPromptKey
            && submittedAt.timeIntervalSince(since) >= Self.backgroundPromptClearSkew {
            next.pendingBackgroundPrompts.removeValue(forKey: key)
        }
        return next
    }

    /// When the open main turn (the active one, else the unended stale one)
    /// was set; `nil` with no such turn. Read by the refusal-cause log.
    var openMainTurnSetAt: Date? {
        activePromptID != nil ? activePromptSetAt : unendedStaleTurn?.setAt
    }

    /// Idle Reconcile Delivery, Amendment 2 (D13): how long after the open
    /// main turn's `setAt` a main `idle_prompt` must be received before it
    /// may end that turn for the release gate. Each async `/hook` post lands
    /// within 5 s, so 10 s bounds the lag between a late `idle_prompt` and
    /// the `UserPromptSubmit` of the turn it would wrongly end.
    static let idlePromptEvidenceSkew: TimeInterval = 10

    /// Idle Reconcile Delivery, Amendment 2 (D13): the open main turn's id
    /// when `event` is a main-session `idle_prompt` that ends it for the
    /// release gate, `nil` otherwise. Pure; evaluated on the post-event
    /// signal.
    /// Requires a Claude `Notification` of type `idle_prompt` with no agent
    /// id, a `session_id` equal to the pane's main session id (identity, never
    /// folder), and an open main turn (`openMainTurnSetAt`) at least
    /// `idlePromptEvidenceSkew` old at `now`. A negative elapsed never ends it.
    func idlePromptEndedTurnID(for event: HookEvent, kind: CLIKind, mainSessionID: UUID?, at now: Date) -> String? {
        guard kind == .claude, event.hookEventName == "Notification", event.notificationType == "idle_prompt",
              (event.agentID ?? "").isEmpty,
              let sessionID = event.sessionID, sessionID == mainSessionID,
              let setAt = openMainTurnSetAt,
              now.timeIntervalSince(setAt) >= Self.idlePromptEvidenceSkew else { return nil }
        return unendedMainPromptID
    }

    /// The pending background prompts that currently block the release read:
    /// every keyed entry, plus the unattributed one while a tracked agent has
    /// a stored running flag. `nil` when none block. Counts and ages only.
    var blockingBackgroundPrompts: (oldest: Date, count: Int)? {
        let agentRunning = agents.values.contains { $0.isRunning }
        let blocking = pendingBackgroundPrompts.filter { key, _ in
            key != Self.unattributedBackgroundPromptKey || agentRunning
        }
        guard let oldest = blocking.values.min() else { return nil }
        return (oldest, blocking.count)
    }

    /// Idle Reconcile Delivery: whether a background prompt may still be on
    /// screen (plan S1). Any keyed entry reads pending; the unattributed
    /// entry reads pending only while some tracked agent has a stored
    /// running flag, since with none running the prompt cannot be an agent's.
    /// There is no time expiry: only an event clears an entry.
    var hasPendingBackgroundPrompt: Bool {
        if pendingBackgroundPrompts.keys.contains(where: { $0 != Self.unattributedBackgroundPromptKey }) {
            return true
        }
        guard pendingBackgroundPrompts[Self.unattributedBackgroundPromptKey] != nil else { return false }
        return agents.values.contains { $0.isRunning }
    }

    /// Idle Reconcile Delivery: whether a started background agent stopped
    /// within `taskNotificationHold` of `now` with no main prompt since
    /// (plan S2). `abs` so a clock read far before the stamp (two clocks, a
    /// step back) does not hold.
    func isAwaitingTaskNotification(at now: Date) -> Bool {
        guard let stoppedAt = lastBackgroundAgentStopAt else { return false }
        return abs(now.timeIntervalSince(stoppedAt)) < Self.taskNotificationHold
    }

    /// The ids of tracked agents running AND fresh at `now` (A26/A27): an
    /// agent whose last event is `workingStaleInterval` or more in the past
    /// is excluded here even if its stored `isRunning` is still `true`.
    /// Kept public and unchanged for tests that need the actual SET, not
    /// merely whether it is empty - `isWorking(at:)` and D1/D2 below use
    /// `hasFreshRunningAgent(at:)` instead, which answers exactly that
    /// narrower question without allocating one.
    func runningAgentIDs(at now: Date) -> Set<String> {
        Set(agents.compactMap { id, agent in
            guard agent.isRunning, now.timeIntervalSince(agent.lastEventAt) < Self.workingStaleInterval else { return nil }
            return id
        })
    }

    /// Amendment 2 section 3 (A45 performance): the same freshness rule as
    /// `runningAgentIDs(at:)`, but as a predicate - `Dictionary.values
    /// .contains(where:)` allocates nothing and stops at the first match,
    /// where `!runningAgentIDs(at: now).isEmpty` builds a whole `Set` just
    /// to ask a yes/no question - an actual allocation once there is more
    /// than one running id to insert into it.
    ///
    /// **[M reviewer], measured after this change:** an agent's own
    /// `PreToolUse` with 32 agents running dropped from 5.35 us to 2.05 us -
    /// this is the case where the old `Set` genuinely had 32 ids to insert,
    /// so this predicate's non-allocating, stops-at-the-first-match shape is
    /// what earns that win. Main `PreToolUse` with 32 STOPPED entries
    /// retained is a different case and this predicate does not move it
    /// (2.44 us before, 2.47 us after, within noise): none of those 32
    /// entries was ever running, so the old `Set` had nothing to insert
    /// either and cost Swift's shared empty-`Set` singleton, not an
    /// allocation. That residual ~2.3-2.5 us belongs to per-entry iteration
    /// elsewhere in `applying(_:kind:at:)` - `applying` alone measured
    /// 2.27 us [M reviewer] (the prune loop's own pass over all 32 entries,
    /// and the copy `var next = self` makes), plus the `Equatable` compare
    /// against `self` at 0.24 us [M reviewer]. With no agents tracked at
    /// all, the same call measured 0.71 us [M reviewer].
    private func hasFreshRunningAgent(at now: Date) -> Bool {
        agents.values.contains { $0.isRunning && now.timeIntervalSince($0.lastEventAt) < Self.workingStaleInterval }
    }

    /// Clears Done; the visit half of Done's lifecycle (the other half is
    /// step 3 of `applying(_:kind:at:)`, the pane working again). Touches
    /// nothing else - not `stoppedPromptIDs`, not `agents` - so a duplicate
    /// `Stop` after a visit (D12/SP13) still finds its `prompt_id` recorded
    /// stopped and cannot re-raise a Done this already cleared.
    func acknowledgingDone() -> PaneAttentionSignal {
        var next = self
        next.doneSince = nil
        return next
    }

    /// Background Agent Attention: the subagent view of one
    /// `background_tasks` snapshot, read fresh from the exact entries a
    /// `Stop`/`SubagentStop` carried - pure, and independent of anything
    /// this signal already tracks (SP16's reconcile step is what connects
    /// the two). `nil` when `tasks` itself is `nil` (an older CLI build with
    /// no such field, A6); `[]` is a real, empty snapshot, not "unknown."
    ///
    /// **`excluding` is SP14's enforcement point.** [V probe]: a
    /// `SubagentStop`'s own `background_tasks` still lists the STOPPING
    /// agent itself as `running` - passing that agent's own id here is what
    /// keeps its own stop from re-adopting it (A36) and from counting its
    /// own entry as unfinished (A4/A37). A `nil` `excluding` (the main
    /// `Stop`/`StopFailure` case - there is no one stopping agent) excludes
    /// nothing; an entry with a `nil` `id` is never equal to `excluding`
    /// (A40), so it is never excluded either. This exclusion applies to
    /// EVERY entry, regardless of type, before either count below.
    ///
    /// **Amendment 1 section 2 (F2): the hold-back rule, replacing the
    /// original plan's "`type == "subagent"` exactly" rule.** [V probe2]
    /// found Claude Code's own Monitor tool is itself a `type: "shell"`
    /// entry, indistinguishable from a user's dev server - so `runningIDs`
    /// stays `subagent`-only (a `shell`/`monitor`/`workflow` id is never
    /// adopted and never spins), but `unfinishedCount` now also holds back
    /// on an unfinished `monitor` or `workflow` entry, on the theory that a
    /// background continuation the CLI itself modelled as a distinct type
    /// is worth withholding Done for even though this app cannot spin for
    /// it; `shell` (a Monitor, or a plain background Bash/dev server) and
    /// any other type are ignored for BOTH counts - counting `shell` would
    /// re-introduce the dev-server regression D1/D2 already fixed once.
    ///
    /// Matching is byte-exact (P7/P9): `type` must equal `"subagent"`,
    /// `"monitor"`, or `"workflow"` exactly for the relevant purpose above
    /// (`"Subagent"`, `"monitor "` and similar variants match neither), and
    /// `status` must equal `"running"` or `"pending"` exactly to count as
    /// running. A tracked entry (`subagent`/`monitor`/`workflow`) counts
    /// toward `unfinishedCount` unless its status is exactly `"completed"`,
    /// `"failed"`, or `"killed"` - so `paused`, any other unrecognised
    /// status, and an absent status all hold Done back without ever
    /// starting a spinner (A39/A40, SP12's own "never start one on an
    /// unrecognised status, and never on a non-subagent type" halves). A
    /// duplicated id counts once in `runningIDs` (a `Set`) but once per
    /// entry in `unfinishedCount` (conservative: two entries can describe
    /// two different attempts at the same id, and undercounting would risk
    /// a false Done).
    static func subagentSnapshot(_ tasks: [HookBackgroundTask]?, excluding agentID: String?) -> SubagentSnapshot? {
        guard let tasks else { return nil }
        let finishedStatuses: Set<String> = ["completed", "failed", "killed"]
        let runningStatuses: Set<String> = ["running", "pending"]
        let unfinishedTrackedTypes: Set<String> = ["subagent", "monitor", "workflow"]
        var runningIDs: Set<String> = []
        var unfinishedCount = 0
        for entry in tasks {
            if let id = entry.id, id == agentID { continue }
            if entry.type == "subagent", let id = entry.id, let status = entry.status, runningStatuses.contains(status) {
                runningIDs.insert(id)
            }
            guard let type = entry.type, unfinishedTrackedTypes.contains(type) else { continue }
            let isFinished = entry.status.map { finishedStatuses.contains($0) } ?? false
            if !isFinished {
                unfinishedCount += 1
            }
        }
        return SubagentSnapshot(runningIDs: runningIDs, unfinishedCount: unfinishedCount)
    }

    // MARK: - Idle Reconcile Delivery: pending background prompts and the hold

    /// The post-switch step of `applying(_:kind:at:)` for a `.claude` event
    /// (plan step 2). Maintains `pendingBackgroundPrompts` (S1) and
    /// `lastBackgroundAgentStopAt` (S2):
    ///
    /// - A raising event with an agent id records that agent. A raising event
    ///   with none records the unattributed key, but only when no main turn is
    ///   open after this event and some tracked agent has a stored running
    ///   flag (otherwise the prompt is the main turn's own, which the main
    ///   turn already closes the gate for). At capacity the oldest entry is
    ///   dropped and the unattributed key is set instead of the new one, so
    ///   overflow can only close the gate further.
    /// - A non-raising event carrying agent X clears X once the entry is
    ///   `backgroundPromptClearSkew` old, so a reordered event delivered just
    ///   after the raise cannot clear it. An agent's stop clears that agent at
    ///   any age. A snapshot carried by a main or agent stop clears every
    ///   keyed entry the snapshot no longer lists running, on the same skew.
    /// - A main `UserPromptSubmit` clears the unattributed entry and the hold.
    /// - A stop of a started, running agent sets the hold.
    private mutating func applyBackgroundPromptStep(
        event: HookEvent,
        agentID: String?,
        backgroundTasks: [HookBackgroundTask]?,
        agentWasStartedAndRunning: Bool,
        mainStopBelongs: Bool,
        at now: Date
    ) {
        let name = event.hookEventName
        let isAgentStop = agentID != nil && (name == "SubagentStop" || name == "Stop" || name == "StopFailure")

        if Self.raiseReason(for: event, kind: .claude) != nil {
            if let agentID {
                recordPendingBackgroundPrompt(agentID, at: now)
            } else if !isMainTurnWorking(at: now), agents.values.contains(where: { $0.isRunning }) {
                recordPendingBackgroundPrompt(Self.unattributedBackgroundPromptKey, at: now)
            }
        } else if let agentID, !isAgentStop, let since = pendingBackgroundPrompts[agentID],
                  now.timeIntervalSince(since) >= Self.backgroundPromptClearSkew {
            pendingBackgroundPrompts.removeValue(forKey: agentID)
        }

        if isAgentStop, let agentID {
            pendingBackgroundPrompts.removeValue(forKey: agentID)
            if agentWasStartedAndRunning {
                lastBackgroundAgentStopAt = now
            }
        }

        let isMainStop = agentID == nil && mainStopBelongs && (name == "Stop" || name == "StopFailure")
        if !pendingBackgroundPrompts.isEmpty, isAgentStop || isMainStop,
           let snapshot = Self.subagentSnapshot(backgroundTasks, excluding: isAgentStop ? agentID : nil) {
            let stale = pendingBackgroundPrompts.filter { key, since in
                key != Self.unattributedBackgroundPromptKey
                    && !snapshot.runningIDs.contains(key)
                    && now.timeIntervalSince(since) >= Self.backgroundPromptClearSkew
            }
            for key in stale.keys {
                pendingBackgroundPrompts.removeValue(forKey: key)
            }
        }

        if name == "UserPromptSubmit", agentID == nil {
            pendingBackgroundPrompts.removeValue(forKey: Self.unattributedBackgroundPromptKey)
            lastBackgroundAgentStopAt = nil
        }
    }

    /// Records one pending background prompt under `key`. A key already
    /// present is refreshed; a new key at `pendingBackgroundPromptCapacity`
    /// drops the oldest entry (ties by key, for determinism) and records the
    /// unattributed key instead.
    private mutating func recordPendingBackgroundPrompt(_ key: String, at now: Date) {
        guard pendingBackgroundPrompts[key] == nil, pendingBackgroundPrompts.count >= Self.pendingBackgroundPromptCapacity else {
            pendingBackgroundPrompts[key] = now
            return
        }
        if let oldest = pendingBackgroundPrompts.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key {
            pendingBackgroundPrompts.removeValue(forKey: oldest)
        }
        pendingBackgroundPrompts[Self.unattributedBackgroundPromptKey] = now
    }

    // MARK: - Background Agent Attention: agent-map mutators

    /// Step 1 of `applying(_:kind:at:)`: run before every event is switched
    /// on, so nothing below can read a stale entry as fresh. **Amendment 1
    /// section 5 (F9/A45): one pass over `agents`, not the two separate
    /// `.filter { }.map` passes this used to run** - the reviewer's bench
    /// found those two allocating passes were the actual cost driver, not
    /// the map lookups. Three writes per entry, mutually exclusive (an entry
    /// is either running or not at the time this runs, so at most one
    /// applies):
    ///
    /// - A running entry silent for `workingStaleInterval` or more becomes
    ///   not running, `stoppedAt = nil` (A25) - one `.error` log naming the
    ///   COUNT only, never an id (matching every other bulk log in this
    ///   file). Never touches `doneSince` (SP4): staleness is a read-time
    ///   fact (`isWorking(at:)`/`runningAgentIDs(at:)`/`hasFreshRunningAgent
    ///   (at:)` already independently exclude a stale entry, A26), not an
    ///   event this signal earned a Done from.
    /// - **A45(b): a non-running entry with a REAL stop (`stoppedAt !=
    ///   nil`) is removed once that stop is `workingStaleInterval` old**
    ///   (`>=`, so 900 s and beyond age out, 899 s does not).
    /// - **Restored (Amendment 2 section 2: a regression, not a
    ///   supersession).** A non-running entry that was never a real start
    ///   (`hasStarted == false` - a helper's own stop, or a stop that beat
    ///   its Start, A8/A12) is removed once its stop is `agentStopGrace`
    ///   (10 s) old, inclusive - checked FIRST for a non-running entry,
    ///   since for one with `hasStarted == false` the 10 s bound is always
    ///   reached before the 900 s one. **This is the same rule the plan's
    ///   4.2 step 1 originally specified; a prior round's doc comment
    ///   claimed it had been "superseded" by A45(b) when it had only been
    ///   dropped by mistake** - a helper `SubagentStop` arrives roughly once
    ///   per turn [V probe2], so leaving it out means every helper record
    ///   now lives 900 s instead of 10, and a session running more than
    ///   `agentCapacity` turns in 15 minutes evicts a real agent to make
    ///   room, logging `.error` for a genuinely working agent that
    ///   `evictForCapacity()` has no way to tell apart from housekeeping.
    ///
    /// An entry with `stoppedAt == nil` - reconciled by a snapshot, or
    /// itself just aged out of running by the first branch above - is
    /// removed by NEITHER of the two `stoppedAt`-based rules, no matter how
    /// old `lastEventAt` is: it stays until `evictForCapacity()` reclaims
    /// the slot. `start(_:at:)`'s own grace check already refuses a
    /// premature wake directly from the STORED `stoppedAt` independent of
    /// whether this method has removed the record yet, so a REAL agent's
    /// grace-boundary behaviour (`aSubagentStartExactlyAtTheGraceEdgeRetracks`)
    /// is unaffected either way; the shipped `aStaleAgentIsPrunedWithoutDone`
    /// test's stale-pruned, `stoppedAt == nil` entry is unaffected because
    /// neither `stoppedAt`-based rule ever reads it.
    private mutating func pruneAgents(at now: Date) {
        guard !agents.isEmpty else { return }
        var staleRunningCount = 0
        var agedOutStoppedIDs: [String] = []
        for (id, agent) in agents {
            if agent.isRunning {
                if now.timeIntervalSince(agent.lastEventAt) >= Self.workingStaleInterval {
                    agents[id] = TrackedAgent(lastEventAt: agent.lastEventAt, isRunning: false, hasStarted: agent.hasStarted, stoppedAt: nil)
                    staleRunningCount += 1
                }
            } else if let stoppedAt = agent.stoppedAt {
                let stoppedAge = now.timeIntervalSince(stoppedAt)
                if !agent.hasStarted, stoppedAge >= Self.agentStopGrace {
                    agedOutStoppedIDs.append(id)
                } else if stoppedAge >= Self.workingStaleInterval {
                    agedOutStoppedIDs.append(id)
                }
            }
        }
        if staleRunningCount > 0 {
            Log.attention.error("PaneAttentionSignal: pruned \(staleRunningCount, privacy: .public) agent(s) stale for >= \(Self.workingStaleInterval, privacy: .public)s")
        }
        for id in agedOutStoppedIDs {
            agents.removeValue(forKey: id)
        }
    }

    /// `SubagentStart` only - **Amendment 1 section 3 (F7/A42) splits this
    /// from `adopt(_:at:)` below**, which used to be "the same rule" this
    /// method implements. Measured [V probe2]: a stopping agent's own stop
    /// still lists itself running (excluded by SP14 before either verb ever
    /// sees the entry), and the NEXT snapshot can still lag behind a real
    /// stop by a measured couple of seconds - a snapshot-driven re-adoption
    /// through this method's time-bounded grace would let that lag revive a
    /// genuinely-stopped agent. A real `SubagentStart`, by contrast, is
    /// first-party evidence the CLI itself is restarting that exact agent
    /// (a Monitor wake, A9/A10), so it keeps the original time-bounded rule
    /// (SP2/SP3): refuses (logs `.info`, changes nothing) only when the id
    /// has a recorded real stop inside `agentStopGrace`, never for longer -
    /// a stop record does not refuse a genuine `SubagentStart` forever.
    private mutating func start(_ agentID: String, at now: Date) {
        if let existing = agents[agentID] {
            if existing.isRunning {
                // Already running - an activity refresh, quantised exactly
                // like `noteActivity(_:at:)` (SP9), not a fresh track.
                if now.timeIntervalSince(existing.lastEventAt) >= Self.agentRefreshGranularity {
                    agents[agentID] = TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil)
                }
                return
            }
            if let stoppedAt = existing.stoppedAt, now.timeIntervalSince(stoppedAt) < Self.agentStopGrace {
                Log.attention.info("PaneAttentionSignal: refusing to re-track agent \(agentID, privacy: .public) inside its stop grace")
                return
            }
        }
        upsertAgent(agentID, TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil))
    }

    /// `applySnapshot(_:at:)`'s step (b) only (A42, Amendment 1 section 3).
    /// **Refuses any id with a recorded REAL stop (`stoppedAt != nil`), at
    /// ANY age** - unlike `start(_:at:)` above, there is no grace an
    /// elapsed wait admits, because a `background_tasks` snapshot is not
    /// first-party evidence that id restarted; it is only evidence that,
    /// AS OF the moment some OTHER event fired, the CLI's registry still
    /// listed it. [V probe2] measured that lag at under 2.3 s for a
    /// genuinely-stopped agent; a longer lag is not ruled out, and this
    /// rule is the one that stays correct regardless of how long a lag
    /// turns out to be (SP2's "nothing resurrects a stopped agent" half,
    /// now literal for snapshots). An id reconciled away or stale-pruned
    /// (`stoppedAt == nil` - no REAL stop recorded) is unaffected and
    /// re-adopts immediately, exactly as before (A13/A14/SP16); an entirely
    /// untracked id is likewise adopted fresh (A8's second fixture).
    private mutating func adopt(_ agentID: String, at now: Date) {
        if let existing = agents[agentID] {
            if existing.isRunning {
                // Already running - the same quantised refresh `start(_:
                // at:)`/`noteActivity(_:at:)` use (SP9).
                if now.timeIntervalSince(existing.lastEventAt) >= Self.agentRefreshGranularity {
                    agents[agentID] = TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil)
                }
                return
            }
            if existing.stoppedAt != nil {
                Log.attention.info("PaneAttentionSignal: a snapshot listed agent \(agentID, privacy: .public) running, but it has a real stop recorded; not re-adopting (A42)")
                return
            }
        }
        upsertAgent(agentID, TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil))
    }

    /// `SubagentStop`, and `applyAgentStop(_:tasks:kind:at:)`'s own call
    /// into it (A31's agent-carrying `Stop`/`StopFailure`). Always records a
    /// stop, even for an id this signal has never seen before (A8's helper,
    /// A12's Stop-before-Start) - `hasStarted` is kept from any existing
    /// entry, `false` for a brand-new one, which `noteActivity(_:at:)` reads
    /// to tell "a real agent, merely between events" apart from "a stop
    /// record with nothing behind it" (a helper that never ran has no
    /// activity of its own to refresh), and which `pruneAgents(at:)` reads
    /// too (Amendment 2 section 2): a `hasStarted == false` record ages out
    /// on `agentStopGrace` (10 s), not the longer `workingStaleInterval`
    /// (900 s) a real agent's stop gets.
    private mutating func stop(_ agentID: String, at now: Date) {
        let hasStarted = agents[agentID]?.hasStarted ?? false
        upsertAgent(agentID, TrackedAgent(lastEventAt: now, isRunning: false, hasStarted: hasStarted, stoppedAt: now))
    }

    /// `PreToolUse`/`PermissionRequest`/`Notification`/`default` for an
    /// agent-carrying event (SP5: never `SubagentStart`/`SubagentStop`,
    /// which have their own dedicated verbs above). Unlike `start(_:at:)`,
    /// this NEVER tracks an id this signal has no record of at all (A13: an
    /// unknown agent's own tool call must not add it - only a snapshot
    /// adopts an unstarted id) and NEVER refreshes an entry that is only a
    /// stop record with `hasStarted == false` (a helper that never ran has
    /// no "activity" to note).
    ///
    /// For a known, started entry: running is a quantised refresh (SP9,
    /// A27/A28); not running re-tracks it with NO grace when `stoppedAt ==
    /// nil` (a reconciled entry, A14) and with the SAME grace check as
    /// `start(_:at:)` otherwise (a real stop, A11/A29).
    private mutating func noteActivity(_ agentID: String, at now: Date) {
        guard let existing = agents[agentID], existing.hasStarted else { return }
        if existing.isRunning {
            guard now.timeIntervalSince(existing.lastEventAt) >= Self.agentRefreshGranularity else { return }
            agents[agentID] = TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil)
            return
        }
        if let stoppedAt = existing.stoppedAt, now.timeIntervalSince(stoppedAt) < Self.agentStopGrace {
            return
        }
        agents[agentID] = TrackedAgent(lastEventAt: now, isRunning: true, hasStarted: true, stoppedAt: nil)
    }

    /// Shared by `SubagentStop` and an agent-carrying `Stop`/`StopFailure`
    /// (A31) - the two events A31 says must behave identically for the
    /// agent they name. Stops `agentID`, applies ITS OWN snapshot excluding
    /// that same id (SP14), then D2: Done only when this agent really was
    /// running a moment ago, the pane is not on a shell CLI, the MAIN turn
    /// is not itself open and fresh (an agent's stop mid-turn is never Done
    /// on its own, A7 - the main turn's own `Stop` is what earns that Done),
    /// nothing the snapshot named is unfinished, and nothing this signal
    /// tracks is still running and fresh.
    private mutating func applyAgentStop(_ agentID: String, tasks: [HookBackgroundTask]?, kind: CLIKind, at now: Date) {
        let wasRunning = agents[agentID]?.isRunning ?? false
        stop(agentID, at: now)
        let snapshot = Self.subagentSnapshot(tasks, excluding: agentID)
        applySnapshot(snapshot, at: now)
        let mainTurnActive = activePromptID != nil && !isActivePromptStale(at: now)
        if wasRunning, kind != .shell, !mainTurnActive, (snapshot?.unfinishedCount ?? 0) == 0, !hasFreshRunningAgent(at: now) {
            doneSince = doneSince ?? now
        }
    }

    /// Applies one `background_tasks` snapshot to the tracked map: reconcile
    /// away what the snapshot no longer lists running, then adopt what it
    /// does. **Corrected (Amendment 1 F10): step (a) and step (b) below
    /// touch DISJOINT id sets, by construction** - (a) only ever touches an
    /// id that is currently running AND absent from `snapshot.runningIDs`;
    /// (b) only ever touches an id that IS in `snapshot.runningIDs`. No id
    /// can satisfy both at once, so reversing this method's two loops would
    /// produce the identical result; the order here is for readability
    /// (reconcile the losses, then adopt the gains), not correctness. SP14
    /// and SP16/A14 hold independent of this ordering: SP14 is enforced
    /// entirely by `applyAgentStop(_:tasks:kind:at:)` excluding the stopping
    /// agent's own id from the snapshot BEFORE it ever reaches here; SP16 is
    /// step (a) leaving `stoppedAt == nil` on every reconciled id, which
    /// `adopt(_:at:)` (A42) and `noteActivity(_:at:)` both already treat as
    /// "no grace" regardless of which of this method's two loops ran first.
    ///
    /// `nil` does nothing at all (A6: an older CLI with no such field must
    /// not reconcile anything away just because it sent no snapshot).
    private mutating func applySnapshot(_ snapshot: SubagentSnapshot?, at now: Date) {
        guard let snapshot else { return }
        // (a) Reconcile: a tracked entry still marked running that this
        // snapshot no longer lists running is stopped with NO grace
        // (`stoppedAt = nil`) - the snapshot is authoritative for "is this
        // id still going," so a genuinely later event must be free to
        // re-track it immediately, not wait out a grace meant for late/
        // reordered EVENTS, not for a snapshot that has simply moved on.
        let toReconcile = agents.filter { $0.value.isRunning && !snapshot.runningIDs.contains($0.key) }.map(\.key)
        for id in toReconcile {
            guard let agent = agents[id] else { continue }
            agents[id] = TrackedAgent(lastEventAt: agent.lastEventAt, isRunning: false, hasStarted: agent.hasStarted, stoppedAt: nil)
        }
        // (b) Adopt: everything the snapshot lists running, through
        // `adopt(_:at:)`'s stricter, no-grace-at-any-age rule (A42,
        // Amendment 1 section 3) - NOT `start(_:at:)`'s time-bounded one,
        // which used to run here and which a lagging snapshot could ride
        // straight through. This is still how a lost `SubagentStart` is
        // recovered (A13) and how a helper's stop can bring up agents this
        // signal never saw start (A8's second fixture); it is no longer how
        // a really-stopped agent gets a second life from a stale list.
        for id in snapshot.runningIDs {
            adopt(id, at: now)
        }
    }

    /// The per-pane bound (`agentCapacity`, SP10), enforced at the one place
    /// a genuinely NEW id is ever added - an update to an id already
    /// tracked never grows the map, so it never evicts anything.
    private mutating func upsertAgent(_ agentID: String, _ value: TrackedAgent) {
        if agents[agentID] == nil, agents.count >= Self.agentCapacity {
            evictForCapacity()
        }
        agents[agentID] = value
    }

    /// The plan's fixed eviction order: a non-running entry first (oldest
    /// `stoppedAt ?? lastEventAt` - a finished or never-properly-started
    /// agent is the least useful thing to keep), and only when nothing
    /// non-running exists, the running entry with the oldest `lastEventAt`.
    /// Both branches log the evicted id and the capacity - **`.info` for
    /// the non-running branch, `.error` for the running one (Amendment 2
    /// section 2)**, since only evicting a RUNNING agent means this pane
    /// can now under-report Working for it; evicting a non-running one is
    /// routine housekeeping, made rarer now that `pruneAgents(at:)` already
    /// removes most non-running entries before capacity is ever reached.
    private mutating func evictForCapacity() {
        if let victim = agents
            .filter({ !$0.value.isRunning })
            .min(by: { ($0.value.stoppedAt ?? $0.value.lastEventAt) < ($1.value.stoppedAt ?? $1.value.lastEventAt) })?
            .key {
            agents.removeValue(forKey: victim)
            // Amendment 2 section 2: `.info`, not `.error` - with
            // `pruneAgents(at:)`'s restored 10 s removal, evicting a
            // NON-running entry is routine housekeeping (a stopped or
            // never-started record that simply had not aged out yet), not a
            // sign of anything wrong.
            Log.attention.info("PaneAttentionSignal: evicted stopped agent \(victim, privacy: .public) at capacity \(Self.agentCapacity, privacy: .public)")
            return
        }
        if let victim = agents.min(by: { $0.value.lastEventAt < $1.value.lastEventAt })?.key {
            agents.removeValue(forKey: victim)
            // `.error` stays here: evicting a RUNNING entry means this pane
            // can now under-report Working for it, which pruning alone
            // never causes.
            Log.attention.error("PaneAttentionSignal: evicted running agent \(victim, privacy: .public) at capacity \(Self.agentCapacity, privacy: .public)")
        }
    }

    /// Shared by both raising paths above (`PermissionRequest` and a
    /// raising `Notification`) - `needsYouSince` is set only when it was
    /// NOT already set, so a second raise while already needs-you does not
    /// push the "since" timestamp forward (which would make the badge look
    /// like a brand-new event rather than the ongoing one it is).
    /// `needsYouReason` DOES update on every raise, so the most recent
    /// reason is always what is shown.
    private func raisingNeedsYou(reason: String, at now: Date) -> PaneAttentionSignal {
        var next = self
        next.needsYouSince = next.needsYouSince ?? now
        next.needsYouReason = reason
        return next
    }

    /// The user interrupted the turn (a lone Ctrl-C or Esc typed into a
    /// `.working` Claude pane - `PaneSession.sendFromKeyboard(_:)`, the one
    /// caller). Measured 2026-09-24 against Claude Code 2.1.280 in a real
    /// PTY: an interrupt, by either key, fires NO hook - no `Stop`, no
    /// `StopFailure`, nothing within 15 s - so without this the pane stays
    /// `.working` until `workingStaleInterval`. Clears the active turn only.
    ///
    /// **Deliberately does NOT add the prompt to `stoppedPromptIDs`.** An
    /// Esc that merely closed a menu while the turn kept running is the
    /// false-clear case; leaving the id un-stopped lets that turn's next
    /// `PreToolUse` re-adopt it and restore `.working` (the adopt branch
    /// above), which is the recovery the user accepted for this design.
    /// Does not touch needs-you: interrupting is not attending, and a
    /// keystroke already discharges through `dischargeAttention(reason:)`.
    func interrupted() -> PaneAttentionSignal {
        var next = self
        next.activePromptID = nil
        next.activePromptSetAt = nil
        next.unendedStaleTurn = nil
        return next
    }

    /// The one way `needsYouSince`/`needsYouReason` are ever cleared - see
    /// this type's own header comment. Does NOT touch `activePromptID`/
    /// `stoppedPromptIDs`: discharging needs-you says nothing about whether
    /// the pane is still `.working` on its current turn.
    func discharged() -> PaneAttentionSignal {
        var next = self
        next.needsYouSince = nil
        next.needsYouReason = nil
        return next
    }
}

/// Idle Reconcile Delivery, Amendment 1 (S8): the dropped turn's
/// `prompt_id` and when it was set.
nonisolated struct UnendedStaleTurn: Equatable, Sendable {
    let promptID: String
    let setAt: Date
}

/// Background Agent Attention (2026-09-25): one subagent a Claude pane is
/// tracking. `hasStarted` is `false` for a record created only by a stop.
nonisolated struct TrackedAgent: Equatable, Sendable {
    let lastEventAt: Date
    let isRunning: Bool
    let hasStarted: Bool
    let stoppedAt: Date?
}

/// Background Agent Attention: what a `background_tasks` snapshot says about
/// subagents, the stopping agent's own entry excluded.
nonisolated struct SubagentSnapshot: Equatable, Sendable {
    let runningIDs: Set<String>
    let unfinishedCount: Int
}
