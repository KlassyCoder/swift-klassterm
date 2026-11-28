import Foundation
import os

/// Refuses, or carries out, one worktree's teardown - `git worktree remove`,
/// `git worktree prune`, DerivedData cleanup, LaunchServices unregistration,
/// and an optional branch delete - in that order. `git worktree remove`
/// short-circuits to "already done" when `gitRemoved` is already set, which
/// is what makes a resumed (post-crash, or "Retry Teardown") call
/// idempotent for THAT step (row 25); the disk cleanup step is idempotent
/// for a different reason - see its own comment inside `runSteps` below.
///
/// **P4b-1**: DerivedData cleanup and LaunchServices unregistration are
/// implemented. `DerivedDataSweeper.remove(_:root:homeDirectory:)` IS this
/// type's one filesystem delete, reached only from `runSteps` below - see
/// that type's own header comment for the two independent bugs (D-A, D-B)
/// the deleted P4a-era first attempt had, both fixed here.
///
/// **Design decision D5: this type never deletes the worktree directory
/// itself.** `git worktree remove` owns that; if it fails, this surfaces the
/// failure and leaves the row retryable - it never falls back to a manual
/// `FileManager` delete.
///
/// GRDB-free, SwiftTerm-free signature: `tearDown(...)`/`resume(...)` take
/// plain `(PaneID, String, String)` tuples (id, display name, folder path)
/// for the pane-overlap check (P6) rather than `PaneSession`/`PaneRecord`
/// directly, so this type - and a test driving it - never needs to import
/// either module.
struct WorktreeTeardownCoordinator {
    /// P4a amendment section A.1: every refusal is EITHER persisted to its
    /// row (`persistedState`/`persistedMessage`) or explicitly named as one
    /// of the two that cannot be (`.noRecord`, `.readOnlyDatabase`) -
    /// `persistedState`/`persistedMessage` are both EXHAUSTIVE switches
    /// with NO `default:` (the `PaneRowView.badge(for:)` precedent), so
    /// adding a case fails to compile in both places until it is
    /// deliberately classified. This is P11's signature half.
    enum TeardownRefusal: Error, Equatable, CustomStringConvertible {
        /// P4: `worktreeID` names no row at all - nothing to persist to.
        case noRecord
        /// Row 37: the worktree database is read-only - destructive
        /// filesystem work whose record cannot be updated afterward is the
        /// fail-after-commit shape this refuses outright, before doing
        /// anything. Cannot be persisted (that is the whole point).
        case readOnlyDatabase
        /// P6: another pane still lives inside this worktree. Widened
        /// (P4a amendment section A.1) to carry the blocking pane's own
        /// display name and folder, so both the persisted `teardownError`
        /// and the banner can name it - an id alone is not "naming the
        /// blocking pane."
        case paneStillOpen(PaneID, displayName: String, folderPath: String)
        /// P2's second enforcement point: `realpath(storedPath) !=
        /// storedPath` while the path still exists - a symlink was swapped
        /// in at the recorded location.
        case pathNoLongerResolvesToTheRecordedTarget
        /// P5: the live `git status --porcelain` count no longer matches
        /// what the user was shown when they authorized this teardown.
        case changeCountChanged(expected: Int, found: Int)
        /// The freshly-read `git status --porcelain` itself could not be
        /// trusted (timed out, or failed to run) - fails CLOSED rather than
        /// proceeding on a stale authorized count.
        case repoUnreachable
        /// Row 24: no `git` executable resolved - teardown does not start
        /// at all; the pane still closes regardless (that decision is the
        /// caller's, not this type's).
        case gitUnavailable
        /// Row 49: `PaneWorkspace.teardownTasks` already holds an in-flight
        /// teardown `Task` for this worktree - a second `performTeardown`/
        /// `retryTeardown` call refuses rather than racing the first.
        /// Constructed by `PaneWorkspace`, not by this coordinator - never
        /// persisted (the row already carries whatever the IN-FLIGHT
        /// attempt is doing).
        case teardownAlreadyInFlight

        var description: String {
            switch self {
            case .noRecord:
                return "no worktree record with that id"
            case .readOnlyDatabase:
                return "the worktree database is read-only"
            case .paneStillOpen(let id, let displayName, let folderPath):
                return "another pane (\(displayName), \(id.rawValue.uuidString)) is still open inside this worktree at \(folderPath)"
            case .pathNoLongerResolvesToTheRecordedTarget:
                return "the worktree path no longer resolves to the location this app recorded"
            case .changeCountChanged(let expected, let found):
                return "the uncommitted change count changed since confirmation (expected \(expected), found \(found))"
            case .repoUnreachable:
                return "could not re-read the worktree's git status"
            case .gitUnavailable:
                return "no git executable was found"
            case .teardownAlreadyInFlight:
                return "a teardown for this worktree is already running"
            }
        }

        /// P4a amendment section A.1 table. `nil` for exactly `.noRecord`
        /// and `.readOnlyDatabase` (and, structurally, `.teardownAlreadyInFlight`,
        /// which this coordinator never even constructs) - every OTHER
        /// refusal names an existing row and is written to it.
        var persistedState: WorktreeState? {
            switch self {
            case .noRecord:
                return nil
            case .readOnlyDatabase:
                return nil
            case .paneStillOpen:
                return .active
            case .pathNoLongerResolvesToTheRecordedTarget:
                return .unknown
            case .changeCountChanged:
                return .active
            case .repoUnreachable:
                return .active
            case .gitUnavailable:
                return .active
            case .teardownAlreadyInFlight:
                return nil
            }
        }

        /// User-facing copy, written as `teardownError` when `isPersistable`
        /// and always used for the `registryBanners` line regardless -
        /// `description` above stays the log/diagnostic form.
        ///
        /// **Every persistable case reads as an account of an attempt that
        /// already happened, never as an assertion about the present.**
        /// Corrected post-P4a after a real observation: a `.paneStillOpen`
        /// refusal persisted "Another pane is still open inside this
        /// worktree: p4-blocked (...)" verbatim to `teardownError`, and once
        /// the user closed that very pane the Worktrees sheet row went on
        /// showing that sentence beside a "no pane" state - the row
        /// contradicted itself, and the `(last attempt ... ago)` timestamp
        /// next to it was not enough to disambiguate. `teardownError` is
        /// written once at the moment of refusal and never re-evaluated, so
        /// it is inherently a record of a past attempt; present-tense
        /// copy ("is still open", "now has", "no longer resolves") makes a
        /// live-sounding claim the row can no longer back up the instant
        /// the underlying condition changes. Section A.3 already reasoned
        /// this way about the BANNER - a banner that never clears trains
        /// the user to ignore banners - and gave it a clearer for exactly
        /// that reason; the same argument applies to this persisted row
        /// text and was simply never made for it until now. The remedy
        /// clauses ("Close it first, then remove the worktree from Manage
        /// Worktrees.") stay - an instruction is not a claim about the
        /// present, so it does not go stale the way a fact does.
        var persistedMessage: String {
            switch self {
            case .noRecord:
                return "Flightdeck has no record of that worktree; nothing was removed."
            case .readOnlyDatabase:
                return "Flightdeck's database was read-only, so the removal could not be recorded. The worktree was left in place."
            case .paneStillOpen(_, let displayName, let folderPath):
                return "Removal was refused because another pane was still open inside this worktree: \(displayName) (\(folderPath)). Close it first, then remove the worktree from Manage Worktrees."
            case .pathNoLongerResolvesToTheRecordedTarget:
                return "Removal was refused because the recorded worktree path no longer resolved to where Flightdeck expected it. Flightdeck removed nothing. Check this by hand."
            case .changeCountChanged(let expected, let found):
                return "Removal was refused because this worktree had \(found) uncommitted change(s) at the time, not the \(expected) you confirmed. Nothing was removed."
            case .repoUnreachable:
                return "Removal was refused because Flightdeck could not re-read this worktree's git status at the time. Nothing was removed."
            case .gitUnavailable:
                return "Removal was refused because no git executable was found at the time. The pane closed; the worktree was left in place."
            case .teardownAlreadyInFlight:
                return "A removal of this worktree is already running."
            }
        }

        var isPersistable: Bool { persistedState != nil }
    }

    /// **ONE initializer, ONE construction site**: the teardown
    /// confirmation's destructive button
    /// (`WorktreeTeardownConfirmation`). `uncommittedChangeCount` is what
    /// the user was actually SHOWN when they confirmed - re-checked against
    /// a fresh `git status --porcelain` at execution time (P5).
    /// `WorktreeReconciler`/`resume(...)` below deliberately CANNOT
    /// construct one of these - an automatic resume never re-decides to
    /// force-discard uncommitted work with nobody present to confirm it.
    struct TeardownAuthorization: Equatable {
        let uncommittedChangeCount: Int
        let allowsForce: Bool
        let alsoDeleteBranch: Bool
        let confirmedAt: Date
        /// **Design decision D-B.** The exact `DerivedDataMatchSet` the
        /// user was SHOWN in the confirmation dialog - frozen at prompt
        /// time (`PaneWorkspace.buildTeardownPrompt`) and carried here
        /// unchanged. `runSteps` intersects a FRESH re-derivation of the
        /// same set against this one at execution time; only what appears
        /// in BOTH is ever deleted - see `DerivedDataSweeper.swift`'s own
        /// header comment for why this exists.
        let derivedData: DerivedDataSweeper.DerivedDataMatchSet

        init(uncommittedChangeCount: Int, allowsForce: Bool, alsoDeleteBranch: Bool, confirmedAt: Date, derivedData: DerivedDataSweeper.DerivedDataMatchSet) {
            self.uncommittedChangeCount = uncommittedChangeCount
            self.allowsForce = allowsForce
            self.alsoDeleteBranch = alsoDeleteBranch
            self.confirmedAt = confirmedAt
            self.derivedData = derivedData
        }
    }

    enum TeardownOutcome: Equatable {
        case removed
        case refused(TeardownRefusal)
        /// A step failed; the row's own `state`/`teardownError` (already
        /// persisted by the time this is returned) say whether that left
        /// the row `.active` (git remove itself failed - the worktree is
        /// still fully intact) or `.tearingDown` (git remove succeeded but
        /// a later step failed - retryable, idempotent per-step).
        case failed(WorktreeRecord)
    }

    let worktrees: WorktreeRegistry
    let homeDirectory: String
    /// The `GitWorktreeService` injection seam - `nil` in every existing
    /// call site defaults to the real `LiveGitWorktreeService()`; a test
    /// hands in `ScriptedGitWorktreeService` instead. See
    /// `GitWorktreeRunning`'s own doc comment.
    let gitService: any GitWorktreeRunning
    /// P4b-1 seam 2: the DerivedData root this coordinator sweeps -
    /// defaulted from `homeDirectory` (`DerivedDataSweeper
    /// .derivedDataRoot(homeDirectory:)`) so every existing call site needs
    /// no change, and overridable so a test can point it at a scratch
    /// directory instead of the real `~/Library/Developer/Xcode/DerivedData`.
    /// This is the seam whose absence hid the whole P4a-era bug: without
    /// it, a test could only ever reach the pure `DerivedDataSweeper
    /// .freeze`/`.remove` functions directly, never the coordinator's own
    /// USE of them in the right order at the right time.
    let derivedDataRoot: URL
    let launchServicesUnregistrar: any LaunchServicesUnregistering

    init(
        worktrees: WorktreeRegistry,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        gitService: (any GitWorktreeRunning)? = nil,
        derivedDataRoot: URL? = nil,
        launchServicesUnregistrar: (any LaunchServicesUnregistering)? = nil
    ) {
        self.worktrees = worktrees
        self.homeDirectory = homeDirectory
        self.gitService = gitService ?? LiveGitWorktreeService()
        self.derivedDataRoot = derivedDataRoot ?? DerivedDataSweeper.derivedDataRoot(homeDirectory: homeDirectory)
        self.launchServicesUnregistrar = launchServicesUnregistrar ?? LiveLaunchServicesUnregistrar()
    }

    // MARK: - Persistence (P4a amendment section A.2)

    /// **Every `return .refused(...)` in this file routes through this.**
    /// Writes `worktrees.updateState(worktreeID:state:teardownError:)` when
    /// `refusal.isPersistable`, then returns `.refused(refusal)` either way.
    /// Both call sites (`runPrechecks`'s failure branch, via the `Result`
    /// unwrap in both `tearDown` and `resume`; `tearDown`'s own P5
    /// change-count branch) run before `runSteps` ever writes
    /// `.tearingDown`, so there is no ordering hazard with that write.
    private func persistRefusal(_ refusal: TeardownRefusal, worktreeID: WorktreeID) -> TeardownOutcome {
        if let state = refusal.persistedState {
            worktrees.updateState(worktreeID: worktreeID, state: state, teardownError: refusal.persistedMessage)
        }
        return .refused(refusal)
    }

    // MARK: - Pure: P6's overlap check

    /// P6's enforcement point: every LIVE pane's folder AND every
    /// PERSISTED pane record's folder, `CanonicalPathGuard.contains`-tested
    /// against `worktreePath` - deliberately BOTH sources (a pane can be
    /// mid-restore, present as a row but not yet a live session, or vice
    /// versa for one racing instant). `excludingPaneID` is the pane whose
    /// own close is driving this teardown - it does not block its own
    /// worktree. Each tuple is `(id, displayName, folderPath)`.
    ///
    /// **P4a amendment section C.4 restructuring**: `worktreePath` here
    /// MUST already be the caller's RESOLVED path (`runPrechecks` resolves
    /// it before ever calling this) - a worktree path that cannot resolve
    /// is `runPrechecks`'s own `directoryIsMissing`/`pathNoLongerResolves...`
    /// branch's job, never silently read here as "nothing is inside it." A
    /// PANE's folder failing to canonicalize is a DIFFERENT, deliberately
    /// different policy: that pane is dormant on a vanished folder, so it
    /// is logged `.notice` and treated as NOT blocking - an unrelated
    /// deleted folder must never permanently block a legitimate teardown.
    static func blockingPanes(
        worktreePath: String,
        liveFolders: [(PaneID, String, String)],
        persistedFolders: [(PaneID, String, String)],
        excluding excludingPaneID: PaneID?
    ) -> [(PaneID, String, String)] {
        var blocking: [(PaneID, String, String)] = []
        var seenIDs: Set<PaneID> = []
        for entry in liveFolders + persistedFolders {
            let (id, displayName, folderPath) = entry
            guard id != excludingPaneID, !seenIDs.contains(id) else { continue }
            guard (try? CanonicalPathGuard.canonical(folderPath)) != nil else {
                Log.worktree.notice("WorktreeTeardownCoordinator: pane \(id.rawValue.uuidString, privacy: .public)'s folder could not be resolved; not treated as blocking")
                continue
            }
            if CanonicalPathGuard.contains(worktreePath, folderPath) {
                blocking.append((id, displayName, folderPath))
                seenIDs.insert(id)
            }
        }
        return blocking
    }

    // MARK: - Impure: the authorized teardown (the confirmation's destructive button)

    /// `gitPath` is resolved by the CALLER (`GitExecutableLocator`, a
    /// `@MainActor` type) and passed in as a plain, possibly-`nil` value -
    /// this type never resolves it itself.
    func tearDown(
        worktreeID: WorktreeID,
        authorization: TeardownAuthorization,
        gitPath: String?,
        closingPaneID: PaneID?,
        liveFolders: [(PaneID, String, String)],
        persistedFolders: [(PaneID, String, String)]
    ) async -> TeardownOutcome {
        let precheck: Precheck
        switch await runPrechecks(
            worktreeID: worktreeID,
            gitPath: gitPath,
            closingPaneID: closingPaneID,
            liveFolders: liveFolders,
            persistedFolders: persistedFolders
        ) {
        case .success(let value):
            precheck = value
        case .failure(let refusal):
            return persistRefusal(refusal, worktreeID: worktreeID)
        }

        // P5: re-read `git status --porcelain` right before doing anything
        // destructive - never trust the count the user confirmed against
        // earlier. Skipped when the directory is already gone (row 13):
        // there is nothing left to check status on, and `git worktree
        // remove` below is skipped for the identical reason.
        if !precheck.directoryIsMissing {
            switch await gitService.statusPorcelain(gitPath: precheck.gitPath, folderPath: precheck.record.worktreePath) {
            case .success(let output):
                let freshCount = output.split(separator: "\n", omittingEmptySubsequences: true).count
                guard freshCount == authorization.uncommittedChangeCount else {
                    return persistRefusal(.changeCountChanged(expected: authorization.uncommittedChangeCount, found: freshCount), worktreeID: worktreeID)
                }
            // P-2 (2026-09-20 Flaky Suite Repair): `.couldNotRun` folds in
            // with `.failed`/`.timedOut` here deliberately, not as a
            // conflation - `.repoUnreachable` persists no terminal state
            // (`persistedState` is `.active`), it only refuses THIS
            // destructive attempt, which is exactly the right response to
            // "we could not confirm the fresh status count" regardless of
            // which of the three git could not give a clean answer for.
            case .failed, .timedOut, .couldNotRun:
                return persistRefusal(.repoUnreachable, worktreeID: worktreeID)
            }
        }

        return await runSteps(
            record: precheck.record,
            gitPath: precheck.gitPath,
            directoryIsMissing: precheck.directoryIsMissing,
            allowsForce: authorization.allowsForce,
            alsoDeleteBranch: authorization.alsoDeleteBranch,
            diskCleanup: .authorized(authorization.derivedData)
        )
    }

    // MARK: - Impure: resuming an ALREADY-authorized, in-progress teardown

    /// `WorktreeReconciler`'s row 25 resume path, and the Worktrees sheet's
    /// "Retry Teardown" for a row already `.tearingDown`. Deliberately does
    /// NOT take a `TeardownAuthorization` - the row's own `.tearingDown`
    /// state is the proof authorization already happened once, before
    /// whatever interrupted it. Skips P5's status re-count for the same
    /// reason (there is no fresh confirmation to re-check against), and
    /// runs `git worktree remove` WITHOUT `-f` and skips the optional
    /// branch delete REGARDLESS of what the original authorization
    /// allowed: an unattended resume must never silently re-decide to
    /// force-discard uncommitted work with nobody present to confirm it. A
    /// genuinely still-dirty worktree simply fails this step again and
    /// stays retryable, exactly as it would for any other `-f`-less
    /// attempt.
    ///
    /// **The P4b-1 resume rule (verbatim, also on `WorktreeRecord
    /// .TeardownAffordance.resume` and in CLAUDE.md):** a resumed teardown
    /// may complete any step whose subject is derived, regenerable state
    /// belonging to an already-destroyed worktree. It may never take an
    /// action whose subject is unique user work. So `-f` and the branch
    /// delete stay excluded, exactly as above, and the DerivedData and
    /// LaunchServices steps below ARE included (`.rederive`, never a
    /// frozen set nobody confirmed this time): the set a resume deletes is
    /// re-derived rather than frozen, and it cannot grow beyond what the
    /// original confirmation named, because nothing creates a DerivedData
    /// folder for a worktree that no longer exists. That is a recorded
    /// argument with a named assumption, not an enforced invariant.
    func resume(
        worktreeID: WorktreeID,
        gitPath: String?,
        liveFolders: [(PaneID, String, String)],
        persistedFolders: [(PaneID, String, String)]
    ) async -> TeardownOutcome {
        let precheck: Precheck
        switch await runPrechecks(
            worktreeID: worktreeID,
            gitPath: gitPath,
            closingPaneID: nil,
            liveFolders: liveFolders,
            persistedFolders: persistedFolders
        ) {
        case .success(let value):
            precheck = value
        case .failure(let refusal):
            return persistRefusal(refusal, worktreeID: worktreeID)
        }
        return await runSteps(
            record: precheck.record,
            gitPath: precheck.gitPath,
            directoryIsMissing: precheck.directoryIsMissing,
            allowsForce: false,
            alsoDeleteBranch: false,
            diskCleanup: .rederive
        )
    }

    /// **P4b-1.** Whether the disk cleanup block inside `runSteps` deletes
    /// exactly the set the user confirmed (`tearDown`, design decision D-B)
    /// or re-derives its own authority from the row's own `.tearingDown`
    /// state (`resume`, the resume rule above - see `resume(...)`'s own
    /// doc comment).
    private enum DiskCleanupPolicy {
        case authorized(DerivedDataSweeper.DerivedDataMatchSet)
        case rederive
    }

    // MARK: - Shared pre-checks (P4, P6, row 37, P2)

    private struct Precheck {
        let record: WorktreeRecord
        let gitPath: String
        let directoryIsMissing: Bool
    }

    /// Shared by `tearDown`/`resume`: P4 (no record), row 37 (read-only),
    /// P2's second enforcement point (`realpath(storedPath) ==
    /// storedPath`, or the path is simply gone - row 13), P6 (a blocking
    /// pane), and row 24 (no `git`).
    ///
    /// **P4a amendment section C.4: the `realpath` check runs BEFORE
    /// `blockingPanes`, not after** - the OLD order let `blockingPanes`
    /// compare live pane folders against a possibly-unresolved
    /// `record.worktreePath`, which was "correct only by accident" (the
    /// amendment's own words): resolving the worktree path is a
    /// PREREQUISITE for a meaningful overlap check, not an independent
    /// concern. Returns via `Result` rather than `throws` - a refusal is
    /// an ordinary, expected outcome here, not an exceptional one.
    private func runPrechecks(
        worktreeID: WorktreeID,
        gitPath: String?,
        closingPaneID: PaneID?,
        liveFolders: [(PaneID, String, String)],
        persistedFolders: [(PaneID, String, String)]
    ) async -> Result<Precheck, TeardownRefusal> {
        guard let record = worktrees.record(id: worktreeID) else {
            return .failure(.noRecord)
        }
        guard !worktrees.isReadOnly else {
            return .failure(.readOnlyDatabase)
        }

        let resolvedWorktreePath: String
        var directoryIsMissing = false
        do {
            let resolved = try CanonicalPathGuard.canonical(record.worktreePath)
            guard resolved == record.worktreePath else {
                return .failure(.pathNoLongerResolvesToTheRecordedTarget)
            }
            resolvedWorktreePath = resolved
        } catch CanonicalPathGuard.CanonicalizationError.doesNotExist {
            // Row 13: the worktree was deleted outside the app - nothing on
            // disk to overlap with, so `blockingPanes` is skipped below
            // rather than asked a question it cannot meaningfully answer.
            // Proceed; the later `git worktree remove` step is skipped too.
            directoryIsMissing = true
            resolvedWorktreePath = record.worktreePath
        } catch {
            return .failure(.pathNoLongerResolvesToTheRecordedTarget)
        }

        if !directoryIsMissing {
            let blocking = Self.blockingPanes(
                worktreePath: resolvedWorktreePath,
                liveFolders: liveFolders,
                persistedFolders: persistedFolders,
                excluding: closingPaneID
            )
            if let first = blocking.first {
                return .failure(.paneStillOpen(first.0, displayName: first.1, folderPath: first.2))
            }
        }

        guard let gitPath else {
            return .failure(.gitUnavailable)
        }

        return .success(Precheck(record: record, gitPath: gitPath, directoryIsMissing: directoryIsMissing))
    }

    // MARK: - The steps themselves (`.tearingDown` -> `.removed`)

    private func runSteps(
        record: WorktreeRecord,
        gitPath: String,
        directoryIsMissing: Bool,
        allowsForce: Bool,
        alsoDeleteBranch: Bool,
        diskCleanup: DiskCleanupPolicy
    ) async -> TeardownOutcome {
        let worktreeID = record.id
        worktrees.updateState(worktreeID: worktreeID, state: .tearingDown, teardownError: nil)

        if !record.gitRemoved {
            if directoryIsMissing {
                // Row 13: nothing for git to remove; treated as done so
                // the remaining steps (prune, disk cleanup) still run.
                worktrees.updateStepFlags(worktreeID: worktreeID, gitRemoved: true)
            } else {
                switch await gitService.remove(gitPath: gitPath, folderPath: record.repoPath, targetPath: record.worktreePath, force: allowsForce) {
                case .success:
                    worktrees.updateStepFlags(worktreeID: worktreeID, gitRemoved: true)
                case .timedOut:
                    worktrees.updateState(worktreeID: worktreeID, state: .active, teardownError: "git worktree remove timed out")
                    return .failed(worktrees.record(id: worktreeID) ?? record)
                case .failed(let message):
                    // Row 21/23/33: dirty tree, lock, or open files - the
                    // worktree is still fully intact, so the row goes back
                    // to `.active` rather than staying `.tearingDown`.
                    worktrees.updateState(worktreeID: worktreeID, state: .active, teardownError: message)
                    return .failed(worktrees.record(id: worktreeID) ?? record)
                case .couldNotRun(let message):
                    // P-2: not a conflation - the row goes back to `.active`
                    // here exactly as `.timedOut`/`.failed` already do,
                    // which is not a terminal state; a `git worktree
                    // remove` that never produced an exit status is simply
                    // retryable, same as one that ran and refused.
                    worktrees.updateState(worktreeID: worktreeID, state: .active, teardownError: message)
                    return .failed(worktrees.record(id: worktreeID) ?? record)
                }
            }
        }

        // Best effort, never gates anything below it.
        if case .failed(let message) = await gitService.prune(gitPath: gitPath, folderPath: record.repoPath) {
            Log.worktree.notice("WorktreeTeardownCoordinator: git worktree prune reported a failure (non-fatal): \(message, privacy: .public)")
        }

        // P4b-1: DerivedData cleanup and LaunchServices unregistration.
        // Idempotence here comes from THE WORLD, never from a flag on the
        // row (design decision 2.3, enforced by
        // `DiskCleanupFlagsAreNotAWorkQueueTests`'s source scan): the set
        // is RE-DERIVED fresh, right here, every time this runs, including
        // on a resumed teardown - a directory already gone simply produces
        // no matches, which is a no-op, not a special case.
        //
        // `recomputed` is ALWAYS a fresh `freeze(...)` against the CURRENT
        // state of disk - never the frozen set alone, even under
        // `.authorized`, because a resumed OR re-entered run must never
        // delete a candidate that vanished between freeze and now (row 53)
        // and must never trust a stale `bundlePaths`/`workspacePath`
        // reading. `computeSizes: false` - nothing below displays a size,
        // so this skips the (potentially large) directory-size walk
        // `freeze` would otherwise do for a value nobody reads here.
        //
        // **F3 (P4b-1 review): this recompute, and every `remove` call
        // below, run inside their own `Task.detached`, never as a bare
        // `nonisolated` call.** `WorktreeTeardownCoordinator` is a plain
        // `struct`, so under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`
        // `runSteps` itself is main-actor isolated - exactly the trap
        // `PaneWorkspace.buildTeardownPrompt`'s own comment documents ("a
        // synchronous `nonisolated` function called from THIS main-actor
        // context still runs ON the main actor"), reproduced here on the
        // EXECUTION side rather than only fixed on the prompt side. Only
        // `derivedDataRoot`/`homeDirectory`/`record.worktreePath` (plain
        // `URL`/`String`, both `Sendable`) and each `Match` (a `Sendable`
        // value type) are captured into the detached closures - never
        // `self`, `worktrees`, or `launchServicesUnregistrar`, none of
        // which are `Sendable`. Every store write and state transition
        // (`updateDiskCleanupFlags`, `updateState`) stays on the main
        // actor, after the relevant `.value` await returns.
        let derivedDataRootForDetached = derivedDataRoot
        let worktreePathForDetached = record.worktreePath
        // Extracted to a local rather than referenced as `homeDirectory`
        // (implicit `self.homeDirectory`) inside the closures below - a
        // bare property reference there would capture `self`, and `self`
        // (holding `worktrees`, a non-`Sendable` `WorktreeRegistry`) is not
        // `Sendable`.
        let homeDirectoryForDetached = homeDirectory
        // `rootExistsAtAll` rides along with the same `Task.detached` call
        // that runs `freeze` - a second, cheap `fileExists` stat, not a
        // second directory enumeration - so F2's row-62 check below can
        // tell "the root does not exist AT ALL" (the ORDINARY case: a
        // fresh machine, a test fixture, anyone who has never opened this
        // worktree in Xcode - not an error) apart from "the root EXISTS
        // but could not be enumerated" (permissions, corruption - the
        // genuine anomaly row 62 exists to catch). `DerivedDataSweeper
        // .freeze`/`candidates(root:)` deliberately does NOT make this
        // distinction itself (row 26 bundles "absent/unreadable" together
        // on purpose, and `DerivedDataSweeperTests
        // .anUnreadableRootReportsRootWasReadableFalseRatherThanZeroMatches`
        // pins a NON-EXISTENT root to `rootWasReadable == false` at PROMPT
        // time), so this distinction is made HERE, locally, rather than by
        // changing that shared, already-covered contract.
        let recomputeResult = await Task.detached(priority: .utility) { () -> (matchSet: DerivedDataSweeper.DerivedDataMatchSet, rootExistsAtAll: Bool) in
            let matchSet = DerivedDataSweeper.freeze(root: derivedDataRootForDetached, worktreePath: worktreePathForDetached, computeSizes: false)
            let rootExistsAtAll = FileManager.default.fileExists(atPath: derivedDataRootForDetached.path)
            return (matchSet, rootExistsAtAll)
        }.value
        let recomputed = recomputeResult.matchSet
        let effectiveMatches: [DerivedDataSweeper.Match]
        var appearedAfterFreezeCount = 0
        switch diskCleanup {
        case .authorized(let frozen):
            // Design decision D-B: only what the user was SHOWN and what
            // exists RIGHT NOW, intersected by canonical candidate path -
            // never the recomputed set wholesale (row 52).
            let frozenPaths = Set(frozen.matches.map(\.canonicalCandidatePath))
            let recomputedPaths = Set(recomputed.matches.map(\.canonicalCandidatePath))
            appearedAfterFreezeCount = recomputedPaths.subtracting(frozenPaths).count
            effectiveMatches = recomputed.matches.filter { frozenPaths.contains($0.canonicalCandidatePath) }
        case .rederive:
            // The resume rule (see `resume(...)`'s own doc comment): no
            // frozen set exists to intersect against, so the row's own
            // `.tearingDown` state is the authorization, and the FULL
            // freshly re-derived set is in scope.
            effectiveMatches = recomputed.matches
        }

        // F2 (P4b-1 review), recovery matrix row 62: the DerivedData root
        // EXISTS but could not be inspected AT EXECUTION TIME - distinct
        // from row 26 (the PROMPT-time freeze) and distinct from the
        // ORDINARY case of the root not existing at all (a fresh machine,
        // a worktree never opened in Xcode - `rootExistsAtAll == false`,
        // never a failure, same as row 26 already treats it). A root that
        // EXISTS but suddenly cannot be enumerated (permissions, external
        // volume, corruption) recomputes to zero matches, which would
        // otherwise be indistinguishable at read time from row 53's
        // ordinary "genuinely already gone" case - `derivedDataAllSucceeded`
        // starts `false` rather than `true` specifically so THAT case is
        // never reported as unqualified success. See the
        // `!derivedDataAllSucceeded` branch below for the distinct message
        // this produces.
        let executionRootIsGenuinelyUnreadable = !recomputed.rootWasReadable && recomputeResult.rootExistsAtAll

        var derivedDataAllSucceeded = !executionRootIsGenuinelyUnreadable
        var launchServicesAllAvailable = true
        var failedCandidateNames: [String] = []
        // F9: counts only candidates ACTUALLY removed this run, never
        // `effectiveMatches.count` - that count is known before the loop's
        // outcome is, so it previously credited a candidate the row-53
        // guard skipped (or one that failed) as "removed."
        var removedCount = 0
        // ONE per-candidate loop - enumerate (already done, inside
        // `freeze`), unregister, delete, IN ORDER, per candidate -
        // deliberately never two phases ("unregister everything, then
        // delete everything"): a crash between candidates leaves every
        // UNPROCESSED candidate intact and re-derivable on the next
        // attempt, which two phases would not guarantee.
        for match in effectiveMatches {
            guard FileManager.default.fileExists(atPath: match.canonicalCandidatePath) else {
                // Row 53: belt-and-braces. `recomputed` above is a FRESH
                // freeze taken immediately before this loop runs, so the
                // ORDINARY "already gone by execution time" candidate never
                // reaches this line at all - it is dropped by the recompute
                // itself (see `DerivedDataTeardownSequencingTests`' K10,
                // which reddens the RECOMPUTE-BEFORE-DELETE ordering, not
                // this guard, if that ordering ever regresses). This guard
                // exists for a candidate that vanishes strictly BETWEEN the
                // recompute above and THIS iteration reaching it - a real,
                // if narrow, window now that the recompute and this loop
                // are both off the main actor (F3) - and no fixture in this
                // suite drives that specific race today.
                continue
            }
            if !match.bundlePaths.isEmpty {
                let outcomes = await launchServicesUnregistrar.unregister(bundlePaths: match.bundlePaths)
                if outcomes.contains(where: {
                    if case .toolUnavailable = $0 { return true }
                    return false
                }) {
                    // Row 31: `lsregister` itself was missing/non-executable
                    // - genuinely not run, unlike row 32's per-path
                    // non-zero exit, which IS treated as done.
                    launchServicesAllAvailable = false
                }
            }
            do {
                let matchForDetached = match
                try await Task.detached(priority: .utility) {
                    try DerivedDataSweeper.remove(matchForDetached, root: derivedDataRootForDetached, homeDirectory: homeDirectoryForDetached)
                }.value
                removedCount += 1
            } catch {
                // Row 30: recorded, loop CONTINUES to the rest.
                derivedDataAllSucceeded = false
                failedCandidateNames.append(match.candidate.lastPathComponent)
                Log.worktree.error("WorktreeTeardownCoordinator: could not remove DerivedData candidate \(match.candidate.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }

        worktrees.updateDiskCleanupFlags(
            worktreeID: worktreeID,
            derivedDataRemoved: derivedDataAllSucceeded,
            launchServicesUnregistered: launchServicesAllAvailable,
            derivedDataMatchCount: removedCount
        )

        if !derivedDataAllSucceeded {
            var message: String
            if executionRootIsGenuinelyUnreadable {
                // F2, row 62: distinct from the "could not remove folder X"
                // message below - naming a folder here would be dishonest,
                // since the root could not even be enumerated to find one.
                message = "the Xcode DerivedData folder could not be inspected while removing this worktree, so build data for it may have been left behind. Retry once the folder is reachable again."
            } else {
                message = "could not remove one or more DerivedData folders: \(failedCandidateNames.joined(separator: ", "))"
            }
            if appearedAfterFreezeCount > 0 {
                message += " (\(appearedAfterFreezeCount) DerivedData folder(s) also appeared after you confirmed and were left in place)"
            }
            // Row 30: the row stays `.tearingDown`, retryable - every
            // OTHER step (git remove, prune) already completed.
            worktrees.updateState(worktreeID: worktreeID, state: .tearingDown, teardownError: message)
            return .failed(worktrees.record(id: worktreeID) ?? record)
        }

        if alsoDeleteBranch {
            // Row 16: `git branch -d` only, never `-D` - a failure here
            // (unmerged branch) is surfaced but never blocks `.removed`;
            // the worktree itself is already gone.
            if case .failed(let message) = await gitService.deleteBranch(gitPath: gitPath, folderPath: record.repoPath, branch: record.branch) {
                Log.worktree.notice("WorktreeTeardownCoordinator: could not delete branch \(record.branch, privacy: .public) (non-fatal): \(message, privacy: .public)")
            }
        }

        // Row 52: an appeared-but-unauthorized candidate is not itself a
        // failure (the worktree is still fully torn down otherwise), but
        // it must be NAMED, not silently swallowed by the unconditional
        // `teardownError: nil` a bare success used to write here.
        let completionNote = appearedAfterFreezeCount > 0
            ? "\(appearedAfterFreezeCount) DerivedData folder(s) appeared after you confirmed and were left in place."
            : nil
        worktrees.updateState(worktreeID: worktreeID, state: .removed, teardownError: completionNote, removedAt: Date())
        return .removed
    }
}
