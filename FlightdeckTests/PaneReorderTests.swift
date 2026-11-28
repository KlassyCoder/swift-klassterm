import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Sidebar Polish (2026-10-14): drag-to-reorder panes within one
/// workstream. Three levels: the pure offset arithmetic
/// (`PaneOrder.reordered`), the real SQLite write
/// (`GRDBWorkstreamStore.reorderPanes`, whose permutation guard is the
/// recovery path for a drag computed from a stale render), and the
/// workspace verb the rail's `.onMove` calls, including the Cmd-N ordinals
/// it moves with it. The drag gesture itself is a manual check (M1 in the
/// 2026-11-24 Pane Drag Reorder Fix scope): nothing here can perform one.
/// It did not work when reported (Corey, 2026-11-24: "no drag starts"). The
/// row was a `Button`, the inferred cause: it takes the mouse-down, so the
/// `List` never begins a drag. `PaneRowView` now selects by tap gesture;
/// `PaneIDMenuItemTests` pins that source shape, and M1 decides whether the
/// drag works.
@MainActor
@Suite("Pane reorder")
struct PaneReorderTests {

    // MARK: - The offset arithmetic

    /// `reordered` must agree with SwiftUI's own
    /// `MutableCollection.move(fromOffsets:toOffset:)` - the method whose
    /// offsets `.onMove` hands over - for every single- and two-element
    /// source and every destination over lists of one to five elements.
    /// SwiftUI is the oracle here, imported by the test only, because the
    /// production file deliberately does not import it.
    ///
    /// Production edit that makes this fail: insert at `destination`
    /// unadjusted (moving down lands one place too far); reverse the
    /// moved elements' relative order.
    @Test func reorderedMatchesSwiftUIsMoveForEverySmallCase() {
        var checked = 0
        for count in 1...5 {
            let ids = Array(0..<count)
            var sources: [IndexSet] = ids.map { IndexSet(integer: $0) }
            for first in ids {
                for second in ids where second > first {
                    sources.append(IndexSet([first, second]))
                }
            }
            for source in sources {
                for destination in 0...count {
                    var expected = ids
                    expected.move(fromOffsets: source, toOffset: destination)
                    #expect(PaneOrder.reordered(ids, fromOffsets: source, toOffset: destination) == expected, "count \(count), source \(Array(source)), destination \(destination)")
                    checked += 1
                }
            }
        }
        #expect(checked > 100, "vacuity: the case grid collapsed")
    }

    /// A stale or malformed drag (an empty source, an offset past the
    /// end, a negative destination) is refused rather than clamped.
    @Test func reorderedRefusesOffsetsOutsideTheList() {
        let ids = ["a", "b", "c"]
        #expect(PaneOrder.reordered(ids, fromOffsets: IndexSet(), toOffset: 0) == nil)
        #expect(PaneOrder.reordered(ids, fromOffsets: IndexSet(integer: 3), toOffset: 0) == nil)
        #expect(PaneOrder.reordered(ids, fromOffsets: IndexSet(integer: 0), toOffset: 4) == nil)
        #expect(PaneOrder.reordered(ids, fromOffsets: IndexSet(integer: 0), toOffset: -1) == nil)
    }

    // MARK: - The real store

    private func makeStore() throws -> GRDBWorkstreamStore {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-pane-reorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try FlightdeckDatabase.open(fileURL: directory.appendingPathComponent("flightdeck.sqlite"), legacyRegistryURL: nil)
        try #require(!database.isReadOnly, "premise: the database opened writable")
        return GRDBWorkstreamStore(queue: database.queue)
    }

    private func insertPanes(_ names: [String], into store: GRDBWorkstreamStore, workstreamID: WorkstreamID) throws -> [PaneID] {
        try names.map { name in
            let pane = PaneRecord(workstreamId: workstreamID, projectId: nil, folderPath: "/tmp/flightdeck-pane-reorder-\(name)", displayName: name, ordinal: 0)
            _ = try store.insertPane(pane)
            return pane.id
        }
    }

    private func storedOrder(_ store: GRDBWorkstreamStore, _ workstreamID: WorkstreamID) throws -> [PaneRecord] {
        try store.loadAll().panes.filter { $0.workstreamId == workstreamID }
    }

    /// The new order is written densely, in one go, and survives a fresh
    /// `loadAll()`; another workstream's panes are untouched.
    ///
    /// Production edit that makes this fail: write the ordinals without
    /// the order (loadAll keeps A, B, C); renumber the other workstream.
    @Test func theStoreWritesTheNewOrderDensely() throws {
        let store = try makeStore()
        let workstream = try store.createWorkstream(name: "W")
        let other = try store.createWorkstream(name: "Other")
        let ids = try insertPanes(["A", "B", "C"], into: store, workstreamID: workstream.id)
        let otherIDs = try insertPanes(["X", "Y"], into: store, workstreamID: other.id)
        try #require(try storedOrder(store, workstream.id).map(\.id) == ids, "premise: inserted in order")

        try store.reorderPanes(inWorkstream: workstream.id, orderedIDs: [ids[2], ids[0], ids[1]])

        let reordered = try storedOrder(store, workstream.id)
        #expect(reordered.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(reordered.map(\.ordinal) == [0, 1, 2])
        let untouched = try storedOrder(store, other.id)
        #expect(untouched.map(\.id) == otherIDs)
        #expect(untouched.map(\.ordinal) == [0, 1])
    }

    /// The recovery path: an order that is not exactly a permutation of
    /// the workstream's panes - one missing (closed since the render), one
    /// duplicated, one from another workstream (moved since the render) -
    /// throws and writes nothing.
    ///
    /// Production edit that makes this fail: drop the permutation guard
    /// (the missing-pane order writes C at 0 and leaves B's ordinal
    /// colliding); compare counts only (the foreign order passes).
    @Test func theStoreRefusesAnOrderThatIsNotAPermutation() throws {
        let store = try makeStore()
        let workstream = try store.createWorkstream(name: "W")
        let other = try store.createWorkstream(name: "Other")
        let ids = try insertPanes(["A", "B", "C"], into: store, workstreamID: workstream.id)
        let foreign = try insertPanes(["X"], into: store, workstreamID: other.id)
        let before = try storedOrder(store, workstream.id)

        let bad: [[PaneID]] = [
            [ids[2], ids[0]],
            [ids[2], ids[0], ids[0]],
            [ids[2], ids[0], foreign[0]],
        ]
        for order in bad {
            #expect(throws: WorkstreamStoreError.reorderDoesNotMatchWorkstream(workstream.id)) {
                try store.reorderPanes(inWorkstream: workstream.id, orderedIDs: order)
            }
            #expect(try storedOrder(store, workstream.id) == before, "a refused order changed the stored panes")
        }
    }

    // MARK: - The workspace verb

    /// `movePanes` reorders the workstream's stored panes from the rail's
    /// offsets and the window's Cmd-N ordinals follow the new order; the
    /// live sessions are the same objects (Rule 1: row-only).
    ///
    /// Production edit that makes this fail: reorder `panes` instead of
    /// the stored records (the rail and ordinals keep the old order); read
    /// the offsets against a different list than `panesByWorkstream`.
    @Test func movePanesReordersTheWorkstreamAndItsOrdinals() throws {
        let workspace = try PerWindowWorkspaceFixture.makeWorkspace()
        let workstream = try PerWindowWorkspaceFixture.createWorkstream(workspace, "W")
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream])
        let a = try PerWindowWorkspaceFixture.openRunningPane(workspace, "A", in: workstream)
        let b = try PerWindowWorkspaceFixture.openRunningPane(workspace, "B", in: workstream)
        let c = try PerWindowWorkspaceFixture.openRunningPane(workspace, "C", in: workstream)
        try #require(workspace.workstreams.panesByWorkstream[workstream]?.map(\.id) == [a.id, b.id, c.id], "premise: opened in order")

        // Drag C to the top.
        #expect(workspace.movePanes(inWorkstream: workstream, fromOffsets: IndexSet(integer: 2), toOffset: 0))

        #expect(workspace.workstreams.panesByWorkstream[workstream]?.map(\.id) == [c.id, a.id, b.id])
        let rows = try #require(workspace.railModel(inWindow: window).sections.first?.rows)
        #expect(rows.map(\.id) == [c.id, a.id, b.id], "the rail does not show the new order")
        #expect(rows.map(\.ordinal) == [1, 2, 3], "the Cmd-N ordinals did not follow the new order")
        #expect(workspace.panes.first(where: { $0.id == c.id }) === c, "the reorder replaced a live session")
        #expect(c.state == .running)
    }

    /// A drag that would change nothing, or that names an offset the
    /// workstream no longer has, writes nothing and reports `false`.
    @Test func movePanesIgnoresANoOpAndAStaleDrag() throws {
        let workspace = try PerWindowWorkspaceFixture.makeWorkspace()
        let workstream = try PerWindowWorkspaceFixture.createWorkstream(workspace, "W")
        _ = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream])
        let a = try PerWindowWorkspaceFixture.openRunningPane(workspace, "A", in: workstream)
        let b = try PerWindowWorkspaceFixture.openRunningPane(workspace, "B", in: workstream)

        #expect(!workspace.movePanes(inWorkstream: workstream, fromOffsets: IndexSet(integer: 0), toOffset: 1), "dropping a row onto its own position wrote")
        #expect(!workspace.movePanes(inWorkstream: workstream, fromOffsets: IndexSet(integer: 2), toOffset: 0), "an offset past the end was accepted")
        #expect(workspace.workstreams.panesByWorkstream[workstream]?.map(\.id) == [a.id, b.id])
        #expect(workspace.workstreams.lastSaveError == nil)
    }
}
