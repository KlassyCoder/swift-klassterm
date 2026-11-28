import Foundation
import os

/// The on-disk shape of the whole registry. P2: this is now the LEGACY JSON
/// IMPORT FORMAT ONLY - `LegacyProjectRegistryFile.read(at:)` decodes it,
/// and `FlightdeckSchema`'s `v1_import_legacy_json` migration is its one
/// remaining consumer. It is no longer what `ProjectRegistryStore` persists
/// day to day (that is now row-wise `ProjectRecord`s in the `project`
/// table, via `GRDBProjectRegistryStore`) - `schemaVersion` still guards
/// against importing a legacy file written by a future build's format.
/// `nonisolated`: decoded inside `LegacyProjectRegistryFile.read(at:)`, a
/// `nonisolated enum` reachable from GRDB's non-isolated migration closures
/// (`FlightdeckSchema`'s import migration) - CLAUDE.md's R5. Without this,
/// Debug compiles clean but Release's whole-module pass errors on "main
/// actor-isolated conformance of 'ProjectRegistrySnapshot' to 'Decodable'
/// cannot be used in nonisolated context" (verified: this exact warning
/// appeared in Debug before this annotation was added).
nonisolated struct ProjectRegistrySnapshot: Codable, Equatable, Sendable {
    /// The schema version this build's LEGACY IMPORT accepts. Kept at `1`
    /// permanently: this is no longer a live, growing format (P1's JSON
    /// store is gone), just the shape one archived file family has to keep
    /// decoding.
    static let supportedSchemaVersion = 1

    var schemaVersion: Int
    var projects: [ProjectRecord]
}

/// The persistence seam every call site talks to - never GRDB directly. This
/// is what made the P2 GRDB migration safe: swap the conformer
/// (`GRDBProjectRegistryStore`), not every caller.
///
/// P2: simplified from the P1 shape. `ProjectRegistryStoreLoadResult` is
/// gone - it existed only to carry a JSON file's on-disk modification date
/// forward for `JSONProjectRegistryStore`'s own foreign-write detection,
/// which GRDB's real transactions make unnecessary (`ProjectRegistry
/// .persist()`'s own doc comment says more on this). `ProjectRegistryStoreError`
/// is gone too - it named JSON-store-specific failure shapes
/// (`.corrupt(quarantinedURL:)`, `.newerSchema`, `.unwritable`) that
/// `GRDBProjectRegistryStore` does not produce; the equivalents
/// (corrupt-quarantine, newer-schema-refusal) now live one layer up, at
/// `FlightdeckDatabase.open(...)`, which runs before either registry ever
/// gets a queue to read from.
protocol ProjectRegistryStore {
    func load() throws -> ProjectRegistrySnapshot

    func save(_ snapshot: ProjectRegistrySnapshot) throws
}
