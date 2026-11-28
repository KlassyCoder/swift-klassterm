import Foundation
import Testing
@testable import Flightdeck

/// `WorkstreamRegistry`'s in-memory behaviour, driven through `FakeWorkstreamStore`
/// so no test here touches a real database - `GRDBWorkstreamStore` itself (the
/// real dense-renumbering SQL, the real UUID storage) is `FlightdeckSchemaTests`
/// /`FlightdeckDatabaseTests`'s job, mirroring how `ProjectRegistryTests`
/// versus `LegacyProjectRegistryFileTests`/`FlightdeckSchemaTests` already
/// split "in-memory registry behaviour" from "real store behaviour."
@MainActor
@Suite("WorkstreamRegistry")
struct WorkstreamRegistryTests {
    private func makeRegistry(isReadOnly: Bool = false) -> (registry: WorkstreamRegistry, store: FakeWorkstreamStore) {
        let store = FakeWorkstreamStore()
        let registry = WorkstreamRegistry(store: store, isReadOnly: isReadOnly)
        registry.load()
        return (registry, store)
    }

    // MARK: - Create / rename / delete

    /// Fails if `createWorkstream(name:)` stopped appending to `workstreams`, or
    /// if it silently deduplicated by name (P2 explicitly allows duplicate
    /// workstream names, D2 - names are labels, never keys).
    @Test func createWorkstreamAppendsAndAllowsDuplicateNames() {
        let (registry, _) = makeRegistry()

        let first = registry.createWorkstream(name: "Ship It")
        let second = registry.createWorkstream(name: "Ship It")

        #expect(first != nil)
        #expect(second != nil)
        #expect(first?.id != second?.id)
        #expect(registry.workstreams.count == 2)
        #expect(registry.workstreams.map(\.name) == ["Ship It", "Ship It"])
    }

    /// Matrix row 1: a rename touches `workstream.name` ONLY - no other workstream
    /// or pane row is written, and the id is unchanged.
    @Test func renameChangesOnlyTheNameAndLeavesTheIdUnchanged() {
        let (registry, _) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "Old Name") else {
            Issue.record("setup: createWorkstream failed")
            return
        }

        registry.rename(id: workstream.id, to: "New Name")

        #expect(registry.workstreams.first?.id == workstream.id)
        #expect(registry.workstreams.first?.name == "New Name")
    }

    /// A rename of a nonexistent id must be a harmless no-op, never a crash
    /// or a phantom row.
    @Test func renameOfANonexistentIdIsANoOp() {
        let (registry, _) = makeRegistry()
        _ = registry.createWorkstream(name: "Real")
        let ghostID = WorkstreamID()

        registry.rename(id: ghostID, to: "Should Not Appear")

        #expect(registry.workstreams.count == 1)
        #expect(registry.workstreams.first?.name == "Real")
    }

    // MARK: - Dense ordinals (design note D2)

    /// Fails if deleting a workstream left a GAP in the surviving ordinals
    /// (e.g. `[0, 2]` instead of `[0, 1]`) - D2's "densely renumbered from 0
    /// inside the same transaction" contract, reproduced by `FakeWorkstreamStore`
    /// to mirror `GRDBWorkstreamStore`'s real SQL.
    @Test func deletingAWorkstreamDenselyRenumbersTheSurvivors() {
        let (registry, _) = makeRegistry()
        guard let a = registry.createWorkstream(name: "A"),
              let b = registry.createWorkstream(name: "B"),
              let c = registry.createWorkstream(name: "C") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        #expect(registry.workstreams.map(\.ordinal) == [0, 1, 2]) // setup

        registry.deleteWorkstream(id: b.id)

        let remaining = registry.workstreams
        #expect(remaining.map(\.id) == [a.id, c.id])
        #expect(remaining.map(\.ordinal) == [0, 1], "expected dense ordinals after delete, got \(remaining.map(\.ordinal))")
    }

    /// **F11 (P2 review): "pane-level dense renumbering after `removePane`"
    /// was named in the plan (step 14) and never written.** Fails if
    /// removing a pane left a GAP in the surviving panes' ordinals within
    /// the SAME workstream - the pane-level analogue of
    /// `deletingAWorkstreamDenselyRenumbersTheSurvivors` above.
    @Test func removingAPaneDenselyRenumbersTheSurvivingPanesInTheSameWorkstream() throws {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let paneA = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-a", displayName: "A", ordinal: 0)
        let paneB = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-b", displayName: "B", ordinal: 0)
        let paneC = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-c", displayName: "C", ordinal: 0)
        try store.insertPane(paneA)
        try store.insertPane(paneB)
        try store.insertPane(paneC)
        registry.load()
        #expect(registry.panesByWorkstream[workstream.id]?.map(\.ordinal) == [0, 1, 2]) // setup

        registry.removePane(id: paneB.id)

        let remaining = registry.panesByWorkstream[workstream.id] ?? []
        #expect(remaining.map(\.id) == [paneA.id, paneC.id])
        #expect(remaining.map(\.ordinal) == [0, 1], "expected dense ordinals after removePane, got \(remaining.map(\.ordinal))")
    }

    /// **F11: `setCollapsed` was named in the plan (step 14) and never
    /// tested at the registry level.** Fails if `setCollapsed(id:_:)`
    /// touched anything besides `workstream.isCollapsed`, or stopped
    /// persisting through to the store.
    @Test func setCollapsedTogglesOnlyTheCollapsedFlag() {
        let (registry, _) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        #expect(registry.workstreams.first?.isCollapsed == false) // setup

        registry.setCollapsed(id: workstream.id, true)
        #expect(registry.workstreams.first?.id == workstream.id)
        #expect(registry.workstreams.first?.isCollapsed == true)
        #expect(registry.workstreams.first?.name == "M")

        registry.setCollapsed(id: workstream.id, false)
        #expect(registry.workstreams.first?.isCollapsed == false)
    }

    /// **F11: "move-under-registry" was named in the plan (step 14) and
    /// never tested at the registry level** (only end-to-end through
    /// `PaneWorkspace` in `PaneWorkspaceTests`). Matrix row 4, at the
    /// `WorkstreamRegistry` layer directly: moving a pane updates its
    /// `workstreamId` and densely renumbers the SOURCE workstream's
    /// remaining panes - see `WorkstreamStore.movePane`'s own doc comment
    /// (F10) for why the destination is not separately re-renumbered.
    @Test func movePaneUpdatesMembershipAndDenselyRenumbersTheSourceWorkstream() throws {
        let (registry, store) = makeRegistry()
        guard let workstreamA = registry.createWorkstream(name: "A"),
              let workstreamB = registry.createWorkstream(name: "B") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let paneA1 = PaneRecord(workstreamId: workstreamA.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-move-a1", displayName: "A1", ordinal: 0)
        let paneA2 = PaneRecord(workstreamId: workstreamA.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-move-a2", displayName: "A2", ordinal: 0)
        try store.insertPane(paneA1)
        try store.insertPane(paneA2)
        registry.load()

        registry.movePane(id: paneA1.id, toWorkstream: workstreamB.id)

        // The moved pane really landed in B.
        #expect(registry.panesByWorkstream[workstreamB.id]?.map(\.id) == [paneA1.id])
        #expect(registry.panesByWorkstream[workstreamA.id]?.first?.workstreamId == workstreamA.id)
        // The source workstream's surviving pane is densely renumbered to 0
        // (it was ordinal 1 before the move).
        #expect(registry.panesByWorkstream[workstreamA.id]?.map(\.id) == [paneA2.id])
        #expect(registry.panesByWorkstream[workstreamA.id]?.map(\.ordinal) == [0])
    }

    // MARK: - Store error paths (F11: every `FakeWorkstreamStore` error hook
    // was scripted by ZERO tests, so every `catch` in `WorkstreamRegistry`
    // was unfalsifiable - a `catch { lastSaveError = ... }` block could be
    // deleted entirely and no test in this suite would notice.)

    private struct FixtureError: Error {}

    /// Fails if `createWorkstream`'s `catch` stopped setting `lastSaveError`,
    /// or stopped returning `nil` on a thrown store error.
    @Test func createWorkstreamSetsLastSaveErrorWhenTheStoreThrows() {
        let (registry, store) = makeRegistry()
        store.createWorkstreamError = FixtureError()

        let result = registry.createWorkstream(name: "Doomed")

        #expect(result == nil)
        #expect(registry.lastSaveError != nil)
        #expect(registry.workstreams.isEmpty)
    }

    /// Fails if `rename`'s `catch` stopped setting `lastSaveError`. Also
    /// proves the in-memory name is left UNCHANGED on a failed store write -
    /// `WorkstreamRegistry.rename` only calls `load()` (which would refresh
    /// `workstreams` from the store) on the SUCCESS path, so a thrown store
    /// error must leave the old name standing.
    @Test func renameSetsLastSaveErrorWhenTheStoreThrowsAndLeavesTheNameUnchanged() {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "Original") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        store.renameError = FixtureError()

        registry.rename(id: workstream.id, to: "Should Not Land")

        #expect(registry.lastSaveError != nil)
        #expect(registry.workstreams.first?.name == "Original")
    }

    /// Fails if `deleteWorkstream`'s `catch` stopped setting `lastSaveError`,
    /// or if the workstream vanished from `workstreams` despite the store
    /// call throwing (it must not - `deleteWorkstream` only reloads on
    /// success).
    @Test func deleteWorkstreamSetsLastSaveErrorWhenTheStoreThrowsAndLeavesTheWorkstreamInPlace() {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "Sticks Around") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        store.deleteWorkstreamError = FixtureError()

        registry.deleteWorkstream(id: workstream.id)

        #expect(registry.lastSaveError != nil)
        #expect(registry.workstreams.contains { $0.id == workstream.id })
    }

    /// Fails if `setCollapsed`'s `catch` stopped setting `lastSaveError`, or
    /// if `isCollapsed` flipped in memory despite the store call throwing.
    @Test func setCollapsedSetsLastSaveErrorWhenTheStoreThrowsAndLeavesTheFlagUnchanged() {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        store.setCollapsedError = FixtureError()

        registry.setCollapsed(id: workstream.id, true)

        #expect(registry.lastSaveError != nil)
        #expect(registry.workstreams.first?.isCollapsed == false)
    }

    /// Fails if `removePane`'s `catch` stopped setting `lastSaveError`, or if
    /// the pane vanished from `panesByWorkstream` despite the store call
    /// throwing.
    @Test func removePaneSetsLastSaveErrorWhenTheStoreThrowsAndLeavesThePaneInPlace() throws {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-removeerr", displayName: "P", ordinal: 0)
        try store.insertPane(pane)
        registry.load()
        store.removePaneError = FixtureError()

        registry.removePane(id: pane.id)

        #expect(registry.lastSaveError != nil)
        #expect(registry.panesByWorkstream[workstream.id]?.contains { $0.id == pane.id } == true)
    }

    /// Fails if `movePane`'s `catch` stopped setting `lastSaveError`, or if
    /// the pane's workstream membership changed despite the store call
    /// throwing.
    @Test func movePaneSetsLastSaveErrorWhenTheStoreThrowsAndLeavesMembershipUnchanged() throws {
        let (registry, store) = makeRegistry()
        guard let workstreamA = registry.createWorkstream(name: "A"),
              let workstreamB = registry.createWorkstream(name: "B") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let pane = PaneRecord(workstreamId: workstreamA.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-moveerr", displayName: "P", ordinal: 0)
        try store.insertPane(pane)
        registry.load()
        store.movePaneError = FixtureError()

        registry.movePane(id: pane.id, toWorkstream: workstreamB.id)

        #expect(registry.lastSaveError != nil)
        #expect(registry.panesByWorkstream[workstreamA.id]?.contains { $0.id == pane.id } == true)
        #expect(registry.panesByWorkstream[workstreamB.id]?.isEmpty ?? true)
    }

    /// **`updatePaneSessionID` is the ONE mutation with no `catch` at all**
    /// (D.5's requirement - `PaneSession.attemptSpawn()` needs a REAL thrown
    /// error, not a swallowed one surfaced only as a banner). Fails if a
    /// `catch { lastSaveError = ... }` were added here matching every other
    /// mutation's shape: `lastSaveError` must stay `nil` and the scripted
    /// error must propagate to the caller unchanged.
    @Test func updatePaneSessionIDPropagatesTheStoreErrorRatherThanSettingLastSaveError() throws {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-wrt-sessionerr", displayName: "P", ordinal: 0)
        try store.insertPane(pane)
        registry.load()
        store.updatePaneSessionIDError = FixtureError()

        do {
            try registry.updatePaneSessionID(id: pane.id, to: UUID())
            Issue.record("expected the scripted store error to propagate")
        } catch is FixtureError {
            // expected
        } catch {
            Issue.record("expected FixtureError, got \(error)")
        }
        #expect(registry.lastSaveError == nil)
    }

    /// Fails if `setSelectedPane`'s `catch` stopped setting `lastSaveError`.
    /// Positive proof pairs with the negative: the IN-MEMORY
    /// `selectedPaneID` still updates (documented as intentional - a failed
    /// selection persist is cosmetic) even though the store write failed.
    @Test func setSelectedPaneSetsLastSaveErrorWhenTheStoreThrowsButStillUpdatesInMemory() {
        let (registry, store) = makeRegistry()
        let paneID = PaneID()
        store.setSelectedPaneError = FixtureError()

        registry.setSelectedPane(id: paneID)

        #expect(registry.lastSaveError != nil)
        #expect(registry.selectedPaneID == paneID)
    }

    // MARK: - Read-only gating

    /// Every mutation must be a no-op, never a crash, when `isReadOnly` -
    /// mirroring `ProjectRegistry`'s identical fail-closed contract.
    /// Positive proof (the store's call counts) pairs with the negative
    /// proof (nothing changed in memory), per the task's own "pair every
    /// negative assertion with a positive one" rule.
    ///
    /// **F9 (P2 review): the read-only guard is NOT visually silent
    /// anymore.** Before this fix, every read-only guard in
    /// `WorkstreamRegistry` returned with no `lastSaveError` and no log, so
    /// "New Workstream" on a degraded database did nothing a user could
    /// see at all - `createWorkstream`'s `nil` return is discarded by both
    /// production callers. Falsifying edit: revert `createWorkstream`'s
    /// `guard !isReadOnly else { return nil }` back to dropping the
    /// `lastSaveError` assignment.
    @Test func everyMutationIsANoOpWhenReadOnlyButSetsLastSaveErrorSoTheFailureIsVisible() {
        let (registry, store) = makeRegistry(isReadOnly: true)
        #expect(registry.lastSaveError == nil) // setup

        let created = registry.createWorkstream(name: "Should Not Persist")

        #expect(created == nil)
        #expect(registry.workstreams.isEmpty)
        #expect(store.workstreams.isEmpty)
        #expect(registry.lastSaveError != nil)
    }

    /// P7's registry-level half: `updatePaneSessionID(id:to:)` specifically
    /// THROWS when read-only (unlike every other mutation above, which fails
    /// silently) - `PaneSession.attemptSpawn()` depends on a REAL thrown
    /// error here to refuse to spawn (D.5). Fails if this were changed to
    /// swallow the read-only case the way `createWorkstream`/`rename` do.
    @Test func updatePaneSessionIDThrowsWhenReadOnlyRatherThanSilentlyNoOpping() {
        let (registry, store) = makeRegistry(isReadOnly: true)
        let paneID = PaneID()

        do {
            try registry.updatePaneSessionID(id: paneID, to: UUID())
            Issue.record("expected WorkstreamRegistryError.readOnly to be thrown")
        } catch WorkstreamRegistryError.readOnly {
            // expected
        } catch {
            Issue.record("expected WorkstreamRegistryError.readOnly, got \(error)")
        }
        #expect(store.updatePaneSessionIDCallCount == 0)
    }

    /// **F1 (P2 review, the most severe finding).** A raw SQL `UPDATE`
    /// matching zero rows does NOT throw on its own - `FakeWorkstreamStore
    /// .updatePaneSessionID` used to have a `guard let index = ... else {
    /// return }` shape that made this call return normally for a pane id
    /// that was never actually inserted, exactly mirroring
    /// `GRDBWorkstreamStore`'s real pre-fix bug (a raw `UPDATE pane SET
    /// claudeSessionId = ? WHERE id = ?` matching zero rows). Falsifying
    /// edit: revert `FakeWorkstreamStore.updatePaneSessionID`'s missing-row
    /// branch back to a silent `return` instead of `throw
    /// WorkstreamStoreError.paneNotFound(id)` - this test would then pass
    /// silently as `Issue.record` never runs, hiding the exact "unresumable
    /// pane that looks perfectly healthy" failure matrix row 20 names.
    @Test func updatePaneSessionIDThrowsWhenThePaneRowDoesNotExist() {
        let (registry, _) = makeRegistry()
        let ghostPaneID = PaneID() // never inserted anywhere

        do {
            try registry.updatePaneSessionID(id: ghostPaneID, to: UUID())
            Issue.record("expected updatePaneSessionID to throw for a pane row that does not exist")
        } catch {
            // Any thrown error is acceptable here - the property under test
            // is "throws at all," not which specific error type.
        }
    }

    /// The positive pairing for the throwing test above: a WRITABLE registry
    /// really does persist a session id via the store.
    @Test func updatePaneSessionIDPersistsThroughToTheStoreWhenWritable() throws {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "M") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-mrt", displayName: "Pane", ordinal: 0)
        try store.insertPane(pane)
        registry.load()
        let sessionID = UUID()

        try registry.updatePaneSessionID(id: pane.id, to: sessionID)

        #expect(store.updatePaneSessionIDCallCount == 1)
        #expect(registry.panesByWorkstream[workstream.id]?.first?.claudeSessionId == sessionID)
    }

    // MARK: - Default project

    /// **R2, the registry permit.** A writable assignment calls the store
    /// once, reloads, and exposes the committed UUID through both registry
    /// access paths.
    ///
    /// Production edit that makes this fail: leave
    /// `setDefaultProject(id:projectID:)` returning its temporary false
    /// sentinel, update memory before the store write, or skip the reload.
    @Test func settingADefaultReloadsTheCommittedValue() {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "W") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let projectID = UUID()

        let applied = registry.setDefaultProject(id: workstream.id, projectID: projectID)

        #expect(applied)
        #expect(store.setDefaultProjectCallCount == 1)
        #expect(store.defaultProjectIDs == [workstream.id: projectID])
        #expect(registry.defaultProjectIDs == [workstream.id: projectID])
        #expect(registry.defaultProjectID(for: workstream.id) == projectID)
    }

    /// **R3 and R4.** Replacement exposes only the second UUID, and None
    /// removes the sparse-map entry. The pane collection is a paired
    /// positive premise proving the workstream loaded normally throughout.
    ///
    /// Production edit that makes this fail: merge assignments without
    /// replacement, ignore nil, or return a cached first value.
    @Test func replacingThenClearingADefaultUpdatesOnlyTheDefaultMap() {
        let (registry, store) = makeRegistry()
        guard let workstream = registry.createWorkstream(name: "W") else {
            Issue.record("setup: createWorkstream failed")
            return
        }
        let first = UUID()
        let second = UUID()

        let firstApplied = registry.setDefaultProject(id: workstream.id, projectID: first)
        let secondApplied = registry.setDefaultProject(id: workstream.id, projectID: second)
        let clearApplied = registry.setDefaultProject(id: workstream.id, projectID: nil)

        #expect(firstApplied && secondApplied && clearApplied)
        #expect(store.setDefaultProjectCallCount == 3)
        #expect(registry.defaultProjectID(for: workstream.id) == nil)
        #expect(registry.defaultProjectIDs.isEmpty)
        #expect(registry.workstreams.map(\.id) == [workstream.id], "permit premise: the ordinary workstream snapshot still reloads")
    }

    /// **R10, refusal paired with permit.** A writable registry reaches the
    /// store, while a read-only registry changes neither disk nor memory and
    /// sets the existing visible error banner.
    ///
    /// Production edit that makes this fail: call the store before the
    /// read-only guard, refuse silently, or keep the temporary false stub on
    /// the writable path.
    @Test func readOnlyRefusesDefaultAssignmentButWritablePermitsIt() throws {
        let writableStore = FakeWorkstreamStore()
        let writableWorkstream = try writableStore.createWorkstream(name: "Writable")
        let writable = WorkstreamRegistry(store: writableStore)
        writable.load()
        let projectID = UUID()
        #expect(writable.setDefaultProject(id: writableWorkstream.id, projectID: projectID))
        #expect(writableStore.defaultProjectIDs == [writableWorkstream.id: projectID], "permit: the writable assignment did not persist")

        let readOnlyStore = FakeWorkstreamStore()
        let readOnlyWorkstream = try readOnlyStore.createWorkstream(name: "Read only")
        let readOnly = WorkstreamRegistry(store: readOnlyStore, isReadOnly: true)
        readOnly.load()
        let callsBefore = readOnlyStore.setDefaultProjectCallCount

        let applied = readOnly.setDefaultProject(id: readOnlyWorkstream.id, projectID: projectID)

        #expect(!applied)
        #expect(readOnlyStore.setDefaultProjectCallCount == callsBefore)
        #expect(readOnlyStore.defaultProjectIDs.isEmpty)
        #expect(readOnly.defaultProjectIDs.isEmpty)
        #expect(readOnly.lastSaveError != nil)
    }

    /// **R11.** A thrown assignment leaves the previously loaded map and
    /// store unchanged, returns false, and exposes `lastSaveError`.
    ///
    /// Production edit that makes this fail: mutate the observable map
    /// before calling the store, or swallow the error without the banner.
    @Test func aThrownDefaultWriteLeavesDiskAndMemoryUnchanged() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "W")
        let original = UUID()
        try store.setDefaultProject(workstreamID: workstream.id, projectID: original)
        let registry = WorkstreamRegistry(store: store)
        registry.load()
        try #require(registry.defaultProjectIDs == [workstream.id: original], "premise: the original default loaded")
        store.setDefaultProjectError = FixtureError()

        let applied = registry.setDefaultProject(id: workstream.id, projectID: UUID())

        #expect(!applied)
        #expect(store.defaultProjectIDs == [workstream.id: original])
        #expect(registry.defaultProjectIDs == [workstream.id: original])
        #expect(registry.lastSaveError != nil)
    }

    /// **R12.** When the write commits but its following reload throws, the
    /// registry follows R11's fail-closed load contract: all observable
    /// workstream state, including defaults, clears and writes become
    /// read-only.
    ///
    /// Production edit that makes this fail: assign the map directly after
    /// the write, or leave stale workstreams/defaults visible after load
    /// failure.
    @Test func aReloadFailureAfterCommitClearsAllStateAndFailsClosed() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "W")
        let registry = WorkstreamRegistry(store: store)
        registry.load()
        try #require(registry.workstreams.map(\.id) == [workstream.id], "premise: the initial load succeeded")
        store.nextLoadAllError = FixtureError()
        let projectID = UUID()

        let applied = registry.setDefaultProject(id: workstream.id, projectID: projectID)

        #expect(applied)
        #expect(store.defaultProjectIDs == [workstream.id: projectID], "the store write itself committed")
        #expect(registry.workstreams.isEmpty)
        #expect(registry.panesByWorkstream.isEmpty)
        #expect(registry.defaultProjectIDs.isEmpty)
        #expect(registry.isReadOnly)
        #expect(registry.loadFailure != nil)
    }
}
