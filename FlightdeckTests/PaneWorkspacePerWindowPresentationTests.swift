import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, change A2-1: presentation state is per window. The
/// behavioural half of defect D1 (the project chooser opening in every
/// window) at the `PaneWorkspace` boundary - property A2-P1, rows A2-R1,
/// A2-R11, A2-R12, A2-R15, A2-R16, A2-R18, A2-R20, A2-R26 - plus the
/// coordinator's ruling on the half Amendment 2 left unspecified: how a
/// MENU command resolves which window's flag it sets (through
/// `windows.keyWindowID`, a guarded no-op when nil).
///
/// **What these tests can and cannot see.** They observe
/// `presentation(inWindow:)` and the close-request accessors on the model.
/// That a SwiftUI `.sheet` actually presents in the window whose flag is
/// true, and that `ConsoleRootView`/`PaneCommands` call these accessors
/// rather than a global, are NOT observable from `FlightdeckTests`
/// (amendment section 5.3); the first is the manual pass, the second is
/// `WindowScopedSelectionSourceScanTests` (A2-P5) and
/// `WindowAccessorLivenessScanTests` (AM-P2).
///
/// Fixtures: `PerWindowWorkspaceFixture`. Every window here is adopted
/// through `adoptWindow(presented:)`, production's own entry (A2-P1's
/// anti-vacuity: a fixture that never creates window A would read A's
/// default-false and pass under the falsifying edit too).
@MainActor
@Suite("Per-window presentation state (P5.3 Amendment 2, A2-1)")
struct PaneWorkspacePerWindowPresentationTests {
    private typealias F = PerWindowWorkspaceFixture

    /// One row per presentation flag: its setter on `PaneWorkspace` and its
    /// reader on `WindowPresentation`, so every flag is driven through the
    /// same A/B fixture rather than only the chooser the amendment names.
    private struct Flag {
        let name: String
        let set: @MainActor (PaneWorkspace, WindowID, Bool) -> Void
        let read: (WindowPresentation) -> Bool
    }

    private func flags() -> [Flag] {
        [
            Flag(name: "isProjectChooserPresented", set: { $0.setProjectChooserPresented(inWindow: $1, to: $2) }, read: \.isProjectChooserPresented),
            Flag(name: "isNewWorktreeSheetPresented", set: { $0.setNewWorktreeSheetPresented(inWindow: $1, to: $2) }, read: \.isNewWorktreeSheetPresented),
            Flag(name: "isWorktreesSheetPresented", set: { $0.setWorktreesSheetPresented(inWindow: $1, to: $2) }, read: \.isWorktreesSheetPresented),
        ]
    }

    // MARK: - A2-P1 / rows A2-R1, A2-R18: one window's sheet is nobody else's

    /// **T-A2-1, property A2-P1 (row A2-R1).** Windows A and B both
    /// adopted through production's own entry; each flag set `true` in B
    /// reads `true` in B (the positive control, so a setter that writes
    /// nothing cannot pass), `false` in A, and `false` for an id that never
    /// adopted (row A2-R18: a default value, never nil-handling, never a
    /// crash); set back to `false` in B it reads `false` there.
    /// Production edit that makes it fail: make
    /// `setProjectChooserPresented(inWindow:to:)` (or any sibling) ignore
    /// its `inWindow` argument and write every entry in the map - A's read
    /// moves from `false` to `true`.
    @Test func aSheetPresentedInOneWindowIsNotPresentedInAnyOtherWindow() throws {
        let workspace = try F.makeWorkspace()
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        try #require(a != b, "premise: two distinct windows")
        try #require(workspace.windows.openWindowIDs == [a, b], "premise: both adopted and open")
        let neverAdopted = WindowID()
        try #require(!workspace.windows.openWindowIDs.contains(neverAdopted))

        for flag in flags() {
            flag.set(workspace, b, true)
            #expect(flag.read(workspace.presentation(inWindow: b)) == true, "\(flag.name): the positive control - set in B, B does not read it")
            #expect(flag.read(workspace.presentation(inWindow: a)) == false, "\(flag.name): set in B, A presents it too (defect D1's shape)")
            #expect(flag.read(workspace.presentation(inWindow: neverAdopted)) == false, "\(flag.name): a never-adopted id must read the default (row A2-R18)")

            flag.set(workspace, b, false)
            #expect(flag.read(workspace.presentation(inWindow: b)) == false, "\(flag.name): dismissed in B, B still reads it")
            #expect(flag.read(workspace.presentation(inWindow: a)) == false, "\(flag.name): dismissing in B presented it in A")
        }
        #expect(workspace.presentation(inWindow: neverAdopted) == WindowPresentation(), "a never-adopted id must read the whole default value")
    }

    /// **T-A2-1's second case, property A2-P1 for the chooser target.**
    /// The rail's "New Pane in Workstream..." sets B's target; A's stays
    /// `nil`; clearing B's clears only B's. Production edit that makes it
    /// fail: make `setProjectChooserTarget(inWindow:to:)` write every entry
    /// - A's target moves from `nil` to `w`.
    @Test func theChooserTargetSetInOneWindowIsNilInAnother() throws {
        let workspace = try F.makeWorkspace()
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w = try F.createWorkstream(workspace, "W")

        workspace.setProjectChooserTarget(inWindow: b, to: w)
        #expect(workspace.presentation(inWindow: b).projectChooserTargetWorkstreamID == w, "the positive control: B's target was not stored")
        #expect(workspace.presentation(inWindow: a).projectChooserTargetWorkstreamID == nil, "B's target leaked into A")

        workspace.setProjectChooserTarget(inWindow: b, to: nil)
        #expect(workspace.presentation(inWindow: b).projectChooserTargetWorkstreamID == nil)
        #expect(workspace.presentation(inWindow: a).projectChooserTargetWorkstreamID == nil)
    }

    /// **Manual checklist item 8's model half.** Two windows hold two
    /// different sheets at once without either knowing about the other:
    /// the chooser in B and the Worktrees sheet in A are both up
    /// independently, and dismissing one leaves the other. Production edit
    /// that makes it fail: back both flags with one shared `Bool` (A's
    /// Worktrees flag moves to `false` when B's chooser is dismissed), or
    /// make a setter clear every other flag in the map.
    @Test func twoWindowsHoldTwoDifferentSheetsAtOnceAndDismissingOneLeavesTheOther() throws {
        let workspace = try F.makeWorkspace()
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)

        workspace.setWorktreesSheetPresented(inWindow: a, to: true)
        workspace.setProjectChooserPresented(inWindow: b, to: true)
        #expect(workspace.presentation(inWindow: a).isWorktreesSheetPresented == true)
        #expect(workspace.presentation(inWindow: b).isProjectChooserPresented == true)
        #expect(workspace.presentation(inWindow: a).isProjectChooserPresented == false, "B's chooser appeared in A")
        #expect(workspace.presentation(inWindow: b).isWorktreesSheetPresented == false, "A's Worktrees sheet appeared in B")

        workspace.setProjectChooserPresented(inWindow: b, to: false)
        #expect(workspace.presentation(inWindow: a).isWorktreesSheetPresented == true, "dismissing B's chooser took A's Worktrees sheet with it")
        #expect(workspace.presentation(inWindow: b).isProjectChooserPresented == false)
    }

    // MARK: - Rows A2-R11 / A2-R12: a closed window's entry is pruned, and the next claimant of its row inherits nothing

    /// **T-A2-11b, rows A2-R11 and A2-R12.** Row W30's reuse means a
    /// `WindowID` outlives the window that held it: a flag set in A, A
    /// closed through production's own path (`windows.noteWindowWillClose`,
    /// what the `willClose` observer calls) with a live pane running, then
    /// a fresh adoption that claims the SAME persisted row - the new window
    /// opens with every flag `false` because the entry was dropped at
    /// close, not because it was never set (the positive control reads it
    /// `true` before the close). Closing with a sheet up signals nothing
    /// and closes no pane (row A2-R12, property S3.2 unchanged).
    /// Production edit that makes it fail: delete the
    /// `presentationByWindow.removeValue(forKey: id)` prune from
    /// `WindowRegistry.closeWindow(_:)` - the reclaimed window's
    /// `isProjectChooserPresented` moves from `false` to `true`, and
    /// `presentationByWindow[a]` is non-nil after the close.
    @Test func closingAWindowPrunesItsPresentationSoTheNextClaimantOfItsRowInheritsNoSheet() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w) == a, "premise: the adoption hosted the only workstream")
        let session = try F.openRunningPane(workspace, "Live", in: w, select: true)
        let fake = try F.port(for: session)

        workspace.setProjectChooserPresented(inWindow: a, to: true)
        #expect(workspace.presentation(inWindow: a).isProjectChooserPresented == true, "the positive control: the flag was not stored before the close")

        workspace.windows.noteWindowWillClose(a)

        #expect(fake.isRunning, "closing a window with a sheet up stopped the child")
        #expect(fake.signals.isEmpty, "closing a window with a sheet up signalled the child")
        #expect(workspace.panes.count == 1, "closing a window with a sheet up closed a pane")
        #expect(workspace.teardownPrompt == nil)
        #expect(workspace.windows.presentationByWindow[a] == nil, "the closed window's presentation entry was not pruned at close")
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: zero windows after the close")

        let reclaimed = F.adoptWindow(workspace)
        try #require(reclaimed == a, "premise (row W30): the next adoption reclaims the same persisted row, so the id is reused")
        #expect(workspace.presentation(inWindow: reclaimed).isProjectChooserPresented == false, "the reclaimed window inherited the previous window's open sheet")
        #expect(workspace.presentation(inWindow: reclaimed) == WindowPresentation())
        #expect(session.state == .running)
    }

    // MARK: - Rows A3-R8 / A3-R9: the map is bounded by the open windows

    /// **T-A3-8, P5.3 Amendment 3 A3-1 point 5, rows A3-R8 and A3-R9 -
    /// the two-guards-combining input.** Amendment 2's row A2-R19 called
    /// `presentationByWindow` "bounded by the `WindowID` space". That is
    /// not a bound: every mutator is `presentationByWindow[id, default:]`,
    /// which INSERTS for any id at all. The real bound is
    /// `presentationByWindow.count <= openWindowIDs.count`, and it needs
    /// TWO mechanisms, which is why this body exercises both arms:
    ///
    /// - the existing prune in `WindowRegistry.closeWindow(_:)`, which
    ///   handles the entry a window had while it was open;
    /// - the new open-window guard on the four mutators, which handles a
    ///   write arriving AFTER the close, and a write for an id nothing
    ///   ever adopted (row A3-R9).
    ///
    /// Neither alone holds the bound, and row W30's id reuse is what makes
    /// the combination observable: the next adoption reclaims A's
    /// persisted row and therefore its id, so a post-close write that was
    /// accepted would be inherited by a window that never asked for it.
    ///
    /// Production edits that make it fail: delete the open-window guard
    /// from the mutators (the post-close write is accepted, so the map
    /// gains an entry and the reclaimed window opens with the chooser up);
    /// delete the prune from `closeWindow(_:)` (the positive control's
    /// entry survives the close). The two are deliberately not merged.
    ///
    /// **RED by design at the stub**: no open-window guard exists yet, so
    /// the post-close write and the never-adopted write are both taken.
    @Test func aPresentationWriteForAClosedOrUnknownWindowIsRefusedAndTheMapStaysBounded() throws {
        let workspace = try F.makeWorkspace()
        let a = workspace.windows.claimWindow()
        try #require(workspace.windows.openWindowIDs == [a], "premise: exactly one open window")

        // The positive control: while A is open, a write is TAKEN. A guard
        // that refused everything would pass every negative below.
        workspace.setProjectChooserPresented(inWindow: a, to: true)
        try #require(workspace.presentation(inWindow: a).isProjectChooserPresented, "the positive control: an open window's write was refused")
        #expect(workspace.windows.presentationByWindow.count == 1, "one open window, one entry")

        // Row A3-R9: an id nothing ever adopted. Refused, and the map does
        // not grow. `presentation(inWindow:)` still answers with the
        // default rather than nil-handling or crashing (row A2-R18).
        let neverAdopted = WindowID()
        try #require(!workspace.windows.openWindowIDs.contains(neverAdopted), "premise: the id names no window")
        workspace.setWorktreesSheetPresented(inWindow: neverAdopted, to: true)
        #expect(workspace.windows.presentationByWindow[neverAdopted] == nil, "a write for a window that never adopted created an entry")
        #expect(workspace.presentation(inWindow: neverAdopted) == WindowPresentation(), "a never-adopted id must still read the whole default value")

        // Row A3-R8: the window closes, then a write arrives for it.
        workspace.windows.closeWindow(a)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: A is closed")
        #expect(workspace.windows.presentationByWindow[a] == nil, "the closed window's entry was not pruned at close")
        workspace.setProjectChooserPresented(inWindow: a, to: true)
        #expect(workspace.windows.presentationByWindow.isEmpty, "a write for a CLOSED window was accepted - neither the prune nor a guard refused it, and the map is now unbounded by anything")

        // Row W30's reuse: the next adoption reclaims A's row and its id,
        // and must open with every flag false.
        let reclaimed = F.adoptWindow(workspace)
        try #require(reclaimed == a, "premise (row W30): the next adoption reclaims the same persisted row, so the id is reused")
        #expect(workspace.presentation(inWindow: reclaimed).isProjectChooserPresented == false, "the reclaimed window inherited a sheet written for the window that had closed")
        #expect(workspace.windows.presentationByWindow.count <= workspace.windows.openWindowIDs.count, "presentationByWindow.count (\(workspace.windows.presentationByWindow.count)) exceeded openWindowIDs.count (\(workspace.windows.openWindowIDs.count)); A2-R19's claimed bound was never a bound")
    }

    // MARK: - Row A2-R20: presentation state is session-only, never persisted

    /// **T-A2-20, row A2-R20.** Over a READ-ONLY `WindowRegistry`, setting
    /// presentation flags still takes effect and attempts no store write:
    /// `lastSaveError` is UNCHANGED from before the writes (it is already
    /// non-nil here, since a read-only `claimWindow()` records that it could
    /// not create a row) and every store call counter stays at zero. R11's
    /// fail-closed rule does not apply to state that is never persisted.
    /// Production edit that makes it fail: gate the setters on
    /// `!isReadOnly` (the flag never reads `true`), or persist the map
    /// through `store.host`/`setSelectedWorkstream` (a counter moves, or
    /// `lastSaveError` changes text).
    @Test func aReadOnlyRegistryStillSetsPresentationFlagsAndAttemptsNoWrite() throws {
        let store = FakeWindowStore()
        let registry = WindowRegistry(store: store, isReadOnly: true)
        let a = registry.claimWindow()
        try #require(registry.isReadOnly, "premise: read-only")
        try #require(registry.openWindowIDs == [a], "premise: the in-memory-only row is open")
        let errorBefore = registry.lastSaveError
        let hostCallsBefore = store.hostCallCount
        let selectionCallsBefore = store.setSelectedPaneCallCount
        let createCallsBefore = store.createWindowCallCount

        registry.setProjectChooserPresented(inWindow: a, to: true)
        registry.setWorktreesSheetPresented(inWindow: a, to: true)

        #expect(registry.presentation(inWindow: a).isProjectChooserPresented == true, "a read-only registry refused a presentation flag that is never persisted")
        #expect(registry.presentation(inWindow: a).isWorktreesSheetPresented == true)
        #expect(registry.lastSaveError == errorBefore, "a presentation flag changed lastSaveError: a store write was attempted for session-only state")
        #expect(store.hostCallCount == hostCallsBefore)
        #expect(store.setSelectedPaneCallCount == selectionCallsBefore)
        #expect(store.createWindowCallCount == createCallsBefore)
    }

    // MARK: - Rows A2-R15 / A2-R16 / A2-R26: the close request carries its window

    /// **T-A2-15 and A2-R16 in one body, rows A2-R15, A2-R16, A2-R26.**
    /// "Close Pane" (Shift-Cmd-W) records ONE request naming the key
    /// window's presented pane AND that window, so only that window's
    /// `pendingCloseRequest(inWindow:)` answers; with no key window it
    /// records nothing at all (the negative, first, with the positive in
    /// the same body); a later request from another key window replaces
    /// it (single-valued, last wins); recording is not closing; the clear
    /// empties every window's read. Production edit that makes it fail:
    /// (1) make `pendingCloseRequest(inWindow:)` return the pane id
    /// regardless of window - B's read moves from `nil` to `p1.id`;
    /// (2) have `requestCloseOfCommandTargetPane()` resolve the global
    /// `selectedPaneID` rather than the front window's presented pane -
    /// the first read moves from `(p1, a)` to a request naming p2.
    ///
    /// **P5.3 Amendment 3 (A3-2) inverts the first arm and adds a third.**
    /// "No key window" no longer means "record nothing"; it means "act on
    /// the front window", so that arm now pins an exact request value, and
    /// the genuine record-nothing case (zero windows open, row A3-R10) is
    /// asserted at the end with the panes deliberately still alive. An
    /// implementer who sees the first arm go red must not restore
    /// `keyWindowID`.
    @Test func closePaneRecordsARequestOnlyTheTargetWindowReadsAndNothingWithNoWindowOpen() throws {
        let workspace = try F.makeWorkspace()
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        workspace.windows.host(workstream: w1, in: a)
        workspace.windows.host(workstream: w2, in: b)
        let p1 = try F.openRunningPane(workspace, "P1", in: w1, select: true)
        let p2 = try F.openRunningPane(workspace, "P2", in: w2, select: true)
        try #require(workspace.presentedPane(inWindow: a)?.id == p1.id, "premise: A presents p1")
        try #require(workspace.presentedPane(inWindow: b)?.id == p2.id, "premise: B presents p2")
        try #require(workspace.selectedPaneID == p2.id, "premise: the global cursor is p2, so a fallback to it is distinguishable")
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window")

        // Row A3-R5 (P5.3 Amendment 3, A3-2), INVERTING Amendment 2's row
        // A2-R16: with no KEY window but A open and in front, the command
        // acts on A. Asserted by EXACT VALUE, not by nil-versus-non-nil:
        // after A3-2 the old falsifier "fall back to the global
        // selectedPaneID" also moves this read from nil to a request, so
        // only the value distinguishes the correct behaviour (A's
        // presented pane p1, in A) from that defect (the global cursor's
        // pane p2, in B).
        try #require(workspace.windows.frontmostWindowID == a, "premise: with no key window ever, A is the front window")
        workspace.requestCloseOfCommandTargetPane()
        #expect(workspace.pendingWorktreeCloseRequest == PaneWorkspace.WorktreeCloseRequest(paneID: p1.id, windowID: a), "Shift-Cmd-W with no key window did not record A's presented pane and A; a nil here is the silent no-op A3-2 removes, and a request naming p2 is the global-cursor fallback")
        #expect(workspace.pendingCloseRequest(inWindow: a) == p1.id)
        #expect(workspace.pendingCloseRequest(inWindow: b) == nil, "a request A made was readable from B")
        #expect(workspace.panes.count == 2, "recording a close request closed a pane")
        workspace.clearPendingWorktreeCloseRequest()

        // Row A2-R15: A key, the request names p1 and A; only A reads it.
        workspace.windows.noteWindowBecameKey(a)
        workspace.requestCloseOfCommandTargetPane()
        #expect(workspace.pendingWorktreeCloseRequest == PaneWorkspace.WorktreeCloseRequest(paneID: p1.id, windowID: a), "the positive control: no request, or the wrong pane/window")
        #expect(workspace.pendingCloseRequest(inWindow: a) == p1.id)
        #expect(workspace.pendingCloseRequest(inWindow: b) == nil, "a request A made was readable from B - an arbitrary window would act (row A2-R26)")
        #expect(workspace.panes.count == 2, "recording a close request closed a pane")

        // Last wins.
        workspace.windows.noteWindowBecameKey(b)
        workspace.requestCloseOfCommandTargetPane()
        #expect(workspace.pendingWorktreeCloseRequest == PaneWorkspace.WorktreeCloseRequest(paneID: p2.id, windowID: b))
        #expect(workspace.pendingCloseRequest(inWindow: b) == p2.id)
        #expect(workspace.pendingCloseRequest(inWindow: a) == nil, "a superseded request was still readable from A")

        // The clear half of ConsoleRootView's read-then-clear.
        workspace.clearPendingWorktreeCloseRequest()
        #expect(workspace.pendingWorktreeCloseRequest == nil)
        #expect(workspace.pendingCloseRequest(inWindow: a) == nil)
        #expect(workspace.pendingCloseRequest(inWindow: b) == nil)

        // Row A3-R10: the genuine "nothing recorded" arm is ZERO WINDOWS
        // OPEN, not "no key window". The panes are still alive, so this
        // records nothing because there is no window to act in, not
        // because there is nothing to act on.
        workspace.windows.closeWindow(a)
        workspace.windows.closeWindow(b)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open")
        try #require(workspace.panes.count == 2, "premise: both panes are still alive, so a recorded request would be about the missing window and nothing else")
        workspace.requestCloseOfCommandTargetPane()
        #expect(workspace.pendingWorktreeCloseRequest == nil, "Shift-Cmd-W with zero windows open recorded a request")
    }

    // MARK: - A3-2: a presenting menu command resolves the FRONT window, or does nothing with none open

    /// **"New Pane..." (Cmd-T), P5.3 Amendment 3's A3-2, replacing the
    /// coordinator's `keyWindowID` ruling.** With NO WINDOW OPEN the
    /// command runs, presents nothing anywhere, creates no map entry and
    /// does not crash (the negative, first); with A and B open and B in
    /// front it presents the chooser in B only, and CLEARS a stale
    /// rail-set target; with a target it sets B's target. Never
    /// `.disabled`: a disabled menu item leaks its key equivalent into
    /// the terminal.
    ///
    /// **The negative arm is inverted by this amendment** and an
    /// implementer who sees it go red must not "fix" it by reverting the
    /// resolution. Amendment 2's version made the negative "no KEY
    /// window", which with one open window meant Cmd-T did nothing at all
    /// in the window the user was looking at, while the sibling item
    /// eight lines above it in the same menu acted on that same window.
    /// The negative that A3-2 keeps is the one that is genuinely a no-op:
    /// zero windows open. It runs FIRST and before any window is adopted,
    /// so nothing it writes can leak into the positive arms below - which
    /// are byte-identical to Amendment 2's and remain the cross-window
    /// leak guards they were written as.
    ///
    /// Production edit that makes it fail: resolve `keyWindowID` again
    /// (the positive arms still pass, but with one window and no key the
    /// command is silent - that regression is `T-A3-5`'s middle arm);
    /// write the flag into every window (A's read moves off the default);
    /// stop clearing the target (B's target stays `w` after the `nil`
    /// call); define the seam as `windows.windows.first?.id` (the
    /// no-window arm creates a map entry).
    @Test func newPaneCommandPresentsTheChooserInTheFrontWindowOnlyAndDoesNothingWithNoWindowOpen() throws {
        let workspace = try F.makeWorkspace()
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open, the state row A3-R10 names")

        workspace.presentProjectChooserInFrontWindow(target: nil)
        #expect(workspace.windows.presentationByWindow.isEmpty, "New Pane... with no window open created a presentation entry for a window that does not exist")

        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w = try F.createWorkstream(workspace, "W")
        workspace.setProjectChooserTarget(inWindow: b, to: w)
        try #require(workspace.presentation(inWindow: b).projectChooserTargetWorkstreamID == w, "premise: a stale rail-set target is in place in B")
        workspace.windows.noteWindowBecameKey(b)
        try #require(workspace.windows.frontmostWindowID == b, "premise: B is the front window")

        workspace.presentProjectChooserInFrontWindow(target: nil)
        #expect(workspace.presentation(inWindow: b).isProjectChooserPresented == true, "the positive control: B is in front and the chooser did not present there")
        #expect(workspace.presentation(inWindow: b).projectChooserTargetWorkstreamID == nil, "New Pane... must clear a stale target so it never survives into an unrelated open")
        #expect(workspace.presentation(inWindow: a) == WindowPresentation(), "New Pane... in B presented in A")

        workspace.setProjectChooserPresented(inWindow: b, to: false)
        workspace.presentProjectChooserInFrontWindow(target: w)
        #expect(workspace.presentation(inWindow: b).isProjectChooserPresented == true)
        #expect(workspace.presentation(inWindow: b).projectChooserTargetWorkstreamID == w)
        #expect(workspace.presentation(inWindow: a) == WindowPresentation())
    }

    /// **"New Worktree Pane...", A3-2.** Same shape as "New Pane...":
    /// nothing with no window open, B only with B in front. The negative
    /// arm is inverted by this amendment for the reason that body states
    /// at length. Production edit that makes it fail: resolve
    /// `keyWindowID` again; write every window; define the seam as
    /// `windows.windows.first?.id`.
    @Test func newWorktreePaneCommandPresentsTheSheetInTheFrontWindowOnlyAndDoesNothingWithNoWindowOpen() throws {
        let workspace = try F.makeWorkspace()
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open")

        workspace.presentNewWorktreeSheetInFrontWindow()
        #expect(workspace.windows.presentationByWindow.isEmpty, "New Worktree Pane... with no window open created a presentation entry")

        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        workspace.windows.noteWindowBecameKey(b)
        try #require(workspace.windows.frontmostWindowID == b, "premise: B is the front window")

        workspace.presentNewWorktreeSheetInFrontWindow()
        #expect(workspace.presentation(inWindow: b).isNewWorktreeSheetPresented == true, "the positive control: B is in front and the sheet did not present there")
        #expect(workspace.presentation(inWindow: a) == WindowPresentation(), "New Worktree Pane... in B presented in A")
        #expect(workspace.presentation(inWindow: b).isProjectChooserPresented == false, "the wrong sheet presented")
    }

    /// **"Manage Worktrees...", A3-2.** Same shape, and the same
    /// deliberate inversion of the negative arm. Production edit that
    /// makes it fail: resolve `keyWindowID` again; write every window;
    /// define the seam as `windows.windows.first?.id`.
    @Test func manageWorktreesCommandPresentsTheSheetInTheFrontWindowOnlyAndDoesNothingWithNoWindowOpen() throws {
        let workspace = try F.makeWorkspace()
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open")

        workspace.presentWorktreesSheetInFrontWindow()
        #expect(workspace.windows.presentationByWindow.isEmpty, "Manage Worktrees... with no window open created a presentation entry")

        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        workspace.windows.noteWindowBecameKey(b)
        try #require(workspace.windows.frontmostWindowID == b, "premise: B is the front window")

        workspace.presentWorktreesSheetInFrontWindow()
        #expect(workspace.presentation(inWindow: b).isWorktreesSheetPresented == true, "the positive control: B is in front and the sheet did not present there")
        #expect(workspace.presentation(inWindow: a) == WindowPresentation(), "Manage Worktrees... in B presented in A")
        #expect(workspace.presentation(inWindow: b).isNewWorktreeSheetPresented == false, "the wrong sheet presented")
    }
}
