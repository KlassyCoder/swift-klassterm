import Foundation
import Testing
@testable import Flightdeck

/// **2026-09-20 Flaky Suite Repair, rows R-1, R-2, R-3 and R-12; tests
/// `T-NEW-1`, `T-NEW-2`, `T-NEW-3` and `T-NEW-7`.**
///
/// The property: **an inconclusive `git` answer never writes a terminal
/// state** (SP-F1). `WorktreeReconciler.porcelainEntries` collapses
/// `.failed` and `.timedOut` (and, at the stub, `.couldNotRun`) to one
/// `nil` return, and `resolveUnresolved`/`reconcileActivePath` both treat
/// that `nil` as "the parent repo is unreachable", which writes
/// `.abandoned` - a TERMINAL state `reconcileAtLaunch` explicitly never
/// auto-resolves, telling the user to delete a directory by hand. One
/// `git worktree list --porcelain` that could not be run is enough.
///
/// **Why these rows are not merely a test-flake fix.** The measured
/// dominant mechanism (a timeout fired against a child that had already
/// exited) is fixed by P-3 and verified. P-3 removes only the FALSE
/// timeouts. A genuine hang, a `posix_spawn` failing EAGAIN under fork
/// pressure, or a jetsam kill still drives an inconclusive answer into
/// this same terminal `.abandoned`, and all three are ordinary conditions
/// on a loaded developer laptop, which is this app's deployment target.
///
/// **Zero subprocesses.** Every case here scripts `listPorcelain` through
/// `ScriptedGitWorktreeService`, so `gitPath` is a string nothing ever
/// executes and the failure rate of this suite is structurally zero, not
/// statistically low. Real-`git` coverage for the reconciler stays in
/// `WorktreeReconcilerTests` (SP-F7).
@MainActor
@Suite("WorktreeReconciler inconclusive git answers (2026-09-20 Flaky Suite Repair)")
struct WorktreeReconcilerInconclusiveTests {
    /// Never executed: every case in this suite drives
    /// `ScriptedGitWorktreeService`, and `WorktreeReconciler` only needs
    /// `gitPath()` to be non-`nil` to get past its own early return.
    private static let unusedGitPath = "/nonexistent/flightdeck-tests-never-executes-this"

    private func makeTempRoot() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-reconciler-inconclusive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeRegistry() -> WorktreeRegistry {
        let registry = WorktreeRegistry(store: InMemoryWorktreeStore(), isReadOnly: false)
        registry.load()
        return registry
    }

    private func makeReconciler(worktrees: WorktreeRegistry, gitService: ScriptedGitWorktreeService) -> WorktreeReconciler {
        WorktreeReconciler(
            worktrees: worktrees,
            gitPath: { Self.unusedGitPath },
            gitService: gitService,
            resumeTeardown: { _ in }
        )
    }

    // MARK: - The positive control the three negatives below are read against

    /// **The known positive.** The same fixture shape as `T-NEW-1` and
    /// `T-NEW-2` in every respect except the scripted answer: a `.creating`
    /// row whose directory is absent, against a `git` that RAN and listed
    /// nothing, resolves to `.failedCreate`. Without this, "the row was
    /// left alone" in the three cases below would be equally well explained
    /// by a fixture in which the reconciler never reached the row at all.
    ///
    /// Production edit that makes it fail: in `resolveUnresolved`, drop the
    /// `catch CanonicalPathGuard.CanonicalizationError.doesNotExist` arm so
    /// an absent directory falls into the bare `catch` and reads
    /// `.unknown`.
    @Test func aConclusiveEmptyListingStillResolvesAnAbsentCreatingRowToFailedCreate() async throws {
        let root = try makeTempRoot()
        let neverCreatedPath = root.appendingPathComponent("never-created-\(UUID().uuidString)").path
        try #require(!FileManager.default.fileExists(atPath: neverCreatedPath), "premise: the worktree directory is genuinely absent on disk, which is the discriminator between .failedCreate and .unknown")

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .success("")
        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: neverCreatedPath, branch: "feature", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler asked git exactly once; it asked \(git.invocations.count) times")
        let reloaded = try #require(registry.record(id: record.id), "the row disappeared")
        #expect(reloaded.state == .failedCreate, "a conclusive 'git ran and does not list it' plus an absent directory must still reach .failedCreate; got \(reloaded.state)")
    }

    // MARK: - R-1 / T-NEW-1: a timeout must not write a terminal state

    /// **T-NEW-1, row R-1.** `git worktree list --porcelain` timed out for
    /// a `.creating` row whose directory is absent. The row must be left
    /// exactly as it was, with no `teardownError`, so the next launch
    /// retries. Today it is written the TERMINAL `.abandoned`, which
    /// `reconcileAtLaunch` never auto-resolves, with a message telling the
    /// user to remove a directory by hand.
    ///
    /// **RED by design.** `porcelainEntries` returns `nil` for `.timedOut`,
    /// `resolveUnresolved` calls `handleUnreachableRepo`, and
    /// `readGitCommonDirLine` finds no `.git` file at an absent path, so
    /// the row is written `.abandoned`.
    ///
    /// Production edit that makes it fail once implemented: in
    /// `porcelainEntries`, fold the inconclusive arm back into the one
    /// `handleUnreachableRepo` is reached from - that is, restore today's
    /// `case .failed, .timedOut: return nil`.
    @Test func aTimedOutPorcelainLeavesACreatingRowUntouched() async throws {
        let root = try makeTempRoot()
        let neverCreatedPath = root.appendingPathComponent("never-created-\(UUID().uuidString)").path
        try #require(!FileManager.default.fileExists(atPath: neverCreatedPath), "premise: the worktree directory is genuinely absent on disk")

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .timedOut
        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: neverCreatedPath, branch: "feature", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler did ask git; it made \(git.invocations.count) calls")
        let reloaded = try #require(registry.record(id: record.id), "the row disappeared")
        #expect(reloaded.state == .creating, "a git that never answered must leave the row alone for the next launch to retry; it was written \(reloaded.state)")
        #expect(reloaded.teardownError == nil, "an inconclusive answer must write no user-facing error; it wrote \(reloaded.teardownError ?? "nil")")
    }

    /// **T-NEW-1b, row R-3.** The same inconclusive answer against an
    /// `.active` row. Recorded and tested separately from `T-NEW-1`
    /// because `reconcileActivePath` is a DIFFERENT function with its own
    /// `guard let entries`, so a fix applied only to `resolveUnresolved`
    /// leaves this path writing `.abandoned` for a worktree that is alive
    /// and in use.
    ///
    /// **RED by design**, same mechanism as `T-NEW-1`.
    ///
    /// Production edit that makes it fail once implemented: restore the
    /// `guard let entries = ... else { await handleUnreachableRepo(...) }`
    /// shape in `reconcileActivePath` so an inconclusive listing reaches
    /// `handleUnreachableRepo` again.
    @Test func aTimedOutPorcelainLeavesAnActiveRowUntouched() async throws {
        let root = try makeTempRoot()
        let liveWorktree = root.appendingPathComponent("live-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: liveWorktree, withIntermediateDirectories: true)
        try #require(
            !FileManager.default.fileExists(atPath: liveWorktree.appendingPathComponent(".git").path),
            "premise: no .git file, so handleUnreachableRepo's gitdir fallback cannot early-return and the .abandoned write really is reachable"
        )

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .timedOut
        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: liveWorktree.path, branch: "feature", state: .active)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler did ask git; it made \(git.invocations.count) calls")
        let reloaded = try #require(registry.record(id: record.id), "the row disappeared")
        #expect(reloaded.state == .active, "a live worktree must not be marked abandoned because one git call did not answer; it was written \(reloaded.state)")
        #expect(reloaded.teardownError == nil, "an inconclusive answer must write no user-facing error; it wrote \(reloaded.teardownError ?? "nil")")
        #expect(FileManager.default.fileExists(atPath: liveWorktree.path), "the reconciler must never delete a directory")
    }

    // MARK: - R-4 / T-NEW-2: "git could not be run" is not "git said no"

    /// **T-NEW-2, row R-4.** A `git` that never produced an exit status at
    /// all - `posix_spawn` failing EAGAIN under fork pressure is the
    /// production case - must be as inconclusive as a timeout. Today that
    /// failure is reported by `GitWorktreeService.run`'s `catch` as
    /// `.failed("<launch error>")`, byte-indistinguishable at every call
    /// site from `fatal: not a git repository`, so the row is written the
    /// terminal `.abandoned`.
    ///
    /// **RED by design at the stub**: `Outcome.couldNotRun` exists, and
    /// `porcelainEntries`' stub arm folds it into the same `nil` return
    /// `.failed` and `.timedOut` already take.
    ///
    /// Production edit that makes it fail once implemented: fold
    /// `.couldNotRun` back in with `.failed` at `porcelainEntries`' switch.
    @Test func aCouldNotRunPorcelainLeavesACreatingRowUntouched() async throws {
        let root = try makeTempRoot()
        let neverCreatedPath = root.appendingPathComponent("never-created-\(UUID().uuidString)").path
        try #require(!FileManager.default.fileExists(atPath: neverCreatedPath), "premise: the worktree directory is genuinely absent on disk")

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .couldNotRun("posix_spawn failed: Resource temporarily unavailable")
        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: neverCreatedPath, branch: "feature", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler did ask git; it made \(git.invocations.count) calls")
        let reloaded = try #require(registry.record(id: record.id), "the row disappeared")
        #expect(reloaded.state == .creating, "a git that could not be run must leave the row alone; it was written \(reloaded.state)")
        #expect(reloaded.teardownError == nil, "an inconclusive answer must write no user-facing error; it wrote \(reloaded.teardownError ?? "nil")")
    }

    // MARK: - T-NEW-3: the conclusive refusal KEEPS reaching .abandoned

    /// **T-NEW-3.** The other half of SP-F1, and the one that stops the
    /// split being drawn in the wrong place: a `git` that RAN and refused
    /// must still reach `.abandoned`, and the message must still name both
    /// the directory to remove by hand and what `git` actually said. Row 19
    /// is a real design decision - a genuinely unreachable parent repo has
    /// to reach a terminal, user-actionable state - and a fix that made
    /// `handleUnreachableRepo` never write `.abandoned` would silence a
    /// working recovery path rather than fix a defect.
    ///
    /// **GREEN today, and declared as a characterisation pin rather than
    /// discovered as one.** Its job is to red if P-1 moves the conclusive
    /// case across the split with the inconclusive ones, or if the
    /// three-way `RepoListing` refactor drops the stderr text that the
    /// diagnostic `reason` currently carries into the message.
    ///
    /// Production edit that makes it fail: route `.gitSaidNo` to the same
    /// "leave the row alone" arm as `.inconclusive`, or stop appending the
    /// reason to `handleUnreachableRepo`'s `teardownError`.
    @Test func aConclusiveGitRefusalStillReachesAbandonedAndNamesWhatGitSaid() async throws {
        let root = try makeTempRoot()
        let orphanWorktree = root.appendingPathComponent("orphan-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanWorktree, withIntermediateDirectories: true)

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .failed("fatal: not a git repository (or any of the parent directories): .git")
        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: root.appendingPathComponent("not-a-repo").path, worktreePath: orphanWorktree.path, branch: "feature", state: .active)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        let reloaded = try #require(registry.record(id: record.id), "the row disappeared")
        #expect(reloaded.state == .abandoned, "a git that ran and refused must still reach the terminal, user-actionable state; got \(reloaded.state)")
        let message = try #require(reloaded.teardownError, "the abandoned row carries no message at all")
        #expect(message.contains(orphanWorktree.path), "the message must name the exact path to remove by hand; it said: \(message)")
        #expect(message.contains("fatal: not a git repository"), "the message must name what git actually said, so a red names its own cause; it said: \(message)")
        #expect(FileManager.default.fileExists(atPath: orphanWorktree.path), "an abandoned row must never have its directory deleted")
    }

    // MARK: - R-12 / T-NEW-7: parsePorcelain's trailing junk

    /// **T-NEW-7, row R-12, the mandated trailing-junk row.** Four inputs,
    /// each the one that could produce a specific wrong answer:
    ///
    /// 1. a final block with no terminating newline (could drop the last
    ///    entry if the parser only flushed on a blank line),
    /// 2. a trailing blank line (could produce a PHANTOM entry if `flush()`
    ///    appended on an empty `currentPath`),
    /// 3. a line that is neither `worktree ` nor `branch ` (`prunable`,
    ///    `detached`, `locked` - real porcelain lines this parser ignores),
    /// 4. `branch ` with an empty ref, which yields `currentBranch == ""`
    ///    and would therefore MATCH a record whose `branch` is `""`.
    ///
    /// **GREEN today, and declared as a characterisation pin.** Reading
    /// says all four behave as asserted; the point of the row is that "no
    /// phantom trailing entry" becomes a fact a mutation can kill rather
    /// than an inspection nobody re-does. Case 4's expected value is the
    /// CURRENT behaviour, not an endorsement of it: it is written down so
    /// that changing it is a visible decision.
    ///
    /// Production edit that makes it fail: delete the `flush()` inside
    /// `parsePorcelain`'s `if line.isEmpty` arm (case 2's count goes to 1
    /// and case 3's block merges), or delete the trailing `flush()` after
    /// the loop (cases 1 and 4 return nothing).
    @Test func parsePorcelainHandlesTrailingJunkWithoutInventingOrLosingAnEntry() {
        let noFinalNewline = WorktreeReconciler.parsePorcelain("worktree /a\nHEAD abc\nbranch refs/heads/main")
        #expect(noFinalNewline == [WorktreeReconciler.PorcelainEntry(worktreePath: "/a", branch: "main")], "a final block with no terminating newline was lost or mangled: \(noFinalNewline)")

        let trailingBlankLine = WorktreeReconciler.parsePorcelain("worktree /a\nHEAD abc\nbranch refs/heads/main\n\n")
        #expect(trailingBlankLine == [WorktreeReconciler.PorcelainEntry(worktreePath: "/a", branch: "main")], "a trailing blank line produced a phantom entry: \(trailingBlankLine)")

        let strayLines = WorktreeReconciler.parsePorcelain("worktree /a\nHEAD abc\ndetached\nprunable gitdir file points to non-existent location\n")
        #expect(strayLines == [WorktreeReconciler.PorcelainEntry(worktreePath: "/a", branch: nil)], "an ignored porcelain line changed the entry: \(strayLines)")

        let emptyBranchRef = WorktreeReconciler.parsePorcelain("worktree /a\nHEAD abc\nbranch \n")
        #expect(emptyBranchRef == [WorktreeReconciler.PorcelainEntry(worktreePath: "/a", branch: "")], "`branch ` with an empty ref no longer yields an empty-string branch; whatever it yields now must be checked against the `$0.branch == record.branch` match in resolveUnresolved: \(emptyBranchRef)")
    }
}
