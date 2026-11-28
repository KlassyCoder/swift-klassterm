import Foundation
import GRDB

/// P5.3: one row in the `window` table - a window the user has had open,
/// keyed by `WindowID`. `ordinal` is the claim order (`WindowRegistry
/// .claimWindow()` hands out the lowest-ordinal row not currently open, row
/// W30); `selectedWorkstreamId` is which hosted workstream the window shows.
///
/// No `frameAutosaveName` column (plan correction 2.6 - derived from the id
/// by `WindowRegistry.frameAutosaveName(for:)`) and no `tabOrdinal` (plan
/// correction 2.5 - P5.4 adds it beside its first reader).
///
/// Column names are camelCase, matching these property names exactly - see
/// `FlightdeckSchema.swift`'s header comment. `nonisolated` for the same
/// reason `WorkstreamRecord` is: decoded by GRDB off whatever isolation
/// domain a read happens to run on.
nonisolated struct WindowRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "window"

    let id: WindowID
    var ordinal: Int
    var selectedWorkstreamId: WorkstreamID?
    var createdAt: Date

    init(id: WindowID = WindowID(), ordinal: Int, selectedWorkstreamId: WorkstreamID? = nil, createdAt: Date = Date()) {
        self.id = id
        self.ordinal = ordinal
        self.selectedWorkstreamId = selectedWorkstreamId
        self.createdAt = createdAt
    }

    /// R3, the same reasoning as `WorkstreamRecord`'s override: neither
    /// column here is a raw `UUID` today (`id` is `WindowID`,
    /// `selectedWorkstreamId` is `WorkstreamID`, both carrying their own
    /// `DatabaseValueConvertible`), so this exists only so a FUTURE raw
    /// `UUID` column does not silently regress to a BLOB.
    ///
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}
