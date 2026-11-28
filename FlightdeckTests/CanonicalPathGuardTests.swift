import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// `CanonicalPathGuard` - P4 safety property P2's first enforcement point
/// ("never deletes outside the worktree"). Every `contains`/`canonical` case
/// below uses REAL directories under a per-test scratch root: `realpath(3)`
/// only resolves paths that actually exist, so a hand-typed string fixture
/// would exercise nothing but `String` methods.
@Suite("CanonicalPathGuard")
struct CanonicalPathGuardTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-canonicalpathguard-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDirectory(_ url: URL) {
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - canonical(_:)

    @Test func canonicalThrowsDoesNotExistForAMissingPath() {
        let root = makeTempRoot()
        let missing = root.appendingPathComponent("never-created").path

        do {
            _ = try CanonicalPathGuard.canonical(missing)
            Issue.record("expected canonical(_:) to throw .doesNotExist for a missing path")
        } catch CanonicalPathGuard.CanonicalizationError.doesNotExist(let path) {
            #expect(path == missing)
        } catch {
            Issue.record("expected .doesNotExist, got \(error)")
        }
    }

    /// Positive proof `canonical` actually resolves through the real
    /// filesystem, not merely `resolvingSymlinksInPath()` (which this type's
    /// header comment says does not reliably resolve `/var` ->
    /// `/private/var` on this platform). A symlink pointed at a real
    /// directory must canonicalize to that directory's OWN realpath, not to
    /// the symlink's own path.
    @Test func canonicalResolvesThroughARealSymlinkToItsTarget() throws {
        let root = makeTempRoot()
        let target = root.appendingPathComponent("real-target", isDirectory: true)
        makeDirectory(target)
        let symlink = root.appendingPathComponent("link-to-target")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        let canonicalTarget = try CanonicalPathGuard.canonical(target.path)
        let canonicalSymlink = try CanonicalPathGuard.canonical(symlink.path)

        #expect(canonicalSymlink == canonicalTarget)
        #expect(canonicalSymlink != symlink.path, "setup: the symlink's own path must differ from its target for this test to mean anything")
    }

    // MARK: - contains(_:_:) - property P2's named falsification

    /// **The plan's own named falsification for P2.** Falsifying edit: change
    /// `contains` to a string-prefix check (`candidateCanonical.hasPrefix(
    /// ancestorCanonical)`) instead of the component-wise comparison. A
    /// string-prefix check would wrongly admit `.../a/bc` as "inside"
    /// `.../a/b`, since `"/a/bc".hasPrefix("/a/b")` is true even though `bc`
    /// is a SIBLING directory, not a descendant.
    @Test func containsRejectsASiblingDirectoryWhosePathIsAStringPrefixButNotAComponentMatch() {
        let root = makeTempRoot()
        let ancestor = root.appendingPathComponent("a/b", isDirectory: true)
        let sibling = root.appendingPathComponent("a/bc", isDirectory: true)
        makeDirectory(ancestor)
        makeDirectory(sibling)

        #expect(CanonicalPathGuard.contains(ancestor.path, sibling.path) == false)
    }

    @Test func containsAcceptsAGenuineDescendant() {
        let root = makeTempRoot()
        let ancestor = root.appendingPathComponent("a/b", isDirectory: true)
        let descendant = root.appendingPathComponent("a/b/c", isDirectory: true)
        makeDirectory(descendant) // creates "a/b" too, via intermediates

        #expect(CanonicalPathGuard.contains(ancestor.path, descendant.path) == true)
    }

    /// `contains` treats a path as containing itself - `WorktreeTeardownCoordinator`
    /// and `DerivedDataSweeper` both rely on this for the "exact match" case
    /// (a pane's own folder IS the worktree root).
    @Test func containsAcceptsTheAncestorItself() {
        let root = makeTempRoot()
        makeDirectory(root)

        #expect(CanonicalPathGuard.contains(root.path, root.path) == true)
    }

    /// Fail-closed half of P2's contract: a candidate/ancestor that cannot be
    /// canonicalized at all (missing) must never be reported as "contained" -
    /// a containment check that cannot prove containment must refuse it.
    @Test func containsReturnsFalseWhenEitherSideCannotBeCanonicalized() {
        let root = makeTempRoot()
        let realDir = root.appendingPathComponent("real", isDirectory: true)
        makeDirectory(realDir)
        let missing = root.appendingPathComponent("missing").path

        #expect(CanonicalPathGuard.contains(realDir.path, missing) == false)
        #expect(CanonicalPathGuard.contains(missing, realDir.path) == false)
        #expect(CanonicalPathGuard.contains(missing, missing) == false)
    }

    /// **P4a amendment section E.3, replacing
    /// `containsRejectsAPathThatHasBeenReplacedBySymlinkToADifferentLocation`.**
    /// That test's own comment conceded it never actually swapped a symlink
    /// in at a previously-real location - it only ever compared two
    /// different, already-existing directories - and it duplicated
    /// `WorktreeTeardownCoordinatorTests
    /// .tearDownRefusesWhenTheRecordedPathHasBeenReplacedBySymlinkToADifferentLocation`,
    /// which DOES do a real swap, one layer up. This is that same real
    /// swap, driven directly against `canonical(_:)` - the primitive
    /// `WorktreeTeardownCoordinator`'s own P2 enforcement point
    /// (`realpath(storedPath) == storedPath`) is actually built from -
    /// rather than only ever exercising it indirectly through the
    /// coordinator.
    ///
    /// Falsifying edit: have `canonical(_:)` cache or memoize its result per
    /// path (a plausible-looking "optimization") - this test would then
    /// return the STALE, pre-swap canonical path on the second call,
    /// exactly the bug this guards against.
    @Test func canonicalDetectsAPathReplacedBySymlinkAfterItWasRecorded() throws {
        // The temp root itself is canonicalized FIRST (`/var` ->
        // `/private/var` on this platform) - otherwise the setup
        // precondition below would fail for THAT reason, not for any real
        // defect, exactly the confound `WorktreePlanTests`' own header
        // comment warns about.
        let root = URL(fileURLWithPath: try CanonicalPathGuard.canonical(makeTempRoot().path), isDirectory: true)
        let recorded = root.appendingPathComponent("recorded", isDirectory: true)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        makeDirectory(recorded)
        makeDirectory(elsewhere)

        // Setup precondition: `recorded` really does canonicalize to
        // itself, BEFORE the swap - exactly what "the recorded path used to
        // be a real, correct directory" means.
        #expect(try CanonicalPathGuard.canonical(recorded.path) == recorded.path)

        // The swap: remove the real directory, put a symlink at the EXACT
        // same path pointing somewhere else entirely.
        try FileManager.default.removeItem(at: recorded)
        try FileManager.default.createSymbolicLink(at: recorded, withDestinationURL: elsewhere)

        let resolvedAfterSwap = try CanonicalPathGuard.canonical(recorded.path)
        let canonicalElsewhere = try CanonicalPathGuard.canonical(elsewhere.path)

        #expect(resolvedAfterSwap != recorded.path, "a symlink swapped in at the recorded path must no longer resolve to itself")
        #expect(resolvedAfterSwap == canonicalElsewhere, "it must resolve to wherever the symlink actually points")
    }

    // MARK: - isForbiddenTarget(_:homeDirectory:)

    @Test func isForbiddenTargetRefusesEveryNamedSharedDirectory() {
        let home = "/Users/flightdeck-tests-fixture-home"
        let forbidden = [
            "/",
            "/Users",
            "/Volumes",
            "/System",
            "/Library",
            home,
            home + "/Documents",
            home + "/Desktop",
            home + "/Downloads",
        ]
        for path in forbidden {
            #expect(CanonicalPathGuard.isForbiddenTarget(path, homeDirectory: home), "expected \(path) to be forbidden")
        }
    }

    /// A plausible, real DerivedData-style target must NOT be forbidden -
    /// otherwise `DerivedDataSweeper.remove(_:)` could never delete anything
    /// at all, which would be indistinguishable from "always safe" in every
    /// other test.
    @Test func isForbiddenTargetAllowsAnOrdinaryDeepPath() {
        let home = "/Users/flightdeck-tests-fixture-home"
        let derivedDataFolder = home + "/Library/Developer/Xcode/DerivedData/Flightdeck-abcdef"
        #expect(CanonicalPathGuard.isForbiddenTarget(derivedDataFolder, homeDirectory: home) == false)
    }

    /// The coarse backstop: any path shallower than 3 components is refused
    /// regardless of whether it appears on the explicit named list.
    ///
    /// **Bug found and fixed while writing this test**: the original version
    /// asserted this for `"/Volumes/SomeVolume"` and `"/Users/someone"` -
    /// both of which actually have EXACTLY 3 components
    /// (`["/", "Volumes", "SomeVolume"]`), not fewer than 3, so they never
    /// exercised the backstop at all (this test happened to still pass only
    /// because `isForbiddenTarget` genuinely refuses `/Volumes` and
    /// the general shape looked plausible on a read-through - caught only by
    /// actually running it, exactly the class of failure this whole task
    /// exists to catch). `"/etc"` and `"/private"` are genuinely 2-component
    /// paths (`["/", "etc"]`) and are not on the explicit named list, so
    /// only the count-based backstop can be what refuses them.
    @Test func isForbiddenTargetRefusesAnyPathWithFewerThanThreeComponents() {
        let home = "/Users/flightdeck-tests-fixture-home"
        #expect(CanonicalPathGuard.isForbiddenTarget("/etc", homeDirectory: home))
        #expect(CanonicalPathGuard.isForbiddenTarget("/private", homeDirectory: home))
    }

    /// The named-list check and the component-count backstop are
    /// independent guards - `/Volumes/SomeVolume` and `/Users/someone` are
    /// both 3-component paths, so neither trips the backstop, but they must
    /// still resolve correctly: `/Volumes/SomeVolume` is NOT on the named
    /// list (only bare `/Volumes` is) and is a perfectly ordinary mountable
    /// path, so it must be ALLOWED; `/Users/someone` is likewise not
    /// forbidden by name (only the literal `homeDirectory` value is).
    @Test func threeComponentPathsAreJudgedByTheNamedListAloneNotTheBackstop() {
        let home = "/Users/flightdeck-tests-fixture-home"
        #expect(CanonicalPathGuard.isForbiddenTarget("/Volumes/SomeVolume", homeDirectory: home) == false)
        #expect(CanonicalPathGuard.isForbiddenTarget("/Users/someone", homeDirectory: home) == false)
        #expect(CanonicalPathGuard.isForbiddenTarget("/Volumes", homeDirectory: home) == true, "bare /Volumes IS on the named list")
    }

    // MARK: - resolveForCreation(_:) / ResolutionError - F9

    /// A GUI app's cwd is not the user's - `resolveForCreation` must refuse
    /// a relative path rather than silently resolving it against
    /// `FileManager.default.currentDirectoryPath`.
    @Test func resolveForCreationThrowsNotAbsoluteForARelativePath() {
        #expect(throws: CanonicalPathGuard.ResolutionError.notAbsolute("relative/path")) {
            _ = try CanonicalPathGuard.resolveForCreation("relative/path")
        }
    }

    /// `realpath`/the C string functions underneath it silently truncate at
    /// an embedded NUL, which would misinterpret the path rather than fail
    /// loudly - step 2 refuses it explicitly instead.
    @Test func resolveForCreationThrowsEmptyComponentForAPathContainingANulByte() {
        let path = "/tmp/flightdeck-nul-\(UUID().uuidString)/a\u{0}b"
        #expect(throws: CanonicalPathGuard.ResolutionError.emptyComponent(path)) {
            _ = try CanonicalPathGuard.resolveForCreation(path)
        }
    }

    /// Step 4: a `..`/`.` component beyond the deepest EXISTING ancestor is
    /// refused rather than popped lexically - `realpath` handles `..`
    /// completely for the existing prefix, but past that there is nothing
    /// on disk to resolve it through.
    @Test func resolveForCreationThrowsTraversalComponentForADotDotBeyondTheExistingPath() throws {
        let root = makeTempRoot()
        // "missing" does not exist, so the probe pops past it AND the
        // ".." before finding `root` itself as the existing ancestor -
        // leaving ".." inside `missingComponents`, not resolved through a
        // real directory.
        let targetPath = root.path + "/missing/../leaf"
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("missing", isDirectory: true).path), "setup: the intermediate directory must genuinely not exist")

        #expect(throws: CanonicalPathGuard.ResolutionError.traversalComponentBeyondExistingPath(targetPath)) {
            _ = try CanonicalPathGuard.resolveForCreation(targetPath)
        }
    }

    /// **Opus review finding F8's positive proof.** Before the fix, the
    /// ancestor probe used `if let resolved = try? canonical(candidatePath)`,
    /// which folds EVERY canonicalization failure - `ENOENT` included - into
    /// "not there yet, keep popping." A symlink loop makes `realpath` fail
    /// with `ELOOP`, not `ENOENT`; that must surface as `.unresolvable`,
    /// never be treated as "this component doesn't exist yet" and silently
    /// embedded into `canonicalPath`.
    ///
    /// Falsify: revert the ancestor probe to `if let resolved = try?
    /// canonical(candidatePath)` - this test reddens because the loop
    /// component gets popped into `missingComponents` instead of throwing,
    /// and `resolveForCreation` returns a `Resolution` instead of throwing
    /// at all.
    @Test func resolveForCreationThrowsUnresolvableForASymlinkLoopRatherThanTreatingItAsMissing() throws {
        let root = makeTempRoot()
        let linkA = root.appendingPathComponent("loop-a")
        let linkB = root.appendingPathComponent("loop-b")
        try FileManager.default.createSymbolicLink(at: linkA, withDestinationURL: linkB)
        try FileManager.default.createSymbolicLink(at: linkB, withDestinationURL: linkA)
        let targetPath = linkA.appendingPathComponent("leaf").path

        do {
            _ = try CanonicalPathGuard.resolveForCreation(targetPath)
            Issue.record("expected .unresolvable for a symlink loop ancestor")
        } catch CanonicalPathGuard.ResolutionError.unresolvable(let path, let code) {
            #expect(path == targetPath)
            #expect(code == ELOOP)
        } catch {
            Issue.record("expected .unresolvable, got \(error)")
        }
    }

    // MARK: - containsWithoutResolving(_:_:) - P4b-1, property D2b

    /// Component-wise, never a string prefix: `/a/b` must admit `/a/b`
    /// itself and `/a/b/c`, but never `/a/bc`. Falsifying edit: replace the
    /// component comparison in `containsWithoutResolving` with `hasPrefix`.
    @Test func containsWithoutResolvingIsComponentWiseNotAPrefix() {
        #expect(CanonicalPathGuard.containsWithoutResolving("/a/b", "/a/b") == true)
        #expect(CanonicalPathGuard.containsWithoutResolving("/a/b", "/a/b/c") == true)
        #expect(CanonicalPathGuard.containsWithoutResolving("/a/b", "/a/bc") == false)
    }

    /// **D2's own named enforcement point.** Unlike `contains(_:_:)`, which
    /// fails closed on a path that does not exist, `containsWithoutResolving`
    /// performs no filesystem I/O at all and so can answer for a path that
    /// has already been deleted - exactly the situation
    /// `DerivedDataSweeper.freeze` faces once `git worktree remove` has
    /// already run (recovery matrix row 56).
    @Test func containsWithoutResolvingAnswersForAPathThatNoLongerExists() {
        let root = makeTempRoot()
        let neverCreatedWorktree = root.appendingPathComponent("never-created-worktree").path
        let neverCreatedProjectFile = neverCreatedWorktree + "/Flightdeck.xcodeproj"

        #expect(!FileManager.default.fileExists(atPath: neverCreatedWorktree), "setup: the path must genuinely not exist")
        #expect(CanonicalPathGuard.containsWithoutResolving(neverCreatedWorktree, neverCreatedProjectFile) == true)
    }
}
