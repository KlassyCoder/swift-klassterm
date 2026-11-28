import Foundation
import Testing
@testable import Flightdeck

/// Regression pin for a defect that already shipped once and was caught by
/// accident: `CLIKind.displayName` returned the string literal `"STUB"` for
/// both cases through five implementation increments of the Codex CLI
/// Support slice, with no test failing, because nothing checked whether a
/// stub sentinel had reached a string literal in production code. It was
/// wired to the chooser's CLI picker before anyone noticed - see
/// `CLIKindDisplayNameTests.swift` for the value pin itself. This suite
/// guards the DEFECT CLASS: no `Flightdeck/` string literal may contain the
/// sentinel `STUB`, ever, regardless of which property it next hides in.
///
/// **Comments are excluded, deliberately.** When this suite was written, two
/// doc comments said "STUB" - in `Attention/AttentionCenter.swift` and
/// `Store/WindowStore.swift` - both prose about a P5.3 test-first stub, not
/// shipping text. Both were removed from `main` on 2026-09-22 as stale, so no
/// comment in `Flightdeck/` says it today. The exclusion stays: a test-first
/// stub is described in prose every time one is written, and a scan
/// matching raw source text would go permanently red on the next one and
/// get deleted rather than fixed. So this scan runs over
/// `LaunchWiringSourceScanTests.strippingComments`'s output, the same
/// comment stripper `FabricatedWindowIDScanTests` reuses rather than
/// duplicating, and it goes one step further than that stripper's own
/// callers: it looks ONLY inside the string-literal spans of the stripped
/// text, not at the stripped text as a whole, so an identifier or a
/// variable name that happens to contain "STUB" in ordinary code is not a
/// false positive either. Scanning literals only is the point of the test;
/// see `stubStringLiteralLines(in:)`'s self-test below for what that
/// excludes and why.
///
/// Same whole-tree-walk technique as `CandidatePathCompositionScanTests`
/// and `FabricatedWindowIDScanTests` (`#filePath` resolved back to the real
/// checkout), duplicated per this suite's own precedent of one
/// self-contained walk per scan file.
@Suite("Stub sentinel literal scan")
struct StubSentinelLiteralScanTests {

    /// Test-first checkpoint permits from the approved API Chat plan. Each
    /// path contains an inert sentinel that the implementer replaces; no
    /// existing production file is admitted.
    private static let apiChatStubPermitPaths: Set<String> = [
        "AIProviders/AIProviderEndpoint.swift",
        "AIProviders/AIProviderRegistry.swift",
        "APIChat/APIChatClient.swift",
        "APIChat/APIChatCodec.swift",
        "APIChat/BoundedURLSessionChatTransport.swift",
        "UI/APIChatPaneView.swift",
        "Workspace/PaneRuntime.swift",
    ]

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    // MARK: - The walk

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/StubSentinelLiteralScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let flightdeckDir = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: flightdeckDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(flightdeckDir.path) - the #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: flightdeckDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(flightdeckDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - The matcher: string-literal contents only

    /// 1-based line numbers of every point, INSIDE a string literal's
    /// content (never its delimiting quotes, never text outside any
    /// string), where the byte sequence `STUB` occurs, in `stripped` (i.e.
    /// already comment-free) source text.
    ///
    /// Walks the byte stream tracking whether it is inside a `"""..."""`
    /// literal, inside a `"..."` literal, or in plain code; `STUB` is only
    /// tested for while inside one of the two string states. A backslash
    /// escape's following byte is always skipped without being tested, so
    /// `\S`, `\"` and the like cannot spuriously start or interrupt a match
    /// (irrelevant for the fixed word `STUB`, which has no backslash in it,
    /// but kept for the same reason `strippingComments` keeps it: escaped
    /// quotes must never be mistaken for the literal's closing delimiter).
    /// An unterminated single-line literal ends at the newline, matching
    /// `strippingComments`' own handling of that edge.
    static func stubStringLiteralLines(in stripped: String) -> [Int] {
        let bytes = Array(stripped.utf8)
        let n = bytes.count
        let quote = UInt8(ascii: "\"")
        let backslash = UInt8(ascii: "\\")
        let newline = UInt8(ascii: "\n")
        let needle = Array("STUB".utf8)
        var found: [Int] = []
        var line = 1
        var i = 0

        func needleAt(_ pos: Int) -> Bool {
            pos + needle.count <= n && Array(bytes[pos..<(pos + needle.count)]) == needle
        }

        while i < n {
            let c = bytes[i]
            if c == quote, i + 2 < n, bytes[i + 1] == quote, bytes[i + 2] == quote {
                // Triple-quoted literal: scan its interior, tracking lines,
                // until the closing """.
                i += 3
                while i < n {
                    if bytes[i] == quote, i + 2 < n, bytes[i + 1] == quote, bytes[i + 2] == quote {
                        i += 3
                        break
                    }
                    if bytes[i] == backslash, i + 1 < n {
                        if bytes[i + 1] == newline { line += 1 }
                        i += 2
                        continue
                    }
                    if bytes[i] == newline { line += 1 }
                    if needleAt(i) { found.append(line) }
                    i += 1
                }
                continue
            }
            if c == quote {
                // Single-line literal: scan its interior until the closing
                // quote or an unescaped newline (unterminated literal).
                i += 1
                while i < n {
                    if bytes[i] == backslash, i + 1 < n { i += 2; continue }
                    if bytes[i] == quote { i += 1; break }
                    if bytes[i] == newline { line += 1; break }
                    if needleAt(i) { found.append(line) }
                    i += 1
                }
                continue
            }
            if c == newline { line += 1 }
            i += 1
        }
        return found
    }

    // MARK: - Anti-vacuity (a): the walk actually walked a non-trivial tree

    /// A scan that reads zero files, or a handful, is green forever
    /// regardless of what production code does - one of the four failure
    /// shapes this pipeline names explicitly. This asserts the walk reached
    /// a real-sized tree and, by name, the two files that are the standing
    /// proof the comment-exclusion isn't accidental: both currently say
    /// "STUB" ONLY inside a doc comment, so if the walk stopped reaching
    /// them the exclusion claim above would be untested.
    ///
    /// Production edit that makes this fail: rename `Flightdeck/` (to
    /// `Flightdeck2/`, say) without updating this suite's `#filePath`
    /// assumption - not a realistic edit, but the one this guard would
    /// actually catch.
    @Test func theScanReadsANonTrivialTreeIncludingTheKnownDocCommentMentions() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every assertion below would pass vacuously")
        #expect(files.count >= 30, "expected the whole Flightdeck/ tree, found only \(files.count) files")

        let paths = Set(files.map(\.relativePath))
        #expect(paths.contains("Attention/AttentionCenter.swift"), "the walk did not reach Attention/, a subdirectory that once carried a doc-comment STUB mention")
        #expect(paths.contains("Store/WindowStore.swift"), "the walk did not reach Store/, a subdirectory that once carried a doc-comment STUB mention")
    }

    // MARK: - Anti-vacuity (b): the matcher fires on a known positive, and only inside quotes

    /// The matcher's own self-test, over literal text rather than the real
    /// tree, so "the rule below found nothing" can never be mistaken for "no
    /// production file has a STUB literal" when the real cause is a broken
    /// matcher. Exercises exactly the two ways the matcher could quietly
    /// stop meaning anything: matching nowhere at all, or matching outside
    /// quotes (which would make the comment-exclusion claim above false,
    /// since a bare `STUB` in an un-stripped comment is "outside quotes" in
    /// exactly the same sense).
    ///
    /// No production edit makes this fail; a regression here is a defect in
    /// `stubStringLiteralLines(in:)` itself, exactly as
    /// `FabricatedWindowIDScanTests`'s equivalent self-test states for its
    /// own matcher.
    @Test func theMatcherFindsStubOnlyInsideStringLiteralContent() {
        // Known positive: a plain single-line literal.
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: #"let x = "STUB""#) == [1])

        // Known positive: STUB as a substring within a larger literal,
        // including across an interpolation - "contains", not "equals".
        #expect(!StubSentinelLiteralScanTests.stubStringLiteralLines(in: #"let x = "prefix-STUB-suffix""#).isEmpty)
        #expect(!StubSentinelLiteralScanTests.stubStringLiteralLines(in: #"let x = "\(prefix)STUB""#).isEmpty)

        // Known positive: a triple-quoted literal, and on the right line.
        let triple = "let x = \"\"\"\nline one\nSTUB\n\"\"\""
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: triple) == [3])

        // Negative: STUB as a bare identifier, never inside quotes at all.
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: "let STUBFlag = true").isEmpty)

        // Negative: STUB in a comment. Realistic only because this matcher
        // is documented to run over comment-STRIPPED text; fed raw text
        // directly (as here), a bare `// STUB` line has no quotes at all,
        // so it is a negative for the same reason the identifier case is -
        // this line exists to show the matcher does not treat `//` as an
        // opening delimiter.
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: "// STUB (P5.3 test-first): a doc comment").isEmpty)

        // Negative: one of the two former real doc-comment mentions (text kept
        // verbatim here after the source was cleaned up), run through the same
        // stripper the suite's rule uses. If the stripper or the matcher
        // regressed such that these started matching, the rule below would
        // become permanently red on lines that were never a shipping
        // sentinel, which is exactly the failure mode this file exists to
        // avoid inflicting on the next reader.
        let strippedAttention = LaunchWiringSourceScanTests.strippingComments(
            "    /// **STUB (P5.3 test-first):** declared and defaulted; `route` does not\n    func f() {}\n"
        )
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: strippedAttention).isEmpty)

        // Negative, and the sharper control: a comment containing a QUOTED
        // example of the sentinel. The doc-comment case just above happens
        // to contain no quote characters at all, which alone would make it
        // a negative regardless of whether stripping does anything - so it
        // cannot prove the comment-stripping half of the defence is
        // pulling weight. This one can: unstripped, it DOES match (sanity
        // check below), so the only thing that can make it a negative is
        // stripping actually removing the comment before the matcher runs.
        let commentWithQuotedExample = "// e.g. displayName once returned \"STUB\"\nfunc f() {}"
        #expect(!StubSentinelLiteralScanTests.stubStringLiteralLines(in: commentWithQuotedExample).isEmpty, "sanity: unstripped text with a quoted STUB in a comment should match - otherwise this control proves nothing")
        let strippedCommentWithQuotedExample = LaunchWiringSourceScanTests.strippingComments(commentWithQuotedExample)
        #expect(StubSentinelLiteralScanTests.stubStringLiteralLines(in: strippedCommentWithQuotedExample).isEmpty, "a quoted STUB example inside a comment survived stripping and was matched - the comment-exclusion defence has a gap")
    }

    // MARK: - The rule

    /// **The guard.** No string literal anywhere under `Flightdeck/` may
    /// contain the sentinel `STUB` outside the API Chat checkpoint files.
    ///
    /// Production edit that makes this fail (a literal diff, not a
    /// description) - reintroducing the exact defect that motivated this
    /// file, in a real production file:
    ///
    /// ```diff
    /// --- a/Flightdeck/Workspace/CLIKind.swift
    /// +++ b/Flightdeck/Workspace/CLIKind.swift
    /// @@
    ///          switch self {
    ///          case .claude:
    /// -            return "Claude Code"
    /// +            return "STUB"
    ///          case .codex:
    ///              return "Codex"
    ///          }
    /// ```
    ///
    /// That edit is a compiling, semantic change - `displayName` still
    /// returns a `String` for both cases - which is exactly the shape the
    /// original defect had: nothing about the type system or a build
    /// catches it, only a test that looks at the literal's content can.
    @Test func noStringLiteralUnderFlightdeckContainsTheStubSentinel() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this would pass vacuously")

        let offenders: [(path: String, lines: [Int])] = files
            .map { (path: $0.relativePath, lines: StubSentinelLiteralScanTests.stubStringLiteralLines(in: $0.stripped)) }
            .filter { !$0.lines.isEmpty && !Self.apiChatStubPermitPaths.contains($0.path) }
            .sorted { $0.path < $1.path }

        #expect(offenders.isEmpty, "STUB sentinel found inside a string literal: \(offenders.map { "\($0.path) at line(s) \($0.lines)" })")
    }
}
