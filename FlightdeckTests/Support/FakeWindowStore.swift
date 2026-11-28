import Foundation
@testable import Flightdeck

/// P5.3: an in-memory `WindowStore` with scriptable per-method failures -
/// the window-store analogue of `FakeWorkstreamStore`. `WindowStore`'s
/// protocol surface is GRDB-free, which is what lets this conform without
/// `FlightdeckTests` ever importing GRDB.
///
/// Reproduces `GRDBWindowStore`'s contract by hand: `createWindow()` takes
/// the current row count as its ordinal; `deleteWindow(id:)` unhosts every
/// workstream the row hosted (the in-memory analogue of `workstream.windowId
/// REFERENCES window(id) ON DELETE SET NULL`); `host(workstream:in:)`
/// REPLACES any previous hosting (one nullable column, never a join table -
/// property S3.1) and throws for a window id that names no row (the real
/// store's FK would); `loadAll()` orders by `(ordinal, id)`.
///
/// **What this fake cannot reproduce, stated rather than implied:** the
/// real `workstream.windowId`/`selectedPaneId` columns live ON the workstream
/// row, so deleting a workstream through `GRDBWorkstreamStore` takes its
/// hosting with it, and deleting a pane row nulls `selectedPaneId`. This
/// fake has no link to `FakeWorkstreamStore`, so those two cascades are
/// exercised only by `WindowStoreTests` (the real GRDB conformer over a
/// temp file), never by a `PaneWorkspace` test built over this fake.
///
/// `@MainActor`, matching `WindowStore`'s own protocol isolation.
@MainActor
final class FakeWindowStore: WindowStore {
    private(set) var windows: [WindowRecord] = []
    private(set) var hosting: [WorkstreamID: WindowID] = [:]
    private(set) var selectedPaneByWorkstream: [WorkstreamID: PaneID] = [:]
    /// Workstream Close slice C: the `isClosed = 1` rows. `host` with a
    /// non-nil window clears the id (the real store's `CASE` clause), and
    /// `closeWorkstream` unhosts and inserts in one call, like the real
    /// store's single `UPDATE`.
    private(set) var closedWorkstreams: Set<WorkstreamID> = []

    /// When set, the matching method throws this instead of mutating -
    /// scripted per method, so a test can make exactly ONE call fail.
    var loadAllError: Error?
    var createWindowError: Error?
    var deleteWindowError: Error?
    var setSelectedWorkstreamError: Error?
    var hostError: Error?
    var setSelectedPaneError: Error?
    var closeWorkstreamError: Error?

    private(set) var loadAllCallCount = 0
    private(set) var createWindowCallCount = 0
    private(set) var hostCallCount = 0
    private(set) var setSelectedPaneCallCount = 0
    private(set) var closeWorkstreamCallCount = 0

    /// Seeds a persisted row directly, bypassing `createWindow()`'s
    /// count-as-ordinal rule - models "rows already on disk from a previous
    /// run" (rows W2, W3, C7), where ordinals need not match insertion
    /// order.
    @discardableResult
    func seedWindow(ordinal: Int, id: WindowID = WindowID(), selectedWorkstreamId: WorkstreamID? = nil) -> WindowRecord {
        let record = WindowRecord(id: id, ordinal: ordinal, selectedWorkstreamId: selectedWorkstreamId)
        windows.append(record)
        return record
    }

    /// Seeds a persisted hosting directly (a `workstream.windowId` already
    /// on disk), without going through `host`'s call counter.
    func seedHosting(workstream workstreamID: WorkstreamID, in windowID: WindowID) {
        hosting[workstreamID] = windowID
    }

    /// Workstream Close slice C: seeds a persisted `isClosed = 1` row (a
    /// workstream closed in a previous run), unhosted.
    func seedClosed(workstream workstreamID: WorkstreamID) {
        hosting.removeValue(forKey: workstreamID)
        closedWorkstreams.insert(workstreamID)
    }

    func loadAll() throws -> WindowStoreSnapshot {
        loadAllCallCount += 1
        if let loadAllError { throw loadAllError }
        let ordered = windows.sorted {
            $0.ordinal == $1.ordinal ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : $0.ordinal < $1.ordinal
        }
        return WindowStoreSnapshot(windows: ordered, hosting: hosting, selectedPaneByWorkstream: selectedPaneByWorkstream, closedWorkstreams: closedWorkstreams)
    }

    @discardableResult
    func createWindow() throws -> WindowRecord {
        createWindowCallCount += 1
        if let createWindowError { throw createWindowError }
        let record = WindowRecord(ordinal: windows.count)
        windows.append(record)
        return record
    }

    func deleteWindow(id: WindowID) throws {
        if let deleteWindowError { throw deleteWindowError }
        guard windows.contains(where: { $0.id == id }) else {
            throw WindowStoreError.windowNotFound(id)
        }
        windows.removeAll { $0.id == id }
        hosting = hosting.filter { $0.value != id }
    }

    func setSelectedWorkstream(windowID: WindowID, to workstreamID: WorkstreamID?) throws {
        if let setSelectedWorkstreamError { throw setSelectedWorkstreamError }
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            throw WindowStoreError.windowNotFound(windowID)
        }
        windows[index].selectedWorkstreamId = workstreamID
    }

    func host(workstream workstreamID: WorkstreamID, in windowID: WindowID?) throws {
        hostCallCount += 1
        if let hostError { throw hostError }
        if let windowID {
            guard windows.contains(where: { $0.id == windowID }) else {
                throw WindowStoreError.windowNotFound(windowID)
            }
            hosting[workstreamID] = windowID
            closedWorkstreams.remove(workstreamID)
        } else {
            hosting.removeValue(forKey: workstreamID)
        }
    }

    /// The real store's `UPDATE workstream SET windowId = NULL, isClosed =
    /// 1 WHERE id = ?`. This fake has no workstream table, so it cannot
    /// throw for an unknown id; it records the call count so a test can
    /// assert "nothing was written".
    func closeWorkstream(_ workstreamID: WorkstreamID) throws {
        closeWorkstreamCallCount += 1
        if let closeWorkstreamError { throw closeWorkstreamError }
        hosting.removeValue(forKey: workstreamID)
        closedWorkstreams.insert(workstreamID)
    }

    func setSelectedPane(inWorkstream workstreamID: WorkstreamID, to paneID: PaneID?) throws {
        setSelectedPaneCallCount += 1
        if let setSelectedPaneError { throw setSelectedPaneError }
        if let paneID {
            selectedPaneByWorkstream[workstreamID] = paneID
        } else {
            selectedPaneByWorkstream.removeValue(forKey: workstreamID)
        }
    }
}
