import Foundation
import Testing
@testable import Flightdeck

/// **2026-09-20 Flaky Suite Repair, Amendment 1 A-1 and A-3 (SP-F8
/// restated), plus row R-5's branch-probe half (`T-NEW-5`).**
///
/// **Why this suite exists at all.** `T-3` and `T-4` move both
/// `ProjectRegistryTests` cases onto an injected `branchProbe`, which takes
/// the registry's own behaviour off the subprocess path entirely. Doing
/// that without this file would delete the only coverage that
/// `GitBranchProbe.probe` works against the real `git` binary. The plan's
/// first answer was to keep one registry test on real `git` with a premise
/// `#require`; Amendment 1 rejects that, because that test is not a
/// bystander to the flake but a member of it, and a premise `#require`
/// names a cause while still reddening. **The real-binary coverage moves
/// one layer down instead**: `ProjectRegistry`'s own behaviour must not be
/// hostage to a subprocess, but `GitBranchProbe`'s necessarily is.
///
/// *Falsifying edit for SP-F8, as restated by A-3:* delete
/// `theRealGitBinaryAnswersBothAPositiveAndAConfirmedNegativeProbe`, or
/// replace its probe with a canned `Info`. The real binary then goes
/// untested and nothing reddens.
///
/// **The one retry, and its retirement condition.** The positive half
/// retries its fixture PREMISE exactly once, never its assertion.
/// Retrying a precondition is the same category as retrying `git init`;
/// retrying an assertion would be laundering a failure. **Remove the retry
/// once P-3 has four clean runs behind it** (Amendment 2 section 1.5),
/// since A6 - a timeout fired against an already-exited child - is the one
/// cause of the per-probe failure rate that P-3 removes rather than merely
/// reduces. If removing it reddens the suite again, A4 (a spawn failure)
/// is the residual, and that is a finding, not a regression.
///
/// The real-repo fixture runs its blocking `git` spawns inside
/// `Task.detached`, so they never hold the main thread across
/// `waitUntilExit()` - the same shape `T-6` prescribes for `sqlite3Run`,
/// and the mechanism-B blockage this slice is reducing.
@MainActor
@Suite("GitBranchProbe against the real binary (2026-09-20 Flaky Suite Repair)")
struct GitBranchProbeTests {
    private func makeTempRoot() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-git-branch-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A locator over a THROWAWAY `UserDefaults` suite, never `.standard`,
    /// so a `FlightdeckGitPath` override set on this machine's real
    /// `com.klassconcepts.Flightdeck` domain cannot leak into a test.
    /// Same recipe as `GitFixture.resolveGitPath`.
    private func makeLocator(candidatePaths: [String]) throws -> GitExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.git-branch-probe.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName), "could not create a throwaway UserDefaults suite")
        defaults.removePersistentDomain(forName: suiteName)
        return GitExecutableLocator(defaults: defaults, candidatePaths: candidatePaths)
    }

    /// Exactly one bounded retry, of the PREMISE only. The caller still
    /// `#require`s `!probeFailed` afterwards, so a second inconclusive
    /// probe halts the test as a named FIXTURE failure and never as a
    /// wrong-behaviour red.
    private func probeRetryingAnInconclusiveAnswerOnce(_ folderPath: String, locator: GitExecutableLocator) async -> GitBranchProbe.Info {
        let first = await GitBranchProbe.probe(folderPath: folderPath, locator: locator)
        guard first.probeFailed else { return first }
        return await GitBranchProbe.probe(folderPath: folderPath, locator: locator)
    }

    // MARK: - SP-F8 (as restated by A-3): the real binary, both answers

    /// **The real-binary row.** One temp repository, the real
    /// `GitBranchProbe.probe`, and BOTH conclusive answers asserted: the
    /// positive one (`isRepository: true`, `currentBranch: "main"`) and the
    /// confirmed-negative one after `.git` is removed (`isRepository:
    /// false`, `probeFailed: false`). The negative half is the one that
    /// matters most: `probeFailed == false` there is what makes
    /// `ProjectRegistry.refreshBranches()` clear a stale `defaultBranch`,
    /// so an implementation that marked every negative as a probe failure
    /// would silently stop that clear from ever happening.
    ///
    /// **GREEN today, declared as such.** It is coverage-preservation for
    /// SP-F8, not a red-by-design row: nothing in P-1 to P-5 changes what
    /// the real binary answers here. Its job is to red if a later pass
    /// deletes the last real-`git` probe test, and to catch P-4 drawing the
    /// signal guard so wide that an ordinary non-zero exit becomes
    /// inconclusive.
    ///
    /// Production edit that makes it fail: in `GitBranchProbe.runGit`,
    /// return `.probeFailed` where it returns `.ranWithoutValue` - the
    /// negative half's `probeFailed == false` inverts, and
    /// `refreshBranches()` stops clearing stale branches.
    @Test func theRealGitBinaryAnswersBothAPositiveAndAConfirmedNegativeProbe() async throws {
        let root = try makeTempRoot()
        let locator = try makeLocator(candidatePaths: GitExecutableLocator.defaultCandidatePaths())
        let resolved = locator.resolve()
        let gitPath = try #require(resolved, "fixture: no git executable resolved on this machine, so there is no real binary to test")
        try #require(FileManager.default.isExecutableFile(atPath: gitPath), "fixture: the resolved git path is not executable: \(gitPath)")

        let repoDir = try await Task.detached { try GitFixture.makeRepo(in: root) }.value

        // Positive half.
        let positive = await probeRetryingAnInconclusiveAnswerOnce(repoDir.path, locator: locator)
        try #require(!positive.probeFailed, "fixture: the probe never reached a conclusion about a repository that definitely exists, twice in a row - this is an inconclusive `git`, not a wrong answer")
        #expect(positive.isRepository, "the real git binary did not recognise a repository this test had just created")
        #expect(positive.currentBranch == "main", "the real git binary reported currentBranch \(positive.currentBranch ?? "nil") for a repo created with `init -b main`")

        // Confirmed-negative half: the same folder, no longer a repository.
        try FileManager.default.removeItem(at: repoDir.appendingPathComponent(".git"))
        try #require(!FileManager.default.fileExists(atPath: repoDir.appendingPathComponent(".git").path), "fixture: .git is genuinely gone")

        let negative = await probeRetryingAnInconclusiveAnswerOnce(repoDir.path, locator: locator)
        try #require(!negative.probeFailed, "fixture: the probe never reached a conclusion about a folder that is definitely not a repository, twice in a row")
        #expect(!negative.isRepository, "the real git binary still calls a folder with no .git a repository")
        #expect(negative.currentBranch == nil, "a non-repository reported a currentBranch of \(negative.currentBranch ?? "nil")")
    }

    // MARK: - R-5 / T-NEW-5: the branch probe's signal conflation

    /// **T-NEW-5, `GitBranchProbe` half, row R-5, property SP-F4.** This is
    /// the worst instance of the signal conflation in the tree, and the one
    /// no existing test can see. A child killed by a signal has
    /// `terminationReason == .uncaughtSignal`, which is inconclusive;
    /// `runGit` reads only `result.succeeded`, so it returns
    /// `.ranWithoutValue`, which becomes `Info(isRepository: false,
    /// probeFailed: false)` - a POSITIVE "confirmed not a repository"
    /// answer that `refreshBranches()` then acts on by CLEARING a correct
    /// `defaultBranch`.
    ///
    /// `refreshBranchesClearsDefaultBranchOnAPositiveNonRepositoryAnswer`
    /// is blind to this by construction: the conflation makes its negative
    /// half pass WRONGLY (Amendment 1 section 2), so its passing says
    /// nothing at all about this row.
    ///
    /// The fixture is a real executable that `kill -9`s itself, substituted
    /// for `git` through the locator's own candidate list - deterministic,
    /// and it proves the real `ProcessRunner`/`GitBranchProbe` path
    /// surfaces `terminationReason`, which a canned `Info` could not.
    ///
    /// **RED by design**: `probeFailed` is `false` today.
    ///
    /// Production edit that makes it fail once implemented: delete the
    /// `terminationReason == .exit` guard from `GitBranchProbe.runGit`.
    @Test func aSignalKilledProbeIsAProbeFailureAndNotAConfirmedNonRepository() async throws {
        let root = try makeTempRoot()
        let selfKilling = root.appendingPathComponent("git-that-is-killed")
        try Data("#!/bin/sh\nkill -9 $$\n".utf8).write(to: selfKilling)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: selfKilling.path)
        try #require(FileManager.default.isExecutableFile(atPath: selfKilling.path), "premise: the stand-in git is executable, so it really runs and really dies by signal")

        let locator = try makeLocator(candidatePaths: [selfKilling.path])
        try #require(locator.resolve() == selfKilling.path, "premise: the locator resolves to the stand-in, not to a real git")

        let info = await GitBranchProbe.probe(folderPath: root.path, locator: locator)

        #expect(info.probeFailed, "a signal-killed probe reports a CONFIRMED 'not a repository' answer, which refreshBranches() acts on by clearing a correct defaultBranch")
        #expect(!info.isRepository, "premise: the probe produced no branch either way")
    }

    /// **The known negative for the row above.** A stand-in `git` that runs
    /// to completion and exits non-zero - what `fatal: not a git
    /// repository` actually is - must still be a CONCLUSIVE answer, with
    /// `probeFailed == false`. Without this, a `runGit` that returned
    /// `.probeFailed` for every unsuccessful result would pass the positive
    /// row and silently disable stale-branch clearing altogether.
    ///
    /// Production edit that makes it fail: widen the new guard to
    /// `guard result.succeeded else { return .probeFailed }`.
    @Test func aProbeThatRanAndExitedNonZeroIsStillAConfirmedNonRepository() async throws {
        let root = try makeTempRoot()
        let refusing = root.appendingPathComponent("git-that-refuses")
        try Data("#!/bin/sh\necho 'fatal: not a git repository' 1>&2\nexit 128\n".utf8).write(to: refusing)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: refusing.path)
        try #require(FileManager.default.isExecutableFile(atPath: refusing.path), "premise: the stand-in git is executable")

        let locator = try makeLocator(candidatePaths: [refusing.path])
        try #require(locator.resolve() == refusing.path, "premise: the locator resolves to the stand-in")

        let info = await GitBranchProbe.probe(folderPath: root.path, locator: locator)

        #expect(!info.probeFailed, "a git that ran and refused now reads as inconclusive, so ProjectRegistry can never clear a stale defaultBranch again")
        #expect(!info.isRepository, "a git that refused reported a repository")
    }
}
