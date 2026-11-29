import Foundation
import GRDB
import Observation
import os
import Testing
@testable import KlassTerm

@MainActor
@Suite("Workstream reorder")
struct WorkstreamReorderTests {
    private typealias F = PerWindowWorkspaceFixture

    /// W1. Moving against global indexes shifts the off-window or closed slots.
    /// Publishing only in memory, rewriting unchanged ordinals, or selecting
    /// the dragged pane also makes this fail.
    @Test func workspaceReordersOnlyHostedSlotsAndPreservesSelection() throws {
        let url = try makeDatabaseURL()
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            databaseFileURL: url
        )
        workspace.loadPersistedState()
        try #require(!workspace.database.isReadOnly && workspace.database.openWarning == nil)
        let queue = workspace.database.queue
        let store = GRDBWorkstreamStore(queue: queue)
        let windowStore = GRDBWindowStore(queue: queue)
        let a = try F.createWorkstream(workspace, "A")
        let x = try F.createWorkstream(workspace, "X")
        let b = try F.createWorkstream(workspace, "B")
        let y = try F.createWorkstream(workspace, "Y")
        let c = try F.createWorkstream(workspace, "C")
        let here = F.openWindow(workspace, hosting: [a, b, c], key: true)
        let elsewhere = F.openWindow(workspace, hosting: [x, y])
        try #require(workspace.closeWorkstream(y, inWindow: elsewhere, stoppingActivePanes: false) == .closed(stoppedPaneCount: 0))
        let paneA = try F.openRunningPane(workspace, "Pane A", in: a)
        let paneB = try F.openRunningPane(workspace, "Pane B", in: b)
        let paneC = try F.openRunningPane(workspace, "Pane C", in: c)
        let paneX = try F.openRunningPane(workspace, "Pane X", in: x)

        workspace.selectPane(atOrdinal: 1)
        try #require(workspace.selectedPaneID == paneA.id, "premise: the key window's first shortcut selects A")
        workspace.selectPane(id: paneB.id)
        let before = try store.loadAll()
        let windowBefore = try windowStore.loadAll()
        try #require(before.workstreams.map(\.id) == [a, x, b, y, c])
        try #require(try rawOrdinals(queue) == ["A:0", "X:1", "B:2", "Y:3", "C:4"])
        try #require(windowBefore.hosting == [a: here, b: here, c: here, x: elsewhere])
        try #require(windowBefore.closedWorkstreams == [y])
        try #require(windowBefore.windows.first { $0.id == here }?.selectedWorkstreamId == b)
        try #require(before.selectedPaneID == paneB.id && windowBefore.selectedPaneByWorkstream[b] == paneB.id)
        try #require(workspace.presentedPane(inWindow: here) === paneB)
        let membership = Dictionary(grouping: before.panes, by: \.workstreamId).mapValues { $0.map(\.id) }
        try #require(membership == [a: [paneA.id], x: [paneX.id], b: [paneB.id], c: [paneC.id]])
        try #require(workspace.railModel(inWindow: here).sections.map(\.id) == [a, b, c])

        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_unchanged_workstream_ordinal
                BEFORE UPDATE OF ordinal ON workstream WHEN OLD.ordinal = NEW.ordinal
                BEGIN SELECT RAISE(ABORT, 'fixture refused rewriting an unchanged ordinal'); END;
                """)
        }

        #expect(workspace.moveWorkstream(c, to: .init(id: a, position: .before), inWindow: here))
        #expect(try rawOrdinals(queue) == ["C:0", "X:1", "A:2", "Y:3", "B:4"])
        #expect(workspace.railModel(inWindow: here).sections.map(\.id) == [c, a, b])
        #expect(workspace.presentedPane(inWindow: here) === paneB)
        #expect(workspace.selectedPaneID == paneB.id)

        #expect(workspace.moveWorkstream(a, to: .init(id: b, position: .after), inWindow: here))
        #expect(try rawOrdinals(queue) == ["C:0", "X:1", "B:2", "Y:3", "A:4"])
        let sectionModel = workspace.railModel(inWindow: here).sections
        #expect(sectionModel.map(\.id) == [c, b, a])
        #expect(sectionModel.flatMap(\.rows).map(\.id) == [paneC.id, paneB.id, paneA.id])
        #expect(sectionModel.flatMap(\.rows).map(\.ordinal) == [1, 2, 3])
        #expect(workspace.railModel(inWindow: elsewhere).sections.map(\.id) == [x])
        #expect(workspace.presentedPane(inWindow: here) === paneB)
        #expect(workspace.selectedPaneID == paneB.id)
        #expect(try windowStore.loadAll() == windowBefore)
        let after = try store.loadAll()
        #expect(after.panes == before.panes)
        #expect(after.selectedPaneID == paneB.id)
        for pane in [paneA, paneB, paneC, paneX] {
            #expect(workspace.panes.first { $0.id == pane.id } === pane)
            #expect(pane.state == .running)
        }

        let reopened = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let reloaded = WorkstreamRegistry(store: GRDBWorkstreamStore(queue: reopened.queue))
        reloaded.load()
        #expect(reloaded.workstreams.map(\.id) == [c, x, b, y, a])
        #expect(reloaded.workstreams.map(\.ordinal) == [0, 1, 2, 3, 4])

        workspace.selectPane(atOrdinal: 1)
        #expect(workspace.selectedPaneID == paneC.id)
        workspace.selectPane(atOrdinal: 3)
        #expect(workspace.selectedPaneID == paneA.id)
    }

    /// W2. Resolving the drag by its old offsets or names moves the wrong ID.
    /// Rejecting a collapsed source or anchor refuses a valid drag.
    @Test func dropUsesLiveStableIDsAcrossRenameCollapseAndHosting() throws {
        let workspace = try F.makeWorkspace()
        let decoy = try F.createWorkstream(workspace, "Duplicate")
        let neighbor = try F.createWorkstream(workspace, "Neighbor")
        let anchor = try F.createWorkstream(workspace, "Old anchor")
        let source = try F.createWorkstream(workspace, "Duplicate")
        let tail = try F.createWorkstream(workspace, "Tail")
        let window = F.openWindow(workspace, hosting: [decoy, anchor, source, tail])
        workspace.toggleCollapse(id: source)
        let dragStart = workspace.railModel(inWindow: window).sections
        try #require(dragStart.map(\.id) == [decoy, anchor, source, tail])
        try #require(dragStart.map(\.isExpanded) == [true, true, false, true])
        try #require(workspace.workstreams.workstreams.filter { $0.name == "Duplicate" }.map(\.id) == [decoy, source])
        let dragged = try #require(dragStart.first { $0.id == source }?.id)
        let target = WorkstreamDropTarget(id: anchor, position: .before)

        workspace.renameWorkstream(id: anchor, to: "Renamed anchor")
        workspace.toggleCollapse(id: anchor)
        workspace.showWorkstream(neighbor, inWindow: window)
        let live = workspace.railModel(inWindow: window).sections
        try #require(live.map(\.id) == [decoy, neighbor, anchor, source, tail])
        try #require(live.first { $0.id == anchor }?.title == "Renamed anchor")
        try #require(live.map(\.isExpanded) == [true, true, false, false, true])

        #expect(workspace.moveWorkstream(dragged, to: target, inWindow: window))
        let reordered = workspace.railModel(inWindow: window).sections
        #expect(reordered.map(\.id) == [decoy, neighbor, source, anchor, tail])
        #expect(reordered.map(\.isExpanded) == [true, true, false, false, true])
        #expect(reordered.first { $0.id == anchor }?.title == "Renamed anchor")
    }

    /// W3. Removing either hosting guard or reaching the store for a self-drop
    /// or an already adjacent drop makes this fail.
    @Test func dropsRefuseStaleForeignAndUnchangedTargetsBeforeWriting() throws {
        let store = FakeWorkstreamStore()
        let workspace = try F.makeWorkspace(workstreamStore: store)
        let a = try F.createWorkstream(workspace, "A")
        let b = try F.createWorkstream(workspace, "B")
        let c = try F.createWorkstream(workspace, "C")
        let closing = try F.createWorkstream(workspace, "Closing")
        let deleting = try F.createWorkstream(workspace, "Deleting")
        let here = F.openWindow(workspace, hosting: [a, b, c, closing, deleting])
        let elsewhere = F.openWindow(workspace, hosting: [])
        let beforeA = WorkstreamDropTarget(id: a, position: .before)
        let beforeDeleting = WorkstreamDropTarget(id: deleting, position: .before)
        let afterB = WorkstreamDropTarget(id: b, position: .after)
        try #require(workspace.railModel(inWindow: here).sections.map(\.id) == [a, b, c, closing, deleting])
        try #require(store.reorderWorkstreamsCallCount == 0)

        try #require(workspace.closeWorkstream(closing, inWindow: here, stoppingActivePanes: false) == .closed(stoppedPaneCount: 0))
        try #require(workspace.windows.isClosed(closing) && workspace.windows.window(hosting: closing) == nil)
        #expect(!workspace.moveWorkstream(closing, to: beforeA, inWindow: here))
        workspace.deleteWorkstream(id: deleting)
        try #require(try store.loadAll().workstreams.map(\.id) == [a, b, c, closing])
        #expect(!workspace.moveWorkstream(c, to: beforeDeleting, inWindow: here))

        workspace.showWorkstream(b, inWindow: elsewhere)
        try #require(workspace.windows.window(hosting: b) == elsewhere)
        try #require(workspace.railModel(inWindow: here).sections.map(\.id) == [a, c])
        #expect(!workspace.moveWorkstream(c, to: afterB, inWindow: here), "foreign target")
        #expect(!workspace.moveWorkstream(b, to: beforeA, inWindow: here), "foreign source")
        workspace.showWorkstream(b, inWindow: here)
        try #require(workspace.railModel(inWindow: here).sections.map(\.id) == [a, b, c])
        #expect(!workspace.moveWorkstream(a, to: beforeA, inWindow: here), "self-drop")
        #expect(!workspace.moveWorkstream(a, to: .init(id: b, position: .before), inWindow: here), "already before")
        #expect(!workspace.moveWorkstream(b, to: .init(id: a, position: .after), inWindow: here), "already after")
        #expect(store.reorderWorkstreamsCallCount == 0)
        #expect(try store.loadAll().workstreams.map(\.id) == [a, b, c, closing])

        #expect(workspace.moveWorkstream(c, to: beforeA, inWindow: here))
        #expect(store.reorderWorkstreamsCallCount == 1)
        #expect(try store.loadAll().workstreams.map(\.id) == [c, a, b, closing])
    }

    /// W4. Checking only the current ID set accepts a stale same-set order.
    /// Checking only the count accepts a duplicate or unrelated proposed ID.
    @Test func storeRefusesStaleOrdersAndInvalidPermutations() throws {
        let queue = try makeMemoryQueue()
        let store = GRDBWorkstreamStore(queue: queue)
        let a = try store.createWorkstream(name: "A").id
        let b = try store.createWorkstream(name: "B").id
        let c = try store.createWorkstream(name: "C").id
        let captured = try store.loadAll().workstreams.map(\.id)
        try #require(captured == [a, b, c])

        // The captured snapshot precedes this separate, committed permutation.
        try queue.write { db in
            try db.execute(sql: "UPDATE workstream SET ordinal = CASE name WHEN 'A' THEN 2 WHEN 'C' THEN 0 ELSE ordinal END")
        }
        let afterPermutation = try store.loadAll().workstreams.map(\.id)
        try #require(afterPermutation == [c, b, a] && Set(afterPermutation) == Set(captured))
        #expect(throws: WorkstreamStoreError.workstreamOrderChanged) {
            try store.reorderWorkstreams(expectedIDs: captured, orderedIDs: [b, a, c])
        }
        #expect(try rawOrdinals(queue) == ["C:0", "B:1", "A:2"])

        let d = try store.createWorkstream(name: "D").id
        let afterInsert = try store.loadAll().workstreams.map(\.id)
        try #require(afterInsert == [c, b, a, d])
        // Each proposal fits the new membership, leaving the stale expected
        // order as the reason to refuse.
        #expect(throws: WorkstreamStoreError.workstreamOrderChanged) {
            try store.reorderWorkstreams(expectedIDs: afterPermutation, orderedIDs: [d, b, a, c])
        }
        #expect(try rawOrdinals(queue) == ["C:0", "B:1", "A:2", "D:3"])

        try store.deleteWorkstream(id: b)
        let afterDelete = try store.loadAll().workstreams.map(\.id)
        try #require(afterDelete == [c, a, d])
        #expect(throws: WorkstreamStoreError.workstreamOrderChanged) {
            try store.reorderWorkstreams(expectedIDs: afterInsert, orderedIDs: [d, c, a])
        }
        #expect(try rawOrdinals(queue) == ["C:0", "A:1", "D:2"])

        for invalid in [[d, a, a], [d, c], [d, c, b]] {
            #expect(throws: WorkstreamStoreError.invalidWorkstreamOrder) {
                try store.reorderWorkstreams(expectedIDs: afterDelete, orderedIDs: invalid)
            }
            #expect(try rawOrdinals(queue) == ["C:0", "A:1", "D:2"])
        }

        do {
            let snapshot = try store.reorderWorkstreams(expectedIDs: afterDelete, orderedIDs: [d, c, a])
            #expect(snapshot.workstreams.map(\.id) == [d, c, a])
            #expect(snapshot.workstreams.map(\.ordinal) == [0, 1, 2])
        } catch {
            Issue.record("A fresh, complete permutation threw \(error)")
        }
        #expect(try rawOrdinals(queue) == ["D:0", "C:1", "A:2"])
    }

    /// W5. Calling the store from read-only mode or publishing the candidate
    /// before the store commits makes this fail, even if publication is reverted.
    @Test func registryReportsReadOnlyAndThrowingStoresWithoutPublishing() throws {
        let store = FakeWorkstreamStore()
        let a = try store.createWorkstream(name: "A").id
        let b = try store.createWorkstream(name: "B").id
        let readonly = WorkstreamRegistry(store: store, isReadOnly: true)
        let writable = WorkstreamRegistry(store: store)
        readonly.load()
        writable.load()
        try #require(readonly.isReadOnly && !writable.isReadOnly)
        try #require(readonly.workstreams.map(\.id) == [a, b] && writable.workstreams.map(\.id) == [a, b])
        try #require(readonly.lastSaveError == nil && writable.lastSaveError == nil && store.reorderWorkstreamsCallCount == 0)

        let readonlyChanged = observeOrder(readonly)
        #expect(!readonly.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(readonly.lastSaveError?.contains("read-only") == true)
        #expect(store.reorderWorkstreamsCallCount == 0)
        #expect(!readonlyChanged.withLock { $0 })
        #expect(readonly.workstreams.map(\.id) == [a, b])

        store.reorderWorkstreamsError = FixtureError.refusedReorder
        let writableChanged = observeOrder(writable)
        #expect(!writable.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(writable.lastSaveError?.contains("refusedReorder") == true)
        #expect(store.reorderWorkstreamsCallCount == 1)
        #expect(!writableChanged.withLock { $0 })
        #expect(writable.workstreams.map(\.id) == [a, b])
        #expect(try store.loadAll().workstreams.map(\.id) == [a, b])

        store.reorderWorkstreamsError = nil
        #expect(writable.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(store.reorderWorkstreamsCallCount == 2)
        #expect(writableChanged.withLock { $0 }, "paired success proves the observer sees publication")
        #expect(writable.workstreams.map(\.id) == [b, a])
        #expect(try store.loadAll().workstreams.map(\.id) == [b, a])
    }

    /// W5. Committing ordinal changes individually leaks the first update when
    /// SQLite aborts the second. Reloading after a failed write cannot undo it.
    @Test func storeRollsBackWhenTheSecondChangedOrdinalFails() throws {
        let queue = try makeMemoryQueue()
        let store = GRDBWorkstreamStore(queue: queue)
        let a = try store.createWorkstream(name: "A").id
        let b = try store.createWorkstream(name: "B").id
        let registry = WorkstreamRegistry(store: store)
        registry.load()
        try #require(registry.workstreams.map(\.id) == [a, b] && registry.lastSaveError == nil)
        let denial = "fixture refused second ordinal update"
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE workstreamReorderProbe (id INTEGER PRIMARY KEY);
                CREATE TRIGGER refuse_second_workstream_ordinal
                BEFORE UPDATE OF ordinal ON workstream
                WHEN OLD.ordinal <> NEW.ordinal
                BEGIN
                  INSERT INTO workstreamReorderProbe VALUES (NULL);
                  SELECT RAISE(ABORT, 'fixture refused second ordinal update')
                    WHERE (SELECT COUNT(*) FROM workstreamReorderProbe) = 2;
                END;
                """)
        }

        // A raw transaction admits the first statement and refuses the second.
        // This checks the trigger independently of the reorder implementation.
        do {
            try queue.write { db in
                try db.execute(sql: "UPDATE workstream SET ordinal = 0 WHERE name = 'B'")
                try #require(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workstreamReorderProbe") == 1)
                try db.execute(sql: "UPDATE workstream SET ordinal = 1 WHERE name = 'A'")
            }
            Issue.record("Fixture trigger did not refuse the second update")
            return
        } catch let error as DatabaseError {
            try #require(error.message == denial)
        }
        try #require(try rawOrdinals(queue) == ["A:0", "B:1"])

        #expect(!registry.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(registry.lastSaveError?.contains(denial) == true)
        #expect(registry.workstreams.map(\.id) == [a, b])
        #expect(try rawOrdinals(queue) == ["A:0", "B:1"])

        try queue.write { try $0.execute(sql: "DROP TRIGGER refuse_second_workstream_ordinal") }
        #expect(registry.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(registry.workstreams.map(\.id) == [b, a])
        #expect(try rawOrdinals(queue) == ["B:0", "A:1"])
    }

    /// W5. Committing the writes before constructing the authoritative
    /// snapshot leaks reordered ordinals when the snapshot query fails.
    @Test func storeRollsBackWhenTheSnapshotCannotReadAppState() throws {
        let queue = try makeMemoryQueue()
        let store = GRDBWorkstreamStore(queue: queue)
        let a = try store.createWorkstream(name: "A").id
        let b = try store.createWorkstream(name: "B").id
        let registry = WorkstreamRegistry(store: store)
        registry.load()
        try #require(registry.workstreams.map(\.id) == [a, b])
        try #require(registry.loadFailure == nil && registry.lastSaveError == nil)
        let appStateDDL = try #require(try queue.read {
            try String.fetchOne($0, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'appState'")
        })
        try queue.write { try $0.execute(sql: "DROP TABLE appState") }
        try #require(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name = 'appState'") } == 0)
        try #require(try rawOrdinals(queue) == ["A:0", "B:1"], "premise: the ordinal rows remain readable")

        #expect(!registry.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(registry.lastSaveError?.contains("appState") == true)
        #expect(registry.workstreams.map(\.id) == [a, b])
        #expect(try rawOrdinals(queue) == ["A:0", "B:1"])

        try queue.write { db in
            try db.execute(sql: appStateDDL)
            try db.execute(sql: "INSERT INTO appState (id) VALUES (1)")
        }
        try #require(try store.loadAll().workstreams.map(\.id) == [a, b], "premise: the restored table makes snapshots readable again")
        #expect(registry.reorderWorkstreams(expectedIDs: [a, b], orderedIDs: [b, a]))
        #expect(registry.workstreams.map(\.id) == [b, a])
        #expect(try rawOrdinals(queue) == ["B:0", "A:1"])
    }

    private enum FixtureError: Error {
        case refusedReorder
    }

    private func makeDatabaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent("klassterm-workstream-reorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("klassterm.sqlite")
    }

    private func makeMemoryQueue() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox()).migrate(queue)
        return queue
    }

    /// Raw ordinal probes are independent of the store's ordered snapshot.
    private func rawOrdinals(_ queue: DatabaseQueue) throws -> [String] {
        try queue.read {
            try String.fetchAll($0, sql: "SELECT name || ':' || ordinal FROM workstream ORDER BY ordinal, id")
        }
    }

    private func observeOrder(_ registry: WorkstreamRegistry) -> OSAllocatedUnfairLock<Bool> {
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = registry.workstreams
        } onChange: {
            changed.withLock { $0 = true }
        }
        return changed
    }
}
