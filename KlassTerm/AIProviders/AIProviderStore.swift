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
    func loadConversationApprovals() throws -> [AIProviderConversationApproval]
    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws
    func deleteConversationApproval(providerID: UUID) throws
}

/// Defaults for stores that cannot hold conversation approvals (the test
/// fakes): nothing is approved, and an approval can be neither saved nor
/// revoked.
extension AIProviderStore {
    func loadConversationApprovals() throws -> [AIProviderConversationApproval] { [] }
    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws {
        throw AIProviderStoreError.conversationApprovalsUnavailable
    }
    func deleteConversationApproval(providerID: UUID) throws {
        throw AIProviderStoreError.conversationApprovalsUnavailable
    }
}

nonisolated enum AIProviderStoreError: Error, Equatable, Sendable {
    case stubNotImplemented
    case conversationApprovalsUnavailable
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

    /// STUB (test-first): sentinel empty list. A sentinel row would leak into
    /// every registry test; the red comes from the save stub instead.
    func loadConversationApprovals() throws -> [AIProviderConversationApproval] { [] }

    /// STUB (test-first): throws `stubNotImplemented`.
    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws {
        throw AIProviderStoreError.stubNotImplemented
    }

    /// STUB (test-first): throws `stubNotImplemented`.
    func deleteConversationApproval(providerID: UUID) throws {
        throw AIProviderStoreError.stubNotImplemented
    }
}
