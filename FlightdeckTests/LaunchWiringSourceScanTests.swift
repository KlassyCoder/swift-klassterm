import Foundation
import Testing
@testable import Flightdeck

/// P5.1 launch-time delegate wiring, the source-scan half (plan section 5,
/// tests S3-S6; safety properties P3, P2, P5, P7).
///
/// **Every match here runs over COMMENT-STRIPPED text.** This repo has been
/// bitten by a scan matching its own prose (which is why
/// `DiskCleanupFlagsAreNotAWorkQueueTests` matches dot-prefixed members
/// only), and the tokens scanned for below are exactly the ones the
/// surrounding doc comments name in as many words: `NSApp.delegate` (the
/// deliberate-absence comment that replaces `ConsoleRootView.onAppear`'s
/// cast), `PaneWorkspace()` (three prose mentions in the tree today), and
/// `ConsoleRootView` (the delegate's own doc comments). Stripping first is
/// what lets each property be stated as an exact count over CODE.
///
/// The stripper errs toward KEEPING text: an edge it does not model (a
/// string literal containing a nested quoted interpolation, a raw string)
/// can leave comment text in, which can only produce a visible false red,
/// never a silent false green. The two anti-vacuity tests below check it
/// against the real tree, not against literals declared in a test body.
///
/// Same whole-tree-walk technique as `DeleteCallSiteScanTests` (`#filePath`
/// resolved back to the real checkout), duplicated rather than shared per
/// this suite's precedent of one self-contained walk per scan file. Every
/// test re-derives its answer from the one walk.
@Suite("P5.1 launch wiring source scan")
struct LaunchWiringSourceScanTests {

    private struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    // MARK: - The walk

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/LaunchWiringSourceScanTests.swift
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
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, raw: raw, stripped: Self.strippingComments(raw)))
        }
        return results
    }

    private func file(_ relativePath: String, in files: [ScannedFile]) throws -> ScannedFile {
        try #require(files.first(where: { $0.relativePath == relativePath }), "\(relativePath) not found by the scan")
    }

    // MARK: - The comment stripper

    /// Removes `//` line comments and (nested) `/* */` block comments,
    /// leaving string literals (`"..."`, `"""..."""`) intact and preserving
    /// every newline so line numbers in the stripped text match the file.
    static func strippingComments(_ source: String) -> String {
        let bytes = Array(source.utf8)
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        let quote = UInt8(ascii: "\"")
        let slash = UInt8(ascii: "/")
        let star = UInt8(ascii: "*")
        let backslash = UInt8(ascii: "\\")
        let newline = UInt8(ascii: "\n")
        var i = 0
        while i < n {
            let c = bytes[i]
            if c == quote, i + 2 < n, bytes[i + 1] == quote, bytes[i + 2] == quote {
                // Multi-line string literal: copy verbatim through the closing """.
                out.append(contentsOf: bytes[i..<(i + 3)])
                i += 3
                while i < n {
                    if bytes[i] == backslash, i + 1 < n {
                        out.append(bytes[i]); out.append(bytes[i + 1]); i += 2; continue
                    }
                    if bytes[i] == quote, i + 2 < n, bytes[i + 1] == quote, bytes[i + 2] == quote {
                        out.append(contentsOf: bytes[i..<(i + 3)]); i += 3; break
                    }
                    out.append(bytes[i]); i += 1
                }
                continue
            }
            if c == quote {
                // Single-line string literal: copy verbatim through the closing
                // quote (or end of line, if unterminated).
                out.append(c); i += 1
                while i < n {
                    if bytes[i] == backslash, i + 1 < n {
                        out.append(bytes[i]); out.append(bytes[i + 1]); i += 2; continue
                    }
                    let d = bytes[i]
                    out.append(d); i += 1
                    if d == quote || d == newline { break }
                }
                continue
            }
            if c == slash, i + 1 < n, bytes[i + 1] == slash {
                // Line comment: drop through to (but not including) the newline.
                while i < n, bytes[i] != newline { i += 1 }
                continue
            }
            if c == slash, i + 1 < n, bytes[i + 1] == star {
                // Block comment, nested per Swift; newlines kept.
                var depth = 1
                i += 2
                while i < n, depth > 0 {
                    if bytes[i] == slash, i + 1 < n, bytes[i + 1] == star { depth += 1; i += 2; continue }
                    if bytes[i] == star, i + 1 < n, bytes[i + 1] == slash { depth -= 1; i += 2; continue }
                    if bytes[i] == newline { out.append(newline) }
                    i += 1
                }
                continue
            }
            out.append(c); i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - Token matching, identifier-bounded

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// 1-based line numbers of every occurrence of `token` in `text` whose
    /// preceding byte is not an identifier byte and (when `boundedAfter`)
    /// whose following byte is not one either - so `PaneWorkspace(` never
    /// matches `MyPaneWorkspace(`, and `ConsoleRootView` never matches
    /// `ConsoleRootViewModel`.
    private static func lines(of token: String, in text: String, boundedAfter: Bool) -> [Int] {
        let hay = Array(text.utf8)
        let needle = Array(token.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return [] }
        var found: [Int] = []
        var line = 1
        var i = 0
        let last = hay.count - needle.count
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i <= last, hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = i == 0 || !isIdentifierByte(hay[i - 1])
                let afterIndex = i + needle.count
                let afterOK = !boundedAfter || afterIndex >= hay.count || !isIdentifierByte(hay[afterIndex])
                if beforeOK && afterOK { found.append(line) }
            }
            i += 1
        }
        return found
    }

    // MARK: - Anti-vacuity

    /// Fails if the walk ever silently finds zero files or stops finding
    /// the three files every property below reasons about, so no scan here
    /// can pass by scanning nothing.
    @Test func theScanFindsTheFilesThePropertiesReasonAbout() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let paths = Set(files.map(\.relativePath))
        #expect(paths.contains("FlightdeckApp.swift"))
        #expect(paths.contains("App/FlightdeckAppDelegate.swift"))
        #expect(paths.contains("UI/ConsoleRootView.swift"))
        #expect(files.contains(where: { $0.relativePath.hasPrefix("App/") }), "scanned zero App/ files")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("UI/") }), "scanned zero UI/ files")
    }

    /// Fails if the stripper stops stripping: the real tree carries doc
    /// comments in every file (premise checked), and after stripping no
    /// line may still begin with `//` and no `///` may survive anywhere.
    /// This is the check that keeps every "over comment-stripped text"
    /// claim below honest against THIS codebase rather than against a
    /// literal in a test body.
    @Test func theStripperRemovesEveryCommentLineFromTheRealTree() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files")
        let rawDocCommentFiles = files.filter({ $0.raw.contains("///") }).count
        try #require(rawDocCommentFiles > 0, "premise: no file in the tree contains a /// doc comment, so there is nothing for the stripper to strip")

        var survivors: [String] = []
        for f in files {
            if f.stripped.contains("///") {
                survivors.append("\(f.relativePath): /// survived stripping")
            }
            for (index, line) in f.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("//") {
                survivors.append("\(f.relativePath):\(index + 1): a comment-leading line survived stripping")
            }
            // Newline preservation: line numbers reported by every scan below
            // must map back to the real file.
            let rawLines = f.raw.utf8.filter { $0 == UInt8(ascii: "\n") }.count
            let strippedLines = f.stripped.utf8.filter { $0 == UInt8(ascii: "\n") }.count
            if rawLines != strippedLines {
                survivors.append("\(f.relativePath): stripping changed the line count (\(rawLines) -> \(strippedLines))")
            }
        }
        #expect(survivors.isEmpty, "stripper defects: \(survivors)")
    }

    // MARK: - S3: property P3

    /// **S3, safety property P3, matrix row 3.** No production code reaches
    /// the delegate by looking it up on `NSApp`: zero code occurrences of
    /// `NSApp.delegate` / `NSApplication.shared.delegate`, and zero casts
    /// `as? FlightdeckAppDelegate` / `as! FlightdeckAppDelegate`, anywhere
    /// under `Flightdeck/`. The cast is the reported defect's exact shape
    /// (`@NSApplicationDelegateAdaptor` installs a `SwiftUI.AppDelegate`
    /// proxy, so the cast has never once succeeded); after this slice the
    /// delegate is reached only through the adaptor's wrapped value in
    /// `Scene.body`, which needs no lookup.
    ///
    /// Production edit that makes it fail: leave (or add) `if let delegate =
    /// NSApp.delegate as? FlightdeckAppDelegate` anywhere under
    /// `Flightdeck/` - red naming that file and line. Today that line is
    /// `UI/ConsoleRootView.swift`'s `onAppear`.
    @Test func noProductionFileReachesTheDelegateViaNSAppDelegate() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this guard would pass vacuously")
        let tokens = ["NSApp.delegate", "NSApplication.shared.delegate", "as? FlightdeckAppDelegate", "as! FlightdeckAppDelegate"]
        var offenders: [String] = []
        for f in files {
            for token in tokens {
                for line in Self.lines(of: token, in: f.stripped, boundedAfter: true) {
                    offenders.append("\(f.relativePath):\(line): \(token)")
                }
            }
        }
        #expect(offenders.isEmpty, "production code looks the delegate up on NSApp (a cast that never succeeds under @NSApplicationDelegateAdaptor): \(offenders)")
    }

    // MARK: - S4: property P2's structural half

    /// **S4, safety property P2, matrix row 19.** `PaneWorkspace(` is
    /// constructed in exactly ONE place in the app target, and that place is
    /// `App/FlightdeckAppDelegate.swift` - the structural replacement for
    /// the wrong-instance hazard (a quit sweep closing over an orphan
    /// workspace with zero panes, which looks identical to today's defect
    /// from the outside). Identifier-bounded so a hypothetical
    /// `TestPaneWorkspace(` is not counted; comment-stripped so the three
    /// prose mentions in the tree are not.
    ///
    /// Two construction spellings are matched: `PaneWorkspace(` and the
    /// explicit `PaneWorkspace.init(`. **Residual limit, stated rather than
    /// implied:** the inferred-type form (`let w: PaneWorkspace = .init()`,
    /// or `.init()` passed where a `PaneWorkspace` parameter is expected)
    /// carries no `PaneWorkspace` token at the call site and cannot be
    /// caught by text matching; that form is not used anywhere in this
    /// tree today, and a reviewer meeting one should treat it as a second
    /// construction site this scan is blind to.
    ///
    /// Production edit that makes it fail: keep `@State private var
    /// workspace = PaneWorkspace()` in `FlightdeckApp.swift` alongside the
    /// delegate's own (red on two sites: `FlightdeckApp.swift` and
    /// `App/FlightdeckAppDelegate.swift`), or construct one anywhere else
    /// by either matched spelling.
    @Test func paneWorkspaceIsConstructedInExactlyOnePlace() throws {
        let files = try scanFlightdeckDirectory()
        try #require(files.contains(where: { $0.relativePath.hasPrefix("App/") }), "scanned zero App/ files - this guard would pass vacuously")
        var sites: [String] = []
        for f in files {
            for token in ["PaneWorkspace(", "PaneWorkspace.init("] {
                for line in Self.lines(of: token, in: f.stripped, boundedAfter: false) {
                    sites.append("\(f.relativePath):\(line) \(token)")
                }
            }
        }
        #expect(sites.count == 1, "expected exactly one PaneWorkspace( construction in the app target, found \(sites.count): \(sites)")
        #expect(sites.allSatisfy { $0.hasPrefix("App/FlightdeckAppDelegate.swift:") }, "the one sanctioned PaneWorkspace( construction site is App/FlightdeckAppDelegate.swift, found: \(sites)")
    }

    // MARK: - S5: property P5

    /// **S5, safety property P5.** The first statement of
    /// `applicationDidFinishLaunching`'s body is still `SignalPolicy
    /// .install(source: .appLaunch)` - CLAUDE.md calls that ordering
    /// deliberate (a stray pipe write anywhere later in launch is a live
    /// SIGPIPE risk), and this slice adds statements to that method. A
    /// tripwire, not semantic enforcement: it sees text in this one file
    /// and is blind to work moved into a helper called from that first
    /// line. **Expected green before implementation** - it pins existing
    /// order so the implementation cannot displace it.
    ///
    /// Production edit that makes it fail: move `installLaunchWiring()` (or
    /// `Self.launchedInstance = self`) above `SignalPolicy.install`.
    @Test func signalPolicyInstallIsStillTheFirstStatementOfApplicationDidFinishLaunching() throws {
        let files = try scanFlightdeckDirectory()
        let delegate = try file("App/FlightdeckAppDelegate.swift", in: files)
        let text = delegate.stripped
        let funcRange = try #require(text.range(of: "func applicationDidFinishLaunching("), "applicationDidFinishLaunching not found in the stripped delegate source")
        let braceRange = try #require(text.range(of: "{", range: funcRange.upperBound..<text.endIndex), "no body brace after applicationDidFinishLaunching")
        let body = text[braceRange.upperBound...]
        let firstStatement = body
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        let statement = try #require(firstStatement, "applicationDidFinishLaunching has an empty body")
        #expect(statement.hasPrefix("SignalPolicy.install(source: .appLaunch)"), "the first statement of applicationDidFinishLaunching is no longer SignalPolicy.install(source: .appLaunch); it is: \(statement)")
    }

    // MARK: - S6: property P7

    /// **S6, safety property P7.** `FlightdeckAppDelegate` depends on
    /// `PaneWorkspace` (a `Workspace/` type) and on no `UI/` type and no
    /// `PaneSession` - the surviving, narrowed half of the header comment's
    /// original "no UI or session type" prohibition, now enforced rather
    /// than asserted. The `UI/` type list is DERIVED from the top-level
    /// declarations actually under `Flightdeck/UI/` (premise: non-empty and
    /// includes `ConsoleRootView`), never hard-coded, so a new view cannot
    /// slip past by being newer than this test. Comment-stripped, since the
    /// delegate's own doc comments legitimately name `ConsoleRootView`.
    /// **Expected green before implementation**; it pins the loosening at
    /// exactly `PaneWorkspace` and nothing wider.
    ///
    /// Production edit that makes it fail: reference `ConsoleRootView` (or
    /// any other `UI/` type) or `PaneSession` in the delegate's code - e.g.
    /// `var root: ConsoleRootView?` - red naming the identifier and line.
    @Test func theDelegateNamesNoUIOrSessionType() throws {
        let files = try scanFlightdeckDirectory()
        let delegate = try file("App/FlightdeckAppDelegate.swift", in: files)
        try #require(delegate.stripped.contains("func applicationDidFinishLaunching("), "the stripped delegate source lost its launch method - the stripper or the file is broken")

        var uiTypeNames: Set<String> = []
        for f in files where f.relativePath.hasPrefix("UI/") {
            for rawLine in f.stripped.split(separator: "\n", omittingEmptySubsequences: true) {
                // Top-level declarations only (column 0), so a nested helper
                // type with a generic name inside a view file cannot false-
                // match an unrelated identifier in the delegate.
                guard let first = rawLine.first, first != " ", first != "\t" else { continue }
                let words = rawLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard let keywordIndex = words.firstIndex(where: { ["struct", "class", "enum", "actor", "protocol"].contains($0) }),
                      keywordIndex + 1 < words.count else { continue }
                let name = words[keywordIndex + 1].prefix { Self.isIdentifierByte($0.utf8.first ?? 0) }
                if !name.isEmpty { uiTypeNames.insert(String(name)) }
            }
        }
        try #require(!uiTypeNames.isEmpty, "derived zero top-level type names from UI/ - this guard would pass vacuously")
        try #require(uiTypeNames.contains("ConsoleRootView"), "the derived UI/ type list does not contain ConsoleRootView - the derivation is broken")

        var offenders: [String] = []
        for name in uiTypeNames.sorted() + ["PaneSession"] {
            for line in Self.lines(of: name, in: delegate.stripped, boundedAfter: true) {
                offenders.append("\(name) at App/FlightdeckAppDelegate.swift:\(line)")
            }
        }
        #expect(offenders.isEmpty, "FlightdeckAppDelegate names a UI/ type or PaneSession in code (only PaneWorkspace is sanctioned): \(offenders)")
    }

    // MARK: - P5.3 helpers: dotted call tokens and method bodies

    /// 1-based line numbers of every line of `text` containing `substring`
    /// verbatim. For DOTTED call shapes (`.bootstrap()`), where the byte
    /// before the token is the receiver identifier and `lines(of:)`'s
    /// leading-boundary rule would reject every real call.
    private static func linesContaining(_ substring: String, in text: String) -> [Int] {
        var found: [Int] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where line.contains(substring) {
            found.append(index + 1)
        }
        return found
    }

    /// The text between the `{` that opens the body of the method whose
    /// signature starts with `signaturePrefix` and its brace-matched `}`.
    private static func methodBody(startingWith signaturePrefix: String, in text: String) throws -> Substring {
        let funcRange = try #require(text.range(of: signaturePrefix), "\(signaturePrefix) not found in the stripped source")
        let openRange = try #require(text.range(of: "{", range: funcRange.upperBound..<text.endIndex), "no body brace after \(signaturePrefix)")
        var depth = 1
        var index = openRange.upperBound
        while index < text.endIndex, depth > 0 {
            let character = text[index]
            if character == "{" { depth += 1 }
            if character == "}" { depth -= 1 }
            if depth == 0 { return text[openRange.upperBound..<index] }
            index = text.index(after: index)
        }
        throw StubStoreError("unbalanced braces after \(signaturePrefix)")
    }

    /// The first line of the LAST top-level statement in `body`: lines are
    /// walked with a brace depth, and a non-empty line that does not begin
    /// with `}` and sits at depth 0 opens a statement; the last such line
    /// wins. A multi-line `if ... { ... }` therefore counts once, by its
    /// opening line, and its inner lines never do.
    private static func lastTopLevelStatement(in body: Substring) -> String? {
        var depth = 0
        var last: String?
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if depth == 0, !trimmed.isEmpty, !trimmed.hasPrefix("}") {
                last = trimmed
            }
            for character in trimmed {
                if character == "{" { depth += 1 }
                if character == "}" { depth -= 1 }
            }
        }
        return last
    }

    // MARK: - AM-P16: PaneWorkspace's one NSApp use is the Dock tile write (P5.3 Amendment 1, AM-8)

    /// Every `NSApp.` occurrence in `text`, returned as the full dotted
    /// identifier chain that follows (`NSApp.dockTile.badgeLabel`), in
    /// order. `NSApp.` is matched with a leading identifier boundary, so
    /// `NSApplication.didBecomeActiveNotification` (the byte after `NSApp`
    /// is `l`, not `.`) never matches, and `MyNSApp.x` never matches either.
    static func nsAppChains(in text: String) -> [String] {
        let hay = Array(text.utf8)
        let needle = Array("NSApp.".utf8)
        guard hay.count >= needle.count else { return [] }
        var found: [String] = []
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle, i == 0 || !isIdentifierByte(hay[i - 1]) {
                var end = i + needle.count
                while end < hay.count, isIdentifierByte(hay[end]) || hay[end] == UInt8(ascii: ".") {
                    end += 1
                }
                // Trim a trailing `.` (a chain never ends on one).
                while end > i + needle.count, hay[end - 1] == UInt8(ascii: ".") { end -= 1 }
                found.append(String(decoding: hay[i..<end], as: UTF8.self))
                i = end
                continue
            }
            i += 1
        }
        return found
    }

    /// Doc-comment prose of `source` with the `///` markers and line
    /// breaks collapsed to single spaces, so a sentence wrapped across
    /// comment lines can be matched as one string.
    static func collapsedDocProse(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("///") }
            .map { $0.dropFirst(3).trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    /// The matcher, over literal text: catches the Dock write and a
    /// hypothetical key-window read, ignores `NSApplication.*` (a different
    /// token), a prefixed identifier, and a comment.
    @Test func theNSAppMatcherCatchesTheChainAndNotNSApplicationOrAComment() {
        let sample = Self.strippingComments("""
            NSApp.dockTile.badgeLabel = label
            forName: NSApplication.didBecomeActiveNotification,
            let k = NSApp.keyWindow
            let z = MyNSApp.thing
            // NSApp.mainWindow in a comment
            for window in NSApp.windows {
            """)
        #expect(Self.nsAppChains(in: sample) == ["NSApp.dockTile.badgeLabel", "NSApp.keyWindow", "NSApp.windows"], "matched \(Self.nsAppChains(in: sample))")
    }

    /// **T-AM-P16, property AM-P16 (AM-8).** `Workspace/PaneWorkspace.swift`'s
    /// CODE uses `NSApp.` exactly once, and that use is the Dock tile write
    /// in `writeDockBadge()` - not a window read. Anti-vacuity: the matched
    /// set is non-empty and contains the Dock line, so a rename of the
    /// badge writer fails loudly rather than emptying the scan. And AM-8's
    /// own remedy for a doc comment that asserts a guard the code does not
    /// implement: the header must no longer claim "no `NSApp` read anywhere
    /// in this file" (false at `7420ada`, at `:52-56`, nine hundred lines
    /// above the write). Red at `7420ada` on that prose tripwire by design;
    /// the code half is green today and stays so. Production edit that
    /// makes it fail after the fix: add `NSApp.keyWindow` anywhere in
    /// `PaneWorkspace.swift` (the matched set gains it); restore the old
    /// sentence to the header.
    @Test func paneWorkspacesOnlyNSAppUseIsTheDockTileWriteAndItsHeaderSaysSo() throws {
        let files = try scanFlightdeckDirectory()
        let workspace = try file("Workspace/PaneWorkspace.swift", in: files)
        let matched = Self.nsAppChains(in: workspace.stripped)
        try #require(!matched.isEmpty, "PaneWorkspace.swift's code no longer contains any NSApp. use - the Dock badge writer moved or was renamed, and this scan would pass on nothing")
        #expect(matched.contains("NSApp.dockTile.badgeLabel"), "the Dock tile write is no longer the NSApp use this scan expects: \(matched)")
        #expect(matched == ["NSApp.dockTile.badgeLabel"], "PaneWorkspace.swift touches NSApp beyond the one Dock tile write - window awareness must enter through `windows` and nowhere else: \(matched)")

        let prose = Self.collapsedDocProse(workspace.raw)
        #expect(!prose.contains("no `NSApp` read anywhere in this file"), "PaneWorkspace.swift's header still asserts there is no NSApp read anywhere in the file, which the Dock tile write at writeDockBadge() contradicts - AM-8 rewrites the claim to name the one use")
    }

    // MARK: - S7: P5.3 property S3.8, row W25

    /// **S7, P5.3 property S3.8 (row W25).** `bootstrap()` has exactly one
    /// production caller and it is not a view: the set of files under
    /// `Flightdeck/` whose CODE contains the call shape `.bootstrap()`
    /// equals the one-entry allowlist `{App/FlightdeckAppDelegate.swift}`,
    /// in both directions. The declaration (`func bootstrap()`, no dot) is
    /// not a match. Anti-vacuity: the walk found `UI/ConsoleRootView.swift`
    /// and `App/FlightdeckAppDelegate.swift` (both named as premises), and
    /// `Workspace/PaneWorkspace.swift` still declares the method.
    ///
    /// Production edit that makes it fail: re-add `workspace.bootstrap()`
    /// to `ConsoleRootView.onAppear` - the matched set gains
    /// `UI/ConsoleRootView.swift` (that is also where it sits today, before
    /// implementation: red on `unexpected` AND on `stale`, since the
    /// delegate does not call it yet).
    @Test func bootstrapIsCalledFromExactlyOneFileAndItIsTheDelegate() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this guard would pass vacuously")
        _ = try file("UI/ConsoleRootView.swift", in: files)
        _ = try file("App/FlightdeckAppDelegate.swift", in: files)
        let declaration = try file("Workspace/PaneWorkspace.swift", in: files)
        try #require(declaration.stripped.contains("func bootstrap()"), "PaneWorkspace.swift no longer declares bootstrap() - the token searched for may be stale")

        var callers: Set<String> = []
        var sites: [String] = []
        for f in files {
            for line in Self.linesContaining(".bootstrap()", in: f.stripped) {
                callers.insert(f.relativePath)
                sites.append("\(f.relativePath):\(line)")
            }
        }
        let allowlist: Set<String> = ["App/FlightdeckAppDelegate.swift"]

        let unexpected = callers.subtracting(allowlist)
        let stale = allowlist.subtracting(callers)
        #expect(unexpected.isEmpty, "bootstrap() is called from outside the delegate (a view's lifecycle, which the app must not depend on to start): \(sites)")
        #expect(stale.isEmpty, "the delegate no longer calls bootstrap(): \(stale)")
    }

    // MARK: - T-S10: P5.3 property S3.10, row W24

    /// **T-S10, P5.3 property S3.10 (row W24).** `noteConsoleRootViewAppeared()`
    /// is called from exactly one file, `UI/ConsoleRootView.swift`, and
    /// declared in `Workspace/PaneWorkspace.swift`. It is the observation
    /// that replaced `hasBootstrappedForTesting` in L4, and it is evidence
    /// of "the scene rendered this workspace" ONLY while the scene is its
    /// sole caller - a call from the delegate or from `bootstrap()` would
    /// make L4 pass vacuously again, which is the failure this scan exists
    /// to prevent. Both directions, so the rewritten L4 cannot go green on
    /// a counter nobody increments.
    ///
    /// Production edit that makes it fail: call `noteConsoleRootViewAppeared()`
    /// from `FlightdeckAppDelegate.runLaunchBootstrap()` or from
    /// `PaneWorkspace.bootstrap()` (`unexpected` gains that file); delete
    /// the call from `onAppear` (`stale` names `UI/ConsoleRootView.swift`
    /// - the state before implementation).
    @Test func noteConsoleRootViewAppearedIsCalledOnlyFromConsoleRootView() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this guard would pass vacuously")
        let declaration = try file("Workspace/PaneWorkspace.swift", in: files)
        try #require(declaration.stripped.contains("func noteConsoleRootViewAppeared()"), "PaneWorkspace.swift no longer declares noteConsoleRootViewAppeared()")
        _ = try file("UI/ConsoleRootView.swift", in: files)

        var callers: Set<String> = []
        for f in files where !Self.linesContaining(".noteConsoleRootViewAppeared()", in: f.stripped).isEmpty {
            callers.insert(f.relativePath)
        }
        let allowlist: Set<String> = ["UI/ConsoleRootView.swift"]

        #expect(callers.subtracting(allowlist).isEmpty, "noteConsoleRootViewAppeared() is called from outside ConsoleRootView, which makes L4's observation vacuous: \(callers.subtracting(allowlist))")
        #expect(allowlist.subtracting(callers).isEmpty, "ConsoleRootView no longer calls noteConsoleRootViewAppeared(): L4 polls a counter nothing increments")
    }

    // MARK: - T-W26: P5.3 property S3.9

    /// **T-W26, P5.3 property S3.9 (row W26).** The LAST top-level
    /// statement of `applicationDidFinishLaunching`'s body is
    /// `runLaunchBootstrap()`, and that method's own body contains
    /// `workspace.bootstrap()` - so bootstrap (which starts the hook
    /// listener) runs after every consumer of a hook-driven event is
    /// installed. Paired with S5 at the other end (`SignalPolicy.install`
    /// first). A tripwire, not semantic enforcement: blind to work moved
    /// into a helper called from that last line.
    ///
    /// **Plan reconciliation, stated:** the plan's T-W26 names the last
    /// statement as `workspace.bootstrap()`, while its change C-A wraps
    /// that call in `runLaunchBootstrap()` and S7 requires the call to
    /// live in this file either way. Both are satisfied by asserting the
    /// WRAPPER is last and the wrapper CONTAINS the call.
    ///
    /// Production edit that makes it fail: move `runLaunchBootstrap()`
    /// above `UNUserNotificationCenter.current().delegate = self` (the last
    /// statement becomes the `if !AppRuntimeConfig...` line, which is also
    /// the state before implementation); empty `runLaunchBootstrap()`.
    @Test func runLaunchBootstrapIsTheLastStatementOfApplicationDidFinishLaunchingAndCallsBootstrap() throws {
        let files = try scanFlightdeckDirectory()
        let delegate = try file("App/FlightdeckAppDelegate.swift", in: files)

        let launchBody = try Self.methodBody(startingWith: "func applicationDidFinishLaunching(", in: delegate.stripped)
        let last = try #require(Self.lastTopLevelStatement(in: launchBody), "applicationDidFinishLaunching has an empty body")
        #expect(last.hasPrefix("runLaunchBootstrap()"), "the last statement of applicationDidFinishLaunching is not runLaunchBootstrap(); it is: \(last)")

        let bootstrapBody = try Self.methodBody(startingWith: "func runLaunchBootstrap()", in: delegate.stripped)
        #expect(bootstrapBody.contains("workspace.bootstrap()"), "runLaunchBootstrap() does not call workspace.bootstrap()")
    }

    // MARK: - F2a: P5.3, no PaneCommands item is ever disabled

    /// **Row F2a (P5.3).** No `.disabled` modifier appears in
    /// `App/PaneCommands.swift`'s CODE - the never-disabled rule holds at
    /// zero windows for a second reason (a disabled item is a dead
    /// feature, and Cmd-N disabled leaves only the Dock) as well as the
    /// usual one. Anti-vacuity: the file exists and constructs at least
    /// one `Button(` in code. Expected green before implementation: it
    /// pins an absence that holds today.
    ///
    /// Production edit that makes it fail: add `.disabled(workspace.panes.isEmpty)`
    /// to any item in `PaneCommands`.
    @Test func noPaneCommandsItemIsEverDisabled() throws {
        let files = try scanFlightdeckDirectory()
        let commands = try file("App/PaneCommands.swift", in: files)
        try #require(!Self.linesContaining("Button(", in: commands.stripped).isEmpty, "PaneCommands.swift declares no Button( in code - the scan is reading the wrong file")

        let disabled = Self.linesContaining(".disabled", in: commands.stripped)
        #expect(disabled.isEmpty, "PaneCommands has a .disabled item, which leaks its key equivalent into a live TUI and is a dead feature at zero windows: lines \(disabled)")
    }
}
