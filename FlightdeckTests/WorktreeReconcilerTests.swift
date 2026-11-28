import Foundation
import Testing
@testable import Flightdeck

/// `WorktreeReconciler.reconcileAtLaunch()` - driven against a REAL, throwaway
/// `git` repository (via `GitFixture`) and an `InMemoryWorktreeStore` (the
/// "fake store" the plan's step 32 names). `WorktreeReconciler.init` gained
/// a `GitWorktreeRunning` injection seam at P4a (`gitService:`,
/// `ScriptedGitWorktreeService` its test double - see `GitWorktreeRunning`'s
/// own doc comment). Covers recovery matrix rows 10, 14, 19, 25, and the
/// "never deletes a directory" contract.
///
/// **The suite is SPLIT as of T-1 (2026-09-20 Flaky Suite Repair), and the
/// split is on what each case is actually about.**
///
/// - **Scripted, zero subprocesses:** the four state-CLASSIFICATION cases
///   (`creatingResolvesToActive...`, `creatingResolvesToFailedCreate...`,
///   `creatingResolvesToUnknown...`, `activeResolvesToUnknown...`). What
///   they check is what `resolveUnresolved`/`reconcileActivePath` write
///   given a listing, and forking `git` for that made their failure rate a
///   function of machine load rather than of correctness. Two of them are
///   among the five tests this slice exists for, and the red they produced
///   (`.abandoned`) was reporting a production conflation on a path they do
///   not even name. Their failure rate is now structurally zero.
/// - **Real `git`, kept deliberately:**
///   `unknownRepairsANonCanonicalStoredPath...`,
///   `activeUpdatesWorktreePathWhenGitWorktreeMoveRelocatedIt` and
///   `reconcileAtLaunchNeverDeletesADirectoryAcrossAFullPass`. SP-F7 is
///   why: `entries.contains(where: { $0.worktreePath ==
///   record.worktreePath })` is a byte-string comparison between what `git
///   worktree list --porcelain` emits and what
///   `CanonicalPathGuard.canonical` computes, and nothing else in this
///   codebase asserts those agree. Scripting all of them would delete that
///   silently, so `activeUpdatesWorktreePathWhenGitWorktreeMoveRelocatedIt`
///   now carries that equality as an explicit premise.
///
/// The inconclusive-answer rows the four scripted cases used to fail on are
/// tested directly, and on their own terms, in
/// `WorktreeReconcilerInconclusiveTests`.
/// `.serialized`: this suite's tests each spawn several REAL `git`
/// subprocesses. Swift Testing parallelizes across `@Test` functions by
/// default, and running many of THIS suite's git-heavy tests concurrently
/// alongside every other suite's own concurrent git usage
/// (`WorktreeTeardownCoordinatorTests`, `ProjectRegistryTests`) produced
/// timing-sensitive failures under real CI load - unrelated pre-existing
/// tests (`GitBranchProbe`'s 5s timeout, `GitWorktreeService`'s 5s
/// `probeTimeout`) missed their deadlines purely from CPU/fork contention,
/// not from any actual defect. Serializing this suite's own internal
/// concurrency reduces that contention; it does not (and cannot) fix
/// contention from other suites running at the same time, which is a
/// standing risk worth watching if this whole test host gets noisier.
@MainActor
@Suite("WorktreeReconciler", .serialized)
struct WorktreeReconcilerTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-reconciler-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeRegistry() -> WorktreeRegistry {
        let registry = WorktreeRegistry(store: InMemoryWorktreeStore(), isReadOnly: false)
        registry.load()
        return registry
    }

    private func makeReconciler(worktrees: WorktreeRegistry, gitPath: String?, resumeTeardown: @escaping (WorktreeID) async -> Void = { _ in }) -> WorktreeReconciler {
        WorktreeReconciler(worktrees: worktrees, gitPath: { gitPath }, resumeTeardown: resumeTeardown)
    }

    /// T-1: the scripted variant. `gitPath` is a string nothing executes -
    /// `WorktreeReconciler` only needs it to be non-`nil` to get past its
    /// own early return, and every `git` answer comes from `gitService`.
    private func makeReconciler(worktrees: WorktreeRegistry, gitService: ScriptedGitWorktreeService) -> WorktreeReconciler {
        WorktreeReconciler(
            worktrees: worktrees,
            gitPath: { "/nonexistent/flightdeck-tests-never-executes-this" },
            gitService: gitService,
            resumeTeardown: { _ in }
        )
    }

    /// One `git worktree list --porcelain` block per `(path, branch)` pair,
    /// in git's own emitted shape: `worktree <path>`, `HEAD <sha>`, then
    /// `branch refs/heads/<name>`, blocks separated by a blank line and the
    /// output ending in one. Built here rather than captured from a real
    /// run so a scripted test says exactly which worktrees git knows about;
    /// that the REAL porcelain output agrees with this shape, and that its
    /// emitted path string is byte-equal to `CanonicalPathGuard.canonical`,
    /// is what `activeUpdatesWorktreePathWhenGitWorktreeMoveRelocatedIt`'s
    /// premise keeps pinned against the real binary (SP-F7).
    private func porcelain(_ entries: [(path: String, branch: String)]) -> String {
        entries.enumerated().map { index, entry in
            let sha = String(repeating: String(index % 10), count: 40)
            return "worktree \(entry.path)\nHEAD \(sha)\nbranch refs/heads/\(entry.branch)\n"
        }.joined(separator: "\n")
    }

    // MARK: - Row 10: .creating resolves against git worktree list --porcelain

    /// `.creating` registered in git (a real `git worktree add` succeeded,
    /// but the app crashed before it ever recorded that) resolves to
    /// `.active`.
    ///
    /// **T-1: moved onto the scripted seam (2026-09-20 Flaky Suite
    /// Repair).** This case's subject is the CLASSIFICATION - what
    /// `resolveUnresolved` writes given a listing - and nothing about it
    /// needed a real subprocess. Forking `git` for it made its failure rate
    /// a function of machine load: it is one of the five tests this slice
    /// exists for, and it went red reporting `.abandoned` (that is, the
    /// inconclusive-listing path) rather than anything about
    /// classification. It now spawns nothing and its failure rate is
    /// structurally zero rather than statistically low. The real-`git`
    /// coverage this deletes - that `git worktree list --porcelain`'s
    /// emitted path string is byte-equal to `CanonicalPathGuard.canonical`
    /// of the same directory - moves to
    /// `activeUpdatesWorktreePathWhenGitWorktreeMoveRelocatedIt`'s premise
    /// below (SP-F7), which is where it is now the only thing keeping it.
    ///
    /// Production edit that makes it fail: delete the
    /// `entries.contains(where: { $0.worktreePath == record.worktreePath })`
    /// arm from `resolveUnresolved` - the row falls through to the branch
    /// -match repair and then to `.unknown`.
    @Test func creatingResolvesToActiveWhenGitListsTheWorktree() async throws {
        let root = makeTempRoot()
        let repoPath = root.appendingPathComponent("repo", isDirectory: true).path
        let worktreeDir = root.appendingPathComponent("worktree-active", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .success(porcelain([
            (path: repoPath, branch: "main"),
            (path: worktreeDir.path, branch: "feature"),
        ]))

        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: repoPath, worktreePath: worktreeDir.path, branch: "feature", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler asked git exactly once; it made \(git.invocations.count) calls")
        #expect(registry.record(id: record.id)?.state == .active)
    }

    /// `.creating`, NOT registered in git, and the directory is absent -
    /// `git worktree add` never actually succeeded before the crash.
    ///
    /// **T-1: moved onto the scripted seam.** This is the test whose
    /// observed red, `.abandoned`, started this slice: it was reporting a
    /// production conflation (an inconclusive `git worktree list` committed
    /// as a conclusive "the repo is gone") and never a defect in the
    /// classification it exists to check. That conflation is now `T-NEW-1`
    /// and `T-NEW-2`'s subject, directly, and this case is back to testing
    /// only what it names. The directory must be genuinely absent on disk:
    /// its absence is the discriminator between `.failedCreate` and
    /// `.unknown`.
    ///
    /// Production edit that makes it fail: in `resolveUnresolved`, write
    /// `.unknown` instead of `.failedCreate` in the
    /// `catch CanonicalizationError.doesNotExist` arm.
    @Test func creatingResolvesToFailedCreateWhenNotRegisteredAndDirectoryIsAbsent() async throws {
        let root = makeTempRoot()
        let repoPath = root.appendingPathComponent("repo", isDirectory: true).path
        let neverCreatedPath = root.appendingPathComponent("never-created-\(UUID().uuidString)").path
        try #require(!FileManager.default.fileExists(atPath: neverCreatedPath), "setup: the worktree directory must be genuinely absent - its absence is what distinguishes .failedCreate from .unknown")

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .success(porcelain([(path: repoPath, branch: "main")]))

        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: repoPath, worktreePath: neverCreatedPath, branch: "feature", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler asked git exactly once; it made \(git.invocations.count) calls")
        #expect(registry.record(id: record.id)?.state == .failedCreate)
    }

    /// `.creating`, NOT registered in git, but the directory DOES exist -
    /// resolves to `.unknown`, and is explicitly NEVER auto-deleted (this
    /// suite has no `removeItem` call anywhere, and this test asserts the
    /// directory survives as the positive proof of that).
    ///
    /// **T-1: moved onto the scripted seam.** Same reasoning as the two
    /// cases above. The directory is still real, because its presence is
    /// the discriminator this case turns on and because the
    /// "never auto-deleted" assertion needs something real to survive.
    ///
    /// Production edit that makes it fail: in `resolveUnresolved`, write
    /// `.failedCreate` unconditionally instead of consulting
    /// `CanonicalPathGuard.canonical`.
    @Test func creatingResolvesToUnknownWhenDirectoryExistsButIsNotRegistered() async throws {
        let root = makeTempRoot()
        let repoPath = root.appendingPathComponent("repo", isDirectory: true).path
        let orphanedDir = root.appendingPathComponent("orphaned-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanedDir, withIntermediateDirectories: true)
        let canonicalOrphanedPath = try CanonicalPathGuard.canonical(orphanedDir.path)

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .success(porcelain([(path: repoPath, branch: "main")]))

        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: repoPath, worktreePath: canonicalOrphanedPath, branch: "never-registered", state: .creating)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler asked git exactly once; it made \(git.invocations.count) calls")
        #expect(registry.record(id: record.id)?.state == .unknown)
        #expect(FileManager.default.fileExists(atPath: orphanedDir.path), "an .unknown row must never have its directory deleted")
    }

    // MARK: - Review finding 5: .unknown repairs a stale, non-canonical stored path

    /// Reproduces the exact scenario named in review finding 5: creation's
    /// own path-repair `updatePath` call (`PaneWorkspace.createWorktreePane`)
    /// failed to persist, so the row is `.unknown` with the PRE-canonicalization
    /// path stored, while `git worktree add` itself records the canonical
    /// path. `FileManager.default.temporaryDirectory` is `/var/...`,
    /// symlinked from the canonical `/private/var/...`, so the un-canonicalized
    /// `worktreeDir.path` used here really does differ from what
    /// `git worktree list --porcelain` reports - the same "does not match
    /// any exact stored path" state `resolveUnresolved` used to leave
    /// stranded. "Check Now" (`reconcileAtLaunch`) must repair it via the
    /// same `(repoPath, branch)` match `reconcileActivePath` already uses.
    /// Falsifying edit: delete the branch-match repair branch added to
    /// `resolveUnresolved`.
    @Test func unknownRepairsANonCanonicalStoredPathViaBranchMatchAndBecomesActive() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("stale-path-worktree", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "stale-path-feature", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        #expect(canonicalWorktreePath != worktreeDir.path, "setup: the temp root must actually differ from its canonical form for this test to mean anything")

        let registry = makeRegistry()
        // Deliberately the NON-canonical path - what a failed `updatePath`
        // persistence at creation would have left behind.
        let record = registry.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: worktreeDir.path, branch: "stale-path-feature", state: .unknown))
        try #require(record != nil, "setup: insert failed")

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        let reloaded = registry.record(id: record!.id)
        #expect(reloaded?.state == .active)
        #expect(reloaded?.worktreePath == canonicalWorktreePath)
    }

    // MARK: - Row 14: .active whose path moved

    /// A currently `.active` row whose stored path git no longer lists AS-IS,
    /// but whose BRANCH matches a real, differently-located worktree - the
    /// worktree was moved (`git worktree move`), not deleted; `worktreePath`
    /// is updated to the new location. Falsifying edit: delete the
    /// `entries.first(where: { $0.branch == record.branch })` branch-match
    /// fallback in `reconcileActivePath` - this row would then fall through
    /// to `.unknown` instead of following the move.
    @Test func activeUpdatesWorktreePathWhenGitWorktreeMoveRelocatedIt() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let originalPath = root.appendingPathComponent("original-location", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "moved-feature", originalPath.path, "main"], in: repoDir)
        let canonicalOriginalPath = try CanonicalPathGuard.canonical(originalPath.path)
        let newPath = root.appendingPathComponent("new-location", isDirectory: true)
        try GitFixture.run(["worktree", "move", canonicalOriginalPath, newPath.path], in: repoDir)
        let canonicalNewPath = try CanonicalPathGuard.canonical(newPath.path)
        #expect(canonicalNewPath != canonicalOriginalPath) // setup: genuinely a different path

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)

        // SP-F7, added at T-1 (2026-09-20 Flaky Suite Repair). The four
        // classification cases above moved onto `ScriptedGitWorktreeService`,
        // which deletes the only evidence in this codebase that `git
        // worktree list --porcelain`'s emitted path string is BYTE-EQUAL to
        // `CanonicalPathGuard.canonical` of the same directory. That
        // equality is the unstated premise of `entries.contains(where: {
        // $0.worktreePath == record.worktreePath })`, and no scripted test
        // can hold it: a script that emits whatever the test computed
        // asserts only about itself. Asserted here, against the real binary
        // and this suite's own real repository, BEFORE the behaviour under
        // test runs - so a divergence between git's path formatting and
        // this app's `realpath` reads as the named premise failure it is
        // rather than as a reconciler defect.
        let realPorcelain = try GitFixture.run(["worktree", "list", "--porcelain"], in: repoDir)
        let realEntries = WorktreeReconciler.parsePorcelain(realPorcelain)
        try #require(realEntries.count >= 2, "premise: the real porcelain listing names the repo and the moved worktree; it named \(realEntries.count) entries: \(realPorcelain)")
        try #require(
            realEntries.contains(where: { $0.worktreePath == canonicalNewPath }),
            "premise: git's own emitted worktree path is byte-equal to CanonicalPathGuard.canonical of the same directory. It is not: git emitted \(realEntries.map(\.worktreePath)) and realpath computed \(canonicalNewPath). Every `entries.contains(where: { $0.worktreePath == record.worktreePath })` comparison in WorktreeReconciler depends on this equality"
        )
        try #require(
            realEntries.contains(where: { $0.branch == "moved-feature" }),
            "premise: git reports the moved worktree's branch as the plain short name the reconciler's branch-match fallback compares against; it reported \(realEntries.map { $0.branch ?? "nil" })"
        )

        let registry = makeRegistry()
        // The row still names the OLD, now-stale path - exactly the state a
        // crash mid-move, or simply never having heard about the move,
        // would leave behind.
        let record = registry.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalOriginalPath, branch: "moved-feature", state: .active))
        try #require(record != nil, "setup: insert failed")

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        // Re-canonicalized rather than compared byte-for-byte against
        // `canonicalNewPath`: `git worktree list --porcelain`'s own path
        // formatting is not guaranteed to be byte-identical to this test's
        // independently-computed `realpath`, only to resolve to the SAME
        // real directory - which is the actual property under test (the
        // stored path now points at wherever the worktree really moved to).
        let updatedPath = try #require(registry.record(id: record!.id)?.worktreePath)
        #expect(updatedPath != canonicalOriginalPath, "expected the reconciler to have updated the stale path")
        // A `do`/`catch`, not a bare `try`: if the reconciler left
        // `worktreePath` pointing at the now-gone OLD location (the failure
        // mode this test guards against), re-canonicalizing it throws
        // `.doesNotExist` - which must surface as a clear, named issue on
        // THIS property, never as an uncaught error that aborts the test
        // with a generic "Caught error" and no indication of what was
        // actually being checked.
        do {
            let resolvedUpdatedPath = try CanonicalPathGuard.canonical(updatedPath)
            #expect(resolvedUpdatedPath == canonicalNewPath, "expected \(updatedPath) to resolve to the same real directory as \(canonicalNewPath)")
        } catch {
            Issue.record("expected \(updatedPath) to resolve to the same real directory as \(canonicalNewPath), but canonicalization threw: \(error)")
        }
        #expect(registry.record(id: record!.id)?.state == .active)
    }

    /// An `.active` row that matches NEITHER by path NOR by branch resolves
    /// to `.unknown` - never guessed at further.
    ///
    /// **T-1: moved onto the scripted seam.** The listing is deliberately
    /// NON-empty (it names the main repo's own worktree): "git listed
    /// things, none of them this row" is the state production presents,
    /// and an empty listing would also pass while proving less.
    ///
    /// Production edit that makes it fail: in `reconcileActivePath`, widen
    /// the branch-match fallback to accept a nil-branch entry, or drop the
    /// `else { .unknown }` arm so a missing worktree is left `.active`.
    @Test func activeResolvesToUnknownWhenNeitherPathNorBranchMatches() async throws {
        let root = makeTempRoot()
        let repoPath = root.appendingPathComponent("repo", isDirectory: true).path
        let ghostPath = root.appendingPathComponent("ghost-worktree").path

        let git = ScriptedGitWorktreeService()
        git.listPorcelainResult = .success(porcelain([(path: repoPath, branch: "main")]))

        let registry = makeRegistry()
        let record = try #require(
            registry.insert(WorktreeRecord(repoPath: repoPath, worktreePath: ghostPath, branch: "ghost-branch", state: .active)),
            "setup: insert failed"
        )

        await makeReconciler(worktrees: registry, gitService: git).reconcileAtLaunch()

        try #require(git.invocations.count == 1, "premise: the reconciler asked git exactly once; it made \(git.invocations.count) calls")
        #expect(registry.record(id: record.id)?.state == .unknown)
    }

    // MARK: - Row 25: .tearingDown resumes, never re-authorized

    @Test func tearingDownCallsResumeTeardownExactlyOnceForThatRow() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)

        let registry = makeRegistry()
        let record = registry.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: root.appendingPathComponent("tearing-down").path, branch: "feature", state: .tearingDown))
        try #require(record != nil, "setup: insert failed")

        final class Box: @unchecked Sendable { var calledWith: [WorktreeID] = [] }
        let box = Box()
        let reconciler = makeReconciler(worktrees: registry, gitPath: gitPath) { id in box.calledWith.append(id) }

        await reconciler.reconcileAtLaunch()

        #expect(box.calledWith == [record!.id])
    }

    // MARK: - Row 19: parent repo unreachable -> .abandoned, deletes nothing

    /// Falsifying edit: replace `.abandoned` with any state that implies
    /// automatic recovery, or add a `FileManager` delete call anywhere in
    /// `handleUnreachableRepo`/`reconcileAtLaunch` - this test's directory
    /// existence assertion would catch the latter.
    @Test func unreachableRepoWithNoGitdirFallbackResolvesToAbandonedAndDeletesNothing() async throws {
        let root = makeTempRoot()
        // Neither `repoPath` nor `worktreePath` is a real git repository or
        // worktree at all - `git -C repoPath ...` fails, AND
        // `<worktreePath>/.git` (the gitdir-line fallback) does not exist
        // either, so `handleUnreachableRepo` has no recovery path left.
        let bogusRepoPath = root.appendingPathComponent("not-a-repo").path
        let orphanWorktreeDir = root.appendingPathComponent("orphan-worktree-no-gitdir", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanWorktreeDir, withIntermediateDirectories: true)

        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }

        let registry = makeRegistry()
        let record = registry.insert(WorktreeRecord(repoPath: bogusRepoPath, worktreePath: orphanWorktreeDir.path, branch: "feature", state: .active))
        try #require(record != nil, "setup: insert failed")

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        let reloaded = registry.record(id: record!.id)
        #expect(reloaded?.state == .abandoned)
        #expect(reloaded?.teardownError?.contains(orphanWorktreeDir.path) == true, "the abandoned message must name the exact path to remove by hand")
        #expect(FileManager.default.fileExists(atPath: orphanWorktreeDir.path), "an abandoned row must never have its directory deleted")
    }

    // MARK: - Terminal states are never auto-resolved

    @Test func failedCreateAndAbandonedRowsAreNeverTouched() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)

        let registry = makeRegistry()
        let failedRecord = registry.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: root.appendingPathComponent("failed").path, branch: "failed-branch", state: .failedCreate, teardownError: "original error"))
        let abandonedRecord = registry.insert(WorktreeRecord(repoPath: "/does/not/exist", worktreePath: root.appendingPathComponent("abandoned").path, branch: "abandoned-branch", state: .abandoned, teardownError: "original abandon reason"))
        try #require(failedRecord != nil && abandonedRecord != nil, "setup: insert failed")

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        #expect(registry.record(id: failedRecord!.id)?.state == .failedCreate)
        #expect(registry.record(id: failedRecord!.id)?.teardownError == "original error")
        #expect(registry.record(id: abandonedRecord!.id)?.state == .abandoned)
        #expect(registry.record(id: abandonedRecord!.id)?.teardownError == "original abandon reason")
    }

    // MARK: - Purge .removed rows older than 30 days

    @Test func purgesRemovedRowsOlderThan30DaysButKeepsRecentOnes() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()

        let registry = makeRegistry()
        let oldRecord = registry.insert(WorktreeRecord(
            repoPath: root.appendingPathComponent("old-repo").path,
            worktreePath: root.appendingPathComponent("old-worktree").path,
            branch: "old",
            state: .removed,
            removedAt: Date().addingTimeInterval(-31 * 24 * 60 * 60)
        ))
        let recentRecord = registry.insert(WorktreeRecord(
            repoPath: root.appendingPathComponent("recent-repo").path,
            worktreePath: root.appendingPathComponent("recent-worktree").path,
            branch: "recent",
            state: .removed,
            removedAt: Date()
        ))
        try #require(oldRecord != nil && recentRecord != nil, "setup: insert failed")
        #expect(registry.records.count == 2) // setup

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        #expect(registry.record(id: oldRecord!.id) == nil, "a .removed row older than 30 days must be purged")
        #expect(registry.record(id: recentRecord!.id) != nil, "a recently-removed row must survive the purge")
    }

    // MARK: - Never deletes anything, whole-suite structural check

    /// This test's own directory scan is `WorktreeSourceScanTests`'s job;
    /// this is the behavioural companion - a full `reconcileAtLaunch()` pass
    /// across every non-terminal state above must never remove a directory
    /// this test created. Runs the busiest single scenario (the moved-path
    /// case, which touches the most real git state) and checks every
    /// directory this test file created anywhere is still present afterward.
    @Test func reconcileAtLaunchNeverDeletesADirectoryAcrossAFullPass() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("still-here", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "still-here", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        let registry = makeRegistry()
        registry.insert(WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "still-here", state: .active))

        await makeReconciler(worktrees: registry, gitPath: gitPath).reconcileAtLaunch()

        #expect(FileManager.default.fileExists(atPath: repoDir.path))
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path))
    }
}
