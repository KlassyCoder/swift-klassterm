import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, change A2-2: a new window never takes a workstream
/// away from the window showing it. Property A2-P7 and its range-guard
/// row, rows A2-R3, A2-R4, A2-R5, A2-R6 - defect D2 (Cmd-N with a window
/// open migrated that window's workstream into the new one).
///
/// **The pair that distinguishes the steal from the reopen** (the brief's
/// requirement): `T-A2-7` is a Cmd-N with a window OPEN and must not
/// steal; `T-A2-7c` is a close-then-reopen and must still restore. An
/// implementation with no exclusion passes 7c and fails 7; one that
/// excludes any workstream EVER hosted (including since-unhosted ones)
/// passes 7 and fails 7c; one that excludes everything fails both (7's
/// positive control, 7c's restore). Excluding current hosting passes both:
/// ordinary close removes that assignment. LaunchWindowAssignmentTests
/// also reserves current hosting in saved windows awaiting restoration.
///
/// **Fixture derivation (A2-P7).** Production reaches the decision from
/// `ConsoleWindowRootView.task -> adoptWindow(presented:)`, so every
/// behavioural case adopts through `PerWindowWorkspaceFixture.adoptWindow`
/// and never calls `reopenTarget()` alone; the pure-function cases (the
/// existing `T-F1` family in `PaneWorkspaceWindowTests`, plus `T-A2-7b`,
/// `T-A2-7d`, `T-A2-7e` here) call `reopenTarget()` directly. Workstreams
/// are created BEFORE any window is adopted so that AM-6's
/// `hostIfUnhosted` (which hosts a newly created workstream in the
/// frontmost window) does not pre-host them; the adoption decision is then
/// the only thing that hosts anything.
@MainActor
@Suite("Reopen chooser exclusion (P5.3 Amendment 2, A2-2)")
struct PaneWorkspaceReopenExclusionTests {
    private typealias F = PerWindowWorkspaceFixture

    /// **T-A2-7, property A2-P7 (rows A2-R3, A2-R5).** W1 and W2 exist;
    /// window A adopts and hosts W1 (the first-by-ordinal pick); window B
    /// adopts. B must NOT take W1 from A: W1 stays in A, and B picks up W2
    /// - the workstream hosted by no open window (the positive control in
    /// the same body, so an exclusion that excludes everything cannot
    /// pass). A third window C, with every workstream now on screen,
    /// hosts nothing and moves nothing. Production edit that makes it
    /// fail: delete the exclusion set from `reopenTarget()` -
    /// `window(hosting: w1)` moves from `a` to `b`, and
    /// `hostedWorkstreams(in: b)` from `[w2]` to `[w1]`.
    @Test func aNewWindowNeverTakesAWorkstreamFromTheWindowShowingIt() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        try #require(workspace.windows.hosting.isEmpty, "premise: nothing hosted before any window exists")
        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w1) == a, "premise: A's adoption hosted W1, the first by ordinal")
        try #require(workspace.windows.window(hosting: w2) == nil, "premise: W2 is hosted nowhere")

        let b = F.adoptWindow(workspace)

        #expect(workspace.windows.window(hosting: w1) == a, "Cmd-N moved W1 out of the window that was showing it (defect D2)")
        #expect(workspace.windows.hostedWorkstreams(in: b) == [w2], "the positive control: the new window did not pick up the one workstream hosted nowhere")
        #expect(workspace.windows.hostedWorkstreams(in: a) == [w1])

        let c = F.adoptWindow(workspace)
        #expect(workspace.windows.hostedWorkstreams(in: c).isEmpty, "with every workstream on screen, a third window still took one")
        #expect(workspace.windows.window(hosting: w1) == a)
        #expect(workspace.windows.window(hosting: w2) == b)
        #expect(workspace.windows.openWindowIDs == [a, b, c])
    }

    /// **T-A2-7b, row A2-R6 (the range guard, two guarded values combining
    /// past it).** `lastClosedHostedWorkstreamID` names W1 - it still
    /// exists, so plan row F9's own guard passes it - AND W1 has since been
    /// hosted by another OPEN window, which the new exclusion refuses.
    /// Neither guard alone refuses this input; only both together do, so
    /// the arm falls through to `.firstByOrdinal(w2)`, never
    /// `.lastClosed(w1)`, and the next adoption hosts W2. Reached the way
    /// production reaches it: A adopts and hosts W1, A closes (recording
    /// W1 as last-closed), B adopts and gets W1 back through that very
    /// arm, and the record is NOT cleared by that reopen. Production edit
    /// that makes it fail: check only `workstreams.workstreams.contains`
    /// in the `.lastClosed` arm - `reopenTarget()` moves from
    /// `.firstByOrdinal(w2)` to `.lastClosed(w1)`.
    @Test func aLastClosedWorkstreamThatAnotherOpenWindowHasSinceTakenFallsThroughToTheNextArm() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w1) == a, "premise: A hosts W1")
        workspace.windows.noteWindowWillClose(a)
        try #require(workspace.windows.lastClosedHostedWorkstreamID == w1, "premise: W1 is the last-closed record")
        let b = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w1) == b, "premise: B's adoption restored W1 through the last-closed arm")
        try #require(workspace.windows.lastClosedHostedWorkstreamID == w1, "premise: the record survives the reopen (plan row F9 guards it only against deletion)")
        try #require(workspace.workstreams.workstreams.contains(where: { $0.id == w1 }), "premise: W1 still exists, so F9's own guard passes it")

        let target = workspace.reopenTarget()

        #expect(target != .lastClosed(w1), "the last-closed arm named a workstream an open window is showing")
        #expect(target == .firstByOrdinal(w2), "the positive: the arm fell through to the first workstream hosted by no open window")

        let c = F.adoptWindow(workspace)
        #expect(workspace.windows.hostedWorkstreams(in: c) == [w2])
        #expect(workspace.windows.window(hosting: w1) == b, "a third window took W1 from B")
    }

    /// **T-A2-7c, row A2-R4: the canary, and the other half of the pair.**
    /// Close the only window while its pane runs, then Cmd-N: the
    /// `.lastClosed` arm fires exactly as before, the new window hosts the
    /// workstream, presents the last focused pane, and the `PaneSession`
    /// is the same object with its child still running and never
    /// signalled - the behaviour the user's manual pass found working and
    /// that A2-2 must not break. **Declared characterisation row, green
    /// before and after A2-2 by design**: the exclusion is vacuous here
    /// because `WindowRegistry.closeWindow` unhosts before it records
    /// last-closed, so at reopen time W1 is hosted by nobody. Production
    /// edit that makes it fail: exclude any workstream that was EVER
    /// hosted, even after close unhosts it - `reopenTarget()` moves
    /// from `.lastClosed(w1)` to `.emptyWindow` and B hosts nothing; or
    /// record `lastClosedHostedWorkstreamID` BEFORE unhosting and read the
    /// exclusion from a stale snapshot.
    @Test func closingTheOnlyWindowThenOpeningANewOneStillRestoresTheWorkstreamAndItsLiveSession() throws {
        let store = FakeWindowStore()
        let workspace = try F.makeWorkspace(windowStore: store)
        let w1 = try F.createWorkstream(workspace, "One")
        let a = F.adoptWindow(workspace, key: true)
        try #require(workspace.windows.window(hosting: w1) == a, "premise: A hosts W1")
        try #require(store.hosting == [w1: a], "premise: the initial host was persisted")
        try #require(workspace.takeWindowsToRestoreAtLaunch().isEmpty, "premise: launch restore completed before the Dock-style reopen")
        let session = try F.openRunningPane(workspace, "Live", in: w1, select: true)
        let fake = try F.port(for: session)
        try #require(workspace.presentedPane(inWindow: a)?.id == session.id, "premise: A presents the pane")

        workspace.windows.noteWindowWillClose(a)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: zero windows")
        try #require(workspace.windows.window(hosting: w1) == nil, "premise: the close unhosted W1 before recording it")
        try #require(store.hosting.isEmpty, "premise: the ordinary close persisted the unhost")
        try #require(workspace.windows.lastClosedHostedWorkstreamID == w1)
        try #require(session.state == .running, "premise: the child outlived the window (property S3.2)")

        #expect(workspace.reopenTarget() == .lastClosed(w1), "the canary: the exclusion over-reached into the reopen case")

        let b = F.adoptWindow(workspace)
        #expect(workspace.windows.hostedWorkstreams(in: b) == [w1], "the reopened window did not get the last-closed workstream back")
        #expect(b == a, "the Dock-style reopen did not reuse the sole saved row")
        #expect(store.hosting == [w1: b])
        let reloaded = WindowRegistry(store: store)
        reloaded.load()
        #expect(reloaded.hosting == [w1: b])
        #expect(workspace.presentedPane(inWindow: b)?.id == session.id, "the reopened window does not present the last focused pane")
        #expect(workspace.sessionForTesting(id: session.id) === session, "the session was rebuilt rather than restored")
        #expect(session.state == .running)
        #expect(fake.isRunning, "the child died across the close-and-reopen")
        #expect(fake.signals.isEmpty, "the child was signalled across the close-and-reopen")
        #expect(workspace.takeWindowsToRestoreAtLaunch().isEmpty, "the Dock-style reopen rearmed launch restore")
    }

    /// **T-A2-7d, row A2-R5 (the pure-function case).** With every
    /// workstream hosted by an open window, `reopenTarget()` is
    /// `.emptyWindow`, and the rail's AM-6 copy for that window is "No
    /// workstreams in this window." rather than a claim that none exist.
    /// Production edit that makes it fail: delete the exclusion -
    /// `reopenTarget()` moves from `.emptyWindow` to `.firstByOrdinal(w1)`.
    @Test func withEveryWorkstreamOnScreenTheReopenTargetIsAnEmptyWindowAndTheRailSaysSo() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w1) == a, "premise: the only workstream is on screen in A")
        try #require(workspace.workstreams.workstreams.count == 1)

        #expect(workspace.reopenTarget() == .emptyWindow, "the chooser named a workstream an open window is showing")
        #expect(WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: workspace.workstreams.workstreams.count) == "No workstreams in this window.")
    }

    /// **T-A2-7e, the `.oldestNeedsYou` arm's own exclusion case.** Two
    /// raised panes: the OLDER raise is in W2, which an open window is
    /// showing; the younger is in W1, hosted nowhere. The arm skips the
    /// hosted-oldest and names W1 - the arm itself still fires (the
    /// positive: not `.firstByOrdinal`), but only over workstreams no open
    /// window shows. No window is ever closed, so the `.lastClosed` arm
    /// cannot mask this one. Production edit that makes it fail: filter
    /// only the `.lastClosed` and `.firstByOrdinal` arms and leave
    /// `.oldestNeedsYou` unfiltered - the result moves from
    /// `.oldestNeedsYou(w1)` to `.oldestNeedsYou(w2)`.
    @Test func theOldestNeedsYouArmSkipsAWorkstreamAnOpenWindowIsShowing() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        let a = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w1) == a, "premise: A hosts W1 after adoption")
        workspace.windows.host(workstream: w2, in: a)
        let inFirst = try F.openRunningPane(workspace, "F", in: w1)
        let inSecond = try F.openRunningPane(workspace, "S", in: w2)
        workspace.windows.host(workstream: w1, in: nil)
        try #require(workspace.windows.window(hosting: w1) == nil, "premise: W1 is hosted nowhere")
        try #require(workspace.windows.window(hosting: w2) == a, "premise: W2 is on screen in A")
        try #require(workspace.windows.lastClosedHostedWorkstreamID == nil, "premise: nothing was closed, so the first arm cannot fire")
        let earlier = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try F.raise(inSecond, promptID: "p1", at: earlier)
        try F.raise(inFirst, promptID: "p2", at: earlier.addingTimeInterval(10))
        let secondSince = try #require(inSecond.attentionSignal.needsYouSince)
        let firstSince = try #require(inFirst.attentionSignal.needsYouSince)
        try #require(secondSince < firstSince, "premise: the on-screen workstream's raise is the older one")

        let target = workspace.reopenTarget()

        #expect(target != .oldestNeedsYou(w2), "the oldest-needs-you arm named a workstream an open window is showing")
        #expect(target == .oldestNeedsYou(w1), "the positive: the arm still fires, over the unhosted raise")
    }
}
