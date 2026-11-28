import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// `WorkstreamRailView`'s three pure static helpers - the P2 replacement for
/// `PaneRailViewTests` (deleted; `PaneRailView` itself is gone). Two of the
/// three (`disambiguationSuffix(for:in:)`, `paneDisambiguationSuffix(for:in:)`)
/// carry the same non-obvious index math the old suite covered, now split
/// into a WORKSTREAM-level suffix (new in P2) and a PANE-level suffix rescoped
/// PER WORKSTREAM (matrix row 22) instead of globally. The third
/// (`isMissing(_:)`) is new: matrix row 7's fix, computed from a pane's OWN
/// `folderPath` rather than the project registry's `availability(for:)`.
///
/// Builds `PaneSession`s directly (`spawnPermitted: false`, so nothing ever
/// forks) purely to give each one a `displayName`/`identity` - no SwiftTerm
/// import needed, same as `PaneSessionLifecycleTests`.
@MainActor
@Suite("WorkstreamRailView")
struct WorkstreamRailViewTests {
    private static func strippedSource(_ relativePath: String) throws -> String {
        try NewWorktreeTargetTests.strippedSource(relativePath)
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    private func makeSession(displayName: String, projectID: UUID? = nil, folderPath: String? = nil) -> PaneSession {
        let identity = PaneIdentity(folderPath: folderPath ?? TestScratch.root.path)
        return PaneSession(identity: identity, port: FakeChildProcessPort(), spawnPermitted: false, projectID: projectID, displayName: displayName)
    }

    private func makeWorkstream(name: String, ordinal: Int) -> WorkstreamRecord {
        WorkstreamRecord(name: name, ordinal: ordinal)
    }

    // MARK: - AM-P14: the empty rail never claims there are no workstreams when there are

    /// **T-AM-P14, property AM-P14 (P5.3 Amendment 1, AM-6).** The rail's
    /// empty state distinguishes "no workstreams exist" from "this window
    /// hosts none of the ones that do": both literal strings are pinned
    /// individually, and their inequality on top, so a lazy differentiation
    /// (one string with a count spliced in, or the same string twice)
    /// cannot pass. `static`, so `FlightdeckTests` reads the output without
    /// rendering. Production edit that makes it fail: return the same
    /// string for both counts (the stub's own shape - red by design).
    @Test func theEmptyStateNamesWhetherWorkstreamsExistElsewhere() {
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 0) == "No workstreams yet.")
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 1) == "No workstreams in this window.")
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 3) == "No workstreams in this window.")
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 3) != WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 0), "the empty rail claims there are no workstreams when there are three")
    }

    // MARK: - Default-project header bridge

    /// The rail forwards this section's project choices and default to its
    /// header, then resolves both header callbacks with this section id and
    /// this view's window id. This keeps right-click quick panes scoped to
    /// the rail that rendered them.
    ///
    /// Production edit that makes this fail: omit either default-project
    /// input, set the default for another workstream, or open a quick pane
    /// with another section or the command-target window.
    @Test func headerBridgeForwardsDefaultProjectInputsAndOwnWindowCallbacks() throws {
        let rail = try Self.strippedSource("UI/WorkstreamRailView.swift")
        let header = try #require(
            ProjectsWindowScanTests.block(after: "private func header(for", in: rail),
            "scan premise: WorkstreamRailView has no brace-matched header bridge"
        )
        try #require(header.body.contains("WorkstreamHeaderRowView("), "scan premise: the bridge does not construct WorkstreamHeaderRowView")
        #expect(Self.occurrences(of: "projectChoices:", in: header.body) == 1)
        #expect(header.body.contains("projectChoices: projectChoices"), "the header does not receive this rail's project choices")
        #expect(Self.occurrences(of: "defaultProjectID:", in: header.body) == 1)
        #expect(header.body.contains("defaultProjectID: section.defaultProjectID"), "the header does not receive this section's default project")

        let setDefault = try #require(ProjectsWindowScanTests.block(after: "onSetDefaultProject:", in: header.body), "the header bridge has no default-project callback")
        #expect(setDefault.body.contains("workspace.workstreams.setDefaultProject(id: section.id, projectID: projectID)"), "the default-project callback does not target this section")

        let quickPane = try #require(ProjectsWindowScanTests.block(after: "onNewPaneInDefaultProject:", in: header.body), "the header bridge has no quick-pane callback")
        #expect(quickPane.body.contains("workspace.openPaneInDefaultProject(workstreamID: section.id, cli: cli, inWindow: windowID)"), "the quick-pane callback does not target this section in this rail window")
    }

    // MARK: - Rail Header and Usage Text Polish: the leading chevron (SP-1, SP-2)

    /// **Plan section 5's four literals, recovery rows E1 and MP-4's
    /// inputs.** The chevron is `chevron.down` while expanded and
    /// `chevron.right` while collapsed; its help names the action a click
    /// takes; its accessibility label names the workstream (so VoiceOver
    /// can tell two headers apart) and its value names the state. Every
    /// pair is also asserted unequal, so a helper that ignores its flag
    /// cannot pass on one lucky literal.
    ///
    /// Production edit that makes this fail: return the sentinel (the
    /// stubs); swap the two symbols (a collapsed workstream showing the
    /// expanded chevron); ignore `isExpanded`; label the chevron with a
    /// bare noun instead of the workstream's title.
    @Test func headerDisclosureHelpersNameBothStates() {
        #expect(WorkstreamHeaderRowView.disclosureSymbolName(isExpanded: true) == "chevron.down")
        #expect(WorkstreamHeaderRowView.disclosureSymbolName(isExpanded: false) == "chevron.right")
        #expect(WorkstreamHeaderRowView.disclosureSymbolName(isExpanded: true) != WorkstreamHeaderRowView.disclosureSymbolName(isExpanded: false), "the chevron looks the same in both states")

        #expect(WorkstreamHeaderRowView.disclosureAccessibilityValue(isExpanded: true) == "Expanded")
        #expect(WorkstreamHeaderRowView.disclosureAccessibilityValue(isExpanded: false) == "Collapsed")
        #expect(WorkstreamHeaderRowView.disclosureAccessibilityValue(isExpanded: true) != WorkstreamHeaderRowView.disclosureAccessibilityValue(isExpanded: false), "VoiceOver hears the same state either way")

        #expect(WorkstreamHeaderRowView.disclosureHelp(isExpanded: true) == "Collapse Workstream")
        #expect(WorkstreamHeaderRowView.disclosureHelp(isExpanded: false) == "Expand Workstream")
        #expect(WorkstreamHeaderRowView.disclosureHelp(isExpanded: true) != WorkstreamHeaderRowView.disclosureHelp(isExpanded: false), "the help text ignores the state")

        #expect(WorkstreamHeaderRowView.disclosureAccessibilityLabel(title: "A #2") == "Panes in A #2")
        #expect(WorkstreamHeaderRowView.disclosureAccessibilityLabel(title: "Beta") == "Panes in Beta")
    }

    /// **SP-1 (R7, now app-enforced) and SP-2; recovery rows E1, E2, E4,
    /// E6, E7, E8's structure and E10.** There is no native leading
    /// disclosure for a sidebar `Section` (plan F6), so the chevron is the
    /// header's own `Button`, and nothing but the model may decide what it
    /// shows or whether rows appear:
    /// - the rail's sections are plain, non-collapsible `Section { }`s
    ///   (no `Section(isExpanded:`, no `expansion(for` binding left), so
    ///   there is never a second, native indicator;
    /// - the rows are emitted only inside `if section.isExpanded { }`, the
    ///   same model flag the chevron reads, passed as
    ///   `isExpanded: section.isExpanded`;
    /// - a click calls `workspace.toggleCollapse(id: section.id)` for THIS
    ///   section, never the command-target workstream, wrapped in
    ///   `withAnimation` (re-review finding C: `.animation(value:)` on a
    ///   `Section` in a `List` likely does not animate row
    ///   insertion/removal on its own, unlike the menu path's equivalent
    ///   toggle, which is already wrapped);
    /// - the header holds no expansion state of its own (no `@State`
    ///   mentioning "expanded", case-insensitively; the vacuity guard is
    ///   that the header's other `@State` lines ARE seen);
    /// - SP-2: the `header:` is not gated on `isExpanded` and neither is
    ///   the `Section` itself, and the chevron sits in the header's outer
    ///   `HStack` before the rename `Group`, so it exists in both rename
    ///   states and inside the `.contextMenu` carrier. Paired positive:
    ///   `closeDialogCarrier` still reads `.renameGroup`, which it cannot
    ///   if the chevron went into the `Group` or brought its own `HStack`.
    ///
    /// Production edit that makes this fail: `@State private var
    /// isExpanded` toggled locally (M1); `ForEach(section.rows)` not gated
    /// by `if section.isExpanded` (M2); keep `Section(isExpanded:)` beside
    /// the chevron; wire the chevron to another id or to
    /// `toggleCommandTargetWorkstreamCollapsed()`; gate the header or the
    /// whole `Section` on `isExpanded`; move the chevron into the rename
    /// `else` branch; ship without the chevron at all (today's tree); or
    /// (re-review finding C) drop the `withAnimation` wrapper around the
    /// toggle, or wire the toggle to anything but
    /// `workspace.toggleCollapse(id: section.id)` inside it.
    @Test func disclosureAndRowsFollowThePersistedFlag() throws {
        let rail = try Self.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("struct WorkstreamRailView"), "scan premise: this is the rail's source")
        #expect(!rail.contains("Section(isExpanded:"), "the rail still uses the native collapsible Section")
        #expect(!rail.contains("expansion(for"), "the rail still carries the native disclosure binding")
        #expect(!rail.contains("toggleCommandTargetWorkstreamCollapsed"), "the rail toggles the command-target workstream, not its own section")

        let sections = try #require(
            ProjectsWindowScanTests.block(after: "ForEach(model.sections)", in: rail),
            "scan premise: the rail has no brace-matched ForEach over its sections"
        )
        let sectionStart = try #require(sections.body.range(of: "Section {"), "the rail's section is not a plain, non-collapsible Section")
        #expect(!sections.body[sections.body.startIndex..<sectionStart.lowerBound].contains("if "), "the whole Section (and with it the header) is gated")
        // `block(after:)` opens on the first brace AFTER its label, so the
        // label here stops short of the Section's own brace.
        let fromSection = String(sections.body[sectionStart.lowerBound...])
        let content = try #require(ProjectsWindowScanTests.block(after: "Section", in: fromSection), "the Section's content could not be brace-matched")
        let gate = try #require(ProjectsWindowScanTests.block(after: "if section.isExpanded", in: content.body), "the section's rows are not gated on the model's isExpanded")
        #expect(gate.body.contains("ForEach(section.rows)"), "the gated block does not emit the section's rows")
        #expect(!content.body.replacingOccurrences(of: gate.body, with: "").contains("ForEach(section.rows)"), "rows are also emitted outside the isExpanded gate")
        let afterContent = content.rest.drop(while: { $0.isWhitespace })
        #expect(afterContent.hasPrefix("header:"), "the Section's header does not follow its content")
        let headerSlot = try #require(ProjectsWindowScanTests.block(after: "header:", in: content.rest), "the Section has no brace-matched header")
        #expect(headerSlot.body.contains("header(for: section"), "the Section's header is not the workstream header")
        #expect(!headerSlot.body.contains("isExpanded"), "the header is gated on isExpanded, so a collapsed workstream loses its needs-you count")

        let bridge = try #require(
            ProjectsWindowScanTests.block(after: "private func header(for", in: rail),
            "scan premise: WorkstreamRailView has no brace-matched header bridge"
        )
        #expect(bridge.body.contains("isExpanded: section.isExpanded"), "the chevron does not read the model's isExpanded")
        #expect(Self.occurrences(of: "isExpanded:", in: bridge.body) == 1, "the header receives isExpanded more than once")
        #expect(
            bridge.body.contains("onToggleExpanded: { withAnimation { workspace.toggleCollapse(id: section.id) } }"),
            "the chevron does not toggle THIS section's persisted collapse inside withAnimation"
        )

        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        #expect(header.contains("let isExpanded: Bool"), "the header does not take isExpanded from the model")
        #expect(header.contains("let onToggleExpanded: () -> Void"), "the header has no toggle callback")
        let stateLines = header.components(separatedBy: "\n").filter { $0.contains("@State") }
        try #require(stateLines.count >= 2, "vacuity guard: the header's existing @State lines were not seen")
        #expect(!stateLines.contains(where: { $0.lowercased().contains("expanded") }), "the header holds its own expansion state")

        let chevron = try #require(header.range(of: "Button(action: onToggleExpanded)"), "the header has no chevron button calling onToggleExpanded")
        let outerStack = try #require(header.range(of: "HStack(alignment: .top, spacing: 6)"), "scan premise: the header's outer HStack was not found")
        let renameGroup = try #require(header.range(of: "Group {"), "scan premise: the header's rename Group was not found")
        let renameBranch = try #require(header.range(of: "if isRenaming {"), "scan premise: the header's rename branch was not found")
        #expect(outerStack.upperBound < chevron.lowerBound, "the chevron is not inside the header's outer HStack")
        #expect(chevron.lowerBound < renameGroup.lowerBound, "the chevron is not before the rename Group, so it is not leading or not in both rename states")
        #expect(chevron.lowerBound < renameBranch.lowerBound, "the chevron sits in a rename branch")
        #expect(Self.occurrences(of: "Button(action: onToggleExpanded)", in: header) == 1, "the header draws more than one chevron")

        let chevronLabel = try #require(ProjectsWindowScanTests.block(after: "Button(action: onToggleExpanded)", in: header), "the chevron's label could not be brace-matched")
        #expect(chevronLabel.body.contains("Image(systemName: Self.disclosureSymbolName(isExpanded: isExpanded))"), "the chevron's symbol is not derived from isExpanded")
        let chevronModifiers = chevronLabel.rest[chevronLabel.rest.startIndex..<(chevronLabel.rest.range(of: "Group {")?.lowerBound ?? chevronLabel.rest.endIndex)]
        #expect(chevronModifiers.contains(".accessibilityValue(Self.disclosureAccessibilityValue(isExpanded: isExpanded))"), "VoiceOver does not hear the chevron's state")
        #expect(chevronModifiers.contains(".accessibilityLabel(Self.disclosureAccessibilityLabel(title: title))"), "the chevron's accessibility label does not name the workstream")
        #expect(chevronModifiers.contains(".help(Self.disclosureHelp(isExpanded: isExpanded))"), "the chevron has no state-derived help")

        #expect(WorkstreamCloseTests.closeDialogCarrier(in: header) == .renameGroup, "the chevron broke the close dialog's rename-Group carrier")
    }

    /// **SP-2 gap closed (review finding).**
    /// `disclosureAndRowsFollowThePersistedFlag` above proves only that the
    /// RAIL's `header:` slot is never gated on `isExpanded` - it never looks
    /// inside `WorkstreamHeaderRowView`'s own body, so an edit gating one of
    /// the header's internal controls on `isExpanded` (e.g. `if
    /// needsYouCount > 0 && isExpanded`, or wrapping the ellipsis `Menu` or
    /// "Resume Workstream" the same way) would hide the only needs-you
    /// signal left once a workstream is collapsed, and nothing above would
    /// catch it. This reads the rename `Group`'s `else` branch (the
    /// non-renaming content: the title, the pane count, the needs-you
    /// count, Resume Workstream and the ellipsis Menu) and requires it to
    /// contain no `isExpanded` literal at all. Premises: the else branch is
    /// non-empty and does contain the needs-you `Text`, so the scan cannot
    /// pass vacuously by matching an empty or wrong block.
    ///
    /// Production edit that makes this fail: gate the needs-you `Text`, the
    /// Resume Workstream `Button`, or the ellipsis `Menu` on `isExpanded`
    /// inside `WorkstreamHeaderRowView.body`'s rename-`else` branch.
    @Test func headerBodyNeverGatesItsControlsOnIsExpanded() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        let notRenaming = try #require(
            ProjectsWindowScanTests.elseBlock(afterIf: "if isRenaming", in: header),
            "scan premise: the header has no rename else branch"
        )
        try #require(!notRenaming.isEmpty, "scan premise: the else block is empty")
        try #require(
            notRenaming.contains("Text(\"Needs you: \\(needsYouCount)\")"),
            "scan premise: the needs-you count text was not found in the else block"
        )
        #expect(
            !notRenaming.contains("isExpanded"),
            "a control in the header's else branch is gated on isExpanded, hiding it while the workstream is collapsed"
        )
    }

    /// **Hardening (re-review, finding A).**
    /// `headerBodyNeverGatesItsControlsOnIsExpanded` above reads only the
    /// rename `Group`'s `else` branch, so an `isExpanded` read placed
    /// OUTSIDE that branch evades it entirely: a computed `private var
    /// showsNeedsYou: Bool { needsYouCount > 0 && isExpanded }` referenced
    /// from inside the else branch (the property's own declaration sits
    /// above `body`, outside the scanned block, so the else branch itself
    /// would still read clean), or a modifier such as `.opacity(isExpanded
    /// ? 1 : 0)` on the `Group` or the outer `HStack` (also outside the
    /// scanned block). Neither is caught above.
    ///
    /// This pins EVERY identifier-bounded occurrence of `isExpanded` across
    /// the whole comment-stripped file to the shapes the source has today
    /// (read directly off `WorkstreamHeaderRowView.swift`): the `let
    /// isExpanded: Bool` declaration (1 occurrence), the three chevron call
    /// sites `Self.disclosureSymbolName/disclosureHelp/disclosureAccessibilityValue(isExpanded:
    /// isExpanded)` (2 each: the argument label plus the value - 6 total),
    /// and the three (of the four - `disclosureAccessibilityLabel(title:)`
    /// takes no `isExpanded`) `disclosure*` statics that do take it, each
    /// contributing one occurrence in its parameter declaration and one in
    /// its ternary body (2 each - 6 total). 1 + 6 + 6 = 13. Each of the ten
    /// statements below is also asserted to occur exactly once, so an
    /// occurrence added elsewhere cannot hide by exactly offsetting one of
    /// these being removed - each named statement's own presence is
    /// checked independently of the total.
    ///
    /// Vacuity guard: the expected total (13) is computed from this
    /// hardcoded table, not read back from the scan being tested, and is
    /// additionally required to equal the literal 13 so a table typo cannot
    /// silently make the pin agree with itself.
    ///
    /// **Residual (re-review): `isCollapsed` is the same evasion under a
    /// different name.** The header already receives `workstream:
    /// WorkstreamRecord`, and `WorkstreamRecord.isCollapsed` (`Flightdeck/
    /// Workspace/WorkstreamRecord.swift`) is a real, already-in-scope field
    /// - `if needsYouCount > 0 && !workstream.isCollapsed` in the rename
    /// else branch would hide the needs-you count exactly like a raw
    /// `isExpanded` read would, but names none of the ten allowed
    /// statements and passes every assertion above (the pin only counts the
    /// literal token `isExpanded`). So this file's own source is also
    /// required to name no `isCollapsed` at all.
    ///
    /// Production edit that makes this fail: any `isExpanded` read outside
    /// these ten statements (a computed property, an `.opacity`/`.disabled`
    /// modifier on the `Group` or outer `HStack`, a second mirror of the
    /// value into local state, etc.), one of the ten statements changing
    /// shape or being duplicated, or gating any control on
    /// `workstream.isCollapsed` (or any other `isCollapsed` read) instead.
    @Test func isExpandedIsReadOnlyAtTheChevronAndItsStatics() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")

        // (exact statement as it appears in source, how many
        // identifier-bounded "isExpanded" occurrences that statement
        // contributes)
        let allowedStatements: [(statement: String, count: Int)] = [
            ("let isExpanded: Bool", 1),
            ("Self.disclosureSymbolName(isExpanded: isExpanded)", 2),
            ("Self.disclosureHelp(isExpanded: isExpanded)", 2),
            ("Self.disclosureAccessibilityValue(isExpanded: isExpanded)", 2),
            ("static func disclosureSymbolName(isExpanded: Bool) -> String {", 1),
            ("isExpanded ? \"chevron.down\" : \"chevron.right\"", 1),
            ("static func disclosureAccessibilityValue(isExpanded: Bool) -> String {", 1),
            ("isExpanded ? \"Expanded\" : \"Collapsed\"", 1),
            ("static func disclosureHelp(isExpanded: Bool) -> String {", 1),
            ("isExpanded ? \"Collapse Workstream\" : \"Expand Workstream\"", 1),
        ]

        var expectedTotal = 0
        for allowed in allowedStatements {
            #expect(
                Self.occurrences(of: allowed.statement, in: header) == 1,
                "an allowed isExpanded statement is missing or duplicated: \(allowed.statement)"
            )
            expectedTotal += allowed.count
        }
        try #require(expectedTotal == 13, "vacuity guard: the allowed-statement table no longer sums to the expected 13")

        let actualTotal = ProjectsWindowScanTests.identifierOccurrences(of: "isExpanded", in: header).count
        #expect(
            actualTotal == expectedTotal,
            "isExpanded is read somewhere other than the chevron and its statics (found \(actualTotal) occurrences, expected \(expectedTotal))"
        )

        #expect(
            ProjectsWindowScanTests.identifierOccurrences(of: "isCollapsed", in: header).isEmpty,
            "the header names workstream.isCollapsed - the same collapse gate under a different name, evading the isExpanded-only pin above"
        )
    }

    /// **Plan section 2 (header), manual row MP-3's code half.** The
    /// workstream name renders at `.title3` semibold (larger than the old
    /// `.headline`) in the explicit label colour `Color.primary` (darker than
    /// a sidebar header's inherited style), and keeps its one-line middle
    /// truncation. The modifiers are read off the `Text(title)` in the
    /// rename `else` branch only, up to the next view, so a `.font` on the
    /// secondary texts cannot satisfy it.
    ///
    /// Production edit that makes this fail: keep `.font(.headline)`; use
    /// `.foregroundStyle(.primary)` (hierarchical, not the explicit colour);
    /// apply the font to the whole header instead of the title; drop the
    /// title's line limit or truncation.
    @Test func headerTitleIsLargerAndPrimary() throws {
        let header = try Self.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        let notRenaming = try #require(ProjectsWindowScanTests.elseBlock(afterIf: "if isRenaming", in: header), "scan premise: the header has no rename else branch")
        let title = try #require(notRenaming.range(of: "Text(title)"), "the else branch does not render the title")
        let afterTitle = notRenaming[title.upperBound...]
        let nextView = ["Text(", "if ", "Spacer(", "Button(", "Menu"]
            .compactMap { afterTitle.range(of: $0)?.lowerBound }
            .min() ?? afterTitle.endIndex
        let titleModifiers = afterTitle[afterTitle.startIndex..<nextView]
        #expect(titleModifiers.contains(".lineLimit(1)"), "scan premise: the title's own modifiers were not isolated (or its line limit was dropped)")
        #expect(titleModifiers.contains(".truncationMode(.middle)"), "the title lost its middle truncation")
        #expect(titleModifiers.contains(".font(.title3.weight(.semibold))"), "the workstream name is not the larger title3 semibold")
        #expect(titleModifiers.contains(".foregroundStyle(Color.primary)"), "the workstream name is not in the explicit primary label colour")
        #expect(!header.contains(".font(.headline)"), "the header still renders a headline-sized name")
    }

    // MARK: - Workstream-level disambiguation

    /// Fails if `disambiguationSuffix(for:in:)` computed a suffix
    /// unconditionally instead of only when more than one workstream shares a
    /// name - matrix row 21: "two workstreams with the same name | allowed.
    /// Rail appends a per-render ` #2` suffix, NEVER stored."
    @Test func noWorkstreamSuffixWhenEveryNameIsUnique() {
        let workstreams = [makeWorkstream(name: "Alpha", ordinal: 0), makeWorkstream(name: "Beta", ordinal: 1), makeWorkstream(name: "Gamma", ordinal: 2)]
        for index in workstreams.indices {
            #expect(WorkstreamRailView.disambiguationSuffix(for: index, in: workstreams) == "")
        }
    }

    /// Fails if the position-among-same-name computation used the workstream's
    /// absolute index instead of its RANK among workstreams sharing the name -
    /// same shape as the pane-level test below, one level up.
    @Test func twoWorkstreamsWithTheSameNameGetSequentialSuffixesIndependentPerName() {
        let workstreams = [
            makeWorkstream(name: "A", ordinal: 0),
            makeWorkstream(name: "B", ordinal: 1),
            makeWorkstream(name: "A", ordinal: 2),
            makeWorkstream(name: "C", ordinal: 3),
            makeWorkstream(name: "B", ordinal: 4),
        ]

        #expect(WorkstreamRailView.disambiguationSuffix(for: 0, in: workstreams) == " #1")
        #expect(WorkstreamRailView.disambiguationSuffix(for: 1, in: workstreams) == " #1")
        #expect(WorkstreamRailView.disambiguationSuffix(for: 2, in: workstreams) == " #2")
        #expect(WorkstreamRailView.disambiguationSuffix(for: 3, in: workstreams) == "")
        #expect(WorkstreamRailView.disambiguationSuffix(for: 4, in: workstreams) == " #2")
    }

    // MARK: - Pane-level disambiguation (rescoped per workstream, matrix row 22)

    /// Fails if the suffix were computed unconditionally instead of only
    /// when more than one pane shares a name.
    @Test func noPaneSuffixWhenEveryDisplayNameIsUnique() {
        let panes = [makeSession(displayName: "A"), makeSession(displayName: "B"), makeSession(displayName: "C")]
        for index in panes.indices {
            #expect(WorkstreamRailView.paneDisambiguationSuffix(for: index, in: panes) == "")
        }
    }

    /// Fails if the position-among-same-name computation used the pane's
    /// absolute index instead of its RANK among panes sharing the name
    /// (e.g. `" #\(index + 1)"` instead of `" #\(position + 1)"`), which
    /// would show " #3" and " #4" for a second pair of duplicates instead of
    /// " #1" and " #2" for each name independently.
    @Test func twoPanesOnTheSameFolderGetSequentialSuffixesIndependentPerName() {
        // A, B, A, C, B - two independent duplicate groups (A and B),
        // interleaved with a unique name (C) so the suffix math can't
        // accidentally pass by only ever looking at contiguous runs.
        let panes = [
            makeSession(displayName: "A"),
            makeSession(displayName: "B"),
            makeSession(displayName: "A"),
            makeSession(displayName: "C"),
            makeSession(displayName: "B"),
        ]

        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 0, in: panes) == " #1")
        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 1, in: panes) == " #1")
        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 2, in: panes) == " #2")
        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 3, in: panes) == "")
        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 4, in: panes) == " #2")
    }

    /// P2's actual rescoping change (matrix row 22): the array `WorkstreamRailView`
    /// passes in is already just ONE workstream's panes (`workstreamSection(_:)`
    /// slices `sessions` per workstream before calling this), so two panes
    /// sharing a name in DIFFERENT workstreams must never see each other's
    /// suffix. Fails if this were reverted to a GLOBAL computation over every
    /// live pane instead of the per-workstream slice the caller passes - both
    /// "A" panes below would then read " #1"/" #2" instead of each reading
    /// "" (unique within its own workstream).
    @Test func sameNameInDifferentWorkstreamsNeverSharesASuffixWhenCalledPerWorkstream() {
        let workstreamOnePanes = [makeSession(displayName: "A")]
        let workstreamTwoPanes = [makeSession(displayName: "A")]

        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 0, in: workstreamOnePanes) == "")
        #expect(WorkstreamRailView.paneDisambiguationSuffix(for: 0, in: workstreamTwoPanes) == "")
    }

    // MARK: - resumedSummaryText (F5, P2 review, plan §D3)

    /// The core case the finding names: "the workstream header shows `3 of
    /// 4 resumed` after a Resume Workstream that hit one dead id."
    @Test func resumedSummaryShowsNOfMWhenSomeButNotAllPanesAreRunning() {
        #expect(WorkstreamHeaderRowView.resumedSummaryText(runningCount: 3, totalCount: 4) == "3 of 4 resumed")
    }

    /// Nothing has been resumed yet (every pane still `.dormant`) - showing
    /// "0 of 4 resumed" before the user has even tried would be noise, not
    /// signal, so this must render nothing (the caller falls back to the
    /// ordinary "(N)" pane count).
    @Test func resumedSummaryIsNilWhenNothingHasBeenResumedYet() {
        #expect(WorkstreamHeaderRowView.resumedSummaryText(runningCount: 0, totalCount: 4) == nil)
    }

    /// Every pane resumed successfully - the ordinary pane count already
    /// says everything this summary would, so it must not also render.
    @Test func resumedSummaryIsNilWhenEveryPaneIsRunning() {
        #expect(WorkstreamHeaderRowView.resumedSummaryText(runningCount: 4, totalCount: 4) == nil)
    }

    /// A workstream with zero panes must never divide-by-zero its way into
    /// a summary.
    @Test func resumedSummaryIsNilForAnEmptyWorkstream() {
        #expect(WorkstreamHeaderRowView.resumedSummaryText(runningCount: 0, totalCount: 0) == nil)
    }

    // MARK: - isMissing (matrix row 7)

    /// Positive proof: an existing directory is never flagged missing.
    @Test func isMissingIsFalseForAnExistingDirectory() {
        let session = makeSession(displayName: "Real", folderPath: TestScratch.root.path)
        #expect(!WorkstreamRailView.isMissing(session))
    }

    /// Fails if `isMissing(_:)` stopped checking the real filesystem at all
    /// (e.g. reverted to always returning `false`).
    @Test func isMissingIsTrueForANonExistentFolder() {
        let missingPath = TestScratch.root
            .appendingPathComponent("flightdeck-missing-\(UUID().uuidString)").path
        let session = makeSession(displayName: "Ghost", folderPath: missingPath)
        #expect(WorkstreamRailView.isMissing(session))
    }

    /// THE P1 bug this fix targets (matrix row 7): a pane whose `projectID`
    /// is `nil` (its project record was removed via `ON DELETE SET NULL`,
    /// or it was never registered at all) must still be flagged missing when
    /// its folder is gone. The OLD `PaneRailView.isMissing` computed this via
    /// `registry.availability(for: session.projectID)`, which returns
    /// `.available` for a `nil` id by convention - exactly the pane that
    /// most needed a missing badge never got one. `WorkstreamRailView.isMissing`
    /// takes no registry at all, so this test also structurally proves the
    /// fix: there is no `projectID`-keyed lookup left to fall through.
    @Test func isMissingIsTrueForANilProjectIDPaneWhoseFolderIsGone() {
        let missingPath = TestScratch.root
            .appendingPathComponent("flightdeck-missing-nil-project-\(UUID().uuidString)").path
        let session = makeSession(displayName: "Orphaned", projectID: nil, folderPath: missingPath)
        #expect(session.projectID == nil) // setup: this really is the nil-projectID case
        #expect(WorkstreamRailView.isMissing(session))
    }

    /// A file (not a directory) at the path must also count as missing -
    /// `isMissing` checks `isDirectory.boolValue` too, not just existence.
    @Test func isMissingIsTrueWhenThePathIsAFileNotADirectory() throws {
        let filePath = TestScratch.root
            .appendingPathComponent("flightdeck-file-\(UUID().uuidString)").path
        FileManager.default.createFile(atPath: filePath, contents: Data("not a directory".utf8))
        defer { try? FileManager.default.removeItem(atPath: filePath) }

        let session = makeSession(displayName: "FileNotDir", folderPath: filePath)
        #expect(WorkstreamRailView.isMissing(session))
    }
}
