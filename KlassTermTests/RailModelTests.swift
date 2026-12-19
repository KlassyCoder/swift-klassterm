import Foundation
import Testing
@testable import KlassTerm

/// Pane Actions slice 6 (native sidebar), plan section 2.6. The sidebar view
/// renders `PaneWorkspace.railModel(inWindow:)` and holds no rules of its
/// own, so every rule the old rail enforced is pinned here, on the model.
/// Written by the coordinator: the test-writer agent was stopped by the
/// account's weekly usage limit.
@MainActor
@Suite("Rail model (Pane Actions slice 6)")
struct RailModelTests {
    private typealias F = PerWindowWorkspaceFixture

    private func rows(_ model: RailModel) -> [RailRowModel] {
        model.sections.flatMap { $0.rows }
    }

    private func makeWorkspace(projects: [ProjectRecord], workstreamStore: FakeWorkstreamStore) throws -> PaneWorkspace {
        let projectStore = StubProjectRegistryStore(
            snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
                projects: projects
            )
        )
        return try makeWorkspace(projectStore: projectStore, workstreamStore: workstreamStore)
    }

    private func makeWorkspace(
        projectStore: StubProjectRegistryStore,
        workstreamStore: FakeWorkstreamStore
    ) throws -> PaneWorkspace {
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        return workspace
    }

    /// **Row R1.** A row is selected only when it is the pane the window
    /// presents; selecting a pane in one window marks nothing in another.
    ///
    /// Production edit that makes this fail: mark `isSelected` from the
    /// app-global selection, or from the window's key-window state.
    @Test func railModelMarksOnlyTheWindowsPresentedPaneSelected() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let b = try F.createWorkstream(workspace, "B")
        let w1 = F.openWindow(workspace, hosting: [a], key: true)
        let w2 = F.openWindow(workspace, hosting: [b])
        let a1 = try F.openRunningPane(workspace, "a1", in: a)
        let a2 = try F.openRunningPane(workspace, "a2", in: a)
        let b1 = try F.openRunningPane(workspace, "b1", in: b)
        workspace.selectPane(id: a2.id)
        try #require(workspace.presentedPane(inWindow: w1)?.id == a2.id, "premise: window 1 presents a2")
        try #require(workspace.presentedPane(inWindow: w2)?.id != a2.id, "premise: window 2 does not present a2")

        let rows1 = rows(workspace.railModel(inWindow: w1))
        let ids1 = rows1.map { $0.id }
        let selected1 = rows1.filter { $0.isSelected }.map { $0.id }
        #expect(ids1 == [a1.id, a2.id])
        #expect(selected1 == [a2.id])

        let rows2 = rows(workspace.railModel(inWindow: w2))
        let ids2 = rows2.map { $0.id }
        let selected2 = rows2.filter { $0.isSelected }.map { $0.id }
        let presented2 = workspace.presentedPane(inWindow: w2)?.id
        #expect(ids2 == [b1.id])
        #expect(!selected2.contains(a2.id))
        #expect(selected2 == (presented2.map { [$0] } ?? []), "window 2 marks only its own presented pane")

        // The discriminating shape (a surviving mutation found the fixture
        // above too weak): select a pane in window 2 as well, so the
        // app-global selection is b1 while window 1 still presents a2.
        // Marking rows from the global selection would now mark nothing in
        // window 1.
        workspace.selectPane(id: b1.id)
        try #require(workspace.selectedPaneID == b1.id, "premise: the global selection moved to b1")
        try #require(workspace.presentedPane(inWindow: w1)?.id == a2.id, "premise: window 1 still presents a2")
        let after1 = rows(workspace.railModel(inWindow: w1)).filter { $0.isSelected }.map { $0.id }
        #expect(after1 == [a2.id], "window 1's highlight followed the app-global selection")
    }

    /// **Rows R2 and R7.** Ordinals are this window's Cmd-1...Cmd-9 space,
    /// numbered across sections (never restarting per section); a collapsed
    /// section keeps its rows but they hold ordinal 0, and its expansion
    /// flag mirrors the persisted collapse.
    ///
    /// Production edit that makes this fail: number rows per section; or
    /// number collapsed rows; or derive `isExpanded` from anything but
    /// `isCollapsed`.
    @Test func railModelOrdinalsEqualVisiblePanesInWindow() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let c = try F.createWorkstream(workspace, "C")
        let window = F.openWindow(workspace, hosting: [a, c], key: true)
        let a1 = try F.openRunningPane(workspace, "a1", in: a)
        let a2 = try F.openRunningPane(workspace, "a2", in: a)
        let c1 = try F.openRunningPane(workspace, "c1", in: c)

        let before = workspace.railModel(inWindow: window)
        let sectionIDs = before.sections.map { $0.id }
        let ordinals = rows(before).map { $0.ordinal }
        let expanded = before.sections.map { $0.isExpanded }
        #expect(sectionIDs == [a, c])
        #expect(rows(before).map { $0.id } == [a1.id, a2.id, c1.id])
        #expect(ordinals == [1, 2, 3])
        #expect(expanded == [true, true])

        workspace.toggleCollapse(id: a)
        let after = workspace.railModel(inWindow: window)
        let afterOrdinals = rows(after).map { $0.ordinal }
        let afterExpanded = after.sections.map { $0.isExpanded }
        #expect(rows(after).map { $0.id } == [a1.id, a2.id, c1.id], "a collapsed section keeps its rows")
        #expect(afterOrdinals == [0, 0, 1])
        #expect(afterExpanded == [false, true])
    }

    /// **Rows R3 and R4.** Every badge the old row showed is carried in the
    /// model, with the same literals, and the section counts agree.
    ///
    /// Production edit that makes this fail: drop any badge field, gate the
    /// attention badge on selection, or count needs-you panes wrong.
    @Test func railModelCarriesEveryBadge() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let quiet = try F.openRunningPane(workspace, "quiet", in: a)
        let blocked = try F.openRunningPane(workspace, "blocked", in: a)
        try F.raise(blocked, promptID: "p1")
        blocked.observedBranch = "feature/rail"

        let model = workspace.railModel(inWindow: window)
        let section = try #require(model.sections.first)
        #expect(section.paneCount == 2)
        #expect(section.needsYouCount == 1)
        #expect(section.hasDormantPane == false)
        #expect(section.title == "A")

        let byID = Dictionary(uniqueKeysWithValues: section.rows.map { ($0.id, $0) })
        let quietRow = try #require(byID[quiet.id])
        let blockedRow = try #require(byID[blocked.id])
        #expect(quietRow.stateBadge == "Running")
        #expect(quietRow.attentionBadge == nil)
        #expect(quietRow.branch == nil)
        #expect(quietRow.kindSymbol == "asterisk")
        #expect(quietRow.isMissing == false)
        #expect(blockedRow.stateBadge == "Running")
        #expect(blockedRow.attentionBadge == "Needs you")
        #expect(blockedRow.branch == "feature/rail")
    }

    /// S1. Using one status for every terminal row or deriving the tint
    /// from attention instead of the terminal state fails.
    @Test func railProjectsRunningAndRestoredDormantTerminalStatus() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Terminal status")
        let saved = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: F.makeTempDirectory(),
            displayName: "Saved terminal",
            cli: .claude,
            ordinal: 0
        )
        try store.insertPane(saved)
        let workspace = try F.makeWorkspace(workstreamStore: store)
        workspace.loadPersistedState()
        let window = F.openWindow(workspace, hosting: [workstream.id], key: true)
        let running = try F.openRunningPane(workspace, "Running terminal", in: workstream.id)
        try F.raise(running, promptID: "terminal-status")
        let restored = try #require(workspace.panes.first { $0.id == saved.id })
        try #require(restored.state == .dormant, "premise: the saved terminal was restored dormant")
        try #require(running.state == .running, "premise: raised attention leaves the child running")

        let projectedRows = rows(workspace.railModel(inWindow: window))
        let runningRow = try #require(projectedRows.first { $0.id == running.id })
        let dormantRow = try #require(projectedRows.first { $0.id == saved.id })
        #expect(runningRow.status.text == "Running")
        #expect(runningRow.status.tint == .green)
        #expect(runningRow.attentionBadge == "Needs you")
        #expect(dormantRow.status.text == "Not resumed")
        #expect(dormantRow.status.tint == .gray)
        #expect(dormantRow.attentionBadge == nil)
    }

    /// **The working indicator and the interrupt keystroke (2026-09-24,
    /// badge half rewritten 2026-09-25).** A mid-turn pane's row carries
    /// `isWorking` and, since Background Agent Attention decision 3, the
    /// "Working" text badge beside the purple spinner in the badge slot
    /// (the leading slot keeps the kind glyph). A lone Ctrl-C, or a lone
    /// Esc, typed into it ends the turn at once (Claude Code fires no hook
    /// on an interrupt - measured); an arrow key, which also starts with
    /// Esc but arrives as a three-byte sequence, does not.
    ///
    /// Production edit that makes this fail: drop the "Working" text from
    /// the working indicator (the 2026-09-24 behaviour); drop
    /// `noteInterruptKeystroke` from `sendFromKeyboard`; match "starts with
    /// 0x1b" instead of "is exactly 0x1b".
    @Test func aWorkingRowSpinsAndALoneInterruptKeyEndsTheTurn() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "busy", in: a)
        try #require(pane.cli == .claude, "premise: a Claude pane")

        func row() throws -> RailRowModel {
            try #require(rows(workspace.railModel(inWindow: window)).first { $0.id == pane.id })
        }
        func startTurn(_ id: String) {
            pane.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: id))
        }

        startTurn("p1")
        let working = try row()
        #expect(working.isWorking, "a mid-turn row is not marked working")
        #expect(working.attentionBadge == "Working", "a working row does not carry the Working text in its badge slot")

        pane.sendFromKeyboard([0x1b, 0x5b, 0x41][...])
        #expect(try row().isWorking, "an arrow key (ESC [ A) ended the turn")

        pane.sendFromKeyboard([0x03][...])
        #expect(try row().isWorking == false, "Ctrl-C did not end the turn")

        startTurn("p2")
        try #require(try row().isWorking, "premise: a second turn started")
        pane.sendFromKeyboard([0x1b][...])
        #expect(try row().isWorking == false, "Esc did not end the turn")
    }

    /// **Row R4, the missing folder.** A pane whose folder has gone is
    /// flagged, from its own path.
    ///
    /// Production edit that makes this fail: compute `isMissing` from the
    /// project registry instead of the pane's folder.
    @Test func railModelFlagsAPaneWhoseFolderIsGone() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "gone", in: a)
        let before = try #require(rows(workspace.railModel(inWindow: window)).first)
        #expect(before.isMissing == false)
        try FileManager.default.removeItem(atPath: pane.identity.folderPath)
        let after = try #require(rows(workspace.railModel(inWindow: window)).first)
        #expect(after.isMissing == true)
    }

    /// **Row R6 (user answer Q10).** The session title first with the
    /// display name beneath; with no title, the display name alone.
    ///
    /// Production edit that makes this fail: show the display name first, or
    /// drop the suffix, or show a subtitle when there is no session title.
    @Test func railModelUsesTitleThenDisplayName() {
        let titled = RailRowModel.title(sessionTitle: "Fix the rail", displayName: "swift-klassterm", suffix: " #2")
        let titledSubtitle = RailRowModel.subtitle(sessionTitle: "Fix the rail", displayName: "swift-klassterm", suffix: " #2")
        #expect(titled == "Fix the rail #2")
        #expect(titledSubtitle == "swift-klassterm #2")

        let untitled = RailRowModel.title(sessionTitle: nil, displayName: "swift-klassterm", suffix: "")
        let untitledSubtitle = RailRowModel.subtitle(sessionTitle: nil, displayName: "swift-klassterm", suffix: "")
        #expect(untitled == "swift-klassterm")
        #expect(untitledSubtitle == nil)
    }

    /// **User answer Q18.** The grey label is "⌘1" through "⌘9" for the
    /// window's first nine visible panes, and nothing for a pane with no
    /// ordinal (0, a collapsed workstream) or past nine (no key equivalent
    /// reaches it). Found untested by a surviving mutation.
    ///
    /// Production edit that makes this fail: label every positive ordinal.
    @Test func theShortcutLabelCoversOnlyCommandOneToNine() {
        #expect(PaneRowView.shortcutLabel(forOrdinal: 1) == "⌘1")
        #expect(PaneRowView.shortcutLabel(forOrdinal: 9) == "⌘9")
        #expect(PaneRowView.shortcutLabel(forOrdinal: 10) == nil)
        #expect(PaneRowView.shortcutLabel(forOrdinal: 0) == nil)
    }

    /// **Row R9.** No view under `UI/` uses `List(selection:)`: a focusable,
    /// selection-driven list captures the arrow keys the terminal needs and
    /// has a documented double-highlight seeding bug (documented in the
    /// project's macOS UI notes). The self-tests prove the matcher sees the
    /// forbidden shape and that the exemption below is by exact file name.
    ///
    /// `ProjectChooserSheet.swift` is exempt by name: it is a window-modal
    /// sheet, so no terminal in its window can hold first responder while it
    /// is up (inference from sheet modality), and it seeds selection in
    /// `onAppear`, never in `init` (the seeding cause in those notes). Any
    /// other file using the shape fails. The sheet must actually use the
    /// shape, so an exemption that has gone stale is red too.
    ///
    /// Production edit that makes this fail: give the sidebar `List` a
    /// `selection:` binding, or drop `List(selection:)` from the New Pane
    /// sheet while leaving its exemption in place.
    @Test func noListSelectionInUIScan() throws {
        #expect(Self.usesListSelection("List(selection: $picked) { Text(\"x\") }"))
        #expect(Self.usesListSelection("List(items, selection: $picked) { _ in }"))
        #expect(!Self.usesListSelection("List { Section(isExpanded: $open) { } }"))

        let sample = "List(selection: $picked) { Text(\"x\") }"
        let exemptionSelfTest = Self.listSelectionOffenders([
            (name: "ProjectChooserSheet.swift", source: sample),
            (name: "NewPaneHelpers.swift", source: sample),
            (name: "XProjectChooserSheet.swift", source: sample),
            (name: "ProjectChooserSheet.swift.orig", source: sample),
            (name: "Clean.swift", source: "List { }"),
        ])
        #expect(exemptionSelfTest == ["NewPaneHelpers.swift", "ProjectChooserSheet.swift.orig", "XProjectChooserSheet.swift"])

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("KlassTerm/UI", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".swift") }
        try #require(names.count > 5, "premise: the UI folder was found and scanned")
        var files: [(name: String, source: String)] = []
        for name in names {
            let raw = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            files.append((name: name, source: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        #expect(Self.listSelectionOffenders(files) == [])

        let sheet = try #require(files.first { $0.name == "ProjectChooserSheet.swift" }, "premise: the New Pane sheet was scanned")
        try #require(sheet.source.contains("struct ProjectChooserSheet"), "premise: the New Pane sheet source was read")
        #expect(Self.usesListSelection(sheet.source), "the exemption is stale: the New Pane sheet no longer uses List(selection:)")
    }

    private static func usesListSelection(_ source: String) -> Bool {
        source.range(of: #"\bList\s*\([^)]*selection\s*:"#, options: .regularExpression) != nil
    }

    /// Files allowed to use `List(selection:)`, by exact file name.
    private static let listSelectionExemptFiles: Set<String> = ["ProjectChooserSheet.swift"]

    /// Names of the given (file name, comment-stripped source) pairs that use
    /// `List(selection:)` and are not exempt, sorted.
    private static func listSelectionOffenders(_ files: [(name: String, source: String)]) -> [String] {
        files
            .filter { !listSelectionExemptFiles.contains($0.name) && usesListSelection($0.source) }
            .map { $0.name }
            .sorted()
    }

    /// **R2/R6, rail projection characterization.** Projects with equal
    /// display names retain registry order and include their own paths.
    /// The hosted section carries its current default UUID.
    ///
    /// Production edit that makes this fail: leave the rail stub's empty
    /// choices/nil default, change tie order, or omit the path.
    @Test func railModelCarriesOrderedProjectChoicesAndTheSectionDefault() throws {
        let first = ProjectRecord(folderPath: "/tmp/project-choice-a", displayName: "App")
        let second = ProjectRecord(folderPath: "/tmp/project-choice-b", displayName: "App")
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(projects: [second, first], workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "W")
        try store.setDefaultProject(workstreamID: workstream, projectID: first.id)
        workspace.workstreams.load()
        let window = F.openWindow(workspace, hosting: [workstream])

        let model = workspace.railModel(inWindow: window)

        #expect(model.projectChoices == [
            WorkstreamProjectChoice(id: second.id, title: "App - /tmp/project-choice-b"),
            WorkstreamProjectChoice(id: first.id, title: "App - /tmp/project-choice-a"),
        ])
        let section = try #require(model.sections.first, "the hosted workstream produced no section")
        #expect(section.defaultProjectID == first.id)
    }

    /// P1. Keeping registry order, comparing lexically or case-sensitively,
    /// or sorting by folder path yields a different order. The default
    /// remains the same UUID even after it changes menu position.
    @Test func railSortsProjectChoicesByDisplayNameIgnoringCaseAndComparingNumbers() throws {
        let ten = ProjectRecord(folderPath: "/tmp/project-path-b", displayName: "Project 10")
        let two = ProjectRecord(folderPath: "/tmp/project-path-d", displayName: "project 2")
        let zeta = ProjectRecord(folderPath: "/tmp/project-path-a", displayName: "Zeta")
        let alpha = ProjectRecord(folderPath: "/tmp/project-path-e", displayName: "alpha")
        let upperTwo = ProjectRecord(folderPath: "/tmp/project-path-c", displayName: "PROJECT 2")
        let projectStore = StubProjectRegistryStore(
            snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
                projects: [ten, two, zeta, alpha, upperTwo]
            )
        )
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(projectStore: projectStore, workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "Project menu")
        try store.setDefaultProject(workstreamID: workstream, projectID: ten.id)
        workspace.workstreams.load()
        let window = F.openWindow(workspace, hosting: [workstream])
        try #require(workspace.registry.projects.map(\.id) == [ten.id, two.id, zeta.id, alpha.id, upperTwo.id],
                     "premise: registry order differs from name and path order")
        try #require(workspace.workstreams.defaultProjectID(for: workstream) == ten.id)

        let model = workspace.railModel(inWindow: window)
        #expect(model.projectChoices.map(\.id) == [alpha.id, two.id, upperTwo.id, ten.id, zeta.id])
        #expect(model.projectChoices.map(\.title) == [
            "alpha - /tmp/project-path-e",
            "project 2 - /tmp/project-path-d",
            "PROJECT 2 - /tmp/project-path-c",
            "Project 10 - /tmp/project-path-b",
            "Zeta - /tmp/project-path-a",
        ])
        let section = try #require(model.sections.first { $0.id == workstream })
        #expect(section.defaultProjectID == ten.id)

        // Both tie orders distinguish case folding from a consistent
        // upper-first or lower-first collation.
        try projectStore.save(ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: [ten, upperTwo, zeta, alpha, two]
        ))
        workspace.registry.load()
        try #require(workspace.registry.projects.map(\.id) == [ten.id, upperTwo.id, zeta.id, alpha.id, two.id],
                     "premise: the registry now returns the opposite case tie order")
        #expect(workspace.railModel(inWindow: window).projectChoices.map(\.id) == [
            alpha.id, upperTwo.id, two.id, ten.id, zeta.id,
        ])
    }

    /// P2. Caching by project count or UUIDs leaves a stale order after
    /// the rename and a stale title after the folder edit. Keeping a cached
    /// default after deletion leaves a check for a missing entry.
    @Test func railRebuildsProjectChoicesAfterProjectEditsDeletionAndRestore() throws {
        let edited = ProjectRecord(folderPath: "/tmp/project-menu-original", displayName: "Alpha")
        let stable = ProjectRecord(folderPath: "/tmp/project-menu-stable", displayName: "Middle")
        let stableChoice = WorkstreamProjectChoice(id: stable.id, title: "Middle - /tmp/project-menu-stable")
        let projectStore = StubProjectRegistryStore(
            snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
                projects: [edited, stable]
            )
        )
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(projectStore: projectStore, workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "Project menu")
        try store.setDefaultProject(workstreamID: workstream, projectID: edited.id)
        workspace.workstreams.load()
        let window = F.openWindow(workspace, hosting: [workstream])

        let before = workspace.railModel(inWindow: window)
        #expect(before.projectChoices == [
            WorkstreamProjectChoice(id: edited.id, title: "Alpha - /tmp/project-menu-original"),
            stableChoice,
        ])
        let initialSection = try #require(before.sections.first { $0.id == workstream })
        #expect(initialSection.defaultProjectID == edited.id)

        let rename = workspace.renameProject(id: edited.id, to: "Zulu")
        try #require(rename == .applied, "premise: the rename applied")
        try #require(workspace.registry.projects.map(\.id) == [edited.id, stable.id],
                     "premise: the rename kept the same IDs and registry order")
        let renamed = workspace.railModel(inWindow: window)
        #expect(renamed.projectChoices == [
            stableChoice,
            WorkstreamProjectChoice(id: edited.id, title: "Zulu - /tmp/project-menu-original"),
        ])
        let renamedSection = try #require(renamed.sections.first { $0.id == workstream })
        #expect(renamedSection.defaultProjectID == edited.id)

        let movedPath = URL(fileURLWithPath: F.makeTempDirectory()).standardizedFileURL.path
        let move = workspace.changeProjectFolder(id: edited.id, to: movedPath)
        try #require(move == .applied, "premise: the folder change applied")
        try #require(workspace.registry.record(id: edited.id)?.folderPath == movedPath,
                     "premise: the registry now holds the new path")
        let moved = workspace.railModel(inWindow: window)
        #expect(moved.projectChoices.map(\.id) == [stable.id, edited.id])
        #expect(moved.projectChoices.first { $0.id == edited.id }?.title == "Zulu - \(movedPath)")

        let deletion = workspace.deleteProject(id: edited.id)
        try #require(deletion == .applied, "premise: deletion applied")
        try #require(workspace.registry.record(id: edited.id) == nil)
        let deleted = workspace.railModel(inWindow: window)
        #expect(deleted.projectChoices == [stableChoice])
        let deletedSection = try #require(deleted.sections.first { $0.id == workstream })
        #expect(deletedSection.defaultProjectID == nil)

        var restored = edited
        restored.displayName = "Beta"
        restored.folderPath = "/tmp/project-menu-restored"
        try projectStore.save(ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: [stable, restored]
        ))
        workspace.registry.load()
        try #require(workspace.registry.projects == [stable, restored], "premise: the restored catalog loaded")
        #expect(workspace.railModel(inWindow: window).projectChoices == [
            WorkstreamProjectChoice(id: edited.id, title: "Beta - /tmp/project-menu-restored"),
            stableChoice,
        ])
    }

    /// **R6.** Because choices resolve the registered project at model
    /// construction time, a project rename changes its displayed choice
    /// while the section keeps the same UUID.
    ///
    /// Production edit that makes this fail: cache a copied project name
    /// beside the default or key the assignment by display name.
    @Test func aProjectRenameChangesTheChoiceLabelWithoutChangingTheDefaultID() throws {
        let project = ProjectRecord(folderPath: "/tmp/project-rename-default", displayName: "Before")
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(projects: [project], workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "W")
        try store.setDefaultProject(workstreamID: workstream, projectID: project.id)
        workspace.workstreams.load()
        let window = F.openWindow(workspace, hosting: [workstream])
        let outcome = workspace.renameProject(id: project.id, to: "After")
        try #require(outcome == .applied, "premise: the project rename did not apply")

        let model = workspace.railModel(inWindow: window)

        #expect(model.projectChoices == [WorkstreamProjectChoice(id: project.id, title: "After - /tmp/project-rename-default")])
        #expect(model.sections.first?.defaultProjectID == project.id)
    }

    /// **R41, SP5.** A failed project load cannot publish a stored UUID as
    /// a resolved rail default or expose quick actions. The durable UUID is
    /// left untouched, and a fresh workspace whose project load succeeds
    /// resolves the same assignment again.
    ///
    /// Production edit that makes this fail: copy
    /// `workstreams.defaultProjectID(for:)` into every section without
    /// resolving it against the current project snapshot.
    @Test func failedProjectLoadSuppressesAnUnresolvedDefaultWithoutClearingIt() throws {
        let project = ProjectRecord(folderPath: "/tmp/project-load-failure", displayName: "Stored")
        let projectStore = StubProjectRegistryStore(
            snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
                projects: [project]
            )
        )
        projectStore.loadError = StubStoreError("fixture project load failed")
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "W")
        try workstreamStore.setDefaultProject(workstreamID: workstream.id, projectID: project.id)
        let workspace = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        workspace.loadPersistedState()
        let window = F.openWindow(workspace, hosting: [workstream.id])

        try #require(workspace.registry.projects.isEmpty, "premise: the failed project load exposed stored projects")
        try #require(workspace.registry.loadFailure != nil, "premise: the project failure banner is absent")
        try #require(workspace.registry.isReadOnly, "premise: the failed project registry did not fail closed")
        try #require(workspace.workstreams.defaultProjectID(for: workstream.id) == project.id, "premise: the independent workstream load lost its stored default")
        try #require(workspace.windows.window(hosting: workstream.id) == window, "premise: the measured window does not host the workstream")

        let failedModel = workspace.railModel(inWindow: window)
        #expect(failedModel.projectChoices.isEmpty)
        let failedSection = try #require(failedModel.sections.first { $0.id == workstream.id }, "the hosted workstream produced no section")
        #expect(failedSection.defaultProjectID == nil)
        let failedActions = WorkstreamMenuAction.groups(
            hasDormantPane: false,
            hasDefaultProject: failedSection.defaultProjectID != nil
        ).flatMap { $0 }
        #expect(failedActions.contains(.defaultProject), "the recovery surface lost Set Default Project")
        for quickAction in [WorkstreamMenuAction.newClaudePane, .newCodexPane, .newTerminalPane] {
            #expect(!failedActions.contains(quickAction), "an unresolved default exposed \(quickAction)")
        }
        #expect(workstreamStore.defaultProjectIDs == [workstream.id: project.id], "transient project failure cleared the durable default")

        projectStore.loadError = nil
        let relaunched = try PaneWorkspace(
            registryStore: projectStore,
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        relaunched.loadPersistedState()
        let relaunchedWindow = F.openWindow(relaunched, hosting: [workstream.id])
        try #require(relaunched.registry.record(id: project.id) != nil, "permit premise: the fresh project load did not succeed")
        let recoveredModel = relaunched.railModel(inWindow: relaunchedWindow)
        let recoveredSection = try #require(recoveredModel.sections.first { $0.id == workstream.id })
        #expect(recoveredModel.projectChoices == [WorkstreamProjectChoice(id: project.id, title: "Stored - /tmp/project-load-failure")])
        #expect(recoveredSection.defaultProjectID == project.id)
        let recoveredActions = WorkstreamMenuAction.groups(
            hasDormantPane: false,
            hasDefaultProject: recoveredSection.defaultProjectID != nil
        ).flatMap { $0 }
        for quickAction in [WorkstreamMenuAction.newClaudePane, .newCodexPane, .newTerminalPane] {
            #expect(recoveredActions.contains(quickAction), "resolved default did not restore \(quickAction)")
        }
    }
}
