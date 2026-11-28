import Foundation
import GRDB

/// Persistence for `EnvironmentVariableRecord`. Pane Actions slice 4.
///
/// Every write is one transaction. `checkpointAndTruncate()` is
/// `PRAGMA wal_checkpoint(TRUNCATE)`: run after a value is removed from a
/// row (toggle to secure, row V18) so no copy of it survives in the WAL.
@MainActor
protocol EnvironmentVariableStore: AnyObject {
    func loadAll() throws -> [EnvironmentVariableRecord]
    func insert(_ record: EnvironmentVariableRecord) throws
    func update(_ record: EnvironmentVariableRecord) throws
    func delete(id: UUID) throws
    func checkpointAndTruncate() throws

    // MARK: Tombstones (coordinator decision: Flightdeck never deletes a
    // Keychain item it did not explicitly mark for deletion)

    /// Deletes the row and records a tombstone for `account`, in ONE
    /// transaction.
    func delete(id: UUID, tombstoningAccount account: String) throws
    /// Updates the row and records a tombstone for `account`, in ONE
    /// transaction (toggle to plain).
    func update(_ record: EnvironmentVariableRecord, tombstoningAccount account: String) throws
    /// Updates the row and removes any pending tombstone for `account`, in
    /// ONE transaction (toggle to secure, re-review finding E): an account
    /// that becomes secure again must not stay marked for deletion.
    func update(_ record: EnvironmentVariableRecord, clearingTombstoneFor account: String) throws
    /// Records a tombstone with no row change (failed-insert compensation).
    func insertTombstone(account: String) throws
    func deleteTombstone(account: String) throws
    func loadTombstones() throws -> [String]
    /// Tombstones every secure row's account in `projectID`, read from the
    /// store, in ONE transaction - run before the project row is deleted.
    func tombstoneSecureAccounts(projectID: UUID) throws
}

@MainActor
final class GRDBEnvironmentVariableStore: EnvironmentVariableStore {
    let queue: DatabaseQueue

    init(queue: DatabaseQueue) {
        self.queue = queue
    }

    func loadAll() throws -> [EnvironmentVariableRecord] {
        try queue.read { db in try EnvironmentVariableRecord.fetchAll(db) }
    }

    func insert(_ record: EnvironmentVariableRecord) throws {
        try queue.write { db in try record.insert(db) }
    }

    func update(_ record: EnvironmentVariableRecord) throws {
        try queue.write { db in try record.update(db) }
    }

    func delete(id: UUID) throws {
        try queue.write { db in _ = try EnvironmentVariableRecord.deleteOne(db, key: id) }
    }

    /// `PRAGMA wal_checkpoint(TRUNCATE)` - run after a value is removed from
    /// a row (row V18) so no copy of it survives in the WAL either.
    func checkpointAndTruncate() throws {
        try queue.writeWithoutTransaction { db in
            try db.checkpoint(.truncate)
        }
    }

    // MARK: - Tombstones

    /// The row delete and its tombstone are one transaction (row V20): a
    /// crash or a throw between the two is structurally impossible, unlike
    /// two separate calls.
    func delete(id: UUID, tombstoningAccount account: String) throws {
        try queue.write { db in
            _ = try EnvironmentVariableRecord.deleteOne(db, key: id)
            try Self.insertTombstone(account, db: db)
        }
    }

    /// The row update (toggle to plain) and its tombstone are one
    /// transaction (row V19).
    func update(_ record: EnvironmentVariableRecord, tombstoningAccount account: String) throws {
        try queue.write { db in
            try record.update(db)
            try Self.insertTombstone(account, db: db)
        }
    }

    /// The row update (toggle to secure, re-review finding E) and clearing
    /// any pending tombstone for the account are one transaction: an
    /// account that becomes secure again must not stay marked for deletion,
    /// unconditionally - this never reads whether a tombstone exists first.
    func update(_ record: EnvironmentVariableRecord, clearingTombstoneFor account: String) throws {
        try queue.write { db in
            try record.update(db)
            try db.execute(sql: "DELETE FROM environment_secret_tombstone WHERE account = ?", arguments: [account])
        }
    }

    /// Standalone: no row change to share a transaction with (failed-insert
    /// and failed-toggle-to-secure compensation, where the row is already
    /// back to whatever it was before the attempt).
    func insertTombstone(account: String) throws {
        try queue.write { db in try Self.insertTombstone(account, db: db) }
    }

    private static func insertTombstone(_ account: String, db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO environment_secret_tombstone (account, createdAt) VALUES (?, ?)", arguments: [account, Date()])
    }

    func deleteTombstone(account: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM environment_secret_tombstone WHERE account = ?", arguments: [account])
        }
    }

    func loadTombstones() throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT account FROM environment_secret_tombstone ORDER BY account")
        }
    }

    /// Coordinator decision (tombstones): every SECURE row's account for
    /// `projectID`, read fresh from the store inside the same transaction as
    /// the tombstone writes - never from an in-memory list, which could be
    /// stale relative to the database this runs against. Plain rows carry
    /// no Keychain item, so they are never tombstoned.
    func tombstoneSecureAccounts(projectID: UUID) throws {
        try queue.write { db in
            let accounts = try String.fetchAll(
                db,
                sql: "SELECT id FROM environmentVariable WHERE projectId = ? AND isSecure = 1",
                arguments: [projectID.uuidString.lowercased()]
            )
            for account in accounts {
                try Self.insertTombstone(account, db: db)
            }
        }
    }
}

/// The environment store under a table-less placeholder database (every
/// test that injects both `registryStore` and `workstreamStore` but no
/// `environmentStore` - review finding 10): process memory only, matching
/// `InMemoryWorktreeStore`'s precedent for the same placeholder branch. A
/// `GRDBEnvironmentVariableStore` there would throw "no such table:
/// environmentVariable" on its first `loadAll()`, sending the registry
/// read-only and every such workspace showing the load-failure banner.
@MainActor
final class InMemoryEnvironmentVariableStore: EnvironmentVariableStore {
    private var rows: [EnvironmentVariableRecord] = []
    private var tombstones: Set<String> = []

    init() {}

    func loadAll() throws -> [EnvironmentVariableRecord] {
        rows
    }

    func insert(_ record: EnvironmentVariableRecord) throws {
        rows.append(record)
    }

    func update(_ record: EnvironmentVariableRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw EnvironmentVariableStoreError.noSuchRow
        }
        rows[index] = record
    }

    func delete(id: UUID) throws {
        rows.removeAll { $0.id == id }
    }

    func checkpointAndTruncate() throws {}

    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        tombstones.insert(account)
    }

    func update(_ record: EnvironmentVariableRecord, tombstoningAccount account: String) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw EnvironmentVariableStoreError.noSuchRow
        }
        rows[index] = record
        tombstones.insert(account)
    }

    func update(_ record: EnvironmentVariableRecord, clearingTombstoneFor account: String) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw EnvironmentVariableStoreError.noSuchRow
        }
        rows[index] = record
        tombstones.remove(account)
    }

    func insertTombstone(account: String) throws {
        tombstones.insert(account)
    }

    func deleteTombstone(account: String) throws {
        tombstones.remove(account)
    }

    func loadTombstones() throws -> [String] {
        tombstones.sorted()
    }

    func tombstoneSecureAccounts(projectID: UUID) throws {
        for row in rows where row.projectId == projectID && row.isSecure {
            tombstones.insert(row.id.uuidString.lowercased())
        }
    }
}

nonisolated enum EnvironmentVariableStoreError: Error, Equatable, Sendable {
    case noSuchRow
}
