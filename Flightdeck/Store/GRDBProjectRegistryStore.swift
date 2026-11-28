import Foundation
import GRDB

/// The GRDB-backed `ProjectRegistryStore` conformer - replaces
/// `JSONProjectRegistryStore` (deleted at P2; its read half survives as
/// `LegacyProjectRegistryFile`, its write half (atomic temp-file-plus-
/// rename, the foreign-write mtime dance, the stale-temp-file sweep) is
/// simply gone, superseded by GRDB's own transactions).
///
/// `ProjectRegistry` still calls `save(_:)` with its WHOLE in-memory
/// `projects` array on every mutation (unlike `WorkstreamRegistry`, which P2
/// moved to row-wise `WorkstreamStore` operations) - this type reconciles the
/// `project` table to match that snapshot in ONE transaction.
@MainActor
struct GRDBProjectRegistryStore: ProjectRegistryStore {
    let queue: DatabaseQueue

    func load() throws -> ProjectRegistrySnapshot {
        try queue.read { db in
            let projects = try ProjectRecord.order(Column("addedAt"), Column("id")).fetchAll(db)
            return ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)
        }
    }

    func save(_ snapshot: ProjectRegistrySnapshot) throws {
        try queue.write { db in
            // UPSERT every kept project, THEN delete whatever is no longer
            // in the snapshot - deliberately NOT a blanket `DELETE FROM
            // project` followed by reinserting everything. `pane.projectId
            // REFERENCES project(id) ON DELETE SET NULL` fires per
            // STATEMENT: a blanket delete would NULL every live pane's
            // `projectId` the instant the row disappears, even for a
            // project about to be reinserted with the IDENTICAL id moments
            // later in this same transaction - SQLite has no "undo" for an
            // FK action once a later statement reinserts a matching row.
            // Upsert-then-delete-only-the-removed-ids never deletes a row
            // that is staying, so the FK action only ever fires for
            // projects that are GENUINELY gone.
            for project in snapshot.projects {
                try project.save(db)
            }
            // R3, caught live: `Column("id")` is TEXT on disk
            // (`ProjectRecord.databaseUUIDEncodingStrategy` above), but a raw
            // `[UUID]` used directly in a query-builder expression encodes
            // via `UUID`'s OWN `DatabaseValueConvertible` conformance, which
            // GRDB hardcodes to a 16-byte BLOB regardless of any record's
            // `databaseUUIDEncodingStrategy` (that strategy only applies
            // inside a record's own `encode(to:)`, never to a bare value
            // used in a filter). An un-lowercased `keepIDs` therefore built
            // `id NOT IN (<blob>, <blob>, ...)`, which is true for every TEXT
            // `id` including the row `project.save(db)` just wrote one line
            // above - `deleteAll` below was deleting every project on every
            // single save. Map to the SAME lowercase-string representation
            // every other id column in this schema uses.
            let keepIDs = snapshot.projects.map { $0.id.uuidString.lowercased() }
            try ProjectRecord.filter(!keepIDs.contains(Column("id"))).deleteAll(db)
        }
    }
}
