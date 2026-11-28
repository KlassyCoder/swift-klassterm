import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, property A2-P3: `PaneWorkspace` declares no global
/// twin of a per-window presentation flag. Derived on BOTH sides: for every
/// stored instance property declared at type level in the comment-stripped
/// `Flightdeck/Workspace/WindowPresentation.swift` (the LEFT side), the
/// comment-stripped `Flightdeck/Workspace/PaneWorkspace.swift` must declare
/// no type-level `var` of that name (the RIGHT side, stored or computed,
/// any access level - a `private var isProjectChooserPresented` or a
/// computed alias is a twin all the same).
///
/// **Why this exists beside A2-P2 (absence of an API).** A2-P2 says a view
/// cannot read a global presentation flag because there is none; this scan
/// is what catches the flag being RE-ADDED. A2-P5's roster scan catches a
/// view READING a re-added global; this one catches the declaration
/// itself, before any view reads it, which is one commit earlier and a
/// different failure message.
///
/// **Observable boundary: the source text.** A green says the two files
/// declare no same-named property; it does not say the per-window value is
/// what any view renders. Known limits, stated: a stored property with an
/// observer and no initializer (`var x: Int { didSet { } }`) reads as
/// computed and is excluded from the left side; a `let` twin on
/// `PaneWorkspace` is not a `var` and is not caught (a `let` cannot be a
/// mutable presentation flag, so nothing is lost).
///
/// **Written alongside the `WindowPresentation` stub it scans** (the
/// previous enforcement task left this property out because its left
/// side did not exist; the stub in this tree gives it one). Without
/// `WindowPresentation.swift` the left-side `#require` reddens naming the
/// missing file; with it, and the four globals still declared on
/// `PaneWorkspace` at `4c1a9e7`, `twins` reddens naming all four - which
/// is the state this file was first observed failing in.
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`
/// on both sides; same whole-tree-walk technique as `DeleteCallSiteScanTests`,
/// duplicated per this suite's precedent.
@Suite("WindowPresentation twin scan (A2-P3)")
struct WindowPresentationTwinScanTests {
    static let leftFile = "Workspace/WindowPresentation.swift"
    static let rightFile = "Workspace/PaneWorkspace.swift"

    struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WindowPresentationTwinScanTests.swift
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

    // MARK: - The matchers

    /// The tokens that may precede `var`/`let` on a declaration line. A
    /// line whose pre-keyword tokens include anything else (`func`, `if`,
    /// `guard`, `for`, a parameter list) is not a property declaration.
    private static func isModifierToken(_ token: String) -> Bool {
        if token.hasPrefix("@") { return true }
        let plain: Set<String> = ["private", "fileprivate", "internal", "public", "package", "open", "static", "class", "final", "lazy", "weak", "unowned", "nonisolated", "override", "mutating", "nonmutating", "dynamic", "optional", "required", "indirect"]
        if plain.contains(token) { return true }
        for prefix in ["private(", "fileprivate(", "internal(", "public(", "package(", "nonisolated(", "unowned("] where token.hasPrefix(prefix) {
            return true
        }
        return false
    }

    /// `(name, modifiers, rest)` for a type-level (exactly 4-space-indented)
    /// `var`/`let` declaration line whose keyword is `keyword`, else `nil`.
    private static func declaration(on line: String, keyword: Set<String>) -> (name: String, modifiers: [String], rest: Substring)? {
        guard line.hasPrefix("    ") else { return nil }
        let body = line.dropFirst(4)
        guard let first = body.first, first != " ", first != "\t" else { return nil }
        let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let keywordIndex = tokens.firstIndex(where: { keyword.contains($0) }) else { return nil }
        let modifiers = Array(tokens[..<keywordIndex])
        guard modifiers.allSatisfy(isModifierToken) else { return nil }
        guard keywordIndex + 1 < tokens.count else { return nil }
        let name = String(tokens[keywordIndex + 1].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        guard !name.isEmpty else { return nil }
        guard let nameRange = body.range(of: name) else { return nil }
        return (name, modifiers, body[nameRange.upperBound...])
    }

    /// The LEFT side: every type-level stored INSTANCE property (`var` or
    /// `let`, not `static`/`class`) declared in `stripped`, in file order.
    /// Computed (a `{` with no `=` before it) is excluded; a nested type's
    /// member at deeper indentation is not type-level.
    static func storedPropertyNames(in stripped: String) -> [String] {
        var names: [String] = []
        for rawLine in stripped.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let declaration = declaration(on: String(rawLine), keyword: ["var", "let"]) else { continue }
            if declaration.modifiers.contains("static") || declaration.modifiers.contains("class") { continue }
            if let brace = declaration.rest.firstIndex(of: "{") {
                guard let equals = declaration.rest.firstIndex(of: "="), equals < brace else { continue }
            }
            names.append(declaration.name)
        }
        return names
    }

    /// The RIGHT side: every type-level `var` declared in `stripped` -
    /// stored or computed, any access level, static or not - in file order.
    static func typeLevelVarNames(in stripped: String) -> [String] {
        var names: [String] = []
        for rawLine in stripped.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let declaration = declaration(on: String(rawLine), keyword: ["var"]) else { continue }
            names.append(declaration.name)
        }
        return names
    }

    // MARK: - Anti-vacuity (a): the left side is derived and names the two flags

    /// A renamed `WindowPresentation.swift`, a reformat to 2-space
    /// indentation, or a matcher that silently stopped matching would empty
    /// the left side and let the property below pass on nothing.
    @Test func theLeftSideIsNonEmptyAndNamesTheChooserAndWorktreesSheetFlags() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let left = try #require(files.first(where: { $0.relativePath == Self.leftFile }), "\(Self.leftFile) not found by the scan - Amendment 2 A2-1 point 1 puts the per-window value there")

        let names = Self.storedPropertyNames(in: left.stripped)
        try #require(!names.isEmpty, "\(Self.leftFile) declares no type-level stored property by this matcher - the property below would pass on an empty set")
        #expect(names.contains("isProjectChooserPresented"), "left side lacks isProjectChooserPresented: \(names)")
        #expect(names.contains("isWorktreesSheetPresented"), "left side lacks isWorktreesSheetPresented: \(names)")
    }

    /// The right-side matcher over the real file: a `var` known to exist on
    /// `PaneWorkspace` (`selectedPaneID`, plain `var`) and one declared
    /// `private(set) var` (`panes`) are both derived, so a matcher that
    /// matched nothing on the right could not pass the property for the
    /// wrong reason.
    @Test func theRightSideIsNonEmptyAndNamesKnownPaneWorkspaceVars() throws {
        let files = try scanFlightdeckDirectory()
        let right = try #require(files.first(where: { $0.relativePath == Self.rightFile }), "\(Self.rightFile) not found by the scan")

        let names = Self.typeLevelVarNames(in: right.stripped)
        try #require(!names.isEmpty, "\(Self.rightFile) declares no type-level var by this matcher")
        #expect(names.contains("selectedPaneID"), "right side lacks selectedPaneID: \(names.sorted())")
        #expect(names.contains("panes"), "right side lacks panes (a private(set) var): \(names.sorted())")
    }

    // MARK: - Anti-vacuity (b): the matchers, over literal text

    /// Over literal text with real 4-space indentation preserved: a `var`
    /// with an initializer, a `let` (matched - the rule is stored, not
    /// `var`-only), an Optional with `= nil`, a closure-typed property with
    /// an initializer (`=` before `{`), and a stored property with an
    /// observer after its initializer all match; a computed `var x { ... }`,
    /// a `static let`, a nested type's member at 8-space indentation, a
    /// `func` whose single-line body contains `let`, and a declaration that
    /// exists only in a doc comment do not.
    @Test func theStoredPropertyMatcherCatchesTypeLevelStoredInstancePropertiesOnly() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
                var isProjectChooserPresented = false
                let fixed: Int = 1
                var projectChooserTargetWorkstreamID: WorkstreamID? = nil
                var onChange: (() -> Void)? = { }
                var observed = 0 { didSet { } }
                var computed: Bool { false }
                static let shared = WindowPresentation()
                struct Nested {
                    var nestedMember = 0
                }
                func make() -> Int { let x = 1; return x }
                /// var documented = true
                private(set) var setterPrivate = false
            """)
        #expect(Self.storedPropertyNames(in: sample) == [
            "isProjectChooserPresented",
            "fixed",
            "projectChooserTargetWorkstreamID",
            "onChange",
            "observed",
            "setterPrivate",
        ], "got \(Self.storedPropertyNames(in: sample))")
    }

    /// The right-side matcher: a plain `var`, a `private var`, a
    /// `private(set) var`, a computed `var`, a `static var`, and a `var`
    /// under an attribute on the same line all match (any of them is a
    /// twin); a `let`, a nested type's member, a `func`, and a doc-comment
    /// mention do not.
    @Test func theTypeLevelVarMatcherCatchesEveryVarShapeAndNoLet() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
                var isProjectChooserPresented = false
                private var hiddenTwin = false
                private(set) var teardownPrompt: WorktreeTeardownPrompt?
                var computedTwin: Bool { false }
                static var staticTwin = false
                @ObservationIgnored private(set) var lastContentSize: CGSize?
                let registry: ProjectRegistry
                struct Nested {
                    var nestedMember = 0
                }
                func adoptWindow(presented: WindowID?) -> WindowID {
                /// var documented = true
            """)
        #expect(Self.typeLevelVarNames(in: sample) == [
            "isProjectChooserPresented",
            "hiddenTwin",
            "teardownPrompt",
            "computedTwin",
            "staticTwin",
            "lastContentSize",
        ], "got \(Self.typeLevelVarNames(in: sample))")
    }

    // MARK: - The property

    /// **T-A2-P3.** No stored property of `WindowPresentation` has a
    /// same-named type-level `var` on `PaneWorkspace`. Falsifying edit
    /// (after A2-1 deletes the globals): re-add
    /// `var isProjectChooserPresented = false` to `PaneWorkspace` - `twins`
    /// moves from `[]` to `["isProjectChooserPresented"]`. **RED at
    /// `4c1a9e7` by design**: `PaneWorkspace` still declares all four
    /// globals (`isProjectChooserPresented`, `projectChooserTargetWorkstreamID`,
    /// `isNewWorktreeSheetPresented`, `isWorktreesSheetPresented`), which
    /// are defect D1 and the shape behind D3.
    @Test func paneWorkspaceDeclaresNoGlobalTwinOfAPerWindowPresentationFlag() throws {
        let files = try scanFlightdeckDirectory()
        let left = try #require(files.first(where: { $0.relativePath == Self.leftFile }), "\(Self.leftFile) not found by the scan")
        let right = try #require(files.first(where: { $0.relativePath == Self.rightFile }), "\(Self.rightFile) not found by the scan")

        let leftNames = Self.storedPropertyNames(in: left.stripped)
        try #require(!leftNames.isEmpty, "no stored property derived from \(Self.leftFile) - this property would pass vacuously")
        let rightNames = Self.typeLevelVarNames(in: right.stripped)
        try #require(!rightNames.isEmpty, "no type-level var derived from \(Self.rightFile) - this property would pass vacuously")

        let twins = Set(leftNames).intersection(rightNames).sorted()
        #expect(twins.isEmpty, "PaneWorkspace declares a global twin of a per-window presentation flag (one flag, N windows - defect D1's shape): \(twins). Per-window state lives in WindowPresentation, reached through presentation(inWindow:); a global alias is the undiscriminated door Amendment 2 closes")
    }
}
