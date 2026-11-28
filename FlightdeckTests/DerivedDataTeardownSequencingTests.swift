import Foundation
import Testing
@testable import Flightdeck

/// Drives `WorktreeTeardownCoordinator` end to end against real, throwaway
/// temp directories and a `ScriptedGitWorktreeService` - property D1
/// (the frozen set bounds what execution deletes), D2 (the predicate
/// never requires the worktree directory to exist), D3 (nothing is
/// deleted while the worktree still exists), D5 (unregister-before-delete),
/// and recovery matrix rows 28b, 29, 30, 31, 32, 52, 53, 54, 55, 56, 58
/// (execution side), 62.
///
/// **F9 (P4b-1 review) correction: rows 31 and 32 were named in this list
/// before K4b/K4c existed to actually drive them end to end** - `.toolUnavailable`/
/// `.reportedFailure` were never scripted anywhere in this file, so
/// `launchServicesUnregistered == false` was never exercised. K4b/K4c close
/// that gap; this header claim is accurate as of their addition, not
/// merely aspirational.
///
/// **Why this drives the COORDINATOR, not `DerivedDataSweeper` directly**
/// (the P4a-era mistake this rebuild exists to not repeat): the deleted
/// first attempt's own `DerivedDataSweeperTests` called `matches` directly
/// with the worktree still present on disk - correct about the pure
/// function, blind to the sequencing bug, because production calls the
/// predicate AFTER `git worktree remove` has already run. `onRemove`
/// below actually deletes the worktree directory, mimicking real git, and
/// FIRST asserts the directory still exists - so a future edit that stops
/// deleting it fails loudly here instead of silently making these tests
/// vacuous.
@MainActor
@Suite("DerivedData teardown sequencing", .serialized)
struct DerivedDataTeardownSequencingTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-derived-data-sequencing-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `#require(workspacePath != worktreePath)` - the shared fixture
    /// discipline (plan section 4.2 point 4) that keeps a future edit from
    /// "simplifying" this back into the shape that hid the original bug.
    @discardableResult
    private func writeInfoPlist(workspacePath: String, at candidate: URL, worktreePath: String) throws -> URL {
        try #require(workspacePath != worktreePath, "fixture bug: WorkspacePath must name the project FILE, never the worktree directory itself")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let plist = ["WorkspacePath": workspacePath]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: candidate.appendingPathComponent("info.plist"))
        return candidate
    }

    private func authorization(count: Int = 0, force: Bool = false, derivedData: DerivedDataSweeper.DerivedDataMatchSet) -> WorktreeTeardownCoordinator.TeardownAuthorization {
        .init(uncommittedChangeCount: count, allowsForce: force, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: derivedData)
    }

    // MARK: - K1: freeze-before-git-remove, dialog count equals what is deleted (D1, D2, rows 28b, 29)

    @Test func theMatchSetIsFrozenBeforeGitWorktreeRemoveAndTheDialogsCountEqualsWhatIsDeleted() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidateA = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-aaa"), worktreePath: worktreePath)
        let candidateB = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-bbb"), worktreePath: worktreePath)

        // Prompt-time freeze - the worktree directory still exists here,
        // exactly like `PaneWorkspace.buildTeardownPrompt`.
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 2, "setup: both candidates must be visible to the prompt-time freeze")

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = {
            // The exact instant real `git worktree remove` runs.
            #expect(FileManager.default.fileExists(atPath: worktreeDir.path), "the worktree directory must still exist when git worktree remove is invoked")
            try? FileManager.default.removeItem(at: worktreeDir)
        }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed)
        #expect(!FileManager.default.fileExists(atPath: worktreeDir.path))
        #expect(!FileManager.default.fileExists(atPath: candidateA.path), "row 29: both matching candidates must be removed, never first-match-wins")
        #expect(!FileManager.default.fileExists(atPath: candidateB.path))
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.derivedDataRemoved == true)
        #expect(reloaded.derivedDataMatchCount == 2, "the dialog's count (frozen.matches.count == 2) must equal what was actually deleted")
    }

    // MARK: - K2: a candidate that appears after the freeze is counted and left in place (row 52, D1)

    @Test func aCandidateThatAppearsAfterTheFreezeIsCountedAndLeftInPlace() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedDataRoot, withIntermediateDirectories: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        // Prompt-time freeze sees NOTHING yet.
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.isEmpty) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let appearedCandidate = derivedDataRoot.appendingPathComponent("Flightdeck-appeared", isDirectory: true)
        let service = ScriptedGitWorktreeService()
        service.onRemove = { [self] in
            try? FileManager.default.removeItem(at: worktreeDir)
            // A candidate that appears between confirmation and execution -
            // e.g. Xcode itself running a build against this worktree in
            // the gap.
            try? writeInfoPlist(workspacePath: projectFile, at: appearedCandidate, worktreePath: worktreePath)
        }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed, "an appeared-but-unauthorized candidate must never block teardown from completing")
        #expect(FileManager.default.fileExists(atPath: appearedCandidate.path), "the appeared candidate must be LEFT IN PLACE, never deleted")
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.derivedDataMatchCount == 0, "the appeared candidate must not be counted as removed")
        #expect(reloaded.teardownError?.contains("appeared after you confirmed") == true, "row 52 requires the appeared count to be named")
    }

    // MARK: - K3: a failed git worktree remove leaves every DerivedData folder intact (row 55, D3)

    @Test func aFailedGitWorktreeRemoveLeavesEveryDerivedDataFolderIntact() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-intact"), worktreePath: worktreePath)
        let infoPlist = candidate.appendingPathComponent("info.plist")
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 1) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.removeResult = .failed("worktree is dirty")
        // No `onRemove` deletion - a REAL failed `git worktree remove`
        // never touches the directory either.
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(failedRecord.state == .active)
        #expect(FileManager.default.fileExists(atPath: candidate.path), "the disk step must be UNREACHABLE before a successful git worktree remove")
        #expect(FileManager.default.fileExists(atPath: infoPlist.path))
        #expect(failedRecord.derivedDataRemoved == nil, "the disk step never ran at all - the column stays NULL, never false")
    }

    // MARK: - K4: every candidate's bundles are unregistered while that candidate still exists (D5, rows 31, 32)

    @Test func everyCandidatesBundlesAreUnregisteredWhileThatCandidateStillExists() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-bundled"), worktreePath: worktreePath)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Flightdeck.app"), withIntermediateDirectories: true)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.first?.bundlePaths.isEmpty == false) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let unregistrar = ScriptedLaunchServicesUnregistrar()
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot, launchServicesUnregistrar: unregistrar)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed)
        #expect(unregistrar.calls.count == 1)
        #expect(unregistrar.calls.first?.candidateStillExistedAtCallTime == true, "D5: lsregister -u must run BEFORE the candidate is deleted - a delete-first ordering would record false here")
    }

    // MARK: - K4b: lsregister missing/non-executable sets launchServicesUnregistered false, never blocks deletion (row 31)

    /// **F9 (P4b-1 review): row 31 was claimed in this file's own header
    /// but never actually tested end to end.** `.toolUnavailable` is what
    /// `LaunchServicesUnregistrar.unregister` scripts when `lsregister`
    /// itself is missing/non-executable - genuinely NOT RUN, unlike row
    /// 32's per-path non-zero exit below, which IS treated as done.
    ///
    /// Falsifying edit: delete the `.toolUnavailable` case check inside
    /// `WorktreeTeardownCoordinator.runSteps`'s `outcomes.contains(where:)`
    /// guard, leaving `launchServicesAllAvailable` permanently `true`.
    @Test func lsregisterUnavailableSetsLaunchServicesUnregisteredFalseButStillDeletesTheCandidate() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-tool-unavailable"), worktreePath: worktreePath)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Flightdeck.app"), withIntermediateDirectories: true)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.first?.bundlePaths.isEmpty == false) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let unregistrar = ScriptedLaunchServicesUnregistrar()
        unregistrar.scriptedOutcome = .toolUnavailable("lsregister is not executable")
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot, launchServicesUnregistrar: unregistrar)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed, "row 31: a missing lsregister must never block the git removal or the DerivedData delete")
        #expect(!FileManager.default.fileExists(atPath: candidate.path))
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.launchServicesUnregistered == false, "row 31: lsregister genuinely did not run, unlike row 32's per-path failure")
        #expect(reloaded.derivedDataRemoved == true)
    }

    // MARK: - K4c: lsregister -u non-zero for a path is treated as done, best effort (row 32)

    /// **F9 companion to K4b.** `.reportedFailure` is what `lsregister -u`
    /// scripts for a non-zero exit on a specific path - BEST EFFORT, so
    /// unlike row 31 this must NOT flip `launchServicesUnregistered` to
    /// `false`.
    ///
    /// Falsifying edit: widen the `.toolUnavailable` case check inside
    /// `WorktreeTeardownCoordinator.runSteps` to also match
    /// `.reportedFailure`, which would incorrectly set
    /// `launchServicesUnregistered = false` here too.
    @Test func lsregisterPerPathFailureIsTreatedAsDoneAndStillDeletesTheCandidate() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-reported-failure"), worktreePath: worktreePath)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Flightdeck.app"), withIntermediateDirectories: true)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.first?.bundlePaths.isEmpty == false) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let unregistrar = ScriptedLaunchServicesUnregistrar()
        unregistrar.scriptedOutcome = .reportedFailure("lsregister -u exited 1")
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot, launchServicesUnregistrar: unregistrar)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed)
        #expect(!FileManager.default.fileExists(atPath: candidate.path))
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.launchServicesUnregistered == true, "row 32: a per-path lsregister failure is best-effort and treated as done, never flips this false")
        #expect(reloaded.derivedDataRemoved == true)
    }

    // MARK: - K5: one failed removeItem leaves the row .tearingDown, the other candidate still removed (row 30)

    @Test func oneFailedRemoveItemLeavesTheRowTearingDownAndTheOtherCandidateStillRemoved() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let okCandidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-ok"), worktreePath: worktreePath)
        let failCandidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-fail"), worktreePath: worktreePath)
        // Removing a directory requires write permission on THAT directory
        // to unlink its own contents (its info.plist) first - 0500 (r-x,
        // no write) makes `removeItem` fail on `failCandidate` specifically
        // without touching `okCandidate` or the DerivedData root itself.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: failCandidate.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failCandidate.path) }

        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 2) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(failedRecord.state == .tearingDown, "row 30: every OTHER step already completed, so this stays retryable, never back to .active")
        #expect(!FileManager.default.fileExists(atPath: okCandidate.path), "the loop must CONTINUE to the other candidate rather than aborting")
        #expect(FileManager.default.fileExists(atPath: failCandidate.path), "the permission-refused candidate must survive")
        #expect(failedRecord.teardownError?.contains("Flightdeck-fail") == true, "row 30 requires the failing folder to be named")
        #expect(failedRecord.derivedDataRemoved == false)
    }

    // MARK: - K7: a resumed teardown re-derives the set after the worktree is gone (row 56, D2)

    @Test func aResumedTeardownRederivesTheSetAfterTheWorktreeIsGone() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-resume"), worktreePath: worktreePath)

        // Simulate an interrupted teardown: `git worktree remove` already
        // succeeded (the row is `.tearingDown`, `gitRemoved == true`), but
        // the process died before the disk step ran - the worktree
        // directory is genuinely gone by the time `resume` runs.
        try FileManager.default.removeItem(at: worktreeDir)
        try #require(!FileManager.default.fileExists(atPath: worktreeDir.path), "setup: the worktree directory must genuinely not exist when resume runs")

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .tearingDown, gitRemoved: true)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.resume(worktreeID: record.id, gitPath: "/usr/bin/env", liveFolders: [], persistedFolders: [])

        #expect(outcome == .removed)
        #expect(!service.invocations.contains { $0.arguments.contains("remove") }, "git worktree remove must never re-run for a row already flagged gitRemoved")
        #expect(!FileManager.default.fileExists(atPath: candidate.path), "resume must re-derive and delete the DerivedData candidate even with no frozen authorization to intersect against")
    }

    // MARK: - K9: a frozen/recomputed candidate whose WorkspacePath changed mid-loop is not deleted (row 54)

    @Test func aCandidateWhoseWorkspacePathChangesBetweenRecomputeAndDeleteIsNotDeleted() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-changed"), worktreePath: worktreePath)
        try FileManager.default.createDirectory(at: candidate.appendingPathComponent("Build/Products/Debug/Flightdeck.app"), withIntermediateDirectories: true)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 1) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let unregistrar = ScriptedLaunchServicesUnregistrar()
        // Fires strictly BETWEEN `runSteps`' own recompute (which still
        // reads the ORIGINAL WorkspacePath) and `DerivedDataSweeper
        // .remove`'s own re-read for this same candidate - the exact
        // window row 54 names.
        unregistrar.onUnregisterCall = {
            let newPlist = ["WorkspacePath": projectFile + "-rebuilt"]
            let data = try? PropertyListSerialization.data(fromPropertyList: newPlist, format: .xml, options: 0)
            try? data?.write(to: candidate.appendingPathComponent("info.plist"))
        }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot, launchServicesUnregistrar: unregistrar)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed (the changed candidate could not be removed), got \(outcome)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: candidate.path), "a candidate whose WorkspacePath changed since it was read must survive")
        #expect(failedRecord.derivedDataRemoved == false)
    }

    // MARK: - K10: a frozen candidate that vanished between prompt-time freeze and execution is skipped without failing (row 53)

    @Test func aFrozenCandidateThatVanishedBeforeExecutionIsSkippedWithoutFailing() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-vanishing"), worktreePath: worktreePath)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 1) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = {
            try? FileManager.default.removeItem(at: worktreeDir)
            // The candidate itself vanishes (e.g. a manual `rm -rf`, or
            // Xcode's own cleanup) between the prompt-time freeze and this
            // execution's own recompute.
            try? FileManager.default.removeItem(at: candidate)
        }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        #expect(outcome == .removed, "a vanished candidate must never be reported as a failure")
        let reloaded = try #require(registry.record(id: record.id))
        #expect(reloaded.derivedDataRemoved == true)
        #expect(reloaded.derivedDataMatchCount == 0, "a candidate gone by execution time was never actually removed by this run")
    }

    // MARK: - K11: an unreadable DerivedData root AT EXECUTION TIME is never reported as unqualified success (F2, row 62)

    /// **F2 (P4b-1 review), recovery matrix row 62.** Distinct from row 26
    /// (the PROMPT-time freeze, `DerivedDataSweeperTests
    /// .anUnreadableRootReportsRootWasReadableFalseRatherThanZeroMatches`):
    /// this is the root EXISTING but becoming unreadable strictly BETWEEN
    /// the prompt-time freeze and `runSteps`' own execution-time recompute -
    /// permissions changed, an external volume unmounted, or (as scripted
    /// here) `chmod 000`. Before this fix, `recomputed` simply produced
    /// zero matches, `derivedDataAllSucceeded` stayed `true` (the loop over
    /// zero matches trivially "succeeds"), and the row was written
    /// `derivedDataRemoved == true` / `derivedDataMatchCount == 0` -
    /// indistinguishable from row 53's ordinary "genuinely already gone"
    /// case, and a false claim of complete success after a dialog that had
    /// promised to remove a real folder.
    ///
    /// **Deliberately EXISTS-but-unreadable, never merely absent** - a
    /// fixture that simply never created `derivedDataRoot` would exercise a
    /// DIFFERENT, non-failing path (the ordinary "never opened this
    /// worktree in Xcode" case row 26 already covers), which is exactly the
    /// false positive an earlier version of this fix produced across
    /// `WorktreeTeardownCoordinatorTests`/`PaneWorkspaceWorktreeWiringTests`
    /// before being caught by the remote suite and corrected.
    ///
    /// Falsifying edit: delete the `&& recomputeResult.rootExistsAtAll`
    /// half of `executionRootIsGenuinelyUnreadable`'s definition (i.e.
    /// derive it from `!recomputed.rootWasReadable` alone) inside
    /// `WorktreeTeardownCoordinator.runSteps` - this test still reddens the
    /// same way, but so does every OTHER teardown test whose fixture never
    /// creates `derivedDataRoot` at all, which is the tell that the edit
    /// reintroduced the absent/unreadable conflation rather than merely
    /// reverting THIS test's own fix.
    @Test func anUnreadableRootAtExecutionTimeIsNeverReportedAsUnqualifiedSuccess() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-root-goes-unreadable"), worktreePath: worktreePath)
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath)
        #expect(frozen.matches.count == 1) // setup
        #expect(frozen.rootWasReadable) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        // The permission is restored in `defer` so temp-directory cleanup
        // (handled by the OS, not this test) is never left blocked.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: derivedDataRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: derivedDataRoot.path) }
        try #require(!FileManager.default.isReadableFile(atPath: derivedDataRoot.path), "setup: the root must genuinely be unreadable at execution time")

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        guard case .failed(let failedRecord) = outcome else {
            Issue.record("expected .failed - an unreadable root at execution time must never be reported as unqualified success, got \(outcome)")
            return
        }
        #expect(failedRecord.state == .tearingDown, "retryable - git remove and prune already completed")
        #expect(failedRecord.derivedDataRemoved == false, "row 62: never true when the root itself could not be inspected")
        #expect(failedRecord.derivedDataMatchCount == 0)
        #expect(failedRecord.teardownError?.contains("could not be inspected") == true, "the message must be distinct from row 30's per-folder failure message")

        // Restore permissions before this assertion so the temp directory
        // itself can be enumerated for cleanup regardless of test outcome.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: derivedDataRoot.path)
        #expect(FileManager.default.fileExists(atPath: candidate.path), "nothing must be deleted when the root itself could not be inspected")
    }

    // MARK: - K12: the execution-time disk cleanup step genuinely leaves the main actor (F3, row 58's execution-side counterpart)

    /// **F3 (P4b-1 review).** `theFreezeAndSizeMeasurementDoNotStarveTheMainActor`
    /// in `PaneWorkspaceDiskCleanupWiringTests.swift` (K8) proves ONLY the
    /// PROMPT side (`PaneWorkspace.buildTeardownPrompt`) genuinely leaves
    /// the main actor - `WorktreeTeardownCoordinator.runSteps`'s own
    /// recompute-and-delete is a SEPARATE enforcement point, reachable
    /// directly through the coordinator without going through
    /// `PaneWorkspace` at all, and reproduced the identical main-thread-hang
    /// hazard on the EXECUTION side before this fix. A concurrent
    /// `MainActorPingCounter` "ping" task tries to get a turn on the main
    /// actor while `coordinator.tearDown(...)` runs against a
    /// several-thousand-file DerivedData candidate (forcing `freeze`'s own
    /// `bundlePaths(in:)` walk, and the subsequent `remove`'s recursive
    /// delete, to take measurable time).
    ///
    /// **The threshold is `> 0`, deliberately, for the identical reason K8's
    /// own doc comment gives**: if the recompute/delete ran ON the main
    /// actor, the ping task could not get a single turn until the whole
    /// synchronous call returned, and by then `pingTask.cancel()` has
    /// already run, so the buggy case is PROVABLY exactly zero.
    ///
    /// Falsifying edit: inside `WorktreeTeardownCoordinator.runSteps`,
    /// replace the `Task.detached(priority: .utility) { DerivedDataSweeper
    /// .freeze(...) }.value` recompute (or either `Task.detached { try
    /// DerivedDataSweeper.remove(...) }.value` per-candidate call) with a
    /// bare, un-detached call - still `nonisolated`, but under
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` that still runs ON the
    /// main actor, and this test reddens with `counter.count == 0`.
    @MainActor
    private final class MainActorPingCounter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    @Test func theExecutionTimeDiskCleanupDoesNotStarveTheMainActor() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = try writeInfoPlist(workspacePath: projectFile, at: derivedDataRoot.appendingPathComponent("Flightdeck-large"), worktreePath: worktreePath)
        let fileData = Data("x".utf8)
        for index in 0..<4000 {
            try fileData.write(to: candidate.appendingPathComponent("file-\(index).txt"))
        }
        let frozen = DerivedDataSweeper.freeze(root: derivedDataRoot, worktreePath: worktreePath, computeSizes: false)
        #expect(frozen.matches.count == 1) // setup

        let store = InMemoryWorktreeStore()
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try store.insert(record)
        let registry = WorktreeRegistry(store: store, isReadOnly: false)
        registry.load()

        let service = ScriptedGitWorktreeService()
        service.onRemove = { try? FileManager.default.removeItem(at: worktreeDir) }
        let coordinator = WorktreeTeardownCoordinator(worktrees: registry, homeDirectory: root.path, gitService: service, derivedDataRoot: derivedDataRoot)

        let counter = MainActorPingCounter()
        let pingTask = Task { @MainActor in
            while !Task.isCancelled {
                counter.increment()
                await Task.yield()
            }
        }

        let outcome = await coordinator.tearDown(
            worktreeID: record.id,
            authorization: authorization(derivedData: frozen),
            gitPath: "/usr/bin/env",
            closingPaneID: nil,
            liveFolders: [],
            persistedFolders: []
        )

        pingTask.cancel()
        _ = await pingTask.value

        #expect(outcome == .removed) // setup
        #expect(counter.count > 0, "the main actor got ZERO turns during coordinator.tearDown(...) - runSteps' disk cleanup step may not be genuinely detached")
    }
}
