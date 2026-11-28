import Foundation
import Testing
@testable import Flightdeck

/// Opus review finding F1: `WorktreesSheet.diskCleanupLine(for:)` used to
/// claim "removed 0 DerivedData folder(s)" for a worktree whose project
/// was never opened in Xcode - the dialog itself never says "0 folders"
/// (`WorktreeTeardownConfirmation.derivedDataLine(for:)` returns `nil` for
/// genuinely zero matches), so the sheet must say the same nothing for the
/// same row. Worse, an unreadable root at execution time used to produce
/// the identical false claim of work done - closed at the source by F2
/// (`WorktreeTeardownCoordinator.runSteps` now records `derivedDataRemoved
/// == false` for an unreadable execution-time root, never `true`).
///
/// `diskCleanupLine(for:)` had NO test before this file - `static` and
/// non-`private`, same testability shape as `WorktreeTeardownConfirmation
/// .message(for:)`.
@Suite("WorktreesSheet disk cleanup line")
struct WorktreesSheetDiskCleanupLineTests {
    private func record(derivedDataRemoved: Bool?, matchCount: Int?) -> WorktreeRecord {
        WorktreeRecord(
            repoPath: "/tmp/repo",
            worktreePath: "/tmp/repo-worktrees/feature",
            branch: "feature",
            state: .removed,
            derivedDataRemoved: derivedDataRemoved,
            derivedDataMatchCount: matchCount
        )
    }

    /// The nullable-record contract: no disk step was ever applicable to
    /// this row (a P4a-era row, or one whose teardown never reached the
    /// disk step) - renders nothing, same as every other `nil` case here.
    @Test func nilDerivedDataRemovedRendersNothing() {
        #expect(WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: nil, matchCount: nil)) == nil)
    }

    /// **F1's own falsifying edit: drop the `guard count > 0 else { return
    /// nil }` line.** Without it, this reddens with "removed 0 DerivedData
    /// folder(s)" - a false claim of work done for a worktree that
    /// genuinely never had any DerivedData to clean up.
    @Test func trueWithZeroCountRendersNothingNeverZeroFolders() {
        let line = WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: true, matchCount: 0))
        #expect(line == nil, "a worktree with genuinely zero DerivedData matches must render NOTHING, never \"removed 0 DerivedData folder(s)\"")
    }

    /// `derivedDataMatchCount == nil` alongside `derivedDataRemoved ==
    /// true` should not happen in practice (`updateDiskCleanupFlags`
    /// always writes all three together), but the `?? 0` fallback must
    /// still resolve to "render nothing," not "render zero," for the
    /// identical reason as the explicit-zero case above.
    @Test func trueWithNilCountRendersNothing() {
        let line = WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: true, matchCount: nil))
        #expect(line == nil)
    }

    @Test func trueWithAPositiveCountNamesItPastTenseSingular() {
        let line = WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: true, matchCount: 1))
        #expect(line == "removed 1 DerivedData folder")
    }

    @Test func trueWithAPositiveCountNamesItPastTensePlural() {
        let line = WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: true, matchCount: 3))
        #expect(line == "removed 3 DerivedData folders")
    }

    /// `false`: cleanup did not finish (row 30's failed removal, or F2's
    /// row 62 unreadable-root-at-execution case) - the row's own
    /// `teardownError` alongside this line already names why, so this line
    /// itself stays a short, stable phrase regardless of the reason.
    @Test func falseNamesCleanupIncompleteRegardlessOfCount() {
        let line = WorktreesSheet.diskCleanupLine(for: record(derivedDataRemoved: false, matchCount: 0))
        #expect(line == "DerivedData cleanup incomplete")
    }
}
