import Foundation
import GRDB

/// One row in the `workstream` table - a user-named container for panes. `name`
/// is a label (duplicates legal, D2); `WorkstreamID` is the only key anything
/// may use to distinguish one workstream from another.
///
/// Column names are camelCase and match these properties exactly. See
/// `FlightdeckSchema.swift` for how this avoids the `CodingKeys` mismatch failure
/// mode).
///
/// `nonisolated`: pure data, decoded by GRDB off whatever isolation domain a
/// read happens to run on - see `PaneID.swift`'s R5 note for why this
/// matters even for a single-declaration conformance like this one (which,
/// unlike `PaneID`'s bolted-on `DatabaseValueConvertible` extension, does not
/// need a SEPARATE `nonisolated` on top: `FetchableRecord`/`PersistableRecord`
/// are adopted in the SAME declaration as the `nonisolated` struct keyword,
/// not a later extension, so there is no second declaration site for the
/// MainActor default to reattach to).
nonisolated struct WorkstreamRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "workstream"

    let id: WorkstreamID
    var name: String
    var ordinal: Int
    var isCollapsed: Bool
    var createdAt: Date

    init(id: WorkstreamID = WorkstreamID(), name: String, ordinal: Int, isCollapsed: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.ordinal = ordinal
        self.isCollapsed = isCollapsed
        self.createdAt = createdAt
    }

    /// R3: the highest-probability silent defect in this slice.
    /// `databaseUUIDEncodingStrategy` defaults to `.deferredToUUID` (a
    /// 16-byte BLOB). `id` here is `WorkstreamID`, not a raw `UUID`, so this
    /// strategy override does not even apply to it (see `WorkstreamID.swift`'s
    /// own `DatabaseValueConvertible` conformance for that) - it exists on
    /// this type only in case a future column adds a raw `UUID` property,
    /// so that column does not silently regress to a BLOB while every other
    /// id in this schema is TEXT.
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}
