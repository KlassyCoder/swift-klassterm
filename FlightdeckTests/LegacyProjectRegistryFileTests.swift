import Foundation
import Testing
@testable import Flightdeck

/// `LegacyProjectRegistryFile` against a REAL temp directory - the read-half
/// of the deleted `ProjectRegistryStoreTests` (P2 design note D.3/matrix rows
/// 14-15), lifted out unchanged in spirit: the same corrupt/newer-schema/
/// absent decode paths `JSONProjectRegistryStore.load()` used to cover, minus
/// every write/atomic-temp-file/foreign-write/quarantine behaviour, none of
/// which exists on this type at all - `LegacyProjectRegistryFile` has NO
/// write path and NO delete path, ever (property P3). `markMigrated(at:)`'s
/// own tests are the ones that actually exercise that "no delete" contract:
/// they assert the file is RENAMED, with its original bytes intact at the
/// new name, never removed.
@Suite("LegacyProjectRegistryFile")
struct LegacyProjectRegistryFileTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-legacy-file-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `addedAt` is a whole-second epoch value deliberately: `JSONEncoder`'s
    /// `.iso8601` strategy (which the legacy format uses) drops sub-second
    /// precision, so a `Date()` constructed the normal way would make the
    /// round-trip equality assertion below fail for a reason unrelated to
    /// the property actually under test.
    private func sampleSnapshot() -> ProjectRegistrySnapshot {
        ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: [
                ProjectRecord(
                    id: UUID(),
                    folderPath: "/tmp/flightdeck-example",
                    displayName: "Example",
                    defaultBranch: "main",
                    addedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ]
        )
    }

    private func writeSnapshot(_ snapshot: ProjectRegistrySnapshot, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: url)
    }

    // MARK: - read(at:)

    /// Matrix row 8-adjacent: no legacy file at all (first launch, or an
    /// already-migrated run) is NOT an error - `nil`, not a thrown error.
    /// Fails if `read(at:)` stopped guarding `fileExists` first and instead
    /// let `Data(contentsOf:)` throw `.unreadable` for an absent file.
    @Test func readReturnsNilWhenNoFileExists() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")

        let result = try LegacyProjectRegistryFile.read(at: url)

        #expect(result == nil)
    }

    /// Fails if `read(at:)` stopped decoding the file, or dropped a field
    /// from the round trip (a change to `ProjectRecord`'s `Codable`
    /// conformance that silently drops `defaultBranch`, say).
    @Test func readDecodesAValidFileByteForByte() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")
        let snapshot = sampleSnapshot()
        try writeSnapshot(snapshot, to: url)

        let result = try LegacyProjectRegistryFile.read(at: url)

        #expect(result == snapshot)
    }

    /// Matrix row 14: a corrupt EXISTING file throws `.corrupt`, and -
    /// unlike the deleted JSON store - `read(at:)` never quarantines or
    /// renames it. Fails if `read(at:)` reverted to the old store's
    /// quarantine-before-throw behaviour, or if it silently returned `nil`
    /// instead of throwing (which would make a corrupt legacy file
    /// indistinguishable from "no file at all" and drop the user's data with
    /// no banner).
    @Test func readThrowsCorruptForInvalidJSONAndLeavesTheFileInPlace() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")
        let garbage = Data("not valid json at all".utf8)
        try garbage.write(to: url)

        do {
            _ = try LegacyProjectRegistryFile.read(at: url)
            Issue.record("expected .corrupt to be thrown")
        } catch LegacyProjectRegistryFileError.corrupt {
            // expected
        } catch {
            Issue.record("expected .corrupt, got \(error)")
        }

        // Property P3, restated for this type specifically: NEVER quarantined,
        // NEVER moved, NEVER deleted - the original bytes are still exactly
        // where they were, at the ORIGINAL path.
        #expect(FileManager.default.fileExists(atPath: url.path))
        let stillThere = try Data(contentsOf: url)
        #expect(stillThere == garbage)
    }

    /// Matrix row 15: a `schemaVersion` newer than this build understands
    /// throws `.newerSchema` rather than guessing at a partial, wrong
    /// import - same "refuse rather than corrupt" reasoning as `.corrupt`.
    /// Fails if the `snapshot.schemaVersion <=
    /// ProjectRegistrySnapshot.supportedSchemaVersion` guard were dropped or
    /// weakened.
    @Test func readThrowsNewerSchemaForAFutureSchemaVersionAndLeavesTheFileInPlace() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")
        let newerSnapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion + 1,
            projects: [ProjectRecord(folderPath: "/tmp/flightdeck-future", displayName: "From The Future")]
        )
        try writeSnapshot(newerSnapshot, to: url)

        do {
            _ = try LegacyProjectRegistryFile.read(at: url)
            Issue.record("expected .newerSchema to be thrown")
        } catch LegacyProjectRegistryFileError.newerSchema(let found, let supported) {
            #expect(found == ProjectRegistrySnapshot.supportedSchemaVersion + 1)
            #expect(supported == ProjectRegistrySnapshot.supportedSchemaVersion)
        } catch {
            Issue.record("expected .newerSchema, got \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// The data-loss regression test for an unreadable-but-INTACT file (mode
    /// change, ACL, a remounted volume). Fails if `read(at:)` stopped
    /// catching `Data(contentsOf:)`'s thrown error and wrapping it as
    /// `.unreadable`, e.g. let the raw `CocoaError` propagate uncaught
    /// instead.
    @Test func readThrowsUnreadableForAFileItCannotOpen() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")
        try writeSnapshot(sampleSnapshot(), to: url)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        do {
            _ = try LegacyProjectRegistryFile.read(at: url)
            Issue.record("expected .unreadable to be thrown")
        } catch LegacyProjectRegistryFileError.unreadable {
            // expected
        } catch {
            Issue.record("expected .unreadable, got \(error)")
        }
    }

    // MARK: - markMigrated(at:)

    /// Property P3, the derived assertion for THIS specific call site: a
    /// rename, never a delete. Fails if `markMigrated` were changed to
    /// `removeItem` after copying, or to `copyItem` without removing the
    /// original (which would leave the live path still present and get
    /// re-imported on the next launch).
    @Test func markMigratedRenamesRatherThanDeletesAndPreservesTheBytes() throws {
        let dir = makeTempDirectory()
        let url = dir.appendingPathComponent("project-registry.json")
        let snapshot = sampleSnapshot()
        try writeSnapshot(snapshot, to: url)
        let originalBytes = try Data(contentsOf: url)

        let migratedURL = try LegacyProjectRegistryFile.markMigrated(at: url)

        // The original path is free...
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // ...but the bytes exist, byte-for-byte, at the new name - proving
        // this was a RENAME (`moveItem`), not a delete-and-recreate.
        #expect(FileManager.default.fileExists(atPath: migratedURL.path))
        let migratedBytes = try Data(contentsOf: migratedURL)
        #expect(migratedBytes == originalBytes)
        // The new name follows the documented pattern, so a later launch's
        // `read(at:)` (still pointed at the ORIGINAL url) sees nothing and
        // correctly treats this as "already migrated," not "corrupt."
        #expect(migratedURL.lastPathComponent.hasPrefix("project-registry.migrated-"))
    }
}
