import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 1, two source scans whose observable boundary is the
/// source text and nothing more (stated, per the amendment's section 0):
///
/// - **Row AM-R16.** `WindowRegistry.swift`'s CODE no longer touches
///   `window.identifier` (nor constructs an `NSUserInterfaceItemIdentifier`).
///   AM-2 deletes the round trip outright, closing the [unverified]
///   SwiftUI-interference question by removal rather than measurement, and
///   deleting the `UUID(uuidString:)` parse of a foreign string with it.
///   The mandatory trailing-junk row for a new parser is discharged by
///   that deletion, which this scan is what keeps deleted.
/// - **Property AM-P9.** No discharge rule reads `frontmostWindowID`. The
///   set of functions in `PaneWorkspace.swift` whose bodies read
///   `windows.frontmostWindowID` is a SUBSET of a three-entry allowlist
///   (`revealPane`, `showWorkstreamInFrontWindow`, `hostIfUnhosted`), and
///   contains the two the amendment names as readers. **The allowlist has
///   three entries, not the amendment's two**: AM-6 point 1 specifies
///   `hostIfUnhosted` as reading `frontmostWindowID`, so a two-entry
///   equality would go red the moment AM-6 lands. Reported in the run
///   record rather than silently widened.
///
/// **Extended at P5.3 Amendment 3 with property A3-P4**, which uses the
/// same resolver to state the OTHER half of the partition:
///
/// - **A3-P4 half (a)** widens AM-P9's allowlist to four and requires
///   `commandTargetWindowID`, the single seam A3-2 routes every
///   Panes-menu command through.
/// - **A3-P4 half (b)** is the symmetrical keyness rule, an EQUALITY on
///   `{selectPane, cycleSelection, dischargeForKeyWindow}`, plus a second
///   equality on `windows.isKeyWindow(`'s one caller. The rule the two
///   halves encode: a command that needs a DESTINATION resolves the front
///   window; a rule that asserts the user is LOOKING at something
///   resolves the key window.
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`;
/// the enclosing-declaration resolver walks backward from a matching line
/// to the nearest `func <name>(` or computed-property `var <name>: ... {`
/// declaration, which in this file's formatting is the enclosing
/// construct (a `Task { }` or closure inside a function still resolves to
/// that function). Same whole-tree-walk technique as
/// `DeleteCallSiteScanTests`, duplicated per this suite's precedent.
@Suite("WindowRegistry and frontmost-window source scans (P5.3 Amendment 1)")
struct WindowRegistryAmendmentScanTests {
    static let registryFile = "Workspace/WindowRegistry.swift"
    static let workspaceFile = "Workspace/PaneWorkspace.swift"

    /// The two tokens AM-2 deletes from the registry's code.
    static let identifierTokens = [".identifier", "NSUserInterfaceItemIdentifier"]

    /// The read AM-P9 governs.
    static let frontmostToken = "windows.frontmostWindowID"

    /// The functions permitted to read it (see the header for the third).
    ///
    /// **Fourth entry, P5.3 Amendment 3, A3-P4 half (a):**
    /// `commandTargetWindowID`, the single seam every Panes-menu command
    /// resolves its destination through after A3-2. The three menu
    /// presenters and `requestCloseOfCommandTargetPane` read the SEAM,
    /// not the token, so none of them appears here.
    ///
    /// **Fifth entry, A3-1 point 4: `performTeardown`.** Flagged by this
    /// scan on its first appearance, which is the scan working: a new
    /// site has to be classified by a human, and this comment is that
    /// classification, not a note that it was waved through.
    ///
    /// **The classification.** The row-22 re-ask is choosing which window
    /// shows a dialog after the window that asked for it has gone. That
    /// is a DESTINATION decision, and there is no keyness claim anywhere
    /// in it: nothing here asserts the user is looking at anything. It
    /// therefore belongs on the frontmost side of A3-2 point 5's
    /// partition, the same side as the three entries above it.
    ///
    /// **`keyWindowID` would be affirmatively WRONG here, not merely
    /// inconsistent.** It is nil for a sheet's whole lifetime, so a
    /// re-ask resolved through keyness while a sheet was up would land on
    /// no window at all - reproducing finding 2.1's outcome (a confirmed
    /// teardown ending in silence) by a different mechanism. An attempt
    /// to "fix" this entry by switching it to keyness fails half (b)'s
    /// EQUALITY, which is the assertion that exists for exactly that.
    ///
    /// **Why it is not routed through the seam instead.** Two reasons.
    /// The seam is for the menu, not a global chokepoint on every
    /// frontmost read: A3-2 deliberately leaves `revealPane`,
    /// `hostIfUnhosted` and `showWorkstreamInFrontWindow` reading the
    /// token directly, and routing only `performTeardown` through
    /// `commandTargetWindowID` would be inconsistent with all three. And
    /// this read is not a peer of the seam at all: it is the FALLBACK arm
    /// of a two-arm resolution whose first arm is the recorded owner
    /// (`openWindowIDs.contains(windowID) ? windowID : frontmostWindowID`),
    /// and `commandTargetWindowID` has no owner concept to express.
    ///
    /// **Finding 2.3's defect was never "more than one call site".** It
    /// was two sites answering the same kind of question with DIFFERENT
    /// facts, `keyWindowID` against `frontmostWindowID`, in adjacent menu
    /// items. Five sites writing the identical expression is not that
    /// defect.
    static let frontmostReaderAllowlist: Set<String> = ["revealPane", "showWorkstreamInFrontWindow", "hostIfUnhosted", "commandTargetWindowID", "performTeardown"]

    /// The readers that must be present or the subset assertion is
    /// vacuous. Amendment 1's AM-4 names the first two; A3-P4 half (a)
    /// adds `commandTargetWindowID` and requires it, so a menu that
    /// quietly reverts to keyness fails here rather than shrinking the
    /// guarded set to nothing.
    ///
    /// **`performTeardown` is deliberately NOT here**, though it is on
    /// the permitted set above. `T-A3-1b` already pins the frontmost
    /// fallback BY VALUE, at the model boundary, where it belongs. A
    /// source-text requirement on top of that would mean an intentional
    /// future removal of the fallback surfaced first as a scan failure
    /// rather than as the behavioural failure it actually is, which is
    /// the wrong layer to catch it in. Permitted, not required.
    static let frontmostReadersRequired: Set<String> = ["revealPane", "showWorkstreamInFrontWindow", "commandTargetWindowID"]

    /// **A3-P4 half (b).** The keyness token, and the EXACT set of
    /// functions allowed to read it.
    ///
    /// The partition A3-2 point 5 rules, stated so the next site does not
    /// have to guess: **a command that needs a DESTINATION resolves the
    /// front window; a rule that asserts the user is LOOKING at something
    /// resolves the key window.** An ordinal is a coordinate printed in
    /// one specific rail, so `selectPane(atOrdinal:)` and
    /// `cycleSelection(by:)` are "looking at" facts; a discharge is a
    /// claim the user saw a badge.
    ///
    /// **Equality, not subset**, in both directions: a targeting site that
    /// switches back to keyness must fail, and so must a keyness rule that
    /// quietly disappears.
    static let keyWindowToken = "windows.keyWindowID"
    static let keyWindowReaders: Set<String> = ["selectPane", "cycleSelection", "dischargeForKeyWindow"]

    /// **Beyond A3-P4 as written, and reported as a deviation.** A3-2
    /// point 5 names FOUR members of the keyness half of the partition;
    /// the fourth, `setSelectedPaneID`'s discharge gate, does not read
    /// `windows.keyWindowID` at all. It calls `windows.isKeyWindow(_:)`
    /// (`PaneWorkspace.swift:1206`), so the token-based rule above is
    /// structurally blind to it and half (b) would have enforced a
    /// three-member partition while the design states four. This second
    /// token closes that, at the cost of one more equality.
    static let isKeyWindowToken = "windows.isKeyWindow("
    static let isKeyWindowReaders: Set<String> = ["setSelectedPaneID"]

    private struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WindowRegistryAmendmentScanTests.swift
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
            results.append(ScannedFile(relativePath: relativePath, raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results
    }

    private func file(_ relativePath: String, in files: [ScannedFile]) throws -> ScannedFile {
        try #require(files.first(where: { $0.relativePath == relativePath }), "\(relativePath) not found by the scan")
    }

    /// The declaration shapes the resolver recognises. The second is new
    /// at P5.3 Amendment 3 and is **not optional machinery**: A3-P4 half
    /// (a) requires the set of `frontmostWindowID` readers to CONTAIN
    /// `commandTargetWindowID`, which A3-2 declares as a computed
    /// property, and a resolver that only knows `func` could never name
    /// it. The same gap is already live at `f9a3609`: `commandTargetPane`
    /// is a computed `var` at `PaneWorkspace.swift:1893`, and its
    /// `windows.keyWindowID` read at `:1894` resolved to
    /// `clearPendingWorktreeCloseRequest`, the nearest preceding `func` -
    /// a scan naming the wrong function in its own failure message.
    ///
    /// **Amendment 3 A3-P4 says "no new machinery is built". That is
    /// wrong, and this is the machinery.**
    static let functionDeclarationPattern = #"func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\("#

    /// A computed property: `var <name>: <type>` followed by an opening
    /// brace, with **no `=` between the colon and the brace**, which is
    /// what separates a computed property from a stored one carrying a
    /// `didSet`/`willSet` block (`var x: Int = 0 {`) or a plain stored
    /// property (no brace at all).
    static let computedPropertyDeclarationPattern = #"var\s+([A-Za-z_][A-Za-z0-9_]*)\s*:[^=]*\{"#

    /// The declared name on `line`, if the line opens a function or a
    /// computed property. When a line somehow opens both, the one that
    /// starts earlier wins, so the enclosing construct is named rather
    /// than a nested one.
    static func declaredName(on line: String) -> String? {
        var bestName: String?
        var bestOffset = Int.max
        let candidates: [(pattern: String, keyword: String)] = [
            (Self.functionDeclarationPattern, "func"),
            (Self.computedPropertyDeclarationPattern, "var"),
        ]
        for candidate in candidates {
            guard let range = line.range(of: candidate.pattern, options: .regularExpression) else { continue }
            let match = String(line[range])
            let afterKeyword = match.dropFirst(candidate.keyword.count).drop(while: { $0 == " " || $0 == "\t" })
            let name = String(afterKeyword.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
            guard !name.isEmpty else { continue }
            let offset = line.distance(from: line.startIndex, to: range.lowerBound)
            if offset < bestOffset {
                bestOffset = offset
                bestName = name
            }
        }
        return bestName
    }

    /// `(function name, 1-based line)` for every line of `stripped` that
    /// contains `token`, resolved to the nearest preceding function or
    /// computed-property declaration. A match with no preceding
    /// declaration resolves to `"<none>"`, so a top-level read is named
    /// rather than dropped.
    ///
    /// **Known limit, pinned by the self-test rather than left to be
    /// discovered:** a read inside a stored property's `didSet`/`willSet`
    /// block resolves to whatever construct precedes that property, not
    /// to the property. `PaneWorkspace` has no such read today, and the
    /// alternative is brace counting.
    static func readers(of token: String, in stripped: String) -> [(function: String, line: Int)] {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [(function: String, line: Int)] = []
        for (index, line) in lines.enumerated() where line.contains(token) {
            var function = "<none>"
            var cursor = index
            while cursor >= 0 {
                if let name = declaredName(on: lines[cursor]) {
                    function = name
                    break
                }
                cursor -= 1
            }
            result.append((function: function, line: index + 1))
        }
        return result
    }

    // MARK: - Anti-vacuity

    /// The walk found both files, and each still declares the thing the
    /// property below is about, in CODE (`adopt(` for the registry;
    /// `revealPane(` for the workspace).
    @Test func theScanFindsBothFilesAndTheirSubjectsInCode() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let registry = try file(Self.registryFile, in: files)
        let workspace = try file(Self.workspaceFile, in: files)
        #expect(registry.stripped.contains("func adopt("), "WindowRegistry.swift no longer declares adopt(_:as:) in code")
        #expect(workspace.stripped.contains("func revealPane("), "PaneWorkspace.swift no longer declares revealPane(id:) in code")
        #expect(workspace.stripped.contains("func showWorkstreamInFrontWindow("), "PaneWorkspace.swift no longer declares showWorkstreamInFrontWindow(_:) in code")
        // A3-P4 half (b)'s subjects, so its equality cannot pass on a set
        // that emptied because the functions were renamed.
        #expect(workspace.stripped.contains("func dischargeForKeyWindow("), "PaneWorkspace.swift no longer declares dischargeForKeyWindow(reason:) in code")
        #expect(workspace.stripped.contains("func setSelectedPaneID("), "PaneWorkspace.swift no longer declares setSelectedPaneID(_:) in code")
    }

    /// The enclosing-function resolver, over literal text: a read inside a
    /// function resolves to it; a read inside a nested closure in that
    /// function still resolves to it; a read in a later function resolves
    /// to the later one; a read before any function resolves to `<none>`;
    /// a read that exists only in a comment is not a read.
    @Test func theReaderResolverNamesTheEnclosingFunction() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            let top = windows.frontmostWindowID
            func first(id: PaneID) {
                if let key = windows.frontmostWindowID { }
                Task { [weak self] in
                    _ = self?.windows.frontmostWindowID
                }
            }
            // windows.frontmostWindowID in a comment
            private func second(_ id: WorkstreamID) {
                guard let w = windows.frontmostWindowID else { return }
            }
            """)
        let found = Self.readers(of: Self.frontmostToken, in: sample)
        #expect(found.map(\.function) == ["<none>", "first", "first", "second"], "resolved \(found)")
        #expect(found.map(\.line) == [1, 3, 5, 10])
    }

    /// **The trailing-junk row for the resolver's new computed-property
    /// arm (P5.3 Amendment 3).** A read in a single-line computed property
    /// resolves to it; a STORED property with a type annotation and no
    /// brace is not a declaration the walk stops at, so a read after it
    /// inside a function still resolves to the function; a local
    /// `var local: Int = 0` likewise; a multi-line computed property
    /// resolves to itself; and a read inside a stored property's `didSet`
    /// resolves to the preceding construct, which is this arm's one known
    /// limit and is pinned here rather than left to be discovered.
    ///
    /// **No production edit can make this fail**; it is the resolver's own
    /// self-test. The regressions it pins: dropping the `[^=]*` guard
    /// makes `var stored: WindowID? = nil` and `var local: Int = 0` look
    /// like declarations (the `after` case moves to `local`); dropping the
    /// arm entirely moves the `target` and `multi` cases to `<none>` and
    /// `after`.
    @Test func theReaderResolverAlsoNamesAnEnclosingComputedProperty() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            var target: WindowID? { windows.frontmostWindowID }
            var stored: WindowID? = nil
            func after() {
                var local: Int = 0
                _ = windows.frontmostWindowID
            }
            var multi: WindowID? {
                windows.frontmostWindowID
            }
            var observed: Int = 0 {
                didSet { _ = windows.frontmostWindowID }
            }
            // windows.frontmostWindowID in a comment
            """)
        let found = Self.readers(of: Self.frontmostToken, in: sample)
        // The fourth entry is the known limit: a didSet read resolves to
        // `multi`, the construct before the stored property, not to
        // `observed`. Stated as the expected value so it is a decision.
        #expect(found.map(\.function) == ["target", "after", "multi", "multi"], "resolved \(found)")
        #expect(found.map(\.line) == [1, 5, 8, 11])
    }

    // MARK: - Row AM-R16

    /// **Row AM-R16.** `WindowRegistry.swift`'s code contains neither
    /// `.identifier` nor `NSUserInterfaceItemIdentifier`. Red at `7420ada`
    /// by design: `adopt(_:as:)` writes `window.identifier` and
    /// `windowID(from:)` parses it back. Production edit that makes it fail
    /// after the fix: resolve a notification's window through
    /// `window.identifier` again (the offender list gains that line).
    @Test func theRegistryNoLongerReadsOrWritesWindowIdentifier() throws {
        let files = try scanFlightdeckDirectory()
        let registry = try file(Self.registryFile, in: files)
        var offenders: [String] = []
        for token in Self.identifierTokens {
            for (index, line) in registry.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where line.contains(token) {
                offenders.append("\(Self.registryFile):\(index + 1): \(token)")
            }
        }
        #expect(offenders.isEmpty, "WindowRegistry.swift still round-trips a WindowID through window.identifier, a property SwiftUI may own: \(offenders)")
    }

    // MARK: - Property AM-P9

    /// **T-AM-P9, the scan half.** Every function in `PaneWorkspace.swift`
    /// that reads `windows.frontmostWindowID` is in the allowlist, and the
    /// two AM-4 names as readers are present (anti-vacuity: at `7420ada`
    /// nothing reads it, so the subset half alone would pass on an empty
    /// set - the required-readers half is what is red today). Production
    /// edit that makes it fail after the fix: change
    /// `dischargeForKeyWindow`'s `windows.keyWindowID` to
    /// `windows.frontmostWindowID` (`unexpected` gains
    /// `dischargeForKeyWindow`).
    @Test func onlyTargetingRulesReadTheFrontmostWindow() throws {
        let files = try scanFlightdeckDirectory()
        let workspace = try file(Self.workspaceFile, in: files)
        let found = Self.readers(of: Self.frontmostToken, in: workspace.stripped)
        let readers = Set(found.map(\.function))

        let missing = Self.frontmostReadersRequired.subtracting(readers)
        #expect(missing.isEmpty, "the targeting rule(s) AM-4 specifies do not read frontmostWindowID: \(missing.sorted()); readers today: \(readers.sorted())")

        let unexpected = readers.subtracting(Self.frontmostReaderAllowlist)
        #expect(unexpected.isEmpty, "a rule outside the targeting allowlist reads frontmostWindowID - a best-guess targeting fact used as a discharge fact: \(found.filter { unexpected.contains($0.function) })")
    }

    // MARK: - Property A3-P4 half (b): the keyness half of the partition

    /// **A3-P4 half (b).** The set of functions in `PaneWorkspace.swift`
    /// reading `windows.keyWindowID` EQUALS
    /// `{selectPane, cycleSelection, dischargeForKeyWindow}`. Equality in
    /// both directions, asserted as two named halves so a red is
    /// attributable by value rather than by test name: a targeting site
    /// that switches back to keyness fails the second, and a keyness rule
    /// that quietly disappears fails the first.
    ///
    /// Production edit that makes it fail after A3-2: restore
    /// `presentWorktreesSheetInFrontWindow` to `windows.keyWindowID` -
    /// `unexpected` gains that function. The paired edit for half (a) is
    /// changing `dischargeForKeyWindow` to `windows.frontmostWindowID`,
    /// which moves BOTH halves (half (a)'s `unexpected` gains it, this
    /// half's `missing` gains it); the two are deliberately not merged.
    ///
    /// **RED at `f9a3609` by design.** Today five functions outside the
    /// partition read keyness: `commandTargetPane` and the four menu
    /// command sites (`presentProjectChooserInKeyWindow`,
    /// `presentNewWorktreeSheetInKeyWindow`,
    /// `presentWorktreesSheetInKeyWindow`,
    /// `requestCloseOfCommandTargetPane`). That is finding 2.3: two items
    /// in one menu disagreeing about which window they mean. A3-2 turns
    /// this green by routing all five through `commandTargetWindowID`.
    @Test func onlyLookingAtRulesReadTheKeyWindow() throws {
        let files = try scanFlightdeckDirectory()
        let workspace = try file(Self.workspaceFile, in: files)
        let found = Self.readers(of: Self.keyWindowToken, in: workspace.stripped)
        let readers = Set(found.map(\.function))
        // Anti-vacuity, the guard AM-P9 already carries: without this, a
        // token that stopped appearing at all would satisfy the subset
        // half silently.
        try #require(!readers.isEmpty, "nothing in PaneWorkspace.swift reads \(Self.keyWindowToken) - the token or the receiver name has drifted and both halves below would be meaningless")

        let missing = Self.keyWindowReaders.subtracting(readers)
        #expect(missing.isEmpty, "a rule that asserts the user is LOOKING at something stopped reading keyness: \(missing.sorted()); readers today: \(readers.sorted())")

        let unexpected = readers.subtracting(Self.keyWindowReaders)
        #expect(unexpected.isEmpty, "a site outside the keyness half of A3-2's partition reads keyWindowID - a command that needs a DESTINATION must resolve commandTargetWindowID instead: \(found.filter { unexpected.contains($0.function) })")
    }

    /// **The fourth member of A3-2's keyness partition, which the token
    /// above cannot see.** `setSelectedPaneID`'s discharge gate asserts
    /// the user is looking at the pane before discharging its badge, and
    /// it does so through `windows.isKeyWindow(_:)` rather than
    /// `windows.keyWindowID`. Equality again, one entry.
    ///
    /// Production edit that makes it fail: change `setSelectedPaneID`'s
    /// gate to `windows.window(hosting:) == windows.frontmostWindowID` -
    /// `missing` gains `setSelectedPaneID`, and half (a)'s `unexpected`
    /// gains it too.
    ///
    /// **Green at `f9a3609`, and it closes a blindness with no current
    /// instance**: measured, exactly one reader today. Unproven until the
    /// probe in this slice's report runs.
    @Test func onlyTheSelectionDischargeGateAsksWhetherAWindowIsKey() throws {
        let files = try scanFlightdeckDirectory()
        let workspace = try file(Self.workspaceFile, in: files)
        let found = Self.readers(of: Self.isKeyWindowToken, in: workspace.stripped)
        let readers = Set(found.map(\.function))
        try #require(!readers.isEmpty, "nothing in PaneWorkspace.swift calls \(Self.isKeyWindowToken) - the guard below would pass on an empty set")

        let missing = Self.isKeyWindowReaders.subtracting(readers)
        #expect(missing.isEmpty, "the selection discharge gate stopped asking whether the host window is key: \(missing.sorted()); callers today: \(readers.sorted())")

        let unexpected = readers.subtracting(Self.isKeyWindowReaders)
        #expect(unexpected.isEmpty, "a site outside the keyness half of A3-2's partition asks whether a window is key: \(found.filter { unexpected.contains($0.function) })")
    }
}
