import Foundation
import GRDB

/// One `loadAll()` result: every workstream and pane row, already ordered by
/// `(ordinal, id)` (D2: "Load sorts by `(ordinal, id)` so even a corrupted
/// ordinal set produces a deterministic order"), plus the persisted
/// selection. `Equatable`/`Sendable`, GRDB-free at the type level (only
/// `WorkstreamRecord`/`PaneRecord`/`PaneID`, none of which name a GRDB type in
/// their own public surface) - `KlassTermTests` may reference this type
/// freely without importing GRDB.
struct WorkstreamStoreSnapshot: Equatable, Sendable {
    var workstreams: [WorkstreamRecord]
    var panes: [PaneRecord]
    var selectedPaneID: PaneID?
    var defaultProjectIDs: [WorkstreamID: UUID] = [:]
}

nonisolated enum PaneMCPSelection: Equatable, Sendable {
    case inherited
    case explicit(Set<UUID>)
}

nonisolated enum PaneMCPSelectionStoreError: Error, Equatable {
    case stale
    case unsupportedPane
    case invalidSelection
    case selectionTooLarge
}

/// The persistence seam `WorkstreamRegistry` talks to - never GRDB directly.
/// Mirrors `ProjectRegistryStore`'s role for workstreams/panes. Every method
/// signature is GRDB-free (only app-defined types and `Foundation` values),
/// which is what lets a test's `FakeWorkstreamStore` conform without
/// `KlassTermTests` ever importing GRDB - the same mechanical constraint
/// CLAUDE.md already enforces for `import SwiftTerm`.
///
/// **Every mutating method is exactly one `DatabaseQueue.write` transaction**
/// (`GRDBWorkstreamStore`'s implementation) - dense ordinal renumbering
/// (design note D2) happens INSIDE that same transaction, never as a
/// separate follow-up call, so a crash or a concurrent reader can never
/// observe a workstream/pane list with a duplicate or gapped ordinal.
@MainActor
protocol WorkstreamStore {
    func loadAll() throws -> WorkstreamStoreSnapshot

    /// Ordinal is `workstreams.count` at insert time - appending never creates
    /// a gap, so no renumbering is needed for create (unlike delete/move).
    @discardableResult
    func createWorkstream(name: String) throws -> WorkstreamRecord
    func rename(workstreamID: WorkstreamID, to name: String) throws
    /// Deletes the workstream row (which cascades its panes away via
    /// `ON DELETE CASCADE`) and densely renumbers the SURVIVING workstreams, in
    /// one transaction (matrix row 2).
    func deleteWorkstream(id: WorkstreamID) throws
    /// Applies a complete permutation only if the current order matches
    /// `expectedIDs`. The returned snapshot is built in the same transaction.
    func reorderWorkstreams(expectedIDs: [WorkstreamID], orderedIDs: [WorkstreamID]) throws -> WorkstreamStoreSnapshot
    func setCollapsed(workstreamID: WorkstreamID, _ isCollapsed: Bool) throws
    func setDefaultProject(workstreamID: WorkstreamID, projectID: UUID?) throws

    /// `pane.ordinal` is recomputed internally (current pane count for
    /// `pane.workstreamId`) and OVERWRITES whatever `pane.ordinal` the caller
    /// passed in. The returned authoritative snapshot contains the committed
    /// ordinal and is constructed before the transaction can commit.
    func insertPane(_ pane: PaneRecord, mcpSelection: PaneMCPSelection) throws -> WorkstreamStoreSnapshot
    func readMCPSelection(paneID: PaneID) throws -> PaneMCPSelection
    func replaceMCPSelection(paneID: PaneID, expected: PaneMCPSelection, selection: PaneMCPSelection) throws
    func readMCPSelectionImpact(serverID: UUID?) throws -> (customized: Set<PaneID>, assigned: Set<PaneID>)
    /// The child row and authoritative snapshot join the same transaction.
    func insertAPIChatPane(pane: PaneRecord, chat: APIChatPaneRecord) throws -> WorkstreamStoreSnapshot
    /// Deletes the pane row and densely renumbers the SURVIVING panes in the
    /// SAME workstream, in one transaction.
    func removePane(id: PaneID) throws
    /// Matrix row 4: updates `pane.workstreamId`, in one transaction. F10 (P2
    /// review): this does NOT re-renumber the destination workstream's
    /// existing panes - `GRDBWorkstreamStore.movePane` appends the moved
    /// pane at the END of the destination (`ordinal = ` the destination's
    /// current pane COUNT) and RELIES on the destination's existing ordinals
    /// already being dense (`0..<count`, with no gaps) per this store's own
    /// invariant, which is true of every workstream at every point because
    /// every OTHER mutation here maintains it - so appending at `count`
    /// keeps the destination dense without a rewrite. Only the SOURCE
    /// workstream's remaining panes are explicitly densely renumbered (their
    /// ordinals close the gap the move left behind). A no-op if
    /// `workstreamID` already equals the pane's current workstream.
    func movePane(id: PaneID, toWorkstream workstreamID: WorkstreamID) throws
    /// Sidebar Polish (2026-10-14): drag-to-reorder within one workstream.
    /// `orderedIDs` is the workstream's COMPLETE new order; ordinals are
    /// rewritten to `0..<count` in that order, in one transaction, so the
    /// workstream stays dense. Throws `.reorderDoesNotMatchWorkstream`,
    /// changing nothing, unless `orderedIDs` is exactly a permutation of
    /// the workstream's current panes - a drag computed from a rail render
    /// that a concurrent close or move has since invalidated must fail
    /// whole, never drop or duplicate a pane's position.
    func reorderPanes(inWorkstream workstreamID: WorkstreamID, orderedIDs: [PaneID]) throws
    /// An attribute update only (D2) - never touches ordinals.
    func updatePaneSessionID(id: PaneID, to sessionID: UUID?) throws
    /// Pane Actions slice 5: `pane.sessionTitle`, an attribute update only.
    func updatePaneSessionTitle(id: PaneID, to title: String?) throws
    /// Slice D (row P6): renames several panes' `displayName`, in one
    /// transaction.
    func renamePanes(_ names: [PaneID: String]) throws

    /// Persists `appState.selectedPaneId`. Deliberately not `throws` at the
    /// `WorkstreamRegistry` call site (unlike `updatePaneSessionID`, whose
    /// caller - `PaneSession.attemptSpawn()` - has a hard "do not spawn if
    /// this fails" requirement, D.5) - a failed selection persist is
    /// cosmetic (selection just doesn't survive a relaunch) and is folded
    /// into the ordinary `lastSaveError` banner instead.
    func setSelectedPane(id: PaneID?) throws
}

extension WorkstreamStore {
    func insertPane(_ pane: PaneRecord) throws -> WorkstreamStoreSnapshot {
        try insertPane(pane, mcpSelection: .inherited)
    }
}

/// The one production conformer, wrapping a `DatabaseQueue` already opened
/// and migrated by `KlassTermDatabase.open(...)`.
@MainActor
struct GRDBWorkstreamStore: WorkstreamStore {
    let queue: DatabaseQueue

    func loadAll() throws -> WorkstreamStoreSnapshot {
        try queue.read(Self.snapshot)
    }

    @discardableResult
    func createWorkstream(name: String) throws -> WorkstreamRecord {
        try queue.write { db in
            let count = try WorkstreamRecord.fetchCount(db)
            let record = WorkstreamRecord(name: name, ordinal: count)
            try record.insert(db)
            return record
        }
    }

    func rename(workstreamID: WorkstreamID, to name: String) throws {
        try queue.write { db in
            guard var workstream = try WorkstreamRecord.fetchOne(db, key: workstreamID) else { return }
            workstream.name = name
            try workstream.update(db)
        }
    }

    func deleteWorkstream(id: WorkstreamID) throws {
        try queue.write { db in
            _ = try WorkstreamRecord.deleteOne(db, key: id)
            try Self.renumberWorkstreams(db)
        }
    }

    func reorderWorkstreams(expectedIDs: [WorkstreamID], orderedIDs: [WorkstreamID]) throws -> WorkstreamStoreSnapshot {
        try queue.write { db in
            let current = try WorkstreamRecord.order(Column("ordinal"), Column("id")).fetchAll(db)
            guard current.map(\.id) == expectedIDs else {
                throw WorkstreamStoreError.workstreamOrderChanged
            }
            guard orderedIDs.count == expectedIDs.count, Set(orderedIDs) == Set(expectedIDs) else {
                throw WorkstreamStoreError.invalidWorkstreamOrder
            }

            let currentOrdinals = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0.ordinal) })
            for (index, id) in orderedIDs.enumerated() where currentOrdinals[id] != index {
                try db.execute(sql: "UPDATE workstream SET ordinal = ? WHERE id = ?", arguments: [index, id])
                guard db.changesCount == 1 else {
                    throw WorkstreamStoreError.workstreamNotFound(id)
                }
            }
            return try Self.snapshot(db)
        }
    }

    func setCollapsed(workstreamID: WorkstreamID, _ isCollapsed: Bool) throws {
        try queue.write { db in
            guard var workstream = try WorkstreamRecord.fetchOne(db, key: workstreamID) else { return }
            workstream.isCollapsed = isCollapsed
            try workstream.update(db)
        }
    }

    func setDefaultProject(workstreamID: WorkstreamID, projectID: UUID?) throws {
        try queue.write { db in
            if let projectID, try ProjectRecord.fetchOne(db, key: projectID) == nil {
                throw WorkstreamStoreError.defaultProjectNotFound(
                    workstreamID: workstreamID,
                    projectID: projectID
                )
            }
            // Raw SQL keeps this v10-only value out of WorkstreamRecord's
            // Codable path and writes the same lowercase TEXT encoding used
            // for every persisted UUID in this schema.
            try db.execute(
                sql: "UPDATE workstream SET defaultProjectId = ? WHERE id = ?",
                arguments: [projectID?.uuidString.lowercased(), workstreamID]
            )
            guard db.changesCount == 1 else {
                throw WorkstreamStoreError.workstreamNotFound(workstreamID)
            }
        }
    }

    func insertPane(_ pane: PaneRecord, mcpSelection: PaneMCPSelection) throws -> WorkstreamStoreSnapshot {
        try queue.write { db in
            let count = try PaneRecord.filter(Column("workstreamId") == pane.workstreamId).fetchCount(db)
            var pane = pane
            pane.ordinal = count
            try pane.insert(db)
            if case .explicit(let ids) = mcpSelection {
                guard pane.kind == .terminal, pane.cli.supportsPerSpawnChannels else {
                    throw PaneMCPSelectionStoreError.unsupportedPane
                }
                try Self.insertExplicitMCPSelection(db, paneID: pane.id, serverIDs: ids)
            }
            do {
                return try Self.snapshot(db)
            } catch {
                // Throwing from this write closure rolls the candidate insert
                // back. Its typed wrapper lets the registry apply R42's
                // stronger fail-closed recovery instead of treating it as an
                // ordinary pre-insert save refusal.
                throw WorkstreamStoreInsertError.snapshot(error)
            }
        }
    }

    func readMCPSelection(paneID: PaneID) throws -> PaneMCPSelection {
        try queue.read { db in
            try Self.storedMCPSelection(db, paneID: paneID)
        }
    }

    func replaceMCPSelection(paneID: PaneID, expected: PaneMCPSelection, selection: PaneMCPSelection) throws {
        try queue.write { db in
            // Check raw discriminators because the pane snapshot tolerates unknown values.
            let supported = try Int.fetchOne(db, sql: """
                SELECT 1 FROM pane WHERE id = ? AND kind = 'terminal' AND cli IN (?, ?)
                """, arguments: [paneID, CLIKind.claude.rawValue, CLIKind.codex.rawValue])
            guard supported != nil else { throw PaneMCPSelectionStoreError.unsupportedPane }
            let current = try Self.storedMCPSelection(db, paneID: paneID)
            guard current == expected else { throw PaneMCPSelectionStoreError.stale }
            guard current != selection else { return }

            if case .explicit = current {
                try db.execute(sql: "DELETE FROM paneMCPSelection WHERE paneId = ?", arguments: [paneID])
            }
            if case .explicit(let ids) = selection {
                try Self.insertExplicitMCPSelection(db, paneID: paneID, serverIDs: ids)
            }
        }
    }

    func readMCPSelectionImpact(serverID: UUID?) throws -> (customized: Set<PaneID>, assigned: Set<PaneID>) {
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT paneId,
                       instr(paneId, char(0)) > 0 AS containsNUL,
                       paneId IN (SELECT paneId FROM paneMCPServer WHERE serverId = ?) AS assigned
                FROM paneMCPSelection
                """, arguments: [serverID?.uuidString.lowercased()])
            var customized: Set<PaneID> = []
            var assigned: Set<PaneID> = []
            for row in rows {
                let paneID = PaneID(try Self.decodeMCPSelectionID(row["paneId"], containsNUL: row["containsNUL"]))
                let isAssigned: Bool = row["assigned"]
                customized.insert(paneID)
                if isAssigned { assigned.insert(paneID) }
            }
            return (customized, assigned)
        }
    }

    func insertAPIChatPane(pane: PaneRecord, chat: APIChatPaneRecord) throws -> WorkstreamStoreSnapshot {
        try queue.write { db in
            guard pane.id == chat.paneId else { throw WorkstreamStoreError.paneNotFound(pane.id) }
            guard !chat.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  chat.model.utf8.count <= APIChatLimits.modelIdentifierBytes,
                  (chat.systemPrompt?.utf8.count ?? 0) <= APIChatLimits.systemPromptBytes else {
                throw APIChatStoreError.limitExceeded
            }
            let count = try PaneRecord.filter(Column("workstreamId") == pane.workstreamId).fetchCount(db)
            var pane = pane
            pane.kind = .apiChat
            pane.ordinal = count
            try pane.insert(db)
            try chat.insert(db)
            do {
                return try Self.snapshot(db)
            } catch {
                throw WorkstreamStoreInsertError.snapshot(error)
            }
        }
    }

    func removePane(id: PaneID) throws {
        try queue.write { db in
            guard let pane = try PaneRecord.fetchOne(db, key: id) else { return }
            _ = try PaneRecord.deleteOne(db, key: id)
            try Self.renumberPanes(db, workstreamID: pane.workstreamId)
        }
    }

    func movePane(id: PaneID, toWorkstream workstreamID: WorkstreamID) throws {
        try queue.write { db in
            guard let pane = try PaneRecord.fetchOne(db, key: id) else { return }
            let oldWorkstreamID = pane.workstreamId
            guard oldWorkstreamID != workstreamID else { return }
            let destinationCount = try PaneRecord.filter(Column("workstreamId") == workstreamID).fetchCount(db)
            try db.execute(
                sql: "UPDATE pane SET workstreamId = ?, ordinal = ? WHERE id = ?",
                arguments: [workstreamID, destinationCount, id]
            )
            try Self.renumberPanes(db, workstreamID: oldWorkstreamID)
        }
    }

    func reorderPanes(inWorkstream workstreamID: WorkstreamID, orderedIDs: [PaneID]) throws {
        try queue.write { db in
            let current = try PaneRecord.filter(Column("workstreamId") == workstreamID)
                .order(Column("ordinal"), Column("id"))
                .fetchAll(db)
            guard orderedIDs.count == current.count, Set(orderedIDs) == Set(current.map(\.id)) else {
                throw WorkstreamStoreError.reorderDoesNotMatchWorkstream(workstreamID)
            }
            let currentOrdinals = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0.ordinal) })
            for (index, id) in orderedIDs.enumerated() where currentOrdinals[id] != index {
                try db.execute(sql: "UPDATE pane SET ordinal = ? WHERE id = ?", arguments: [index, id])
            }
        }
    }

    /// F1 (P2 review): a raw SQL `UPDATE` matching zero rows does NOT throw
    /// on its own - GRDB (like SQLite itself) reports that as an ordinary
    /// success. Without the `db.changesCount == 1` check below, a call
    /// against a `id` that names no pane row (the pane was deleted out from
    /// under this call, or never actually persisted - see `PaneWorkspace
    /// .openPane`'s F2 fix for exactly that race) would return normally,
    /// `PaneSession.attemptSpawn()`'s `try onSessionIDMinted?(...)` would
    /// succeed, and the child would spawn with `--session-id <X>` where `X`
    /// was recorded nowhere - matrix row 20's "unresumable pane that looks
    /// perfectly healthy," which is precisely what D.5's mint-before-spawn
    /// ordering exists to prevent. `FakeWorkstreamStore.updatePaneSessionID`
    /// mirrors this same throw so a test never gets a false sense of safety
    /// from the fake alone.
    func updatePaneSessionID(id: PaneID, to sessionID: UUID?) throws {
        try queue.write { db in
            // Raw SQL, not the `PaneRecord`/`Codable` path, so this writes
            // EXACTLY the same lowercase-UUID-string representation
            // `PaneRecord.databaseUUIDEncodingStrategy` produces elsewhere -
            // R3's "one logical id, one on-disk representation" invariant,
            // reasserted at every write site, not just the record path.
            try db.execute(
                sql: "UPDATE pane SET claudeSessionId = ? WHERE id = ?",
                arguments: [sessionID?.uuidString.lowercased(), id]
            )
            guard db.changesCount == 1 else {
                throw WorkstreamStoreError.paneNotFound(id)
            }
        }
    }

    /// Same F1 defensiveness as `updatePaneSessionID` above, applied to
    /// every raw `UPDATE` in this store rather than just the one the review
    /// happened to name: the `appState` singleton row is inserted once by
    /// `KlassTermSchema`'s `v1` migration and never deleted, so this should
    /// never actually observe zero changed rows in production - but "should
    /// never" is exactly the assumption F1 is about, and a real thrown error
    /// here costs nothing (`WorkstreamRegistry.setSelectedPane(id:)` already
    /// catches and folds any throw into `lastSaveError`, matching every
    /// other mutation's shape) versus a silently-not-actually-persisted
    /// selection.
    /// Pane Actions slice 5: same F1 defensiveness as `updatePaneSessionID`
    /// above - a call against an `id` that names no pane row throws rather
    /// than silently succeeding.
    func updatePaneSessionTitle(id: PaneID, to title: String?) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE pane SET sessionTitle = ? WHERE id = ?",
                arguments: [title, id]
            )
            guard db.changesCount == 1 else {
                throw WorkstreamStoreError.paneNotFound(id)
            }
        }
    }

    /// Slice D (row P6): renames exactly the named rows' `displayName`, in
    /// ONE transaction - `queue.write` is a single GRDB transaction, so a
    /// mid-loop failure leaves no row half-renamed.
    func renamePanes(_ names: [PaneID: String]) throws {
        guard !names.isEmpty else { return }
        try queue.write { db in
            for (id, name) in names {
                try db.execute(
                    sql: "UPDATE pane SET displayName = ? WHERE id = ?",
                    arguments: [name, id]
                )
            }
        }
    }

    func setSelectedPane(id: PaneID?) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE appState SET selectedPaneId = ? WHERE id = 1", arguments: [id])
            guard db.changesCount == 1 else {
                throw WorkstreamStoreError.appStateRowMissing
            }
        }
    }

    // MARK: - Pane MCP selections

    private static func storedMCPSelection(_ db: Database, paneID: PaneID) throws -> PaneMCPSelection {
        let limit = MCPServerLimits.maxServers
        let rows = try Row.fetchAll(db, sql: """
            SELECT link.serverId, instr(link.serverId, char(0)) > 0 AS containsNUL
            FROM paneMCPSelection AS marker
            LEFT JOIN paneMCPServer AS link ON link.paneId = marker.paneId
            WHERE marker.paneId = ?
            LIMIT ?
            """, arguments: [paneID, limit + 1])
        guard !rows.isEmpty else { return .inherited }
        guard rows.count <= limit else { throw PaneMCPSelectionStoreError.selectionTooLarge }
        var serverIDs: Set<UUID> = []
        for row in rows {
            let value: DatabaseValue = row["serverId"]
            if !value.isNull {
                serverIDs.insert(try decodeMCPSelectionID(value, containsNUL: row["containsNUL"]))
            }
        }
        return .explicit(serverIDs)
    }

    private static func decodeMCPSelectionID(_ value: DatabaseValue, containsNUL: Bool) throws -> UUID {
        // GRDB's TEXT conversion ends at the first NUL.
        guard !containsNUL, case .string(let text) = value.storage,
              let id = UUID(uuidString: text), id.uuidString.lowercased() == text else {
            throw PaneMCPSelectionStoreError.invalidSelection
        }
        return id
    }

    private static func insertExplicitMCPSelection(_ db: Database, paneID: PaneID, serverIDs: Set<UUID>) throws {
        guard serverIDs.count <= MCPServerLimits.maxServers else {
            throw PaneMCPSelectionStoreError.selectionTooLarge
        }
        try db.execute(sql: "INSERT INTO paneMCPSelection (paneId) VALUES (?)", arguments: [paneID])
        for id in serverIDs {
            try db.execute(
                sql: "INSERT INTO paneMCPServer (paneId, serverId) VALUES (?, ?)",
                arguments: [paneID, id.uuidString.lowercased()]
            )
        }
    }

    // MARK: - Dense renumbering (D2)

    /// Renumbers every workstream's `ordinal` to its position in `(ordinal,
    /// id)` order, densely from 0 - the "two rows have ordinal 3" class of
    /// bug is unreachable because ordinals are rewritten from a totally
    /// ordered scan every time, never adjusted by +1/-1 arithmetic around
    /// the single changed row.
    private static func renumberWorkstreams(_ db: Database) throws {
        let workstreams = try WorkstreamRecord.order(Column("ordinal"), Column("id")).fetchAll(db)
        for (index, workstream) in workstreams.enumerated() where workstream.ordinal != index {
            var workstream = workstream
            workstream.ordinal = index
            try workstream.update(db)
        }
    }

    /// Builds the authoritative snapshot for loads and writes that return the
    /// updated state. A failed read inside a write transaction rolls it back.
    private static func snapshot(_ db: Database) throws -> WorkstreamStoreSnapshot {
        let workstreams = try WorkstreamRecord.order(Column("ordinal"), Column("id")).fetchAll(db)
        let panes = try PaneRecord.order(Column("ordinal"), Column("id")).fetchAll(db)
        let selectedPaneID: PaneID? = try Row.fetchOne(db, sql: "SELECT selectedPaneId FROM appState WHERE id = 1")?["selectedPaneId"]
        let hasDefaultProjectColumn = try db.columns(in: "workstream").contains { $0.name == "defaultProjectId" }
        let defaultProjectIDs: [WorkstreamID: UUID]
        if hasDefaultProjectColumn {
            let rows = try Row.fetchAll(db, sql: """
                SELECT workstream.id AS workstreamId,
                       workstream.defaultProjectId AS defaultProjectId,
                       EXISTS(
                         SELECT 1 FROM project
                         WHERE project.id = workstream.defaultProjectId
                       ) AS projectExists
                FROM workstream
                WHERE workstream.defaultProjectId IS NOT NULL
                """)
            var values: [WorkstreamID: UUID] = [:]
            for row in rows {
                let workstreamID: WorkstreamID = row["workstreamId"]
                let rawProjectID: String = row["defaultProjectId"]
                guard let projectID = UUID(uuidString: rawProjectID) else {
                    throw WorkstreamStoreError.invalidDefaultProjectID(workstreamID: workstreamID)
                }
                let projectExists: Int = row["projectExists"]
                guard projectExists == 1 else {
                    throw WorkstreamStoreError.defaultProjectNotFound(workstreamID: workstreamID, projectID: projectID)
                }
                values[workstreamID] = projectID
            }
            defaultProjectIDs = values
        } else {
            defaultProjectIDs = [:]
        }
        return WorkstreamStoreSnapshot(
            workstreams: workstreams,
            panes: panes,
            selectedPaneID: selectedPaneID,
            defaultProjectIDs: defaultProjectIDs
        )
    }

    /// Same as `renumberWorkstreams`, scoped to one workstream's panes.
    private static func renumberPanes(_ db: Database, workstreamID: WorkstreamID) throws {
        let panes = try PaneRecord.filter(Column("workstreamId") == workstreamID)
            .order(Column("ordinal"), Column("id"))
            .fetchAll(db)
        for (index, pane) in panes.enumerated() where pane.ordinal != index {
            try db.execute(sql: "UPDATE pane SET ordinal = ? WHERE id = ?", arguments: [index, pane.id])
        }
    }
}

/// Thrown by `GRDBWorkstreamStore`'s raw-SQL `UPDATE` calls when they match
/// zero rows (F1, P2 review) - a raw `UPDATE`/`DELETE` succeeding with zero
/// affected rows is NOT an error to SQLite or to GRDB, so this store has to
/// check `db.changesCount` itself and turn "affected nothing" into a real
/// thrown error rather than a silent, misleadingly-successful no-op.
enum WorkstreamStoreError: Error, Equatable {
    /// `updatePaneSessionID(id:to:)` targeted a pane row that does not
    /// exist.
    case paneNotFound(PaneID)
    case workstreamNotFound(WorkstreamID)
    /// A stored default id was not a UUID. The malformed database value is
    /// deliberately not carried into a public error or its description.
    case invalidDefaultProjectID(workstreamID: WorkstreamID)
    case defaultProjectNotFound(workstreamID: WorkstreamID, projectID: UUID)
    /// `setSelectedPane(id:)` targeted the `appState` singleton row (`id =
    /// 1`) and found it missing - should be unreachable in production (the
    /// row is inserted once by `KlassTermSchema`'s `v1` migration and never
    /// deleted), kept as a real thrown case rather than a silent no-op
    /// anyway, per this whole type's reason for existing.
    case appStateRowMissing
    /// `reorderPanes(inWorkstream:orderedIDs:)` was handed an order that is
    /// not exactly a permutation of the workstream's current panes.
    case reorderDoesNotMatchWorkstream(WorkstreamID)
    case workstreamOrderChanged
    case invalidWorkstreamOrder
}

/// Distinguishes a failure before a pane insert can commit from a failure
/// while building that insert's authoritative in-transaction snapshot.
enum WorkstreamStoreInsertError: Error {
    case snapshot(Error)
}
