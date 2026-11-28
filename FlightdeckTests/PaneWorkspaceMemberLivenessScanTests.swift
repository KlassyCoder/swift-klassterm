import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, property A2-P6: no non-private member of
/// `PaneWorkspace` exists only for tests. Derived on BOTH sides: for every
/// type-level (exactly 4-space-indented), non-`private`, non-`fileprivate`
/// `func`/`var`/`let` declared in the comment-stripped
/// `Flightdeck/Workspace/PaneWorkspace.swift` whose name does not end in
/// `ForTesting`, there must be a dotted use (`.<name>`) in the CODE of some
/// OTHER file under `Flightdeck/`, or a bare / `self.` / `self?.` /
/// `Self.`-qualified use inside `PaneWorkspace.swift` on a line other than its own
/// declaration line(s). The flagged set must EQUAL `allowlist`.
///
/// **Why this exists beside AM-P2 rather than replacing it** (Amendment 2
/// section 5.2): AM-P2's left side is derived from the call SHAPE
/// `func <name>(inWindow`, an enumeration of one shape, and it requires a
/// caller in ANOTHER file. It caught `presentedPane(inWindow:)` at
/// `f93d985` (only an intra-file caller); it cannot see
/// `closeWindow(_:)` or `anyAttentionSurfaceExists`, two pure forwarders
/// on `PaneWorkspace` that production never calls (production closes
/// through `WindowRegistry.windowWillClose`, and `bootstrap()` wires the
/// attention-surface predicate to a closure over `windows` directly) while
/// nine and fifteen test references drive them. Neither is a live defect;
/// both are traps: a line added to either is silently dead in production
/// while several tests report it works, which is verbatim the P5.3
/// review's finding 1. This scan accepts an intra-file caller (so it would
/// NOT have caught `presentedPane(inWindow:)`) and catches both traps.
/// Two scans, two failure messages, two different properties.
///
/// **Observable boundary: the source text.** A green says every
/// non-private member's NAME appears as a use somewhere in production
/// code; it does not say the use is reached. **Known limits, both
/// directions, stated rather than discovered later.** Toward a false
/// FLAG: a member used intra-file only through a key path (`\.name`, the
/// byte before is `.`) is flagged; the allowlist grows and someone has to
/// justify it, which is the intended failure mode. Toward a MASKED dead
/// member (the direction Amendment 2's own limits list omits): the use
/// rule is name-only, so a same-named member on ANOTHER type read
/// anywhere in another file (`windows.closeWindow(id)` in a UI file, say)
/// would make `PaneWorkspace.closeWindow` read as live; an intra-file
/// mention inside a string literal or as a parameter label of the same
/// name does the same; and overloads are deduplicated by name, so one
/// live overload masks a dead sibling. None of these masked either trap
/// at `53dafa1` (checked by grep: the only cross-file mentions of both
/// names outside `PaneWorkspace.swift` were in comments, which are
/// stripped). **The overload-masking limit is now OBSERVED, not
/// theoretical** (2026-09-13, while landing Amendment 2): `PaneCommands`'
/// read of the computed `var selectedPane` counted as a use of the NAME
/// and so covered `func selectedPane(inWorkstream:)`, a pure forward to
/// `windows.selectedPane(inWorkstream:)` with nine test call sites and no
/// production caller. A2-4 moved the property's last reader to
/// `commandTargetPane`, the property was deleted, and this scan named the
/// forwarder in the very next run; both are gone and the tests read
/// `windows.selectedPane(inWorkstream:)`, the path `presentedPane(inWindow:)`
/// takes. The limit fired the way a documented limit should: legible the
/// moment it did, not a mystery.
///
/// **The overload-masking limit then produced four more instances inside
/// Amendment 2's own commit, and they are recorded here rather than left
/// as a general caveat** (P5.3 Amendment 3, section 2.2 and A3-5 point 6).
/// `presentTeardownPrompt`, `prepareWorktreeTeardownPrompt` (twice) and
/// `closeDecision` each gained an un-windowed convenience overload with
/// zero production callers, and each was masked by its live windowed
/// sibling of the same name, in the very commit that used this scan to
/// delete two members for being dead. Measured at `f9a3609`: 88
/// declaration lines against 78 distinct names, 8 of them overloaded
/// (`visiblePanes`, `selectPane`, `openPane`, `presentTeardownPrompt`,
/// `dismissTeardownPrompt`, `prepareWorktreeTeardownPrompt`,
/// `closeDecision`, `performTeardown`), five of the eight created by that
/// commit. **Recorded, not closed.** Closing it needs the flagged set
/// keyed by argument-label signature, which means parsing declaration
/// labels and call-site first labels across line breaks: a new parser
/// with its own trailing-junk obligations and its own false-flag set
/// (trailing closures, unlabelled first parameters). The CLASS those four
/// overloads belonged to is closed instead by A3-P3
/// (`FabricatedWindowIDScanTests`), which refuses the fabricated window id
/// that made them dangerous rather than the overloads themselves.
///
/// **The cross-type masking limit is also OBSERVED, not theoretical**
/// (2026-09-13, the falsifier's run against Amendment 2). A mutation
/// adding `var isProjectChooserPresented` to `PaneWorkspace` was NOT
/// flagged here, because `.isProjectChooserPresented` is read widely on
/// `WindowPresentation` in other files and the use rule is name-only; the
/// observed red set was `["awaitTeardownPromptResolution",
/// "awaitTeardownProbeCompletions", "staleDiagnosticsSnapshot"]`, none of
/// them the mutation. The mutation was killed by A2-P3, the twin scan,
/// which exists for exactly this. The pair did its job; what was missing
/// was the record, and this is it.
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`
/// on both sides (`FlightdeckAppDelegate.swift:201-203` and
/// `ConsoleRootView.swift:224` name `PaneWorkspace.closeWindow(_:)` in
/// prose; a raw scan would count either as a caller). Same whole-tree-walk
/// technique as `DeleteCallSiteScanTests`, duplicated per this suite's
/// precedent.
@Suite("PaneWorkspace member liveness scan (A2-P6)")
struct PaneWorkspaceMemberLivenessScanTests {
    static let declaringFile = "Workspace/PaneWorkspace.swift"

    /// Test-only join seams that predate the `ForTesting` naming
    /// convention. Renaming them to carry the suffix would empty this
    /// allowlist and is the strictly better end state; it is a mechanical
    /// change across 30-plus call sites in three suites and is deliberately
    /// not taken in this slice (Amendment 2, A2-P6), recorded so the next
    /// reader knows it is a choice. An entry added here for any OTHER
    /// reason is the defect, named.
    static let allowlist: Set<String> = ["awaitTeardownProbeCompletions", "awaitTeardownPromptResolution"]

    /// A declaration matcher that silently stopped matching would empty the
    /// left side; 77 declaration lines were measured at `53dafa1` by
    /// Amendment 2 and 76 by this suite's author's independent script.
    ///
    /// **Raised from 40 to 70 at P5.3 Amendment 3, A3-5 point 5.** Review
    /// found the floor was a third of the real count and so could not
    /// catch a matcher regression of any realistic size. Re-measured
    /// independently at `f9a3609`: **88 declaration lines, 78 distinct
    /// names, 8 overloaded names**. A3-1 deletes five overloads, taking it
    /// to 88 - 5 = 83. The floor is set at 70 rather than 83 to leave
    /// headroom for ordinary deletion, and it is above 88 / 2 = 44, which
    /// is the arithmetic that matters: a matcher regression that halves
    /// the derived set now fails here, where under the old floor of 40 it
    /// passed.
    static let minimumDeclaredMembers = 70

    struct Declaration: Equatable {
        let name: String
        let line: Int
    }

    struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/PaneWorkspaceMemberLivenessScanTests.swift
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
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    // MARK: - The declaration matcher

    /// Every type-level, non-private `func`/`var`/`let` declared in
    /// `stripped`, one entry per DECLARATION LINE (overloads appear once
    /// each), in file order. Type-level means the line is indented by
    /// exactly four spaces; a nested type's member at eight is not a
    /// `PaneWorkspace` member. The access check is over the whitespace
    /// -separated tokens before the keyword and matches the tokens
    /// `private` / `fileprivate` EXACTLY, so `private(set) var` (setter
    /// private, getter not) is a member and `private nonisolated(unsafe)
    /// var` is not. Names ending in `ForTesting` are excluded by the
    /// project's own convention for test seams.
    static func declaredMembers(in stripped: String) -> [Declaration] {
        var result: [Declaration] = []
        for (index, rawLine) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(rawLine)
            guard line.hasPrefix("    ") else { continue }
            let body = line.dropFirst(4)
            guard let first = body.first, first != " ", first != "\t" else { continue }
            let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let keywordIndex = tokens.firstIndex(where: { $0 == "func" || $0 == "var" || $0 == "let" }) else { continue }
            let modifiers = tokens[..<keywordIndex]
            if modifiers.contains("private") || modifiers.contains("fileprivate") { continue }
            guard keywordIndex + 1 < tokens.count else { continue }
            let name = String(tokens[keywordIndex + 1].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
            guard !name.isEmpty, !name.hasSuffix("ForTesting") else { continue }
            result.append(Declaration(name: name, line: index + 1))
        }
        return result
    }

    // MARK: - The use matchers

    /// A dotted use `.<name>` in `text` (any receiver: `workspace.`,
    /// `self.`, `windows?.`), with the byte after the name not an
    /// identifier byte, so `.openPane(` matches `openPane` and
    /// `.openPaneCount` does not. A bare `name(` with no dot is NOT a
    /// dotted use.
    static func hasDottedUse(of name: String, in text: String) -> Bool {
        let hay = Array(text.utf8)
        let needle = Array(("." + name).utf8)
        guard hay.count >= needle.count else { return false }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let after = i + needle.count
                if after >= hay.count || !isIdentifierByte(hay[after]) { return true }
            }
            i += 1
        }
        return false
    }

    /// A use of `name` inside the declaring file on a line not in
    /// `excludingLines`: bare (the byte before is neither an identifier
    /// byte nor `.`) or qualified by exactly `self.` / `self?.` / `Self.`.
    /// A use on ANOTHER receiver in the same file (`windows.closeWindow(id)`) is
    /// deliberately not a use of `PaneWorkspace.closeWindow` - it is the
    /// forwarder's own body, which is what makes a pure forward dead.
    static func hasIntraFileUse(of name: String, in stripped: String, excludingLines: Set<Int>) -> Bool {
        let needle = Array(name.utf8)
        for (index, rawLine) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineNumber = index + 1
            if excludingLines.contains(lineNumber) { continue }
            let hay = Array(rawLine.utf8)
            guard hay.count >= needle.count else { continue }
            var i = 0
            let last = hay.count - needle.count
            while i <= last {
                if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                    let after = i + needle.count
                    let afterOK = after >= hay.count || !isIdentifierByte(hay[after])
                    if afterOK {
                        let prefix = hay[..<i]
                        let bare = i == 0 || (!isIdentifierByte(hay[i - 1]) && hay[i - 1] != UInt8(ascii: "."))
                        let selfQualified = prefix.suffix(5).elementsEqual("self.".utf8) || prefix.suffix(6).elementsEqual("self?.".utf8)
                        let staticSelfQualified = prefix.suffix(5).elementsEqual("Self.".utf8)
                            && (prefix.dropLast(5).last.map { !isIdentifierByte($0) && $0 != UInt8(ascii: ".") } ?? true)
                        if bare || selfQualified || staticSelfQualified { return true }
                    }
                }
                i += 1
            }
        }
        return false
    }

    /// The flagged set: every distinct declared name with neither a dotted
    /// use in any other file's code nor an intra-file use outside its own
    /// declaration line(s).
    static func testOnlyMembers(declaringStripped: String, otherFilesStripped: [String]) -> Set<String> {
        let declarations = declaredMembers(in: declaringStripped)
        var linesByName: [String: Set<Int>] = [:]
        for declaration in declarations {
            linesByName[declaration.name, default: []].insert(declaration.line)
        }
        var flagged: Set<String> = []
        for (name, lines) in linesByName {
            let usedElsewhere = otherFilesStripped.contains { hasDottedUse(of: name, in: $0) }
            if usedElsewhere { continue }
            if hasIntraFileUse(of: name, in: declaringStripped, excludingLines: lines) { continue }
            flagged.insert(name)
        }
        return flagged
    }

    // MARK: - Anti-vacuity (a): the derived declaration set

    /// A renamed declaring file, a reformat to 2-space indentation, or a
    /// matcher that silently stopped matching would empty or shrink the
    /// left side; each must fail here rather than let the property pass on
    /// nothing. Names three members that are unambiguously live and
    /// unambiguously `PaneWorkspace`'s.
    @Test func theDerivedDeclarationSetIsLargeAndHoldsKnownMembers() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")

        let declared = Self.declaredMembers(in: declaring.stripped)
        try #require(!declared.isEmpty, "\(Self.declaringFile) declares no type-level non-private member by this matcher - the property below would pass on an empty set")
        #expect(declared.count >= Self.minimumDeclaredMembers, "only \(declared.count) declaration lines derived (expected at least \(Self.minimumDeclaredMembers)); the matcher has drifted")
        let names = Set(declared.map(\.name))
        #expect(names.contains("presentedPane"), "presentedPane not derived; names: \(names.sorted())")
        #expect(names.contains("openPane"), "openPane not derived; names: \(names.sorted())")
        #expect(names.contains("closePane"), "closePane not derived; names: \(names.sorted())")
    }

    // MARK: - Anti-vacuity (b): the declaration matcher, over literal text

    /// Over literal text with real 4-space indentation preserved: a plain
    /// `func`, a `let`, a `static func`, a `private(set) var` (MUST match),
    /// a `fileprivate(set) var` (must match), and a `func` under an
    /// `@discardableResult` on its own line all match; a `private func`, a
    /// `fileprivate func`, a `private let`, a nested type's 8-space
    /// members, a `ForTesting` name, and a declaration that exists only in
    /// a doc comment do not.
    @Test func theDeclarationMatcherCatchesTypeLevelNonPrivateMembersOnly() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
                func openPane(record: ProjectRecord) -> PaneSession {
                private func hidden() {}
                fileprivate func alsoHidden() {}
                private(set) var panes: [PaneSession] = []
                fileprivate(set) var counter = 0
                let registry: ProjectRegistry
                static func make() -> Int { 0 }
                @discardableResult
                func adoptWindow(presented: WindowID?) -> WindowID {
                func awaitTeardownsForTesting() async {}
                struct Nested {
                    var member: Int
                    func nestedFunc() {}
                }
                /// func documented() {}
                private let secret = 1
                private nonisolated(unsafe) var observer: NSObjectProtocol?
            """)
        let declared = Self.declaredMembers(in: sample)
        #expect(declared == [
            Declaration(name: "openPane", line: 1),
            Declaration(name: "panes", line: 4),
            Declaration(name: "counter", line: 5),
            Declaration(name: "registry", line: 6),
            Declaration(name: "make", line: 7),
            Declaration(name: "adoptWindow", line: 9),
        ], "got \(declared)")
    }

    // MARK: - Anti-vacuity (c): the use matchers, over literal text, and a known-live member

    /// The dotted matcher: matches through any receiver, rejects a longer
    /// identifier, rejects a bare call. The intra-file matcher: a use on
    /// another receiver in the forwarder's own body is NOT a use; `self.`,
    /// `self?.`, `Self.`, and bare uses are; the declaration line is excluded;
    /// a key path is not (the stated limit). Removing static `Self.` support
    /// flags the same-type static member; treating another type as `Self`
    /// incorrectly keeps the unrelated static member live.
    @Test func theUseMatchersDistinguishOwnUseFromAnotherReceiversUse() {
        #expect(Self.hasDottedUse(of: "openPane", in: "let s = workspace.openPane(record: r)"))
        #expect(Self.hasDottedUse(of: "openPane", in: "windows?.openPane"))
        #expect(!Self.hasDottedUse(of: "openPane", in: "let n = workspace.openPaneCount"), "a longer identifier is not a use")
        #expect(!Self.hasDottedUse(of: "openPane", in: "openPane(record: r)"), "a bare call is not a DOTTED use")

        let forwarderOnly = """
                func closeWindow(_ id: WindowID) {
                    windows.closeWindow(id)
                }
            """
        #expect(!Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly, excludingLines: [1]), "the forwarder's own body calls ANOTHER receiver's closeWindow; that is not a use of PaneWorkspace's")
        #expect(Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly, excludingLines: []), "with the declaration line not excluded, the declaration itself reads as a bare mention - the exclusion is what makes the rule mean 'used', not 'declared'")
        #expect(Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly + "\n    func other() { self.closeWindow(w) }", excludingLines: [1]))
        #expect(Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly + "\n    func other() { self?.closeWindow(w) }", excludingLines: [1]))
        #expect(Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly + "\n    func other() { closeWindow(w) }", excludingLines: [1]))
        #expect(!Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly + "\n    func other() { closeWindowLater(w) }", excludingLines: [1]), "a longer identifier is not a use")
        #expect(!Self.hasIntraFileUse(of: "closeWindow", in: forwarderOnly + "\n    let kp = \\PaneWorkspace.closeWindow", excludingLines: [1]), "a key path reads as a dotted use on another receiver - the stated false-flag limit")

        let staticMember = """
                static func make() -> Int { 0 }
                private static func caller() -> Int {
            """
        let staticOwnUse = staticMember + "\n        Self.make()\n    }"
        #expect(Self.declaredMembers(in: staticOwnUse) == [Declaration(name: "make", line: 1)], "the static member must be scanned and the private caller excluded")
        #expect(Self.testOnlyMembers(declaringStripped: staticOwnUse, otherFilesStripped: []).isEmpty, "Self.make() uses the declaring type's static member")
        let unrelatedStaticUse = staticMember + "\n        AnotherType.make()\n    }"
        #expect(Self.testOnlyMembers(declaringStripped: unrelatedStaticUse, otherFilesStripped: []) == ["make"], "another type's static member does not use the declaring type's member")
        #expect(!Self.hasIntraFileUse(of: "make", in: "AnotherSelf.make()", excludingLines: []), "Self must be the whole receiver, not another type's suffix")
        #expect(!Self.hasIntraFileUse(of: "make", in: "AnotherType.Self.make()", excludingLines: []), "a qualified receiver is not the declaring type's Self")
    }

    /// A use matcher that matched nothing would flag every member and fail
    /// the property below for the wrong reason; this pins that a member
    /// with a known cross-file caller (`ProjectChooserSheet` calls
    /// `workspace.openPane(`) is never flagged, over the real tree.
    @Test func aKnownLiveMemberIsNeverFlagged() throws {
        let files = try scanFlightdeckDirectory()
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")
        let others = files.filter { $0.relativePath != Self.declaringFile }.map(\.stripped)
        try #require(!others.isEmpty, "no files other than \(Self.declaringFile) were scanned - every member would read as dead for the wrong reason")

        let flagged = Self.testOnlyMembers(declaringStripped: declaring.stripped, otherFilesStripped: others)
        #expect(!flagged.contains("openPane"), "openPane has a cross-file caller and must never be flagged; flagged: \(flagged.sorted())")
        #expect(!flagged.contains("adoptWindow"), "adoptWindow is called from ConsoleWindowRootView and must never be flagged; flagged: \(flagged.sorted())")
    }

    // MARK: - O17: the extension files (Inter-Session Messaging, Amendment 2)

    static let extensionFilePrefix = "Workspace/PaneWorkspace+"

    /// `stripped` with everything outside `extension PaneWorkspace` blocks
    /// blanked to spaces (newlines kept, so line numbers still match). The
    /// extension files also declare other top-level types whose 4-space
    /// members are not `PaneWorkspace`'s.
    static func paneWorkspaceExtensionBodies(_ stripped: String) -> String {
        let characters = Array(stripped)
        var keep = [Bool](repeating: false, count: characters.count)
        let marker = Array("extension PaneWorkspace")
        var index = 0
        while index + marker.count <= characters.count {
            let atLineStart = index == 0 || characters[index - 1] == "\n"
            if atLineStart, Array(characters[index..<(index + marker.count)]) == marker {
                var cursor = index
                while cursor < characters.count, characters[cursor] != "{" { cursor += 1 }
                var depth = 0
                var end = cursor
                while end < characters.count {
                    if characters[end] == "{" { depth += 1 }
                    if characters[end] == "}" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    end += 1
                }
                let last = min(end, characters.count - 1)
                if index <= last {
                    for position in index...last { keep[position] = true }
                }
                index = last + 1
                continue
            }
            index += 1
        }
        return String(characters.enumerated().map { position, character in
            keep[position] || character == "\n" ? character : " "
        })
    }

    /// **O17 (Amendment 2): the scan covers every `PaneWorkspace*.swift`.**
    /// For each `Workspace/PaneWorkspace+*.swift` file, every non-private
    /// member of its `extension PaneWorkspace` must have a dotted use in some
    /// other file, or a bare / `self.` / `Self.` use in any
    /// `PaneWorkspace*.swift` file other than its own declaration line.
    /// `...ForTesting` names are
    /// excluded by the declaration matcher, so the extensions' allowlist is
    /// empty. Non-vacuity: the derived set holds `releasePeerMessages` and
    /// `peerEndpoint`, and `peerMessageLog` (read by `WorkstreamRailView`) is
    /// not flagged.
    ///
    /// **Red first by design:** `peerChannelIsCurrent` and
    /// `peerMessageLogFooter` are declared with no production use until the
    /// gate and the popover footer call them.
    ///
    /// Production edit that makes this fail: add a member to an extension
    /// file that only tests call.
    @Test func noNonPrivateMemberOfAPaneWorkspaceExtensionExistsOnlyForTests() throws {
        let files = try scanFlightdeckDirectory()
        let extensions = files.filter { $0.relativePath.hasPrefix(Self.extensionFilePrefix) }
        let paths = Set(extensions.map(\.relativePath))
        try #require(paths.contains("Workspace/PaneWorkspace+PeerRelease.swift") && paths.contains("Workspace/PaneWorkspace+PeerDirectory.swift"), "the extension files were not found: \(paths.sorted())")
        let siblings = files.filter { $0.relativePath.hasPrefix("Workspace/PaneWorkspace") }

        var allDeclared: Set<String> = []
        var flagged: Set<String> = []
        for extensionFile in extensions {
            let bodies = Self.paneWorkspaceExtensionBodies(extensionFile.stripped)
            let declared = Self.declaredMembers(in: bodies)
            allDeclared.formUnion(declared.map(\.name))
            let others = files.filter { $0.relativePath != extensionFile.relativePath }.map(\.stripped)
            let candidates = Self.testOnlyMembers(declaringStripped: bodies, otherFilesStripped: others)
            for name in candidates {
                let usedBySibling = siblings.contains { sibling in
                    sibling.relativePath != extensionFile.relativePath && Self.hasIntraFileUse(of: name, in: sibling.stripped, excludingLines: [])
                }
                if !usedBySibling { flagged.insert(name) }
            }
        }
        try #require(allDeclared.contains("releasePeerMessages") && allDeclared.contains("peerEndpoint"), "the extension declaration set is missing known members: \(allDeclared.sorted())")
        #expect(!flagged.contains("peerMessageLog"), "a known live member was flagged: \(flagged.sorted())")
        #expect(flagged.isEmpty, "PaneWorkspace extension member(s) with no production use: \(flagged.sorted())")
    }

    // MARK: - The property

    /// **T-A2-P6.** The set of non-private `PaneWorkspace` members with no
    /// production use EQUALS `allowlist`. Falsifying edit (after A2-5
    /// deletes the two forwarders): re-add
    /// `func closeWindow(_ id: WindowID) { windows.closeWindow(id) }` to
    /// `PaneWorkspace` - `flagged` gains `closeWindow`. Equality also
    /// catches the other direction: rename an allowlist entry to carry
    /// `ForTesting` without removing it here, and `flagged` loses it.
    /// **RED at `53dafa1` by design**: `closeWindow` and
    /// `anyAttentionSurfaceExists` are both production-dead forwarders
    /// today, so `flagged` is the allowlist plus those two.
    @Test func noNonPrivateMemberOfPaneWorkspaceExistsOnlyForTests() throws {
        let files = try scanFlightdeckDirectory()
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")
        let declared = Self.declaredMembers(in: declaring.stripped)
        try #require(!declared.isEmpty, "no members derived - this property would pass vacuously")
        let others = files.filter { $0.relativePath != Self.declaringFile }.map(\.stripped)
        try #require(!others.isEmpty, "no files other than \(Self.declaringFile) were scanned - every member would read as dead for the wrong reason")

        let flagged = Self.testOnlyMembers(declaringStripped: declaring.stripped, otherFilesStripped: others)
        let unexpected = flagged.subtracting(Self.allowlist).sorted()
        let stale = Self.allowlist.subtracting(flagged).sorted()
        #expect(flagged == Self.allowlist, "PaneWorkspace member(s) with no production use, only tests drive them (a line added to one is silently dead in production while tests report it works): \(unexpected); allowlist entries that are no longer test-only and should be removed: \(stale); \(declared.count) declaration lines, \(Set(declared.map(\.name)).count) distinct names scanned")
    }
}
