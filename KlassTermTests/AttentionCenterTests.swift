import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Drives `AttentionCenter.route(token:event:at:)` directly - no real
/// `HookListener`/socket - against real `PaneSession`s spawned through
/// `FakeChildProcessPort`, the same seam `PaneSessionLifecycleTests` uses.
/// Covers recovery-matrix rows 4-8, 16, 18, 23 and falsifiability property
/// P2 (token attribution) in full.
@MainActor
@Suite("AttentionCenter")
struct AttentionCenterTests {
    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.attention-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A `.running` session - `route`'s `.working`/`.needsYou` distinction
    /// only shows up once `state == .running` (`PaneSession.attention`'s own
    /// state-first switch), so every test below spawns one rather than
    /// testing against an `.idle` session that could never usefully
    /// distinguish these outcomes.
    private func makeRunningSession() -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        #expect(session.state == .running) // setup
        return session
    }

    /// `notifier` is `FakeAttentionNotifier?` rather than a non-optional
    /// default VALUE (`= FakeAttentionNotifier()`) - the same isolation
    /// trap documented throughout this codebase (`PaneSession.locator`'s own
    /// doc comment is the canonical explanation): a default ARGUMENT
    /// expression is type-checked outside this function's own MainActor
    /// isolation, so constructing a MainActor-isolated `FakeAttentionNotifier`
    /// there directly fails to compile. Built in the function BODY below
    /// instead, which genuinely is MainActor-isolated.
    private func makeCenter(resolving pane: PaneSession?, notifier: FakeAttentionNotifier? = nil) -> AttentionCenter {
        let center = AttentionCenter(listener: HookListener(), notifier: notifier ?? FakeAttentionNotifier())
        center.resolvePane = { id in pane?.id == id ? pane : nil }
        return center
    }

    // MARK: - Property P2: token attribution

    @Test func registerTheSameTokenTwiceReturnsFalseTheSecondTime() {
        let center = makeCenter(resolving: nil)
        let token = SpawnToken.mint()
        let paneID = PaneID()

        #expect(center.register(token: token, paneID: paneID) == true)
        #expect(center.register(token: token, paneID: PaneID()) == false)
    }

    /// Falsifying edit for P2: delete the `retire(token:)` call this test
    /// simulates (i.e. skip calling `retire` before routing) and this test
    /// would need to become the OPPOSITE assertion - proving retirement is
    /// really what gates the drop, not something else.
    @Test func routingAfterTheTokenWasRetiredDoesNotApplyTheEvent() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        center.resolvePane = { id in id == session.id ? session : nil }
        _ = center.register(token: token, paneID: session.id)
        center.retire(token: token)

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(session.attention != .needsYou)
        #expect(session.attentionSignal.activePromptID == nil)
    }

    @Test func routingWithAnUnknownTokenDoesNotApplyTheEvent() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)

        center.route(token: SpawnToken.mint(), event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(session.attention != .needsYou)
        #expect(session.attentionSignal.activePromptID == nil)
    }

    @Test func aValidRegisteredTokenAppliesTheEventToTheResolvedPane() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)

        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"))

        #expect(session.attention == .working)
        #expect(session.attentionSignal.activePromptID == "p1")
    }

    // MARK: - Matrix row 5: pane no longer resolves

    /// **P3 review F13: this test previously asserted nothing at all** -
    /// row 5 specifies "drop, log `.error`," and "does not crash" alone does
    /// not verify a drop happened. Two real, falsifiable properties now
    /// checked: (1) nothing was posted through the notifier - there is no
    /// live pane to raise needs-you on, so any post at all would mean the
    /// event was NOT actually dropped before reaching that side effect; (2)
    /// the token registration itself is left untouched - a drop is not a
    /// retire, so registering the SAME token again must still fail.
    /// Falsifying edit: call `notifier.post(...)` unconditionally before the
    /// `resolvePane` guard in `route(token:event:)` - property (1) would go
    /// red with a post recorded for a token behind no live pane at all.
    @Test func aRegisteredTokenWhoseResolvePaneReturnsNilDropsSilentlyWithoutCrashing() {
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: nil, notifier: notifier)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: PaneID())

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(notifier.posts.isEmpty)
        #expect(center.register(token: token, paneID: PaneID()) == false)
    }

    // MARK: - Matrix row 6: session_id cross-check, observational only

    /// **Regression, 2026-09-06.** This assertion used to be the exact
    /// opposite ("...IsDropped"), on the strength of fact H, "a subagent
    /// shares the parent's session_id". Fact H is false from Claude Code
    /// 2.1.257 on: a worktree sub-session is spawned `--session-id <fresh>
    /// --fork-session --resume <the pane's transcript> --settings <the
    /// pane's settings file>`, so it fires hooks with THIS pane's token, a
    /// session id the pane has never seen, and a nil `agent_id`. Dropping
    /// those made the whole attention feature silently useless for the
    /// commonest real case - a file-writing task, which is what now gets
    /// delegated to a worktree by default. Verified by hand against the
    /// real 2.1.257 before this test was written: the hooks reached the
    /// listener and authenticated, and were then thrown away here.
    @Test func aMismatchedSessionIDWithNoAgentIDStillAppliesBecauseTheTokenIsTheKey() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let forkedSessionID = UUID()
        #expect(session.claudeSessionID != forkedSessionID) // setup

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", sessionID: forkedSessionID, promptID: "p1"))

        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.activePromptID == "p1")
    }

    /// The unfamiliar session id must not become a one-shot: a worktree
    /// sub-session fires MANY events, and every one of them has to apply,
    /// not just the first that taught the center about the id. Uses one
    /// prompt id across the turn, which is what a real sub-session sends -
    /// `PermissionRequest` deliberately does NOT adopt a DIFFERENT
    /// `prompt_id` over an already-active one (row 26's defence against a
    /// late event resurrecting a finished turn), so asserting on a second
    /// id here would be testing that rule, not this one.
    @Test func repeatedEventsFromTheSameUnfamiliarSessionAllApply() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let forkedSessionID = UUID()

        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", sessionID: forkedSessionID, promptID: "p1"))
        #expect(session.attentionSignal.activePromptID == "p1")
        #expect(session.attention != .needsYou) // setup: nothing raised yet

        center.route(token: token, event: HookEvent(hookEventName: "PreToolUse", sessionID: forkedSessionID, promptID: "p1"))
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", sessionID: forkedSessionID, promptID: "p1"))

        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.activePromptID == "p1")

        // ...and the turn still finishes normally, so a sub-session cannot
        // leave the pane permanently stuck at needs-you.
        center.route(token: token, event: HookEvent(hookEventName: "Stop", sessionID: forkedSessionID, promptID: "p1"))
        #expect(session.attentionSignal.activePromptID == nil)
    }

    // MARK: - Property S1.2: hooks never discharge

    /// **T-S1.2, property S1.2.** Hooks only ever RAISE attention (CLAUDE.md
    /// Rule 2's companion fact: Esc at a permission prompt fires no hook at
    /// all, so no hook can be a clearer). Driven through
    /// `AttentionCenter.route` with a registered token, the production
    /// path: raise needs-you, then deliver every event a real turn and its
    /// successor produce - `Stop`, `PostToolUse`, `SessionStart`, a
    /// non-raising `Notification`, a fresh `PreToolUse`/`UserPromptSubmit`,
    /// its own `Stop` - and assert `needsYouSince` survives every one of
    /// them, unchanged. Paired positives prove each event was genuinely
    /// applied (the turn closed, the prompt id was recorded as stopped, the
    /// next turn opened, the channel read `.live`), so this cannot pass
    /// because the setup silently did nothing.
    ///
    /// Falsifying edits: add `attentionSignal.discharged()` (or its
    /// `dischargeAttention(reason:)` wrapper) to `PaneSession.applyHookEvent`
    /// on `Stop`, or to `PaneAttentionSignal.applying(_:kind:at:)`'s `Stop`
    /// case - `needsYouSince` reads `nil` after the first `Stop` and
    /// `attention` reads `.idle`. The suite was 574/574 with exactly that
    /// mutation applied before this test existed; nothing else looks at
    /// `attention` across a `Stop`.
    @Test func noHookEventEverDischargesARaisedPane() throws {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)

        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"))
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup: the raise really happened
        let since = try #require(session.attentionSignal.needsYouSince)
        #expect(session.attentionSignal.activePromptID == "p1") // setup

        func route(_ event: HookEvent) {
            center.route(token: token, event: event)
        }
        func stillRaised(after label: String) {
            #expect(session.attention == .needsYou, "after \(label)")
            #expect(session.attentionSignal.needsYouSince == since, "after \(label)")
        }

        route(HookEvent(hookEventName: "PostToolUse", promptID: "p1"))
        #expect(session.attentionSignal.activePromptID == "p1") // positive: the turn is still open
        stillRaised(after: "PostToolUse")

        route(HookEvent(hookEventName: "Stop", promptID: "p1"))
        #expect(session.attentionSignal.activePromptID == nil) // positive: Stop closed the turn
        #expect(session.attentionSignal.stoppedPromptIDs.contains("p1")) // positive: and recorded p1
        stillRaised(after: "Stop")

        route(HookEvent(hookEventName: "SessionStart"))
        #expect(session.hookChannelState == .live) // positive: the event reached the channel
        stillRaised(after: "SessionStart")

        route(HookEvent(hookEventName: "Notification", notificationType: "agent_completed"))
        #expect(session.attentionSignal.activePromptID == nil) // positive: a non-raising Notification changed nothing
        stillRaised(after: "Notification/agent_completed")

        route(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p2"))
        #expect(session.attentionSignal.activePromptID == "p2") // positive: the next turn opened
        stillRaised(after: "UserPromptSubmit")

        route(HookEvent(hookEventName: "PreToolUse", promptID: "p2"))
        #expect(session.attentionSignal.activePromptID == "p2") // positive: p2 kept
        stillRaised(after: "PreToolUse")

        route(HookEvent(hookEventName: "Stop", promptID: "p2"))
        #expect(session.attentionSignal.activePromptID == nil) // positive: p2 closed
        #expect(session.attentionSignal.stoppedPromptIDs.contains("p2"))
        stillRaised(after: "second Stop")

        // And no hook wrote the ledger either - only a human clearer does.
        #expect(session.lastDischargeReason == nil)
    }

    /// Many distinct forked sessions under one token must all keep applying
    /// - the per-token set that deduplicates the log is bounded, and the
    /// bound must never turn into a drop once it is reached.
    @Test func manyDistinctUnfamiliarSessionsAllStillApplyPastTheLogDedupeBound() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)

        for i in 0..<64 {
            center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", sessionID: UUID(), promptID: "p\(i)"))
            #expect(session.attentionSignal.activePromptID == "p\(i)")
        }
    }

    /// The token remains the ONLY key: a retired token is still refused no
    /// matter how plausible its session id is. This is what the old
    /// fail-closed session check was imagined to be protecting, and it was
    /// already covered here without it.
    @Test func aRetiredTokenIsStillRefusedEvenWithThePanesOwnSessionID() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.retire(token: token)

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", sessionID: session.claudeSessionID, promptID: "p1"))

        #expect(session.attention != .needsYou)
        #expect(session.attentionSignal.activePromptID == nil)
    }

    /// Matrix row 8. The carve-out is "agent_id set", not "session_id
    /// happens to match", so a mismatched session_id WITH an agent_id must
    /// still apply. Kept as its own case even though the sibling test above
    /// now shows a mismatch applies with a NIL agent_id too: the two reach
    /// the same outcome by different routes, and this one would be the
    /// first to break if the carve-out were ever narrowed again.
    ///
    /// Its original justification cited fact H, "a subagent shares the
    /// parent's session_id". **That is false from Claude Code 2.1.257 on**
    /// and is no longer why this passes.
    @Test func aMismatchedSessionIDWithAnAgentIDStillApplies() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let wrongSessionID = UUID()

        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", sessionID: wrongSessionID, promptID: "p1", agentID: "subagent-1"))

        #expect(session.attentionSignal.activePromptID == "p1")
    }

    @Test func aNilSessionIDOnTheEventNeverBlocksApplication() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)

        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", sessionID: nil, promptID: "p1"))

        #expect(session.attentionSignal.activePromptID == "p1")
    }

    // MARK: - Matrix row 18: backstop notification when backgrounded

    @Test func aRaiseWhileTheAppIsInactiveAndThePaneIsNotSelectedPostsANotification() throws {
        let session = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: session, notifier: notifier)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = false

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(session.attention == .needsYou)
        #expect(notifier.posts.count == 1)
        let post = try #require(notifier.posts.first, "premise: exactly one notification was posted")
        #expect(post.paneID == session.id)
    }

    @Test func aRaiseWhileTheAppIsActiveDoesNotPostANotification() {
        let session = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: session, notifier: notifier)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = true

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(notifier.posts.isEmpty)
    }

    /// A SECOND raise while already raised must not post a SECOND
    /// notification - `notifier.post`'s identifier-replaces-identifier
    /// behaviour would make a duplicate call harmless in production, but
    /// `route(token:event:)` should still only post on the RAISING
    /// transition.
    ///
    /// The second event is `permission_prompt` since 2026-09-25: it was
    /// `idle_prompt`, which no longer raises (Background Agent Attention,
    /// N1), so the test would have stayed green without a second raise ever
    /// happening. Production edit that makes this fail: post on every
    /// raising event rather than only on the not-needs-you -> needs-you
    /// transition.
    @Test func aSecondRaiseWhileAlreadyRaisedDoesNotPostASecondNotification() {
        let session = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: session, notifier: notifier)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = false

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        center.route(token: token, event: HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "second raise"))
        #expect(session.attentionSignal.needsYouReason == "second raise") // setup: the second event really re-raised

        #expect(notifier.posts.count == 1)
    }

    /// **Disclosed plan deviation, not a bug**: matrix row 18 says the
    /// notification names "workstream + pane"; `PaneSession` carries no
    /// workstream name at all (only `workstreamID`), so `route(token:event:)`
    /// composes the body from `pane.displayName` alone today. Row 18 is
    /// recorded as OPEN, not implemented in this round - see
    /// `AttentionNotifying.post`'s and `AttentionCenter.route`'s own doc
    /// comments.
    ///
    /// **Corrected at the P3 review (F6): the original version of this test
    /// asserted EXACT equality on `post.body`**, which locked in today's
    /// deviation as a permanent requirement and would turn RED the moment
    /// row 18 is actually implemented (adding a workstream prefix) - a test
    /// guarding against the correct future change instead of against a
    /// regression. Weakened to `contains(...)`: it still catches the actual
    /// regression this test exists for (the pane name or the reason text
    /// silently dropped entirely) without also failing on a deliberate,
    /// correct addition of the workstream name later.
    ///
    /// The raising event is `permission_prompt` since 2026-09-25: it was
    /// `idle_prompt`, which no longer raises (Background Agent Attention,
    /// N1). Production edit that makes this fail: drop the pane name or the
    /// reason from the body.
    @Test func theBackstopNotificationBodyNamesThePaneAndTheReason() throws {
        let session = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: session, notifier: notifier)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = false

        center.route(token: token, event: HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "please respond"))

        #expect(notifier.posts.count == 1) // setup
        let post = try #require(notifier.posts.first, "premise: exactly one notification was posted")
        #expect(post.body.contains(session.displayName))
        #expect(post.body.contains("please respond"))
    }

    // MARK: - Matrix row 23: auto-discharge for an already-visited pane

    /// **Falsifiability property P4's core case.** If the pane the raise
    /// belongs to is ALREADY the selected pane while the app is active, the
    /// raise is discharged in the SAME beat rather than left lit until some
    /// future selection change that may never come (the user never left).
    /// **Regression, 2026-09-06.** This assertion used to be the opposite
    /// ("...IsImmediatelyDischarged"): a raise arriving while the pane was
    /// already selected and the app active was cleared on the spot, on the
    /// reasoning that the user must be looking at the prompt.
    ///
    /// That conflated "selected when the event arrived" with "visited", and
    /// it silently lost real blocks. `PaneAttentionSignal.discharged()`
    /// clears `needsYouSince`, and only a NEW raising event ever sets it
    /// again - so a raise cleared this way can never come back. Sitting on
    /// the pane through both the `PermissionRequest` and the ~6s
    /// `Notification` backstop (just reading the prompt is long enough) and
    /// then switching away left the pane genuinely blocked with a clear
    /// badge and nothing remaining to raise it, which is exactly the
    /// failure the app exists to prevent. Observed by hand on 2026-09-06.
    @Test func aRaiseOnTheAlreadySelectedActivePaneIsNotDischargedByRouting() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = true

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(session.attention == .needsYou)
    }

    /// The hole the change above closes, stated as a sequence rather than a
    /// single call: raise while the user is present, let the backstop raise
    /// again, then leave. The pane must still read `.needsYou`.
    @Test func aRaiseThatArrivesWhileThePaneIsWatchedSurvivesTheUserLeaving() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = true

        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        // The ~6s `Notification` backstop for the same still-unanswered prompt.
        center.route(token: token, event: HookEvent(hookEventName: "Notification", promptID: "p1", notificationType: "permission_prompt"))

        // The user now switches to a different pane without ever having
        // touched this one. Nothing here should have cleared the raise.
        #expect(session.attention == .needsYou)
    }

    /// The interaction-based clearer that replaces the proactive discharge:
    /// typing into the pane is real evidence of attending to it, and
    /// answering a permission prompt necessarily goes through this path.
    @Test func typingIntoAPaneDischargesItsAttention() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        center.isAppActive = true
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup

        session.sendFromKeyboard(ArraySlice("1".utf8))

        #expect(session.attention != .needsYou)
    }

    // MARK: - Matrix row 16: rate limiting

    @Test func burstUpToCapacityIsAllowedThenTheNextRequestIsDropped() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let now = Date()

        // Capacity 200: the first 200 calls at the SAME instant all
        // consume real bucket tokens; the 201st must be dropped (silently,
        // from the caller's point of view - no crash, no state written by
        // that specific call).
        for index in 0..<200 {
            center.route(token: token, event: HookEvent(hookEventName: "Stop", promptID: "p\(index)"), at: now)
        }
        #expect(session.attentionSignal.stoppedPromptIDs.contains("p199"))

        center.route(token: token, event: HookEvent(hookEventName: "Stop", promptID: "OVER_CAPACITY"), at: now)

        #expect(!session.attentionSignal.stoppedPromptIDs.contains("OVER_CAPACITY"))
    }

    /// The bucket REFILLS at 50/s - a request dropped at `now` must be
    /// accepted again once enough wall-clock time (simulated via `at:`) has
    /// passed for at least one token to regenerate.
    @Test func theBucketRefillsOverTime() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let start = Date()

        for index in 0..<200 {
            center.route(token: token, event: HookEvent(hookEventName: "Stop", promptID: "p\(index)"), at: start)
        }
        // Capacity exhausted at `start` - setup proof.
        center.route(token: token, event: HookEvent(hookEventName: "Stop", promptID: "dropped-at-start"), at: start)
        #expect(!session.attentionSignal.stoppedPromptIDs.contains("dropped-at-start"))

        // One full second later, at 50/s refill, at least one token is
        // available again.
        let later = start.addingTimeInterval(1)
        center.route(token: token, event: HookEvent(hookEventName: "Stop", promptID: "accepted-after-refill"), at: later)

        #expect(session.attentionSignal.stoppedPromptIDs.contains("accepted-after-refill"))
    }

    /// **P3 review, "minor" items:** `route(token:event:)` must look up the
    /// token BEFORE consulting the rate limiter, so an unknown/retired token
    /// never creates a `TokenBucket` entry `retire(token:)` can never
    /// reclaim. The bucket table itself is `private`, so this is proven
    /// indirectly: flood an UNREGISTERED token well past burst capacity
    /// (200) at a single fixed instant, THEN register that same token for a
    /// real pane and confirm its very first event still applies immediately.
    /// Falsifying edit: reorder `route(token:event:)` back to consulting
    /// `consumeRateLimitToken(for:at:)` before the `tokens[token]` guard -
    /// the flood would then drain a bucket keyed by this token BEFORE it was
    /// ever registered, and the assertion below would go red because the
    /// newly-registered token would start life already rate-limited by a
    /// bucket that (with no wall-clock time passing across a synchronous,
    /// same-instant flood) never gets the chance to refill.
    @Test func anUnregisteredTokenNeverConsumesRateLimitCapacityForItsFutureRegisteredSelf() {
        let session = makeRunningSession()
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        let now = Date()

        // Flood the token well past burst capacity BEFORE it is ever
        // registered.
        for index in 0..<250 {
            center.route(token: token, event: HookEvent(hookEventName: "PreToolUse", promptID: "flood-\(index)"), at: now)
        }
        #expect(session.attentionSignal.activePromptID == nil) // setup: none of the flood applied - the token was never registered

        _ = center.register(token: token, paneID: session.id)
        center.route(token: token, event: HookEvent(hookEventName: "PreToolUse", promptID: "p1"), at: now)

        #expect(session.attentionSignal.activePromptID == "p1")
    }
    // MARK: - Codex session-id discovery (rows AT8, AT10, AT11, RC5)

    /// Synthetic UUIDv7 IDs shaped like two independent Codex sessions.
    private static let codexSessionA = "019b76da-a800-7001-8222-000000000001"
    private static let codexSessionB = "019b76dc-0e01-7444-8555-000000000002"

    /// A running Codex pane with no session id yet, which is the state a
    /// FRESH Codex launch is genuinely in: `CLILaunchPlan` carries no id to
    /// persist (row LP3) because there is no `--session-id` to mint one
    /// with, so the pane spawns knowing nothing and the first hook is what
    /// tells it.
    /// `throws`, so its premises HALT rather than record. A pane that did
    /// not reach `.running` cannot exercise anything below it, and a
    /// recorded premise lets the test run on and report a cascade in which
    /// the real cause is the least prominent line. This is the same
    /// correction already applied to
    /// `PaneWorkspaceTests.onlyACodexPaneReportsThatNeedsYouIsUnavailable`.
    private func makeRunningCodexSession(folderPath: String? = nil) throws -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: folderPath ?? TestScratch.root.path)
        let session = PaneSession(
            identity: identity,
            port: fake,
            spawnPermitted: true,
            cli: .codex,
            locator: Self.succeedingLocator()
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "premise: the pane spawned; got \(session.state)")
        try #require(session.claudeSessionID == nil, "premise: a fresh Codex pane knows no id")
        return session
    }

    /// **Row AT8, and most of what Slice A claims rests on it.** A Codex
    /// pane cannot be given a session id at launch (F11: no `--session-id`,
    /// no session-name flag), so the `SessionStart` hook payload is the
    /// ONLY place the id ever appears. If this does not work, the pane
    /// runs, and then never resumes, forever, with nothing saying why.
    ///
    /// `source: "startup"` is the measured field that distinguishes a fresh
    /// launch from a resume, and it is carried on the fixture rather than
    /// omitted because it is the field discovery keys off.
    ///
    /// The persist-count assertion is not decoration: setting
    /// `claudeSessionID` locally without persisting produces a pane that
    /// resumes correctly this session and loses the conversation on the
    /// next relaunch, which is matrix row 20's "unresumable pane that looks
    /// perfectly healthy" arriving by a different route.
    ///
    /// Production edit that makes this fail: stop calling
    /// `noteDiscoveredSessionID` from `route`, or have it set
    /// `claudeSessionID` without calling `onSessionIDMinted`.
    @Test func aCodexSessionStartTeachesThePaneItsOwnSessionIDAndPersistsItExactlyOnce() throws {
        let session = try makeRunningCodexSession()
        var persisted: [UUID] = []
        session.onSessionIDMinted = { _, sessionID in persisted.append(sessionID) }
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let discovered = try #require(UUID(uuidString: Self.codexSessionA))

        center.route(token: token, event: HookEvent(
            hookEventName: "SessionStart",
            sessionID: discovered,
            cwd: "/Users/test/Projects/Example Workspace/terminal",
            transcriptPath: "/Users/test/.codex/sessions/2026/01/01/rollout-2026-01-01T00-00-00-\(Self.codexSessionA).jsonl",
            source: "startup"
        ))

        #expect(session.claudeSessionID == discovered)
        #expect(persisted == [discovered])
    }

    /// A running Codex pane launched to RESUME `stored` (the plan is
    /// `codex resume <stored>`), on `folderPath`. Premises halt.
    private func makeResumeLaunchedCodexSession(stored: UUID, folderPath: String) throws -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = PaneSession(
            identity: PaneIdentity(folderPath: folderPath),
            port: fake,
            spawnPermitted: true,
            claudeSessionID: stored,
            cli: .codex,
            locator: Self.succeedingLocator()
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "premise: the pane spawned; got \(session.state)")
        try #require(session.claudeSessionID == stored, "premise: the pane holds its launch id")
        let launch = try #require(fake.startedRequests.last, "premise: one spawn request")
        try #require(Array(launch.arguments.suffix(2)) == ["resume", stored.uuidString], "premise: the launch resumes the stored id")
        return session
    }

    /// **Row AT10, corrected 2026-12-21 (Codex New Thread Adoption row
    /// CA5r, safety property SP3).** F10 still holds for a resume KlassTerm
    /// launches: `codex resume A` keeps A. So when a resume-launched pane's
    /// FIRST routed hook is a main-session `SessionStart source:resume`
    /// naming B, Codex reported a conversation KlassTerm did not ask for,
    /// and the stored id must not be overwritten or persisted.
    ///
    /// **Why the events now carry a real `cwd`.** The previous version
    /// routed events with no `cwd`, which are never the main session, so it
    /// stayed green with every adoption rule deleted. Every event here
    /// carries the pane folder's canonical path, with a premise that the
    /// production main-session predicate accepts it.
    ///
    /// Paired positive (row CA12r): an identical pane whose first hook
    /// names its own stored id A (confirming the generation) then adopts the
    /// same `resume` B. Only the confirmation differs.
    ///
    /// Production edit that makes this fail: drop the
    /// `storedIDConfirmedThisGeneration` check from the `resume` branch of
    /// `CodexConversationAdoption.decide`, or set the flag without seeing
    /// the stored id; assign `claudeSessionID` unconditionally in
    /// `noteDiscoveredSessionID`. The control fails if `route` never calls
    /// `applyCodexConversationAdoption`.
    @Test func aDisagreeingSessionIDOnResumeIsIgnoredRatherThanWrittenOverTheStoredOne() throws {
        let stored = try #require(UUID(uuidString: Self.codexSessionA))
        let other = try #require(UUID(uuidString: Self.codexSessionB))
        let folder = TestScratch.root.path
        let cwd = try CanonicalPathGuard.canonical(folder)
        let resumeOther = HookEvent(hookEventName: "SessionStart", sessionID: other, cwd: cwd, source: "resume")
        try #require(
            MainSessionPredicate.isMainSession(resumeOther, paneFolder: folder, isContained: { candidate, ancestor in CanonicalPathGuard.contains(ancestor, candidate) }),
            "premise: the resume event is the main session, so only the adoption rule can refuse it"
        )

        let session = try makeResumeLaunchedCodexSession(stored: stored, folderPath: folder)
        var persisted: [UUID] = []
        session.onSessionIDMinted = { _, sessionID in persisted.append(sessionID) }
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)

        center.route(token: token, event: resumeOther)

        #expect(session.claudeSessionID == stored, "a disagreeing session id overwrote the stored one")
        #expect(persisted.isEmpty, "a disagreeing session id was persisted, repointing the pane at another conversation")

        let control = try makeResumeLaunchedCodexSession(stored: stored, folderPath: folder)
        var controlPersisted: [UUID] = []
        control.onSessionIDMinted = { _, sessionID in controlPersisted.append(sessionID) }
        let controlCenter = makeCenter(resolving: control)
        let controlToken = SpawnToken.mint()
        _ = controlCenter.register(token: controlToken, paneID: control.id)
        controlCenter.route(token: controlToken, event: HookEvent(hookEventName: "SessionStart", sessionID: stored, cwd: cwd, source: "resume"))
        try #require(control.claudeSessionID == stored && controlPersisted.isEmpty, "premise: the confirming hook changed nothing")
        controlCenter.route(token: controlToken, event: resumeOther)
        #expect(control.claudeSessionID == other, "control: a confirmed generation adopts the same resume")
        #expect(controlPersisted == [other], "control: the adopted id is persisted exactly once")
    }

    /// **Row RC5, and the shape is "never believe an id the store
    /// refused".** The real window between discovery and persist is one
    /// main-queue turn and cannot be produced by timing in a test, so the
    /// fixture makes the persist closure THROW instead, which is the same
    /// observable: the id did not reach the store.
    ///
    /// The pane must then NOT set `claudeSessionID` locally, so a later
    /// hook retries the persist rather than the pane believing an id that
    /// was written nowhere. Same discipline as
    /// `WorkstreamStore.updatePaneSessionID`'s `db.changesCount == 1`
    /// guard, which exists for exactly this reason one layer down.
    ///
    /// Production edit that makes this fail: set `claudeSessionID` before
    /// calling the closure, or swallow the throw and continue.
    @Test func anIDTheStoreRefusedIsNotBelievedLocallyAndIsRetriedOnTheNextHook() throws {
        struct PersistFailure: Error {}
        let session = try makeRunningCodexSession()
        var shouldThrow = true
        var persisted: [UUID] = []
        session.onSessionIDMinted = { _, sessionID in
            if shouldThrow { throw PersistFailure() }
            persisted.append(sessionID)
        }
        let center = makeCenter(resolving: session)
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        let discovered = try #require(UUID(uuidString: Self.codexSessionA))

        center.route(token: token, event: HookEvent(hookEventName: "SessionStart", sessionID: discovered, source: "startup"))

        #expect(session.claudeSessionID == nil, "the pane believes an id the store refused; a relaunch will not find it")
        #expect(persisted.isEmpty, "premise: the closure really did refuse")

        // The retry half, which is why this matters rather than merely
        // being tidy: the very next hook carrying the id must try again.
        // Without it the pane is unresumable for the rest of its life even
        // though the store recovered.
        shouldThrow = false
        center.route(token: token, event: HookEvent(hookEventName: "UserPromptSubmit", sessionID: discovered, promptID: "019b76da-a801-7111-8333-000000000003"))

        #expect(persisted == [discovered], "a refused persist was never retried")
        #expect(session.claudeSessionID == discovered)
    }

    /// **Row AT11.** Two Codex panes on the SAME folder both spawn fresh
    /// and both fire `SessionStart`. Attribution is by token, so each id
    /// lands on its own pane and the `cwd` ambiguity that would break a
    /// path-based join never arises.
    ///
    /// **The folder path contains a space, deliberately**, and it is this
    /// worktree's real path. A path-based join implemented by string
    /// splitting would pass with a space-free path and fail here, which is
    /// the only way this fixture can tell the two joins apart.
    ///
    /// Production edit that makes this fail: resolve the pane by `cwd`
    /// rather than by token anywhere on the route path.
    @Test func twoCodexPanesOnOneFolderEachLearnTheirOwnSessionID() throws {
        // A REAL directory, created here. The previous version of this
        // fixture used this worktree's own absolute path, which exists on
        // the machine the test was written on and nowhere else - so on the
        // build host `CLILaunchPreflight` correctly refused a working
        // directory that does not exist, the spawn never happened, and
        // **this test never once exercised its own claim**. It was red
        // throughout on the stub sentinel, which concealed nothing but
        // hid the fixture defect behind a louder failure.
        //
        // The space is still here, and is still the point: a path-based
        // join implemented by string splitting passes with a space-free
        // path and fails with this one, which is the only way this fixture
        // can tell a token join from a cwd join apart.
        let sharedFolder = TestScratch.root
            .appendingPathComponent("klassterm at11 shared folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sharedFolder) }
        try #require(sharedFolder.path.contains(" "), "premise: the shared folder path really does contain a space")

        let first = try makeRunningCodexSession(folderPath: sharedFolder.path)
        let second = try makeRunningCodexSession(folderPath: sharedFolder.path)
        try #require(first.id != second.id, "premise: two distinct panes")
        try #require(first.identity.folderPath == second.identity.folderPath, "premise: they really are on the same folder")

        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { id in
            if id == first.id { return first }
            if id == second.id { return second }
            return nil
        }
        let firstToken = SpawnToken.mint()
        let secondToken = SpawnToken.mint()
        _ = center.register(token: firstToken, paneID: first.id)
        _ = center.register(token: secondToken, paneID: second.id)
        let idA = try #require(UUID(uuidString: Self.codexSessionA))
        let idB = try #require(UUID(uuidString: Self.codexSessionB))

        center.route(token: firstToken, event: HookEvent(hookEventName: "SessionStart", sessionID: idA, cwd: sharedFolder.path, source: "startup"))
        center.route(token: secondToken, event: HookEvent(hookEventName: "SessionStart", sessionID: idB, cwd: sharedFolder.path, source: "startup"))

        #expect(first.claudeSessionID == idA)
        #expect(second.claudeSessionID == idB)
        // Paired negative: the two panes did not both end up with the same
        // id, which is what a cwd-based join would produce and which the
        // two positives above would not catch if both had landed on `idB`.
        //
        // Guarded on both being NON-NIL first, because `nil` and an id are
        // also "distinct": a version of this test where one pane silently
        // failed to start would pass a bare inequality trivially. That is
        // exactly the failure the fixture above had.
        #expect(first.claudeSessionID != nil && second.claudeSessionID != nil, "a pane learned no id at all, which makes the inequality below vacuous")
        #expect(first.claudeSessionID != second.claudeSessionID)
    }
}
