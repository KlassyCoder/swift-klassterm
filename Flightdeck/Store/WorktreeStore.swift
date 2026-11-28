import Foundation
import GRDB

/// The persistence seam `WorktreeRegistry` talks to - never GRDB directly.
/// Mirrors `WorkstreamStore`'s role and shape. Every method signature is
/// GRDB-free (only app-defined types and `Foundation` values), which is
/// what lets a test's fake conform without `FlightdeckTests` ever importing
/// GRDB.
///
/// **No `FileManager.removeItem`/`.trashItem` anywhere in this file** - P4
/// plan safety property P1: DerivedData sweeping's one delete call site is
/// `Flightdeck/Worktree/DerivedDataSweeper.swift`, never here under
/// `Flightdeck/Store/`. `DeleteCallSiteScanTests
/// .noFileInStoreCallsRemoveItemOrTrashItem` text-scans this directory for
/// exactly that call.
@MainActor
protocol WorktreeStore {
    func loadAll() throws -> [WorktreeRecord]

    @discardableResult
    func insert(_ record: WorktreeRecord) throws -> WorktreeRecord

    /// Sets `worktree.paneId` once `openPane` has produced a live pane for
    /// a just-created worktree (creation flow step f).
    func attach(worktreeID: WorktreeID, paneID: PaneID) throws

    /// `teardownError`/`removedAt` are ALWAYS overwritten with the value
    /// passed (never merged) - a `nil` clears a previous error, matching a
    /// successful retry. `lastAttemptAt` is set to "now" on every call.
    func updateState(worktreeID: WorktreeID, state: WorktreeState, teardownError: String?, removedAt: Date?) throws

    /// Sets `gitRemoved` - `WorktreeTeardownCoordinator`'s git-step flag.
    /// `lastAttemptAt` is set to "now" on every call.
    func updateStepFlags(worktreeID: WorktreeID, gitRemoved: Bool) throws

    /// P4b-1: sets all three disk-cleanup columns TOGETHER, always, as a
    /// SECOND method rather than widening `updateStepFlags` to accept
    /// optionals - with these columns nullable, a "pass `nil` to leave
    /// unchanged" signature would be ambiguous with "pass `nil` because
    /// that's the value" and is not offered. `lastAttemptAt` is set to
    /// "now" on every call, matching every other mutation here.
    func updateDiskCleanupFlags(worktreeID: WorktreeID, derivedDataRemoved: Bool, launchServicesUnregistered: Bool, derivedDataMatchCount: Int) throws

    /// `WorktreeReconciler`'s row 14 fix-up: updates `worktreePath` only on
    /// an exact `(repoPath, branch)` match from `git worktree list
    /// --porcelain` - the caller's job to have already confirmed that
    /// match, this method only writes it.
    func updatePath(worktreeID: WorktreeID, to worktreePath: String) throws

    /// Row-only delete ("Forget Record" in the Worktrees sheet) - never
    /// touches the filesystem. Throws `WorktreeStoreError.notFound` when
    /// the id no longer names a row, matching every other raw-write method
    /// here (F1's "a raw UPDATE/DELETE matching zero rows is not an error
    /// to SQLite" defensiveness).
    func deleteRow(worktreeID: WorktreeID) throws

    /// P4a review finding 13: clears `paneId` for whichever row (if any)
    /// currently references `paneID` - the real GRDB store already gets
    /// this for free via `paneId REFERENCES pane(id) ON DELETE SET NULL`
    /// (a defensive, redundant `UPDATE` here costs nothing and does not
    /// depend on the cascade having already run), but the IN-MEMORY store
    /// has no real foreign key at all, so without this a closed pane's id
    /// would linger on a worktree row forever - `PaneWorkspace.closePane`
    /// calls this right after deleting the pane's own row. A no-op (never
    /// throws) when no row currently references `paneID`.
    func detachPane(id paneID: PaneID) throws
}

/// Thrown by `GRDBWorktreeStore`'s mutations when the targeted row does not
/// exist - F1's defensiveness (`WorkstreamStore.swift`'s identical
/// reasoning): a write that silently matches zero rows must become a real
/// thrown error, not a misleadingly-successful no-op.
enum WorktreeStoreError: Error, Equatable {
    case notFound(WorktreeID)
}

/// The one production conformer, wrapping a `DatabaseQueue` already opened
/// and migrated by `FlightdeckDatabase.open(...)`.
@MainActor
struct GRDBWorktreeStore: WorktreeStore {
    let queue: DatabaseQueue

    func loadAll() throws -> [WorktreeRecord] {
        try queue.read { db in
            try WorktreeRecord.order(Column("createdAt"), Column("id")).fetchAll(db)
        }
    }

    @discardableResult
    func insert(_ record: WorktreeRecord) throws -> WorktreeRecord {
        try queue.write { db in
            try record.insert(db)
            return record
        }
    }

    func attach(worktreeID: WorktreeID, paneID: PaneID) throws {
        try queue.write { db in
            guard var record = try WorktreeRecord.fetchOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
            record.paneId = paneID
            try record.update(db)
        }
    }

    func updateState(worktreeID: WorktreeID, state: WorktreeState, teardownError: String?, removedAt: Date?) throws {
        try queue.write { db in
            guard var record = try WorktreeRecord.fetchOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
            record.state = state
            record.teardownError = teardownError
            record.removedAt = removedAt
            record.lastAttemptAt = Date()
            try record.update(db)
        }
    }

    func updateStepFlags(worktreeID: WorktreeID, gitRemoved: Bool) throws {
        try queue.write { db in
            guard var record = try WorktreeRecord.fetchOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
            record.gitRemoved = gitRemoved
            record.lastAttemptAt = Date()
            try record.update(db)
        }
    }

    func updateDiskCleanupFlags(worktreeID: WorktreeID, derivedDataRemoved: Bool, launchServicesUnregistered: Bool, derivedDataMatchCount: Int) throws {
        try queue.write { db in
            guard var record = try WorktreeRecord.fetchOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
            record.derivedDataRemoved = derivedDataRemoved
            record.launchServicesUnregistered = launchServicesUnregistered
            record.derivedDataMatchCount = derivedDataMatchCount
            record.lastAttemptAt = Date()
            try record.update(db)
        }
    }

    func updatePath(worktreeID: WorktreeID, to worktreePath: String) throws {
        try queue.write { db in
            guard var record = try WorktreeRecord.fetchOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
            record.worktreePath = worktreePath
            try record.update(db)
        }
    }

    func deleteRow(worktreeID: WorktreeID) throws {
        try queue.write { db in
            guard try WorktreeRecord.deleteOne(db, key: worktreeID) else {
                throw WorktreeStoreError.notFound(worktreeID)
            }
        }
    }

    func detachPane(id paneID: PaneID) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE worktree SET paneId = NULL WHERE paneId = ?", arguments: [paneID])
        }
    }
}

/// A cheap, in-memory `WorktreeStore` - the `worktrees` analogue of
/// `FlightdeckDatabase.inMemoryPlaceholder()`. `PaneWorkspace.init`'s ONE
/// production use: when a caller (a test) supplies `registryStore` and
/// `workstreamStore` overrides but NOT a `worktreeStore` override, `database`
/// itself is `.inMemoryPlaceholder()` - an un-migrated, table-less
/// `DatabaseQueue` - so a default `GRDBWorktreeStore(queue: database.queue)`
/// would throw "no such table: worktree" the moment `worktrees.load()` runs.
/// This gives every such test a genuinely working (if non-persistent)
/// worktree store instead, rather than a silent read-only degradation
/// nobody asked for.
@MainActor
final class InMemoryWorktreeStore: WorktreeStore {
    private var records: [WorktreeRecord] = []

    init() {}

    func loadAll() throws -> [WorktreeRecord] {
        records.sorted { ($0.createdAt, $0.id.rawValue.uuidString) < ($1.createdAt, $1.id.rawValue.uuidString) }
    }

    @discardableResult
    func insert(_ record: WorktreeRecord) throws -> WorktreeRecord {
        records.append(record)
        return record
    }

    func attach(worktreeID: WorktreeID, paneID: PaneID) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records[index].paneId = paneID
    }

    func updateState(worktreeID: WorktreeID, state: WorktreeState, teardownError: String?, removedAt: Date?) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records[index].state = state
        records[index].teardownError = teardownError
        records[index].removedAt = removedAt
        records[index].lastAttemptAt = Date()
    }

    func updateStepFlags(worktreeID: WorktreeID, gitRemoved: Bool) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records[index].gitRemoved = gitRemoved
        records[index].lastAttemptAt = Date()
    }

    func updateDiskCleanupFlags(worktreeID: WorktreeID, derivedDataRemoved: Bool, launchServicesUnregistered: Bool, derivedDataMatchCount: Int) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records[index].derivedDataRemoved = derivedDataRemoved
        records[index].launchServicesUnregistered = launchServicesUnregistered
        records[index].derivedDataMatchCount = derivedDataMatchCount
        records[index].lastAttemptAt = Date()
    }

    func updatePath(worktreeID: WorktreeID, to worktreePath: String) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records[index].worktreePath = worktreePath
    }

    func deleteRow(worktreeID: WorktreeID) throws {
        guard let index = records.firstIndex(where: { $0.id == worktreeID }) else {
            throw WorktreeStoreError.notFound(worktreeID)
        }
        records.remove(at: index)
    }

    func detachPane(id paneID: PaneID) throws {
        for index in records.indices where records[index].paneId == paneID {
            records[index].paneId = nil
        }
    }
}
