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
    /// An edit that changes the provider's kind or destination origin, or
    /// leaves either side unparseable, deletes its conversation approval in
    /// the same write, before the update, so a failed update rolls both back.
    func update(_ record: AIProviderRecord) throws {
        try queue.write { db in
            let stored = try AIProviderRecord.fetchOne(db, key: record.id)
            let oldBinding = stored.flatMap { AIProviderConversationBinding.make(kind: $0.kind, baseURL: $0.baseURL) }
            let newBinding = AIProviderConversationBinding.make(kind: record.kind, baseURL: record.baseURL)
            if oldBinding == nil || newBinding == nil || oldBinding != newBinding {
                try Self.deleteApproval(db, providerID: record.id)
            }
            try record.update(db)
        }
    }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        try queue.write { db in
            try Self.deleteApproval(db, providerID: id)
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

    /// Fails as a whole if any row is undecodable, so a corrupt table never
    /// reads as a partial approval list.
    func loadConversationApprovals() throws -> [AIProviderConversationApproval] {
        try queue.read { db in try AIProviderConversationApproval.order(Column("providerId")).fetchAll(db) }
    }

    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws {
        try queue.write { db in try approval.save(db) }
    }

    func deleteConversationApproval(providerID: UUID) throws {
        try queue.write { db in try Self.deleteApproval(db, providerID: providerID) }
    }

    private static func deleteApproval(_ db: Database, providerID: UUID) throws {
        try db.execute(
            sql: "DELETE FROM aiProviderConversationApproval WHERE providerId = ?",
            arguments: [providerID.uuidString.lowercased()]
        )
    }
}
