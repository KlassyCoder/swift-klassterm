import Foundation
import os

/// Reads (never writes, never deletes) the legacy `project-registry.json`
/// file P1 wrote - the JSON→GRDB migration's ONLY source. This is the read
/// half of the deleted `JSONProjectRegistryStore`, lifted out unchanged in
/// spirit: the same decode-plus-newer-schema-guard logic, the same error
/// vocabulary, none of the write/atomic-temp-file/foreign-write machinery,
/// which no longer exists anywhere in this app (P2 design note P3: "the
/// legacy JSON is never deleted" - a read-only type is what makes that
/// property structural rather than merely intended).
///
/// **No write path, no delete path, ever.** `markMigrated(at:)` below is a
/// RENAME, not a delete - the file's bytes survive at a new name.
///
/// `nonisolated enum`: pure function of its arguments, called from
/// `FlightdeckSchema`'s import migration closure, which GRDB runs off
/// whatever isolation domain `DatabaseQueue` happens to use for a migration -
/// never assume MainActor here.
nonisolated enum LegacyProjectRegistryFile {
    /// Mirrors the old `JSONProjectRegistryStore.load()`'s decode path
    /// exactly, apart from NEVER quarantining a corrupt file - matrix row 14
    /// is explicit that this type must "not rename it, not quarantine it,
    /// import nothing" and let the caller (`FlightdeckSchema`'s import
    /// migration) record the migration as applied anyway and raise a banner
    /// naming the file path, so a corrupt legacy file can never wedge every
    /// future launch by being retried on every open.
    ///
    /// Returns `nil` when `url` does not exist - an ordinary, expected
    /// outcome (first launch with no legacy file, or an already-migrated
    /// run where `markMigrated(at:)` already renamed it away), not an error.
    /// Throws `LegacyProjectRegistryFileError` for a genuine problem with an
    /// EXISTING file: unreadable, corrupt JSON, or a `schemaVersion` newer
    /// than this build understands (matrix row 15 - same reasoning as row
    /// 14: refusing to guess at an unknown format is safer than importing a
    /// partial, wrong read of it).
    static func read(at url: URL, fileManager: FileManager = .default) throws -> ProjectRegistrySnapshot? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LegacyProjectRegistryFileError.unreadable("\(error)")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot: ProjectRegistrySnapshot
        do {
            snapshot = try decoder.decode(ProjectRegistrySnapshot.self, from: data)
        } catch {
            Log.store.error("LegacyProjectRegistryFile: corrupt legacy registry at \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            throw LegacyProjectRegistryFileError.corrupt("\(error)")
        }

        guard snapshot.schemaVersion <= ProjectRegistrySnapshot.supportedSchemaVersion else {
            Log.store.error("LegacyProjectRegistryFile: legacy registry schema \(snapshot.schemaVersion, privacy: .public) is newer than this build's \(ProjectRegistrySnapshot.supportedSchemaVersion, privacy: .public); refusing to import")
            throw LegacyProjectRegistryFileError.newerSchema(found: snapshot.schemaVersion, supported: ProjectRegistrySnapshot.supportedSchemaVersion)
        }

        return snapshot
    }

    /// Renames (never removes) the legacy file in place, to
    /// `project-registry.migrated-<timestamp>.json` - the SAME
    /// `moveItem`-only discipline `JSONProjectRegistryStore`'s own
    /// corrupt-quarantine used (property P3).
    ///
    /// **Cosmetic, not load-bearing** (P2 design note E.3): call this ONLY
    /// after `migrator.migrate(dbQueue)` has already returned successfully.
    /// If this call fails or the process is interrupted before it runs, the
    /// import still does not re-run on the next launch - `grdb_migrations`
    /// already recorded the import as applied, which is what actually
    /// prevents a re-import, not this rename. Do NOT move this call inside
    /// the migration's own transaction on the strength of "it would be more
    /// atomic" - a file rename cannot participate in and roll back with a
    /// SQL transaction.
    @discardableResult
    static func markMigrated(at url: URL, fileManager: FileManager = .default) throws -> URL {
        let timestamp = Self.timestampFormatter.string(from: Date())
        let migratedURL = url.deletingLastPathComponent()
            .appendingPathComponent("project-registry.migrated-\(timestamp).json")
        try fileManager.moveItem(at: url, to: migratedURL)
        return migratedURL
    }

    /// The default location of the legacy file, in the same Application
    /// Support directory `FlightdeckDatabase.defaultFileURL` uses - the same
    /// test-host redirect as every other on-disk state root in this app, so
    /// a test run never reads or renames the real user's
    /// `project-registry.json`.
    static var defaultFileURL: URL {
        FlightdeckDatabase.stateDirectory.appendingPathComponent("project-registry.json")
    }

    /// ISO8601 with colons replaced, since `:` is awkward (though not
    /// illegal) in a Finder-visible macOS filename - identical format to the
    /// one `JSONProjectRegistryStore.quarantine(suffix:move:)` used.
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS'Z'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}

/// What `LegacyProjectRegistryFile.read(at:)` throws for an EXISTING file
/// that could not be imported. Distinct from the deleted
/// `ProjectRegistryStoreError`: that type's `.corrupt` case carried a
/// `quarantinedURL` because the old JSON store always moved a bad file aside
/// before throwing - this type never does that (matrix row 14), so its
/// `.corrupt` case carries only a description, never a URL that would imply
/// something was moved.
enum LegacyProjectRegistryFileError: Error, Equatable {
    case corrupt(String)
    case newerSchema(found: Int, supported: Int)
    case unreadable(String)
}
