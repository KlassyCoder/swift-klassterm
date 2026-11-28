import Foundation
import Testing
@testable import Flightdeck

/// P4a amendment section A.5 / P5b, restated: "Every `TeardownAuthorization`
/// is constructed inside a SwiftUI button action belonging to a
/// confirmation whose rendered message carried the count that authorization
/// holds." The derived enforcement point: every `TeardownAuthorization(`
/// construction anywhere under `Flightdeck/` must be in
/// `Flightdeck/UI/WorktreeTeardownConfirmation.swift` - the ONE file
/// holding the ONE teardown sheet (pane-close, sheet-initiated, and the
/// row 22 reconfirmation are one prompt type since the async-teardown-
/// prompt slice merged the P4a amendment section A.4 dialog into it).
///
/// **Opus review finding F10.** Confirmed correct today: exactly ONE
/// construction site, `actions(for:now:)` in
/// `WorktreeTeardownConfirmation.swift` - the SP-2 gate through which
/// `.pending` yields no authorization. (At P4a there were two, both in
/// this file; the A.4 re-confirmation's own site went with the merge.) A
/// second site appearing anywhere is exactly the drift this scan exists
/// to catch.
///
/// Same whole-tree-walk technique as `DeleteCallSiteScanTests` (`#filePath`
/// resolved back to the real checkout, not a second independent traversal
/// mechanism) - duplicated rather than shared, matching this suite's own
/// existing precedent of one small, self-contained walk per scan file
/// (`AttentionSourceScanTests`, `StoreSourceScanTests`,
/// `DeleteCallSiteScanTests` each carry their own).
///
/// **Stated limitation, per F10's own instruction rather than attempting a
/// scan that cannot be made honest:** this only matches the literal
/// `TeardownAuthorization(` spelling, never the `.init(` shorthand
/// (`WorktreeTeardownCoordinator.TeardownAuthorization.init(...)` or a
/// context-inferred bare `.init(...)`). A whole-tree text scan cannot
/// distinguish a `TeardownAuthorization.init(` shorthand from any OTHER
/// type's `.init(` call without actually parsing Swift - `.init(` alone
/// appears throughout this codebase for unrelated types, so matching the
/// bare token would be all false positives, not a tightened check. Both
/// real construction sites today use the full name, never `.init(` -
/// verified by grep before writing this file - so this gap is currently
/// theoretical, not live; if a future author reaches for `.init(` for this
/// type specifically, this scan will not catch it, and that is a known,
/// accepted gap rather than an oversight.
@Suite("TeardownAuthorization construction-site scan")
struct TeardownAuthorizationConstructionScanTests {
    static let allowedFile = "UI/WorktreeTeardownConfirmation.swift"

    private func scanFlightdeckDirectory() throws -> [(relativePath: String, containsConstruction: Bool)] {
        // #filePath -> .../FlightdeckTests/TeardownAuthorizationConstructionScanTests.swift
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

        var results: [(relativePath: String, containsConstruction: Bool)] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let contents = try String(contentsOf: url, encoding: .utf8)
            results.append((relativePath, contents.contains("TeardownAuthorization(")))
        }
        return results
    }

    /// Anti-vacuity: fails loudly if the walk finds nothing at all, or
    /// stops finding the one known, real construction site - either would
    /// make the guard below pass vacuously.
    @Test func theScanFindsTheKnownConstructionSite() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - the guard below would pass vacuously")

        let constructionSites = files.filter(\.containsConstruction).map(\.relativePath)
        #expect(!constructionSites.isEmpty, "expected at least one TeardownAuthorization( construction site")
        #expect(constructionSites.contains(Self.allowedFile))
    }

    /// Review finding 3, anti-stale-walk companion to
    /// `theScanFindsTheKnownConstructionSite` above (mirrors
    /// `DeleteCallSiteScanTests.theScanCoversEveryFolderUnderFlightdeck`).
    /// `allowedFile` sits INSIDE `UI/`, the one allowed directory - so
    /// without this test, if the walk ever silently stopped descending
    /// into folders OTHER than `UI/`, both tests here would stay green
    /// while the scan enforced nothing: every real construction site would
    /// happen to be found (it is IN `UI/`), and nothing outside `UI/` would
    /// ever be checked at all. Falsifying edit: swap the recursive
    /// `FileManager.enumerator` in `scanFlightdeckDirectory()` for a
    /// single, non-recursive `contentsOfDirectory` call, or narrow it to
    /// only descend into `UI/` - this test would go red the moment a
    /// SIBLING folder's own `TeardownAuthorization(` construction (or lack
    /// of one) stopped being visible to the scan at all.
    @Test func theScanCoversEveryFolderUnderFlightdeck() throws {
        let files = try scanFlightdeckDirectory()
        let topLevelFolders = Set(files.compactMap { file -> String? in
            let components = file.relativePath.split(separator: "/")
            guard components.count > 1 else { return nil }
            return String(components[0])
        })
        let expected: Set<String> = ["App", "Attention", "Session", "Store", "Support", "Terminal", "UI", "Workspace", "Worktree"]
        let missing = expected.subtracting(topLevelFolders)
        #expect(missing.isEmpty, "the scan never descended into: \(missing) - #filePath layout assumption, or the enumerator itself, is stale")
    }

    // MARK: - AM-P18: K8's join does not depend on a wall clock

    /// The one file this case reads, a SIBLING of this scan file under
    /// `FlightdeckTests/` - resolved from `#filePath` the same way the
    /// walk above resolves `Flightdeck/`, and `#require`d to exist so a
    /// rename reads as a stale layout assumption, never as a vacuous pass.
    private static let k8File = "PaneWorkspaceDiskCleanupWiringTests.swift"
    private static let k8TestName = "theFreezeAndSizeMeasurementDoNotStarveTheMainActor"

    /// The comment-stripped body of K8, brace-matched from the `@Test`
    /// function's opening brace; `raw` is the same region unstripped, so
    /// the premise "the stripper had prose to remove" can be checked.
    private func k8Body() throws -> (stripped: String, raw: String) {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .appendingPathComponent(Self.k8File)
        try #require(FileManager.default.fileExists(atPath: url.path), "\(Self.k8File) not found beside this scan file - #filePath layout assumption is stale, or K8 moved")
        let raw = try String(contentsOf: url, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)

        func body(in text: String) throws -> String {
            let signature = "func \(Self.k8TestName)("
            let funcRange = try #require(text.range(of: signature), "\(Self.k8TestName) not found in \(Self.k8File)")
            let open = try #require(text.range(of: "{", range: funcRange.upperBound..<text.endIndex), "no body brace after \(Self.k8TestName)")
            var depth = 0
            var index = open.lowerBound
            while index < text.endIndex {
                let c = text[index]
                if c == "{" { depth += 1 }
                if c == "}" {
                    depth -= 1
                    if depth == 0 { return String(text[open.upperBound..<index]) }
                }
                index = text.index(after: index)
            }
            Issue.record("\(Self.k8TestName)'s body never closed - brace matching ran off the end of the file")
            return ""
        }
        // The doc comment precedes the signature, so the RAW region is
        // widened back to the start of that comment block to include it.
        let rawBody = try body(in: raw)
        let rawSignature = try #require(raw.range(of: "func \(Self.k8TestName)("))
        let rawHead = String(raw[..<rawSignature.lowerBound])
        let commentStart = rawHead.range(of: "\n\n", options: .backwards)?.upperBound ?? rawHead.startIndex
        return (stripped: try body(in: stripped), raw: String(rawHead[commentStart...]) + rawBody)
    }

    /// **AM-P18 (P5.3 amendment 1, AM-11). A TRIPWIRE, not semantic
    /// enforcement.** K8 (`theFreezeAndSizeMeasurementDoNotStarveTheMainActor`)
    /// joins its probe through `awaitCurrentTeardownProbeForTesting()`,
    /// the deterministic join on the probe's own tracked `Task`, and never
    /// through `awaitTeardownPromptResolution()`, the 5 s polled ceiling
    /// whose interaction with K8's tight main-actor ping loop and real
    /// 4,000-file walk is what made K8 flake (2 red in 5 at `f93d985`).
    /// "This test is not flaky" cannot be asserted from inside the suite;
    /// the honest observable boundary is source text, and this case sees
    /// exactly that: the comment-stripped body of the one function, blind
    /// to a wall clock reintroduced under another name or through a helper
    /// K8 calls. The real acceptance gate is empirical (10 consecutive
    /// green runs of the focused tests).
    ///
    /// Comment-stripped on purpose: K8's own doc comment names the retired
    /// helper in prose to explain why it left, and the premise check below
    /// proves the stripper actually had that prose to remove, so the
    /// negative half cannot pass because the stripper silently returned an
    /// empty string. Brace matching does not model braces inside string
    /// literals; K8's body has none today, and a false match there could
    /// only shorten the body (a visible red), never lengthen it.
    ///
    /// Test edit that makes it fail: reintroduce
    /// `awaitTeardownPromptResolution` into K8's body (the amendment's own
    /// named falsification), or remove the `awaitCurrentTeardownProbeForTesting`
    /// call. Production edit that makes it fail: none - it reads a test
    /// file, which is what makes it a tripwire.
    @Test func k8JoinsTheProbeTaskAndNeverPollsTheWallClockCeiling() throws {
        let (body, raw) = try k8Body()
        try #require(!body.isEmpty, "K8's stripped body is empty - the stripper or the brace matcher is broken, and both assertions below would be meaningless")
        // Premise: the stripper had real prose to remove. K8's doc comment
        // names the retired helper; the code must not.
        try #require(raw.contains("awaitTeardownPromptResolution"), "K8's doc comment no longer mentions awaitTeardownPromptResolution in prose - the negative below would not be proving the stripper did anything")

        #expect(body.contains("awaitCurrentTeardownProbeForTesting("), "K8 no longer joins the probe through awaitCurrentTeardownProbeForTesting() - its wait has lost its deterministic join")
        #expect(!body.contains("awaitTeardownPromptResolution"), "K8 polls awaitTeardownPromptResolution again - the 5 s wall-clock ceiling AM-11 moved this one test off, and the flake it caused, are back")
    }

    /// The actual property. Falsifying edit: construct a
    /// `WorktreeTeardownCoordinator.TeardownAuthorization(...)` anywhere
    /// else under `Flightdeck/` - e.g. inside `WorktreeReconciler.swift`,
    /// P4a amendment section A.5's own named falsification. This reddens
    /// naming that file.
    @Test func everyTeardownAuthorizationConstructionSiteIsInTheConfirmationFile() throws {
        let files = try scanFlightdeckDirectory()
        let found = Set(files.filter(\.containsConstruction).map(\.relativePath))

        let unexpectedSites = found.subtracting([Self.allowedFile])
        #expect(unexpectedSites.isEmpty, "TeardownAuthorization( constructed outside \(Self.allowedFile): \(unexpectedSites)")
        #expect(found.contains(Self.allowedFile), "the one expected construction site is missing - the scan itself may be broken")
    }
}
