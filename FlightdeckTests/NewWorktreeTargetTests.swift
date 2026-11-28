import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice B: a workstream header's
/// "New Worktree Pane…" targets that workstream in that window (rows B1-B4,
/// safety property SP-8), the sheet pre-selects a source project from the
/// workstream (rows B6/B7), and a removed source project never leaves
/// Create enabled and doing nothing (defect D4, rows B10/B11).
///
/// **What these tests can and cannot see.** The model half is observed on
/// `PaneWorkspace` (`presentation(inWindow:)`,
/// `defaultWorktreeSourceProjectID(forWorkstream:)`) and on the sheet's
/// static `clampedProjectSelection(_:in:)`. That the header, the rail and
/// the sheet actually CALL these is only observable as source text
/// (`FlightdeckTests` cannot evaluate a SwiftUI `body`), so three tests
/// below carry a comment-stripped scan of the one file whose wiring they
/// pin. A green scan says the call shape is present, not that it runs;
/// manual row MP-B2 is the rest.
///
/// Fixtures: `PerWindowWorkspaceFixture`. Windows whose adoption decision
/// is part of the premise go through `adoptWindow(presented:)`.
@MainActor
@Suite("New worktree sheet target and source project (slice B, SP-8, rows B1-B11)")
struct NewWorktreeTargetTests {
    private typealias F = PerWindowWorkspaceFixture

    // MARK: - Helpers

    private func addProject(_ workspace: PaneWorkspace, _ name: String) throws -> ProjectRecord {
        try workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: name).get()
    }

    /// A pane that need not be running: the source-project rule reads
    /// `projectID` and ordering, never process state.
    private func openPane(_ workspace: PaneWorkspace, _ name: String, project: UUID?, in workstream: WorkstreamID) -> PaneSession {
        workspace.openPane(projectID: project, folderPath: F.makeTempDirectory(), displayName: name, workstreamID: workstream, select: false)
    }

    /// Comment-stripped source of `Flightdeck/<relativePath>`, with a
    /// premise that the file was found and is not empty (a scan of an
    /// empty string would pass every `!contains`).
    nonisolated static func strippedSource(_ relativePath: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(relativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    /// The body of the first `{ ... }` closure after `label`, brace-matched.
    /// `nil` when the label or a balanced closure is absent.
    nonisolated static func closureBody(after label: String, in source: String) -> String? {
        guard let labelRange = source.range(of: label) else { return nil }
        guard let open = source[labelRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[source.index(after: open)..<index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    nonisolated static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    // MARK: - Rows B1-B4 / SP-8: the per-window target

    /// **Row B1.** A header's "New Worktree Pane…" in window A, for
    /// workstream W, sets A's target to W and presents A's sheet, while
    /// window B is the FRONT window (so a front-window path would land in B,
    /// not A). The model half drives the exact two calls `ConsoleRootView`
    /// wires the rail's closure to; the scan half pins that wiring: the
    /// closure passed as `onNewWorktreePaneInWorkstream:` calls both with
    /// the view's own `windowID`, and never a front-window verb.
    ///
    /// Production edit that makes this fail: make
    /// `WindowRegistry.setNewWorktreeSheetTarget(inWindow:to:)` write
    /// nothing (A's target reads `nil`); or wire the closure to
    /// `presentNewWorktreeSheetInFrontWindow()` (the scan's third
    /// expectation).
    @Test func headerItemTargetsItsOwnWindowAndWorkstream() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        _ = try F.createWorkstream(workspace, "Other")
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace, key: true)
        try #require(workspace.windows.window(hosting: w) == a, "premise: A adopted W as its first-by-ordinal pick")
        try #require(workspace.commandTargetWindowID == b, "premise: B is the front window, so a front-window path would act in B")

        workspace.setNewWorktreeSheetTarget(inWindow: a, to: w)
        workspace.setNewWorktreeSheetPresented(inWindow: a, to: true)

        #expect(workspace.presentation(inWindow: a).newWorktreeSheetTargetWorkstreamID == w, "A's sheet does not target the header's workstream")
        #expect(workspace.presentation(inWindow: a).isNewWorktreeSheetPresented, "A's sheet is not presented")
        #expect(workspace.presentation(inWindow: b) == WindowPresentation(), "the front window B was touched by A's header")

        let root = try Self.strippedSource("UI/ConsoleRootView.swift")
        try #require(Self.occurrences(of: "onNewWorktreePaneInWorkstream:", in: root) == 1, "scan premise: ConsoleRootView passes onNewWorktreePaneInWorkstream: exactly once")
        let closure = try #require(Self.closureBody(after: "onNewWorktreePaneInWorkstream:", in: root), "scan premise: no closure follows onNewWorktreePaneInWorkstream:")
        #expect(closure.contains("setNewWorktreeSheetTarget(inWindow: windowID, to: workstreamID)"), "the rail's closure does not set THIS window's target")
        #expect(closure.contains("setNewWorktreeSheetPresented(inWindow: windowID, to: true)"), "the rail's closure does not present THIS window's sheet")
        #expect(!closure.contains("InFrontWindow") && !closure.contains("commandTargetWindowID"), "the rail's closure resolves the front window instead of its own")
    }

    /// **Row B2 / SP-8.** A target the rail left behind (sheet dismissed,
    /// target still set) must not survive into the Panes-menu path: that
    /// path clears the target to `nil` before presenting, mirroring
    /// `presentProjectChooserInFrontWindow(target: nil)`.
    ///
    /// Production edit that makes this fail: remove the line in
    /// `presentNewWorktreeSheetInFrontWindow()` that clears the target
    /// (mutation M-B1); the target still reads W.
    @Test func theMenuPathClearsAStaleTarget() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace, key: true)
        try #require(workspace.windows.window(hosting: w) == a, "premise: A hosts W")

        workspace.setNewWorktreeSheetTarget(inWindow: a, to: w)
        try #require(workspace.presentation(inWindow: a).newWorktreeSheetTargetWorkstreamID == w, "premise: the rail-set target landed in A")
        workspace.setNewWorktreeSheetPresented(inWindow: a, to: false)

        workspace.presentNewWorktreeSheetInFrontWindow()

        #expect(workspace.presentation(inWindow: a).isNewWorktreeSheetPresented, "the menu path did not present the sheet")
        #expect(workspace.presentation(inWindow: a).newWorktreeSheetTargetWorkstreamID == nil, "the menu path inherited the rail's stale target")
    }

    /// **Row B3.** A target set in A is invisible to B, and a later target
    /// in B does not disturb A's.
    ///
    /// Production edit that makes this fail: make the setter ignore its
    /// `inWindow` argument and write every entry (B reads W); or write
    /// nothing (A's positive control reads `nil`).
    @Test func aTargetInOneWindowIsInvisibleToAnother() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let other = try F.createWorkstream(workspace, "Other")
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        try #require(a != b, "premise: two distinct windows")
        try #require(workspace.windows.openWindowIDs == [a, b], "premise: both adopted and open")

        workspace.setNewWorktreeSheetTarget(inWindow: a, to: w)
        #expect(workspace.presentation(inWindow: a).newWorktreeSheetTargetWorkstreamID == w, "the positive control: set in A, A does not read it")
        #expect(workspace.presentation(inWindow: b).newWorktreeSheetTargetWorkstreamID == nil, "set in A, B reads it too")
        #expect(workspace.presentation(inWindow: b) == WindowPresentation(), "B's presentation changed")

        workspace.setNewWorktreeSheetTarget(inWindow: b, to: other)
        #expect(workspace.presentation(inWindow: b).newWorktreeSheetTargetWorkstreamID == other, "set in B, B does not read it")
        #expect(workspace.presentation(inWindow: a).newWorktreeSheetTargetWorkstreamID == w, "setting B's target overwrote A's")
    }

    /// **Row B4.** A target for a window that has closed, or never adopted,
    /// is not stored, so `presentationByWindow.count <= openWindowIDs.count`
    /// still holds. The permit, in the same body: an open window's target
    /// IS stored.
    ///
    /// Production edit that makes this fail: drop the `openWindowIDs`
    /// guard from `WindowRegistry.setNewWorktreeSheetTarget` (the closed
    /// and never-adopted ids gain map entries); or write nothing (the
    /// permit reads `nil`).
    @Test func aTargetForAClosedWindowIsNotStored() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace)
        let closed = F.adoptWindow(workspace)
        workspace.windows.noteWindowWillClose(closed)
        let neverAdopted = WindowID()
        try #require(workspace.windows.openWindowIDs == [a], "premise: only A is open")

        workspace.setNewWorktreeSheetTarget(inWindow: closed, to: w)
        workspace.setNewWorktreeSheetTarget(inWindow: neverAdopted, to: w)
        workspace.setNewWorktreeSheetTarget(inWindow: a, to: w)

        #expect(workspace.windows.presentationByWindow[closed] == nil, "a closed window's target was stored")
        #expect(workspace.windows.presentationByWindow[neverAdopted] == nil, "a never-adopted window's target was stored")
        #expect(workspace.windows.presentationByWindow.count <= workspace.windows.openWindowIDs.count, "the presentation map outgrew the open-window set")
        #expect(workspace.windows.presentationByWindow[a]?.newWorktreeSheetTargetWorkstreamID == w, "the permit: an open window's target was not stored")
    }

    /// **Rows B1/B6, the sheet's wiring.** `NewWorktreeSheet` seeds its
    /// workstream from the window's target (falling back to the presented
    /// workstream) and its project through
    /// `defaultWorktreeSourceProjectID(forWorkstream:)`. Source text only.
    ///
    /// Production edit that makes this fail: seed the workstream from
    /// `presentedWorkstream(inWindow:)` alone, never reading
    /// `newWorktreeSheetTargetWorkstreamID`.
    @Test func theSheetSeedsFromTheWindowsTarget() throws {
        let sheet = try Self.strippedSource("UI/NewWorktreeSheet.swift")
        try #require(sheet.contains("struct NewWorktreeSheet"), "scan premise: this is the sheet's source")
        #expect(sheet.contains(".newWorktreeSheetTargetWorkstreamID"), "the sheet never reads its window's worktree target")
        #expect(sheet.contains("defaultWorktreeSourceProjectID(forWorkstream:"), "the sheet does not seed its project from the workstream")
    }

    // MARK: - Rows B6/B7: the source project

    /// **Row B6, first rule.** The project of the workstream's remembered
    /// pane wins. Built so each other rule gives a different answer: the
    /// registry's first project is P0 (no pane uses it), the workstream's
    /// first pane uses P1, and the remembered pane (second by ordinal) uses
    /// P2.
    ///
    /// Production edit that makes this fail: skip the remembered-pane rule
    /// (P1 is returned) or return `registry.projects.first` (P0).
    @Test func theSourceProjectIsTheWorkstreamsRememberedPanesProject() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w], key: true)
        let p0 = try addProject(workspace, "P0")
        let p1 = try addProject(workspace, "P1")
        let p2 = try addProject(workspace, "P2")
        let first = openPane(workspace, "first", project: p1.id, in: w)
        let remembered = openPane(workspace, "remembered", project: p2.id, in: w)
        workspace.selectPane(id: remembered.id)
        let mappedIDs1 = workspace.registry.projects.map(\.id)
        try #require(mappedIDs1 == [p0.id, p1.id, p2.id], "premise: registry order is P0, P1, P2")
        let mappedIDs2 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs2 == [first.id, remembered.id], "premise: the remembered pane is second by ordinal")
        try #require(workspace.windows.selectedPane(inWorkstream: w) == remembered.id, "premise: W remembers the second pane")

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: w) == p2.id)
    }

    /// **Row B6, second rule.** With no remembered pane, the first pane of
    /// the workstream by ordinal whose project is registered. Its project
    /// (P2) is deliberately LAST in registry order, so a registry-order
    /// scan would give P1 and a registry-first fallback P0.
    ///
    /// Production edit that makes this fail: pick by registry order
    /// instead of pane ordinal (P1); fall straight to the registry's first
    /// project (P0).
    @Test func theSourceProjectFallsBackToTheFirstRegisteredPaneProject() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w], key: true)
        let p0 = try addProject(workspace, "P0")
        let p1 = try addProject(workspace, "P1")
        let p2 = try addProject(workspace, "P2")
        let firstPane = openPane(workspace, "first", project: p2.id, in: w)
        let secondPane = openPane(workspace, "second", project: p1.id, in: w)
        let mappedIDs3 = workspace.registry.projects.map(\.id)
        try #require(mappedIDs3 == [p0.id, p1.id, p2.id], "premise: registry order is P0, P1, P2")
        let mappedIDs4 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs4 == [firstPane.id, secondPane.id], "premise: pane order is first, second")
        try #require(workspace.windows.selectedPane(inWorkstream: w) == nil, "premise: W remembers no pane")

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: w) == p2.id)
    }

    /// **Row B6, third rule.** No pane rule applies (no panes at all; or
    /// only a pane with no project): the registry's first project. With an
    /// empty registry, `nil`.
    ///
    /// **Plan reading pinned here, and reported:** row B6 puts all three
    /// rules on this function (and names this test for the third), while
    /// section 4.2 also has the sheet append `?? registry.projects.first?.id`.
    /// This test takes row B6's reading: the function applies the registry
    /// fallback itself, and is `nil` only when the registry is empty.
    ///
    /// Production edit that makes this fail: return `nil` whenever no pane
    /// rule applies (the two non-empty cases read `nil`, not P0).
    @Test func theSourceProjectFallsBackToTheFirstRegistryProject() throws {
        let workspace = try F.makeWorkspace()
        let empty = try F.createWorkstream(workspace, "Empty")
        let unlinked = try F.createWorkstream(workspace, "Unlinked")
        F.openWindow(workspace, hosting: [empty, unlinked], key: true)

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: empty) == nil, "an empty registry must give nil")

        let p0 = try addProject(workspace, "P0")
        _ = try addProject(workspace, "P1")
        _ = openPane(workspace, "no project", project: nil, in: unlinked)
        try #require(workspace.registry.projects.first?.id == p0.id, "premise: P0 is the registry's first project")
        try #require((workspace.workstreams.panesByWorkstream[empty] ?? []).isEmpty, "premise: Empty has no panes")

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: empty) == p0.id, "a workstream with no panes did not fall back to the registry's first project")
        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: unlinked) == p0.id, "a workstream whose only pane has no project did not fall back to the registry's first project")
    }

    /// **Row B7.** A pane whose project is gone is skipped, whichever way
    /// it is gone: `projectID == nil`, an id the registry never held, or a
    /// project removed after the pane opened (and a REMEMBERED pane whose
    /// project was removed is skipped too). Separately, a remembered pane
    /// id that names no live pane is skipped. In both workstreams the
    /// answer is P1, which is neither the registry's first project (P0) nor
    /// any skipped pane's project.
    ///
    /// Production edit that makes this fail: take the remembered pane's
    /// `projectID` without checking the registry (the removed X is
    /// returned); take the first pane's `projectID` whatever it is (`nil`
    /// or the ghost id); trust a remembered pane id without checking
    /// `panes` (falls to the wrong rule only if it also skips ordering).
    @Test func theSourceProjectSkipsAPaneWhoseProjectIsGone() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let w2 = try F.createWorkstream(workspace, "W2")
        F.openWindow(workspace, hosting: [w, w2], key: true)
        let p0 = try addProject(workspace, "P0")
        let p1 = try addProject(workspace, "P1")
        let removed = try addProject(workspace, "X")
        let ghost = UUID()

        _ = openPane(workspace, "nil project", project: nil, in: w)
        _ = openPane(workspace, "ghost project", project: ghost, in: w)
        let rememberedGone = openPane(workspace, "removed project", project: removed.id, in: w)
        _ = openPane(workspace, "live project", project: p1.id, in: w)
        workspace.selectPane(id: rememberedGone.id)
        workspace.registry.remove(id: removed.id)

        try #require(workspace.registry.record(id: removed.id) == nil, "premise: X is removed")
        try #require(workspace.registry.record(id: ghost) == nil, "premise: the ghost id was never registered")
        let mappedIDs5 = workspace.registry.projects.map(\.id)
        try #require(mappedIDs5 == [p0.id, p1.id], "premise: registry order is P0, P1")
        try #require(workspace.windows.selectedPane(inWorkstream: w) == rememberedGone.id, "premise: W remembers the pane whose project is gone")

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: w) == p1.id, "a pane whose project is gone was not skipped")

        _ = openPane(workspace, "w2 pane", project: p1.id, in: w2)
        let notLive = PaneID()
        workspace.windows.setSelectedPane(inWorkstream: w2, to: notLive)
        try #require(workspace.windows.selectedPane(inWorkstream: w2) == notLive, "premise: W2 remembers a pane id")
        let notLiveIsLive = workspace.panes.contains { pane in pane.id == notLive }
        try #require(notLiveIsLive == false, "premise: that pane id is not live")

        #expect(workspace.defaultWorktreeSourceProjectID(forWorkstream: w2) == p1.id, "a remembered pane that is not live was not skipped")
    }

    // MARK: - Rows B10/B11, defect D4: the source-project clamp

    private static func project(_ uuidString: String, _ name: String) throws -> ProjectRecord {
        let id = try #require(UUID(uuidString: uuidString), "fixture: a malformed literal UUID")
        return ProjectRecord(id: id, folderPath: "/tmp/\(name)", displayName: name)
    }

    /// **Row B10, inverted by Amendment 3 finding 1 (this is row R3-1a).**
    /// The selection clamps: kept when it names a registered project (the
    /// permit, and it is the SECOND project so "always first" cannot
    /// pass); the first project only when there is NO selection yet (the
    /// initial seed); and `nil` when a selection names a project that is no
    /// longer registered, so Create disables until the user picks again
    /// rather than silently switching to a project the user never chose.
    /// `nil` for an empty list either way.
    ///
    /// Production edit that makes this fail: clamp a removed selection to
    /// the first project (mutation M-R3-1a: the removed case reads A, not
    /// `nil`); return `selected` unchecked (the removed id is kept); always
    /// return the first (the permit reads A, not B).
    @Test func aRemovedSourceProjectClampsAndNeverLeavesCreateLive() throws {
        let a = try Self.project("AAAAAAAA-0000-0000-0000-000000000001", "A")
        let b = try Self.project("BBBBBBBB-0000-0000-0000-000000000002", "B")
        let removed = try #require(UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003"), "fixture: a malformed literal UUID")
        try #require(![a.id, b.id].contains(removed), "premise: the removed id is not in the list")

        #expect(NewWorktreeSheet.clampedProjectSelection(b.id, in: [a, b]) == b.id, "a registered selection was not kept")
        #expect(NewWorktreeSheet.clampedProjectSelection(removed, in: [a, b]) == nil, "a removed selection was switched to another project instead of clamping to nil")
        #expect(NewWorktreeSheet.clampedProjectSelection(nil, in: [a, b]) == a.id, "no selection did not clamp to the first project")
        #expect(NewWorktreeSheet.clampedProjectSelection(removed, in: []) == nil, "an empty registry must clamp to nil")
        #expect(NewWorktreeSheet.clampedProjectSelection(nil, in: []) == nil, "an empty registry must clamp to nil")
    }

    /// **Row B11, the trailing-junk row, inverted by Amendment 3 finding 1
    /// (this is row R3-1b).** An id equal to a registered id except for its
    /// last hex digit is not kept, and, being a non-nil selection that
    /// names no registered project, clamps to `nil`: the match is whole-id
    /// equality, never a prefix.
    ///
    /// Production edit that makes this fail: match on a prefix of the
    /// uuid string (the near-miss is kept as B, or returned as itself);
    /// clamp an unregistered selection to the first project (M-R3-1a: A).
    @Test func aSelectionOneHexDigitOffARegisteredIDIsNotKept() throws {
        let a = try Self.project("AAAAAAAA-0000-0000-0000-000000000001", "A")
        let b = try Self.project("BBBBBBBB-0000-0000-0000-000000000002", "B")
        let nearMiss = try #require(UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000003"), "fixture: a malformed literal UUID")
        try #require(nearMiss != b.id, "premise: the near-miss is a different id")
        try #require(nearMiss.uuidString.dropLast() == b.id.uuidString.dropLast(), "premise: the near-miss differs from B only in its last character")

        let clamped = NewWorktreeSheet.clampedProjectSelection(nearMiss, in: [a, b])
        #expect(clamped == nil, "a one-digit near-miss was not clamped to nil")
    }

    /// **Row B10, the sheet's wiring (D4).** Create's enablement and the
    /// project `create()` uses both come from the clamp, so a removed
    /// selection can never leave Create enabled and doing nothing. Source
    /// text only: the two literal reads that produced D4 (`canCreate`'s
    /// `selectedProjectID != nil`, `sourceProject`'s
    /// `record(id: selectedProjectID)`) are gone and the clamp is called
    /// on the stored selection.
    ///
    /// Production edit that makes this fail: leave `canCreate` testing
    /// `selectedProjectID != nil`.
    @Test func theCreateButtonReadsTheClampedProjectSelection() throws {
        let sheet = try Self.strippedSource("UI/NewWorktreeSheet.swift")
        try #require(sheet.contains("private var canCreate"), "scan premise: the sheet still has canCreate")
        #expect(sheet.contains("clampedProjectSelection(selectedProjectID"), "the sheet never clamps its stored project selection")
        #expect(!sheet.contains("selectedProjectID != nil"), "canCreate still tests the raw selection (D4)")
        #expect(!sheet.contains("record(id: selectedProjectID)"), "sourceProject still resolves the raw selection (D4)")
    }

    // MARK: - Amendment 3, finding 1: defaults follow a new pick (R3-1c, R3-1d)

    /// **Row R3-1c.** A new source-project pick recomputes both defaults
    /// unless the user edited them. Project X has `defaultBranch "develop"`
    /// and folder `/x/repo`; the sheet currently holds `baseRef "main"`
    /// (from the previous project A) and A's derived target path. Built so
    /// the old fill-only-when-empty rule keeps `"main"`. The expected target
    /// path is a literal, derived by hand from `defaultTargetPath`'s rule
    /// (`<parent>/<repo>-worktrees/<branch>`), not by calling it.
    ///
    /// Production edit that makes this fail: keep a non-empty `baseRef`
    /// (mutation M-R3-1b: `"main"`, not `"develop"`); ignore an edit flag
    /// (the edited values are overwritten).
    @Test func derivedDefaultsFollowTheNewProjectUnlessEdited() throws {
        let x = ProjectRecord(folderPath: "/x/repo", displayName: "X", defaultBranch: "develop")
        let noBranch = ProjectRecord(folderPath: "/y/other", displayName: "Y", defaultBranch: nil)
        try #require(x.folderPath == "/x/repo", "premise: X's folder is stored as written")
        try #require(x.defaultBranch == "develop", "premise: X's default branch is develop")

        let fresh = NewWorktreeSheet.derivedDefaults(project: x, branch: "feat", baseRef: "main", baseRefEdited: false, targetPath: "/a/repo-worktrees/feat", targetPathEdited: false)
        #expect(fresh.baseRef == "develop", "an unedited baseRef did not follow the new project")
        #expect(fresh.targetPath == "/x/repo-worktrees/feat", "an unedited target path did not follow the new project")

        let edited = NewWorktreeSheet.derivedDefaults(project: x, branch: "feat", baseRef: "main", baseRefEdited: true, targetPath: "/custom/path", targetPathEdited: true)
        #expect(edited.baseRef == "main", "an edited baseRef was overwritten")
        #expect(edited.targetPath == "/custom/path", "an edited target path was overwritten")

        let mixed = NewWorktreeSheet.derivedDefaults(project: x, branch: "feat", baseRef: "main", baseRefEdited: true, targetPath: "/a/repo-worktrees/feat", targetPathEdited: false)
        #expect(mixed.baseRef == "main", "the baseRef edit flag was not honoured independently")
        #expect(mixed.targetPath == "/x/repo-worktrees/feat", "the target path did not follow while only baseRef was edited")

        let headFallback = NewWorktreeSheet.derivedDefaults(project: noBranch, branch: "feat", baseRef: "main", baseRefEdited: false, targetPath: "", targetPathEdited: false)
        #expect(headFallback.baseRef == "HEAD", "a project with no default branch did not fall back to HEAD")
        #expect(headFallback.targetPath == "/y/other-worktrees/feat", "the target path did not follow a project with no default branch")
    }

    /// Whitespace removed, so a scan matches a call shape however it is
    /// wrapped. String literals lose their spaces too, on both sides.
    nonisolated static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in !CharacterSet.whitespacesAndNewlines.contains(scalar) })
    }

    /// **Row R3-1d.** The sheet's source-project picker binds to the clamped
    /// selection (its `get` reads `effectiveProjectSelection`, never the raw
    /// `$selectedProjectID`), so it shows no selection rather than an id
    /// outside its list; a `baseRefManuallyEdited` flag exists; and the
    /// sheet calls `derivedDefaults` (a call, not only the declaration).
    /// Source text only.
    ///
    /// Production edit that makes this fail: bind the picker to
    /// `$selectedProjectID`; recompute defaults without `derivedDefaults`.
    @Test func thePickerBindsTheClampedSelection() throws {
        let sheet = try Self.squeezed(Self.strippedSource("UI/NewWorktreeSheet.swift"))
        try #require(sheet.contains("Picker(\"SourceProject\""), "scan premise: the sheet still has its Source Project picker")
        let boundToClamp = sheet.contains("Picker(\"SourceProject\",selection:Binding(get:{effectiveProjectSelection}")
            || sheet.contains("Picker(\"SourceProject\",selection:Binding(get:{self.effectiveProjectSelection}")
        #expect(boundToClamp, "the Source Project picker's get does not read effectiveProjectSelection")
        #expect(!sheet.contains("Picker(\"SourceProject\",selection:$selectedProjectID"), "the Source Project picker still binds the raw selection")
        #expect(sheet.contains("baseRefManuallyEdited"), "there is no baseRefManuallyEdited flag")
        let derivedMentions = Self.occurrences(of: "derivedDefaults(", in: sheet)
        #expect(derivedMentions >= 2, "the sheet declares derivedDefaults but never calls it")
    }

    // MARK: - Amendment 3, finding 3: a remembered pane that left its workstream (R3-3a to R3-3d)

    /// Window A hosts W with panes P (project P1) then Q (project P2); P is
    /// selected, so W remembers P and A presents it. Window B hosts V. P is
    /// then moved to V. Registry order is P1, P2, so the stale read (P's
    /// P1) and the registry-first fallback (P1) both differ from the
    /// correct answer (Q's P2).
    private func movedRememberedPaneFixture() throws -> (workspace: PaneWorkspace, a: WindowID, b: WindowID, w: WorkstreamID, v: WorkstreamID, p: PaneSession, q: PaneSession, p1: ProjectRecord, p2: ProjectRecord) {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let v = try F.createWorkstream(workspace, "V")
        let a = F.openWindow(workspace, hosting: [w], key: true)
        let b = F.openWindow(workspace, hosting: [v])
        let p1 = try addProject(workspace, "P1")
        let p2 = try addProject(workspace, "P2")
        let p = openPane(workspace, "P", project: p1.id, in: w)
        let q = openPane(workspace, "Q", project: p2.id, in: w)
        workspace.selectPane(id: p.id)
        let mappedIDs6 = workspace.registry.projects.map(\.id)
        try #require(mappedIDs6 == [p1.id, p2.id], "premise: registry order is P1, P2")
        let mappedIDs7 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs7 == [p.id, q.id], "premise: W's rows are P, Q")
        try #require(workspace.windows.selectedPane(inWorkstream: w) == p.id, "premise: W remembers P")
        try #require(workspace.presentedPane(inWindow: a)?.id == p.id, "premise: A presents P before the move")

        workspace.movePane(id: p.id, toWorkstream: v)
        try #require(p.workstreamID == v, "premise: P moved to V")
        let mappedIDs8 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs8 == [q.id], "premise: W now holds only Q")
        return (workspace, a, b, w, v, p, q, p1, p2)
    }

    /// **Row R3-3a.** After P leaves W, window A (showing W) never presents
    /// P, which B's workstream now owns (Rule 1: two containers would
    /// contend for one terminal view). With `movePane`'s repair, A
    /// presents W's neighbour Q. Then, with W's memory written back to P
    /// directly (the guard in isolation), A presents nothing.
    ///
    /// Production edit that makes this fail: remove the membership guard
    /// from `presentedPane(inWindow:)` (mutation M-R3-3a: the second phase
    /// reads P); drop `movePane`'s repair (M-R3-3d: the first phase reads
    /// `nil` or P, not Q).
    @Test func presentedPaneIgnoresAMovedRememberedPane() throws {
        let f = try movedRememberedPaneFixture()

        #expect(f.workspace.presentedPane(inWindow: f.a)?.id != f.p.id, "A still presents a pane that moved to another workstream")
        #expect(f.workspace.presentedPane(inWindow: f.a)?.id == f.q.id, "A does not present W's remaining pane Q")

        f.workspace.windows.setSelectedPane(inWorkstream: f.w, to: f.p.id)
        try #require(f.workspace.windows.selectedPane(inWorkstream: f.w) == f.p.id, "premise: W's memory names P again")
        #expect(f.workspace.presentedPane(inWindow: f.a) == nil, "a remembered pane outside W was presented for W")
    }

    /// **Row R3-3b.** "Move to New Window" on W never carries P, which left
    /// W: with the repair it carries Q; with W's memory written back to P
    /// directly, it carries no pane.
    ///
    /// Production edit that makes this fail: remove the membership guard
    /// from `requestMoveToNewWindow` (mutation M-R3-3b: the second phase
    /// carries P).
    @Test func aMoveToNewWindowNeverCarriesAPaneThatLeftTheWorkstream() throws {
        let f = try movedRememberedPaneFixture()

        try #require(f.workspace.requestMoveToNewWindow(f.w, fromWindow: f.a), "premise: A hosts W, so the move is accepted")
        #expect(f.workspace.pendingWindowOpen?.paneID != f.p.id, "the request carries a pane that left W")
        #expect(f.workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: f.w, paneID: f.q.id), "the request does not carry W's remaining pane Q")

        f.workspace.windows.setSelectedPane(inWorkstream: f.w, to: f.p.id)
        try #require(f.workspace.windows.selectedPane(inWorkstream: f.w) == f.p.id, "premise: W's memory names P again")
        try #require(f.workspace.requestMoveToNewWindow(f.w, fromWindow: f.a), "premise: the second move is accepted")
        #expect(f.workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: f.w, paneID: nil), "a remembered pane outside W was carried in the request")
    }

    /// **Row R3-3c.** The new-worktree sheet's default source project for W
    /// ignores P, which left W: the answer is Q's project P2, both after
    /// the repair and with W's memory written back to P directly (the next
    /// rule, W's first pane by ordinal, is Q). The stale read gives P1.
    ///
    /// Production edit that makes this fail: remove the membership guard
    /// from `defaultWorktreeSourceProjectID` (mutation M-R3-3c: the second
    /// phase reads P1).
    @Test func theDefaultSourceProjectIgnoresAPaneThatLeftTheWorkstream() throws {
        let f = try movedRememberedPaneFixture()

        #expect(f.workspace.defaultWorktreeSourceProjectID(forWorkstream: f.w) == f.p2.id, "W's default source project came from a pane that left W")

        f.workspace.windows.setSelectedPane(inWorkstream: f.w, to: f.p.id)
        try #require(f.workspace.windows.selectedPane(inWorkstream: f.w) == f.p.id, "premise: W's memory names P again")
        #expect(f.workspace.defaultWorktreeSourceProjectID(forWorkstream: f.w) == f.p2.id, "a remembered pane outside W chose W's source project")
    }

    /// **Row R3-3d.** `movePane` repairs the source workstream's memory with
    /// `closePane`'s neighbour rule (AM-9): memory naming the moved pane
    /// becomes the neighbour at the same index among W's remaining panes,
    /// or `nil` when W is empty. The permit: memory naming a DIFFERENT pane
    /// is left alone when another pane moves.
    ///
    /// Production edit that makes this fail: drop the repair (mutation
    /// M-R3-3d: W still remembers P); repair unconditionally (the permit's
    /// memory moves off Q).
    @Test func movingAPaneRepairsItsOldWorkstreamsMemory() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let v = try F.createWorkstream(workspace, "V")
        F.openWindow(workspace, hosting: [w], key: true)
        F.openWindow(workspace, hosting: [v])
        let p = openPane(workspace, "P", project: nil, in: w)
        let q = openPane(workspace, "Q", project: nil, in: w)
        let r = openPane(workspace, "R", project: nil, in: w)
        workspace.selectPane(id: p.id)
        let mappedIDs9 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs9 == [p.id, q.id, r.id], "premise: W's rows are P, Q, R")
        try #require(workspace.windows.selectedPane(inWorkstream: w) == p.id, "premise: W remembers P")

        workspace.movePane(id: p.id, toWorkstream: v)
        try #require(p.workstreamID == v, "premise: P moved to V")
        #expect(workspace.windows.selectedPane(inWorkstream: w) == q.id, "W's memory was not repaired to the neighbour at P's index")

        workspace.movePane(id: r.id, toWorkstream: v)
        try #require(r.workstreamID == v, "premise: R moved to V")
        #expect(workspace.windows.selectedPane(inWorkstream: w) == q.id, "the permit: moving a pane W did not remember changed W's memory")

        workspace.movePane(id: q.id, toWorkstream: v)
        try #require(q.workstreamID == v, "premise: Q moved to V")
        try #require((workspace.workstreams.panesByWorkstream[w] ?? []).isEmpty, "premise: W is empty")
        #expect(workspace.windows.selectedPane(inWorkstream: w) == nil, "an emptied workstream still remembers a pane")
    }

    // MARK: - Amendment 3, finding 4: the sheet's initial selection (R3-4a to R3-4d)

    private struct SeedFixture {
        let w1: WorkstreamRecord
        let w2: WorkstreamRecord
        let wGone: WorkstreamID
        let project1: UUID
        let project2: UUID
        let projectGone: UUID
        let first: UUID

        init() {
            w1 = WorkstreamRecord(name: "W1", ordinal: 0)
            w2 = WorkstreamRecord(name: "W2", ordinal: 1)
            wGone = WorkstreamID()
            project1 = UUID()
            project2 = UUID()
            projectGone = UUID()
            first = UUID()
        }

        func source(_ id: WorkstreamID) -> UUID? {
            if id == w1.id { return project1 }
            if id == w2.id { return project2 }
            if id == wGone { return projectGone }
            return nil
        }
    }

    /// **Row R3-4a.** A target wins over the presented workstream, and the
    /// project is seeded from the target.
    ///
    /// Production edit that makes this fail: prefer `presented` over
    /// `target` (W1 and project1).
    @Test func initialSelectionPrefersTheTarget() throws {
        let f = SeedFixture()
        try #require(Set([f.project1, f.project2, f.projectGone, f.first]).count == 4, "premise: four distinct project ids")
        let result = NewWorktreeSheet.initialSelection(target: f.w2.id, presented: f.w1.id, hosted: [f.w1, f.w2], sourceProject: { id in f.source(id) }, firstProject: f.first)
        #expect(result.workstream == f.w2.id, "the target did not win")
        #expect(result.project == f.project2, "the project was not seeded from the target")
    }

    /// **Row R3-4b.** With no target, the presented workstream. The hosted
    /// order is `[W2, W1]` so the clamp's first-hosted fallback (W2)
    /// differs from `presented` (W1); with `[W1, W2]`, as Amendment 3
    /// writes the row, dropping `?? presented` would still give W1.
    ///
    /// Production edit that makes this fail: drop `?? presented`
    /// (mutation M-R3-4b: W2 and project2).
    @Test func initialSelectionFallsBackToThePresentedWorkstream() throws {
        let f = SeedFixture()
        let result = NewWorktreeSheet.initialSelection(target: nil, presented: f.w1.id, hosted: [f.w2, f.w1], sourceProject: { id in f.source(id) }, firstProject: f.first)
        #expect(result.workstream == f.w1.id, "with no target, the presented workstream was not chosen")
        #expect(result.project == f.project1, "the project was not seeded from the presented workstream")
    }

    /// **Row R3-4c.** A target no longer hosted clamps to the first hosted
    /// workstream, and the project is seeded from THAT clamped workstream,
    /// never from the raw target.
    ///
    /// Production edit that makes this fail: seed the project from the raw
    /// target (mutation M-R3-4a: projectGone); keep an unhosted target.
    @Test func initialSelectionSeedsTheProjectFromTheClampedWorkstream() throws {
        let f = SeedFixture()
        let result = NewWorktreeSheet.initialSelection(target: f.wGone, presented: nil, hosted: [f.w1], sourceProject: { id in f.source(id) }, firstProject: f.first)
        #expect(result.workstream == f.w1.id, "an unhosted target was not clamped to the first hosted workstream")
        #expect(result.project == f.project1, "the project was seeded from the raw target, not the clamped workstream")
        #expect(result.project != f.projectGone, "the project came from a workstream this window does not host")
    }

    /// **Row R3-4d.** When the chosen workstream yields no source project,
    /// `firstProject`; with nothing hosted, no workstream and still
    /// `firstProject`; with no first project either, `nil`.
    ///
    /// Production edit that makes this fail: drop the `?? firstProject`
    /// fallback (the project reads `nil`).
    @Test func initialSelectionFallsBackToTheFirstProject() throws {
        let f = SeedFixture()
        let none = NewWorktreeSheet.initialSelection(target: f.w1.id, presented: nil, hosted: [f.w1], sourceProject: { _ in nil }, firstProject: f.first)
        #expect(none.workstream == f.w1.id, "the target was not chosen")
        #expect(none.project == f.first, "no source project did not fall back to the first project")

        let empty = NewWorktreeSheet.initialSelection(target: nil, presented: nil, hosted: [], sourceProject: { id in f.source(id) }, firstProject: f.first)
        #expect(empty.workstream == nil, "an empty hosted list produced a workstream")
        #expect(empty.project == f.first, "an empty hosted list did not fall back to the first project")

        let nothing = NewWorktreeSheet.initialSelection(target: nil, presented: nil, hosted: [], sourceProject: { id in f.source(id) }, firstProject: nil)
        #expect(nothing.project == nil, "with no project at all, a project was produced")
    }
}
