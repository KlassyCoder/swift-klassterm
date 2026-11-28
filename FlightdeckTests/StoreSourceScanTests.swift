import Foundation
import Testing
@testable import Flightdeck

/// Property P3's directory-existence smoke test only, as of the P4a
/// amendment's section E.4. The actual "nothing in `Flightdeck/Store/`
/// deletes" DERIVED source-scan guard - the property that used to live in
/// THIS file - now lives in `DeleteCallSiteScanTests.swift`, as a filter
/// over that file's own single whole-tree walk, rather than a second,
/// independent directory scan here that could silently drift out of step
/// with the whole-tree one as new top-level folders are added (the amendment's
/// own example: `Attention/` did not exist when the first per-directory scan
/// was written). See that file's header for the falsifying edit and the
/// full non-vacuity/folder-coverage discipline.
///
/// This test resolves `Flightdeck/Store/` at RUNTIME from `#filePath`
/// (this test file's own path, two directories up from `FlightdeckTests/`
/// to the repo root, then into `Flightdeck/Store`) rather than a path baked
/// in as a string literal disconnected from where the test actually runs -
/// under `xcodebuild test`, `#filePath` is the real absolute source path on
/// the machine that compiled it, which is exactly the checkout this scan
/// needs to audit.
@Suite("Store/ source scan")
struct StoreSourceScanTests {
    private func storeDirectoryURL() throws -> URL {
        // #filePath -> .../FlightdeckTests/StoreSourceScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let storeDir = repoRoot.appendingPathComponent("Flightdeck/Store", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: storeDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/Store not found at \(storeDir.path) - #filePath layout assumption is stale")
        return storeDir
    }

    /// Rule 4 of the four failure shapes this task calls out by name: "the
    /// scanner that scans nothing." Fails (loudly, via `#require`) if the
    /// directory-resolution logic above ever silently found zero files -
    /// which would make the real guard below pass VACUOUSLY, proving
    /// nothing, on every future run.
    @Test func scanFindsAtLeastTheFilesKnownToExistInStore() throws {
        let storeDir = try storeDirectoryURL()
        let swiftFiles = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)
            .filter { $0.hasSuffix(".swift") }
        #expect(swiftFiles.count >= 6, "expected at least the 6 known Store/ files (5 pre-P4 plus WorktreeStore.swift), found \(swiftFiles.count): \(swiftFiles)")
        // Positive, specific proof - not just a count - that this really is
        // the Store/ directory the plan describes.
        #expect(swiftFiles.contains("FlightdeckSchema.swift"))
        #expect(swiftFiles.contains("LegacyProjectRegistryFile.swift"))
        #expect(swiftFiles.contains("WorktreeStore.swift")) // added at P4
    }

    /// **The real "nothing in Store/ deletes" guard has moved.**
    /// `DeleteCallSiteScanTests.noFileInStoreCallsRemoveItemOrTrashItem` now
    /// carries this property, as a FILTER over the one whole-tree scan that
    /// file already runs (E.4 of the P4a amendment), rather than a second,
    /// independent directory walk here that could drift out of step with
    /// the whole-tree one. This suite keeps only the directory-existence
    /// smoke test above; the two tests that used to live here
    /// (`theTightenedMatchStillFindsARealRemoveItemCall`,
    /// `theTightenedMatchIgnoresACommentNamingTheMethodWithoutCallingIt`)
    /// asserted `String.contains` against string LITERALS declared in their
    /// own test bodies - they tested `Foundation`, not this codebase, and
    /// are gone rather than replaced; the real property they reached for is
    /// what `DeleteCallSiteScanTests` verifies against real source text.
}
