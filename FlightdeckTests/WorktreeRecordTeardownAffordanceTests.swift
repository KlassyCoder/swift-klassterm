import Foundation
import Testing
@testable import Flightdeck

/// W17 from the P4a amendment's section D.8:
/// `resumeIsOfferedOnlyOnceGitRemoveHasSucceeded`. Section B, pure - over
/// `WorktreeRecord.teardownAffordance`, no `PaneWorkspace` involved at all.
///
/// Falsifying edit: map `.tearingDown` to `.resume` unconditionally
/// (dropping the `gitRemoved` check) - a `.tearingDown` row whose `git
/// worktree remove` step never actually completed would then offer
/// "Resume Teardown" (which runs WITHOUT `-f` and skips the branch delete)
/// instead of "Remove Worktree…" (the full, freshly-authorized path) - on
/// a worktree that still has everything left to lose, resume is the wrong,
/// far weaker affordance.
///
/// Fixture reachability: n/a - `teardownAffordance` is a pure function of
/// `(state, gitRemoved)`, and every case below is a `WorktreeRecord` value
/// directly, not a state reached through any production call sequence
/// (there is no I/O in this property at all).
@Suite("WorktreeRecord.teardownAffordance")
struct WorktreeRecordTeardownAffordanceTests {
    private func record(state: WorktreeState, gitRemoved: Bool = false) -> WorktreeRecord {
        WorktreeRecord(repoPath: "/tmp/repo", worktreePath: "/tmp/repo-worktrees/feature", branch: "feature", state: state, gitRemoved: gitRemoved)
    }

    @Test func tearingDownWithGitRemovedTrueOffersResume() {
        #expect(record(state: .tearingDown, gitRemoved: true).teardownAffordance == .resume)
    }

    @Test func tearingDownWithGitRemovedFalseOffersAuthorizedRemovalNotResume() {
        #expect(record(state: .tearingDown, gitRemoved: false).teardownAffordance == .authorizedRemoval)
    }

    @Test func activeOffersAuthorizedRemoval() {
        #expect(record(state: .active).teardownAffordance == .authorizedRemoval)
    }

    @Test func everyOtherStateOffersNone() {
        for state: WorktreeState in [.creating, .failedCreate, .removed, .unknown, .abandoned] {
            #expect(record(state: state).teardownAffordance == .none, "\(state) must offer no teardown affordance")
        }
    }
}
