import Foundation
import Testing
@testable import KlassTerm

/// **T-A2-5 (Amendment 2, matrix row WT4). Every production call of
/// `openPane(` names its CLI explicitly.**
///
/// The defect this file exists for: `PaneWorkspace.createWorktreePane`
/// called `openPane(record:workstreamID:)` and silently took the
/// `cli: CLIKind = .claude` default, so "New Worktree Pane" produced a
/// Claude pane whatever the user had picked. It compiled, it ran, and no
/// type-level rule objected, because a defaulted parameter is exactly the
/// thing the compiler will not ask about.
///
/// **Why a scan rather than removing the defaults.** Removing
/// `openPane`'s own two defaults would make the compiler enforce this, and
/// that was considered and rejected on cost: it is a nineteen-plus-site
/// diff in a slice already carrying a twenty-eight-site rename. The
/// durable guard is cheaper and reaches the same property. `openPane`'s
/// defaults stay; `createWorktreePane`'s new `cli:` parameter is
/// deliberately undefaulted, because that one IS the parameter row WT1
/// exists because of.
///
/// **What this bounds is the property, not the count.** There are four
/// production call sites today (`PaneWorkspace.swift`'s internal forward
/// and its worktree step e, plus `ProjectChooserSheet`'s Open and Add
/// Folder). A count assertion is deliberately NOT used: it would redden on
/// a legitimate call-site removal and teach the next reader to edit the
/// number rather than read the rule. The named positive controls below are
/// what stop "no offenders" from meaning "the matcher found nothing".
///
/// Same whole-tree walk and comment-stripping technique as
/// `PaneCLIWriteScanTests` and `StubSentinelLiteralScanTests` (`#filePath`
/// resolved back to the real checkout, one self-contained walk per scan
/// file, reusing `LaunchWiringSourceScanTests.strippingComments`). Comments
/// are stripped for the reason those files record: this suite's own prose
/// and `ProjectChooserSheet.swift`'s doc comment both write `openPane(cli:)`
/// in as many words, and a scan matching its own documentation goes
/// permanently red on text that was never a call.
@Suite("CLI choice at pane creation (openPane call-site scan)")
struct CLIChoiceAtCreationScanTests {

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    /// One `openPane(...)` CALL, with the full argument text between its
    /// parentheses (which may span lines) and whether that text names
    /// `cli:`.
    struct CallSite: Equatable, CustomStringConvertible {
        let line: Int
        let argumentText: String

        var namesCLI: Bool { argumentText.contains("cli:") }

        var description: String { "line \(line): openPane(\(argumentText))" }
    }

    private struct Hit: CustomStringConvertible {
        let path: String
        let site: CallSite

        var description: String { "\(path):\(site.line): openPane(\(site.argumentText))" }
    }

    // MARK: - The walk

    private func scanKlassTermDirectory() throws -> [ScannedFile] {
        // #filePath -> .../KlassTermTests/CLIChoiceAtCreationScanTests.swift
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

    // MARK: - The matcher

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || byte == UInt8(ascii: "_")
    }

    /// Every `openPane(` CALL in comment-free source text, with its
    /// paren-balanced argument list.
    ///
    /// The three precision rules, and what each one buys:
    ///
    /// - **Not preceded by an identifier byte.** `reopenPane(` and
    ///   `myOpenPane(` are different functions and must not be matched. A
    ///   preceding `.` is fine and is the ordinary member-call case
    ///   (`workspace.openPane(`).
    /// - **Not a declaration.** The two `func openPane(` declarations at
    ///   `PaneWorkspace.swift` are excluded by looking back past spaces
    ///   and tabs for a word-bounded `func`. Both happen to contain `cli:`
    ///   in their own parameter lists, so including them would not make
    ///   the rule fail - it would make it pass for the wrong reason, which
    ///   is worse.
    /// - **Paren-balanced across newlines, not read to end of line.** All
    ///   four current call sites are single-line, but `PaneWorkspace`'s
    ///   style elsewhere wraps long calls, so a line-scoped matcher would
    ///   silently stop seeing a call the moment someone reformatted it.
    ///   Balancing skips parentheses inside `"..."` string literals (and
    ///   their backslash escapes) so a path or a log message containing a
    ///   bracket cannot unbalance the scan.
    ///
    /// An unbalanced tail (a truncated file, or a `(` the stripper left
    /// inside text it could not model) yields the remainder of the file as
    /// the argument text rather than being dropped, so the failure mode is
    /// a visible false positive, never a silent false negative.
    static func openPaneCallSites(in stripped: String) -> [CallSite] {
        let bytes = Array(stripped.utf8)
        let count = bytes.count
        let needle = Array("openPane(".utf8)
        let funcWord = Array("func".utf8)
        let quote = UInt8(ascii: "\"")
        let backslash = UInt8(ascii: "\\")
        let newline = UInt8(ascii: "\n")
        let openParen = UInt8(ascii: "(")
        let closeParen = UInt8(ascii: ")")

        var results: [CallSite] = []
        var line = 1
        var index = 0

        while index < count {
            if bytes[index] == newline {
                line += 1
                index += 1
                continue
            }
            guard index + needle.count <= count,
                  Array(bytes[index..<(index + needle.count)]) == needle else {
                index += 1
                continue
            }
            if index > 0, isIdentifierByte(bytes[index - 1]) {
                index += 1
                continue
            }
            // Declaration check: skip back over spaces/tabs, then require
            // a word-bounded `func` immediately before.
            var back = index
            while back > 0, bytes[back - 1] == UInt8(ascii: " ") || bytes[back - 1] == UInt8(ascii: "\t") {
                back -= 1
            }
            let isDeclaration = back >= funcWord.count
                && Array(bytes[(back - funcWord.count)..<back]) == funcWord
                && !(back - funcWord.count > 0 && isIdentifierByte(bytes[back - funcWord.count - 1]))
            if isDeclaration {
                index += 1
                continue
            }

            // Balance from the `(` that `needle` ends on.
            let callLine = line
            var cursor = index + needle.count
            var depth = 1
            var argumentBytes: [UInt8] = []
            var innerLine = line
            while cursor < count, depth > 0 {
                let byte = bytes[cursor]
                if byte == quote {
                    argumentBytes.append(byte)
                    cursor += 1
                    while cursor < count {
                        if bytes[cursor] == backslash, cursor + 1 < count {
                            argumentBytes.append(bytes[cursor])
                            argumentBytes.append(bytes[cursor + 1])
                            cursor += 2
                            continue
                        }
                        argumentBytes.append(bytes[cursor])
                        if bytes[cursor] == newline { innerLine += 1 }
                        let closed = bytes[cursor] == quote
                        cursor += 1
                        if closed { break }
                    }
                    continue
                }
                if byte == openParen { depth += 1 }
                if byte == closeParen {
                    depth -= 1
                    if depth == 0 {
                        cursor += 1
                        break
                    }
                }
                if byte == newline { innerLine += 1 }
                argumentBytes.append(byte)
                cursor += 1
            }
            results.append(CallSite(line: callLine, argumentText: String(decoding: argumentBytes, as: UTF8.self)))
            line = innerLine
            index = cursor
        }
        return results
    }

    // MARK: - Anti-vacuity (a): the walk reached a real tree, and the real call sites

    /// A scan that reads nothing is green forever. This asserts the walk
    /// reached a whole-tree-sized file set and, by name, the two files
    /// that actually call `openPane` today. The New Pane sheet no longer
    /// calls it; every sheet Open goes through the chooser verbs in
    /// `PaneWorkspace+SessionMCPServers.swift`, which call it.
    ///
    /// Production edit that makes this fail: rename `KlassTerm/` without
    /// updating this suite's `#filePath` assumption, or move
    /// `PaneWorkspace` / `PaneWorkspace+SessionMCPServers` out of the
    /// folders named here without updating this list.
    @Test func theScanReadsANonTrivialTreeIncludingTheFilesThatOpenPanes() throws {
        let files = try scanKlassTermDirectory()
        try #require(!files.isEmpty, "scanned zero files - every assertion below would pass vacuously")
        #expect(files.count >= 30, "expected the whole KlassTerm/ tree, found only \(files.count) files")

        let paths = Set(files.map(\.relativePath))
        #expect(paths.contains("Workspace/PaneWorkspace.swift"), "the walk did not reach the type that declares and forwards openPane")
        #expect(paths.contains("Workspace/PaneWorkspace+SessionMCPServers.swift"), "the walk did not reach the chooser verbs that are the named positive control below")
    }

    // MARK: - Anti-vacuity (b): the matcher fires on known positives and not on known negatives

    /// The matcher's self-test, over literal text rather than the real
    /// tree, so that "no offenders" can never be mistaken for "every call
    /// names its CLI" when the real cause is a matcher that matches
    /// nothing. Every sample here is a real line shape from this codebase
    /// or the exact shape this scan is meant to catch.
    ///
    /// No production edit makes this fail; a regression here is a defect
    /// in `openPaneCallSites(in:)` itself, the same standing this suite's
    /// peers give their own matcher self-tests.
    @Test func theMatcherFindsCallsAndNotDeclarationsOrOtherFunctions() {
        // Known positive, naming the CLI: ProjectChooserSheet's own shape.
        let named = Self.openPaneCallSites(in: "workspace.openPane(record: project, workstreamID: effectiveSelection, cli: selectedCLI)")
        #expect(named.count == 1)
        #expect(named.first?.namesCLI == true)

        // Known positive, NOT naming the CLI: the defect's exact shape.
        let unnamed = Self.openPaneCallSites(in: "let session = openPane(record: projectRecord, workstreamID: workstreamID)")
        #expect(unnamed.count == 1)
        #expect(unnamed.first?.namesCLI == false, "the matcher must be able to report a call that omits cli:, or the rule below can never redden")

        // Declarations are excluded - both real ones, and note each
        // contains `cli:` in its own parameter list, so a matcher that
        // included them would pass for the wrong reason.
        #expect(Self.openPaneCallSites(in: "    func openPane(record: ProjectRecord, workstreamID: WorkstreamID, cli: CLIKind = .claude, select: Bool = true) -> PaneSession {").isEmpty)
        #expect(Self.openPaneCallSites(in: "    private func openPane(folderPath: String) {").isEmpty)

        // A different function whose name merely ends in `openPane`.
        #expect(Self.openPaneCallSites(in: "reopenPane(id: paneID, cli: .claude)").isEmpty)

        // Multi-line formatting: the argument list is balanced across
        // newlines, and the reported line is the one the call opens on.
        let wrapped = """
        let session = openPane(
            record: projectRecord,
            workstreamID: workstreamID,
            cli: cli
        )
        """
        let wrappedSites = Self.openPaneCallSites(in: wrapped)
        #expect(wrappedSites.count == 1)
        #expect(wrappedSites.first?.line == 1)
        #expect(wrappedSites.first?.namesCLI == true)

        // And the same shape WITHOUT the cli argument is still found, and
        // still reported as an offender - otherwise reformatting a call
        // would hide it.
        let wrappedUnnamed = """
        let session = openPane(
            record: projectRecord,
            workstreamID: workstreamID
        )
        """
        #expect(Self.openPaneCallSites(in: wrappedUnnamed).first?.namesCLI == false)

        // A nested call in the argument list does not end the balance
        // early, and neither does a parenthesis inside a string literal.
        let nested = Self.openPaneCallSites(in: #"openPane(record: record(for: id), displayName: "a (weird) name", cli: .codex)"#)
        #expect(nested.count == 1)
        #expect(nested.first?.namesCLI == true)

        // Two calls on one line are two call sites, not one.
        #expect(Self.openPaneCallSites(in: "openPane(a: 1); openPane(b: 2)").count == 2)

        // The comment-exclusion half, proved the way its peers prove it:
        // unstripped the sample DOES match, so only the stripper can make
        // it a negative. `ProjectChooserSheet.swift` really does write
        // `PaneWorkspace.openPane(cli:)` in a doc comment today, and
        // `PaneWorkspace.swift` writes `openPane(...)` in another.
        let commented = "/// matches `PaneWorkspace.openPane(cli:)`'s own default\nfunc f() {}"
        #expect(!Self.openPaneCallSites(in: commented).isEmpty, "sanity: unstripped, a commented mention matches - otherwise this control proves nothing")
        #expect(Self.openPaneCallSites(in: LaunchWiringSourceScanTests.strippingComments(commented)).isEmpty, "a commented openPane mention survived stripping")
    }

    // MARK: - The rule

    /// **The guard (matrix row WT4).** Every `openPane(` call under
    /// `KlassTerm/` names `cli:` explicitly, so a fifth pane-creation
    /// entry point cannot silently inherit the `.claude` default the way
    /// the worktree path did for seven increments.
    ///
    /// The named positive controls are what keep this from being a scanner
    /// that scans nothing: the matcher must FIND calls in both files that
    /// make them today. If it finds none, an empty offender list proves
    /// nothing and this test says so rather than passing.
    ///
    /// **Production edit that makes this fail** - a compiling, semantic
    /// change, which is why a textual scan is needed at all (the default
    /// means the type system permits it):
    ///
    /// ```diff
    /// --- a/KlassTerm/Workspace/PaneWorkspace.swift
    /// +++ b/KlassTerm/Workspace/PaneWorkspace.swift
    /// @@ createWorktreePane, step e
    /// -        let session = openPane(record: projectRecord, workstreamID: workstreamID, cli: cli)
    /// +        let session = openPane(record: projectRecord, workstreamID: workstreamID)
    /// ```
    ///
    /// **Expected RED at the time of writing**: `PaneWorkspace.swift:2723`
    /// is exactly the `+` line above today.
    @Test func everyProductionCallOfOpenPaneNamesItsCLI() throws {
        let files = try scanKlassTermDirectory()
        try #require(!files.isEmpty, "scanned zero files - this would pass vacuously")

        var callSites: [Hit] = []
        for file in files {
            for site in Self.openPaneCallSites(in: file.stripped) {
                callSites.append(Hit(path: file.relativePath, site: site))
            }
        }

        try #require(!callSites.isEmpty, "the matcher found no openPane call anywhere, so the rule below proves nothing")
        try #require(
            callSites.contains { $0.path == "Workspace/PaneWorkspace+SessionMCPServers.swift" },
            "the matcher found no openPane call in PaneWorkspace+SessionMCPServers.swift, whose openPaneFromWorkstreamChooser certainly makes one - an empty offender list would prove nothing. found: \(callSites)"
        )
        try #require(
            callSites.contains { $0.path == "Workspace/PaneWorkspace.swift" },
            "the matcher found no openPane call in PaneWorkspace.swift, which forwards one overload to the other - an empty offender list would prove nothing. found: \(callSites)"
        )

        let offenders = callSites.filter { !$0.site.namesCLI }
        #expect(
            offenders.isEmpty,
            "a production openPane call does not name cli:, so it silently takes the .claude default - the exact defect row WT4 exists for: \(offenders)"
        )
    }
}
