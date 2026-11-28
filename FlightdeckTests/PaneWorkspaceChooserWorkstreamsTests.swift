import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, change A2-3: a pane you open lands in the window you
/// opened it from. Properties A2-P8 (`chooserWorkstreams(inWindow:)`) and
/// A2-P9 (the empty-picker copy), rows A2-R7, A2-R8, A2-R9, A2-R17 -
/// defect D3 (the chooser listing every workstream).
///
/// **What no test here can see, stated plainly (A2-P8).** That
/// `ProjectChooserSheet.body` and `NewWorktreeSheet.body` actually iterate
/// `chooserWorkstreams(inWindow:)`, seed their selection from
/// `presentedWorkstream(inWindow:)`, and call `clampedSelection(_:in:)`
/// per body pass. `WindowAccessorLivenessScanTests` (AM-P2) catches the
/// accessor going production-dead - and with two callers it catches only
/// the removal of BOTH; `WindowScopedSelectionSourceScanTests`' guard (b)
/// catches either sheet losing its per-window read once it declares
/// `windowID`. Checklist items 4 and 5 are the manual instrument.
@MainActor
@Suite("Chooser workstreams per window (P5.3 Amendment 2, A2-3)")
struct PaneWorkspaceChooserWorkstreamsTests {
    private typealias F = PerWindowWorkspaceFixture

    /// The copy both sheets render when no workstream exists at all.
    ///
    /// **Inverted by Workstream Close and Project Manager, slice A (plan
    /// defect D6, rows A4/A5).** It used to point at the "rail footer",
    /// which Pane Actions slice 6 emptied when it moved New Workstream to
    /// the toolbar. Provenance: plan section 2.1 row A5 and section 4.1,
    /// verbatim.
    private static let noWorkstreamsAtAll = "Create a workstream first (toolbar: \u{201C}New Workstream\u{201D}, the + button)."

    /// The copy for a window hosting nothing while workstreams exist
    /// elsewhere: AM-6's rail literal (`WorkstreamRailView.emptyStateMessage`)
    /// as its first sentence, then the ways out.
    ///
    /// **Inverted by Workstream Close and Project Manager, slice A (plan
    /// defect D6, row A4), once, to its final text.** Provenance: that
    /// run's Amendment 1, section 12.2 "Copy follow-up", verbatim, which
    /// supersedes plan section 4.1's "in the Panes menu" wording because
    /// slice E renames that menu's home to "Workstream". It names slice C's
    /// toolbar "Open Workstream" before slice C lands; the run ships the
    /// slices together (plan question 10).
    private static let noWorkstreamsInThisWindow = "No workstreams in this window. Use \u{201C}Open Workstream\u{201D} in the toolbar (the arrow button) or \u{201C}Show Workstream in This Window\u{201D} in the Workstream menu, or create one with the toolbar\u{2019}s \u{201C}New Workstream\u{201D} (+) button."

    // MARK: - A2-P8 / rows A2-R7, A2-R17: only this window's workstreams, in registry order

    /// **T-A2-8, property A2-P8 (rows A2-R7, A2-R17).** Window A hosts W1,
    /// window B hosts W2: B's chooser lists exactly W2, A's exactly W1, and
    /// a window hosting nothing lists nothing. Production edit that makes
    /// it fail: make `chooserWorkstreams(inWindow:)` return
    /// `workstreams.workstreams` unfiltered - B's list moves from `[w2]`
    /// to `[w1, w2]`.
    @Test func aWindowsChooserListsOnlyTheWorkstreamsThatWindowHosts() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.openWindow(workspace, hosting: [w1])
        let b = F.openWindow(workspace, hosting: [w2])
        let empty = F.openWindow(workspace, hosting: [])
        try #require(workspace.workstreams.workstreams.map(\.id) == [w1, w2], "premise: the registry holds both, in this order")

        #expect(workspace.chooserWorkstreams(inWindow: b).map(\.id) == [w2], "B's chooser offers a workstream another window is showing (defect D3)")
        #expect(workspace.chooserWorkstreams(inWindow: a).map(\.id) == [w1])
        #expect(workspace.chooserWorkstreams(inWindow: empty).isEmpty, "a window hosting nothing offered something")
    }

    /// **T-A2-8's positive control for ORDER (property A2-P8).** With W2
    /// and W3 both hosted in B, B's list is `[w2, w3]` in REGISTRY order -
    /// which a `hostedWorkstreams(in:)`-first implementation would deliver
    /// in Dictionary order. Asserted over 20 freshly constructed
    /// registries, hosted in both insertion orders (AM-P12's precedent):
    /// a one-shot fixture passes about half the time against an unordered
    /// implementation. Production edit that makes it fail: build the list
    /// from `windows.hostedWorkstreams(in:)` and map each id to its record
    /// (some iteration reads `[w3, w2]`).
    @Test func aWindowsChooserListIsInRegistryOrderNeverHostingOrder() throws {
        for iteration in 0..<20 {
            let workspace = try F.makeWorkspace()
            let w1 = try F.createWorkstream(workspace, "One")
            let w2 = try F.createWorkstream(workspace, "Two")
            let w3 = try F.createWorkstream(workspace, "Three")
            let a = F.openWindow(workspace, hosting: [w1])
            let hostingOrder = iteration.isMultiple(of: 2) ? [w2, w3] : [w3, w2]
            let b = F.openWindow(workspace, hosting: hostingOrder)
            try #require(Set(workspace.windows.hostedWorkstreams(in: b)) == [w2, w3], "premise (iteration \(iteration)): B hosts both")

            #expect(workspace.chooserWorkstreams(inWindow: b).map(\.id) == [w2, w3], "iteration \(iteration), hosted in order \(hostingOrder == [w2, w3] ? "w2,w3" : "w3,w2"): B's list is not in registry order, or offers A's workstream")
            #expect(workspace.chooserWorkstreams(inWindow: a).map(\.id) == [w1], "iteration \(iteration)")
        }
    }

    // MARK: - A2-P9 / row A2-R8: an empty chooser never claims there are no workstreams when there are

    /// **T-A2-9, rewritten for property A3-P8 (P5.3 Amendment 3, A3-6).**
    /// The copy says "this window" whenever `totalCount > 0`, and only
    /// claims there are none at all when `totalCount == 0`; both literals
    /// are pinned individually, so a lazy differentiation (a trailing
    /// space) cannot pass, and the window sentence is exactly the rail's
    /// AM-6 sentence so the two surfaces agree.
    ///
    /// **`hostedCount:` is gone, and so are the two cross-sheet
    /// assertions.** The parameter had exactly one reachable value at
    /// both call sites (each is inside an `isEmpty` branch), and its
    /// unreachable arm returned `""`, which renders as an empty `Text` -
    /// the `isFinal` trap this project has removed once already. A3-6
    /// drops the parameter and DELETES `NewWorktreeSheet`'s pure
    /// forwarder, so the divergence the two `NewWorktreeSheet` assertions
    /// guarded is closed by there being one copy rather than by a test
    /// comparing two. What replaces them is not observable from
    /// `FlightdeckTests`: that `NewWorktreeSheet:190` calls
    /// `ProjectChooserSheet.workstreamPickerMessage(totalCount:)`
    /// directly is source text, the same arrangement the two sheets
    /// already have for `clampedSelection(_:in:)`.
    ///
    /// Production edit that makes it fail: return the same string for
    /// `0` and `3`; drop the rail's sentence from the prefix; point either
    /// literal back at the "rail footer" (the base's copy, defect D6).
    ///
    /// **RED by design at the Workstream Close slice A test commit**: the
    /// function still returns the base's two "rail footer" literals, so the
    /// two literal assertions reject it; the inequality, the prefix and the
    /// count-independence assertions stay green.
    @Test func theEmptyPickerCopyNamesThisWindowWhenWorkstreamsExistElsewhere() {
        let chooserNone = ProjectChooserSheet.workstreamPickerMessage(totalCount: 0)
        let chooserElsewhere = ProjectChooserSheet.workstreamPickerMessage(totalCount: 3)

        #expect(chooserElsewhere != chooserNone, "the empty chooser claims there are no workstreams when there are three")
        #expect(chooserNone == Self.noWorkstreamsAtAll, "got \(chooserNone)")
        #expect(chooserElsewhere == Self.noWorkstreamsInThisWindow, "got \(chooserElsewhere)")
        #expect(chooserElsewhere.hasPrefix(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: 3)), "the chooser's window sentence disagrees with the rail's")
        #expect(ProjectChooserSheet.workstreamPickerMessage(totalCount: 1) == chooserElsewhere, "the copy must not depend on how many exist elsewhere")
    }

    // MARK: - Row A2-R9: the selection is clamped to the window's current list

    /// **T-A2-9b, row A2-R9 (concurrently modified).** A selection still in
    /// the window's list stays (the positive control); one naming a
    /// workstream since moved to another window or deleted falls back to
    /// the list's first element; `nil` falls back to the first; an empty
    /// list yields `nil`. Production edit that makes it fail: return
    /// `selected` unchanged (the moved-away case keeps naming `w3`, so
    /// "Open" would open into another window's workstream).
    @Test func aSelectionAbsentFromTheWindowsListIsClampedToItsFirstElement() throws {
        let workspace = try F.makeWorkspace()
        _ = try F.createWorkstream(workspace, "One")
        _ = try F.createWorkstream(workspace, "Two")
        let elsewhere = try F.createWorkstream(workspace, "Three")
        let records = workspace.workstreams.workstreams
        try #require(records.count == 3)
        let list = Array(records.prefix(2))
        let first = try #require(list.first?.id)
        let second = try #require(list.last?.id)
        try #require(!list.contains(where: { $0.id == elsewhere }), "premise: the third workstream is not in this window's list")

        #expect(ProjectChooserSheet.clampedSelection(second, in: list) == second, "the positive control: a selection in the list was not kept")
        #expect(ProjectChooserSheet.clampedSelection(first, in: list) == first)
        #expect(ProjectChooserSheet.clampedSelection(elsewhere, in: list) == first, "a selection naming a workstream outside this window's list survived: Open would open into another window")
        #expect(ProjectChooserSheet.clampedSelection(nil, in: list) == first)
        #expect(ProjectChooserSheet.clampedSelection(second, in: []) == nil)
        #expect(ProjectChooserSheet.clampedSelection(nil, in: []) == nil)
    }
}
