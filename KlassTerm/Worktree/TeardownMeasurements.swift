import Foundation

/// The slow half of a worktree teardown prompt - the fresh `git status
/// --porcelain` change count and the frozen DerivedData match set - as a
/// value that is `.pending` the instant the sheet appears and `.resolved`
/// once the probe `PaneWorkspace.presentTeardownPrompt` starts has landed.
///
/// **SP-1: no accessor returning a NON-optional `DerivedDataMatchSet` may
/// ever be added here.** A `WorktreeTeardownCoordinator.TeardownAuthorization`
/// takes a non-optional `derivedData:`, so the only way to construct one is
/// to have pattern-matched `.resolved` first - that is what makes "no
/// authorization while `.pending`" (SP-2) a property of the types rather
/// than of a runtime check. An OPTIONAL accessor is permitted.
nonisolated enum TeardownMeasurements: Equatable, Sendable {
    case pending
    /// `uncommittedChangeCountWasMeasured == false` means the git read could
    /// not complete (no git path, timed out, failed) - `uncommittedChangeCount`
    /// is then `0` as a PLACEHOLDER ONLY, never a measured fact (P4a review
    /// finding 9), and the destructive action must `allowsForce`.
    case resolved(
        uncommittedChangeCount: Int,
        uncommittedChangeCountWasMeasured: Bool,
        derivedData: DerivedDataSweeper.DerivedDataMatchSet
    )
}
