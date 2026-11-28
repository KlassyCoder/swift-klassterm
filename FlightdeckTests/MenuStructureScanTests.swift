import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, Amendment 1 section 12, **slice
/// E**: the one "Panes" menu splits into Go, Pane and Workstream, and the
/// File menu keeps only New Window. The user's words: "the panes menu is
/// just one huge list of things. i want you to clean it up, either into
/// submenus or into additional top-level menus or a combination thereof".
///
/// Every expected value below is a literal written from Amendment 1
/// section 12.2's table, never read back from `PaneCommands`. Section
/// 12.3: no item is added or removed, and each keeps its title, key and
/// action call; only its enclosing menu and its order change.
///
/// Observable boundary: the comment-stripped source text of
/// `App/PaneCommands.swift`, read by `CommandsMenuParser`. A scan cannot
/// see the rendered menu bar or whether a key equivalent reaches the TUI;
/// manual rows MP-E1 to MP-E3 cover those.
///
/// **SP-E3 (no item is disabled)** is the existing
/// `LaunchWiringSourceScanTests.noPaneCommandsItemIsEverDisabled`, on the
/// same file, unchanged; mutation M-E5 falsifies it there.
@Suite("Menu structure (slice E, SP-E1, SP-E2)")
struct MenuStructureScanTests {

    typealias Row = CommandsMenuParser.Row

    static let commandsPath = "App/PaneCommands.swift"

    /// The menus `PaneCommands.body` declares, parsed.
    static func parsedPaneCommands() throws -> [CommandsMenuParser.ParsedMenu] {
        let source = try NewWorktreeTargetTests.strippedSource(commandsPath)
        let body = try #require(NewWorktreeTargetTests.closureBody(after: "var body: some Commands", in: source), "scan premise: PaneCommands has no `var body: some Commands { ... }`")
        return CommandsMenuParser.parseMenus(inBody: body)
    }

    /// The rows of the one menu named `name`; `nil` when no menu, or more
    /// than one, carries that name.
    static func rows(of name: String, in menus: [CommandsMenuParser.ParsedMenu]) -> [Row]? {
        let named = menus.filter { $0.name == name }
        guard named.count == 1, let menu = named.first else { return nil }
        return menu.rows
    }

    // MARK: - The expected tree, Amendment 1 section 12.2

    static let expectedFile: [Row] = [
        CommandsMenuParser.item("New Window", key: "n", ["command"]),
        CommandsMenuParser.submenu("New Window with Workstream"),
    ]

    static let expectedGo: [Row] = [
        CommandsMenuParser.forEach("1...9, id: \\.self"),
        CommandsMenuParser.item("Pane \\(ordinal)", key: "KeyEquivalent(Character(String(ordinal)))", ["command"]),
        CommandsMenuParser.divider,
        CommandsMenuParser.item("Next Pane", key: "]", ["command", "shift"]),
        CommandsMenuParser.item("Previous Pane", key: "[", ["command", "shift"]),
        CommandsMenuParser.divider,
        CommandsMenuParser.item("Next Pane Needing Attention", key: "n", ["command", "control"]),
        CommandsMenuParser.item("Retry Attention Listener"),
    ]

    /// **Review finding 5 (coordinator decision).** The five pane actions
    /// follow `PaneAction.menuGroups`' partition, written here from that
    /// function's literal source (`[[.duplicate, .openInFinder,
    /// .openTerminalHere], [.restart, .close]]`), the order the context
    /// menu and the compact header already use: Duplicate, Open in
    /// Finder, Open in Terminal, then Restart, Close, each group bounded
    /// by dividers. New Pane… and New Worktree Pane… stay first; the
    /// submenu and the two Manage items stay last, in their prior relative
    /// order. Titles, shortcuts and calls are unchanged.
    /// `thePaneMenuFollowsMenuGroups` ties the same property to the live
    /// function.
    static let expectedPane: [Row] = [
        CommandsMenuParser.item("New Pane\u{2026}", key: "t", ["command"]),
        CommandsMenuParser.item("New Worktree Pane\u{2026}"),
        CommandsMenuParser.divider,
        CommandsMenuParser.item("Duplicate Pane"),
        CommandsMenuParser.item("Open Pane in Finder"),
        CommandsMenuParser.item("Open Pane in Terminal"),
        CommandsMenuParser.divider,
        CommandsMenuParser.item("Restart Pane"),
        CommandsMenuParser.item("Close Pane", key: "w", ["command", "shift"]),
        CommandsMenuParser.divider,
        CommandsMenuParser.submenu("Move Pane to Workstream"),
        CommandsMenuParser.divider,
        CommandsMenuParser.item("Manage Worktrees\u{2026}"),
        CommandsMenuParser.item("Manage Projects\u{2026}"),
    ]

    static let expectedWorkstream: [Row] = [
        CommandsMenuParser.item("New Workstream\u{2026}", key: "n", ["command", "shift"]),
        CommandsMenuParser.item("Resume Workstream", key: "r", ["command", "control"]),
        CommandsMenuParser.item("Toggle Workstream Collapsed"),
        CommandsMenuParser.divider,
        CommandsMenuParser.submenu("Show Workstream in This Window"),
        CommandsMenuParser.submenu("Open Workstream in New Window"),
    ]

    /// Section 12.1's action column (with slice B's and slice D's
    /// changes: item 0 and item 24 open through `openConsoleWindow`, item
    /// 28 opens the `projects` scene), one entry per item. Written from the
    /// plan's inventory, not from the file.
    static let expectedCalls: [(title: String, calls: [String])] = [
        ("New Window", ["workspace.requestEmptyNewWindow()", "Self.openConsoleWindow(openWindow)"]),
        ("New Window with Workstream", ["workspace.openWorkstreamInNewWindow(workstream.id)", "Self.openConsoleWindow(openWindow)"]),
        ("Pane \\(ordinal)", ["workspace.selectPane(atOrdinal: ordinal)"]),
        ("Next Pane", ["workspace.selectNextPane()"]),
        ("Previous Pane", ["workspace.selectPreviousPane()"]),
        ("New Pane\u{2026}", ["workspace.presentProjectChooserInFrontWindow(target: nil)"]),
        ("Close Pane", ["workspace.requestCloseOfCommandTargetPane()"]),
        ("Restart Pane", ["workspace.restartCommandTargetPane()"]),
        ("Duplicate Pane", ["workspace.performPaneActionOnCommandTarget(.duplicate)"]),
        ("Open Pane in Finder", ["workspace.performPaneActionOnCommandTarget(.openInFinder)"]),
        ("Open Pane in Terminal", ["workspace.performPaneActionOnCommandTarget(.openTerminalHere)"]),
        ("Next Pane Needing Attention", ["workspace.selectNextPaneNeedingAttention()"]),
        ("Retry Attention Listener", ["workspace.attention.retryListener()"]),
        ("New Workstream\u{2026}", ["workspace.createWorkstream(name: \"New Workstream\")"]),
        ("Move Pane to Workstream", ["workspace.moveCommandTargetPane(toWorkstream: workstream.id)"]),
        ("Resume Workstream", ["workspace.resumeCommandTargetWorkstream()"]),
        ("Toggle Workstream Collapsed", ["workspace.toggleCommandTargetWorkstreamCollapsed()"]),
        ("Open Workstream in New Window", ["workspace.openWorkstreamInNewWindow(workstream.id)", "Self.openConsoleWindow(openWindow)"]),
        ("Show Workstream in This Window", ["workspace.showWorkstreamInFrontWindow(workstream.id)"]),
        ("New Worktree Pane\u{2026}", ["workspace.presentNewWorktreeSheetInFrontWindow()"]),
        ("Manage Worktrees\u{2026}", ["workspace.presentWorktreesSheetInFrontWindow()"]),
        ("Manage Projects\u{2026}", ["openWindow(id: \"projects\")"]),
    ]

    // MARK: - SP-E1: the menu tree

    /// **SP-E1, `theMenuTreeIsExactly`.** `PaneCommands.body` declares
    /// exactly four menus, File (`CommandGroup(replacing: .newItem)`), Go,
    /// Pane and Workstream, the three `CommandMenu`s in that declaration
    /// order (SwiftUI places them between View and Window in that order),
    /// and each menu's rows (item, submenu, divider, the `ForEach(1...9)`
    /// template, each with its key and modifier set) equal section 12.2's
    /// table. Equality catches a dropped item, an added item, a moved
    /// shortcut and a changed modifier.
    ///
    /// Vacuity guard: the parse finds at least 15 items in the body.
    ///
    /// Production edit that makes this fail: M-E1 (drop "Retry Attention
    /// Listener": the Go rows lose it); M-E2 (move Cmd-T onto "New
    /// Worktree Pane…": both Pane rows change); M-E3 (Ctrl-Cmd-N to
    /// Shift-Cmd-N on "Next Pane Needing Attention"); leaving any item in
    /// the old "Panes" menu; renaming "Pane" back to "Panes".
    ///
    /// Also: any unmodelled construct (an `if`, a `Toggle`, a label-form
    /// `Button`) adds an unrecognised row, so the rows differ.
    ///
    /// **RED at the slice E test commit (predicted)**: the file still
    /// declares `CommandMenu("Panes")`. The menu-name set reads `["File",
    /// "Panes"]`, the `CommandMenu` order reads `["Panes"]`, and the Go,
    /// Pane and Workstream rows read `nil`. The File rows stay green.
    ///
    /// **RED again at `6cf81ca` (predicted), review finding 5**: only the
    /// Pane assertion, which reads the old order `New Pane…, New Worktree
    /// Pane…, Duplicate Pane, /, Close Pane, Restart Pane, /, Open Pane in
    /// Finder, Open Pane in Terminal, Move Pane to Workstream >, /, …`.
    @Test func theMenuTreeIsExactly() throws {
        let menus = try Self.parsedPaneCommands()
        let items = menus.flatMap { $0.entries }.filter { $0.row.kind == .button || $0.row.kind == .submenu }
        try #require(items.count >= 15, "vacuity: the parse found fewer than 15 items in PaneCommands.body, so the parser or the path is wrong")

        let names = menus.map { $0.name }.sorted()
        let commandMenuOrder = menus.filter { $0.isCommandMenu }.map { $0.name }
        #expect(names == ["File", "Go", "Pane", "Workstream"], "PaneCommands does not declare exactly the File, Go, Pane and Workstream menus")
        #expect(commandMenuOrder == ["Go", "Pane", "Workstream"], "the CommandMenus are not Go, Pane, Workstream, in that declaration order")

        let file = Self.rows(of: "File", in: menus)
        let go = Self.rows(of: "Go", in: menus)
        let pane = Self.rows(of: "Pane", in: menus)
        let workstream = Self.rows(of: "Workstream", in: menus)
        #expect(file == Self.expectedFile, "the File menu is not exactly New Window (Cmd-N) and New Window with Workstream")
        #expect(go == Self.expectedGo, "the Go menu differs from Amendment 1 section 12.2")
        #expect(pane == Self.expectedPane, "the Pane menu differs from Amendment 1 section 12.2")
        #expect(workstream == Self.expectedWorkstream, "the Workstream menu differs from Amendment 1 section 12.2")
    }

    // MARK: - SP-E2: each item calls its base verb

    /// **SP-E2, `eachItemCallsTheSameVerb`.** Keyed by title, whichever
    /// menu it sits in: every item's action makes exactly the calls
    /// section 12.1 records for it (`workspace.<verb>(...)`,
    /// `Self.openConsoleWindow(...)`, `openWindow(...)`), arguments
    /// included, and there is no item the inventory lacks. This
    /// generalises `PaneActionMenuOrderTests`' title-to-case pairing,
    /// which stays. The stale-capture rule (macos-ui-gotchas.md, "A
    /// `Commands` body binds model state once") stays pinned by the
    /// roster scan: every expected call resolves its target itself.
    ///
    /// Premises: titles are unique (the pairing is keyed on them) and at
    /// least 15 items are read.
    ///
    /// Production edit that makes this fail: M-E4 (swap the actions of
    /// "Resume Workstream" and "Toggle Workstream Collapsed"); any action
    /// moved to another title while moving items between menus; "Open
    /// Workstream in New Window" dropping `openConsoleWindow`; a `let`
    /// capture of the target replacing a `CommandTarget` verb.
    ///
    /// **GREEN at the slice E test commit, by design**: slice E moves no
    /// action (section 12.5).
    @Test func eachItemCallsTheSameVerb() throws {
        let menus = try Self.parsedPaneCommands()
        var actual: [String: [String]] = [:]
        var duplicates: [String] = []
        for entry in menus.flatMap({ $0.entries }) where entry.row.kind == .button || entry.row.kind == .submenu {
            if actual[entry.row.title] != nil {
                duplicates.append(entry.row.title)
            }
            actual[entry.row.title] = entry.calls
        }
        try #require(duplicates.isEmpty, "scan premise: two menu items share a title, so the title-keyed pairing is ambiguous")
        try #require(actual.count >= 15, "vacuity: fewer than 15 items read from PaneCommands.body")

        let actualTitles = actual.keys.sorted()
        let expectedTitles = Self.expectedCalls.map { $0.title }.sorted()
        #expect(actualTitles == expectedTitles, "the menu items are not exactly the inventory's 21 entries (items 0 to 28, Pane 1-9 as one template)")
        for expected in Self.expectedCalls {
            let got = actual[expected.title]
            #expect(got == expected.calls, "\(expected.title): its action does not make the inventory's calls")
        }
    }

    // MARK: - The parser's own rows

    /// **Trailing-junk and permit rows for the parser both tests above
    /// stand on**, on synthetic `Commands` text:
    /// - "Next Pane Needing Attention" is read whole, never as "Next
    ///   Pane"; `Button("Pane \(ordinal)")` is read as that template,
    ///   never as "Pane";
    /// - a commented-out `Button("X")` is not an item;
    /// - `[.command, .control]` + "n", `[.command, .shift]` + "n" and
    ///   `.command` + "n" are three different shortcuts; the permits:
    ///   `.keyboardShortcut("n")` reads as `.command` (SwiftUI's default),
    ///   and modifier order does not matter;
    /// - `CommandMenu(` is never read as a `Menu(` submenu;
    /// - `Self.openConsoleWindow(openWindow)` is one call (its argument is
    ///   not an `openWindow(` call), `PaneCommands.` reads as `Self.`, and
    ///   `workspace.workstreams.workstreams` (no parenthesis) is not a
    ///   call;
    /// - `CommandGroup(replacing: .newItem)` is "File"; any other
    ///   placement is not.
    ///
    /// Production edit that makes this fail: none; it pins the reader, and
    /// is green by construction.
    @Test func theParserRejectsItsNeighbours() throws {
        let source = LaunchWiringSourceScanTests.strippingComments("""
            CommandMenu("Go") {
                ForEach(1...9, id: \\.self) { ordinal in
                    Button("Pane \\(ordinal)") { workspace.selectPane(atOrdinal: ordinal) }
                    .keyboardShortcut(KeyEquivalent(Character(String(ordinal))), modifiers: .command)
                }
                Button("Next Pane Needing Attention") { workspace.selectNextPaneNeedingAttention() }
                .keyboardShortcut("n", modifiers: [.command, .control])
                // Button("X") { workspace.x() }
                Divider()
                Button("New Workstream…") { workspace.createWorkstream(name: "New Workstream") }
                .keyboardShortcut("n", modifiers: [.shift, .command])
                Button("New Window") { Self.openConsoleWindow(openWindow) }
                .keyboardShortcut("n")
                Menu("Open Workstream in New Window") {
                    ForEach(workspace.workstreams.workstreams) { workstream in
                        Button(workstream.name) {
                            workspace.openWorkstreamInNewWindow(workstream.id)
                            PaneCommands.openConsoleWindow(openWindow)
                        }
                    }
                }
                Button("Manage Projects\\u{2026}") { openWindow(id: "projects") }
            }
            """)
        let menus = CommandsMenuParser.parseMenus(inBody: source)
        try #require(menus.count == 1, "parser: one CommandMenu must read as exactly one menu, with no submenu promoted to a menu")
        let menu = try #require(menus.first, "parser: no menu read")
        #expect(menu.name == "Go", "parser: the CommandMenu's title was not read")

        let expected: [Row] = [
            CommandsMenuParser.forEach("1...9, id: \\.self"),
            CommandsMenuParser.item("Pane \\(ordinal)", key: "KeyEquivalent(Character(String(ordinal)))", ["command"]),
            CommandsMenuParser.item("Next Pane Needing Attention", key: "n", ["command", "control"]),
            CommandsMenuParser.divider,
            CommandsMenuParser.item("New Workstream\u{2026}", key: "n", ["command", "shift"]),
            CommandsMenuParser.item("New Window", key: "n", ["command"]),
            CommandsMenuParser.submenu("Open Workstream in New Window"),
            CommandsMenuParser.item("Manage Projects\u{2026}"),
        ]
        #expect(menu.rows == expected, "parser: the synthetic menu was not read row for row")

        let titles = menu.rows.map { $0.title }
        #expect(!titles.contains("Next Pane"), "parser: \"Next Pane\" matched \"Next Pane Needing Attention\"")
        #expect(!titles.contains("Pane"), "parser: \"Pane\" matched the \"Pane \\(ordinal)\" template")
        #expect(!titles.contains("X"), "parser: a commented-out Button was read as an item")
        #expect(!titles.contains("Go"), "parser: CommandMenu( was read as a Menu( submenu")

        let control = CommandsMenuParser.item("n", key: "n", ["command", "control"])
        let shift = CommandsMenuParser.item("n", key: "n", ["command", "shift"])
        let plain = CommandsMenuParser.item("n", key: "n", ["command"])
        #expect(control != shift, "parser: [.command, .control] and [.command, .shift] read as the same shortcut")
        #expect(control != plain, "parser: [.command, .control] and .command read as the same shortcut")
        #expect(shift != plain, "parser: [.command, .shift] and .command read as the same shortcut")

        let entries = menu.entries
        let newWindowCalls = entries.first(where: { $0.row.title == "New Window" })?.calls
        let openInNewCalls = entries.first(where: { $0.row.title == "Open Workstream in New Window" })?.calls
        let projectsCalls = entries.first(where: { $0.row.title == "Manage Projects\u{2026}" })?.calls
        #expect(newWindowCalls == ["Self.openConsoleWindow(openWindow)"], "parser: openConsoleWindow's argument was read as an openWindow( call")
        #expect(openInNewCalls == ["workspace.openWorkstreamInNewWindow(workstream.id)", "Self.openConsoleWindow(openWindow)"], "parser: a submenu's calls were misread (PaneCommands. not normalised, or the ForEach source read as a call)")
        #expect(projectsCalls == ["openWindow(id: \"projects\")"], "parser: a bare openWindow( call was not read")

        let groups = CommandsMenuParser.parseMenus(inBody: """
            CommandGroup(replacing: .newItem) { Button("New Window") { Self.openConsoleWindow(openWindow) } }
            CommandGroup(after: .newItem) { Button("Y") { } }
            """)
        let groupNames = groups.map { $0.name }
        #expect(groupNames == ["File", "CommandGroup(after: .newItem)"], "parser: a command group's placement was not read")
    }

    // MARK: - Review findings: conditionals, unmodelled controls, submenu shortcuts, pane-action order

    /// The rows of `CommandMenu("M") { <menuBody> }`, comment-stripped and
    /// parsed, flattened through submenus, plus every menu name read.
    static func parsedSynthetic(_ menuBody: String) -> (names: [String], entries: [CommandsMenuParser.Entry]) {
        let source = LaunchWiringSourceScanTests.strippingComments("CommandMenu(\"M\") {\n" + menuBody + "\n}")
        let menus = CommandsMenuParser.parseMenus(inBody: source)
        return (menus.map { $0.name }, menus.flatMap { CommandsMenuParser.flattened($0.entries) })
    }

    static func unrecognisedCount(_ entries: [CommandsMenuParser.Entry]) -> Int {
        entries.filter { $0.row.kind == .unrecognised }.count
    }

    /// The titles of every submenu in `entries` (flattened) that carries a
    /// shortcut: on itself, on any row read inside it, or as
    /// `.keyboardShortcut(` anywhere in its body text.
    static func submenusCarryingAShortcut(_ entries: [CommandsMenuParser.Entry]) -> [String] {
        var titles: [String] = []
        for entry in entries where entry.row.kind == .submenu {
            let keyedChildren = CommandsMenuParser.flattened(entry.children).filter { $0.row.key != nil }
            if entry.row.key != nil || !keyedChildren.isEmpty || entry.bodyText.contains(".keyboardShortcut(") {
                titles.append(entry.row.title)
            }
        }
        return titles
    }

    /// `rows` split at dividers into groups of titles; a leading, trailing
    /// or doubled divider yields no empty group.
    static func dividerGroups(_ rows: [Row]) -> [[String]] {
        var groups: [[String]] = []
        var current: [String] = []
        for row in rows {
            if row.kind == .divider {
                if !current.isEmpty { groups.append(current) }
                current = []
            } else if row.kind != .forEach {
                current.append(row.title)
            }
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    /// The Pane menu titles of the five pane actions, written from the
    /// plan's inventory (items 13 to 17).
    static let paneActionTitles: [(action: PaneAction, title: String)] = [
        (.duplicate, "Duplicate Pane"),
        (.openInFinder, "Open Pane in Finder"),
        (.openTerminalHere, "Open Pane in Terminal"),
        (.restart, "Restart Pane"),
        (.close, "Close Pane"),
    ]

    /// **Review finding (conditional and unmodelled items).** Every
    /// statement at every builder level of `PaneCommands.body`, including
    /// inside submenus and `ForEach` bodies, is a form the parser models,
    /// and nothing sits outside a menu. An `if` around an item makes it
    /// conditionally absent: with zero panes, an `if !workspace.panes
    /// .isEmpty` around Close Pane would take Shift-Cmd-W away from the
    /// menu and hand it to the TUI, the same leak the never-disabled rule
    /// exists for. An unmodelled control (`Toggle`, `Picker`, `Link`, a
    /// label-form `Button { } label: { }`) would be an item, possibly with
    /// a shortcut, that no other assertion here can see.
    ///
    /// Vacuity guard: at least 20 entries are read.
    ///
    /// Production edit that makes this fail: mutant mB (Close Pane wrapped
    /// in `if !workspace.panes.isEmpty { … }`); mC (a `Toggle("Mute", …)
    /// .keyboardShortcut("m")` in the Pane menu); mD (a label-form `Button
    /// { workspace.closeAllPanes() } label: { … }.keyboardShortcut("k")`);
    /// a `switch` or `#if` around any item.
    ///
    /// **GREEN at `6cf81ca` (predicted)**: the real file parses with no
    /// unrecognised row (checked in scratch).
    @Test func noMenuHoldsAnUnrecognisedConstruct() throws {
        let menus = try Self.parsedPaneCommands()
        let all = menus.flatMap { CommandsMenuParser.flattened($0.entries) }
        try #require(all.count >= 20, "vacuity: fewer than 20 entries read from PaneCommands.body")
        let unrecognised = all.filter { $0.row.kind == .unrecognised }.map { $0.row.title }
        #expect(unrecognised.isEmpty, "PaneCommands.body holds a construct the parser does not model (if, switch, #if, or an unmodelled control): \(unrecognised)")
        let outside = menus.filter { $0.name == "<outside any menu>" }.count
        #expect(outside == 0, "PaneCommands.body holds a statement outside every menu")
    }

    /// **Review finding (Amendment 1 section 12.2, reason 2): no shortcut
    /// sits in a submenu.** No submenu of `PaneCommands.body` carries a
    /// `.keyboardShortcut`, on itself, on any row inside it, or anywhere
    /// in its body text.
    ///
    /// Premises: at least three submenus are read (today: Move Pane to
    /// Workstream, Show Workstream in This Window, Open Workstream in New
    /// Window), and each has rows inside it (the reader reached its body).
    ///
    /// Production edit that makes this fail: mutant mA
    /// (`.keyboardShortcut("m", modifiers: .command)` on the
    /// `Button(workstream.name)` inside "Move Pane to Workstream"); a
    /// shortcut on a `Menu(...)` itself.
    ///
    /// **GREEN at `6cf81ca` (predicted)**.
    @Test func noSubmenuCarriesAShortcut() throws {
        let menus = try Self.parsedPaneCommands()
        let all = menus.flatMap { CommandsMenuParser.flattened($0.entries) }
        let submenus = all.filter { $0.row.kind == .submenu }
        try #require(submenus.count >= 3, "vacuity: fewer than three submenus read from PaneCommands.body")
        let empty = submenus.filter { $0.children.isEmpty }.map { $0.row.title }
        try #require(empty.isEmpty, "scan premise: a submenu's body was read as empty, so its rows were never checked")
        let carrying = Self.submenusCarryingAShortcut(all)
        #expect(carrying.isEmpty, "a submenu carries a keyboard shortcut: \(carrying)")
    }

    /// **Review finding 5 (coordinator decision), against the live
    /// function.** In the Pane menu, the divider-bounded groups holding
    /// any pane-action title are exactly `PaneAction.menuGroups`' groups,
    /// in its order, mapped to their menu titles: no other item shares a
    /// group with them, and they are not split or reordered. The input to
    /// `menuGroups` is shuffled, so the function's own partition decides.
    ///
    /// Premise: `menuGroups` returns all five actions.
    ///
    /// Production edit that makes this fail: the Pane menu's prior order
    /// (Duplicate / Close, Restart / Finder, Terminal, Move); Restart and
    /// Close swapped; the divider between the two groups dropped; New
    /// Worktree Pane… left in Duplicate's group; `menuGroups`' partition
    /// changed without the menu following.
    ///
    /// **RED at `6cf81ca` (predicted)**: the groups read `[["New Pane…",
    /// "New Worktree Pane…", "Duplicate Pane"], ["Close Pane", "Restart
    /// Pane"], ["Open Pane in Finder", "Open Pane in Terminal", "Move Pane
    /// to Workstream"]]` against `[["Duplicate Pane", "Open Pane in
    /// Finder", "Open Pane in Terminal"], ["Restart Pane", "Close Pane"]]`.
    @Test func thePaneMenuFollowsMenuGroups() throws {
        let shuffled: [PaneAction] = [.close, .openTerminalHere, .restart, .openInFinder, .duplicate]
        let items = shuffled.map { PaneActionItem(action: $0, isEnabled: true, disabledReason: nil) }
        var expectedGroups: [[String]] = []
        for group in PaneAction.menuGroups(items) {
            var titles: [String] = []
            for item in group {
                let match = Self.paneActionTitles.first(where: { $0.action == item.action })
                let title = try #require(match?.title, "premise: a PaneAction case has no Pane menu title in this table")
                titles.append(title)
            }
            expectedGroups.append(titles)
        }
        let actionCount = expectedGroups.flatMap { $0 }.count
        try #require(actionCount == 5, "premise: menuGroups did not return all five pane actions")

        let menus = try Self.parsedPaneCommands()
        let pane = try #require(Self.rows(of: "Pane", in: menus), "scan premise: PaneCommands does not declare exactly one Pane menu")
        let actionTitles = Set(Self.paneActionTitles.map { $0.title })
        let touching = Self.dividerGroups(pane).filter { group in group.contains { actionTitles.contains($0) } }
        #expect(touching == expectedGroups, "the Pane menu's pane-action groups do not follow PaneAction.menuGroups")
    }

    /// **The new rejections' trailing-junk and permit rows**, on synthetic
    /// menus. Each rejection must yield at least one unrecognised row:
    /// - `if`, `switch` and `#if` directly in a `CommandMenu`, inside a
    ///   `Menu` body, and inside a `ForEach` body; an `if` around a whole
    ///   `CommandMenu` reads as outside every menu;
    /// - `Toggle(`, `Picker(`, `Link(`, `let`, label-form `Button { }
    ///   label:` (whose shortcut is still read) and `Menu { } label:`;
    /// - a name that only starts like a modelled one (`ButtonRow(`,
    ///   `Dividers()`); a modifier on a `ForEach`.
    ///
    /// Permits (no unrecognised row): an `if` inside a `Button`'s action
    /// (not a builder level; its calls are still read); `Button("T",
    /// action:)`; a `Button` titled "if"; a modifier chain other than
    /// `.keyboardShortcut` (`.help`); `Divider(); Divider()`; the real
    /// forms `ForEach(1...9, id: \.self) { ordinal in … }` and `Menu("S")
    /// { ForEach(ws) { w in Button(w.name) { … } } }`.
    ///
    /// Submenu-shortcut rows: a shortcut on a row inside a submenu, and on
    /// the submenu itself, are each caught; a shortcut on the sibling
    /// `Button` after a submenu is not attributed to it. Divider groups:
    /// leading, trailing and doubled dividers yield no empty group.
    ///
    /// Production edit that makes this fail: none; it pins the reader, and
    /// is green by construction.
    @Test func theParserRejectsUnmodelledConstructs() {
        let rejected: [String] = [
            "if flag {\n    Button(\"A\") { workspace.a() }\n}",
            "switch mode {\ncase .a:\n    Button(\"A\") { }\ndefault:\n    Divider()\n}",
            "#if DEBUG\nButton(\"A\") { }\n#endif",
            "Toggle(\"T\", isOn: $flag)",
            "Picker(\"P\", selection: $choice) { Text(\"a\") }",
            "Link(\"L\", destination: url)",
            "let x = 1",
            "Button { workspace.a() } label: { Text(\"A\") }\n.keyboardShortcut(\"k\")",
            "Menu { Button(\"A\") { } } label: { Text(\"S\") }",
            "ButtonRow(\"A\") { }",
            "Dividers()",
            "Menu(\"S\") {\n    if flag { Button(\"A\") { } }\n}",
            "Menu(\"S\") {\n    Toggle(\"T\", isOn: $flag)\n}",
            "ForEach(items) { item in\n    if item.ok { Button(\"A\") { } }\n}",
            "ForEach(items) { item in Button(item.name) { } }.keyboardShortcut(\"z\")",
        ]
        for text in rejected {
            let parsed = Self.parsedSynthetic(text)
            let count = Self.unrecognisedCount(parsed.entries)
            #expect(count >= 1, "parser: an unmodelled construct was read silently: \(text)")
        }

        let labelForm = Self.parsedSynthetic("Button { workspace.a() } label: { Text(\"A\") }\n.keyboardShortcut(\"k\")")
        let labelKeys = labelForm.entries.filter { $0.row.kind == .unrecognised }.map { $0.row.key }
        #expect(labelKeys == ["k"], "parser: a label-form Button's shortcut was not carried on its unrecognised row")

        let wrapped = CommandsMenuParser.parseMenus(inBody: "if flag {\n    CommandMenu(\"M\") { }\n}")
        let wrappedNames = wrapped.map { $0.name }
        #expect(wrappedNames.contains("<outside any menu>"), "parser: an if around a whole CommandMenu was read silently")

        let permitted: [String] = [
            "Button(\"A\") {\n    if flag { workspace.a() } else { workspace.b() }\n}\n.keyboardShortcut(\"a\")",
            "Button(\"B\", action: act)",
            "Button(\"if\") { }",
            "Button(\"Retry\") { }\n.help(\"x\")",
            "Divider(); Divider()",
            "ForEach(1...9, id: \\.self) { ordinal in\n    Button(\"Pane \\(ordinal)\") { }\n}",
            "Menu(\"S\") {\n    ForEach(ws) { w in\n        Button(w.name) { workspace.go(w.id) }\n    }\n}",
        ]
        for text in permitted {
            let parsed = Self.parsedSynthetic(text)
            let count = Self.unrecognisedCount(parsed.entries)
            #expect(count == 0, "parser: a modelled form was read as unrecognised: \(text)")
            #expect(parsed.names == ["M"], "parser: a modelled form changed the menus read: \(text)")
        }
        let actionIf = Self.parsedSynthetic("Button(\"A\") {\n    if flag { workspace.a() } else { workspace.b() }\n}")
        let actionIfCalls = actionIf.entries.first(where: { $0.row.title == "A" })?.calls
        #expect(actionIfCalls == ["workspace.a()", "workspace.b()"], "parser: calls inside an action's if were not read")

        let keyedChild = Self.parsedSynthetic("Menu(\"S\") { Button(\"A\") { }.keyboardShortcut(\"m\") }")
        let keyedMenu = Self.parsedSynthetic("Menu(\"S\") { Button(\"A\") { } }.keyboardShortcut(\"s\")")
        let sibling = Self.parsedSynthetic("Menu(\"S\") { Button(\"A\") { } }\nButton(\"B\") { }\n.keyboardShortcut(\"b\")")
        let keyedChildHits = Self.submenusCarryingAShortcut(keyedChild.entries)
        let keyedMenuHits = Self.submenusCarryingAShortcut(keyedMenu.entries)
        let siblingHits = Self.submenusCarryingAShortcut(sibling.entries)
        let siblingKey = sibling.entries.first(where: { $0.row.title == "B" })?.row.key
        #expect(keyedChildHits == ["S"], "parser: a shortcut on a row inside a submenu was not caught")
        #expect(keyedMenuHits == ["S"], "parser: a shortcut on a submenu itself was not caught")
        #expect(siblingHits.isEmpty, "parser: a sibling Button's shortcut was attributed to the submenu before it")
        #expect(siblingKey == "b", "parser: the sibling Button's own shortcut was lost")

        let groups = Self.dividerGroups([CommandsMenuParser.divider, CommandsMenuParser.item("A"), CommandsMenuParser.divider, CommandsMenuParser.divider, CommandsMenuParser.item("B"), CommandsMenuParser.submenu("C"), CommandsMenuParser.divider])
        #expect(groups == [["A"], ["B", "C"]], "parser: divider grouping produced an empty or merged group")
    }
}
