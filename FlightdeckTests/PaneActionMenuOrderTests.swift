import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 2, falsifier survivors M10 and M11: which action a
/// menu item performs, and where it sits.
///
/// - **M10** moved `.openInFinder` from the context menu's first group to
///   its second (Duplicate, divider, Restart, Close, Open in Finder) and
///   the whole suite stayed green, because the partition lived as two
///   `.filter`s inside a view body no test can render. The partition now
///   has one home, `PaneAction.menuGroups(_:)`, a pure function pinned
///   below; a scan pins that `PaneActionMenuItems` renders through it and
///   names no action case itself, so a second partition cannot grow back
///   in the view.
/// - **M11** swapped the actions of the Panes menu's "Duplicate Pane" and
///   "Open Pane in Finder" items. A scan pairs each item's title with the
///   `.performPaneActionOnCommandTarget(.<case>)` inside its own action
///   closure.
@MainActor
@Suite("Pane action menu order and pairing (M10, M11)")
struct PaneActionMenuOrderTests {
    static let viewsFile = "UI/PaneActionViews.swift"
    static let menuFile = "App/PaneCommands.swift"

    private func stripped(_ relativePath: String) throws -> String {
        // #filePath -> .../FlightdeckTests/PaneActionMenuOrderTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "\(relativePath) not found at \(url.path)")
        return LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
    }

    private static func item(_ action: PaneAction) -> PaneActionItem {
        PaneActionItem(action: action, isEnabled: true, disabledReason: nil)
    }

    // MARK: - M10: the grouping itself

    /// **M10.** Section 4.2's context menu: Duplicate, Open in Finder,
    /// Open in Terminal (slice 3 inserts it after Open in Finder, section
    /// 5.2), divider, Restart, Close. The input is given out of order so
    /// the grouping, not the input order, decides; and a list missing a
    /// whole group yields no empty group, so the view draws no stray
    /// divider.
    ///
    /// Production edit that makes it fail: put `.openInFinder` in the
    /// second group (M10), leave `.openTerminalHere` out of the partition,
    /// or put it after the divider; or keep the input order within a
    /// group. **RED at the slice 3 stub (predicted)**: the partition has no
    /// `.openTerminalHere`, so the first group is `[.duplicate,
    /// .openInFinder]`.
    @Test func theContextMenuGroupsAreDuplicateAndFinderThenRestartAndClose() {
        let shuffled = [Self.item(.close), Self.item(.openTerminalHere), Self.item(.openInFinder), Self.item(.restart), Self.item(.duplicate)]

        let groups = PaneAction.menuGroups(shuffled).map { $0.map(\.action) }

        #expect(groups == [[.duplicate, .openInFinder, .openTerminalHere], [.restart, .close]])
        #expect(PaneAction.menuGroups([Self.item(.close), Self.item(.restart)]).map { $0.map(\.action) } == [[.restart, .close]], "a missing group must be omitted, not rendered empty")
    }

    /// **M10.** The disabled state travels with each item through the
    /// grouping. Production edit that makes it fail: rebuild items from
    /// the action alone (every item comes back enabled). **RED at 933e187
    /// (predicted)**: the stub returns `[]`, so no group holds the item.
    @Test func groupingKeepsEachItemsEnabledState() {
        let disabled = PaneActionItem(action: .restart, isEnabled: false, disabledReason: "Not running")

        let groups = PaneAction.menuGroups([Self.item(.duplicate), disabled])

        #expect(groups.flatMap { $0 }.contains(disabled))
    }

    // MARK: - M10: the view renders through the grouping

    /// A reference to one of the five action cases, `.duplicate`,
    /// `.openInFinder`, `.openTerminalHere`, `.restart` or `.close`, as a
    /// whole word.
    static let caseReferencePattern = #"\.(duplicate|openInFinder|openTerminalHere|restart|close)\b"#

    static func caseReferences(in text: String) -> [String] {
        var found: [String] = []
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: caseReferencePattern, options: .regularExpression, range: searchRange) {
            found.append(String(text[range]))
            searchRange = range.upperBound..<text.endIndex
        }
        return found
    }

    /// The case matcher over literal text. Falsifying edit: drop the
    /// trailing word boundary (`workspace.duplicatePane(` and
    /// `.closeRequested` become hits).
    @Test func theCaseReferenceMatcherFindsWholeCasesOnly() {
        #expect(Self.caseReferences(in: "items.filter { $0.action == .duplicate || $0.action == .openInFinder }") == [".duplicate", ".openInFinder"])
        #expect(Self.caseReferences(in: "$0.action == .openTerminalHere") == [".openTerminalHere"])
        #expect(Self.caseReferences(in: "workspace.openTerminalPane(from: id)").isEmpty)
        #expect(Self.caseReferences(in: "workspace.duplicatePane(id: id); outcome == .closeRequested; x.restartCommandTargetPane()").isEmpty)
    }

    /// **M10.** `PaneActionMenuItems` renders through
    /// `PaneAction.menuGroups(` and names no action case itself, so the
    /// order cannot be redefined in the view. Vacuity guard: the matcher
    /// does find the model's own case references in `PaneAction.swift`.
    ///
    /// Production edit that makes it fail: partition in the view with
    /// `items.filter { $0.action == .duplicate || ... }` (the f8df46a
    /// shape, where M10 survived). **RED at 933e187 (predicted)**: the body
    /// has no `PaneAction.menuGroups(` and references `.duplicate`,
    /// `.openInFinder`, `.restart` and `.close`.
    @Test func theContextMenuRendersThroughTheGroupingAndNamesNoCase() throws {
        let model = try stripped("Workspace/PaneAction.swift")
        try #require(!Self.caseReferences(in: model).isEmpty, "vacuity: the case matcher finds nothing in the model's own file")

        let views = try stripped(Self.viewsFile)
        let body = try #require(PaneActionSurfacesScanTests.typeBody(named: "PaneActionMenuItems", in: views), "\(Self.viewsFile) declares no top-level struct PaneActionMenuItems")

        #expect(body.contains("PaneAction.menuGroups("), "PaneActionMenuItems does not render through PaneAction.menuGroups(")
        #expect(Self.caseReferences(in: body).isEmpty, "PaneActionMenuItems names action cases itself, a second partition: \(Self.caseReferences(in: body))")
    }

    // MARK: - M11: each Panes menu item performs its own action

    /// The command-target cases performed inside the action closure of
    /// every `Button("<title>")` in `stripped`, in order of the buttons.
    static func commandTargetCases(inButtonTitled title: String, in stripped: String) -> [[String]] {
        PaneActionSurfacesScanTests.blocks(after: "Button(\"\(title)\")", in: stripped).map { block in
            var cases: [String] = []
            var searchRange = block.startIndex..<block.endIndex
            let pattern = #"\.performPaneActionOnCommandTarget\(\s*\.([A-Za-z]+)\s*\)"#
            while let range = block.range(of: pattern, options: .regularExpression, range: searchRange) {
                let match = block[range]
                let afterDot = match.drop(while: { $0 != "(" }).dropFirst().drop(while: { $0 == " " || $0 == "." })
                cases.append(String(afterDot.prefix(while: { $0.isLetter })))
                searchRange = range.upperBound..<block.endIndex
            }
            return cases
        }
    }

    /// The pairing matcher over literal text, with the two closures
    /// swapped (M11's shape). Falsifying edit: search the whole file
    /// rather than each button's own block (both titles then pair with
    /// both cases).
    @Test func thePairingMatcherReadsEachButtonsOwnClosure() {
        let swapped = """
            Button("Duplicate Pane") {
                workspace.performPaneActionOnCommandTarget(.openInFinder)
            }
            Button("Open Pane in Finder") {
                workspace.performPaneActionOnCommandTarget( .duplicate )
            }
            """
        #expect(Self.commandTargetCases(inButtonTitled: "Duplicate Pane", in: swapped) == [["openInFinder"]])
        #expect(Self.commandTargetCases(inButtonTitled: "Open Pane in Finder", in: swapped) == [["duplicate"]])
        #expect(Self.commandTargetCases(inButtonTitled: "Missing", in: swapped).isEmpty)
    }

    /// **M11.** The Panes menu's "Duplicate Pane" performs exactly
    /// `.duplicate`, "Open Pane in Finder" exactly `.openInFinder`, and
    /// (slice 3) "Open Pane in Terminal" exactly `.openTerminalHere`, each
    /// inside its own action closure, and each title appears once. The
    /// menu is hand-listed, so the slice 3 item exists only if someone
    /// adds it; the title is the coordinator's (the plan names none),
    /// "Open Pane in Terminal", matching its two siblings.
    ///
    /// Production edit that makes it fail: swap two closures (M11), omit
    /// the slice 3 item, or rename any title without moving this pin.
    /// **RED at 77943dc (predicted)**: `App/PaneCommands.swift` titles
    /// the item `"Open Terminal Here"`, so the `"Open Pane in Terminal"`
    /// pairing is `[]`, not `[["openTerminalHere"]]`; the other two
    /// pairings pass.
    @Test func eachPanesMenuItemPerformsItsOwnAction() throws {
        let menu = try stripped(Self.menuFile)

        #expect(Self.commandTargetCases(inButtonTitled: "Duplicate Pane", in: menu) == [["duplicate"]])
        #expect(Self.commandTargetCases(inButtonTitled: "Open Pane in Finder", in: menu) == [["openInFinder"]])
        #expect(Self.commandTargetCases(inButtonTitled: "Open Pane in Terminal", in: menu) == [["openTerminalHere"]])
    }
}
