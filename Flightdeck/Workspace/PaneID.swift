import Foundation
import GRDB

/// The identity key for one rail row / `PaneSession`. NOT the same thing as
/// `PaneIdentity` (folder, branch) - see the P1 design note's section 5.2:
/// "anything that must distinguish two panes uses `PaneID` or `===`; anything
/// that must describe where a pane is uses `PaneIdentity`." Two panes on the
/// same folder and branch are legitimate (recovery matrix), so `PaneIdentity`
/// is never unique and must never be used as a dictionary/`ForEach` key -
/// `PaneID` is what keys `PaneWorkspace.panes`, `.selectedPaneID`,
/// `.closingPanes`, and (P3) `FLIGHTDECK_PANE_ID`.
///
/// `nonisolated`: under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a plain
/// struct is otherwise pulled onto the main actor, which makes it unusable as
/// a default argument expression - the same isolation trap documented at
/// `PaneSession.swift:109-119`. `PaneWorkspace.openPane` mints these inline as
/// default arguments in several call sites, so this must be `nonisolated` for
/// the same reason `CLIExecutableLocator`'s default argument had to move
/// into an initializer body instead.
nonisolated struct PaneID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// P2: manual `DatabaseValueConvertible` conformance, NOT left to `Codable`
/// synthesis. Swift's synthesized `Codable` for a one-property struct like
/// this encodes a nested KEYED container (`{"rawValue": "..."}"`), not a bare
/// value - and GRDB's record encoder only special-cases `UUID`/`Data`/`Date`
/// and types that are ALREADY `DatabaseValueConvertible` before falling back
/// to a generic single-value encoding attempt that, for a keyed-container
/// type like this one, fails and silently re-encodes the whole thing as a
/// JSON STRING column (`EncodableRecord+Encodable.swift`'s `RecordEncoder
/// .encode<T>`, verified against the real 7.11.1 source). Without this
/// conformance, `pane.id` would store `{"rawValue":"<uuid>"}` instead of a
/// bare UUID string, which would never match `PaneRecord.id` used as a
/// dictionary/`WHERE` key anywhere, and would never match
/// `pane.workstreamId`/`workstream.id` for the `ON DELETE CASCADE` foreign key
/// either (SQLite compares TEXT byte-for-byte; a JSON blob and a bare UUID
/// string are never equal). Same reasoning applies to `WorkstreamID.swift`.
/// Decode is symmetric: `FetchableRecord`'s decoder prefers
/// `DatabaseValueConvertible` over generic `Decodable` for exactly the same
/// reason, so this single conformance fixes both directions.
///
/// Encodes/decodes as a LOWERCASE UUID string, matching every raw `UUID`
/// column's `databaseUUIDEncodingStrategy(for:) -> .lowercaseString`
/// (`WorkstreamRecord.swift`/`PaneRecord.swift`) and the legacy-import
/// migration's raw-SQL TEXT writes (`FlightdeckSchema.swift`) - one logical
/// id must have exactly one on-disk representation, per CLAUDE.md's R3.
///
/// **`nonisolated` on the extension itself, not just inherited from the
/// struct's own `nonisolated` declaration above.** CLAUDE.md's R5: under
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, a conformance added in a
/// SEPARATE extension does not automatically inherit the isolation of the
/// type's primary declaration - the extension is its own declaration and
/// picks up the file-level MainActor default unless annotated. Debug's
/// per-file compilation does not catch this; Release's whole-module pass
/// does, with "main actor-isolated conformance ... cannot be used in a
/// nonisolated context" - and GRDB decodes rows off any isolation domain, so
/// this WILL be exercised.
nonisolated extension PaneID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> PaneID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return PaneID(uuid)
    }
}
