import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Pane Drag Reorder Fix, Scope plus Amendment 1 (2026-11-24): the rail
/// row's drag fix and its "Pane ID ..." context-menu item.
///
/// Two kinds of test live here and are labelled as such. The VALUE tests
/// (`menuTitle`, the agreement with `peerSessions`) check behaviour. The
/// SCANS pin SOURCE SHAPE only: they cannot start a drag or open a menu,
/// so GUI interactions still require a manual check.
@MainActor
@Suite("Pane ID menu item and the row's drag shape (Pane Drag Reorder Fix)")
struct PaneIDMenuItemTests {

    private typealias Fx = BackgroundAgentFixture
    private typealias W = PerWindowWorkspaceFixture

    private static let label = "Pane ID \u{2026}"

    private func paneID(_ uuid: String) throws -> PaneID {
        PaneID(try #require(UUID(uuidString: uuid), "premise: \(uuid) is a valid UUID literal"))
    }

    // MARK: - menuTitle by value

    /// A literal UUID gives a literal title: the label, U+2026, and the
    /// final UUID group. The same id spelled in lowercase gives the
    /// identical string (`UUID` normalises).
    ///
    /// Production edit that makes this fail: `suffix(8)` or `prefix(12)`
    /// instead of `suffix(12)`; `.lowercased()` on the tail; dropping the
    /// ellipsis or changing the label text.
    @Test func menuTitleIsTheLabelPlusTheFinalUUIDGroup() throws {
        let upper = try paneID("4926F682-EE98-4658-B7E4-44E6D7D9919F")
        let lower = try paneID("4926f682-ee98-4658-b7e4-44e6d7d9919f")
        #expect(PaneIDMenuItem.menuTitle(for: upper) == "Pane ID \u{2026}44E6D7D9919F")
        #expect(PaneIDMenuItem.menuTitle(for: lower) == "Pane ID \u{2026}44E6D7D9919F")
    }

    /// An id whose final group is mostly zeros keeps all 12 characters
    /// (no trimming of leading zeros), and an id with a different final
    /// group shows that group, so the title depends on the id.
    ///
    /// Production edit that makes this fail: trim leading zeros; return a
    /// constant; format from the first group instead of the last.
    @Test func menuTitleKeepsLeadingZerosAndFollowsTheId() throws {
        let zeros = try paneID("11111111-2222-3333-4444-00000000000A")
        let other = try paneID("AAAAAAAA-BBBB-CCCC-DDDD-0123456789AB")
        #expect(PaneIDMenuItem.menuTitle(for: zeros) == "Pane ID \u{2026}00000000000A")
        #expect(PaneIDMenuItem.menuTitle(for: other) == "Pane ID \u{2026}0123456789AB")
    }

    /// Trailing-junk row (Amendment 1): the title is exactly the label
    /// plus 12 characters, and the tail holds no hyphen, so it can never
    /// spill into the previous UUID group.
    ///
    /// Production edit that makes this fail: `suffix(13)` or more (a `-`
    /// enters the tail); `suffix(11)` or fewer (count drops).
    @Test func menuTitleIsExactlyTwelveTailCharactersWithNoHyphen() throws {
        for uuid in ["4926F682-EE98-4658-B7E4-44E6D7D9919F", "00000000-0000-0000-0000-000000000000"] {
            let title = PaneIDMenuItem.menuTitle(for: try paneID(uuid))
            #expect(title.hasPrefix(Self.label), "title lacks the label prefix")
            #expect(title.count == Self.label.count + 12, "title is not label + 12 characters")
            let tail = title.dropFirst(Self.label.count)
            #expect(!tail.contains("-"), "tail spans a hyphen")
        }
    }

    // MARK: - Agreement with list_sessions

    /// For a real addressable pane, the tail of the `paneId` that
    /// `peerSessions` (the `list_sessions` source) reports is, case
    /// included, the end of `menuTitle`. The expected tail comes from the
    /// listing, not from `menuTitle`. Premise: the listing contains the
    /// pane and the pane's endpoint is addressable. Paired permit: a shell
    /// pane's endpoint is not addressable, which is what gates the item.
    ///
    /// Production edit that makes this fail: lowercase the tail in
    /// `menuTitle` (or uppercase/lowercase `paneId` in `peerSessions`);
    /// change the tail length; make `isAddressable` true for shell panes.
    @Test func menuTitleEndsWithTheTailOfTheListedPaneID() throws {
        let workspace = try MCPToolRouterTests.makeWorkspace(seed: FakeWorkstreamStore(), messages: InMemoryPeerMessageStore())
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let shell = workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Shelly", workstreamID: workstream, cli: .shell, select: false)
        try #require(shell.state == .running, "premise: the shell pane is running")

        let sessions = try #require(workspace.peerSessions(inWorkstream: workstream, caller: alice.id), "premise: the workstream lists")
        let listed = try #require(sessions.first { $0.paneId.caseInsensitiveCompare(alice.id.rawValue.uuidString) == .orderedSame }, "premise: Alice is listed")
        let endpoint = try #require(workspace.peerEndpoint(for: alice.id), "premise: Alice has an endpoint")
        #expect(endpoint.isAddressable, "premise: Alice is addressable")

        let tail = String(listed.paneId.suffix(12))
        #expect(PaneIDMenuItem.menuTitle(for: alice.id).hasSuffix(tail), "menu tail differs from the listed paneId tail")
        #expect(PaneIDMenuItem.menuTitle(for: alice.id) == Self.label + tail)

        let shellEndpoint = try #require(workspace.peerEndpoint(for: shell.id), "premise: the shell pane has an endpoint")
        #expect(!shellEndpoint.isAddressable, "a shell pane must not be addressable (the item is hidden for it)")
    }

    // MARK: - Source scans (pin source shape, not behaviour)

    /// Changing the copy action to the displayed suffix or title fails
    /// this check against a private pasteboard.
    @Test func copyWritesTheWholePaneID() throws {
        let uuid = "4926F682-EE98-4658-B7E4-44E6D7D9919F"
        let id = try paneID(uuid)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.klassconcepts.Flightdeck.tests.paneid.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        try #require(pasteboard.setString("old clipboard text", forType: .string))

        PaneIDMenuItem.copyPaneID(id, to: pasteboard)

        #expect(pasteboard.string(forType: .string) == uuid)
    }

    /// Scans the existing gate and the button's clipboard action.
    @Test func theItemFileIsGatedCopiesAndStaysWindowFree() throws {
        let src = try Fx.strippedSource("Flightdeck/UI/PaneIDMenuItem.swift")
        try #require(src.contains("struct PaneIDMenuItem"), "premise: the scan read PaneIDMenuItem.swift's code")
        let gate = try #require(src.range(of: "workspace.peerEndpoint(for: paneID)?.isAddressable == true"), "the item is not gated on peerEndpoint(for:)?.isAddressable == true")
        let button = try #require(src.range(of: "Button(Self.menuTitle(for: paneID))"), "the item does not render Button(Self.menuTitle(for: paneID))")
        let copy = try #require(src.range(of: "Self.copyPaneID(paneID, to: .general)"), "the item does not copy to the system clipboard")
        let divider = try #require(src.range(of: "Divider()"), "the item has no Divider()")
        #expect(gate.lowerBound < divider.lowerBound, "Divider() is outside the gate")
        #expect(divider.lowerBound < button.lowerBound, "Divider() does not precede the Button")
        #expect(button.upperBound <= copy.lowerBound, "the copy action does not follow the Button")
        #expect(!src.contains(".disabled("))
        #expect(!src.contains("windowID"), "the item mentions windowID")
        // Paired positive for the property-read negative: every `workspace.` is the call.
        let uses = src.components(separatedBy: "workspace.").dropFirst()
        try #require(!uses.isEmpty, "premise: the file uses workspace. at least once")
        for use in uses {
            #expect(use.hasPrefix("peerEndpoint("), "a workspace.<member> other than peerEndpoint( is used")
        }
    }

    /// Scans `WorkstreamRailView.swift`'s row `.contextMenu` block (the one
    /// rendering `PaneActionMenuItems(`): `PeerAutoDeliverMenuItems(` comes
    /// before `PaneIDMenuItem(`, and `PaneIDMenuItem(` is the block's last
    /// view call. Pins source shape, not the on-screen order.
    ///
    /// Production edit that makes this fail: move `PaneIDMenuItem(` above
    /// `PeerAutoDeliverMenuItems(` or `PaneActionMenuItems(`; add another
    /// view call after it; remove it from the block.
    @Test func theItemIsTheContextMenusLastViewCall() throws {
        let src = try Fx.strippedSource("Flightdeck/UI/WorkstreamRailView.swift")
        try #require(src.contains("struct WorkstreamRailView"), "premise: the scan read WorkstreamRailView.swift's code")
        let blocks = PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: src).filter { $0.contains("PaneActionMenuItems(") }
        let block = try #require(blocks.first, "premise: a .contextMenu block renders PaneActionMenuItems(")
        #expect(blocks.count == 1, "expected exactly one row context menu block")
        let actions = try #require(block.range(of: "PaneActionMenuItems("), "premise")
        let auto = try #require(block.range(of: "PeerAutoDeliverMenuItems("), "the block does not render PeerAutoDeliverMenuItems(")
        let item = try #require(block.range(of: "PaneIDMenuItem("), "the block does not render PaneIDMenuItem(")
        #expect(actions.lowerBound < auto.lowerBound)
        #expect(auto.lowerBound < item.lowerBound, "PaneIDMenuItem( is not after PeerAutoDeliverMenuItems(")
        let lastLine = try #require(block.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last(where: { !$0.isEmpty }), "premise: the block is not empty")
        #expect(lastLine.hasPrefix("PaneIDMenuItem("), "the block's last statement is not PaneIDMenuItem(")
    }

    // MARK: - Drag fix source shape (pins shape, not the drag; manual check M1)

    /// Every `Button` construct in `source` whose action or label closure
    /// mentions `onSelect`: `Button(action: onSelect)`, `Button { onSelect() }`,
    /// `Button("x") { onSelect() }`. Comment-stripped source only.
    private static func buttonsCallingOnSelect(in source: String) -> [String] {
        var offenders: [String] = []
        var search = source.startIndex..<source.endIndex
        while let hit = source.range(of: "Button", range: search) {
            search = hit.upperBound..<source.endIndex
            if let before = source[..<hit.lowerBound].last, before.isLetter || before.isNumber { continue }
            let tail = String(source[hit.lowerBound...])
            var text = ""
            if tail.hasPrefix("Button(") {
                guard let paren = Fx.balanced(after: "Button(", in: tail) else { continue }
                text = paren.body
                let trailing = paren.after.drop(while: { $0.isWhitespace })
                if trailing.hasPrefix("{"), let closure = Fx.balanced(after: "{", in: String(trailing)) {
                    text += closure.body
                }
            } else {
                let rest = tail.dropFirst("Button".count).drop(while: { $0.isWhitespace })
                guard rest.hasPrefix("{"), let closure = Fx.balanced(after: "{", in: String(rest)) else { continue }
                text = closure.body
            }
            if text.contains("onSelect") { offenders.append(String(tail.prefix(40))) }
        }
        return offenders
    }

    /// Scanner self-test for the `Button` negative: it flags all three
    /// spellings, and ignores a `Button` whose action is something else.
    /// Green by design; no production edit makes this fail.
    @Test func theButtonScannerFlagsEverySpellingOfASelectButton() {
        #expect(Self.buttonsCallingOnSelect(in: "Button(action: onSelect) { Text(\"x\") }").count == 1)
        #expect(Self.buttonsCallingOnSelect(in: "Button { onSelect() } label: { Text(\"x\") }").count == 1)
        #expect(Self.buttonsCallingOnSelect(in: "Button(\"x\") { onSelect() }").count == 1)
        #expect(Self.buttonsCallingOnSelect(in: "Button(action: onClose) { Image(systemName: \"a\") }").isEmpty)
    }

    /// Scans `PaneRowView.swift`: no `Button` construct calls `onSelect`
    /// (any spelling), and the hover close `Button(action: onClose)` remains
    /// (paired positive, also proving the scanner reads the file's code).
    /// Pins source shape; whether the `List` begins a drag is manual check M1.
    ///
    /// Production edit that makes this fail: wrap the row in
    /// `Button(action: onSelect) { ... }`, `Button { onSelect() } label: ...`
    /// or `Button("x") { onSelect() }`; replace the close `Button`.
    @Test func theRowHasNoSelectButton() throws {
        let row = try Fx.strippedSource("Flightdeck/UI/PaneRowView.swift")
        try #require(row.contains("struct PaneRowView"), "premise: the scan read PaneRowView.swift's code")
        #expect(row.contains("Button(action: onClose)"), "positive: the hover close Button is still present")
        let offenders = Self.buttonsCallingOnSelect(in: row)
        #expect(offenders.isEmpty, "a Button calls onSelect (it blocks the List drag): \(offenders)")
    }

    /// Scans `PaneRowView.swift`'s modifier chain: `.contentShape(Rectangle())`
    /// comes before `.onTapGesture(perform: onSelect)` (so the whole row,
    /// not just its glyphs, takes the tap), and after the tap gesture the row
    /// carries `.accessibilityElement(children: .combine)`, an `.isButton`
    /// trait, and an `.accessibilityAction` that calls `onSelect()`.
    /// Pins source shape, not behaviour.
    ///
    /// Production edit that makes this fail: move `.contentShape(Rectangle())`
    /// below `.onTapGesture` or delete it; delete the row-level
    /// `.accessibilityElement(children: .combine)`; drop `.isButton` or the
    /// `.accessibilityAction`.
    @Test func theRowTapsOverItsWholeShapeAndStaysOneAccessibleButton() throws {
        let row = try Fx.strippedSource("Flightdeck/UI/PaneRowView.swift")
        try #require(row.contains("struct PaneRowView"), "premise: the scan read PaneRowView.swift's code")
        let tap = try #require(row.range(of: ".onTapGesture(perform: onSelect)"), "selection is not a tap gesture calling onSelect")
        let shape = try #require(row.range(of: ".contentShape(Rectangle())"), "the row has no .contentShape(Rectangle())")
        #expect(shape.lowerBound < tap.lowerBound, ".contentShape(Rectangle()) is not before .onTapGesture")
        let chain = String(row[tap.upperBound...])
        #expect(chain.contains(".accessibilityElement(children: .combine)"), "the row-level chain lacks .accessibilityElement(children: .combine)")
        let traits = try #require(Fx.balanced(after: ".accessibilityAddTraits(", in: chain), "the row chain sets no accessibility traits")
        #expect(traits.body.contains(".isButton"), ".accessibilityAddTraits does not name .isButton")
        let action = try #require(Fx.balanced(after: ".accessibilityAction {", in: chain), "the row has no .accessibilityAction")
        #expect(action.body.contains("onSelect()"), ".accessibilityAction does not call onSelect")
    }

    /// Scans `WorkstreamRailView.swift`: the row `ForEach(section.rows)` is
    /// directly followed by `.onMove` whose closure calls
    /// `workspace.movePanes(inWorkstream: section.id`. Pins source shape,
    /// not the drag.
    ///
    /// Production edit that makes this fail: move `.onMove` off the
    /// per-section row `ForEach` (to the outer `ForEach(model.sections)` or
    /// the `List`); drop it; call `movePanes` with another workstream id.
    @Test func theRowForEachCarriesOnMoveIntoItsOwnSection() throws {
        let src = try Fx.strippedSource("Flightdeck/UI/WorkstreamRailView.swift")
        let loop = try #require(Fx.balanced(after: "ForEach(section.rows) {", in: src), "premise: the rail has ForEach(section.rows) { }")
        try #require(loop.body.contains("PaneRowView("), "premise: that ForEach renders PaneRowView")
        let next = loop.after.drop(while: { $0.isWhitespace })
        #expect(next.hasPrefix(".onMove"), "ForEach(section.rows) is not directly followed by .onMove")
        let move = try #require(Fx.balanced(after: ".onMove {", in: String(next)), "premise: .onMove has a closure")
        #expect(move.body.contains("workspace.movePanes(inWorkstream: section.id"), ".onMove does not call movePanes(inWorkstream: section.id")
    }

    // MARK: - Reorder returns focus (source shape, not behaviour)

    /// Scans `WorkstreamRailView.swift`: it declares `let onReorderPanes:
    /// () -> Void`, and the `.onMove` closure calls `onReorderPanes()`
    /// AFTER `workspace.movePanes(`. Pins source shape, not that focus
    /// actually returns to the terminal.
    ///
    /// Production edit that makes this fail: drop the `onReorderPanes()`
    /// call, or move it before `movePanes(`, or remove the property.
    @Test func theOnMoveClosureCallsOnReorderPanesAfterMovePanes() throws {
        let src = try Fx.strippedSource("Flightdeck/UI/WorkstreamRailView.swift")
        try #require(src.contains("struct WorkstreamRailView"), "premise: the scan read WorkstreamRailView.swift's code")
        #expect(src.contains("let onReorderPanes: () -> Void"), "WorkstreamRailView declares no onReorderPanes closure")
        let move = try #require(Fx.balanced(after: ".onMove {", in: src), "premise: the rail has an .onMove closure")
        let moved = try #require(move.body.range(of: "movePanes("), "premise: .onMove calls movePanes(")
        let reorder = try #require(move.body.range(of: "onReorderPanes()"), ".onMove does not call onReorderPanes()")
        #expect(moved.lowerBound < reorder.lowerBound, "onReorderPanes() is not called after movePanes(")
    }

    /// Scans `ConsoleRootView.swift`: its `WorkstreamRailView(` call passes
    /// `onReorderPanes: { ... }` whose body bumps `focusToken` and calls no
    /// select function (a reorder must not change selection). Paired with
    /// the positive that `onSelectPane:` still selects and bumps. Pins
    /// source shape only.
    ///
    /// Production edit that makes this fail: drop `focusToken += 1` from the
    /// closure; call `workspace.selectPane(` (or `onSelect`) inside it;
    /// remove the argument.
    @Test func consoleRootViewsReorderClosureBumpsFocusWithoutSelecting() throws {
        let src = try Fx.strippedSource("Flightdeck/UI/ConsoleRootView.swift")
        try #require(src.contains("struct ConsoleRootView"), "premise: the scan read ConsoleRootView.swift's code")
        let call = try #require(Fx.balanced(after: "WorkstreamRailView(", in: src), "premise: ConsoleRootView builds WorkstreamRailView(")
        let select = try #require(Fx.balanced(after: "onSelectPane: {", in: call.body), "premise: the call passes onSelectPane")
        #expect(select.body.contains("selectPane(") && select.body.contains("focusToken += 1"), "positive: onSelectPane selects and bumps focusToken")
        let reorder = try #require(Fx.balanced(after: "onReorderPanes: {", in: call.body), "the call passes no onReorderPanes closure")
        #expect(reorder.body.contains("focusToken += 1"), "onReorderPanes does not bump focusToken")
        #expect(!reorder.body.lowercased().contains("select"), "onReorderPanes calls a select function")
    }
}
