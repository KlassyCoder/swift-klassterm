import Foundation
import Testing
@testable import Flightdeck

/// **Safety property S2's missing half: nothing in production may write a
/// pane's `cli` after the pane exists.**
///
/// S2 says a pane's CLI is fixed for the pane's whole life, and the reason
/// is concrete rather than tidy: `pane.claudeSessionId` holds whichever
/// CLI's session id `cli` names, so flipping `cli` hands a Codex UUIDv7 to
/// `claude --resume`, which is a silent wrong-conversation resume rather
/// than a failure. `CLIKind.swift`'s own header says exactly this.
///
/// The plan asserted S2 as a source scan for `SET cli` and `cli =` outside
/// `PaneRecord.init`, and that scan was never written. Nothing else stands
/// in for it: `PaneRecord.cli` is `var`, and it must be - GRDB's
/// `PersistableRecord` machinery and the store's fetch-mutate-update paths
/// need a settable property - so `pane.cli = .claude` compiles anywhere in
/// `Flightdeck/` and no type-level rule objects.
///
/// **What this scan does and does not reach.** It catches an EXPLICIT write
/// - a Swift assignment to a `cli` property, or a SQL `SET cli` in a string
/// literal. It does NOT catch the implicit one, which is a whole-record
/// `update(db)` re-encoding a row whose `cli` was decoded tolerantly; that
/// is a defect of the encode round trip and no textual rule can see it.
/// `PaneCLIPreservationTests` is what covers that half, and the two are
/// deliberately complementary rather than overlapping.
///
/// **The permitted form is exactly one statement: `self.cli = cli`.** Both
/// occurrences today are an initializer copying its own parameter into its
/// own stored property (`Workspace/PaneRecord.swift` and
/// `Session/PaneSession.swift`), which by construction cannot change an
/// existing pane's CLI - there is no existing pane yet. The allowance is
/// written as a whole-statement equality rather than as a per-file
/// exemption, so a file on the list cannot later grow a real mutation and
/// stay quiet.
///
/// **The allowance is deliberately narrow, including against the fix that
/// prompted this file.** The defect `PaneCLIPreservationTests` demonstrates
/// is fixed by writing only the columns an operation changes
/// (`UPDATE pane SET ordinal = ? WHERE id = ?`), which touches no `cli` at
/// all and needs no allowance here. The other shape of fix - let the repair
/// happen and then write the original value back with
/// `UPDATE pane SET cli = ?` - is deliberately NOT pre-permitted: it is the
/// shape that reintroduces a live `cli` write into the store, which is the
/// exact thing S2 exists to forbid. If an implementer concludes they need
/// it, this scan going red is the intended prompt to argue for it in the
/// open and widen the allowance explicitly, not a false positive to route
/// around.
///
/// Same whole-tree walk and comment-stripping technique as
/// `StubSentinelLiteralScanTests` and `FabricatedWindowIDScanTests`
/// (`#filePath` resolved back to the real checkout, one self-contained walk
/// per scan file, reusing `LaunchWiringSourceScanTests.strippingComments`).
@Suite("pane.cli write scan (safety property S2)")
struct PaneCLIWriteScanTests {

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private struct Hit: Equatable, CustomStringConvertible {
        let path: String
        let line: Int
        let text: String

        var description: String { "\(path):\(line): \(text)" }
    }

    // MARK: - The walk

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/PaneCLIWriteScanTests.swift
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

    // MARK: - Matcher A: a Swift assignment to a `cli` property

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || byte == UInt8(ascii: "_")
    }

    /// 1-based line numbers, with the trimmed line text, of every line in
    /// comment-free source where the identifier `cli` is followed (after
    /// only spaces and tabs) by a single `=`.
    ///
    /// The rules and what each one buys:
    ///
    /// - The `cli` token must not be preceded by an identifier byte, so
    ///   `someCli` and `xcli` are not matches. It MAY be preceded by `.`,
    ///   which is the member-access case this scan is chiefly about.
    /// - Only spaces and tabs are skipped between `cli` and the `=`, so
    ///   `cli: CLIKind` (a declaration or a labelled argument) and
    ///   `session.cli,` (a read) do not match, and neither does
    ///   `cliPicker` - the byte after `cli` there is a letter, not a space
    ///   or an `=`.
    /// - The byte after the `=` must not be another `=`, which rules out
    ///   `cli == .codex`. `cli != x` is ruled out for free: the first
    ///   non-space byte after `cli` is `!`, not `=`. Every compound
    ///   assignment (`+=`, `|=`, ...) is ruled out the same way.
    ///
    /// **Line-scoped, and that is a stated limit rather than an oversight.**
    /// An assignment split as `pane.cli` on one line and `= .claude` on the
    /// next is invisible to this matcher. Swift permits it; nothing in this
    /// codebase writes that way, and a byte-stream matcher that crossed
    /// newlines would start matching across unrelated statements. The limit
    /// is recorded here so the next reader knows it is a known hole and not
    /// a claim of completeness.
    static func cliAssignmentLines(in stripped: String) -> [(line: Int, text: String)] {
        var results: [(line: Int, text: String)] = []
        let needle = Array("cli".utf8)
        for (index, lineSlice) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(lineSlice)
            let bytes = Array(line.utf8)
            let count = bytes.count
            var position = 0
            var matched = false
            while position + needle.count <= count {
                guard Array(bytes[position..<(position + needle.count)]) == needle else {
                    position += 1
                    continue
                }
                let precededByIdentifier = position > 0 && isIdentifierByte(bytes[position - 1])
                if precededByIdentifier {
                    position += 1
                    continue
                }
                var after = position + needle.count
                while after < count, bytes[after] == UInt8(ascii: " ") || bytes[after] == UInt8(ascii: "\t") {
                    after += 1
                }
                let isSingleEquals = after < count
                    && bytes[after] == UInt8(ascii: "=")
                    && !(after + 1 < count && bytes[after + 1] == UInt8(ascii: "="))
                if isSingleEquals {
                    matched = true
                    break
                }
                position += 1
            }
            if matched {
                results.append((line: index + 1, text: line.trimmingCharacters(in: .whitespaces)))
            }
        }
        return results
    }

    /// The one permitted assignment form: an initializer copying its own
    /// parameter into its own stored property.
    static func isPermittedCLIAssignment(_ trimmedLine: String) -> Bool {
        trimmedLine == "self.cli = cli"
    }

    // MARK: - Matcher B: a SQL `SET cli`

    /// 1-based line numbers, with the trimmed line text, of every line in
    /// comment-free source containing a SQL `SET` applied to `cli`, matched
    /// case-insensitively and with any run of whitespace between the two
    /// words.
    ///
    /// Both words are word-bounded, which is what keeps `offset cli` (whose
    /// tail is `set`) and `SET clientId` off the list. `SET claudeSessionId`
    /// - a real statement in `GRDBWorkstreamStore` - does not contain the
    /// substring `cli` at all, but the boundary rule is what makes that a
    /// property of the matcher rather than a coincidence of that column's
    /// spelling.
    static func sqlSetCLILines(in stripped: String) -> [(line: Int, text: String)] {
        var results: [(line: Int, text: String)] = []
        for (index, lineSlice) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(lineSlice)
            let lowered = Array(line.lowercased().utf8)
            let count = lowered.count
            let set = Array("set".utf8)
            let cli = Array("cli".utf8)
            var position = 0
            var matched = false
            while position + set.count <= count {
                guard Array(lowered[position..<(position + set.count)]) == set else {
                    position += 1
                    continue
                }
                let precededByIdentifier = position > 0 && isIdentifierByte(lowered[position - 1])
                if precededByIdentifier {
                    position += 1
                    continue
                }
                var after = position + set.count
                var sawWhitespace = false
                while after < count, lowered[after] == UInt8(ascii: " ") || lowered[after] == UInt8(ascii: "\t") {
                    sawWhitespace = true
                    after += 1
                }
                if sawWhitespace,
                   after + cli.count <= count,
                   Array(lowered[after..<(after + cli.count)]) == cli,
                   !(after + cli.count < count && isIdentifierByte(lowered[after + cli.count])) {
                    matched = true
                    break
                }
                position += 1
            }
            if matched {
                results.append((line: index + 1, text: line.trimmingCharacters(in: .whitespaces)))
            }
        }
        return results
    }

    // MARK: - Anti-vacuity (a): the walk reached a real tree, and the real sites

    /// A scan that reads nothing is green forever. This asserts the walk
    /// reached a whole-tree-sized file set and, by name, the three files
    /// this suite's claims are actually about: the two that legitimately
    /// assign `cli` in an initializer, and the store whose write paths are
    /// the ones S2 is protecting.
    ///
    /// Production edit that makes this fail: rename `Flightdeck/` without
    /// updating this suite's `#filePath` assumption, or move `PaneRecord` /
    /// `PaneSession` / `WorkstreamStore` out of the folders named here
    /// without updating this list - in which case the "the matcher fired on
    /// the real tree" guarantee below would have quietly stopped holding.
    @Test func theScanReadsANonTrivialTreeIncludingTheFilesThatAssignCli() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every assertion below would pass vacuously")
        #expect(files.count >= 30, "expected the whole Flightdeck/ tree, found only \(files.count) files")

        let paths = Set(files.map(\.relativePath))
        #expect(paths.contains("Workspace/PaneRecord.swift"), "the walk did not reach the record that owns the cli column")
        #expect(paths.contains("Session/PaneSession.swift"), "the walk did not reach the session that carries the pane's CLI")
        #expect(paths.contains("Store/WorkstreamStore.swift"), "the walk did not reach the store whose write paths S2 constrains")
    }

    // MARK: - Anti-vacuity (b): both matchers fire on known positives

    /// The assignment matcher's self-test, over literal text, so that
    /// "no offenders" can never be mistaken for "no production file writes
    /// `cli`" when the real cause is a matcher that matches nothing.
    ///
    /// Every negative here is a real line shape from this codebase:
    /// `cli: session.cli` is `PaneRowView`, `var cli: CLIKind` is
    /// `PaneRecord`, `cli: CLIKind = .claude` is `PaneRecord.init`'s
    /// parameter default, and `private var cliPicker` is
    /// `ProjectChooserSheet`. Each would be a false positive that got this
    /// file deleted rather than fixed.
    ///
    /// No production edit makes this fail; a regression here is a defect in
    /// `cliAssignmentLines(in:)` itself, the same standing this suite's
    /// peers give their own matcher self-tests.
    @Test func theAssignmentMatcherCatchesAWriteAndNotAReadALabelOrADeclaration() {
        // Known positives: the mutation shapes S2 forbids.
        #expect(Self.cliAssignmentLines(in: "pane.cli = .claude").map(\.line) == [1])
        #expect(Self.cliAssignmentLines(in: "        record.cli = kind").map(\.line) == [1])
        #expect(Self.cliAssignmentLines(in: "cli   =   .codex").map(\.line) == [1])
        #expect(Self.cliAssignmentLines(in: "self.cli = cli").map(\.text) == ["self.cli = cli"])

        // Negatives: reads, labels, declarations, comparisons.
        #expect(Self.cliAssignmentLines(in: "Text(Self.noSessionText(cli: session.cli))").isEmpty)
        #expect(Self.cliAssignmentLines(in: "    var cli: CLIKind").isEmpty)
        #expect(Self.cliAssignmentLines(in: "    cli: CLIKind = .claude,").isEmpty)
        #expect(Self.cliAssignmentLines(in: "    private var cliPicker: some View {").isEmpty)
        #expect(Self.cliAssignmentLines(in: "if pane.cli == .codex {").isEmpty)
        #expect(Self.cliAssignmentLines(in: "if pane.cli != .codex {").isEmpty)
        #expect(Self.cliAssignmentLines(in: "let kind = record.cli").isEmpty)
        #expect(Self.cliAssignmentLines(in: "let xcli = 1").isEmpty)

        // The comment-exclusion half, proved the same way its peer proves
        // it: unstripped the sample DOES match, so only the stripper can
        // make it a negative.
        let commented = "// a future edit might write pane.cli = .claude here\nfunc f() {}"
        #expect(!Self.cliAssignmentLines(in: commented).isEmpty, "sanity: unstripped, a commented assignment matches - otherwise this control proves nothing")
        #expect(Self.cliAssignmentLines(in: LaunchWiringSourceScanTests.strippingComments(commented)).isEmpty, "a commented assignment survived stripping")

        // The allowance is a whole-statement equality, not a substring.
        #expect(Self.isPermittedCLIAssignment("self.cli = cli"))
        #expect(!Self.isPermittedCLIAssignment("self.cli = cli ?? .claude"))
        #expect(!Self.isPermittedCLIAssignment("other.self.cli = cli"))
        #expect(!Self.isPermittedCLIAssignment("pane.cli = cli"))
    }

    /// The SQL matcher's self-test, same standing and same purpose.
    ///
    /// No production edit makes this fail; a regression here is a defect in
    /// `sqlSetCLILines(in:)` itself.
    @Test func theSQLMatcherCatchesSetCliAndNotSetClaudeSessionIdOrOffset() {
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE pane SET cli = ? WHERE id = ?""#).map(\.line) == [1])
        #expect(Self.sqlSetCLILines(in: #"sql: "update pane set cli = ?""#).map(\.line) == [1])
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE pane SET   cli='claude'""#).map(\.line) == [1])

        // Real statements in this codebase that must not match.
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE pane SET claudeSessionId = ? WHERE id = ?""#).isEmpty)
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE appState SET selectedPaneId = ? WHERE id = 1""#).isEmpty)
        // Word boundaries on both sides.
        #expect(Self.sqlSetCLILines(in: #"sql: "SELECT * FROM t LIMIT 1 OFFSET cli""#).isEmpty, "`offset cli` is not a SET")
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE t SET clientId = ?""#).isEmpty)
        #expect(Self.sqlSetCLILines(in: #"sql: "UPDATE t SETcli = ?""#).isEmpty, "no whitespace means it is not the SET keyword")
    }

    // MARK: - The rule

    /// **The guard (safety property S2).** In `Flightdeck/`, every
    /// assignment to a `cli` property is the initializer form
    /// `self.cli = cli`, and no SQL statement sets the `cli` column.
    ///
    /// The paired positive is what keeps this from being a scanner that
    /// scans nothing: the same matcher must FIND the two legitimate
    /// initializer assignments in the real tree. If it finds none, the
    /// empty-offenders assertion is meaningless and this test says so
    /// rather than passing.
    ///
    /// **Production edit that makes this fail** - a compiling, semantic
    /// change, which is the whole reason a textual scan is needed here at
    /// all (`PaneRecord.cli` is `var`, so the type system permits it):
    ///
    /// ```diff
    /// --- a/Flightdeck/Store/WorkstreamStore.swift
    /// +++ b/Flightdeck/Store/WorkstreamStore.swift
    /// @@ private static func renumberPanes
    ///          for (index, pane) in panes.enumerated() where pane.ordinal != index {
    ///              var pane = pane
    ///              pane.ordinal = index
    /// +            pane.cli = .claude
    ///              try pane.update(db)
    ///          }
    /// ```
    ///
    /// and equivalently, through the SQL half of the rule:
    ///
    /// ```diff
    /// +            try db.execute(sql: "UPDATE pane SET cli = ? WHERE id = ?", arguments: ["claude", pane.id])
    /// ```
    @Test func nothingUnderFlightdeckWritesAPanesCliOutsideAnInitializer() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this would pass vacuously")

        var permitted: [Hit] = []
        var offenders: [Hit] = []
        for file in files {
            for match in Self.cliAssignmentLines(in: file.stripped) {
                let hit = Hit(path: file.relativePath, line: match.line, text: match.text)
                if Self.isPermittedCLIAssignment(match.text) {
                    permitted.append(hit)
                } else {
                    offenders.append(hit)
                }
            }
            for match in Self.sqlSetCLILines(in: file.stripped) {
                offenders.append(Hit(path: file.relativePath, line: match.line, text: match.text))
            }
        }

        // Anti-vacuity: the matcher really does fire on this tree. Both of
        // these are `self.cli = cli` in an initializer today; if either
        // stops being found, "no offenders" stops meaning anything.
        #expect(
            permitted.contains(where: { $0.path == "Workspace/PaneRecord.swift" }),
            "the matcher found no cli assignment in PaneRecord.swift, so an empty offender list below proves nothing. permitted: \(permitted)"
        )
        #expect(
            permitted.contains(where: { $0.path == "Session/PaneSession.swift" }),
            "the matcher found no cli assignment in PaneSession.swift, so an empty offender list below proves nothing. permitted: \(permitted)"
        )

        #expect(
            offenders.isEmpty,
            "a pane's cli is written outside an initializer, which is safety property S2's exact prohibition - flipping cli hands one CLI's session id to the other's --resume: \(offenders)"
        )
    }
}
