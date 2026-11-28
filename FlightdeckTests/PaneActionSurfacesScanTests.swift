import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 2, property SP-H4: one action model, two surfaces.
/// The compact header's buttons and the rail row's context menu both
/// render `PaneWorkspace.paneActions(for:)` and act through
/// `performPaneAction(_:paneID:inWindow:)`, through the two views section
/// 4.2 names in `UI/PaneActionViews.swift`: `PaneActionButtons` and
/// `PaneActionMenuItems`. A surface that hand-writes its own "Duplicate"
/// or "Open in Finder" button drifts from the model the first time an
/// action is added (slice 3 adds Open in Terminal) or a refusal changes.
///
/// **Observable boundary: the source text, comment-stripped.** Green says
/// the two views exist, read the model and perform through it, that some
/// other UI file renders each of them, that the Panes menu performs
/// through `performPaneActionOnCommandTarget(`, and that no string
/// literal outside `Workspace/PaneAction.swift` spells the two titles
/// only this slice introduces. It does not say the header and the menu
/// are on screen (MP-H3). "Restart" and "Close" are not scanned: both are
/// existing literals elsewhere in `UI/` for other controls (a sheet's
/// "Close" button), so a literal scan for them could not tell a
/// duplicate surface from a legitimate sheet button.
@Suite("Pane action surfaces scan (SP-H4)")
struct PaneActionSurfacesScanTests {
    static let viewsFile = "UI/PaneActionViews.swift"
    static let modelFile = "Workspace/PaneAction.swift"
    static let menuFile = "App/PaneCommands.swift"
    /// Titles that exist only because of this slice, so any literal
    /// spelling of them outside the model is a second source of truth.
    static let modelOnlyTitles = ["Duplicate", "Open in Finder", "Open in Terminal"]

    struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/PaneActionSurfacesScanTests.swift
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

    /// The body of the type declared `struct <name>` in `stripped`: from
    /// its declaration line to the next line that starts a top-level
    /// declaration (column 0, not a closing brace), or the end. The
    /// declaration line is top-level: `struct` at column 0, or after
    /// column-0 modifiers or attributes (`@MainActor struct ...`); an
    /// indented, nested `struct` is not a match.
    static func typeBody(named name: String, in stripped: String) -> String? {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { $0.range(of: #"^(?:\S.*\s)?struct\s+"# + name + #"\b"#, options: .regularExpression) != nil }) else { return nil }
        var end = lines.count
        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            if let first = line.first, first != " ", first != "\t", first != "}" {
                end = index
                break
            }
            index += 1
        }
        return lines[start..<end].joined(separator: "\n")
    }

    /// Whether `stripped` contains a string literal whose entire content is
    /// `title`. Matching the whole literal (quote to quote) keeps
    /// `"Duplicate Pane"`, the Panes menu's own item title, from counting
    /// as the model's `"Duplicate"`.
    static func containsExactLiteral(_ title: String, in stripped: String) -> Bool {
        stripped.contains("\"\(title)\"")
    }

    /// The contents of every brace-balanced block that follows `marker`
    /// in `stripped`: from the first `{` after each occurrence of `marker`
    /// to its matching `}`, exclusive of both braces. A marker with no
    /// `{` after it, or an unbalanced block, contributes nothing. Braces
    /// inside string literals are counted like any other; no `.contextMenu`
    /// block in `UI/` carries one today.
    static func blocks(after marker: String, in stripped: String) -> [String] {
        let bytes = Array(stripped.utf8)
        let needle = Array(marker.utf8)
        let open = UInt8(ascii: "{")
        let close = UInt8(ascii: "}")
        var result: [String] = []
        guard !needle.isEmpty, bytes.count >= needle.count else { return result }
        var i = 0
        while i <= bytes.count - needle.count {
            guard bytes[i] == needle[0], Array(bytes[i..<(i + needle.count)]) == needle else {
                i += 1
                continue
            }
            var j = i + needle.count
            while j < bytes.count, bytes[j] != open { j += 1 }
            guard j < bytes.count else { break }
            let contentStart = j + 1
            var depth = 1
            var k = contentStart
            while k < bytes.count, depth > 0 {
                if bytes[k] == open { depth += 1 }
                if bytes[k] == close { depth -= 1 }
                k += 1
            }
            if depth == 0 {
                result.append(String(decoding: bytes[contentStart..<(k - 1)], as: UTF8.self))
            }
            i += needle.count
        }
        return result
    }

    /// Calls and references a surface must never make itself: acting on
    /// the model directly rather than through `PaneActionButtons` /
    /// `PaneActionMenuItems`, or spelling an action's label or symbol
    /// from a hard-coded case. `.performPaneAction(` is matched with its
    /// parenthesis, so `.performPaneActionOnCommandTarget(` is not a hit.
    static let bypassNeedles = [".duplicatePane(", ".performPaneAction(", ".openTerminalPane("]
    static let hardCodedCasePattern = #"PaneAction\s*\.\s*(duplicate|openInFinder|openTerminalHere|restart|close)\s*\.\s*(title|systemImage)\b"#

    /// Every bypass in `stripped`, as the matched text.
    static func bypasses(in stripped: String) -> [String] {
        var found = bypassNeedles.filter { stripped.contains($0) }
        var searchRange = stripped.startIndex..<stripped.endIndex
        while let range = stripped.range(of: hardCodedCasePattern, options: .regularExpression, range: searchRange) {
            found.append(String(stripped[range]))
            searchRange = range.upperBound..<stripped.endIndex
        }
        return found
    }

    // MARK: - Self-tests

    /// The body extractor keeps a type's nested lines and stops at the
    /// next top-level declaration. Falsifying edit: drop the stop
    /// condition (the first type's body swallows the second, so
    /// `PaneActionMenuItems` would pass on `PaneActionButtons`' reads).
    @Test func theTypeBodyExtractorIsBoundedByTheNextTopLevelDeclaration() throws {
        let sample = """
            struct PaneActionButtons: View {
                var body: some View { workspace.paneActions(for: id) }
            }

            struct PaneActionMenuItems: View {
                var body: some View { Text("x") }
            }
            """
        let buttons = try #require(Self.typeBody(named: "PaneActionButtons", in: sample))
        #expect(buttons.contains("paneActions(for:"))
        #expect(!buttons.contains("PaneActionMenuItems"))
        let menu = try #require(Self.typeBody(named: "PaneActionMenuItems", in: sample))
        #expect(!menu.contains("paneActions(for:"))
        #expect(Self.typeBody(named: "PaneActionButton", in: sample) == nil, "a prefix is not the type")

        let attributed = """
            @MainActor struct PaneActionButtons: View {
                var body: some View { Text("x") }
            }
            """
        #expect(Self.typeBody(named: "PaneActionButtons", in: attributed) != nil, "a column-0 attribute before struct is still top-level")

        let nested = """
            enum Holder {
                struct PaneActionButtons {}
            }
            """
        #expect(Self.typeBody(named: "PaneActionButtons", in: nested) == nil, "an indented, nested struct is not a top-level declaration")
    }

    /// The literal matcher matches a whole literal only.
    @Test func theLiteralMatcherMatchesAWholeLiteralOnly() {
        #expect(Self.containsExactLiteral("Duplicate", in: #"Button("Duplicate") {}"#))
        #expect(!Self.containsExactLiteral("Duplicate", in: #"Button("Duplicate Pane") {}"#))
        #expect(!Self.containsExactLiteral("Duplicate", in: "let duplicate = x"))
    }

    /// The block extractor returns each `.contextMenu` block's own
    /// contents, nested braces included, and nothing after its closing
    /// brace. Falsifying edit: stop at the first `}` (the nested `if`
    /// block truncates the first block, losing `PaneActionMenuItems`), or
    /// run to the end of the file (the sibling `Button` leaks in).
    @Test func theBlockExtractorIsBraceBalancedAndBounded() {
        let sample = """
            Row()
                .contextMenu {
                    if showsDivider { Divider() }
                    PaneActionMenuItems(workspace: w, paneID: id, windowID: win)
                }
            Button("Sibling") {}
            Other().contextMenu { Text("second") }
            """
        let blocks = Self.blocks(after: ".contextMenu", in: sample)
        #expect(blocks.count == 2, "got \(blocks)")
        #expect(blocks.first?.contains("PaneActionMenuItems(") == true)
        #expect(blocks.first?.contains("Divider()") == true)
        #expect(blocks.first?.contains("Sibling") == false, "the first block ran past its closing brace")
        #expect(blocks.last?.contains("second") == true)
        #expect(Self.blocks(after: ".contextMenu", in: "Row().contextMenu").isEmpty, "a marker with no block contributes nothing")
    }

    /// The bypass matcher over literal text. Falsifying edit: match
    /// `.performPaneAction` without its parenthesis (the command-target
    /// call becomes a hit), or drop the case pattern.
    @Test func theBypassMatcherFindsDirectCallsAndHardCodedCasesOnly() {
        #expect(Self.bypasses(in: "workspace.performPaneAction(.close, paneID: id, inWindow: w)") == [".performPaneAction("])
        #expect(Self.bypasses(in: "workspace.duplicatePane(id: id)") == [".duplicatePane("])
        #expect(Self.bypasses(in: "workspace.openTerminalPane(from: id)") == [".openTerminalPane("], "slice 3: opening a terminal pane directly bypasses the shared views")
        #expect(Self.bypasses(in: "Label(PaneAction.openTerminalHere.title, systemImage: \"x\")") == ["PaneAction.openTerminalHere.title"])
        #expect(Self.bypasses(in: "Button(PaneAction.duplicate.title) {}") == ["PaneAction.duplicate.title"])
        #expect(Self.bypasses(in: "Image(systemName: PaneAction.close.systemImage)") == ["PaneAction.close.systemImage"])
        #expect(Self.bypasses(in: "workspace.performPaneActionOnCommandTarget(.duplicate)").isEmpty, "the Panes menu's permitted entry point is not a bypass")
        #expect(Self.bypasses(in: "Text(item.action.title)").isEmpty, "a title read off the model's item is not a hard-coded case")
    }

    // MARK: - The property

    /// **SP-H4.** Both views exist in `UI/PaneActionViews.swift`, and each
    /// reads `.paneActions(for:` and performs through `.performPaneAction(`.
    /// Falsifying edit: build the header's buttons from a hand-written
    /// list instead of `paneActions(for:)`. **RED at the stub**: the file
    /// does not exist yet.
    @Test func bothSurfaceViewsRenderTheModelAndPerformThroughIt() throws {
        let files = try scanFlightdeckDirectory()
        let views = try #require(files.first(where: { $0.relativePath == Self.viewsFile }), "\(Self.viewsFile) does not exist; plan section 4.2 puts PaneActionButtons and PaneActionMenuItems there")
        for name in ["PaneActionButtons", "PaneActionMenuItems"] {
            let body = try #require(Self.typeBody(named: name, in: views.stripped), "\(Self.viewsFile) declares no struct \(name)")
            #expect(body.contains(".paneActions(for:"), "\(name) does not render workspace.paneActions(for:)")
            #expect(body.contains(".performPaneAction("), "\(name) does not act through workspace.performPaneAction(")
        }
    }

    /// **SP-H4, tightened by review finding 9.** Each view is rendered by
    /// some other UI file: `PaneActionButtons` somewhere, and
    /// `PaneActionMenuItems` INSIDE a brace-bounded `.contextMenu { }`
    /// block (a file that merely mentions both somewhere no longer
    /// passes), with no hand-written `Button(` beside it in that block.
    /// The Panes menu performs through the command-target entry point.
    /// Falsifying edits: move `PaneActionMenuItems` out of the
    /// `.contextMenu` closure while keeping an empty `.contextMenu { }` in
    /// the file; or add `Button("Rename") {}` beside it in the block; or
    /// give the rail's `.contextMenu` its own `Button`s instead.
    /// **GREEN at f8df46a (predicted)**: `WorkstreamRailView.swift`'s block
    /// holds only `PaneActionMenuItems(...)`.
    @Test func theHeaderTheRailAndTheMenuUseTheSharedModel() throws {
        let files = try scanFlightdeckDirectory()
        let otherUI = files.filter { $0.relativePath.hasPrefix("UI/") && $0.relativePath != Self.viewsFile }
        try #require(!otherUI.isEmpty, "no UI files scanned")
        #expect(otherUI.contains { $0.stripped.contains("PaneActionButtons(") }, "no UI file renders PaneActionButtons")
        let menuBlocks = otherUI.flatMap { Self.blocks(after: ".contextMenu", in: $0.stripped) }.filter { $0.contains("PaneActionMenuItems(") }
        #expect(!menuBlocks.isEmpty, "no UI file renders PaneActionMenuItems inside a .contextMenu { } block")
        for block in menuBlocks {
            #expect(!block.contains("Button("), "a .contextMenu that renders PaneActionMenuItems also hand-writes its own Button: \(block)")
        }
        let menu = try #require(files.first(where: { $0.relativePath == Self.menuFile }), "\(Self.menuFile) not found by the scan")
        #expect(menu.stripped.contains(".performPaneActionOnCommandTarget("), "the Panes menu does not act through performPaneActionOnCommandTarget(")
    }

    /// **SP-H4.** No string literal anywhere in `Flightdeck/`, outside the
    /// model's own file, spells "Duplicate", "Open in Finder" or (slice 3)
    /// "Open in Terminal". Falsifying edit: hand-write `Button("Duplicate")`
    /// or `Button("Open in Terminal")` in the header. Green before the
    /// implementation (an absence assertion); the positive half is
    /// `PaneActionTests.everyPaneActionCarriesItsDecidedTitleAndSymbol`,
    /// which requires the model to carry all three titles.
    @Test func noSurfaceSpellsAModelTitleItself() throws {
        let files = try scanFlightdeckDirectory()
        try #require(files.count > 20, "scanned only \(files.count) files - the walk is not seeing the tree")
        var offenders: [String] = []
        for file in files where file.relativePath != Self.modelFile {
            for title in Self.modelOnlyTitles where Self.containsExactLiteral(title, in: file.stripped) {
                offenders.append("\(file.relativePath): \"\(title)\"")
            }
        }
        #expect(offenders.isEmpty, "a pane action title spelled outside PaneAction: \(offenders)")
    }

    /// **SP-H4, review finding 9.** No surface outside
    /// `UI/PaneActionViews.swift` bypasses the two shared views: no UI
    /// file, and not the Panes menu, calls `.duplicatePane(` or
    /// `.performPaneAction(` directly, or spells an action's label or
    /// symbol from a hard-coded case (`PaneAction.duplicate.title`). The
    /// Panes menu's `.performPaneActionOnCommandTarget(` stays allowed.
    /// Vacuity guard in the same body: the matcher does find the real
    /// `.performPaneAction(` calls inside `PaneActionViews.swift`, and
    /// finds nothing in the Panes menu's permitted call.
    ///
    /// Falsifying edit: have the header call
    /// `workspace.performPaneAction(.restart, ...)` from its own `Button`,
    /// or label a menu item `PaneAction.duplicate.title`. **GREEN at
    /// f8df46a (predicted)**: no such call or reference exists outside
    /// the views file.
    @Test func noSurfaceBypassesTheSharedActionViews() throws {
        let files = try scanFlightdeckDirectory()
        let views = try #require(files.first(where: { $0.relativePath == Self.viewsFile }), "\(Self.viewsFile) not found by the scan")
        try #require(Self.bypasses(in: views.stripped).contains(".performPaneAction("), "vacuity: the matcher finds no .performPaneAction( in \(Self.viewsFile), where both views make that call")
        let menu = try #require(files.first(where: { $0.relativePath == Self.menuFile }), "\(Self.menuFile) not found by the scan")
        try #require(menu.stripped.contains(".performPaneActionOnCommandTarget("), "vacuity: the Panes menu no longer makes its permitted call, so the carve-out below is untested")

        let surfaces = files.filter { ($0.relativePath.hasPrefix("UI/") && $0.relativePath != Self.viewsFile) || $0.relativePath == Self.menuFile }
        try #require(surfaces.count > 5, "scanned only \(surfaces.count) surface files")
        var offenders: [String] = []
        for file in surfaces {
            for hit in Self.bypasses(in: file.stripped) {
                offenders.append("\(file.relativePath): \(hit)")
            }
        }
        #expect(offenders.isEmpty, "a surface bypasses PaneActionButtons/PaneActionMenuItems: \(offenders)")
    }
}
