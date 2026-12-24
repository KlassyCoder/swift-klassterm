import Foundation
import Testing
@testable import KlassTerm

/// **T-A2-2 (Amendment 2, safety property S5 as rewritten). KlassTerm
/// never offers the Codex choice without the hook-trust disclosure beside
/// it.**
///
/// The property is made STRUCTURAL rather than remembered: one view,
/// `UI/CLIChooser.swift`, owns the picker and the disclosure together, so
/// the choice cannot be offered without the disclosure because they are
/// one thing. That is the same preference this project states elsewhere
/// for structural over tested properties (no `branch` column, which makes
/// "membership survives a branch change" a property of the schema rather
/// than of a test).
///
/// This scan is what keeps the structure from being quietly dismantled.
/// It rests on one measured fact: `CLIKind.allCases` appears in exactly
/// one place in the whole target today, the chooser's picker `ForEach`.
/// That uniqueness is what makes "the file that offers the choice" a
/// thing a textual scan can name at all.
///
/// **What this scan cannot do, stated so it is not over-trusted.** It
/// proves the identifier `hookTrustDisclosure` is present in the file that
/// offers the choice. It does not prove the `Text` renders - an `if
/// false`, a `.hidden()`, a zero-height frame or unreadable contrast all
/// leave the identifier exactly where it is. No test in this project can
/// evaluate a SwiftUI `body`, and `KlassTermUITests` cannot run on the
/// headless build host, so that half is manual pass row 13 and nothing
/// else. **Safety property S5 must not be read as suite-enforced.**
///
/// Same whole-tree walk and comment-stripping technique as
/// `PaneCLIWriteScanTests` and `StubSentinelLiteralScanTests` (`#filePath`
/// resolved back to the real checkout, one self-contained walk per scan
/// file, reusing `LaunchWiringSourceScanTests.strippingComments`).
/// Comments are stripped for the reason those files record: this file's
/// own subject matter is discussed in prose in several doc comments, and
/// a scan matching its own documentation goes permanently red on text that
/// was never code, after which someone deletes the scan rather than fix
/// the false positive.
@Suite("CLIChooser reachability scan (safety property S5)")
struct CLIChooserReachabilityScanTests {

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    /// The one file permitted to offer the CLI choice.
    static let chooserPath = "UI/CLIChooser.swift"

    // MARK: - The walk

    private func scanKlassTermDirectory() throws -> [ScannedFile] {
        // #filePath -> .../KlassTermTests/CLIChooserReachabilityScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // KlassTermTests/
            .deletingLastPathComponent() // repo root
        let klasstermDir = repoRoot.appendingPathComponent("KlassTerm", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: klasstermDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "KlassTerm/ not found at \(klasstermDir.path) - the #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: klasstermDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(klasstermDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(klasstermDir.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - Anti-vacuity: the walk reached a real tree AND the file itself

    /// **Assertion 1 of three.** Without the second `#require` here, a
    /// renamed, moved or deleted `CLIChooser.swift` would make both
    /// assertions below pass vacuously: "exactly one file names
    /// `CLIKind.allCases`" is false rather than vacuous, but "that file
    /// also names `hookTrustDisclosure`" would be a claim about a file
    /// that no longer exists, and an empty offender set reads as green.
    ///
    /// Production edit that makes this fail: delete or rename
    /// `KlassTerm/UI/CLIChooser.swift`, or move the CLI picker back into
    /// `ProjectChooserSheet` - which is the dismantling this suite exists
    /// to catch, and it is caught here rather than below.
    ///
    /// **Expected RED at the time of writing**: `UI/CLIChooser.swift` does
    /// not exist yet; the picker still lives in `ProjectChooserSheet`.
    @Test func theScanReadsANonTrivialTreeIncludingTheChooserItself() throws {
        let files = try scanKlassTermDirectory()
        try #require(!files.isEmpty, "scanned zero files - every assertion below would pass vacuously")
        #expect(files.count >= 30, "expected the whole KlassTerm/ tree, found only \(files.count) files")

        let paths = Set(files.map(\.relativePath))
        try #require(
            paths.contains(Self.chooserPath),
            "\(Self.chooserPath) is not in the tree, so every assertion about its contents would be vacuous"
        )
    }

    // MARK: - The rule

    /// **Assertions 2 and 3 (matrix rows DS2, DS3, DS4).**
    ///
    /// 2. Exactly one scanned file names `CLIKind.allCases`, and it is
    ///    `UI/CLIChooser.swift`. This is row DS3: a second CLI picker
    ///    added anywhere else (a "New Pane > Codex" menu item, a
    ///    preferences pane) would offer Codex with no disclosure beside
    ///    it. **This assertion is meaningful from the first commit rather
    ///    than aspirational** - the token appears in exactly one file
    ///    today already (`ProjectChooserSheet.swift`'s picker `ForEach`),
    ///    so the only thing that changes is WHICH file.
    /// 3. That same file names `hookTrustDisclosure`. This is rows DS2 and
    ///    DS4: the disclosure shipping as a constant no view reads is the
    ///    exact class that has already shipped twice in this slice, and
    ///    deleting the `Text` while leaving the constant in `CLIKind`
    ///    takes the identifier out of this file.
    ///
    /// **Production edit that makes this fail** - a compiling, semantic
    /// change, which is why a textual scan is needed at all:
    ///
    /// ```diff
    /// --- a/KlassTerm/UI/CLIChooser.swift
    /// +++ b/KlassTerm/UI/CLIChooser.swift
    /// @@ var body: some View
    ///          }
    /// -        if let disclosure = selection.hookTrustDisclosure {
    /// -            Text(disclosure)
    /// -                .font(.caption)
    /// -                .foregroundStyle(.secondary)
    /// -                .fixedSize(horizontal: false, vertical: true)
    /// -        }
    /// ```
    ///
    /// The flag keeps being emitted, the constant keeps existing, nothing
    /// else reddens, and no user is told anything. That is the whole
    /// reason this scan is here rather than a value test on the constant.
    ///
    /// **Expected RED at the time of writing**: `CLIKind.allCases` is in
    /// `UI/ProjectChooserSheet.swift`, not `UI/CLIChooser.swift`, and
    /// `hookTrustDisclosure` exists nowhere in the tree.
    @Test func theOneViewThatOffersTheCLIChoiceAlsoNamesTheDisclosure() throws {
        let files = try scanKlassTermDirectory()
        try #require(!files.isEmpty, "scanned zero files - this would pass vacuously")

        let offering = files.filter { $0.stripped.contains("CLIKind.allCases") }.map(\.relativePath)
        #expect(
            offering == [Self.chooserPath],
            "exactly one file may offer the CLI choice, and it must be the one that owns the hook-trust disclosure. Files naming CLIKind.allCases: \(offering)"
        )

        let chooser = try #require(
            files.first { $0.relativePath == Self.chooserPath },
            "\(Self.chooserPath) was not scanned, so the disclosure assertion below would be vacuous"
        )
        #expect(
            chooser.stripped.contains("hookTrustDisclosure"),
            "\(Self.chooserPath) offers the Codex choice and does not read the hook-trust disclosure, so a user picking Codex is told nothing about the flag their pane will launch with"
        )
    }

    // MARK: - Hermes row U-2: the capability disclosure renders in the chooser's body

    /// True when `body` holds `if let <name> = selection.<property> {`
    /// followed directly by `Text(<name>)`, or a direct
    /// `Text(selection.<property>`. The combined spelling is pinned (profile
    /// section 13): the identifier merely appearing somewhere in the file,
    /// for example in `NewPaneType`'s own declaration below `body`, must not
    /// satisfy it.
    static func bodyRendersInText(_ property: String, in body: String) throws -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: property)
        let bound = try NSRegularExpression(pattern: #"if let (\w+) = selection\."# + escaped + #"\s*\{\s*Text\(\1\)"#)
        let direct = try NSRegularExpression(pattern: #"Text\(\s*selection\."# + escaped)
        let range = NSRange(body.startIndex..., in: body)
        return bound.firstMatch(in: body, range: range) != nil || direct.firstMatch(in: body, range: range) != nil
    }

    /// **Hermes row U-2.** The one view that offers the CLI choice renders
    /// `selection.capabilityLimitsDisclosure` in a `Text` inside its own
    /// `body`, alongside the hook-trust disclosure, so the Hermes choice is
    /// never offered without saying what Hermes panes lack.
    ///
    /// The body is sliced from `var body: some View` to the
    /// `NewPaneType` declaration, so `NewPaneType`'s own
    /// `capabilityLimitsDisclosure` property cannot satisfy the scan.
    /// Vacuity guard and paired positive: the same matcher must find the
    /// existing `hookTrustDisclosure` rendering in the same slice.
    ///
    /// What this cannot prove: that the `Text` is visible (same limit as
    /// the scan above; manual).
    ///
    /// Production edit that makes this fail: add the property to
    /// `NewPaneType` and `CLIKind` but never render it in `CLIChooser.body`.
    /// **Predicted RED**: the stub adds the property and no `Text`.
    @Test func theChooserBodyRendersTheCapabilityLimitsDisclosure() throws {
        let files = try scanKlassTermDirectory()
        let chooser = try #require(
            files.first { $0.relativePath == Self.chooserPath },
            "\(Self.chooserPath) was not scanned, so this scan would be vacuous"
        )
        let bodyStart = try #require(chooser.stripped.range(of: "var body: some View"), "vacuity guard: CLIChooser has no body to scan")
        let afterBody = chooser.stripped[bodyStart.upperBound...]
        let bodyEnd = try #require(afterBody.range(of: "enum NewPaneType"), "vacuity guard: the NewPaneType declaration that bounds the body slice is gone")
        let body = String(afterBody[..<bodyEnd.lowerBound])
        try #require(!body.isEmpty, "vacuity guard: the body slice is empty")

        try #require(
            try Self.bodyRendersInText("hookTrustDisclosure", in: body),
            "paired positive: the matcher does not find the existing hook-trust disclosure Text, so it cannot be trusted to find the new one"
        )
        #expect(
            try Self.bodyRendersInText("capabilityLimitsDisclosure", in: body),
            "CLIChooser.body does not render selection.capabilityLimitsDisclosure in a Text, so a user picking Hermes Agent is not told what its panes lack"
        )
    }
}
