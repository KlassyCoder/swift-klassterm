import Foundation
import GRDB

/// P5.3: one `loadAll()` result - every `window` row in `(ordinal, id)`
/// order, plus the two per-workstream columns `v4_window` adds to the
/// `workstream` table (`windowId`, `selectedPaneId`), read as dictionaries.
/// Kept here rather than on `WorkstreamStoreSnapshot` so `WorkstreamStore`'s
/// existing shape and its `FakeWorkstreamStore` are untouched by this slice
/// (plan section 6). GRDB-free at the type level, so `FlightdeckTests` may
/// reference it without importing GRDB.
struct WindowStoreSnapshot: Equatable, Sendable {
    var windows: [WindowRecord]
    /// `(workstreamID, windowID)` for every workstream that is currently
    /// hosted; an unhosted workstream (`windowId` NULL) has no entry.
    var hosting: [WorkstreamID: WindowID]
    /// `(workstreamID, paneID)` for every workstream with a remembered pane.
    var selectedPaneByWorkstream: [WorkstreamID: PaneID]
    /// Workstream Close slice C: every workstream whose `isClosed` column
    /// reads 1. Defaulted so the existing memberwise calls compile.
    var closedWorkstreams: Set<WorkstreamID> = []
}

/// The persistence seam `WindowRegistry` talks to - never GRDB directly.
/// Mirrors `WorkstreamStore`'s role and shape; every method signature is
/// GRDB-free so a test's `FakeWindowStore` conforms without `FlightdeckTests`
/// importing GRDB.
///
/// **Every mutating method is exactly one `DatabaseQueue.write` transaction**
/// (`GRDBWindowStore`'s implementation), matching `WorkstreamStore`.
@MainActor
protocol WindowStore {
    func loadAll() throws -> WindowStoreSnapshot

    /// Ordinal is the current row count at insert time - appending never
    /// creates a gap.
    @discardableResult
    func createWindow() throws -> WindowRecord

    /// Row-only. `workstream.windowId REFERENCES window(id) ON DELETE SET
    /// NULL` unhosts every workstream the row hosted.
    func deleteWindow(id: WindowID) throws

    func setSelectedWorkstream(windowID: WindowID, to workstreamID: WorkstreamID?) throws

    /// Single transaction. Writes `workstream.windowId`; because hosting is
    /// ONE nullable column on the workstream row (never a join table), a
    /// second `host` for the same workstream REPLACES the first, which is
    /// what makes property S3.1 a move rather than a duplicate. `nil`
    /// unhosts.
    func host(workstream workstreamID: WorkstreamID, in windowID: WindowID?) throws

    /// Writes `workstream.selectedPaneId` - the per-workstream memory of
    /// which pane the user was in (plan correction 2.4: a SEPARATE fact from
    /// `appState.selectedPaneId`, which keeps its global meaning).
    func setSelectedPane(inWorkstream workstreamID: WorkstreamID, to paneID: PaneID?) throws

    /// Workstream Close slice C (plan section 4.3): unhosts the workstream
    /// and marks it closed, in one statement (`windowId = NULL, isClosed =
    /// 1`), throwing when no row matches.
    func closeWorkstream(_ workstreamID: WorkstreamID) throws
}

/// Thrown by `GRDBWindowStore`'s raw-write methods when the targeted row
/// does not exist - F1's defensiveness (`WorkstreamStore.swift`'s identical
/// reasoning): a write that silently matches zero rows must become a real
/// thrown error, never a misleadingly-successful no-op.
enum WindowStoreError: Error, Equatable {
    case windowNotFound(WindowID)
    case workstreamNotFound(WorkstreamID)
}

/// The one production conformer, wrapping a `DatabaseQueue` already opened
/// and migrated by `FlightdeckDatabase.open(...)`.
///
/// `workstream.windowId`/`workstream.selectedPaneId` are read and written by
/// raw SQL rather than through `WorkstreamRecord` (which deliberately gains
/// no Swift properties for either column - plan section 6's
/// `WindowStoreSnapshot` doc comment), so every id column is decoded through
/// a THROWING path (`Row.decode(_:forColumn:)`), never the non-throwing
/// `Row` subscript (`row[column]`, which is `try!` internally and traps on a
/// value that does not convert - see `WindowStoreTests.swift`'s own header
/// comment for why this matters for row W20).
@MainActor
struct GRDBWindowStore: WindowStore {
    let queue: DatabaseQueue

    func loadAll() throws -> WindowStoreSnapshot {
        try queue.read { db in
            let windows = try WindowRecord.order(Column("ordinal"), Column("id")).fetchAll(db)
            let rows = try Row.fetchAll(db, sql: "SELECT id, windowId, selectedPaneId, isClosed FROM workstream")
            var hosting: [WorkstreamID: WindowID] = [:]
            var selectedPaneByWorkstream: [WorkstreamID: PaneID] = [:]
            var closedWorkstreams: Set<WorkstreamID> = []
            for row in rows {
                let workstreamID = try row.decode(WorkstreamID.self, forColumn: "id")
                if let windowID = try row.decode(WindowID?.self, forColumn: "windowId") {
                    hosting[workstreamID] = windowID
                }
                if let paneID = try row.decode(PaneID?.self, forColumn: "selectedPaneId") {
                    selectedPaneByWorkstream[workstreamID] = paneID
                }
                if try row.decode(Bool.self, forColumn: "isClosed") {
                    closedWorkstreams.insert(workstreamID)
                }
            }
            return WindowStoreSnapshot(windows: windows, hosting: hosting, selectedPaneByWorkstream: selectedPaneByWorkstream, closedWorkstreams: closedWorkstreams)
        }
    }

    @discardableResult
    func createWindow() throws -> WindowRecord {
        try queue.write { db in
            let count = try WindowRecord.fetchCount(db)
            let record = WindowRecord(ordinal: count)
            try record.insert(db)
            return record
        }
    }

    /// Row-only: `workstream.windowId REFERENCES window(id) ON DELETE SET
    /// NULL` unhosts every workstream this row hosted, in the SAME
    /// transaction as the delete, by SQLite's own foreign-key machinery.
    func deleteWindow(id: WindowID) throws {
        try queue.write { db in
            let deleted = try WindowRecord.deleteOne(db, key: id)
            guard deleted else {
                throw WindowStoreError.windowNotFound(id)
            }
        }
    }

    func setSelectedWorkstream(windowID: WindowID, to workstreamID: WorkstreamID?) throws {
        try queue.write { db in
            guard var window = try WindowRecord.fetchOne(db, key: windowID) else {
                throw WindowStoreError.windowNotFound(windowID)
            }
            window.selectedWorkstreamId = workstreamID
            try window.update(db)
        }
    }

    /// F1's discipline (`WorkstreamStore.swift`'s identical reasoning): a
    /// raw `UPDATE` matching zero rows is not an error to SQLite, so
    /// `db.changesCount` is checked explicitly. A `windowID` naming no real
    /// row is refused by the `REFERENCES window(id)` foreign key itself
    /// (SQLite throws), never reaching the `changesCount` check.
    /// Workstream Close slice C (plan section 4.3): hosting into a real
    /// window (`windowID != nil`) also clears `isClosed` in the SAME
    /// statement (SP-7/SP-2) - the schema's `CHECK` refuses a closed row
    /// with a non-null `windowId`, so a path that forgot this would throw,
    /// not silently desynchronise.
    func host(workstream workstreamID: WorkstreamID, in windowID: WindowID?) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE workstream SET windowId = ?, isClosed = CASE WHEN ? IS NULL THEN isClosed ELSE 0 END WHERE id = ?",
                arguments: [windowID, windowID, workstreamID]
            )
            guard db.changesCount == 1 else {
                throw WindowStoreError.workstreamNotFound(workstreamID)
            }
        }
    }

    /// Workstream Close slice C (plan section 4.3): unhosts and marks
    /// closed, in one statement.
    func closeWorkstream(_ workstreamID: WorkstreamID) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE workstream SET windowId = NULL, isClosed = 1 WHERE id = ?",
                arguments: [workstreamID]
            )
            guard db.changesCount == 1 else {
                throw WindowStoreError.workstreamNotFound(workstreamID)
            }
        }
    }

    /// Same F1 defensiveness. A `paneID` naming no real row is refused by
    /// the `REFERENCES pane(id)` foreign key itself.
    func setSelectedPane(inWorkstream workstreamID: WorkstreamID, to paneID: PaneID?) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE workstream SET selectedPaneId = ? WHERE id = ?",
                arguments: [paneID, workstreamID]
            )
            guard db.changesCount == 1 else {
                throw WindowStoreError.workstreamNotFound(workstreamID)
            }
        }
    }
}
