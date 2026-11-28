import AppKit
import Foundation
import Observation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 1, the `PaneWorkspace` half: the window-scoped selection
/// repair on close (AM-1 point 3 and AM-9; properties AM-P3 and AM-P17;
/// rows AM-R3, AM-R4), adoption against loaded state (AM-3, AM-7;
/// properties AM-P7 and AM-P15; rows AM-R9, AM-R10), the raise decision and
/// the frontmost-window targeting (AM-4; properties AM-P8 and AM-P9's
/// runnable companion; rows AM-R11, AM-R12, AM-R18), the `dischargeForWindow`
/// activity guard (row AM-R14), the per-window presented workstream (AM-5;
/// properties AM-P11 and AM-P12; row AM-R8), and the created verb (AM-6;
/// property AM-P13; rows AM-R6, AM-R7).
///
/// Fixture recipe copied from `PaneWorkspaceWindowTests` (which keeps its
/// helpers private): every pane through `openPane`, windows through
/// `claimWindow()`/`host(...)` in production's order, raises through
/// `applyHookEvent` directly (never the router - the real notifier would
/// post under the test host when the app is inactive or no window is
/// open). **The fixture-premise trap, restated for this amendment:** a
/// window claimed here is NOT `adopt(_:as:)`-ed against an `NSWindow`, so
/// AM-2's keyness seed does not run, and `keyWindowID` stays `nil` unless a
/// test sets it. Every negative discharge test below carries a positive
/// control in the same body.
///
/// `@MainActor` explicitly: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is
/// set on the app target only.
@MainActor
@Suite("PaneWorkspace windows (P5.3 Amendment 1)")
struct PaneWorkspaceAmendmentTests {

    // MARK: - Fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.window-amendment-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-window-amendment-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func makeDerivedDataRootOverride() -> URL {
        TestScratch.root
            .appendingPathComponent("flightdeck-window-amendment-tests-derived-\(UUID().uuidString)", isDirectory: true)
    }

    /// Both stores are optional PARAMETERS, never default values (the
    /// main-actor default-argument trap every fixture in this suite
    /// documents). A test that seeds persisted state passes its own.
    private func makeWorkspace(windowStore: FakeWindowStore? = nil, workstreamStore: FakeWorkstreamStore? = nil) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: windowStore ?? FakeWindowStore()
        )
    }

    private func createWorkstream(_ workspace: PaneWorkspace, _ name: String) throws -> WorkstreamID {
        try #require(workspace.createWorkstream(name: name), "createWorkstream returned nil on a fresh in-memory workspace").id
    }

    /// The state production presents for one window on screen: claimed,
    /// hosting `workstreams`, laid out once, and - when `key` - the key
    /// window. Never `adopt(_:as:)`: see the header.
    @discardableResult
    private func openWindow(_ workspace: PaneWorkspace, hosting workstreams: [WorkstreamID], size: CGSize = CGSize(width: 800, height: 600), key: Bool = false) -> WindowID {
        let window = workspace.windows.claimWindow()
        for workstream in workstreams {
            workspace.windows.host(workstream: workstream, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: size)
        if key {
            workspace.windows.noteWindowBecameKey(window)
        }
        return window
    }

    private func openRunningPane(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, select: Bool = false) throws -> PaneSession {
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: name, workstreamID: workstream, select: select)
        try #require(session.state == .running, "fixture premise: \(name) did not reach .running against its fake port")
        return session
    }

    /// Direct, never through the router - see the header comment.
    private func raise(_ session: PaneSession, promptID: String) throws {
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: promptID))
        try #require(session.attention == .needsYou, "fixture premise: the raise on \(session.displayName) did not take")
    }

    /// Appends a label each time an observed property is ABOUT to change
    /// (`withObservationTracking`'s `onChange` fires synchronously on the
    /// mutating actor, once per registration), so two registrations give
    /// the ORDER of two writes, not merely that both happened.
    @MainActor
    private final class OrderRecorder {
        private(set) var events: [String] = []
        func record(_ event: String) { events.append(event) }
    }

    // MARK: - AM-P3 / AM-R3: the selection repair on close is window-scoped

    /// **T-AM3, property AM-P3, row AM-R3.** Two windows: A (key) hosts
    /// workstream One with panes p1, p2; B hosts Two with p3, p4. The
    /// global `panes` array is deliberately opened INTERLEAVED (p3, p1, p2,
    /// p4) so p2's global neighbour is a pane in B in both directions.
    /// Closing p2 (A's presented pane) moves A to p1, never to a pane in B.
    /// Positive control in the same body: closing p1 as well leaves the
    /// selection `nil`, never a pane in B, so "it happened to pick a pane in
    /// A" cannot pass for "it is scoped to A". Panes are opened and hosted
    /// in production's order; no index is pre-set (the P4a B2 lesson).
    /// Production edit that makes it fail: restore `closePane`'s repair to
    /// index into the global `panes` array - the state at `f93d985`:
    /// `selectedPaneID` reads `p4` after the first close (global index 2
    /// into `[p3, p1, p4]`) and `p3` or `p4` after the second.
    @Test func closingTheWindowsPresentedPaneMovesToANeighbourInTheSameWindowNeverAcrossAWindowBoundary() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one], key: true)
        let b = openWindow(workspace, hosting: [two])
        let p3 = try openRunningPane(workspace, "P3", in: two)
        let p1 = try openRunningPane(workspace, "P1", in: one)
        let p2 = try openRunningPane(workspace, "P2", in: one)
        let p4 = try openRunningPane(workspace, "P4", in: two)
        try #require(workspace.panes.map(\.id) == [p3.id, p1.id, p2.id, p4.id], "premise: the global list interleaves the two windows")
        try #require(workspace.visiblePanes(inWindow: a).map(\.id) == [p1.id, p2.id], "premise: A shows p1, p2")
        try #require(workspace.visiblePanes(inWindow: b).map(\.id) == [p3.id, p4.id], "premise: B shows p3, p4")
        workspace.selectPane(id: p2.id)
        try #require(workspace.selectedPaneID == p2.id)

        workspace.closePane(id: p2.id)

        #expect(workspace.selectedPaneID == p1.id, "closing p2 in window A selected \(String(describing: workspace.selectedPaneID)) rather than p1, the neighbour in A")
        #expect(workspace.selectedPaneID != p3.id && workspace.selectedPaneID != p4.id, "the selection repair crossed into window B")

        // Positive control: with no pane left in A, nothing is selected.
        workspace.closePane(id: p1.id)
        #expect(workspace.selectedPaneID == nil, "with A empty the repair selected \(String(describing: workspace.selectedPaneID)), a pane in B")
        #expect(workspace.panes.map(\.id) == [p3.id, p4.id], "B's panes were disturbed by closes in A")
    }

    /// **T-AM3b, row AM-R4 (the range guard, two values combining past
    /// it).** A hosts One with p1, p2 opened FIRST; B hosts Two with p3, p4
    /// opened after, so the global array is `[p1, p2, p3, p4]`. Closing p2,
    /// the LAST pane of A's list: its pre-removal index in A's list is
    /// `count - 1` (1); after removal that index is `count` of the shorter
    /// list (one past the end of `[p1]`) while still a valid index into the
    /// global array (`[p1, p3, p4][1] == p3`). The result must be p1, the
    /// preceding pane in A - never an index-out-of-range and never a pane
    /// in B. Production edit that makes it fail: index the global array
    /// with the window-list index (reads `p3`); reuse the pre-removal
    /// window index against the post-removal window list without a clamp
    /// (a trap).
    @Test func closingTheLastPaneOfAWindowClampsWithinThatWindowsListNotTheGlobalOne() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one], key: true)
        let b = openWindow(workspace, hosting: [two])
        let p1 = try openRunningPane(workspace, "P1", in: one)
        let p2 = try openRunningPane(workspace, "P2", in: one)
        let p3 = try openRunningPane(workspace, "P3", in: two)
        let p4 = try openRunningPane(workspace, "P4", in: two)
        try #require(workspace.panes.map(\.id) == [p1.id, p2.id, p3.id, p4.id], "premise: the global array holds four")
        try #require(workspace.visiblePanes(inWindow: a).map(\.id) == [p1.id, p2.id])
        try #require(workspace.visiblePanes(inWindow: b).map(\.id) == [p3.id, p4.id])
        workspace.selectPane(id: p2.id)
        try #require(workspace.selectedPaneID == p2.id, "premise: p2, the last pane in A, is selected")

        workspace.closePane(id: p2.id)

        #expect(workspace.selectedPaneID == p1.id, "closing the last pane of A selected \(String(describing: workspace.selectedPaneID)) rather than the preceding pane in A")
        #expect(workspace.panes.count == 3, "the global array still holds the other three")
    }

    // MARK: - AM-P17 / AM-R3: a closed pane is forgotten by its workstream's memory

    /// **T-AM17, property AM-P17.** One window, one workstream, p1 and p2;
    /// select p2, close p2: the workstream's memory reads p1, the neighbour
    /// (this case is green at `f93d985` too, because the neighbour repair
    /// already routes through `setSelectedPaneID`, which writes the memory
    /// - recorded rather than claimed as a red). Then close p1: with no
    /// pane left in the workstream the memory reads `nil`, never the dead
    /// `p1` - at `f93d985` the `setSelectedPaneID(nil)` early return leaves
    /// it at `p1`. Read through `windows.selectedPane(inWorkstream:)`, the path
    /// `presentedPane(inWindow:)` itself reads (P5.3 Amendment 2 deleted the
    /// `PaneWorkspace` forwarder of the same name, which only tests called).
    /// Production edit that makes it fail:
    /// delete the `windows.setSelectedPane(inWorkstream:to:)` call from
    /// `closePane` (the second assertion reads `p1`).
    @Test func closingTheLastPaneOfAWorkstreamClearsItsMemoryRatherThanLeavingADeadID() throws {
        let workspace = try makeWorkspace()
        let ws = try createWorkstream(workspace, "W")
        _ = openWindow(workspace, hosting: [ws], key: true)
        let p1 = try openRunningPane(workspace, "P1", in: ws)
        let p2 = try openRunningPane(workspace, "P2", in: ws)
        workspace.selectPane(id: p2.id)
        try #require(workspace.windows.selectedPane(inWorkstream: ws) == p2.id, "premise: the memory holds p2")

        workspace.closePane(id: p2.id)
        #expect(workspace.windows.selectedPane(inWorkstream: ws) == p1.id, "the memory did not move to the neighbour")

        workspace.closePane(id: p1.id)
        #expect(workspace.windows.selectedPane(inWorkstream: ws) == nil, "the workstream still remembers a pane that has been closed: \(String(describing: workspace.windows.selectedPane(inWorkstream: ws)))")
        #expect(workspace.selectedPaneID == nil)
    }

    /// **T-AM17, the cross-workstream case.** One window hosting One (p1)
    /// and Two (q1). Select q1, close q1: the window moves to p1 (in One),
    /// and Two's memory must read `nil` - not the dead `q1`, which is what
    /// `f93d985` leaves there because the replacement's `setSelectedPaneID`
    /// writes One's memory, not Two's. Production edit that makes it fail:
    /// the same as above (reads `q1`).
    @Test func closingAWorkstreamsOnlyPaneClearsThatWorkstreamsMemoryEvenWhenTheWindowMovesToAnotherWorkstream() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let w = openWindow(workspace, hosting: [one, two], key: true)
        let p1 = try openRunningPane(workspace, "P1", in: one)
        let q1 = try openRunningPane(workspace, "Q1", in: two)
        workspace.selectPane(id: q1.id)
        try #require(workspace.windows.selectedPane(inWorkstream: two) == q1.id, "premise: Two remembers q1")
        try #require(workspace.presentedPane(inWindow: w)?.id == q1.id)

        workspace.closePane(id: q1.id)

        #expect(workspace.windows.selectedPane(inWorkstream: two) == nil, "Two still remembers a closed pane: \(String(describing: workspace.windows.selectedPane(inWorkstream: two)))")
        #expect(workspace.selectedPaneID == p1.id, "the window did not move to the remaining pane in the same window")
        #expect(workspace.windows.selectedPane(inWorkstream: one) == p1.id)
    }

    // MARK: - AM-P7 / AM-R10: adoption never runs against unloaded state

    /// **T-AM7, property AM-P7, row AM-R10 (the dangerous ordering only).**
    /// A persisted `window` row (ordinal 0) hosting a persisted workstream,
    /// both seeded into the stores; construct the workspace; call
    /// `adoptWindow(presented: nil)` and NEVER `bootstrap()` - this IS
    /// `ConsoleWindowRootView.task`'s own call, not a model of it, made
    /// before the launch method has run. The adoption claims the persisted
    /// row (not a fresh one), creates no row, and finds the persisted
    /// hosting. The safe ordering is every existing test that bootstraps
    /// first, deliberately not rebuilt here. Production edit that makes it
    /// fail: delete `loadPersistedState()` from `adoptWindow(presented:)`
    /// (the state at `f93d985`: `adopted` is a freshly minted id,
    /// `createWindowCallCount` reads 1, the store holds 2 rows, the
    /// registry's list holds only the fresh row, the hosting reads `[]`,
    /// and the workstream registry is still empty).
    @Test func adoptingBeforeTheLaunchBootstrapClaimsThePersistedRowAndItsHosting() throws {
        let windowStore = FakeWindowStore()
        let workstreamStore = FakeWorkstreamStore()
        let seeded = try workstreamStore.createWorkstream(name: "Seeded")
        let persisted = windowStore.seedWindow(ordinal: 0)
        windowStore.seedHosting(workstream: seeded.id, in: persisted.id)
        let workspace = try makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        try #require(workspace.windows.windows.isEmpty, "premise: nothing is loaded yet - bootstrap() is deliberately never called")
        try #require(workspace.workstreams.workstreams.isEmpty)
        try #require(windowStore.loadAllCallCount == 0)

        let adopted = workspace.adoptWindow(presented: nil)

        #expect(adopted == persisted.id, "adoption minted a fresh window instead of claiming the persisted row")
        #expect(windowStore.createWindowCallCount == 0, "adoption created a row while a persisted row was unclaimed")
        #expect(windowStore.windows.count == 1, "the window table grew by one row on this launch")
        #expect(workspace.windows.windows.map(\.id) == [persisted.id], "the registry's list does not hold exactly the persisted row")
        #expect(workspace.windows.hostedWorkstreams(in: adopted) == [seeded.id], "the persisted hosting was not found at adoption")
        #expect(workspace.workstreams.workstreams.map(\.id) == [seeded.id], "the adoption decision ran against an unloaded workstream registry")
        #expect(windowStore.loadAllCallCount == 1)
    }

    /// **Row AM-R9, the idempotence half.** Exactly one `load()` per
    /// process regardless of order: adopt then explicit
    /// `loadPersistedState()` then `bootstrap()` loads once; bootstrap then
    /// adopt (a second workspace) loads once. Both stores' counters are
    /// asserted, so a split that loads windows twice but workstreams once
    /// (or the reverse) fails. Production edit that makes it fail: drop the
    /// `hasLoadedPersistedState` guard (the counters read 2 or 3); drop the
    /// call from `adoptWindow` (the first counter reads 0 - the state at
    /// `f93d985`).
    @Test func persistedStateLoadsExactlyOnceAcrossAdoptionAndBootstrapInEitherOrder() throws {
        let windowStore = FakeWindowStore()
        let workstreamStore = FakeWorkstreamStore()
        let workspace = try makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)

        _ = workspace.adoptWindow(presented: nil)
        #expect(windowStore.loadAllCallCount == 1, "adoption did not load the window rows before deciding")
        #expect(workstreamStore.loadAllCallCount == 1, "adoption did not load the workstreams before deciding")

        workspace.loadPersistedState()
        #expect(windowStore.loadAllCallCount == 1, "a second loadPersistedState() reloaded")
        #expect(workstreamStore.loadAllCallCount == 1)

        workspace.bootstrap()
        #expect(windowStore.loadAllCallCount == 1, "bootstrap() after adoption reloaded the window rows")
        #expect(workstreamStore.loadAllCallCount == 1, "bootstrap() after adoption reloaded the workstreams")

        // The other order.
        let laterWindowStore = FakeWindowStore()
        let laterWorkstreamStore = FakeWorkstreamStore()
        let later = try makeWorkspace(windowStore: laterWindowStore, workstreamStore: laterWorkstreamStore)
        later.bootstrap()
        _ = later.adoptWindow(presented: nil)
        later.loadPersistedState()
        #expect(laterWindowStore.loadAllCallCount == 1, "adoption after bootstrap() reloaded the window rows")
        #expect(laterWorkstreamStore.loadAllCallCount == 1)
    }

    /// **Row AM-R9, the real row.** A window adopted against a store whose
    /// `createWindow` throws is an in-memory-only row (row C16). A `load()`
    /// running AFTER that adoption would wipe the row from `windows` while
    /// its id stayed in `openWindowIDs` - an open window with no row. With
    /// `loadPersistedState()` idempotent, the launch bootstrap that follows
    /// the adoption cannot load again, and the row survives. Production
    /// edit that makes it fail: let `bootstrap()` call `windows.load()`
    /// outside the guarded loader (the row list reads `[]` while the open
    /// set still holds the id - the state at `f93d985`).
    @Test func anInMemoryOnlyWindowAdoptedAgainstAThrowingStoreSurvivesTheLaunchBootstrapThatFollows() throws {
        let windowStore = FakeWindowStore()
        windowStore.createWindowError = StubStoreError("disk full")
        let workspace = try makeWorkspace(windowStore: windowStore)

        let adopted = workspace.adoptWindow(presented: nil)
        try #require(workspace.windows.openWindowIDs == [adopted], "premise: the window opened despite the throw (row C16)")
        try #require(workspace.windows.windows.map(\.id) == [adopted], "premise: an in-memory-only row exists for it")
        try #require(windowStore.windows.isEmpty, "premise: the store holds no row for it")

        workspace.bootstrap()

        #expect(workspace.windows.windows.map(\.id) == [adopted], "a load after adoption wiped the in-memory-only window row while its id stayed open")
        #expect(workspace.windows.openWindowIDs == [adopted])
    }

    // MARK: - AM-P15 / W30: the window table bounds simultaneously-open windows

    /// **T-AM15, property AM-P15.** Over a persisted row, without ever
    /// calling `bootstrap()`: adopt, close, adopt again. Every adoption is
    /// the persisted row; no row is ever created. Shares AM-P7's falsifier
    /// because it shares its cause. Production edit that makes it fail:
    /// delete `loadPersistedState()` from `adoptWindow(presented:)` (the
    /// first adoption creates a row it cannot see the persisted one beside
    /// - `createWindowCallCount` reads 1 and the store holds 2 rows; the
    /// amendment's own figures of 2 and 3 overstate this, since the second
    /// adoption reclaims the row the first created).
    @Test func adoptCloseAdoptWithoutBootstrapReusesThePersistedRowAndCreatesNone() throws {
        let windowStore = FakeWindowStore()
        let persisted = windowStore.seedWindow(ordinal: 0)
        let workspace = try makeWorkspace(windowStore: windowStore)

        let first = workspace.adoptWindow(presented: nil)
        workspace.windows.noteWindowWillClose(first)
        let second = workspace.adoptWindow(presented: nil)

        #expect(first == persisted.id, "the first adoption did not claim the persisted row")
        #expect(second == persisted.id, "the re-adoption did not reclaim the persisted row")
        #expect(windowStore.createWindowCallCount == 0, "an adoption created a row: \(windowStore.createWindowCallCount)")
        #expect(windowStore.windows.count == 1, "the window table holds \(windowStore.windows.count) rows for one window ever open at a time")
        #expect(workspace.windows.windows.count == 1)
        #expect(workspace.windows.openWindowIDs == [second])
    }

    // MARK: - AM-P8 / AM-R18: revealing a pane decides to raise its window, before selecting

    /// **T-AM8, property AM-P8, row AM-R18.** Two windows, A key; a
    /// needs-you pane in B's workstream. `revealPane(id:)` records the
    /// decision to raise B (`lastRaisedWindowID == b` - the DECISION, since
    /// AppKit's raise is unobservable on a headless runner) BEFORE it
    /// changes the selection: an `OrderRecorder` observing both properties
    /// reads `["raise", "select"]`, asserted as one sequence because two
    /// independent expectations pass under either order. No request is
    /// recorded. Positive control for property S3.14, in the same body:
    /// `selectPane(id:)` for a pane in B leaves `lastRaisedWindowID` `nil`
    /// (the plan's own T-W18 nomination, withdrawn because keyness could
    /// not see it, restated where it can). Production edit that makes it
    /// fail: delete the `windows.raiseWindow(...)` call from `revealPane`
    /// (`lastRaisedWindowID` reads `nil`; the sequence reads `["select"]`);
    /// select before raising (the sequence reverses); route `selectPane`
    /// through `revealPane` (the control reads `b`).
    @Test func revealingAPaneInAnotherWindowDecidesToRaiseThatWindowBeforeSelecting() throws {
        let workspace = try makeWorkspace()
        let wa = try createWorkstream(workspace, "A")
        let wb = try createWorkstream(workspace, "B")
        let a = openWindow(workspace, hosting: [wa], key: true)
        let b = openWindow(workspace, hosting: [wb])
        let paneA = try openRunningPane(workspace, "PA", in: wa, select: true)
        let paneB = try openRunningPane(workspace, "PB", in: wb)
        try raise(paneB, promptID: "p1")
        try #require(workspace.windows.keyWindowID == a)
        try #require(workspace.windows.lastRaisedWindowID == nil, "premise: nothing has been raised")

        // Positive control: the rail's own entry never raises.
        workspace.selectPane(id: paneB.id)
        #expect(workspace.selectedPaneID == paneB.id)
        #expect(workspace.windows.lastRaisedWindowID == nil, "selectPane decided to raise a window, which is revealPane's job")
        workspace.selectPane(id: paneA.id)
        try #require(workspace.selectedPaneID == paneA.id, "premise: back on A's pane so the reveal below changes the selection")

        let recorder = OrderRecorder()
        withObservationTracking {
            _ = workspace.windows.lastRaisedWindowID
        } onChange: {
            MainActor.assumeIsolated { recorder.record("raise") }
        }
        withObservationTracking {
            _ = workspace.selectedPaneID
        } onChange: {
            MainActor.assumeIsolated { recorder.record("select") }
        }

        workspace.revealPane(id: paneB.id)

        #expect(workspace.windows.lastRaisedWindowID == b, "revealing a pane in B did not decide to raise B: \(String(describing: workspace.windows.lastRaisedWindowID))")
        #expect(workspace.selectedPaneID == paneB.id)
        #expect(workspace.pendingWindowOpen == nil, "a request was recorded although B is open")
        #expect(recorder.events == ["raise", "select"], "the raise decision and the selection happened in the order \(recorder.events); raise must come first so a menu command issued next acts on a window the user can see")
    }

    /// **T-AM8b, row AM-R11 (the bug plan row W17's wording produced).** A
    /// notification tap arrives while the app is NOT frontmost: the key
    /// window has resigned and `isAppActive` is false, but the pane's
    /// window is open. Case 1, the pane's workstream is hosted in B: B is
    /// raised, the pane selected, NO request recorded, and nothing
    /// discharges (inactive). Case 2, the pane's workstream is hosted
    /// NOWHERE: it is hosted in the frontmost window (A, the last-keyed
    /// open window) and A raised - never a request, because a window
    /// exists to service it. Production edit that makes it fail: guard the
    /// host step on `keyWindowID == nil` rather than `frontmostWindowID ==
    /// nil` - the state at `f93d985` (case 2 records a request and hosts
    /// nothing).
    @Test func revealingWhileTheAppIsNotFrontmostRaisesTheOpenWindowRatherThanRecordingARequest() throws {
        let workspace = try makeWorkspace()
        let wa = try createWorkstream(workspace, "A")
        let wb = try createWorkstream(workspace, "B")
        let hidden = try createWorkstream(workspace, "Hidden")
        let a = openWindow(workspace, hosting: [wa], key: true)
        let b = openWindow(workspace, hosting: [wb])
        _ = try openRunningPane(workspace, "PA", in: wa, select: true)
        let paneB = try openRunningPane(workspace, "PB", in: wb)
        let paneHidden = try openRunningPane(workspace, "PH", in: hidden)
        // The workstream is shown nowhere: the window it was in went away
        // (row C4's state), the same unhost `PaneWorkspaceWindowTests` uses.
        workspace.windows.host(workstream: hidden, in: nil)
        try raise(paneB, promptID: "p1")
        try raise(paneHidden, promptID: "p2")
        // The app deactivates: AppKit resigns the key window and the
        // activation observer clears `isAppActive`.
        workspace.windows.noteWindowResignedKey(a)
        workspace.attention.isAppActive = false
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window while the app is in the background")
        try #require(workspace.windows.openWindowIDs == [a, b], "premise: both windows are still open")
        try #require(workspace.windows.window(hosting: hidden) == nil)

        // Case 1: hosted in an open, non-key window.
        workspace.revealPane(id: paneB.id)
        #expect(workspace.windows.lastRaisedWindowID == b, "the pane's open window was not raised")
        #expect(workspace.selectedPaneID == paneB.id)
        #expect(workspace.pendingWindowOpen == nil, "a request was recorded while the pane's window was open")
        #expect(paneB.attention == .needsYou, "a reveal while the app is inactive discharged")

        // Case 2: hosted nowhere, with a window open.
        workspace.revealPane(id: paneHidden.id)
        #expect(workspace.windows.window(hosting: hidden) == a, "the unhosted workstream was not hosted in the frontmost (last-keyed) window: \(String(describing: workspace.windows.window(hosting: hidden)))")
        #expect(workspace.pendingWindowOpen == nil, "a request was recorded although a window was open to host the workstream")
        #expect(workspace.windows.lastRaisedWindowID == a)
        #expect(workspace.selectedPaneID == paneHidden.id)
    }

    // MARK: - AM-P9's runnable companion: frontmost is a targeting fact, never a discharge fact

    /// **T-AM9, property AM-P9's runnable companion.** Two windows, A the
    /// last-keyed, app deactivated (no key window), a raised pane presented
    /// by A. `frontmostWindowID` is A (the premise that makes this
    /// discriminating: a discharge rule reading it WOULD find a pane) yet
    /// `dischargeForKeyWindow(reason: .appBecameActive)` discharges
    /// nothing and writes no ledger. Positive control in the same body:
    /// active and A key, the same call discharges with `.appBecameActive`.
    /// The negative half is green at `f93d985` (the gate already reads
    /// `keyWindowID`); its red is earned by the named edit, and the premise
    /// is red until AM-4 lands. Production edit that makes it fail: change
    /// `dischargeForKeyWindow`'s `windows.keyWindowID` to
    /// `windows.frontmostWindowID` (`needsYouSince` reads `nil` and the
    /// ledger `.appBecameActive` after the first call).
    @Test func activationNeverDischargesThroughTheFrontmostWindowWhileNothingIsKey() throws {
        let workspace = try makeWorkspace()
        let wa = try createWorkstream(workspace, "A")
        let wb = try createWorkstream(workspace, "B")
        let a = openWindow(workspace, hosting: [wa], key: true)
        _ = openWindow(workspace, hosting: [wb])
        let session = try openRunningPane(workspace, "PA", in: wa, select: true)
        try #require(workspace.presentedPane(inWindow: a)?.id == session.id, "premise: A presents the pane")
        workspace.windows.noteWindowResignedKey(a)
        workspace.attention.isAppActive = false
        try #require(workspace.windows.keyWindowID == nil)
        try #require(workspace.windows.frontmostWindowID == a, "premise: A is the frontmost window, so a rule reading frontmostWindowID would find this pane")
        try raise(session, promptID: "p1")
        let since = try #require(session.attentionSignal.needsYouSince)

        workspace.dischargeForKeyWindow(reason: .appBecameActive)

        #expect(session.attentionSignal.needsYouSince == since, "activation discharged through the frontmost window while nothing was key")
        #expect(session.attention == .needsYou)
        #expect(session.lastDischargeReason == nil)

        // Positive control.
        workspace.attention.isAppActive = true
        workspace.windows.noteWindowBecameKey(a)
        workspace.dischargeForKeyWindow(reason: .appBecameActive)
        #expect(session.attention != .needsYou, "the positive control did not discharge: the fixture cannot tell the gate from a broken clearer")
        #expect(session.lastDischargeReason == .appBecameActive)
    }

    // MARK: - AM-R14: a window becoming key while the app is inactive discharges nothing

    /// **T-AM14, row AM-R14, both orders (plan row W11's discipline).** The
    /// D3 trigger, `dischargeForWindow(_:reason: .windowBecameKey)`, while
    /// `isAppActive` is false: nothing discharges, no ledger. Driven with
    /// the deactivation before the raise and after it, since the gate is
    /// read at discharge time, not at raise time. Positive control in the
    /// same body: active again, the same call discharges with
    /// `.windowBecameKey`. Production edit that makes it fail: leave
    /// `dischargeForWindow` without the `attention.isAppActive` guard - the
    /// state at `f93d985` (`needsYouSince` reads `nil` and the ledger
    /// `.windowBecameKey` after the first call).
    @Test func aWindowBecomingKeyWhileTheAppIsInactiveDischargesNothingInEitherOrder() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "P", in: w, select: true)
        try #require(workspace.presentedPane(inWindow: a)?.id == session.id, "premise: A presents the pane")
        try #require(workspace.attention.isAppActive)

        // Order 1: raise, then deactivate.
        try raise(session, promptID: "p1")
        let since1 = try #require(session.attentionSignal.needsYouSince)
        workspace.attention.isAppActive = false
        workspace.dischargeForWindow(a, reason: .windowBecameKey)
        #expect(session.attentionSignal.needsYouSince == since1, "order 1: a window becoming key discharged while the app was inactive")
        #expect(session.lastDischargeReason == nil)

        // Order 2: deactivate (already), then raise.
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p2"))
        try #require(session.attention == .needsYou)
        let since2 = try #require(session.attentionSignal.needsYouSince)
        workspace.dischargeForWindow(a, reason: .windowBecameKey)
        #expect(session.attentionSignal.needsYouSince == since2, "order 2: a window becoming key discharged while the app was inactive")
        #expect(session.attention == .needsYou)
        #expect(session.lastDischargeReason == nil)

        // Positive control.
        workspace.attention.isAppActive = true
        workspace.dischargeForWindow(a, reason: .windowBecameKey)
        #expect(session.attention != .needsYou, "the positive control did not discharge")
        #expect(session.lastDischargeReason == .windowBecameKey)
    }

    // MARK: - AM-P11 / AM-R8: a window presents the workstream the user last selected in

    /// **T-AM11, property AM-P11, row AM-R8.** One window hosting One (p1)
    /// and Two (p2). Selecting p2 makes the window present p2; selecting p1
    /// moves it back; selecting p2 again moves it forward - three moves,
    /// because at `f93d985` the presented workstream is whichever the
    /// `hosting` Dictionary's filter happens to yield first, which is FIXED
    /// for the process and would satisfy any ONE of these by luck about
    /// half the time but never all three. The persisted column is asserted
    /// too, since this is `window.selectedWorkstreamId`'s first production
    /// writer. Production edit that makes it fail: delete the
    /// `windows.setSelectedWorkstream(...)` call from `setSelectedPaneID`
    /// (at least one of the three presented reads is wrong; the column
    /// reads `nil`).
    @Test func aWindowPresentsTheWorkstreamTheUserLastSelectedAPaneIn() throws {
        let store = FakeWindowStore()
        let workspace = try makeWorkspace(windowStore: store)
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let w = openWindow(workspace, hosting: [one, two], key: true)
        let p1 = try openRunningPane(workspace, "P1", in: one)
        let p2 = try openRunningPane(workspace, "P2", in: two)
        try #require(store.windows.first(where: { $0.id == w })?.selectedWorkstreamId == nil, "premise: never selected in")

        workspace.selectPane(id: p2.id)
        #expect(workspace.presentedPane(inWindow: w)?.id == p2.id, "after selecting p2 the window presents \(String(describing: workspace.presentedPane(inWindow: w)?.displayName))")
        #expect(store.windows.first(where: { $0.id == w })?.selectedWorkstreamId == two, "the selected workstream was not persisted")

        workspace.selectPane(id: p1.id)
        #expect(workspace.presentedPane(inWindow: w)?.id == p1.id, "after selecting p1 the window presents \(String(describing: workspace.presentedPane(inWindow: w)?.displayName))")
        #expect(store.windows.first(where: { $0.id == w })?.selectedWorkstreamId == one)

        workspace.selectPane(id: p2.id)
        #expect(workspace.presentedPane(inWindow: w)?.id == p2.id, "a writer that fires once and sticks: after re-selecting p2 the window presents \(String(describing: workspace.presentedPane(inWindow: w)?.displayName))")
    }

    /// **T-AM12, property AM-P12, row AM-R8.** With `selectedWorkstreamId`
    /// nil (never selected in), a window hosting One and Two presents One -
    /// the first by REGISTRY order, the order the rail renders in - every
    /// time, over 20 freshly constructed workspaces per hosting-insertion
    /// order (Two-then-One and One-then-Two). The loop is the fixture: the
    /// Dictionary-order version passes any single run about half the time.
    /// Each workstream's memory is set through the registry seam
    /// (`windows.setSelectedPane(inWorkstream:to:)`), never `selectPane`,
    /// which would itself write the column under AM-5 and destroy the
    /// premise. Production edit that makes it fail: restore the
    /// `hostedWorkstreams(in:).first` fallback (some iteration presents
    /// Two).
    @Test func thePresentedWorkstreamFallbackIsTheFirstHostedWorkstreamByRegistryOrderEveryTime() throws {
        for iteration in 0..<20 {
            for twoFirst in [true, false] {
                let store = FakeWindowStore()
                let workspace = try makeWorkspace(windowStore: store)
                let one = try createWorkstream(workspace, "One")
                let two = try createWorkstream(workspace, "Two")
                try #require(workspace.workstreams.workstreams.map(\.id) == [one, two], "premise: One is first by registry order")
                let w = openWindow(workspace, hosting: twoFirst ? [two, one] : [one, two], key: true)
                let p1 = try openRunningPane(workspace, "P1", in: one)
                let p2 = try openRunningPane(workspace, "P2", in: two)
                workspace.windows.setSelectedPane(inWorkstream: one, to: p1.id)
                workspace.windows.setSelectedPane(inWorkstream: two, to: p2.id)
                try #require(store.windows.first(where: { $0.id == w })?.selectedWorkstreamId == nil, "premise: never selected in")
                try #require(Set(workspace.windows.hostedWorkstreams(in: w)) == [one, two])

                let presented = workspace.presentedPane(inWindow: w)?.id

                #expect(presented == p1.id, "iteration \(iteration), \(twoFirst ? "Two hosted first" : "One hosted first"): the window presents \(presented == p2.id ? "Two" : String(describing: presented)) rather than One, the first by registry order")
            }
        }
    }

    // MARK: - AM-P13 / AM-R6 / AM-R7: nothing the user creates lands where no window can show it

    /// **T-AM13a, property AM-P13.** Two windows, A never key and B key:
    /// a created workstream is hosted in B, the window in front (never A,
    /// which merely has the lower ordinal), and a pane opened into it is
    /// visible in B's ordinal space. Production edit that makes it fail:
    /// delete the `hostIfUnhosted` call from `createWorkstream` - the state
    /// at `f93d985` (`window(hosting:)` reads `nil`, B's visible panes read
    /// `[]`); host in `openWindowIDs.first` or the lowest ordinal (reads
    /// `a`).
    @Test func creatingAWorkstreamHostsItInTheFrontWindow() throws {
        let workspace = try makeWorkspace()
        let a = openWindow(workspace, hosting: [])
        let b = openWindow(workspace, hosting: [], key: true)
        try #require(workspace.windows.frontmostWindowID == b, "premise: B is the window in front")

        let created = try createWorkstream(workspace, "Created")

        #expect(workspace.windows.window(hosting: created) == b, "a created workstream landed where no window shows it: \(String(describing: workspace.windows.window(hosting: created)))")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty)
        let pane = try openRunningPane(workspace, "P", in: created)
        #expect(workspace.visiblePanes(inWindow: b).map(\.id) == [pane.id])
        #expect(workspace.visiblePanes(inWindow: a).isEmpty)
    }

    /// **T-AM13b, row AM-R7 (opened into).** A workstream created with NO
    /// window open is hosted nowhere (row AM-R6, asserted as the premise);
    /// a window then opens; opening a pane into that workstream brings it
    /// into the front window rather than leaving the pane invisible.
    /// Production edit that makes it fail: delete the `hostIfUnhosted` call
    /// from `openPane` (`window(hosting:)` stays `nil`, the window's visible
    /// panes read `[]`).
    @Test func openingAPaneIntoAnUnhostedWorkstreamBringsItIntoTheFrontWindow() throws {
        let workspace = try makeWorkspace()
        let unhosted = try createWorkstream(workspace, "Unhosted")
        try #require(workspace.windows.window(hosting: unhosted) == nil, "premise: created with no window open, so hosted nowhere")
        let w = openWindow(workspace, hosting: [], key: true)
        try #require(workspace.windows.window(hosting: unhosted) == nil, "premise: opening a window hosts nothing by itself")

        let pane = try openRunningPane(workspace, "P", in: unhosted)

        #expect(workspace.windows.window(hosting: unhosted) == w, "the pane was opened into a workstream no window shows")
        #expect(workspace.visiblePanes(inWindow: w).map(\.id) == [pane.id])
    }

    /// **T-AM13c, row AM-R7 (moved into).** A pane moved into a workstream
    /// hosted nowhere brings that workstream into the front window, after
    /// the store write is confirmed. The source workstream's hosting is
    /// untouched. Production edit that makes it fail: delete the
    /// `hostIfUnhosted` call from `movePane` (`window(hosting: target)`
    /// stays `nil`).
    @Test func movingAPaneIntoAnUnhostedWorkstreamBringsItIntoTheFrontWindow() throws {
        let workspace = try makeWorkspace()
        let source = try createWorkstream(workspace, "Source")
        let target = try createWorkstream(workspace, "Target")
        let w = openWindow(workspace, hosting: [source], key: true)
        try #require(workspace.windows.window(hosting: target) == nil, "premise: the target is hosted nowhere")
        let pane = try openRunningPane(workspace, "Mover", in: source)

        workspace.movePane(id: pane.id, toWorkstream: target)

        try #require(pane.workstreamID == target, "premise: the move committed")
        #expect(workspace.windows.window(hosting: target) == w, "the pane was moved into a workstream no window shows")
        #expect(workspace.windows.window(hosting: source) == w)
        #expect(workspace.visiblePanes(inWindow: w).map(\.id) == [pane.id])
    }

    /// **T-AM13d, row AM-R6 (the negative, so the rule does not
    /// over-reach).** With zero windows open, creating a workstream hosts
    /// nothing and records no pending request: it is reachable through
    /// `reopenTarget()`'s `firstByOrdinal` arm at the next adoption, which
    /// is asserted as the positive half. Green at `f93d985`; its red is
    /// earned by the named edit. Production edit that makes it fail: host
    /// into a `WindowOpenRequest` or into a closed row when
    /// `frontmostWindowID` is nil (`hosting` non-empty, or
    /// `pendingWindowOpen` non-nil).
    @Test func creatingAWorkstreamWithNoWindowOpenHostsNothingAndRecordsNoRequest() throws {
        let workspace = try makeWorkspace()
        try #require(workspace.windows.openWindowIDs.isEmpty)

        let created = try createWorkstream(workspace, "Created")

        #expect(workspace.windows.hosting.isEmpty, "a workstream created with no window open was hosted: \(workspace.windows.hosting)")
        #expect(workspace.pendingWindowOpen == nil)
        #expect(workspace.reopenTarget() == .firstByOrdinal(created), "the created workstream is not what the next adoption would host")
    }
}
