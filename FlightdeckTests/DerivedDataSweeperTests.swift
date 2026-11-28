import Foundation
import Testing
@testable import Flightdeck

/// `DerivedDataSweeper` - P4b-1 properties D2, D2b (indirectly, through
/// `CanonicalPathGuard.containsWithoutResolving`), and rows 26-29, 54.
@Suite("DerivedDataSweeper")
struct DerivedDataSweeperTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-derived-data-sweeper-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `#require(workspacePath != worktreePath)` unless a case explicitly
    /// opts into 28c - the shared helper this whole file's fixture
    /// discipline hangs off, per the plan's 4.2 point 4: nobody can
    /// "simplify" a future test back into the shape (`WorkspacePath ==
    /// the worktree directory itself`) that hid the original P4a-era bug.
    private func writeInfoPlist(workspacePath: String?, at candidate: URL, allowEqualToWorktreePath: Bool = false, worktreePath: String? = nil) throws {
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        if let workspacePath, let worktreePath, !allowEqualToWorktreePath {
            try #require(workspacePath != worktreePath, "fixture bug: WorkspacePath must name the project FILE, never the worktree directory itself, unless explicitly opting into row 28c")
        }
        var plist: [String: Any] = [:]
        if let workspacePath {
            plist["WorkspacePath"] = workspacePath
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: candidate.appendingPathComponent("info.plist"))
    }

    // MARK: - freeze(root:worktreePath:) admission rule (D-A)

    /// A's `WorkspacePath` names a PROJECT FILE INSIDE the worktree (row
    /// 28b - the ordinary real case); B's is the worktree path PLUS
    /// `-old` (row 28, a string prefix, never a component match); C has an
    /// `info.plist` with no `WorkspacePath` key (row 27); D has no
    /// `info.plist` at all (row 27).
    @Test func freezeAdmitsOnlyAAmongABCD() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedDataRoot, withIntermediateDirectories: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidateA = derivedDataRoot.appendingPathComponent("A", isDirectory: true)
        let candidateB = derivedDataRoot.appendingPathComponent("B", isDirectory: true)
        let candidateC = derivedDataRoot.appendingPathComponent("C", isDirectory: true)
        let candidateD = derivedDataRoot.appendingPathComponent("D", isDirectory: true)

        try writeInfoPlist(workspacePath: projectFile, at: candidateA, worktreePath: worktreePath)
        try writeInfoPlist(workspacePath: worktreePath + "-old/Flightdeck.xcodeproj", at: candidateB, worktreePath: worktreePath)
        try writeInfoPlist(workspacePath: nil, at: candidateC)
        try FileManager.default.createDirectory(at: candidateD, withIntermediateDirectories: true) // no info.plist at all

        let result = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)

        #expect(result.matches.count == 1, "expected only A to match, got \(result.matches.map { $0.candidate.lastPathComponent })")
        #expect(result.matches.first?.candidate.lastPathComponent == "A")
        #expect(result.rootWasReadable)
    }

    /// Row 28c: a `WorkspacePath` equal to the worktree directory ITSELF
    /// also matches - containment subsumes equality, so there is no
    /// separate exact-match fallback to test independently.
    @Test func aWorkspacePathEqualToTheWorktreeDirectoryAlsoMatches() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)

        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-abc123", isDirectory: true)
        try writeInfoPlist(workspacePath: worktreePath, at: candidate, allowEqualToWorktreePath: true)

        let result = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)

        #expect(result.matches.count == 1)
        #expect(result.matches.first?.candidate.lastPathComponent == "Flightdeck-abc123")
    }

    /// **Property D2's own named enforcement point.** `freeze` still finds
    /// the match AFTER the worktree directory has been DELETED - this is
    /// exactly what `resume(...)` presents on every interrupted teardown
    /// (row 56), and the state under which the deleted P4a-era first
    /// attempt (`CanonicalPathGuard.contains`-based) returned zero matches
    /// and reported success. Falsifying edit: restore
    /// `CanonicalPathGuard.contains(worktreePath, workspacePath)` as the
    /// admission rule inside `freeze` - this reddens, and MUST redden for
    /// the right reason: the worktree directory genuinely does not exist
    /// at the moment `freeze` runs, asserted below rather than merely
    /// implied by the setup.
    @Test func freezeStillMatchesAfterTheWorktreeDirectoryHasBeenDeleted() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeURL = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeURL, withIntermediateDirectories: true)
        let worktreePath = worktreeURL.path
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-xyz", isDirectory: true)
        try writeInfoPlist(workspacePath: projectFile, at: candidate, worktreePath: worktreePath)

        // Simulate `git worktree remove` having already run.
        try FileManager.default.removeItem(at: worktreeURL)
        try #require(!FileManager.default.fileExists(atPath: worktreePath), "setup: the worktree directory must genuinely not exist when freeze runs")

        let result = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)

        #expect(result.matches.count == 1, "freeze must still match a candidate whose WorkspacePath named a now-deleted worktree directory")
        #expect(result.matches.first?.candidate.lastPathComponent == "Flightdeck-xyz")
    }

    /// Row 29: two DerivedData folders matching the same worktree are both
    /// returned - never first-match-wins.
    @Test func freezeReturnsEveryMatchingCandidateNeverJustTheFirst() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let first = derivedDataRoot.appendingPathComponent("Flightdeck-aaa", isDirectory: true)
        let second = derivedDataRoot.appendingPathComponent("Flightdeck-bbb", isDirectory: true)
        try writeInfoPlist(workspacePath: projectFile, at: first, worktreePath: worktreePath)
        try writeInfoPlist(workspacePath: projectFile, at: second, worktreePath: worktreePath)

        let result = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)

        #expect(Set(result.matches.map { $0.candidate.lastPathComponent }) == ["Flightdeck-aaa", "Flightdeck-bbb"])
    }

    /// Row 26: an absent/unreadable DerivedData root must report
    /// `rootWasReadable == false` with empty matches - never "0 folders"
    /// conflated with "could not inspect the root at all."
    @Test func anUnreadableRootReportsRootWasReadableFalseRatherThanZeroMatches() {
        let missingRoot = TestScratch.root.appendingPathComponent("flightdeck-does-not-exist-\(UUID().uuidString)")
        let result = DerivedDataSweeper.freeze(root: missingRoot, worktreePath: "/anything")
        #expect(result.matches.isEmpty)
        #expect(!result.rootWasReadable)
    }

    // MARK: - bundlePaths(in:), captured at freeze time onto each Match

    @Test func matchCarriesTheBundlePathsEnumeratedAtFreezeTime() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-bundles", isDirectory: true)
        try writeInfoPlist(workspacePath: projectFile, at: candidate, worktreePath: worktreePath)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Flightdeck.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Helper.appex"), withIntermediateDirectories: true)
        try Data("not a bundle".utf8).write(to: candidate.appendingPathComponent("Logs.log"))

        let result = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)

        let match = try #require(result.matches.first)
        #expect(Set(match.bundlePaths.map { $0.lastPathComponent }) == ["Flightdeck.app", "Helper.appex"])
    }

    // MARK: - remove(_:root:homeDirectory:) - the slice's ONE delete call site

    @Test func removeDeletesADirectChildOfTheDerivedDataRoot() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-xyz", isDirectory: true)
        try writeInfoPlist(workspacePath: "/irrelevant/Flightdeck.xcodeproj", at: candidate)
        let match = DerivedDataSweeper.Match(candidate: candidate, canonicalCandidatePath: candidate.path, workspacePath: "/irrelevant/Flightdeck.xcodeproj", bundlePaths: [])

        try DerivedDataSweeper.remove(match, root: derivedDataRoot, homeDirectory: root.path)

        #expect(!FileManager.default.fileExists(atPath: candidate.path))
    }

    @Test func removeRefusesACandidateThatIsNotADirectChildOfRoot() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let nestedTooDeep = derivedDataRoot.appendingPathComponent("Flightdeck-xyz/nested", isDirectory: true)
        try writeInfoPlist(workspacePath: "/irrelevant/Flightdeck.xcodeproj", at: nestedTooDeep)
        let match = DerivedDataSweeper.Match(candidate: nestedTooDeep, canonicalCandidatePath: nestedTooDeep.path, workspacePath: "/irrelevant/Flightdeck.xcodeproj", bundlePaths: [])

        do {
            try DerivedDataSweeper.remove(match, root: derivedDataRoot, homeDirectory: root.path)
            Issue.record("expected remove(_:root:homeDirectory:) to refuse a non-direct-child candidate")
        } catch DerivedDataSweeper.RemovalError.notADirectChildOfRoot {
            // expected
        }

        #expect(FileManager.default.fileExists(atPath: nestedTooDeep.path), "the nested directory must survive a refused removal")
    }

    /// The independent forbidden-target guard: `remove` must refuse a
    /// candidate that canonicalizes to whatever `homeDirectory` names, even
    /// though it IS a direct child of `root` (so the direct-child check
    /// alone could never catch this). Scratch directories only - never the
    /// real machine's home directory.
    @Test func removeRefusesACandidateThatCanonicalizesToTheHomeDirectoryEvenAsADirectChildOfRoot() throws {
        let root = makeTempRoot()
        let fakeHome = root.appendingPathComponent("fake-home", isDirectory: true)
        try writeInfoPlist(workspacePath: "/irrelevant/Flightdeck.xcodeproj", at: fakeHome)
        let canonicalFakeHome = try CanonicalPathGuard.canonical(fakeHome.path)
        let match = DerivedDataSweeper.Match(candidate: fakeHome, canonicalCandidatePath: canonicalFakeHome, workspacePath: "/irrelevant/Flightdeck.xcodeproj", bundlePaths: [])

        do {
            try DerivedDataSweeper.remove(match, root: root, homeDirectory: canonicalFakeHome)
            Issue.record("remove(_:root:homeDirectory:) did not refuse deleting the fake home directory")
        } catch DerivedDataSweeper.RemovalError.forbiddenTarget {
            // expected
        }

        #expect(FileManager.default.fileExists(atPath: fakeHome.path), "the fake home directory must survive a refused removal")
    }

    /// **Row 54, the third guard.** `remove` re-reads `info.plist` and
    /// refuses when `WorkspacePath` has changed since the candidate was
    /// frozen - even though the FROZEN `match.workspacePath` still names
    /// the (real, matching) original value, the guard reads the CURRENT
    /// on-disk value, which has since changed.
    @Test func aChangedWorkspacePathIsRefusedAtRemoveTime() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)
        let originalWorkspacePath = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-changed", isDirectory: true)
        try writeInfoPlist(workspacePath: originalWorkspacePath, at: candidate, worktreePath: worktreePath)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        let match = try #require(frozen.matches.first)
        #expect(match.workspacePath == originalWorkspacePath) // setup

        // Rewrite info.plist with a DIFFERENT WorkspacePath, simulating a
        // fresh Xcode build having re-run against this candidate between
        // freeze and delete.
        try writeInfoPlist(workspacePath: "/somewhere/else/Other.xcodeproj", at: candidate)

        do {
            try DerivedDataSweeper.remove(match, root: derivedDataRoot, homeDirectory: root.path)
            Issue.record("expected remove(_:root:homeDirectory:) to refuse a candidate whose WorkspacePath changed since freeze")
        } catch DerivedDataSweeper.RemovalError.workspacePathChangedSinceFreeze {
            // expected
        }

        #expect(FileManager.default.fileExists(atPath: candidate.path), "a refused removal must survive on disk")
    }

    /// **F9 (P4b-1 review): the symlink-swap-between-freeze-and-delete
    /// property had no test.** Part 7's review point 3: "the path handed to
    /// `removeItem` is the freshly realpath'd candidate, not the `URL` in
    /// the frozen `Match` - a symlink swapped in between freeze and delete
    /// must not redirect the delete." `remove` re-derives `canonicalCandidate`
    /// via `CanonicalPathGuard.canonical(match.candidate.path)` INSIDE
    /// itself rather than trusting `match.canonicalCandidatePath` (cached at
    /// freeze time), so a symlink retargeted after freeze is followed to
    /// its NEW destination, never its old one.
    ///
    /// Both real targets are HIDDEN (dot-prefixed) direct children of
    /// `derivedDataRoot`, so `freeze`'s own `candidates(root:)` listing
    /// (`.skipsHiddenFiles`) never treats either as its OWN independent
    /// candidate - only the symlink itself is ever listed - while both
    /// still resolve to a genuine direct child of `root` once followed,
    /// satisfying `remove`'s second guard. Both targets carry the SAME
    /// `WorkspacePath`, so the third guard (row 54) does not interfere with
    /// this test's own question.
    ///
    /// Falsifying edit: inside `remove`, replace `try CanonicalPathGuard
    /// .canonical(match.candidate.path)` with `match.canonicalCandidatePath`
    /// (the value cached at freeze time) - the delete then targets the OLD
    /// symlink destination (A) instead of the current one (B), and this
    /// test's assertions invert: A is deleted, B survives.
    @Test func removeFollowsTheSymlinksCurrentTargetAtDeleteTimeNeverTheOneCachedAtFreeze() throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedDataRoot, withIntermediateDirectories: true)
        let worktreePath = root.appendingPathComponent("worktree", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: worktreePath, withIntermediateDirectories: true)
        let sharedWorkspacePath = worktreePath + "/Flightdeck.xcodeproj"

        let targetA = derivedDataRoot.appendingPathComponent(".hidden-target-A", isDirectory: true)
        let targetB = derivedDataRoot.appendingPathComponent(".hidden-target-B", isDirectory: true)
        try writeInfoPlist(workspacePath: sharedWorkspacePath, at: targetA, worktreePath: worktreePath)
        try writeInfoPlist(workspacePath: sharedWorkspacePath, at: targetB, worktreePath: worktreePath)
        try Data("A".utf8).write(to: targetA.appendingPathComponent("marker.txt"))
        try Data("B".utf8).write(to: targetB.appendingPathComponent("marker.txt"))

        let symlinkPath = derivedDataRoot.appendingPathComponent("Flightdeck-symlink", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: targetA)

        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        let match = try #require(frozen.matches.first { $0.candidate.lastPathComponent == "Flightdeck-symlink" })
        #expect(frozen.matches.count == 1, "setup: the hidden real targets must never be independently listed")
        let canonicalA = try CanonicalPathGuard.canonical(targetA.path)
        #expect(match.canonicalCandidatePath == canonicalA, "setup: frozen at A")

        // Swap the symlink to point at B, AFTER the freeze above.
        try FileManager.default.removeItem(at: symlinkPath)
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: targetB)

        try DerivedDataSweeper.remove(match, root: derivedDataRoot, homeDirectory: root.path)

        #expect(FileManager.default.fileExists(atPath: targetA.path), "the FROZEN target (A) must survive - the delete must never use the stale cached canonical path")
        #expect(!FileManager.default.fileExists(atPath: targetB.path), "the CURRENT target (B), freshly resolved at delete time, must be the one actually removed")
    }
}
