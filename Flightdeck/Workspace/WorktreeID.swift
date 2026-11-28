import Foundation
import GRDB

/// The identity key for one `worktree` table row - `WorktreeRecord.id` and
/// `WorktreeRegistry.records`' lookup key. Mirrors `PaneID.swift`/
/// `WorkstreamID.swift` byte-for-byte; see `PaneID.swift`'s own doc comment
/// for the full reasoning behind every choice repeated here.
///
/// `nonisolated`: under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a plain
/// struct is otherwise pulled onto the main actor, which makes it unusable
/// as a default argument expression - the same isolation trap `PaneID`
/// documents. `WorktreeRecord.init` mints one inline as a default argument.
nonisolated struct WorktreeID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Manual `DatabaseValueConvertible` conformance - see `PaneID.swift`'s own
/// conformance for the full reasoning (Swift's synthesized `Codable` for a
/// one-property struct encodes a nested keyed container, which GRDB's
/// record encoder would otherwise silently turn into a JSON-string column
/// instead of a bare UUID string, per CLAUDE.md's R3). Encodes/decodes as a
/// lowercase UUID string, matching every `databaseUUIDEncodingStrategy(for:)
/// -> .lowercaseString` elsewhere in this schema.
///
/// `nonisolated` on the extension itself - see `PaneID.swift`'s identical
/// conformance for why this is load-bearing (CLAUDE.md's R5) and not style.
nonisolated extension WorktreeID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> WorktreeID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return WorktreeID(uuid)
    }
}
