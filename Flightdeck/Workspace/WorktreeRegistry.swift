import Foundation
import Observation
import os

/// The in-memory worktree list plus every mutation the P4 recovery matrix
/// names for it - mirrors `WorkstreamRegistry`'s shape closely (same
/// `@MainActor @Observable`, same `loadFailure`/`lastSaveError`/`isReadOnly`
/// vocabulary, same "reload the full snapshot after every mutation rather
/// than hand-computing the new state" discipline).
///
/// `WorktreesSheet` is this type's UI; `WorktreeTeardownCoordinator` and the
/// worktree-creation flow are its other callers.
@MainActor
@Observable
final class WorktreeRegistry {
    private(set) var records: [WorktreeRecord] = []
    private(set) var loadFailure: String?
    private(set) var lastSaveError: String?

    /// Seeded from `FlightdeckDatabase.isReadOnly` at construction
    /// (`PaneWorkspace.init`) - CLAUDE.md's R11: can only ever become MORE
    /// restrictive afterward (`load()`'s own fail-closed catch below),
    /// never flipped back to `false`. Recovery matrix row 37: "database
    /// read-only | teardown refuses to START" - `WorktreeTeardownCoordinator`
    /// checks this before doing any destructive work, since a filesystem
    /// mutation whose record cannot be updated afterward is the
    /// fail-after-commit shape CLAUDE.md's general lessons warn against.
    private(set) var isReadOnly: Bool

    private let store: any WorktreeStore

    init(store: any WorktreeStore, isReadOnly: Bool = false) {
        self.store = store
        self.isReadOnly = isReadOnly
    }

    // MARK: - Load

    func load() {
        do {
            records = try store.loadAll()
            loadFailure = nil
        } catch {
            records = []
            isReadOnly = true
            loadFailure = "Could not read worktrees: \(error)"
            Log.store.error("WorktreeRegistry: load failed: \(String(describing: error), privacy: .public)")
        }
    }

    func record(id: WorktreeID) -> WorktreeRecord? {
        records.first { $0.id == id }
    }

    /// `WorktreeTeardownCoordinator`'s row 17 lookup: how many worktrees
    /// (usually zero or one) are pinned to a given pane.
    func record(forPane paneID: PaneID) -> WorktreeRecord? {
        records.first { $0.paneId == paneID }
    }

    // MARK: - Mutations

    @discardableResult
    func insert(_ record: WorktreeRecord) -> WorktreeRecord? {
        guard !isReadOnly else {
            lastSaveError = "could not save worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: insert refused, database is read-only")
            return nil
        }
        do {
            let inserted = try store.insert(record)
            load()
            return inserted
        } catch {
            lastSaveError = "could not save worktree: \(error)"
            Log.store.error("WorktreeRegistry: insert failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func attach(worktreeID: WorktreeID, paneID: PaneID) {
        guard !isReadOnly else {
            lastSaveError = "could not attach pane to worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: attach refused, database is read-only")
            return
        }
        do {
            try store.attach(worktreeID: worktreeID, paneID: paneID)
            load()
        } catch {
            lastSaveError = "could not attach pane to worktree: \(error)"
            Log.store.error("WorktreeRegistry: attach failed: \(String(describing: error), privacy: .public)")
        }
    }

    func updateState(worktreeID: WorktreeID, state: WorktreeState, teardownError: String? = nil, removedAt: Date? = nil) {
        guard !isReadOnly else {
            lastSaveError = "could not update worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: updateState refused, database is read-only")
            return
        }
        do {
            try store.updateState(worktreeID: worktreeID, state: state, teardownError: teardownError, removedAt: removedAt)
            load()
        } catch {
            lastSaveError = "could not update worktree: \(error)"
            Log.store.error("WorktreeRegistry: updateState failed: \(String(describing: error), privacy: .public)")
        }
    }

    func updateStepFlags(worktreeID: WorktreeID, gitRemoved: Bool) {
        guard !isReadOnly else {
            lastSaveError = "could not update worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: updateStepFlags refused, database is read-only")
            return
        }
        do {
            try store.updateStepFlags(worktreeID: worktreeID, gitRemoved: gitRemoved)
            load()
        } catch {
            lastSaveError = "could not update worktree: \(error)"
            Log.store.error("WorktreeRegistry: updateStepFlags failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// P4b-1: mirrors `WorktreeStore.updateDiskCleanupFlags`, read-only
    /// guarded like every other mutation here.
    func updateDiskCleanupFlags(worktreeID: WorktreeID, derivedDataRemoved: Bool, launchServicesUnregistered: Bool, derivedDataMatchCount: Int) {
        guard !isReadOnly else {
            lastSaveError = "could not update worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: updateDiskCleanupFlags refused, database is read-only")
            return
        }
        do {
            try store.updateDiskCleanupFlags(worktreeID: worktreeID, derivedDataRemoved: derivedDataRemoved, launchServicesUnregistered: launchServicesUnregistered, derivedDataMatchCount: derivedDataMatchCount)
            load()
        } catch {
            lastSaveError = "could not update worktree: \(error)"
            Log.store.error("WorktreeRegistry: updateDiskCleanupFlags failed: \(String(describing: error), privacy: .public)")
        }
    }

    func updatePath(worktreeID: WorktreeID, to worktreePath: String) {
        guard !isReadOnly else {
            lastSaveError = "could not update worktree: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: updatePath refused, database is read-only")
            return
        }
        do {
            try store.updatePath(worktreeID: worktreeID, to: worktreePath)
            load()
        } catch {
            lastSaveError = "could not update worktree: \(error)"
            Log.store.error("WorktreeRegistry: updatePath failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Row-only ("Forget Record" in the Worktrees sheet) - never touches
    /// the filesystem, matching `WorktreeStore.deleteRow`'s own contract.
    func deleteRow(worktreeID: WorktreeID) {
        guard !isReadOnly else {
            lastSaveError = "could not remove worktree record: the worktree database is read-only"
            Log.store.error("WorktreeRegistry: deleteRow refused, database is read-only")
            return
        }
        do {
            try store.deleteRow(worktreeID: worktreeID)
            load()
        } catch {
            lastSaveError = "could not remove worktree record: \(error)"
            Log.store.error("WorktreeRegistry: deleteRow failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// P4a review finding 13. Best-effort, silent on failure/read-only -
    /// mirrors `ON DELETE SET NULL`'s own silent nature (it never surfaces
    /// a banner either), and a closed pane whose worktree row could not be
    /// detached costs nothing beyond a stale `paneId` `WorktreesSheet`
    /// already tolerates displaying by raw id.
    func detachPane(id paneID: PaneID) {
        guard !isReadOnly else { return }
        do {
            try store.detachPane(id: paneID)
            load()
        } catch {
            Log.store.error("WorktreeRegistry: detachPane failed: \(String(describing: error), privacy: .public)")
        }
    }
}
