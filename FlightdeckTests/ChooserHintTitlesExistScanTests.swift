import Foundation
import Testing
@testable import Flightdeck

/// The chooser's empty-window hint quotes control titles by name ("New
/// Workstream" and "Open Workstream" in the toolbar, among others), so each
/// quoted title must exist where the hint says, as visible text.
///
/// Two rows: the toolbar items are icon-only with the quoted title as
/// tooltip and accessibility name (2026-09-24, superseding Amendment 4
/// finding 4's titled items), and Amendment 3 finding 9 (every quoted
/// title exists where the hint says, landed in slice E).
///
/// Observable boundary: the comment-stripped source text of
/// `UI/ConsoleRootView.swift` and `App/PaneCommands.swift`, and the copy
/// `ProjectChooserSheet.workstreamPickerMessage(totalCount:)` returns. A
/// scan cannot see the rendered toolbar or menu bar; manual rows MP-C6 and
/// MP-E1 cover those.
@Suite("Chooser hint titles exist (Amendment 3 finding 9, icon-only toolbar items)")
struct ChooserHintTitlesExistScanTests {

    /// The index of the `}` matching the `{` at `open`, or `nil`. Braces in
    /// string literals are not skipped (a stated limit: the toolbar block
    /// has none).
    static func matchingBrace(in source: String, open: String.Index) -> String.Index? {
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return index
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The body of the first `.toolbar {` block, brace-matched, or `nil`.
    static func toolbarBlock(in source: String) -> String? {
        guard let start = source.range(of: ".toolbar {") else { return nil }
        let open = source.index(before: start.upperBound)
        guard let close = matchingBrace(in: source, open: open) else { return nil }
        return String(source[open...close])
    }

    /// The bodies of every `ToolbarItem(` inside `block`, brace-matched.
    static func toolbarItemBodies(in block: String) -> [String] {
        var bodies: [String] = []
        var searchStart = block.startIndex
        while let item = block.range(of: "ToolbarItem(", range: searchStart..<block.endIndex) {
            guard let open = block[item.upperBound...].firstIndex(of: "{"), let close = matchingBrace(in: block, open: open) else { break }
            bodies.append(String(block[open...close]))
            searchStart = block.index(after: close)
        }
        return bodies
    }

    /// For the one toolbar item whose body contains `Label("<title>"`,
    /// whether each of `modifiers` follows that `Label` before the item's
    /// closing brace. `nil` when no item, or more than one, carries the
    /// label (the scan then has no single subject).
    static func label(_ title: String, inToolbarOf source: String, isFollowedBy modifiers: [String]) -> Bool? {
        guard let block = toolbarBlock(in: source) else { return nil }
        let needle = "Label(\"\(title)\""
        let carriers = toolbarItemBodies(in: block).filter { body in body.contains(needle) }
        guard carriers.count == 1, let body = carriers.first, let label = body.range(of: needle) else { return nil }
        let rest = body[label.upperBound...]
        return modifiers.allSatisfy { rest.contains($0) }
    }

    /// The modifiers an icon-only toolbar item needs so the title the hint
    /// quotes still reaches the user: the tooltip and the accessibility
    /// name, both carrying the exact title.
    static func iconOnlyModifiers(for title: String) -> [String] {
        [".labelStyle(.iconOnly)", ".help(\"\(title)\")", ".accessibilityLabel(\"\(title)\")"]
    }

    /// **2026-09-24, superseding Amendment 4 finding 4 (R4-4).** R4-4
    /// required `.labelStyle(.titleAndIcon)` on both toolbar items so the
    /// titles the hint quotes rendered as text; titled, the two items took
    /// about 405 pt beside the traffic lights and overflowed the rail
    /// (200-360 pt). The user chose icon-only. Within `ConsoleRootView`'s
    /// `.toolbar { ... }`, each of `Label("New Workstream"` and
    /// `Label("Open Workstream"` is followed, inside its own toolbar item,
    /// by `.labelStyle(.iconOnly)`, `.help("<title>")` and
    /// `.accessibilityLabel("<title>")`, so the quoted title is still the
    /// item's tooltip and spoken name.
    ///
    /// The matcher's own rows, on synthetic toolbars: modifiers on the item
    /// carrying the label read `true`; the OTHER item's modifiers read
    /// `false` for this one; a missing `.help` reads `false`; a label
    /// outside any toolbar item reads `nil`.
    ///
    /// Production edit that makes this fail: drop either item's
    /// `.labelStyle(.iconOnly)` (back to the overflow), or its `.help` or
    /// `.accessibilityLabel`, or rename either without the other.
    @Test func theToolbarTitlesTheHintQuotesAreTooltipsOnIconOnlyItems() throws {
        let styledHere = """
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { go() } label: { Label("A", systemImage: "plus") }
                        .labelStyle(.iconOnly)
                        .help("A")
                        .accessibilityLabel("A")
                }
                ToolbarItem(placement: .navigation) {
                    Menu { } label: { Label("B", systemImage: "x") }
                        .labelStyle(.iconOnly)
                        .accessibilityLabel("B")
                }
            }
            """
        #expect(Self.label("A", inToolbarOf: styledHere, isFollowedBy: Self.iconOnlyModifiers(for: "A")) == true, "matcher: the modifiers on the label's own item are not seen")
        #expect(Self.label("B", inToolbarOf: styledHere, isFollowedBy: Self.iconOnlyModifiers(for: "B")) == false, "matcher: a missing .help was not noticed")
        #expect(Self.label("B", inToolbarOf: styledHere, isFollowedBy: [".help(\"A\")"]) == false, "matcher: the other item's modifier satisfied this label")
        let outside = """
            Label("A", systemImage: "plus").labelStyle(.iconOnly)
            .toolbar {
            }
            """
        #expect(Self.label("A", inToolbarOf: outside, isFollowedBy: [".labelStyle(.iconOnly)"]) == nil, "matcher: a label outside the toolbar was scanned")

        let root = try NewWorktreeTargetTests.strippedSource("UI/ConsoleRootView.swift")
        try #require(Self.toolbarBlock(in: root) != nil, "scan premise: ConsoleRootView has a .toolbar block")

        for title in ["New Workstream", "Open Workstream"] {
            let result = Self.label(title, inToolbarOf: root, isFollowedBy: Self.iconOnlyModifiers(for: title))
            try #require(result != nil, "scan premise: exactly one toolbar item carries Label(\"\(title)\"")
            #expect(result == true, "\(title): the toolbar item is not icon-only with a matching tooltip and accessibility label")
        }
    }

    // MARK: - Amendment 3 finding 9: every quoted title exists

    /// Where the hint says a quoted title is: the toolbar, or the top-level
    /// menu it names.
    enum HintLocation: Equatable {
        case toolbar
        case menu(String)
    }

    struct QuotedTitle: Equatable {
        let title: String
        let location: HintLocation?
    }

    /// Every \u{201C}...\u{201D}-quoted title in `message`, with the
    /// location the surrounding words give it: "“T” in the toolbar",
    /// "“T” in the <Name> menu", "the toolbar’s “T”" or "(toolbar: “T”)".
    /// Any other phrasing reads as `nil`.
    static func quotedTitles(in message: String) -> [QuotedTitle] {
        var result: [QuotedTitle] = []
        var searchStart = message.startIndex
        while let open = message.range(of: "\u{201C}", range: searchStart..<message.endIndex),
              let close = message.range(of: "\u{201D}", range: open.upperBound..<message.endIndex) {
            let title = String(message[open.upperBound..<close.lowerBound])
            let before = String(message[message.startIndex..<open.lowerBound])
            let after = String(message[close.upperBound...])
            result.append(QuotedTitle(title: title, location: location(before: before, after: after)))
            searchStart = close.upperBound
        }
        return result
    }

    static func location(before: String, after: String) -> HintLocation? {
        if after.hasPrefix(" in the toolbar") {
            return .toolbar
        }
        let menuPrefix = " in the "
        if after.hasPrefix(menuPrefix) {
            let rest = after.dropFirst(menuPrefix.count)
            if let word = rest.range(of: " menu") {
                let name = String(rest[rest.startIndex..<word.lowerBound])
                if !name.isEmpty, !name.contains(" ") {
                    return .menu(name)
                }
            }
        }
        if before.hasSuffix("the toolbar\u{2019}s ") || before.hasSuffix("toolbar: ") {
            return .toolbar
        }
        return nil
    }

    /// Exact-title equality after stripping at most one trailing ellipsis
    /// from each side, the only normalisation finding 9 allows.
    static func titlesMatch(_ quoted: String, _ declared: String) -> Bool {
        dropOneEllipsis(quoted) == dropOneEllipsis(declared)
    }

    static func dropOneEllipsis(_ title: String) -> String {
        title.hasSuffix("\u{2026}") ? String(title.dropLast()) : title
    }

    /// The literal first-argument titles of every identifier-bounded
    /// `<opener>"..."` in `block`, for `openers` such as `Label(` and
    /// `Button(`. A non-literal title is skipped.
    static func literalTitles(openedBy openers: [String], in block: String) -> [String] {
        var titles: [String] = []
        for opener in openers {
            var searchStart = block.startIndex
            while searchStart < block.endIndex, let range = block.range(of: opener, range: searchStart..<block.endIndex) {
                searchStart = range.upperBound
                let bounded = range.lowerBound == block.startIndex || !CommandsMenuParser.isIdentifierCharacter(block[block.index(before: range.lowerBound)])
                guard bounded, range.upperBound < block.endIndex, block[range.upperBound] == "\"" else { continue }
                guard let after = CommandsMenuParser.endOfLiteral(in: block, quote: range.upperBound) else { continue }
                let literal = String(block[range.upperBound..<after])
                if let title = CommandsMenuParser.leadingLiteral(literal) {
                    titles.append(title)
                }
            }
        }
        return titles
    }

    /// **The matcher's own rows**, the trailing-junk rows finding 9 names:
    /// - "Open Workstream" is not satisfied by "Open Workstream in New
    ///   Window" (nor by "Reopen Workstream", M-R3-9a's rename);
    /// - one trailing ellipsis is the only normalisation: "New Workstream"
    ///   is satisfied by "New Workstream…" (the permit) and not by "New
    ///   Workstream……";
    /// - the location reader: "in the toolbar", "in the Workstream menu",
    ///   "the toolbar’s", "(toolbar: " each read their location, a quote
    ///   with no location reads `nil`, and "in the Pane menu" is not the
    ///   Workstream menu (M-R3-9b's shape);
    /// - the title reader: `Label(` and `Button(` literals are read,
    ///   `MyLabel(` and a non-literal `Button(item.menuTitle)` are not;
    /// - a submenu under `CommandMenu("Pane")` is not a Workstream-menu
    ///   title.
    ///
    /// Production edit that makes this fail: none; it pins the matcher
    /// `everyTitleTheHintQuotesExists` stands on, green by construction.
    @Test func theHintTitleMatcherRejectsItsNeighbours() {
        #expect(!Self.titlesMatch("Open Workstream", "Open Workstream in New Window"), "matcher: a longer title satisfied a shorter quoted one")
        #expect(!Self.titlesMatch("Open Workstream", "Reopen Workstream"), "matcher: a renamed title satisfied the quoted one")
        #expect(Self.titlesMatch("Open Workstream", "Open Workstream"), "matcher: an identical title was rejected")
        #expect(Self.titlesMatch("New Workstream", "New Workstream\u{2026}"), "matcher: one trailing ellipsis must be allowed")
        #expect(!Self.titlesMatch("New Workstream", "New Workstream\u{2026}\u{2026}"), "matcher: two trailing ellipses were stripped")

        let located = Self.quotedTitles(in: "Use \u{201C}A\u{201D} in the toolbar or \u{201C}B\u{201D} in the Workstream menu, or the toolbar\u{2019}s \u{201C}C\u{201D}. (toolbar: \u{201C}D\u{201D}) \u{201C}E\u{201D} here, \u{201C}F\u{201D} in the Pane menu.")
        let expected: [QuotedTitle] = [
            QuotedTitle(title: "A", location: .toolbar),
            QuotedTitle(title: "B", location: .menu("Workstream")),
            QuotedTitle(title: "C", location: .toolbar),
            QuotedTitle(title: "D", location: .toolbar),
            QuotedTitle(title: "E", location: nil),
            QuotedTitle(title: "F", location: .menu("Pane")),
        ]
        #expect(located == expected, "matcher: a quoted title's location was misread")

        let toolbar = """
            ToolbarItem { Menu { Button(item.menuTitle) { } } label: { Label("Open Workstream in New Window", systemImage: "x") } }
            ToolbarItem { MyLabel("Z") ; Button("Every workstream is in this window") { } }
            """
        let toolbarTitles = Self.literalTitles(openedBy: ["Label(", "Button("], in: toolbar)
        #expect(toolbarTitles == ["Open Workstream in New Window", "Every workstream is in this window"], "matcher: the toolbar title reader read a non-literal or an unbounded opener")

        let menus = CommandsMenuParser.parseMenus(inBody: """
            CommandMenu("Pane") { Menu("Show Workstream in This Window") { } }
            CommandMenu("Workstream") { Button("New Workstream\u{2026}") { } }
            """)
        let workstreamTitles = CommandsMenuParser.itemTitles(inMenu: "Workstream", of: menus)
        #expect(workstreamTitles == ["New Workstream\u{2026}"], "matcher: a Pane-menu item was read as a Workstream-menu title")
    }

    /// **Amendment 3 finding 9, `everyTitleTheHintQuotesExists`.** Every
    /// title quoted in `ProjectChooserSheet.workstreamPickerMessage
    /// (totalCount:)`, for 0 and for 3 workstreams, carries a location
    /// (the toolbar, or a named top-level menu), and exists there by exact
    /// title (one trailing ellipsis stripped): toolbar titles as a
    /// `Label("<title>"` or `Button("<title>"` inside `ConsoleRootView`'s
    /// `.toolbar {` block; menu titles as a `Button("<title>"` or
    /// `Menu("<title>"` directly inside `CommandMenu("<Name>")` in
    /// `App/PaneCommands.swift`.
    ///
    /// Anti-vacuity: at least three distinct titles are extracted
    /// (today: "New Workstream", "Open Workstream", "Show Workstream in
    /// This Window"). Premises: the toolbar block and `PaneCommands.body`
    /// are found and each declares at least one title.
    ///
    /// Production edit that makes this fail: M-R3-9a (rename the
    /// toolbar's "Open Workstream" to "Reopen Workstream"); M-R3-9b (move
    /// "Show Workstream in This Window" back to the Pane menu); renaming
    /// the "Workstream" menu; a hint sentence quoting a title with no
    /// location.
    ///
    /// **RED at the slice E test commit (predicted)**: there is no
    /// `CommandMenu("Workstream")` yet ("Show Workstream in This Window"
    /// sits in `CommandMenu("Panes")`), so `found` reads `false` for that
    /// one title, once, and the failure names it. The two toolbar titles
    /// stay green (slice C put both there).
    @MainActor
    @Test func everyTitleTheHintQuotesExists() throws {
        let none = ProjectChooserSheet.workstreamPickerMessage(totalCount: 0)
        let elsewhere = ProjectChooserSheet.workstreamPickerMessage(totalCount: 3)
        let quoted = Self.quotedTitles(in: none) + Self.quotedTitles(in: elsewhere)
        let distinct = Set(quoted.map { $0.title })
        try #require(distinct.count >= 3, "vacuity: the hint quotes fewer than three titles, so this scan checks almost nothing")
        let unlocated = quoted.filter { $0.location == nil }.map { $0.title }
        #expect(unlocated.isEmpty, "the hint quotes a title without saying where it is (the toolbar or a named menu)")

        let root = try NewWorktreeTargetTests.strippedSource("UI/ConsoleRootView.swift")
        let toolbar = try #require(Self.toolbarBlock(in: root), "scan premise: ConsoleRootView has a .toolbar block")
        let toolbarTitles = Self.literalTitles(openedBy: ["Label(", "Button("], in: toolbar)
        try #require(!toolbarTitles.isEmpty, "scan premise: the toolbar declares no literal Label or Button title")

        let menus = try MenuStructureScanTests.parsedPaneCommands()
        try #require(!menus.isEmpty, "scan premise: PaneCommands.body declares no menu")

        for item in quoted {
            guard let location = item.location else { continue }
            let declared: [String]
            switch location {
            case .toolbar:
                declared = toolbarTitles
            case .menu(let name):
                declared = CommandsMenuParser.itemTitles(inMenu: name, of: menus)
            }
            let found = declared.contains { Self.titlesMatch(item.title, $0) }
            #expect(found, "\(item.title): a title the hint quotes does not exist, by exact title, where the hint says it is")
        }
    }
}
