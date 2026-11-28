import Foundation
import Testing
@testable import Flightdeck

/// Drives `PaneAttentionSignal.applying(_:kind:at:)`, the entire "hooks only
/// ever raise" state machine, as pure values - no `PaneSession`, no
/// listener, no real clock. Covers recovery-matrix rows 11, 12, 25, 26 and
/// is the primary evidence behind falsifiability properties P4 and P6's
/// `"async": true`-reordering defence.
@Suite("PaneAttentionSignal")
struct PaneAttentionSignalTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - activePromptID / working

    @Test func userPromptSubmitSetsActivePromptID() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.activePromptID == "p1")
    }

    @Test func preToolUseSetsActivePromptIDWhenNilAndNotStopped() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "PreToolUse", promptID: "p1")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.activePromptID == "p1")
    }

    /// Fails if `applying(_:kind:at:)` dropped the `activePromptID == nil` half
    /// of `PreToolUse`'s guard - a second `PreToolUse` (e.g. a second tool
    /// call within the same turn, or a subagent's own tool call sharing the
    /// parent's `session_id`) must not overwrite the already-tracked prompt.
    @Test func preToolUseDoesNotOverwriteAnAlreadyActivePromptID() {
        let signal = PaneAttentionSignal()
        let first = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)

        let second = first.applying(HookEvent(hookEventName: "PreToolUse", promptID: "p2"), kind: .claude, at: epoch)

        #expect(second.activePromptID == "p1")
    }

    @Test func stopClearsActivePromptIDAndRecordsItAsStopped() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        #expect(started.activePromptID == "p1") // setup

        let stopped = started.applying(HookEvent(hookEventName: "Stop", promptID: "p1"), kind: .claude, at: epoch)

        #expect(stopped.activePromptID == nil)
        #expect(stopped.stoppedPromptIDs.contains("p1"))
    }

    // MARK: - Matrix row 26: async reordering defence

    /// **The single highest-value test in this suite.** `"async": true`
    /// (measured fact F) gives no delivery-order guarantee, so a
    /// `PreToolUse` can genuinely arrive AFTER its own `Stop`. Falsifying
    /// edit: drop the `!next.stoppedPromptIDs.contains(promptID)` half of
    /// `PreToolUse`'s guard - this test would then see `activePromptID`
    /// resurrected to a turn that has already finished.
    @Test func aPreToolUseArrivingAfterItsOwnStopIsIgnored() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        let stopped = started.applying(HookEvent(hookEventName: "Stop", promptID: "p1"), kind: .claude, at: epoch)
        #expect(stopped.activePromptID == nil) // setup

        // The late arrival - simulating async reordering.
        let late = stopped.applying(HookEvent(hookEventName: "PreToolUse", promptID: "p1"), kind: .claude, at: epoch)

        #expect(late.activePromptID == nil)
    }

    /// A DIFFERENT (not-yet-stopped) prompt id's `PreToolUse` after an
    /// unrelated `Stop` is NOT suppressed - the ring only blocks the
    /// SPECIFIC id that was already stopped, never every future prompt.
    @Test func preToolUseForAFreshPromptIDAfterAnUnrelatedStopIsAccepted() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        let stopped = started.applying(HookEvent(hookEventName: "Stop", promptID: "p1"), kind: .claude, at: epoch)

        let next = stopped.applying(HookEvent(hookEventName: "PreToolUse", promptID: "p2"), kind: .claude, at: epoch)

        #expect(next.activePromptID == "p2")
    }

    /// The ring's bound (capacity 8, matrix row 26's "bounded" half): once
    /// more than 8 distinct prompt ids have been stopped, the OLDEST is
    /// evicted first (FIFO) - proven by stopping 9 ids and checking the
    /// first one dropped out while the most recent 8 remain.
    @Test func stoppedPromptIDsRingEvictsOldestPastCapacity() {
        var signal = PaneAttentionSignal()
        let ids = (1...9).map { "p\($0)" }
        for id in ids {
            signal = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: id), kind: .claude, at: epoch)
            signal = signal.applying(HookEvent(hookEventName: "Stop", promptID: id), kind: .claude, at: epoch)
        }

        #expect(signal.stoppedPromptIDs.count == PaneAttentionSignal.stoppedPromptIDsCapacity)
        #expect(!signal.stoppedPromptIDs.contains("p1"))
        #expect(signal.stoppedPromptIDs.contains("p9"))
    }

    // MARK: - PermissionRequest: the immediate raiser

    @Test func permissionRequestRaisesNeedsYouImmediately() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: "p1")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.needsYouSince == epoch)
        #expect(next.needsYouReason != nil)
    }

    /// `PermissionRequest` ALSO participates in the working-tracking guard,
    /// same as `PreToolUse` - it is fired ~19ms after `PreToolUse` for the
    /// same tool call (measured fact B), so it should adopt `activePromptID`
    /// under the identical guard, not just raise needs-you.
    @Test func permissionRequestAlsoSetsActivePromptIDWhenNil() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: "p1")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.activePromptID == "p1")
    }

    // MARK: - Notification raising set (matrix rows 11, 12)

    @Test func notificationWithAKnownRaisingTypeRaisesNeedsYou() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "Claude needs your permission")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.needsYouSince == epoch)
        #expect(next.needsYouReason == "Claude needs your permission")
    }

    @Test func notificationWithAKnownNonRaisingTypeDoesNotRaise() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "Notification", notificationType: "agent_completed")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.needsYouSince == nil)
    }

    /// Matrix row 12: an UNRECOGNISED `notification_type` raises rather than
    /// being silently dropped - "a false raise is discharged by looking at
    /// the pane; a missed raise is the exact failure this phase exists to
    /// prevent." Falsifying edit: default the unknown-type branch to NOT
    /// raise.
    @Test func notificationWithAnUnrecognisedTypeRaisesNeedsYou() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "Notification", notificationType: "some_future_type_2027")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.needsYouSince == epoch)
    }

    /// The same default-toward-raising applies when `notification_type` is
    /// entirely absent on a `Notification` event.
    @Test func notificationWithNoTypeAtAllRaisesNeedsYou() {
        let signal = PaneAttentionSignal()
        let event = HookEvent(hookEventName: "Notification")

        let next = signal.applying(event, kind: .claude, at: epoch)

        #expect(next.needsYouSince == epoch)
    }

    /// A second raise while already raised must not push `needsYouSince`
    /// forward - the badge should read as the ONGOING raise, not a fresh
    /// one - but the reason text DOES update to the most recent one.
    ///
    /// The second raise is `permission_prompt` since 2026-09-25: it used to
    /// be `idle_prompt`, which no longer raises (Background Agent Attention,
    /// N1), and would leave the reason unchanged for the wrong reason.
    ///
    /// Production edit that makes this fail: set `needsYouSince = now` on
    /// every raise, or stop updating `needsYouReason` on a re-raise.
    @Test func aSecondRaiseWhileAlreadyRaisedKeepsTheOriginalSinceButUpdatesReason() {
        let signal = PaneAttentionSignal()
        let first = signal.applying(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"), kind: .claude, at: epoch)
        let later = epoch.addingTimeInterval(30)

        let second = first.applying(HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "still waiting"), kind: .claude, at: later)

        #expect(second.needsYouSince == epoch)
        #expect(second.needsYouReason == "still waiting")
    }

    // MARK: - discharged()

    @Test func dischargedClearsNeedsYouButNotActivePromptID() {
        let signal = PaneAttentionSignal()
        let raised = signal.applying(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"), kind: .claude, at: epoch)
        #expect(raised.needsYouSince != nil) // setup
        #expect(raised.activePromptID == "p1") // setup

        let discharged = raised.discharged()

        #expect(discharged.needsYouSince == nil)
        #expect(discharged.needsYouReason == nil)
        #expect(discharged.activePromptID == "p1")
    }

    // MARK: - Matrix row 25: the stale-working backstop

    /// Fails if the `workingStaleInterval` check in `applying(_:kind:at:)` were
    /// removed or its `>=` weakened - a dropped `Stop` would otherwise pin
    /// `activePromptID` (and therefore `.working`) forever.
    @Test func activePromptIDStaleForAtLeastTheIntervalDropsToNilOnTheNextEventRegardlessOfType() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        #expect(started.activePromptID == "p1") // setup

        // An UNRELATED event (not a Stop) arrives well past the interval -
        // the backstop must fire regardless of what this event actually is.
        let farLater = epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval + 1)
        let next = started.applying(HookEvent(hookEventName: "SessionStart"), kind: .claude, at: farLater)

        #expect(next.activePromptID == nil)
    }

    /// The negative pairing: strictly BEFORE the interval has elapsed, the
    /// backstop must not fire.
    @Test func activePromptIDWellWithinTheIntervalIsNotDropped() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)

        let stillEarly = epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval - 1)
        let next = started.applying(HookEvent(hookEventName: "SessionStart"), kind: .claude, at: stillEarly)

        #expect(next.activePromptID == "p1")
    }

    /// **F2 (P3 review), the pure-layer half.** `isActivePromptStale(at:)`
    /// is a READ-time projection, deliberately separate from `applying(_:kind:at:)`'s
    /// own event-triggered backstop above - `PaneSession.attention(at:)`
    /// reads THIS at every access, which is what lets matrix row 25 actually
    /// fire when no further hook event ever arrives at all (the scenario
    /// `applying(_:kind:at:)` alone cannot cover, since it only runs when an
    /// event DOES arrive). Falsifying edit: change the `>=` to `>` in
    /// `isActivePromptStale(at:)` - this test's exact-boundary case would
    /// then read `false` at precisely `workingStaleInterval`.
    @Test func isActivePromptStaleMatchesTheSameBoundaryAsTheEventTriggeredBackstop() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        #expect(started.activePromptID == "p1") // setup

        #expect(!started.isActivePromptStale(at: epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval - 1)))
        #expect(started.isActivePromptStale(at: epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval)))
        #expect(started.isActivePromptStale(at: epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval + 1)))
    }

    /// With no `activePromptID` ever set, staleness is always `false` -
    /// there is nothing to be stale.
    @Test func isActivePromptStaleIsFalseWhenNoPromptIsActive() {
        let signal = PaneAttentionSignal()
        #expect(!signal.isActivePromptStale(at: epoch.addingTimeInterval(PaneAttentionSignal.workingStaleInterval * 10)))
    }

    // MARK: - Matrix row 11: unknown hook_event_name is a no-op

    @Test func anUnknownHookEventNameLeavesActivePromptIDAndNeedsYouUnchanged() {
        let signal = PaneAttentionSignal()
        let started = signal.applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)

        let next = started.applying(HookEvent(hookEventName: "SomeFutureEventFlightdeckDoesNotRegisterFor"), kind: .claude, at: epoch)

        #expect(next.activePromptID == "p1")
        #expect(next.needsYouSince == nil)
        #expect(next == started)
    }

    @Test func sessionStartIsANoOpForTheStateMachine() {
        let signal = PaneAttentionSignal()

        let next = signal.applying(HookEvent(hookEventName: "SessionStart", sessionID: UUID()), kind: .claude, at: epoch)

        #expect(next == signal)
    }

    // MARK: - Codex (rows AT1, AT4, AT5, AT6)

    /// Synthetic UUIDv7 turn IDs with a shared prefix. A fixture using `"a"`
    /// and `"b"` passes against an implementation comparing only the first
    /// character; these two do not, because a prefix comparison reads them
    /// as equal and the assertions then fail in the right direction.
    private static let codexTurnA = "019b76da-a801-7111-8333-000000000003"
    private static let codexTurnB = "019b76db-0000-7222-8444-000000000004"

    /// Wraps a Codex payload's measured base fields around one event, so
    /// these tests drive the DECODER rather than hand-built values. That is
    /// load-bearing for row AT6 below: the whole reordering defence keys on
    /// ids that only exist once `turn_id` decodes into `promptID`, so a
    /// fixture that constructed `HookEvent(promptID:)` directly would test
    /// the ring against ids production never produces.
    private func codexEvent(_ name: String, turnID: String?, toolName: String? = nil) throws -> HookEvent {
        let turn = turnID.map { "\"turn_id\":\"\($0)\"," } ?? ""
        let tool = toolName.map { "\"tool_name\":\"\($0)\"," } ?? ""
        let json = """
        {"session_id":"019b76da-a800-7001-8222-000000000001",\
        "transcript_path":"/Users/test/.codex/sessions/2026/01/01/rollout-2026-01-01T00-00-00-019b76da-a800-7001-8222-000000000001.jsonl",\
        "cwd":"/Users/test/Projects/Example Workspace/terminal",\
        "hook_event_name":"\(name)",\(turn)\(tool)"model":"UNRECORDED-model"}
        """
        return try #require(HookEvent.decode(Data(json.utf8)), "premise: the Codex fixture payload decodes at all")
    }

    /// **Row AT1, and safety property S1's whole discriminating test.**
    ///
    /// Codex has an event with the SAME NAME as Claude Code's needs-you
    /// signal, carrying the SAME payload field names, which fires on a code
    /// path where **no human is blocked**: measured directly, a prompt
    /// asking Codex to run `touch` under `--sandbox read-only` produced
    /// `UserPromptSubmit`, `PreToolUse`, `PermissionRequest`, the command
    /// executing successfully, `PostToolUse` and `Stop`, with no human
    /// input at any point. Wiring it through unchanged lights the attention
    /// queue on every auto-reviewed tool call, which is worse than having
    /// no needs-you signal at all.
    ///
    /// **Two assertions on ONE payload is what makes this discriminate the
    /// `kind` parameter rather than the payload.** A test that fed a
    /// different, Codex-shaped payload to the Codex branch would pass
    /// against an implementation that keyed on some field of the payload
    /// instead, which is exactly the mistake this whole slice exists to
    /// avoid: the two payloads are indistinguishable by their fields.
    ///
    /// Production edit that makes this fail: delete the `kind` check at
    /// `PaneAttentionSignal`'s `PermissionRequest` case and restore the
    /// unconditional `raisingNeedsYou`.
    @Test func aCodexPermissionRequestNeverRaisesNeedsYouWhileTheIdenticalClaudeOneDoes() throws {
        let event = try codexEvent("PermissionRequest", turnID: Self.codexTurnA, toolName: "shell")
        let signal = PaneAttentionSignal()

        let codex = signal.applying(event, kind: .codex, at: epoch)
        #expect(codex.needsYouSince == nil)
        #expect(codex.needsYouReason == nil)

        // The same bytes, the other CLI. Green today and required to stay
        // green: S1 is only satisfied if Codex stops raising AND Claude
        // Code keeps raising, and `attention-and-hooks.md`'s measured fact
        // that `PermissionRequest` IS Claude Code's real needs-you signal
        // stands unchanged.
        let claude = signal.applying(event, kind: .claude, at: epoch)
        #expect(claude.needsYouSince == epoch)
        #expect(claude.needsYouReason == "Needs your permission")
    }

    // MARK: Row AT4 is DELETED, not deferred. V-CX7 came back negative.
    //
    // The row proposed raising needs-you on a Codex `PreToolUse` whose
    // `tool_name` is `request_user_input`, on the reasoning that no
    // reviewer can answer a question addressed to the human. Measured
    // 2026-09-19: an ambiguous prompt produced ZERO events. Codex asked its
    // clarifying question as plain assistant text and ended the turn. The
    // positive control in the same harness ("Run the shell command: echo
    // hello") produced one `PreToolUse` for `Bash`, so the hook fires and
    // the capture works; there was simply no tool call.
    //
    // The binary says the same thing, so this is not one observation:
    // `default_mode_request_user_input` is under development and false,
    // `experimental_request_user_input` is an opt-in `[tools]` key, and the
    // embedded Default-mode instructions read "If explicit user input is
    // required for another reason before progress can safely continue, do
    // not use the `request_user_input` tool. Ask the user directly with one
    // concise plain-text question instead."
    //
    // **Do not re-add this test without the production branch, or the
    // branch without the test.** They were specified to ship or be dropped
    // together and they were dropped together. The consequence is stated
    // rather than buried: at the hook level a Codex pane asking the human a
    // question is indistinguishable from one finishing its turn, because
    // both end with `Stop`. Slice A therefore has NO Codex needs-you at
    // all, which is why the needs-you-unavailable marker (S3) is the whole
    // of its answer.
    //
    // Drift row, alongside CX6b: the behaviour is CONFIG-DEPENDENT. A user
    // who sets `experimental_request_user_input`, or whose
    // `default_mode_request_user_input` flips as it leaves development,
    // gets the tool and Flightdeck does not notice.

    /// **Row AT5.** `Interrupt` is a Codex-only event and is deliberately
    /// NOT registered, so it reaches `applying`'s `default:` branch and
    /// changes nothing. This test guards the non-change.
    ///
    /// It is not a clearer, and that is the trap it exists to hold shut:
    /// `attention-and-hooks.md` records the same category for Claude Code,
    /// where Esc leaves no clearer behind. Registering `Interrupt` as one
    /// would discharge a needs-you the user never actually answered, and
    /// registering it at all only doubles hook traffic.
    ///
    /// Production edit that makes this fail: add an `Interrupt` case to
    /// `applying`, whether as a clearer or as a raiser.
    @Test func aCodexInterruptChangesNothingAndIsNotAClearer() throws {
        let raised = PaneAttentionSignal()
            .applying(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"), kind: .claude, at: epoch)
        #expect(raised.needsYouSince == epoch, "premise: something is actually raised for Interrupt to fail to clear")

        let interrupt = try codexEvent("Interrupt", turnID: Self.codexTurnA)
        #expect(raised.applying(interrupt, kind: .codex, at: epoch) == raised)
    }

    /// **Row AT6.** Two Codex turns overlap and `Stop` for turn A arrives
    /// after `PreToolUse` for turn A, with turn B's `PreToolUse` behind it.
    /// The `stoppedPromptIDs` ring is the entire defence, and for Codex it
    /// is keyed on the ids row AT2 supplies.
    ///
    /// **This is driven through the decoder, not through hand-built
    /// values, and that is what stops it being vacuous.** The plan records
    /// that before AT2 lands this row is vacuous because every Codex id is
    /// `nil`; a fixture calling `HookEvent(promptID:)` directly would
    /// supply ids production never produces and would pass with AT2
    /// unimplemented. The premise below halts on exactly that.
    ///
    /// Production edit that makes this fail: drop the
    /// `!stoppedPromptIDs.contains(promptID)` guard from the
    /// `PreToolUse`/`PermissionRequest` case, and a late `PreToolUse` for a
    /// finished turn resurrects `.working`.
    @Test func aLateCodexPreToolUseForAStoppedTurnDoesNotResurrectWorkingButTheNextTurnStillStarts() throws {
        let stopA = try codexEvent("Stop", turnID: Self.codexTurnA)
        let lateA = try codexEvent("PreToolUse", turnID: Self.codexTurnA, toolName: "shell")
        let startB = try codexEvent("PreToolUse", turnID: Self.codexTurnB, toolName: "shell")

        // Halting premise, not a recorded one: every assertion below is
        // meaningless if the two turns did not decode to distinct ids, and
        // a partial pass would read as the ring working when it is only
        // two identical sentinels colliding.
        try #require(stopA.promptID == Self.codexTurnA, "premise: turn A's id came through the decoder")
        try #require(startB.promptID == Self.codexTurnB, "premise: turn B's id came through the decoder")
        try #require(lateA.promptID != startB.promptID, "premise: the two turns are distinguishable at all")

        let afterStop = PaneAttentionSignal().applying(stopA, kind: .codex, at: epoch)
        #expect(afterStop.stoppedPromptIDs == [Self.codexTurnA], "the ring must remember the finished turn by its turn id")

        let afterLate = afterStop.applying(lateA, kind: .codex, at: epoch)
        #expect(afterLate.activePromptID == nil, "a PreToolUse for an already-stopped turn resurrected .working")

        // The paired positive: the ring rejects the STOPPED turn, not every
        // turn. Without this, an implementation that simply stopped
        // adopting any id passes the assertion above.
        let afterNext = afterLate.applying(startB, kind: .codex, at: epoch)
        #expect(afterNext.activePromptID == Self.codexTurnB)
    }

    // MARK: - Turn ends with no Stop (2026-09-24)

    /// `StopFailure` (fired by Claude Code 2.1.280 INSTEAD of `Stop` when
    /// an API error ends the turn) ends the turn exactly as `Stop` does,
    /// including marking the prompt stopped so a late `PreToolUse` of it
    /// cannot resurrect working. Production edit that makes this fail:
    /// drop `"StopFailure"` from the `Stop` case (the turn stays active).
    @Test func stopFailureEndsTheTurnLikeStop() {
        let started = PaneAttentionSignal().applying(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"), kind: .claude, at: epoch)
        #expect(started.activePromptID == "p1", "premise: the turn started")
        let failed = started.applying(HookEvent(hookEventName: "StopFailure", promptID: "p1"), kind: .claude, at: epoch)
        #expect(failed.activePromptID == nil, "StopFailure did not end the turn")
        let late = failed.applying(HookEvent(hookEventName: "PreToolUse", promptID: "p1"), kind: .claude, at: epoch)
        #expect(late.activePromptID == nil, "a late PreToolUse resurrected a failed turn")
    }

    /// `interrupted()` ends the turn but leaves the prompt NOT stopped, so
    /// if the turn was in fact still running (an Esc that only closed a
    /// menu), its next `PreToolUse` restores working. It never touches
    /// needs-you. Production edit that makes this fail: have `interrupted()`
    /// append to `stoppedPromptIDs` (no recovery), or clear `needsYouSince`.
    @Test func interruptedEndsTheTurnButTheSameTurnCanComeBack() {
        let raised = PaneAttentionSignal().applying(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"), kind: .claude, at: epoch)
        #expect(raised.activePromptID == "p1" && raised.needsYouSince != nil, "premise: working and needs-you")
        let interrupted = raised.interrupted()
        #expect(interrupted.activePromptID == nil, "the interrupt did not end the turn")
        #expect(interrupted.needsYouSince == raised.needsYouSince, "the interrupt touched needs-you")
        let resumed = interrupted.applying(HookEvent(hookEventName: "PreToolUse", promptID: "p1"), kind: .claude, at: epoch)
        #expect(resumed.activePromptID == "p1", "a still-running turn could not come back after a false interrupt")
    }
}
