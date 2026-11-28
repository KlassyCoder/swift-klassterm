import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice B (plan section 4.2 and
/// Amendment 1 section 11.3): the workstream header's one action model,
/// `WorkstreamMenuAction`, and the header and `PaneCommands` wiring that
/// renders and opens through it.
///
/// **Slice boundary, stated so the next slice does not have to guess.**
/// Slice B emits every case but `close`; slice C adds `close` to the middle
/// group beside `moveToNewWindow`. `theGroupsAreTheDecidedOrderIgnoringClose`
/// compares with `close` filtered out, so it is green after slice B and
/// stays green through slice C. The exact final value, with `close`, is
/// slice C's test to write (plan section 5.2 asks for the split; this
/// file holds only slice B's half).
///
/// The two scans read comment-stripped source (`FlightdeckTests` cannot
/// evaluate a SwiftUI `body`): a green says the call shapes are present,
/// not that a click reaches them. Manual rows MP-B1 and MP-MV1 are the
/// rest.
@Suite("Workstream header actions (slice B, Amendment 1 section 11)")
struct WorkstreamMenuActionTests {

    /// **Plan section 4.2 titles, Amendment 1 section 11.3's
    /// `moveToNewWindow`.** Every case carries its decided title, and the
    /// case list is exactly these eleven in this order (a case added
    /// without a decided title fails the first expectation).
    ///
    /// Production edit that makes this fail: keep the old header's
    /// "New Pane in Workstream…" as `newPane`'s title; title
    /// `moveToNewWindow` "Open in New Window".
    @Test func everyActionCarriesItsDecidedTitle() {
        let expected: [(action: WorkstreamMenuAction, title: String)] = [
            (.rename, "Rename\u{2026}"),
            (.defaultProject, "Default Project"),
            (.newPane, "New Pane\u{2026}"),
            (.newWorktreePane, "New Worktree Pane\u{2026}"),
            (.resume, "Resume Workstream"),
            (.newClaudePane, "New Claude Pane"),
            (.newCodexPane, "New Codex Pane"),
            (.newTerminalPane, "New Terminal Pane"),
            (.moveToNewWindow, "Move to New Window"),
            (.close, "Close Workstream"),
            (.delete, "Delete Workstream"),
        ]
        #expect(expected.map { $0.action } == WorkstreamMenuAction.allCases, "the case list is not the eleven decided actions in order")
        for entry in expected {
            #expect(entry.action.title == entry.title, "\(entry.action) does not carry its decided title")
        }
    }

    /// **R4/R19, SP5.** The exact groups for all four combinations of a
    /// dormant pane and a resolved default. Quick actions are one complete
    /// group only when a default exists; Resume remains conditional and no
    /// group is empty.
    ///
    /// Production edit that makes this fail: always include `resume` (the
    /// no-dormant value gains it); put `moveToNewWindow` in the first group;
    /// omit `newWorktreePane`.
    @Test func theGroupsAreExactForEveryDormantAndDefaultCombination() {
        let management: [WorkstreamMenuAction] = [.rename, .defaultProject, .newPane, .newWorktreePane]
        let quick: [WorkstreamMenuAction] = [.newClaudePane, .newCodexPane, .newTerminalPane]
        let window: [WorkstreamMenuAction] = [.moveToNewWindow, .close]
        let destructive: [WorkstreamMenuAction] = [.delete]
        let cases: [(dormant: Bool, hasDefault: Bool, expected: [[WorkstreamMenuAction]])] = [
            (false, false, [management, window, destructive]),
            (true, false, [management + [.resume], window, destructive]),
            (false, true, [management, quick, window, destructive]),
            (true, true, [management + [.resume], quick, window, destructive]),
        ]
        for entry in cases {
            let groups = WorkstreamMenuAction.groups(hasDormantPane: entry.dormant, hasDefaultProject: entry.hasDefault)
            #expect(groups == entry.expected, "wrong groups for dormant=\(entry.dormant), default=\(entry.hasDefault)")
            #expect(!groups.contains(where: { $0.isEmpty }), "an empty group would draw a stray divider")
        }
    }

    // MARK: - Wiring scans

    private static func strippedSource(_ relativePath: String) throws -> String {
        try NewWorktreeTargetTests.strippedSource(relativePath)
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    /// **Plan section 4.2 wiring, Amendment 1 section 11.3.** The header
    /// renders its menu from `WorkstreamMenuAction.groups(hasDormantPane:)`
    /// (so the ellipsis menu and the right-click menu cannot drift from
    /// the model), no longer carries the old hand-written "New Pane in
    /// Workstream…" item, calls `onNewWorktreePaneInWorkstream()`, and opens
    /// a window through `PaneCommands.openConsoleWindow(openWindow)` after
    /// `onMoveToNewWindow()`; it disables nothing (Move to New Window is
    /// always enabled, the approved decision). The rail wires both closures
    /// with its OWN `windowID` and `section.id`, never the front window.
    ///
    /// Production edit that makes this fail: leave the header's
    /// hand-written items in place; open the window without asking
    /// `requestMoveToNewWindow` first; wire the rail through
    /// `commandTargetWindowID`.
    @Test func theHeaderMenuRendersFromTheActionModelAndActsInItsOwnWindow() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        #expect(header.contains("WorkstreamMenuAction.groups(hasDormantPane: hasDormantPane, hasDefaultProject: defaultProjectID != nil)"), "the header menu is not rendered from both workstream state inputs")
        #expect(NewWorktreeTargetTests.occurrences(of: "actionItems", in: header) >= 3, "the ellipsis and context menu do not share the one actionItems model")
        #expect(!header.contains("\"New Pane in Workstream\u{2026}\""), "the header still hand-writes the old New Pane item")
        #expect(header.contains("onNewWorktreePaneInWorkstream()"), "the header never calls onNewWorktreePaneInWorkstream")
        #expect(header.contains("onMoveToNewWindow()"), "the header never asks onMoveToNewWindow")
        #expect(header.contains("PaneCommands.openConsoleWindow(openWindow)"), "the header does not open the new window through PaneCommands.openConsoleWindow")
        #expect(!header.contains(".disabled("), "a header menu item is disabled; Move to New Window is always enabled")

        let rail = try Self.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("WorkstreamHeaderRowView("), "scan premise: the rail builds the header")
        #expect(rail.contains("requestMoveToNewWindow(section.id, fromWindow: windowID)"), "the rail does not ask to move THIS section from THIS window")
        #expect(rail.contains("onNewWorktreePaneInWorkstream(section.id)"), "the rail does not pass this section to its new-worktree closure")
        #expect(!rail.contains("commandTargetWindowID"), "the rail resolves the front window")
    }

    /// **R4/R19, SP6.** The shared header renderer presents an optional
    /// Default Project picker with explicit optional tags and maps every
    /// quick title to its one CLI kind. Because both surfaces use
    /// `actionItems`, this pins the ellipsis and right-click surfaces
    /// together instead of scanning for loose tokens anywhere in the file.
    ///
    /// Production edit that makes this fail: hand-write one surface, tag a
    /// UUID non-optionally, omit None, map two titles to one CLI kind, or
    /// make a quick-action branch call a second or wrong CLI action.
    @Test func theSharedRendererHasTheOptionalPickerAndExactQuickMappings() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        let renderer = try #require(
            ProjectsWindowScanTests.block(after: "private var actionItems", in: header),
            "the shared actionItems renderer was not found"
        )
        #expect(renderer.body.contains("WorkstreamMenuAction.groups(hasDormantPane: hasDormantPane, hasDefaultProject: defaultProjectID != nil)"))
        #expect(renderer.body.contains("actionButton(for: action)"), "the shared renderer does not dispatch every model action")

        let button = try #require(
            ProjectsWindowScanTests.block(after: "private func actionButton(for action: WorkstreamMenuAction)", in: header),
            "the action renderer was not found"
        )
        let defaultProjectStart = try #require(
            button.body.range(of: "case .defaultProject:"),
            "the action renderer has no default-project branch"
        )
        let afterDefaultProject = button.body[defaultProjectStart.upperBound...]
        let newPaneStart = try #require(
            afterDefaultProject.range(of: "case .newPane:"),
            "the default-project branch is not followed by the new-pane branch"
        )
        let defaultProjectBranch = afterDefaultProject[..<newPaneStart.lowerBound]
        try #require(!defaultProjectBranch.isEmpty, "the isolated default-project branch is empty")
        #expect(defaultProjectBranch.contains("Picker(\"Default Project\""), "Default Project is not an actual nested picker in its action branch")
        #expect(
            defaultProjectBranch.contains("Text(\"None\").tag(nil as UUID?)"),
            "the picker has no labelled None option with an explicitly optional tag"
        )
        #expect(defaultProjectBranch.contains(".tag(Optional(choice.id))"), "project rows in the default-project branch do not use optional UUID tags")

        let expectedMappings = [
            ".newClaudePane": ".claude",
            ".newCodexPane": ".codex",
            ".newTerminalPane": ".shell",
        ]
        for (action, cli) in expectedMappings {
            guard let actionRange = button.body.range(of: "case \(action):") else {
                Issue.record("missing quick-action branch \(action)")
                continue
            }
            let tail = button.body[actionRange.upperBound...]
            let end = tail.range(of: "case ")?.lowerBound ?? tail.endIndex
            let branch = tail[..<end]
            #expect(branch.contains("onNewPaneInDefaultProject(\(cli))"), "\(action) does not map to \(cli)")
            #expect(Self.occurrences(of: "onNewPaneInDefaultProject(", in: String(branch)) == 1, "\(action) invokes more than one default-project pane action")
        }
    }

    /// **Amendment 1 section 11.3, "Where the id is minted".** Every
    /// console window opens through `PaneCommands.openConsoleWindow(_:)`:
    /// `WindowID()` appears exactly once in `App/PaneCommands.swift` (inside
    /// that static), and "New Window" and "Open Workstream in New Window"
    /// both call it.
    ///
    /// Production edit that makes this fail: leave either menu item on
    /// its own `openWindow(id: "console", value: WindowID())` (the count
    /// reads 2 or 3).
    @Test func everyConsoleWindowOpensThroughOneMintingSite() throws {
        let commands = try Self.strippedSource("App/PaneCommands.swift")
        try #require(commands.contains("static func openConsoleWindow("), "scan premise: openConsoleWindow is declared")
        let mints = NewWorktreeTargetTests.occurrences(of: "WindowID()", in: commands)
        let calls = NewWorktreeTargetTests.occurrences(of: "openConsoleWindow(openWindow)", in: commands)
        #expect(mints == 1, "WindowID() is minted outside openConsoleWindow")
        #expect(calls >= 2, "New Window and Open Workstream in New Window do not both open through openConsoleWindow")
    }
}
