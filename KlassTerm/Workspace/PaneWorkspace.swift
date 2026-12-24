import AppKit
import Foundation
import Observation
import os

nonisolated enum WorkstreamQuickPaneOutcome: Equatable, Sendable {
    case opened(PaneID)
    case refusedWorkstreamGone
    case refusedNotHostedHere
    case refusedNoDefault
    case refusedProjectGone
    case refusedFolderMissing(String)
    case openFailed(String)
}

/// Owns every live `PaneSession` in the app - the multi-pane replacement for
/// P1's single-session `ConsoleModel` (deleted). See the P1 design note's
/// section 6 for the full ownership diagram; the short version: `panes` and
/// `closingPanes` are the ONLY strong references to a `PaneSession` anywhere
/// in the app, views hold none, and selection is a value
/// (`selectedPaneID`) the rail writes through `select(id:)`/`selectPane(...)`
/// rather than a session reference any view could hold onto past this
/// workspace's own bookkeeping.
///
/// `init` is deliberately cheap and non-throwing - see `ConsoleModel`'s old
/// header comment for why. P5.1 moved the live cause: `PaneWorkspace` is no
/// longer a `KlassTermApp` `@State` default value; it is
/// `KlassTermAppDelegate`'s `override convenience init() { self.init(workspace:
/// PaneWorkspace()) }`, which `@NSApplicationDelegateAdaptor` requires to be
/// non-throwing and which SwiftUI does not document as being called
/// exactly once -
/// the same "may re-evaluate, discard every result but the first" hazard,
/// one level up. P2's ONE
/// documented exception to "no real work in init": `database` opens (or
/// degrades to an in-memory fallback) synchronously in the initializer body
/// - see `init`'s own doc comment for why. Loading rows into `registry`/
/// `workstreams` and restoring every persisted pane as `.dormant` (D3's
/// two-phase restore - no spawn happens here) still happens in
/// `bootstrap()`, called once from `ConsoleRootView.onAppear`.
@MainActor
@Observable
final class PaneWorkspace {
    let registry: ProjectRegistry
    @ObservationIgnored private var railProjectChoiceCache: (
        projects: [ProjectRecord], localeIdentifier: String, choices: [WorkstreamProjectChoice]
    )?

    /// P2: the workstream/pane row store - `WorkstreamRailView`'s source of
    /// workstream grouping, ordinals, and collapse state.
    let workstreams: WorkstreamRegistry

    /// Per-pane settings, read live for each Codex spawn.
    let codexAutoCompactionStore: any CodexAutoCompactionStore
    /// Per-pane settings, read live for each Claude spawn.
    let claudeAutoCompactionStore: any ClaudeAutoCompactionStore
    /// Per-pane Codex network access, read live for each Codex spawn.
    let codexNetworkAccessStore: any CodexNetworkAccessStore
    /// The app-wide default Codex panes set to Default follow.
    let codexNetworkAccessSettings: CodexNetworkAccessSettings
    @ObservationIgnored let sessionMCPRestartPreference: SessionMCPRestartPreference?

    /// P4: the worktree lifecycle's teardown-record store - `WorktreesSheet`'s
    /// source, and what `WorktreeTeardownCoordinator`/`WorktreeReconciler`
    /// read and write through. Loaded in `bootstrap()` next to `registry`/
    /// `workstreams`.
    let worktrees: WorktreeRegistry

    /// P2: the one open GRDB database both `registry` and `workstreams` read
    /// and write through. Held here (rather than only inside each store
    /// conformer) so `registryBanners` can surface `database.openWarning`
    /// as a THIRD, separate banner source alongside each registry's own
    /// `loadFailure`/`lastSaveError`.
    let database: KlassTermDatabase

    /// Pane Actions slice 4: global and per-project environment variables,
    /// applied to every pane kind at spawn through each session's
    /// `onNeedsUserEnvironment` (wired in `wire(_:)`), and edited from
    /// Settings > Environment.
    let environment: EnvironmentRegistry

    /// Pane Actions slice 7: console display profiles (font and size) and
    /// their global, per-project and per-window assignments.
    let displayProfiles: DisplayProfileRegistry

    /// P5.3: the window list, the hosting map, the open-window set and the
    /// ONE key-window fact (`WindowRegistry.keyWindowID`). Window awareness
    /// enters this class through `windows` and nowhere else (plan section
    /// 1.1, property S3.4). **AM-8, corrected 2026-09-13: this file's one
    /// `NSApp` use is `writeDockBadge()`'s Dock tile write
    /// (`NSApp.dockTile.badgeLabel`), which is not a window read** - checked
    /// by `LaunchWiringSourceScanTests`' T-AM-P16, not merely asserted here.
    let windows: WindowRegistry

    /// P5.3 (rows F4/F5/W13): the Dock badge's ONE writer. `nil` in
    /// production means the real `NSApp.dockTile.badgeLabel` write; `nil`
    /// under the test host means NO writer is installed at all (a real
    /// badge write during a test run would leave a badge on the developer's
    /// Dock). A test injects a recording closure. Driven by a
    /// re-registering `withObservationTracking` over
    /// `panesNeedingAttention.count` (row W14), never by a list of call
    /// sites.
    private let dockBadgeWriter: (@MainActor (String?) -> Void)?

    /// Pane Actions slice 2: the "Open in Finder" seam, in
    /// `dockBadgeWriter`'s shape. `nil` in production means the real
    /// Finder reveal; `nil` under the test host means NO reveal at all. A
    /// test injects a recording closure; its `Bool` is whether the reveal
    /// succeeded.
    private let folderRevealer: (@MainActor (String) -> Bool)?

    /// Ordered, append-only + remove-by-id. NEVER sorted by state,
    /// attention, name, or recency. UNLIKE P1, this is no longer the rail's
    /// own ordering source - `WorkstreamRailView` renders by iterating
    /// `workstreams.workstreams` then `workstreams.panesByWorkstream[id]` (the
    /// per-workstream-ordinal source of truth) and resolving each
    /// `PaneRecord.id` to the live `PaneSession` here. `visiblePanes` below
    /// is the ordinal space Cmd-1...Cmd-9 actually select over - THIS array
    /// exists to answer "does a live session for this id exist" and "every
    /// live session, for iteration" (quit sweep, geometry broadcast,
    /// branch refresh), where order does not matter.
    private(set) var panes: [PaneSession] = []

    /// API-chat runtimes deliberately live beside terminal sessions: the
    /// existing terminal collection remains the source for PTY operations.
    private(set) var apiChatPanes: [PaneID: APIChatSession] = [:]
    private var apiChatRecoveryFailure: String?
    private var apiChatRestoreFailures: [PaneID: String] = [:]

    /// Provider configuration and durable conversation storage are owned by
    /// the workspace so restored chat panes use the same credential boundary
    /// as newly opened ones.
    let aiProviders: AIProviderRegistry
    /// MCP Server Definitions (plan section 5.10): every MCP server
    /// definition, resolved per spawn. Read by `KlassTermApp` for Settings.
    let mcpServers: MCPServerRegistry
    /// MCP Server Definitions, R33/R34: reads one Codex `config.toml`
    /// candidate for the clash scan. `nil` from the caller means a bounded
    /// `FileManager` read outside the test host and no read at all under
    /// it (the Codex title reader precedent) - see `readCodexConfig(_:)`.
    private let codexConfigReader: ((String) -> Data?)?
    /// Amendment 1 finding 5: `nil` means
    /// `FileManager.default.homeDirectoryForCurrentUser.path`.
    private let mcpHomeDirectory: String?
    private let apiChatStore: any APIChatStore
    private let apiChatClient: APIChatClient

    /// Signalled but not yet reaped - see `closePane(id:)`'s header comment
    /// for the retention invariant this exists to satisfy. Not exposed
    /// directly; `closingPaneIDsForTesting`/`sessionForTesting(id:)` below
    /// are the test seam.
    private var closingPanes: [PaneID: PaneSession] = [:]

    /// Per-pane 10 s backstop tasks, keyed the same as `closingPanes` -
    /// cancelled the moment a session in `closingPanes` reports `.closed`
    /// (`handleSessionDidClose(id:)`), or fires on its own and force-drops
    /// the reference if a termination never arrives (recovery matrix: "a
    /// closing pane's termination never arrives").
    private var closingBackstops: [PaneID: Task<Void, Never>] = [:]

    /// P4, design decision D3: a worktree teardown requested alongside a
    /// pane close, held here until the pane's death is CONFIRMED
    /// (`handleSessionDidClose(id:)`/`closingBackstopFired(id:)`) - never
    /// fired in parallel with the close itself. See `WorktreeTeardownRequest`'s
    /// own doc comment.
    private var pendingTeardowns: [PaneID: WorktreeTeardownRequest] = [:]

    /// P4a: one in-flight teardown `Task` per worktree, keyed the same way
    /// `closingBackstops` keys pane closes - the entry is inserted before
    /// `performTeardown`/`retryTeardown`'s body runs and removed once it
    /// finishes, so a SECOND call for the same worktree (the close-drain
    /// path racing the Worktrees sheet's "Retry Teardown", or two rapid
    /// sheet clicks) can see one already running and refuse
    /// (`.teardownAlreadyInFlight`, row 49) instead of racing it. Each
    /// task's actual `TeardownOutcome` is captured into a local `var` the
    /// closure mutates, matching the `Task<Void, Never>` shape.
    private var teardownTasks: [WorktreeID: Task<Void, Never>] = [:]

    var selectedPaneID: PaneID?

    /// The current pane-content rectangle's size, broadcast to every live
    /// session on every layout pass (`contentSizeDidChange(_:)`) - design
    /// note 5.4. `nil` until the first real layout has ever happened.
    ///
    /// **`@ObservationIgnored` is load-bearing**, for the same reason as
    /// `WindowRegistry.contentSizes` (see that property's own comment for
    /// the crash this prevents): it is written from inside AppKit's layout
    /// pass, where a tracked write invalidates a SwiftUI view mid-layout
    /// and `-[NSWindow _postWindowNeedsLayout]` raises. Engine state only,
    /// read by `openPane`'s seeding chain and `resumeWorkstream`; no view
    /// reads it.
    @ObservationIgnored
    private(set) var lastContentSize: CGSize?

    /// Both banners, never just one masking the other. `loadFailure` is
    /// cleared only by a successful `load()`, which nothing re-invokes
    /// during a session - so on a corrupt-quarantine or unreadable-registry
    /// launch it stays set for the app's whole lifetime. The previous
    /// `??` here meant that once `loadFailure` was set, `lastSaveError`
    /// (a DIFFERENT, ongoing problem - "nothing is being saved") could
    /// never surface at all: the user would see only the stale quarantine
    /// notice and never learn that every mutation afterward is silently not
    /// persisting.
    var registryBanners: [String] {
        [
            registry.loadFailure,
            registry.lastSaveError,
            workstreams.loadFailure,
            workstreams.lastSaveError,
            database.openWarning,
            lastPaneOpenFailure,
            apiChatRecoveryFailure,
            worktrees.loadFailure,
            worktrees.lastSaveError,
            lastTeardownFailure,
            // Pane Actions slice 4, coordinator decision 1: never carries a
            // variable name or value - see `EnvironmentRegistry.loadFailure`'s
            // own doc comment.
            environment.loadFailure,
            // MCP Server Definitions, R19/SP-M6: never names a server.
            mcpServers.loadFailure,
        ].compactMap { $0 }
    }

    /// F2 (P2 review): set by `openPane` when `workstreams.insertPane(...)`
    /// did not actually persist a row - a targeted banner naming that a PANE
    /// specifically was lost, which `workstreams.lastSaveError` alone does
    /// not say (it is folded into `registryBanners` above too, but its text
    /// is generic - "could not save pane: ..." - and does not tell the user
    /// their newly-opened pane was torn back down). `nil` on the ordinary
    /// path; never cleared automatically, matching every other banner here.
    private(set) var lastPaneOpenFailure: String?

    /// P4a amendment section A.3: **the ONE banner in `registryBanners`
    /// that HAS a clearer**, unlike every other one here. Set by
    /// `performTeardown`/`retryTeardown` on `.refused` and `.failed`, and
    /// by `closeDecision(forPaneClosing:)` on row 37 - `persistedMessage`
    /// plus "Open Manage Worktrees to retry." for a persistable refusal
    /// (`.failed` always is). Cleared by a successful `.removed` outcome
    /// for the SAME worktree, or by "Forget Record" on that row
    /// (`forgetWorktreeRecord(id:)`).
    ///
    /// **Why this one clears and the others never do**: every other banner
    /// here has no in-app remedy, so staleness costs nothing. This one
    /// names a remedy available right now (retry the teardown, or forget
    /// the record), and a banner that persists after the remedy has been
    /// taken trains the user to ignore banners generally.
    private(set) var lastTeardownFailure: String?
    /// Which worktree `lastTeardownFailure` is ABOUT - the clearer above
    /// needs this to know whether a given `.removed`/"Forget Record" is the
    /// SAME worktree the banner named, never any worktree's success.
    private var lastTeardownFailureWorktreeID: WorktreeID?

    /// UX-defect fix (P4a manual verification): `lastTeardownFailure` above
    /// is a WINDOW banner - `ConsoleRootView` renders it behind whichever
    /// sheet is open. A refusal from `WorktreesSheet`'s own "Remove
    /// Worktree…"/"Resume Teardown" therefore lands somewhere the user is
    /// not looking: the sheet stays open, the row's `teardownError` updates
    /// in a scrolling list, and the banner appears behind the sheet. That
    /// reads as success. This is a SECOND, sheet-scoped notice for exactly
    /// that gap - `WorktreesSheet` renders it pinned above its row list and
    /// scrolls the named row into view, so the refusal is visible without
    /// scrolling and without dismissing the sheet.
    ///
    /// Deliberately covers `.removed` too, not only refusals: "nothing
    /// visibly happened" was the defect underneath BOTH a missed refusal
    /// and an unconfirmed success (`WorktreesSheet` had no success feedback
    /// at all), so one pinned surface answers both rather than adding a
    /// second, differently-shaped mechanism for success alone.
    ///
    /// Scope: `.failed` (a step that genuinely ran and errored, as opposed
    /// to being refused before running) is left to the existing row
    /// `teardownError` + `lastTeardownFailure` window banner, unchanged -
    /// the observed defect and this fix are both about REFUSALS
    /// specifically, and `TeardownRefusal.persistedMessage` is what names
    /// them; widening scope to `.failed` was not asked for and does not
    /// share that single source of user-facing text.
    private(set) var worktreeSheetNotice: WorktreeSheetNotice?

    /// See `worktreeSheetNotice`'s own doc comment. `Identifiable` via
    /// `worktreeID` (never a fresh `UUID()` per instance) so a `ForEach`/
    /// `.onChange` comparing two notices about the SAME worktree, with the
    /// same `kind`, sees them as equal - `Equatable` needs that for the
    /// "does this replace what's already showing" check `applyTeardownOutcomeToSheetNotice`
    /// relies on implicitly (a fresh refusal for the same worktree simply
    /// overwrites the property; SwiftUI's own `.onChange` is what needs
    /// `Equatable` to fire only on a genuine change).
    struct WorktreeSheetNotice: Identifiable, Equatable {
        enum Kind: Equatable {
            case refused(message: String)
            case removed
        }
        var id: WorktreeID { worktreeID }
        let worktreeID: WorktreeID
        /// For the notice's headline - `WorktreeRecord.branch`'s own doc
        /// comment forbids reading it for grouping/keying/live-display in
        /// the RAIL; naming a row in a list the way this very sheet already
        /// does (`Text(record.branch)` in `row(for:)`) is not that.
        let worktreeBranch: String
        let kind: Kind
    }

    /// The sheet's own dismiss for `worktreeSheetNotice` - independent of
    /// `lastTeardownFailure`'s clearers (A.3: a successful `.removed` for
    /// the same worktree, or "Forget Record"). The window banner's whole
    /// point is to persist until the user acts on it from anywhere in the
    /// app; this one's whole point is the opposite - it is a one-shot
    /// notice inside a modal sheet the user is already looking at, so it
    /// disappears the instant they acknowledge it (an explicit dismiss, or
    /// the sheet itself closing).
    func dismissWorktreeSheetNotice() {
        worktreeSheetNotice = nil
    }

    /// Called from `performTeardown`/`retryTeardown` alongside
    /// `applyTeardownOutcomeToBanner`, on the identical outcome - the
    /// sheet's own prominent notice this fixes is a second VIEW of that
    /// same event, not a separately-triggered one. Always overwrites
    /// (never merges/accumulates): only the most recent attempt is ever
    /// relevant, and an unrelated worktree's outcome while a different
    /// one's notice is showing is rare enough, and low-stakes enough (the
    /// row itself still carries its own `teardownError`, and the window
    /// banner still names whichever worktree it is about), that
    /// overwriting rather than queuing keeps this simple.
    private func applyTeardownOutcomeToSheetNotice(worktreeID: WorktreeID, outcome: WorktreeTeardownCoordinator.TeardownOutcome) {
        let branch = worktrees.record(id: worktreeID)?.branch ?? worktreeID.rawValue.uuidString
        switch outcome {
        case .removed:
            worktreeSheetNotice = WorktreeSheetNotice(worktreeID: worktreeID, worktreeBranch: branch, kind: .removed)
        case .refused(let refusal):
            worktreeSheetNotice = WorktreeSheetNotice(worktreeID: worktreeID, worktreeBranch: branch, kind: .refused(message: refusal.persistedMessage))
        case .failed:
            // Scope note above: left to the existing row/banner surfaces.
            break
        }
    }

    private var hasBootstrapped = false

    /// AM-3: guards `loadPersistedState()`'s idempotence. `bootstrap()` and
    /// `adoptWindow(presented:)` both call `loadPersistedState()` as their
    /// FIRST statement, and exactly one of the two calls actually loads -
    /// whichever runs first - regardless of which order `.task` and
    /// `applicationDidFinishLaunching` race in (row AM-R10; the settle
    /// addendum's finding B measured one such race, and AM-3 makes the
    /// answer moot rather than depending on it).
    private var hasLoadedPersistedState = false

    /// Review finding 2: `bootstrap()`'s own reconciliation `Task` is
    /// fire-and-forget in production, but a test asserting on its outcome
    /// (e.g. that it went through the injected `gitPathResolver`/
    /// `gitService` seam rather than a locally-built `WorktreeReconciler`)
    /// needs a deterministic way to wait for it, the same reason
    /// `teardownTasks`/`awaitTeardownsForTesting()` exist below. Stored,
    /// never read in production.
    private var bootstrapReconciliationTaskForTesting: Task<Void, Never>?

    /// F8: `bootstrap()` used to discard the token `NotificationCenter
    /// .addObserver` returns, which never removes the observer. Harmless
    /// for the one app-lifetime `PaneWorkspace` a real launch creates, but
    /// any future test that calls `bootstrap()` more than once (across
    /// separate `PaneWorkspace` instances, since `bootstrap()` itself is
    /// idempotent per-instance via `hasBootstrapped`) would otherwise leak
    /// a permanent observer per workspace for the lifetime of the process.
    /// Retained here and removed in `deinit`. `@ObservationIgnored` +
    /// `nonisolated(unsafe)`: a plain `@MainActor`-isolated stored property
    /// cannot be read from `deinit`, which runs nonisolated regardless of
    /// the class's own actor - `NotificationCenter.removeObserver(_:)` is
    /// safe to call from any thread with the opaque token it was handed,
    /// and nothing else in this class ever mutates this property outside
    /// `bootstrap()` (itself guarded to run at most once by
    /// `hasBootstrapped`), so there is no real concurrent-mutation hazard
    /// behind the `unsafe`. Plain `nonisolated` does not work here: this
    /// class is `@Observable`, and the macro's generated backing storage
    /// for a TRACKED property is a mutable stored property, which
    /// `nonisolated` (as opposed to `nonisolated(unsafe)`) is not permitted
    /// on - `@ObservationIgnored` sidesteps that entirely, which is also
    /// correct on its own terms: this is bookkeeping, not UI-facing state,
    /// same rationale as `bytesReceived`/`perfProbeEnabled` in
    /// `PaneSession`.
    @ObservationIgnored
    private nonisolated(unsafe) var didBecomeActiveObserver: NSObjectProtocol?

    /// P3: the same retain-and-remove-in-`deinit` shape as
    /// `didBecomeActiveObserver` immediately above, for
    /// `NSApplication.willResignActiveNotification` - pushes
    /// `attention.isAppActive = false` so a hook raising needs-you while the
    /// app is background (matrix row 18) is detected the moment the app
    /// actually loses focus, not only the next time something else happens
    /// to read `isAppActive`.
    @ObservationIgnored
    private nonisolated(unsafe) var willResignActiveObserver: NSObjectProtocol?

    /// P3: owns the hook listener/token registry/routing - see that type's
    /// own header comment.
    ///
    /// Workstream Close slice C: the ONE piece of `AttentionCenter`
    /// `init`'s own seam this workspace now exposes - `attentionNotifier`
    /// below - so `closeWorkstream(_:inWindow:stoppingActivePanes:)`'s
    /// notification withdrawal (row K8) is test-observable through a
    /// `FakeAttentionNotifier`. Everything else about `AttentionCenter`
    /// stays un-injectable for the reason the previous version of this
    /// comment gave: workspace-level attention behaviour
    /// (discharge-on-selection, discharge-on-activation, rail-order
    /// invariance, jump-to-next) is exercised by driving real
    /// `PaneSession.attentionSignal`/`.dischargeAttention()` directly, the
    /// same way `PaneSessionLifecycleTests` drives `PaneSession` without
    /// ever needing a scripted `PaneWorkspace`.
    let attention: AttentionCenter

    /// Inter-Session Messaging: every peer message, its send rules, the
    /// pull through `receive_messages`, and load-time recovery.
    let messages: MessageCenter

    /// Inter-Session Messaging, Slice C: release/auto-deliver bookkeeping,
    /// read and written from `PaneWorkspace+PeerRelease.swift`. Deliberately
    /// NOT `private`: Swift's `private` is scoped to the declaring file
    /// (including same-file extensions), not to extensions in another file
    /// - see `PaneSession.lastTitle`'s own comment for the identical
    /// reasoning. Treat these as owned-by-that-file by convention.
    ///
    /// One pane's nudge-to-CR gap: present from the moment the nudge is
    /// written until the CR continuation actually runs (whether it writes
    /// the CR or withholds it).
    struct PeerReleasePendingReturn {
        enum Origin { case human, autoDeliver }
        let origin: Origin
        let generation: Int
        let task: Task<Void, Never>
        var id: UUID = UUID()
        var wakeReason: PeerWakeReason = .peerMessages
        /// `PaneSession.keystrokeCount` at the nudge write; the CR
        /// continuation writes nothing if the count has moved since.
        var keystrokeCountAtWrite: UInt64 = .max
        /// Idle Reconcile Delivery, Amendment 1 (S10, D5'): when the nudge
        /// was written, on the clock that stamped `nudgePendingSince`.
        let nudgeWrittenAt: Date
    }
    var pendingReleaseReturns: [PaneID: PeerReleasePendingReturn] = [:]

    /// Amendment 1, section 3.2 step 2: the 30 s "a nudge was just sent"
    /// marker, set the moment a nudge write succeeds and cleared the moment
    /// the CR continuation instead marks the pane `unsentNudge`. Amendment 2
    /// (F12): keyed to a generation, so a respawn's own mark can never be
    /// read against a NEW generation's pane.
    var nudgePendingSince: [PaneID: PeerGenerationStamp] = [:]

    /// Delivery Input Safety, Amendment 1: the origin of the live
    /// `nudgePendingSince` stamp, written with every non-nil write of it.
    /// Not cleared with the stamp: it is read only while the stamp is live
    /// in the session's generation.
    var nudgePendingOrigin: [PaneID: PeerNudgeOrigin] = [:]

    /// Amendment 1, section 3.2 step 3 / RG5: set when the CR continuation
    /// finds the gate closed and withholds the return. A timestamp, not a
    /// bare `Bool`, because the flag clears itself once
    /// `PaneSession.draftKeystrokeAt` is later than it (a draft keystroke),
    /// or explicitly, on the next main-session `UserPromptSubmit`. Amendment
    /// 2 (F12): also generation-keyed, for the same reason as
    /// `nudgePendingSince`.
    var unsentNudgeSetAt: [PaneID: PeerGenerationStamp] = [:]

    /// Auto-deliver's own 2 s pre-nudge wait - separate from
    /// `pendingReleaseReturns` (the much shorter 150 ms nudge-to-CR gap that
    /// follows it).
    struct PeerAutoDeliverSchedule {
        let id: UUID
        let generation: Int
        let task: Task<Void, Never>
        var wakeReason: PeerWakeReason = .peerMessages
        /// Which re-evaluation of a refused Claude peer-message wake this
        /// schedule is (0 for a trigger's own schedule).
        var retryAttempt: Int = 0
    }
    var scheduledAutoDelivers: [PaneID: PeerAutoDeliverSchedule] = [:]

    /// Idle Reconcile Delivery (plan S5): a Claude nudge whose CR the
    /// continuation withheld, kept so a later main `Stop`/`StopFailure` or a
    /// busy-to-open transition can resume the CR alone. Written by
    /// `recordWithheldReturn`, cleared by the resume or an invalidation.
    struct PeerWithheldReturn {
        let origin: PeerReleasePendingReturn.Origin
        let generation: Int
        let wakeReason: PeerWakeReason
        let keystrokeCountAtWrite: UInt64
        let unsentStamp: PeerGenerationStamp
        /// Idle Reconcile Delivery, Amendment 1 (S10, D5'): the nudge write
        /// this record withheld, copied from the pending return.
        let nudgeWrittenAt: Date
    }
    var withheldReturns: [PaneID: PeerWithheldReturn] = [:]

    /// Idle Reconcile Delivery (plan S6): the one pending 2 s resume sleep
    /// per pane.
    struct PeerWithheldReturnResume {
        let id: UUID
        let generation: Int
        let task: Task<Void, Never>
    }
    var withheldReturnResumes: [PaneID: PeerWithheldReturnResume] = [:]

    struct PromptScheduleTimer {
        let id: UUID
        let version: PromptScheduleVersion
        let task: Task<Void, Never>
    }
    var promptScheduleTimersForTesting: [PaneID: PromptScheduleTimer] = [:]
    var promptScheduleNowForTesting: @MainActor () -> Date = { Date() }
    var promptScheduleSleepForTesting: @MainActor (PromptScheduleSleepRequest) async throws -> Void = {
        try await Task.sleep(for: $0.duration)
    }

    /// A native queue child owns its pane slot until its actual Task settles,
    /// including cancellation. A later generation cannot overlap that child.
    struct CodexPeerQueueFlight {
        let id: UUID
        let request: CodexPeerQueueRequest
        let task: Task<Void, Never>
        var pendingStamp: PeerGenerationStamp?
        var recheckRequested = false
    }
    var codexPeerQueueFlights: [PaneID: CodexPeerQueueFlight] = [:]

    /// Codex New Thread Adoption: the stamp and thread of the last native
    /// nudge that settled `.queued` while its own stamp was still the pane's.
    struct CodexQueuedNudge: Equatable {
        let stamp: PeerGenerationStamp
        let threadID: UUID
        var refusalLogged: Bool = false
        /// Set once when the hold becomes overdue. The write is a
        /// notification poke: assigning through the dictionary subscript makes
        /// Observation notify, which is what redraws the rail. Nothing reads
        /// this value, so it is not itself what drives the redraw.
        var noticeDue: Bool = false
    }
    var codexQueuedNudges: [PaneID: CodexQueuedNudge] = [:]
    let codexPeerQueueRunner: @MainActor @Sendable (CodexPeerQueueRequest) async -> CodexPeerQueueOutcome
    let codexPeerQueueTerminationScope: ProcessRunner.TerminationScope
    var codexPeerQueueIsQuitting = false

    /// Amendment 2 (F1): what this generation's main session has completed
    /// - keyed by pane, holding its own generation, so an entry from a
    /// respawn's PREVIOUS generation reads as absent everywhere this is
    /// consulted. Updated only from `handlePeerReleaseSideEffects`, for a
    /// main-session event.
    var peerTurnState: [PaneID: PeerPaneTurnState] = [:]

    /// Slice F: the one usage monitor for the whole app (SP-F6). The rail
    /// reaches its readings only through `usageRows(now:)`, a call, never a
    /// property read (decision 8, Rule 1).
    let usageMonitor: UsageMonitor

    /// Usage Threshold Preferences: the footer's warning and critical
    /// thresholds. Settings edits them; only `usageRows(now:)` reads them.
    let usageThresholds: UsageThresholdSettings

    /// Slice F test seam: "does any settings scope define a `statusLine` for
    /// a pane in this folder". `nil` in production, which reads the real
    /// scopes through `HookConfigWriter.definingScope`. Amendment 7: given
    /// the pane's folder and resolved `CLAUDE_CONFIG_DIR`, returns the
    /// defining scope, if any.
    private let statusLineScopeCheck: ((String, String?) -> StatusLineScope?)?

    /// Amendment 7 test seam: the home directory the real scope read uses.
    /// `nil` in production (the user's home).
    private let statusLineHomeDirectory: String?

    /// Builds a fresh `LocalProcess`-backed port per pane. Injectable so
    /// tests can hand every opened pane a `FakeChildProcessPort` instead.
    private let portFactory: () -> any ChildProcessPort

    /// `nil` in production: `spawnPermitted` then follows
    /// `AppRuntimeConfig.isRunningUnderTestHost` exactly like the old
    /// `ConsoleModel` did. A test overrides this to `true` so it can drive
    /// `openPane`'s sessions through a fake port despite running under the
    /// real test host - the same shape `PaneSessionLifecycleTests.makeSession`
    /// already uses one layer down, lifted here because `PaneWorkspace`
    /// (not the test) is what computes `spawnPermitted` for a
    /// workspace-opened pane.
    private let spawnPermittedOverride: Bool?

    /// How long `terminateAllForApplicationQuit()`'s bounded drain waits for
    /// children to exit before escalating to SIGKILL. Injectable so a test
    /// exercising the quit sweep is not forced to actually wait 1.5
    /// real seconds - mirrors `PaneSession.graceInterval`'s own
    /// injectable-for-testing shape. A plain `TimeInterval` default is safe
    /// as a normal parameter default (unlike `portFactory`/`registryStore`
    /// below): a `Double` literal is not a MainActor-isolated construction,
    /// so it never trips the default-argument-expression isolation trap.
    private let quitDrainDuration: TimeInterval

    /// Pane Actions slice 5 seams (plan section 5.5): `(path, maxBytes)`
    /// returns at most the last `maxBytes` of the transcript at `path`, and
    /// the Codex reader returns the session index. `nil` in production.
    private let transcriptTailReader: ((String, Int) async -> Data?)?
    private let codexIndexReader: ((String) async -> Data?)?

    /// Resolves `claude` for every `PaneSession` this workspace opens.
    /// Injected the same way `PaneSession.init(locator:)` is, and for the
    /// same reason (see that parameter's own doc comment): `openPane`
    /// previously built no locator at all, which meant every
    /// `PaneSession(...)` it constructed fell back to
    /// `PaneSession.init`'s own default, which reads
    /// `UserDefaults.standard` - the real user's `com.klassconcepts
    /// .KlassTerm` domain under the real test host, not a fixture. That
    /// reintroduced, one layer up, exactly the machine-dependence
    /// `PaneSessionLifecycleTests`'s injected locator exists to avoid one
    /// layer down, and let a test's `KlassTermClaudePath` override
    /// survive into the real app's saved preferences if the test's `defer`
    /// was skipped by an early throw. `nil` in production; a test hands
    /// `PaneWorkspace.init` a scripted locator built the same way
    /// `PaneSessionLifecycleTests.succeedingLocator()` builds one, against
    /// a throwaway `UserDefaults` suite rather than `.standard`.
    private let locator: CLIExecutableLocator

    /// Probes a folder's git state for `refreshObservedBranch(for:)`.
    /// Injected the same way `locator` above is, and for the same reason -
    /// `GitBranchProbe` itself has an injection seam for WHICH `git`
    /// executable to resolve (`probe(folderPath:locator:)`) but none for a
    /// scripted RESULT, so a test wanting a deterministic
    /// `observedBranch` without forking a real `git` process needs this
    /// closure instead. `nil` in production; a test hands `PaneWorkspace
    /// .init` a closure returning a canned `GitBranchProbe.Info`.
    private let branchProbe: (String) async -> GitBranchProbe.Info

    /// P4a: the `GitWorktreeService` injection seam - every worktree-lifecycle
    /// git call this workspace makes directly (`createWorktreePane`,
    /// `prepareWorktreeTeardownPrompt`), plus what it hands to
    /// `WorktreeTeardownCoordinator.init`/`WorktreeReconciler.init`, goes
    /// through this ONE instance - never `GitWorktreeService`'s statics
    /// directly. `nil` in production defaults to `LiveGitWorktreeService()`;
    /// a test hands in `ScriptedGitWorktreeService`. See
    /// `GitWorktreeRunning`'s own doc comment.
    private let gitService: any GitWorktreeRunning

    /// P4a: resolves `claude`'s `git` executable for the worktree lifecycle -
    /// the same seam shape as `locator`/`branchProbe` above, and for the
    /// same reason: `resolveGitPath()` previously built a
    /// `GitExecutableLocator(defaults: .standard, ...)` inline, reading the
    /// real user domain under the test host. `nil` in production; a test
    /// hands in `{ nil }` (row 24: no git found) or a canned path.
    private let gitPathResolver: () -> String?

    /// P4b-1 seam 2: the DerivedData root `WorktreeTeardownCoordinator` and
    /// `buildTeardownPrompt`'s freeze-and-size walk both sweep - `nil` in
    /// production defaults to the real
    /// `~/Library/Developer/Xcode/DerivedData`; a test hands in a scratch
    /// directory via `derivedDataRootOverride` instead. This is the seam
    /// whose absence hid the P4a-era bug: without it, a test could only
    /// ever reach the pure `DerivedDataSweeper` functions directly, never
    /// production's own USE of them at the right time relative to `git
    /// worktree remove`.
    private let derivedDataRoot: URL

    /// AM-4 / SP-7b and SP-7a (corrected 2026-09-22, Main-Actor Test Load
    /// Amendment 3 - this comment used to frame the seam as SP-7b-only and
    /// forbid K8 from adopting it at all): the freeze the probe runs
    /// inside its `Task.detached`, `DerivedDataSweeper.freeze(root:
    /// worktreePath:)` when `nil`. Two tests install it, for two different
    /// properties. SP-7b's (`AsyncTeardownPromptTests
    /// .theFreezeIsEnteredBeforeTheGitReadIsAwaited`) installs a RECORDING
    /// closure, the only way to observe that the freeze starts before the
    /// git read is awaited, since both orderings produce the same final
    /// value. SP-7a's (K8, `PaneWorkspaceDiskCleanupWiringTests
    /// .theFreezeAndSizeMeasurementDoNotStarveTheMainActor`) installs a
    /// GATE that runs the real freeze, cannot return off the main thread
    /// before the main actor has had a turn after the git gate, and
    /// records where it ran (AM-4, reworded 2026-09-22). `@Sendable` so it
    /// can be captured into the detached task.
    ///
    /// **The trap this seam creates:** a recording-only or canned closure
    /// is instant, so it would not starve the main actor even if run ON
    /// it, and must never stand in for the walk in K8. **Read this
    /// property in exactly one place**, the `??` in
    /// `resolveTeardownMeasurements`. K8 always installs it, so any branch
    /// on its presence is a path no thread check covers;
    /// `DerivedDataFreezeSeamScanTests` enforces the single read.
    ///
    private let derivedDataFreezeOverride: (@Sendable (_ root: URL, _ worktreePath: String) -> DerivedDataSweeper.DerivedDataMatchSet)?

    /// `registryStore`/`workstreamStore`/`portFactory`/`locator`/`branchProbe`
    /// are `Optional` with `nil` defaults, built in the INITIALIZER BODY
    /// below rather than as non-optional default argument VALUES - the same
    /// isolation trap documented at `PaneSession.swift:109-119` (`locator`'s
    /// own doc comment there): a default argument expression is
    /// type-checked outside this initializer's own MainActor isolation, so
    /// constructing `SwiftTermChildProcessPort()` or `CLIExecutableLocator()`
    /// there directly would produce a spurious isolation warning even
    /// though both are themselves main-actor isolated (unannotated types
    /// default to `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` under this
    /// project's build settings).
    ///
    /// P2: `database` is opened HERE, in this synchronous, non-throwing
    /// initializer body - a deliberate, documented departure from "real
    /// work happens in `bootstrap()`" for this ONE piece of work
    /// specifically. Two things force it: `KlassTermAppDelegate`'s
    /// `override convenience init() { self.init(workspace: PaneWorkspace()) }`
    /// (P5.1's replacement for `KlassTermApp`'s old `@State private var
    /// workspace = PaneWorkspace()`) requires a non-throwing initial-value
    /// expression just the same (`KlassTermDatabase.open(...)` throws;
    /// `.openOrDegrade(...)` does not - see that method's own doc comment
    /// for the fallback it degrades to instead of throwing), and
    /// `registry`/`workstreams` must be real, non-optional, immediately-usable
    /// objects the instant this class exists - `ConsoleRootView.body`'s
    /// `registryBanners` line reads `registry.loadFailure` on the FIRST
    /// render, before `.onAppear` (and so `bootstrap()`) ever runs.
    /// `bootstrap()` still does the actual ROW loading (`registry.load()`/
    /// `workstreams.load()`) - only the file-open-and-migrate step moved
    /// earlier. When BOTH `registryStore` and `workstreamStore` are supplied
    /// (every test that does not care about GRDB at all), no real database
    /// is opened - `KlassTermDatabase.inMemoryPlaceholder()` is used
    /// instead, since neither override will ever read or write through it.
    init(
        registryStore: (any ProjectRegistryStore)? = nil,
        workstreamStore: (any WorkstreamStore)? = nil,
        worktreeStore: (any WorktreeStore)? = nil,
        portFactory: (() -> any ChildProcessPort)? = nil,
        locator: CLIExecutableLocator? = nil,
        branchProbe: ((String) async -> GitBranchProbe.Info)? = nil,
        gitService: (any GitWorktreeRunning)? = nil,
        gitPathResolver: (() -> String?)? = nil,
        derivedDataRootOverride: URL? = nil,
        derivedDataFreezeOverride: (@Sendable (_ root: URL, _ worktreePath: String) -> DerivedDataSweeper.DerivedDataMatchSet)? = nil,
        spawnPermittedOverride: Bool? = nil,
        quitDrainDuration: TimeInterval = 1.5,
        windowStore: (any WindowStore)? = nil,
        dockBadgeWriter: (@MainActor (String?) -> Void)? = nil,
        folderRevealer: (@MainActor (String) -> Bool)? = nil,
        // Pane Actions slice 4. `nil` means the GRDB store over `database`.
        environmentStore: (any EnvironmentVariableStore)? = nil,
        // Pane Actions slice 4, row V26: `nil` means the real Keychain
        // outside the test host and `InMemorySecureValueStore` under it, so
        // no test ever touches the real Keychain.
        secureValueStore: (any SecureValueStore)? = nil,
        providerSecureValueStore: (any SecureValueStore)? = nil,
        aiProviderStore: (any AIProviderStore)? = nil,
        apiChatStore: (any APIChatStore)? = nil,
        apiChatTransport: (any APIChatTransport)? = nil,
        apiChatBeforePreparation: @escaping @Sendable () async -> Void = {},
        // Pane Actions slice 4 review, test seam: the database file the
        // real (non-placeholder) branch opens through the same
        // `openOrDegrade` production uses. `nil` means
        // `KlassTermDatabase.defaultFileURL` and the default legacy JSON
        // path; a supplied URL opens with no legacy import.
        databaseFileURL: URL? = nil,
        // Pane Actions slice 5 test seams for the session-title readers.
        transcriptTailReader: ((String, Int) async -> Data?)? = nil,
        codexIndexReader: ((String) async -> Data?)? = nil,
        // Pane Actions slice 7. `nil` means the GRDB store over `database`
        // (or the in-memory store over the placeholder database).
        displayProfileStore: (any DisplayProfileStore)? = nil,
        // Workstream Close slice C, row K8's test seam: `nil` means
        // `AttentionCenter`'s own default (`UserNotificationAttentionNotifier`)
        // - production behaviour is unchanged. A test hands a
        // `FakeAttentionNotifier` to observe `closeWorkstream`'s withdrawal.
        attentionNotifier: (any AttentionNotifying)? = nil,
        // Inter-Session Messaging test seam: `nil` means the GRDB store over
        // `database` on the real branch and `InMemoryPeerMessageStore` over
        // the placeholder branch.
        peerMessageStore: (any PeerMessageStore)? = nil,
        // Amendment 2 test seam: the listener `attention` is built over
        // (a `HookListener(responseSender:)` whose writes fail, for rows
        // RD3/RD4). `nil` means the real listener.
        attentionListener: HookListener? = nil,
        // Slice F test seams. `nil` means the production monitor and the
        // real settings-scope read respectively.
        usageMonitor: UsageMonitor? = nil,
        statusLineScopeCheck: ((String, String?) -> StatusLineScope?)? = nil,
        statusLineHomeDirectory: String? = nil,
        // MCP Server Definitions (plan section 5.10). `nil` means the GRDB
        // store over `database` (or the in-memory store over the
        // placeholder database); the secure store follows `secureValueStore`'s
        // test-host rule; `codexConfigReader` `nil` means a bounded file
        // read outside the test host and no read under it.
        mcpServerStore: (any MCPServerStore)? = nil,
        mcpSecureValueStore: (any SecureValueStore)? = nil,
        codexConfigReader: ((String) -> Data?)? = nil,
        // Amendment 1 finding 5: the home directory the Codex clash scan
        // uses; `nil` means `FileManager.default.homeDirectoryForCurrentUser`.
        mcpHomeDirectory: String? = nil,
        // Native Codex peer wake; tests opt in with a recording runner.
        codexPeerQueueRunner: (@MainActor @Sendable (CodexPeerQueueRequest) async -> CodexPeerQueueOutcome)? = nil,
        codexPeerQueueTerminationScope: ProcessRunner.TerminationScope = ProcessRunner.TerminationScope(),
        codexAutoCompactionStore: (any CodexAutoCompactionStore)? = nil,
        claudeAutoCompactionStore: (any ClaudeAutoCompactionStore)? = nil,
        codexNetworkAccessStore: (any CodexNetworkAccessStore)? = nil,
        sessionMCPRestartPreference: SessionMCPRestartPreference? = nil,
        // Usage Threshold Preferences: `nil` means a store over
        // `UserDefaults.standard` outside the test host and a memory-only
        // store under it, so tests never write the Debug app's defaults.
        usageThresholdSettings: UsageThresholdSettings? = nil
    ) {
        // P-5 (2026-09-20 Flaky Suite Repair): computed once, ahead of
        // `registry`'s own construction, so `ProjectRegistry` and this
        // workspace share ONE git-resolution story rather than each
        // resolving `GitBranchProbe.probe(folderPath:)` independently (see
        // `self.branchProbe`'s own doc comment below).
        let resolvedBranchProbe: (String) async -> GitBranchProbe.Info = branchProbe ?? { folderPath in
            await GitBranchProbe.probe(folderPath: folderPath)
        }
        let database: KlassTermDatabase
        let resolvedEnvironmentStore: any EnvironmentVariableStore
        let resolvedDisplayProfileStore: any DisplayProfileStore
        let resolvedPeerMessageStore: any PeerMessageStore
        if let registryStore, let workstreamStore {
            database = KlassTermDatabase.inMemoryPlaceholder()
            self.database = database
            self.registry = ProjectRegistry(store: registryStore, isReadOnly: false, branchProbe: resolvedBranchProbe)
            self.workstreams = WorkstreamRegistry(store: workstreamStore, isReadOnly: false)
            // P5.3: same shape as `worktrees` below - a test that cares
            // about windows supplies `FakeWindowStore`; one that does not
            // gets a GRDB store over the table-less placeholder, whose
            // `load()` fails closed into a read-only registry nothing in
            // that test reads.
            self.windows = WindowRegistry(store: windowStore ?? GRDBWindowStore(queue: database.queue), isReadOnly: false)
            // P4: `database` above is `.inMemoryPlaceholder()` - an
            // un-migrated, table-less `DatabaseQueue` nothing else touches
            // in this branch. A default `GRDBWorktreeStore(queue:
            // database.queue)` would throw "no such table: worktree" the
            // moment `worktrees.load()` runs, so this branch falls back to
            // `InMemoryWorktreeStore()` rather than the real GRDB
            // conformer - see that type's own doc comment.
            self.worktrees = WorktreeRegistry(store: worktreeStore ?? InMemoryWorktreeStore(), isReadOnly: false)
            // Pane Actions slice 4 review, finding 10: same reasoning as
            // `worktrees` above - a default `GRDBEnvironmentVariableStore`
            // over this table-less placeholder would throw "no such table:
            // environmentVariable" on its first `loadAll()`, sending the
            // registry read-only and every such workspace showing the
            // load-failure banner for no real reason.
            resolvedEnvironmentStore = environmentStore ?? InMemoryEnvironmentVariableStore()
            resolvedDisplayProfileStore = displayProfileStore ?? InMemoryDisplayProfileStore()
            // Inter-Session Messaging: same reasoning as `worktrees`/
            // `resolvedEnvironmentStore` above - a default
            // `GRDBPeerMessageStore` over this table-less placeholder would
            // throw "no such table: peerMessage" on its first `loadAll()`.
            resolvedPeerMessageStore = peerMessageStore ?? InMemoryPeerMessageStore()
        } else {
            database = KlassTermDatabase.openOrDegrade(
                fileURL: databaseFileURL ?? KlassTermDatabase.defaultFileURL,
                legacyRegistryURL: databaseFileURL == nil ? LegacyProjectRegistryFile.defaultFileURL : nil
            )
            self.database = database
            self.registry = ProjectRegistry(
                store: registryStore ?? GRDBProjectRegistryStore(queue: database.queue),
                isReadOnly: database.isReadOnly,
                branchProbe: resolvedBranchProbe
            )
            self.workstreams = WorkstreamRegistry(
                store: workstreamStore ?? GRDBWorkstreamStore(queue: database.queue),
                isReadOnly: database.isReadOnly
            )
            self.worktrees = WorktreeRegistry(
                store: worktreeStore ?? GRDBWorktreeStore(queue: database.queue),
                isReadOnly: database.isReadOnly
            )
            self.windows = WindowRegistry(
                store: windowStore ?? GRDBWindowStore(queue: database.queue),
                isReadOnly: database.isReadOnly
            )
            resolvedEnvironmentStore = environmentStore ?? GRDBEnvironmentVariableStore(queue: database.queue)
            resolvedDisplayProfileStore = displayProfileStore ?? GRDBDisplayProfileStore(queue: database.queue)
            resolvedPeerMessageStore = peerMessageStore ?? GRDBPeerMessageStore(queue: database.queue)
        }
        // Compaction follows the authoritative pane owner independently of
        // registry/database construction. Injected owners need an explicit
        // matching compaction store when durable settings are required.
        if let codexAutoCompactionStore {
            self.codexAutoCompactionStore = codexAutoCompactionStore
        } else if workstreamStore != nil {
            self.codexAutoCompactionStore = InMemoryCodexAutoCompactionStore()
        } else {
            self.codexAutoCompactionStore = GRDBCodexAutoCompactionStore(
                queue: database.queue,
                isReadOnly: database.isReadOnly
            )
        }
        if let claudeAutoCompactionStore {
            self.claudeAutoCompactionStore = claudeAutoCompactionStore
        } else if workstreamStore != nil {
            self.claudeAutoCompactionStore = InMemoryClaudeAutoCompactionStore()
        } else {
            self.claudeAutoCompactionStore = GRDBClaudeAutoCompactionStore(
                queue: database.queue,
                isReadOnly: database.isReadOnly
            )
        }
        // Same three-way selection as the compaction stores above.
        let resolvedCodexNetworkAccessStore: any CodexNetworkAccessStore
        if let codexNetworkAccessStore {
            resolvedCodexNetworkAccessStore = codexNetworkAccessStore
        } else if workstreamStore != nil {
            resolvedCodexNetworkAccessStore = InMemoryCodexNetworkAccessStore()
        } else {
            resolvedCodexNetworkAccessStore = GRDBCodexNetworkAccessStore(
                queue: database.queue,
                isReadOnly: database.isReadOnly
            )
        }
        self.codexNetworkAccessStore = resolvedCodexNetworkAccessStore
        // Row N34a: read-only is evaluated live, because the registry can
        // fail closed after construction (`loadPersistedState`). `self`
        // cannot be captured before every stored property is set, so the
        // closure captures the database local and the already-assigned
        // registry reference instead.
        let settingsWorkstreams = self.workstreams
        self.codexNetworkAccessSettings = CodexNetworkAccessSettings(
            store: resolvedCodexNetworkAccessStore,
            isReadOnly: { database.isReadOnly || settingsWorkstreams.isReadOnly }
        )
        // Pane Actions slice 4, row V26: `nil` means the real Keychain
        // outside the test host, so no test - which never passes a
        // `secureValueStore` override on this path - ever touches it.
        let resolvedSecureStore: any SecureValueStore
        if let secureValueStore {
            resolvedSecureStore = secureValueStore
        } else if AppRuntimeConfig.isRunningUnderTestHost {
            resolvedSecureStore = InMemorySecureValueStore()
        } else {
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.klassconcepts.KlassTerm"
            resolvedSecureStore = KeychainSecureValueStore(service: EnvironmentRegistry.keychainService(bundleIdentifier: bundleIdentifier))
        }
        self.environment = EnvironmentRegistry(
            store: resolvedEnvironmentStore,
            secureStore: resolvedSecureStore,
            isReadOnly: database.isReadOnly,
            sweepPermitted: EnvironmentRegistry.sweepPermitted(for: database)
        )
        let resolvedProviderSecureStore: any SecureValueStore
        if let providerSecureValueStore {
            resolvedProviderSecureStore = providerSecureValueStore
        } else if AppRuntimeConfig.isRunningUnderTestHost {
            resolvedProviderSecureStore = InMemorySecureValueStore()
        } else {
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.klassconcepts.KlassTerm"
            resolvedProviderSecureStore = KeychainSecureValueStore(service: AIProviderRegistry.keychainService(bundleIdentifier: bundleIdentifier))
        }
        self.aiProviders = AIProviderRegistry(
            store: aiProviderStore ?? GRDBAIProviderStore(queue: database.queue),
            secureStore: resolvedProviderSecureStore,
            isReadOnly: database.isReadOnly
        )
        // MCP Server Definitions (plan section 5.10): the registry over the
        // resolved stores. `load()` runs from `loadPersistedState()`;
        // `sweepTombstonedSecrets()` from `bootstrap()`.
        let resolvedMCPSecureStore: any SecureValueStore
        if let mcpSecureValueStore {
            resolvedMCPSecureStore = mcpSecureValueStore
        } else if AppRuntimeConfig.isRunningUnderTestHost {
            resolvedMCPSecureStore = InMemorySecureValueStore()
        } else {
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.klassconcepts.KlassTerm"
            resolvedMCPSecureStore = KeychainSecureValueStore(service: MCPServerRegistry.keychainService(bundleIdentifier: bundleIdentifier))
        }
        let resolvedMCPServerStore: any MCPServerStore
        if let mcpServerStore {
            resolvedMCPServerStore = mcpServerStore
        } else if registryStore != nil, workstreamStore != nil {
            resolvedMCPServerStore = InMemoryMCPServerStore()
        } else {
            resolvedMCPServerStore = GRDBMCPServerStore(queue: database.queue)
        }
        self.mcpServers = MCPServerRegistry(store: resolvedMCPServerStore, secureStore: resolvedMCPSecureStore, isReadOnly: database.isReadOnly)
        self.codexConfigReader = codexConfigReader
        self.mcpHomeDirectory = mcpHomeDirectory
        self.sessionMCPRestartPreference = sessionMCPRestartPreference
            ?? (AppRuntimeConfig.isRunningUnderTestHost ? nil : SessionMCPRestartPreference(defaults: .standard))
        self.usageThresholds = usageThresholdSettings
            ?? UsageThresholdSettings(defaults: AppRuntimeConfig.isRunningUnderTestHost ? nil : .standard)
        self.apiChatStore = apiChatStore ?? GRDBAPIChatStore(queue: database.queue, isReadOnly: database.isReadOnly)
        self.apiChatClient = APIChatClient(
            transport: apiChatTransport ?? BoundedURLSessionChatTransport(),
            beforePreparation: apiChatBeforePreparation
        )
        self.displayProfiles = DisplayProfileRegistry(store: resolvedDisplayProfileStore, isReadOnly: database.isReadOnly)
        self.attention = AttentionCenter(listener: attentionListener, notifier: attentionNotifier)
        self.messages = MessageCenter(store: resolvedPeerMessageStore, isReadOnly: database.isReadOnly)
        // Computed here (not inside the `usageMonitor` default below) so it
        // can be captured by value into that default's `installedKinds`
        // closure - `self.locator` cannot be read yet, since it is not
        // assigned until after `self.usageMonitor` below (the same
        // isolation-trap avoidance `resolvedBranchProbe` above documents).
        let resolvedLocator = locator ?? CLIExecutableLocator(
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
        // Captured by value (not through `self`, which cannot yet escape a
        // closure this early in `init`) - the same reason `resolvedLocator`
        // above is a local rather than read back off `self.locator`.
        let resolvedEnvironment = environment
        self.usageMonitor = usageMonitor ?? UsageMonitor(
            // Amendment 7 findings 1, 3 and 9: the roots follow every
            // scope's effective `CODEX_HOME` (`sessionsRoots`, built on the
            // named `defaultSessionsRoot` factory), read fresh every poll -
            // `environment.variables` on the main actor, everything else off
            // it.
            codexReader: {
                let variables = resolvedEnvironment.variables
                return await Task.detached {
                    let roots = CodexSessionTails.sessionsRoots(
                        homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                        variables: variables
                    )
                    var results: [String: CodexUsageResult] = [:]
                    for root in roots {
                        results[root.path] = CodexSessionTails.resultForPoll(
                            sessionsRoot: root,
                            now: Date(),
                            fileManager: .default,
                            entryLimit: CodexSessionTails.entryLimit,
                            parse: { UsageParsers.codexResult(fromTails: $0) }
                        )
                    }
                    return results
                }.value
            },
            installedKinds: { [resolvedLocator] in
                Set([CLIKind.claude, .codex].filter { resolvedLocator.resolve(kind: $0) != nil })
            }
        )
        self.statusLineScopeCheck = statusLineScopeCheck
        self.statusLineHomeDirectory = statusLineHomeDirectory
        self.dockBadgeWriter = dockBadgeWriter
        self.folderRevealer = folderRevealer
        self.portFactory = portFactory ?? { SwiftTermChildProcessPort() }
        self.locator = resolvedLocator
        // P-5: the same closure `registry` above was constructed with -
        // one git-resolution story shared between this workspace and its
        // registry, rather than each independently reaching for
        // `GitBranchProbe.probe(folderPath:, locator: nil)`.
        self.branchProbe = resolvedBranchProbe
        self.gitService = gitService ?? LiveGitWorktreeService()
        self.gitPathResolver = gitPathResolver ?? {
            GitExecutableLocator(defaults: .standard, candidatePaths: GitExecutableLocator.defaultCandidatePaths()).resolve()
        }
        self.derivedDataRoot = derivedDataRootOverride ?? DerivedDataSweeper.derivedDataRoot(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        self.derivedDataFreezeOverride = derivedDataFreezeOverride
        self.spawnPermittedOverride = spawnPermittedOverride
        self.codexPeerQueueTerminationScope = codexPeerQueueTerminationScope
        self.codexPeerQueueRunner = codexPeerQueueRunner ?? { request in
            guard !AppRuntimeConfig.isRunningUnderTestHost else { return .failed }
            return await CodexPeerQueueTransport.run(request, terminationScope: codexPeerQueueTerminationScope, runner: { invocation in
                try await ProcessRunner.run(invocation)
            })
        }
        self.quitDrainDuration = quitDrainDuration
        self.transcriptTailReader = transcriptTailReader
        self.codexIndexReader = codexIndexReader

        // P3: wired here (not `bootstrap()`) so it holds regardless of
        // whether `bootstrap()` has run yet - `resolvePane` is a pure
        // lookup closure with no dependency on restore having happened.
        attention.resolvePane = { [weak self] id in
            self?.panes.first(where: { $0.id == id })
        }

        // Slice F: a status-line body that resolved to a live `.claude`
        // pane (SP-F7, enforced inside `routeStatusLine` itself) reaches the
        // one usage monitor, keyed by that pane's own config dir (Amendment
        // 7 finding 1), and attributed to the posting spawn token so the
        // monitor can prove the order of two observations.
        attention.onStatusLine = { [weak self] body, at, configDir, token in
            self?.usageMonitor.ingestClaudeStatusLine(body, receivedAt: at, configDir: configDir, source: token)
        }

        // Inter-Session Messaging (SP-1 end to end): an authorized `/mcp`
        // request is attributed to the TOKEN's own live pane, via
        // `AttentionCenter.authorizedLivePane` - never anything the request
        // body itself supplies. An unknown/retired/no-longer-live token
        // answers `403`, matching row T8's own listener-level default.
        // Amendment 2 (F4): the send-side auto-deliver trigger - a message
        // landing for an idle, eligible, turn-completed recipient schedules
        // its nudge without waiting for a `Stop`.
        messages.usagePromptSourceIsCurrent = { [weak self] paneID, source in
            self?.weeklyUsagePromptSourceIsCurrent(paneID: paneID, source: source) == true
        }
        messages.usagePromptSourceDisposition = { [weak self] paneID, source in
            self?.weeklyUsagePromptSourceDisposition(paneID: paneID, source: source) ?? .unavailable
        }
        self.usageMonitor.onWeeklyUsageChanged = { [weak self] source in
            self?.reconcileWeeklyUsagePrompts(for: source)
        }
        messages.onRecipientBacklogChanged = { [weak self] paneID in
            self?.reconcileWeeklyUsagePrompt(paneID: paneID)
        }
        messages.onQueued = { [weak self] paneID in
            self?.scheduleAutoDeliverIfNeeded(paneID: paneID)
        }

        attention.onMCPRequest = { [weak self] token, body in
            guard let self, let pane = self.attention.authorizedLivePane(token: token) else {
                return MCPHTTPResponse(status: 403, body: nil)
            }
            return MCPToolRouter(directory: self, messages: self.messages, usage: self).handle(callerPane: pane.id, callerToken: token, body: body, at: Date())
        }

        // Inter-Session Messaging, Slice B: same attribution as `/mcp`
        // (`authorizedLivePane`, never anything the request itself
        // supplies), plus `peerDeliveryTarget(for:)` for the folder/session
        // id/CLI/names `deliveryResponse` needs. Row T21: a registered
        // token whose pane no longer resolves (the `closingPanes` window)
        // answers empty, same as an unknown pane record.
        attention.onDeliveryRequest = { [weak self] token, event, body, acceptedAt in
            guard let self,
                  let pane = self.attention.authorizedLivePane(token: token),
                  let target = self.peerDeliveryTarget(for: pane.id) else {
                return DeliveryAnswer(body: nil, offered: [])
            }
            // Amendment 2 (F6): the raw body is classified here, once, and
            // the SAME result is handed to both `deliveryResponse` (the hop
            // reset) and `handlePeerReleaseSideEffects` (the draft/nudge
            // clears) - never re-decoded twice for one request. `.unknown`
            // for every event but `UserPromptSubmit`, which is the only one
            // the classifier's own contract covers.
            let promptKind = event.hookEventName == "UserPromptSubmit" ? DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: body) : DeliveryPromptKind.unknown
            // SP-6 testability seam: the SAME clock `acceptedAt` was
            // stamped from (`AttentionCenter.now`, forwarded to
            // `HookListener.now`) - never an independent `Date()` read, so
            // a test holding `attention.now` fixed controls both ends of
            // the response-time budget. Amendment 2 (F8a): `clock:` is the
            // SAME `attention.now`, read again after the offer commits.
            let answer = self.messages.deliveryResponse(event: event, token: token, pane: target, acceptedAt: acceptedAt, at: self.attention.now(), promptKind: promptKind, clock: self.attention.now)
            // Inter-Session Messaging, Slice C: two side effects the release
            // feature needs off this same request, neither of which changes
            // `answer` itself - see `PaneWorkspace+PeerRelease.swift`.
            self.handlePeerReleaseSideEffects(event: event, token: token, target: target, paneID: pane.id, promptKind: promptKind, acceptedAt: acceptedAt)
            return answer
        }
        // Row D14: the listener reports a `/deliver` response's send
        // failure here; current consent may retry, obsolete consent terminates.
        attention.onResponseSendFailed = { [weak self] ids in
            guard let self else { return }
            self.messages.noteResponseSendFailed(ids, at: self.attention.now())
        }

        // Pane Actions slice 5, row N4: `SessionStart`/`Stop` refresh the
        // title; nothing else does (a `PreToolUse` read per tool call would
        // be a per-turn transcript read for no reason).
        attention.onEventRouted = { [weak self] paneID, event in
            guard event.hookEventName == "SessionStart" || event.hookEventName == "Stop" else { return }
            self?.scheduleSessionTitleRefresh(for: paneID)
            self?.reconcileWeeklyUsagePrompt(paneID: paneID)
        }

        // Pane Actions slice 4, row V21, rewritten for the tombstone rule:
        // tombstone the project's secure environment accounts BEFORE its rows are gone
        // (`onWillRemoveProject`, while they still exist to read), then
        // sweep AFTER the cascade removes them (`onDidRemoveProject`) so
        // exactly those tombstoned, now-unreferenced accounts are deleted -
        // never a Keychain orphan surviving, and never an account this
        // removal did not itself mark.
        registry.onWillRemoveProject = { [weak self] projectID in
            self?.environment.prepareForProjectRemoval(projectID: projectID)
            // MCP project preparation supports stores without database cleanup.
            // GRDB's mcp_project_cleanup writes final-assignment tombstones
            // inside the deletion transaction, so a failed delete leaves none.
            self?.mcpServers.prepareForProjectRemoval(projectID: projectID)
        }
        registry.onDidRemoveProject = { [weak self] projectID in
            // Amendment 5, finding 8: reloads the in-memory pane rows so
            // they agree with the database's `ON DELETE SET NULL` cascade,
            // which has ALREADY committed by the time this hook fires (P26)
            // - so the database is writable here, and a load failure fails
            // closed under R11 like every other `WorkstreamRegistry.load()`
            // caller. Without this, `workstreams.panesByWorkstream` kept
            // the removed project's id in memory until some other mutation
            // happened to reload it.
            self?.workstreams.load()
            self?.environment.sweepOrphanedSecureValues()
            // Project deletion detached shared assignments and removed final
            // definitions; reload then sweep only unreferenced tombstones.
            self?.mcpServers.load()
            self?.mcpServers.sweepTombstonedSecrets()
            // Pane Actions slice 7, row P4: the project's display-profile
            // assignment cascaded away with its row; reload and re-apply.
            self?.displayProfiles.load()
            self?.reapplyDisplayProfiles()
            // Slice D, safety property SP-10 (defect D2): detach every live
            // pane still holding this project's id, so a later pane action
            // (Duplicate, Open in Terminal) never passes a dead id into a
            // foreign-key insert. Fires only AFTER the row cascade commits
            // (this hook), never before (matrix row P26).
            self?.detachLivePanes(fromRemovedProject: projectID)
        }
        // Pane Actions slice 7: every profile or assignment change, and
        // every hosting change, re-applies fonts (plan section 4.7).
        displayProfiles.onDidChange = { [weak self] in
            self?.reapplyDisplayProfiles()
        }
        windows.onHostingChanged = { [weak self] in
            self?.reapplyDisplayProfiles()
        }

        // P5.3 (rows F3'/W12): same reasoning - `windows.openWindowIDs` is
        // meaningful the instant `windows` exists (`claimWindow()`/`host(...)`
        // do not depend on `bootstrap()`/`load()` having run), so this is
        // wired here rather than in `bootstrap()`. `[weak windows]`, not
        // `[weak self]`: `self.attention` holding a closure that captured
        // `self` would be a retain cycle (`self -> attention -> closure ->
        // self`); `windows` is a sibling stored property, not owned by
        // `attention`, so capturing it directly closes that cycle risk.
        let windows = self.windows
        attention.anyAttentionSurfaceExists = { [weak windows] in
            windows?.anyAttentionSurfaceExists ?? true
        }
    }

    deinit {
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
        }
        if let willResignActiveObserver {
            NotificationCenter.default.removeObserver(willResignActiveObserver)
        }
    }

    private var spawnPermitted: Bool {
        spawnPermittedOverride ?? !AppRuntimeConfig.isRunningUnderTestHost
    }

    /// Running Codex panes that followed the global default at launch and
    /// whose launched value differs from the current default (D4, D11). Reads
    /// only in-memory session fields; an invalid current default counts every
    /// such pane. An unreadable default counts none.
    func codexPanesUsingPreviousNetworkDefault() -> Int {
        guard !codexNetworkAccessSettings.storedDefaultIsUnreadable else { return 0 }
        let current = codexNetworkAccessSettings.currentDefault
        return panes.filter { session in
            guard session.cli == .codex, session.state == .running,
                  let launched = session.launchedCodexNetworkAccess else { return false }
            return launched.followedDefault && launched.mode != current
        }.count
    }

    // MARK: - Bootstrap

    /// Called once from `ConsoleRootView.onAppear`. Loads both registries,
    /// materializes every persisted workstream/pane row as a live `PaneSession`
    /// in `.dormant` state (D3's two-phase restore - NO spawn happens here),
    /// and restores the persisted selection.
    ///
    /// **P2 drops the P1 `KlassTermPaneFolder` debug-override seed path
    /// entirely** - superseded by real restore. A first launch (empty
    /// database, no legacy JSON) now leaves the rail genuinely empty with
    /// the "New Workstream" affordance (matrix row 8), matching the design
    /// note's explicit "no default workstream is created."
    ///
    /// **Must not spawn a child under the test host.** `KlassTermTests` is
    /// hosted by the real app, so this method DOES run during `xcodebuild
    /// test` (`ConsoleRootView.onAppear` fires there too) - restoring every
    /// pane as `.dormant` (no spawn) is what makes that safe by
    /// construction: nothing here forks a process regardless of host,
    /// unlike P1's seed path, which needed an explicit test-host guard.
    /// AM-3: the loading phase `bootstrap()` used to open with, split out so
    /// `adoptWindow(presented:)` can call it too - an adoption decision must
    /// never run against an unloaded `windows`/`workstreams` registry,
    /// regardless of whether `.task` or `applicationDidFinishLaunching` wins
    /// the race to run first (row AM-R10). Idempotent via
    /// `hasLoadedPersistedState`: exactly one `load()` per process, however
    /// many times this is called and in whatever order.
    ///
    /// **Deliberately NOT the rest of `bootstrap()`'s work.** Installing the
    /// window observers, the dock badge tracker, the reconciler task, the
    /// activation observers, `HookConfigWriter.sweepDeadProcesses()` and
    /// `attention.start()` stay in `bootstrap()`, reached only from
    /// `runLaunchBootstrap()` - the app's lifecycle must not depend on a
    /// window drawing, and `adoptWindow(presented:)` is called directly by
    /// dozens of tests, which must never install real AppKit observers.
    func loadPersistedState() {
        guard !hasLoadedPersistedState else { return }
        hasLoadedPersistedState = true

        registry.load()
        workstreams.load()
        worktrees.load()
        windows.load()
        environment.load()
        displayProfiles.load()
        aiProviders.load()
        mcpServers.load()
        do {
            try apiChatStore.recoverInterruptedTurns()
            apiChatRecoveryFailure = nil
        } catch {
            apiChatRecoveryFailure = "Could not recover interrupted API chat turns. Chat sending is unavailable until this is resolved."
        }
        restorePanes()
        // Inter-Session Messaging, row S1: recovers every persisted
        // `offered` row as `unconfirmed` (a relaunch cannot have kept the
        // connection that would have confirmed it) and expires/purges per
        // plan section 5.5.
        messages.load(now: promptScheduleNowForTesting())
        reconcilePromptScheduleTimers()
        for paneID in messages.weeklyUsagePrompts.keys { reconcileWeeklyUsagePrompt(paneID: paneID) }
    }

    func bootstrap() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        loadPersistedState()
        // Pane Actions slice 4 (plan section 4.4): "the sweep runs at
        // bootstrap (clean database only) and after every removal."
        // `sweepOrphanedSecureValues()` itself is the gate (row V23) - a
        // quarantined, read-only, or in-memory-fallback database never
        // reaches this far permitted, so this call is unconditional here.
        environment.sweepOrphanedSecureValues()
        aiProviders.sweepTombstonedCredentials()
        mcpServers.sweepTombstonedSecrets()

        // P5.3: D3's real production trigger (a window actually becoming
        // key, never a test's direct `noteWindowBecameKey` call - see
        // `WindowRegistry.onWindowBecameKey`'s own doc comment). Installing
        // the observer is unconditional (a passive `NotificationCenter`
        // registration, harmless under the test host, and the real launch
        // under `xcodebuild test` really does adopt a real window - see
        // `KlassTermAppDelegateLaunchWiringTests
        // .theRealLaunchBootstrappedItsWorkspaceAndAdoptedExactlyOneWindow`).
        windows.onWindowBecameKey = { [weak self] id in
            self?.dischargeForWindow(id, reason: .windowBecameKey)
        }
        windows.startObservingWindows()
        installDockBadgeTracker()

        // P4: resolves every worktree row not already `.removed` against
        // reality (`git worktree list --porcelain`, the filesystem) - see
        // `WorktreeReconciler.reconcileAtLaunch()`'s own doc comment for
        // exactly what each interrupted state resumes to. Never deletes a
        // directory; `async` since it probes `git` per unresolved row.
        bootstrapReconciliationTaskForTesting = Task { [weak self] in
            guard let self else { return }
            // F13: route through the injected `gitPathResolver` seam
            // rather than `WorktreeReconciler`'s own default (a real
            // `GitExecutableLocator`) - the same seam `resolveGitPath()`
            // already uses everywhere else in this file, so a test can
            // inject `{ nil }` and observe bootstrap's own reconciliation
            // refuse rather than forking real git regardless of injection.
            await self.makeWorktreeReconciler().reconcileAtLaunch()
        }

        // P2 §0.5 fix, step 13: run one full branch-refresh sweep ONLY when
        // this open's `didImportLegacyProjects` suggests the import
        // migration likely just ran for the first time - so the null
        // `defaultBranch` values the P1 bug produced (recorded in
        // `ProjectRegistry.refreshBranches()`'s own comment) are filled in
        // rather than migrated forward and left null forever. `async`, via
        // a detached `Task`, for the same reason the cadence below is: this
        // probes `git` per project and must never block `bootstrap()`.
        if database.didImportLegacyProjects {
            Task { [weak self] in
                await self?.registry.refreshBranches()
            }
        }

        // Wherever `registry.rescanAvailability()` is called, this workspace
        // also refreshes live panes' `observedBranch` - see
        // `refreshObservedBranches()`'s own doc comment for why the two are
        // kept on the same cadence. This `Task` is ENQUEUED here, not run
        // synchronously: its body runs only after `bootstrap()` returns.
        Task { [weak self] in
            await self?.refreshObservedBranches()
        }

        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // `queue: .main` guarantees this closure runs on the main
            // thread - the same "delivery is genuinely guaranteed on main"
            // reasoning `SwiftTermChildProcessPort`'s `LocalProcessDelegate`
            // callbacks already use for `MainActor.assumeIsolated`.
            MainActor.assumeIsolated {
                self?.registry.rescanAvailability()
                Task { [weak self] in
                    await self?.refreshObservedBranches()
                }
                // P3 matrix row 23: pushes `isAppActive` for
                // `AttentionCenter.route`'s `!isAppActive` gate, and
                // discharges the CURRENTLY selected pane - the user
                // returning to an already-selected pane is "visiting" it
                // just as much as clicking a different row is.
                //
                // **P5.3 (D2, property S3.7): narrowed from "the globally
                // selected pane" to "the key window's presented pane".**
                // `dischargeForKeyWindow` is inert with no key window (row
                // F7 - there is no pane the user is looking at), and it is
                // impossible by construction for this to discharge more
                // than one window's worth: it resolves `windows.keyWindowID`,
                // a single `WindowID?`, never a sequence.
                guard let self else { return }
                self.attention.isAppActive = true
                self.dischargeForKeyWindow(reason: .appBecameActive)
                // Pane Actions slice 5, row N4: the activation trigger -
                // returning to the app refreshes the title of every open
                // window's own presented pane. Deliberately NOT keyed off
                // `windows.keyWindowID`: only a rule that asserts the user
                // is LOOKING at something reads keyness (A3-2's partition,
                // `WindowRegistryAmendmentScanTests`), and a title refresh
                // is not that - it is harmless, idempotent housekeeping for
                // every window that happens to be open, not a claim about
                // which one the user is looking at.
                let presentedIDs = self.windows.openWindowIDs.compactMap { self.presentedPane(inWindow: $0)?.id }
                for presentedID in presentedIDs {
                    self.scheduleSessionTitleRefresh(for: presentedID)
                }
            }
        }

        willResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.attention.isAppActive = false
            }
        }

        // P3 matrix row 32: sweep leftover hook config directories from a
        // crashed prior run BEFORE the listener starts - a directory this
        // sweep would remove is definitionally for a pid that is no longer
        // alive, so there is no live listener anywhere that could still be
        // relying on it.
        HookConfigWriter.sweepDeadProcesses()

        // P3 matrix row 40: never start a real loopback listener under the
        // test host - `KlassTermTests` is hosted by the real app, so
        // `bootstrap()` (via `KlassTermAppDelegate.runLaunchBootstrap()`,
        // P5.3's C-A) DOES run during `xcodebuild test`, and
        // `AttentionCenterTests`/`HookListenerTests`-shaped coverage drives
        // `HookListener`/`AttentionCenter` directly rather than through this
        // production entry point.
        if !AppRuntimeConfig.isRunningUnderTestHost {
            attention.start()
        }

        // Slice F, SP-F6: the one poller for the whole app, started exactly
        // once, only from here - `UsageMonitor.start()` is itself idempotent
        // and test-host-safe (it never launches a loop under the test host),
        // so this call is unconditional.
        usageMonitor.start()
    }

    // MARK: - Dock badge tracker (P5.3, rows F4/F5/W13/W14)

    /// Starts (or re-starts, from inside its own change handler) a
    /// `withObservationTracking` registration over `panesNeedingAttention
    /// .count`. Row W14: the re-registration is the FIRST action of the
    /// change handler, before anything is computed - a missed
    /// re-registration silently stops every future update, so ordering it
    /// first is what keeps a second raise from going unnoticed.
    private func installDockBadgeTracker() {
        withObservationTracking {
            _ = panesNeedingAttention.count
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.installDockBadgeTracker()
                self?.writeDockBadge()
            }
        }
    }

    /// Rows F4/F5: `"N"` for a nonzero count, `nil` (never `"0"`) at zero -
    /// CLAUDE.md's commonest failure shape is a status that can be set and
    /// never unset. Row W13: an injected `dockBadgeWriter` is the ONLY
    /// writer touched when one exists - it never ALSO reaches the real
    /// tile - and with none injected (the production default), the real
    /// `NSApp.dockTile` is written only outside the test host, so no test
    /// run ever leaves a badge on the developer's Dock.
    private func writeDockBadge() {
        let count = panesNeedingAttention.count
        let label = count > 0 ? String(count) : nil
        if let dockBadgeWriter {
            dockBadgeWriter(label)
            return
        }
        guard !AppRuntimeConfig.isRunningUnderTestHost else { return }
        NSApp.dockTile.badgeLabel = label
    }

    /// The D3 two-phase-restore materialization: one `.dormant` `PaneSession`
    /// per persisted pane row, in `(workstream ordinal, pane ordinal)` order -
    /// the same stable order `visiblePanes` renders in. NO GEOMETRY is
    /// applied and NO SPAWN is attempted - a restored session stays
    /// `.dormant` until an explicit `resume()` (per-row "Resume" or "Resume
    /// Workstream"). `onSessionIDMinted`/`onDidClose` are wired identically to
    /// `openPane`'s, so a dormant pane that later mints a fresh id (via
    /// `startFreshSession()`, matrix row 5) persists it exactly the same way
    /// a brand-new pane's first mint does.
    private func restorePanes() {
        apiChatRestoreFailures.removeAll()
        for workstream in workstreams.workstreams {
            for record in workstreams.panesByWorkstream[workstream.id] ?? [] {
                if record.kind == .apiChat {
                    let chat: APIChatPaneRecord
                    do {
                        guard let restored = try apiChatStore.loadPane(id: record.id) else {
                            apiChatRestoreFailures[record.id] = "Conversation settings are missing."
                            continue
                        }
                        chat = restored
                    } catch {
                        apiChatRestoreFailures[record.id] = "Conversation settings could not be loaded."
                        continue
                    }
                    let turns: [APIChatTurnRecord]
                    do {
                        turns = try apiChatStore.loadTurns(paneID: record.id)
                    } catch {
                        apiChatRestoreFailures[record.id] = "Conversation history could not be loaded."
                        continue
                    }
                    let session = APIChatSession(
                        pane: record,
                        record: chat,
                        turns: turns,
                        providers: aiProviders,
                        store: apiChatStore,
                        client: apiChatClient
                    )
                    if apiChatRecoveryFailure != nil {
                        session.markUnavailable("Interrupted conversation recovery failed")
                    }
                    apiChatPanes[record.id] = session
                    continue
                }
                guard record.kind == .terminal else { continue }
                let identity = PaneIdentity(folderPath: record.folderPath)
                // Pane Actions slice 3 review finding, row T12's residue: a
                // terminal pane never holds a session id, not even one a
                // downgraded build's Claude resume wrote into this row
                // (`CLIKind.init(from:)`'s tolerant decode substitutes
                // `.claude` for an unrecognised value, so an OLDER build
                // reading a `.shell` row it does not know about degrades it
                // to `.claude` and can mint/persist an id there before this
                // build ever sees the row again). Cleared both in memory -
                // the session below is constructed with `claudeSessionID:
                // nil` - and on disk, only when a stale id was actually
                // present, so a later relaunch never re-discovers it.
                var restoredSessionID = record.claudeSessionId
                if record.cli == .shell, let staleSessionID = restoredSessionID {
                    restoredSessionID = nil
                    do {
                        try workstreams.updatePaneSessionID(id: record.id, to: nil)
                    } catch {
                        Log.session.error("PaneWorkspace: could not clear terminal pane \(record.id.rawValue.uuidString, privacy: .public)'s stale session id \(staleSessionID, privacy: .public) at restore: \(String(describing: error), privacy: .public)")
                    }
                }
                let session = PaneSession(
                    identity: identity,
                    port: portFactory(),
                    spawnPermitted: spawnPermitted,
                    id: record.id,
                    workstreamID: record.workstreamId,
                    projectID: record.projectId,
                    displayName: record.displayName,
                    claudeSessionID: restoredSessionID,
                    // Pane Actions slice 5: a shell never carries a session
                    // title (it carries no conversation at all - the same
                    // ground `noteSessionTitle`/`applyConversationAdoption`
                    // gate on for a live pane), so a stale `sessionTitle` a
                    // downgraded build's Claude resume could have left on a
                    // `.shell` row (the same residue class as the stale id
                    // just above) is never restored either.
                    initialSessionTitle: record.cli.supportsPerSpawnChannels ? record.sessionTitle : nil,
                    cli: record.cli,
                    initialState: .dormant,
                    font: displayFont(workstreamID: record.workstreamId, projectID: record.projectId),
                    locator: locator
                )
                wire(session)
                panes.append(session)
            }
        }
        // Restored AFTER every session exists, so a persisted id that no
        // longer names a live pane (a row deleted by hand, a corrupt
        // partial restore) is simply not selected, rather than crashing or
        // silently pointing at nothing meaningful.
        if let restoredID = workstreams.selectedPaneID, runtime(id: restoredID) != nil {
            selectedPaneID = restoredID
        }
    }

    /// The wiring every `PaneSession` this workspace creates needs -
    /// factored out of `openPane` so `restorePanes()` above can share it
    /// exactly, rather than duplicating (and risking drifting) the
    /// callback setup.
    private func wire(_ session: PaneSession) {
        session.onDidClose = { [weak self] id in
            self?.handleSessionDidClose(id: id)
        }
        session.onSessionIDMinted = { [weak self] id, sessionID in
            guard let self else { return }
            try self.workstreams.updatePaneSessionID(id: id, to: sessionID)
        }
        session.onCodexConversationAdopted = { [weak self] paneID, previous in
            self?.codexConversationDidChange(paneID: paneID, from: previous)
        }
        // P3: fail-open wiring - see `PaneSession.attemptSpawn()`'s own
        // comment for why none of these three closures returning a
        // "nothing available" answer (`nil` port, `register` returning
        // `false`) is ever a reason to refuse a spawn.
        session.onTokenMinted = { [weak self] id, token in
            self?.attention.register(token: token, paneID: id) ?? false
        }
        session.onTokenRetired = { [weak self, paneID = session.id] token in
            self?.cancelCodexPeerQueue(paneID: paneID)
            self?.invalidatePromptScheduleDelivery(paneID: paneID)
            self?.attention.retire(token: token)
            // Inter-Session Messaging, row D9/SP-4: every message still
            // `offered` under this token becomes `unconfirmed` - never
            // requeued to a later spawn's token.
            self?.messages.noteTokenRetired(token)
        }
        session.onNeedsHookListenerPort = { [weak self] in
            guard case .ready(let port) = self?.attention.listenerState else { return nil }
            return port
        }
        // Slice F (SP-F2): the workspace's yield-or-inject decision, asked
        // with THIS spawn's own folder. Amendment 7 finding 1: also with
        // this pane's own project scope, so a SECURE `CLAUDE_CONFIG_DIR`
        // there is never read for this check (see `shouldInjectStatusLine`'s
        // own doc comment).
        session.shouldInjectStatusLine = { [weak self, weak session] folderPath, claudeConfigDir in
            self?.shouldInjectStatusLine(folderPath: folderPath, claudeConfigDir: claudeConfigDir, projectID: session?.projectID) ?? false
        }
        // Pane Actions slice 4: the pane's effective user variables, read
        // fresh on every spawn (row V13), global overridden by the pane's
        // project (row V2).
        //
        // Slice D fix (D2's stale-copy class, coordinator decision): the
        // closure used to capture `session.projectID` ONCE, at wire time
        // (`[weak self, projectID = session.projectID]`). After
        // `forgetRemovedProject()` clears the live `projectID` to `nil`
        // (defect D2), that captured copy stayed the deleted project's id
        // forever, so a respawn kept resolving a dead project's scope. Read
        // `session.projectID` live at call time instead, through a `weak
        // session` capture (never `self.projectID` - `wire(_:)` is shared
        // by `restorePanes()`, which has no single "the pane" to name).
        session.onNeedsUserEnvironment = { [weak self, weak session] in
            self?.environment.resolvedEntries(forProject: session?.projectID) ?? .success([])
        }
        session.onNeedsCodexSessionIndexPath = { [weak self, weak session] in
            guard let self, let session else { return nil }
            return self.prospectiveCodexSessionIndexPath(for: session)
        }
        session.onNeedsCodexAutoCompactionTokenLimit = { [weak self, paneID = session.id] in
            guard let self else { throw CodexAutoCompactionError.persistenceFailed }
            return try self.codexAutoCompactionStore.readOverride(paneID: paneID)
        }
        // An invalid cell on a superseded (read-only) database cannot be
        // repaired by any editor, so each cell maps to its own read-only
        // refusal naming the newer build: the pane cell to `.readOnly`, the
        // global to `.readOnlyInvalidDefault` (D8).
        session.onNeedsCodexNetworkAccess = { [weak self, paneID = session.id] in
            guard let self else { throw CodexNetworkAccessError.persistenceFailed }
            do {
                return try self.codexNetworkAccessStore.resolveLaunch(paneID: paneID)
            } catch let error as CodexNetworkAccessError
                where self.database.isReadOnly && error == .invalidStoredValue {
                throw CodexNetworkAccessError.readOnly
            } catch let error as CodexNetworkAccessError
                where self.database.isReadOnly && error == .invalidDefaultValue {
                throw CodexNetworkAccessError.readOnlyInvalidDefault
            }
        }
        session.onNeedsClaudeAutoCompactionWindowTokens = { [weak self, paneID = session.id] in
            guard let self else { throw ClaudeAutoCompactionError.persistenceFailed }
            return try self.claudeAutoCompactionStore.readOverride(paneID: paneID)
        }
        // MCP Server Definitions (plan section 5.10, property SP-M16): the
        // pane's scope is read LIVE at spawn time through this `weak
        // session` capture - same reasoning as `onNeedsUserEnvironment`
        // above (Slice D's D2 fix): a workstream move or a project removal
        // between spawns must be reflected on the NEXT spawn, never a copy
        // captured at wire time.
        session.onNeedsMCPServers = { [weak self, weak session] cli, codexHome in
            guard let self, let session else { return .failure(.selectionUnavailable) }
            return self.mcpSpawnInputs(paneID: session.id, cli: cli, codexHome: codexHome,
                                       projectID: session.projectID, workstreamID: session.workstreamID,
                                       folderPath: session.identity.folderPath)
        }
        // Matrix row 21: withdraws any delivered system notification for
        // this pane the moment it is visited/discharged.
        session.onAttentionDischarged = { [weak self, id = session.id] in
            self?.attention.notifier.withdraw(paneID: id)
        }
        // Idle Reconcile Delivery: a busy-to-open change of the release read
        // re-arms the automatic wake (and a withheld Return's resume).
        session.onReleaseAttentionOpened = { [weak self, id = session.id] in
            self?.reconcileAutomaticWake(paneID: id)
        }
    }

    // MARK: - MCP Server Definitions (plan section 5.10)

    func describeMCPScope(_ scope: MCPServerScope) -> String {
        switch scope {
        case .global:
            return "global"
        case .projects(let ids):
            guard !ids.isEmpty else { return "no projects assigned" }
            let projectNames = Dictionary(uniqueKeysWithValues: registry.projects.map { ($0.id, $0.displayName) })
            let knownNames = ids.compactMap { projectNames[$0] }.sorted()
            let names = knownNames + Array(repeating: "?", count: ids.count - knownNames.count)
            return "\(ids.count == 1 ? "project" : "projects") \(names.joined(separator: ", "))"
        case .workstream(let id):
            return "workstream \(workstreams.workstreams.first(where: { $0.id == id })?.name ?? "?")"
        }
    }

    /// Resolves this pane's effective MCP servers and, for a Codex pane
    /// only, runs the name-clash scan over Codex's own configuration (R28,
    /// SP-M15). `cli`/`codexHome` come from the SESSION's own spawn attempt;
    /// `projectID`/`workstreamID`/`folderPath` are read live by `wire(_:)`'s
    /// caller, never captured at wire time (SP-M16).
    private func mcpSpawnInputs(paneID: PaneID, cli: CLIKind, codexHome: String?, projectID: UUID?, workstreamID: WorkstreamID?, folderPath: String) -> Result<MCPSpawnInputs, MCPServerSpawnFailure> {
        let selection: PaneMCPSelection
        do {
            selection = try workstreams.readMCPSelection(paneID: paneID)
        } catch {
            return .failure(.selectionUnavailable)
        }
        let result = mcpServers.resolveForSpawn(projectID: projectID, workstreamID: workstreamID,
                                               selection: selection, describeScope: describeMCPScope)
        guard cli == .codex else { return result }
        guard case .success(let inputs) = result, !inputs.servers.isEmpty else { return result }

        // R33: a SECURE `CODEX_HOME` is never used as a path, at all - not
        // even to fall back to the default user-level file, which would
        // still be reading a location chosen BECAUSE of the secure value's
        // (unread) existence.
        let isCodexHomeSecure = environment.isSecure(name: "CODEX_HOME", forProject: projectID)
        let homeDirectory = mcpHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = CodexConfigServerNames.candidateFiles(
            codexHome: codexHome,
            folderPath: folderPath,
            homeDirectory: homeDirectory,
            includeUserLevel: !isCodexHomeSecure
        )
        let names = inputs.servers.map(\.name)
        // Amendment 1 finding 7: every successful read counts toward the
        // budget BEFORE the per-file size check, so an oversized file still
        // bounds the scan rather than being skipped for free. `break` (not
        // `continue`) once the running total exceeds the budget - the
        // per-file skip below only applies to a file that fit the budget.
        var totalBytes = 0
        for path in candidates {
            guard let data = readCodexConfig(path) else { continue }
            totalBytes += data.count
            guard totalBytes <= CodexConfigServerNames.maxTotalBytes else { break }
            // R32: an oversized single file fails OPEN (treated as no names).
            guard data.count <= CodexConfigServerNames.maxFileBytes else { continue }
            guard let text = String(data: data, encoding: .utf8) else { continue }
            let defined = CodexConfigServerNames.definedNames(inTOML: text)
            if let clash = names.first(where: { defined.contains($0) }) {
                return .failure(.codexConfigNameClash(server: clash, path: path))
            }
        }
        return result
    }

    /// `nil` from the injected `codexConfigReader` means a bounded
    /// `FileManager` read outside the test host, and no read at all under
    /// it (the Codex title reader precedent) - so no test ever reads a real
    /// `~/.codex/config.toml`.
    private func readCodexConfig(_ path: String) -> Data? {
        if let codexConfigReader { return codexConfigReader(path) }
        guard !AppRuntimeConfig.isRunningUnderTestHost else { return nil }
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: CodexConfigServerNames.maxFileBytes + 1)
    }

    // MARK: - Workstream-ordered pane sequences (P2)

    /// Every live pane, in `(workstream ordinal, pane ordinal)` order - the
    /// source of truth for BOTH `visiblePanes` below and `WorkstreamRailView`'s
    /// own rendering. Driven by `workstreams.workstreams`/`.panesByWorkstream` (the
    /// row-accurate ordinal source), NOT by `panes`'s own append order -
    /// see `panes`'s doc comment for why those two can legitimately
    /// disagree after a workstream move.
    private var allPanesInWorkstreamOrder: [PaneSession] {
        var result: [PaneSession] = []
        for workstream in workstreams.workstreams {
            for record in workstreams.panesByWorkstream[workstream.id] ?? [] {
                if let session = panes.first(where: { $0.id == record.id }) {
                    result.append(session)
                }
            }
        }
        return result
    }

    /// Panes belonging to a NON-collapsed workstream, in the same stable
    /// order - the ordinal space Cmd-1...Cmd-9 actually select over (matrix
    /// row 24: "a pane in a collapsed workstream holds no ordinal"). Recomputed
    /// on every access rather than cached: collapse state and workstream/pane
    /// order can all change independently and there is no single mutation
    /// point to invalidate a cache from, and this is tens of rows (P2 plan
    /// §E.1), not a hot path.
    var visiblePanes: [PaneSession] {
        allPanesInWorkstreamOrder.filter { session in
            guard let workstream = workstreams.workstreams.first(where: { $0.id == session.workstreamID }) else { return false }
            return !workstream.isCollapsed
        }
    }

    // MARK: - Selection

    func selectPane(id: PaneID) {
        guard runtime(id: id) != nil else { return }
        setSelectedPaneID(id)
    }

    /// P5.1 (plan section 4.2): "take me to that pane, wherever it is."
    /// **Not an alias of `selectPane(id:)`.** `panesNeedingAttention` (and,
    /// below, `attentionQueue`) is built from `allPanesInWorkstreamOrder`,
    /// which iterates regardless of collapse, so the attention queue
    /// legitimately contains panes inside a COLLAPSED workstream -
    /// `selectPane(id:)` would select such a pane without expanding its
    /// workstream, which reads as the command doing nothing (the rail shows
    /// no selection at all). This is the public form of the existing
    /// private `selectTargetExpandingIfNeeded(_:)`, plus `selectPane(id:)`'s
    /// own unknown-id guard - a pane that closed between a popover render
    /// and a row click is a no-op here, not a crash and not a ghost
    /// selection.
    ///
    /// Three call sites: the attention queue popover's row click,
    /// `KlassTermAppDelegate`'s `onNotificationTapped` (fixing a live
    /// defect: tapping a needs-you notification for a pane in a collapsed
    /// workstream used to select it invisibly), and
    /// `selectNextPaneNeedingAttention()` below.
    ///
    /// **P5.3 (change C-H, rows W16/W17), amended at AM-4: gains the
    /// host-and-raise steps AHEAD of the existing expand-and-select.** If
    /// the pane's workstream is shown nowhere, it is hosted in the
    /// FRONTMOST window first (`windows.frontmostWindowID` - never merely
    /// the key window, since a notification tap arrives precisely when the
    /// app is not frontmost). With NO windows open at all, nothing hosts and
    /// nothing selects: a `WindowOpenRequest` naming the workstream AND the
    /// pane is recorded instead (`openWindow`/W17), serviced later by
    /// `adoptWindow(presented:)`. Once a host window is known, it is RAISED
    /// (`windows.raiseWindow(_:)`) BEFORE the selection changes, so a menu
    /// command issued right after this call acts on a window the user can
    /// actually see. Never a silent selection the user cannot see -
    /// `selectPane(id:)` itself gains nothing of this (property S3.14): the
    /// rail's own click never raises, hosts, or expands.
    func revealPane(id: PaneID) {
        guard let target = runtime(id: id), let workstreamID = workstreamID(for: target.id) else { return }
        if windows.window(hosting: workstreamID) == nil {
            guard let front = windows.frontmostWindowID else {
                pendingWindowOpen = WindowOpenRequest(workstreamID: workstreamID, paneID: id)
                return
            }
            windows.host(workstream: workstreamID, in: front)
        }
        guard let hostWindow = windows.window(hosting: workstreamID) else { return }
        windows.raiseWindow(hostWindow)
        if let workstream = workstreams.workstreams.first(where: { $0.id == workstreamID }), workstream.isCollapsed {
            workstreams.setCollapsed(id: workstream.id, false)
        }
        setSelectedPaneID(target.id)
    }

    /// Inter-Session Messaging, Amendment 2 (F14): clicking a message log
    /// row's recipient name is a "take me to that pane, wherever it is"
    /// gesture, the same as a tapped notification or an attention-queue row
    /// click - never a rail-local selection change, since the pane the
    /// message names may not even be in the window the popover is open in.
    /// A thin, named forward to `revealPane(id:)`, kept in THIS file
    /// (`revealPaneAllowlist`'s own member) rather than called directly from
    /// `UI/WorkstreamRailView.swift`, which `NavigationEntryScanTests`
    /// (S1.9) pins to `selectPane`/`cycleSelection` only - the same
    /// indirection `PaneCommands`'s `selectNextPaneNeedingAttention()`
    /// already uses for its own one sanctioned reveal.
    func revealPeerMessageRecipient(_ paneID: PaneID) {
        revealPane(id: paneID)
    }

    /// 1-based, matching the ordinal printed on each rail row - Cmd-`N`
    /// selects the Nth VISIBLE pane, NEVER the last, and NEVER a pane in a
    /// collapsed workstream (matrix row 24 - a hidden pane holds no ordinal at
    /// all). Silently does nothing out of range (recovery matrix: "Cmd-N
    /// beyond `visiblePanes.count` is a no-op that still consumes the key" -
    /// the "still consumes the key" half is `PaneCommands`'s job, since
    /// every pane menu item is always enabled; this method only has to not
    /// crash and not change selection).
    ///
    /// **P5.3 (row W22, change C-E): the ordinal space is the KEY window's**
    /// `visiblePanes(inWindow:)`, resolved inside this same call - never a
    /// caller-side count that can go stale between a rail render and a
    /// keystroke. With no key window the space is empty and every ordinal
    /// is a no-op.
    func selectPane(atOrdinal ordinal: Int) {
        let ordered = visiblePaneRuntimes(inWindow: windows.keyWindowID)
        guard ordinal >= 1, ordinal <= ordered.count else { return }
        setSelectedPaneID(ordered[ordinal - 1].id)
    }

    /// Wraps; a no-op with zero panes.
    func selectNextPane() {
        cycleSelection(by: 1)
    }

    /// Wraps; a no-op with zero panes.
    func selectPreviousPane() {
        cycleSelection(by: -1)
    }

    /// P3: every LIVE pane currently showing `.needsYou`, in the SAME
    /// `(workstream ordinal, pane ordinal)` order as `allPanesInWorkstreamOrder` -
    /// falsifiability property P3 depends on this ordering being derived,
    /// never a separate "sort by attention" list that could disagree with
    /// what the rail itself renders.
    var panesNeedingAttention: [PaneSession] {
        allPanesInWorkstreamOrder.filter { $0.attention == .needsYou }
    }

    // MARK: - Attention queue (P5.1)

    /// One row in the attention queue popover. Distinct from
    /// `panesNeedingAttention` above, deliberately: **the two orderings must
    /// stay separately observable (S1.7)** - `panesNeedingAttention` stays
    /// in rail order and drives Ctrl-Cmd-N; this is sorted oldest-first by
    /// `needsYouSince` and drives the popover only. Merging them is exactly
    /// what `railOrderStaysStableAcrossAStateChangeAndIsNeverSorted` and
    /// `railOrderIsInvariantWhenAPaneRaisesNeedsYou` exist to catch.
    ///
    /// `nonisolated`: the app target's `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor` isolates every type declared here by default, but
    /// `AttentionQueuePopoverTests` (pure value-type tests, not
    /// `@MainActor`) constructs this directly - see that file's own header
    /// comment for why it deliberately is not `@MainActor`.
    nonisolated struct AttentionQueueEntry: Identifiable, Equatable, Sendable {
        let id: PaneID
        let paneDisplayName: String
        let workstreamName: String
        /// `nil` at P5.1; P5.3 fills this in once panes can live in
        /// separate windows.
        let windowLabel: String?
        let needsYouSince: Date
        let reason: String
        /// **Rendered**, not merely carried (P5.1 review, 2026-09-12):
        /// `AttentionQueuePopover.row(for:)` shows a small marker on a row
        /// whose pane is hidden inside a
        /// collapsed workstream - a useful thing to know before clicking,
        /// since `revealPane(id:)` expands the workstream to reach it
        /// rather than leaving the click looking like it did nothing.
        /// `isCollapsed` is read from `workstreams.workstreams` at
        /// DERIVATION time (`attentionQueue` below), same as every other
        /// field on this entry - never cached, never stale.
        let isInCollapsedWorkstream: Bool
        /// P5.1 review item 3: the pane's discharge ledger, carried so the
        /// popover can render "why did this badge last clear" per row. Both
        /// `nil` for a pane no human action has ever cleared. `attentionQueue`
        /// below passes the session's own ledger fields straight through -
        /// diagnostic only, per `DischargeLedgerScanTests`: nothing anywhere
        /// reads either field to decide anything, only to render a line.
        let lastDischargeReason: DischargeReason?
        let lastDischargedAt: Date?
    }

    /// Oldest first. Derived on every read from `allPanesInWorkstreamOrder`,
    /// **never cached** (S1.3) - there is no single mutation point in this
    /// file (a rename, a close, a workstream move or delete, a raise or a
    /// discharge) that could reliably invalidate a stored queue, and the
    /// cost is bounded (plan section 8.2: tens of comparisons even at 50
    /// panes, and read only once per popover-body evaluation, never on the
    /// 1 Hz elapsed-time tick).
    ///
    /// **Total order, not merely a comparator that is usually enough:**
    /// primary key `needsYouSince`, tiebreak the pane's RAIL INDEX read at
    /// DERIVATION TIME (never one captured at raise time, and never the
    /// display name or `PaneID`) - `sort` is not guaranteed stable by
    /// contract, and row A30 requires the tiebreak to move when the rail
    /// order changes under an already-open popover.
    ///
    /// Legitimately includes panes inside a COLLAPSED workstream:
    /// `allPanesInWorkstreamOrder` iterates regardless of collapse (plan
    /// section 1.2), which is exactly what makes `revealPane(id:)` (rather
    /// than plain `selectPane(id:)`) the right action for a row click.
    var attentionQueue: [AttentionQueueEntry] {
        let ordered = allPanesInWorkstreamOrder
        var indexed: [(entry: AttentionQueueEntry, railIndex: Int)] = []
        indexed.reserveCapacity(ordered.count)
        for (railIndex, session) in ordered.enumerated() {
            guard session.attention == .needsYou else { continue }
            // `needsYouSince`/`needsYouReason` are always both set or both
            // nil (`PaneAttentionSignal.raisingNeedsYou`/`.discharged()`),
            // so a `.needsYou` pane always has both - the `??` fallbacks
            // below are belt and braces for an invariant this type cannot
            // itself enforce across files, not a reachable branch.
            guard let since = session.attentionSignal.needsYouSince else { continue }
            let workstream = workstreams.workstreams.first(where: { $0.id == session.workstreamID })
            let entry = AttentionQueueEntry(
                id: session.id,
                paneDisplayName: session.displayName,
                workstreamName: workstream?.name ?? "",
                windowLabel: windowLabel(forWorkstream: session.workstreamID),
                needsYouSince: since,
                reason: session.attentionSignal.needsYouReason ?? "Claude needs your attention",
                isInCollapsedWorkstream: workstream?.isCollapsed ?? false,
                lastDischargeReason: session.lastDischargeReason,
                lastDischargedAt: session.lastDischargedAt
            )
            indexed.append((entry, railIndex))
        }
        indexed.sort { lhs, rhs in
            if lhs.entry.needsYouSince != rhs.entry.needsYouSince {
                return lhs.entry.needsYouSince < rhs.entry.needsYouSince
            }
            return lhs.railIndex < rhs.railIndex
        }
        return indexed.map(\.entry)
    }

    /// C-H: `"Window N"`, `N` the hosting window's row `ordinal + 1`
    /// (1-based, matching every other ordinal this app prints); `nil` when
    /// the workstream is hosted nowhere. Read at derivation time, never
    /// cached - `attentionQueue` re-derives this on every read, same as
    /// every other field on `AttentionQueueEntry`.
    private func windowLabel(forWorkstream workstreamID: WorkstreamID) -> String? {
        guard let windowID = windows.window(hosting: workstreamID) else { return nil }
        guard let record = windows.windows.first(where: { $0.id == windowID }) else { return nil }
        return "Window \(record.ordinal + 1)"
    }

    /// Live panes whose `HookChannelState.isUnavailableToTheUser` is true -
    /// `.unavailable` (fail-open: listener not ready, config write threw, a
    /// token collision) OR `.silent` (the untrusted-folder case: hooks are
    /// skipped entirely until workspace trust is accepted, so the pane
    /// spawned WITH `--settings` and still never received a single event
    /// within the handshake deadline). **Deliberately not `== .unavailable`
    /// alone** (plan section 1.7's correction): that predicate misses
    /// `.silent`, which is the untrusted-folder scenario this footer exists
    /// to name.
    ///
    /// `attention != .exited` excludes an exited pane whose channel state
    /// happens to still read `.unavailable`/`.silent` from a spawn that
    /// never got the chance to retire it - `handleTermination` normally
    /// resets `hookChannelState` to `.unknown` via `retireActiveHookToken()`,
    /// but this filter does not depend on that ordering holding forever. A
    /// `.dormant`/`.resumeFailed` pane reads `hookChannelState == .unknown`
    /// (row A29: no child means no broken hook channel to report), which
    /// `isUnavailableToTheUser` already answers `false` for.
    var attentionUnavailablePaneCount: Int {
        panes.filter { $0.hookChannelState.isUnavailableToTheUser && $0.attention != .exited }.count
    }

    /// `PaneCommands`'s "Next Pane Needing Attention" action (matrix rows
    /// 38, 39). A guarded no-op with zero candidates - CLAUDE.md's "no menu
    /// item is ever `.disabled`" rule means this key equivalent stays
    /// permanently live; this is what makes pressing it with nothing
    /// needing attention safe. Cycles from the CURRENTLY selected pane
    /// (wrapping to the first candidate once past the last), or jumps to
    /// the first candidate if nothing needing attention is currently
    /// selected - landing inside a collapsed workstream expands it first,
    /// via `revealPane(id:)` (a rename of an internal call from the
    /// previous direct `selectTargetExpandingIfNeeded` call; behaviour
    /// unchanged).
    func selectNextPaneNeedingAttention() {
        let candidates = panesNeedingAttention
        guard !candidates.isEmpty else { return }
        if let selectedPaneID, let currentIndex = candidates.firstIndex(where: { $0.id == selectedPaneID }) {
            let nextIndex = (currentIndex + 1) % candidates.count
            revealPane(id: candidates[nextIndex].id)
        } else {
            revealPane(id: candidates[0].id)
        }
    }

    /// Matrix row 24, narrowed at P5.3 (change C-E, user-approved 2026-09-12
    /// on the plan as written): cycles every pane the KEY window hosts
    /// (`allPanesInWorkstreamOrder` filtered to `windows.hostedWorkstreams(in:)`,
    /// not just `visiblePanes(inWindow:)`) - unlike Cmd-N, Cmd-Shift-]/[ is
    /// not required to agree with a printed ordinal, so it can still reach
    /// a pane hidden inside a COLLAPSED workstream of the key window. It
    /// can no longer reach a pane in a DIFFERENT window at all - a real,
    /// approved narrowing, not an oversight. When it lands on a hidden
    /// pane, that pane's workstream is EXPANDED so the newly-selected pane
    /// actually becomes visible - landing on an invisible selection would
    /// read as the command doing nothing. With no key window the cycle
    /// space is empty: a no-op, even though the global rail may hold panes.
    /// P5.3 Amendment 2 (A2-4, property A2-P11): the cursor is the KEY
    /// window's own presented pane (`presentedPane(inWindow:)`), never the
    /// global `selectedPaneID` - a selection made in ANOTHER window must
    /// never make cycling in this one restart from the top.
    private func cycleSelection(by delta: Int) {
        guard let key = windows.keyWindowID else { return }
        let hosted = Set(windows.hostedWorkstreams(in: key))
        let ordered = workstreams.workstreams.flatMap { workstream in
            guard hosted.contains(workstream.id) else { return [PaneRuntime]() }
            return (workstreams.panesByWorkstream[workstream.id] ?? []).compactMap { runtime(id: $0.id) }
        }
        guard !ordered.isEmpty else { return }
        guard let current = presentedRuntime(inWindow: key), let currentIndex = ordered.firstIndex(where: { $0.id == current.id }) else {
            selectRuntimeExpandingIfNeeded(ordered[0])
            return
        }
        let count = ordered.count
        let nextIndex = ((currentIndex + delta) % count + count) % count
        selectRuntimeExpandingIfNeeded(ordered[nextIndex])
    }

    private func selectRuntimeExpandingIfNeeded(_ target: PaneRuntime) {
        guard let targetWorkstreamID = workstreamID(for: target.id) else { return }
        if let workstream = workstreams.workstreams.first(where: { $0.id == targetWorkstreamID }), workstream.isCollapsed {
            workstreams.setCollapsed(id: workstream.id, false)
        }
        setSelectedPaneID(target.id)
    }

    private func workstreamID(for paneID: PaneID) -> WorkstreamID? {
        workstreams.workstreams.first { workstreams.panesByWorkstream[$0.id]?.contains(where: { $0.id == paneID }) == true }?.id
    }

    func runtime(id: PaneID) -> PaneRuntime? {
        if let session = panes.first(where: { $0.id == id }) { return .terminal(session) }
        if let session = apiChatPanes[id] {
            if case .unavailable(let reason) = session.state {
                return .unavailable(session.pane, reason)
            }
            return .apiChat(session)
        }
        for records in workstreams.panesByWorkstream.values {
            if let record = records.first(where: { $0.id == id }) {
                if record.kind == .apiChat {
                    return .unavailable(record, apiChatRestoreFailures[id] ?? "Conversation could not be loaded.")
                }
                if case .unsupported(let raw) = record.kind {
                    return .unavailable(record, raw)
                }
            }
        }
        return nil
    }

    private func selectTargetExpandingIfNeeded(_ target: PaneSession) {
        if let workstream = workstreams.workstreams.first(where: { $0.id == target.workstreamID }), workstream.isCollapsed {
            workstreams.setCollapsed(id: workstream.id, false)
        }
        setSelectedPaneID(target.id)
    }

    /// The one place `selectedPaneID` is ever assigned (aside from restore,
    /// which reads the persisted value directly) - persists the new
    /// selection via `WorkstreamRegistry.setSelectedPane(id:)` on every change,
    /// so selection survives a relaunch. Not itself gated on `isReadOnly`:
    /// `WorkstreamRegistry.setSelectedPane(id:)` already no-ops the write side
    /// while still updating its own in-memory `selectedPaneID`, matching
    /// every other read-only-gated mutation's shape.
    ///
    /// P3 matrix row 23/24: pushes `attention.selectedPaneID` and discharges
    /// the NEWLY selected pane's needs-you - "visiting" a pane (clicking its
    /// row, Cmd-N ordinal, Cmd-]/[, or the jump-to-next-needing-attention
    /// action, ALL of which funnel through this one method) is the clearer
    /// CLAUDE.md's item 2 names. Matrix row 24 (Esc at a permission prompt
    /// fires no hook at all) is covered by this SAME discharge: the user is
    /// already looking at the pane, so whatever selected it already cleared
    /// the badge.
    ///
    /// **P5.3 (property S3.5): the discharge is gated on the pane's window
    /// being the KEY window, and on the app being active.** Selecting a
    /// pane in a window that is not in front (another window is key) still
    /// changes `selectedPaneID` - the selection itself always happens - but
    /// discharges nothing: the user is not actually looking at that pane,
    /// only at whichever window IS key. `windows.window(hosting:)` resolves
    /// the pane's CURRENT workstream's hosting at call time, never a value
    /// cached at open time.
    private func setSelectedPaneID(_ id: PaneID?) {
        selectedPaneID = id
        workstreams.setSelectedPane(id: id)
        if let id { apiChatPanes[id]?.markPresented() }
        guard let id,
              let record = workstreams.panesByWorkstream.values.lazy.flatMap({ $0 }).first(where: { $0.id == id }) else { return }
        let session = panes.first(where: { $0.id == id })
        windows.setSelectedPane(inWorkstream: record.workstreamId, to: id)
        // AM-5: the window hosting this pane's workstream now remembers
        // that workstream as the one it presents, deterministically -
        // `window.selectedWorkstreamId`'s first and only production writer.
        if let hostWindow = windows.window(hosting: record.workstreamId),
           windows.windows.first(where: { $0.id == hostWindow })?.selectedWorkstreamId != record.workstreamId {
            windows.setSelectedWorkstream(windowID: hostWindow, to: record.workstreamId)
        }
        if attention.isAppActive,
           let hostWindow = windows.window(hosting: record.workstreamId),
           windows.isKeyWindow(hostWindow) {
            session?.dischargeAttention(reason: .selected)
        }
        // Pane Actions slice 5, row N4: selection is a title-refresh trigger.
        scheduleSessionTitleRefresh(for: id)
    }

    // MARK: - Session names (Pane Actions slice 5)

    /// Reserve ordering at the event, before the deferred task can run.
    /// A later awaited refresh must supersede an earlier queued trigger.
    private func scheduleSessionTitleRefresh(for paneID: PaneID) {
        guard let pane = panes.first(where: { $0.id == paneID }),
              let source = sessionTitleSource(for: pane) else { return }
        let requestID = pane.beginSessionTitleRead()
        Task { [weak self, weak pane] in
            guard let self, let pane else { return }
            await self.refreshSessionTitle(for: pane, source: source, requestID: requestID, whilePresentedIn: nil)
        }
    }

    private func refreshSessionTitle(
        for pane: PaneSession,
        source: SessionTitleSource,
        requestID: UUID,
        whilePresentedIn windowID: WindowID?
    ) async -> SessionTitleRefreshOutcome {
        let paneID = pane.id

        func isEligible() -> Bool {
            guard !Task.isCancelled,
                  panes.contains(where: { $0 === pane }),
                  sessionTitleSource(for: pane) == source else { return false }
            if let windowID {
                return windows.openWindowIDs.contains(windowID)
                    && presentedPane(inWindow: windowID) === pane
                    && pane.state == .running
            }
            return true
        }

        func mayApply() -> Bool {
            isEligible() && pane.isCurrentSessionTitleRead(requestID)
        }

        func invalidationOutcome() -> SessionTitleRefreshOutcome {
            // Losing only request ownership must leave the periodic retry
            // available. Source or presentation changes have their own reset.
            isEligible() ? .superseded : .settled
        }

        guard mayApply() else { return invalidationOutcome() }
        switch pane.cli {
        case .claude:
            let path = source.path
            let ranked: RankedTitle?
            if let transcriptTailReader {
                guard let tail = await transcriptTailReader(path, ClaudeTranscriptTitles.tailWindowBytes) else {
                    Log.session.debug("PaneWorkspace: no transcript yet at \(path, privacy: .public) for pane \(paneID.rawValue.uuidString, privacy: .public)")
                    return mayApply() ? .retryableFailure : invalidationOutcome()
                }
                guard mayApply() else { return invalidationOutcome() }
                ranked = ClaudeTranscriptTitles.scan(tail: tail, dropFirstLine: false).best
            } else {
                guard let result = await Self.readDefaultClaudeTranscriptTail(path: path, maxBytes: ClaudeTranscriptTitles.tailWindowBytes) else {
                    Log.session.debug("PaneWorkspace: no transcript yet at \(path, privacy: .public) for pane \(paneID.rawValue.uuidString, privacy: .public)")
                    return mayApply() ? .retryableFailure : invalidationOutcome()
                }
                guard mayApply() else { return invalidationOutcome() }
                ranked = ClaudeTranscriptTitles.scan(tail: result.data, dropFirstLine: result.dropFirstLine).best
            }
            guard mayApply() else { return invalidationOutcome() }
            guard pane.noteSessionTitle(ranked, forSource: path) else { return .settled }
            guard pane.claudeSessionID == pane.mainSessionTranscriptSessionID,
                  let title = pane.sessionTitle else { return .settled }
            return persistSessionTitle(paneID: paneID, title: title) ? .settled : .retryableFailure

        case .codex:
            let threadID = source.sessionID
            let reader = codexIndexReader ?? Self.readDefaultCodexIndex
            guard let index = await reader(source.path) else { return mayApply() ? .retryableFailure : invalidationOutcome() }
            guard mayApply() else { return invalidationOutcome() }
            let name = CodexSessionIndex.latestName(forThreadID: threadID, index: index)
            let ranked = name.map { RankedTitle(title: $0, tier: .aiTitle) }
            guard pane.noteSessionTitle(ranked, forSource: "codex:\(threadID.uuidString.lowercased())") else { return .settled }
            guard let title = pane.sessionTitle else { return .settled }
            return persistSessionTitle(paneID: paneID, title: title) ? .settled : .retryableFailure

        case .hermes, .shell:
            // KlassTerm has no title source for either (D5, D7).
            return .settled
        }
    }

    /// Re-reads the pane's session name from its CLI's own files (Claude:
    /// the main session's transcript tail; Codex: the session index).
    /// Never for a shell (SP-T1 - it carries no conversation and reads no
    /// title). Every refresh supersedes older requests. After suspension,
    /// validate the live session, source and cancellation before applying
    /// or persisting any bytes.
    /// Periodic reads additionally validate their owning window after I/O.
    /// Explicit hook/selection refreshes retain their existing scope.
    @discardableResult
    func refreshSessionTitle(for paneID: PaneID, whilePresentedIn windowID: WindowID? = nil) async -> SessionTitleRefreshOutcome {
        guard !Task.isCancelled,
              let pane = panes.first(where: { $0.id == paneID }),
              let source = sessionTitleSource(for: pane) else { return .settled }
        let requestID = pane.beginSessionTitleRead()
        return await refreshSessionTitle(for: pane, source: source, requestID: requestID, whilePresentedIn: windowID)
    }

    private func persistSessionTitle(paneID: PaneID, title: String) -> Bool {
        do {
            try workstreams.updatePaneSessionTitle(id: paneID, to: title)
            return true
        } catch {
            Log.session.error("PaneWorkspace: could not persist session title for pane \(paneID.rawValue.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// The production default when no `transcriptTailReader` is injected:
    /// reads only the last `maxBytes` bytes of the file at `path`, off the
    /// main actor (SP-N5's measured cost lives here). Determines
    /// `dropFirstLine` from the file's actual size - `true` only when the
    /// file is bigger than the window, so the captured first line is
    /// genuinely a fragment (row N9); a file that fits entirely is read from
    /// byte 0 and keeps its real first line. Never scans `~/.claude` -
    /// `path` is always the hook-supplied `transcript_path`.
    ///
    /// **Only a regular file is ever opened, and never more than `maxBytes`
    /// is read** (slice 5 review, coordinator decision). The path is another
    /// program's value: a FIFO would block this task forever (the case this
    /// check exists for, untested), and a symlink is refused too because
    /// `attributesOfItem` does not follow it. A directory was observed to
    /// yield nothing even before the check (`fdc9cbd`), not to raise.
    /// `read(upToCount:)` rather than `readDataToEndOfFile()` keeps the
    /// window bounded even when the file grows between the size check and
    /// the read.
    private static func readDefaultClaudeTranscriptTail(path: String, maxBytes: Int) async -> (data: Data, dropFirstLine: Bool)? {
        await Task.detached(priority: .utility) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int else { return nil }
            guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? handle.close() }
            let dropFirstLine = size > maxBytes
            let readLength = min(size, maxBytes)
            let offset = UInt64(max(0, size - readLength))
            do {
                try handle.seek(toOffset: offset)
            } catch {
                return nil
            }
            guard let data = try? handle.read(upToCount: readLength) else { return nil }
            return (data, dropFirstLine)
        }.value
    }

    /// The production default when no `codexIndexReader` is injected. Per
    /// the coordinator's decision: under the test host this reads NOTHING -
    /// never the real `~/.codex/session_index.jsonl` - so a test that
    /// forgets to inject a reader fails loudly (no title) rather than
    /// reading a developer's actual Codex history.
    private static func readDefaultCodexIndex(path: String) async -> Data? {
        guard !AppRuntimeConfig.isRunningUnderTestHost else { return nil }
        return await Task.detached(priority: .utility) {
            FileManager.default.contents(atPath: path)
        }.value
    }

    // MARK: - Open

    /// Opens a pane against `record`, the ordinary production entry point
    /// (`ProjectChooserSheet`'s "New Pane...").
    @discardableResult
    func openPane(record: ProjectRecord, workstreamID: WorkstreamID, cli: CLIKind = .claude, select: Bool = true, mcpSelection: PaneMCPSelection? = nil) -> PaneSession {
        openPane(projectID: record.id, folderPath: record.folderPath, displayName: record.displayName, workstreamID: workstreamID, cli: cli, select: select, mcpSelection: mcpSelection)
    }

    /// Creates the base pane and its chat selection atomically before a
    /// session is exposed. A chat pane has no PTY and is therefore never
    /// inserted into `panes`.
    ///
    func canOpenAPIChatPane(
        providerID: UUID?,
        model: String,
        systemPrompt: String?
    ) -> Bool {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workstreams.isReadOnly,
              let providerID,
              let provider = aiProviders.providers.first(where: { $0.id == providerID }),
              provider.isEnabled,
              !trimmedModel.isEmpty,
              trimmedModel.utf8.count <= APIChatLimits.modelIdentifierBytes,
              (systemPrompt?.utf8.count ?? 0) <= APIChatLimits.systemPromptBytes
        else { return false }
        if case .unsupported = provider.kind { return false }
        guard case .success(let endpoint) = AIProviderEndpoint.parse(
            kind: provider.kind,
            baseURL: provider.baseURL
        ) else { return false }
        return APIChatDestinationPolicy.classify(kind: provider.kind, endpoint: endpoint) != nil
    }

    @discardableResult
    func openAPIChatPane(
        projectID: UUID?,
        folderPath: String,
        displayName: String,
        workstreamID: WorkstreamID,
        providerID: UUID?,
        model: String,
        systemPrompt: String? = nil,
        select: Bool = true
    ) -> APIChatSession? {
        guard canOpenAPIChatPane(
            providerID: providerID,
            model: model,
            systemPrompt: systemPrompt
        ) else { return nil }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let pane = PaneRecord(
            workstreamId: workstreamID,
            projectId: projectID,
            folderPath: folderPath,
            displayName: displayName,
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: providerID, model: trimmedModel, systemPrompt: systemPrompt)
        let didPersistPane = workstreams.insertAPIChatPane(pane: pane, chat: chat)
        guard didPersistPane,
              let persisted = (workstreams.panesByWorkstream[workstreamID] ?? []).first(where: { $0.id == pane.id }) else { return nil }
        let session = APIChatSession(pane: persisted, record: chat, turns: [], providers: aiProviders, store: apiChatStore, client: apiChatClient)
        apiChatPanes[persisted.id] = session
        hostIfUnhosted(workstreamID)
        if select { setSelectedPaneID(persisted.id) }
        return session
    }

    /// The primitive `openPane` every overload and every test goes through.
    /// Two panes on the same folder (even the same project id) are
    /// legitimate and supported - this mints a fresh `PaneID` every call
    /// (the default in `PaneSession.init`), never dedupes against an
    /// existing pane on the same folder.
    ///
    /// **Ordering**: by the time this is called, `registry.addProject(...)`
    /// (if this is a brand-new project) has ALREADY run and committed the
    /// `project` row - every production caller (`ProjectChooserSheet
    /// .addFolder()`, its per-row "Open" button) calls `registry
    /// .addProject`/uses an existing record BEFORE calling this. That
    /// ordering is load-bearing: `pane.projectId REFERENCES project(id)`,
    /// and `KlassTermDatabase.makeConfiguration()` leaves
    /// `foreignKeysEnabled` at its `true` default, so inserting a pane row
    /// whose `projectId` does not yet exist in `project` would fail the
    /// write outright.
    @discardableResult
    /// Threads `cli` into both the `PaneSession` and the persisted
    /// `PaneRecord` (property S2's practical value): the live session
    /// decides what gets exec'd, and the persisted row is what a relaunch
    /// reads, and the two must never disagree. Defaulted `.claude` on
    /// `PaneSession.init`'s own precedent: every existing call site
    /// describes a Claude pane and says nothing about a CLI.
    func openPane(projectID: UUID?, folderPath: String, displayName: String, workstreamID: WorkstreamID, cli: CLIKind = .claude, select: Bool = true, mcpSelection: PaneMCPSelection? = nil) -> PaneSession {
        let identity = PaneIdentity(folderPath: folderPath)
        let session = PaneSession(
            identity: identity,
            port: portFactory(),
            spawnPermitted: spawnPermitted,
            workstreamID: workstreamID,
            projectID: projectID,
            displayName: displayName,
            cli: cli,
            // Pane Actions slice 7, row P14: constructed with its resolved
            // font, so nothing changes the font (or soft-resets) later.
            font: displayFont(workstreamID: workstreamID, projectID: projectID),
            locator: locator
        )
        wire(session)

        panes.append(session)
        let didPersistPane = workstreams.insertPane(PaneRecord(
            id: session.id,
            workstreamId: workstreamID,
            projectId: projectID,
            folderPath: identity.folderPath,
            displayName: displayName,
            cli: cli,
            ordinal: 0 // recomputed by the store - see `WorkstreamStore.insertPane`'s own doc comment
        ), mcpSelection: mcpSelection ?? (cli.supportsPerSpawnChannels ? .explicit([]) : .inherited))

        // `didPersistPane` is the registry's primary, explicit result. The
        // membership assertion remains a defensive check over its applied
        // authoritative snapshot: without either signal, `session` would
        // stay live with no rail row, close button, ordinal, or owner.
        guard didPersistPane,
              (workstreams.panesByWorkstream[workstreamID] ?? []).contains(where: { $0.id == session.id }) else {
            panes.removeAll { $0.id == session.id }
            session.close()
            lastPaneOpenFailure = "Could not open a pane for \(displayName): the new pane could not be saved, so it was not started." + (workstreams.lastSaveError.map { " (\($0))" } ?? "")
            Log.session.error("PaneWorkspace: openPane's insertPane did not persist a row for \(session.id.rawValue.uuidString, privacy: .public); tearing the session down rather than leaving an orphaned live pane")
            return session
        }

        // AM-6: a pane opened into a workstream shown nowhere brings that
        // workstream into the front window rather than leaving the pane
        // invisible. After the row above is confirmed committed, never
        // speculatively.
        hostIfUnhosted(workstreamID)

        if select {
            setSelectedPaneID(session.id)
        }

        // Design note 5.4, re-scoped at P5.3 (row C13's three-step chain):
        // a pane opened while another is visible, and never itself
        // selected, still spawns at real geometry - handed a size
        // immediately rather than waiting for an attach that may never
        // come. Step 1: the HOSTING window's own last content size, if
        // that window has laid out. Step 2 (the documented FALLBACK, never
        // itself a broadcast): the app-wide `lastContentSize`, for a
        // window that has never laid out (or a workstream hosted nowhere
        // yet). If neither is known, this session stays `.idle` until
        // either it is attached (the existing `attach(to:)` path) or a
        // later broadcast arrives.
        let seedSize = windows.window(hosting: workstreamID).flatMap { windows.contentSizes[$0] } ?? lastContentSize
        if let seedSize {
            session.applyGeometry(size: seedSize)
        }

        // F1: the branch subtitle must not depend on the user Cmd-Tabbing
        // away and back for the `didBecomeActive` rescan to run - this is
        // the ONLY way a pane is opened in normal use, so without this call
        // the rail subtitle is blank through the entire primary flow.
        // `session` is captured strongly here (it already lives in `panes`
        // for the task's whole, short lifetime); only `self` is weak.
        Task { [weak self] in
            await self?.refreshObservedBranch(for: session)
        }

        return session
    }

    // MARK: - Close

    /// Retires a pane from the rail. Recovery matrix: "pane closed while
    /// detached | full close path runs ... row leaves the rail immediately
    /// but the session object moves into `closingPanes` and IS HELD until
    /// its termination is delivered."
    ///
    /// **Insert into `closingPanes` before removing from `panes`**, kept in
    /// this order as the documented intent even though (see the local
    /// `session` binding below) it is not, today, what actually PREVENTS
    /// the zombie-child bug: dropping the last strong reference to a
    /// `PaneSession` deallocates its `LocalProcess`, whose `deinit` cancels
    /// the exit-monitor `DispatchSourceProcess` before `waitpid` ever runs.
    /// Reversing these two lines relative to each other would NOT
    /// reintroduce that bug in the current implementation, because the
    /// local `session` binding already holds a strong reference spanning
    /// the whole function - see that binding's own comment for the actual
    /// enforcement point.
    ///
    /// Selection is repaired IN THIS SAME SYNCHRONOUS FUNCTION, never in a
    /// later observer - a gap there is a silently blank content area.
    ///
    /// `teardown`, when non-nil, is D6's opt-in: "Close Pane and Remove
    /// Worktree" from `WorktreeTeardownConfirmation` passes one; the
    /// ordinary "Close Pane"/Cmd-Shift-W path (and `deleteWorkstream(id:)`,
    /// matrix row 35) never does.
    ///
    /// **P4a amendment section D.7: two guards, in this order, each with a
    /// different reason.**
    func closePane(id: PaneID, teardown: WorktreeTeardownRequest? = nil) {
        if apiChatPanes[id] != nil || apiChatRestoreFailures[id] != nil {
            let workstreamID = workstreamID(for: id)
            let windowPanes = workstreamID.flatMap { windows.window(hosting: $0) }.map { visiblePaneRuntimes(inWindow: $0) } ?? []
            let index = windowPanes.firstIndex(where: { $0.id == id })
            apiChatPanes[id]?.cancel()
            apiChatPanes[id] = nil
            apiChatRestoreFailures[id] = nil
            // Inter-Session Messaging, row M8: immediately before the row
            // itself goes, so no later read can still resolve this pane.
            messages.noteRecipientRemoved(id)
            workstreams.removePane(id: id)
            worktrees.detachPane(id: id)
            if selectedPaneID == id {
                let remaining = windowPanes.filter { $0.id != id }
                setSelectedPaneID(remaining.isEmpty ? nil : remaining[min(index ?? 0, remaining.count - 1)].id)
            }
            if let teardown { startTeardown(request: teardown) }
            return
        }
        // Guard 1: a close already in flight WILL reach a drain site
        // (`handleSessionDidClose(id:)`/`closingBackstopFired(id:)`), so
        // recording here is correct and the request is honoured then.
        if closingPanes[id] != nil {
            if let teardown {
                pendingTeardowns[id] = teardown
            }
            return
        }

        // Guard 2: no live pane and no close in flight - nothing will ever
        // drain, so recording would strand the request forever. The pane
        // is already dead, which is exactly D3's precondition, so run it
        // now instead of recording it.
        guard let index = panes.firstIndex(where: { $0.id == id }) else {
            if let teardown {
                Log.worktree.notice("PaneWorkspace: pane \(id.rawValue.uuidString, privacy: .public) is already gone; running its teardown immediately")
                startTeardown(request: teardown)
            }
            return
        }

        if let teardown {
            pendingTeardowns[id] = teardown
        }

        // THIS is the real enforcement point for "removing a rail row must
        // not release the `PaneSession`" (P1 plan section 1, finding 1),
        // not the statement order of the two lines below it. Binding a
        // local strong reference here means `panes.remove(at:)` below can
        // never drop the LAST reference - `session` still holds one - so
        // there is no gap during which the session could deallocate,
        // regardless of whether `closingPanes[id] = session` or
        // `panes.remove(at: index)` runs first. A future refactor that
        // removes this binding (e.g. replacing it with
        // `closingPanes[id] = panes[index]; panes.remove(at: index)`
        // without ever capturing `panes[index]` in a local) puts the
        // ordering above back in charge of correctness, and at that point
        // getting it backwards really would zombie the child.
        let session = panes[index]

        // P5.3 Amendment 1 (AM-1 point 3, AM-9): captured HERE, immediately
        // after the retention binding above and before any removal below -
        // `windowPanes` is the pre-close state of the WINDOW hosting this
        // pane's workstream (every workstream it hosts, not only this one);
        // `workstreamPanes` is the pre-close state of just THIS pane's own
        // workstream (unfiltered by collapse - a workstream's remembered
        // pane is not a rail-visibility concern), read via
        // `workstreams.panesByWorkstream` before `removePane` below drops
        // this pane's record from it. Neither is re-derived from live state
        // after the removals: the removals themselves already lose the
        // closing pane's record, which is why the pre-removal capture (and
        // the index within it) is what a NAIVE post-removal re-query cannot
        // reconstruct.
        let windowPanes = windows.window(hosting: session.workstreamID).map { visiblePanes(inWindow: $0) } ?? []
        let windowIndexOfClosingPane = windowPanes.firstIndex(where: { $0.id == id })
        let workstreamPanes = (workstreams.panesByWorkstream[session.workstreamID] ?? []).compactMap { record in panes.first(where: { $0.id == record.id }) }
        let workstreamIndexOfClosingPane = workstreamPanes.firstIndex(where: { $0.id == id })
        let workstreamMemoryNamedTheClosingPane = windows.selectedPane(inWorkstream: session.workstreamID) == id

        // Inter-Session Messaging, row M8: immediately before the row
        // itself goes, so no later read can still resolve this pane.
        messages.noteRecipientRemoved(id)
        invalidatePromptScheduleDelivery(paneID: id)
        promptScheduleTimersForTesting.removeValue(forKey: id)?.task.cancel()
        // P2: the database delete, placed AFTER the `session` binding above
        // per CLAUDE.md's R10 - this must never become the thing that reads
        // `panes[index]` itself, and must never move ahead of that binding.
        // Row-only: does not touch `workstreams.deleteWorkstream` or any OTHER
        // pane's row - matrix row 3, "the workstream stays, empty," depends on
        // this being scoped to exactly the one pane being closed.
        workstreams.removePane(id: id)
        // P4a review finding 13: the real GRDB store cascades this via
        // `ON DELETE SET NULL`; `InMemoryWorktreeStore` does not, so
        // without this a closed pane's id would linger on a worktree row
        // forever under the in-memory branch. See `detachPane(id:)`'s own
        // doc comment.
        worktrees.detachPane(id: id)

        closingPanes[id] = session
        panes.remove(at: index)
        armClosingBackstop(id: id)

        // AM-1 point 3: the selection repair is window-scoped, resolved
        // within `windowPanes` (captured above) rather than a raw index
        // into the global `panes` array - closing a pane never moves the
        // selection into ANOTHER window, and the clamp is against the
        // WINDOW's own (shorter) list, never the global one (row AM-R4).
        if selectedPaneID == id {
            let remainingInWindow = windowPanes.filter { $0.id != id }
            if remainingInWindow.isEmpty {
                setSelectedPaneID(nil)
            } else {
                let clampedIndex = min(windowIndexOfClosingPane ?? 0, remainingInWindow.count - 1)
                setSelectedPaneID(remainingInWindow[clampedIndex].id)
            }
        }

        // AM-9: a closed pane is forgotten by its OWN workstream's memory
        // too, never left as a dead id the way `setSelectedPaneID`'s
        // nil-guarded early return otherwise would. Only touches the memory
        // when it named THIS pane - a memory already pointing at a
        // different live pane (in a workstream the window never moved
        // through) is left alone.
        if workstreamMemoryNamedTheClosingPane {
            let remainingInWorkstream = workstreamPanes.filter { $0.id != id }
            if remainingInWorkstream.isEmpty {
                windows.setSelectedPane(inWorkstream: session.workstreamID, to: nil)
            } else {
                let clampedIndex = min(workstreamIndexOfClosingPane ?? 0, remainingInWorkstream.count - 1)
                windows.setSelectedPane(inWorkstream: session.workstreamID, to: remainingInWorkstream[clampedIndex].id)
            }
        }

        // Last: `close()` can synchronously deliver `onDidClose` (the
        // "no live child to signal" states in `PaneSession.close()`), which
        // re-enters `handleSessionDidClose(id:)` and clears `closingPanes[id]`
        // before this call even returns - the backstop armed above is
        // cancelled by that same re-entrant call, not leaked.
        session.close()
    }

    /// 10 s backstop: if a closing pane's termination never arrives (the
    /// process wedges, a delivery is dropped at the OS level), this drops
    /// the strong reference anyway and logs at `.error` - without it,
    /// `closingPanes` is a leak with no clearer (recovery matrix: "a
    /// closing pane's termination never arrives").
    private func armClosingBackstop(id: PaneID) {
        closingBackstops[id]?.cancel()
        closingBackstops[id] = Task { @MainActor [weak self] in
            // NEVER `try?`: see `PaneSession.armGeometryBackstop`'s comment,
            // same shape - swallowing cancellation would turn the common,
            // correct case (termination arrived, backstop cancelled) into a
            // near-instant fall-through that fires anyway.
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                return
            }
            self?.closingBackstopFired(id: id)
        }
    }

    /// The 10s backstop's actual effect, split out from `armClosingBackstop`
    /// so a test can call this directly - `PaneSession`'s
    /// `spawnBackstopFired()`/`escalateIfStillTerminating(generation:)` are
    /// the precedent for this shape. Idempotent and safe to call for an id
    /// no longer in `closingPanes` (already reaped by a termination
    /// delivery that raced this call) - the guard makes that a no-op
    /// rather than a double-release.
    func closingBackstopFired(id: PaneID) {
        guard closingPanes[id] != nil else { return }
        Log.session.error("PaneWorkspace: closing pane \(id.rawValue.uuidString, privacy: .public) did not report termination within 10s; releasing the reference anyway")
        closingBackstops[id] = nil
        closingPanes[id] = nil
        // P4 D3: the pane's death is CONFIRMED here (by the backstop, since
        // no termination ever arrived) - a pending teardown request drains
        // now, not before.
        drainPendingTeardown(for: id)
    }

    /// `PaneSession.onDidClose`'s one consumer. A session only reaches
    /// `.closed` after `closePane(id:)` has already moved it into
    /// `closingPanes` (the synchronous path above, for either an
    /// immediately-closeable state or a later termination delivery) - if
    /// `id` isn't in `closingPanes` here, application quit already reaped it
    /// through its own sweep, and there is nothing left for this callback to
    /// do.
    private func handleSessionDidClose(id: PaneID) {
        guard closingPanes[id] != nil else { return }
        closingBackstops[id]?.cancel()
        closingBackstops[id] = nil
        closingPanes[id] = nil
        // P4 D3: the pane's death is CONFIRMED here - drain any teardown
        // request recorded by `closePane(id:teardown:)` now, never earlier.
        drainPendingTeardown(for: id)
    }

    // MARK: - Workstreams (P2)

    /// Label-only mutations delegate straight through to `WorkstreamRegistry` -
    /// no pane is ever re-keyed by a workstream-level change (matrix row 1).
    ///
    /// AM-6: a newly created workstream is hosted in the front window
    /// (`hostIfUnhosted`) so it never lands where no window can show it.
    @discardableResult
    func createWorkstream(name: String) -> WorkstreamRecord? {
        guard let record = workstreams.createWorkstream(name: name) else { return nil }
        hostIfUnhosted(record.id)
        return record
    }

    func renameWorkstream(id: WorkstreamID, to name: String) {
        workstreams.rename(id: id, to: name)
    }

    func toggleCollapse(id: WorkstreamID) {
        guard let workstream = workstreams.workstreams.first(where: { $0.id == id }) else { return }
        workstreams.setCollapsed(id: id, !workstream.isCollapsed)
    }

    /// Matrix row 2: **confirmation naming the pane count is the caller's
    /// job** (`WorkstreamRailView`) - by the time this runs, the user has
    /// already confirmed. Every LIVE pane in the workstream goes through the
    /// NORMAL `closePane(id:)` path FIRST (SIGTERM ladder, `closingPanes`
    /// retention, its own database row delete) - never a silent kill, never
    /// a silent reparent - and only THEN is the workstream row itself deleted.
    /// `workstreams.panesByWorkstream` (not `panes.filter { $0.workstreamID == id
    /// }`) is the source for which panes belong to this workstream: a live
    /// session's own `workstreamID` can be stale for exactly as long as a
    /// `movePane` write is in flight, and this must never close the WRONG
    /// pane on that basis.
    ///
    /// Hermes Agent Support Amendment 2 (D8, step 11): when a running Hermes
    /// pane is present and the confirmation the user saw did not warn about
    /// it (`hermesDisconnectWarned == false`), nothing is closed or deleted
    /// and `.needsHermesConfirmation` asks the caller to confirm again with
    /// the Hermes sentence. Otherwise the body below is unchanged.
    @discardableResult
    func deleteWorkstream(id: WorkstreamID, hermesDisconnectWarned: Bool = false) -> WorkstreamDeleteOutcome {
        if !hermesDisconnectWarned, Self.hasRunningHermesPane(in: liveSessions(inWorkstream: id)) {
            return .needsHermesConfirmation
        }
        let paneIDs = (workstreams.panesByWorkstream[id] ?? []).map(\.id)
        for paneID in paneIDs {
            apiChatPanes[paneID]?.cancel()
            closePane(id: paneID)
        }
        // P5.3, row C2: the window is never closed for hosting nothing, but
        // the deleted workstream must not linger in the hosting map -
        // unhosted BEFORE the row itself is deleted, so the persist below
        // still targets a real `workstream` row rather than racing the
        // delete. `forgetLastClosedHostedWorkstream` clears row F9's stale
        // reopen-chooser pointer if this was it.
        // MCP Server Definitions, R8, SP-M12: tombstone this workstream's
        // secure MCP entries BEFORE the row delete, and reload/sweep AFTER -
        // same shape as `onWillRemoveProject`/`onDidRemoveProject` above.
        mcpServers.prepareForWorkstreamRemoval(workstreamID: id)
        windows.host(workstream: id, in: nil)
        workstreams.deleteWorkstream(id: id)
        mcpServers.load()
        mcpServers.sweepTombstonedSecrets()
        windows.forgetLastClosedHostedWorkstream(id)
        // Row C11, Amendment 4 finding 7: UI-unreachable by construction -
        // delete lives only on a header, a header exists only for a hosted
        // workstream, and hosting clears closed (SP-2/SP-7), so no UI path
        // ever deletes a workstream that is still closed. Kept anyway
        // because `deleteWorkstream(id:)` is callable directly on a closed
        // workstream through the model API, and this line is what keeps
        // `closedWorkstreams ⊆ existing workstreams` true for every such
        // caller - without it a deleted id lingers in `closedWorkstreams`
        // and `isClosed` answers `true` for a workstream that no longer
        // exists.
        windows.forgetClosed(id)
        return .deleted
    }

    /// Sidebar Polish (2026-10-14), user request: "reorder the panes within
    /// a [workstream] by dragging them up or down". The rail's `.onMove`
    /// hands SwiftUI's offsets over THIS workstream's rows, which
    /// `railModel` builds one-to-one, in order, from
    /// `workstreams.panesByWorkstream[workstreamID]` - so the offsets index
    /// that same list here. Row-only: no `PaneSession` is touched (Rule 1),
    /// and the window's Cmd-1...Cmd-9 ordinals follow automatically, since
    /// `visiblePaneRuntimes(inWindow:)` reads the same stored order. An
    /// offset outside the list (a stale drag) changes nothing.
    @discardableResult
    func movePanes(inWorkstream workstreamID: WorkstreamID, fromOffsets source: IndexSet, toOffset destination: Int) -> Bool {
        let current = (workstreams.panesByWorkstream[workstreamID] ?? []).map(\.id)
        guard let reordered = PaneOrder.reordered(current, fromOffsets: source, toOffset: destination), reordered != current else { return false }
        return workstreams.reorderPanes(inWorkstream: workstreamID, orderedIDs: reordered)
    }

    /// Reorders the workstreams hosted in this window within their existing
    /// slots in the registry. Resolve both IDs against the live order at drop.
    @discardableResult
    func moveWorkstream(_ source: WorkstreamID, to target: WorkstreamDropTarget, inWindow windowID: WindowID) -> Bool {
        guard source != target.id else { return false }
        let hosted = Set(windows.hostedWorkstreams(in: windowID))
        let current = workstreams.workstreams.map(\.id)
        let hostedSlots = current.indices.filter { hosted.contains(current[$0]) }
        let visible = hostedSlots.map { current[$0] }
        guard let sourceIndex = visible.firstIndex(of: source),
              let targetIndex = visible.firstIndex(of: target.id) else { return false }

        let destination = target.position == .after ? targetIndex + 1 : targetIndex
        guard let reordered = PaneOrder.reordered(visible, fromOffsets: IndexSet(integer: sourceIndex), toOffset: destination),
              reordered != visible else { return false }

        var ordered = current
        for (slot, id) in zip(hostedSlots, reordered) {
            ordered[slot] = id
        }
        return workstreams.reorderWorkstreams(expectedIDs: current, orderedIDs: ordered)
    }

    /// Matrix row 4: row-only. The `PaneSession` object, its `PaneID`, its
    /// `terminalView`, and its child process are all untouched (Rule 1) -
    /// only the persisted `pane.workstreamId` and the live session's own
    /// `workstreamID` metadata field change, and only AFTER the store write
    /// succeeds (`updateWorkstreamID(_:)` is never called speculatively ahead
    /// of the write - a failed move must not leave the live session
    /// disagreeing with what is actually on disk).
    func movePane(id: PaneID, toWorkstream workstreamID: WorkstreamID) {
        if let chat = apiChatPanes[id] {
            workstreams.movePane(id: id, toWorkstream: workstreamID)
            guard let record = workstreams.panesByWorkstream[workstreamID]?.first(where: { $0.id == id }) else { return }
            chat.updatePane(record)
            hostIfUnhosted(workstreamID)
            return
        }
        guard let session = panes.first(where: { $0.id == id }) else { return }
        let sourceWorkstreamID = session.workstreamID

        // Amendment 3, finding 3 (row R3-3d): captured BEFORE the move, the
        // same AM-9 shape `closePane` uses just above - the source
        // workstream's panes (unfiltered by collapse) and whether its
        // memory named the pane about to move. Read here, before
        // `workstreams.movePane` drops this pane's record from
        // `panesByWorkstream[sourceWorkstreamID]`, for the same reason
        // `closePane`'s own capture cannot be deferred: a post-move
        // re-query has already lost it.
        let sourceWorkstreamPanes = (workstreams.panesByWorkstream[sourceWorkstreamID] ?? []).compactMap { record in panes.first(where: { $0.id == record.id }) }
        let sourceIndexOfMovedPane = sourceWorkstreamPanes.firstIndex(where: { $0.id == id })
        let sourceMemoryNamedTheMovedPane = windows.selectedPane(inWorkstream: sourceWorkstreamID) == id

        workstreams.movePane(id: id, toWorkstream: workstreamID)
        // `WorkstreamRegistry.movePane` reloads on success; a no-op write
        // (already in that workstream, or a swallowed failure surfaced only via
        // `lastSaveError`) must not update the live session to a workstream it
        // was never actually moved to - re-derive from the just-reloaded
        // `panesByWorkstream` rather than trusting the requested `workstreamID`
        // blindly.
        if let record = workstreams.panesByWorkstream[workstreamID]?.first(where: { $0.id == id }) {
            session.updateWorkstreamID(record.workstreamId)
            // AM-6: after the store write is confirmed (never speculatively
            // ahead of it, matching this function's existing discipline), a
            // move into a workstream hosted nowhere brings it into the front
            // window rather than leaving the pane invisible.
            hostIfUnhosted(workstreamID)

            // Amendment 3, finding 3: repair the SOURCE workstream's
            // memory only after the move is confirmed, using the same
            // neighbour rule AM-9 uses on close - the pane at the moved
            // pane's own index among the panes that remain, or `nil` when
            // none remain. Only touches the memory when it named THIS
            // pane; a memory already pointing at a different pane is left
            // alone (the permit, row R3-3d).
            if sourceMemoryNamedTheMovedPane {
                let remainingInSource = sourceWorkstreamPanes.filter { $0.id != id }
                if remainingInSource.isEmpty {
                    windows.setSelectedPane(inWorkstream: sourceWorkstreamID, to: nil)
                } else {
                    let clampedIndex = min(sourceIndexOfMovedPane ?? 0, remainingInSource.count - 1)
                    windows.setSelectedPane(inWorkstream: sourceWorkstreamID, to: remainingInSource[clampedIndex].id)
                }
            }
        }
    }

    /// The workstream-level half of D3's Phase 2: spawns every `.dormant`
    /// and `.resumeFailed` pane in this workstream. Iterates and calls
    /// `PaneSession.resume()` per pane, which is itself idempotent by state
    /// (matrix row 17: "Resume Workstream pressed twice quickly") - so this
    /// method needs no guard of its own beyond that.
    ///
    /// Applies `lastContentSize` (if known) to each pane BEFORE resuming it,
    /// the same defensive step `openPane` already takes for a newly opened
    /// pane - a restored pane that has never been individually selected/
    /// attached has never had AppKit lay it out, and without this it would
    /// spawn against SwiftTerm's unlaid-out 80x25 default instead of the
    /// window's real current size.
    func resumeWorkstream(id: WorkstreamID) {
        // `workstreams.panesByWorkstream` (row-accurate), not `panes.filter {
        // $0.workstreamID == id }` - see `deleteWorkstream(id:)`'s identical
        // reasoning for why the live session's own `workstreamID` metadata can
        // briefly disagree with the database during an in-flight move.
        let paneIDs = (workstreams.panesByWorkstream[id] ?? []).map(\.id)
        for paneID in paneIDs {
            guard let runtime = runtime(id: paneID) else { continue }
            switch runtime {
            case .terminal(let session):
                if let lastContentSize {
                    session.applyGeometry(size: lastContentSize)
                }
                session.resume()
            case .apiChat:
                break
            case .unavailable:
                break
            }
        }
    }

    // MARK: - Project management (Workstream Close and Project Manager, slice D)

    /// Registers a folder as a project without opening a pane (row P2) -
    /// unlike `ProjectChooserSheet.addFolder()`/`registry.addProject`, which
    /// silently returns the EXISTING record on a duplicate path and then
    /// opens a pane against it. This refuses the duplicate by name instead
    /// (`.refusedAlreadyRegistered`), because the Projects window has no
    /// pane to open into and a silent "success" here would register nothing
    /// new while telling the caller it did.
    func createProject(folderPath: String, displayName: String) -> ProjectMutationOutcome {
        guard !registry.isReadOnly else { return .refusedReadOnly }
        let canonicalPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        if let existing = registry.projects.first(where: { $0.folderPath == canonicalPath }) {
            return .refusedAlreadyRegistered(existingDisplayName: existing.displayName)
        }
        switch registry.addProject(folderPath: folderPath, displayName: displayName) {
        case .success(let record):
            // Amendment 5, finding 4: probed the same way
            // `ProjectChooserSheet.addFolder()` already does, and
            // `changeProjectFolder` does on a successful move - without
            // this, a project created here (never through the chooser) had
            // no branch until the next whole-registry `refreshBranches()`
            // happened to run.
            Task { [weak self] in
                await self?.registry.refreshBranch(for: record.id)
            }
            return .applied
        case .failure(.saveFailed(let reason)):
            // Amendment 5, finding 1: a save failure is never folded into
            // `.refusedFolder` - the folder itself was fine; the problem is
            // the write. Mapped straight through so the window's message is
            // the ONE saveFailed sentence, not a "\(path) is..." shaped one.
            return .saveFailed(reason)
        case .failure(let error):
            return .refusedFolder(error, path: canonicalPath)
        }
    }

    /// Renames a project, then its matching panes' rows, then their live
    /// sessions (rows P5-P12, safety property SP-12). Replaces
    /// `projectDidRename(id:)`, deleted at this slice (plan section 4.4/7):
    /// unlike that method, which renamed EVERY live pane of the project
    /// (erasing a deliberately different name like "App Terminal") and
    /// wrote no row at all (defect D3, so the rail reverted at the next
    /// relaunch), this renames ONLY a pane whose stored name equals the old
    /// project name or starts with it plus one space (question 9 (a)), and
    /// writes the row BEFORE it updates the live session, in one
    /// `WorkstreamRegistry.renamePanes` transaction.
    ///
    /// If that pane-row transaction fails after the project itself saved,
    /// the outcome is still `.applied` (the project change did commit); no
    /// pane is renamed, live or on disk, and the failure reaches
    /// `workstreams.lastSaveError` (an existing banner), set by
    /// `renamePanes` itself.
    func renameProject(id: UUID, to name: String) -> ProjectMutationOutcome {
        guard let oldName = registry.record(id: id)?.displayName else { return .refusedNotFound }
        let outcome = registry.rename(id: id, to: name)
        guard outcome == .applied else { return outcome }
        guard let newName = registry.record(id: id)?.displayName else { return outcome }

        var renames: [PaneID: String] = [:]
        for rows in workstreams.panesByWorkstream.values {
            for row in rows where row.projectId == id {
                if let renamed = Self.renamedPaneName(current: row.displayName, oldProjectName: oldName, newProjectName: newName) {
                    renames[row.id] = renamed
                }
            }
        }
        guard !renames.isEmpty else { return outcome }

        do {
            try workstreams.renamePanes(renames)
        } catch {
            // SP-12: the project change already committed above
            // (`outcome == .applied`); the row failure is folded into
            // `workstreams.lastSaveError` by `renamePanes` itself and
            // surfaced via `registryBanners`. No live session is touched.
            return outcome
        }

        for (paneID, renamed) in renames {
            if let session = panes.first(where: { $0.id == paneID }) {
                session.displayName = renamed
            }
        }
        return outcome
    }

    /// Row P6/P7's match rule: a pane named exactly `oldProjectName` becomes
    /// `newProjectName`; one that starts with `oldProjectName + " "` keeps
    /// its suffix ("App Terminal" becomes "Core Terminal"); anything else
    /// (a different name, a two-space run, a case mismatch) is `nil` - not
    /// renamed. Case-sensitive, exact `String ==`/`hasPrefix`, never
    /// case-folded or trimmed.
    private static func renamedPaneName(current: String, oldProjectName: String, newProjectName: String) -> String? {
        if current == oldProjectName {
            return newProjectName
        }
        let prefix = oldProjectName + " "
        guard current.hasPrefix(prefix) else { return nil }
        return newProjectName + " " + current.dropFirst(prefix.count)
    }

    /// Points a project at another folder; panes keep theirs (rows P13-P18,
    /// Rule 4). The worktree guards (row P17, `.refusedWorktreeFolder`;
    /// Amendment 5 finding 3, `.refusedTargetIsWorktree`) live here rather
    /// than in `ProjectRegistry`, which has no knowledge of
    /// `WorktreeRegistry`: a project whose CURRENT folder is a live
    /// worktree (any non-`.removed` record at that path) cannot be
    /// re-pointed, because a worktree is moved with `git`, not by editing
    /// the project row - and a project cannot be pointed AT a live
    /// worktree's folder either, the state P24's orphaned-worktree recovery
    /// can otherwise leave behind. Both checked through
    /// `liveWorktree(atFolder:)`'s canonical comparison, and only when the
    /// folder is actually changing, so the no-op permit (the project's own
    /// folder in another spelling) still applies to a worktree project. On
    /// success, re-probes the branch at the NEW folder (row P13's branch
    /// row) - fire-and-forget, matching every other `refreshBranch(for:)`
    /// caller in this file.
    func changeProjectFolder(id: UUID, to folderPath: String) -> ProjectMutationOutcome {
        guard let project = registry.record(id: id) else { return .refusedNotFound }
        let canonicalPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        if canonicalPath != project.folderPath {
            // Amendment 5, finding 3: both the SOURCE (the project's
            // current folder) and the TARGET (where it would move to) are
            // checked against live worktrees now, each through
            // `liveWorktree(atFolder:)`'s canonical comparison - before
            // this fix only the source was checked, and only by a plain
            // string equality that missed a worktree reached through a
            // symlink.
            if let sourceWorktree = liveWorktree(atFolder: project.folderPath) {
                return .refusedWorktreeFolder(branch: sourceWorktree.branch)
            }
            if let targetWorktree = liveWorktree(atFolder: canonicalPath) {
                return .refusedTargetIsWorktree(branch: targetWorktree.branch)
            }
        }

        let outcome = registry.changeFolder(id: id, to: folderPath)
        guard outcome == .applied else { return outcome }
        Task { [weak self] in
            await self?.registry.refreshBranch(for: id)
        }
        return outcome
    }

    /// Amendment 5, finding 3: the live (non-`.removed`) worktree record
    /// whose `worktreePath` names the same folder as `folder`, compared
    /// through `CanonicalPathGuard.canonical(_:)` on BOTH sides - never a
    /// plain string comparison, which `standardizedFileURL` (what a project
    /// folder is stored as) does not make safe: a folder reached through a
    /// real symlink stays unresolved by it, so a worktree recorded at its
    /// resolved path would never match. Falls back to the standardized
    /// string when canonicalisation throws (a folder that no longer
    /// resolves, say), the same "canonical, falling back to standardized"
    /// shape `createWorktreePane` step e already uses for its own
    /// `CanonicalPathGuard.canonical` call. The single helper behind THREE
    /// call sites (the source refusal, the new target refusal, and
    /// `projectDeletionImpact`'s `worktreeBranch`), so all three agree on
    /// what "this folder is a live worktree" means.
    private func liveWorktree(atFolder folder: String) -> WorktreeRecord? {
        let target = (try? CanonicalPathGuard.canonical(folder)) ?? URL(fileURLWithPath: folder).standardizedFileURL.path
        return worktrees.records.first { record in
            guard record.state != .removed else { return false }
            let recordPath = (try? CanonicalPathGuard.canonical(record.worktreePath)) ?? record.worktreePath
            return recordPath == target
        }
    }

    /// What deleting `id` would do, for the confirmation (row P19); `nil`
    /// for an id that is not registered. Every count is scoped to THIS
    /// project only: `savedPaneCount` is pane ROWS across every workstream
    /// (a dormant restored row counts), `runningPaneCount` is LIVE panes in
    /// `.running` (the dormant one does not), `variableCount`/
    /// `secureVariableCount` come from `environment.variables` (never the
    /// global scope or another project's), `hasDisplayProfile` from the
    /// display-profile project assignment, and `worktreeBranch` from a
    /// non-`.removed` worktree record at this project's folder (a
    /// `.removed` record at the same path is ignored, row P24).
    func projectDeletionImpact(id: UUID) -> ProjectDeletionImpact? {
        guard let project = registry.record(id: id) else { return nil }
        var savedPaneCount = 0
        for rows in workstreams.panesByWorkstream.values {
            savedPaneCount += rows.count { $0.projectId == id }
        }
        let runningPaneCount = panes.count { $0.projectID == id && $0.state == .running }
        let variableCount = environment.variables.count { $0.projectId == id }
        let secureVariableCount = environment.variables.count { $0.projectId == id && $0.isSecure }
        let hasDisplayProfile = displayProfiles.snapshot.projectAssignments[id] != nil
        // Amendment 5, finding 3 (row R5-3e): the same canonical lookup
        // `changeProjectFolder` uses, so a worktree reached through a
        // symlinked project folder is still found here too.
        let worktreeBranch = liveWorktree(atFolder: project.folderPath)?.branch
        // Only final assignments delete a definition; shared definitions
        // retain their identity and credentials for the other projects.
        let mcpServerCount = mcpServers.servers.count { $0.scope == .project(id) }
        let mcpSharedServerCount = mcpServers.servers.count {
            guard case .projects(let ids) = $0.scope else { return false }
            return ids.count > 1 && ids.contains(id)
        }
        return ProjectDeletionImpact(
            projectName: project.displayName,
            savedPaneCount: savedPaneCount,
            runningPaneCount: runningPaneCount,
            variableCount: variableCount,
            secureVariableCount: secureVariableCount,
            hasDisplayProfile: hasDisplayProfile,
            worktreeBranch: worktreeBranch,
            mcpServerCount: mcpServerCount,
            mcpSharedServerCount: mcpSharedServerCount
        )
    }

    /// Deletes a project; its panes stay open and are unlinked (rows
    /// P20-P26, safety property SP-10). A pure delegate: `ProjectRegistry
    /// .remove(id:)` already refuses read-only and a missing id before
    /// mutating (property SP-9), and its `onWillRemoveProject`/
    /// `onDidRemoveProject` hooks (wired in `bootstrap()`) already
    /// tombstone/sweep secure values and, at this slice, detach every live
    /// pane still holding this project's id
    /// (`detachLivePanes(fromRemovedProject:)`) - so this method adds
    /// nothing beyond forwarding, deliberately, rather than a second copy
    /// of that wiring.
    func deleteProject(id: UUID) -> ProjectMutationOutcome {
        registry.remove(id: id)
    }

    /// Slice D (row P20, defect D2, safety property SP-10): unlinks every
    /// live pane still holding `projectID`, never closing or signalling any
    /// of them - `forgetRemovedProject()` only clears the id, leaving state
    /// and folder untouched. Called from `onDidRemoveProject`, AFTER the
    /// row cascade (`pane.projectId ON DELETE SET NULL`) has already
    /// committed, so a live session's `projectID` never outlives the id its
    /// own row just lost.
    private func detachLivePanes(fromRemovedProject projectID: UUID) {
        for session in panes where session.projectID == projectID {
            session.forgetRemovedProject()
        }
    }

    /// Slice D (row P1's per-project summary line): the display profile
    /// assigned to a project, or `nil` for none - `ProjectsWindowView`
    /// cannot read `workspace.displayProfiles` as a property
    /// (`WindowScopedSelectionSourceScanTests`'s roster carries no such
    /// entry), so this is a method call instead, the same shape
    /// `projectDeletionImpact(id:)` already uses for `hasDisplayProfile`.
    func displayProfileName(forProject id: UUID) -> String? {
        guard let profileID = displayProfiles.snapshot.projectAssignments[id] else { return nil }
        return displayProfiles.snapshot.profiles.first { $0.id == profileID }?.name
    }

    // MARK: - Branch refresh

    /// Refreshes `PaneSession.observedBranch` for every LIVE pane, via the
    /// same `GitBranchProbe` the registry uses for `ProjectRecord
    /// .defaultBranch` - but keyed on each pane's OWN `identity.folderPath`,
    /// not on its `projectID`'s registry record, since a live pane's actual
    /// checked-out branch can differ from the project's inferred default
    /// (a worktree, a feature branch) and can change under it independent
    /// of anything the registry tracks (recovery matrix: "branch changes
    /// under a live pane | `observedBranch` updates on next refresh; rail
    /// subtitle changes; NOTHING invalidated, no pane re-keyed" -
    /// `PaneIdentity.branch` itself stays `nil` throughout this slice, per
    /// design note 5.3).
    ///
    /// Called wherever `registry.rescanAvailability()` is called
    /// (`bootstrap()`'s initial load and the `didBecomeActive` observer) -
    /// same "recheck on activation" cadence, for the same reason: a pane's
    /// folder can change state (missing, or here, a different branch)
    /// while the app is backgrounded, and there is no other trigger that
    /// would notice. `async` because it probes `git` per pane; never
    /// awaited by its callers beyond handing it to a detached `Task`, so a
    /// slow/hung repo (bounded by `GitBranchProbe`'s own 5s-per-invocation
    /// timeout) never blocks bootstrap or the notification callback itself.
    /// A folder that is not a repository clears `observedBranch` back to
    /// `nil` rather than leaving a stale branch name showing.
    func refreshObservedBranches() async {
        for session in panes {
            await refreshObservedBranch(for: session)
        }
    }

    /// The per-session half of `refreshObservedBranches()`, split out so
    /// `openPane` can probe just the pane it just opened (F1) instead of
    /// every live pane. Goes through the injected `branchProbe`, never
    /// `GitBranchProbe.probe` directly, so both call sites are test-seamed
    /// the same way.
    ///
    /// P2 §0.5 fix (matrix row 29): `observedBranch` is cleared ONLY on a
    /// POSITIVE "this folder exists and is not a repository" answer
    /// (`!info.isRepository && !info.probeFailed`), never on a probe
    /// FAILURE - a transient `git` hang or a missing executable must not
    /// blank a correct branch subtitle. Same fix, same reasoning, as
    /// `ProjectRegistry.refreshBranches()`'s identical change.
    private func refreshObservedBranch(for session: PaneSession) async {
        let info = await branchProbe(session.identity.folderPath)
        guard !info.probeFailed else { return }
        session.observedBranch = info.isRepository ? (info.currentBranch ?? info.defaultBranch) : nil
    }

    // MARK: - Geometry broadcast

    /// Wired as `PaneContainerView.onLayout` by `ConsoleRootView`, which
    /// passes its own window's id. P5.3 (row C12, property S3.3): stores
    /// the size into `windows.contentSizes[windowID]` and broadcasts it to
    /// every live session whose workstream is hosted by THAT window,
    /// attached or not - never to a pane in another window, and never to
    /// `closingPanes`. `lastContentSize` (app-wide) is still recorded, as
    /// row C13's explicit FALLBACK for a pane opening into a window that
    /// has never laid out - a fallback, never a broadcast.
    ///
    /// **The old `contentSizeDidChange(_:)` is deleted, not kept as a
    /// forwarding overload** - an overload is the undiscriminated door this
    /// slice closes, exactly as P5.1 refused to keep `sendToChild` as an
    /// alias.
    ///
    /// **Row C13's three-step seeding chain lives in `PaneSession
    /// .applyGeometry`/`openPane`, not here** - this method only stores and
    /// broadcasts; `lastContentSize` (app-wide) is recorded on every call as
    /// the documented FALLBACK, never itself a broadcast.
    func contentSizeDidChange(windowID: WindowID, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        lastContentSize = size
        windows.noteContentSize(size, for: windowID)
        let hosted = Set(windows.hostedWorkstreams(in: windowID))
        for session in panes where hosted.contains(session.workstreamID) {
            session.applyGeometry(size: size)
        }
    }

    // MARK: - Windows (P5.3)

    /// Row W7/W22/C-E: the ordinal space Cmd-1...Cmd-9 select over, scoped
    /// to ONE window - `visiblePanes` (global, unchanged) filtered to
    /// workstreams hosted by `id`, in the same stable order. `nil` (no key
    /// window) is an EMPTY space: every ordinal is a no-op.
    func visiblePanes(inWindow id: WindowID?) -> [PaneSession] {
        guard let id else { return [] }
        let hosted = Set(windows.hostedWorkstreams(in: id))
        return visiblePanes.filter { hosted.contains($0.workstreamID) }
    }

    /// Mixed runtime ordering for rendering and pane commands. The legacy
    /// terminal accessor above remains source compatible for PTY callers.
    func visiblePaneRuntimes(inWindow id: WindowID?) -> [PaneRuntime] {
        guard let id else { return [] }
        let terminalByID = visiblePanes(inWindow: id).reduce(into: [PaneID: PaneSession]()) {
            $0[$1.id] = $1
        }
        let hosted = Set(windows.hostedWorkstreams(in: id))
        var result: [PaneRuntime] = []
        for workstream in workstreams.workstreams where hosted.contains(workstream.id) && !workstream.isCollapsed {
            for record in workstreams.panesByWorkstream[workstream.id] ?? [] {
                if let terminal = terminalByID[record.id] {
                    result.append(.terminal(terminal))
                } else if let runtime = runtime(id: record.id) {
                    result.append(runtime)
                }
            }
        }
        return result
    }

    /// The pane a window is showing: the remembered pane
    /// (`windows.selectedPane(inWorkstream:)`, the per-workstream memory
    /// `setSelectedPaneID` writes alongside the global `appState
    /// .selectedPaneId`, plan correction 2.4) of the workstream the window shows
    /// (`WindowRecord.selectedWorkstreamId`, falling back to its first
    /// hosted workstream). Property S3.11(b): a selection in another
    /// window's workstream never changes this.
    func presentedPane(inWindow id: WindowID) -> PaneSession? {
        guard let workstreamID = presentedWorkstream(inWindow: id) else { return nil }
        guard let paneID = windows.selectedPane(inWorkstream: workstreamID) else { return nil }
        // Amendment 3, finding 3: a remembered pane counts only while it is
        // STILL a member of the workstream that remembers it - `movePane`
        // repairs the memory itself, but this guard is what keeps a stale
        // write (a direct store mutation, a failed repair) from presenting
        // one pane in two windows at once (Rule 1).
        guard let pane = panes.first(where: { $0.id == paneID }), pane.workstreamID == workstreamID else { return nil }
        return pane
    }

    /// Window-facing mixed counterpart to `presentedPane(inWindow:)`.
    func presentedRuntime(inWindow id: WindowID) -> PaneRuntime? {
        if let pane = presentedPane(inWindow: id) { return .terminal(pane) }
        guard let workstreamID = presentedWorkstream(inWindow: id),
              let paneID = windows.selectedPane(inWorkstream: workstreamID),
              let record = workstreams.panesByWorkstream[workstreamID]?.first(where: { $0.id == paneID }) else { return nil }
        return runtime(id: record.id)
    }

    /// One entry of a window's display-profile menu: `nil` is "use the
    /// default" (the project's, then the global profile).
    struct DisplayProfileChoice: Identifiable, Equatable {
        let profileID: DisplayProfileID?
        let name: String
        let isSelected: Bool
        var id: String { profileID?.rawValue.uuidString ?? "default" }
    }

    /// Pane Actions slice 7: the header's "Aa" menu for one window - "Use
    /// Default" plus every profile, with the window's current override
    /// marked. A call, not a property read, so a window-scoped view reaches
    /// it through its own `windowID` (Rule 1's roster).
    func displayProfileChoices(inWindow id: WindowID) -> [DisplayProfileChoice] {
        let current = displayProfileID(inWindow: id)
        return [DisplayProfileChoice(profileID: nil, name: "Use Default", isSelected: current == nil)]
            + displayProfiles.profiles.map { DisplayProfileChoice(profileID: $0.id, name: $0.name, isSelected: $0.id == current) }
    }

    /// Pane Actions slice 7: the profile a window overrides with, if any.
    func displayProfileID(inWindow id: WindowID) -> DisplayProfileID? {
        displayProfiles.snapshot.windowAssignments[id]
    }

    /// Pane Actions slice 7: sets or clears a window's profile override;
    /// the registry's change hook re-applies fonts.
    func setDisplayProfile(inWindow id: WindowID, to profileID: DisplayProfileID?) {
        if let refusal = displayProfiles.setWindow(id, to: profileID) {
            Log.store.error("PaneWorkspace: could not set window \(id.rawValue.uuidString, privacy: .public)'s display profile: \(String(describing: refusal), privacy: .public)")
        }
    }

    /// Pane Actions slice 7, row P1: what `session`'s font resolves to now.
    func resolvedDisplayFont(for session: PaneSession) -> ResolvedDisplayFont {
        resolvedDisplayFont(workstreamID: session.workstreamID, projectID: session.projectID)
    }

    /// Window (the window hosting the workstream), then project, then
    /// global, then built-in. Also used before a pane exists, so a new pane
    /// is constructed with its font (row P14).
    private func resolvedDisplayFont(workstreamID: WorkstreamID, projectID: UUID?) -> ResolvedDisplayFont {
        let snapshot = displayProfiles.snapshot
        let window = windows.window(hosting: workstreamID).flatMap { snapshot.windowAssignments[$0] }
        let project = projectID.flatMap { snapshot.projectAssignments[$0] }
        return DisplayProfileResolver.resolve(
            window: displayProfiles.profile(id: window),
            project: displayProfiles.profile(id: project),
            global: displayProfiles.profile(id: snapshot.globalProfileID)
        )
    }

    private func displayFont(workstreamID: WorkstreamID, projectID: UUID?) -> NSFont {
        DisplayProfileResolver.makeFont(resolvedDisplayFont(workstreamID: workstreamID, projectID: projectID), lookup: { NSFont(name: $0, size: $1) }).font
    }

    /// Pane Actions slice 7: re-resolves and applies the font of every pane
    /// whose workstream a window hosts. A pane no window hosts keeps its
    /// last font (row P2): nobody can see it, and a font change would
    /// soft-reset its TUI for nothing. `applyDisplayFont`'s equality guard
    /// makes an unchanged font a no-op (row P8).
    func reapplyDisplayProfiles() {
        for session in panes where windows.window(hosting: session.workstreamID) != nil {
            session.applyDisplayFont(displayFont(workstreamID: session.workstreamID, projectID: session.projectID))
        }
    }

    /// Pane Actions slice 6: the sidebar's whole content for one window.
    /// Sections are the workstreams this window hosts in registry order
    /// (P5.3 C-C); rows are each workstream's stored panes resolved to live
    /// sessions; ordinals come from ONE `visiblePanes(inWindow:)` lookup over
    /// the whole window (a collapsed workstream's rows hold 0); `isSelected`
    /// is this window's `presentedPane(inWindow:)` only (Rule 1, row R1).
    /// Every literal comes from the same `PaneRowView`/`WorkstreamRailView`
    /// statics the old rail used, so nothing the user sees changes meaning.
    /// Slice F: the rows the rail's usage footer renders at `now`. The
    /// rail's one call into the usage state (decision 8). The real default
    /// Codex root is supplied explicitly (never the pure formatter's own
    /// test-convenience default) so the footer never labels it as though it
    /// were a `CODEX_HOME` root.
    func usageRows(now: Date) -> [UsageRowModel] {
        let defaultCodexRoot = CodexSessionTails.defaultSessionsRoot(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path, codexHome: nil).path
        return UsageFormatting.rows(installed: usageMonitor.installed, claude: usageMonitor.claude, codex: usageMonitor.codex, now: now, defaultCodexRoot: defaultCodexRoot, thresholds: usageThresholds.current)
    }

    /// Slice F, SP-F2: whether a Claude pane in `folderPath` gets
    /// KlassTerm's status line. `false` whenever a `.user` or `.managed`
    /// scope defines one, and then the usage monitor records that
    /// KlassTerm yielded for that pane's own config-dir key (decision 2:
    /// yield, never chain; Amendment 7 finding 4: a `.project` yield leaves
    /// usage alone).
    ///
    /// Amendment 7 finding 1: `claudeConfigDir` is the spawn's resolved
    /// `CLAUDE_CONFIG_DIR`. When the variable effective for `projectID` is
    /// SECURE, its value is never read for this check at all - not even the
    /// value already in hand - and is instead treated the same as an
    /// unknown (non-absolute) dir, which fails toward yielding without ever
    /// naming a real path to a file-existence check.
    func shouldInjectStatusLine(folderPath: String, claudeConfigDir: String?, projectID: UUID? = nil) -> Bool {
        var checkedConfigDir = claudeConfigDir
        if let claudeConfigDir, !claudeConfigDir.isEmpty, environment.isSecure(name: "CLAUDE_CONFIG_DIR", forProject: projectID) {
            // Never the real value: any non-empty, non-absolute placeholder
            // takes `definingScope`'s own "unknown dir" branch, which fails
            // toward yielding without reading a file at the real path.
            checkedConfigDir = "secure"
        }
        let scope = statusLineScopeCheck?(folderPath, checkedConfigDir) ?? HookConfigWriter.definingScope(
            folderPath: folderPath,
            homeDirectory: statusLineHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path,
            claudeConfigDir: checkedConfigDir,
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            read: HookConfigWriter.defaultScopeRead
        )
        guard let scope else { return true }
        if scope == .user || scope == .managed {
            usageMonitor.noteClaudeYielded(configDir: claudeConfigDir)
        }
        return false
    }

    func railModel(inWindow id: WindowID) -> RailModel {
        railModel(inWindow: id, visibleRuntimes: visiblePaneRuntimes(inWindow: id))
    }

    /// The rail supplies its already-resolved window runtime list. This keeps
    /// ordinal order, row kinds, and the rendered window on one snapshot.
    func railModel(inWindow id: WindowID, visibleRuntimes: [PaneRuntime]) -> RailModel {
        let hostedIDs = Set(windows.hostedWorkstreams(in: id))
        let hosted = workstreams.workstreams.filter { hostedIDs.contains($0.id) }
        let projects = registry.projects
        let projectChoices = railProjectChoices(for: projects)
        let currentProjectIDs = Set(projects.map(\.id))
        let ordinals = Dictionary(uniqueKeysWithValues: visibleRuntimes.enumerated().map { index, runtime in (runtime.id, index + 1) })
        let presentedID = presentedRuntime(inWindow: id)?.id
        // MCP Server Definitions, R8: built once for the whole rail model,
        // never per-section - one O(definitions) pass rather than one per
        // hosted workstream.
        var mcpServerCountsByWorkstream: [WorkstreamID: Int] = [:]
        for server in mcpServers.servers {
            guard case .workstream(let workstreamID) = server.scope else { continue }
            mcpServerCountsByWorkstream[workstreamID, default: 0] += 1
        }

        let sections = hosted.enumerated().map { index, workstream -> RailSectionModel in
            let records = workstreams.panesByWorkstream[workstream.id] ?? []
            let sessions = records.compactMap { record in panes.first(where: { $0.id == record.id }) }
            let rows = records.enumerated().map { recordIndex, record -> RailRowModel in
                let sameNameIndices = records.indices.filter { records[$0].displayName == record.displayName }
                let suffix = sameNameIndices.count > 1 && sameNameIndices.firstIndex(of: recordIndex) != nil
                    ? " #\((sameNameIndices.firstIndex(of: recordIndex) ?? 0) + 1)" : ""
                if let session = panes.first(where: { $0.id == record.id }) {
                    let attention = session.attention
                    return RailRowModel(
                    id: session.id,
                    ordinal: ordinals[session.id] ?? 0,
                    title: RailRowModel.title(sessionTitle: session.sessionTitle, displayName: session.displayName, suffix: suffix),
                    subtitle: RailRowModel.subtitle(sessionTitle: session.sessionTitle, displayName: session.displayName, suffix: suffix),
                    status: RailPaneStatus(terminalState: session.state),
                    attentionIndicator: RailAttentionIndicator(attention: attention),
                    hookChannelBadge: PaneRowView.hookChannelBadge(for: session.hookChannelState, cli: session.cli),
                    hookChannelTooltip: PaneRowView.hookChannelBadge(for: session.hookChannelState, cli: session.cli) == nil ? nil : PaneRowView.attentionUnavailableTooltip(for: session.hookChannelState),
                    needsYouAvailabilityBadge: session.state == .running ? PaneRowView.needsYouAvailabilityBadge(for: session.needsYouAvailability) : nil,
                    branch: session.observedBranch,
                    isMissing: WorkstreamRailView.isMissing(session),
                    isSelected: session.id == presentedID,
                    kindSymbol: session.cli.kindSymbol,
                    kindTint: session.cli.kindTint
                )
                }
                if let chat = apiChatPanes[record.id] {
                // Q1: a chat row shows the same Working indicator while a
                // request is being prepared or is in flight.
                let chatIndicator: RailAttentionIndicator?
                switch chat.state {
                case .preparing, .sending: chatIndicator = .working
                default: chatIndicator = nil
                }
                    return RailRowModel(id: record.id, ordinal: ordinals[record.id] ?? 0, title: record.displayName + suffix, subtitle: nil, status: RailPaneStatus(chatState: chat.state, hasUnseenReply: chat.hasUnseenReply), attentionIndicator: chatIndicator, hookChannelBadge: nil, hookChannelTooltip: nil, needsYouAvailabilityBadge: nil, branch: nil, isMissing: false, isSelected: record.id == presentedID, kindSymbol: "bubble.left.and.bubble.right")
                }
                return RailRowModel(id: record.id, ordinal: ordinals[record.id] ?? 0, title: record.displayName + suffix, subtitle: nil, status: .unavailable, attentionIndicator: nil, hookChannelBadge: nil, hookChannelTooltip: nil, needsYouAvailabilityBadge: nil, branch: nil, isMissing: false, isSelected: record.id == presentedID, kindSymbol: "exclamationmark.triangle")
            }
            return RailSectionModel(
                id: workstream.id,
                title: workstream.name + WorkstreamRailView.disambiguationSuffix(for: index, in: hosted),
                isExpanded: !workstream.isCollapsed,
                paneCount: records.count,
                terminalPaneCount: sessions.count,
                runningCount: sessions.filter { $0.state == .running }.count,
                worktreeCount: sessions.filter { worktrees.record(forPane: $0.id) != nil }.count,
                needsYouCount: sessions.filter { $0.attention == .needsYou }.count,
                hasDormantPane: sessions.contains { session in
                    switch session.state {
                    case .dormant, .resumeFailed: return true
                    default: return false
                    }
                },
                defaultProjectID: workstreams.defaultProjectID(for: workstream.id).flatMap {
                    currentProjectIDs.contains($0) ? $0 : nil
                },
                mcpServerCount: mcpServerCountsByWorkstream[workstream.id] ?? 0,
                rows: rows
            )
        }
        // Inter-Session Messaging, Slice C: only panes hosted in THIS
        // window's sections, matching what the rail actually renders -
        // never a workspace-wide count, which would include a pane no
        // section here shows.
        let hostedPaneIDs = hosted.flatMap { workstreams.panesByWorkstream[$0.id] ?? [] }.map(\.id)
        let waitingMessages = messages.waitingCounts(for: hostedPaneIDs)
        var waitingBlockedReasons: [PaneID: String] = [:]
        for paneID in waitingMessages.keys {
            if let notice = codexPickupNotice(paneID: paneID, at: attention.now()) {
                // Amendment 1 Step 8 (D8): an overdue pickup hold replaces
                // the gate's reason.
                waitingBlockedReasons[paneID] = notice
            } else if case .closed(let block) = peerReleaseGate(paneID: paneID) {
                waitingBlockedReasons[paneID] = peerReleaseBlockedReason(block, paneID: paneID, at: attention.now())
            }
        }
        return RailModel(sections: sections, projectChoices: projectChoices, waitingMessages: waitingMessages, waitingBlockedReasons: waitingBlockedReasons)
    }

    private func railProjectChoices(for projects: [ProjectRecord]) -> [WorkstreamProjectChoice] {
        let locale = Locale.current
        if let cached = railProjectChoiceCache,
           cached.localeIdentifier == locale.identifier,
           cached.projects == projects {
            return cached.choices
        }

        // The stable sort keeps registry order when display names compare equal.
        let choices = projects.sorted { lhs, rhs in
            lhs.displayName.compare(
                rhs.displayName,
                options: [.caseInsensitive, .numeric],
                locale: locale
            ) == .orderedAscending
        }.map {
            WorkstreamProjectChoice(id: $0.id, title: "\($0.displayName) - \($0.folderPath)")
        }
        railProjectChoiceCache = (projects: projects, localeIdentifier: locale.identifier, choices: choices)
        return choices
    }

    @discardableResult
    func openPaneInDefaultProject(
        workstreamID: WorkstreamID,
        cli: CLIKind,
        inWindow windowID: WindowID
    ) -> WorkstreamQuickPaneOutcome {
        // Every input is resolved at click time. In particular, neither the
        // project record nor its folder may be captured by a transient menu.
        guard windows.window(hosting: workstreamID) == windowID else {
            windows.setPaneActionNotice(inWindow: windowID, to: "That workstream is no longer in this window.")
            return .refusedNotHostedHere
        }
        guard workstreams.workstreams.contains(where: { $0.id == workstreamID }) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "That workstream no longer exists.")
            return .refusedWorkstreamGone
        }
        guard let projectID = workstreams.defaultProjectID(for: workstreamID) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "This workstream has no default project.")
            return .refusedNoDefault
        }
        guard let project = registry.record(id: projectID) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "The default project no longer exists.")
            return .refusedProjectGone
        }
        guard folderExists(project.folderPath) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "Cannot open a new pane: the folder no longer exists at \(project.folderPath).")
            return .refusedFolderMissing(project.folderPath)
        }

        let pane = openPane(record: project, workstreamID: workstreamID, cli: cli)
        guard panes.contains(where: { $0.id == pane.id }) else {
            let reason = lastPaneOpenFailure ?? "The pane could not be opened."
            windows.setPaneActionNotice(inWindow: windowID, to: reason)
            return .openFailed(reason)
        }
        windows.setPaneActionNotice(inWindow: windowID, to: nil)
        return .opened(pane.id)
    }

    /// P5.3 Amendment 2 (A2-3 point 2): non-private as of this amendment -
    /// `ProjectChooserSheet`/`NewWorktreeSheet` seed their selection from
    /// this rather than duplicating its fallback logic. Making it
    /// non-private is what brings it into AM-P2's derived set, where it now
    /// has a genuine cross-file caller.
    func presentedWorkstream(inWindow id: WindowID) -> WorkstreamID? {
        let hosted = Set(windows.hostedWorkstreams(in: id))
        if let record = windows.windows.first(where: { $0.id == id }),
           let selected = record.selectedWorkstreamId,
           hosted.contains(selected) {
            return selected
        }
        // AM-5: deterministic and agrees with the rail - the first hosted
        // workstream by REGISTRY order (the order `WorkstreamRailView`
        // itself renders in), never `hostedWorkstreams(in:).first`, a
        // Dictionary filter with no defined order.
        return workstreams.workstreams.first { hosted.contains($0.id) }?.id
    }

    /// C-C: records a `WindowOpenRequest` naming `id`; the `PaneCommands`
    /// body that called this opens a window, and the adoption path
    /// (`adoptWindow(presented:)`) hosts the request's workstream in it.
    /// `PaneWorkspace` cannot open a SwiftUI window itself (plan
    /// correction 2.2).
    func openWorkstreamInNewWindow(_ id: WorkstreamID) {
        pendingWindowOpen = WindowOpenRequest(workstreamID: id, paneID: nil)
    }

    /// Sidebar Polish (2026-10-14): File > New Window opens an EMPTY
    /// window. User report: it "opens a new window with a seemingly random
    /// workstream preloaded into it" - the adoption's `reopenTarget()` pick
    /// (last closed, oldest needs-you, first by ordinal), or a relaunch
    /// row's persisted hosting. Recorded the same way as
    /// `openWorkstreamInNewWindow(_:)`, so the next adoption consumes it;
    /// launch and a Dock reopen raise no request and use ordinary adoption.
    func requestEmptyNewWindow() {
        pendingWindowOpen = WindowOpenRequest(workstreamID: nil, paneID: nil, isEmptyWindow: true)
    }

    /// C-C, amended at AM-4: hosts `id` in the FRONTMOST window
    /// (`windows.frontmostWindowID` - the key window when there is one,
    /// else the last window that was key while it is still open, else the
    /// lowest-ordinal open window). A request is recorded ONLY when no
    /// window is open at all - never merely because nothing is key, the
    /// conflation the pre-amendment code carried (row W17's rule: never a
    /// silent no-op the user cannot see).
    func showWorkstreamInFrontWindow(_ id: WorkstreamID) {
        guard let target = windows.frontmostWindowID else {
            pendingWindowOpen = WindowOpenRequest(workstreamID: id, paneID: nil)
            return
        }
        windows.host(workstream: id, in: target)
    }

    /// Workstream Close slice C (plan section 4.3, Amendment 1 section 4):
    /// closes `workstreamID` in `windowID`. Resolved against live hosting at
    /// call time (R-C1, K9): `.refusedNotHostedHere` when `windowID` does
    /// not host it, with nothing stopped or written. With a live child in
    /// the workstream and `stoppingActivePanes == false`, changes nothing
    /// and returns `.needsConfirmation(activePaneNames:)` (SP-1'a). With no
    /// live child (or `stoppingActivePanes == true`), unhosts and marks
    /// closed in one store write, then stops every pane of the workstream
    /// through `PaneSession.stop()` (resolved from
    /// `workstreams.panesByWorkstream`, never `panes.filter`), withdrawing
    /// the notification of each stopped needs-you pane, and returns
    /// `.closed(stoppedPaneCount:)` counting the panes that had a live
    /// child.
    ///
    /// Hermes Agent Support Amendment 2 (D8, step 10): a confirm
    /// (`stoppingActivePanes == true`) with `hermesDisconnectWarned == false`
    /// while a running Hermes pane is present answers
    /// `.needsConfirmation(activePaneNames:)` again, stopping nothing, so
    /// the user sees the Hermes sentence before the stop. The hosting check
    /// still comes first.
    @discardableResult
    func closeWorkstream(_ workstreamID: WorkstreamID, inWindow windowID: WindowID, stoppingActivePanes: Bool, hermesDisconnectWarned: Bool = false) -> WorkstreamCloseOutcome {
        guard windows.window(hosting: workstreamID) == windowID else {
            return .refusedNotHostedHere
        }

        let sessions = liveSessions(inWorkstream: workstreamID)
        let chats = (workstreams.panesByWorkstream[workstreamID] ?? []).compactMap { apiChatPanes[$0.id] }

        if !stoppingActivePanes {
            let activeNames = Self.activePaneNames(among: sessions) + chats.compactMap { chat in
                if case .sending = chat.state { return chat.pane.displayName }
                if case .preparing = chat.state { return chat.pane.displayName }
                return nil
            }
            if !activeNames.isEmpty {
                return .needsConfirmation(activePaneNames: activeNames)
            }
        } else if !hermesDisconnectWarned, Self.hasRunningHermesPane(in: sessions) {
            let activeNames = Self.activePaneNames(among: sessions) + chats.compactMap { chat in
                if case .sending = chat.state { return chat.pane.displayName }
                if case .preparing = chat.state { return chat.pane.displayName }
                return nil
            }
            return .needsConfirmation(activePaneNames: activeNames)
        }

        windows.closeWorkstream(workstreamID, in: windowID)

        var stoppedCount = 0
        for session in sessions {
            let wasNeedsYou = session.attention == .needsYou
            if session.hasLiveChild {
                stoppedCount += 1
            }
            session.stop()
            if wasNeedsYou {
                attention.notifier.withdraw(paneID: session.id)
            }
        }
        for chat in chats {
            chat.withdrawPendingDestinationConsent()
            if case .sending = chat.state {
                stoppedCount += 1
                chat.cancel()
            } else if case .preparing = chat.state {
                stoppedCount += 1
                chat.cancel()
            }
        }

        return .closed(stoppedPaneCount: stoppedCount)
    }

    /// The live `PaneSession`s of `workstreamID`, in stored (ordinal) order -
    /// resolved from `workstreams.panesByWorkstream`, never `panes.filter`
    /// (the `deleteWorkstream` precedent), so a workstream move that leaves
    /// `panes`' own append order disagreeing with the rows still names the
    /// right panes.
    private func liveSessions(inWorkstream workstreamID: WorkstreamID) -> [PaneSession] {
        let records = workstreams.panesByWorkstream[workstreamID] ?? []
        return records.compactMap { record in panes.first(where: { $0.id == record.id }) }
    }

    /// The one predicate behind the Hermes close and delete warnings: a
    /// Hermes Agent pane with a live child (SP-H10').
    private static func hasRunningHermesPane(in sessions: [PaneSession]) -> Bool {
        sessions.contains { $0.cli == .hermes && $0.hasLiveChild }
    }

    /// Hermes Agent Support Amendment 1, step 9 (SP-H10, row T3w): whether
    /// closing `workstreamID` with its running panes stopped would stop a
    /// Hermes Agent pane with a live child - resolved like
    /// `liveSessions(inWorkstream:)`. The header's close confirmation adds
    /// a fixed sentence when this is `true` (a running Hermes turn is only
    /// disconnected and keeps running in Hermes). A dormant or exited
    /// Hermes pane has no live child and does not count.
    func workstreamCloseStopsHermesPane(_ workstreamID: WorkstreamID) -> Bool {
        Self.hasRunningHermesPane(in: liveSessions(inWorkstream: workstreamID))
    }

    /// Row K9/SP-1'a: the confirmation dialog's names - the rail's own title
    /// (session title, else display name, with the ` #1`/` #2` suffix
    /// computed over the WHOLE workstream, matching what the rail shows),
    /// filtered to the panes with a live child, in stored order.
    private static func activePaneNames(among sessions: [PaneSession]) -> [String] {
        sessions.enumerated().compactMap { index, session in
            guard session.hasLiveChild else { return nil }
            let suffix = WorkstreamRailView.paneDisambiguationSuffix(for: index, in: sessions)
            return RailRowModel.title(sessionTitle: session.sessionTitle, displayName: session.displayName, suffix: suffix)
        }
    }

    /// Workstream Close slice C (row C21): every workstream not hosted by
    /// `id`, grouped closed, then not shown, then in another window, each
    /// group in registry order, with the rail's ` #2` title suffix.
    func reopenableWorkstreams(inWindow id: WindowID) -> [ReopenableWorkstream] {
        let hostedHere = Set(windows.hostedWorkstreams(in: id))
        let candidates = workstreams.workstreams.filter { !hostedHere.contains($0.id) }
        let closed = candidates.filter { windows.isClosed($0.id) }
        let notShown = candidates.filter { !windows.isClosed($0.id) && windows.window(hosting: $0.id) == nil }
        let otherWindow = candidates.filter { !windows.isClosed($0.id) && windows.window(hosting: $0.id) != nil }
        let ordered = closed + notShown + otherWindow

        return ordered.enumerated().map { index, workstream in
            let suffix = WorkstreamRailView.disambiguationSuffix(for: index, in: ordered)
            let placement: ReopenableWorkstream.Placement
            if windows.isClosed(workstream.id) {
                placement = .closed
            } else if windows.window(hosting: workstream.id) == nil {
                placement = .notShown
            } else {
                placement = .otherWindow(label: windowLabel(forWorkstream: workstream.id) ?? "")
            }
            return ReopenableWorkstream(id: workstream.id, title: workstream.name + suffix, placement: placement)
        }
    }

    /// Workstream Close slice C (row C8): hosts `workstreamID` in `windowID`
    /// when that window is open (moving it from another window, and
    /// clearing closed through `WindowRegistry.host`), else does nothing.
    func showWorkstream(_ workstreamID: WorkstreamID, inWindow windowID: WindowID) {
        guard windows.openWindowIDs.contains(windowID) else { return }
        windows.host(workstream: workstreamID, in: windowID)
    }

    /// AM-6, the ninth verb ("created"): a workstream just created, or just
    /// given its first pane, must land where some window can show it. If
    /// `id` is hosted nowhere and a window exists to host it
    /// (`windows.frontmostWindowID`), hosts it there. With zero windows
    /// open, does nothing, deliberately: the workstream stays reachable
    /// through `reopenTarget()`'s `firstByOrdinal` arm at the next adoption,
    /// and through "Show Workstream in This Window" (row AM-R6). Called from
    /// `createWorkstream(name:)`, `openPane(...)`, and `movePane(id:toWorkstream:)`
    /// (in the last case only after the store write is confirmed, never
    /// speculatively, matching that function's existing discipline).
    private func hostIfUnhosted(_ workstreamID: WorkstreamID) {
        guard windows.window(hosting: workstreamID) == nil else { return }
        guard let target = windows.frontmostWindowID else { return }
        windows.host(workstream: workstreamID, in: target)
    }

    /// D3 / property S3.7: discharges the pane `id` presents. ONE
    /// `WindowID`, never a sequence, no overload taking a collection.
    /// **Row AM-R14: gated on `attention.isAppActive`, matching D1/D2** -
    /// a window becoming key while the app is inactive (a script, a
    /// notification arriving mid-Cmd-Tab) must not discharge.
    func dischargeForWindow(_ id: WindowID, reason: DischargeReason) {
        guard attention.isAppActive else { return }
        guard let session = presentedPane(inWindow: id) else { return }
        session.dischargeAttention(reason: reason)
    }

    /// D2 / property S3.7: resolves `windows.keyWindowID` (a single
    /// Optional) and discharges only that window's presented pane, only
    /// while `attention.isAppActive`. With no key window (row F7) this
    /// discharges nothing and writes no ledger.
    func dischargeForKeyWindow(reason: DischargeReason) {
        guard attention.isAppActive, let key = windows.keyWindowID else { return }
        dischargeForWindow(key, reason: reason)
    }

    // MARK: - Per-window presentation (P5.3 Amendment 2, A2-1)

    /// A2-1 point 4/5: forwards to `windows.presentation(inWindow:)`; a
    /// default-constructed value for an unknown or closed id (row A2-R18).
    /// Declared here, as an `(inWindow:)` accessor, so AM-P2's liveness
    /// scan covers it without an edit to that scan (amendment 2.3).
    func presentation(inWindow id: WindowID) -> WindowPresentation {
        windows.presentation(inWindow: id)
    }

    func setProjectChooserPresented(inWindow id: WindowID, to isPresented: Bool) {
        windows.setProjectChooserPresented(inWindow: id, to: isPresented)
    }

    func setProjectChooserTarget(inWindow id: WindowID, to workstreamID: WorkstreamID?) {
        windows.setProjectChooserTarget(inWindow: id, to: workstreamID)
    }

    func setNewWorktreeSheetPresented(inWindow id: WindowID, to isPresented: Bool) {
        windows.setNewWorktreeSheetPresented(inWindow: id, to: isPresented)
    }

    /// Slice B (rows B1-B4, SP-8): the workstream `id`'s new-worktree sheet
    /// pre-selects. Forwards to `windows.setNewWorktreeSheetTarget(inWindow:to:)`.
    func setNewWorktreeSheetTarget(inWindow id: WindowID, to workstreamID: WorkstreamID?) {
        windows.setNewWorktreeSheetTarget(inWindow: id, to: workstreamID)
    }

    /// Amendment 3, finding 3: the workstream `workstreamID`'s remembered
    /// pane (`windows.selectedPane(inWorkstream:)`), but only when that pane
    /// is still LIVE and still a MEMBER of `workstreamID` - `movePane`
    /// repairs the memory itself on a confirmed move, but every reader of
    /// the memory guards independently, so a stale write from any other
    /// route (a direct store mutation, a failed repair) is never trusted.
    private func rememberedPane(inWorkstream workstreamID: WorkstreamID) -> PaneSession? {
        guard let rememberedID = windows.selectedPane(inWorkstream: workstreamID) else { return nil }
        guard let remembered = panes.first(where: { $0.id == rememberedID }), remembered.workstreamID == workstreamID else { return nil }
        return remembered
    }

    /// Slice B, rows B6/B7: the source project a new-worktree sheet opened
    /// for `workstreamID` pre-selects. The project of the workstream's
    /// remembered pane if that pane is live and its project is registered;
    /// else the first pane of the workstream, by ordinal, whose project is
    /// registered; else `registry.projects.first`; `nil` only with an empty
    /// registry.
    func defaultWorktreeSourceProjectID(forWorkstream workstreamID: WorkstreamID) -> UUID? {
        if let remembered = rememberedPane(inWorkstream: workstreamID),
           let projectID = remembered.projectID,
           registry.record(id: projectID) != nil {
            return projectID
        }
        for row in workstreams.panesByWorkstream[workstreamID] ?? [] {
            if let projectID = row.projectId, registry.record(id: projectID) != nil {
                return projectID
            }
        }
        return registry.projects.first?.id
    }

    /// Amendment 1, section 11 ("Move to New Window"): records a
    /// `WindowOpenRequest` naming `workstreamID` and its remembered pane (if
    /// live and still a member of `workstreamID`, Amendment 3 finding 3),
    /// for the next adoption to consume, and returns `true` - or, when
    /// `windowID` no longer hosts `workstreamID` (a stale header menu, row
    /// MV12), records nothing and returns `false`. The caller opens the
    /// window (`PaneCommands.openConsoleWindow`) only on `true`.
    @discardableResult
    func requestMoveToNewWindow(_ workstreamID: WorkstreamID, fromWindow windowID: WindowID) -> Bool {
        guard windows.window(hosting: workstreamID) == windowID else { return false }
        pendingWindowOpen = WindowOpenRequest(workstreamID: workstreamID, paneID: rememberedPane(inWorkstream: workstreamID)?.id)
        return true
    }

    func setWorktreesSheetPresented(inWindow id: WindowID, to isPresented: Bool) {
        windows.setWorktreesSheetPresented(inWindow: id, to: isPresented)
    }

    /// A2-1 point 6: the one-shot close request `PaneCommands`'s "Close
    /// Pane" records, carrying the pane AND the window the command
    /// resolved (rows A2-R15/A2-R16/A2-R26). Single-valued, last wins.
    struct WorktreeCloseRequest: Equatable {
        let paneID: PaneID
        let windowID: WindowID
    }

    /// A2-1 point 6: replaces the global `pendingWorktreeCloseRequestPaneID`.
    /// Read through `pendingCloseRequest(inWindow:)`, which answers only
    /// the window the request names, so exactly one `ConsoleRootView`'s
    /// `.onChange` acts - deterministically the key one - and the
    /// read-then-clear stops being load-bearing by accident.
    ///
    private(set) var pendingWorktreeCloseRequest: WorktreeCloseRequest?

    /// The pane `pendingWorktreeCloseRequest` names, if it names `id`'s
    /// window; `nil` for every other window.
    func pendingCloseRequest(inWindow id: WindowID) -> PaneID? {
        guard let request = pendingWorktreeCloseRequest, request.windowID == id else { return nil }
        return request.paneID
    }

    /// `ConsoleRootView`'s clear half of its read-then-clear (A2-1 point 6).
    func clearPendingWorktreeCloseRequest() {
        pendingWorktreeCloseRequest = nil
    }

    // MARK: - Menu-command targeting (P5.3 Amendment 3, A3-2/A3-3: one way to decide which window a command acts on)

    /// P5.3 Amendment 3, A3-2 point 1: the single seam every menu-command
    /// (Go/Pane/Workstream, split from one "Panes" menu at slice E,
    /// 2026-09-23/24) resolves its DESTINATION through - `windows.frontmostWindowID`
    /// (the key window when there is one, else the last window that was
    /// key while it is still open, else the lowest-ordinal open window),
    /// `nil` only when no window is open at all. Derived, never stored, so
    /// it cannot drift from what `WindowRegistry` reports.
    ///
    /// **Supersedes the coordinator's mid-implementation ruling that used
    /// to live here** (a presenting command resolved `windows.keyWindowID`
    /// and was a guarded no-op when that was nil). That ruling's own
    /// justification was false when it was written: a sibling eight lines
    /// away in the same menu, "Show Workstream in This Window", already
    /// resolved `frontmostWindowID`, so the two disagreed in exactly the
    /// state the ruling claimed to protect (finding 2.3) - `keyWindowID`
    /// is also `nil` for a sheet's whole lifetime (2.4), so the old ruling
    /// made "New Pane..." a silent no-op behind the Worktrees sheet in the
    /// app's only window. A3-2 removes the disagreement by moving the menu
    /// to the front window, not by moving that sibling to keyness.
    ///
    /// **The partition this does NOT change** (A3-2 point 5), stated so
    /// the next site does not have to guess: a command that needs a
    /// DESTINATION resolves the front window (this seam); a rule that
    /// asserts the user is LOOKING at something resolves the key window -
    /// `selectPane(atOrdinal:)`, `cycleSelection(by:)`,
    /// `dischargeForKeyWindow`, and `setSelectedPaneID`'s discharge gate
    /// keep reading keyness. `WindowRegistryAmendmentScanTests` (A3-P4)
    /// enforces this partition as text; it is only relied on here.
    var commandTargetWindowID: WindowID? {
        windows.frontmostWindowID
    }

    /// The pane a menu command acts on - `commandTargetWindowID.flatMap {
    /// presentedPane(inWindow: $0) }`. Derived, never stored, so it cannot
    /// drift from what the front window renders. `nil` only when no window
    /// is open at all - every `PaneCommands` item is a guarded no-op by
    /// the never-disabled rule, so a command with nothing to target does
    /// nothing, visibly and safely (rows A2-R16/A2-R21/A3-R5/A3-R10).
    var commandTargetPane: PaneSession? {
        commandTargetWindowID.flatMap { presentedPane(inWindow: $0) }
    }

    /// The mixed-kind companion used by commands that do not require a PTY.
    var commandTargetRuntime: PaneRuntime? {
        commandTargetWindowID.flatMap { presentedRuntime(inWindow: $0) }
    }

    /// "New Pane...": clears the chooser target to `target` (the menu path
    /// passes `nil`, so a stale rail-set target never survives) and
    /// presents the chooser in the front window. A guarded no-op with no
    /// window open (row A3-R10).
    func presentProjectChooserInFrontWindow(target: WorkstreamID?) {
        guard let windowID = commandTargetWindowID else { return }
        setProjectChooserTarget(inWindow: windowID, to: target)
        setProjectChooserPresented(inWindow: windowID, to: true)
    }

    /// "New Worktree Pane...": clears the target to `nil` first (SP-8, row
    /// B2), mirroring `presentProjectChooserInFrontWindow(target:)`, so a
    /// stale target a workstream header left behind never survives into
    /// this front-window path.
    func presentNewWorktreeSheetInFrontWindow() {
        guard let windowID = commandTargetWindowID else { return }
        setNewWorktreeSheetTarget(inWindow: windowID, to: nil)
        setNewWorktreeSheetPresented(inWindow: windowID, to: true)
    }

    /// "Manage Worktrees...": see `presentProjectChooserInFrontWindow(target:)`.
    func presentWorktreesSheetInFrontWindow() {
        guard let windowID = commandTargetWindowID else { return }
        setWorktreesSheetPresented(inWindow: windowID, to: true)
    }

    /// "Close Pane" (Shift-Cmd-W): records `pendingWorktreeCloseRequest`
    /// naming `commandTargetPane` and the front window; with no window
    /// open (so no target and no window to act in) records nothing
    /// (row A3-R10, superseding A2-R15/A2-R16's "no key window" negative).
    func requestCloseOfCommandTargetPane() {
        guard let windowID = commandTargetWindowID, let target = commandTargetRuntime else { return }
        pendingWorktreeCloseRequest = WorktreeCloseRequest(paneID: target.id, windowID: windowID)
    }

    /// P5.3 Amendment 3, A3-3: "Restart Pane" resolves `commandTargetPane`
    /// at CLICK TIME rather than reading a `PaneSession` captured when the
    /// menu was built. This is what removes the hazard `PaneCommands`
    /// carried through P5.3's start: `closingPanes` keeps a closing
    /// session's strong reference alive (Rule 1's retention paragraph), so
    /// a session captured before the click stays reachable even after it
    /// leaves `panes` - restarting it there rewrites its intent to
    /// `.terminating(intent: .restart)`, the termination handler's
    /// `.restart` arm respawns instead of calling `markClosed()`, and a
    /// freshly spawned `claude` child is left with no rail row and no
    /// owner. Click-time resolution cannot reach that state:
    /// `presentedPane(inWindow:)` resolves through the live `panes` list,
    /// from which a closing pane has already been removed.
    func restartCommandTargetPane() {
        commandTargetPane?.restart()
    }

    // MARK: - Pane actions (Pane Actions slice 2)

    /// Section 4.2's context-menu order: Duplicate, Open in Finder, Restart,
    /// Close (slice 3 inserts Open in Terminal after Open in Finder). Empty
    /// for a pane that is not live (e.g. already in `closingPanes`), which
    /// is how a surface built from a stale menu naturally offers nothing.
    func paneActions(for paneID: PaneID) -> [PaneActionItem] {
        guard let runtime = runtime(id: paneID) else { return [] }
        if case .apiChat = runtime {
            return PaneAction.allCases.compactMap { action in
                action == .restart ? nil : PaneActionItem(action: action, isEnabled: true, disabledReason: nil)
            }
        }
        if case .unavailable(let record, _) = runtime, record.kind == .apiChat {
            return [PaneActionItem(action: .close, isEnabled: true, disabledReason: nil)]
        }
        guard case .terminal = runtime else { return [] }
        return PaneAction.allCases.map { PaneActionItem(action: $0, isEnabled: true, disabledReason: nil) }
    }

    /// Performs `action` on the pane `paneID` names, resolved against live
    /// `panes` AT CALL TIME (property SP-H3) - never a session captured
    /// when a menu was built, and never `closingPanes`, which would let an
    /// action reach a pane already on its way out. Row H6: a pane not
    /// found live is `.refusedPaneGone`, with section 5.2's notice posted
    /// in `windowID` and nothing else touched.
    @discardableResult
    func performPaneAction(_ action: PaneAction, paneID: PaneID, inWindow windowID: WindowID) -> PaneActionOutcome {
        if apiChatRestoreFailures[paneID] != nil {
            guard action == .close else { return .refusedUnsupportedForPaneKind }
            pendingWorktreeCloseRequest = WorktreeCloseRequest(paneID: paneID, windowID: windowID)
            return .closeRequested
        }
        if let chat = apiChatPanes[paneID] {
            switch action {
            case .restart:
                windows.setPaneActionNotice(inWindow: windowID, to: "Restart is unavailable for API chat panes.")
                return .refusedUnsupportedForPaneKind
            case .close:
                pendingWorktreeCloseRequest = WorktreeCloseRequest(paneID: chat.id, windowID: windowID)
                return .closeRequested
            case .duplicate:
                guard let duplicate = duplicateAPIChatPane(id: chat.id) else { return .duplicateFailed("The pane could not be opened.") }
                return .duplicated(duplicate.id)
            case .openInFinder:
                guard folderExists(chat.pane.folderPath) else { return .refusedFolderMissing(chat.pane.folderPath) }
                guard revealInFinder(chat.pane.folderPath) else { return .revealFailed(chat.pane.folderPath) }
                return .revealedInFinder
            case .openTerminalHere:
                guard folderExists(chat.pane.folderPath) else { return .refusedFolderMissing(chat.pane.folderPath) }
                let terminal = openPane(projectID: chat.pane.projectId, folderPath: chat.pane.folderPath, displayName: chat.pane.displayName, workstreamID: chat.pane.workstreamId, cli: .shell)
                guard panes.contains(where: { $0.id == terminal.id }) else { return .openTerminalFailed("The pane could not be opened.") }
                return .openedTerminal(terminal.id)
            }
        }
        guard let pane = panes.first(where: { $0.id == paneID }) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "That pane has closed.")
            return .refusedPaneGone
        }

        switch action {
        case .duplicate:
            return performDuplicate(pane: pane, inWindow: windowID)

        case .openInFinder:
            return performOpenInFinder(pane: pane, inWindow: windowID)

        case .restart:
            // Row H13: the live session, resolved above at call time -
            // never a session captured when a surface was built.
            pane.restart()
            // Review finding 3: a successful action clears THIS window's
            // stale notice - never another window's, and never a merely
            // dismissible-not-cleared one left by `.close` (below), which
            // does not touch the notice at all.
            windows.setPaneActionNotice(inWindow: windowID, to: nil)
            return .restarted

        case .close:
            // Row H12 / property SP-H6: records the request; never calls
            // `closePane(id:)` directly, so a worktree-owning pane still
            // gets the teardown prompt through the existing
            // `pendingCloseRequest(inWindow:)`/`.onChange` path, and always
            // names the WINDOW THE ACTION WAS PERFORMED IN, never the front
            // window - a pane surface can act in a background window.
            // Review finding 3: deliberately does NOT clear a stale
            // notice - closing is not itself evidence the earlier failure
            // was resolved.
            pendingWorktreeCloseRequest = WorktreeCloseRequest(paneID: pane.id, windowID: windowID)
            return .closeRequested

        case .openTerminalHere:
            return performOpenTerminal(pane: pane, inWindow: windowID)
        }
    }

    /// Review finding 2: refused before anything is created when the
    /// source's folder no longer exists - no pane opens, no row is
    /// written, and the port factory never runs, mirroring `.openInFinder`'s
    /// own missing-folder guard. Review finding 1, text fixed at 5dc1d64
    /// (coordinator decision): when the new pane's row cannot be saved,
    /// `.duplicateFailed(<reason>)`, the notice `"Duplicate failed.
    /// <reason>"`, `reason` being `lastPaneOpenFailure` VERBATIM (set by
    /// `openPane`'s F2 guard) so the notice never doubles punctuation -
    /// the fallback `"The pane could not be opened."` has no test, since
    /// `duplicatePane` returns `nil` only when the source is already gone
    /// (refused earlier, above) or when the F2 guard fired, which always
    /// sets `lastPaneOpenFailure`.
    private func performDuplicate(pane: PaneSession, inWindow windowID: WindowID) -> PaneActionOutcome {
        let folder = pane.identity.folderPath
        guard folderExists(folder) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "Cannot duplicate: the folder no longer exists at \(folder).")
            return .refusedFolderMissing(folder)
        }
        guard let duplicate = duplicatePane(id: pane.id) else {
            let reason = lastPaneOpenFailure ?? "The pane could not be opened."
            windows.setPaneActionNotice(inWindow: windowID, to: "Duplicate failed. " + reason)
            return .duplicateFailed(reason)
        }
        // Review finding 3: see `.restart`'s identical comment above.
        windows.setPaneActionNotice(inWindow: windowID, to: nil)
        return .duplicated(duplicate.id)
    }

    /// Row T1, coordinator decision (mirroring `performDuplicate` and
    /// `performOpenInFinder`): refused before anything is created when the
    /// source's folder no longer exists, with the notice "Cannot open a
    /// terminal: the folder no longer exists at <folder>." - no pane opens,
    /// no row is written. On success, clears THIS window's stale notice
    /// (review finding 3's shape, extended to slice 3).
    private func performOpenTerminal(pane: PaneSession, inWindow windowID: WindowID) -> PaneActionOutcome {
        let folder = pane.identity.folderPath
        guard folderExists(folder) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "Cannot open a terminal: the folder no longer exists at \(folder).")
            return .refusedFolderMissing(folder)
        }
        guard let terminal = openTerminalPane(from: pane.id) else {
            let reason = lastPaneOpenFailure ?? "The pane could not be opened."
            windows.setPaneActionNotice(inWindow: windowID, to: "Open in Terminal failed. " + reason)
            return .openTerminalFailed(reason)
        }
        windows.setPaneActionNotice(inWindow: windowID, to: nil)
        return .openedTerminal(terminal.id)
    }

    /// The Pane-menu form (formerly Panes, split at slice E, 2026-09-23/24):
    /// acts on `commandTargetPane` in `commandTargetWindowID`, a guarded
    /// no-op (`nil`) with no window open (row H17) - never a fallback to the
    /// app-global `selectedPaneID`.
    @discardableResult
    func performPaneActionOnCommandTarget(_ action: PaneAction) -> PaneActionOutcome? {
        guard let windowID = commandTargetWindowID, let target = commandTargetRuntime else { return nil }
        return performPaneAction(action, paneID: target.id, inWindow: windowID)
    }

    /// Opens a fresh pane with the source's project, folder, workstream and
    /// CLI (property SP-H2), appended to that workstream and selected. It
    /// is never attached to the source's worktree record (this goes through
    /// the plain `openPane` primitive, never `createWorktreePane`), and it
    /// spawns fresh - `openPane` mints its own `PaneID` and, for `.claude`,
    /// its own session id, and never carries the source's (property SP-H1).
    /// `nil` for a pane that is not live, or whose row could not be saved
    /// (`openPane`'s F2 guard already tore the new session down, so `panes`
    /// is left exactly as it was - H5).
    @discardableResult
    func duplicatePane(id: PaneID) -> PaneSession? {
        guard let source = panes.first(where: { $0.id == id }) else { return nil }
        let duplicate = openPane(
            projectID: source.projectID,
            folderPath: source.identity.folderPath,
            displayName: source.displayName,
            workstreamID: source.workstreamID,
            cli: source.cli,
            select: true
        )
        guard panes.contains(where: { $0.id == duplicate.id }) else { return nil }
        return duplicate
    }

    @discardableResult
    func duplicateAPIChatPane(id: PaneID) -> APIChatSession? {
        guard let source = apiChatPanes[id] else { return nil }
        return openAPIChatPane(
            projectID: source.pane.projectId,
            folderPath: source.pane.folderPath,
            displayName: source.pane.displayName,
            workstreamID: source.pane.workstreamId,
            providerID: source.record.providerId,
            model: source.record.model,
            systemPrompt: source.record.systemPrompt,
            select: true
        )
    }

    /// Pane Actions slice 3, row T1, property SP-H2 (extended to the shell
    /// kind): opens a fresh `cli: .shell` pane with the source's project
    /// and folder (never `nil` project, never the folder's last path
    /// component), appended to the source's workstream and selected.
    /// Coordinator decision (review finding): named `"<source display
    /// name> Terminal"`, never the source's own name verbatim - two panes
    /// on the same folder would otherwise be indistinguishable in the
    /// rail. It is never attached to the source's worktree record, and it
    /// never carries the source's session id - `openPane` mints a plain
    /// `.shell` pane, which never carries one at all (property SP-T1).
    /// `nil` for a source that is not live, or whose row could not be
    /// saved (`openPane`'s F2 guard already tore the new session down,
    /// mirroring `duplicatePane`'s own shape).
    @discardableResult
    func openTerminalPane(from paneID: PaneID) -> PaneSession? {
        guard let source = panes.first(where: { $0.id == paneID }) else { return nil }
        let terminal = openPane(
            projectID: source.projectID,
            folderPath: source.identity.folderPath,
            displayName: "\(source.displayName) Terminal",
            workstreamID: source.workstreamID,
            cli: .shell,
            select: true
        )
        guard panes.contains(where: { $0.id == terminal.id }) else { return nil }
        return terminal
    }

    /// Row H9/H15: clears `id`'s `paneActionNotice`, guarded the same way
    /// every other per-window presentation mutator is (property SP-H7) - a
    /// window that has already closed stores nothing to clear.
    func dismissPaneActionNotice(inWindow id: WindowID) {
        windows.setPaneActionNotice(inWindow: id, to: nil)
    }

    /// Row H8/H9/H10, property SP-H5: never `NSWorkspace.shared.open(` -
    /// that would LAUNCH a folder that happens to be an app bundle rather
    /// than reveal it. `folderRevealer`'s shape mirrors `dockBadgeWriter`
    /// (`writeDockBadge()`): non-nil under test means a recording closure;
    /// nil in production reaches the real reveal directly, guarded on
    /// `AppRuntimeConfig.isRunningUnderTestHost` so no test run ever opens
    /// a real Finder window.
    private func performOpenInFinder(pane: PaneSession, inWindow windowID: WindowID) -> PaneActionOutcome {
        let folder = pane.identity.folderPath
        guard folderExists(folder) else {
            windows.setPaneActionNotice(inWindow: windowID, to: "Cannot open in Finder: the folder no longer exists at \(folder).")
            return .refusedFolderMissing(folder)
        }

        if revealInFinder(folder) {
            // Review finding 3: see `.restart`'s comment in
            // `performPaneAction` above.
            windows.setPaneActionNotice(inWindow: windowID, to: nil)
            return .revealedInFinder
        }
        windows.setPaneActionNotice(inWindow: windowID, to: "Finder could not open \(folder).")
        return .revealFailed(folder)
    }

    /// Shared by `performOpenInFinder` and `performDuplicate`: a path
    /// exists and is a directory, never a plain file mistaken for one.
    func folderExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Row U-3: `selectFile(nil, inFileViewerRootedAtPath:)` shows the
    /// folder itself (section 11 answer 3), never its parent with a file
    /// selected - the argument order `WorktreesSheet`'s existing "Reveal in
    /// Finder" button uses the other way around.
    private func revealInFinder(_ path: String) -> Bool {
        if let folderRevealer {
            return folderRevealer(path)
        }
        guard !AppRuntimeConfig.isRunningUnderTestHost else { return false }
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    /// P5.3 Amendment 3, A3-3: "Move Pane to Workstream" resolves
    /// `commandTargetPane` at click time. See `restartCommandTargetPane()`.
    func moveCommandTargetPane(toWorkstream id: WorkstreamID) {
        guard let target = commandTargetRuntime else { return }
        movePane(id: target.id, toWorkstream: id)
    }

    /// P5.3 Amendment 3, A3-3: "Resume Workstream" resolves
    /// `commandTargetPane` at click time. See `restartCommandTargetPane()`.
    func resumeCommandTargetWorkstream() {
        guard let target = commandTargetRuntime, let workstreamID = workstreamID(for: target.id) else { return }
        resumeWorkstream(id: workstreamID)
    }

    /// P5.3 Amendment 3, A3-3: "Toggle Workstream Collapsed" resolves
    /// `commandTargetPane` at click time. See `restartCommandTargetPane()`.
    func toggleCommandTargetWorkstreamCollapsed() {
        guard let target = commandTargetRuntime, let workstreamID = workstreamID(for: target.id) else { return }
        toggleCollapse(id: workstreamID)
    }

    /// A2-3 point 1: the workstreams `id`'s project chooser and new-worktree
    /// sheet offer - `workstreams.workstreams` filtered to
    /// `windows.hostedWorkstreams(in:)`, in REGISTRY order (never
    /// `hostedWorkstreams(in:)`'s Dictionary order), the same derivation
    /// `WorkstreamRailView` performs for the rail, lifted here so both
    /// sheets share one definition (property A2-P8, rows A2-R7/A2-R17).
    func chooserWorkstreams(inWindow id: WindowID) -> [WorkstreamRecord] {
        let hosted = Set(windows.hostedWorkstreams(in: id))
        return workstreams.workstreams.filter { hosted.contains($0.id) }
    }

    /// Row F1': the reopen chooser's arms, exhaustive, no `default:`.
    enum ReopenTarget: Equatable {
        case lastClosed(WorkstreamID)
        case oldestNeedsYou(WorkstreamID)
        case firstByOrdinal(WorkstreamID)
        case emptyWindow
    }

    /// Pure; every arm re-resolved against the live registries AT CALL TIME
    /// (row F9): the last-closed hosted workstream if it still exists; else
    /// the workstream owning the OLDEST outstanding needs-you pane; else the
    /// first workstream by ordinal; else `.emptyWindow`.
    /// Every arm requires no current host, including saved windows that
    /// have not opened yet: implicit adoption must preserve their reserved
    /// workstreams. This extends P5.3 Amendment 2's open-window exclusion
    /// (A2-2, defect D2). Ordinary `WindowRegistry.closeWindow` unhosts its
    /// workstreams, so the last-closed candidate remains eligible on Dock
    /// reopen (row A2-R4, the canary).
    func reopenTarget() -> ReopenTarget {
        // Workstream Close slice C, SP-4: a closed workstream is excluded
        // from every arm - the user hid it on purpose, and only an explicit
        // reopen (the toolbar's "Open Workstream", or any hosting path)
        // brings it back.
        if let lastClosed = windows.lastClosedHostedWorkstreamID,
           workstreams.workstreams.contains(where: { $0.id == lastClosed }),
           windows.window(hosting: lastClosed) == nil,
           !windows.isClosed(lastClosed) {
            return .lastClosed(lastClosed)
        }
        let needsYou = allPanesInWorkstreamOrder.filter { $0.attention == .needsYou && windows.window(hosting: $0.workstreamID) == nil && !windows.isClosed($0.workstreamID) }
        if let oldest = needsYou.min(by: { lhsNeedsYouSince($0) < lhsNeedsYouSince($1) }) {
            return .oldestNeedsYou(oldest.workstreamID)
        }
        if let first = workstreams.workstreams.first(where: { windows.window(hosting: $0.id) == nil && !windows.isClosed($0.id) }) {
            return .firstByOrdinal(first.id)
        }
        return .emptyWindow
    }

    private func lhsNeedsYouSince(_ session: PaneSession) -> Date {
        session.attentionSignal.needsYouSince ?? .distantFuture
    }

    /// Row W17: a window-open request raised while no window exists to
    /// host it, serviced by the adoption path.
    struct WindowOpenRequest: Equatable {
        let workstreamID: WorkstreamID?
        let paneID: PaneID?
        /// Sidebar Polish (2026-10-14): File > New Window. The adopting
        /// window claims a row that hosts nothing
        /// (`WindowRegistry.claimEmptyWindow()`) and hosts nothing itself -
        /// no `reopenTarget()` pick. Only `requestEmptyNewWindow()` sets it.
        var isEmptyWindow = false
    }

    /// Single-valued, never a queue (the bounded-quantities table): the
    /// last request wins.
    private(set) var pendingWindowOpen: WindowOpenRequest?

    func consumePendingWindowOpen() -> WindowOpenRequest? {
        defer { pendingWindowOpen = nil }
        return pendingWindowOpen
    }

    /// Rows W2/W4/W5/F8'/C8/W17 composed: what `ConsoleWindowRootView`'s
    /// `.task` calls when a window appears. Consumes a pending
    /// `WindowOpenRequest` before adoption: an empty request claims an empty
    /// row; otherwise `windows.adoptPresented` honors a valid unopened ID,
    /// even an empty row. Requestless initial launch prefers a saved hosted
    /// row on fallback, before the synchronous launch-restore take.
    /// A pending request is ALWAYS applied first (Amendment 1's M1 fix):
    /// if it names a workstream, that workstream is hosted in the adopting
    /// window ALONGSIDE anything the row already hosts, and if it names a
    /// pane, that pane is selected. Only when there is no pending request, and
    /// the adopted row hosts nothing, does `reopenTarget()`'s pick apply.
    /// Returns the id the window should present. Lives here rather than in
    /// the view so a test can drive the whole adoption decision without a
    /// scene.
    ///
    /// **Why the request is consumed before the "hosts nothing" guard.**
    /// The old order returned early whenever the claimed row already
    /// carried persisted hosting (a relaunch row not yet reopened), which
    /// left the request lingering for a LATER, unrelated adoption to
    /// consume (defect M1: a workstream the user just asked to move, or
    /// open in a new window, silently landed somewhere else on the next
    /// Cmd-N). A window that already hosts something and has NO pending
    /// request is still left exactly as it was - never topped up with the
    /// chooser's pick alongside it.
    @discardableResult
    func adoptWindow(presented: WindowID?) -> WindowID {
        // AM-3 (row AM-R10): must run before any adoption decision, whether
        // this is the first load of the process (`.task` won the race with
        // `applicationDidFinishLaunching`) or a no-op (bootstrap already
        // loaded, or a later window's own adoption).
        loadPersistedState()

        // Sidebar Polish: consumed before adopting, since an empty-window
        // request changes WHICH row is claimed, not only what it hosts.
        let pendingRequest = consumePendingWindowOpen()
        let prefersHostedWindow = pendingRequest == nil && !hasTakenLaunchWindowRestore && windows.openWindowIDs.isEmpty
        let id = pendingRequest?.isEmptyWindow == true
            ? windows.claimEmptyWindow()
            : windows.adoptPresented(presented, preferringHostedWindow: prefersHostedWindow)

        if let request = pendingRequest {
            if let workstreamID = request.workstreamID {
                windows.host(workstream: workstreamID, in: id)
                // Amendment 3, finding 2 (R3-2): a reused row's persisted
                // `selectedWorkstreamId` must not keep winning over the
                // workstream the user just asked to see. Set BEFORE any
                // pane selection below, which (through `setSelectedPaneID`)
                // would set this anyway for the pane's own workstream - but
                // only when the request also names a live pane, so a
                // pane-less request (every "Open Workstream in New Window")
                // still needs this write to land on its own.
                windows.setSelectedWorkstream(windowID: id, to: workstreamID)
            }
            if let paneID = request.paneID, panes.contains(where: { $0.id == paneID }) {
                selectPane(id: paneID)
            }
            return id
        }

        guard windows.hostedWorkstreams(in: id).isEmpty else { return id }

        switch reopenTarget() {
        case .lastClosed(let workstreamID), .oldestNeedsYou(let workstreamID), .firstByOrdinal(let workstreamID):
            windows.host(workstream: workstreamID, in: id)
        case .emptyWindow:
            break
        }
        return id
    }

    /// C-B / property S3.10: incremented by `ConsoleRootView.onAppear` and
    /// by nothing else; read by no control flow. `KlassTermAppDelegateLaunchWiringTests`
    /// L4 polls it to tell "the scene rendered the delegate's workspace"
    /// from "the scene rendered some other instance" - the observation
    /// that replaced `hasBootstrappedForTesting` when `bootstrap()` moved
    /// to the delegate (the standing obligation, plan row W24).
    private(set) var consoleRootViewAppearances = 0

    /// Launch Window Restore (2026-10-14). User report: "when i quit the
    /// app, not all of the windows that were open when i quit get
    /// reopened." The quit side already keeps every window's hosting
    /// (`WindowRegistry.closeWindow`'s `isApplicationTerminating` guard,
    /// confirmed by its log line on a real quit), but SwiftUI presents
    /// exactly ONE console window at launch, so only the lowest-ordinal row
    /// came back. `ConsoleWindowRootView` calls this right after its own
    /// adoption and opens one window per returned id, each presenting that
    /// id so `adoptPresented(_:)` claims that exact row.
    ///
    /// One-shot per process: only the first call (the launch window's own
    /// adoption) returns anything, so a later window - Cmd-N, a Dock reopen
    /// - never reopens rows on its own. Runs after `loadPersistedState()`,
    /// which `adoptWindow(presented:)` already performed.
    func takeWindowsToRestoreAtLaunch() -> [WindowID] {
        guard !hasTakenLaunchWindowRestore else { return [] }
        hasTakenLaunchWindowRestore = true
        return windows.unopenedWindowsHostingWorkstreams()
    }

    private var hasTakenLaunchWindowRestore = false

    func noteConsoleRootViewAppeared() {
        consoleRootViewAppearances += 1
    }

    // MARK: - Worktree lifecycle (P4)

    /// D6: teardown is opt-in per close, never implicit. Recorded here
    /// (before the pane's own close ladder runs) and drained only once the
    /// pane's death is CONFIRMED (`handleSessionDidClose(id:)`/
    /// `closingBackstopFired(id:)`) - D3: "teardown chains off the pane's
    /// actual death, not fired in parallel," since a live `claude` holds
    /// files open and would make `git worktree remove` fail.
    struct WorktreeTeardownRequest: Equatable {
        let worktreeID: WorktreeID
        let authorization: WorktreeTeardownCoordinator.TeardownAuthorization

        /// P5.3 Amendment 3, A3-1 point 2 (property A3-P2's signature
        /// half): the window that ASKED for the teardown, carried ON the
        /// value rather than beside it, so the pane-close path
        /// (`closePane(id:teardown:) -> pendingTeardowns ->
        /// drainPendingTeardown -> startTeardown -> performTeardown`)
        /// reaches the row-22 re-present with a real window in hand.
        /// Non-optional, `let`, no default: a request cannot be built
        /// without naming a window.
        let owningWindowID: WindowID

        /// Hermes Agent Support Amendment 2 (D9, step 12): the CLI of the
        /// pane whose close carries this teardown, so the row 22
        /// re-confirmation can repeat the Hermes line. A `var` with a
        /// default so every existing construction compiles unchanged.
        /// Set by `teardownConfirmationDecision`. Display only; it changes
        /// nothing about what a teardown removes or when.
        var closingPaneCLI: CLIKind? = nil
    }

    /// AM-2: what the teardown sheet's destructive button does with a
    /// confirmed prompt, decided HERE (mirroring `closeDecision(forPaneClosing:)`,
    /// P4a amendment D.5) rather than as an expression duplicated into the
    /// two host closures - the hosts would otherwise drift on the one
    /// value that closes the row 22 modal trap, `isReconfirmation`.
    ///
    /// Deliberately NO `isReconfirmation` on the `closePaneWithTeardown`
    /// branch and no such field on `WorktreeTeardownRequest`: a mismatch
    /// prompt is always built with `paneID: nil` (`performTeardown`'s own
    /// construction site), so the pane branch structurally cannot carry
    /// one - a field with exactly one reachable value is the `isFinal`
    /// trap this project already removed once.
    enum TeardownConfirmation: Equatable {
        /// `paneID != nil`: close the pane, teardown attached (D3 - the
        /// teardown chains off the pane's confirmed death).
        case closePaneWithTeardown(PaneID, WorktreeTeardownRequest)
        /// `paneID == nil`: no pane involved. `isReconfirmation` is `true`
        /// exactly when the prompt carries a `changeCountMismatch` - the
        /// row 22 reconfirmation, whose own mismatch must never re-prompt
        /// (`performTeardown`'s `!isReconfirmation` guard, SP-12).
        case performTeardownDirectly(worktreeID: WorktreeID, isReconfirmation: Bool)
    }

    /// See `TeardownConfirmation`. Pure over the prompt value and the
    /// authorization `WorktreeTeardownConfirmation.actions(for:now:)`
    /// produced; the caller (a host's `onCloseAndRemove`) switches on the
    /// result and calls `closePane(id:teardown:)` or
    /// `performTeardown(worktreeID:authorization:isReconfirmation:)`.
    ///
    /// `isReconfirmation` follows `changeCountMismatch != nil` directly:
    /// a mismatch prompt IS the row 22 reconfirmation (`performTeardown`'s
    /// own construction site for it), and every other `paneID == nil`
    /// prompt (a sheet-initiated "Remove Worktree…") carries no mismatch
    /// at all, so `false` is not a default guessed here - it falls out of
    /// the prompt's own shape (SP-12).
    func teardownConfirmationDecision(for prompt: WorktreeTeardownPrompt, authorization: WorktreeTeardownCoordinator.TeardownAuthorization) -> TeardownConfirmation {
        if let paneID = prompt.paneID {
            // A3-1 point 2: the owner goes ON the value, never beside it -
            // `closePane(id:teardown:)` needs no new parameter because the
            // window that asked already rides inside this request.
            return .closePaneWithTeardown(paneID, WorktreeTeardownRequest(worktreeID: prompt.worktreeRecord.id, authorization: authorization, owningWindowID: prompt.owningWindowID, closingPaneCLI: prompt.closingPaneCLI))
        }
        return .performTeardownDirectly(worktreeID: prompt.worktreeRecord.id, isReconfirmation: prompt.changeCountMismatch != nil)
    }

    /// Everything the teardown sheet (`WorktreeTeardownConfirmation`) needs,
    /// presented IMMEDIATELY with `measurements == .pending` and filled in
    /// by the probe `presentTeardownPrompt` starts. The slow measurements
    /// (`git status --porcelain`, the DerivedData freeze and size walk)
    /// never gate the sheet's appearance, only its two action buttons
    /// (`WorktreeTeardownConfirmation.actions(for:now:)`); Cancel is live
    /// throughout.
    ///
    /// `paneID` is `PaneID?` (P4a amendment section B): `nil` means no pane
    /// is being closed at all - a sheet-initiated "Remove Worktree…", or
    /// the row 22 change-count reconfirmation (`changeCountMismatch !=
    /// nil`), whose owning pane is already gone by the time the mismatch is
    /// even detectable (D3).
    ///
    /// `id` is what the probe's write-back is keyed on (SP-5): a probe
    /// result may only ever land on the prompt it was started for.
    struct WorktreeTeardownPrompt: Identifiable, Equatable {
        /// Row 22 (P4a amendment section A.4): the count the user confirmed
        /// against versus the count the teardown's own fresh re-read found.
        /// Presented at most once per attempt - `performTeardown`'s
        /// `!isReconfirmation` guard - since an unbounded re-prompt loop
        /// against a worktree a build is actively writing to is a modal
        /// trap.
        struct ChangeCountMismatch: Equatable {
            let expectedCount: Int
            let foundCount: Int
        }

        let id = UUID()
        let paneID: PaneID?
        let worktreeRecord: WorktreeRecord
        var measurements: TeardownMeasurements
        let changeCountMismatch: ChangeCountMismatch?

        /// P5.3 Amendment 2 (A2-1 point 7, property A2-P4's signature
        /// half): the window that ASKED for this prompt - the one whose
        /// `ConsoleRootView`/`WorktreesSheet` initiated it, never the
        /// window hosting the pane (point 8). Non-optional and set at the
        /// one construction site, so a prompt cannot exist without naming
        /// its window; a separate `teardownPromptWindowID` beside
        /// `teardownPrompt` was rejected outright as two facts that must
        /// be cleared in step. Only the window whose id matches presents
        /// it - the owner gate lives on `presentedTeardownPrompt(inWindow:)`
        /// below, the single reader every host goes through (P5.3
        /// Amendment 3, A3-4); `WorktreeTeardownConfirmation.presents(prompt:
        /// isWorktreesSheetPresented:host:)` is a pure host partition with
        /// no owner term of its own.
        let owningWindowID: WindowID

        /// Hermes Agent Support Amendment 1, step 9 (SP-H10): the CLI of
        /// the pane this prompt closes, read from its live session by
        /// `presentTeardownPrompt`; `nil` when no pane is closed (the
        /// Worktrees sheet path). The row 22 change-count re-confirmation
        /// carries the closed pane's CLI from the teardown request
        /// (Amendment 2, D9). A `var` with
        /// a default so every existing construction compiles unchanged.
        /// `WorktreeTeardownConfirmation.message(for:)` adds the Hermes
        /// line when this is `.hermes`. It changes nothing about what a
        /// teardown removes or when.
        var closingPaneCLI: CLIKind? = nil

        /// Explicit so `id` keeps its `UUID()` initializer and
        /// `owningWindowID` carries NO default: the signature IS the
        /// property (A2-P4).
        init(paneID: PaneID?, worktreeRecord: WorktreeRecord, measurements: TeardownMeasurements, changeCountMismatch: ChangeCountMismatch?, owningWindowID: WindowID) {
            self.paneID = paneID
            self.worktreeRecord = worktreeRecord
            self.measurements = measurements
            self.changeCountMismatch = changeCountMismatch
            self.owningWindowID = owningWindowID
        }
    }

    /// **SP-6: at most one prompt exists at a time.** ONE property, never a
    /// collection and never a per-host `@State` copy - both hosts
    /// (`ConsoleRootView`, `WorktreesSheet`) read this and exactly one of
    /// them presents it (`WorktreeTeardownConfirmation.host(for:
    /// isWorktreesSheetPresented:)`). Written only by
    /// `presentTeardownPrompt`, `dismissTeardownPrompt`, the probe's
    /// write-back, and `terminateAllForApplicationQuit`.
    private(set) var teardownPrompt: WorktreeTeardownPrompt?

    /// Every CURRENT (not superseded) probe started by
    /// `presentTeardownPrompt` that has not yet finished, keyed by the id
    /// of the prompt it belongs to. A probe superseded by a later
    /// `presentTeardownPrompt` or by `dismissTeardownPrompt` is CANCELLED
    /// and its entry MOVED HERE OUT to `retiredTeardownProbeTasks`,
    /// IMMEDIATELY, by `cancelCurrentTeardownProbe` - see that function's
    /// own doc comment for why (row T10/T11/T12: a cancelled probe can be
    /// blocked on something with no bound on when it releases, e.g. a real
    /// `git status` read or a test gate, and `awaitTeardownProbeCompletions(atLeast:)`
    /// must be callable BEFORE that release without hanging).
    ///
    /// **T-5 (2026-09-20 Flaky Suite Repair): the entry used to be dropped
    /// on cancellation rather than moved.** That made a cancelled probe
    /// observable ONLY through `completedTeardownProbeCountForTesting`
    /// (AM-7); `awaitAllTeardownProbesForTesting()` now joins BOTH this map
    /// and `retiredTeardownProbeTasks`, so a cancelled probe is joinable
    /// too, with no wall clock. The underlying `Task` itself was never
    /// stopped by removal either way - an unstructured `Task` runs to
    /// completion regardless of whether anything still tracks it - so its
    /// detached freeze walk still finishes, bounded by `SizeBudget`, and
    /// its own write-back guard (SP-5) still refuses to mutate a prompt
    /// that has moved on. Each NON-cancelled probe (the ordinary,
    /// resolved-in-place case) removes its own entry from BOTH maps as its
    /// last act, on the main actor.
    private var teardownProbeTasks: [UUID: Task<Void, Never>] = [:]

    /// **T-5 (2026-09-20 Flaky Suite Repair), SP-F6.** Every probe
    /// CANCELLED by `cancelCurrentTeardownProbe` (superseded by a later
    /// `presentTeardownPrompt`, dismissed, or retired by
    /// `terminateAllForApplicationQuit`) that has not yet run its own final
    /// act, keyed the same as `teardownProbeTasks`. Exists solely so
    /// `awaitAllTeardownProbesForTesting()` can join a cancelled probe too
    /// - `teardownProbeTasks` alone only ever holds the CURRENT probe.
    /// Self-empties: the probe `Task`'s final act (in `presentTeardownPrompt`)
    /// removes its own entry from here unconditionally, the same way it
    /// already did for `teardownProbeTasks`, so steady state is always
    /// empty (`retiredTeardownProbeCountForTesting == 0`).
    private var retiredTeardownProbeTasks: [UUID: Task<Void, Never>] = [:]

    /// AM-7, internal, for tests: incremented by EVERY probe
    /// `presentTeardownPrompt` starts as its FINAL act - a probe that
    /// resolved its prompt, a probe that was cancelled (superseded by a
    /// later `presentTeardownPrompt`, `dismissTeardownPrompt`, or quit),
    /// and a probe whose write-back the SP-5 id guard refused. A cancelled
    /// probe leaves `teardownProbeTasks` immediately
    /// (`cancelCurrentTeardownProbe` moves its entry to
    /// `retiredTeardownProbeTasks` - T-5), so this counter remains the
    /// deterministic join for rows T10/T11/T12/T24:
    /// `awaitTeardownProbeCompletions(atLeast:)` against a baseline read
    /// before the probe was started, or (T-5) `awaitAllTeardownProbesForTesting()`
    /// followed by reading this counter directly. Incremented unconditionally at the end
    /// of the `Task` body in `presentTeardownPrompt`, after
    /// `resolveTeardownMeasurements` returns and the `teardownProbeTasks`
    /// entry is removed - never gated on `!Task.isCancelled` or on the
    /// write-back having happened, or the cancelled half (the whole reason
    /// this counter exists) would never advance.
    private(set) var completedTeardownProbeCountForTesting = 0

    /// Row T10 / SP-4: Cancel. Cancels the current prompt's probe and clears
    /// `teardownPrompt`, and mutates NOTHING else - no pane closes, no
    /// teardown starts, no git runs (row 34). The cancelled probe's late
    /// result is dropped by its own write-back guards.
    func dismissTeardownPrompt() {
        cancelCurrentTeardownProbe()
        teardownPrompt = nil
    }

    /// Programmatic dismissal from a sheet's own action bodies (AM-1), SCOPED
    /// to the prompt that sheet was presenting: a dismissal naming a prompt
    /// that is no longer current is ignored. `WorktreeTeardownSheetContent`'s
    /// `onDismiss` carries its own `prompt.id` into this; the interactive
    /// path through the `.sheet(item:)` binding setter stays unscoped
    /// (`dismissTeardownPrompt()`), since there is nothing to scope it to.
    ///
    /// Why it exists: after AM-1 the destructive button dismisses BEFORE
    /// `performTeardown` runs, which may refuse `.changeCountChanged` and
    /// present the row 22 mismatch prompt; a late `set(nil)` written back
    /// through the binding as SwiftUI completes the first dismissal would
    /// otherwise clear that NEW prompt, and `!isReconfirmation` means the
    /// attempt gets no second offer - a silent, permanent loss for that
    /// attempt. Whether SwiftUI actually performs that write-back is
    /// UNVERIFIED; the guard is one comparison and the loss should not rest
    /// on timing.
    ///
    func dismissTeardownPrompt(ifCurrentIs promptID: UUID) {
        guard teardownPrompt?.id == promptID else { return }
        dismissTeardownPrompt()
    }

    /// Cancels the `Task` (if any) behind whatever `teardownPrompt` is
    /// currently set to, and MOVES its `teardownProbeTasks` entry to
    /// `retiredTeardownProbeTasks` IMMEDIATELY - shared by
    /// `presentTeardownPrompt` (superseding an outgoing prompt),
    /// `dismissTeardownPrompt` (Cancel), and
    /// `terminateAllForApplicationQuit` (both branches, row T12).
    ///
    /// **T-5 (2026-09-20 Flaky Suite Repair): moved, not dropped**, so
    /// `awaitAllTeardownProbesForTesting()` can still join it. The reason
    /// the entry leaves `teardownProbeTasks` here rather than being left
    /// for the task to remove on its own eventual completion is unchanged
    /// from AM-7: a cancelled probe can be blocked indefinitely (a real
    /// `git status` call, or a test gate), and a join for the CURRENT
    /// prompt's probe (`awaitCurrentTeardownProbeForTesting`) must never
    /// wait on a probe that is no longer current.
    private func cancelCurrentTeardownProbe() {
        guard let id = teardownPrompt?.id else { return }
        guard let task = teardownProbeTasks[id] else { return }
        task.cancel()
        teardownProbeTasks[id] = nil
        retiredTeardownProbeTasks[id] = task
    }

    /// The slow half of a teardown prompt: a fresh `git status --porcelain`
    /// read (never cached - P5) plus the DerivedData freeze-and-size walk,
    /// started CONCURRENTLY (SP-7 / row T19-T20's cost model is
    /// `max(t_git, t_freeze)`, never their sum) and written back only if
    /// this probe was not cancelled AND `teardownPrompt?.id` still equals
    /// `promptID` (SP-5) - a probe superseded by a later
    /// `presentTeardownPrompt`/`dismissTeardownPrompt` must never mutate a
    /// prompt that has moved on or been cleared.
    private func resolveTeardownMeasurements(promptID: UUID, record: WorktreeRecord) async {
        // Started EAGERLY, before the git read - the fifth P4b-1 defect,
        // reproduced here on the prompt side if this were sequential.
        // `Task.detached`, deliberately not a bare `nonisolated` call:
        // under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a synchronous
        // `nonisolated` function called from this main-actor context still
        // runs ON the main actor - only `Task.detached` genuinely leaves it
        // (SP-7).
        let root = derivedDataRoot
        let worktreePath = record.worktreePath
        // AM-4 / SP-7b: `derivedDataFreezeOverride ?? DerivedDataSweeper
        // .freeze` - captured as a local so the closure below does not
        // capture `self` (this Task is not detached from the actor for
        // isolation, only for the freeze work itself, and the override
        // must be `@Sendable` to cross into it regardless of which arm
        // runs). Corrected 2026-09-22 (Main-Actor Test Load Amendment 3):
        // this used to say "K8 never installs this override" - K8
        // installs this override only as a gate around the real
        // `DerivedDataSweeper.freeze` (AM-4, reworded 2026-09-22), and it
        // is invoked inside the `Task.detached` below, so SP-7a is still
        // proved against the real walk. Keep this the ONLY read of the
        // override and keep the call inside that `Task.detached`, awaited
        // after the git read: `DerivedDataFreezeSeamScanTests`.
        let freeze: @Sendable (URL, String) -> DerivedDataSweeper.DerivedDataMatchSet = derivedDataFreezeOverride ?? { root, worktreePath in
            DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)
        }
        let freezeHandle = Task.detached(priority: .utility) {
            freeze(root, worktreePath)
        }

        var changeCount = 0
        var wasMeasured = false
        if let gitPath = resolveGitPath(),
           case .success(let output) = await gitService.statusPorcelain(gitPath: gitPath, folderPath: record.worktreePath) {
            changeCount = output.split(separator: "\n", omittingEmptySubsequences: true).count
            wasMeasured = true
        }

        let derivedData = await freezeHandle.value

        // SP-5. The `teardownPrompt?.id == promptID` half is a REDUNDANT
        // SECOND GUARD and SURVIVES-BY-DESIGN under single-edit mutation:
        // every path that retires a prompt (`presentTeardownPrompt`,
        // `dismissTeardownPrompt`, both quit branches) also cancels its
        // probe via `cancelCurrentTeardownProbe`, so `!Task.isCancelled`
        // alone drops every stale write-back any fixture can build today.
        // It is kept because that sufficiency rests on an invariant
        // maintained OUTSIDE this function (`cancelCurrentTeardownProbe`
        // opens with `guard let id = teardownPrompt?.id else { return }`
        // and silently no-ops if a fifth writer of `teardownPrompt` is
        // ever added; there are four). The id check depends on nothing
        // outside this function. Falsification is the COMPOUND edit
        // "delete both halves"; a mutation report saying the id half alone
        // survived is a correct result, not a coverage gap (amendment 1,
        // AM-8; the fourth enforcement kind in CLAUDE.md).
        guard !Task.isCancelled, teardownPrompt?.id == promptID else { return }
        teardownPrompt?.measurements = .resolved(
            uncommittedChangeCount: changeCount,
            uncommittedChangeCountWasMeasured: wasMeasured,
            derivedData: derivedData
        )
    }

    /// P5.3 Amendment 2 (A2-1 point 8, row T1): the real presentation -
    /// presents the prompt SYNCHRONOUSLY, `.pending`, naming `windowID` as
    /// `owningWindowID`, and starts the probe exactly as the un-windowed
    /// forward above used to do directly. Row T21's Worktrees-sheet
    /// dismissal becomes per-window: a pane-close prompt (`paneID != nil`)
    /// dismisses `windowID`'s own Worktrees sheet, never any other
    /// window's.
    ///
    /// Hermes Agent Support Amendment 2 (D9, step 12): `closingPaneCLI`
    /// supplies the CLI when `paneID == nil` (the row 22 re-present, whose
    /// pane is already closed); a pane-close prompt reads it from the live
    /// session.
    @discardableResult
    func presentTeardownPrompt(paneID: PaneID?, record: WorktreeRecord, inWindow windowID: WindowID, changeCountMismatch: WorktreeTeardownPrompt.ChangeCountMismatch? = nil, closingPaneCLI: CLIKind? = nil) -> WorktreeTeardownPrompt {
        // Rows T11/T24: cancel whatever is currently presented BEFORE the
        // new prompt is assigned - `cancelCurrentTeardownProbe` drops the
        // outgoing probe's `teardownProbeTasks` entry immediately, so this
        // call can never be blocked by a superseded probe still running;
        // its write-back guards (SP-5) are what keep its late result from
        // ever landing here regardless.
        cancelCurrentTeardownProbe()

        var prompt = WorktreeTeardownPrompt(
            paneID: paneID,
            worktreeRecord: record,
            measurements: .pending,
            changeCountMismatch: changeCountMismatch,
            owningWindowID: windowID
        )
        // Hermes Agent Support (SP-H10): which CLI the closing pane runs,
        // so the confirmation can say a Hermes turn survives the close.
        // Display only; it changes nothing about what a teardown removes.
        if let paneID {
            prompt.closingPaneCLI = panes.first(where: { $0.id == paneID })?.cli
        } else {
            prompt.closingPaneCLI = closingPaneCLI
        }
        teardownPrompt = prompt

        // Row T21: a pane-close prompt is always the console's - dismiss
        // the ASKING window's Worktrees sheet FIRST so its own
        // `ConsoleRootView` never ends up presenting a second sheet on top
        // of it. Another window's Worktrees sheet is untouched (it is not
        // presenting anything new). Row T22: a sheet-initiated
        // (`paneID == nil`) prompt leaves every window's sheet up.
        if paneID != nil {
            setWorktreesSheetPresented(inWindow: windowID, to: false)
        }

        let promptID = prompt.id
        let task = Task { [weak self] in
            await self?.resolveTeardownMeasurements(promptID: promptID, record: record)
            self?.teardownProbeTasks[promptID] = nil
            // T-5 (2026-09-20 Flaky Suite Repair), SP-F6: the retired map
            // self-empties here too - a no-op unless this probe was
            // cancelled (`cancelCurrentTeardownProbe` moved its entry here
            // instead of dropping it).
            self?.retiredTeardownProbeTasks[promptID] = nil
            // AM-7: unconditional, the probe's FINAL act regardless of
            // whether it resolved, was cancelled, or lost the SP-5 id
            // race - the only observable a cancelled (untracked) probe
            // has left.
            self?.completedTeardownProbeCountForTesting += 1
        }
        teardownProbeTasks[promptID] = task
        return prompt
    }

    /// P5.3 Amendment 2 (rows A2-R13/A2-R14): the ONE `teardownPrompt` if
    /// and only if `id` owns it (`owningWindowID == id`); `nil` otherwise,
    /// including for a window that has closed (the prompt is then inert:
    /// nothing renders it, and the next `presentTeardownPrompt` overwrites
    /// it - accepted, not cleaned up). The `host(for:isWorktreesSheetPresented:)`
    /// partition is applied by the view on top of this, through
    /// `WorktreeTeardownConfirmation.presents(...)`.
    func presentedTeardownPrompt(inWindow id: WindowID) -> WorktreeTeardownPrompt? {
        guard let prompt = teardownPrompt, prompt.owningWindowID == id else { return nil }
        return prompt
    }

    /// `nil` when `id` owns no worktree - the ordinary close path, no
    /// confirmation needed. Non-`nil` means `id`'s close has been routed
    /// through the teardown sheet instead of an immediate `closePane(id:)`:
    /// the prompt is ALREADY PRESENTED (`teardownPrompt`) by the time this
    /// returns, `.pending`, with its probe running. Kept `async` so
    /// `closeDecision(forPaneClosing:inWindow:)`'s signature is unchanged;
    /// it no longer awaits anything itself (rows T1/T2: the git read and
    /// the freeze happen behind the sheet, never ahead of it).
    ///
    /// P5.3 Amendment 3, A3-1 point 1: the un-windowed sibling is deleted
    /// (it fabricated a `WindowID()` naming no window - see A3-P3). The
    /// asking window is threaded through to the prompt.
    func prepareWorktreeTeardownPrompt(forPaneClosing id: PaneID, inWindow windowID: WindowID) async -> WorktreeTeardownPrompt? {
        guard let record = worktrees.record(forPane: id) else { return nil }
        return presentTeardownPrompt(paneID: id, record: record, inWindow: windowID)
    }

    /// P4a amendment section B: the Worktrees sheet's "Remove Worktree…"
    /// for a `.active`/`.tearingDown`(`gitRemoved == false`) row -
    /// `paneID` is `nil` since no pane close is involved, running through
    /// the IDENTICAL `WorktreeTeardownConfirmation` path a pane close does.
    /// Same "already presented on return" contract as the pane-close
    /// overload above.
    ///
    /// P5.3 Amendment 3, A3-1 point 1: the un-windowed sibling is deleted;
    /// the asking window (the `WorktreesSheet`'s own) is threaded through.
    func prepareWorktreeTeardownPrompt(forWorktree worktreeID: WorktreeID, inWindow windowID: WindowID) async -> WorktreeTeardownPrompt? {
        guard let record = worktrees.record(id: worktreeID) else { return nil }
        return presentTeardownPrompt(paneID: nil, record: record, inWindow: windowID)
    }

    /// D.5: what `ConsoleRootView.requestClose(paneID:)` used to decide
    /// itself, moved here so the decision lives on the workspace rather
    /// than inside a SwiftUI view - `closeDecision(forPaneClosing:)` below
    /// is what a test drives directly (W7).
    enum CloseDecision: Equatable {
        case closeImmediately
        case confirm(WorktreeTeardownPrompt)
        case closeAndBanner(String)
    }

    /// A pane with no worktree record closes immediately; a pane with one
    /// gets a freshly-measured `WorktreeTeardownPrompt` to confirm against,
    /// or closes immediately if that measurement itself came back `nil`.
    ///
    /// **Row 37 (P4a amendment section D.5): a read-only database NEVER
    /// offers the destructive option.** The original reason recorded here
    /// - "a `confirmationDialog` button cannot be meaningfully disabled" -
    /// is now FALSE and was corrected at the async-teardown-prompt slice:
    /// the presentation is a `.sheet` whose buttons genuinely can be, and
    /// are, disabled (`actions(for:now:).isEnabled`, SP-2/SP-3). The
    /// decision stands on a reason independent of that rendering detail:
    /// offering an option that will ALWAYS refuse is a lying affordance
    /// regardless of whether it could be rendered disabled - a database
    /// that is read-only now will not become writable between the sheet
    /// appearing and the user tapping the button, so there is nothing for
    /// disabling it to wait on; skipping the prompt entirely is the honest
    /// behaviour, not merely a fallback for a rendering limitation that no
    /// longer exists. The pane closes immediately instead, and
    /// `lastTeardownFailure` carries `.readOnlyDatabase.persistedMessage`
    /// so the loss is still visible.
    ///
    /// P5.3 Amendment 3, A3-1 point 1: the un-windowed sibling is deleted;
    /// the asking window is threaded through, so a `.confirm` prompt is
    /// owned by the window the close was requested in.
    func closeDecision(forPaneClosing id: PaneID, inWindow windowID: WindowID) async -> CloseDecision {
        guard let record = worktrees.record(forPane: id) else {
            return .closeImmediately
        }
        if worktrees.isReadOnly {
            let refusal = WorktreeTeardownCoordinator.TeardownRefusal.readOnlyDatabase
            lastTeardownFailureWorktreeID = record.id
            lastTeardownFailure = refusal.persistedMessage
            return .closeAndBanner(refusal.persistedMessage)
        }
        guard let prompt = await prepareWorktreeTeardownPrompt(forPaneClosing: id, inWindow: windowID) else {
            return .closeImmediately
        }
        return .confirm(prompt)
    }

    /// Outcome of `createWorktreePane(...)` - `.opened` covers BOTH the
    /// ordinary case and row 11 ("`openPane`'s F2 check tore the pane back
    /// down; the worktree row stays `.active` with `paneId` NULL") - the
    /// pane's own live/dead state is already visible through the rail and
    /// `registryBanners` independently of this return value.
    enum WorktreeCreationOutcome: Equatable {
        case opened(PaneID)
        case refused(WorktreePlan.PlanRefusal)
        case gitFailed(String)
    }

    private func resolveGitPath() -> String? {
        gitPathResolver()
    }

    /// Creation flow, in this order (P4 plan step 22 - the order is
    /// load-bearing):
    /// a. Validate through `WorktreePlan`/`CanonicalPathGuard` (rows 1-7);
    ///    refuse before any write.
    /// b. Insert the row `.creating` with `paneId` NULL, BEFORE the git
    ///    call (row 10).
    /// c. `git worktree add`.
    /// d. On failure/timeout: `.failedCreate`/`.unknown`; no pane opened
    ///    (rows 8, 9).
    /// e. On success: register the project, then `openPane`.
    /// f. Attach the pane and set `.active`; if `openPane` tore the
    ///    session back down, leave `paneId` NULL and stay `.active` (row 11).
    /// **`cli` is REQUIRED, deliberately undefaulted, unlike
    /// `openPane(cli:)`'s own default (Amendment 2, matrix row WT1).** This
    /// is the parameter row WT1 exists because of: a defaulted `cli` here
    /// is exactly what made "New Worktree Pane" silently produce a Claude
    /// pane whatever the user had chosen, for the whole of increments 1 to
    /// 7. Threaded straight into step e's `openPane(...cli:)` call below.
    @discardableResult
    func createWorktreePane(
        sourceProject: ProjectRecord,
        branch: String,
        baseRef: String,
        targetPath: String,
        workstreamID: WorkstreamID,
        cli: CLIKind
    ) async -> WorktreeCreationOutcome {
        guard let gitPath = resolveGitPath() else {
            return .gitFailed("no git executable was found")
        }

        // Row 1.
        guard case .success(let toplevel) = await gitService.repositoryToplevel(gitPath: gitPath, folderPath: sourceProject.folderPath), !toplevel.isEmpty else {
            return .refused(.notAGitRepository(folderPath: sourceProject.folderPath))
        }

        // Row 2: if the SOURCE folder is itself a worktree, `repoPath`
        // must be the MAIN repository's toplevel, not this folder's own.
        var repoPath = toplevel
        if case .success(let commonDir) = await gitService.gitCommonDir(gitPath: gitPath, folderPath: sourceProject.folderPath) {
            let commonDirURL = URL(fileURLWithPath: commonDir, relativeTo: URL(fileURLWithPath: sourceProject.folderPath, isDirectory: true)).standardizedFileURL
            if commonDirURL.lastPathComponent == ".git" {
                let mainRepoPath = commonDirURL.deletingLastPathComponent().path
                if !mainRepoPath.isEmpty {
                    repoPath = mainRepoPath
                }
            }
        }
        guard let canonicalRepoPath = try? CanonicalPathGuard.canonical(repoPath) else {
            return .refused(.notAGitRepository(folderPath: sourceProject.folderPath))
        }

        // Row 4.
        if case .failed(let message) = await gitService.checkRefFormat(gitPath: gitPath, folderPath: canonicalRepoPath, branch: branch) {
            return .refused(.invalidBranchName(gitMessage: message))
        }

        var existingBranches: Set<String> = []
        if case .success(let output) = await gitService.listLocalBranches(gitPath: gitPath, folderPath: canonicalRepoPath) {
            existingBranches = Set(output.split(separator: "\n").map(String.init))
        }

        var isDirectory: ObjCBool = false
        let targetExists = FileManager.default.fileExists(atPath: targetPath, isDirectory: &isDirectory)
        var targetIsEmpty = true
        if targetExists, isDirectory.boolValue {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: targetPath)) ?? []
            targetIsEmpty = contents.isEmpty
        }

        // P4a amendment section C.4: computed HERE, via `try?`, and ONLY
        // here - `WorktreePlan.validate` itself stays pure and reads these
        // as pre-collected facts. `nil` on either means "could not
        // decide"/"could not resolve," which `validate` refuses rather than
        // silently accepting - never mapped to `true`/a resolved value here.
        let targetIsInsideSourceRepo = try? CanonicalPathGuard.isContainedForRefusal(ancestor: canonicalRepoPath, candidate: targetPath)
        let resolvedTargetPath = (try? CanonicalPathGuard.resolveForCreation(targetPath))?.canonicalPath

        let creationRequest = WorktreePlan.CreationRequest(
            repoPath: canonicalRepoPath,
            branch: branch,
            baseRef: baseRef,
            targetPath: targetPath,
            existingBranches: existingBranches,
            targetPathExists: targetExists,
            targetPathIsEmptyDirectory: targetIsEmpty,
            targetIsInsideSourceRepo: targetIsInsideSourceRepo,
            resolvedTargetPath: resolvedTargetPath
        )
        if let refusal = WorktreePlan.validate(creationRequest, homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path) {
            return .refused(refusal)
        }

        // Step b: the row exists BEFORE any git call (row 10).
        //
        // F7: when `targetPath` is already canonical, the ONLY way this
        // insert fails is `idx_worktree_path`'s UNIQUE index colliding
        // with a surviving `.removed` row (`WorktreeReconciler`'s 30-day
        // retention) or a genuine read-only/database error. Naming "git"
        // here was wrong - nothing about this step touched git - and gave
        // no remedy. `worktrees.lastSaveError` already carries the real
        // cause (`WorktreeRegistry.insert`'s own message); pair it with
        // the remedy for the realistic collision case.
        guard let insertedRecord = worktrees.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: targetPath, branch: branch, state: .creating)) else {
            let cause = worktrees.lastSaveError ?? "the worktree record could not be saved"
            let message = "\(cause). If a stale worktree record already occupies this path, remove it via \u{201C}Forget Record\u{201D} in Manage Worktrees and try again."
            return .gitFailed(message)
        }

        // Step c.
        switch await gitService.add(gitPath: gitPath, folderPath: canonicalRepoPath, newBranch: branch, targetPath: targetPath, baseRef: baseRef) {
        case .success:
            break
        case .timedOut:
            worktrees.updateState(worktreeID: insertedRecord.id, state: .unknown, teardownError: "git worktree add exceeded its timeout")
            return .gitFailed("git worktree add exceeded its timeout")
        case .failed(let message):
            worktrees.updateState(worktreeID: insertedRecord.id, state: .failedCreate, teardownError: message)
            return .gitFailed(message)
        case .couldNotRun(let message):
            // P-2 (2026-09-20 Flaky Suite Repair): a `git worktree add`
            // that never produced an exit status is NOT a `git` that
            // refused - `.failedCreate` is a terminal, user-actionable-only
            // state (`WorktreeReconciler.reconcileAtLaunch` never
            // auto-resolves it), and writing it here on a spawn failure
            // under fork pressure would be the exact conflation P-1 exists
            // to remove, one call site over. `.unknown`, matching
            // `.timedOut`'s own arm just above: non-terminal, retryable via
            // "Check Now" in the Worktrees sheet.
            worktrees.updateState(worktreeID: insertedRecord.id, state: .unknown, teardownError: message)
            return .gitFailed(message)
        }

        guard let canonicalTargetPath = try? CanonicalPathGuard.canonical(targetPath) else {
            worktrees.updateState(worktreeID: insertedRecord.id, state: .unknown, teardownError: "the new worktree directory could not be resolved after creation")
            return .gitFailed("the new worktree directory could not be resolved after creation")
        }
        if canonicalTargetPath != insertedRecord.worktreePath {
            worktrees.updatePath(worktreeID: insertedRecord.id, to: canonicalTargetPath)
            // F7: `updatePath` swallows its own throw into `lastSaveError`
            // and returns `Void` - ignoring that here let creation proceed
            // with a NON-canonical stored path, and every later teardown
            // would refuse `.pathNoLongerResolvesToTheRecordedTarget`
            // permanently (`runPrechecks` compares against
            // `CanonicalPathGuard.canonical(record.worktreePath)`, which
            // will never again equal the stored, non-canonical value).
            // Detected by re-reading the row rather than adding a return
            // value to `updatePath`: a failed call never calls `load()` in
            // its `catch`, so `records` still holds the pre-update value.
            guard worktrees.record(id: insertedRecord.id)?.worktreePath == canonicalTargetPath else {
                let cause = worktrees.lastSaveError ?? "the worktree's canonical path could not be saved"
                let message = "worktree created at \(canonicalTargetPath), but \(cause). Teardown will refuse until this is corrected."
                worktrees.updateState(worktreeID: insertedRecord.id, state: .unknown, teardownError: message)
                return .gitFailed(message)
            }
        }

        // Step e.
        let displayName = URL(fileURLWithPath: canonicalTargetPath).lastPathComponent
        let projectRecord: ProjectRecord
        switch registry.addProject(folderPath: canonicalTargetPath, displayName: displayName) {
        case .success(let record):
            projectRecord = record
        case .failure(let error):
            // The worktree directory itself was created successfully by
            // git - never silently open a pane against an unregistered
            // project (its `projectId` foreign key would not resolve);
            // the row goes `.unknown` so `WorktreeReconciler`/the
            // Worktrees sheet surface it rather than losing it.
            worktrees.updateState(worktreeID: insertedRecord.id, state: .unknown, teardownError: "worktree created but could not register its project: \(error)")
            return .gitFailed("worktree created but could not register its project: \(error)")
        }

        let session = openPane(record: projectRecord, workstreamID: workstreamID, cli: cli)

        // Step f.
        worktrees.updateState(worktreeID: insertedRecord.id, state: .active)
        if panes.contains(where: { $0.id == session.id }) {
            worktrees.attach(worktreeID: insertedRecord.id, paneID: session.id)
        }
        // Row 11: if `openPane`'s own F2 check tore the session back down,
        // it is no longer in `panes` - the row above is already `.active`
        // with `paneId` left NULL, exactly the required outcome.
        return .opened(session.id)
    }

    /// Derives the `(PaneID, displayName, folderPath)` lists
    /// `WorktreeTeardownCoordinator` needs for P6's overlap check - the ONE
    /// place either list is built, so `performTeardown`/`retryTeardown`/
    /// `WorktreeReconciler`'s resume path all see the identical source of
    /// truth. P4a amendment section A.1: gained the display name so a
    /// `.paneStillOpen` refusal can NAME the blocking pane, not just its id.
    private func teardownFolderLists() -> (live: [(PaneID, String, String)], persisted: [(PaneID, String, String)]) {
        let live = panes.map { ($0.id, $0.displayName, $0.identity.folderPath) }
        let persisted = workstreams.workstreams.flatMap { workstream in
            (workstreams.panesByWorkstream[workstream.id] ?? []).map { ($0.id, $0.displayName, $0.folderPath) }
        }
        return (live, persisted)
    }

    /// P4a amendment section A.3: applies a `TeardownOutcome` to
    /// `lastTeardownFailure` - `.refused`/`.failed` set it (banner-worthy);
    /// `.removed` clears it, but ONLY when the existing banner is about
    /// THIS worktree (a different worktree's success must never silently
    /// clear an unrelated, still-live failure banner).
    private func applyTeardownOutcomeToBanner(worktreeID: WorktreeID, outcome: WorktreeTeardownCoordinator.TeardownOutcome) {
        switch outcome {
        case .removed:
            if lastTeardownFailureWorktreeID == worktreeID {
                lastTeardownFailure = nil
                lastTeardownFailureWorktreeID = nil
            }
        case .refused(let refusal):
            lastTeardownFailureWorktreeID = worktreeID
            lastTeardownFailure = refusal.isPersistable
                ? refusal.persistedMessage + " Open Manage Worktrees to retry."
                : refusal.persistedMessage
        case .failed(let record):
            lastTeardownFailureWorktreeID = worktreeID
            let message = record.teardownError ?? "The worktree teardown failed."
            lastTeardownFailure = message + " Open Manage Worktrees to retry."
        }
    }

    /// The close-triggered path (`drainPendingTeardown(for:)`) - the ONE
    /// call site for `WorktreeTeardownCoordinator.tearDown(...)`, the
    /// authorized entry point. Row 49: refuses `.teardownAlreadyInFlight`
    /// when `teardownTasks` already holds an entry for `worktreeID` -
    /// see that property's own doc comment.
    ///
    /// `isReconfirmation` (P4a amendment section A.4): `true` only when
    /// this call is itself the SECOND attempt driven by the worktree-only
    /// re-confirmation dialog (`WorktreeTeardownConfirmation.swift`'s
    /// second `confirmationDialog`) - on `true`, a `.changeCountChanged`
    /// refusal still persists and banners (via `persistRefusal`,
    /// unconditionally, inside the coordinator) but NEVER re-sets
    /// `pendingChangeCountReconfirmation`. An unbounded re-prompt loop
    /// against a worktree a build is actively writing to is a modal trap.
    ///
    /// P5.3 Amendment 3, A3-1 point 1: the un-windowed sibling is deleted;
    /// the asking window is threaded through, so the row-22 re-present
    /// inherits the originating window (or, if that window has since
    /// closed, the front window - see the re-present's own comment below).
    ///
    /// Hermes Agent Support Amendment 2 (D9, step 12): `closingPaneCLI` is
    /// the closed pane's CLI, forwarded to the mismatch re-present.
    @discardableResult
    func performTeardown(worktreeID: WorktreeID, authorization: WorktreeTeardownCoordinator.TeardownAuthorization, isReconfirmation: Bool = false, closingPaneCLI: CLIKind? = nil, inWindow windowID: WindowID) async -> WorktreeTeardownCoordinator.TeardownOutcome {
        guard teardownTasks[worktreeID] == nil else {
            Log.worktree.notice("PaneWorkspace: teardown for worktree \(worktreeID.rawValue.uuidString, privacy: .public) already in flight; refusing")
            let outcome: WorktreeTeardownCoordinator.TeardownOutcome = .refused(.teardownAlreadyInFlight)
            applyTeardownOutcomeToBanner(worktreeID: worktreeID, outcome: outcome)
            applyTeardownOutcomeToSheetNotice(worktreeID: worktreeID, outcome: outcome)
            return outcome
        }
        var outcome: WorktreeTeardownCoordinator.TeardownOutcome = .refused(.noRecord)
        // P4b-1: EVERY bit of async post-processing (the banner, the sheet
        // notice, and the reconfirmation's own `Task.detached` DerivedData
        // freeze) now runs INSIDE this same tracked task, not after
        // `await task.value` returns. `awaitTeardownsForTesting()`
        // (`for task in teardownTasks.values { await task.value }`) awaits
        // the TASK'S OWN completion, not merely "is this dictionary entry
        // still present" - a version that did the post-processing AFTER
        // `await task.value` (this task object having already resolved)
        // let a concurrent `awaitTeardownsForTesting()` return the instant
        // the coordinator's own `tearDown` finished, before
        // `pendingChangeCountReconfirmation` was actually set - a real
        // race a wiring test caught. Folding the post-processing into the
        // SAME task is what makes `task.value` genuinely mean "this
        // teardown attempt, including its reconfirmation bookkeeping, is
        // completely done."
        let task = Task { [weak self] in
            guard let self else { return }
            let gitPath = self.resolveGitPath()
            let (liveFolders, persistedFolders) = self.teardownFolderLists()
            let coordinator = WorktreeTeardownCoordinator(worktrees: self.worktrees, gitService: self.gitService, derivedDataRoot: self.derivedDataRoot)
            outcome = await coordinator.tearDown(
                worktreeID: worktreeID,
                authorization: authorization,
                gitPath: gitPath,
                closingPaneID: nil,
                liveFolders: liveFolders,
                persistedFolders: persistedFolders
            )

            if case .refused(let refusal) = outcome {
                Log.worktree.error("PaneWorkspace: worktree teardown refused: \(String(describing: refusal), privacy: .public)")
            }
            self.applyTeardownOutcomeToBanner(worktreeID: worktreeID, outcome: outcome)
            self.applyTeardownOutcomeToSheetNotice(worktreeID: worktreeID, outcome: outcome)

            // Rows T23/T24, A.4 point 2: a FIRST (never a reconfirmation's
            // own) change-count mismatch re-presents the ONE prompt type
            // IMMEDIATELY, `.pending`, naming the freshly-measured count -
            // `presentTeardownPrompt` starts its own probe behind it (D-B:
            // this is itself a new authorization moment, so the DerivedData
            // set it eventually carries is freshly frozen, never the stale
            // one the user originally confirmed). `!isReconfirmation`
            // guards against an unbounded re-prompt loop (A.4 point 4).
            //
            // P5.3 Amendment 3, A3-1 point 4: `windowID` is the window that
            // ASKED, which may have closed while this teardown was running
            // (row A3-R2 - the window closing while the pane's close ladder
            // is still in flight is production's own ordering). Resolve to
            // that window if it is still open, else the front window
            // (row A3-R2's fallback), else present nothing at all
            // (row A3-R3): the banner `applyTeardownOutcomeToBanner` already
            // set above for `.refused` is the user's notice in that case,
            // never a prompt owned by an id no window can match. This is
            // the ONE fallback in the design (A3-1 point 4): at ask time the
            // asking window is always in hand, so this is the only place a
            // window has to be resolved after the fact.
            if !isReconfirmation,
               case .refused(.changeCountChanged(let expected, let found)) = outcome,
               let record = self.worktrees.record(id: worktreeID) {
                let presentationWindowID: WindowID?
                if self.windows.openWindowIDs.contains(windowID) {
                    presentationWindowID = windowID
                } else {
                    presentationWindowID = self.windows.frontmostWindowID
                }
                if let presentationWindowID {
                    self.presentTeardownPrompt(
                        paneID: nil,
                        record: record,
                        inWindow: presentationWindowID,
                        changeCountMismatch: WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: expected, foundCount: found),
                        closingPaneCLI: closingPaneCLI
                    )
                } else {
                    Log.worktree.notice("PaneWorkspace: worktree teardown mismatch re-ask for \(worktreeID.rawValue.uuidString, privacy: .public) has no open window to present in; refusing visibly via the banner instead")
                }
            }
        }
        teardownTasks[worktreeID] = task
        await task.value
        teardownTasks[worktreeID] = nil
        return outcome
    }

    /// `WorktreesSheet`'s "Resume Teardown" for a row already interrupted
    /// mid-teardown - `WorktreeTeardownCoordinator.resume(...)`, never
    /// `tearDown(...)`: no fresh confirmation exists to authorize a new
    /// attempt with, and an unattended retry must never silently force
    /// anything (see `resume(...)`'s own doc comment). Row 49: same
    /// `teardownTasks` refusal as `performTeardown` above.
    ///
    /// **F5 (P4b-1 review): every bit of post-processing (the log line,
    /// the banner, the sheet notice) now runs INSIDE the same tracked
    /// task, not after `await task.value` returns** - the identical fix
    /// `performTeardown` above already carries, with the identical reason:
    /// `WorktreesSheet` calls this fire-and-forget (`Task { await
    /// workspace.retryTeardown(...) }`), so `awaitTeardownsForTesting()`
    /// (`for task in teardownTasks.values { await task.value }`) has to
    /// await the TASK'S OWN completion, including its post-processing, not
    /// merely "is this dictionary entry still present." A version that did
    /// the post-processing AFTER `await task.value` (this task object
    /// having already resolved) let a concurrent `awaitTeardownsForTesting()`
    /// return the instant the coordinator's own `resume` finished, before
    /// the banner/sheet-notice calls ever ran - latent rather than flaky
    /// today (no test yet drives this specific race for the retry path),
    /// but the identical window commit `3663056` closed for
    /// `performTeardown`, reopened here.
    @discardableResult
    func retryTeardown(worktreeID: WorktreeID) async -> WorktreeTeardownCoordinator.TeardownOutcome {
        guard teardownTasks[worktreeID] == nil else {
            Log.worktree.notice("PaneWorkspace: teardown for worktree \(worktreeID.rawValue.uuidString, privacy: .public) already in flight; refusing retry")
            let outcome: WorktreeTeardownCoordinator.TeardownOutcome = .refused(.teardownAlreadyInFlight)
            applyTeardownOutcomeToBanner(worktreeID: worktreeID, outcome: outcome)
            applyTeardownOutcomeToSheetNotice(worktreeID: worktreeID, outcome: outcome)
            return outcome
        }
        var outcome: WorktreeTeardownCoordinator.TeardownOutcome = .refused(.noRecord)
        let task = Task { [weak self] in
            guard let self else { return }
            let gitPath = self.resolveGitPath()
            let (liveFolders, persistedFolders) = self.teardownFolderLists()
            let coordinator = WorktreeTeardownCoordinator(worktrees: self.worktrees, gitService: self.gitService, derivedDataRoot: self.derivedDataRoot)
            outcome = await coordinator.resume(worktreeID: worktreeID, gitPath: gitPath, liveFolders: liveFolders, persistedFolders: persistedFolders)

            if case .refused(let refusal) = outcome {
                Log.worktree.error("PaneWorkspace: worktree teardown retry refused: \(String(describing: refusal), privacy: .public)")
            }
            self.applyTeardownOutcomeToBanner(worktreeID: worktreeID, outcome: outcome)
            self.applyTeardownOutcomeToSheetNotice(worktreeID: worktreeID, outcome: outcome)
        }
        teardownTasks[worktreeID] = task
        await task.value
        teardownTasks[worktreeID] = nil
        return outcome
    }

    /// P4a amendment section A.3: "Forget Record" (`WorktreesSheet`, row
    /// relabelled from "Remove Record") is, along with a successful
    /// `.removed` outcome for the same worktree, one of exactly two
    /// clearers for `lastTeardownFailure`.
    func forgetWorktreeRecord(id: WorktreeID) {
        worktrees.deleteRow(worktreeID: id)
        if lastTeardownFailureWorktreeID == id {
            lastTeardownFailure = nil
            lastTeardownFailureWorktreeID = nil
        }
    }

    /// F13: the ONE place a `WorktreeReconciler` is built, routed through
    /// the injected `gitService`/`gitPathResolver` seams (D.1/D.2) rather
    /// than either caller constructing its own. `bootstrap()` and
    /// `checkWorktreesNow()` (`WorktreesSheet`'s "Check Now") both go
    /// through this, so neither can silently fall back to a real
    /// `GitExecutableLocator` and fork actual `git` regardless of what a
    /// test injected.
    private func makeWorktreeReconciler() -> WorktreeReconciler {
        WorktreeReconciler(worktrees: worktrees, gitPath: { [weak self] in self?.resolveGitPath() }, gitService: gitService) { [weak self] worktreeID in
            await self?.retryTeardown(worktreeID: worktreeID)
        }
    }

    /// `WorktreesSheet`'s "Check Now" - the SAME `git worktree list
    /// --porcelain` reconciliation `bootstrap()` runs at launch, on demand
    /// for a `.failedCreate`/`.unknown`/`.abandoned` row. F13: exists so
    /// the sheet never builds its own `WorktreeReconciler` (which would
    /// bypass the injected `gitService`/`gitPathResolver` seams entirely).
    ///
    /// Review finding 7: refuses outright when `worktrees.isReadOnly`,
    /// rather than only being gated in `WorktreesSheet`'s own UI (which
    /// this ALSO is, for the row-level "lying affordance" reason - see
    /// that call site's comment). `reconcileAtLaunch()` sweeps EVERY
    /// non-`.removed` row, not just the one a user clicked "Check Now"
    /// on, so on a read-only database it could still drive an unrelated
    /// `.tearingDown` row into `resumeTeardown` -> `retryTeardown` ->
    /// `.refused(.readOnlyDatabase)` -> a banner naming a row the caller
    /// never touched. This guard is the one place that protects every
    /// caller of this function, present and future, not only the sheet.
    func checkWorktreesNow() async {
        guard !worktrees.isReadOnly else {
            Log.worktree.notice("PaneWorkspace: checkWorktreesNow refused, database is read-only")
            return
        }
        await makeWorktreeReconciler().reconcileAtLaunch()
    }

    /// D3: fired only once the pane's death is CONFIRMED
    /// (`handleSessionDidClose(id:)`/`closingBackstopFired(id:)`), never in
    /// parallel with its close.
    private func drainPendingTeardown(for id: PaneID) {
        guard let request = pendingTeardowns.removeValue(forKey: id) else { return }
        startTeardown(request: request)
    }

    /// P4a amendment section D.7: the actual `Task { performTeardown(...) }`
    /// launch, split out of `drainPendingTeardown(for:)` so `closePane(id:
    /// teardown:)`'s guard 2 (a teardown attached to a pane that is already
    /// fully gone) can run it immediately without going through
    /// `pendingTeardowns` at all - recording it there would strand it
    /// forever, since nothing would ever drain an id that names neither a
    /// live nor a closing pane.
    ///
    /// P5.3 Amendment 3, A3-1 point 3: `request.owningWindowID` is the
    /// window that asked - `drainPendingTeardown` and `pendingTeardowns`
    /// are untouched, since the window already rides inside the request
    /// they carry (A3-1 point 2).
    private func startTeardown(request: WorktreeTeardownRequest) {
        Task { [weak self] in
            await self?.performTeardown(worktreeID: request.worktreeID, authorization: request.authorization, closingPaneCLI: request.closingPaneCLI, inWindow: request.owningWindowID)
        }
    }

    // MARK: - Application quit

    /// Called from `KlassTermAppDelegate.applicationShouldTerminate(_:)`,
    /// before AppKit closes any window for the quit. From here on a window
    /// close keeps its persisted hosting (`WindowRegistry.closeWindow(_:)`),
    /// so relaunch restores every workstream the window showed rather than
    /// one picked by `reopenTarget()`. Kills nothing; `onTerminate` still
    /// does that, later, from `applicationWillTerminate`.
    func prepareForApplicationQuit() {
        windows.beginApplicationTermination()
    }

    /// The one path to full application quit teardown, registered as
    /// `KlassTermAppDelegate.onTerminate`. EVERY pane and EVERY closing
    /// pane is signalled, not just the selected one (recovery matrix: "app
    /// quit with four children live"); a pane mid-`.terminating` is included
    /// too (its watchdog is cancelled by `beginApplicationQuitTermination()`
    /// before the sweep proceeds, so it cannot fire during quit).
    ///
    /// Three phases across every session at once, not per-session: SIGTERM
    /// to all -> one bounded drain shared by all -> SIGKILL for stragglers
    /// -> final teardown for all. This is why `PaneSession` exposes the
    /// three phases separately rather than only its composed
    /// `terminateForApplicationQuit()` - that composed method has no drain
    /// and is for a single-session quit only (see its own doc comment).
    func terminateAllForApplicationQuit() {
        codexPeerQueueIsQuitting = true
        for timer in promptScheduleTimersForTesting.values { timer.task.cancel() }
        promptScheduleTimersForTesting.removeAll()
        for paneID in Set(scheduledAutoDelivers.keys).union(pendingReleaseReturns.keys).union(withheldReturns.keys).union(withheldReturnResumes.keys) {
            invalidatePromptScheduleDelivery(paneID: paneID)
        }
        // Seal native launches before cancellation can race a queue child
        // into existence. These are actual Processes, including retired panes.
        codexPeerQueueTerminationScope.beginApplicationQuitTermination()
        for flight in codexPeerQueueFlights.values {
            flight.task.cancel()
        }
        for chat in apiChatPanes.values {
            chat.cancel()
        }
        apiChatPanes.removeAll()
        let sessions = panes + Array(closingPanes.values)

        // Nothing scheduled against any of these sessions should fire
        // mid-quit - mirrors each session's own
        // `beginApplicationQuitTermination()` cancelling its backstop/
        // watchdog, one level up.
        for task in closingBackstops.values {
            task.cancel()
        }
        closingBackstops.removeAll()

        // Row T12, with or without sessions: a teardown prompt's probe must
        // not survive quit either - cancel it and clear the prompt before
        // the phased sweep below.
        cancelCurrentTeardownProbe()
        teardownPrompt = nil

        // Phase 1: SIGTERM to every child, before any of them reaches
        // phase 2's SIGKILL.
        for session in sessions {
            session.beginApplicationQuitTermination()
        }

        // Bounded drain: MUST spin the run loop, NEVER `Thread.sleep` -
        // `LocalProcess.running` is only cleared by its exit monitor
        // delivering ON THE MAIN QUEUE, so sleeping this (the main) thread
        // guarantees the check below never observes an exit at all.
        //
        // **This re-enters AppKit during teardown** - `RunLoop.current.run`
        // pumps this thread's run loop, which services the main dispatch
        // queue (where every `Task { @MainActor in }` hop, including
        // `PaneSession.handleTermination`'s `.restart` respawn Task, is
        // scheduled), not just this session's own exit-monitor callbacks.
        // Called from `applicationWillTerminate`, this is otherwise the
        // ONLY point after quit begins where AppKit's event loop runs again
        // at all - `applicationWillTerminate` itself is a single synchronous
        // call, so without this spin, any work already queued on the main
        // queue when quit began (e.g. a restart's respawn Task, scheduled
        // moments earlier by a termination that arrived just before the
        // user quit) would simply never get a turn before the process
        // exits.
        //
        // That this re-entry is SAFE, not merely convenient, is load-bearing
        // and worth spelling out: if a pane was `.terminating(intent:
        // .restart)` when quit began and its pending respawn Task fires
        // during THIS spin, `attemptSpawn()`'s only guard is `state !=
        // .closed` - which does NOT hold yet at this point (phase 3 hasn't
        // run), so it really can spawn a brand-new child mid-drain. That
        // new child is not orphaned by this: phase 2 and phase 3 below
        // operate on the SAME `PaneSession`/`port` object references
        // captured in `sessions` above, querying/signalling whatever
        // process is CURRENTLY live on that port, not a list of pids
        // snapshotted before the drain - so a child spawned mid-drain still
        // gets phase 2's SIGKILL (if it's still alive when phase 2 runs)
        // and phase 3's `port.terminateForApplicationQuit()` like any other
        // live child. What actually stops this from becoming an unbounded
        // respawn chain (exit -> respawn -> exit -> respawn...) is phase
        // 3's `markClosed()`: once that runs, `state` is pinned to
        // `.closed`, which is checked as `.closed` above every other case
        // in `handleTermination`'s switch (see that method's comment on
        // why `.closed` is terminal) - so if THIS mid-drain spawn's own
        // termination arrives even later, after quit's synchronous phases
        // 2/3 already completed, `handleTermination` logs and drops it
        // instead of scheduling yet another respawn Task. Removing or
        // reordering `markClosed()` in `PaneSession
        // .finishApplicationQuitTermination()` would reopen that chain.
        //
        // NOT verified end-to-end, named as a check rather than asserted as
        // fact: whether a `Task { @MainActor in }` hop actually GETS a turn
        // during this specific `RunLoop.run(mode: .default, before:)` call
        // depends on GCD's main-queue-to-run-loop bridge being active for
        // this mode, which a real, `NSApp.run()`-driven launch should
        // provide (nested-run-loop reentrancy letting queued async work
        // continue is a well-known, if often unwelcome, Cocoa behavior) but
        // which was empirically ABSENT for a `Task.sleep`-based test double
        // under this app's own unit-test host - see
        // `FakeChildProcessPort.terminatesAfterSignal`'s doc comment, which
        // had to switch to a plain `Timer` (added to this same `.default`
        // mode) to get a reliable test at all, for exactly this reason.
        // Check: log from inside a `.restart` respawn `Task` and confirm it
        // actually runs during a real quit with a pane mid-restart, rather
        // than assuming this paragraph's reasoning holds unverified in
        // production the way it visibly does not under the test host.
        let deadline = Date().addingTimeInterval(quitDrainDuration)
        while Date() < deadline,
              sessions.contains(where: { $0.port.isRunning }) || codexPeerQueueTerminationScope.hasRunningProcesses {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        // Phase 2: SIGKILL for stragglers only.
        for session in sessions {
            session.escalateApplicationQuitTermination()
        }
        // Issue native KILL synchronously: a delayed cancellation callback
        // may never execute after applicationWillTerminate returns.
        codexPeerQueueTerminationScope.escalateApplicationQuitTermination()

        // Phase 3: the one path to `LocalProcess.terminate()`.
        for session in sessions {
            session.finishApplicationQuitTermination()
        }

        panes.removeAll()
        closingPanes.removeAll()
        selectedPaneID = nil

        // P3 matrix row 31: stopped LAST, after every pane's own three quit
        // phases above - an in-flight curl is in ITS PANE'S process group
        // (not this listener's), so it already died with that pane's tree
        // during phase 1; this only tears down the listener side of the
        // socket, once nothing in this app can possibly still be trying to
        // reach it.
        attention.stop()
    }

    // MARK: - Test-support accessors

    /// Internal, for tests: the set of pane ids currently held in
    /// `closingPanes` - the mechanical proxy for the "insert before remove"
    /// retention invariant (CLAUDE.md's "things that matter most", item 1).
    var closingPaneIDsForTesting: Set<PaneID> {
        Set(closingPanes.keys)
    }

    /// Internal, for tests: resolves a session by id from either `panes` or
    /// `closingPanes`, so a test can reach the underlying fake port (e.g.
    /// to prove it is still referenced) without either collection needing
    /// to be `internal` unconditionally.
    func sessionForTesting(id: PaneID) -> PaneSession? {
        panes.first { $0.id == id } ?? closingPanes[id]
    }

    /// P4a, internal, for tests: `pendingTeardowns` projected as
    /// `[PaneID: WorktreeID]` - mirrors `closingPaneIDsForTesting`'s shape,
    /// so a test can assert a teardown request was recorded (or, per D.7,
    /// deliberately never recorded) without `pendingTeardowns` itself
    /// needing to be `internal`.
    var pendingTeardownWorktreeIDsForTesting: [PaneID: WorktreeID] {
        pendingTeardowns.mapValues(\.worktreeID)
    }

    /// P4a, internal, for tests: awaits every currently in-flight
    /// `teardownTasks` entry - the seam W8/W9-shaped tests need to prove a
    /// teardown genuinely ran (git actually invoked) rather than merely
    /// having been scheduled. Safe to call with no entries at all.
    func awaitTeardownsForTesting() async {
        for task in teardownTasks.values {
            await task.value
        }
    }

    /// AM-7, internal, for tests: polls until at least `count` probes have
    /// completed (`completedTeardownProbeCountForTesting >= count`), or
    /// `timeout` elapses; returns whether the condition was met. The join
    /// for a CANCELLED probe (rows T10/T11/T12/T24), whose task is no
    /// longer tracked and whose prompt will never resolve - callers read
    /// the counter BEFORE presenting and pass `atLeast: before + n`.
    ///
    /// **The 5 s default is a CEILING, not an assertion about duration.**
    /// The real work behind it (one scripted git call, one detached walk
    /// of a handful of files, two actor hops) takes low single-digit
    /// milliseconds, so the ceiling is roughly a thousandfold margin. It
    /// exists only so a genuine hang becomes a `false` return and a named
    /// failing assertion inside the test-execution allowance rather than
    /// a wedge. Do NOT tighten it to "something realistic" (50 ms, 200 ms):
    /// that would turn this back into a wall-clock measurement on a
    /// machine this project's build notes call load-sensitive, which is
    /// the flake shape the P4b-1 build notes warn against. A test asserts
    /// on the CONDITION, never on how long it took. Polls by sleeping
    /// (never spinning), so the main actor is free to run the probe.
    func awaitTeardownProbeCompletions(atLeast count: Int, timeout: TimeInterval = 5) async -> Bool {
        await awaitTestCondition(timeout: timeout) { [weak self] in
            (self?.completedTeardownProbeCountForTesting ?? 0) >= count
        }
    }

    /// AM-7, internal, for tests: polls until the CURRENT
    /// `teardownPrompt` carries `.resolved` measurements, or `timeout`
    /// elapses; returns whether it did. The join for the ordinary case (a
    /// probe that lands). `false` when there is no prompt at all. Same
    /// ceiling reasoning as `awaitTeardownProbeCompletions(atLeast:
    /// timeout:)` - see that doc comment before touching the default.
    func awaitTeardownPromptResolution(timeout: TimeInterval = 5) async -> Bool {
        await awaitTestCondition(timeout: timeout) { [weak self] in
            if case .resolved = self?.teardownPrompt?.measurements { return true }
            return false
        }
    }

    /// AM-11 (P5.3 amendment 1), internal, for tests: joins the tracked
    /// probe `Task` behind the CURRENT `teardownPrompt`, if one is still
    /// tracked - the third ceiling-free join in this file, the same shape
    /// as `awaitTeardownsForTesting()` and
    /// `awaitBootstrapReconciliationForTesting()`. No wall clock anywhere:
    /// the wait costs exactly the probe's own duration.
    ///
    /// A nil entry is terminal by construction. The wrapping `Task` in
    /// `presentTeardownPrompt` clears `teardownProbeTasks[promptID]` only
    /// AFTER `resolveTeardownMeasurements` has returned, in the same
    /// main-actor turn as that function's write-back (there is no
    /// suspension between the `.resolved` assignment and the entry's
    /// removal), so an absent entry means the write-back has already run
    /// or been refused by its own SP-5 guard. The entry is also assigned
    /// synchronously, before the presenting turn ends, and the probe body
    /// (main-actor isolated) cannot start before that turn ends - so there
    /// is no window in which a started probe is untracked.
    ///
    /// The one exception is a probe cancelled through
    /// `cancelCurrentTeardownProbe`, whose entry leaves `teardownProbeTasks`
    /// (moved to `retiredTeardownProbeTasks` - T-5) while it still runs; a
    /// cancelled probe is observed through
    /// `completedTeardownProbeCountForTesting` (AM-7) or
    /// `awaitAllTeardownProbesForTesting()` (T-5), never through this.
    /// Today that exception cannot even reach this join, because all three
    /// callers of `cancelCurrentTeardownProbe` (`presentTeardownPrompt`,
    /// `dismissTeardownPrompt`, both branches of
    /// `terminateAllForApplicationQuit`) retire the cancelled prompt in the
    /// same synchronous turn, so the CURRENT prompt's probe is never the
    /// cancelled one - but the contract is stated in the amendment's
    /// weaker form so a fifth writer of `teardownPrompt` does not silently
    /// change what a return from here means.
    ///
    /// Returns `Void`, deliberately not a `Bool`: the caller's own
    /// `.resolved` check does the asserting, and both orderings (probe
    /// still tracked, probe already landed) converge on it (AM-R19). A
    /// `Bool` here would mean two different things in the two orderings.
    /// Safe to call with no prompt at all.
    /// **T-5 (2026-09-20 Flaky Suite Repair).** Joins every probe this
    /// workspace started that has not yet run its final act, TRACKED
    /// (`teardownProbeTasks`) OR RETIRED (`retiredTeardownProbeTasks`),
    /// with NO wall clock - which is what lets the two owner tests assert
    /// an EXACT completion count instead of `>= baseline + 2 within 5 s`.
    /// A snapshot of both maps' values is taken before the first `await`,
    /// so a probe's own final act removing entries from either map while
    /// this loop is suspended cannot invalidate an already-captured `Task`
    /// reference.
    ///
    /// Precondition: never call while a
    /// `ScriptedGitWorktreeService.onStatusPorcelain` gate is installed and
    /// unreleased - a probe parked at a gate would wedge this; use
    /// `awaitTeardownProbeCompletions(atLeast:timeout:)` when one is.
    func awaitAllTeardownProbesForTesting() async {
        let tasks = Array(teardownProbeTasks.values) + Array(retiredTeardownProbeTasks.values)
        for task in tasks {
            await task.value
        }
    }

    /// **SP-F6.** How many probes have been superseded or dismissed but
    /// have not yet run their final act; steady state 0 - `presentTeardownPrompt`'s
    /// `Task` clears its own entry from `retiredTeardownProbeTasks`
    /// unconditionally, as its final act, alongside `teardownProbeTasks`.
    var retiredTeardownProbeCountForTesting: Int { retiredTeardownProbeTasks.count }

    func awaitCurrentTeardownProbeForTesting() async {
        guard let id = teardownPrompt?.id, let task = teardownProbeTasks[id] else { return }
        await task.value
    }

    private func awaitTestCondition(timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// Review finding 2: awaits `bootstrap()`'s own reconciliation `Task`,
    /// so a test can assert on its outcome deterministically rather than
    /// racing a fire-and-forget background task. `nil` (bootstrap never
    /// called, or called on a different instance) is a no-op.
    func awaitBootstrapReconciliationForTesting() async {
        await bootstrapReconciliationTaskForTesting?.value
    }
}

/// Workstream Close slice C (Amendment 1 section 6): what
/// `PaneWorkspace.closeWorkstream(_:inWindow:stoppingActivePanes:)` did.
enum WorkstreamCloseOutcome: Equatable {
    /// Closed; `stoppedPaneCount` counts the panes that were signalled.
    case closed(stoppedPaneCount: Int)
    /// Nothing changed: at least one pane has a live child, named here in
    /// rail order, and the caller must confirm first.
    case needsConfirmation(activePaneNames: [String])
    /// Nothing changed: the window no longer hosts the workstream.
    case refusedNotHostedHere
}

/// Hermes Agent Support Amendment 2 (D8, step 11): what
/// `PaneWorkspace.deleteWorkstream(id:hermesDisconnectWarned:)` did.
enum WorkstreamDeleteOutcome: Equatable {
    /// The workstream and its panes were closed and deleted.
    case deleted
    /// Nothing changed: a running Hermes Agent pane is present and the
    /// confirmation the user saw did not warn about it, so the caller must
    /// ask again with the Hermes sentence.
    case needsHermesConfirmation
}
