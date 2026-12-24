import AppKit
import Foundation
import Observation
import os
import Darwin
import SwiftTerm

/// P5.1: which human action cleared a pane's needs-you. Recorded by
/// `PaneSession.dischargeAttention(reason:)` into `lastDischargeReason`
/// ONLY when the discharge actually cleared a raise. Exhaustive, no
/// `default:` at any switch site. Four cases, not five: there is
/// deliberately no `.paneExited` - `attention == .exited` is derived from
/// `PaneSessionState` alone and the exit path never runs `discharged()`
/// (see `PaneSessionLifecycleTests
/// .attentionReadsExitedEvenWithNeedsYouStillRaisedWhenTheChildDiesWithNoStop`,
/// which forbids the only edit that would give such a case a caller).
nonisolated enum DischargeReason: Equatable, Sendable {
    case selected
    case appBecameActive
    case keystroke
    /// No caller until P5.3's D3.
    case windowBecameKey
}

/// Owns one pane's PTY-hosted child process and the `TerminalView` its
/// buffer lives in - Rule 1: "the session owns the process; the view only
/// attaches." The view hierarchy (`PaneContainerView`) only ever adds or
/// removes `terminalView` as a subview; it never signals the process or
/// touches `state`.
///
/// `@MainActor final class`, not a Swift `actor` (Rule 1's wording was
/// corrected 2026-08-30, see the P1 design note): `TerminalView` is an
/// `NSView`, main-actor isolated by construction, and SwiftTerm's `Terminal`
/// buffer is created by and lives inside the `TerminalView` it belongs to -
/// nothing in the library attaches an existing `Terminal` to a fresh view,
/// so "the buffer lives in the session" means the session owns the view
/// instance itself. An `actor` cannot own an `NSView`.
///
/// Talks to the process only through `ChildProcessPort`, never `SwiftTerm.LocalProcess`
/// directly - `SwiftTermChildProcessPort` is the only production conformer,
/// and a fake conformer drives the full lifecycle state machine in tests
/// without `KlassTermTests` ever needing `import SwiftTerm` (that module is
/// linked to the app target only).
@Observable
@MainActor
final class PaneSession: ChildProcessPortDelegate, Identifiable {
    /// Keys this session everywhere it needs to be distinguished from
    /// another one - `PaneWorkspace.panes`/`.selectedPaneID`/`.closingPanes`,
    /// `ForEach` identity, and (P3) `KLASSTERM_PANE_ID`. NOT `PaneIdentity`:
    /// two panes on the same folder and branch are legitimate (P1 design
    /// note 5.2), so `PaneIdentity` is never unique and must never be used
    /// as a key.
    let id: PaneID

    /// P2: the workstream this pane belongs to. `pane.workstreamId` in storage.
    /// Never re-keys anything about this session's identity - `PaneID`
    /// alone still does that (design decision D1/D2).
    ///
    /// `private(set) var`, NOT `let`: matrix row 4's "row-only" move
    /// (`WorkstreamRegistry.movePane`) never touches this session's PROCESS,
    /// `terminalView`, or `PaneID` (Rule 1's payoff) - but this plain
    /// metadata field IS updated, via `updateWorkstreamID(_:)` below, once
    /// `PaneWorkspace.movePane(id:toWorkstream:)`'s store write succeeds, so
    /// that anything reading `session.workstreamID` directly (rather than
    /// cross-referencing `WorkstreamRegistry.panesByWorkstream`, the actual
    /// source of truth for rail grouping/ordering) never sees a stale
    /// workstream after a move.
    private(set) var workstreamID: WorkstreamID

    /// The `ProjectRecord.id` this pane was opened against, or `nil` for a
    /// pane opened without going through the registry (kept for test
    /// construction sites that predate the registry and pass no project).
    /// Never re-resolved through this id for anything the session itself
    /// needs - `identity.folderPath` is what `attemptSpawn()` actually uses -
    /// this exists so `PaneWorkspace` can look the project back up
    /// (`ProjectRegistry.record(id:)`, which returns `nil` rather than
    /// throwing once a project is removed) without a second identity map.
    ///
    /// Slice D (defect D2): `private(set) var`, so a project deletion can
    /// unlink a live pane through `forgetRemovedProject()`.
    private(set) var projectID: UUID?

    /// Slice D (row P20, defect D2): the pane's project was deleted; the
    /// pane keeps running and keeps its folder, and is no longer linked.
    /// `projectID` becomes `nil`, matching the row's own `ON DELETE SET
    /// NULL`, so a later pane action (Duplicate, Open in Terminal) never
    /// passes a dead id into a foreign-key insert (defect D2).
    func forgetRemovedProject() {
        projectID = nil
    }

    /// A label snapshotted from `ProjectRecord.displayName` at open time,
    /// refreshed only by `PaneWorkspace.renameProject(id:to:)` (slice D
    /// replaced `projectDidRename(id:)`) - a live pane's rail row must not
    /// go blank or revert to the folder name just because its project
    /// record was renamed or removed out from under it (recovery matrix:
    /// "project record renamed" / "project record removed while panes
    /// live").
    var displayName: String

    /// Live per-pane branch state, refreshed by
    /// `PaneWorkspace.refreshObservedBranches()` via `GitBranchProbe`,
    /// independent of `ProjectRecord.defaultBranch` (a project-level
    /// attribute) and of `PaneIdentity.branch` (which stays `nil`
    /// throughout this slice, design note 5.3). Rendered as `PaneRowView`'s
    /// subtitle when non-`nil`; `nil` (not empty) for a folder that is not
    /// a git repository, so the rail shows no branch subtitle at all rather
    /// than an empty one.
    var observedBranch: String?

    /// Total bytes delivered to this session via `childProcessPort(_:didReceive:)`,
    /// for the section 8 backpressure measurement. `@ObservationIgnored`:
    /// `PaneSession` is `@Observable`, and incrementing a TRACKED property on
    /// every PTY read chunk would invalidate every observing view at PTY
    /// throughput - see the P1 plan's section 6.
    ///
    /// Read by nothing else in this build except the `Log.perf` line in
    /// `childProcessPort(_:didReceive:)` below, gated on the same
    /// `MainQueueLatencyProbe.defaultsKey` ("KlassTermPerfProbe") -
    /// without that line, section 8's "record per-pane `bytesReceived`
    /// deltas" acceptance input has nothing to read this from (no UI, no
    /// log, no test).
    @ObservationIgnored private(set) var bytesReceived: UInt64 = 0

    /// Cached once at construction rather than read from `UserDefaults` on
    /// every PTY chunk - see `bytesReceived`'s own doc comment for how hot
    /// this path is. `false` for an ordinary launch, so the log call below
    /// costs nothing beyond this one boolean check per chunk.
    @ObservationIgnored private let perfProbeEnabled: Bool

    /// Set by `PaneWorkspace.openPane` right after construction. Invoked
    /// with `id` from every place `state` becomes `.closed`, so the
    /// workspace can retire this session from `panes` (and later, once its
    /// termination is actually delivered, from `closingPanes` too) without
    /// polling `state` from the outside.
    var onDidClose: ((PaneID) -> Void)?

    /// P2: the persisted `pane.claudeSessionId`. `nil` until the first
    /// successful mint-and-persist (`attemptSpawn()`'s D.5 ordering), then
    /// STABLE for this pane's whole lifetime except `startFreshSession()`
    /// (verified fact, P2 plan §0.1: a plain `--resume` never changes the
    /// session id, from any cwd). Not `@ObservationIgnored`: the rail badge
    /// and `DormantPaneView` both render this.
    private(set) var claudeSessionID: UUID?

    /// Rows AT8 and AT10. Called by `AttentionCenter.route` BEFORE
    /// `applyHookEvent`, UNCONDITIONALLY for every event carrying a session
    /// id, regardless of CLI or agreement - see that call site's own
    /// comment for why gating the CALL is the wrong place to draw this
    /// distinction.
    ///
    /// **This is the only way a Codex pane ever learns its own session
    /// id.** There is no `--session-id` (F11), so KlassTerm cannot mint
    /// one and `CLILaunchPlan` deliberately carries none for a fresh Codex
    /// launch (row LP3). First sight persists through the existing
    /// `onSessionIDMinted` closure and sets `claudeSessionID`.
    ///
    /// **A later DISAGREEING id is IGNORED either way, but only Codex logs
    /// it as a fault (corrected 2026-09-19).** A Claude pane has TWO known,
    /// always-expected reasons to disagree with its own stored id, and this
    /// method does not try to tell them apart - it cannot, since it never
    /// sees `agent_id`, only `sessionID` - it simply does not log either as
    /// a fault:
    /// - a worktree sub-session (`agent_id` nil), which
    ///   `AttentionCenter.noteUnfamiliarSessionID` already surfaces once per
    ///   token at `.notice` - logging it again here, per event, would only
    ///   duplicate that line at a worse cadence;
    /// - a sub-agent's own turn (`agent_id` set, matrix row 8:
    ///   `AttentionCenterTests.aMismatchedSessionIDWithAnAgentIDStillApplies`'s
    ///   own words, "the carve-out is 'agent_id set'... a mismatched
    ///   session_id WITH an agent_id must still apply") - nothing else logs
    ///   this shape, and nothing needs to: it is the designed, tested
    ///   carve-out, not a surprise.
    ///
    /// **The first version of this fix only caught the first shape** (a
    /// call-site gate keyed on `agent_id == nil`, mirroring
    /// `noteUnfamiliarSessionID`'s own condition), and review found it left
    /// the second shape logging `.error` per event, unbounded except by the
    /// 50/s token bucket - the exact defect this fix exists to remove,
    /// still live on the other half of its own class. The fix that actually
    /// closes both is CLI-based, not `agent_id`-based, because `agent_id`
    /// is what tells the two Claude shapes apart from EACH OTHER, not what
    /// tells a Claude pane's disagreement apart from a Codex pane's.
    ///
    /// **For Codex, a disagreement stays a real, loud, un-deduped `.error`**
    /// (row AT10): F10 measured that a Codex resume PRESERVES the id, so a
    /// different id means Codex resumed a conversation the user never asked
    /// for, and overwriting the stored one would point the pane at it
    /// silently. This is the one shape here that is not expected, and it
    /// must not be muted into the same bucket as the two Claude shapes above.
    ///
    /// Corrected 2026-12-21: F10 still holds for a resume KlassTerm
    /// launches. A Codex TUI also switches conversations in process (`/new`,
    /// `/clear`, `/fork`, `/resume`); those arrive as a main-session
    /// `SessionStart` and are adopted by `applyCodexConversationAdoption`
    /// before this method runs, so a disagreement still reaching here is
    /// one that rule refused.
    ///
    /// **Never believe an id the store refused** (row RC5): if the persist
    /// closure throws, `claudeSessionID` is left alone so a later hook
    /// retries, rather than the pane believing an id that was written
    /// nowhere. Same shape as `updatePaneSessionID`'s own
    /// `db.changesCount == 1` guard.
    ///
    /// Returns `true` iff this call persisted an id.
    @discardableResult
    func noteDiscoveredSessionID(_ sessionID: UUID) -> Bool {
        // Pane Actions slice 3, property SP-T1: a terminal pane never
        // mints, persists or adopts a session id, however one might arrive.
        guard cli.supportsPerSpawnChannels else { return false }
        if let existing = claudeSessionID {
            if existing == sessionID, cli == .codex {
                codexStoredIDConfirmedThisGeneration = true
            }
            if existing != sessionID {
                switch cli {
                case .claude:
                    // Silent: see this method's own doc comment for why
                    // NEITHER of Claude's two known disagreement shapes
                    // (worktree sub-session, sub-agent turn) is logged as a
                    // fault from here.
                    break
                case .codex:
                    Log.session.error("PaneSession: a discovered session id (\(sessionID, privacy: .public)) disagrees with the stored one (\(existing, privacy: .public)) for \(self.identity.folderPath, privacy: .public); ignoring it")
                case .hermes, .shell:
                    // Unreachable: the guard above returns before a Hermes
                    // or terminal pane ever reaches here
                    // (`supportsPerSpawnChannels` is `false` for both).
                    break
                }
            }
            return false
        }

        do {
            try onSessionIDMinted?(id, sessionID)
        } catch {
            Log.session.error("PaneSession: could not persist a discovered session id for \(self.identity.folderPath, privacy: .public); a later hook will retry: \(String(describing: error), privacy: .public)")
            return false
        }
        claudeSessionID = sessionID
        if cli == .codex { codexStoredIDConfirmedThisGeneration = true }
        return true
    }

    // MARK: - Session names and live-conversation adoption (Pane Actions slice 5)

    /// The session's name, when one is known.
    private(set) var sessionTitle: String?
    /// The tier `sessionTitle` was read at, for the within-source tier guard.
    private(set) var sessionTitleTier: SessionTitleTier?
    /// The main session's `transcript_path`, the Claude title source.
    private(set) var mainSessionTranscriptPath: String?
    /// The session id that `mainSessionTranscriptPath` belongs to.
    private(set) var mainSessionTranscriptSessionID: UUID?
    /// A `/clear`'s new id, held until its first main-session `Stop`.
    private(set) var pendingClearSessionID: UUID?

    /// Every title read, including explicit refreshes, supersedes earlier
    /// requests for this session even when their file source is unchanged.
    @ObservationIgnored private var latestSessionTitleReadID: UUID?

    func beginSessionTitleRead() -> UUID {
        let requestID = UUID()
        latestSessionTitleReadID = requestID
        return requestID
    }

    func isCurrentSessionTitleRead(_ requestID: UUID) -> Bool {
        latestSessionTitleReadID == requestID
    }

    /// The one place a routed hook event turns into an adoption decision AND
    /// a title-source update, for a `.claude` pane only (SP-N3's `.claude`
    /// gate: neither Codex, whose own genuine disagreement is a real fault
    /// reported by `noteDiscoveredSessionID`, nor a shell, which carries no
    /// conversation at all, ever reaches past this guard).
    ///
    /// **Row N1: ANY main-session event carrying a `transcript_path` and a
    /// `session_id` updates the title source, unconditionally, regardless of
    /// `decide`'s own outcome** - a plain `startup`/`Stop` on the pane's own
    /// id is not itself an adoption, but it is exactly what teaches this
    /// pane where its title lives in the first place. **Row N40: a source
    /// CHANGE (the recorded session id actually differing from before)
    /// resets `sessionTitle`/`sessionTitleTier` to `nil`** - without this, a
    /// resumed or cleared conversation would keep showing the PREVIOUS
    /// conversation's tier-guarded title (SP-N11 would then refuse the new
    /// conversation's own, lower-tier title forever).
    ///
    /// A worktree sub-session or a subagent's own turn (`isMainSession ==
    /// false`) changes nothing at all here - not the source, not the title,
    /// not the stored or pending id (SP-N2).
    @discardableResult
    func applyConversationAdoption(for event: HookEvent, isMainSession: Bool) -> ClaudeConversationAdoption.Decision {
        guard cli == .claude else { return .ignore("not claude") }
        guard isMainSession else { return .ignore("not the main session") }

        if let transcriptPath = event.transcriptPath,
           let eventSessionID = event.sessionID,
           eventSessionID != mainSessionTranscriptSessionID {
            mainSessionTranscriptSessionID = eventSessionID
            mainSessionTranscriptPath = transcriptPath
            sessionTitle = nil
            sessionTitleTier = nil
        }

        let decision = ClaudeConversationAdoption.decide(
            event: event,
            storedID: claudeSessionID,
            pendingClearID: pendingClearSessionID,
            isMainSession: isMainSession
        )

        switch decision {
        case .adopt(let id):
            // Row N42: pendingClearSessionID is cleared only AFTER a
            // successful persist, never before - a refused persist must
            // leave the pending id in place so the next main-session `Stop`
            // retries it, rather than silently dropping the clear.
            if adoptLiveConversationID(id) {
                pendingClearSessionID = nil
            }
        case .holdPending(let id):
            pendingClearSessionID = id
        case .ignore:
            break
        }

        return decision
    }

    /// The persist-then-believe primitive Amendment 1 section 3.2 names:
    /// persists `id` through `onSessionIDMinted` FIRST, and only assigns
    /// `claudeSessionID` if that succeeds - the same "never believe an id
    /// the store refused" discipline `noteDiscoveredSessionID` already
    /// follows. A terminal pane never adopts (SP-T1); a Codex pane's first id
    /// is learned through `noteDiscoveredSessionID` and a later one through
    /// `applyCodexConversationAdoption`, never through this method, so this
    /// is `.claude`-only.
    @discardableResult
    func adoptLiveConversationID(_ sessionID: UUID) -> Bool {
        guard cli == .claude else { return false }
        do {
            try onSessionIDMinted?(id, sessionID)
        } catch {
            Log.session.error("PaneSession: could not persist an adopted conversation id for \(self.identity.folderPath, privacy: .public); a later hook will retry: \(String(describing: error), privacy: .public)")
            return false
        }
        claudeSessionID = sessionID
        return true
    }

    // MARK: - Codex conversation adoption (Codex New Thread Adoption)

    /// `true` once this generation has seen its own stored id (a hook
    /// naming it, or the first-sight mint). Gates whether a `resume`
    /// `SessionStart` naming another id is an in-TUI switch or Codex
    /// answering KlassTerm's own resume with a different conversation.
    /// Reset at every spawn attempt.
    private(set) var codexStoredIDConfirmedThisGeneration = false

    /// An adoption id whose persist was refused, retried on later
    /// main-session events. Cleared at every spawn attempt, `close()` and
    /// `stop()`.
    private(set) var pendingCodexAdoptionID: UUID?

    /// Called with `(pane id, previous conversation id)` after a Codex
    /// adoption persisted.
    var onCodexConversationAdopted: ((PaneID, UUID) -> Void)?

    /// Adopts the conversation a Codex TUI moved to (`/new`, `/clear`,
    /// `/fork`, or an in-TUI `/resume`), as reported by a main-session
    /// `SessionStart`. `.codex` panes only. Persist, then believe (row
    /// RC5): `claudeSessionID` changes only after `onSessionIDMinted`
    /// returns; a refused persist leaves the stored id alone and keeps the
    /// id as `pendingCodexAdoptionID` for the next main-session event.
    @discardableResult
    func applyCodexConversationAdoption(for event: HookEvent, isMainSession: Bool) -> CodexConversationAdoption.Decision {
        guard cli == .codex else { return .ignore("not codex") }

        if let eventID = event.sessionID, eventID == claudeSessionID {
            codexStoredIDConfirmedThisGeneration = true
        }

        let decision = CodexConversationAdoption.decide(
            event: event,
            storedID: claudeSessionID,
            pendingID: pendingCodexAdoptionID,
            storedIDConfirmedThisGeneration: codexStoredIDConfirmedThisGeneration,
            isMainSession: isMainSession
        )

        guard case .adopt(let newID) = decision, let previous = claudeSessionID else { return decision }
        do {
            try onSessionIDMinted?(id, newID)
        } catch {
            Log.session.error("PaneSession: could not persist an adopted Codex conversation id for \(self.identity.folderPath, privacy: .public); a later main-session event will retry: \(String(describing: error), privacy: .public)")
            pendingCodexAdoptionID = newID
            return decision
        }
        claudeSessionID = newID
        pendingCodexAdoptionID = nil
        codexStoredIDConfirmedThisGeneration = true
        sessionTitle = nil
        sessionTitleTier = nil
        Log.session.notice("PaneSession: adopted Codex conversation \(newID, privacy: .public) (was \(previous, privacy: .public)) for \(self.identity.folderPath, privacy: .public), source \(event.source ?? "none", privacy: .public)")
        onCodexConversationAdopted?(id, previous)
        return decision
    }

    /// Applies a freshly read title, subject to two guards (Amendment 1
    /// section 3.1): for a `.claude` pane, `source` must equal the CURRENT
    /// `mainSessionTranscriptPath` - a read for a source that is no longer
    /// current (the conversation moved on while the read was in flight, or
    /// the pane closed) is silently discarded (SP-N6), which this one
    /// comparison implements for free, since `PaneWorkspace.refreshSessionTitle`
    /// always passes the source it started the read against. Within one
    /// source, a LOWER tier never replaces a higher one (SP-N11) - a same or
    /// higher tier does (a second `/rename` still applies). `ranked == nil`
    /// (nothing found in the window) never touches anything (SP-N4).
    /// Returns whether the title was actually applied.
    @discardableResult
    func noteSessionTitle(_ ranked: RankedTitle?, forSource source: String) -> Bool {
        if cli == .claude {
            guard source == mainSessionTranscriptPath else { return false }
        }
        guard let ranked else { return false }
        if let currentTier = sessionTitleTier, ranked.tier < currentTier { return false }
        sessionTitle = ranked.title
        sessionTitleTier = ranked.tier
        return true
    }

    /// Whether this pane can report being blocked, a SEPARATE axis from
    /// whether its hook channel works - see `NeedsYouAvailability`'s own
    /// doc comment for why the two must not collapse.
    ///
    /// `.claude` is `.available`: `PermissionRequest` really is the
    /// needs-you signal there. `.codex` is always `.unavailable` in Slice
    /// A: no Codex hook event distinguishes a pane waiting on a human from
    /// one that has finished (both end at `Stop`), so the reason names that
    /// fact rather than a mechanism the user could imagine turning off.
    var needsYouAvailability: NeedsYouAvailability {
        switch cli {
        case .claude:
            return .available
        case .codex:
            return .unavailable("Codex does not report when it is blocked")
        case .hermes:
            // Hermes sessions run in a shared gateway; no hook reaches this
            // pane, so KlassTerm never learns its state.
            return .unavailable("Hermes Agent does not report its state to KlassTerm")
        case .shell:
            // A terminal pane has no hooks at all, so "blocked" is not a
            // concept that applies to it.
            return .notApplicable
        }
    }

    /// Which CLI this pane runs. **Immutable for the pane's whole life**
    /// (safety property S2): `claudeSessionID` holds whichever CLI's id
    /// this names, so flipping it would hand a Codex id to `claude
    /// --resume`, a silent wrong-conversation resume rather than a failure.
    /// `let`, never `var`, and there is deliberately no setter.
    let cli: CLIKind

    /// Set by `PaneWorkspace` right after construction, the same shape as
    /// `onDidClose` - wired to `WorkstreamRegistry.updatePaneSessionID(id:to:)`.
    /// `throws`: D.5's ordering rule depends on a persist failure being a
    /// REAL thrown error `attemptSpawn()` can react to (matrix row 20 - "do
    /// not spawn a child whose id we could not record"), not a swallowed
    /// one surfaced only as a banner. `nil` is tolerated (treated as
    /// "persistence trivially succeeds") purely so a minimal test
    /// construction site that does not care about persistence still spawns;
    /// every production pane opened through `PaneWorkspace` has this wired.
    var onSessionIDMinted: ((PaneID, UUID) throws -> Void)?

    /// Read live before each Codex launch. A failed read refuses the spawn;
    /// an unwired directly constructed session uses Codex's default.
    var onNeedsCodexAutoCompactionTokenLimit: (() throws -> Int64?)?

    /// Read live before each Claude launch. A failed read refuses the spawn;
    /// an unwired directly constructed session uses Claude's default.
    var onNeedsClaudeAutoCompactionWindowTokens: (() throws -> Int64?)?

    /// Read live before each Codex launch. A failed read refuses the spawn;
    /// an unwired directly constructed session uses Codex's own settings and
    /// records no launch.
    var onNeedsCodexNetworkAccess: (() throws -> CodexNetworkAccessLaunch)?

    /// The network access the current Codex child started with, recorded
    /// when a spawn starts, at the same point as `codexSessionIndexPath`.
    private(set) var launchedCodexNetworkAccess: CodexNetworkAccessLaunch?

    /// The wall-clock time of this session's most recent SUCCESSFUL spawn
    /// (`.started` from the port) - `handleTermination`'s anchor for the
    /// resume-failure classification window. `nil` before the first spawn
    /// and remains whatever the last spawn set it to; never read except
    /// relative to "now" at termination time.
    private(set) var spawnedAt: Date?

    /// Whether the MOST RECENT spawn attempt built a `.resume` launch plan
    /// (as opposed to `.fresh`) - `handleTermination`'s other half of the
    /// resume-failure classification. Read off `CLILaunchPlan.mode`, which
    /// is where the two cases live since that type became a struct. Set only inside `attemptSpawn()`'s
    /// `.started` branch (a spawn that never actually started produces no
    /// termination event to classify), so this can never lag behind
    /// `spawnedAt`.
    private var lastLaunchWasResume = false

    /// D3's classification heuristic, stated as the heuristic it is (P2
    /// plan §D3, property P13): a resume-intent generation that terminates
    /// with a NON-ZERO wait status within this many seconds of its own
    /// spawn is classified `.resumeFailed`; any later or zero-status exit
    /// is an ordinary `.exited`. This is NOT falsifiable at any seam this
    /// app has - a genuinely fast, genuinely successful session that then
    /// exits within the window would be misclassified too - but the blast
    /// radius is bounded by design: misclassification only changes WHICH of
    /// two banners appears, and both offer a route forward
    /// (`resume()`/`startFreshSession()` vs. `restart()`). We do NOT parse
    /// the child's output (Rule 2 forbids screen-scraping) and do NOT
    /// compute the transcript path to check directly (`~/.claude/projects/
    /// <mangled-cwd>/` mangles `/` and `_` to the same character, so two
    /// distinct real paths can collide - CLAUDE.md's "never key anything on
    /// the mangled directory" rule).
    static let resumeFailureWindow: TimeInterval = 3

    /// The most recent geometry this session knows about from ANY source -
    /// the workspace's geometry broadcast (`applyGeometry(size:)`) or a real
    /// AppKit layout pass (`containerDidLayout(size:)`) - kept independent of
    /// `lastWindowSize` (which only updates on a SUCCESSFUL ioctl) so the
    /// geometry backstop always has the best available size to spawn with,
    /// even for a session whose ioctl has never actually run yet.
    private var lastKnownGeometry: CGSize?

    let identity: PaneIdentity

    /// The buffer lives here (Rule 1). `PaneContainerView` adds and removes
    /// this exact instance as a subview; it is never recreated for the
    /// lifetime of this session. P5.1: declared as `KlassTermTerminalView`,
    /// the ONLY `TerminalView` subclass this app constructs - see that
    /// type's own doc comment for the three-way send split it exists for.
    let terminalView: KlassTermTerminalView

    /// Pane Actions slice 7: applies a display-profile font to this pane's
    /// terminal. Returns whether the font was actually set.
    ///
    /// **The equality guard is load-bearing (row P8 / SP-P2).** SwiftTerm's
    /// font setter always ends in `resize(cols:rows:)` and then
    /// `terminal.softReset()`, even when the grid does not change (plan
    /// section 1.4, verified against the pinned revision), and a soft reset
    /// clears the child's application-cursor, keypad, insert and origin
    /// modes and its scroll region. So a re-apply of the font a pane already
    /// has must never reach the setter. When the font does change, the same
    /// setter path re-grids and reaches `sizeChanged`, then `TIOCSWINSZ`
    /// (row P9): no separate winsize call is needed.
    @discardableResult
    func applyDisplayFont(_ font: NSFont) -> Bool {
        let current = terminalView.font
        guard current.fontName != font.fontName || current.pointSize != font.pointSize else { return false }
        terminalView.font = font
        return true
    }

    /// For tests: the terminal's current font, as (PostScript name, size).
    var appliedFontForTesting: (name: String, size: CGFloat) {
        (terminalView.font.fontName, terminalView.font.pointSize)
    }

    /// For tests: whether the terminal is in application-cursor mode, which
    /// SwiftTerm's `softReset()` clears (plan section 1.4).
    var applicationCursorForTesting: Bool {
        terminalView.getTerminal().applicationCursor
    }

    let port: any ChildProcessPort

    /// Resolves the `claude` executable at every `attemptSpawn()`. Injected
    /// (default: the real locator, built the same way `attemptSpawn()` used
    /// to build it inline) so tests can script preflight deterministically
    /// instead of steering it through the process-wide `KlassTermClaudePath`
    /// `UserDefaults` key, which only works if this machine happens to have
    /// no stale override set and, for the respawn half of a lifecycle test,
    /// only if the override is still in place when the respawn actually
    /// runs.
    private let locator: CLIExecutableLocator

    /// `false` under the test host (see `PaneWorkspace.spawnPermitted`), independent of
    /// `SwiftTermChildProcessPort.start(_:)`'s own unconditional test-host
    /// refusal - invariant 9 wants both to hold, since either one alone is
    /// just a value the other layer could in principle ignore.
    let spawnPermitted: Bool

    private(set) var state: PaneSessionState = .idle

    /// Captures the existing restart hop so lifecycle tests can join the
    /// actual task rather than infer completion from elapsed time.
    @ObservationIgnored private(set) var restartTaskForTesting: Task<Void, Never>?

    /// Advances only on a confirmed spawn (`.started` from the port,
    /// transition 9) - nowhere else. Stamped by the port per `LocalProcess`
    /// instance and compared against every termination delivery so a
    /// superseded generation's termination is dropped rather than acted on.
    private(set) var generation = 0

    private(set) var lastWindowSize: (cols: Int, rows: Int)?

    /// Set by `setTerminalTitle(source:title:)`, `hostCurrentDirectoryUpdate(source:directory:)`,
    /// and `bell(source:)` in `PaneSession+TerminalViewDelegate.swift`.
    /// Deliberately not `private(set)`: Swift's `private` is scoped to the
    /// declaring *file*, including same-file extensions, but not
    /// extensions in another file, and the `TerminalViewDelegate`
    /// conformance is intentionally split into its own file per the P1
    /// plan. Treat these as write-once-from-that-file by convention; the
    /// compiler cannot enforce it across the file boundary.
    var lastTitle: String?
    var lastReportedDirectory: String?

    /// Deliberately does NOT call `NSSound.beep()` itself when set - that is
    /// the library's own default implementation, and this session's job is
    /// only to record that a bell happened, not to play a sound P1 has no UI
    /// affordance to silence.
    ///
    /// A status with no clearer, in a file whose own comments are otherwise
    /// careful about exactly that: nothing in P1 ever sets this back to
    /// `false`. Unused by any P1 UI, so there is no visible symptom yet -
    /// P3, whichever UI first surfaces a bell indicator, owns adding the
    /// clearer alongside it.
    ///
    /// **P3 closes this gap**: `dischargeAttention()` below sets this back
    /// to `false` alongside clearing needs-you - see that method's own
    /// comment.
    var hasPendingBell = false

    /// P3: the pure "hooks only ever raise" state machine
    /// (`PaneAttentionSignal.applying(_:kind:at:)`) for THIS pane. Deliberately
    /// NOT `@ObservationIgnored` - `attention` below reads it, and
    /// `applyHookEvent(_:)` assigns it only when the computed value
    /// actually changes (the P1 `bytesReceived` precedent, one level up:
    /// see that property's own doc comment for why a flood-cadence write to
    /// a TRACKED property would invalidate every observing view on every
    /// hook rather than only on a meaningful state change).
    private(set) var attentionSignal = PaneAttentionSignal()

    /// Pane Actions slice 1: the most recent needs-you raise diagnostic
    /// `applyHookEvent(_:at:)` logged for this pane, kept so a test can read
    /// what was logged. `@ObservationIgnored`: nothing renders it.
    ///
    /// Written only when `PaneAttentionSignal.raiseReason(for:kind:)` is
    /// non-`nil` for the event just applied - i.e. only on a raise or
    /// re-raise, never on a non-raising event, and never gated on whether
    /// `attentionSignal` itself changed (a second raise while already
    /// raised still logs - row A5).
    @ObservationIgnored private(set) var lastNeedsYouRaiseDiagnostic: String?

    /// P3's derived, never-stored attention state - CLAUDE.md's "things
    /// that matter most" item 2: hooks only ever RAISE attention (measured
    /// fact C: Esc at a permission prompt fires no hook at all), so this
    /// switch checks `state` FIRST and unconditionally for every non-
    /// `.running` case - a pane that exited, closed, or never started
    /// cannot be `.needsYou` no matter what `attentionSignal` still holds
    /// from before. Exhaustive, NO `default:` (matching `PaneRowView
    /// .badge(for:)`'s own precedent): a future `PaneSessionState` case
    /// must fail to COMPILE here, not silently fall into the wrong bucket.
    ///
    /// **P3 review F2:** reads `attentionSignal.isActivePromptStale(at:)`
    /// rather than `activePromptID != nil` alone, so a pane whose `Stop` was
    /// lost and which then goes quiet FOREVER (no further hook ever arrives
    /// to trigger `PaneAttentionSignal.applying(_:kind:at:)`'s own staleness
    /// backstop) still reads `.idle` after `workingStaleInterval` on the
    /// very next READ - matrix row 25's literal scenario, "Stop lost; pane
    /// pinned at working -> 15 min drops to .idle," which an event-arrival-
    /// only check can never satisfy by itself.
    var attention: PaneAttention {
        attention(at: Date())
    }

    /// `at now:` as an explicit parameter (not `Date()` read internally),
    /// matching `PaneAttentionSignal.applying(_:kind:at:)`/`AttentionCenter
    /// .route(token:event:at:)`'s own precedent - purely so a test can drive
    /// time deterministically rather than sleeping 15 real minutes.
    func attention(at now: Date) -> PaneAttention {
        switch state {
        case .running:
            if attentionSignal.needsYouSince != nil {
                return .needsYou
            }
            // Background Agent Attention (2026-09-25): `isWorking(at:)`
            // covers both the main turn AND any tracked agent still running
            // and fresh (A1/A16 - a child that exits with an agent tracked
            // must still read `.exited` from `state` alone above this
            // switch, never from this line). Checked before `.done` (SP1:
            // the two are mutually exclusive by construction - step 3 of
            // `PaneAttentionSignal.applying(_:kind:at:)` clears `doneSince`
            // the moment the pane starts working again).
            if attentionSignal.isWorking(at: now) {
                return .working
            }
            if attentionSignal.doneSince != nil {
                return .done
            }
            return .idle
        case .exited, .ioError, .preflightFailed, .closed, .resumeFailed:
            return .exited
        case .idle, .awaitingGeometry, .dormant, .terminating:
            return .idle
        }
    }

    // MARK: - Idle Reconcile Delivery (2026-12-22): the release gate's input

    /// The bound on `deliverStoppedPromptIDs` (plan S3).
    static let deliverStoppedPromptIDsCapacity = 8

    /// Plan S3: `prompt_id`s of main `/deliver` `Stop`/`StopFailure` events
    /// this generation, oldest first. Written by `noteMainDeliverStop`, read
    /// by `releaseAttention(at:)`, reset at every spawn attempt.
    @ObservationIgnored private(set) var deliverStoppedPromptIDs: [String] = []

    /// Plan S4: called when the release read goes from busy to open, from
    /// `applyHookEvent(_:at:)` and `dischargeAttention(reason:)`, and only
    /// when the signal actually changed.
    @ObservationIgnored var onReleaseAttentionOpened: (() -> Void)?

    /// Plan D1: the release gate's attention input. Needs-you first, then the
    /// main turn (unless a main `/deliver` `Stop` for that same prompt id has
    /// been noted), then a pending background prompt, then the
    /// post-completion hold, then Done or idle. A running background agent
    /// alone does not close it; the rail still reads `attention(at:)`. A
    /// state that is not `.running` reads exactly as `attention(at:)`.
    func releaseAttention(at now: Date) -> PaneAttention {
        guard state == .running else { return attention(at: now) }
        if attentionSignal.needsYouSince != nil {
            return .needsYou
        }
        // Amendment 1 (D9): a Claude main turn KlassTerm saw start and has no
        // evidence of ending reads as working at any age; staleness only
        // drives the rail. Codex keeps the 900 s read.
        let openID: String? = cli == .claude
            ? attentionSignal.unendedMainPromptID
            : (attentionSignal.isMainTurnWorking(at: now) ? attentionSignal.activePromptID : nil)
        if let openID, !deliverStoppedPromptIDs.contains(openID) {
            return .working
        }
        if attentionSignal.hasPendingBackgroundPrompt || attentionSignal.isAwaitingTaskNotification(at: now) {
            return .working
        }
        return attentionSignal.doneSince != nil ? .done : .idle
    }

    /// Idle Reconcile Delivery, Amendment 1 (S9): a main `/deliver`
    /// `UserPromptSubmit` classified `.human`, waiting for its `/hook` turn.
    struct PendingHumanPrompt: Equatable {
        let promptID: String
        let acceptedAt: Date
    }

    /// Idle Reconcile Delivery, Amendment 1 (S9, D10): set by
    /// `noteHumanMainPromptSubmit` until the matching `/hook` turn opens, a
    /// replacement, or respawn.
    @ObservationIgnored private(set) var pendingHumanPrompt: PendingHumanPrompt?

    /// Idle Reconcile Delivery, Amendment 1 (D10, step A4): joins a human main
    /// prompt's `/deliver` request to its `/hook` turn by `prompt_id` and then
    /// clears keyed pending background prompts raised at least
    /// `backgroundPromptClearSkew` before `acceptedAt`. Claude only, and only
    /// with a `prompt_id`. If that turn is already open on `/hook` the clear
    /// runs now, otherwise the prompt waits in `pendingHumanPrompt` and
    /// `applyHookEvent(_:at:)` clears in the write that opens the turn, so the
    /// clear is never a busy-to-open change by itself.
    func noteHumanMainPromptSubmit(promptID: String?, acceptedAt: Date) {
        guard cli == .claude, let promptID else { return }
        if attentionSignal.activePromptID == promptID {
            pendingHumanPrompt = nil
            let cleared = attentionSignal.clearingKeyedBackgroundPrompts(submittedAt: acceptedAt)
            logHumanPromptClear(from: attentionSignal, to: cleared)
            if cleared != attentionSignal {
                assignAttentionSignal(cleared, at: acceptedAt)
            }
        } else {
            pendingHumanPrompt = PendingHumanPrompt(promptID: promptID, acceptedAt: acceptedAt)
        }
    }

    /// One `.notice` line, pane id only: an `idle_prompt` ended the open turn
    /// for the release gate (Amendment 2, D13). A helper, so `applyHookEvent`
    /// keeps the raise diagnostic as its only `.notice` write.
    private func logIdlePromptEndedTurn() {
        Log.attention.notice("PaneSession: turn ended for delivery by idle notification pane=\(self.id.rawValue.uuidString, privacy: .public)")
    }

    /// One `.notice` line with the cleared count only.
    private func logHumanPromptClear(from old: PaneAttentionSignal, to new: PaneAttentionSignal) {
        let count = old.pendingBackgroundPrompts.count - new.pendingBackgroundPrompts.count
        if count > 0 {
            Log.attention.notice("PaneSession: human prompt cleared \(count, privacy: .public) pending background prompt(s) pane=\(self.id.rawValue.uuidString, privacy: .public)")
        }
    }

    /// Idle Reconcile Delivery, Amendment 1 (D11): the release read's first
    /// closing clause and its age, `nil` unless `releaseAttention(at:)` is
    /// `.working`. Checked in the order `releaseAttention(at:)` reads. The
    /// string is exactly one of `mainTurn age=<s>`, `staleTurn age=<s>`
    /// (Claude only, the unended turn once 900 s old), `backgroundPrompt
    /// age=<s> entries=<n>` or `taskNotificationHold age=<s>`. Counts and
    /// ages only, never ids.
    func releaseWorkingCause(at now: Date) -> String? {
        guard releaseAttention(at: now) == .working else { return nil }
        func age(_ since: Date) -> Int { max(0, Int(now.timeIntervalSince(since).rounded(.down))) }
        let openID: String? = cli == .claude
            ? attentionSignal.unendedMainPromptID
            : (attentionSignal.isMainTurnWorking(at: now) ? attentionSignal.activePromptID : nil)
        if let openID, !deliverStoppedPromptIDs.contains(openID) {
            let setAt = attentionSignal.openMainTurnSetAt ?? now
            let isStale = cli == .claude && now.timeIntervalSince(setAt) >= PaneAttentionSignal.workingStaleInterval
            return "\(isStale ? "staleTurn" : "mainTurn") age=\(age(setAt))"
        }
        if let blocking = attentionSignal.blockingBackgroundPrompts {
            return "backgroundPrompt age=\(age(blocking.oldest)) entries=\(blocking.count)"
        }
        if attentionSignal.isAwaitingTaskNotification(at: now), let stoppedAt = attentionSignal.lastBackgroundAgentStopAt {
            return "taskNotificationHold age=\(age(stoppedAt))"
        }
        return nil
    }

    /// Plan D2: records a main `/deliver` `Stop`/`StopFailure`'s
    /// `prompt_id` (nil records nothing) into a ring of
    /// `deliverStoppedPromptIDsCapacity`, oldest out. It ends the matching
    /// main turn for the release gate only; attention still comes from
    /// `/hook`.
    func noteMainDeliverStop(promptID: String?) {
        appendDeliverStopped(promptID)
    }

    /// The ring append shared by `noteMainDeliverStop` and the `idle_prompt`
    /// evidence: dedupe, capacity `deliverStoppedPromptIDsCapacity`, oldest
    /// out.
    private func appendDeliverStopped(_ promptID: String?) {
        guard let promptID, !deliverStoppedPromptIDs.contains(promptID) else { return }
        deliverStoppedPromptIDs.append(promptID)
        if deliverStoppedPromptIDs.count > Self.deliverStoppedPromptIDsCapacity {
            deliverStoppedPromptIDs.removeFirst(deliverStoppedPromptIDs.count - Self.deliverStoppedPromptIDsCapacity)
        }
    }

    /// Writes `newSignal` and calls `onReleaseAttentionOpened` exactly when
    /// the release read goes from busy to at-input-prompt across the write.
    /// Called where the signal changed, so unchanged events cost nothing, and
    /// also with `endingForGate` set (an `idle_prompt` ending the open turn),
    /// where the signal itself may be unchanged.
    /// `endingForGate` (Amendment 2, D13) appends a turn id to the gate-ended
    /// ring between the two reads, so the evidence can itself be the busy-to-
    /// open change that runs the callback.
    private func assignAttentionSignal(_ newSignal: PaneAttentionSignal, at now: Date, endingForGate promptID: String? = nil) {
        let before = PeerReleaseGate.classify(releaseAttention(at: now))
        attentionSignal = newSignal
        appendDeliverStopped(promptID)
        let after = PeerReleaseGate.classify(releaseAttention(at: now))
        if case .busy = before, after == .atInputPrompt {
            onReleaseAttentionOpened?()
        }
    }

    /// The one path a hook event reaches this session's state through -
    /// `AttentionCenter.route(token:event:)` is the one production caller,
    /// AFTER attributing the event to this pane by token (never by reading
    /// anything here). Assigns `attentionSignal` only when the new value
    /// actually differs from the old one - at hook-flood cadence (many
    /// `PreToolUse` events for one already-`.working` turn, "async": true
    /// giving no delivery-order guarantee) most calls compute an unchanged
    /// signal and must not invalidate every view observing this
    /// `@Observable` session on every single one.
    ///
    /// **Also the handshake's ONLY clearer** (plan section 1.3): ANY event
    /// arriving - even `SessionStart`, which carries no attention-signal
    /// transition at all - cancels the handshake deadline and flips
    /// `hookChannelState` to `.live`. This is deliberately unconditional on
    /// which event arrived: the handshake exists to answer "is anything
    /// coming through at all," not "did a needs-you-relevant event arrive."
    func applyHookEvent(_ event: HookEvent) {
        applyHookEvent(event, at: Date())
    }

    /// P5.1 test seam: `at now:` as an explicit parameter, the same shape as
    /// `attention(at:)` above and `PaneAttentionSignal.applying(_:kind:at:)` -
    /// purely so a test can give two panes an IDENTICAL `needsYouSince`
    /// (matrix row A9's tiebreak fixture), which `Date()` read internally
    /// can never produce. The production caller (`AttentionCenter.route`)
    /// goes through the one-argument overload above.
    func applyHookEvent(_ event: HookEvent, at now: Date) {
        hookHandshakeTask?.cancel()
        hookHandshakeTask = nil
        hookChannelState = .live

        var next = attentionSignal.applying(event, kind: cli, at: now)
        // Amendment 1 (D10): the human prompt's `/deliver` request arrived
        // first; clear in the same write that opens its main turn.
        if cli == .claude, event.hookEventName == "UserPromptSubmit", (event.agentID ?? "").isEmpty,
           let pending = pendingHumanPrompt, pending.promptID == event.promptID,
           next.activePromptID == event.promptID {
            pendingHumanPrompt = nil
            let cleared = next.clearingKeyedBackgroundPrompts(submittedAt: pending.acceptedAt)
            logHumanPromptClear(from: next, to: cleared)
            next = cleared
        }
        // Amendment 2 (D13): a main-session `idle_prompt` ending the open
        // turn for the gate only; the rail is unchanged.
        let idleEnded = next.idlePromptEndedTurnID(for: event, kind: cli, mainSessionID: claudeSessionID, at: now)
        if let idleEnded, !deliverStoppedPromptIDs.contains(idleEnded) {
            logIdlePromptEndedTurn()
        }
        if next != attentionSignal || idleEnded != nil {
            assignAttentionSignal(next, at: now, endingForGate: idleEnded)
        }

        // Pane Actions slice 1: the diagnostic is gated on the shared
        // predicate, not on the `next != attentionSignal` guard above - a
        // second raise while already raised leaves the signal unchanged but
        // must still log (row A5).
        if PaneAttentionSignal.raiseReason(for: event, kind: cli) != nil {
            let diagnostic = PaneAttentionSignal.raiseDiagnostic(event: event, paneID: id)
            lastNeedsYouRaiseDiagnostic = diagnostic
            Log.attention.notice("\(diagnostic, privacy: .public)")
        }
    }

    /// P5.1: the discharge ledger. Written by `dischargeAttention(reason:)`
    /// only inside its existing `if next != attentionSignal` guard - only
    /// when the discharge actually cleared a raise, never on every call.
    /// See that method's own comment for why (`sendFromKeyboard(_:)`'s
    /// per-keystroke calls would otherwise overwrite the `.selected` that
    /// actually cleared the badge, at typing cadence, destroying the answer
    /// the ledger exists to give - plan section 4.3, rows A13/A14).
    /// `nil` means "no discharge has ever cleared a raise on this pane" -
    /// it does not distinguish "never raised" from "discharged while idle"
    /// (row A15); that ambiguity is the accepted price of the property that
    /// matters. There is no `.paneExited` reason and this ledger is never
    /// written at termination - `attention == .exited` comes from
    /// `PaneSessionState` alone (the state-first switch above), and this
    /// pane's ledger simply stays whatever it last was.
    private(set) var lastDischargedAt: Date?
    private(set) var lastDischargeReason: DischargeReason?

    /// The user-visiting clearer (CLAUDE.md item 2's other half): called by
    /// `PaneWorkspace.setSelectedPaneID`/the `didBecomeActive` observer, and
    /// by `sendFromKeyboard(_:)`'s own keystroke delivery. Also closes the
    /// `hasPendingBell` gap this type's own header comment names above -
    /// P1 never gave that status a clearer at all; visiting the pane is the
    /// natural one now that P3 has a UI action that means "the user looked
    /// at this pane."
    ///
    /// **Corrected 2026-09-12 (P5.1 plan section 1.5):** this comment used
    /// to also name `AttentionCenter.route` as a caller, "when a raise
    /// happens on a pane that is ALREADY selected while the app is active."
    /// That call was removed 2026-09-06 (see this file's own header
    /// comment on `applyHookEvent(_:at:)`, and CLAUDE.md's "Attention and
    /// hooks" section) - `AttentionCenter.swift` contains no
    /// `dischargeAttention` reference at all. `AttentionCenter.route` never
    /// discharges; it only ever raises.
    func dischargeAttention(reason: DischargeReason) {
        // Row 17's discipline, applied here too (P3 review, "minor" items):
        // `applyHookEvent` already only writes `attentionSignal` when the
        // computed value actually differs; discharging a signal that was
        // never raised (e.g. a plain selection change on an already-idle
        // pane) must not invalidate every view observing this `@Observable`
        // session for a no-op write. Row A13's own guard, reused rather
        // than duplicated: the ledger is written HERE, inside this same
        // branch, so it records the first clearer of a turn and nothing
        // else - see `lastDischargedAt`'s own doc comment above.
        let next = attentionSignal.discharged()
        if next != attentionSignal {
            // Read once: the discharge has no `now` parameter.
            let now = Date()
            assignAttentionSignal(next, at: now)
            lastDischargedAt = now
            lastDischargeReason = reason
            Log.session.notice("PaneSession: discharged needs-you for \(self.identity.folderPath, privacy: .public) via \(String(describing: reason), privacy: .public)")
        }
        // Background Agent Attention, SP6: Done's own clearer, deliberately
        // OUTSIDE the needs-you ledger branch above. `acknowledgingDone()`
        // touches only `doneSince`, so a Done-only visit (nothing was ever
        // raised) still writes NEITHER `lastDischargedAt` nor
        // `lastDischargeReason` - folding this into `discharged()` instead
        // would make a Done-only clear look, to the ledger, exactly like a
        // needs-you clear, which `clearingDoneAloneNeverWritesTheLedger`
        // pins against.
        let acknowledged = attentionSignal.acknowledgingDone()
        if acknowledged != attentionSignal {
            assignAttentionSignal(acknowledged, at: Date())
        }
        hasPendingBell = false
        // Matrix row 21: withdraws any delivered system notification for
        // this pane - `PaneWorkspace.wire(_:)` sets this to
        // `AttentionCenter.notifier.withdraw(paneID:)`. `PaneSession` holds
        // no reference to the notifier itself (matching the `onTokenMinted`/
        // `onTokenRetired` callback shape rather than an injected
        // dependency), so a minimal test construction site that never wires
        // this simply withdraws nothing.
        onAttentionDischarged?()
    }

    /// See `dischargeAttention()`'s own comment.
    var onAttentionDischarged: (() -> Void)?

    // MARK: - P3: hook config / channel handshake

    /// Advances only in `attemptSpawn()`, once per attempt - the number
    /// baked into `HookConfigWriter`'s `<paneID>-<attempt>` directory
    /// naming (matrix row 30), independent of `generation` (which only
    /// advances on a CONFIRMED spawn - see transition 9's own comment).
    /// `spawnAttempt` advances on every ATTEMPT, confirmed or not, so two
    /// failed attempts in a row never reuse the same config directory name.
    private var spawnAttempt = 0

    /// The token currently registered with `AttentionCenter` for this
    /// session's live (or most recently live) generation, if any -
    /// `nil` whenever no hook config is currently active (never spawned,
    /// fail-open with no listener, or already retired by
    /// `handleTermination`/`markClosed`).
    private var spawnToken: SpawnToken?

    /// The actual confirmed Codex child's launch context. Settings changes
    /// take effect at its next spawn, never midway through a live conversation.
    private(set) var codexPeerQueueContext: CodexPeerQueueContext?

    /// Public title index belonging to the confirmed child. A secure account
    /// has no permitted file path; configuration edits apply at the next spawn.
    private(set) var codexSessionIndexPath: String?
    var onNeedsCodexSessionIndexPath: (() -> String?)?

    func codexPeerQueueRequest() -> CodexPeerQueueRequest? {
        guard cli == .codex, state == .running, spawnToken != nil,
              let context = codexPeerQueueContext, let threadID = claudeSessionID else { return nil }
        return CodexPeerQueueRequest(paneID: id, generation: generation, threadID: threadID, context: context)
    }

    /// The most recently WRITTEN (not necessarily still-live) `--settings`
    /// path, kept for `DormantPaneView`/debugging visibility - the
    /// authoritative "is a config directory currently on disk for this
    /// session" bookkeeping is `lastWrittenHookConfigAttempt` below, not
    /// this URL.
    private(set) var hookSettingsURL: URL?

    /// The attempt number whose config directory is CURRENTLY on disk and
    /// not yet removed - `nil` when nothing is. Matrix row 30: a restart's
    /// NEW attempt's config is written (and this is left pointing at the
    /// OLD attempt) until the new spawn actually CONFIRMS in `attemptSpawn()`'s
    /// `.started` branch, which is the only place this advances past a
    /// restart. `markClosed()` is the only place that removes a directory
    /// this points at WITHOUT a next attempt ever coming.
    private var lastWrittenHookConfigAttempt: Int?

    private(set) var hookChannelState: HookChannelState = .unknown

    /// Inter-Session Messaging: whether this pane's most recent spawn was
    /// registered with the `klassterm` MCP server. `.notApplicable` for a
    /// shell pane, `.notStarted` before a conversation pane's first spawn,
    /// `.available` when its MCP config was written, `.unavailable(reason)`
    /// when it was not (no listener, or a write failure: rows T3, T4).
    ///
    /// Test-first checkpoint: declared, never set.
    private(set) var messagingState: PeerMessagingState = .notStarted

    /// Inter-Session Messaging: the listener port this pane's MCP config
    /// names, so `list_sessions` can report `stale` after a listener
    /// restart onto another port (row T13).
    ///
    /// Test-first checkpoint: declared, never set.
    private(set) var messagingPort: UInt16?

    private var hookHandshakeTask: Task<Void, Never>?

    /// Plan section 1.3: `SessionStart` normally lands within ~1s of a real
    /// spawn, so 20s is generous - long enough to absorb a slow `curl`
    /// process spawn under load without a false `.silent`, short enough
    /// that a genuinely broken channel (measured fact G: an untrusted
    /// workspace emits ZERO hooks) is visible well inside the same work
    /// session that opened the pane.
    private static let hookHandshakeDeadline: Duration = .seconds(20)

    /// `PaneWorkspace.wire(_:)` sets this to `AttentionCenter.register(token:paneID:)`.
    /// Returns whether registration succeeded - `false` only on an
    /// astronomically unlikely token collision (matrix row 7), which
    /// `attemptSpawn()` treats as fail-open (spawn without `--settings`)
    /// rather than a reason to refuse the spawn. `Optional`, defaulting to
    /// "always succeeds" (`?? true`) at the one call site, so a minimal test
    /// construction site that never wires this still spawns normally.
    var onTokenMinted: ((PaneID, SpawnToken) -> Bool)?

    /// `PaneWorkspace.wire(_:)` sets this to `AttentionCenter.retire(token:)`.
    var onTokenRetired: ((SpawnToken) -> Void)?

    /// `PaneWorkspace.wire(_:)` sets this to a closure reading
    /// `attention.listenerState` - `nil` unless the listener is currently
    /// `.ready`. `attemptSpawn()` treats a `nil` return (listener not ready,
    /// or this closure never wired at all) as fail-open: spawn without
    /// `--settings`, same as a config-write throw.
    var onNeedsHookListenerPort: (() -> UInt16?)?

    /// Slice F (SP-F2): asked, for a `.claude` spawn that has a listener
    /// port, whether to inject KlassTerm's status line. The arguments are
    /// this pane's folder path and (Amendment 7 finding 1) the
    /// `CLAUDE_CONFIG_DIR` this spawn resolved from its user variables
    /// (`nil` when unset or empty). `nil` means never inject. `PaneWorkspace`
    /// wires it to `shouldInjectStatusLine(folderPath:claudeConfigDir:)`.
    var shouldInjectStatusLine: ((String, String?) -> Bool)?

    /// Amendment 7 finding 1: the `CLAUDE_CONFIG_DIR` this pane's most
    /// recent spawn resolved (`nil` when unset or empty), which keys its
    /// status-line readings.
    private(set) var claudeConfigDir: String?

    /// Pane Actions slice 4. `PaneWorkspace.wire(_:)` sets this to
    /// `EnvironmentRegistry.resolvedEntries(forProject:)` for this pane's
    /// project. Consulted on every spawn attempt, after preflight and before
    /// anything is minted, written or started: a `.failure` refuses the spawn
    /// with `.preflightFailed` naming the variable (rows V13 to V15,
    /// property SP-V5); a `.success` becomes `ChildEnvironment.make`'s
    /// `userVariables`. `nil` (never wired) means no user variables.
    /// Not consulted for a CLI whose `receivesKlassTermEnvironment` is
    /// `false` (Hermes, SP-H9).
    var onNeedsUserEnvironment: (() -> Result<[EnvironmentEntry], UserEnvironmentFailure>)?

    /// MCP Server Definitions (plan section 5.4). `PaneWorkspace.wire(_:)`
    /// sets this to resolve the MCP servers effective for this pane's live
    /// project and workstream. The arguments are this pane's CLI and the
    /// `CODEX_HOME` its user variables resolved (`nil` when unset or empty).
    /// `nil` (never wired) means no MCP servers. Consulted only for a pane
    /// that carries a conversation, after user environment and before the
    /// fresh-session clear or the session-id mint.
    var onNeedsMCPServers: ((CLIKind, String?) -> Result<MCPSpawnInputs, MCPServerSpawnFailure>)?

    /// The handshake deadline's body - internal, for tests, so a test can
    /// arm the handshake via a real spawn and then call this directly
    /// rather than sleeping for the real 20s interval (the
    /// `spawnBackstopFired()`/`escalateIfStillTerminating(generation:)`
    /// precedent).
    func hookHandshakeDeadlineFired() {
        guard hookChannelState == .awaitingHandshake else { return }
        hookChannelState = .silent
        Log.session.error("PaneSession: hook handshake deadline elapsed with no event for \(self.identity.folderPath, privacy: .public); attention unavailable")
    }

    private func armHookHandshake() {
        hookHandshakeTask?.cancel()
        hookChannelState = .awaitingHandshake
        hookHandshakeTask = Task { @MainActor [weak self] in
            // NEVER `try?` - see `armGeometryBackstop`'s comment, same shape.
            do {
                try await Task.sleep(for: Self.hookHandshakeDeadline)
            } catch {
                return
            }
            self?.hookHandshakeDeadlineFired()
        }
    }

    /// Retires this session's currently-active token (in-memory only) and
    /// cancels the handshake task - called UNCONDITIONALLY at the top of
    /// `handleTermination` (covering `.restart`'s OLD generation, which
    /// never reaches `markClosed()`) and again from `markClosed()` (which
    /// ALSO removes the on-disk config directory, since a closed pane has
    /// no future spawn coming that would otherwise do it). Safe to call
    /// twice: `onTokenRetired?`/`AttentionCenter.retire(token:)` are both
    /// idempotent.
    private func retireActiveHookToken() {
        codexPeerQueueContext = nil
        if let spawnToken {
            onTokenRetired?(spawnToken)
        }
        spawnToken = nil
        hookHandshakeTask?.cancel()
        hookHandshakeTask = nil
        hookChannelState = .unknown
    }

    /// Called from every `attemptSpawn()` outcome branch OTHER than
    /// `.started` (a spawn that did not actually confirm) when THIS
    /// attempt's own hook config was written and/or registered - undoes
    /// both, rather than leaving an orphaned file and a live-but-pointless
    /// token registration for a generation that never actually started.
    /// `lastWrittenHookConfigAttempt` is deliberately left UNTOUCHED here:
    /// it still names whichever OLDER attempt's config is genuinely still
    /// live (if any), which this failed attempt never superseded.
    private func discardUnconfirmedHookConfig(justWrittenHookConfigAttempt: Int?) {
        codexPeerQueueContext = nil
        if let spawnToken {
            onTokenRetired?(spawnToken)
            self.spawnToken = nil
        }
        if let justWrittenHookConfigAttempt {
            HookConfigWriter.remove(paneID: id, attempt: justWrittenHookConfigAttempt)
        }
        hookChannelState = .unknown
    }

    private var geometryBackstop: Task<Void, Never>?
    private var terminationWatchdog: Task<Void, Never>?

    /// For tests: whether a termination watchdog is currently armed for
    /// this session, so a test can see that `close()`/`restart()` armed the
    /// SIGKILL escalation without sleeping through the grace interval (the
    /// real timer is not relied on under the test host). Pane Actions slice
    /// 3, property SP-T4. A pure reflection of `terminationWatchdog`, never
    /// a second source of truth: `armTerminationWatchdog` sets the stored
    /// task, and every site that retires it (the watchdog's own body once
    /// it fires, `handleTermination`, `beginApplicationQuitTermination`)
    /// clears it back to `nil` in the same place it cancels it.
    var isTerminationWatchdogArmed: Bool {
        terminationWatchdog != nil
    }

    /// How long `close()`/`restart()` wait for a graceful `SIGTERM` before
    /// the watchdog escalates to `SIGKILL`. Injectable so a test can arm the
    /// watchdog and then call `escalateIfStillTerminating(generation:)`
    /// directly rather than actually waiting.
    private let graceInterval: Duration

    /// Fixed, not injected: the geometry backstop's test hook
    /// (`spawnBackstopFired()`) is called directly by tests instead of
    /// waiting for this to elapse, so no test ever sleeps for it.
    private static let geometryBackstopInterval: Duration = .seconds(2)

    init(
        identity: PaneIdentity,
        port: any ChildProcessPort,
        spawnPermitted: Bool,
        // `PaneID()`'s default is safe as a default argument expression
        // because `PaneID` itself is `nonisolated` (see that type's own
        // header comment) - the same isolation trap this initializer's
        // `locator` parameter already works around below does not apply
        // here, precisely because `PaneID`'s initializer isn't main-actor
        // isolated in the first place.
        id: PaneID = PaneID(),
        // Same reasoning as `id`'s default: `WorkstreamID` is `nonisolated`
        // too. Defaulted (rather than required) purely so existing P1
        // construction sites that predate workstreams keep compiling - every
        // PRODUCTION pane, opened through `PaneWorkspace`, always passes a
        // real one.
        workstreamID: WorkstreamID = WorkstreamID(),
        projectID: UUID? = nil,
        // `String?` rather than a non-optional default VALUE: the fallback
        // (the folder's last path component) depends on `identity`, and a
        // default argument expression cannot reference another parameter -
        // resolved in the initializer body below instead.
        displayName: String? = nil,
        // P2 restore: a pane materialized from a persisted row already has
        // a `claudeSessionId` and starts `.dormant`, not `.idle` - see
        // `initialState` below. `nil` for every pane opened fresh this run.
        claudeSessionID: UUID? = nil,
        // Pane Actions slice 5, row N14: a pane materialized from a
        // persisted row carries its last known `pane.sessionTitle` straight
        // across, with no tier recorded (the persisted title's tier is not
        // itself persisted, and none is needed - the pane's own tier guard
        // only matters once a LIVE read arrives to compare against). `nil`
        // for every pane opened fresh this run.
        initialSessionTitle: String? = nil,
        // Defaulted `.claude`, UNLIKE `PaneAttentionSignal.applying`'s
        // `kind:`, which is deliberately required. The asymmetry is
        // intentional: 19 existing construction sites across 11 test files
        // describe Claude panes and say nothing about a CLI, so a default
        // here states a fact rather than hiding a choice, and a pane's CLI
        // is a construction-time constant that cannot later disagree with
        // itself. `applying`'s parameter guards a per-EVENT branch where a
        // default would silently give a Codex pane Claude semantics.
        cli: CLIKind = .claude,
        // `.idle` matches every pre-P2 construction site's existing
        // behaviour exactly. `PaneWorkspace.bootstrap()`'s restore path is
        // the one production caller that passes `.dormant` - see
        // `PaneSessionState.dormant`'s own doc comment for why that state
        // must never be reached by spawning here at construction time.
        initialState: PaneSessionState = .idle,
        terminalOptions: TerminalOptions = TerminalOptions(scrollback: 10_000),
        font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular),
        graceInterval: Duration = .seconds(2),
        // `CLIExecutableLocator?` with a `nil` default, not a
        // non-optional default VALUE built inline: a default *argument
        // expression* is type-checked outside this initializer's own
        // MainActor isolation (a `SWIFT_DEFAULT_ACTOR_ISOLATION`-inferred
        // isolation, not an explicit one), so constructing
        // `CLIExecutableLocator` there produces a spurious
        // "main actor-isolated initializer ... in a synchronous nonisolated
        // context" warning. Building it in the initializer BODY below,
        // which genuinely is MainActor-isolated, avoids that without
        // changing `CLIExecutableLocator`'s isolation.
        locator: CLIExecutableLocator? = nil
    ) {
        self.id = id
        self.workstreamID = workstreamID
        self.projectID = projectID
        self.identity = identity
        self.displayName = displayName ?? URL(fileURLWithPath: identity.folderPath).lastPathComponent
        self.claudeSessionID = claudeSessionID
        self.sessionTitle = initialSessionTitle
        self.cli = cli
        self.port = port
        self.spawnPermitted = spawnPermitted
        self.graceInterval = graceInterval
        self.locator = locator ?? CLIExecutableLocator(
            defaults: .standard,
            candidatePaths: { kind in
                CLIExecutableLocator.allCandidatePaths(
                    kind: kind,
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                    listVersions: { directory in
                        (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
                    }
                )
            }
        )
        self.perfProbeEnabled = UserDefaults.standard.bool(forKey: MainQueueLatencyProbe.defaultsKey)
        self.terminalView = KlassTermTerminalView(frame: .zero, font: font, options: terminalOptions)

        self.terminalView.terminalDelegate = self
        self.terminalView.registerPaneDropTypes()
        self.port.delegate = self
        self.state = initialState
    }

    // MARK: - Workstream membership (P2)

    /// The ONLY writer of `workstreamID` after construction - called by
    /// `PaneWorkspace.movePane(id:toWorkstream:)` once the underlying store
    /// write succeeds. Deliberately does nothing else: Rule 1 means a
    /// workstream move never signals the process, never touches `terminalView`,
    /// and never re-keys `id` - this is a plain metadata update, nothing
    /// more.
    func updateWorkstreamID(_ newWorkstreamID: WorkstreamID) {
        workstreamID = newWorkstreamID
    }

    // MARK: - Attach / detach (Rule 1: no signal, no teardown, ever)

    /// Adds `terminalView` to `container` if it is not already there, and
    /// arms whatever this session's current state needs. `containerDidLayout(size:)`,
    /// not this method, is what actually triggers the spawn - see the P1
    /// plan's spawn-trigger section.
    func attach(to container: NSView) {
        guard state != .closed else {
            Log.session.error("PaneSession: attach refused, pane \(self.identity.folderPath, privacy: .public) is closed")
            return
        }

        if terminalView.superview !== container {
            terminalView.removeFromSuperview()
            container.addSubview(terminalView)
        }

        switch state {
        case .idle:
            state = .awaitingGeometry
            armGeometryBackstop()
        case .running:
            // A session detached at one size and reattached at another will
            // not necessarily get a `sizeChanged` callback for a size the
            // view already believes it has - attach is its own ioctl
            // trigger (the third of the three required winsize triggers).
            // `force: true`: this must apply even when the computed size
            // happens to equal `lastWindowSize` already (e.g. reattaching at
            // the same geometry it was detached at), unlike the broadcast/
            // `sizeChanged` triggers below, which are allowed to skip a
            // no-op ioctl.
            applyWindowSize(context: "attach", force: true)
        default:
            break
        }
    }

    /// Removes `terminalView` from its superview. Rule 1: this must never
    /// signal the process or touch `state` - a pane can be hidden and shown
    /// again (pane show/hide, split drags) without the child ever knowing.
    func detach() {
        terminalView.removeFromSuperview()
    }

    // MARK: - Spawn trigger

    /// Called by `PaneContainerView.layout()` after it has assigned
    /// `terminalView.frame = bounds`, so `terminal.rows`/`.cols` already
    /// reflect the real geometry by the time this runs. AppKit guarantees a
    /// `layout()` pass happens for any view that needs one, unlike a
    /// SwiftUI `updateNSView` pass which is not guaranteed to run again
    /// after the frame is first assigned.
    func containerDidLayout(size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        lastKnownGeometry = size
        guard state == .awaitingGeometry else { return }
        geometryBackstop?.cancel()
        geometryBackstop = nil
        attemptSpawn()
    }

    /// The geometry backstop's deadline body. Internal, for tests: called
    /// directly so a test never has to sleep for the real interval.
    ///
    /// A blank terminal must never be a silent state - if layout still
    /// has not happened by the time this fires, log at `.error` and spawn
    /// with whatever `currentWindowSize()` reports rather than waiting
    /// forever. Applies `lastKnownGeometry` first when one is available (a
    /// broadcast may have already told this session the real pane-content
    /// size even though nothing has actually attached and laid it out yet) -
    /// still best-effort, still loud, just a better "best effort" than
    /// SwiftTerm's unlaid-out 80x25 default when something better is known.
    func spawnBackstopFired() {
        guard state == .awaitingGeometry else { return }
        Log.session.error("PaneSession: geometry backstop fired while still awaitingGeometry for \(self.identity.folderPath, privacy: .public); spawning with best-effort window size")
        geometryBackstop = nil
        if let lastKnownGeometry, lastKnownGeometry.width > 0, lastKnownGeometry.height > 0 {
            terminalView.frame = CGRect(origin: .zero, size: lastKnownGeometry)
        }
        attemptSpawn()
    }

    /// Called by `PaneWorkspace` for every live session, attached or not:
    /// once at creation (handed `lastContentSize` immediately, so a pane
    /// opened while another is visible and never itself selected still
    /// spawns at real geometry rather than staying `.awaitingGeometry`
    /// forever - recovery matrix, "pane created while another is visible,
    /// then never selected"), and again on every window geometry broadcast
    /// (`contentSizeDidChange(_:)`) for as long as this session lives.
    ///
    /// Setting `terminalView.frame` directly re-grids the terminal's own
    /// idea of cols/rows even with no window and no superview -
    /// `AppleTerminalView.setFrameSize` only reads `cellDimension`, computed
    /// once in `init`, not anything about the view hierarchy (verified fact,
    /// P1 plan section 0) - so this is a real, load-bearing resize for a
    /// detached session, not a no-op waiting for a future attach.
    func applyGeometry(size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        lastKnownGeometry = size
        terminalView.frame = CGRect(origin: .zero, size: size)

        switch state {
        case .idle, .awaitingGeometry:
            // Geometry is already known here - unlike `attach(to:)`'s
            // `.idle` case, which arms the backstop because it has NO
            // geometry yet, this can go straight to a spawn attempt. Also
            // covers a session stuck `.awaitingGeometry` because it was
            // attached before any geometry was ever broadcast: this is what
            // keeps rapid pane switching from stranding it (recovery
            // matrix, "rapid switching while a pane is mid-spawn").
            geometryBackstop?.cancel()
            geometryBackstop = nil
            attemptSpawn()
        case .running:
            // Broadcast trigger: `force: false` explicitly (the method's
            // default is `true` - see `applyWindowSize`'s own doc comment
            // for why) so an unchanged grid size is a no-op rather than a
            // redundant ioctl on every window resize tick.
            applyWindowSize(context: "broadcast", force: false)
        default:
            break
        }
    }

    private func armGeometryBackstop() {
        geometryBackstop?.cancel()
        geometryBackstop = Task { @MainActor [weak self] in
            // NEVER `try?` here: swallowing the error turns a cancelled
            // backstop (the common, correct case - geometry arrived in
            // time) into a near-instant fall-through that fires anyway.
            do {
                try await Task.sleep(for: Self.geometryBackstopInterval)
            } catch {
                return
            }
            self?.spawnBackstopFired()
        }
    }

    // MARK: - Close / restart

    func close() {
        // SP-N12: a pending clear never survives its generation.
        pendingClearSessionID = nil
        pendingCodexAdoptionID = nil
        switch state {
        case .closed:
            Log.session.error("PaneSession: close refused, pane \(self.identity.folderPath, privacy: .public) is already closed")
        case .running:
            state = .terminating(intent: .close)
            _ = signalGroup(cli.closeSignal)
            armTerminationWatchdog(generation: generation)
        case .terminating:
            // Replace the intent in place; do NOT arm a second watchdog.
            state = .terminating(intent: .close)
        case .idle, .awaitingGeometry, .preflightFailed, .exited, .ioError, .dormant, .resumeFailed:
            // No live child to signal - `.dormant`/`.resumeFailed` never had
            // one in this run (D3: no spawn on restore, and a failed
            // `--resume` never produced a running generation either).
            geometryBackstop?.cancel()
            geometryBackstop = nil
            markClosed()
        }
    }

    func restart() {
        switch state {
        case .closed:
            Log.session.error("PaneSession: restart refused, pane \(self.identity.folderPath, privacy: .public) is already closed")
        case .running:
            state = .terminating(intent: .restart)
            _ = signalGroup(cli.closeSignal)
            armTerminationWatchdog(generation: generation)
        case .terminating:
            state = .terminating(intent: .restart)
        case .idle, .awaitingGeometry:
            // Deliberately a no-op, not "no live child to signal - spawn
            // directly": layout has not happened yet (or the geometry
            // backstop has not fired), so `currentWindowSize()` would read
            // SwiftTerm's unlaid-out default of 80x25 with a zero pixel
            // field. Layout, or the backstop, will spawn on its own; a
            // Restart click here must not race either of them.
            Log.session.info("PaneSession: restart is a no-op before first layout for \(self.identity.folderPath, privacy: .public); layout or the geometry backstop will spawn")
        case .preflightFailed, .exited, .ioError:
            // No live child to signal - go straight to a fresh attempt.
            attemptSpawn()
        case .dormant, .resumeFailed:
            // P2: the generic "Restart" button/menu item reaching a
            // dormant-or-resume-failed pane should not be a silent dead end
            // just because it does not know about the dedicated Resume
            // affordance - delegate to the SAME entry point that affordance
            // uses, rather than duplicating its state-guard logic here.
            resume()
        }
    }

    /// Workstream Close slice C (Amendment 1 section 6): terminate this
    /// pane's child and leave the pane `.dormant`, keeping its row, session
    /// id and worktree attachment - the `.restart` shape (same
    /// `cli.closeSignal`, same watchdog) with no respawn and no
    /// `markClosed()`. `.idle`/`.awaitingGeometry`/`.exited`/`.ioError`/
    /// `.preflightFailed` go straight to `.dormant` with the geometry
    /// backstop cancelled; `.dormant`/`.resumeFailed` are unchanged;
    /// `.closed` is refused and logged. Always drops a pending `/clear`.
    func stop() {
        // SP-N12's rule extended to stop: a pending clear never survives.
        pendingClearSessionID = nil
        pendingCodexAdoptionID = nil
        switch state {
        case .closed:
            Log.session.error("PaneSession: stop refused, pane \(self.identity.folderPath, privacy: .public) is already closed")
        case .running:
            state = .terminating(intent: .stop)
            _ = signalGroup(cli.closeSignal)
            armTerminationWatchdog(generation: generation)
        case .terminating(let intent):
            switch intent {
            case .close:
                // A pending close wins; stop must not survive its own close
                // (row K18).
                break
            case .restart, .stop:
                // Replace the intent in place; do NOT arm a second watchdog
                // (row K6).
                state = .terminating(intent: .stop)
            }
        case .idle, .awaitingGeometry, .preflightFailed, .exited, .ioError:
            // No live child to signal, and nothing may spawn later against a
            // closed workstream (SP-1'c): cancel the geometry backstop too.
            geometryBackstop?.cancel()
            geometryBackstop = nil
            state = .dormant
        case .dormant, .resumeFailed:
            // Already inactive; unchanged.
            break
        }
    }

    /// Workstream Close slice C: `true` exactly when a child process is
    /// live - `.running` or `.terminating(_)`.
    var hasLiveChild: Bool {
        switch state {
        case .running, .terminating:
            return true
        case .idle, .awaitingGeometry, .exited, .ioError, .preflightFailed, .dormant, .resumeFailed, .closed:
            return false
        }
    }

    // MARK: - Resume (P2, design decision D3)

    /// The clearer for `.dormant`, and one of `.resumeFailed`'s two
    /// clearers (the other is `startFreshSession()`) - matrix row 16: a
    /// no-op, logged at `.info`, on any OTHER state, which is what keeps
    /// "Resume Workstream pressed twice quickly" (matrix row 17) and "resume
    /// attempted on an already-live pane" from ever producing a second
    /// `port.start` for one pane. `SwiftTermChildProcessPort.start`'s own
    /// `.alreadyRunning` guard is a SECOND, independent gate one layer
    /// down (property P5) - this switch is the first and primary one.
    ///
    /// Both `.dormant` and `.resumeFailed` go straight to `attemptSpawn()`,
    /// which builds a `.resume` plan from the ALREADY-SET `claudeSessionID`
    /// in both cases - `.dormant`'s id came from restore, `.resumeFailed`'s
    /// is the same id that just failed (a transient failure - `~/.claude`
    /// on a not-yet-mounted volume, a momentary lock - can genuinely
    /// succeed on a second attempt). Neither path mints a NEW id; only
    /// `startFreshSession()` does that. The per-pane `DormantPaneView`
    /// deliberately shows only ONE action per state (`Resume` when
    /// `.dormant`, `Start fresh session` when `.resumeFailed`) even though
    /// this method itself stays valid for both - the workstream-level "Resume
    /// Workstream" action iterates every dormant-OR-resume-failed pane in a
    /// workstream and calls this uniformly.
    func resume() {
        switch state {
        case .dormant, .resumeFailed:
            attemptSpawn()
        default:
            Log.session.info("PaneSession: resume() is a no-op for \(self.identity.folderPath, privacy: .public) in state \(String(describing: self.state), privacy: .public)")
        }
    }

    /// F7 (P2 review): set by `startFreshSession()` and consumed by
    /// `attemptSpawn()` immediately AFTER preflight succeeds - clearing
    /// `claudeSessionID` only once this attempt is actually going to
    /// proceed. Before this fix, `startFreshSession()` cleared
    /// `claudeSessionID` to `nil` BEFORE calling `attemptSpawn()`; if
    /// preflight then failed (the folder was deleted, `claude` became
    /// unresolvable), the session landed `.preflightFailed` with the id
    /// already `nil` in memory while the database still held the OLD id -
    /// `DormantPaneView` would then have nothing to render (its "resumed
    /// session id" label reads `claudeSessionID`), and the next `restart()`
    /// would mint and persist a brand-NEW id over the old one, silently
    /// discarding the prior conversation the user never actually chose to
    /// abandon.
    private var wantsFreshSession = false

    /// `.resumeFailed`'s named clearer (matrix row 5's "Start fresh
    /// session" action): requests a fresh id and calls `attemptSpawn()`,
    /// which - once preflight passes - clears `claudeSessionID`, mints a NEW
    /// one, persists it via `onSessionIDMinted` BEFORE spawning (the same
    /// D.5 ordering a genuinely fresh pane uses), and spawns with
    /// `--session-id`. NEVER automatic: this is reachable only through an
    /// explicit user action, per matrix row 5's "never a silent fallback to
    /// a fresh session" - the unverifiable-success failure a silent
    /// fallback would be (it would present as "resume worked" while the
    /// prior conversation is simply gone).
    func startFreshSession() {
        switch state {
        case .dormant, .resumeFailed:
            wantsFreshSession = true
            attemptSpawn()
        default:
            Log.session.info("PaneSession: startFreshSession() is a no-op for \(self.identity.folderPath, privacy: .public) in state \(String(describing: self.state), privacy: .public)")
        }
    }

    /// The termination watchdog's deadline body. Internal, for tests, so a
    /// test can arm the watchdog via `close()`/`restart()`, have the fake
    /// port record a SIGTERM while deliberately leaving `isRunning == true`
    /// (simulating a SIGTERM-ignorer), then call this directly rather than
    /// waiting for the real interval.
    ///
    /// Gated on `state == .terminating` for the SAME generation this
    /// watchdog was armed for, never on `port.isRunning`: if the child has
    /// already exited and the OS has reused its pid before this fires, this
    /// must not signal whatever process now happens to hold that pid.
    ///
    /// Deliberately does NOT re-arm another watchdog after sending SIGKILL.
    /// A process that survives SIGKILL is not recoverable from userspace, so
    /// a session parked in `.terminating` after this point is expected and
    /// accepted, not the `.alreadyRunning` wedge `attemptSpawn()` guards
    /// against above - the log line below names "escalating to SIGKILL"
    /// specifically so the two are never confused in a log tail.
    ///
    /// Pane Actions slice 3 review finding: the grace interval follows
    /// `cli.closeSignal`, not always SIGTERM, so the log line names
    /// whichever signal this pane's own close/restart/quit actually sent
    /// (SIGHUP for a terminal pane) rather than hard-coding SIGTERM for
    /// every kind.
    func escalateIfStillTerminating(generation: Int) {
        guard case .terminating = state, generation == self.generation else { return }
        Log.session.error("PaneSession: generation \(generation, privacy: .public) did not exit within the grace interval after its close signal (\(Self.signalName(self.cli.closeSignal), privacy: .public)); escalating to SIGKILL")
        _ = signalGroup(SIGKILL)
    }

    /// The Darwin signal name for a value this codebase actually sends
    /// (`cli.closeSignal`'s two possibilities), for the log line above.
    /// `default:` names the raw number rather than guessing - nothing
    /// other than SIGTERM/SIGHUP reaches this today, and a third value
    /// should be visible as unexpected, not silently mislabelled.
    private static func signalName(_ signal: Int32) -> String {
        switch signal {
        case SIGTERM:
            return "SIGTERM"
        case SIGHUP:
            return "SIGHUP"
        default:
            return "signal \(signal)"
        }
    }

    private func armTerminationWatchdog(generation: Int) {
        terminationWatchdog?.cancel()
        terminationWatchdog = Task { @MainActor [weak self, graceInterval] in
            // NEVER `try?`: see `armGeometryBackstop`'s comment, same shape.
            do {
                try await Task.sleep(for: graceInterval)
            } catch {
                return
            }
            // Disarmed the moment the grace interval elapses, before the
            // escalation itself runs: `isTerminationWatchdogArmed` reports
            // "still waiting to escalate", not "has ever escalated", and a
            // stale `Task` reference here would leave a later
            // `armTerminationWatchdog` call cancelling a task that already
            // finished (harmless) while under-reporting nothing worse - but
            // clearing first keeps the two in the same order as every other
            // retirement site (cancel-and-nil together).
            self?.terminationWatchdog = nil
            self?.escalateIfStillTerminating(generation: generation)
        }
    }

    // MARK: - Application quit

    /// Quit phase 1: cancel anything scheduled against this generation (a
    /// backstop or watchdog firing mid-quit has nothing correct left to do)
    /// and send this pane's close signal to the process group - SIGTERM for
    /// Claude and Codex, SIGHUP for a terminal pane (row T9; property
    /// SP-T3). Deliberately does NOT touch `state` or call
    /// `port.terminateForApplicationQuit()` -
    /// `PaneWorkspace.terminateAllForApplicationQuit()` calls this for EVERY
    /// live pane and closing pane FIRST, so all of them get their close
    /// signal before any of them reaches phase 2's SIGKILL or phase 3's
    /// final teardown.
    func beginApplicationQuitTermination() {
        geometryBackstop?.cancel()
        geometryBackstop = nil
        terminationWatchdog?.cancel()
        terminationWatchdog = nil
        _ = signalGroup(cli.closeSignal)
    }

    /// Quit phase 2: SIGKILL escalation for a pane that is still running
    /// after `PaneWorkspace.terminateAllForApplicationQuit()`'s bounded
    /// run-loop drain between phase 1 and this. Reads `port.isRunning`
    /// directly, not `state` - by quit time a pane can be in any state
    /// (recovery matrix: "quit while a pane is `.terminating`" is included
    /// in the sweep too), and what matters here is only whether the OS
    /// process is still actually alive.
    func escalateApplicationQuitTermination() {
        guard port.isRunning else { return }
        _ = signalGroup(SIGKILL)
    }

    /// Quit phase 3, and the ONE path allowed to reach
    /// `ChildProcessPort.terminateForApplicationQuit()` (which is itself the
    /// one path allowed to call the underlying `LocalProcess.terminate()`).
    /// The process is exiting either way, so a zombie child is moot and
    /// there is no later code that will ever need this generation's
    /// termination delivered.
    func finishApplicationQuitTermination() {
        port.terminateForApplicationQuit()
        markClosed()
    }

    /// A composed convenience over the three phases above, kept so a
    /// single-session quit behaves exactly as it did before this split:
    /// SIGTERM, then immediately `port.terminateForApplicationQuit()`/
    /// `state = .closed` - deliberately NOT phase 2's SIGKILL escalation,
    /// which only makes sense after the bounded drain
    /// `PaneWorkspace.terminateAllForApplicationQuit()` runs between phases
    /// 1 and 2 across every pane at once; calling it here with no drain at
    /// all would SIGKILL a child that was only ever given zero time to
    /// respond to SIGTERM. `PaneWorkspace`'s own sweep calls the three
    /// phases directly instead of this method, precisely so it can insert
    /// that drain between phases 1 and 2.
    ///
    /// **No production caller.** `PaneWorkspace.terminateAllForApplicationQuit()`
    /// is the one production quit path, and it calls the three phases
    /// separately (with the shared drain between them) rather than this
    /// composed method. The only caller today is a test. Latent hazard if a
    /// future caller reaches for this instead of the workspace sweep: a
    /// single call to THIS method delivers SIGTERM three times and never a
    /// SIGKILL. Phase 1 (`beginApplicationQuitTermination` above) sends one
    /// `killpg(pid, SIGTERM)` via `signalGroup`. Phase 3
    /// (`finishApplicationQuitTermination` -> `port.terminateForApplicationQuit()`
    /// -> `SwiftTermChildProcessPort.terminateForApplicationQuit()`) then
    /// sends a SECOND `killpg(pid, SIGTERM)` of its own before calling
    /// `liveProcess?.terminate()`, which sends a THIRD, bare
    /// `kill(shellPid, SIGTERM)` (`LocalProcess.terminate()`'s own single
    /// signal). None of those three is ever a SIGKILL - that only exists in
    /// `escalateApplicationQuitTermination()` (phase 2), which this composed
    /// method skips entirely (see this method's own doc comment above for
    /// why). A child that ignores SIGTERM therefore survives a call to this
    /// method as an orphan. Use
    /// `PaneWorkspace.terminateAllForApplicationQuit()` for any real quit
    /// path; this method exists only so `PaneSessionLifecycleTests` can
    /// exercise the composed shape without churning every other test's
    /// construction site.
    func terminateForApplicationQuit() {
        beginApplicationQuitTermination()
        finishApplicationQuitTermination()
    }

    // MARK: - Spawning

    private func attemptSpawn() {
        codexPeerQueueContext = nil
        // **P3 review F5.** `attentionSignal` is reset here, unconditionally,
        // at the very top of every ATTEMPT (confirmed or not) - not in
        // `handleTermination`/`markClosed`, which the plan originally said
        // and which `attentionReadsExitedEvenWithNeedsYouStillRaisedWhenTheChildDiesWithNoStop`
        // deliberately guards against (a SIGKILL with no `Stop` must reach
        // `.exited` via `attention`'s state-first switch alone, with
        // `attentionSignal.needsYouSince` still non-nil and untouched, to
        // prove the switch order - not because something else quietly
        // cleared it first). Without a reset here, a raise from the OLD
        // generation survives a `restart()` into the NEW one: the instant a
        // fresh child reaches `.running`, `attention` would read `.needsYou`
        // again off a reason belonging to a generation that no longer
        // exists, and if the new child's hook channel is dead (e.g. an
        // untrusted folder) nothing would ever discharge it.
        if attentionSignal != PaneAttentionSignal() {
            attentionSignal = PaneAttentionSignal()
        }
        deliverStoppedPromptIDs = []
        pendingHumanPrompt = nil

        // SP-N12: a pending clear never survives its generation - a respawn
        // (restart, or a resume/fresh-session attempt) starts a fresh
        // generation with no memory of a clear the PREVIOUS generation was
        // waiting to see completed.
        pendingClearSessionID = nil
        // Codex counterparts: the confirmation and a refused adoption belong
        // to one generation, so neither survives a respawn.
        codexStoredIDConfirmedThisGeneration = false
        pendingCodexAdoptionID = nil

        guard state != .closed else {
            Log.session.error("PaneSession: attemptSpawn refused, pane \(self.identity.folderPath, privacy: .public) is closed")
            return
        }

        guard spawnPermitted else {
            Log.session.info("PaneSession: attemptSpawn skipped, spawning not permitted for \(self.identity.folderPath, privacy: .public)")
            state = .awaitingGeometry
            return
        }

        // Resolved fresh on every attempt, never cached on this session:
        // the working directory can be deleted under a live pane, and the
        // `claude` executable can be updated or removed between spawns.
        // `locator` itself is injected (see the stored property's doc
        // comment) rather than built here.
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.klassconcepts.KlassTerm"
        let preflight = CLILaunchPreflight.resolve(
            kind: cli,
            locator: locator,
            workingDirectory: identity.folderPath,
            bundleIdentifier: bundleIdentifier
        )

        let executablePath: String
        switch preflight {
        case .failed(let reason):
            // F7: do NOT carry a pending fresh-session request forward past
            // a failed attempt - this attempt never reached the point where
            // clearing `claudeSessionID` would be safe, so the NEXT
            // `attemptSpawn()` (an ordinary `resume()` retry) must not
            // suddenly clear it either.
            wantsFreshSession = false
            state = .preflightFailed(reason: reason)
            return
        case .ready(let path):
            executablePath = path
        }

        // Read and validate before a fresh request can clear the saved ID.
        // Missing settings and failed settings reads have different meanings.
        var codexAutoCompactionArguments: [String] = []
        if cli == .codex {
            do {
                let tokenLimit = try onNeedsCodexAutoCompactionTokenLimit?()
                codexAutoCompactionArguments = try CodexAutoCompactionPolicy.arguments(tokenLimit: tokenLimit)
            } catch {
                wantsFreshSession = false
                state = .preflightFailed(reason: "Could not read or validate this pane's auto-compaction setting. Reopen Set Auto-Compaction Threshold to save a valid limit or use Codex Default, then Restart.")
                return
            }
        }

        // Network access is read after compaction (so a compaction refusal
        // keeps its own text) and before the fresh clear and the mint. A
        // throw refuses the launch; an unwired callback records no launch.
        // The pair shares the compaction segment's single `--no-daemon`.
        var codexNetworkAccessArguments: [String] = []
        var attemptedCodexNetworkAccess: CodexNetworkAccessLaunch?
        if cli == .codex, let readNetworkAccess = onNeedsCodexNetworkAccess {
            do {
                let launch = try readNetworkAccess()
                attemptedCodexNetworkAccess = launch
                codexNetworkAccessArguments = CodexNetworkAccessPolicy.arguments(
                    mode: launch.mode,
                    isolationAlreadyPresent: codexAutoCompactionArguments.contains("--no-daemon")
                )
            } catch {
                wantsFreshSession = false
                state = .preflightFailed(reason: CodexNetworkAccessPolicy.spawnRefusalReason(for: error))
                return
            }
        }

        // Same ordering as Codex: read before the fresh clear and the mint.
        // An unwired callback means no override; a throw refuses the launch.
        var claudeAutoCompactionArguments: [String] = []
        var claudeWindowTokens: Int64?
        if cli == .claude {
            do {
                let windowTokens = try onNeedsClaudeAutoCompactionWindowTokens?()
                claudeAutoCompactionArguments = try ClaudeAutoCompactionPolicy.arguments(windowTokens: windowTokens)
                claudeWindowTokens = windowTokens
            } catch {
                wantsFreshSession = false
                state = .preflightFailed(reason: ClaudeAutoCompactionPolicy.spawnRefusalReason(for: error))
                return
            }
        }

        // Pane Actions slice 4, rows V13-V15, property SP-V5: consulted
        // after preflight and BEFORE anything is minted, written or
        // started - a refused read must leave this pane exactly as it was
        // before this attempt. `nil` (never wired) means no user variables.
        //
        // Hermes Agent Support (SP-H9): a Hermes child gets the base
        // environment only. A Hermes client that has to start the shared
        // gateway hands it a copy of its own environment, so a user variable
        // (or a Keychain-sourced one) would become a daemon's launch
        // environment. The callback is not called for such a CLI, so a
        // Keychain failure never blocks a Hermes spawn and no Keychain item
        // is read.
        let userVariables: [EnvironmentEntry]
        let userEnvironmentResult: Result<[EnvironmentEntry], UserEnvironmentFailure> =
            cli.receivesKlassTermEnvironment ? (onNeedsUserEnvironment?() ?? .success([])) : .success([])
        switch userEnvironmentResult {
        case .success(let entries):
            userVariables = entries
            // Amendment 7 finding 1: recorded regardless of `cli`, so the
            // status-line injection decision and the routed usage reading
            // both key off THIS spawn's own resolved dir. An empty value is
            // unset, same as never having defined the variable at all.
            let resolvedConfigDir = entries.first(where: { $0.name == "CLAUDE_CONFIG_DIR" })?.value
            claudeConfigDir = (resolvedConfigDir?.isEmpty ?? true) ? nil : resolvedConfigDir
        case .failure(.secureValueUnavailable(let name, let scope, let status)):
            // F7's same reasoning applies here: this attempt never reached
            // the point where clearing `claudeSessionID` would be safe.
            wantsFreshSession = false
            let settingsLocation = scope == "project" ? "Project Settings > Environment" : "Settings > Environment"
            state = .preflightFailed(reason: "Could not read the secure environment variable \(name) (\(scope)) from the Keychain: \(status). Re-enter or remove it in \(settingsLocation), then Restart.")
            return
        }

        // Resolve from public configuration records, never the resolved secret
        // environment. Publish only when this synchronous attempt starts.
        let attemptedCodexSessionIndexPath = cli == .codex ? onNeedsCodexSessionIndexPath?() : nil

        // Matrix row 30's numbering, moved up (unchanged value): both this
        // block and the hook block below share ONE attempt number and ONE
        // "is a config directory currently on disk for this un-confirmed
        // attempt" tracker, since either writer (or both) may create that
        // directory.
        let thisSpawnAttempt = spawnAttempt + 1
        var justWrittenHookConfigAttempt: Int?

        // MCP Server Definitions (plan section 5.4), rows R4, R28, R44,
        // properties SP-M4, SP-M5: consulted only for a pane that carries a
        // conversation, after user environment and BEFORE the fresh-session
        // clear or the session-id mint - a resolution or write failure must
        // leave this pane exactly as it was before this attempt, the same
        // "before the mint" contract `onNeedsUserEnvironment`'s own failure
        // above already has. `nil` (never wired) means no MCP servers.
        var mcpServerArguments: [String] = []
        var mcpSecretEntries: [EnvironmentEntry] = []
        if cli.supportsPerSpawnChannels, let onNeedsMCPServers {
            // Row R33's session half: an empty resolved `CODEX_HOME` counts
            // as unset, same as `CLAUDE_CONFIG_DIR` above.
            let resolvedCodexHome = userVariables.first(where: { $0.name == "CODEX_HOME" })?.value
            let codexHome = (resolvedCodexHome?.isEmpty ?? true) ? nil : resolvedCodexHome
            switch onNeedsMCPServers(cli, codexHome) {
            case .success(let inputs):
                if !inputs.servers.isEmpty {
                    switch cli {
                    case .claude:
                        let contents = MCPLaunchConfig.claudeConfigJSON(inputs.servers)
                        do {
                            let configURL = try HookConfigWriter.writeMCPServerConfig(paneID: id, attempt: thisSpawnAttempt, contents: contents)
                            justWrittenHookConfigAttempt = thisSpawnAttempt
                            mcpServerArguments = MCPLaunchConfig.claudeArguments(configPath: configURL.path)
                        } catch {
                            // R44, Q3: refuse rather than start a pane
                            // silently missing the MCP servers it was
                            // configured with. Amendment 1 finding 8: the
                            // directory itself may already exist (created by
                            // this same write attempt, before the file
                            // creation failed) - remove it, matching R44.
                            // Safe because nothing else has written into
                            // this attempt's directory yet (the hook block
                            // runs later).
                            HookConfigWriter.remove(paneID: id, attempt: thisSpawnAttempt)
                            // Amendment 1 finding 9 (F7): every refusal
                            // before the mint clears a pending fresh-session
                            // request, the same as the preflight and
                            // user-environment refusals above - see
                            // `wantsFreshSession`'s own doc comment.
                            wantsFreshSession = false
                            state = .preflightFailed(reason: MCPServerSpawnFailure.configWriteFailed("\(error)").preflightReason)
                            return
                        }
                    case .codex:
                        mcpServerArguments = MCPLaunchConfig.codexArguments(inputs.servers)
                    case .hermes, .shell:
                        // Unreachable: `cli.supportsPerSpawnChannels` is
                        // `false` for `.hermes` and `.shell`.
                        break
                    }
                    mcpSecretEntries = inputs.secretEntries
                }
            case .failure(let failure):
                // Amendment 1 finding 9 (F7): clears a pending fresh-session
                // request, matching every other refusal before the mint.
                wantsFreshSession = false
                state = .preflightFailed(reason: failure.preflightReason)
                return
            }
        }

        // F7 (P2 review): `startFreshSession()`'s clear happens HERE, only
        // once preflight has already passed - never earlier. See
        // `wantsFreshSession`'s own doc comment for the failure this
        // ordering prevents.
        if wantsFreshSession {
            wantsFreshSession = false
            claudeSessionID = nil
        }

        // P2 design note D.5 - the one place ordering is load-bearing in
        // this method. Minting is reachable ONLY when `claudeSessionID` is
        // still `nil` (property P6, enforced by `CLILaunchPlan.plan`
        // itself, not by a check here); persisting happens BEFORE
        // `port.start` and, on failure, this returns WITHOUT spawning -
        // "fail after commit," not "spawn now, hope the persist works
        // later": a child whose id was never recorded is an unresumable
        // pane that looks perfectly healthy (matrix row 20), which is worse
        // than one that never started at all (matrix row 19: a pane whose
        // id persisted but whose `forkpty` then failed just costs one
        // failed resume and one click).
        //
        // Codex row LP3: `sessionIDToPersistBeforeSpawn` is `nil` for a
        // `.codex` fresh launch, because Codex mints its own id and only
        // reports it afterward (F11). The persist step is then SKIPPED, not
        // called with a fabricated placeholder - a placeholder would write
        // an id naming no conversation into `claudeSessionId`, where the
        // partial unique index `idx_pane_claudeSession` would then
        // permanently shadow the real one when `SessionStart` delivered it.
        let plan = CLILaunchPlan.plan(kind: cli, existingSessionID: claudeSessionID)
        if claudeSessionID == nil, let mintedSessionID = plan.sessionIDToPersistBeforeSpawn {
            do {
                try onSessionIDMinted?(id, mintedSessionID)
            } catch {
                // SP-M14, row R38: an MCP config already written for THIS
                // attempt must not be left behind for a spawn that never
                // happened.
                if let justWrittenHookConfigAttempt {
                    HookConfigWriter.remove(paneID: id, attempt: justWrittenHookConfigAttempt)
                }
                state = .preflightFailed(reason: "could not record this pane's session id; not starting: \(error)")
                return
            }
            claudeSessionID = mintedSessionID
        }

        // P3, CLAUDE.md item 6: FAIL OPEN here, the OPPOSITE of the
        // session-id mint immediately above, which fails CLOSED. That
        // contrast is deliberate and load-bearing: a missing/unrecorded
        // session id makes this pane PERMANENTLY unresumable while looking
        // perfectly healthy (matrix row 20), so minting refuses to spawn on
        // failure - but a missing hook config only costs the attention
        // feature, and it is visible on the row (`hookChannelState
        // .unavailable`/`.silent`). NEVER let attention config prevent a
        // pane from starting: every branch below falls through to the spawn
        // regardless of what happened here.
        //
        // `.claude` writes a `--settings` file and passes its path; `.codex`
        // has no such flag and instead takes its whole hook configuration as
        // repeated `-c` argv flags plus `--dangerously-bypass-hook-trust`
        // (`HookConfigWriter.codexArguments`). Both write the SAME `0600`
        // headers file into the SAME `<paneID>-<attempt>` directory, so
        // everything below this branch (removal of the previous attempt,
        // handshake arming) is unchanged by which CLI this pane runs.
        // `thisSpawnAttempt` and `justWrittenHookConfigAttempt` are declared
        // above, shared with the MCP block.
        var hookArguments: [String] = []
        var messagingArguments: [String] = []
        // Pane Actions slice 3, property SP-T2, rows T3/T4/T17: a terminal
        // pane carries no conversation, so it registers no hook token,
        // writes no hook config, and passes no hook flag - the whole block
        // below is skipped, regardless of whether the attention listener is
        // ready. `hookChannelState` therefore stays at its `.unknown`
        // default rather than ever becoming `.unavailable("attention
        // listener not ready")`, which is what would badge a shell pane
        // "Attention unavailable".
        if cli.supportsPerSpawnChannels {
            let mintedToken = SpawnToken.mint()
            if let port = onNeedsHookListenerPort?() {
                do {
                    let writtenArguments: [String]
                    switch cli {
                    case .claude:
                        // Slice F (SP-F2): asked once per spawn, with THIS
                        // pane's own folder and (Amendment 7 finding 1) the
                        // config dir this same attempt just resolved - never
                        // a cached or another pane's answer.
                        let inject = shouldInjectStatusLine?(identity.folderPath, claudeConfigDir) ?? false
                        let settingsURL: URL
                        do {
                            settingsURL = try HookConfigWriter.write(paneID: id, attempt: thisSpawnAttempt, token: mintedToken, port: port, injectStatusLine: inject, deliverHooks: true)
                        } catch {
                            // Amendment 7 finding 10: a script-write failure
                            // (for example a directory sitting where the
                            // script would go) has nothing to do with the
                            // hooks themselves - retry once without the
                            // status line rather than losing the whole
                            // attention channel to it. The usage state is
                            // NOT marked yielding here; the row stays "shows
                            // after a Claude reply" since nothing was ever
                            // injected. Only if this retry also fails does
                            // the fail-open catch below run.
                            guard inject else { throw error }
                            settingsURL = try HookConfigWriter.write(paneID: id, attempt: thisSpawnAttempt, token: mintedToken, port: port, injectStatusLine: false, deliverHooks: true)
                        }
                        hookSettingsURL = settingsURL
                        writtenArguments = ["--settings", settingsURL.path]
                    case .codex:
                        // Inter-Session Messaging, Slice B: `deliverHooks:
                        // true` alongside `injectStatusLine`'s Claude
                        // counterpart above - every conversation-carrying
                        // pane registers the synchronous `/deliver` hooks.
                        writtenArguments = try HookConfigWriter.codexArguments(paneID: id, attempt: thisSpawnAttempt, token: mintedToken, port: port, deliverHooks: true)
                    case .hermes, .shell:
                        // Unreachable: `cli.supportsPerSpawnChannels` is
                        // `false` for `.hermes` and `.shell`.
                        writtenArguments = []
                    }
                    justWrittenHookConfigAttempt = thisSpawnAttempt
                    if onTokenMinted?(id, mintedToken) ?? true {
                        hookArguments = writtenArguments
                        spawnToken = mintedToken
                        // Inter-Session Messaging: registered alongside the
                        // hooks just above, in its own `do`/`catch` so an
                        // MCP-config failure never touches the hook channel
                        // already wired (row T4) - `hookChannelState` is
                        // untouched by anything in this inner block.
                        do {
                            switch cli {
                            case .claude:
                                messagingArguments = try MessagingConfigWriter.claudeArguments(paneID: id, attempt: thisSpawnAttempt, token: mintedToken, port: port)
                            case .codex:
                                messagingArguments = try MessagingConfigWriter.codexArguments(paneID: id, attempt: thisSpawnAttempt, token: mintedToken, port: port)
                            case .hermes, .shell:
                                // Unreachable: `cli.supportsPerSpawnChannels`
                                // is `false` for `.hermes` and `.shell`.
                                messagingArguments = []
                            }
                            messagingState = .available
                            messagingPort = port
                        } catch {
                            Log.session.error("PaneSession: MCP config write failed for \(self.identity.folderPath, privacy: .public), spawning WITHOUT MCP registration (costs only inter-session messaging): \(String(describing: error), privacy: .public)")
                            messagingState = .unavailable("\(error)")
                            messagingPort = nil
                        }
                    } else {
                        // Matrix row 7: an astronomically unlikely token
                        // collision - do not spawn with hook configuration
                        // whose events would be misattributed to another pane.
                        Log.session.error("PaneSession: hook token registration refused (collision) for \(self.identity.folderPath, privacy: .public); spawning without hook configuration")
                        hookChannelState = .unavailable("token registration refused")
                        messagingState = .unavailable("token registration refused")
                    }
                } catch {
                    Log.session.error("PaneSession: hook config write failed for \(self.identity.folderPath, privacy: .public), spawning WITHOUT hook configuration (costs only the attention feature): \(String(describing: error), privacy: .public)")
                    hookChannelState = .unavailable("\(error)")
                    messagingState = .unavailable("\(error)")
                }
            } else {
                hookChannelState = .unavailable("attention listener not ready")
                messagingState = .unavailable("attention listener not ready")
            }
        } else {
            // Pane Actions slice 3, property SP-T2's messaging counterpart:
            // a shell pane carries no conversation and is never addressable
            // (SP-13), so its messaging channel is not merely unavailable -
            // it does not apply at all.
            messagingState = .notApplicable
        }
        spawnAttempt = thisSpawnAttempt

        // Row LP8: the resolved executable's OWN parent directory goes on
        // the front of the child's `PATH`. For an npm-installed Codex that
        // directory is the nvm bin holding `node` alongside `codex`, and
        // without it the child dies at its `#!/usr/bin/env node` shebang
        // with nothing naming Node. `executablePath` is what preflight just
        // resolved, so this is KlassTerm's own value for this spawn, not
        // an inherited environment - see `ChildEnvironment.make`'s own doc
        // comment for why that distinction is load-bearing here.
        let executableDirectory = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
        // Rows T15/T16: `SHELL=` is set for a terminal pane only, and it is
        // the shell preflight actually resolved for THIS spawn - never
        // inherited from `ProcessInfo`.
        let environment = ChildEnvironment.make(
            homeDirectory: homeDirectory,
            // No `KLASSTERM_PANE_ID` for a CLI that does not receive
            // KlassTerm's environment (Hermes, SP-H9).
            paneID: cli.receivesKlassTermEnvironment ? id : nil,
            executableDirectory: executableDirectory,
            shellPath: cli == .shell ? executablePath : nil,
            userVariables: ClaudeAutoCompactionPolicy.childUserVariables(userVariables, windowTokens: claudeWindowTokens),
            mcpSecretEntries: mcpSecretEntries
        )
        // SP-M8: the MCP element sits between the hook flags and the plan's
        // own arguments - for Claude, the element right after the (variadic)
        // `--mcp-config` path must start with `--` so it is never swallowed
        // as a second config file (M1); for Codex, every `-c` flag must
        // precede `resume` (F12).
        let request = ChildSpawnRequest(
            executablePath: executablePath,
            // Inter-Session Messaging, row M11, merged with MCP Server
            // Definitions' SP-M8: KlassTerm's own peer-messaging config is a
            // SECOND `--mcp-config <path>` (Claude) or its own `-c
            // mcp_servers.klassterm.*` pairs (Codex), after the user's MCP
            // servers and before the plan's flags. Measured 2026-09-25 against
            // Claude Code 2.1.280: two repeated `--mcp-config` flags are both
            // read (a missing file in either position is rejected) and both
            // files' servers are registered; each path is followed by an
            // element starting with `--`, so neither is swallowed as an extra
            // config file (M1). `klassterm` is reserved as a user server name
            // (`MCPServerValidation.reservedServerName`), so the two never
            // collide. The optional Codex isolation/compaction segment follows
            // messaging and the Codex network access pair follows that, sharing its
            // single `--no-daemon`, so every `-c` pair still precedes `resume` (F12). The Claude
            // `--autocompact <n>` pair follows the last `--mcp-config <path>` and
            // starts with `--`, so M1 holds.
            arguments: hookArguments + mcpServerArguments + messagingArguments + codexAutoCompactionArguments + codexNetworkAccessArguments + claudeAutoCompactionArguments + plan.arguments,
            environment: environment,
            workingDirectory: identity.folderPath,
            initialWindowSize: currentWindowSize()
        )

        switch port.start(request) {
        case .started(let generation, let pid, _):
            // Transition 9: generation advances HERE ONLY.
            //
            // This is assigned only after `port.start(_:)` RETURNS, so a
            // termination delivered DURING `start(_:)` would arrive while
            // `self.generation` still holds the previous value and get
            // dropped by `handleTermination`'s superseded-generation guard
            // as a result, leaving this session showing `.running` forever
            // for a child that already died. Unreachable today because
            // everything here is serialized on the main queue - but
            // SwiftTerm's own comment at `LocalProcess.swift:513-518` warns
            // that its exit handler can be invoked synchronously from
            // `activate()`, so this goes live the moment a future
            // `ChildProcessPort` conformer ever dispatches a termination
            // off-main.
            self.generation = generation
            state = .running
            if cli == .codex {
                codexSessionIndexPath = attemptedCodexSessionIndexPath
                launchedCodexNetworkAccess = attemptedCodexNetworkAccess
                // ChildEnvironment produces NAME=value entries. Split only
                // at the first equals; later equals and trailing data are
                // part of the value, including credentials. Queue does not
                // launch injected MCP servers, so their generated secrets
                // are deliberately excluded from this volatile snapshot.
                var queueEnvironment: [String: String] = [:]
                for entry in request.environment {
                    guard let equals = entry.firstIndex(of: "=") else { continue }
                    let name = String(entry[..<equals])
                    guard !name.hasPrefix("KLASSTERM_MCP_SECRET_") else { continue }
                    queueEnvironment[name] = String(entry[entry.index(after: equals)...])
                }
                codexPeerQueueContext = CodexPeerQueueContext(
                    executablePath: request.executablePath,
                    workingDirectory: request.workingDirectory,
                    environment: queueEnvironment
                )
            }
            // The resume-failure classification's anchor (D3, property
            // P13). Set only HERE, alongside `generation` - a spawn that
            // never actually started produces no termination event to
            // classify, so these two must never lag behind each other.
            spawnedAt = Date()
            draftSequenceAtSpawn = draftKeystrokeSequence
            // `plan.mode`, not `plan`: `CLILaunchPlan` became a struct at
            // the Codex slice and the two cases moved onto its nested
            // `Mode`. Still an exhaustive two-way branch over that enum,
            // which is what this classification needs, and still
            // CLI-agnostic - a `.codex` `.resume` plan is a resume by the
            // same reading, and V-CX5 measured that `codex resume
            // <unknown-uuid>` hard-exits 1 (raw wait status 256) rather
            // than opening a picker, so the heuristic at
            // `handleTermination` classifies it with no new mechanism.
            if case .resume = plan.mode {
                lastLaunchWasResume = true
            } else {
                lastLaunchWasResume = false
            }
            applyWindowSize(context: "post-spawn", force: true)
            // Matrix row 30: the PREVIOUS attempt's config directory is
            // removed only now that THIS spawn is confirmed - never
            // earlier, so a restart never has a window with neither
            // config valid. `armHookHandshake()` starts the 20s deadline
            // for THIS attempt's own channel (plan section 1.3).
            if let justWrittenHookConfigAttempt {
                if let previous = lastWrittenHookConfigAttempt, previous != justWrittenHookConfigAttempt {
                    HookConfigWriter.remove(paneID: id, attempt: previous)
                }
                lastWrittenHookConfigAttempt = justWrittenHookConfigAttempt
                // Arm the handshake ONLY when the config was actually wired
                // into the child (`--settings` for `.claude`, `-c` flags for
                // `.codex`). `justWrittenHookConfigAttempt` is set as soon as
                // the FILE is written, which happens before the
                // token-registration outcome is known, so it is the wrong
                // condition to gate on. On a refused registration (matrix row
                // 7) the file exists but the child was never told about it, so
                // no hook can ever arrive: arming here would overwrite the
                // deliberate `.unavailable("token registration refused")` with
                // `.awaitingHandshake`, badge the pane as merely waiting for
                // up to 20 seconds, and then replace the known reason with the
                // vaguer `.silent`. `hookArguments` is non-empty only on the
                // path that actually passed hook configuration to the child.
                if !hookArguments.isEmpty {
                    armHookHandshake()
                }
            }
            Log.session.info("PaneSession: spawned generation \(generation, privacy: .public) pid \(pid, privacy: .public) for \(self.identity.folderPath, privacy: .public) via \(String(describing: plan), privacy: .public)")
        case .alreadyRunning:
            // Invariant 1: silent no-op over a live child - no state write.
            // Do NOT write `.running` here: this outcome means a spawn did
            // not happen, and describing one that did not happen is exactly
            // what invariant 1 forbids.
            Log.session.error("PaneSession: attemptSpawn called while a child is already running for \(self.identity.folderPath, privacy: .public)")
            // This branch is unreachable with `SwiftTermChildProcessPort`,
            // the only production conformer: its `processTerminated`
            // clears `liveGeneration` before forwarding a termination to
            // this session, so `isRunning` is already false by the time
            // the `.restart` respawn hop calls back into `attemptSpawn()`.
            // Reaching `.alreadyRunning` here therefore means some
            // `ChildProcessPort` conformer broke that contract by
            // reporting a live child immediately after delivering that
            // same generation's own termination. No recovery is attempted:
            // the port's live process, whatever generation it actually is,
            // is by definition NOT the generation whose termination just
            // landed, so there is no correct generation left for this
            // session to re-arm a watchdog against or signal - doing so
            // was the "signal a pid this session's generation does not
            // own" hazard the generation gate exists to prevent, only one
            // hop downstream. A session that reaches this branch while
            // `.terminating` is left parked there; that is accepted, not
            // fixed, because there is nothing correct left to do.
            discardUnconfirmedHookConfig(justWrittenHookConfigAttempt: justWrittenHookConfigAttempt)
        case .forkFailed:
            state = .preflightFailed(reason: "forkpty failed: \(executablePath)")
            discardUnconfirmedHookConfig(justWrittenHookConfigAttempt: justWrittenHookConfigAttempt)
        case .refusedUnderTestHost:
            state = .preflightFailed(reason: "spawn refused: running under the test host")
            discardUnconfirmedHookConfig(justWrittenHookConfigAttempt: justWrittenHookConfigAttempt)
        }
    }

    // MARK: - Winsize

    /// Gated on `port.isRunning && port.childFileDescriptor >= 0`, not on a
    /// running flag alone: `childStopped()` clears `running` but not
    /// `childfd`, so a stale fd from a natural exit must not be ioctl'd.
    ///
    /// `force` (design note 5.4): when `true` (the default, and what every
    /// pre-P1 call site - including direct test calls that predate this
    /// parameter and assume unconditional application - relies on), the
    /// ioctl always runs, matching this method's original always-apply
    /// contract. Only the two high-frequency triggers that can fire
    /// repeatedly for an unchanged grid size pass `force: false` explicitly:
    /// the geometry broadcast (`applyGeometry(size:)`'s `.running` case) and
    /// `TerminalViewDelegate.sizeChanged` - both would otherwise re-ioctl on
    /// every layout tick even when nothing about the grid actually changed,
    /// which is safe to skip since nothing about the pty changes either.
    /// `attach` and `post-spawn` pass `force: true` explicitly anyway, for
    /// the same reason the default is `true`: a session detached at one
    /// size and reattached at the same size still needs the ioctl actually
    /// re-asserted against the (possibly different) underlying pty fd, and a
    /// freshly spawned child has no `lastWindowSize` to compare against yet
    /// regardless.
    func applyWindowSize(context: String, force: Bool = true) {
        guard port.isRunning, port.childFileDescriptor >= 0 else { return }
        let size = currentWindowSize()
        if !force, let lastWindowSize, lastWindowSize.cols == Int(size.ws_col), lastWindowSize.rows == Int(size.ws_row) {
            return
        }
        let result = port.setWindowSize(size)
        // Only record on success: a failed ioctl must not update the status
        // line with a size that was never actually applied to the pty.
        if result == 0 {
            lastWindowSize = (cols: Int(size.ws_col), rows: Int(size.ws_row))
        }
        Log.session.info("PaneSession: winsize [\(context, privacy: .public)] cols=\(size.ws_col, privacy: .public) rows=\(size.ws_row, privacy: .public) xpixel=\(size.ws_xpixel, privacy: .public) ypixel=\(size.ws_ypixel, privacy: .public) ioctlResult=\(result, privacy: .public)")
    }

    /// `getWindowSize()` cannot be copied from `LocalProcessTerminalView`:
    /// `cellDimension` is `internal` to SwiftTerm, invisible outside the
    /// package even to an `open` subclass. Rows/cols come from the public
    /// `Terminal`; the pixel fields are advisory device pixels (not points -
    /// a quirk of the upstream implementation, not a bug to "fix" here).
    private func currentWindowSize() -> winsize {
        let terminal = terminalView.getTerminal()
        let scale = terminalView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        var size = winsize()
        size.ws_col = UInt16(clamping: terminal.cols)
        size.ws_row = UInt16(clamping: terminal.rows)
        size.ws_xpixel = UInt16(clamping: Int(terminalView.bounds.width * scale))
        size.ws_ypixel = UInt16(clamping: Int(terminalView.bounds.height * scale))
        return size
    }

    private func signalGroup(_ signal: Int32) -> Int32 {
        port.signalProcessGroup(signal)
    }

    /// The one place `state` is ever set to `.closed` - called from every
    /// site that used to write `state = .closed` directly, so
    /// `onDidClose(id)` fires exactly once per session no matter which of
    /// the three closing paths (an idle-state `close()`, the termination
    /// delivery for an intentional close, or application quit) got there.
    /// `PaneWorkspace` is this callback's one consumer: it is what lets the
    /// workspace retire a session from `panes` without polling `state` from
    /// the outside.
    ///
    /// **P3's final hook-config cleanup lives here.** `retireActiveHookToken()`
    /// alone (already called by `handleTermination` for every path that
    /// reaches THIS via a real termination) is redundant-but-harmless here;
    /// what this method ALONE does is remove the on-disk config directory
    /// (`lastWrittenHookConfigAttempt`) - a `.closed` pane has no future
    /// spawn coming that would otherwise remove it (matrix row 30's
    /// deferred-removal only applies to a RESTART, which never reaches
    /// `markClosed()`).
    private func markClosed() {
        retireActiveHookToken()
        if let lastWrittenHookConfigAttempt {
            HookConfigWriter.remove(paneID: id, attempt: lastWrittenHookConfigAttempt)
            self.lastWrittenHookConfigAttempt = nil
        }
        state = .closed
        onDidClose?(id)
    }

    // MARK: - Bytes out: the three-way send split (P5.1)

    /// Inter-Session Messaging, Slice C: when the human last typed into this
    /// pane (any key), stamped by `sendFromKeyboard` only (never a
    /// programmatic write or an emulator report). Auto-deliver's 10 s quiet
    /// period reads it.
    @ObservationIgnored private(set) var lastKeystrokeAt: Date?

    /// When the human last typed a keystroke that can leave unsent composer
    /// text (`ComposerKeystroke.isDraft`); `nil` until one has. Never
    /// cleared: a later draft key supersedes it and a submitted prompt makes
    /// it moot. The peer-release draft check and `unsentNudge` read this;
    /// `lastKeystrokeAt` drives only the quiet period.
    @ObservationIgnored private(set) var draftKeystrokeAt: Date?

    /// How many slices `sendFromKeyboard` has sent (never a programmatic
    /// write or an emulator report). Monotonic (wrapping), compared for
    /// inequality only: a clock-free signal that the human typed anything,
    /// including a lone Return or Shift-Tab that leaves `draftKeystrokeAt`
    /// untouched.
    @ObservationIgnored private(set) var keystrokeCount: UInt64 = 0

    /// How many draft keystrokes (`ComposerKeystroke.isDraft`) `sendFromKeyboard`
    /// has seen. A clock-free counter, never touched by a programmatic write
    /// or an emulator report. The peer-release draft check compares it with
    /// the spawn baseline and the submit acknowledgement.
    @ObservationIgnored private(set) var draftKeystrokeSequence: UInt64 = 0

    /// `draftKeystrokeSequence` at the newest keyboard submit key (a lone
    /// Return, legacy or kitty), for every CLI; `nil` until one has been
    /// typed. A submitted prompt acknowledges draft keystrokes only up to
    /// this value, so keys typed after the Return stay a possible draft.
    @ObservationIgnored private(set) var submitBoundaryDraftSequence: UInt64?

    /// `draftKeystrokeSequence` when the current spawn started (stamped
    /// beside `spawnedAt`); `nil` before the first spawn.
    @ObservationIgnored private(set) var draftSequenceAtSpawn: UInt64?

    /// A real keystroke (user input: `keyDown`, the kitty path, `insertText`
    /// and paste, alt-screen scroll-as-arrows - everything that reaches
    /// `AppleTerminalView.send(data:)`). Discharges `.keystroke`, then
    /// writes. `internal`, not `private`: `PaneSession+TerminalViewDelegate
    /// .swift`'s `send(source:data:)` forwards here rather than calling
    /// `port.send(data:)` directly, purely so this can be tested - the
    /// delegate callback itself names `TerminalView`, which no test file
    /// imports, so a test can only reach this path by calling this method.
    ///
    /// Formerly `sendToChild(_:)`, deleted rather than aliased at P5.1: an
    /// alias would be exactly the undiscriminated door the split closes.
    func sendFromKeyboard(_ slice: ArraySlice<UInt8>) {
        // Typing into a pane is the strongest available evidence the user is
        // actually attending to it, so it discharges (added 2026-09-06,
        // replacing `AttentionCenter.route`'s proactive discharge - see that
        // method's comment for why merely being SELECTED is not evidence).
        // Answering a permission prompt necessarily comes through here, so
        // the badge clears on the keystroke that resolves it rather than
        // lingering. Cheap per keystroke: `dischargeAttention(reason:)`
        // writes `attentionSignal` only when the value actually changes.
        dischargeAttention(reason: .keystroke)
        noteInterruptKeystroke(slice)
        let now = Date()
        lastKeystrokeAt = now
        keystrokeCount &+= 1
        let kind = ComposerKeystroke.classify(slice)
        if ComposerKeystroke.isDraft(slice, cli: cli) {
            draftKeystrokeAt = now
            draftKeystrokeSequence &+= 1
        } else if cli == .claude {
            // Only a Claude pane exempts any key, so reaching here means a
            // lone Return or Shift-Tab. Kind only, never the bytes: this
            // shows which encodings Claude Code actually sends.
            Log.attention.debug("PaneSession: non-draft keystroke kind \(String(describing: kind), privacy: .public) pane \(self.id.rawValue.uuidString, privacy: .public)")
        }
        // Increment first (above) so a Codex Return, which counts as a draft
        // key, is inside its own boundary.
        if kind == .submit {
            submitBoundaryDraftSequence = draftKeystrokeSequence
        }
        port.send(data: slice)
    }

    /// A lone Ctrl-C (`0x03`) or Esc (`0x1b`) typed into a `.claude` pane
    /// mid-turn ends the turn for attention purposes: Claude Code fires no
    /// hook on an interrupt (measured, see `PaneAttentionSignal
    /// .interrupted()`). This reads the user's own keystroke, never the
    /// child's output, so Rule 2 is untouched. Amendment 2 (D12): one key
    /// event per slice, in exactly these forms. Legacy: `0x1b`, `0x03`. Kitty
    /// (what a pane sees under Claude Code's `>1u`/`>5u`): Esc `ESC[27u` or
    /// with Caps Lock `ESC[27;65u`; Ctrl-C `ESC[99;5u` or with Caps Lock
    /// `ESC[99;69u`, optionally with a base-layout alternate `99::B` where
    /// `B` is 1 to 3 digits with no leading zero. Any other modifier, event
    /// type, trailing byte or longer form is not an interrupt, so an arrow
    /// key or Option-chord (also starting `0x1b`) never counts. Exact byte
    /// matching, no allocation, at most 13 bytes. Codex and shell panes are
    /// excluded (Codex's interrupt behaviour is unmeasured; a shell has no
    /// turns).
    static func isInterruptKeystroke(_ slice: ArraySlice<UInt8>) -> Bool {
        if slice.count == 1 { return slice.first == 0x03 || slice.first == 0x1b }
        guard slice.count <= 13 else { return false }
        var index = slice.startIndex
        let end = slice.endIndex
        func take(_ byte: UInt8) -> Bool {
            guard index < end, slice[index] == byte else { return false }
            index += 1
            return true
        }
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        guard take(0x1b), take(0x5b) else { return false }
        if take(0x32) {
            // Esc: 27, optionally `;65` (Caps Lock).
            guard take(0x37) else { return false }
            if take(0x3b) {
                guard take(0x36), take(0x35) else { return false }
            }
        } else if take(0x39) {
            // Ctrl-C: 99, optional `::B`, then `;5` or `;69`.
            guard take(0x39) else { return false }
            if take(0x3a) {
                guard take(0x3a), index < end, slice[index] >= 0x31, slice[index] <= 0x39 else { return false }
                index += 1
                var digits = 1
                while digits < 3, index < end, isDigit(slice[index]) {
                    index += 1
                    digits += 1
                }
            }
            guard take(0x3b) else { return false }
            if !take(0x35) {
                guard take(0x36), take(0x39) else { return false }
            }
        } else {
            return false
        }
        return take(0x75) && index == end
    }

    private func noteInterruptKeystroke(_ slice: ArraySlice<UInt8>) {
        guard cli == .claude, Self.isInterruptKeystroke(slice),
              attentionSignal.activePromptID != nil || attentionSignal.unendedStaleTurn != nil else { return }
        // Background Agent Attention, A21 (UNVERIFIED survival, [I] - the
        // plan carries this as an inference, not a measured fact): a
        // background agent this signal already tracks is NOT cleared here.
        // `PaneAttentionSignal.interrupted()` only clears the main turn, so
        // a pane with a running agent stays `.working` through the
        // interrupt and a second lone Esc/Ctrl-C with only the agent
        // running is a no-op (the guard above requires `activePromptID !=
        // nil`, which the first interrupt already cleared).
        attentionSignal = attentionSignal.interrupted()
        let form = slice.count == 1 ? "legacy" : "kitty"
        Log.attention.debug("PaneSession: interrupt form \(form, privacy: .public) pane \(self.id.rawValue.uuidString, privacy: .public)")
        Log.attention.info("PaneSession: interrupt keystroke; turn no longer working for \(self.identity.folderPath, privacy: .public)")
    }

    /// Programmatic injection: raw bytes, written to the child exactly as
    /// given - **not** a bracketed paste (corrected 2026-09-25, Inter-Session
    /// Messaging finding 2; this comment used to say "bracketed paste, P8's
    /// `Workstream_send`", which was wrong on both counts - nothing here
    /// brackets anything, and the peer-messaging feature that uses this is
    /// P7, not P8). Writes only, never discharges. Its only caller is
    /// release (`PaneWorkspace.releasePeerMessages` and its CR
    /// continuation), passing only `PeerMessageText.releaseNudge`'s bytes or
    /// a bare `"\r"` - never peer message content itself, which would
    /// otherwise make peer text a user turn (SP-2).
    /// **A file/link/text drop is deliberately not a caller of this**, even
    /// though it can itself be bracketed paste: it is a human gesture, not
    /// a programmatic one, and travels the keyboard funnel exactly as
    /// Cmd-V does (`KlassTermTerminalView.deliverPaneDrop(_:)`, by way of
    /// the public `AppleTerminalView.send(data:)`), discharging attention
    /// the same way.
    func sendProgrammatically(_ slice: ArraySlice<UInt8>) {
        port.send(data: slice)
    }

    /// The terminal emulator answering the child on its own behalf: focus
    /// reports (`ESC[I`, measured to travel this path once per pane
    /// arrival), mouse reports, device-attribute responses. Writes only,
    /// never discharges - none of it is evidence a human is attending to the
    /// pane. Called by `KlassTermTerminalView.send(source:data:)` (by way
    /// of `dispatchEmulatorReport(_:fallback:)`, that override's whole
    /// decision minus the untestable `super.send` line - see that type's
    /// own doc comment).
    ///
    /// **This is hardening, not a defect fix (amendment 1, section E.1).**
    /// The measured common case (row A18) is a no-op here for a different
    /// reason: a rail click discharges `.selected` BEFORE the view becomes
    /// first responder, so the focus-in this method delivers always lands
    /// on an already-clear signal. What this method actually closes is
    /// unmeasured: a focus-in following a sheet dismissal with no
    /// intervening selection (row A31), and any device response arriving
    /// while a badge is up (row A32, unenumerable - it depends on when
    /// Claude Code's own binary queries its terminal, not on anything in
    /// this app or in SwiftTerm).
    func sendEmulatorReport(_ slice: ArraySlice<UInt8>) {
        port.send(data: slice)
    }

    // MARK: - Termination handling

    /// **`processTerminated` is delivered before `LocalProcess.childStopped()`
    /// runs.** Do not read `port.isRunning` here in either direction, and
    /// the `.restart` branch below must not spawn synchronously - it hops
    /// one turn of the main queue so the port's own teardown has completed
    /// first (invariant 3).
    private func handleTermination(generation terminatedGeneration: Int, rawWaitStatus: Int32?) {
        guard terminatedGeneration == generation else {
            // Invariant 4: a termination belonging to a generation this
            // session no longer considers current is dropped, not acted on.
            Log.session.info("PaneSession: dropping termination for superseded generation \(terminatedGeneration, privacy: .public) (current \(self.generation, privacy: .public))")
            return
        }

        terminationWatchdog?.cancel()
        terminationWatchdog = nil

        // P3: this generation's hook token is retired the moment we know
        // its process ended - in-memory only; the on-disk config FILE stays
        // (matrix row 30) until either a future spawn's `.started` branch
        // removes it (a restart) or `markClosed()` does (a genuine final
        // close, which never runs for the `.restart` branch below - this is
        // what makes retiring the TOKEN here, unconditionally, necessary
        // rather than redundant).
        retireActiveHookToken()

        switch state {
        case .terminating(let intent):
            switch intent {
            case .close:
                if let rawWaitStatus {
                    if rawWaitStatus == 0 {
                        // THE WNOHANG-ZERO CAVEAT: `waitpid`'s `WNOHANG`
                        // means a not-yet-reapable child also yields status
                        // 0, indistinguishable from a genuine clean exit. A
                        // status-0 exit arriving right after this app
                        // signalled the group is the suspicious case - log
                        // it as such rather than rendering it as a plain
                        // clean exit.
                        Log.session.notice("PaneSession: generation \(terminatedGeneration, privacy: .public) reported wait status 0 immediately after being signalled to close")
                    }
                    Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) closed, \(WaitStatus.describe(rawWaitStatus), privacy: .public)")
                } else {
                    Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) closed with an IO error (nil wait status)")
                }
                markClosed()
            case .restart:
                Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) terminated for restart; respawning on the next main-queue turn")
                // Invariant 3: NEVER synchronous. This hop is what lets
                // `LocalProcess`'s own post-delegate teardown finish first.
                //
                // Amendment 4 finding 1: in that gap - after this arm runs,
                // before the queued task does - `stop()`/`close()` can
                // rewrite the intent to `.stop`/`.close` in place (no child
                // exists yet, so neither sends a signal or arms a watchdog).
                // Re-read the state when the task actually runs and dispatch
                // on whatever intent is current, never the `.restart` this
                // arm was entered under - otherwise a stop or close landing
                // in the gap is silently overridden by an unconditional
                // respawn (SP-1'c for the stop case; a zombied, rail-less
                // child for the close case, the exact class Rule 1's
                // retention paragraph exists to prevent). Any OTHER state at
                // task time means someone else already resolved the session
                // (a quit sets `.closed`, for example), so the task does
                // nothing.
                restartTaskForTesting = Task { @MainActor [weak self] in
                    guard let self, case .terminating(let intent) = self.state else { return }
                    switch intent {
                    case .restart:
                        self.attemptSpawn()
                    case .stop:
                        self.state = .dormant
                    case .close:
                        self.markClosed()
                    }
                }
            case .stop:
                // Amendment 1 section 2.1/row K4: land `.dormant`, keeping
                // the row and session id - never `markClosed()`, and never
                // a respawn. The on-disk hook config file is left in place
                // (the restart shape, matrix row 30): a future spawn's
                // `.started` branch removes it, not this arm.
                Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) terminated for stop; landing dormant")
                state = .dormant
            }
        case .running:
            // The child exited or errored on its own, not from a
            // close/restart this session initiated.
            //
            // P2 D3/property P13: classify a `.resume`-intent generation
            // that exited non-zero within `resumeFailureWindow` of its own
            // spawn as `.resumeFailed`, rather than an ordinary `.exited` -
            // this is the ONLY way a stale/deleted `claudeSessionId` ever
            // becomes visible, since Rule 2 forbids reading the child's
            // output to look for the error text directly. A ZERO wait
            // status is deliberately excluded even within the window (a
            // clean, fast exit is not a resume failure by any reading), and
            // so is a `nil` wait status (an IO error is a different failure
            // shape, not this one). Stated as the heuristic it is
            // (`resumeFailureWindow`'s own doc comment): misclassification
            // in either direction only changes which of two banners
            // appears, and both offer a route forward.
            if lastLaunchWasResume,
               let claudeSessionID,
               let rawWaitStatus, rawWaitStatus != 0,
               let spawnedAt, Date().timeIntervalSince(spawnedAt) < Self.resumeFailureWindow {
                state = .resumeFailed(sessionID: claudeSessionID, rawWaitStatus: rawWaitStatus)
                Log.session.error("PaneSession: generation \(terminatedGeneration, privacy: .public) looks like a failed --resume (exited \(WaitStatus.describe(rawWaitStatus), privacy: .public) within \(Self.resumeFailureWindow, privacy: .public)s of spawn) for \(self.identity.folderPath, privacy: .public)")
            } else if let rawWaitStatus {
                state = .exited(rawWaitStatus: rawWaitStatus)
                Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) exited, \(WaitStatus.describe(rawWaitStatus), privacy: .public)")
            } else {
                // Invariant 5: `exitCode == nil` is an IO error, not exit
                // status 0 - kept as its own case rather than folded in.
                state = .ioError
                Log.session.info("PaneSession: generation \(terminatedGeneration, privacy: .public) terminated with an IO error (nil wait status)")
            }
        default:
            // A termination arriving while `state` is anything else -
            // `.closed` above all - must not overwrite it. Reachable
            // today: `terminateForApplicationQuit()` sets `.closed` and
            // then sends `killpg(SIGTERM)`, which can kill the child fast
            // enough that the exit event is already enqueued on the main
            // queue before `LocalProcess.terminate()` cancels its own exit
            // monitor, so this can run after `.closed` is already current.
            // A bare `default:` that fell into the `.exited`/`.ioError`
            // branch above used to accept that write, which flipped
            // `.closed` back open and let `restart()` stop refusing
            // afterward - `.closed` is terminal by design (transition 21),
            // so this is logged and dropped instead.
            Log.session.error("PaneSession: dropping termination for generation \(terminatedGeneration, privacy: .public) delivered while state is \(String(describing: self.state), privacy: .public) (not running or terminating)")
        }
    }

    // MARK: - ChildProcessPortDelegate

    func childProcessPort(_ port: any ChildProcessPort, didReceive slice: ArraySlice<UInt8>) {
        // `bytesReceived` is `@ObservationIgnored` specifically so this
        // increment - on the PTY's own read cadence, potentially far faster
        // than any UI needs to redraw - never invalidates an observing view.
        bytesReceived += UInt64(slice.count)
        // Gated on the same `KlassTermPerfProbe` key as
        // `MainQueueLatencyProbe`, and a no-op check (not a `UserDefaults`
        // read) on every other launch - see `perfProbeEnabled`'s own doc
        // comment. This is the section 8 measurement's only source for
        // "per-pane `bytesReceived` deltas"; without it that acceptance
        // input has nothing to read from (no UI, no log, no test).
        if perfProbeEnabled {
            Log.perf.debug("PaneSession: pane \(self.id.rawValue.uuidString, privacy: .public) received \(slice.count, privacy: .public) bytes, total \(self.bytesReceived, privacy: .public)")
        }
        // SwiftTerm 1.20.0 drops the local selection on every feed
        // (`feedPrepare()`, `Apple/AppleTerminalView.swift:2744`) and every
        // linefeed (`linefeed(source:)`, `Mac/MacTerminalView.swift:1176`)
        // whenever `allowMouseReporting` is true, so any output from the
        // child cleared a selection the user was making or had made.
        // Within a feed those two sites are the only readers of the flag,
        // and the feed runs synchronously on the main thread, so no mouse
        // handler can observe it flipped. Recheck both sites when upgrading
        // SwiftTerm.
        let reportsMouse = terminalView.allowMouseReporting
        terminalView.allowMouseReporting = false
        terminalView.feed(byteArray: slice)
        terminalView.allowMouseReporting = reportsMouse
    }

    func childProcessPort(
        _ port: any ChildProcessPort,
        didTerminateGeneration generation: Int,
        rawWaitStatus: Int32?
    ) {
        handleTermination(generation: generation, rawWaitStatus: rawWaitStatus)
    }

    func childProcessPortWindowSize(_ port: any ChildProcessPort) -> winsize {
        currentWindowSize()
    }

    // MARK: - Test-support accessors

    /// Internal, for tests: whether the geometry backstop `Task` is
    /// currently armed. Exists specifically so a test can prove
    /// `attach(to:)`'s `.idle` case actually calls `armGeometryBackstop()` -
    /// every test in this target otherwise calls `spawnBackstopFired()`
    /// directly, which proves the backstop's firing behaviour but nothing
    /// about whether anything ever arms it in the first place.
    var hasArmedGeometryBackstopForTesting: Bool {
        geometryBackstop != nil
    }

    /// Internal, for tests: whether `terminalView` currently has a
    /// superview. Computed from the view itself rather than a separately
    /// tracked flag, so it cannot drift from what `attach`/`detach` actually
    /// did.
    var isTerminalViewAttachedForTesting: Bool {
        terminalView.superview != nil
    }

    /// Internal, for tests: the terminal's current grid size, read the same
    /// way `currentWindowSize()` does.
    var gridSizeForTesting: (cols: Int, rows: Int) {
        let terminal = terminalView.getTerminal()
        return (cols: terminal.cols, rows: terminal.rows)
    }

    /// Internal, for tests: the buffer's first row rendered as text, so a
    /// test can assert on bytes fed through `didReceive` without
    /// `KlassTermTests` needing `import SwiftTerm` to read `BufferLine`
    /// itself.
    var visibleFirstLineForTesting: String {
        guard let line = terminalView.getTerminal().getLine(row: 0) else { return "" }
        return line.translateToString(trimRight: true)
    }

    /// Internal, for tests: one buffer row rendered as text, addressed by
    /// BUFFER-ABSOLUTE row via `Terminal.bufferLine(atRow:)` - row 0 is the
    /// very first row ever written, not the current viewport's row 0.
    /// Unlike `visibleFirstLineForTesting`'s `getLine(row: 0)`, which is
    /// bounded to `[0, rows)` (the currently VISIBLE window only) and
    /// cannot reach content that has scrolled off, this is what a
    /// "scrollback survives a detach/reattach" test needs: proof that a row
    /// is still there after the buffer is no longer on screen, not just
    /// that the viewport's own row 0 is.
    func lineTextForTesting(row: Int) -> String {
        guard let line = terminalView.getTerminal().bufferLine(atRow: row) else { return "" }
        return line.translateToString(trimRight: true)
    }

    /// Internal, for tests: the buffer's CURRENT total line count
    /// (scrollback plus viewport), so a test can pick a valid last row to
    /// assert against rather than guessing one. Derived from
    /// `Terminal.getBufferAsData()` - the one public SwiftTerm API that
    /// already walks the full line range internally - by counting the
    /// newline byte it appends after every row, since `Buffer.lines.count`
    /// itself is `internal` to the SwiftTerm module and unreachable from
    /// here.
    var bufferLineCountForTesting: Int {
        terminalView.getTerminal().getBufferAsData().reduce(0) { count, byte in
            byte == 0x0a ? count + 1 : count
        }
    }
}
