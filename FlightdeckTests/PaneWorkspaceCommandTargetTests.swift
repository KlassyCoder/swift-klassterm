import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, change A2-4: a menu command acts on the pane the
/// front window is showing. Properties A2-P10 (`commandTargetPane`) and
/// A2-P11 (`cycleSelection`'s cursor), rows A2-R16 and A2-R21.
///
/// **What no test here can see, stated plainly.** That `PaneCommands`
/// binds `commandTargetPane` once and uses it at its five targeting sites
/// is source text (`WindowScopedSelectionSourceScanTests`, A2-P5: the
/// roster forbids `selectedPane`/`selectedPaneID` in `App/` and `UI/` and
/// requires `commandTargetPane` to be read). No test in the suite drives
/// `PaneCommands` in either direction; which pane Shift-Cmd-W closes is
/// manual checklist item 7.
///
/// **Inventory of the existing cycling cases against the new cursor
/// (amendment section 9 step 1, done before writing these).** Both cases
/// in `PaneWorkspaceTests` (`cycleSelectionWrapsInBothDirectionsWithinTheKeyWindowAndNoOpsWithZeroPanesOrNoKeyWindow`,
/// `cycleSelectionReachesAPaneInACollapsedWorkstreamOfTheKeyWindowAndNeverAPaneInAnotherWindow`)
/// select only ever through the key window's own workstreams, so at every
/// step the global `selectedPaneID` and the key window's presented pane
/// are the same pane: neither case changes meaning under A2-P11, and their
/// pinned behaviour is unchanged. The one state where the two cursors
/// differ - a selection made in ANOTHER window's workstream - is exactly
/// what `T-A2-11` below builds and neither existing case ever does.
@MainActor
@Suite("Menu-command targeting (P5.3 Amendment 2, A2-4)")
struct PaneWorkspaceCommandTargetTests {
    private typealias F = PerWindowWorkspaceFixture

    /// **T-A2-10, rewritten for P5.3 Amendment 3 (A3-2), property A3-P5;
    /// rows A2-R21 and A3-R5.** Windows A (W1, p1) and B (W2, p2); p2
    /// selected last, so the global cursor is p2 while A presents p1.
    /// With A key, `commandTargetPane` is p1, not the global p2. With A
    /// RESIGNED BUT STILL OPEN it is STILL p1, because A is then the
    /// front window. With B key it is p2. The cursor itself is untouched
    /// throughout.
    ///
    /// **The middle arm is inverted by this amendment, deliberately, and
    /// an implementer who sees it go red must not "fix" it by reverting
    /// the resolution.** Amendment 2 pinned it as `nil` and justified
    /// `keyWindowID` on the ground that "a third sibling in the same menu
    /// resolving differently would be a disagreement in the one state
    /// where the two differ". That reason was false when written: the
    /// sibling eight lines away, "Show Workstream in This Window", already
    /// resolved `frontmostWindowID`. The disagreement existed; A3-2
    /// removes it by moving the menu to the front window, not by moving
    /// that sibling to keyness.
    ///
    /// **The assertion still discriminates against the global cursor**,
    /// which is what the old `nil` arm was really guarding: the front
    /// window's pane is p1 and the global cursor's pane is p2, in another
    /// window, so "the front window's pane, else the global" and "the
    /// global" give different answers here. Production edit that makes it
    /// fail: define `commandTargetPane` as `selectedPane` - every read
    /// moves to `p2.id`. Define the seam as `windows.keyWindowID` - the
    /// middle read moves from `p1.id` to `nil`.
    @Test func aMenuCommandTargetsTheFrontWindowsPresentedPaneNeverTheGlobalCursor() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.openWindow(workspace, hosting: [w1])
        let b = F.openWindow(workspace, hosting: [w2])
        let p1 = try F.openRunningPane(workspace, "P1", in: w1, select: true)
        let p2 = try F.openRunningPane(workspace, "P2", in: w2, select: true)
        try #require(workspace.selectedPaneID == p2.id, "premise: the global cursor is p2")
        try #require(workspace.presentedPane(inWindow: a)?.id == p1.id, "premise: A presents p1")
        try #require(workspace.presentedPane(inWindow: b)?.id == p2.id, "premise: B presents p2")
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window yet")

        workspace.windows.noteWindowBecameKey(a)
        #expect(workspace.commandTargetPane?.id == p1.id, "with A key, the command target is not A's presented pane")
        #expect(workspace.commandTargetPane !== p2, "with A key, the command target is the global cursor's pane in B")

        workspace.windows.noteWindowResignedKey(a)
        try #require(workspace.windows.keyWindowID == nil, "premise: A resigned, so there is no key window")
        try #require(workspace.windows.openWindowIDs.contains(a), "premise: A is resigned but still OPEN")
        try #require(workspace.windows.frontmostWindowID == a, "premise: A is the front window, and it is NOT the global cursor's window")
        #expect(workspace.commandTargetPane?.id == p1.id, "with no key window the command target went nil, so every menu command is a silent no-op in a window the user is looking at")
        #expect(workspace.commandTargetPane !== p2, "with no key window the command target fell back to the global cursor's pane in B")
        #expect(workspace.selectedPaneID == p2.id, "the global cursor itself must be untouched")

        workspace.windows.noteWindowBecameKey(b)
        #expect(workspace.commandTargetPane?.id == p2.id)
    }

    /// **T-A2-11, property A2-P11.** Window A hosts W1 with p1, p2, p3 and
    /// presents p2; window B hosts W2 with p4, selected globally last; A
    /// key. Cycling forward moves A from p2 to p3 - never restarting at p1
    /// because the global cursor (p4) was in another window - and leaves
    /// B's presented pane alone. Positive control in the same body: a
    /// second forward step wraps p3 to p1, and a backward step returns to
    /// p3, so an implementation that always returns the neighbour of
    /// `ordered[0]` cannot pass. Production edit that makes it fail:
    /// restore `cycleSelection`'s cursor to the global `selectedPaneID` -
    /// the sequence moves from `[p3, p1, p3]` to `[p1, p2, p1]`.
    @Test func cyclingNeverRestartsFromTheTopBecauseTheCursorWasInAnotherWindow() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.openWindow(workspace, hosting: [w1])
        let b = F.openWindow(workspace, hosting: [w2])
        let p1 = try F.openRunningPane(workspace, "P1", in: w1)
        let p2 = try F.openRunningPane(workspace, "P2", in: w1)
        let p3 = try F.openRunningPane(workspace, "P3", in: w1)
        let p4 = try F.openRunningPane(workspace, "P4", in: w2)
        workspace.selectPane(id: p2.id)
        workspace.selectPane(id: p4.id)
        try #require(workspace.selectedPaneID == p4.id, "premise: the global cursor is p4, in B")
        try #require(workspace.presentedPane(inWindow: a)?.id == p2.id, "premise: A presents p2")
        try #require(workspace.presentedPane(inWindow: b)?.id == p4.id, "premise: B presents p4")
        try #require(workspace.visiblePanes(inWindow: a).map(\.id) == [p1.id, p2.id, p3.id], "premise: A's cycle space is p1, p2, p3")
        workspace.windows.noteWindowBecameKey(a)

        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == p3.id, "cycling in A restarted from the top because the global cursor was in B")
        #expect(workspace.presentedPane(inWindow: a)?.id == p3.id)
        #expect(workspace.presentedPane(inWindow: b)?.id == p4.id, "cycling in A changed what B presents")

        workspace.selectNextPane()
        #expect(workspace.selectedPaneID == p1.id, "the positive control: cycling from p3 did not wrap to p1")
        workspace.selectPreviousPane()
        #expect(workspace.selectedPaneID == p3.id, "the positive control: cycling back from p1 did not wrap to p3")
        #expect(workspace.presentedPane(inWindow: b)?.id == p4.id)
    }
}
