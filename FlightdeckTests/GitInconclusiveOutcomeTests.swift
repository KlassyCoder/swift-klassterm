import Foundation
import Testing
@testable import Flightdeck

/// **2026-09-20 Flaky Suite Repair, rows R-4 and R-5; tests `T-NEW-4` and
/// the `GitWorktreeService`/`ProcessRunner` halves of `T-NEW-5`.**
///
/// Two conflations, one layer below `WorktreeReconciler`:
///
/// - **R-4 (SP-F2).** `GitWorktreeService.run`'s `catch` returns
///   `.failed("\(error)")`. `ProcessRunner.run` throws only
///   `RunnerError.launchFailed`, so a `posix_spawn` that failed - EAGAIN
///   under fork pressure is the production case - is reported to every
///   caller in the same case as `fatal: not a git repository`.
/// - **R-5 (SP-F4).** `Result.succeeded` is `terminationReason == .exit &&
///   exitCode == 0`, so its `false` covers both "ran and exited non-zero"
///   (conclusive) and "was killed by a signal" (inconclusive).
///   `terminationReason` is already on `Result` and, before this file, was
///   read by nobody.
///
/// **Not faked `Result`s.** Both fixtures produce the real condition: a
/// mode-0644 regular file whose `posix_spawn` genuinely fails, and a real
/// child that genuinely `kill -9`s itself. A synthesized `Result` would
/// prove the predicate's arithmetic and leave untested the half that has
/// never had a reader - whether `ProcessRunner` surfaces
/// `terminationReason` at all.
///
/// **Not `@MainActor`, and every test is `async`.** These spawn real
/// children; a synchronous `@MainActor` body would hold the main thread
/// across the spawn, which is the shape (`GitFixture.run`,
/// `ProjectRegistryTests.runGit`) this whole slice is reducing.
///
/// Three or four subprocesses total, each of which exits immediately.
/// While `ProcessRunner`'s instrumentation is still in place, each of
/// these deliberately-abnormal exits also emits one `error: ProcessRunner
/// DIAG:` line on stderr; that is the instrument working, not a failure.
@Suite("Inconclusive git outcomes (2026-09-20 Flaky Suite Repair)")
struct GitInconclusiveOutcomeTests {
    private func makeTempRoot() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-inconclusive-outcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A real file at a real path that cannot be `exec`'d - the closer
    /// analogue of the production failure (the binary is there; the spawn
    /// fails) than a non-existent path, and it cannot be mistaken for a
    /// `GitExecutableLocator` bug.
    private func makeUnexecutableFile(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("git-that-cannot-be-spawned")
        try Data("#!/bin/sh\necho unreachable\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        return url
    }

    /// A real executable that kills itself with SIGKILL, so the child's
    /// `terminationReason` is genuinely `.uncaughtSignal`. Deterministic:
    /// nothing here depends on machine load.
    private func makeSelfKillingExecutable(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("git-that-is-killed")
        try Data("#!/bin/sh\nkill -9 $$\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Outcome classifiers, and why they exist instead of `guard case`

    /// Route these checks through Swift Testing expectations so a failure
    /// reports the expected outcome.
    private func isCouldNotRun(_ outcome: GitWorktreeService.Outcome) -> Bool {
        if case .couldNotRun = outcome { return true }
        return false
    }

    private func isFailed(_ outcome: GitWorktreeService.Outcome) -> Bool {
        if case .failed = outcome { return true }
        return false
    }

    /// **The anti-vacuity control for the two classifiers above**, which I
    /// owed for them the first time and did not write. Each is asserted
    /// over the WHOLE four-case domain: one known positive and three known
    /// negatives. A classifier stuck at `true` (the dangerous direction: it
    /// would make both rows below pass on any outcome at all) fails three
    /// rows here; one stuck at `false` fails one.
    ///
    /// GREEN by design - it pins the test's own instrument, not production.
    @Test func theOutcomeClassifiersDiscriminateAllFourCases() {
        #expect(isCouldNotRun(.couldNotRun("posix_spawn: EAGAIN")))
        #expect(!isCouldNotRun(.failed("fatal: not a git repository")), "the couldNotRun classifier accepts a conclusive refusal, so every row using it passes vacuously")
        #expect(!isCouldNotRun(.timedOut))
        #expect(!isCouldNotRun(.success("")))

        #expect(isFailed(.failed("fatal: not a git repository")))
        #expect(!isFailed(.couldNotRun("posix_spawn: EAGAIN")), "the failed classifier accepts an inconclusive outcome, so the negative control below proves nothing")
        #expect(!isFailed(.timedOut))
        #expect(!isFailed(.success("")))
    }

    // MARK: - R-4 / T-NEW-4: a spawn that failed is not a refusal

    /// **T-NEW-4, row R-4, property SP-F2.** `git` that could not be
    /// spawned must be reported as `.couldNotRun`, not as `.failed`.
    ///
    /// **RED by design**: `GitWorktreeService.run`'s `catch` still returns
    /// `.failed("\(error)")`.
    ///
    /// Production edit that makes it fail once implemented: change that
    /// `catch` back to `return .failed("\(error)")`.
    @Test func aGitThatCouldNotBeSpawnedIsReportedAsCouldNotRunRatherThanAsARefusal() async throws {
        let root = try makeTempRoot()
        let unexecutable = try makeUnexecutableFile(in: root)
        try #require(FileManager.default.fileExists(atPath: unexecutable.path), "premise: the fixture file exists, so this is a spawn failure and not a missing path")
        try #require(!FileManager.default.isExecutableFile(atPath: unexecutable.path), "premise: the fixture file is genuinely not executable, so posix_spawn really does fail")

        let outcome = await GitWorktreeService.listPorcelain(gitPath: unexecutable.path, folderPath: root.path)

        #expect(isCouldNotRun(outcome), "a git that never produced an exit status was reported as \(outcome); every caller then treats it as a conclusive refusal, and WorktreeReconciler writes the terminal .abandoned on it")
    }

    /// **The known negative for `T-NEW-4`.** A `git` that really did run
    /// and really did exit non-zero must stay `.failed`. Without this, a
    /// `run(_:)` that returned `.couldNotRun` unconditionally would pass
    /// the row above, and the split would have been drawn in the wrong
    /// place - which is the specific failure section 6 of the plan warns
    /// about for `unreachableRepoWithNoGitdirFallbackResolvesToAbandoned`.
    ///
    /// Production edit that makes it fail: return `.couldNotRun` from the
    /// non-zero-exit arm of `GitWorktreeService.run` as well as from its
    /// `catch`.
    @Test func aGitThatRanAndExitedNonZeroIsStillAConclusiveRefusal() async throws {
        let root = try makeTempRoot()
        let notARepo = root.appendingPathComponent("not-a-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: notARepo, withIntermediateDirectories: true)
        let resolvedGitPath = await GitFixture.resolveGitPath()
        let gitPath = try #require(resolvedGitPath, "premise: this machine has a real git; without one the negative control proves nothing")

        let outcome = await GitWorktreeService.listPorcelain(gitPath: gitPath, folderPath: notARepo.path)

        #expect(isFailed(outcome), "a git that ran to completion and refused was reported as \(outcome); a conclusive refusal must stay conclusive or the reconciler can never reach .abandoned at all")
        if case .failed(let message) = outcome {
            #expect(!message.isEmpty, "the refusal carries no message, so nothing downstream can name what git said")
        }
    }

    /// **The `Outcome.isInconclusive` predicate, all four cases.** This is
    /// the one predicate a caller deciding "may I write a terminal state"
    /// is allowed to use, so it is pinned over its whole domain rather
    /// than only where a caller happens to read it.
    ///
    /// **RED by design at the stub**: `isInconclusive` returns `false`
    /// unconditionally, so both `true` rows reject it.
    ///
    /// Production edit that makes it fail once implemented: drop
    /// `.couldNotRun` (or `.timedOut`) from the `true` side of
    /// `isInconclusive`.
    @Test func isInconclusiveIsTrueForExactlyTheTwoOutcomesThatNeverProducedAnAnswer() {
        #expect(GitWorktreeService.Outcome.timedOut.isInconclusive, ".timedOut is not inconclusive, so a caller may write a terminal state on a git that never answered")
        #expect(GitWorktreeService.Outcome.couldNotRun("posix_spawn: EAGAIN").isInconclusive, ".couldNotRun is not inconclusive, so a spawn failure may write a terminal state")
        #expect(!GitWorktreeService.Outcome.failed("fatal: not a git repository").isInconclusive, ".failed reads as inconclusive, so a genuine git refusal can no longer reach .abandoned at all")
        #expect(!GitWorktreeService.Outcome.success("").isInconclusive, ".success reads as inconclusive")
    }

    // MARK: - R-5 / T-NEW-5: a signal-killed child is not a completed answer

    /// **T-NEW-5, `ProcessRunner` half, row R-5, property SP-F4.** The
    /// runner must surface that the child was killed by a signal, which
    /// `succeeded` alone cannot express: its `false` covers both a
    /// completed non-zero exit and an inconclusive kill.
    ///
    /// **RED by design at the stub**: `Result.wasSignalled` returns
    /// `false` unconditionally.
    ///
    /// Production edit that makes it fail once implemented: define
    /// `wasSignalled` as `!succeeded` (it would then also be `true` for
    /// the negative control below) or delete it.
    @Test func processRunnerSurfacesThatAChildWasKilledBySignal() async throws {
        let root = try makeTempRoot()
        let selfKilling = try makeSelfKillingExecutable(in: root)
        try #require(FileManager.default.isExecutableFile(atPath: selfKilling.path), "premise: the fixture script is executable, so it really runs and really kills itself")

        let invocation = ProcessRunner.Invocation(executableURL: selfKilling, arguments: [])
        let result = try await ProcessRunner.run(invocation)

        try #require(result.terminationReason == .uncaughtSignal, "premise: the child was genuinely killed by a signal; Foundation reported terminationReason \(result.terminationReason.rawValue)")
        #expect(result.wasSignalled, "a signal-killed child is not distinguishable from a completed non-zero exit, so every caller reads an inconclusive kill as a conclusive answer")
        #expect(!result.succeeded, "a signal-killed child read as succeeded")
        #expect(!result.timedOut, "premise: nothing here set a timeout, so timedOut must be false")
    }

    /// **The known negative for the row above.** A child that ran to
    /// completion and exited non-zero is NOT signalled. Without this, a
    /// `wasSignalled` defined as `!succeeded` would pass the positive and
    /// re-create exactly the conflation R-5 is about.
    ///
    /// Production edit that makes it fail: define `wasSignalled` as
    /// `!succeeded`.
    @Test func processRunnerDoesNotReportACompletedNonZeroExitAsSignalled() async throws {
        let invocation = ProcessRunner.Invocation(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 3"])
        let result = try await ProcessRunner.run(invocation)

        try #require(result.terminationReason == .exit, "premise: the child exited normally; Foundation reported terminationReason \(result.terminationReason.rawValue)")
        try #require(result.exitCode == 3, "premise: the child exited 3; it exited \(result.exitCode)")
        #expect(!result.wasSignalled, "a completed, non-zero exit reads as signalled, so a genuine git refusal would become inconclusive and nothing could ever reach a terminal state")
        #expect(!result.succeeded, "a non-zero exit read as succeeded")
    }

    /// **T-NEW-5, `GitWorktreeService` half, row R-5.** P-4 covers this
    /// service as well as the branch probe: a `git` killed by a signal
    /// never produced an exit status, so it belongs in `.couldNotRun` with
    /// the spawn failure, not in `.failed` with a real refusal.
    ///
    /// **RED by design**: `run(_:)` checks only `result.succeeded`, whose
    /// `false` sends a signalled child to `.failed`.
    ///
    /// Production edit that makes it fail once implemented: delete the
    /// `terminationReason == .exit` guard ahead of `guard
    /// result.succeeded` in `GitWorktreeService.run`.
    @Test func aSignalKilledGitIsReportedAsCouldNotRunRatherThanAsARefusal() async throws {
        let root = try makeTempRoot()
        let selfKilling = try makeSelfKillingExecutable(in: root)
        try #require(FileManager.default.isExecutableFile(atPath: selfKilling.path), "premise: the fixture script is executable")

        let outcome = await GitWorktreeService.listPorcelain(gitPath: selfKilling.path, folderPath: root.path)

        #expect(isCouldNotRun(outcome), "a git killed by a signal was reported as \(outcome); it never produced an exit status, so treating it as a refusal lets a jetsam kill write a terminal state")
    }
}
