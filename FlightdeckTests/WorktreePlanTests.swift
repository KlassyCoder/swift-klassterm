import Foundation
import Testing
@testable import Flightdeck

/// `WorktreePlan` - pure argv construction and the four refusals it can
/// decide without any `git`/`FileManager` I/O of its own (rows 3, 5, 6, 7).
/// Rows 1 and 4 are checked one layer up by the caller and are not this
/// type's job to test here.
@Suite("WorktreePlan")
struct WorktreePlanTests {
    /// `targetIsInsideSourceRepo`/`resolvedTargetPath` are computed here the
    /// same way `createWorktreePane` computes them in production (P4a
    /// amendment section C.4: `validate` itself is pure and reads these as
    /// pre-collected facts) - via `try?` against the REAL filesystem.
    /// **Test-only fallback**: when `repoPath` is a fake, never-created
    /// directory (the default, and every row-3/row-5 test below that does
    /// not care about containment at all), `isContainedForRefusal` throws
    /// (the ancestor cannot canonicalize) - this helper falls back to
    /// `false` rather than propagating `nil` (which `validate` would read
    /// as `.targetPathUnresolvable`), since in PRODUCTION `repoPath` is
    /// always already `canonical`-validated (row 1) before `validate` ever
    /// runs, and a test not exercising row 6 should not have to build a
    /// real repo directory just to reach row 3 or row 5.
    private func makeRequest(
        repoPath: String = "/tmp/flightdeck-worktree-plan-tests/repo",
        branch: String = "feature",
        baseRef: String = "main",
        targetPath: String,
        existingBranches: Set<String> = [],
        targetPathExists: Bool = false,
        targetPathIsEmptyDirectory: Bool = false
    ) -> WorktreePlan.CreationRequest {
        let targetIsInsideSourceRepo = (try? CanonicalPathGuard.isContainedForRefusal(ancestor: repoPath, candidate: targetPath)) ?? false
        let resolvedTargetPath = try? CanonicalPathGuard.resolveForCreation(targetPath).canonicalPath
        return WorktreePlan.CreationRequest(
            repoPath: repoPath,
            branch: branch,
            baseRef: baseRef,
            targetPath: targetPath,
            existingBranches: existingBranches,
            targetPathExists: targetPathExists,
            targetPathIsEmptyDirectory: targetPathIsEmptyDirectory,
            targetIsInsideSourceRepo: targetIsInsideSourceRepo,
            resolvedTargetPath: resolvedTargetPath
        )
    }

    // MARK: - Row 3: branch already exists

    /// Falsifying edit: delete the `existingBranches.contains(branch)` check
    /// from `validate(_:homeDirectory:)` - a duplicate branch name would then
    /// fall through to `git worktree add -b`, which fails at the git layer
    /// with a much less specific error and no chance for "Use existing
    /// branch" to be offered as a distinct action.
    @Test func validateRefusesABranchThatAlreadyExists() {
        let request = makeRequest(branch: "existing", targetPath: "/tmp/flightdeck-worktree-plan-tests/new", existingBranches: ["existing", "other"])

        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .branchAlreadyExists(branch: "existing"))
    }

    // MARK: - Row 5: target path exists and is non-empty

    @Test func validateRefusesANonEmptyExistingTargetPath() {
        let request = makeRequest(targetPath: "/tmp/flightdeck-worktree-plan-tests/occupied", targetPathExists: true, targetPathIsEmptyDirectory: false)

        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .targetPathExistsAndNonEmpty(targetPath: "/tmp/flightdeck-worktree-plan-tests/occupied"))
    }

    /// An EMPTY existing directory is explicitly not a row 5 refusal -
    /// `git worktree add` can target one.
    @Test func validateAllowsAnExistingButEmptyTargetDirectory() {
        let request = makeRequest(targetPath: "/tmp/flightdeck-worktree-plan-tests/empty-dir", targetPathExists: true, targetPathIsEmptyDirectory: true)

        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == nil)
    }

    /// The refusal's rendered message must not teach `--force` - the plan's
    /// explicit requirement for row 5's wording.
    @Test func targetPathExistsAndNonEmptyDescriptionDoesNotMentionForce() {
        let refusal = WorktreePlan.PlanRefusal.targetPathExistsAndNonEmpty(targetPath: "/some/path")
        #expect(!refusal.description.lowercased().contains("force"))
        #expect(!refusal.description.contains("-f"))
    }

    // MARK: - Row 6: target inside the source repo's own working tree

    /// **Kept passing on purpose (P4a amendment section C.5): the fix
    /// widens the refusal to the not-yet-created case (see
    /// `WorktreePlanContainmentRefusalTests.targetInsideTheRepoIsRefusedWhenTheTargetDoesNotExistYet`
    /// and `PaneWorkspaceWorktreeWiringTests.aCreationRefusalRunsNoGitCommandAndLeavesNoRow`,
    /// W2); it must not regress the already-created one this test covers.**
    @Test func validateRefusesATargetPathInsideTheSourceRepo() throws {
        let root = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-plan-tests-\(UUID().uuidString)", isDirectory: true)
        let repoPath = root.appendingPathComponent("repo", isDirectory: true)
        let nestedTarget = repoPath.appendingPathComponent("nested-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPath, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedTarget, withIntermediateDirectories: true)

        let request = makeRequest(repoPath: repoPath.path, targetPath: nestedTarget.path)
        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .targetPathInsideSourceRepo(targetPath: nestedTarget.path))
    }

    /// A sibling directory (NOT inside the repo) must not be refused by row
    /// 6 - proves the check is genuine containment, not a coarse "shares a
    /// path prefix" heuristic. Both `repoPath` and `siblingTarget` are REAL,
    /// already-existing directories (unlike the "nothing refuses" smoke test
    /// below) so a canonicalization failure cannot be the reason this
    /// returns `false` - only the real component-wise comparison can be.
    @Test func validateAllowsATargetPathBesideTheSourceRepo() throws {
        let root = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-plan-tests-\(UUID().uuidString)", isDirectory: true)
        let repoPath = root.appendingPathComponent("repo", isDirectory: true)
        let siblingTarget = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPath, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingTarget, withIntermediateDirectories: true)

        let request = makeRequest(repoPath: repoPath.path, targetPath: siblingTarget.path)
        let refusal = WorktreePlan.validate(request, homeDirectory: root.path)

        #expect(refusal == nil)
    }

    /// **New (P4a amendment C.4).** Containment could not be decided at all
    /// (the ancestor - here, a fake, never-created `repoPath` - cannot
    /// canonicalize) must refuse, never silently pass as "not contained."
    /// Falsifying edit: map `targetIsInsideSourceRepo == nil` to `continue`
    /// (treat undecidable as safe) instead of `.targetPathUnresolvable`.
    @Test func validateRefusesWhenContainmentCannotBeDecided() {
        let request = WorktreePlan.CreationRequest(
            repoPath: "/tmp/flightdeck-worktree-plan-tests-nonexistent-repo-\(UUID().uuidString)",
            branch: "feature",
            baseRef: "main",
            targetPath: "/tmp/flightdeck-worktree-plan-tests-nonexistent-target-\(UUID().uuidString)",
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: nil,
            resolvedTargetPath: "/tmp/flightdeck-worktree-plan-tests-nonexistent-target-doesnt-matter"
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .targetPathUnresolvable(targetPath: request.targetPath))
    }

    // MARK: - Row 7: path guard refuses the target's RESOLVED path

    /// **Corrected (P4a amendment section C.4).** The old version of this
    /// test asserted the OLD, buggy parent-based behaviour: a target placed
    /// DIRECTLY under home (parent == home, a forbidden literal) was
    /// refused even though the target itself is a perfectly ordinary
    /// location. The amendment names this a false refusal to fix, not a
    /// property to preserve - the check now runs on the RESOLVED TARGET,
    /// not its parent, so a target directly under home is ALLOWED.
    @Test func validateAllowsATargetDirectlyUnderHomeNowThatOnlyTheResolvedTargetItselfIsChecked() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let targetPath = home + "/flightdeck-worktree-plan-tests-new-worktree-\(UUID().uuidString)"
        let request = makeRequest(repoPath: "/tmp/flightdeck-worktree-plan-tests-some-other-repo", targetPath: targetPath)

        let refusal = WorktreePlan.validate(request, homeDirectory: home)

        #expect(refusal == nil)
    }

    /// A target whose RESOLVED path is itself forbidden (here: fewer than 3
    /// path components) is still refused - row 7 is not simply disabled by
    /// the C.4 change, only re-targeted onto the resolved path. Uses a
    /// shallow, home-independent path so this does not depend on the real
    /// machine's home directory layout.
    @Test func validateRefusesATargetWhoseResolvedPathHasFewerThanThreeComponents() throws {
        let root = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-plan-tests-\(UUID().uuidString)", isDirectory: true)
        let repoPath = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPath, withIntermediateDirectories: true)
        let targetPath = "/flightdeck-worktree-plan-tests-shallow-target-\(UUID().uuidString)"

        let request = makeRequest(repoPath: repoPath.path, targetPath: targetPath)
        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .pathGuardRefused(targetPath: targetPath))
    }

    /// **New (P4a amendment C.4).** The target could not be RESOLVED at all
    /// (`resolvedTargetPath == nil`) is itself the refusal, never silently
    /// treated as "nothing to check."
    @Test func validateRefusesWhenTheTargetCannotBeResolvedAtAll() {
        let request = WorktreePlan.CreationRequest(
            repoPath: "/tmp/flightdeck-worktree-plan-tests-some-other-repo-\(UUID().uuidString)",
            branch: "feature",
            baseRef: "main",
            targetPath: "/some/target",
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: false,
            resolvedTargetPath: nil
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: "/Users/tester")

        #expect(refusal == .pathGuardRefused(targetPath: "/some/target"))
    }

    @Test func pathGuardRefusedDescriptionNamesAPermissibleLocationNotAMalformedString() {
        let refusal = WorktreePlan.PlanRefusal.pathGuardRefused(targetPath: "/some/path")
        #expect(refusal.description.contains("permissible"))
    }

    /// Rows checked in order do not shadow each other trivially: a request
    /// satisfying none of rows 3/5/6/7 validates clean.
    @Test func validateReturnsNilWhenNothingRefuses() throws {
        let root = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-plan-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repoPath = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPath, withIntermediateDirectories: true)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path

        let request = makeRequest(repoPath: repoPath.path, branch: "feature", targetPath: targetPath, existingBranches: ["main"])
        let refusal = WorktreePlan.validate(request, homeDirectory: root.path)

        #expect(refusal == nil)
    }

    // MARK: - Argv builders

    @Test func addArgumentsNewBranchIncludesDashBBranchTargetAndBaseRef() {
        let arguments = WorktreePlan.addArguments(newBranch: "feature", targetPath: "/repo-worktrees/feature", baseRef: "main")
        #expect(arguments == ["worktree", "add", "-b", "feature", "/repo-worktrees/feature", "main"])
    }

    // `addArguments(existingBranch:)` and `GitWorktreeService.add(...
    // existingBranch:)` were deleted (P4a review finding 12): no call site
    // anywhere in the app wired up a "use existing branch" action. See
    // `WorktreePlan.swift`'s comment at the old call site for the reasoning.

    @Test func removeArgumentsOnlyIncludesDashFWhenForceIsTrue() {
        #expect(WorktreePlan.removeArguments(targetPath: "/path", force: false) == ["worktree", "remove", "/path"])
        #expect(WorktreePlan.removeArguments(targetPath: "/path", force: true) == ["worktree", "remove", "-f", "/path"])
    }

    /// Row 16's enforcement point at the argv level: `git branch -d` only.
    /// Falsifying edit: change `"-d"` to `"-D"` in `branchDeleteArguments` -
    /// this test would go red, and production would start force-deleting
    /// unmerged branches.
    @Test func branchDeleteArgumentsNeverUsesForceDelete() {
        let arguments = WorktreePlan.branchDeleteArguments(branch: "feature")
        #expect(arguments == ["branch", "-d", "feature"])
        #expect(!arguments.contains("-D"))
    }

    // MARK: - defaultTargetPath

    @Test func defaultTargetPathIsSiblingOfRepoNamedWorktreesSubdirectory() {
        let path = WorktreePlan.defaultTargetPath(repoPath: "/Users/tester/code/flightdeck", branch: "my-feature")
        #expect(path == "/Users/tester/code/flightdeck-worktrees/my-feature")
    }

    /// A branch name containing `/` must be flattened, never interpreted as
    /// nested directories the user did not ask for.
    @Test func defaultTargetPathFlattensSlashesInTheBranchName() {
        let path = WorktreePlan.defaultTargetPath(repoPath: "/Users/tester/code/flightdeck", branch: "feature/nested-thing")
        #expect(path == "/Users/tester/code/flightdeck-worktrees/feature-nested-thing")
        #expect(!path.contains("feature/nested-thing"))
    }
}
