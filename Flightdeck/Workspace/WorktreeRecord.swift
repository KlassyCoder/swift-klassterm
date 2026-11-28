import Foundation
import GRDB

/// A worktree row's lifecycle, mirrored 1:1 by `WorktreeTeardownCoordinator`'s
/// step ordering and `WorktreeReconciler`'s resume logic.
///
/// - `.creating`: row inserted BEFORE the `git worktree add` call (recovery
///   matrix row 10 - a row must exist before any directory can), no pane yet.
/// - `.active`: `git worktree add` succeeded; may or may not have an
///   attached `paneId` (row 11: a pane that failed to persist still leaves
///   the worktree `.active` with `paneId` NULL).
/// - `.failedCreate`: `git worktree add` failed or timed out; no directory,
///   no pane. Retryable from the Worktrees sheet.
/// - `.tearingDown`: teardown started; `gitRemoved` on `WorktreeRecord`
///   tracks whether `git worktree remove` itself has completed, so
///   `WorktreeReconciler` can resume without re-running it (row 25). P4a
///   scope: this is the only per-step flag - DerivedData and LaunchServices
///   cleanup are deferred to P4b, which adds their own flags back in a
///   later migration.
/// - `.removed`: teardown finished; `removedAt` set. Purged by
///   `WorktreeReconciler` after 30 days.
/// - `.unknown`: this app's own bookkeeping disagrees with what `git
///   worktree list --porcelain` reports (row 10, row 14) - never
///   auto-resolved by guessing, only by `WorktreeReconciler`'s explicit
///   `git worktree list` reconciliation or a user action in the Worktrees
///   sheet.
/// - `.abandoned`: the parent repo itself is unreachable (row 19) - a
///   terminal, manual-cleanup-only state naming the exact path to remove by
///   hand. Flightdeck never auto-deletes it (D5).
enum WorktreeState: String, Codable, Equatable, Sendable, DatabaseValueConvertible {
    case creating
    case active
    case failedCreate
    case tearingDown
    case removed
    case unknown
    case abandoned
}

/// One row in the `worktree` table - the teardown record for a worktree
/// Flightdeck created. Deliberately a SEPARATE table from `pane` (design
/// decision D1), not columns on it: this record must outlive the pane row,
/// since `PaneWorkspace.closePane(id:)` deletes the pane row SYNCHRONOUSLY
/// while teardown is async and can fail, retry, or be interrupted by a
/// quit. `paneId REFERENCES pane(id) ON DELETE SET NULL` mirrors
/// `pane.projectId`'s own `ON DELETE SET NULL` for the identical reason: a
/// pane going away must never cascade-delete the worktree's own teardown
/// bookkeeping (row 36: "row exists for a pane that no longer exists |
/// `paneId` NULL; actionable only from the Worktrees sheet; never
/// auto-removed").
///
/// **`branch` is NOT a reversal of Rule 4's "no branch column on `pane`."**
/// That rule forbids a branch column ON `pane` because workstream
/// MEMBERSHIP must never be re-keyed by a branch change under a live pane.
/// `branch` here records an IMMUTABLE creation act on a DIFFERENT table -
/// which branch `git worktree add -b <branch>` created THIS worktree with -
/// and is never read for grouping, ordering, keying, or live display.
/// `PaneSession.observedBranch` remains the only LIVE branch value shown in
/// the rail; `PaneIdentity.branch` stays `nil` throughout this slice, per
/// design note 5.3 and Rule 4's own paragraph.
///
/// `nonisolated`: pure data, decoded by GRDB off whatever isolation domain a
/// read happens to run on - see `WorkstreamRecord.swift`'s identical note.
nonisolated struct WorktreeRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "worktree"

    let id: WorktreeID
    /// `nil` until `WorktreeRegistry.attach(worktreeID:paneID:)` runs (after
    /// `openPane` succeeds), and set back to `nil` by `ON DELETE SET NULL`
    /// whenever the pane row is deleted - never touched directly by
    /// anything else.
    var paneId: PaneID?
    /// The MAIN repository's canonical toplevel - even when the source
    /// folder the worktree was created FROM was itself a worktree (recovery
    /// matrix row 2: resolved via `git rev-parse --git-common-dir`, never
    /// the immediate source path).
    var repoPath: String
    var worktreePath: String
    /// The branch `git worktree add -b <branch>` created this worktree
    /// with - an immutable record of the creation act, per D2 above.
    var branch: String
    var state: WorktreeState
    var gitRemoved: Bool
    var teardownError: String?
    var createdAt: Date
    var lastAttemptAt: Date?
    var removedAt: Date?
    /// P4b-1's three disk-cleanup columns (`v3_worktree_disk_cleanup`),
    /// nullable with no `DEFAULT` and no backfill - `nil` means "no disk
    /// cleanup step was ever applicable to this row" (every row written
    /// before this migration ran, or a row whose teardown never reached
    /// the disk step at all), never conflated with `false` ("attempted,
    /// incomplete"). **A record only, never a work queue**: nothing in
    /// `Flightdeck/Worktree/` reads any of these three properties to
    /// decide whether to run the disk cleanup step - see
    /// `WorktreeTeardownCoordinator.runSteps`'s own comment and
    /// `DiskCleanupFlagsAreNotAWorkQueueTests`, which enforces this by a
    /// source scan.
    var derivedDataRemoved: Bool?
    var launchServicesUnregistered: Bool?
    var derivedDataMatchCount: Int?

    init(
        id: WorktreeID = WorktreeID(),
        paneId: PaneID? = nil,
        repoPath: String,
        worktreePath: String,
        branch: String,
        state: WorktreeState = .creating,
        gitRemoved: Bool = false,
        teardownError: String? = nil,
        createdAt: Date = Date(),
        lastAttemptAt: Date? = nil,
        removedAt: Date? = nil,
        derivedDataRemoved: Bool? = nil,
        launchServicesUnregistered: Bool? = nil,
        derivedDataMatchCount: Int? = nil
    ) {
        self.id = id
        self.paneId = paneId
        self.repoPath = repoPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.state = state
        self.gitRemoved = gitRemoved
        self.teardownError = teardownError
        self.createdAt = createdAt
        self.lastAttemptAt = lastAttemptAt
        self.removedAt = removedAt
        self.derivedDataRemoved = derivedDataRemoved
        self.launchServicesUnregistered = launchServicesUnregistered
        self.derivedDataMatchCount = derivedDataMatchCount
    }

    /// R3: `paneId` is `PaneID?` (its own `DatabaseValueConvertible`
    /// conformance already protects it), but `id` here is `WorktreeID`, not
    /// a raw `UUID`, so THIS strategy override does not even apply to
    /// either of this type's id-shaped columns today - present anyway, in
    /// case a future column adds a raw `UUID` property, so that column does
    /// not silently regress to a `.deferredToUUID` BLOB while every other
    /// id in this schema is TEXT. Same defensive posture as
    /// `WorkstreamRecord`'s identical override.
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    /// P4a amendment section B: what the Worktrees sheet offers for this
    /// row, replacing the single "Retry Teardown" button that used to span
    /// two row states meaning different things.
    enum TeardownAffordance: Equatable {
        /// `.tearingDown` with `git worktree remove` already succeeded
        /// (`gitRemoved == true`) - nothing has been lost yet beyond that
        /// one completed step, so resuming (no `-f`, no fresh
        /// confirmation) is safe and non-destructive.
        ///
        /// **The P4b-1 resume rule, stated once here and mirrored verbatim
        /// in `WorktreeTeardownCoordinator.resume(...)`'s own doc comment
        /// and in CLAUDE.md:** a resumed teardown may complete any step
        /// whose subject is derived, regenerable state belonging to an
        /// already-destroyed worktree. It may never take an action whose
        /// subject is unique user work. So `-f` and the branch delete stay
        /// excluded, exactly as P4a had them, and the DerivedData and
        /// LaunchServices steps are included. The set a resume deletes is
        /// re-derived rather than frozen, and it cannot grow beyond what
        /// the original confirmation named, because nothing creates a
        /// DerivedData folder for a worktree that no longer exists. That is
        /// a recorded argument with a named assumption, not an enforced
        /// invariant.
        case resume
        /// `.active`, or `.tearingDown` with `gitRemoved == false` - a
        /// `.tearingDown` row that has lost nothing yet is a FIRST attempt
        /// needing authorization, not a resume.
        case authorizedRemoval
        /// `.creating`, `.failedCreate`, `.removed`, `.unknown`,
        /// `.abandoned` - none of these are mid-teardown.
        case none
    }

    /// Exhaustive, NO `default:` - matching `PaneRowView.badge(for:)`'s own
    /// precedent: a future `WorktreeState` case fails to compile here
    /// rather than silently falling into the wrong affordance.
    var teardownAffordance: TeardownAffordance {
        switch state {
        case .tearingDown:
            return gitRemoved ? .resume : .authorizedRemoval
        case .active:
            return .authorizedRemoval
        case .creating, .failedCreate, .removed, .unknown, .abandoned:
            return .none
        }
    }
}
