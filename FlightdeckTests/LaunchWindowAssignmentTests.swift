import Foundation
import Testing
@testable import Flightdeck

/// Relaunch decisions through the same synchronous adoption/take entry points
/// as ConsoleWindowRootView. No NSWindow, bootstrap, observers or real child.
@MainActor
@Suite("Launch window assignments")
struct LaunchWindowAssignmentTests {
    private typealias F = PerWindowWorkspaceFixture

    private struct Saved {
        let store: FakeWindowStore
        let workstreams: FakeWorkstreamStore
        let workspace: PaneWorkspace
        let empty: WindowID
        let obsidianWindow: WindowID
        let flightWindow: WindowID
        let flight: WorkstreamID
        let obsidian: WorkstreamID
        let expected: [WorkstreamID: WindowID]
    }

    /// Workstream order deliberately differs from window order. Selection
    /// lies on the empty row; the lowest actual hosted row has no selection.
    private func saved() throws -> Saved {
        let store = FakeWindowStore()
        let workstreams = FakeWorkstreamStore()
        let flight = try workstreams.createWorkstream(name: "Flight Deck").id
        let obsidian = try workstreams.createWorkstream(name: "Obsidian").id
        let one = try workstreams.createWorkstream(name: "Companion One").id
        let two = try workstreams.createWorkstream(name: "Companion Two").id
        let three = try workstreams.createWorkstream(name: "Companion Three").id
        let four = try workstreams.createWorkstream(name: "Companion Four").id
        let five = try workstreams.createWorkstream(name: "Companion Five").id
        let six = try workstreams.createWorkstream(name: "Companion Six").id
        // Insertion order 2, 0, 1 must not become adoption order.
        let flightWindow = store.seedWindow(ordinal: 2, selectedWorkstreamId: flight).id
        let empty = store.seedWindow(ordinal: 0, selectedWorkstreamId: flight).id
        let obsidianWindow = store.seedWindow(ordinal: 1).id
        let expected: [WorkstreamID: WindowID] = [
            flight: flightWindow, obsidian: obsidianWindow,
            one: flightWindow, two: flightWindow, three: flightWindow,
            four: flightWindow, five: flightWindow, six: flightWindow
        ]
        for (workstream, window) in expected {
            store.seedHosting(workstream: workstream, in: window)
        }
        let workspace = try F.makeWorkspace(windowStore: store, workstreamStore: workstreams)
        workspace.loadPersistedState()
        try #require(workspace.windows.windows.map(\.id) == [empty, obsidianWindow, flightWindow])
        try #require(workspace.workstreams.workstreams.first?.id == flight)
        try #require(workspace.windows.hosting == expected)
        try #require(store.hosting == expected)
        try #require(workspace.windows.hostedWorkstreams(in: empty).isEmpty)
        try #require(workspace.windows.windows.first(where: { $0.id == empty })?.selectedWorkstreamId == flight)
        try #require(workspace.windows.windows.first(where: { $0.id == obsidianWindow })?.selectedWorkstreamId == nil)
        try #require(workspace.windows.openWindowIDs.isEmpty)
        try #require(workspace.pendingWindowOpen == nil)
        return Saved(store: store, workstreams: workstreams, workspace: workspace,
                     empty: empty, obsidianWindow: obsidianWindow, flightWindow: flightWindow,
                     flight: flight, obsidian: obsidian, expected: expected)
    }

    private func expectHosting(_ workspace: PaneWorkspace, store: FakeWindowStore,
                               expected: [WorkstreamID: WindowID]) {
        #expect(workspace.windows.hosting == expected)
        #expect(store.hosting == expected)
        let reloaded = WindowRegistry(store: store)
        reloaded.load()
        #expect(reloaded.loadFailure == nil)
        #expect(reloaded.hosting == expected)
    }

    /// R1, RED: disable hosted-first fallback in PaneWorkspace.adoptWindow
    /// or WindowRegistry.adoptPresented. Row 0 replaces row 1 as initial ID;
    /// the original combined defect also moves Flight Deck from row 2 to 0.
    @Test func ordinaryLaunchSkipsEmptySavedRowsAndPreservesEveryAssignment() throws {
        let f = try saved()
        // Exercise the actual quit preservation before constructing a new process.
        for id in [f.empty, f.obsidianWindow, f.flightWindow] {
            try #require(f.workspace.windows.adoptPresented(id) == id)
        }
        f.workspace.prepareForApplicationQuit()
        for id in [f.empty, f.obsidianWindow, f.flightWindow] {
            f.workspace.windows.noteWindowWillClose(id)
        }
        try #require(f.store.hosting == f.expected, "premise: quit retained all eight assignments")
        let relaunched = try F.makeWorkspace(windowStore: f.store, workstreamStore: f.workstreams)
        let hostWrites = f.store.hostCallCount
        let createWrites = f.store.createWindowCallCount

        let initial = relaunched.adoptWindow(presented: nil)
        #expect(initial == f.obsidianWindow, "ordinary launch must skip the stale-cursor empty row 0")
        expectHosting(relaunched, store: f.store, expected: f.expected)
        let restore = relaunched.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.flightWindow], "only saved hosted row 2 remains to restore")
        for id in restore {
            #expect(relaunched.adoptWindow(presented: id) == id)
        }
        #expect(relaunched.windows.openWindowIDs == [f.obsidianWindow, f.flightWindow])
        #expect(relaunched.windows.openWindowIDs.count == 2)
        #expect(!relaunched.windows.openWindowIDs.contains(f.empty))
        #expect(Set(relaunched.windows.hostedWorkstreams(in: f.flightWindow)).count == 7)
        expectHosting(relaunched, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
        #expect(f.store.createWindowCallCount == createWrites)
    }

    /// R2, RED: restore the first-by-ordinal arm's open-only exclusion in
    /// PaneWorkspace.reopenTarget. Flight Deck moves from saved row 2 to 0.
    @Test func validEmptyPresentedWindowCannotTakeAWorkstreamReservedForRestore() throws {
        let f = try saved()
        let hostWrites = f.store.hostCallCount
        try #require(f.workspace.windows.window(hosting: f.flight) == f.flightWindow)
        try #require(f.workspace.windows.lastClosedHostedWorkstreamID == nil)
        try #require(f.workspace.panes.isEmpty, "premise: no attention candidate masks the ordinal arm")

        #expect(f.workspace.adoptWindow(presented: f.empty) == f.empty)
        #expect(f.workspace.windows.hostedWorkstreams(in: f.empty).isEmpty)
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.obsidianWindow, f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
    }

    /// R3, RED: restore the needs-you arm's open-only exclusion in
    /// PaneWorkspace.reopenTarget. The raised saved host wins over the free ID.
    @Test func needsYouInAnUnopenedSavedWindowDoesNotOverrideAnUnhostedChoice() throws {
        let f = try saved()
        // No open window exists, so createWorkstream cannot auto-host this ID.
        let free = try F.createWorkstream(f.workspace, "Free")
        // Seed detached geometry without adopting the reserved saved window.
        f.workspace.contentSizeDidChange(windowID: f.flightWindow, size: CGSize(width: 800, height: 600))
        let raised = try F.openRunningPane(f.workspace, "Raised", in: f.flight)
        try F.raise(raised, promptID: "reserved-at-launch", at: Date(timeIntervalSinceReferenceDate: 800_000_000))
        try #require(raised.attention == .needsYou)
        try #require(raised.attentionSignal.needsYouSince != nil)
        try #require(f.workspace.windows.openWindowIDs.isEmpty, "premise: geometry and the raised fake pane leave saved windows unopened")
        try #require(f.workspace.windows.window(hosting: f.flight) == f.flightWindow)
        try #require(f.workspace.windows.window(hosting: free) == nil)
        try #require(f.workspace.pendingWindowOpen == nil)
        let hostWrites = f.store.hostCallCount
        var expected = f.expected
        expected[free] = f.empty // Independent fixture expectation: only the free ID gains a host.

        #expect(f.workspace.adoptWindow(presented: f.empty) == f.empty)
        #expect(f.workspace.windows.hostedWorkstreams(in: f.empty) == [free])
        #expect(raised.attention == .needsYou)
        expectHosting(f.workspace, store: f.store, expected: expected)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.obsidianWindow, f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        expectHosting(f.workspace, store: f.store, expected: expected)
        #expect(f.store.hostCallCount == hostWrites + 1)
    }

    /// R4, RED: disable the hosted preference on stale-ID fallback in
    /// WindowRegistry.adoptPresented. The old fallback returns empty row 0.
    @Test func stalePresentedIDAtLaunchUsesTheHostedFallback() throws {
        let f = try saved()
        let stale = WindowID()
        try #require(!f.store.windows.contains(where: { $0.id == stale }))
        let hostWrites = f.store.hostCallCount
        let createWrites = f.store.createWindowCallCount

        #expect(f.workspace.adoptWindow(presented: stale) == f.obsidianWindow)
        #expect(f.workspace.windows.openWindowIDs == [f.obsidianWindow])
        #expect(!f.store.windows.contains(where: { $0.id == stale }))
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        #expect(f.workspace.windows.openWindowIDs == [f.obsidianWindow, f.flightWindow])
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
        #expect(f.store.createWindowCallCount == createWrites)
    }

    /// R5, characterization: move hosted fallback before valid-ID validation
    /// in WindowRegistry.adoptPresented. Row 1 wrongly wins over presented 2.
    @Test func validPresentedIDWinsOverLaunchPreference() throws {
        let f = try saved()
        let hostWrites = f.store.hostCallCount

        #expect(f.workspace.adoptWindow(presented: f.flightWindow) == f.flightWindow)
        #expect(f.workspace.takeWindowsToRestoreAtLaunch() == [f.obsidianWindow])
        #expect(f.workspace.adoptWindow(presented: f.obsidianWindow) == f.obsidianWindow)
        #expect(f.workspace.windows.openWindowIDs == [f.obsidianWindow, f.flightWindow])
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
    }

    /// R6, RED on stealing, duplicate rejection characterized: remove the
    /// open-set guard in WindowRegistry.adoptPresented, or retain open-only
    /// ordinal exclusion in PaneWorkspace.reopenTarget. The second call must
    /// claim 0, leaving Flight Deck in unopened saved row 2.
    @Test func duplicatePresentedIDCannotReuseAnOpenRowOrStealItsAssignments() throws {
        let f = try saved()
        try #require(f.workspace.adoptWindow(presented: f.obsidianWindow) == f.obsidianWindow)
        try #require(f.workspace.windows.openWindowIDs == [f.obsidianWindow])
        let hostWrites = f.store.hostCallCount

        #expect(f.workspace.adoptWindow(presented: f.obsidianWindow) == f.empty)
        #expect(f.workspace.windows.openWindowIDs == [f.empty, f.obsidianWindow])
        #expect(f.workspace.windows.openWindowIDs.count == 2)
        #expect(f.workspace.windows.hostedWorkstreams(in: f.empty).isEmpty)
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
    }

    /// R7, characterization: bypass claimEmptyWindow for a pending empty
    /// request in PaneWorkspace.adoptWindow. The populated preferred row
    /// would win instead of empty row 0, and/or acquire a chooser pick.
    @Test func explicitEmptyRequestKeepsItsPrecedenceDuringLaunch() throws {
        let f = try saved()
        f.workspace.requestEmptyNewWindow()
        try #require(f.workspace.pendingWindowOpen?.isEmptyWindow == true)
        let hostWrites = f.store.hostCallCount

        #expect(f.workspace.adoptWindow(presented: f.flightWindow) == f.empty)
        #expect(f.workspace.windows.hostedWorkstreams(in: f.empty).isEmpty)
        #expect(f.workspace.pendingWindowOpen == nil)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.obsidianWindow, f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
        #expect(f.store.createWindowCallCount == 0)
    }

    /// R8, characterization: put the populated-row return before applying
    /// the pending request in PaneWorkspace.adoptWindow. The chosen later
    /// workstream stays in row 2 and row 1's selection is not changed.
    @Test func explicitWorkstreamRequestStillMovesAndSelectsItsRequestedWorkstream() throws {
        let f = try saved()
        // A later ordinal than all implicit picks, already saved in row 2.
        let requested = try F.createWorkstream(f.workspace, "Explicit Request")
        f.workspace.windows.host(workstream: requested, in: f.flightWindow)
        f.workspace.windows.setSelectedWorkstream(windowID: f.obsidianWindow, to: f.obsidian)
        f.workspace.openWorkstreamInNewWindow(requested)
        try #require(requested != f.flight && requested != f.obsidian)
        try #require(f.workspace.windows.window(hosting: requested) == f.flightWindow)
        try #require(f.workspace.pendingWindowOpen?.workstreamID == requested)
        try #require(f.workspace.windows.windows.first(where: { $0.id == f.obsidianWindow })?.selectedWorkstreamId == f.obsidian)
        let hostWrites = f.store.hostCallCount
        var expected = f.expected
        expected[requested] = f.obsidianWindow

        #expect(f.workspace.adoptWindow(presented: f.obsidianWindow) == f.obsidianWindow)
        #expect(Set(f.workspace.windows.hostedWorkstreams(in: f.obsidianWindow)) == [f.obsidian, requested])
        #expect(f.workspace.windows.windows.first(where: { $0.id == f.obsidianWindow })?.selectedWorkstreamId == requested)
        #expect(f.store.windows.first(where: { $0.id == f.obsidianWindow })?.selectedWorkstreamId == requested)
        #expect(f.workspace.pendingWindowOpen == nil)
        expectHosting(f.workspace, store: f.store, expected: expected)
        #expect(f.workspace.adoptWindow(presented: f.flightWindow) == f.flightWindow)
        #expect(f.workspace.pendingWindowOpen == nil)
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        expectHosting(f.workspace, store: f.store, expected: expected)
        #expect(f.store.hostCallCount == hostWrites + 1)
    }

    /// R9, characterization: suppress claimWindow's create fallback when
    /// hosted preference finds nothing. Empty launch must still open one row.
    @Test func emptyDatabaseStillOpensOneEmptyConsole() throws {
        let store = FakeWindowStore()
        let workspace = try F.makeWorkspace(windowStore: store)
        try #require(store.windows.isEmpty && store.hosting.isEmpty)

        let adopted = workspace.adoptWindow(presented: nil)
        #expect(workspace.windows.openWindowIDs == [adopted])
        #expect(store.windows.map(\.id) == [adopted])
        #expect(store.createWindowCallCount == 1)
        #expect(workspace.workstreams.workstreams.isEmpty)
        #expect(workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        #expect(workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        expectHosting(workspace, store: store, expected: [:])
        #expect(store.hostCallCount == 0)
    }

    /// R10, characterization: refuse all candidates in reopenTarget or skip
    /// claimWindow's empty-row fallback. The first free ID must occupy row 0.
    @Test func noSavedHostedWindowsStillUsesTheOrdinaryChooser() throws {
        let store = FakeWindowStore()
        let workstreams = FakeWorkstreamStore()
        let first = try workstreams.createWorkstream(name: "First").id
        let second = try workstreams.createWorkstream(name: "Second").id
        let later = store.seedWindow(ordinal: 1).id
        let earliest = store.seedWindow(ordinal: 0).id
        let workspace = try F.makeWorkspace(windowStore: store, workstreamStore: workstreams)
        try #require(first != second && earliest != later)
        try #require(store.hosting.isEmpty)

        #expect(workspace.adoptWindow(presented: nil) == earliest)
        #expect(workspace.windows.hostedWorkstreams(in: earliest) == [first])
        #expect(workspace.windows.window(hosting: second) == nil)
        #expect(workspace.windows.openWindowIDs == [earliest])
        #expect(workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        expectHosting(workspace, store: store, expected: [first: earliest])
        #expect(store.createWindowCallCount == 0)
        #expect(store.hostCallCount == 1)
    }

    /// R12, characterization: remove/reset hasTakenLaunchWindowRestore in
    /// PaneWorkspace. A repeated take before row 2 adopts would repeat row 2;
    /// closing the sole open window while restore is pending must not rearm
    /// hosted-first adoption or repeat the remaining saved row.
    @Test func restoreIsOneShotEvenWhenOtherScenesHaveNotAdoptedYet() throws {
        let f = try saved()
        try #require(f.workspace.adoptWindow(presented: f.obsidianWindow) == f.obsidianWindow)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.flightWindow])
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        // Close before the pending restored scene adopts: zero open windows
        // with row 2 still reserved distinguishes Dock reopen from launch.
        f.workspace.windows.noteWindowWillClose(f.obsidianWindow)
        try #require(f.workspace.windows.openWindowIDs.isEmpty)
        try #require(f.workspace.windows.window(hosting: f.flight) == f.flightWindow)
        #expect(f.workspace.adoptWindow(presented: nil) == f.empty)
        #expect(f.workspace.windows.hostedWorkstreams(in: f.empty) == [f.obsidian])
        var afterDock = f.expected
        afterDock[f.obsidian] = f.empty
        expectHosting(f.workspace, store: f.store, expected: afterDock)
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)
        #expect(f.workspace.adoptWindow(presented: f.flightWindow) == f.flightWindow)
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)

        f.workspace.windows.noteWindowWillClose(f.empty)
        f.workspace.windows.noteWindowWillClose(f.flightWindow)
        try #require(f.workspace.windows.openWindowIDs.isEmpty)
        try #require(f.store.hosting.isEmpty)
        let reopened = f.workspace.adoptWindow(presented: nil)
        #expect(reopened == f.empty, "a zero-open Dock adoption must not rearm hosted-first launch preference")
        #expect(f.workspace.windows.hostedWorkstreams(in: reopened) == [f.flight])
        expectHosting(f.workspace, store: f.store, expected: [f.flight: f.empty])
        #expect(f.workspace.takeWindowsToRestoreAtLaunch().isEmpty)
    }

    /// R13, RED for launch fallback, rename characterized: key hosted-first
    /// eligibility on display name or selectedWorkstreamId instead of actual
    /// hosting. Swapping names cannot turn stale-cursor row 0 into a host.
    @Test func currentHostingRatherThanNameOrSelectionDeterminesLaunchEligibility() throws {
        let f = try saved()
        f.workspace.renameWorkstream(id: f.flight, to: "Obsidian")
        f.workspace.renameWorkstream(id: f.obsidian, to: "Flight Deck")
        try #require(f.workspace.workstreams.workstreams.first(where: { $0.id == f.flight })?.name == "Obsidian")
        try #require(f.workspace.workstreams.workstreams.first(where: { $0.id == f.obsidian })?.name == "Flight Deck")
        try #require(f.workspace.windows.hosting == f.expected)
        let hostWrites = f.store.hostCallCount

        #expect(f.workspace.adoptWindow(presented: nil) == f.obsidianWindow)
        let restore = f.workspace.takeWindowsToRestoreAtLaunch()
        #expect(restore == [f.flightWindow])
        for id in restore { #expect(f.workspace.adoptWindow(presented: id) == id) }
        expectHosting(f.workspace, store: f.store, expected: f.expected)
        #expect(f.store.hostCallCount == hostWrites)
    }

    /// R13 close/delete characterizations: drop the closed guard from the
    /// ordinal arm for close; skip windows.host(workstream:in: nil) in
    /// PaneWorkspace.deleteWorkstream for delete (the persisted-unhost
    /// assertion fails rather than relying on FakeWindowStore's cascade).
    /// Both must still permit the free workstream, with real workspace
    /// removal APIs clearing persisted hosting rather than a fake cascade.
    @Test(arguments: [false, true])
    func removedWorkstreamIsNotImplicitlyRecreated(delete: Bool) throws {
        let store = FakeWindowStore()
        let workstreams = FakeWorkstreamStore()
        let removed = try workstreams.createWorkstream(name: "Removed").id
        let free = try workstreams.createWorkstream(name: "Free").id
        let reserved = try workstreams.createWorkstream(name: "Reserved").id
        let empty = store.seedWindow(ordinal: 0, selectedWorkstreamId: removed).id
        let hosted = store.seedWindow(ordinal: 1, selectedWorkstreamId: reserved).id
        store.seedHosting(workstream: removed, in: hosted)
        store.seedHosting(workstream: reserved, in: hosted)
        let workspace = try F.makeWorkspace(windowStore: store, workstreamStore: workstreams)
        try #require(workspace.adoptWindow(presented: hosted) == hosted)
        try #require(workspace.windows.hostedWorkstreams(in: empty).isEmpty)
        try #require(workspace.windows.window(hosting: removed) == hosted)
        if delete {
            workspace.deleteWorkstream(id: removed)
            try #require(!workspace.workstreams.workstreams.contains(where: { $0.id == removed }))
        } else {
            try #require(workspace.closeWorkstream(removed, inWindow: hosted, stoppingActivePanes: false) == .closed(stoppedPaneCount: 0))
            try #require(workspace.workstreams.workstreams.contains(where: { $0.id == removed }))
            try #require(workspace.windows.isClosed(removed))
            try #require(store.closedWorkstreams.contains(removed))
        }
        try #require(workspace.windows.window(hosting: removed) == nil)
        try #require(store.hosting[removed] == nil, "premise: actual workspace removal persisted the unhost")
        try #require(workspace.windows.window(hosting: free) == nil)

        #expect(workspace.adoptWindow(presented: empty) == empty)
        #expect(workspace.windows.hostedWorkstreams(in: empty) == [free])
        #expect(workspace.windows.window(hosting: removed) == nil)
        #expect(workspace.workstreams.workstreams.contains(where: { $0.id == removed }) == !delete)
        expectHosting(workspace, store: store, expected: [free: empty, reserved: hosted])
        #expect(workspace.takeWindowsToRestoreAtLaunch().isEmpty)
    }
}
