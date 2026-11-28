import Foundation
import GRDB

/// The identity key for one workstream row - `WorkstreamRecord.id`, `pane.workstreamId`,
/// `WorkstreamRegistry.panesByWorkstream`'s dictionary key, `ForEach` identity, and
/// collapse-state bookkeeping. Mirrors `PaneID.swift` byte-for-byte: a
/// workstream's `name` is a label (duplicates legal, never a lookup key,
/// D2), and this is the only thing that ever keys anything workstream-related.
///
/// `nonisolated`: under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a plain
/// struct is otherwise pulled onto the main actor, which makes it unusable as
/// a default argument expression - the same isolation trap `PaneID` itself
/// documents. `WorkstreamRegistry.createWorkstream` mints these inline as default
/// arguments, so this must be `nonisolated` for the same reason.
nonisolated struct WorkstreamID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Manual `DatabaseValueConvertible` conformance - see `PaneID.swift`'s own
/// conformance for the full reasoning (Swift's synthesized `Codable` for a
/// one-property struct encodes a nested keyed container, which GRDB's record
/// encoder would otherwise silently turn into a JSON-string column instead of
/// a bare UUID string). Encodes/decodes as a lowercase UUID string, matching
/// every `databaseUUIDEncodingStrategy(for:) -> .lowercaseString` elsewhere.
///
/// `nonisolated` on the extension itself - see `PaneID.swift`'s identical
/// conformance for why this is load-bearing (CLAUDE.md's R5) and not style.
nonisolated extension WorkstreamID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> WorkstreamID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return WorkstreamID(uuid)
    }
}
