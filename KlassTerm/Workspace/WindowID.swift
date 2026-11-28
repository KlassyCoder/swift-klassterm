import Foundation
import GRDB

/// P5.3: the identity key for one `window` row and for the value a
/// `WindowGroup(id:for:)` scene presents. Mirrors `WorkstreamID.swift` byte
/// for byte, including the hand-written `DatabaseValueConvertible`
/// conformance on a `nonisolated extension` below (CLAUDE.md's
/// one-property-wrapper rule: a synthesized `Codable` alone would become a
/// JSON-string column, not a bare UUID string).
///
/// `Codable` is load-bearing here for a SECOND reason beyond GRDB:
/// `WindowGroup(id:for:)` requires the presented value to be `Decodable &
/// Encodable & Hashable` (P5.3 plan section 1.9, SDK-checked).
///
/// `nonisolated`: under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a plain
/// struct is otherwise pulled onto the main actor, which makes it unusable
/// as a default argument expression - the same isolation trap `PaneID` and
/// `WorkstreamID` document.
nonisolated struct WindowID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Manual `DatabaseValueConvertible` conformance - see `PaneID.swift`'s own
/// conformance for the full reasoning. Encodes/decodes as a lowercase UUID
/// string, matching every `databaseUUIDEncodingStrategy(for:) ->
/// .lowercaseString` elsewhere. `nonisolated` on the extension itself -
/// CLAUDE.md's R5, see `PaneID.swift`.
///
nonisolated extension WindowID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> WindowID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return WindowID(uuid)
    }
}
