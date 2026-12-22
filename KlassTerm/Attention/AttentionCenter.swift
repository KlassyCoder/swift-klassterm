import Foundation
import os

/// The single routing hub between `HookListener` and every live
/// `PaneSession` - "one lookup, one guard, one place" (plan section 1.1).
/// Owns the token->pane registry, the per-token rate limiter, and the
/// app-active/selection bookkeeping needed to auto-discharge a raise that
/// happens while the user is already looking at the pane it belongs to.
///
/// `@MainActor`, `@Observable`: `listenerState` is what `ConsoleRootView`'s
/// banner and `PaneCommands`'s "Retry Attention Listener" item bind to.
@MainActor
@Observable
final class AttentionCenter {
    private let listener: HookListener

    /// Owned here (not `private`) so `ConsoleRootView` can bind to
    /// `notifier.authorizationDenied` directly - `notifier` is `any
    /// AttentionNotifying`, but Observation still tracks access correctly
    /// through the existential, since the concrete `UserNotificationAttentionNotifier`'s
    /// own generated accessor (the thing that actually calls the
    /// Observation registrar) is what runs underneath the protocol dispatch
    /// regardless of how many layers of indirection the read went through.
    let notifier: any AttentionNotifying

    private(set) var listenerState: HookListener.State = .idle

    /// Convenience projection of `listenerState` for `registryBanners`-style
    /// callers that only care about the failure text, not the whole enum -
    /// `nil` on every state but `.failed`.
    var lastListenerFailure: String? {
        if case .failed(let reason) = listenerState {
            return reason
        }
        return nil
    }

    /// `PaneWorkspace` wires this to a `panes.first(where: { $0.id == id })`
    /// lookup. `Optional` (not a required initializer parameter) so
    /// `AttentionCenterTests` can construct a bare `AttentionCenter` and
    /// wire only the pane(s) a given test actually needs.
    var resolvePane: ((PaneID) -> PaneSession?)?

    /// Pane Actions slice 5, row N4: `PaneWorkspace` wires this to trigger a
    /// title refresh on `SessionStart`/`Stop` only - called at the very end
    /// of `route(token:event:at:)`, after the event has actually been
    /// applied, for every event that reached a resolved pane (whatever the
    /// rate limiter, the token guard, or `applyConversationAdoption`'s own
    /// gates decided). `Optional`, matching `resolvePane`'s own shape, so a
    /// bare `AttentionCenter` built by a test that does not care about
    /// titles need not wire it.
    var onEventRouted: ((PaneID, HookEvent) -> Void)?

    /// Slice F: receives a status-line body whose token resolved to a live
    /// `.claude` pane (SP-F7), with the time it was routed. `PaneWorkspace`
    /// wires it to `UsageMonitor.ingestClaudeStatusLine`.
    /// Amendment 7 finding 1: the third argument is the reporting pane's
    /// `claudeConfigDir` (`nil` is the default dir), which keys the reading.
    /// The fourth is the posting spawn token, the source `UsageMonitor`
    /// attributes the post to when it orders observations.
    var onStatusLine: ((Data, Date, String?, SpawnToken) -> Void)?

    /// Inter-Session Messaging: forwarded to the listener's `onMCPRequest`.
    /// `PaneWorkspace` wires it to the MCP tool router.
    var onMCPRequest: ((SpawnToken, Data) -> MCPHTTPResponse)?

    /// Inter-Session Messaging: forwarded to the listener's
    /// `onDeliveryRequest`. `nil` in Slice A - Slice B's `DeliveryResponder`
    /// wires this.
    var onDeliveryRequest: ((SpawnToken, HookEvent, Data, Date) -> DeliveryAnswer)?

    /// Inter-Session Messaging: forwarded from the listener's
    /// `onResponseSendFailed` (row D14; Amendment 2 renames it and adds
    /// `/mcp`). `PaneWorkspace` wires it to
    /// `MessageCenter.noteResponseSendFailed`.
    var onResponseSendFailed: (([PeerMessageID]) -> Void)?

    /// Inter-Session Messaging, SP-6 testability seam: the ONE clock this
    /// app's `/deliver` response-time budget is measured against. Real
    /// `Date()` in production (never overridden outside a test) - forwarded
    /// to `HookListener.now` in `init` below, so a test that sets THIS
    /// property (never the listener's own `now` directly) controls both
    /// the connection's `acceptedAt` stamp and `PaneWorkspace`'s own
    /// build-time read (its `onDeliveryRequest` wiring calls
    /// `attention.now()` for `deliveryResponse`'s `at:` argument) from one
    /// shared, controllable source rather than two independently-drifting
    /// real clocks. Changes only what `Date()` means under test - never the
    /// 1.0 s budget itself, or the span it measures.
    /// Also supplies native Codex peer queue predispatch checks so tests can
    /// distinguish a pending draft from the keystroke quiet interval.
    var now: () -> Date = { Date() }

    /// Pushed by `PaneWorkspace`'s `didBecomeActive`/`willResignActive`
    /// observers. `true` by default so a test/construction site that never
    /// touches this behaves like an ordinary foregrounded app (never
    /// spuriously posts a system notification just because nobody wired
    /// this yet).
    var isAppActive = true

    /// P5.3 (rows F3'/W12, property S3.6): "at least one window is OPEN",
    /// injected by `PaneWorkspace.init` as a read of
    /// `WindowRegistry.anyAttentionSurfaceExists`. Defaults to `{ true }`
    /// for the same reason `isAppActive` defaults to `true`: a construction
    /// site that never wires this behaves like an ordinary app WITH a
    /// window, so no existing `AttentionCenterTests` case starts posting a
    /// notification it did not before. `route` widens its notification
    /// gate from `!isAppActive` to `!isAppActive || !anyAttentionSurfaceExists()`.
    var anyAttentionSurfaceExists: () -> Bool = { true }

    private var tokens: [SpawnToken: PaneID] = [:]
    private var buckets: [SpawnToken: TokenBucket] = [:]

    /// Session ids already seen under a given token, used ONLY to log an
    /// unfamiliar one once rather than once per event. Never a gate: see
    /// `route(token:event:at:)`'s session cross-check for why an unfamiliar
    /// session id is applied rather than dropped. Bounded because a single
    /// pane can legitimately fork many sessions over its lifetime and this
    /// set would otherwise grow without limit; past the cap the events still
    /// apply, they just stop being deduplicated for logging.
    private var observedSessionIDs: [SpawnToken: Set<UUID>] = [:]
    private static let maxObservedSessionIDsPerToken = 32

    /// Matrix row 16's "one aggregated `.error` per second, never one log
    /// per event" - a dropped-over-the-limit request increments this rather
    /// than logging immediately; `flushRateLimitLogIfDue(at:)` is what
    /// actually emits the aggregated line, checked on every `route(...)`
    /// call (cheap: a date comparison) rather than on a separate `Timer`.
    private var rateLimitDropsSinceLastLog = 0
    private var rateLimitLastLoggedAt: Date?

    private static let tokenBucketCapacity: Double = 200
    private static let tokenBucketRefillPerSecond: Double = 50

    private final class TokenBucket {
        var availableTokens: Double
        var lastRefillAt: Date
        init(availableTokens: Double, at now: Date) {
            self.availableTokens = availableTokens
            self.lastRefillAt = now
        }
    }

    /// `listener`/`notifier` are `Optional` with `nil` defaults, built in
    /// the initializer BODY - the same isolation-trap avoidance every other
    /// injectable dependency in this codebase uses (`PaneSession.locator`,
    /// `PaneWorkspace`'s several closures): a default ARGUMENT expression
    /// constructing `HookListener()`/`UserNotificationAttentionNotifier()`
    /// is type-checked outside this initializer's own MainActor isolation.
    init(listener: HookListener? = nil, notifier: (any AttentionNotifying)? = nil) {
        let resolvedListener = listener ?? HookListener()
        self.listener = resolvedListener
        self.notifier = notifier ?? UserNotificationAttentionNotifier()

        resolvedListener.onRequest = { [weak self] token, event in
            self?.route(token: token, event: event)
        }
        resolvedListener.onStateChange = { [weak self] newState in
            self?.listenerState = newState
        }
        resolvedListener.isTokenAuthorized = { [weak self] token in
            self?.tokens[token] != nil
        }
        resolvedListener.onStatusLine = { [weak self] token, body in
            self?.routeStatusLine(token: token, body: body)
        }
        // Inter-Session Messaging: forwarded straight through - `nil` (never
        // wired) falls back to `404`, matching the listener's own
        // not-implemented-yet stub, rather than crashing on a force-unwrap.
        resolvedListener.onMCPRequest = { [weak self] token, body in
            self?.onMCPRequest?(token, body) ?? MCPHTTPResponse(status: 404, body: nil)
        }
        resolvedListener.onDeliveryRequest = { [weak self] token, event, body, acceptedAt in
            self?.onDeliveryRequest?(token, event, body, acceptedAt) ?? DeliveryAnswer(body: nil, offered: [])
        }
        // Row D14: the listener already calls this when a `/deliver`
        // response's send completion reports an error; forward it out to
        // whatever `PaneWorkspace` wires (`MessageCenter.noteResponseSendFailed`).
        resolvedListener.onResponseSendFailed = { [weak self] ids in
            self?.onResponseSendFailed?(ids)
        }
        // SP-6 testability seam: the listener stamps `acceptedAt` from
        // THIS clock, not its own default - so overriding `self.now` here
        // (never `resolvedListener.now` directly) is the one place a test
        // needs to reach to control both ends of the response-time budget.
        resolvedListener.now = { [weak self] in self?.now() ?? Date() }
    }

    func start() {
        listener.start()
    }

    /// `PaneWorkspace.terminateAllForApplicationQuit()`'s final step -
    /// stopping the listener LAST (after every pane's own quit phases),
    /// matrix row 31: an in-flight curl is in the CHILD's process group and
    /// dies with the rest of that pane's tree during quit phase 1; this
    /// only tears down the listener side of the socket, and does so only
    /// once nothing can possibly still be trying to reach it.
    func stop() {
        listener.stop()
    }

    /// Matrix row 2's clearer, and `PaneCommands`'s "Retry Attention
    /// Listener" item's action - always safe to call regardless of the
    /// listener's current state (`HookListener.start()`'s own guard makes a
    /// call while already `.starting`/`.ready` a no-op).
    func retryListener() {
        listener.retry()
    }

    // MARK: - Token registry (property P2)

    /// `false` if `token` is already registered to ANY pane - property P2's
    /// "register twice with one token -> false" falsification. `SpawnToken`
    /// is minted per spawn (never reused across panes or across a single
    /// pane's own restarts), so a `false` return here in production would
    /// mean a `SecRandomCopyBytes` collision - astronomically unlikely, but
    /// refusing rather than silently overwriting the existing mapping is
    /// the correct response either way: overwriting would let one pane's
    /// hooks start being attributed to a different pane's `PaneSession`.
    @discardableResult
    func register(token: SpawnToken, paneID: PaneID) -> Bool {
        guard tokens[token] == nil else {
            Log.attention.error("AttentionCenter: register(token:paneID:) called for an already-registered token (pane \(paneID.rawValue.uuidString, privacy: .public)); refusing")
            return false
        }
        tokens[token] = paneID
        return true
    }

    /// Matrix row 4's enforcement point, called from `PaneSession.markClosed()`
    /// and from `attemptSpawn()` when superseding a previous attempt's
    /// token. Idempotent - retiring an already-unknown token is a silent
    /// no-op, matching every other "already gone" cleanup path in this
    /// codebase (`PaneWorkspace.closingBackstopFired(id:)` is the
    /// precedent).
    func retire(token: SpawnToken) {
        tokens.removeValue(forKey: token)
        buckets.removeValue(forKey: token)
        observedSessionIDs.removeValue(forKey: token)
    }

    /// Logs an unfamiliar `session_id` once per token rather than once per
    /// event. Deliberately returns nothing and can never refuse: it exists
    /// to make an upstream change visible in the log, not to gate routing.
    ///
    /// **Callers only reach this for the Claude Code worktree-sub-session
    /// case** (`route`'s call site requires `pane.cli == .claude`, an
    /// already-known `pane.claudeSessionID` to disagree with, AND
    /// `agent_id == nil`) - never for a Codex pane's first `SessionStart`,
    /// which has no stored id yet to disagree with; never for Codex's own
    /// genuine disagreement, which is a real fault reported elsewhere
    /// (`PaneSession.noteDiscoveredSessionID`'s `.error` log for `.codex`),
    /// not this tolerated one; and deliberately never for a Claude
    /// sub-agent's disagreement either (matrix row 8, `agent_id` SET) -
    /// that shape is equally expected but is a DIFFERENT upstream behaviour
    /// from the worktree-sub-session one this method exists to track, and
    /// is quieted separately, inside `noteDiscoveredSessionID` itself
    /// rather than by widening this method's own gate (see that call
    /// site's comment). Corrected 2026-09-19: this method's own text
    /// asserts exactly that scope now, rather than firing indiscriminately
    /// for any CLI whenever `session_id` happened to disagree.
    private func noteUnfamiliarSessionID(_ sessionID: UUID, for token: SpawnToken, paneID: PaneID) {
        var seen = observedSessionIDs[token] ?? []
        guard !seen.contains(sessionID) else { return }
        if seen.count < Self.maxObservedSessionIDsPerToken {
            seen.insert(sessionID)
            observedSessionIDs[token] = seen
        }
        Log.attention.notice("AttentionCenter: applying an event whose session_id is not the pane's own claudeSessionID and carries no agent_id (pane \(paneID.rawValue.uuidString, privacy: .public)); expected for a Claude Code worktree sub-session, which forks a new session id while keeping this pane's --settings")
    }

    // MARK: - Routing (the enforcement point for matrix rows 4-8, 13, 16, 18)

    /// The one place a hook event turns into a `PaneSession` mutation.
    /// `at now: Date` is a parameter (not read internally via `Date()`)
    /// purely so `AttentionCenterTests` can drive the rate limiter
    /// deterministically - unlike `PaneAttentionSignal.applying(_:kind:at:)`,
    /// which is genuinely pure, this method has real side effects
    /// (`PaneSession` mutation, `notifier.post`), so `at:` here is a
    /// convenience for the ONE piece of this method that is otherwise
    /// clock-dependent, not a claim that the whole method is pure.
    func route(token: SpawnToken, event: HookEvent, at now: Date = Date()) {
        // Property P2: an unknown or already-retired token resolves to no
        // pane id at all - dropped, logged `.error` (matrix row 6 uses the
        // same log level for its own drop; both are "this should not
        // normally happen" cases, unlike row 12's forward-compatible
        // `.notice`). `HookListener.isTokenAuthorized` already gates most
        // of these before this method is ever called in production, but
        // `AttentionCenterTests` calls `route(token:event:)` directly, and
        // a real race (retire landing between the listener's check and this
        // call) is not actually possible - both run synchronously on the
        // same main-queue turn - but defence in depth here costs nothing.
        //
        // **Deliberately BEFORE the rate limiter** (P3 review, "minor"
        // items): `consumeRateLimitToken(for:at:)` lazily creates a
        // `TokenBucket` for whatever token it is handed, and `retire(token:)`
        // only ever removes a bucket for a token it knows about. Consulting
        // the limiter first would mint a bucket entry for every unknown/
        // retired token a stray or malicious POST ever names - entries
        // `retire(token:)` can never reclaim, since it has no way to know
        // that token ever existed. Looking the token up FIRST means an
        // unregistered token never gets a bucket at all.
        guard let paneID = tokens[token] else {
            Log.attention.error("AttentionCenter: route(token:event:) called for an unknown or retired token; dropping")
            return
        }

        guard consumeRateLimitToken(for: token, at: now) else {
            rateLimitDropsSinceLastLog += 1
            flushRateLimitLogIfDue(at: now)
            return
        }

        // Matrix row 5: a hook for a pane id that no longer resolves (the
        // pane closed and was released between the token's registration and
        // this event's arrival - `retire(token:)` should have already
        // caught the ordinary case, but `resolvePane` returning `nil` is
        // the actual, defended-in-depth guard).
        guard let pane = resolvePane?(paneID) else {
            Log.attention.error("AttentionCenter: route(token:event:) resolved no live pane for a registered token; dropping")
            return
        }

        // Pane Actions slice 5 (Amendment 1, section 3.2): adoption runs
        // after the token and pane guards and before the unfamiliar-id
        // notice.
        let isMainSession = MainSessionPredicate.isMainSession(
            event,
            paneFolder: pane.identity.folderPath,
            isContained: { candidate, ancestor in CanonicalPathGuard.contains(ancestor, candidate) }
        )
        pane.applyConversationAdoption(for: event, isMainSession: isMainSession)
        // Codex New Thread Adoption: the Codex counterpart, `.codex`-gated
        // inside, placed before the notice and `noteDiscoveredSessionID`
        // below so an adopted id is already the stored one when they run.
        pane.applyCodexConversationAdoption(for: event, isMainSession: isMainSession)

        // Matrix row 6: attribution is by TOKEN, always - this is a
        // CORROBORATING cross-check, not a second key, and as of 2026-09-06
        // it no longer GATES anything. It used to fail closed on a
        // `session_id` disagreeing with the pane's own `claudeSessionID`
        // with no `agent_id`, on the strength of fact H ("a subagent shares
        // the parent's session_id"). **Fact H is false from Claude Code
        // 2.1.257 on**, and the old behaviour made this feature silently
        // useless for the commonest real case:
        //
        // 2.1.257 delegates work into a WORKTREE sub-session, spawned as
        // `--session-id <freshly minted> --fork-session --resume <the pane's
        // own transcript> --settings <the pane's own settings file>`. It
        // therefore fires hooks carrying THIS pane's token (correct - the
        // settings file is passed explicitly) but a session id the pane has
        // never heard of, and `agent_id` is nil. Every permission prompt
        // raised inside such a sub-session was dropped here, which is most
        // of them, since worktree delegation is what a file-writing task
        // now does by default. Measured directly on 2026-09-06 against
        // 2.1.257; see CLAUDE.md's "Attention and hooks (P3)".
        //
        // The token is what authenticates and attributes - it is minted per
        // spawn, retired on restart, and NOT inherited by a nested `claude`
        // - so a superseded generation is already caught by the token guard
        // above, which is the threat this check was imagined to cover. An
        // unfamiliar session id is now applied and logged once at `.notice`
        // (row 12's forward-compatible level, not row 6's `.error`), because
        // an unrecognised-but-token-valid event is an upstream change to
        // learn about, not a fault.
        // Gated on `pane.cli == .claude` and on an EXISTING stored id, not
        // merely `sessionID != pane.claudeSessionID` as this used to read.
        // Two corrections, both 2026-09-19:
        //
        // 1. Without a stored id there is nothing to disagree with - true of
        //    a Codex pane's very first `SessionStart` (F11: no
        //    `--session-id`, so `pane.claudeSessionID` starts `nil` and the
        //    first hook is what teaches it). The old, ungated form read that
        //    as "unfamiliar" and logged a `.notice` claiming it was
        //    "expected for a Claude Code worktree sub-session" - false of an
        //    ordinary Codex startup, which is not a worktree sub-session at
        //    all and involves no Claude Code.
        // 2. Gated on `.claude` because the tolerated case this describes -
        //    a worktree sub-session forking a fresh id while keeping this
        //    pane's `--settings` - is specific to that CLI. A Codex pane
        //    genuinely resuming a different conversation (row AT10) is a
        //    real fault, not this one, and is reported honestly below by
        //    `noteDiscoveredSessionID`'s own `.error` log. (Corrected
        //    2026-12-21: a Codex TUI that switches conversations in process
        //    is adopted by `applyCodexConversationAdoption` above; only a
        //    disagreement that rule refused still reaches that `.error`.)
        //
        // **This gate's `event.agentID == nil` stays exactly as narrow as it
        // has always been - deliberately NOT widened to also swallow the
        // OTHER expected Claude disagreement shape (matrix row 8: a
        // sub-agent's own turn, `agent_id` SET, per
        // `AttentionCenterTests.aMismatchedSessionIDWithAnAgentIDStillApplies`'s
        // own words, "the carve-out is 'agent_id set'... a mismatched
        // session_id WITH an agent_id must still apply"). That case is real,
        // expected, and tested, but it is not THIS notice's subject - this
        // one exists specifically to make the worktree-sub-session upstream
        // behaviour visible once per token, and widening its gate would
        // start crediting a sub-agent turn as if it were that. The sub-agent
        // shape needs its own quieting, done below, at the log statement it
        // actually belongs to rather than reconstructed here a second time.**
        if pane.cli == .claude,
           let sessionID = event.sessionID,
           let existingSessionID = pane.claudeSessionID,
           sessionID != existingSessionID,
           event.agentID == nil {
            noteUnfamiliarSessionID(sessionID, for: token, paneID: paneID)
        }

        // Corrected 2026-12-21: a Codex disagreement is a fault only when
        // `applyCodexConversationAdoption` above refused to adopt it.
        // Rows AT8/AT10, and BEFORE `applyHookEvent` deliberately: a Codex
        // pane's session id arrives on the same payload as the event that
        // carries it, and the id has to be recorded before any state the
        // event produces is derived from a pane that does not yet know
        // what conversation it is in. Unconditional, deliberately, even
        // though a Claude pane can genuinely disagree here in TWO known
        // shapes (the worktree sub-session just above, `agent_id` nil, and a
        // sub-agent's own turn, `agent_id` set, matrix row 8) - **both are
        // expected, neither is this method's business to filter, and
        // `noteDiscoveredSessionID` itself now knows not to log either of
        // them as a fault** (see that method's own doc comment, corrected
        // 2026-09-19 alongside this one, after review found the FIRST
        // attempt at this fix only quieted the `agent_id`-nil shape and left
        // the sub-agent shape logging `.error` per event, unbounded, which
        // was the same defect this fix exists to remove, still live on the
        // other half of its own class). Gating the call itself on CLI here
        // would only reconstruct, a second time, a distinction that belongs
        // to the log statement inside `noteDiscoveredSessionID`, not to this
        // call site - hence no local boolean here, unlike the first attempt.
        if let sessionID = event.sessionID {
            pane.noteDiscoveredSessionID(sessionID)
        }

        let wasNeedsYou = pane.attention == .needsYou
        pane.applyHookEvent(event)

        // **No proactive discharge here (corrected 2026-09-06).** This used
        // to clear a raise that arrived while the pane was already selected
        // and the app active, reasoning that the user must be looking at the
        // prompt. That conflated "selected when the event arrived" with
        // "visited", and lost real blocks: a raise discharged this way can
        // NEVER come back, because `PaneAttentionSignal.discharged()` clears
        // `needsYouSince` and only a new raising event sets it again. Stay on
        // the pane through both the `PermissionRequest` and the ~6s
        // `Notification` backstop - reading the prompt is enough - then
        // switch away, and the pane is blocked with a clear badge and
        // nothing left to raise it. That is precisely the failure this app
        // exists to prevent.
        //
        // Discharging is now only ever done by a real visit or interaction:
        // `PaneWorkspace.setSelectedPaneID` (selecting the pane), its
        // `didBecomeActive` observer (returning to an already-selected
        // pane), and `PaneSession.sendFromKeyboard` (typing into it, which covers
        // the "I am looking right at it" case the proactive discharge was
        // trying to serve, without having to guess).
        if !wasNeedsYou, pane.attention == .needsYou, !isAppActive || !anyAttentionSurfaceExists() {
            // Matrix row 18: only on the RAISING transition, never on every
            // subsequent hook while already raised - `notifier.post`'s
            // identifier-replaces-identifier behaviour would make a repeat
            // call harmless, but this avoids the redundant system call.
            //
            // **Disclosed plan deviation (P3 review F6), recorded as open,
            // not implemented in this round:** row 18's own wording is
            // "naming workstream + pane." `PaneSession` carries no
            // workstream NAME, only `workstreamID` (`PaneWorkspace` owns the
            // `WorkstreamRecord` lookup), so the body below names only the
            // pane. `title` stays the literal "KlassTerm" - Notification
            // Center already shows the app name there regardless, so it
            // carries no information today and is exactly where the
            // workstream name would go once this is implemented. See
            // `AttentionCenterTests.theBackstopNotificationBodyNamesThePaneAndTheReason`
            // for the test that locks in today's actual (not yet
            // row-18-complete) behaviour.
            notifier.post(
                paneID: paneID,
                title: "KlassTerm",
                body: "\(pane.displayName): \(pane.attentionSignal.needsYouReason ?? "Claude needs your attention")"
            )
        }

        onEventRouted?(paneID, event)
    }

    // MARK: - Slice F: status-line routing (SP-F7)

    /// Attributes a `POST /statusline` body: forwarded to `onStatusLine`
    /// only when `token` is registered AND resolves to a live pane whose
    /// `cli` is `.claude` (SP-F7). Shares `/hook`'s own per-token rate-limit
    /// bucket (Amendment 6 item 4) - a status-line POST is the same token,
    /// the same pane, and the same abuse surface, so it draws from the same
    /// bucket rather than getting a second allowance for nothing.
    ///
    /// Deliberately in the same order as `route(token:event:at:)`: the token
    /// lookup runs BEFORE the rate limiter, so an unknown/retired token never
    /// mints a bucket entry `retire(token:)` could never reclaim.
    func routeStatusLine(token: SpawnToken, body: Data, at now: Date = Date()) {
        guard let paneID = tokens[token] else { return }
        guard consumeRateLimitToken(for: token, at: now) else { return }
        guard let pane = resolvePane?(paneID), pane.cli == .claude else { return }
        // Amendment 7 finding 1: the reporting pane's own resolved
        // `CLAUDE_CONFIG_DIR` (`nil` for the default dir) keys the reading.
        // The posting token attributes the post to one Claude process.
        onStatusLine?(body, now, pane.claudeConfigDir, token)
    }

    // MARK: - Inter-Session Messaging

    /// The live pane `token` authenticates, in `route`'s own order: token
    /// lookup, then the shared per-token rate bucket, then `resolvePane`.
    /// `nil` for an unknown or retired token, a drained bucket, or a
    /// registered token whose pane no longer resolves. The only source of
    /// an MCP caller's identity (SP-1).
    func authorizedLivePane(token: SpawnToken, at now: Date = Date()) -> PaneSession? {
        guard let paneID = tokens[token] else { return nil }
        guard consumeRateLimitToken(for: token, at: now) else { return nil }
        return resolvePane?(paneID)
    }

    // MARK: - Rate limiting (matrix row 16)

    /// Token-bucket, per `SpawnToken`: burst 200, refilling at 50/s.
    private func consumeRateLimitToken(for token: SpawnToken, at now: Date) -> Bool {
        let bucket = buckets[token] ?? TokenBucket(availableTokens: Self.tokenBucketCapacity, at: now)
        let elapsed = now.timeIntervalSince(bucket.lastRefillAt)
        if elapsed > 0 {
            bucket.availableTokens = min(Self.tokenBucketCapacity, bucket.availableTokens + elapsed * Self.tokenBucketRefillPerSecond)
            bucket.lastRefillAt = now
        }
        buckets[token] = bucket
        guard bucket.availableTokens >= 1 else { return false }
        bucket.availableTokens -= 1
        return true
    }

    private func flushRateLimitLogIfDue(at now: Date) {
        if let lastLoggedAt = rateLimitLastLoggedAt, now.timeIntervalSince(lastLoggedAt) < 1 {
            return
        }
        Log.attention.error("AttentionCenter: rate limit dropped \(self.rateLimitDropsSinceLastLog, privacy: .public) hook event(s) in the last second")
        rateLimitDropsSinceLastLog = 0
        rateLimitLastLoggedAt = now
    }
}
