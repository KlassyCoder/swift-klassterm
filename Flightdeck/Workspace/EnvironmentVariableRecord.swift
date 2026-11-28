import Foundation
import GRDB

/// One row of the `environmentVariable` table (migration
/// `v6_environment_variable`). Pane Actions slice 4.
///
/// `projectId == nil` is the global scope. A secure row carries
/// `value == nil`; its value lives only in the secure store, under the
/// account `id.uuidString.lowercased()`. The table's `CHECK` makes a value
/// on a secure row impossible (row V28).
///
/// `databaseUUIDEncodingStrategy` protects `id`/`projectId` from GRDB's
/// default 16-byte BLOB encoding: a raw-SQL foreign key to `project.id` (TEXT)
/// and the Keychain account (the lowercase id string) would both silently
/// fail to match a BLOB-encoded id.
nonisolated struct EnvironmentVariableRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "environmentVariable"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    let id: UUID
    var projectId: UUID?
    var name: String
    var value: String?
    var isSecure: Bool
    var createdAt: Date

    /// Coordinator decision (review finding 4): the UTF-8 byte length of the
    /// value. For a secure row it is the only record of the value's size
    /// once the value itself lives only in the Keychain, which the
    /// pane-effective total cap must still count against. Non-negative (the
    /// table's `CHECK`). `nil` for a plain row - its own `value` already
    /// carries that - and for a legacy row written before this column
    /// existed.
    var valueBytes: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, projectId, name, value, isSecure, createdAt, valueBytes
    }

    init(id: UUID = UUID(), projectId: UUID?, name: String, value: String?, isSecure: Bool, createdAt: Date = Date(), valueBytes: Int? = nil) {
        self.id = id
        self.projectId = projectId
        self.name = name
        self.value = value
        self.isSecure = isSecure
        self.createdAt = createdAt
        self.valueBytes = valueBytes
    }
}
