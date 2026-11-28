import Foundation
import GRDB

@MainActor
protocol AIProviderStore: AnyObject {
    func loadAll() throws -> [AIProviderRecord]
    func insert(_ record: AIProviderRecord) throws
    func update(_ record: AIProviderRecord) throws
    func delete(id: UUID, tombstoningAccount account: String) throws
    func insertTombstone(account: String) throws
    func deleteTombstone(account: String) throws
    func loadTombstones() throws -> [String]
}

nonisolated enum AIProviderStoreError: Error, Equatable, Sendable {
    case stubNotImplemented
}

@MainActor
final class GRDBAIProviderStore: AIProviderStore {
    let queue: DatabaseQueue

    init(queue: DatabaseQueue) {
        self.queue = queue
    }

    func loadAll() throws -> [AIProviderRecord] {
        try queue.read { db in try AIProviderRecord.order(Column("createdAt"), Column("id")).fetchAll(db) }
    }
    func insert(_ record: AIProviderRecord) throws { try queue.write { db in try record.insert(db) } }
    func update(_ record: AIProviderRecord) throws { try queue.write { db in try record.update(db) } }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        try queue.write { db in
            _ = try AIProviderRecord.deleteOne(db, key: id)
            try db.execute(sql: "INSERT OR IGNORE INTO ai_provider_secret_tombstone (account, createdAt) VALUES (?, ?)", arguments: [account, Date()])
        }
    }
    func insertTombstone(account: String) throws {
        try queue.write { db in try db.execute(sql: "INSERT OR IGNORE INTO ai_provider_secret_tombstone (account, createdAt) VALUES (?, ?)", arguments: [account, Date()]) }
    }
    func deleteTombstone(account: String) throws {
        try queue.write { db in try db.execute(sql: "DELETE FROM ai_provider_secret_tombstone WHERE account = ?", arguments: [account]) }
    }
    func loadTombstones() throws -> [String] {
        try queue.read { db in try String.fetchAll(db, sql: "SELECT account FROM ai_provider_secret_tombstone ORDER BY account") }
    }
}
