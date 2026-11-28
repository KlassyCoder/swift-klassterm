import Foundation
import os

/// Per-subsystem structured loggers.
///
/// Flightdeck uses plain os.Logger channels. It has no log-tail view to feed.
///
/// `nonisolated enum`, load-bearing rather than style: this app sets
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which would otherwise pull a
/// plain enum onto the main actor and break callers that log from
/// off-main code (the PTY read loop, background spawn checks).
nonisolated enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "com.klassconcepts.Flightdeck"

    static let app = os.Logger(subsystem: subsystem, category: "app")
    static let pty = os.Logger(subsystem: subsystem, category: "pty")
    static let session = os.Logger(subsystem: subsystem, category: "session")
    static let ui = os.Logger(subsystem: subsystem, category: "ui")
    /// The project registry's load/save/quarantine/rescan path.
    static let registry = os.Logger(subsystem: subsystem, category: "registry")
    /// `GitExecutableLocator` / `GitBranchProbe` / the ported `ProcessRunner`
    /// (its sibling channel was `Log.process`; renamed per the P1 plan's
    /// 5.6, since this app's only `ProcessRunner` caller is git probing).
    static let git = os.Logger(subsystem: subsystem, category: "git")
    /// `MainQueueLatencyProbe`, gated behind its own defaults key - see that
    /// file's header comment.
    static let perf = os.Logger(subsystem: subsystem, category: "perf")
    /// P2: `FlightdeckDatabase`/`FlightdeckSchema`'s open/migrate/quarantine
    /// path and the legacy-JSON-import migration.
    static let store = os.Logger(subsystem: subsystem, category: "store")
    /// P3: the hook listener, request parser, config writer, and
    /// `AttentionCenter`/`PaneAttentionSignal` routing/state-machine path.
    static let attention = os.Logger(subsystem: subsystem, category: "attention")
    /// P4a: the worktree lifecycle - `WorktreePlan`/`GitWorktreeService`
    /// (creation), `WorktreeTeardownCoordinator` (teardown), and
    /// `WorktreeReconciler` (launch-time resume). DerivedData sweeping,
    /// LaunchServices unregistration, and argv-keyed sub-session reaping
    /// (`OrphanSessionReaper`/`ProcessTable`) are deferred to P4b - see the
    /// P4a amendment.
    static let worktree = os.Logger(subsystem: subsystem, category: "worktree")
}
