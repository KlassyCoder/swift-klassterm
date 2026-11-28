import Foundation
import Testing
@testable import Flightdeck

/// File Drop Into Panes, SP-6: "a drop never swallows a mouse event and
/// never adds a responder-chain interception." Source-scan half (plan
/// section 8's S1/S2, Amendment 1's S1'): `FlightdeckTerminalView` overrides
/// EXACTLY `send`, `draggingEntered`, and `performDragOperation` and never
/// raises, focuses, or activates anything (R40); `PaneContainerView` and
/// `PaneTerminalAttachment` register no drag types and override no
/// `hitTest`; no file under `Flightdeck/UI/` uses SwiftUI's own drop APIs.
///
/// Every match runs over COMMENT-STRIPPED text - `FlightdeckTerminalView
/// .swift`'s own header comment quotes `override func send(...)` as example
/// code inside a `///` block, which a raw-text scan would double-count.
///
/// Same technique as `LaunchWiringSourceScanTests`, duplicated rather than
/// shared per that suite's own precedent of one self-contained walk per
/// scan file.
@Suite("Pane drop does not swallow events (File Drop Into Panes)")
struct PaneDropEventSwallowScanTests {

    // MARK: - Reading files off #filePath

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
    }

    private func readStrippedSource(_ relativePath: String) throws -> String {
        let url = Self.repoRoot().appendingPathComponent(relativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        try #require(!raw.isEmpty, "\(relativePath) read as empty - #filePath layout assumption is stale")
        return Self.strippingComments(raw)
    }

    // MARK: - The comment stripper (duplicated from `LaunchWiringSourceScanTests`)

    /// Removes `//` line comments and (nested) `/* */` block comments,
    /// leaving string literals intact and preserving every newline so line
    /// numbers in the stripped text still map to the real file.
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
                while i < n, bytes[i] != newline { i += 1 }
                continue
            }
            if c == slash, i + 1 < n, bytes[i + 1] == star {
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

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// 1-based line numbers of every occurrence of `token` in `text` whose
    /// preceding byte is not an identifier byte, so `hitTest` in
    /// `myHitTest` does not match.
    ///
    /// **The boundary check applies ONLY when the token's OWN first
    /// character is itself an identifier character.** A token starting
    /// with a non-identifier character - `.onDrop(`, `.dropDestination(` -
    /// can never be a substring-in-the-middle-of-a-longer-identifier false
    /// positive (a `.` is never part of an identifier), and the real-world
    /// shape of a SwiftUI modifier call is exactly `someView.onDrop(`,
    /// where the byte before the `.` is the end of the receiver's
    /// identifier - previously misread as "inside a longer identifier" and
    /// silently excluded. Regression guard: `scannerBlindSpotsAreClosed`
    /// below, against a synthetic string.
    private static func lines(of token: String, in text: String) -> [Int] {
        let hay = Array(text.utf8)
        let needle = Array(token.utf8)
        guard let needleFirstByte = needle.first, hay.count >= needle.count else { return [] }
        let needleStartsWithIdentifierByte = isIdentifierByte(needleFirstByte)
        var found: [Int] = []
        var line = 1
        var i = 0
        let last = hay.count - needle.count
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i <= last, hay[i] == needleFirstByte, Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = !needleStartsWithIdentifierByte || i == 0 || !isIdentifierByte(hay[i - 1])
                if beforeOK { found.append(line) }
            }
            i += 1
        }
        return found
    }

    private static func isIdentifierCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    /// Access-level and other modifiers Swift allows between `override` and
    /// the actual declaration keyword (`func`/`var`/`init`/`subscript`) -
    /// walked past so `override public func`, `override final var`,
    /// `override convenience init`, `override class func`, and similar are
    /// not mistaken for the modifier itself being the declaration. **Not
    /// exhaustive by design** - see `overrideDeclarations`'s own doc
    /// comment for why an unrecognised modifier is recorded rather than
    /// silently dropped.
    private static let overrideModifiers: Set<String> = [
        "public", "open", "internal", "fileprivate", "private", "final", "nonisolated",
        "convenience", "required", "class", "static", "dynamic"
    ]

    /// Every override DECLARATION following the `override` keyword, however
    /// it is spelled, rendered as `"<kind>:<name>"` (`name` empty for
    /// `init`/`subscript`, which have none). **Previously matched only the
    /// literal `override func `** - `override public func`, `override
    /// var`, and `override init` all went unseen. Regression guard:
    /// `scannerBlindSpotsAreClosed` below, against a synthetic string.
    ///
    /// **An unrecognised word between `override` and the real declaration
    /// keyword is recorded as `"unknown:<word>"`, never silently dropped.**
    /// The previous version's `default: break` treated any word not
    /// resolving to `func`/`var`/`init`/`subscript` as nothing worth
    /// reporting - which is exactly how `override convenience init`,
    /// `override required init`, `override class func`, and `override
    /// dynamic func` went invisible: `overrideModifiers` didn't yet list
    /// `convenience`/`required`/`class`/`dynamic`, so each was itself
    /// mistaken for the (unrecognised) "declaration keyword" and dropped.
    /// `overrideModifiers` is extended to walk past the five words added
    /// (`convenience`, `required`, `class`, `static`, `dynamic`), but the
    /// set is deliberately NOT claimed exhaustive - a future Swift modifier
    /// this scanner has never heard of now surfaces as a visible
    /// `"unknown:..."` entry (failing any exact-set test loudly, and pinned
    /// by `scannerBlindSpotsAreClosed`'s own `someNewModifier` row) instead
    /// of vanishing the way each of those five would have before.
    private static func overrideDeclarations(in text: String) -> [String] {
        var results: [String] = []
        var searchStart = text.startIndex
        while let range = text.range(of: "override", range: searchStart..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex || !isIdentifierCharacter(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex || !isIdentifierCharacter(text[range.upperBound])
            searchStart = range.upperBound
            guard beforeOK, afterOK else { continue }

            var idx = range.upperBound
            var declarationKeyword = ""
            while idx < text.endIndex {
                while idx < text.endIndex, text[idx] == " " || text[idx] == "\n" || text[idx] == "\t" {
                    idx = text.index(after: idx)
                }
                var word = ""
                while idx < text.endIndex, isIdentifierCharacter(text[idx]) {
                    word.append(text[idx])
                    idx = text.index(after: idx)
                }
                if word.isEmpty { break }
                if overrideModifiers.contains(word) { continue }
                declarationKeyword = word
                break
            }

            switch declarationKeyword {
            case "func", "var":
                while idx < text.endIndex, text[idx] == " " { idx = text.index(after: idx) }
                var name = ""
                while idx < text.endIndex, isIdentifierCharacter(text[idx]) {
                    name.append(text[idx])
                    idx = text.index(after: idx)
                }
                if !name.isEmpty { results.append("\(declarationKeyword):\(name)") }
            case "init":
                results.append("init:")
            case "subscript":
                results.append("subscript:")
            case "":
                break // end of text right after `override` (and any modifiers) with no declaration at all - nothing to report.
            default:
                results.append("unknown:\(declarationKeyword)")
            }
        }
        return results
    }

    // MARK: - S1': the override set (SP-6)

    /// **S1', mandatory half of SP-6.** `FlightdeckTerminalView` overrides
    /// EXACTLY `send`, `draggingEntered`, and `performDragOperation` - both
    /// directions: a missing drop override and an added `mouseDown`/
    /// `hitTest`/`draggingUpdated` override both red this, and (since
    /// `overrideDeclarations` was generalised) so does an added `override
    /// var`/`override init`/`override public func` that `overrideFuncNames`
    /// would have missed entirely.
    ///
    /// Production edit that makes this fail: add any override to
    /// `FlightdeckTerminalView` beyond the three named here, in ANY form
    /// (`func`, `var`, `init`, with or without an access modifier), or
    /// remove one of the three.
    @Test func flightdeckTerminalViewOverridesExactlyTheThreeNamedMethods() throws {
        let stripped = try readStrippedSource("Flightdeck/Session/FlightdeckTerminalView.swift")

        let declarations = Self.overrideDeclarations(in: stripped)
        #expect(Set(declarations) == ["func:send", "func:draggingEntered", "func:performDragOperation"])
        #expect(declarations.count == 3, "expected exactly one override per name, got \(declarations)")
    }

    /// **S1', R40.** A drop never raises a window, makes the view first
    /// responder, or activates the app.
    ///
    /// Production edit that makes this fail: add a `makeFirstResponder`,
    /// `makeKeyAndOrderFront`, or `NSApp.activate(` call anywhere in
    /// `FlightdeckTerminalView.swift`.
    @Test func flightdeckTerminalViewNeverRaisesFocusesOrActivates() throws {
        let stripped = try readStrippedSource("Flightdeck/Session/FlightdeckTerminalView.swift")
        #expect(Self.lines(of: "makeFirstResponder", in: stripped).isEmpty)
        #expect(Self.lines(of: "makeKeyAndOrderFront", in: stripped).isEmpty)
        #expect(Self.lines(of: "activate(", in: stripped).isEmpty)
    }

    // MARK: - Vacuity guard: the scanner's own blind spots, closed

    /// **Vacuity guard for the two scanner defects the reviewer found,
    /// against a SYNTHETIC source string, never the real tree** - so this
    /// proves the scanner itself catches these shapes independent of
    /// whether the current codebase happens to contain one (a real-tree-only
    /// check could pass today and still hide a scanner regression that only
    /// shows up the day someone writes one of these forms).
    ///
    /// 1. `lines(of:in:)`'s identifier-boundary guard used to apply to
    ///    EVERY token, including one starting with `.` - so `.onDrop(`
    ///    right after an identifier (`someView.onDrop(`, the only way it is
    ///    ever spelled in real Swift) was silently excluded, because the
    ///    byte before the `.` is the end of `someView`, an identifier byte.
    /// 2. `overrideDeclarations(in:)` used to match only the literal
    ///    `override func `, missing `override public func`, `override
    ///    var`, and `override init`.
    /// 3. `overrideDeclarations(in:)`'s `default:` case used to silently
    ///    `break` on any word it didn't resolve to `func`/`var`/`init`/
    ///    `subscript` - so a modifier not yet in `overrideModifiers`
    ///    (`convenience`/`required`/`class`/`static`/`dynamic` all were,
    ///    once) vanished with no trace. `someNewModifier` below stands in
    ///    for "whatever modifier this scanner has never heard of yet."
    ///
    /// Falsifying edit (this guard's own): revert either fix in
    /// `lines(of:in:)`/`overrideDeclarations(in:)` - this test reds on the
    /// specific row that regressed, without ever touching a real file.
    /// Reverting bug 3's fix specifically (`default:
    /// results.append("unknown:\(declarationKeyword)")` back to `default:
    /// break`) reds only the `unknown:someNewModifier` row and the count,
    /// leaving every other assertion here green - which is exactly why it
    /// needs its own row rather than relying on bugs 1/2's fixture to
    /// cover it too.
    @Test func scannerBlindSpotsAreClosed() {
        let synthetic = """
        final class SyntheticView: NSView {
            override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
            override var isFlipped: Bool { true }
            override init(frame: NSRect) { super.init(frame: frame) }
            override convenience init() { self.init(frame: .zero) }
            override class func layerClass() -> AnyClass { CALayer.self }
            override someNewModifier func x() {}
        }
        struct SyntheticContentView: View {
            var body: some View {
                someView.onDrop(of: [.fileURL], isTargeted: nil) { _ in true }
            }
        }
        """

        // Bug 1: a dot-prefixed token right after an identifier must match.
        #expect(!Self.lines(of: ".onDrop(", in: synthetic).isEmpty, "regression: a dot-prefixed token right after an identifier is no longer matched")

        // Bug 2: every override spelling must be found, not just the bare
        // `override func ` - including the two forms the reviewer found
        // STILL invisible after the first fix (`overrideModifiers` did not
        // yet list `convenience`/`class`, so each was itself mistaken for
        // the unrecognised declaration keyword and silently dropped by the
        // old `default: break`).
        let declarations = Self.overrideDeclarations(in: synthetic)
        #expect(declarations.contains("func:draggingUpdated"), "regression: `override public func` is no longer matched")
        #expect(declarations.contains("var:isFlipped"), "regression: `override var` is no longer matched")
        #expect(declarations.contains("init:"), "regression: `override init`/`override convenience init` is no longer matched")
        #expect(declarations.contains("func:layerClass"), "regression: `override class func` is no longer matched")

        // Bug 3: a modifier this scanner does not recognise must still
        // surface, never vanish - `someNewModifier` stands for a future
        // Swift keyword not yet added to `overrideModifiers`.
        #expect(declarations.contains("unknown:someNewModifier"), "regression: an unrecognised override modifier is silently dropped again")

        // Six entries: draggingUpdated, isFlipped, the two inits (both
        // render as the same "init:" string, since neither carries a name
        // to distinguish), layerClass, and the unknown-modifier row.
        #expect(declarations.count == 6, "expected exactly the six synthetic overrides, got \(declarations)")
    }

    // MARK: - S2: the container/attachment files register nothing

    /// **S2, mandatory half of SP-6.** Neither `PaneContainerView` nor
    /// `PaneTerminalAttachment` registers its own drag types or overrides
    /// `hitTest` - the drop destination lives exactly once, on
    /// `FlightdeckTerminalView` itself.
    ///
    /// Production edit that makes this fail: add `registerForDraggedTypes`
    /// or a `hitTest` override to either file.
    @Test func paneContainerAndAttachmentRegisterNoDragTypesAndOverrideNoHitTest() throws {
        for relativePath in ["Flightdeck/UI/PaneContainerView.swift", "Flightdeck/UI/PaneTerminalAttachment.swift"] {
            let stripped = try readStrippedSource(relativePath)
            #expect(Self.lines(of: "registerForDraggedTypes", in: stripped).isEmpty, "\(relativePath) registers drag types")
            #expect(Self.lines(of: "hitTest", in: stripped).isEmpty, "\(relativePath) overrides hitTest")
        }
    }

    /// **S2.** No file under `Flightdeck/UI/` uses SwiftUI's own `.onDrop(`
    /// or `.dropDestination(` - the drop surface is AppKit-level, on the one
    /// terminal view, not a SwiftUI modifier competing with it.
    ///
    /// Production edit that makes this fail: add `.onDrop(` or
    /// `.dropDestination(` to any view under `Flightdeck/UI/`.
    @Test func noFileUnderUIUsesSwiftUIsOwnDropAPIs() throws {
        let uiDir = Self.repoRoot().appendingPathComponent("Flightdeck/UI", isDirectory: true)
        let enumerator = try #require(
            FileManager.default.enumerator(at: uiDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(uiDir.path)"
        )
        var scannedCount = 0
        var offenders: [String] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let raw = try String(contentsOf: url, encoding: .utf8)
            let stripped = Self.strippingComments(raw)
            scannedCount += 1
            if !Self.lines(of: ".onDrop(", in: stripped).isEmpty || !Self.lines(of: ".dropDestination(", in: stripped).isEmpty {
                offenders.append(url.lastPathComponent)
            }
        }
        try #require(scannedCount > 0, "scanned zero files under Flightdeck/UI/ - this test would pass vacuously")
        #expect(offenders.isEmpty, "found SwiftUI drop APIs in: \(offenders)")
    }
}
