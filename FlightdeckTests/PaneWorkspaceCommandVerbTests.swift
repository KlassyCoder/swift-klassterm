import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 3, A3-2 and A3-3: **one way to decide which window a
/// command acts on, and the pane that is there when you click.**
/// Properties A3-P5 and A3-P6; recovery rows A3-R5, A3-R6 and A3-R10.
///
/// **What changes and why the reds here are earned.** Amendment 2 ruled
/// that a presenting menu command resolves `windows.keyWindowID` and is a
/// guarded no-op when that is nil. Amendment 3 reverses that ruling,
/// because the reason given for it was false when it was written: a
/// sibling eight lines away in the same menu ("Show Workstream in This
/// Window") already resolved `frontmostWindowID`, so the two items
/// disagreed in exactly the state the ruling claimed to protect. Every
/// menu command now resolves `commandTargetWindowID`, the single seam,
/// which is `frontmostWindowID`.
///
/// **The partition this does NOT change**, stated so the next reader does
/// not "simplify" it: `selectPane(atOrdinal:)`, `cycleSelection(by:)`,
/// `dischargeForKeyWindow` and `setSelectedPaneID`'s discharge gate keep
/// reading keyness. A command that needs a DESTINATION resolves the front
/// window; a rule that asserts the user is LOOKING at something resolves
/// the key window. `WindowRegistryAmendmentScanTests` (A3-P4) is where
/// that partition is enforced as text; here it is only relied on.
///
/// **Observable boundary.** No test in this project can drive
/// `PaneCommands` or evaluate a SwiftUI `body`. That the menu calls these
/// verbs rather than capturing a `PaneSession` at body-build time is
/// source text, and A2-P5's roster is what enforces it (A3-3 removes
/// `commandTargetPane` from that roster, so a re-added capture is an
/// off-roster read). What IS observable here is the verbs' own behaviour,
/// which before this amendment had no test in either direction.
@MainActor
@Suite("Menu command verbs and the front-window seam (P5.3 Amendment 3, A3-2/A3-3)")
struct PaneWorkspaceCommandVerbTests {
    private typealias F = PerWindowWorkspaceFixture

    /// Polls a condition by yielding the main actor's queue rather than
    /// sleeping, bounded by ITERATION COUNT and never by wall-clock time,
    /// so it cannot become the "increase the timeout" kind of flake on a
    /// loaded build host. Copied from
    /// `PaneSessionLifecycleTests.awaitCondition(iterations:_:)` rather
    /// than invented, so this codebase keeps ONE shape for this join.
    ///
    /// **The trap, stated generally because the next test to restart a
    /// pane will hit it.** `PaneSession.handleTermination`'s `.restart`
    /// arm does NOT respawn on the turn the termination is delivered: it
    /// schedules `Task { @MainActor in self?.attemptSpawn() }` and
    /// returns. The production comment labels that Invariant 3 and says
    /// "NEVER synchronous. This hop is what lets `LocalProcess`'s own
    /// post-delegate teardown finish first"
    /// (`PaneSession.swift:1415-1421`). So
    /// `simulateTermination(generation:rawWaitStatus:)` followed by a
    /// synchronous read of `state` sees `.terminating(intent: .restart)`,
    /// not `.running` - the respawn has not run yet, and nothing is
    /// wrong. **The `.close` arm is the opposite**: it calls
    /// `markClosed()` on the same turn, so a close needs no settle and
    /// adding one would be cargo. Only the restart hop needs this.
    ///
    /// **Running out of iterations is a VISIBLE red, never a false
    /// green.** Every caller follows this with a POSITIVE assertion on
    /// the state it was waiting for (`== .running`), so an unsettled read
    /// fails that assertion loudly. The polarity is what makes the bound
    /// safe: a negative assertion after a bounded wait would pass for the
    /// wrong reason, which is the shape this suite has already produced
    /// once today.
    private func awaitCondition(iterations: Int = 200, _ condition: () -> Bool) async {
        for _ in 0..<iterations {
            if condition() { return }
            await Task.yield()
        }
    }

    // MARK: - Rows A3-R5 and A3-R10: the seam

    /// **T-A3-5, property A3-P5, rows A3-R5 and A3-R10.** One window A,
    /// hosting a workstream with a running pane. Three states, in
    /// production's own order:
    ///
    /// 1. A key: the seam is A and the target is A's presented pane.
    /// 2. A resigned but still open (the state a sheet produces, if
    ///    2.4's reading is right, and the state the app being inactive
    ///    certainly produces): the seam is STILL A. This is row A3-R5 and
    ///    it is the arm Amendment 2's ruling got wrong, where "New
    ///    Pane..." did nothing at all.
    /// 3. A closed: the seam is `nil`, the target is `nil`, and a
    ///    presenting command writes no presentation entry for anybody.
    ///    This is row A3-R10.
    ///
    /// The third arm's `presentationByWindow.isEmpty` assertion is the
    /// catcher for TWO edits at once, deliberately: `commandTargetWindowID`
    /// defined as `windows.windows.first?.id` (the lowest-ordinal row,
    /// open or not) makes it false, and so does a missing open-window
    /// guard on the mutators (A3-1 point 5).
    ///
    /// Production edits that make it fail: define `commandTargetWindowID`
    /// as `windows.keyWindowID` (arm 2's seam moves from `a` to `nil`);
    /// define it as `windows.windows.first?.id` (arm 3's seam moves from
    /// `nil` to `a`).
    ///
    /// **RED by design at the stub**: `commandTargetWindowID` returns a
    /// sentinel that is neither `nil` nor any adopted window, so arms 1,
    /// 2 and 3 all reject it.
    @Test func theCommandSeamIsTheFrontWindowAndIsNilOnlyWithNoWindowOpen() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace)
        workspace.windows.host(workstream: w, in: a)
        let p1 = try F.openRunningPane(workspace, "P1", in: w, select: true)
        try #require(workspace.presentedPane(inWindow: a)?.id == p1.id, "premise: A presents p1")
        try #require(workspace.windows.presentationByWindow.isEmpty, "premise: no presentation entry exists yet")

        // 1. A key.
        workspace.windows.noteWindowBecameKey(a)
        #expect(workspace.commandTargetWindowID == a, "the positive control: with A key the seam is not A")
        #expect(workspace.commandTargetPane?.id == p1.id, "with A key the command target is not A's presented pane")

        // 2. A resigned, still open. Row A3-R5.
        workspace.windows.noteWindowResignedKey(a)
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window")
        try #require(workspace.windows.openWindowIDs == [a], "premise: A is still open")
        #expect(workspace.commandTargetWindowID == a, "with no key window the seam went nil, so every menu command is a silent no-op in the app's only window")
        #expect(workspace.commandTargetPane?.id == p1.id, "with no key window the command target went nil")

        // 3. A closed. Row A3-R10.
        workspace.windows.closeWindow(a)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open")
        #expect(workspace.commandTargetWindowID == nil, "with zero windows open the seam still names a window")
        #expect(workspace.commandTargetPane == nil, "with zero windows open a menu command still has a target")

        workspace.presentProjectChooserInFrontWindow(target: nil)
        workspace.presentNewWorktreeSheetInFrontWindow()
        workspace.presentWorktreesSheetInFrontWindow()
        #expect(workspace.windows.presentationByWindow.isEmpty, "a presenting command with zero windows open created a presentation entry - either the seam names a closed window or the mutators lack their open-window guard: \(workspace.windows.presentationByWindow.keys.count) entries")
    }

    /// **The three presenting verbs act on the front window, and only on
    /// it.** The companion to `T-A3-5`'s negative: with two windows open
    /// and neither key, the front window is the lowest-ordinal open one,
    /// and each verb writes exactly one window's flag.
    ///
    /// Production edit that makes it fail: write the flag into every
    /// window (B's presentation moves from the default to a set flag);
    /// resolve `keyWindowID` (nothing is written at all, which is the
    /// behaviour this amendment reverses).
    ///
    /// **RED by design at the stub**: the three verbs have empty bodies,
    /// so every positive assertion here rejects them.
    @Test func eachPresentingVerbWritesTheFrontWindowOnly() throws {
        let workspace = try F.makeWorkspace()
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w = try F.createWorkstream(workspace, "W")
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window")
        try #require(workspace.windows.frontmostWindowID == a, "premise: with no key window ever, the front window is the lowest-ordinal open one, A")

        workspace.presentProjectChooserInFrontWindow(target: w)
        #expect(workspace.presentation(inWindow: a).isProjectChooserPresented == true, "New Pane... did not present in the front window")
        #expect(workspace.presentation(inWindow: a).projectChooserTargetWorkstreamID == w, "New Pane... did not carry its target into the front window")
        #expect(workspace.presentation(inWindow: b) == WindowPresentation(), "New Pane... in the front window presented in B as well")

        // A stale target must be cleared by a subsequent target-less open,
        // the rule A2-4 established and this amendment keeps.
        workspace.presentProjectChooserInFrontWindow(target: nil)
        #expect(workspace.presentation(inWindow: a).projectChooserTargetWorkstreamID == nil, "New Pane... with no target left a stale target in place")

        workspace.presentNewWorktreeSheetInFrontWindow()
        #expect(workspace.presentation(inWindow: a).isNewWorktreeSheetPresented == true, "New Worktree Pane... did not present in the front window")
        #expect(workspace.presentation(inWindow: b).isNewWorktreeSheetPresented == false, "New Worktree Pane... presented in B")

        workspace.presentWorktreesSheetInFrontWindow()
        #expect(workspace.presentation(inWindow: a).isWorktreesSheetPresented == true, "Manage Worktrees... did not present in the front window")
        #expect(workspace.presentation(inWindow: b).isWorktreesSheetPresented == false, "Manage Worktrees... presented in B")

        // B never acquired an entry at all, so the bound A3-1 point 5
        // states holds here too.
        #expect(workspace.windows.presentationByWindow.count <= workspace.windows.openWindowIDs.count, "presentationByWindow grew past the number of open windows")
    }

    // MARK: - Row A3-R6: a menu command acts on the pane that is there when you click

    /// **T-A3-6, property A3-P6, row A3-R6.** One window, two panes. The
    /// verb is called once against p1 (the positive control: it really
    /// does restart the presented pane), p1 is respawned, the selection
    /// moves to p2, p1 is closed and its death CONFIRMED, and the verb is
    /// called again. It must act on p2 and must not touch the dead p1.
    ///
    /// The close must be confirmed, not merely requested: a pane still in
    /// `closingPanes` has not yet left `panes`, and the test would prove
    /// less than it appears to.
    ///
    /// **Why the dead pane matters more than the wrong pane.** Under the
    /// stored-capture shape A3-3 removes, "Restart Pane" on a session that
    /// has since entered `.terminating` rewrites the intent to
    /// `.terminating(intent: .restart)`, the termination handler's
    /// `.restart` arm respawns instead of calling `markClosed()`,
    /// `handleSessionDidClose` never fires, the pane never leaves
    /// `closingPanes`, its 10 s backstop drops the last reference, and a
    /// freshly spawned `claude` child is left with no rail row and no
    /// owner. That is a live-child defect, which is the class this app
    /// takes most seriously.
    ///
    /// Production edit that makes it fail: give `restartCommandTargetPane()`
    /// a stored `private var lastCommandTarget: PaneSession?` seeded on
    /// first call and used thereafter - `p1.state` moves from `.closed` to
    /// `.terminating(intent: .restart)` and `p2.state` from
    /// `.terminating(intent: .restart)` to `.running`.
    ///
    /// **RED by design at the stub**: `restartCommandTargetPane()` has an
    /// empty body, so the positive control halts the body first.
    @Test func aMenuCommandActsOnThePaneTheFrontWindowPresentsAtCallTime() async throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace)
        workspace.windows.host(workstream: w, in: a)
        let p1 = try F.openRunningPane(workspace, "P1", in: w, select: true)
        let p2 = try F.openRunningPane(workspace, "P2", in: w)
        workspace.selectPane(id: p1.id)
        workspace.windows.noteWindowBecameKey(a)
        let fake1 = try F.port(for: p1)
        try #require(workspace.presentedPane(inWindow: a)?.id == p1.id, "premise: A presents p1")
        try #require(p2.state == .running, "premise: p2 is running and untouched")

        // The positive control, and the premise for everything below: a
        // verb that never does anything cannot pass this.
        workspace.restartCommandTargetPane()
        try #require(p1.state == .terminating(intent: .restart), "the positive control: the first call did not restart the front window's presented pane, so nothing below would mean anything")
        fake1.simulateTermination(generation: fake1.currentGeneration, rawWaitStatus: 0)
        // The respawn is one main-actor hop away, by design: see
        // `awaitCondition`'s doc comment for `handleTermination`'s
        // Invariant 3. Reading `state` on this turn sees
        // `.terminating(intent: .restart)`.
        await awaitCondition { p1.state == .running }
        try #require(p1.state == .running, "premise: p1 respawned after its restart")

        // The selection moves, then the OLD target dies for real.
        workspace.selectPane(id: p2.id)
        try #require(workspace.presentedPane(inWindow: a)?.id == p2.id, "premise: A now presents p2")
        workspace.closePane(id: p1.id)
        fake1.simulateTermination(generation: fake1.currentGeneration, rawWaitStatus: 0)
        try #require(!workspace.panes.contains(where: { $0.id == p1.id }), "premise: p1's close is CONFIRMED, not merely requested - it has left the rail")

        workspace.restartCommandTargetPane()
        #expect(p2.state == .terminating(intent: .restart), "the second call did not act on the pane the window presents NOW; a capture taken before the click acted on the dead p1 instead")
        #expect(p1.state == .closed, "the second call restarted a pane that had already left the rail - a respawned claude child with no rail row and no owner")
    }

    /// **The other three click-time verbs.** Move, Resume and Toggle each
    /// resolve their target at call time, and each is a guarded no-op with
    /// no target. Written together because they share one fixture and one
    /// failure mode; `restartCommandTargetPane` gets its own body above
    /// because its failure mode is a live child.
    ///
    /// Production edit that makes it fail: resolve through a stored
    /// capture or through the app-global `selectedPaneID` rather than the
    /// front window's presented pane - with the selection sitting in B's
    /// workstream, Move would move p2 rather than p1.
    ///
    /// **RED by design at the stub**: all three have empty bodies.
    @Test func moveResumeAndToggleActOnTheFrontWindowsPresentedPaneAndNoOpWithNone() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        workspace.windows.host(workstream: w1, in: a)
        workspace.windows.host(workstream: w2, in: b)
        let p1 = try F.openRunningPane(workspace, "P1", in: w1, select: true)
        let p2 = try F.openRunningPane(workspace, "P2", in: w2, select: true)
        workspace.windows.noteWindowBecameKey(a)
        try #require(workspace.presentedPane(inWindow: a)?.id == p1.id, "premise: A presents p1")
        try #require(workspace.selectedPaneID == p2.id, "premise: the global cursor is p2, in B, so a fallback to it is distinguishable")
        try #require(workspace.workstreams.workstreams.first(where: { $0.id == w1 })?.isCollapsed == false, "premise: w1 starts expanded")

        workspace.toggleCommandTargetWorkstreamCollapsed()
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == w1 })?.isCollapsed == true, "Toggle acted on neither w1 nor anything: the front window's pane's workstream is still expanded")
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == w2 })?.isCollapsed == false, "Toggle acted on w2, the global cursor's workstream, rather than the front window's")

        workspace.moveCommandTargetPane(toWorkstream: w2)
        #expect(p1.workstreamID == w2, "Move did not move the front window's presented pane")
        #expect(p2.workstreamID == w2, "Move moved the wrong pane out of w2")

        // With no window open, every verb is a guarded no-op. The
        // "before" values are READ here rather than written as literals:
        // this arm asserts that nothing CHANGED, and hardcoding the
        // post-positive-arm state would make it fail for the wrong reason
        // whenever the positive arms above are themselves red.
        workspace.windows.closeWindow(a)
        workspace.windows.closeWindow(b)
        try #require(workspace.commandTargetPane == nil, "premise: no window open, so no command target")
        let collapsedBefore = workspace.workstreams.workstreams.map(\.isCollapsed)
        let p1WorkstreamBefore = p1.workstreamID
        workspace.toggleCommandTargetWorkstreamCollapsed()
        workspace.resumeCommandTargetWorkstream()
        workspace.moveCommandTargetPane(toWorkstream: w1)
        #expect(workspace.workstreams.workstreams.map(\.isCollapsed) == collapsedBefore, "a verb with no window open still toggled a workstream")
        #expect(p1.workstreamID == p1WorkstreamBefore, "a verb with no window open still moved a pane")
    }

    /// **Resume's own positive control, against the only state it has an
    /// observable effect on.** `PaneSession.resume()` is a logged no-op
    /// for anything but `.dormant`/`.resumeFailed`, so testing
    /// `resumeCommandTargetWorkstream()` against running panes would be a
    /// fixture that cannot discriminate: it would pass for a verb that
    /// does nothing at all, which is precisely the stub. The pane here is
    /// genuinely `.dormant`, restored through `bootstrap()` from a
    /// persisted row the way production presents it, never hand-set.
    ///
    /// Production edit that makes it fail: resolve the workstream through
    /// the app-global `selectedPaneID`'s workstream rather than the front
    /// window's presented pane; or leave the verb a no-op, which is the
    /// stub.
    ///
    /// **RED by design at the stub**: `resumeCommandTargetWorkstream()`
    /// has an empty body, so the dormant pane stays `.dormant`.
    @Test func resumeActsOnTheFrontWindowsPresentedPanesWorkstream() throws {
        let store = FakeWorkstreamStore()
        let restored = try store.createWorkstream(name: "Restored")
        try store.insertPane(PaneRecord(workstreamId: restored.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "Dormant", claudeSessionId: UUID(), ordinal: 0))
        let workspace = try F.makeWorkspace(workstreamStore: store)
        workspace.bootstrap()
        let dormant = try #require(workspace.panes.first(where: { $0.displayName == "Dormant" }), "premise: bootstrap restored the persisted pane")
        try #require(dormant.state == .dormant, "premise: a restored pane is dormant, the one state resume() acts on")

        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: restored.id) == a, "premise: the adoption hosted the only workstream")
        try #require(dormant.state == .dormant, "premise: the geometry broadcast did not spawn the dormant pane (D3)")
        workspace.selectPane(id: dormant.id)
        workspace.windows.noteWindowBecameKey(a)
        try #require(workspace.presentedPane(inWindow: a)?.id == dormant.id, "premise: A presents the dormant pane")

        workspace.resumeCommandTargetWorkstream()
        #expect(dormant.state == .running, "Resume Workstream did not resume the front window's presented pane's workstream; the pane is still \(dormant.state)")
    }
}
