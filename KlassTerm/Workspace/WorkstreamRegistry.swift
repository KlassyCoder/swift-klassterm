import Foundation
import Observation
import os

/// The in-memory workstream/pane list plus every mutation P2's recovery matrix
/// names for it - mirrors `ProjectRegistry`'s shape closely (same
/// `@MainActor @Observable`, same `loadFailure`/`lastSaveError`/`isReadOnly`
/// vocabulary), but every mutation goes through `WorkstreamStore`'s row-wise
/// GRDB operations rather than a whole-snapshot JSON rewrite.
///
/// **After every ordinary store mutation, this reloads the full snapshot via
/// `store.loadAll()` rather than hand-computing the new in-memory state.**
/// Pane inserts and workstream reorders receive that authoritative snapshot
/// from their write transactions, which roll back if snapshot construction
/// fails. Dense ordinals remain computed only by the store.
@MainActor
@Observable
final class WorkstreamRegistry {
    private(set) var workstreams: [WorkstreamRecord] = []
    private(set) var panesByWorkstream: [WorkstreamID: [PaneRecord]] = [:]
    private(set) var defaultProjectIDs: [WorkstreamID: UUID] = [:]

    /// The persisted `appState.selectedPaneId` - read by `PaneWorkspace
    /// .bootstrap()` to restore `PaneWorkspace.selectedPaneID` on launch.
    private(set) var selectedPaneID: PaneID?

    private(set) var loadFailure: String?
    private(set) var lastSaveError: String?

    /// Seeded from `KlassTermDatabase.isReadOnly` at construction
    /// (`PaneWorkspace.init`) - a database superseded by a newer schema, or
    /// degraded to an in-memory fallback, must refuse every write from the
    /// moment this registry exists, not just after its first `load()` call
    /// happens to notice a problem. Can only ever become MORE restrictive
    /// afterward (`load()`'s own fail-closed catch, CLAUDE.md's R11) -
    /// nothing in this type ever flips it back to `false`.
    private(set) var isReadOnly: Bool

    private let store: any WorkstreamStore

    init(store: any WorkstreamStore, isReadOnly: Bool = false) {
        self.store = store
        self.isReadOnly = isReadOnly
    }

    // MARK: - Load

    /// Idempotent to call more than once. Every failure path leaves
    /// `workstreams`/`panesByWorkstream` in a well-defined, non-crashing empty
    /// state and fails closed (`isReadOnly = true`) - CLAUDE.md's R11,
    /// mirroring `ProjectRegistry.load()`'s existing contract exactly.
    func load() {
        do {
            let snapshot = try store.loadAll()
            apply(snapshot)
            loadFailure = nil
        } catch {
            failClosed(after: error)
        }
    }

    private func apply(_ snapshot: WorkstreamStoreSnapshot) {
        workstreams = snapshot.workstreams
        panesByWorkstream = Dictionary(grouping: snapshot.panes, by: { $0.workstreamId })
        selectedPaneID = snapshot.selectedPaneID
        defaultProjectIDs = snapshot.defaultProjectIDs
    }

    // MARK: - Mutations

    func defaultProjectID(for workstreamID: WorkstreamID) -> UUID? {
        defaultProjectIDs[workstreamID]
    }

    @discardableResult
    func setDefaultProject(id: WorkstreamID, projectID: UUID?) -> Bool {
        guard !isReadOnly else {
            lastSaveError = "could not set default project: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: setDefaultProject refused, database is read-only")
            return false
        }
        do {
            try store.setDefaultProject(workstreamID: id, projectID: projectID)
            // The map changes only through this reload. If it fails after a
            // committed write, load() clears every observable snapshot and
            // tightens the registry to read-only under R11.
            load()
            return true
        } catch {
            lastSaveError = "could not set default project: \(error)"
            Log.store.error("WorkstreamRegistry: setDefaultProject failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// `nil` (rather than a phantom, never-persisted record) when
    /// `isReadOnly` or the write itself throws - a caller must not treat a
    /// returned `WorkstreamRecord` as "this workstream now exists" unless it is
    /// genuinely persisted. This is a deliberate, documented change from a
    /// non-optional return: fabricating an in-memory-only record here would
    /// let a workstream appear in the rail for exactly one render before
    /// vanishing on the next reload, which is worse than a visibly-failed
    /// action.
    @discardableResult
    func createWorkstream(name: String) -> WorkstreamRecord? {
        guard !isReadOnly else {
            // F9 (P2 review): every read-only guard in this class used to
            // return silently with no `lastSaveError` and no log - "New
            // Workstream" on a degraded database did nothing visible at
            // all, and both production callers
            // (`ConsoleRootView`/`WorkstreamRailView`) discard this method's
            // return value, so a `nil` alone reached no UI either.
            lastSaveError = "could not create workstream: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: createWorkstream refused, database is read-only")
            return nil
        }
        do {
            let record = try store.createWorkstream(name: name)
            load()
            return record
        } catch {
            lastSaveError = "could not create workstream: \(error)"
            Log.store.error("WorkstreamRegistry: createWorkstream failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// A rename is a label change only (matrix row 1) - no pane is re-keyed,
    /// no process is touched, no row other than `workstream.name` is written.
    /// Does nothing if `id` no longer exists.
    func rename(id: WorkstreamID, to name: String) {
        guard !isReadOnly else {
            lastSaveError = "could not rename workstream: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: rename refused, database is read-only")
            return
        }
        do {
            try store.rename(workstreamID: id, to: name)
            load()
        } catch {
            lastSaveError = "could not rename workstream: \(error)"
            Log.store.error("WorkstreamRegistry: rename failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// **Row-only.** Deleting the PANES a workstream holds - signalling their
    /// live processes via `PaneWorkspace.closePane(id:)` first - is
    /// `PaneWorkspace.deleteWorkstream(id:)`'s job, not this method's (matrix
    /// row 2: "every pane in it goes through the normal `closePane(id:)`
    /// ... FIRST, then the workstream row is deleted"). Calling this directly
    /// while the workstream still has live panes would delete their rows out
    /// from under their still-running `PaneSession`s with no signal ever
    /// sent - `ON DELETE CASCADE` removes the pane ROWS regardless, but a
    /// live child process does not know its row is gone.
    func deleteWorkstream(id: WorkstreamID) {
        guard !isReadOnly else {
            lastSaveError = "could not delete workstream: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: deleteWorkstream refused, database is read-only")
            return
        }
        do {
            try store.deleteWorkstream(id: id)
            load()
        } catch {
            lastSaveError = "could not delete workstream: \(error)"
            Log.store.error("WorkstreamRegistry: deleteWorkstream failed: \(String(describing: error), privacy: .public)")
        }
    }

    func setCollapsed(id: WorkstreamID, _ isCollapsed: Bool) {
        guard !isReadOnly else {
            lastSaveError = "could not update workstream: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: setCollapsed refused, database is read-only")
            return
        }
        do {
            try store.setCollapsed(workstreamID: id, isCollapsed)
            load()
        } catch {
            lastSaveError = "could not update workstream: \(error)"
            Log.store.error("WorkstreamRegistry: setCollapsed failed: \(String(describing: error), privacy: .public)")
        }
    }

    @discardableResult
    func insertPane(_ pane: PaneRecord, mcpSelection: PaneMCPSelection = .inherited) -> Bool {
        guard !isReadOnly else {
            lastSaveError = "could not save pane: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: insertPane refused, database is read-only")
            return false
        }
        do {
            let snapshot = try store.insertPane(pane, mcpSelection: mcpSelection)
            apply(snapshot)
            loadFailure = nil
            return true
        } catch WorkstreamStoreInsertError.snapshot(let error) {
            lastSaveError = "could not save pane: \(error)"
            failClosed(after: error)
            return false
        } catch {
            lastSaveError = "could not save pane: \(error)"
            Log.store.error("WorkstreamRegistry: insertPane failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func readMCPSelection(paneID: PaneID) throws -> PaneMCPSelection {
        try store.readMCPSelection(paneID: paneID)
    }

    func replaceMCPSelection(paneID: PaneID, expected: PaneMCPSelection, selection: PaneMCPSelection) throws {
        guard !isReadOnly else { throw WorkstreamRegistryError.readOnly }
        try store.replaceMCPSelection(paneID: paneID, expected: expected, selection: selection)
    }

    func readMCPSelectionImpact(serverID: UUID?) throws -> (customized: Set<PaneID>, assigned: Set<PaneID>) {
        try store.readMCPSelectionImpact(serverID: serverID)
    }

    private func failClosed(after error: Error) {
        workstreams = []
        panesByWorkstream = [:]
        defaultProjectIDs = [:]
        selectedPaneID = nil
        isReadOnly = true
        loadFailure = "Could not read workstreams: \(error)"
        Log.store.error("WorkstreamRegistry: load failed: \(String(describing: error), privacy: .public)")
    }

    /// Persists a chat base pane and its required child record as one store
    /// transaction. The authoritative snapshot is read before commit, so a
    /// failed read rolls back both rows and leaves no invisible pane.
    @discardableResult
    func insertAPIChatPane(pane: PaneRecord, chat: APIChatPaneRecord) -> Bool {
        guard !isReadOnly else {
            lastSaveError = "could not save API chat pane: the workstream database is read-only"
            return false
        }
        do {
            let snapshot = try store.insertAPIChatPane(pane: pane, chat: chat)
            apply(snapshot)
            loadFailure = nil
            return true
        } catch WorkstreamStoreInsertError.snapshot(let error) {
            lastSaveError = "could not save API chat pane: \(error)"
            failClosed(after: error)
            return false
        } catch {
            lastSaveError = "could not save API chat pane: \(error)"
            Log.store.error("WorkstreamRegistry: insertAPIChatPane failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func removePane(id: PaneID) {
        guard !isReadOnly else {
            lastSaveError = "could not delete pane: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: removePane refused, database is read-only")
            return
        }
        do {
            try store.removePane(id: id)
            load()
        } catch {
            lastSaveError = "could not delete pane: \(error)"
            Log.store.error("WorkstreamRegistry: removePane failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Matrix row 4: `pane.workstream_id` update, one transaction
    /// (`GRDBWorkstreamStore.movePane`) - see that method's own doc comment
    /// for exactly what it renumbers (only the SOURCE workstream explicitly;
    /// the destination stays dense because the moved pane is appended at its
    /// current count, not because it is re-renumbered). Never touches the
    /// live `PaneSession`/`PaneID`/`terminalView`/child process - Rule 1's
    /// payoff is that this is a pure row move.
    func movePane(id: PaneID, toWorkstream workstreamID: WorkstreamID) {
        guard !isReadOnly else {
            lastSaveError = "could not move pane: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: movePane refused, database is read-only")
            return
        }
        do {
            try store.movePane(id: id, toWorkstream: workstreamID)
            load()
        } catch {
            lastSaveError = "could not move pane: \(error)"
            Log.store.error("WorkstreamRegistry: movePane failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Sidebar Polish (2026-10-14): persists a drag-to-reorder within one
    /// workstream (`GRDBWorkstreamStore.reorderPanes`, one transaction).
    /// Row-only, like `movePane` above: no live session is touched. Returns
    /// whether the new order was written; a refusal or a store failure
    /// surfaces through `lastSaveError` like every other mutation here.
    @discardableResult
    func reorderPanes(inWorkstream workstreamID: WorkstreamID, orderedIDs: [PaneID]) -> Bool {
        guard !isReadOnly else {
            lastSaveError = "could not reorder panes: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: reorderPanes refused, database is read-only")
            return false
        }
        do {
            try store.reorderPanes(inWorkstream: workstreamID, orderedIDs: orderedIDs)
            load()
            return true
        } catch {
            lastSaveError = "could not reorder panes: \(error)"
            Log.store.error("WorkstreamRegistry: reorderPanes failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    @discardableResult
    func reorderWorkstreams(expectedIDs: [WorkstreamID], orderedIDs: [WorkstreamID]) -> Bool {
        guard !isReadOnly else {
            lastSaveError = "could not reorder workstreams: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: reorderWorkstreams refused, database is read-only")
            return false
        }
        do {
            let snapshot = try store.reorderWorkstreams(expectedIDs: expectedIDs, orderedIDs: orderedIDs)
            apply(snapshot)
            return true
        } catch {
            lastSaveError = "could not reorder workstreams: \(error)"
            Log.store.error("WorkstreamRegistry: reorderWorkstreams failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// **`throws`, unlike every other mutation above.** D.5's ordering rule:
    /// `PaneSession.attemptSpawn()` must NOT spawn a child whose minted
    /// session id it could not persist (matrix row 20 - "a child whose id we
    /// could not record is an unresumable pane that looks healthy"), so the
    /// caller needs a real thrown error to react to, not a swallowed one
    /// surfaced only as a banner.
    func updatePaneSessionID(id: PaneID, to sessionID: UUID?) throws {
        guard !isReadOnly else {
            throw WorkstreamRegistryError.readOnly
        }
        try store.updatePaneSessionID(id: id, to: sessionID)
        load()
    }

    /// Pane Actions slice 5: persists a pane's last known session name.
    /// `throws`, matching `updatePaneSessionID` above (a caller may want to
    /// know a persist failed), even though no current caller treats a
    /// failure as fatal to anything but the persisted copy - `PaneSession`'s
    /// in-memory `sessionTitle` is the one the header/rail render either way.
    func updatePaneSessionTitle(id: PaneID, to title: String?) throws {
        guard !isReadOnly else {
            throw WorkstreamRegistryError.readOnly
        }
        try store.updatePaneSessionTitle(id: id, to: title)
        load()
    }

    /// Slice D (rows P6, P11, P12): renames several panes' `displayName`
    /// in one store transaction, then reloads. Throws
    /// `WorkstreamRegistryError.readOnly` when read-only. Row P11/SP-12: a
    /// store-write failure is folded into `lastSaveError` (so it reaches
    /// `PaneWorkspace.registryBanners`) before being rethrown, matching
    /// every other mutation in this class - `renameProject`'s caller relies
    /// on this to surface the banner itself, since it does not set
    /// `lastSaveError` on its own catch path.
    func renamePanes(_ names: [PaneID: String]) throws {
        guard !isReadOnly else {
            lastSaveError = "could not rename panes: the workstream database is read-only"
            Log.store.error("WorkstreamRegistry: renamePanes refused, database is read-only")
            throw WorkstreamRegistryError.readOnly
        }
        do {
            try store.renamePanes(names)
            load()
        } catch {
            lastSaveError = "could not rename panes: \(error)"
            Log.store.error("WorkstreamRegistry: renamePanes failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Non-throwing: a failed selection persist is cosmetic (selection just
    /// does not survive a relaunch) and folds into `lastSaveError` like every
    /// other mutation here except `updatePaneSessionID`.
    func setSelectedPane(id: PaneID?) {
        selectedPaneID = id
        guard !isReadOnly else { return }
        do {
            try store.setSelectedPane(id: id)
        } catch {
            lastSaveError = "could not save selection: \(error)"
            Log.store.error("WorkstreamRegistry: setSelectedPane failed: \(String(describing: error), privacy: .public)")
        }
    }
}

/// Thrown by `updatePaneSessionID(id:to:)` when this registry is read-only -
/// the ONE mutation whose caller (`PaneSession.attemptSpawn()`) needs a real
/// thrown error rather than a swallowed-and-banner-only failure (D.5).
enum WorkstreamRegistryError: Error, Equatable {
    case readOnly
}
