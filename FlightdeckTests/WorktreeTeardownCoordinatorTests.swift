import Foundation
import Testing
@testable import Flightdeck

/// `WorktreeTeardownCoordinator` - safety properties P4, P5, P6, P2's second
/// enforcement point, and recovery matrix rows 13, 21-25, 37. Driven against
/// REAL, throwaway `git` repositories (`GitFixture`) wherever the property
/// under test genuinely needs `git worktree remove`'s real behaviour (dirty
/// tree, lock); the pane-overlap and read-only refusals need no real git at
/// all and are tested with a plain `InMemoryWorktreeStore`.
///
/// `homeDirectory` is always overridden to a per-test SCRATCH directory,
/// never the real machine's home - P4a scope: `homeDirectory` is currently
/// unused by `WorktreeTeardownCoordinator` itself (DerivedData sweeping,
/// which read it, is deferred to P4b), but the parameter and this
/// scratch-directory discipline stay so P4b's reintroduction does not need
/// to touch every call site in this file again.
/// `.serialized` for the same reason `WorktreeReconcilerTests` uses it: this
/// suite's tests each spawn several REAL `git` subprocesses, and Swift
/// Testing's default cross-`@Test` parallelism compounds with every OTHER
/// git-heavy suite's own concurrency to produce CPU/fork contention on the
/// CI host - observed directly as unrelated tests (`GitBranchProbe`'s 5s
/// timeout) missing their deadline under load, not as any real defect.
@MainActor
@Suite("WorktreeTeardownCoordinator", .serialized)
struct WorktreeTeardownCoordinatorTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-teardown-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// P4b-1: an empty, `rootWasReadable: true` match set - none of THIS
    /// file's tests set up a DerivedData root at all, so there is nothing
    /// for the disk cleanup step to find regardless of policy.
    /// `DerivedDataTeardownSequencingTests.swift` is where a real
    /// `DerivedDataMatchSet` is constructed and exercised.
    private func emptyDerivedData(worktreePath: String = "/tmp/irrelevant") -> DerivedDataSweeper.DerivedDataMatchSet {
        DerivedDataSweeper.DerivedDataMatchSet(worktreePath: worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
    }

    private func authorization(count: Int = 0, force: Bool = false, deleteBranch: Bool = false) -> WorktreeTeardownCoordinator.TeardownAuthorization {
        .init(uncommittedChangeCount: count, allowsForce: force, alsoDeleteBranch: deleteBranch, confirmedAt: Date(), derivedData: emptyDerivedData())
    }

    private func porcelainChangeCount(in directory: URL) throws -> Int {
        let output = try GitFixture.run(["status", "--porcelain"], in: directory)
        return output.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    // MARK: - P4: no record

    @Test func tearDownWithAnUnknownWorktreeIDRefusesWithNoRecord() async {
        let registry = WorktreeRegistry(store: InMemoryWorktreeStore(), isReadOnly: false)
        registry.load()
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: makeTempRoot().path)

        let outcome = await coordinator.tearDown(
            worktreeID: WorktreeID(),
            authorization: authorization(),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .refused(.noRecord))
    }

    // MARK: - Row 37: read-only database

    @Test func tearDownRefusesToStartWhenTheDatabaseIsReadOnly() async throws {
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: "/tmp/does-not-matter-repo", worktreePath: "/tmp/does-not-matter-worktree", branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: true)
        registry.load()
        #expect(registry.record(id: record.id) != nil) // setup: the row is genuinely visible despite read-only

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: makeTempRoot().path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .refused(.readOnlyDatabase))
    }

    // MARK: - Row 24: git unavailable

    @Test func tearDownRefusesWhenNoGitPathIsProvided() async throws {
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: "/tmp/does-not-matter-repo", worktreePath: "/tmp/does-not-matter-worktree", branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: makeTempRoot().path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(),
            gitPath: nil,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .refused(.gitUnavailable))
        // Never even reached `.tearingDown` - the row is untouched.
        #expect(registry.record(id: record.id)?.state == .active)
    }

    // MARK: - P6: a live or persisted pane still inside the worktree

    /// **Bug found and fixed while running P6's falsification**: the
    /// original version stored `record.worktreePath` as the RAW,
    /// non-canonicalized `worktreeDir.path` (under `FileManager.default
    /// .temporaryDirectory`, which resolves through a `/var` ->
    /// `/private/var` symlink). In the CORRECT implementation this test
    /// still passed, because `blockingPanes`'s refusal fires before the
    /// realpath re-check ever runs - but that made this test unable to
    /// prove P6 SPECIFICALLY: falsifying `blockingPanes` to always return
    /// empty (P6's own named falsification) surfaced this fixture's latent
    /// mismatch instead, refusing with `.pathNoLongerResolvesToTheRecordedTarget`
    /// rather than failing to refuse at all - a "false pass" for the wrong
    /// reason that would have hidden a genuine P6 regression. Canonicalizing
    /// `worktreePath` up front removes that confound.
    @Test func tearDownRefusesWhenALivePaneIsStillInsideTheWorktree() async throws {
        let root = makeTempRoot()
        let worktreeDir = root.appendingPathComponent("worktree-with-pane", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: canonicalWorktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let blockingPaneID = PaneID()
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [(blockingPaneID, "Blocking Pane", canonicalWorktreePath)],
            persistedFolders: []
        )

        #expect(outcome == .refused(.paneStillOpen(blockingPaneID, displayName: "Blocking Pane", folderPath: canonicalWorktreePath)))
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path), "a refused teardown must never touch the directory")
    }

    /// **P4a amendment section C.4's second restructuring policy, named
    /// test.** A pane's folder failing to canonicalize (a pane dormant on
    /// a vanished folder) must never permanently block a legitimate
    /// teardown of an unrelated worktree - it is logged `.notice` and
    /// treated as NOT blocking, not refused as an undecidable overlap.
    /// Falsifying edit: have `blockingPanes` treat a canonicalization
    /// failure on a CANDIDATE folder as blocking (fail closed on the wrong
    /// side) - this worktree would then never be removable again.
    @Test func aPaneFolderThatCannotCanonicalizeIsNeverTreatedAsBlocking() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("overlap-vanished-pane", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "overlap-vanished-pane", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "overlap-vanished-pane", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        // A pane record naming a folder that no longer exists anywhere on
        // disk - the "dormant on a vanished folder" shape.
        let vanishedPaneID = PaneID()
        let vanishedFolder = root.appendingPathComponent("never-created-\(UUID().uuidString)", isDirectory: true).path

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0),
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: [(vanishedPaneID, "Vanished Pane", vanishedFolder)]
        )

        #expect(outcome == .removed, "a pane folder that cannot canonicalize must never block an unrelated worktree's teardown")
    }

    /// The closing pane's OWN folder must never block its own teardown -
    /// `excluding: closingPaneID` in `blockingPanes`.
    @Test func tearDownDoesNotRefuseOnTheClosingPanesOwnFolder() async throws {
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(named: "repo", in: root)
        let worktreeDir = root.appendingPathComponent("worktree-closing-itself", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "closing-itself", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "closing-itself", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let closingPaneID = PaneID()
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0),
            gitPath: gitPath,
            closingPaneID: closingPaneID,
            liveFolders: [(closingPaneID, "Closing Pane", canonicalWorktreePath)],
            persistedFolders: []
        )

        #expect(outcome == .removed, "the pane driving its OWN close must never block its own worktree's teardown")
    }

    // MARK: - P2's second enforcement point: symlink swapped in at the recorded path

    /// **P4a amendment section E.3.** Renamed from
    /// `tearDownRefusesWhenTheRecordedPathHasBeenReplacedBySymlinkToADifferentLocation`
    /// and extended with the row-15/A.1 persistence assertion - the refusal
    /// alone was already covered; what row 15 actually requires (persisting
    /// `.unknown` plus a `teardownError`) was not.
    ///
    /// **Expected RED.** `runPrechecks` returns `.failure(
    /// .pathNoLongerResolvesToTheRecordedTarget)` directly - nothing in
    /// `WorktreeTeardownCoordinator` ever calls `worktrees.updateState(...)`
    /// for this refusal (there is no `persistRefusal` yet, section A). The
    /// row therefore stays exactly `.active` with `teardownError == nil`,
    /// not `.unknown` with a message naming both paths. Falsifying edit
    /// (post-round-3): delete the `persistRefusal` call this refusal routes
    /// through - reddens again, identically.
    @Test func tearDownRefusesAndMarksUnknownWhenTheRecordedPathWasReplacedBySymlink() async throws {
        let root = makeTempRoot()
        let originalDir = root.appendingPathComponent("original", isDirectory: true)
        try FileManager.default.createDirectory(at: originalDir, withIntermediateDirectories: true)
        let canonicalOriginalPath = try CanonicalPathGuard.canonical(originalDir.path)

        // Swap: remove the real directory, put a symlink at the EXACT same
        // path pointing somewhere else entirely.
        try FileManager.default.removeItem(atPath: canonicalOriginalPath)
        let elsewhereDir = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhereDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: canonicalOriginalPath, withDestinationPath: elsewhereDir.path)

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: canonicalOriginalPath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .refused(.pathNoLongerResolvesToTheRecordedTarget))
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.state == .unknown, "row 15's required persisted state")
        #expect(reloaded.teardownError != nil, "row 15's required teardownError naming recorded and resolved paths")
    }

    // MARK: - P5 / row 22: the confirmed change count is re-checked live

    @Test func tearDownRefusesWhenTheChangeCountChangedSinceConfirmation() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("dirty-worktree", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "dirty-feature", worktreeDir.path, "main"], in: repoDir)
        // Genuinely dirty it now, AFTER the authorization below claims 0.
        try Data("changed".utf8).write(to: worktreeDir.appendingPathComponent("file.txt"))
        let actualCount = try porcelainChangeCount(in: worktreeDir)
        try #require(actualCount > 0, "setup: the worktree must actually be dirty for this test to mean anything")

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "dirty-feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0, force: true), // confirmed against a STALE count of 0
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .refused(.changeCountChanged(expected: 0, found: actualCount)))
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path), "a refused teardown must never touch the directory, even with allowsForce true")
    }

    // MARK: - Row 21: dirty tree without force

    @Test func dirtyWorktreeWithoutForceFailsAndLeavesTheRowActiveWithTheGitErrorAndThePaneStillClosable() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("dirty-no-force", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "dirty-no-force", worktreeDir.path, "main"], in: repoDir)
        try Data("changed".utf8).write(to: worktreeDir.appendingPathComponent("file.txt"))
        let actualCount = try porcelainChangeCount(in: worktreeDir)
        try #require(actualCount > 0, "setup: the worktree must actually be dirty")

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "dirty-no-force", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: actualCount, force: false),
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(failedRecord.state == .active)
        #expect(failedRecord.teardownError != nil && !(failedRecord.teardownError!.isEmpty))
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path), "the worktree is still fully intact - nothing may be force-deleted")
    }

    // MARK: - Row 23: locked worktree, never auto-unlocked

    @Test func lockedWorktreeFailsEvenWithForceAndIsNeverAutoUnlocked() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("locked-worktree", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "locked-feature", worktreeDir.path, "main"], in: repoDir)
        try GitFixture.run(["worktree", "lock", "--reason", "flightdeck test lock", worktreeDir.path], in: repoDir)

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "locked-feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        // allowsForce: true - a single `-f` never overrides a LOCK; only
        // `git worktree unlock` (never called anywhere in this codebase)
        // would, and this coordinator deliberately never calls it.
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0, force: true),
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed for a locked worktree, got \(outcome)")
            return
        }
        #expect(failedRecord.state == .active)
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path))
        // Positive proof the lock itself is still in place - this coordinator
        // never calls `git worktree unlock`.
        let listOutput = try GitFixture.run(["worktree", "list", "--porcelain"], in: repoDir)
        #expect(listOutput.contains("locked"), "the worktree must still be reported as locked - never auto-unlocked")
    }

    // MARK: - Row 13: worktree deleted outside the app

    @Test func worktreeDeletedOutsideTheAppSkipsGitRemoveAndStillCompletesTheOtherSteps() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("deleted-outside", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "deleted-outside", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        // Simulate "the user deleted it in Finder" - remove the directory
        // WITHOUT going through git at all.
        try FileManager.default.removeItem(atPath: canonicalWorktreePath)
        #expect(!FileManager.default.fileExists(atPath: canonicalWorktreePath)) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "deleted-outside", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0), // P5's status re-check is skipped entirely for a missing directory
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed)
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.gitRemoved == true)
        #expect(reloaded.removedAt != nil)
    }

    // MARK: - Happy path: a real, clean worktree tears down completely

    @Test func aCleanWorktreeTearsDownCompletelyAndGitNoLongerListsIt() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("clean-worktree", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "clean-feature", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "clean-feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(count: 0, deleteBranch: true),
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed)
        #expect(!FileManager.default.fileExists(atPath: canonicalWorktreePath), "git worktree remove must have actually removed the directory")
        let listOutput = try GitFixture.run(["worktree", "list", "--porcelain"], in: repoDir)
        #expect(!listOutput.contains(canonicalWorktreePath))
        let branchOutput = try GitFixture.run(["branch", "--list", "clean-feature"], in: repoDir)
        #expect(branchOutput.isEmpty, "alsoDeleteBranch:true must have actually deleted the branch")
    }

    // MARK: - Row 25: resume() short-circuits a step already flagged done

    /// **Row 25's own named idempotency claim.**
    ///
    /// **Opus review finding F2: this test was vacuous before this
    /// rebuild.** The old fixture's `worktreePath` was never created, so
    /// `runPrechecks` set `directoryIsMissing` regardless of `gitRemoved`,
    /// and `runSteps` skips `git worktree remove` on the
    /// `directoryIsMissing` branch REGARDLESS of the flag - deleting the
    /// `if !record.gitRemoved` guard around it left the old test green,
    /// because `directoryIsMissing` alone was already enough to skip the
    /// call. This rebuild uses a REAL `GitFixture` repo and worktree (so
    /// `directoryIsMissing` is genuinely `false`) plus a
    /// `ScriptedGitWorktreeService` whose `invocations` log proves
    /// `remove` specifically never ran - the only way to attribute the
    /// skip to the `gitRemoved` flag rather than to the directory being
    /// absent.
    ///
    /// Falsify: delete the `if !record.gitRemoved` guard in `runSteps`.
    @Test func resumeNeverReRunsAStepAlreadyFlaggedDone() async throws {
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("resume-idempotent-worktree")
        try GitFixture.run(["worktree", "add", "-b", "resume-idempotent-feature", worktreeDir.path, "main"], in: repoDir)
        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        #expect(FileManager.default.fileExists(atPath: canonicalWorktreePath), "setup: the worktree directory must genuinely exist, so a skip can only be attributed to gitRemoved, never to directoryIsMissing")

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(
            repoPath: canonicalRepoPath,
            worktreePath: canonicalWorktreePath,
            branch: "resume-idempotent-feature",
            state: .tearingDown,
            gitRemoved: true // already done - must NOT re-run
        )
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service)
        let outcome = await coordinator.resume(worktreeID: record.id, gitPath: "/usr/bin/env", liveFolders: [], persistedFolders: [])

        #expect(outcome == .removed)
        #expect(!service.invocations.contains { $0.arguments.contains("remove") }, "git worktree remove must never run for a row already flagged gitRemoved")
    }

    /// `resume(...)` never re-decides to force-discard uncommitted work -
    /// it runs `git worktree remove` WITHOUT `-f` regardless of what an
    /// earlier (now-lost) authorization might have allowed. A genuinely
    /// still-dirty worktree therefore fails this step again and stays
    /// retryable, exactly like the non-resume dirty-without-force case.
    @Test func resumeNeverForcesEvenForAStepNotYetFlaggedDone() async throws {
        guard let gitPath = GitFixture.resolveGitPath() else {
            Issue.record("setup: no git executable resolved on this machine")
            return
        }
        let root = makeTempRoot()
        let repoDir = try GitFixture.makeRepo(in: root)
        let worktreeDir = root.appendingPathComponent("resume-dirty", isDirectory: true)
        try GitFixture.run(["worktree", "add", "-b", "resume-dirty", worktreeDir.path, "main"], in: repoDir)
        try Data("changed".utf8).write(to: worktreeDir.appendingPathComponent("file.txt"))

        let canonicalRepoPath = try CanonicalPathGuard.canonical(repoDir.path)
        let canonicalWorktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: canonicalRepoPath, worktreePath: canonicalWorktreePath, branch: "resume-dirty", state: .tearingDown, gitRemoved: false)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path)
        let outcome = await coordinator.resume(worktreeID: record.id, gitPath: gitPath, liveFolders: [], persistedFolders: [])

        guard case .failed = outcome else {
            Issue.record("expected resume() to fail on a still-dirty worktree rather than force through it, got \(outcome)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: worktreeDir.path))
    }
}
