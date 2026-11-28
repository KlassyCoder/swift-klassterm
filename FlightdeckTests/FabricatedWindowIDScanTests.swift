import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 3, property A3-P3: nothing in the app fabricates a
/// window id except the two places that mint one for a window SwiftUI is
/// about to create.
///
/// **Why this scan exists rather than a type.** Amendment 3 section 3
/// considered and rejected both a distinct `LiveWindowID` type (candidate
/// A) and removing `WindowID`'s zero-argument initializer (candidate B),
/// and ruled candidate C: the un-windowed teardown entry points cease to
/// exist, so no production path can reach the presenting code without a
/// real window in hand. The type system's contribution is the ABSENCE of
/// a defaulted or overloaded entry point, and absence is exactly what
/// Swift will let the next author undo at a call site: `inWindow:
/// WindowID()` compiles anywhere. This scan is what makes the absence
/// durable, and it is the one guard that would have caught all five
/// fabrication sites in a single run.
///
/// **The rule.** The set of relative paths under `Flightdeck/` whose
/// comment-stripped code contains the token `WindowID()` must EQUAL
/// `{"App/PaneCommands.swift", "Workspace/WindowRecord.swift"}`. Equality,
/// not subset, in both directions: a new fabrication fails, and a minting
/// site that quietly disappears also fails rather than silently shrinking
/// the guarded set (AM-2's tightening of S3.4, the same reason A2-P5's
/// roster is an equality).
///
/// **The left side is derived, never hand-listed.** It comes from a walk
/// of `Flightdeck/` resolved from `#filePath`, the same whole-tree-walk
/// technique `LaunchWiringSourceScanTests`, `DeleteCallSiteScanTests` and
/// `WindowScopedSelectionSourceScanTests` each carry, duplicated per this
/// suite's precedent of one self-contained walk per scan file.
///
/// **Observable boundary: the source text, and nothing more.** A green
/// here says only that no file outside the two allowed ones contains the
/// token in code. It does NOT say that the two allowed sites mint
/// correctly, that any windowed function is reached, or that a prompt an
/// id names is presentable; those are A3-P1, A3-P2 and A3-P7's jobs at the
/// `PaneWorkspace` boundary.
///
/// **Known limits, written down rather than papered over.**
/// 1. `WindowID ()` with a space between the name and the parentheses is
///    not matched. Recorded as a limit, not a gap worth a tokenizer: no
///    Swift formatter in this project produces it and the matcher
///    self-test pins the behaviour so a future reader is not surprised.
/// 2. `strippingComments` preserves string literals verbatim by design
///    (`LaunchWiringSourceScanTests` documents that it errs toward KEEPING
///    text, so an edge it does not model can only produce a visible false
///    red, never a silent false green). A `"WindowID()"` inside a log
///    message would therefore be flagged. Measured today: zero such
///    literals under `Flightdeck/`.
/// 3. Comments are the noise this scan would otherwise drown in:
///    `App/PaneCommands.swift:44` names `WindowID()` in prose. Stripping
///    first is what lets the rule be an exact set over CODE. Test files
///    are outside the walk entirely (it roots at `Flightdeck/`, never the
///    repo root), which the scanned-set guard below asserts by name.
@Suite("Fabricated window id scan (P5.3 Amendment 3, A3-P3)")
struct FabricatedWindowIDScanTests {
    /// The two places that may invent a `WindowID`, each minting an id for
    /// a window that is about to exist:
    ///
    /// - `App/PaneCommands.swift`: "New Window" and the workstream
    ///   tear-off both call `openWindow(id: "console", value: WindowID())`,
    ///   which is SwiftUI's own presented value for a window it is being
    ///   asked to create. There is no live window to name, because the
    ///   window does not exist yet.
    /// - `Workspace/WindowRecord.swift`: `init(id: WindowID = WindowID(), ...)`
    ///   is the persisted row's identity at the moment the row is created.
    ///
    /// Handed by Amendment 3 section 3 point 3 as an input to verify, and
    /// re-derived against the tree before being typed here.
    static let allowed: Set<String> = [
        "App/PaneCommands.swift",
        "Workspace/WindowRecord.swift",
    ]

    struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/FabricatedWindowIDScanTests.swift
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

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// Every 1-based line in `stripped` carrying a bare `WindowID()`
    /// fabrication, in order of appearance.
    ///
    /// Byte rule, the same shape A2-P5's `propertyReads(in:)` uses: the
    /// needle is the whole token `WindowID()`, so `WindowID(uuid)` and
    /// `WindowIDFactory()` never contain it; and the byte before the
    /// needle must not be an identifier byte, so `MyWindowID()` is not a
    /// fabrication of `WindowID`. A leading `.` is deliberately accepted
    /// (`Foo.WindowID()` is still a fabrication).
    static func fabricationLines(in stripped: String) -> [Int] {
        let hay = Array(stripped.utf8)
        let needle = Array("WindowID()".utf8)
        var found: [Int] = []
        var line = 1
        var i = 0
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i + needle.count <= hay.count, hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = i == 0 || !isIdentifierByte(hay[i - 1])
                if beforeOK { found.append(line) }
            }
            i += 1
        }
        return found
    }

    private func fabricators(in files: [ScannedFile]) -> Set<String> {
        Set(files.filter { !Self.fabricationLines(in: $0.stripped).isEmpty }.map(\.relativePath))
    }

    // MARK: - Anti-vacuity (a): the walk really walked, and it walked Flightdeck/

    /// **A3-P3 anti-vacuity (a).** A walk that stopped recursing, or one
    /// rooted somewhere other than `Flightdeck/`, would make the rule below
    /// pass on an empty or wrong left side. This names the file the rule is
    /// about to accuse (`Workspace/PaneWorkspace.swift`) and both allowed
    /// files, and it refuses a repo-root walk by name: under a repo-root
    /// walk every relative path would begin `Flightdeck/` or
    /// `FlightdeckTests/`, and the 25 `WindowID()` sites in the test target
    /// would be swept in as fabrications.
    ///
    /// Production edit that makes it fail: rename `Flightdeck/Workspace/`
    /// (to `Flightdeck/Model/`, say) without updating this suite - the
    /// named-file assertions go from present to absent.
    ///
    /// **Green at `8c3074a` by design**: this is the guard that makes the
    /// rule's red attributable, so it must be green before the rule is red.
    @Test func theScannedSetIsDerivedFromFlightdeckAndNamesTheFilesTheRuleDependsOn() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - the rule below would compare an empty set and pass vacuously")
        let paths = files.map(\.relativePath)

        #expect(paths.contains("Workspace/PaneWorkspace.swift"), "the walk did not reach Workspace/PaneWorkspace.swift, the file A3-P3 is written to accuse: \(paths.prefix(20))")
        #expect(paths.contains("App/PaneCommands.swift"), "the walk did not reach App/PaneCommands.swift, an allowed minting site")
        #expect(paths.contains("Workspace/WindowRecord.swift"), "the walk did not reach Workspace/WindowRecord.swift, an allowed minting site")

        let escapedRoot = paths.filter { $0.hasPrefix("Flightdeck/") || $0.hasPrefix("FlightdeckTests/") }
        #expect(escapedRoot.isEmpty, "the walk is rooted at the repo root, not at Flightdeck/ - the test target's own WindowID() sites would be scanned: \(escapedRoot.prefix(10))")
    }

    // MARK: - Anti-vacuity (b): the allowed entries really do contain the token

    /// **A3-P3 anti-vacuity (b).** The rule is an equality, so it could be
    /// satisfied by a left side that is empty for the wrong reason - a
    /// matcher regression that matches nothing would make `fabricators`
    /// empty and `allowed` would then be the only thing left to blame. This
    /// asserts, through the SAME matcher the rule uses, that each allowed
    /// entry actually carries the token at a named line count, so a matcher
    /// that regresses to the empty set fails HERE as well as in the rule.
    ///
    /// Both halves are positive assertions; there is no negative arm to be
    /// vacuous.
    ///
    /// Production edit that makes it fail: change
    /// `App/PaneCommands.swift:51` and `:195` to open a window with an id
    /// minted somewhere else (`value: WindowRecord().id`, say), so the file
    /// no longer contains a bare `WindowID()` - its line list moves from
    /// two entries to zero.
    ///
    /// **Green at `8c3074a` by design**, for the same reason as (a).
    @Test func bothAllowedMintingSitesActuallyContainTheToken() throws {
        let files = try scanFlightdeckDirectory()
        for path in Self.allowed.sorted() {
            let match = files.first(where: { $0.relativePath == path })
            let file = try #require(match, "allowed entry \(path) is not in the scanned set at all - the allowlist names a file that no longer exists")
            let lines = Self.fabricationLines(in: file.stripped)
            #expect(!lines.isEmpty, "allowed entry \(path) contains no bare WindowID() in code - either the minting site moved or the matcher has regressed to matching nothing")
        }
    }

    // MARK: - Anti-vacuity (c): the matcher, over literal text (row A3-R15)

    /// **Row A3-R15, the mandatory trailing-junk row for this amendment's
    /// first new parser.** Exactly the bare fabrication matches: a plain
    /// `WindowID()`, a defaulted parameter's `= WindowID()`, and a
    /// dot-qualified `Foo.WindowID()`. NOT matched: `WindowID(uuid)` (the
    /// needle is the whole token, parentheses included), `MyWindowID()`
    /// (the byte before is an identifier byte), `WindowIDFactory()` (the
    /// needle does not occur), `WindowID ()` with a space (a recorded
    /// limit, pinned so it is a known behaviour rather than a surprise),
    /// and a comment-only mention, which the stripper removes before the
    /// matcher ever sees it.
    ///
    /// **No production edit can make this fail**, and that is stated rather
    /// than dressed up: it is the matcher's own self-test. The edits that
    /// make it fail are matcher regressions, and each case above pins one -
    /// matching `WindowID(` instead of `WindowID()` reddens the
    /// `WindowID(uuid)` case; dropping the byte-before rule reddens the
    /// `MyWindowID()` case; scanning `raw` instead of `stripped` reddens
    /// the comment case.
    ///
    /// **Green at `8c3074a` by design.**
    @Test func theMatcherCatchesTheBareFabricationAndNotItsTrailingJunkNeighbours() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            openWindow(id: "console", value: WindowID())
            init(id: WindowID = WindowID(), ordinal: Int) {}
            let q = Flightdeck.WindowID()
            let a = WindowID(uuid)
            let b = MyWindowID()
            let c = WindowIDFactory()
            let d = WindowID ()
            // a fabricated WindowID() named only in prose
            """)
        // Lines 1, 2 and 3 of the sample, counted by hand from the literal
        // above: the stripper keeps newlines, so the comment on line 8
        // leaves an empty line 8 rather than shifting the earlier ones.
        let matched: [Int] = Self.fabricationLines(in: sample)
        let expectedLines: [Int] = [1, 2, 3]
        #expect(matched == expectedLines, "the matcher did not find exactly the three bare fabrications on lines 1, 2 and 3: \(matched)")

        // Each rejected shape alone, so a single failing case names itself.
        #expect(Self.fabricationLines(in: "let a = WindowID(uuid)").isEmpty, "WindowID(uuid) is a real id built from a value, not a fabrication")
        #expect(Self.fabricationLines(in: "let b = MyWindowID()").isEmpty, "MyWindowID() is a different type; the byte before the needle is an identifier byte")
        #expect(Self.fabricationLines(in: "let c = WindowIDFactory()").isEmpty, "WindowIDFactory() does not contain the token WindowID()")
        #expect(Self.fabricationLines(in: "let d = WindowID ()").isEmpty, "WindowID () with a space is a recorded limit of this matcher, not a match")
        #expect(Self.fabricationLines(in: LaunchWiringSourceScanTests.strippingComments("// WindowID() in a comment")).isEmpty, "a comment-only mention was matched - the input is not comment-stripped")

        // The positive controls for the same three shapes, so a matcher
        // that rejects everything cannot pass the five negatives above.
        #expect(Self.fabricationLines(in: "let a = WindowID()") == [1])
        #expect(Self.fabricationLines(in: "init(id: WindowID = WindowID())") == [1])
        #expect(Self.fabricationLines(in: "let q = Flightdeck.WindowID()") == [1])
    }

    // MARK: - The rule (property A3-P3, rows A3-R13 and A3-R15)

    /// **Property A3-P3.** No file under `Flightdeck/` fabricates a window
    /// id except the two that mint one for a window being created.
    ///
    /// Production edit that makes it fail (A3-P3's named falsifier): re-add
    /// to `PaneWorkspace` the un-windowed convenience overload
    /// `func closeDecision(forPaneClosing id: PaneID) async -> CloseDecision
    /// { await closeDecision(forPaneClosing: id, inWindow: WindowID()) }` -
    /// the derived set gains `Workspace/PaneWorkspace.swift` and the
    /// equality moves from the two-entry allowlist to a three-entry set.
    ///
    /// **RED at `8c3074a` by design, and this is section 9 step 2.** At the
    /// tree this was written against, `Workspace/PaneWorkspace.swift`
    /// fabricates a window id at five lines (`:2235`, `:2422`, `:2432`,
    /// `:2480`, `:2738`), one of them - `:2738`, `performTeardown`'s
    /// un-windowed overload - on a path production actually takes, which is
    /// the defect A3-1 exists to fix. A3-1's five deletions turn this
    /// green. A scan written after its subject is repaired has never been
    /// seen failing.
    @Test func nothingUnderFlightdeckFabricatesAWindowIDExceptTheTwoMintingSites() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this equality would be between two constants")

        let found = fabricators(in: files)
        let offenders = found.subtracting(Self.allowed).sorted()
        let detail: [String] = offenders.map { (path: String) -> String in
            let match = files.first(where: { $0.relativePath == path })
            let lines: [Int] = match.map({ Self.fabricationLines(in: $0.stripped) }) ?? []
            return "\(path) at line(s) \(lines)"
        }
        // An empty offender set with a failing equality means the other
        // direction: an allowed minting site no longer contains the token.
        let report: String = detail.isEmpty
            ? "(no extra file; an allowed minting site has instead gone missing - derived set was \(found.sorted()))"
            : detail.joined(separator: ", ")
        #expect(found == Self.allowed, "files fabricating a WindowID() outside the two minting sites: \(report)")
    }
}
