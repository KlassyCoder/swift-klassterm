import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 2, review finding 5 (MP-H5 below the view): what
/// VoiceOver reads in the compact header. `PaneHeaderModelTests
/// .theKindGlyphIsSpokenAsItsCLIName` pins the model's
/// `kindAccessibilityLabel`; this scan pins that the view actually speaks
/// it, and that the decorative `·` separators are not read aloud.
///
/// **The one way to satisfy it, stated for the implementer.**
/// - The kind glyph carries `.accessibilityLabel(model.kindAccessibilityLabel)`,
///   spelled exactly so, and the header's body has no
///   `.accessibilityLabel("CLI kind")`.
/// - Every `Text("·")` separator carries `.accessibilityHidden(true)` as a
///   modifier in its own chain: on the same line after the `Text("·")`,
///   or on one of the lines immediately below it that begin with `.`.
///   The header must still draw its separators this way (at least one
///   `Text("·")`), so the separator rule cannot pass on an empty set.
///
/// **Observable boundary: the source text of `CompactPaneHeader`'s type
/// body, comment-stripped.** It does not say VoiceOver's actual reading
/// order or wording; that is MP-H5.
@Suite("Compact header accessibility scan (review finding 5)")
struct CompactHeaderAccessibilityScanTests {
    static let headerFile = "UI/CompactPaneHeader.swift"
    static let separator = #"Text("·")"#
    static let hidden = ".accessibilityHidden(true)"
    static let spokenKind = ".accessibilityLabel(model.kindAccessibilityLabel)"
    static let fixedKind = #".accessibilityLabel("CLI kind")"#

    private func headerBody() throws -> String {
        // #filePath -> .../FlightdeckTests/CompactHeaderAccessibilityScanTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(Self.headerFile)
        try #require(FileManager.default.fileExists(atPath: url.path), "\(Self.headerFile) not found at \(url.path)")
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        return try #require(PaneActionSurfacesScanTests.typeBody(named: "CompactPaneHeader", in: stripped), "\(Self.headerFile) declares no top-level struct CompactPaneHeader")
    }

    /// For each `Text("·")` in `body`, whether its modifier chain (the
    /// rest of its own line, plus the consecutive following lines whose
    /// first non-blank character is `.`) contains `.accessibilityHidden(true)`.
    static func separatorChainsHidden(in body: String) -> [Bool] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [Bool] = []
        for (index, line) in lines.enumerated() {
            var remainder = Substring(line)
            while let range = remainder.range(of: separator) {
                let after = remainder[range.upperBound...]
                var chain = String(after)
                // A second separator on the same line ends this chain.
                if let next = chain.range(of: separator) {
                    chain = String(chain[..<next.lowerBound])
                } else {
                    var follow = index + 1
                    while follow < lines.count, lines[follow].drop(while: { $0 == " " || $0 == "\t" }).first == "." {
                        chain += "\n" + lines[follow]
                        follow += 1
                    }
                }
                result.append(chain.contains(hidden))
                remainder = after
            }
        }
        return result
    }

    /// The chain matcher over literal text: a hidden separator on the
    /// same line, a hidden separator on a following `.` line, and an
    /// unhidden one whose NEXT view is hidden (which must not count).
    /// Falsifying edit: let the chain run past the first line not
    /// starting with `.` (the third separator borrows the `Text("b")`
    /// view's modifier and reads hidden).
    @Test func theSeparatorChainMatcherReadsOnlyItsOwnModifiers() {
        let sample = """
            Text("·").accessibilityHidden(true)
            Text("·")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("·")
                .foregroundStyle(.secondary)
            Text("b")
                .accessibilityHidden(true)
            """
        #expect(Self.separatorChainsHidden(in: sample) == [true, true, false])
    }

    /// **Review finding 5.** The header speaks the CLI's name for the kind
    /// glyph, never the fixed "CLI kind", and hides every `·` separator.
    ///
    /// Production edit that makes it fail: keep `.accessibilityLabel("CLI
    /// kind")` on the glyph, or drop `.accessibilityHidden(true)` from any
    /// separator. **RED at f8df46a (predicted)**: the body has
    /// `.accessibilityLabel("CLI kind")`, lacks
    /// `.accessibilityLabel(model.kindAccessibilityLabel)`, and its three
    /// separators read `[false, false, false]`.
    @Test func theHeaderSpeaksTheCLINameAndHidesItsSeparators() throws {
        let body = try headerBody()

        #expect(body.contains(Self.spokenKind), "the kind glyph does not carry \(Self.spokenKind)")
        #expect(!body.contains(Self.fixedKind), "the kind glyph still says \"CLI kind\" for every pane")

        let separators = Self.separatorChainsHidden(in: body)
        try #require(!separators.isEmpty, "no \(Self.separator) in CompactPaneHeader's body; the separator rule would pass on an empty set")
        #expect(separators.allSatisfy { $0 }, "separator(s) VoiceOver would read as \"middle dot\": \(separators)")
    }
}
