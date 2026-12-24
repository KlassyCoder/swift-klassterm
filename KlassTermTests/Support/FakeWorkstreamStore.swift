import Foundation
@testable import KlassTerm

/// An in-memory `WorkstreamStore` with scriptable per-method failures - the
/// workstream-store analogue of `StubProjectRegistryStore`. `WorkstreamStore`'s
/// protocol surface is GRDB-free (only `WorkstreamRecord`/`PaneRecord`/
/// `PaneID`/`WorkstreamID`/`WorkstreamStoreSnapshot`, none of which name a GRDB
/// type), which is what lets this conform without `KlassTermTests` ever
/// importing GRDB - the same mechanical constraint CLAUDE.md already
/// enforces for `import SwiftTerm`.
///
/// Reproduces `GRDBWorkstreamStore`'s DENSE renumbering contract (design note
/// D2) by hand, in-memory, so a test driving `WorkstreamRegistry`/`PaneWorkspace`
/// through this double sees the same "ordinals are always a dense, total
/// order recomputed from scratch" behaviour the real GRDB-backed store
/// provides - `GRDBWorkstreamStore` itself (and so the real dense-renumbering
/// SQL) is exercised separately, against a real `KlassTermDatabase`, by
/// `KlassTermDatabaseTests` (F10, P2 review: this comment used to also name
/// `GRDBProjectRegistryStoreTests`, a suite that does not exist - the real
/// `GRDBProjectRegistryStore`'s own coverage lives in `KlassTermSchemaTests`).
///
/// `@MainActor`, matching `WorkstreamStore`'s own protocol isolation - like
/// `FakeChildProcessPort`, `KlassTermTests` does not carry the app target's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default, so this must be
/// explicit.
@MainActor
final class FakeWorkstreamStore: WorkstreamStore {
    private(set) var workstreams: [WorkstreamRecord] = []
    private(set) var panes: [PaneRecord] = []
    var selectedPaneID: PaneID?
    private(set) var defaultProjectIDs: [WorkstreamID: UUID] = [:]

    /// When set, the matching method throws this instead of mutating -
    /// scripted per-method rather than one shared flag, so a test can make
    /// exactly ONE call fail (e.g. P7's "the session-id persist throws")
    /// without also breaking every other mutation the same test needs to
    /// succeed.
    var createWorkstreamError: Error?
    var renameError: Error?
    var deleteWorkstreamError: Error?
    var setCollapsedError: Error?
    var setDefaultProjectError: Error?
    var nextLoadAllError: Error?
    var insertPaneError: Error?
    var insertAPIChatPaneError: Error?
    var removePaneError: Error?
    var movePaneError: Error?
    var reorderPanesError: Error?
    var updatePaneSessionIDError: Error?
    var setSelectedPaneError: Error?
    /// Pane Actions slice 5: scripted failure for `updatePaneSessionTitle`.
    var updatePaneSessionTitleError: Error?
    /// Workstream Close and Project Manager slice D (row P11): scripted
    /// failure for `renamePanes`. A scripted failure renames nothing, the
    /// fake's analogue of the real store's single rolled-back transaction.
    var renamePanesError: Error?
    var reorderWorkstreamsError: Error?

    private(set) var loadAllCallCount = 0
    private(set) var updatePaneSessionIDCallCount = 0
    private(set) var deleteWorkstreamCallCount = 0
    private(set) var reorderWorkstreamsCallCount = 0
    private(set) var setDefaultProjectCallCount = 0
    private(set) var apiChatPanes: [PaneID: APIChatPaneRecord] = [:]
    private var explicitMCPSelections: [PaneID: Set<UUID>] = [:]

    /// Pane Actions slice 5: every SUCCESSFUL `updatePaneSessionID` write,
    /// in order, so a test can assert exactly which ids were adopted.
    private(set) var sessionIDWrites: [UUID?] = []
    /// Hermes Agent Support (batch 4, rows D8 and SP-H2w): every SUCCESSFUL
    /// `updatePaneSessionID` write with the pane it targeted and the value
    /// that pane's row held immediately before it, so a test can observe
    /// the row at the instant a spawn persists its handle (the pre-spawn
    /// point), even when the spawn itself ran synchronously inside
    /// `openPane`.
    private(set) var sessionIDWriteLog: [(paneID: PaneID, prior: UUID?, written: UUID?)] = []
    /// Pane Actions slice 5: every SUCCESSFUL `updatePaneSessionTitle`
    /// write, in order, as `(pane, title)`.
    private(set) var sessionTitleWrites: [(paneID: PaneID, title: String?)] = []
    /// Slice D (row P6): every `renamePanes` call's argument, in order,
    /// including a call that then throws, so a test can assert both how
    /// many transactions were asked for and exactly which names each
    /// carried.
    private(set) var renamePanesCalls: [[PaneID: String]] = []

    func loadAll() throws -> WorkstreamStoreSnapshot {
        loadAllCallCount += 1
        if let nextLoadAllError {
            self.nextLoadAllError = nil
            throw nextLoadAllError
        }
        return WorkstreamStoreSnapshot(
            workstreams: sortedWorkstreams(),
            panes: sortedPanes(),
            selectedPaneID: selectedPaneID,
            defaultProjectIDs: defaultProjectIDs
        )
    }

    @discardableResult
    func createWorkstream(name: String) throws -> WorkstreamRecord {
        if let createWorkstreamError { throw createWorkstreamError }
        let record = WorkstreamRecord(name: name, ordinal: workstreams.count)
        workstreams.append(record)
        return record
    }

    func rename(workstreamID: WorkstreamID, to name: String) throws {
        if let renameError { throw renameError }
        guard let index = workstreams.firstIndex(where: { $0.id == workstreamID }) else { return }
        workstreams[index].name = name
    }

    /// Mirrors `GRDBWorkstreamStore.deleteWorkstream(id:)` exactly: deletes the
    /// workstream row AND cascades its pane rows away (`ON DELETE CASCADE`'s
    /// in-memory equivalent), then densely renumbers the surviving workstreams.
    func deleteWorkstream(id: WorkstreamID) throws {
        deleteWorkstreamCallCount += 1
        if let deleteWorkstreamError { throw deleteWorkstreamError }
        workstreams.removeAll { $0.id == id }
        for pane in panes where pane.workstreamId == id {
            explicitMCPSelections.removeValue(forKey: pane.id)
        }
        panes.removeAll { $0.workstreamId == id }
        defaultProjectIDs[id] = nil
        renumberWorkstreams()
    }

    func reorderWorkstreams(expectedIDs: [WorkstreamID], orderedIDs: [WorkstreamID]) throws -> WorkstreamStoreSnapshot {
        reorderWorkstreamsCallCount += 1
        if let reorderWorkstreamsError { throw reorderWorkstreamsError }
        guard sortedWorkstreams().map(\.id) == expectedIDs else {
            throw WorkstreamStoreError.workstreamOrderChanged
        }
        guard orderedIDs.count == expectedIDs.count, Set(orderedIDs) == Set(expectedIDs) else {
            throw WorkstreamStoreError.invalidWorkstreamOrder
        }

        let before = workstreams
        let positions = Dictionary(uniqueKeysWithValues: workstreams.enumerated().map { ($0.element.id, $0.offset) })
        for (ordinal, id) in orderedIDs.enumerated() {
            guard let position = positions[id] else { continue }
            workstreams[position].ordinal = ordinal
        }
        do {
            return try loadAll()
        } catch {
            workstreams = before
            throw error
        }
    }

    func setCollapsed(workstreamID: WorkstreamID, _ isCollapsed: Bool) throws {
        if let setCollapsedError { throw setCollapsedError }
        guard let index = workstreams.firstIndex(where: { $0.id == workstreamID }) else { return }
        workstreams[index].isCollapsed = isCollapsed
    }

    func setDefaultProject(workstreamID: WorkstreamID, projectID: UUID?) throws {
        setDefaultProjectCallCount += 1
        if let setDefaultProjectError { throw setDefaultProjectError }
        guard workstreams.contains(where: { $0.id == workstreamID }) else {
            throw WorkstreamStoreError.workstreamNotFound(workstreamID)
        }
        defaultProjectIDs[workstreamID] = projectID
    }

    func insertPane(_ pane: PaneRecord, mcpSelection: PaneMCPSelection) throws -> WorkstreamStoreSnapshot {
        if let insertPaneError { throw insertPaneError }
        let panesBefore = panes
        let selectionsBefore = explicitMCPSelections
        try setMCPSelection(mcpSelection, for: pane)
        var pane = pane
        pane.ordinal = panes.filter { $0.workstreamId == pane.workstreamId }.count
        panes.append(pane)
        do {
            return try loadAll()
        } catch {
            panes = panesBefore
            explicitMCPSelections = selectionsBefore
            throw WorkstreamStoreInsertError.snapshot(error)
        }
    }

    func readMCPSelection(paneID: PaneID) throws -> PaneMCPSelection {
        explicitMCPSelections[paneID].map(PaneMCPSelection.explicit) ?? .inherited
    }

    func replaceMCPSelection(paneID: PaneID, expected: PaneMCPSelection, selection: PaneMCPSelection) throws {
        guard let pane = panes.first(where: { $0.id == paneID }),
              pane.kind == .terminal, pane.cli.supportsPerSpawnChannels else {
            throw PaneMCPSelectionStoreError.unsupportedPane
        }
        guard try readMCPSelection(paneID: paneID) == expected else { throw PaneMCPSelectionStoreError.stale }
        try setMCPSelection(selection, for: pane)
    }

    func readMCPSelectionImpact(serverID: UUID?) throws -> (customized: Set<PaneID>, assigned: Set<PaneID>) {
        let assigned = serverID.map { id in Set(explicitMCPSelections.compactMap { $0.value.contains(id) ? $0.key : nil }) } ?? []
        return (Set(explicitMCPSelections.keys), assigned)
    }

    private func setMCPSelection(_ selection: PaneMCPSelection, for pane: PaneRecord) throws {
        switch selection {
        case .inherited:
            explicitMCPSelections.removeValue(forKey: pane.id)
        case .explicit(let ids):
            guard pane.kind == .terminal, pane.cli.supportsPerSpawnChannels else { throw PaneMCPSelectionStoreError.unsupportedPane }
            guard ids.count <= 64 else { throw PaneMCPSelectionStoreError.selectionTooLarge }
            // The independent in-memory catalog does not share SQL foreign keys.
            explicitMCPSelections[pane.id] = ids
        }
    }

    func insertAPIChatPane(pane: PaneRecord, chat: APIChatPaneRecord) throws -> WorkstreamStoreSnapshot {
        if let insertAPIChatPaneError { throw insertAPIChatPaneError }
        let panesBefore = panes
        let chatBefore = apiChatPanes
        var pane = pane
        pane.ordinal = panes.filter { $0.workstreamId == pane.workstreamId }.count
        panes.append(pane)
        apiChatPanes[pane.id] = chat
        do {
            return try loadAll()
        } catch {
            panes = panesBefore
            apiChatPanes = chatBefore
            throw WorkstreamStoreInsertError.snapshot(error)
        }
    }

    func removePane(id: PaneID) throws {
        if let removePaneError { throw removePaneError }
        guard let pane = panes.first(where: { $0.id == id }) else { return }
        panes.removeAll { $0.id == id }
        explicitMCPSelections.removeValue(forKey: id)
        renumberPanes(workstreamID: pane.workstreamId)
    }

    /// Mirrors `GRDBWorkstreamStore.movePane(id:toWorkstream:)`: appends the
    /// moved pane at the end of the destination workstream and densely
    /// renumbers the SOURCE workstream's remaining panes. A no-op if
    /// `workstreamID` already equals the pane's current workstream.
    func movePane(id: PaneID, toWorkstream workstreamID: WorkstreamID) throws {
        if let movePaneError { throw movePaneError }
        guard let index = panes.firstIndex(where: { $0.id == id }) else { return }
        let oldWorkstreamID = panes[index].workstreamId
        guard oldWorkstreamID != workstreamID else { return }
        let destinationCount = panes.filter { $0.workstreamId == workstreamID }.count
        panes[index].workstreamId = workstreamID
        panes[index].ordinal = destinationCount
        renumberPanes(workstreamID: oldWorkstreamID)
    }

    /// Mirrors `GRDBWorkstreamStore.reorderPanes`: a non-permutation throws
    /// and changes nothing.
    func reorderPanes(inWorkstream workstreamID: WorkstreamID, orderedIDs: [PaneID]) throws {
        if let reorderPanesError { throw reorderPanesError }
        let current = panes.filter { $0.workstreamId == workstreamID }.map(\.id)
        guard orderedIDs.count == current.count, Set(orderedIDs) == Set(current) else {
            throw WorkstreamStoreError.reorderDoesNotMatchWorkstream(workstreamID)
        }
        for (index, id) in orderedIDs.enumerated() {
            guard let i = panes.firstIndex(where: { $0.id == id }) else { continue }
            panes[i].ordinal = index
        }
    }

    /// F1 (P2 review): mirrors `GRDBWorkstreamStore.updatePaneSessionID`'s
    /// real behaviour exactly - a call against an `id` that names no pane
    /// row THROWS, rather than silently returning as if it had succeeded.
    /// Before this fix, this method's `guard let index = ... else { return
    /// }` shape meant no test could ever catch a caller relying on "this
    /// call succeeded" against a row that was never actually written -
    /// `WorkstreamRegistryTests
    /// .updatePaneSessionIDThrowsWhenThePaneRowDoesNotExist` is the test
    /// this now makes possible.
    func updatePaneSessionID(id: PaneID, to sessionID: UUID?) throws {
        updatePaneSessionIDCallCount += 1
        if let updatePaneSessionIDError { throw updatePaneSessionIDError }
        guard let index = panes.firstIndex(where: { $0.id == id }) else {
            throw WorkstreamStoreError.paneNotFound(id)
        }
        let prior = panes[index].claudeSessionId
        panes[index].claudeSessionId = sessionID
        sessionIDWrites.append(sessionID)
        sessionIDWriteLog.append((paneID: id, prior: prior, written: sessionID))
    }

    /// Pane Actions slice 5: mirrors `updatePaneSessionID`'s shape - a call
    /// against an `id` that names no pane row throws rather than silently
    /// succeeding.
    func updatePaneSessionTitle(id: PaneID, to title: String?) throws {
        if let updatePaneSessionTitleError { throw updatePaneSessionTitleError }
        guard let index = panes.firstIndex(where: { $0.id == id }) else {
            throw WorkstreamStoreError.paneNotFound(id)
        }
        panes[index].sessionTitle = title
        sessionTitleWrites.append((paneID: id, title: title))
    }

    /// Slice D: all-or-nothing, like `GRDBWorkstreamStore.renamePanes`'
    /// one transaction: a scripted failure renames nothing. An id naming
    /// no row is skipped; section 5.4 does not specify that case, so the
    /// fake does not invent a contract for it.
    func renamePanes(_ names: [PaneID: String]) throws {
        renamePanesCalls.append(names)
        if let renamePanesError { throw renamePanesError }
        for (id, name) in names {
            guard let index = panes.firstIndex(where: { $0.id == id }) else { continue }
            panes[index].displayName = name
        }
    }

    func setSelectedPane(id: PaneID?) throws {
        if let setSelectedPaneError { throw setSelectedPaneError }
        selectedPaneID = id
    }

    // MARK: - Dense renumbering (mirrors GRDBWorkstreamStore's (ordinal, id) order)

    private func renumberWorkstreams() {
        for (index, workstream) in sortedWorkstreams().enumerated() {
            guard let i = workstreams.firstIndex(where: { $0.id == workstream.id }) else { continue }
            workstreams[i].ordinal = index
        }
    }

    private func renumberPanes(workstreamID: WorkstreamID) {
        let scoped = panes.filter { $0.workstreamId == workstreamID }
            .sorted { $0.ordinal == $1.ordinal ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : $0.ordinal < $1.ordinal }
        for (index, pane) in scoped.enumerated() {
            guard let i = panes.firstIndex(where: { $0.id == pane.id }) else { continue }
            panes[i].ordinal = index
        }
    }

    private func sortedWorkstreams() -> [WorkstreamRecord] {
        workstreams.sorted { $0.ordinal == $1.ordinal ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : $0.ordinal < $1.ordinal }
    }

    private func sortedPanes() -> [PaneRecord] {
        panes.sorted { $0.ordinal == $1.ordinal ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : $0.ordinal < $1.ordinal }
    }
}
