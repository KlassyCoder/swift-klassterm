import Foundation
import Testing
@testable import Flightdeck

/// Section C.5's replacement `WorktreePlanTests` cases, landed at round 3.
///
/// **The defect these replace.** `WorktreePlanTests.swift`'s
/// `validateRefusesATargetPathInsideTheSourceRepo` PRE-CREATES the target
/// directory before calling `validate`, with a comment explaining that the
/// old `CanonicalPathGuard.contains`-based check needed it to exist. That
/// was accurate, and green - and a state `createWorktreePane` never
/// actually presents, because creation validates BEFORE `git worktree add`
/// ever runs, so the target categorically does not exist yet at validation
/// time. `PaneWorkspaceWorktreeWiringTests.aCreationRefusalRunsNoGitCommandAndLeavesNoRow`
/// (W2) drives the SAME refusal through the real `createWorktreePane` path
/// with the target NOT pre-created; this file covers the identical property
/// at the pure-function level.
@Suite("WorktreePlan containment-as-refusal")
struct WorktreePlanContainmentRefusalTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-containment-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Row 6, target not yet created

    /// Falsify: restore `contains(request.repoPath, request.targetPath)` as
    /// `validate`'s row-6 check (the pre-amendment code) - `contains` fails
    /// closed on the candidate not existing, so this refusal is silently
    /// lost for every target that has not been created yet, which is every
    /// target `createWorktreePane` ever validates.
    @Test func targetInsideTheRepoIsRefusedWhenTheTargetDoesNotExistYet() throws {
        let root = makeTempRoot()
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let targetPath = repoDir.appendingPathComponent("wt/feature", isDirectory: true).path
        #expect(!FileManager.default.fileExists(atPath: targetPath)) // setup: genuinely not created yet

        let isInside = try CanonicalPathGuard.isContainedForRefusal(ancestor: repoDir.path, candidate: targetPath)
        let request = WorktreePlan.CreationRequest(
            repoPath: try CanonicalPathGuard.canonical(repoDir.path),
            branch: "feature",
            baseRef: "main",
            targetPath: targetPath,
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: isInside
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: root.path)

        #expect(refusal == .targetPathInsideSourceRepo(targetPath: targetPath))
    }

    // MARK: - A symlinked parent pointing back into the repo

    /// `contains`'s old row-6 predicate could never reach this at all: it
    /// canonicalizes `request.targetPath` directly, and a symlinked PARENT
    /// resolves correctly through `realpath` either way - what actually
    /// needs `resolveForCreation` here is that the target itself does not
    /// exist, only its parent (the symlink) does.
    @Test func aTargetUnderASymlinkedParentPointingIntoTheRepoIsRefused() throws {
        let root = makeTempRoot()
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        let insideDir = repoDir.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: insideDir, withIntermediateDirectories: true)
        let symlinkParent = root.appendingPathComponent("wt-parent")
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: insideDir)
        let targetPath = symlinkParent.appendingPathComponent("feature").path

        let isInside = try CanonicalPathGuard.isContainedForRefusal(ancestor: repoDir.path, candidate: targetPath)
        let request = WorktreePlan.CreationRequest(
            repoPath: try CanonicalPathGuard.canonical(repoDir.path),
            branch: "feature",
            baseRef: "main",
            targetPath: targetPath,
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: isInside
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: root.path)

        #expect(refusal == .targetPathInsideSourceRepo(targetPath: targetPath))
    }

    // MARK: - A dangling symlink AT the target itself

    /// Step C.2.5: `realpath` calls a dangling symlink at the leaf ENOENT
    /// (indistinguishable from "nothing here yet"), but `mkdir`/`git
    /// worktree add` do not - they would follow it and write through to
    /// wherever it dangles. `resolveForCreation` must refuse this rather
    /// than silently treat it as a fresh path.
    @Test func aDanglingSymlinkAtTheTargetIsRefusedRatherThanTreatedAsAFreshPath() throws {
        let root = makeTempRoot()
        let symlinkTarget = root.appendingPathComponent("wt-symlink")
        try FileManager.default.createSymbolicLink(at: symlinkTarget, withDestinationURL: root.appendingPathComponent("does-not-exist"))

        #expect(throws: CanonicalPathGuard.ResolutionError.danglingSymlinkAtTarget(symlinkTarget.path)) {
            _ = try CanonicalPathGuard.resolveForCreation(symlinkTarget.path)
        }
    }

    // MARK: - Row 7, parent does not exist yet

    /// Falsify: restore the `try? canonical(parentPath)` form in
    /// `validate`'s row-7 check - a nonexistent parent (the ordinary case:
    /// `<repo>-worktrees/` does not exist before the FIRST worktree is
    /// created under it) makes that `try?` throw, and the forbidden-target
    /// check silently never runs at all for exactly the common case.
    ///
    /// **Corrected from the round-2 staged version**, which asserted
    /// `isForbiddenTarget` returns `true` for a target two levels under
    /// home with a missing intermediate directory - that does not follow
    /// from `isForbiddenTarget`'s actual literal-match/component-count
    /// rules (a 5-component path nested under home is neither a named
    /// literal nor shallower than 3 components), and was never actually
    /// compiled or run before being staged. What this test can genuinely
    /// prove instead: `resolveForCreation` resolves successfully (does not
    /// throw) even when an intermediate directory is missing - unlike the
    /// OLD `try? canonical(parentPath)`, which would throw and silently
    /// skip the whole check for exactly this, the ordinary, case - and the
    /// forbidden-target check runs to a definite (here: not-forbidden)
    /// answer rather than never running at all.
    @Test func aTargetWhoseParentDoesNotExistYetStillGetsTheForbiddenLocationCheck() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        // Neither the intermediate directory nor the leaf exists yet - the
        // ordinary "first worktree created under a not-yet-existing
        // `<repo>-worktrees/`" shape, just anchored under home instead.
        let targetPath = home + "/flightdeck-test-worktrees-\(UUID().uuidString)/feature"

        let resolution = try CanonicalPathGuard.resolveForCreation(targetPath)

        #expect(resolution.existingAncestor == home)
        #expect(resolution.missingComponents.count == 2)
        #expect(CanonicalPathGuard.isForbiddenTarget(resolution.canonicalPath, homeDirectory: home) == false, "a target two levels under home, not itself a named forbidden literal, must not be refused")
    }

    /// **Opus review finding F6.** The test above
    /// (`aTargetWhoseParentDoesNotExistYetStillGetsTheForbiddenLocationCheck`)
    /// names "restore the `try? canonical(parentPath)` form in `validate`"
    /// as its falsifying edit, but never actually CALLS `validate` - it
    /// only drives `resolveForCreation`/`isForbiddenTarget` directly, so
    /// that edit cannot redden it. This test drives the real pipeline
    /// (`isContainedForRefusal` + `resolveForCreation` +
    /// `WorktreePlan.CreationRequest` + `validate`), matching
    /// `createWorktreePane`'s own call shape, with a target whose PARENT
    /// does not exist yet - the amendment's primary motivating case,
    /// `<repo>-worktrees/` on a repo's very first worktree, previously
    /// covered by nothing at the `validate` level.
    ///
    /// **Review finding 4: the falsifying edit named below does NOT
    /// actually redden this test, and that claim is corrected here rather
    /// than repeated.** "Change row 7 of `validate` to compute `try?
    /// CanonicalPathGuard.canonical(parentPath)` itself" is the FAIL-OPEN
    /// form of the pre-amendment code: when the parent does not exist,
    /// that `try?` throws/`nil`s, and the OLD `guard ... else { <fall
    /// through, no refusal> }` silently SKIPPED the forbidden-target check
    /// entirely rather than refusing - `validate` still returns `nil`
    /// (accept) for exactly this input either way, since this test's
    /// target is not itself forbidden. A test asserting `refusal == nil`
    /// cannot distinguish "the check ran and correctly found nothing
    /// forbidden" from "the check was silently skipped" - both produce the
    /// same `nil`. See `aTargetUnderAMissingParentThatResolvesToAForbiddenLocationIsStillRefused`
    /// immediately below for the refusal-direction companion that CAN tell
    /// the two apart, which is the property this file actually needs.
    @Test func validateAcceptsATargetWhoseParentDoesNotExistYet() throws {
        let root = makeTempRoot()
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        // Sibling of `repoDir`, not created - the ordinary
        // `<repo>-worktrees/` shape on a repo's first-ever worktree.
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("repo-worktrees", isDirectory: true).path), "setup: the parent must genuinely not exist yet")

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let isInside = try CanonicalPathGuard.isContainedForRefusal(ancestor: canonicalRepoPath, candidate: targetPath)
        let resolvedTargetPath = try CanonicalPathGuard.resolveForCreation(targetPath).canonicalPath

        let request = WorktreePlan.CreationRequest(
            repoPath: canonicalRepoPath,
            branch: "feature",
            baseRef: "main",
            targetPath: targetPath,
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: isInside,
            resolvedTargetPath: resolvedTargetPath
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: root.path)

        #expect(refusal == nil, "a sibling <repo>-worktrees/ target must be accepted even though its parent does not exist yet")
    }

    /// The refusal-direction companion review finding 4 asks for. A target
    /// whose PARENT does not exist yet (same precondition as the test
    /// above) but whose RESOLVED path is itself genuinely forbidden - here
    /// via `isForbiddenTarget`'s LITERAL-match rule (the target is made to
    /// resolve to the exact `homeDirectory` value passed in), not the
    /// `pathComponents.count < 3` rule: a path shallow enough to trip that
    /// rule (at most one real segment below `/`) always has `/` itself as
    /// its parent, which trivially always exists - so that rule alone can
    /// never co-occur with "the parent does not exist yet." "The check ran
    /// and refused" versus "the check was silently skipped and accepted"
    /// is now directly observable, unlike the accept-direction test above.
    ///
    /// The fabricated home is built from `canonicalRoot`, not raw
    /// `root.path`, specifically so `resolveForCreation`'s realpath'd
    /// existing-ancestor prefix (`canonicalRoot`) plus its literal missing
    /// tail reconstructs BYTE-FOR-BYTE the same string `isForbiddenTarget`
    /// is asked to match against - `root.path` itself may not be canonical
    /// (`FileManager.default.temporaryDirectory` commonly resolves through
    /// a symlink, `/var` -> `/private/var`), and a mismatch there would
    /// make the literal-match setup silently fail rather than test what
    /// this test claims to.
    ///
    /// Falsify: restore `try? CanonicalPathGuard.canonical(parentPath)` (or
    /// any form that treats a missing parent as "nothing to check") as row
    /// 7's resolution - this target's parent genuinely does not exist, so
    /// that form throws/`nil`s and the forbidden-target check is skipped
    /// entirely, turning this refusal into a false accept. Unlike the test
    /// above, THIS one goes red under that edit.
    @Test func aTargetUnderAMissingParentThatResolvesToAForbiddenLocationIsStillRefused() throws {
        let root = makeTempRoot()
        let canonicalRoot = try CanonicalPathGuard.canonical(root.path)
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        // The fabricated "home" IS the target - its own parent
        // ("does-not-exist-yet") is never created, so `resolveForCreation`'s
        // deepest existing ancestor is `canonicalRoot` itself.
        let fakeHome = canonicalRoot + "/does-not-exist-yet/fake-home"
        #expect(!FileManager.default.fileExists(atPath: (fakeHome as NSString).deletingLastPathComponent), "setup: the parent must genuinely not exist yet")

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let isInside = try CanonicalPathGuard.isContainedForRefusal(ancestor: canonicalRepoPath, candidate: fakeHome)
        let resolution = try CanonicalPathGuard.resolveForCreation(fakeHome)
        // Setup precondition for the byte-for-byte reasoning above:
        // `resolveForCreation` must have reconstructed EXACTLY `fakeHome`,
        // or the literal-match forbidden check below is testing nothing.
        try #require(resolution.canonicalPath == fakeHome, "setup: resolveForCreation must reconstruct the fabricated home exactly - #expect(resolution.canonicalPath == fakeHome)")
        try #require(CanonicalPathGuard.isForbiddenTarget(resolution.canonicalPath, homeDirectory: fakeHome), "setup: this resolved target must genuinely be forbidden for the test to mean anything")

        let request = WorktreePlan.CreationRequest(
            repoPath: canonicalRepoPath,
            branch: "feature",
            baseRef: "main",
            targetPath: fakeHome,
            existingBranches: [],
            targetPathExists: false,
            targetPathIsEmptyDirectory: false,
            targetIsInsideSourceRepo: isInside,
            resolvedTargetPath: resolution.canonicalPath
        )

        let refusal = WorktreePlan.validate(request, homeDirectory: fakeHome)

        #expect(refusal == .pathGuardRefused(targetPath: fakeHome))
    }

    // MARK: - resolveForCreation agrees with canonical when nothing is missing

    /// Step C.2.7's own required equivalence assertion - keeps the two
    /// entry points (`canonical(_:)` for an already-real path,
    /// `resolveForCreation(_:)` for a not-yet-real one) from drifting apart
    /// for the case where they overlap completely.
    @Test func resolveForCreationAgreesWithCanonicalWhenTheWholePathExists() throws {
        let root = makeTempRoot()
        let existing = root.appendingPathComponent("already-here", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        let resolution = try CanonicalPathGuard.resolveForCreation(existing.path)
        let canonical = try CanonicalPathGuard.canonical(existing.path)

        #expect(resolution.canonicalPath == canonical)
        #expect(resolution.missingComponents.isEmpty)
    }
}
