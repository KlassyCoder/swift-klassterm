import Foundation
import Testing
@testable import Flightdeck

/// P4b-1 property D4: the three disk-cleanup columns
/// (`derivedDataRemoved`, `launchServicesUnregistered`,
/// `derivedDataMatchCount`) are a RECORD, never a work queue. No file under
/// `Flightdeck/Worktree/` may READ any of these three properties off a
/// `WorktreeRecord` to decide whether to RUN the disk cleanup step -
/// idempotence comes from re-deriving the DerivedData match set fresh from
/// the world (`DerivedDataSweeper.freeze`), every time, never from a flag
/// on the row.
///
/// **Matches DOT-PREFIXED member access (`.derivedDataRemoved`, etc.),
/// never the bare column name.** `WorktreeTeardownCoordinator.runSteps`
/// legitimately WRITES all three every run, via
/// `worktrees.updateDiskCleanupFlags(worktreeID:derivedDataRemoved:
/// launchServicesUnregistered:derivedDataMatchCount:)` - that call's own
/// keyword ARGUMENT LABELS are spelled identically to the column names
/// (this schema's own convention: column names match Swift property names
/// exactly), so a bare-substring scan would misfire on the one legitimate
/// write this whole feature exists to perform. A leading `.` is what
/// distinguishes "read `record.derivedDataRemoved`" (a work-queue gate,
/// forbidden) from "write `derivedDataRemoved:` as an argument label"
/// (this feature's only legitimate use, never forbidden).
///
/// Same whole-tree-walk technique as `DeleteCallSiteScanTests`/
/// `TeardownAuthorizationConstructionScanTests` (`#filePath` resolved back
/// to the real checkout, not a second independent traversal mechanism) -
/// duplicated rather than shared, matching this suite's own existing
/// precedent of one small, self-contained walk per scan file.
@Suite("Disk cleanup flags are not a work queue")
struct DiskCleanupFlagsAreNotAWorkQueueTests {
    private static let columnNames = ["derivedDataRemoved", "launchServicesUnregistered", "derivedDataMatchCount"]
    private static let memberAccessPatterns = columnNames.map { "." + $0 }

    private struct ScannedFile {
        let relativePath: String
        let url: URL
        let contents: String
    }

    /// Walks `Flightdeck/` (resolved from `#filePath`), reading every
    /// `.swift` file's text ONCE - every test below re-derives its answer
    /// from THIS one walk's result.
    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/DiskCleanupFlagsAreNotAWorkQueueTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let flightdeckDir = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: flightdeckDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(flightdeckDir.path) - #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: flightdeckDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(flightdeckDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let contents = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, url: url, contents: contents))
        }
        return results
    }

    /// Anti-vacuity: the scan must genuinely find `Worktree/` files, or the
    /// property below would pass vacuously - nothing to check.
    @Test func theScanFindsWorktreeFiles() throws {
        let files = try scanFlightdeckDirectory()
        let worktreeFiles = files.filter { $0.relativePath.hasPrefix("Worktree/") }
        #expect(!worktreeFiles.isEmpty, "scanned zero Worktree/ files - the guard below would pass vacuously")
    }

    /// Anti-vacuity's second half: the three column-name tokens must
    /// genuinely appear SOMEWHERE under `Flightdeck/` (they do - on
    /// `WorktreeRecord`'s own properties, in `WorktreeStore`/
    /// `WorktreeRegistry`'s mutation methods, and in `WorktreesSheet`'s
    /// display code) - proving the tokens searched for are real, not typos
    /// that would make the property below pass by matching nothing at all.
    @Test func theColumnNamesAppearSomewhereUnderFlightdeck() throws {
        let files = try scanFlightdeckDirectory()
        let allContents = files.map(\.contents).joined()
        for columnName in Self.columnNames {
            #expect(allContents.contains(columnName), "expected \(columnName) to appear somewhere under Flightdeck/ - the token searched for may be a typo")
        }
    }

    /// **The actual property (D4).** Falsifying edit: in
    /// `WorktreeTeardownCoordinator.runSteps`, gate the disk cleanup block
    /// on `!record.derivedDataRemoved` (mirroring the OLD `!record
    /// .gitRemoved` gate the git step still legitimately uses) - this
    /// reddens naming `Worktree/WorktreeTeardownCoordinator.swift`, since
    /// that file would then contain a dot-prefixed read of one of the
    /// three properties.
    @Test func noFileUnderWorktreeReadsAnyOfTheThreePropertiesOffAWorktreeRecord() throws {
        let files = try scanFlightdeckDirectory()
        let worktreeFiles = files.filter { $0.relativePath.hasPrefix("Worktree/") }
        try #require(!worktreeFiles.isEmpty, "scanned zero Worktree/ files - this guard would pass vacuously")

        var offenders: [String: [String]] = [:]
        for file in worktreeFiles {
            let matchedPatterns = Self.memberAccessPatterns.filter { file.contents.contains($0) }
            if !matchedPatterns.isEmpty {
                offenders[file.relativePath] = matchedPatterns
            }
        }
        #expect(offenders.isEmpty, "file(s) under Flightdeck/Worktree/ read a disk-cleanup property off a WorktreeRecord, which must never happen to decide whether to run the disk step: \(offenders)")
    }
}
