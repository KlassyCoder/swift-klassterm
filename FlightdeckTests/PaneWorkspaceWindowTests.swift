import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 `PaneWorkspace`'s window-level behaviour over `FakeWindowStore`:
/// hosting (rows C1, C2, C4, W6, W7, W8), the reopen chooser (rows F1',
/// F9, W15), the window-open request (rows W16, W17, C-C), the rail/queue
/// navigation partition (row W18, property S3.14), the per-window ordinal
/// space (row W22), the three discharge rules D1/D2/D3 (rows F6, F7, W11,
/// properties S3.5, S3.7), the two selection mechanisms (property S3.11),
/// the attention-surface wiring (row W12) and adoption (rows F8', W17).
///
/// Every pane is driven through `PaneWorkspace.openPane(...)`, never
/// `PaneSession(...)` directly, using the `PaneWorkspaceTests.makeWorkspace()`
/// recipe plus a `FakeWindowStore`. Raises that must reach the pane while
/// ZERO windows are open go through `applyHookEvent` directly, never the
/// router: `PaneWorkspace.attention` carries the REAL
/// `UserNotificationAttentionNotifier`, and a router-driven raise with no
/// attention surface would post a real notification and request
/// authorization under the test host (the modal-prompt hang CLAUDE.md
/// records). Raises that go through the router do so only with a window
/// open.
///
/// **The one fixture-premise trap of this slice (plan section 8, last
/// paragraph):** under the test host there is no key window and
/// `startObservingWindows()` is never called, so `keyWindowID` is `nil`
/// unless a test sets it. Every negative discharge test below carries a
/// positive control in the SAME body (the same pane, made key, discharges),
/// so a forgotten `noteWindowBecameKey` cannot turn a negative green for
/// the wrong reason.
///
/// **Re-read at P5.3 Amendment 1 (2026-09-13, order-of-work step 1).**
/// AM-2 seeds keyness from `adopt(_:as:)` (the real-`NSWindow` path),
/// from `startObservingWindows()`'s sweep, and from `raiseWindow(_:)`.
/// `openWindow` above claims a row and never adopts an `NSWindow`, so the
/// premise in the previous paragraph still holds for every test in this
/// file: nothing here changes meaning under AM-2 as specified. Three tests
/// DID change under AM-4 and AM-6 and are annotated at the change: two
/// fixtures that opened a pane into an unhosted workstream while a window
/// was open (AM-6 now hosts it; the fixture unhosts explicitly, the state
/// row C4 leaves behind), and the "Show Workstream in This Window" test,
/// rewritten for the frontmost-window rule.
///
/// **Re-read at P5.3 Amendment 2 (2026-09-13, order-of-work step 1).**
/// Every `workspace.closeWindow(...)` in this file (nine call sites) drove
/// `PaneWorkspace.closeWindow(_:)`, a production-dead forwarder (amendment
/// section 3.6: production closes through `WindowRegistry.windowWillClose
/// -> noteWindowWillClose -> closeWindow`, never through `PaneWorkspace`).
/// All nine are repointed to `workspace.windows.noteWindowWillClose(...)`,
/// the id-taking hop production's `willClose` observer calls - in every
/// test the close was a fixture STEP ("the window is gone"), not the
/// subject, so the subject is unchanged; the one test whose subject IS the
/// close (row C4) has its falsifier re-derived at the test. The four
/// `workspace.anyAttentionSurfaceExists` reads (the other dead forwarder)
/// are repointed to `workspace.attention.anyAttentionSurfaceExists()`,
/// the closure `PaneWorkspace.init` wires and `AttentionCenter.route`
/// actually reads, or deleted where that read was already beside them.
/// One reopen-chooser fixture changed meaning under A2-2's exclusion and
/// is annotated at the change; every other `reopenTarget()` case hosts
/// nothing in an open window at the assertion and is unchanged.
@MainActor
@Suite("PaneWorkspace windows (P5.3)")
struct PaneWorkspaceWindowTests {

    // MARK: - Fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.window-workspace-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-window-workspace-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func makeDerivedDataRootOverride() -> URL {
        TestScratch.root
            .appendingPathComponent("flightdeck-window-workspace-tests-derived-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeWorkspace(windowStore: FakeWindowStore? = nil) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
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

    private func port(for session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort, "session.port is not the FakeChildProcessPort the fixture injected")
    }

    private func createWorkstream(_ workspace: PaneWorkspace, _ name: String) throws -> WorkstreamID {
        try #require(workspace.createWorkstream(name: name), "createWorkstream returned nil on a fresh in-memory workspace").id
    }

    /// The state production presents for one window on screen: claimed
    /// (a persisted row, marked open), hosting `workstreams`, laid out once
    /// at `size`, and - when `key` - the key window.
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

    /// `PermissionRequest` raises with the literal reason `PaneAttentionSignal
    /// .applying(_:kind:at:)` writes. Direct, never through the router - see the
    /// header comment.
    private func raise(_ session: PaneSession, promptID: String, at now: Date? = nil) throws {
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: promptID)
        if let now {
            session.applyHookEvent(event, at: now)
        } else {
            session.applyHookEvent(event)
        }
        try #require(session.attention == .needsYou, "fixture premise: the raise on \(session.displayName) did not take")
    }

    /// The production path: `AttentionCenter.route` with a registered
    /// token. Only ever called with a window open (see the header).
    private func routeRaise(_ workspace: PaneWorkspace, _ session: PaneSession, token: SpawnToken, promptID: String) throws {
        try #require(!workspace.windows.openWindowIDs.isEmpty, "fixture rule: never route a raise with zero windows open, the real notifier would post")
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: promptID))
        try #require(session.attention == .needsYou, "fixture premise: the routed raise on \(session.displayName) did not take")
    }

    private func registeredToken(_ workspace: PaneWorkspace, for session: PaneSession) throws -> SpawnToken {
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: session.id), "fixture premise: the token did not register")
        return token
    }

    private func isCollapsed(_ workspace: PaneWorkspace, _ workstream: WorkstreamID) -> Bool? {
        workspace.workstreams.workstreams.first(where: { $0.id == workstream })?.isCollapsed
    }

    // MARK: - Row C1: rename

    /// **Row C1.** Hosting is keyed on `WorkstreamID`, never the name: a
    /// rename leaves `window(hosting:)` resolving and changes only the
    /// title string. Production edit that makes it fail: key the hosting
    /// map on `name` (the lookup after the rename reads `nil`).
    @Test func renamingAHostedWorkstreamKeepsItHostedAndChangesOnlyTheTitle() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "Before")
        let a = openWindow(workspace, hosting: [w])
        try #require(workspace.windows.window(hosting: w) == a, "premise: the workstream is hosted")

        workspace.renameWorkstream(id: w, to: "After")

        #expect(workspace.windows.window(hosting: w) == a)
        #expect(workspace.workstreams.workstreams.first(where: { $0.id == w })?.name == "After")
    }

    // MARK: - Row C2: delete

    /// **Row C2.** Deleting the only workstream a window hosts leaves the
    /// window OPEN (no code path closes a window on emptiness), still an
    /// attention surface, and no longer hosting the deleted workstream.
    /// The pane goes through the ordinary close path (existing coverage);
    /// what is new here is the window. Production edit that makes it fail:
    /// close the window when its last workstream goes (`openWindowIDs`
    /// empties); leave the deleted workstream in the hosting map
    /// (`hostedWorkstreams(in: a)` still names it).
    @Test func deletingTheOnlyHostedWorkstreamLeavesTheWindowOpenWithTheAttentionSurfaceIntact() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "Only")
        let a = openWindow(workspace, hosting: [w], key: true)
        _ = try openRunningPane(workspace, "P", in: w)
        try #require(workspace.windows.openWindowIDs.count == 1, "premise: one window is open")
        try #require(workspace.windows.hostedWorkstreams(in: a) == [w], "premise: the window hosts the workstream")

        workspace.deleteWorkstream(id: w)

        #expect(workspace.windows.openWindowIDs.count == 1)
        #expect(workspace.windows.openWindowIDs.contains(a))
        #expect(workspace.attention.anyAttentionSurfaceExists(), "the gate's own read: an open window stopped counting as a surface")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "a deleted workstream is still hosted")
        #expect(workspace.windows.keyWindowID == a, "deleting a workstream changed which window is key")
    }

    // MARK: - Row C4: closing a window signals nothing

    /// **Row C4 (and the last-window half of C5), property S3.2's first
    /// falsifier.** Closing the ONLY window while it hosts a running pane:
    /// the child keeps running, the pane stays in `panes`, no teardown
    /// prompt appears, no signal is sent, the workstream is unhosted, the
    /// window leaves the open set and loses keyness, and the closed
    /// workstream is remembered for the reopen chooser.
    ///
    /// **Falsifier re-derived at P5.3 Amendment 2.** The edit this used to
    /// name ("add `closePane` to `PaneWorkspace.closeWindow`") targeted a
    /// forwarder production never ran. The path this now drives,
    /// `WindowRegistry.closeWindow(_:)`, holds no reference to
    /// `PaneWorkspace` or its panes, so the no-signal/no-close half is
    /// enforced by ABSENCE (there is no pane to reach) rather than by this
    /// test. The runnable half that remains: stop unhosting in
    /// `WindowRegistry.closeWindow` (`window(hosting: w)` still reads `a`);
    /// stop recording `lastClosedHostedWorkstreamID` (reads `nil`); stop
    /// removing the id from `openWindowIDs` (the surface read stays `true`).
    @Test func closingTheLastWindowWithARunningPaneSignalsNothingPromptsNothingAndUnhosts() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "Live", in: w, select: true)
        let fake = try port(for: session)
        try #require(workspace.windows.openWindowIDs == [a], "premise: a is the last open window")
        try #require(workspace.windows.keyWindowID == a)
        try #require(fake.isRunning)

        workspace.windows.noteWindowWillClose(a)

        #expect(fake.isRunning, "closing a window stopped the child")
        #expect(fake.signals.isEmpty, "closing a window signalled the child")
        #expect(workspace.panes.count == 1, "closing a window closed a pane")
        #expect(session.state == .running)
        #expect(workspace.teardownPrompt == nil, "closing a window presented a teardown prompt")
        #expect(workspace.closingPaneIDsForTesting.isEmpty)
        #expect(workspace.windows.window(hosting: w) == nil, "the closed window still hosts the workstream")
        #expect(!workspace.windows.openWindowIDs.contains(a))
        #expect(workspace.windows.keyWindowID == nil)
        #expect(workspace.windows.lastClosedHostedWorkstreamID == w)
        #expect(!workspace.attention.anyAttentionSurfaceExists(), "the gate's own read: a closed last window still counts as a surface")
    }

    // MARK: - Row W9: the key window closes while a pane in it is raised

    /// **Row W9, the raise-survives half.** Nothing discharges on a window
    /// close: the raise stands, the pane stays in the global queue, the
    /// ledger is untouched. Production edit that makes it fail: discharge
    /// the closing window's presented pane inside `closeWindow`
    /// (`needsYouSince` reads `nil`).
    @Test func closingTheKeyWindowLeavesARaisedPaneRaisedAndInTheQueue() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "Raised", in: w, select: true)
        try raise(session, promptID: "p1")
        let since = try #require(session.attentionSignal.needsYouSince)
        try #require(workspace.attentionQueue.map(\.id) == [session.id])
        // The fixture-premise trap: without this, every assertion below is
        // a negative that a registry which never records keyness passes.
        try #require(workspace.windows.keyWindowID == a, "premise: a is key before the close")
        try #require(workspace.windows.openWindowIDs == [a])

        workspace.windows.noteWindowWillClose(a)

        #expect(workspace.windows.keyWindowID == nil)
        #expect(!workspace.windows.openWindowIDs.contains(a))
        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.needsYouSince == since)
        #expect(session.lastDischargeReason == nil)
        #expect(workspace.attentionQueue.map(\.id) == [session.id])
    }

    // MARK: - Row W6: a hosted workstream moves windows under a live, attached pane

    /// **Row W6, Rule 1's payoff.** With the pane attached to window A's
    /// `PaneContainerView`, hosting its workstream in B and attaching it to
    /// B's container MOVES the one terminal view (an `NSView` has exactly
    /// one superview): A's container is left with no session, B's holds
    /// it, the `PaneSession` is the same object, no signal, no respawn,
    /// winsize re-asserted once by the attach. Production edit that makes
    /// it fail: rebuild the session on a hosting change (`===` fails,
    /// `startedRequests.count` reads 2); signal on unhost (`signals`
    /// non-empty); leave A hosting (`hostedWorkstreams(in: a)` non-empty).
    @Test func movingAHostedWorkstreamToAnotherWindowMovesTheAttachedTerminalViewWithoutTouchingTheChild() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w])
        let b = openWindow(workspace, hosting: [], size: CGSize(width: 1400, height: 900))
        let session = try openRunningPane(workspace, "Moving", in: w, select: true)
        let fake = try port(for: session)
        let containerA = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        containerA.attach(session)
        try #require(containerA.session === session, "premise: attached in A")
        try #require(session.isTerminalViewAttachedForTesting)
        let sizesBefore = fake.windowSizes.count
        try #require(fake.startedRequests.count == 1)

        workspace.windows.host(workstream: w, in: b)
        let containerB = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 1400, height: 900))
        containerB.attach(session)

        #expect(workspace.sessionForTesting(id: session.id) === session)
        #expect(session.state == .running)
        #expect(fake.signals.isEmpty, "moving the workstream signalled the child")
        #expect(fake.startedRequests.count == 1, "moving the workstream respawned the child")
        #expect(containerB.session === session)
        #expect(session.terminalView.superview === containerB, "the terminal view did not move to B's container")
        #expect(fake.windowSizes.count == sizesBefore + 1, "the attach in B did not re-assert winsize exactly once")
        #expect(workspace.windows.window(hosting: w) == b)
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty)
    }

    // MARK: - Row W7: collapse is a workstream property that travels with it

    /// **Row W7.** Collapsing a hosted workstream drops its panes from
    /// `visiblePanes(inWindow:)` and shrinks that window's ordinal space;
    /// hosting the collapsed workstream in another window carries the
    /// collapse with it (the other window's space is empty, this window's
    /// is unchanged). Production edit that makes it fail: filter collapse
    /// only in the global `visiblePanes` and not in the window-scoped one
    /// (the collapsed panes stay in `visiblePanes(inWindow: a)`); store
    /// collapse per window.
    @Test func collapseTravelsWithTheWorkstreamAcrossWindowsAndShrinksThatWindowsOrdinalSpace() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one, two], key: true)
        let b = openWindow(workspace, hosting: [])
        let a1 = try openRunningPane(workspace, "A1", in: one)
        let a2 = try openRunningPane(workspace, "A2", in: one)
        let b1 = try openRunningPane(workspace, "B1", in: two)
        try #require(workspace.visiblePanes(inWindow: a).map(\.id) == [a1.id, a2.id, b1.id], "premise: all three visible in a before any collapse")
        try #require(workspace.visiblePanes(inWindow: b).isEmpty)

        workspace.toggleCollapse(id: one)

        #expect(workspace.visiblePanes(inWindow: a).map(\.id) == [b1.id])
        workspace.selectPane(atOrdinal: 1)
        #expect(workspace.selectedPaneID == b1.id)
        workspace.selectPane(atOrdinal: 2)
        #expect(workspace.selectedPaneID == b1.id, "Cmd-2 reached a pane the window is not showing")

        workspace.windows.host(workstream: one, in: b)
        #expect(workspace.visiblePanes(inWindow: b).isEmpty, "collapse did not travel with the workstream")
        #expect(workspace.visiblePanes(inWindow: a).map(\.id) == [b1.id])
        #expect(isCollapsed(workspace, one) == true)

        workspace.toggleCollapse(id: one)
        #expect(workspace.visiblePanes(inWindow: b).map(\.id) == [a1.id, a2.id])
    }

    // MARK: - Row W8: a pane moved between workstreams changes window

    /// **Row W8.** The pane's window is a side effect of its workstream:
    /// after `movePane` into a workstream hosted by B it is in B's ordinal
    /// space and out of A's, same session object, nothing signalled (the
    /// existing `movingAPaneBetweenWorkstreamsKeepsTheSameSessionObjectAndChildAlive`
    /// covers the process side). Production edit that makes it fail: read
    /// hosting through a per-pane record captured at open time (`window(hosting:)`
    /// still resolves through `one`).
    @Test func movingAPaneBetweenWorkstreamsInDifferentWindowsChangesItsWindow() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one])
        let b = openWindow(workspace, hosting: [two])
        let session = try openRunningPane(workspace, "Mover", in: one)
        let fake = try port(for: session)
        try #require(workspace.windows.window(hosting: session.workstreamID) == a, "premise: the pane starts in a")
        try #require(workspace.visiblePanes(inWindow: a).map(\.id) == [session.id])

        workspace.movePane(id: session.id, toWorkstream: two)

        #expect(session.workstreamID == two)
        #expect(workspace.windows.window(hosting: session.workstreamID) == b)
        #expect(workspace.visiblePanes(inWindow: b).map(\.id) == [session.id])
        #expect(workspace.visiblePanes(inWindow: a).isEmpty)
        #expect(workspace.sessionForTesting(id: session.id) === session)
        #expect(fake.signals.isEmpty)
    }

    // MARK: - Row W16: revealing a pane in an unhosted workstream

    /// **Row W16.** `revealPane(id:)` for a pane whose workstream is shown
    /// nowhere hosts that workstream in the KEY window first, then selects
    /// (and, the key window being active, discharges). Never a silent
    /// selection the user cannot see. Production edit that makes it fail:
    /// skip the host step (`window(hosting: w)` stays `nil`); host in a
    /// non-key window.
    @Test func revealingAPaneInAnUnhostedWorkstreamHostsItInTheKeyWindowAndSelectsIt() throws {
        let workspace = try makeWorkspace()
        let shown = try createWorkstream(workspace, "Shown")
        let hidden = try createWorkstream(workspace, "Hidden")
        let a = openWindow(workspace, hosting: [shown], key: true)
        let b = openWindow(workspace, hosting: [])
        let session = try openRunningPane(workspace, "H", in: hidden)
        // P5.3 Amendment 1 (AM-6): opening a pane into an unhosted
        // workstream now hosts it in the front window, so "shown nowhere"
        // is arranged explicitly - the window it was in went away (row
        // C4's state), the same unhost the reopen-chooser fixtures use.
        // A no-op before AM-6 lands, so this test's meaning is unchanged.
        workspace.windows.host(workstream: hidden, in: nil)
        try raise(session, promptID: "p1")
        try #require(workspace.windows.window(hosting: hidden) == nil, "premise: the workstream is shown nowhere")
        try #require(workspace.windows.keyWindowID == a)

        workspace.revealPane(id: session.id)

        #expect(workspace.windows.window(hosting: hidden) == a, "the workstream was not hosted in the key window")
        #expect(workspace.windows.hostedWorkstreams(in: b).isEmpty, "the workstream was hosted in a window that is not key")
        #expect(workspace.selectedPaneID == session.id)
        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .selected)
        #expect(workspace.pendingWindowOpen == nil)
    }

    // MARK: - Row W17: revealing with zero windows

    /// **Row W17.** With zero windows, `revealPane(id:)` records ONE
    /// `WindowOpenRequest` naming the pane's workstream and the pane, and
    /// selects nothing. A second request replaces the first (single-valued,
    /// never a queue). `consumePendingWindowOpen()` hands it over once.
    /// The running-with-no-window state is reached the way production
    /// reaches it: the window that spawned the pane was closed (row C4).
    /// Production edit that makes it fail: select anyway (`selectedPaneID`
    /// changes); never record (`pendingWindowOpen` stays `nil`); queue
    /// requests (the second reveal leaves the first in place).
    @Test func revealingAPaneWithZeroWindowsRecordsASingleWindowOpenRequestAndSelectsNothing() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w])
        let first = try openRunningPane(workspace, "First", in: w)
        let second = try openRunningPane(workspace, "Second", in: w)
        workspace.windows.noteWindowWillClose(a)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: zero windows")
        try #require(first.state == .running)
        try raise(first, promptID: "p1")
        try #require(workspace.selectedPaneID == nil, "premise: nothing selected")

        workspace.revealPane(id: first.id)

        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: first.id))
        #expect(workspace.selectedPaneID == nil, "a pane was selected with no window to show it")
        #expect(first.attention == .needsYou)
        #expect(first.lastDischargeReason == nil)

        workspace.revealPane(id: second.id)
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: second.id), "the second request did not replace the first")

        #expect(workspace.consumePendingWindowOpen() == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: second.id))
        #expect(workspace.consumePendingWindowOpen() == nil)
        #expect(workspace.pendingWindowOpen == nil)
    }

    // MARK: - Row W18, property S3.14: the rail's own entry never raises, hosts or expands

    /// **Row W18 / property S3.14, the behavioural half the scan cannot
    /// see** (`NavigationEntryScanTests`' own residual limit 2: re-routing
    /// `selectPane(id:)` to `revealPane(id:)` INSIDE `PaneWorkspace` leaves
    /// every scan assertion green). Two windows, A key. `selectPane(id:)`
    /// for a pane in B's COLLAPSED workstream changes the selection and
    /// nothing else: A stays key, B's workstream stays collapsed, and for a
    /// pane whose workstream is hosted NOWHERE the hosting stays `nil`. The
    /// paired positive: `revealPane(id:)` on that same unhosted pane hosts
    /// it in A and expands. `keyWindowID` alone cannot see the falsifying
    /// edit under the test host (no observer can key a window here), so the
    /// collapse and hosting assertions are what carry it.
    ///
    /// Production edit that makes it fail: `func selectPane(id:) { revealPane(id: id) }`
    /// (the collapsed workstream expands; the unhosted workstream is hosted
    /// in A).
    @Test func selectPaneInsideTheRailNeverRaisesHostsOrExpands() throws {
        let workspace = try makeWorkspace()
        let shownInA = try createWorkstream(workspace, "InA")
        let shownInB = try createWorkstream(workspace, "InB")
        let nowhere = try createWorkstream(workspace, "Nowhere")
        let a = openWindow(workspace, hosting: [shownInA], key: true)
        let b = openWindow(workspace, hosting: [shownInB])
        let paneA = try openRunningPane(workspace, "A", in: shownInA, select: true)
        let paneB = try openRunningPane(workspace, "B", in: shownInB)
        let paneNowhere = try openRunningPane(workspace, "N", in: nowhere)
        // P5.3 Amendment 1 (AM-6): see
        // `revealingAPaneInAnUnhostedWorkstreamHostsItInTheKeyWindowAndSelectsIt`.
        workspace.windows.host(workstream: nowhere, in: nil)
        workspace.toggleCollapse(id: shownInB)
        try #require(isCollapsed(workspace, shownInB) == true, "premise: B's workstream is collapsed")
        try #require(workspace.windows.keyWindowID == a)
        try #require(workspace.selectedPaneID == paneA.id)
        try #require(workspace.windows.window(hosting: nowhere) == nil)

        workspace.selectPane(id: paneB.id)
        #expect(workspace.selectedPaneID == paneB.id, "the rail's own selection did not change")
        #expect(workspace.windows.keyWindowID == a, "selectPane raised another window")
        #expect(isCollapsed(workspace, shownInB) == true, "selectPane expanded a collapsed workstream, which is revealPane's job")
        #expect(workspace.windows.window(hosting: shownInB) == b)

        workspace.selectPane(id: paneNowhere.id)
        #expect(workspace.selectedPaneID == paneNowhere.id)
        #expect(workspace.windows.window(hosting: nowhere) == nil, "selectPane hosted an unhosted workstream, which is revealPane's job")
        #expect(workspace.pendingWindowOpen == nil)

        // The paired positive: the outside-the-rail entry DOES host.
        workspace.revealPane(id: paneNowhere.id)
        #expect(workspace.windows.window(hosting: nowhere) == a)
        workspace.revealPane(id: paneB.id)
        #expect(isCollapsed(workspace, shownInB) == false)
    }

    // MARK: - Row W22: an ordinal valid for the rail, invalid for the front window

    /// **Row W22 (the range guard, two values combining past it).** Five
    /// panes across two workstreams, both hosted in A (key), built through
    /// `openPane` - never a pre-set ordinal or a pre-populated list, since
    /// the bug shape is an index that was valid against a wider list.
    /// Cmd-5 selects; then the second workstream moves to B, leaving three
    /// panes in A: Cmd-5 is a no-op and Cmd-3 still selects. The ordinal
    /// space is `visiblePanes(inWindow: keyWindowID)` resolved inside the
    /// same call that indexes it. Production edit that makes it fail: index
    /// the global `visiblePanes` (Cmd-5 still selects `two2` after the
    /// move).
    @Test func anOrdinalValidForTheWholeRailIsANoOpOnceTheFrontWindowHostsFewerPanes() throws {
        let workspace = try makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one, two], key: true)
        let b = openWindow(workspace, hosting: [])
        let one1 = try openRunningPane(workspace, "1", in: one)
        _ = try openRunningPane(workspace, "2", in: one)
        let one3 = try openRunningPane(workspace, "3", in: one)
        _ = try openRunningPane(workspace, "4", in: two)
        let two2 = try openRunningPane(workspace, "5", in: two)
        try #require(workspace.visiblePanes(inWindow: a).count == 5, "premise: A shows all five")

        workspace.selectPane(atOrdinal: 5)
        #expect(workspace.selectedPaneID == two2.id)
        workspace.selectPane(atOrdinal: 1)
        #expect(workspace.selectedPaneID == one1.id)

        workspace.windows.host(workstream: two, in: b)
        try #require(workspace.visiblePanes(inWindow: a).count == 3, "premise: A now shows three")
        try #require(workspace.visiblePanes(inWindow: b).count == 2)

        workspace.selectPane(atOrdinal: 5)
        #expect(workspace.selectedPaneID == one1.id, "Cmd-5 selected a pane the front window no longer shows")
        workspace.selectPane(atOrdinal: 3)
        #expect(workspace.selectedPaneID == one3.id)
    }

    // MARK: - Rows F1', F9, W15: the reopen chooser

    /// **Row F1', the empty arm.** No workstreams at all: `.emptyWindow`.
    /// The permit for the three refusals below; expected green before
    /// implementation (the stub returns this arm), which is why each other
    /// arm has its own test.
    @Test func reopenTargetIsEmptyWindowWithNoWorkstreams() throws {
        let workspace = try makeWorkspace()
        try #require(workspace.workstreams.workstreams.isEmpty)
        #expect(workspace.reopenTarget() == .emptyWindow)
    }

    /// **Row F1', the third arm.** Nothing closed, nothing raised: the
    /// first workstream by ordinal, never the last created. Production edit
    /// that makes it fail: return `.emptyWindow` whenever nothing is
    /// hosted; pick by creation order reversed.
    @Test func reopenTargetIsFirstByOrdinalWhenNothingWasClosedAndNothingIsRaised() throws {
        let workspace = try makeWorkspace()
        let first = try createWorkstream(workspace, "First")
        _ = try createWorkstream(workspace, "Second")
        try #require(workspace.workstreams.workstreams.first?.id == first)

        #expect(workspace.reopenTarget() == .firstByOrdinal(first))
    }

    /// **Row F1', the second arm.** The workstream owning the OLDEST
    /// outstanding needs-you pane beats first-by-ordinal: the raise in the
    /// second workstream carries an earlier instant (injected through
    /// `applyHookEvent(_:at:)`) than the raise in the first. No window is
    /// ever CLOSED here - both workstreams are unhosted directly - so the
    /// first arm has no last-closed record to fire on and cannot mask
    /// this one. Production edit that makes it fail: pick the first raised
    /// pane in rail order (reads `.oldestNeedsYou(first)`); skip the arm
    /// (reads `.firstByOrdinal(first)`).
    @Test func reopenTargetIsTheWorkstreamOwningTheOldestNeedsYouPaneOverFirstByOrdinal() throws {
        let workspace = try makeWorkspace()
        let first = try createWorkstream(workspace, "First")
        let second = try createWorkstream(workspace, "Second")
        _ = openWindow(workspace, hosting: [first, second])
        let inFirst = try openRunningPane(workspace, "F", in: first)
        let inSecond = try openRunningPane(workspace, "S", in: second)
        workspace.windows.host(workstream: first, in: nil)
        workspace.windows.host(workstream: second, in: nil)
        try #require(workspace.windows.lastClosedHostedWorkstreamID == nil, "premise: nothing was closed, so the first arm cannot fire")
        let earlier = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try raise(inSecond, promptID: "p1", at: earlier)
        try raise(inFirst, promptID: "p2", at: earlier.addingTimeInterval(10))
        let secondSince = try #require(inSecond.attentionSignal.needsYouSince)
        let firstSince = try #require(inFirst.attentionSignal.needsYouSince)
        try #require(secondSince < firstSince, "premise: the second workstream's raise is older")
        try #require(workspace.workstreams.workstreams.first?.id == first, "premise: first really is first by ordinal, so the third arm would name it")

        #expect(workspace.reopenTarget() == .oldestNeedsYou(second))
    }

    /// **Row F1', the first arm.** The most recently closed window's shown
    /// workstream wins over an older raise elsewhere and over ordinal.
    /// One workstream per window so "the workstream the window showed" is
    /// unambiguous. Production edit that makes it fail: skip the arm (reads
    /// `.oldestNeedsYou(raised)`); record last-closed at host time rather
    /// than close time.
    @Test func reopenTargetIsTheLastClosedHostedWorkstreamOverEverythingElse() throws {
        let workspace = try makeWorkspace()
        let raised = try createWorkstream(workspace, "Raised")
        let closed = try createWorkstream(workspace, "Closed")
        let a = openWindow(workspace, hosting: [raised])
        let b = openWindow(workspace, hosting: [closed])
        let inRaised = try openRunningPane(workspace, "R", in: raised)
        try raise(inRaised, promptID: "p1")
        try #require(workspace.reopenTarget() != .lastClosed(closed), "premise: nothing closed yet")

        workspace.windows.noteWindowWillClose(b)

        #expect(workspace.windows.lastClosedHostedWorkstreamID == closed)
        #expect(workspace.reopenTarget() == .lastClosed(closed))
        #expect(workspace.windows.openWindowIDs == [a])
    }

    /// **Rows F9 and W15 (the range guard, two values combining past it).**
    /// The last-closed workstream is deleted between the close and the
    /// reopen: `reopenTarget()` re-resolves at CALL time and falls through
    /// to the second arm, naming the workstream with the oldest needs-you
    /// pane; the stale id is cleared on delete. Production edit that makes
    /// it fail: return the captured `WorkstreamID` without checking it
    /// still exists (reads `.lastClosed(closed)` for a workstream that is
    /// gone).
    @Test func reopenTargetReResolvesAtCallTimeSoADeletedLastClosedWorkstreamFallsThrough() throws {
        let workspace = try makeWorkspace()
        let raised = try createWorkstream(workspace, "Raised")
        let closed = try createWorkstream(workspace, "Closed")
        _ = openWindow(workspace, hosting: [raised])
        let b = openWindow(workspace, hosting: [closed])
        let inRaised = try openRunningPane(workspace, "R", in: raised)
        try raise(inRaised, promptID: "p1")
        workspace.windows.noteWindowWillClose(b)
        try #require(workspace.reopenTarget() == .lastClosed(closed), "premise: the first arm fires before the delete")

        workspace.deleteWorkstream(id: closed)

        #expect(workspace.windows.lastClosedHostedWorkstreamID == nil, "the deleted workstream survived as the last-closed record")
        // P5.3 Amendment 2 (A2-2): `raised` is still hosted by the OPEN
        // window `a`, and the exclusion now skips any workstream an open
        // window shows - so without this unhost the second arm would
        // correctly fall through to `.emptyWindow` and this test would
        // read as a regression of row F9. The property under test (a
        // deleted last-closed record falls through to the NEXT arm) is
        // unchanged; the fixture now presents the state the next arm
        // needs, the same explicit unhost the oldest-needs-you case uses.
        // A no-op before A2-2 lands, since nothing read hosting here.
        workspace.windows.host(workstream: raised, in: nil)
        #expect(workspace.reopenTarget() == .oldestNeedsYou(raised))
    }

    // MARK: - Rows F6 and F7: zero windows, no key window

    /// **Row F6.** A raise with no window open: with `keyWindowID == nil`
    /// D1, D2 and D3 are all inert, so `needsYouSince` survives all three
    /// clearers and the ledger stays `nil`. The positive control in the
    /// same body: reopen a window hosting the workstream, make it key,
    /// select - discharged with `.selected`. Production edit that makes it
    /// fail: keep D1 unconditional (`needsYouSince` reads `nil` after the
    /// first `selectPane`).
    @Test func withZeroWindowsNoClearerDischargesAndTheLedgerStaysEmpty() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w])
        let session = try openRunningPane(workspace, "Blocked", in: w)
        workspace.windows.noteWindowWillClose(a)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: zero windows")
        try #require(workspace.windows.keyWindowID == nil)
        try raise(session, promptID: "p1")
        let since = try #require(session.attentionSignal.needsYouSince)

        workspace.selectPane(id: session.id)
        #expect(session.attentionSignal.needsYouSince == since, "D1 discharged with no window")
        workspace.dischargeForKeyWindow(reason: .appBecameActive)
        #expect(session.attentionSignal.needsYouSince == since, "D2 discharged with no key window")
        workspace.dischargeForWindow(a, reason: .windowBecameKey)
        #expect(session.attentionSignal.needsYouSince == since, "D3 discharged for a closed window")
        #expect(session.attention == .needsYou)
        #expect(session.lastDischargeReason == nil)
        #expect(session.lastDischargedAt == nil)

        // Positive control.
        let reopened = openWindow(workspace, hosting: [w], key: true)
        try #require(workspace.windows.isKeyWindow(reopened))
        workspace.selectPane(id: session.id)
        #expect(session.attention != .needsYou, "the positive control did not discharge: the fixture cannot tell a gate from a broken clearer")
        #expect(session.lastDischargeReason == .selected)
    }

    /// **Row F7.** Activation with no key window discharges nothing and
    /// writes no ledger - there is no pane the user is looking at. The
    /// positive control: the same pane, selected in a key window, IS
    /// discharged by activation with `.appBecameActive`. Production edit
    /// that makes it fail: fall back to the global `selectedPaneID` when
    /// `keyWindowID` is `nil` (the first `dischargeForKeyWindow` clears
    /// it).
    @Test func activatingWithNoKeyWindowDischargesNothing() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w])
        let session = try openRunningPane(workspace, "Selected", in: w, select: true)
        try #require(workspace.selectedPaneID == session.id)
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window")
        try raise(session, promptID: "p1")

        workspace.dischargeForKeyWindow(reason: .appBecameActive)

        #expect(session.attention == .needsYou, "activation discharged with no key window")
        #expect(session.lastDischargeReason == nil)

        // Positive control.
        workspace.windows.noteWindowBecameKey(a)
        workspace.dischargeForKeyWindow(reason: .appBecameActive)
        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .appBecameActive)
    }

    // MARK: - D1, property S3.5: selection discharges only in the key window while active

    /// **D1, the positive.** Selecting a raised pane in the key window
    /// while the app is active discharges it and records `.selected`.
    /// Production edit that makes it fail: delete the discharge from
    /// `setSelectedPaneID` (`needsYouSince` survives).
    @Test func selectingAPaneInTheKeyWindowWhileActiveDischargesItAndRecordsSelected() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "P", in: w)
        try raise(session, promptID: "p1")
        try #require(workspace.windows.isKeyWindow(a))
        try #require(workspace.attention.isAppActive)

        workspace.selectPane(id: session.id)

        #expect(session.attention != .needsYou)
        #expect(session.attentionSignal.needsYouSince == nil)
        #expect(session.lastDischargeReason == .selected)
        #expect(session.lastDischargedAt != nil)
    }

    /// **T-D1b, property S3.5's negative.** Selecting a raised pane hosted
    /// in a NON-key window (another window is key) changes the selection
    /// and discharges nothing: `needsYouSince` survives and the ledger is
    /// `nil` - the ledger assertion is what makes this precise rather than
    /// a coincidence of some other clearer not having run. Positive control
    /// in the same body: make the pane's window key, select again,
    /// discharged. Production edit that makes it fail: remove the
    /// `windows.isKeyWindow(...) && attention.isAppActive` condition from
    /// `setSelectedPaneID`'s discharge (`needsYouSince` reads `nil`,
    /// `lastDischargeReason` reads `.selected` after the first select).
    @Test func selectingAPaneInANonKeyWindowSelectsButDoesNotDischarge() throws {
        let workspace = try makeWorkspace()
        let inA = try createWorkstream(workspace, "InA")
        let inB = try createWorkstream(workspace, "InB")
        let a = openWindow(workspace, hosting: [inA], key: true)
        let b = openWindow(workspace, hosting: [inB])
        let session = try openRunningPane(workspace, "P", in: inB)
        try raise(session, promptID: "p1")
        try #require(workspace.windows.keyWindowID == a, "premise: a, not b, is key")
        try #require(workspace.windows.window(hosting: inB) == b)

        workspace.selectPane(id: session.id)

        #expect(workspace.selectedPaneID == session.id, "the selection itself must still happen")
        #expect(session.attentionSignal.needsYouSince != nil, "a selection in a non-key window discharged")
        #expect(session.attention == .needsYou)
        #expect(session.lastDischargeReason == nil)

        // Positive control.
        workspace.windows.noteWindowBecameKey(b)
        workspace.selectPane(id: session.id)
        #expect(session.attention != .needsYou, "the positive control did not discharge")
        #expect(session.lastDischargeReason == .selected)
    }

    /// **D1's `isAppActive` half.** The key window alone is not enough: a
    /// selection while the app is inactive (a script, a notification
    /// arriving mid-Cmd-Tab) does not discharge. Positive control: active
    /// again, select, discharged. Production edit that makes it fail: gate
    /// on keyness only.
    @Test func selectingAPaneWhileTheAppIsInactiveDoesNotDischarge() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        _ = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "P", in: w)
        try raise(session, promptID: "p1")
        workspace.attention.isAppActive = false

        workspace.selectPane(id: session.id)

        #expect(workspace.selectedPaneID == session.id)
        #expect(session.attention == .needsYou, "a selection while inactive discharged")
        #expect(session.lastDischargeReason == nil)

        workspace.attention.isAppActive = true
        workspace.selectPane(id: session.id)
        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .selected)
    }

    // MARK: - D2, property S3.7: exactly one window's worth of discharge

    /// **T-D2, property S3.7.** Three windows, three hosted workstreams,
    /// each with one selected-then-raised pane; B key. Activation discharges
    /// exactly ONE pane - B's - and A's and C's stay `.needsYou`; B's ledger
    /// reads `.appBecameActive`, which is what keeps this from passing
    /// merely because nothing discharged. Each pane is selected BEFORE its
    /// raise (no window key yet, so the selection discharges nothing) so
    /// every workstream has a remembered pane. Production edit that makes
    /// it fail: `for record in windows.windows { dischargeForWindow(record.id, ...) }`
    /// in place of the single `keyWindowID` resolution (`discharged` reads
    /// 3, `a.attention`/`c.attention` read `.idle`).
    @Test func activationDischargesOnlyTheKeyWindowsPresentedPaneAcrossThreeWindows() throws {
        let workspace = try makeWorkspace()
        let wa = try createWorkstream(workspace, "A")
        let wb = try createWorkstream(workspace, "B")
        let wc = try createWorkstream(workspace, "C")
        _ = openWindow(workspace, hosting: [wa])
        let b = openWindow(workspace, hosting: [wb])
        _ = openWindow(workspace, hosting: [wc])
        let a = try openRunningPane(workspace, "PA", in: wa, select: true)
        let bPane = try openRunningPane(workspace, "PB", in: wb, select: true)
        let c = try openRunningPane(workspace, "PC", in: wc, select: true)
        try #require(workspace.windows.keyWindowID == nil, "premise: selections above happened with no key window")
        try raise(a, promptID: "pa")
        try raise(bPane, promptID: "pb")
        try raise(c, promptID: "pc")
        workspace.windows.noteWindowBecameKey(b)
        try #require(workspace.presentedPane(inWindow: b)?.id == bPane.id, "premise: B presents its own remembered pane")

        workspace.dischargeForKeyWindow(reason: .appBecameActive)

        let discharged = [a, bPane, c].filter { $0.attention != .needsYou }.count
        #expect(discharged == 1, "activation discharged \(discharged) pane(s); exactly the key window's one is the property")
        #expect(a.attention == .needsYou)
        #expect(c.attention == .needsYou)
        #expect(bPane.attention != .needsYou)
        #expect(bPane.lastDischargeReason == .appBecameActive)
        #expect(a.lastDischargeReason == nil)
        #expect(c.lastDischargeReason == nil)
    }

    // MARK: - Row W11: didBecomeActive and didBecomeKey in either order

    /// **Row W11, the race fixture (plan section 8), both orderings,
    /// twice.** The raise goes through `AttentionCenter.route` with a
    /// registered token (a window is open, so the real notifier posts
    /// nothing). Whichever of D2 and D3 runs first discharges; the second
    /// is a no-op write blocked by `dischargeAttention`'s `if next !=
    /// attentionSignal` guard, so the ledger records the FIRST of the
    /// turn. Production edit that makes it fail: write the ledger outside
    /// that guard (the second call overwrites: order 1 reads
    /// `.windowBecameKey`, order 2 reads `.appBecameActive`).
    @Test func activateAndBecameKeyInEitherOrderRecordTheFirstClearerOfTheTurn() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let a = openWindow(workspace, hosting: [w], key: true)
        let session = try openRunningPane(workspace, "P", in: w, select: true)
        let token = try registeredToken(workspace, for: session)
        try #require(workspace.attention.isAppActive)

        for round in 1...2 {
            try routeRaise(workspace, session, token: token, promptID: "activate-first-\(round)")
            workspace.dischargeForKeyWindow(reason: .appBecameActive)
            workspace.dischargeForWindow(a, reason: .windowBecameKey)
            #expect(session.attention != .needsYou, "round \(round), activate first: nothing discharged")
            #expect(session.lastDischargeReason == .appBecameActive, "round \(round), activate first: the second clearer overwrote the first")

            try routeRaise(workspace, session, token: token, promptID: "key-first-\(round)")
            workspace.dischargeForWindow(a, reason: .windowBecameKey)
            workspace.dischargeForKeyWindow(reason: .appBecameActive)
            #expect(session.attention != .needsYou, "round \(round), key first: nothing discharged")
            #expect(session.lastDischargeReason == .windowBecameKey, "round \(round), key first: the second clearer overwrote the first")
        }
    }

    // MARK: - Property S3.11: two selection mechanisms, separately observable

    /// **T-S11a (plan correction 2.4).** Selecting a pane writes the
    /// workstream's own memory AND the global selection, and they are
    /// separately observable: selecting `p3` (in `w2`) then `p1` (in `w1`)
    /// leaves `windows.selectedPane(inWorkstream: w2)` at `p3` while the global
    /// `selectedPaneID` and the persisted `appState.selectedPaneId` read
    /// `p1`. Production edit that makes it fail: (a) stop writing
    /// `workstream.selectedPaneId` in `setSelectedPaneID`
    /// (`windows.selectedPane(inWorkstream: w2)` reads `nil`); collapse the two
    /// into one column (`w2`'s memory reads `p1`).
    @Test func selectionWritesTheWorkstreamsOwnMemoryAlongsideTheGlobalSelection() throws {
        let store = FakeWindowStore()
        let workspace = try makeWorkspace(windowStore: store)
        let w1 = try createWorkstream(workspace, "One")
        let w2 = try createWorkstream(workspace, "Two")
        _ = openWindow(workspace, hosting: [w1, w2])
        let p1 = try openRunningPane(workspace, "P1", in: w1)
        let p3 = try openRunningPane(workspace, "P3", in: w2)
        try #require(workspace.windows.selectedPane(inWorkstream: w2) == nil, "premise: no memory before any selection")

        workspace.selectPane(id: p3.id)
        #expect(workspace.windows.selectedPane(inWorkstream: w2) == p3.id)
        #expect(store.selectedPaneByWorkstream[w2] == p3.id, "the memory was not persisted through the window store")

        workspace.selectPane(id: p1.id)

        #expect(workspace.windows.selectedPane(inWorkstream: w1) == p1.id)
        #expect(workspace.windows.selectedPane(inWorkstream: w2) == p3.id, "a selection in w1 changed w2's memory: the two mechanisms were merged")
        #expect(workspace.selectedPaneID == p1.id)
        #expect(workspace.workstreams.selectedPaneID == p1.id, "the global appState selection stopped being written")
    }

    /// **T-S11b (plan correction 2.4).** Two windows: after selecting a pane
    /// in window A's workstream, window B's presented pane is still B's
    /// workstream's own remembered pane. Production edit that makes it
    /// fail: (b) make `presentedPane(inWindow:)` read the global
    /// `selectedPaneID` unconditionally (`presentedPane(inWindow: b)` reads
    /// `p3`). Neither this edit nor (a)'s reddens the other test - that IS
    /// the property.
    @Test func aSelectionInOneWindowNeverChangesWhatAnotherWindowPresents() throws {
        let workspace = try makeWorkspace()
        let w1 = try createWorkstream(workspace, "One")
        let w2 = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [w1])
        let b = openWindow(workspace, hosting: [w2])
        let p3 = try openRunningPane(workspace, "P3", in: w1)
        let p4 = try openRunningPane(workspace, "P4", in: w2)
        workspace.selectPane(id: p4.id)
        try #require(workspace.presentedPane(inWindow: b)?.id == p4.id, "premise: B presents p4 after selecting it")

        workspace.selectPane(id: p3.id)

        #expect(workspace.selectedPaneID == p3.id)
        #expect(workspace.presentedPane(inWindow: a)?.id == p3.id)
        #expect(workspace.presentedPane(inWindow: b)?.id == p4.id, "a selection in A changed what B presents")
    }

    // MARK: - C-C: the two window commands and adoption

    /// **C-C, "Open Workstream in New Window".** `PaneWorkspace` cannot
    /// open a SwiftUI window (plan correction 2.2), so the command records
    /// a `WindowOpenRequest` naming the workstream, and the NEXT adoption
    /// (the window the `Commands` body opened, presenting `nil`) hosts that
    /// workstream and consumes the request - never the reopen chooser's
    /// pick. Production edit that makes it fail: host the reopen target
    /// regardless of a pending request (`hostedWorkstreams` reads
    /// `[first]`); leave the request unconsumed.
    @Test func openWorkstreamInNewWindowRecordsARequestThatTheNextAdoptionHosts() throws {
        let workspace = try makeWorkspace()
        let first = try createWorkstream(workspace, "First")
        let second = try createWorkstream(workspace, "Second")
        try #require(workspace.reopenTarget() == .firstByOrdinal(first), "premise: with nothing pending the chooser would pick first")

        workspace.openWorkstreamInNewWindow(second)
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: second, paneID: nil))

        let opened = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.openWindowIDs == [opened])
        #expect(workspace.windows.hostedWorkstreams(in: opened) == [second])
        #expect(workspace.windows.window(hosting: first) == nil, "the reopen chooser's pick was hosted instead of the requested workstream")
        #expect(workspace.pendingWindowOpen == nil, "the request was not consumed")
    }

    /// **Sidebar Polish (2026-10-14), File > New Window is always empty.**
    /// User report: New Window "opens a new window with a seemingly random
    /// workstream preloaded into it" - the reopen chooser's pick. With an
    /// empty-window request pending, the next adoption hosts nothing even
    /// though the chooser has a pick, and consumes the request. Control: a
    /// later adoption with no request (a Dock reopen) still takes the pick.
    ///
    /// Production edit that makes it fail: let an empty request fall
    /// through to the `reopenTarget()` switch (the window hosts `first`).
    /// That the menu item records the request is `MenuStructureScanTests`'.
    @Test func newWindowAdoptsAnEmptyWindowEvenWhenTheChooserHasAPick() throws {
        let workspace = try makeWorkspace()
        let first = try createWorkstream(workspace, "First")
        _ = try createWorkstream(workspace, "Second")
        try #require(workspace.reopenTarget() == .firstByOrdinal(first), "premise: with nothing pending the chooser would pick first")

        workspace.requestEmptyNewWindow()
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: nil, paneID: nil, isEmptyWindow: true))

        let opened = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.hostedWorkstreams(in: opened).isEmpty, "New Window hosted a workstream")
        #expect(workspace.windows.window(hosting: first) == nil, "the reopen chooser's pick was hosted in the new window")
        #expect(workspace.pendingWindowOpen == nil, "the request was not consumed")

        let reopened = workspace.adoptWindow(presented: nil)
        #expect(reopened != opened)
        #expect(workspace.windows.hostedWorkstreams(in: reopened) == [first], "control: an adoption with no request no longer takes the chooser's pick")
    }

    /// **Sidebar Polish, the relaunch half of "always empty".** A row a
    /// window was quit from keeps its workstreams hosted on disk for the
    /// next launch. `claimEmptyWindow()` never claims such a row (it would
    /// fill the "new" window with those workstreams), but does reuse a row
    /// that hosts nothing rather than creating one per New Window.
    /// Control: `claimWindow()`, the launch path, still reclaims the hosted
    /// row.
    ///
    /// Production edit that makes it fail: route `claimEmptyWindow()`
    /// through `claimWindow()` (it returns the hosted row); always create a
    /// fresh row (the reuse expectation reads a new id).
    @Test func claimEmptyWindowSkipsARelaunchRowStillHostingWorkstreamsAndReusesAnEmptyOne() throws {
        let store = FakeWindowStore()
        let workspace = try makeWorkspace(windowStore: store)
        let one = try createWorkstream(workspace, "One")
        let quitWindow = openWindow(workspace, hosting: [one])
        let emptyWindow = openWindow(workspace, hosting: [])
        workspace.prepareForApplicationQuit()
        workspace.windows.noteWindowWillClose(quitWindow)
        workspace.windows.noteWindowWillClose(emptyWindow)
        try #require(store.hosting == [one: quitWindow], "premise: the quit row keeps its hosting on disk")

        let relaunched = WindowRegistry(store: store)
        relaunched.load()
        let claimed = relaunched.claimEmptyWindow()
        #expect(claimed != quitWindow, "New Window claimed a row still hosting a workstream")
        #expect(claimed == emptyWindow, "New Window did not reuse the closed row that hosts nothing")
        #expect(relaunched.hostedWorkstreams(in: claimed).isEmpty)

        #expect(relaunched.claimWindow() == quitWindow, "control: the launch path no longer reclaims the quit row")
    }

    /// **Launch Window Restore (2026-10-14).** User report: "when i quit
    /// the app, not all of the windows that were open when i quit get
    /// reopened." Four windows open at quit, three hosting workstreams and
    /// one empty. On relaunch the launch window claims the first row, and
    /// its one-shot restore names exactly the other two rows still hosting
    /// workstreams, in ordinal order - never the empty row, never its own.
    /// Each restored window then adopts its own row by id with its
    /// workstream intact. A second take is empty, so Cmd-N or a Dock
    /// reopen never reopens rows on its own.
    ///
    /// Production edit that makes it fail: return every unopened row (the
    /// empty one is named); drop the one-shot flag (the second take repeats
    /// the list); compute the list before the launch window's adoption (its
    /// own row is named).
    @Test func theLaunchWindowRestoresEveryOtherWindowThatWasOpenAtQuit() throws {
        let windowStore = FakeWindowStore()
        let workstreamStore = FakeWorkstreamStore()
        let before = try PerWindowWorkspaceFixture.makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        let one = try createWorkstream(before, "One")
        let two = try createWorkstream(before, "Two")
        let three = try createWorkstream(before, "Three")
        let a = openWindow(before, hosting: [one])
        let b = openWindow(before, hosting: [two])
        let empty = openWindow(before, hosting: [])
        let d = openWindow(before, hosting: [three])
        before.prepareForApplicationQuit()
        for window in [a, b, empty, d] {
            before.windows.noteWindowWillClose(window)
        }
        try #require(windowStore.hosting == [one: a, two: b, three: d], "premise: the quit kept every window's hosting")

        let relaunched = try PerWindowWorkspaceFixture.makeWorkspace(windowStore: windowStore, workstreamStore: workstreamStore)
        let launchWindow = relaunched.adoptWindow(presented: nil)
        try #require(launchWindow == a, "premise: the launch window claims the lowest-ordinal row")

        #expect(relaunched.takeWindowsToRestoreAtLaunch() == [b, d])
        #expect(relaunched.takeWindowsToRestoreAtLaunch().isEmpty, "the restore is not one-shot")

        #expect(relaunched.adoptWindow(presented: b) == b, "a restored window did not claim its own row")
        #expect(relaunched.adoptWindow(presented: d) == d)
        #expect(relaunched.windows.hostedWorkstreams(in: b) == [two])
        #expect(relaunched.windows.hostedWorkstreams(in: d) == [three])
    }

    /// **C-C, "Show Workstream in This Window", amended at P5.3 Amendment 1
    /// (AM-4).** The target is the FRONTMOST window (`frontmostWindowID`):
    /// the key window when there is one; otherwise the last window that
    /// was key while it is still open (the app is merely not frontmost);
    /// otherwise the lowest-ordinal open window. A request is recorded
    /// ONLY when no window is open at all - never merely because nothing is
    /// key, which is the conflation the shipped code carried. Before this
    /// amendment the second step below pinned the opposite (a request with
    /// no key window); that pin is withdrawn, not merely loosened.
    /// Production edit that makes it fail: read `keyWindowID` instead of
    /// `frontmostWindowID` - the state at `7420ada` (step 2 leaves the
    /// hosting at `a` and records a request); host into
    /// `openWindowIDs.first`/the lowest ordinal when nothing is key (step 2
    /// hosts in `a`, the lower ordinal, rather than `b`, the last keyed).
    @Test func showWorkstreamInFrontWindowHostsItInTheFrontmostWindowAndRecordsARequestOnlyWithNoWindowOpen() throws {
        let workspace = try makeWorkspace()
        let w = try createWorkstream(workspace, "W")
        let other = try createWorkstream(workspace, "Other")
        let a = openWindow(workspace, hosting: [other])
        let b = openWindow(workspace, hosting: [w], key: true)
        try #require(workspace.windows.window(hosting: w) == b)

        // 1. A key window: hosted there (moved, since it was in a).
        workspace.showWorkstreamInFrontWindow(other)
        #expect(workspace.windows.window(hosting: other) == b, "the workstream was not moved into the key window")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty)
        #expect(workspace.pendingWindowOpen == nil)

        // 2. The app deactivates: b resigns key, stays open, and is still
        //    the window in front.
        workspace.windows.noteWindowResignedKey(b)
        try #require(workspace.windows.keyWindowID == nil, "premise: no key window")
        try #require(workspace.windows.openWindowIDs == [a, b], "premise: both windows still open")
        workspace.windows.host(workstream: other, in: a)

        workspace.showWorkstreamInFrontWindow(other)
        #expect(workspace.windows.window(hosting: other) == b, "with no key window but b still the last-keyed open window, the workstream was hosted in \(String(describing: workspace.windows.window(hosting: other))) rather than b")
        #expect(workspace.pendingWindowOpen == nil, "a request was recorded while a window was open to show the workstream")

        // 3. No window open at all: hosting unchanged, a request recorded.
        workspace.windows.noteWindowWillClose(a)
        workspace.windows.noteWindowWillClose(b)
        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: zero windows")

        workspace.showWorkstreamInFrontWindow(other)
        #expect(workspace.windows.window(hosting: other) == nil, "with no window open the hosting changed")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: other, paneID: nil))
    }

    /// **Rows F8'/W2 composed.** Adoption with nothing pending hosts the
    /// reopen chooser's pick in a window that hosts nothing, and leaves a
    /// claimed row that ALREADY hosts a workstream (a relaunch: the
    /// persisted `workstream.windowId` still names it) exactly as it was,
    /// never adding the chooser's pick beside it. Production edit that
    /// makes it fail: always host the pick (the relaunched window hosts
    /// two).
    @Test func adoptingWithNothingPendingHostsTheReopenTargetsPickAndLeavesAnAlreadyHostingRowAlone() throws {
        let store = FakeWindowStore()
        let workspace = try makeWorkspace(windowStore: store)
        let first = try createWorkstream(workspace, "First")
        let second = try createWorkstream(workspace, "Second")

        let fresh = workspace.adoptWindow(presented: nil)
        #expect(workspace.windows.hostedWorkstreams(in: fresh) == [first])
        #expect(workspace.windows.window(hosting: second) == nil)

        // A relaunch: a persisted row that still hosts `second`, and a
        // fresh registry that has loaded it.
        let relaunchStore = FakeWindowStore()
        let persisted = relaunchStore.seedWindow(ordinal: 0)
        let relaunched = try makeWorkspace(windowStore: relaunchStore)
        let rFirst = try createWorkstream(relaunched, "First")
        let rSecond = try createWorkstream(relaunched, "Second")
        relaunchStore.seedHosting(workstream: rSecond, in: persisted.id)
        relaunched.windows.load()
        try #require(relaunched.windows.window(hosting: rSecond) == persisted.id, "premise: the persisted hosting loaded")

        let adopted = relaunched.adoptWindow(presented: nil)

        #expect(adopted == persisted.id)
        #expect(relaunched.windows.hostedWorkstreams(in: adopted) == [rSecond], "adoption re-hosted into a window that already hosts")
        #expect(relaunched.windows.window(hosting: rFirst) == nil)
    }

    /// **Quit keeps a window's workstreams (2026-09-24 defect).** A window
    /// hosting three workstreams, closed by AppKit during Cmd-Q (after
    /// `prepareForApplicationQuit()`), keeps all three hosted on disk, and
    /// a relaunch's adoption of that row shows all three - not the one
    /// `reopenTarget()` would pick for an empty row. The control half: the
    /// same close WITHOUT the quit mark still unhosts (a user closing a
    /// window is unchanged). Production edit that makes it fail: drop the
    /// `isApplicationTerminating` guard in `WindowRegistry.closeWindow(_:)`
    /// (the store's hosting empties; the relaunch hosts one), or never
    /// call `beginApplicationTermination()` from `prepareForApplicationQuit()`.
    @Test func aWindowClosedByQuitKeepsEveryWorkstreamHostedForRelaunch() throws {
        // Control: a user-driven close unhosts, on disk too.
        let controlStore = FakeWindowStore()
        let control = try makeWorkspace(windowStore: controlStore)
        let c1 = try createWorkstream(control, "One")
        let c2 = try createWorkstream(control, "Two")
        let controlWindow = openWindow(control, hosting: [c1, c2])
        control.windows.noteWindowWillClose(controlWindow)
        #expect(controlStore.hosting.isEmpty, "control: a plain window close no longer unhosts")

        let store = FakeWindowStore()
        let workspace = try makeWorkspace(windowStore: store)
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let three = try createWorkstream(workspace, "Three")
        let window = openWindow(workspace, hosting: [one, two, three])
        try #require(store.hosting.count == 3, "premise: three hostings persisted")

        workspace.prepareForApplicationQuit()
        workspace.windows.noteWindowWillClose(window)

        #expect(!workspace.windows.openWindowIDs.contains(window), "the quit close left the window open")
        #expect(store.hosting == [one: window, two: window, three: window], "the quit close unhosted on disk")

        let relaunched = WindowRegistry(store: store)
        relaunched.load()
        let adopted = relaunched.claimWindow()
        #expect(adopted == window, "the relaunch did not reclaim the quit window's row")
        #expect(Set(relaunched.hostedWorkstreams(in: adopted)) == [one, two, three], "the relaunch did not restore every hosted workstream")
    }

    // MARK: - Row W12: the attention surface is the open-window set

    /// **Row W12, the wiring.** `PaneWorkspace.init` wires
    /// `attention.anyAttentionSurfaceExists` to the registry: false with
    /// zero windows, true with one open window that hosts NOTHING (the
    /// status bar renders the global count regardless of hosting), false
    /// again once it closes. Read directly, never by routing a raise (the
    /// real notifier would post). Production edit that makes it fail:
    /// leave the closure at its `{ true }` default (the zero-window read
    /// is `true`); wire it to "hosts a workstream" (the empty window reads
    /// `false`).
    @Test func theAttentionSurfaceFollowsTheOpenWindowSetNotHosting() throws {
        let workspace = try makeWorkspace()
        try #require(workspace.windows.openWindowIDs.isEmpty)

        // P5.3 Amendment 2 (A2-5): the `workspace.anyAttentionSurfaceExists`
        // read that used to sit beside each of these drove a production-dead
        // forwarder and asserted nothing the wired closure's read does not;
        // deleted rather than repointed.
        #expect(workspace.attention.anyAttentionSurfaceExists() == false, "zero windows read as an attention surface")

        let empty = openWindow(workspace, hosting: [])
        try #require(workspace.windows.hostedWorkstreams(in: empty).isEmpty, "premise: the window hosts nothing")
        #expect(workspace.attention.anyAttentionSurfaceExists() == true, "an open window hosting nothing did not count as a surface")

        workspace.windows.noteWindowWillClose(empty)
        #expect(workspace.attention.anyAttentionSurfaceExists() == false)
    }
}
