import AppKit
import Foundation
import Observation
import Testing
@testable import Flightdeck

/// The geometry-broadcast contract (P1 design note 5.4, re-scoped per
/// window at P5.3, rows C12 and C13): every live session whose workstream a
/// window hosts, attached or not, is told that window's pane-content size
/// and no other window's; a pane opening into a window that has never laid
/// out is seeded from the app-wide last size as an explicit fallback; and
/// `attach(to:)` re-asserts the ioctl unconditionally on top of all that.
///
/// Like `PaneWorkspaceTests`, every pane here is opened through
/// `PaneWorkspace.openPane(...)`, which builds its `PaneSession`s with a
/// `locator` injected through `PaneWorkspace.init(locator:)` - never
/// through the real `FlightdeckClaudePath` `UserDefaults.standard` override
/// key. `makeWorkspace()` hands every workspace a scripted locator, built
/// the same way `PaneSessionLifecycleTests.succeedingLocator()` builds one,
/// against a throwaway `UserDefaults` suite. There is therefore nothing
/// process-wide to mutate and nothing to restore, so this suite is not
/// `.serialized`: every test body constructs its own workspace and its own
/// scripted locator, so there is no shared mutable state to race over
/// regardless of interleaving.
@MainActor
@Suite("PaneWorkspace geometry broadcast")
struct PaneWorkspaceGeometryTests {

    /// A `CLIExecutableLocator` scripted to resolve to `/bin/ls`
    /// deterministically, backed by a throwaway `UserDefaults` suite with
    /// no override key ever set - mirrors
    /// `PaneSessionLifecycleTests.succeedingLocator()` one layer down.
    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.workspace-geometry-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// `branchProbe` overridden to a fixed "not a repository" result, same
    /// as `PaneWorkspaceTests.makeWorkspace` and for the same reason (F1):
    /// every `openPane` call now triggers a branch probe, and without this
    /// override every `openPane` in this suite would fork a real `git`
    /// subprocess in the background.
    ///
    /// P2: also passes `workstreamStore: FakeWorkstreamStore()` - `PaneWorkspace
    /// .init` opens the REAL default (test-host-redirected, but still
    /// PID-shared) database whenever `workstreamStore` is left `nil`, even if
    /// `registryStore` is supplied; only supplying BOTH overrides routes to
    /// `FlightdeckDatabase.inMemoryPlaceholder()`, so every test in this
    /// suite gets its own fully isolated in-memory workstream store, never one
    /// shared across concurrently-running tests. P5.3: and a
    /// `FakeWindowStore`, since geometry is now per window. No default
    /// workstream and no default window: every test builds exactly the
    /// windows it reasons about.
    private func makeWorkspace() -> PaneWorkspace {
        PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )
    }

    private func port(for session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort)
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-workspace-geometry-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func createWorkstream(_ workspace: PaneWorkspace, _ name: String) throws -> WorkstreamID {
        try #require(workspace.createWorkstream(name: name)).id
    }

    /// Claims a window and hosts `workstreams` in it. Deliberately does
    /// NOT broadcast: which windows have laid out, and at what size, is
    /// what these tests reason about.
    private func openWindow(_ workspace: PaneWorkspace, hosting workstreams: [WorkstreamID]) -> WindowID {
        let window = workspace.windows.claimWindow()
        for workstream in workstreams {
            workspace.windows.host(workstream: workstream, in: window)
        }
        return window
    }

    // MARK: - Row C12: the broadcast is window-scoped, and still reaches detached panes

    /// **Row C12, property S3.3 - the P5.3 rewrite of
    /// `geometryBroadcastReachesEverySessionRegardlessOfAttachment`.** The
    /// "regardless of attachment" half survives verbatim: NO pane here is
    /// ever attached to any `NSView` (`isTerminalViewAttachedForTesting` is
    /// checked), so the ONLY way any of them can receive a second geometry
    /// is the broadcast, and `attach(to:)`'s own `force: true` re-assert
    /// (which would mask a misrouted broadcast) is never in play. The
    /// "every session" half becomes "every session in THAT window, and no
    /// session outside it": two windows, two workstreams, one pane each,
    /// both laid out at 800x600 first so both spawn; then window A alone
    /// is re-laid-out at a deliberately very different size, and only A's
    /// pane gets a new winsize. The POSITIVE half (`fakeA.windowSizes`
    /// grew by one) is asserted alongside the negative, so a filter that
    /// reaches nobody cannot pass; then the symmetric broadcast on B moves
    /// B's pane and not A's.
    ///
    /// Production edit that makes it fail: drop the window filter in
    /// `contentSizeDidChange(windowID:size:)` and loop `panes` -
    /// `fakeB.windowSizes.count` moves from `beforeB` to `beforeB + 1` on
    /// A's broadcast (the state before implementation). Or filter so
    /// tightly nobody is reached - `fakeA` stays at `beforeA`.
    @Test func geometryBroadcastReachesEveryDetachedSessionInThatWindowAndNoSessionOutsideIt() throws {
        let workspace = makeWorkspace()
        let one = try createWorkstream(workspace, "One")
        let two = try createWorkstream(workspace, "Two")
        let a = openWindow(workspace, hosting: [one])
        let b = openWindow(workspace, hosting: [two])
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 800, height: 600))
        workspace.contentSizeDidChange(windowID: b, size: CGSize(width: 800, height: 600))

        let paneA = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: one, select: false)
        let paneB = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: two, select: false)
        let fakeA = try port(for: paneA)
        let fakeB = try port(for: paneB)

        // Positive proof: both really spawned via the initial
        // `applyGeometry(size:)` at open time, and neither is attached to
        // any view.
        try #require(paneA.state == .running && paneB.state == .running, "premise: both panes spawned")
        try #require(!paneA.isTerminalViewAttachedForTesting)
        try #require(!paneB.isTerminalViewAttachedForTesting)
        let beforeA = fakeA.windowSizes.count
        let beforeB = fakeB.windowSizes.count

        // A deliberately very different size, so the recomputed cell grid
        // is essentially guaranteed to differ from whatever 800x600
        // produced - not a size that could coincidentally no-op the
        // broadcast's `force: false` skip.
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 1400, height: 900))

        #expect(fakeA.windowSizes.count == beforeA + 1, "the broadcast on A did not reach A's detached pane")
        #expect(fakeB.windowSizes.count == beforeB, "the broadcast on A reached a pane in window B")
        #expect(!paneA.isTerminalViewAttachedForTesting)
        #expect(!paneB.isTerminalViewAttachedForTesting)

        workspace.contentSizeDidChange(windowID: b, size: CGSize(width: 1400, height: 900))

        #expect(fakeB.windowSizes.count == beforeB + 1, "the broadcast on B did not reach B's detached pane")
        #expect(fakeA.windowSizes.count == beforeA + 1, "the broadcast on B reached a pane in window A")
    }

    /// A pane whose workstream is hosted NOWHERE gets no broadcast from any
    /// window (it keeps its last geometry until attach), and the map is
    /// forgotten on close: after `closeWindow`, a broadcast naming the
    /// closed window's id reaches nothing. The paired positive: the same
    /// pane, re-hosted in a laid-out window, is reached again.
    ///
    /// **Fixture amended at P5.3 Amendment 1 (AM-6).** This used to open
    /// the pane into "Nowhere" while window `a` was open and rely on the
    /// workstream staying unhosted. Under AM-6 `openPane` hosts an unhosted
    /// workstream in the front window (`hostIfUnhosted`, which
    /// `PaneWorkspaceAmendmentTests.openingAPaneIntoAnUnhostedWorkstreamBringsItIntoTheFrontWindow`
    /// pins), so that premise is no longer a state production presents.
    /// The state that survives is **row C4's**: the pane opens in a second
    /// window `b` that hosts "Nowhere", laid out so the pane spawns at `b`'s
    /// size, and then `b` is CLOSED - `closeWindow` unhosts every
    /// workstream the window showed and leaves the child running (property
    /// S3.2). That is the production route to "a live pane whose
    /// workstream is shown nowhere": the user closed the window it was in.
    /// No explicit `host(workstream:in: nil)` is needed; the unhost is the
    /// close's own effect, asserted as the premise below. The assertions
    /// are unchanged.
    ///
    /// Production edit that makes it fail: broadcast to every pane whose
    /// workstream is not hosted ELSEWHERE (the unhosted pane moves on `a`'s
    /// broadcast); keep the closed window's hosting (`a`'s broadcast after
    /// its close still reaches `paneHosted`; and the premise below fails
    /// first, since `b`'s close would leave "Nowhere" hosted).
    @Test func anUnhostedPaneGetsNoBroadcastAndAClosedWindowsBroadcastReachesNothing() throws {
        let workspace = makeWorkspace()
        let hosted = try createWorkstream(workspace, "Hosted")
        let nowhere = try createWorkstream(workspace, "Nowhere")
        let a = openWindow(workspace, hosting: [hosted])
        let b = openWindow(workspace, hosting: [nowhere])
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 800, height: 600))
        workspace.contentSizeDidChange(windowID: b, size: CGSize(width: 800, height: 600))
        let paneHosted = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "H", workstreamID: hosted, select: false)
        let paneNowhere = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "N", workstreamID: nowhere, select: false)
        let fakeHosted = try port(for: paneHosted)
        let fakeNowhere = try port(for: paneNowhere)
        try #require(paneHosted.state == .running && paneNowhere.state == .running, "premise: both spawned, each seeded by its own window")

        // Row C4: the window showing "Nowhere" closes. Its workstream is
        // unhosted and its pane keeps running (S3.2) - the state under test.
        workspace.windows.noteWindowWillClose(b)
        try #require(workspace.windows.window(hosting: nowhere) == nil, "premise: closing b left its workstream hosted")
        try #require(paneNowhere.state == .running, "premise: closing b touched the child")
        let beforeHosted = fakeHosted.windowSizes.count
        let beforeNowhere = fakeNowhere.windowSizes.count

        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 1400, height: 900))
        #expect(fakeHosted.windowSizes.count == beforeHosted + 1)
        #expect(fakeNowhere.windowSizes.count == beforeNowhere, "a pane in an unhosted workstream received a window's broadcast")

        workspace.windows.noteWindowWillClose(a)
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 600, height: 400))
        #expect(fakeHosted.windowSizes.count == beforeHosted + 1, "a broadcast for a closed window reached a pane")

        let c = openWindow(workspace, hosting: [nowhere])
        workspace.contentSizeDidChange(windowID: c, size: CGSize(width: 1400, height: 900))
        #expect(fakeNowhere.windowSizes.count == beforeNowhere + 1, "the positive control was not reached once hosted")
    }

    // MARK: - Row C13: seeding a pane that opens into a never-laid-out window

    /// **Row C13, the three-step seeding chain.** Window A laid out at
    /// 1200x800, then window C at 600x400 (so the APP-WIDE last size is
    /// 600x400 and differs from A's own); window B never laid out. A pane
    /// opening into B's workstream spawns at the app-wide fallback (its
    /// grid equals a control pane's in C); a pane opening into A's
    /// workstream spawns at A's OWN size (its grid equals nothing seeded
    /// from 600x400 and is wider). Grids are compared through
    /// `gridSizeForTesting` (cols/rows), never pixel sizes, since the
    /// pixel scale depends on the build host's screen.
    ///
    /// Production edit that makes it fail: seed from the app-wide
    /// `lastContentSize` regardless of window (the pane in A gets the
    /// 600x400 grid, `paneInA.grid == paneInB.grid` - the state before
    /// implementation); drop the fallback (the pane in B stays `.idle`).
    @Test func aPaneOpeningIntoANeverLaidOutWindowSpawnsAtTheAppWideFallbackWhileALaidOutWindowSeedsItsOwnSize() throws {
        let workspace = makeWorkspace()
        let inA = try createWorkstream(workspace, "InA")
        let inB = try createWorkstream(workspace, "InB")
        let inC = try createWorkstream(workspace, "InC")
        let a = openWindow(workspace, hosting: [inA])
        _ = openWindow(workspace, hosting: [inB])
        let c = openWindow(workspace, hosting: [inC])
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 1200, height: 800))
        workspace.contentSizeDidChange(windowID: c, size: CGSize(width: 600, height: 400))
        try #require(workspace.lastContentSize == CGSize(width: 600, height: 400), "premise: the app-wide last size is C's")

        let control = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Control", workstreamID: inC, select: false)
        let paneInB = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "B", workstreamID: inB, select: false)
        let paneInA = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "A", workstreamID: inA, select: false)

        try #require(control.state == .running, "premise: the control spawned at C's size")
        #expect(paneInB.state == .running, "the pane in the never-laid-out window did not spawn: the app-wide fallback is missing")
        #expect(paneInA.state == .running)
        let controlGrid = control.gridSizeForTesting
        let gridB = paneInB.gridSizeForTesting
        let gridA = paneInA.gridSizeForTesting
        #expect(gridB.cols == controlGrid.cols && gridB.rows == controlGrid.rows, "the pane in B was not seeded from the app-wide fallback: \(gridB) vs control \(controlGrid)")
        #expect(gridA.cols > gridB.cols, "the pane in A was seeded from the app-wide size, not A's own 1200x800: \(gridA) vs \(gridB)")
        #expect(!(gridA.cols == gridB.cols && gridA.rows == gridB.rows))
    }

    /// Fixture size (1200x800) is deliberately far from SwiftTerm's
    /// unlaid-out default grid (80x25 at 0x0 device pixels), so this
    /// discriminates a real fix from a coincidental pass. Fails if
    /// `openPane`'s seeding step were deleted - the session would then stay
    /// `.idle` with no geometry at all (`state` would read `.idle`, not
    /// `.running`, and `fake.windowSizes` would be empty) rather than
    /// spawning at real geometry despite never being attached to any view.
    @Test func paneOpenedAfterAContentSizeIsKnownSpawnsAtRealGeometryWithoutEverBeingAttached() throws {
        let workspace = makeWorkspace()
        let workstream = try createWorkstream(workspace, "M")
        let window = openWindow(workspace, hosting: [workstream])
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 1200, height: 800))

        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Never Attached", workstreamID: workstream)
        let fake = try port(for: session)

        #expect(!session.isTerminalViewAttachedForTesting)
        #expect(session.state == .running)
        // Non-trapping access with an explicit assertion first: `[0]` on an
        // empty array would crash the whole test PROCESS rather than fail
        // this test cleanly if `openPane`'s `applyGeometry` seed were
        // deleted (the count assertion above would already have failed,
        // but a subscript still traps before that failure is ever
        // reported).
        let size = try #require(fake.windowSizes.first)
        #expect(size.ws_xpixel > 0)
        #expect(size.ws_ypixel > 0)
        #expect(size.ws_col != 80 || size.ws_row != 25)
    }

    /// Fails if `attach(to:)`'s `.running` case dropped its
    /// `applyWindowSize(context: "attach", force: true)` call, or if
    /// `force: true` there were weakened to `force: false` - either edit
    /// would make this test's second `windowSizes` entry never appear,
    /// since the grid is UNCHANGED across the attach (unlike the broadcast
    /// test above, which uses a different size specifically so `force:
    /// false`'s no-op skip is never in play).
    @Test func attachReappliesWinsizeWithForceEvenWhenTheGridIsUnchanged() throws {
        let workspace = makeWorkspace()
        let workstream = try createWorkstream(workspace, "M")
        let window = openWindow(workspace, hosting: [workstream])
        let contentSize = CGSize(width: 900, height: 600)
        workspace.contentSizeDidChange(windowID: window, size: contentSize)

        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Reattaching", workstreamID: workstream)
        let fake = try port(for: session)
        #expect(session.state == .running)
        // Positive proof: spawned at real geometry already, one winsize
        // recorded before the attach under test.
        #expect(fake.windowSizes.count == 1)

        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        session.attach(to: container)

        #expect(fake.windowSizes.count == 2)
    }

    // MARK: - The layout-pass write must not participate in Observation

    /// Records which tracked properties announced a change. `onChange`
    /// fires synchronously on the mutating actor, once per registration,
    /// so one registration per property gives a per-property answer
    /// rather than "something fired".
    @MainActor
    private final class FiredSet {
        private(set) var names: Set<String> = []
        func insert(_ name: String) { names.insert(name) }
    }

    /// **The crash the 2026-09-13 manual pass found.** `contentSizeDidChange
    /// (windowID:size:)` is called from `PaneContainerView.layout()`, i.e.
    /// from INSIDE AppKit's layout pass. It writes `lastContentSize` and
    /// `windows.contentSizes`; while either is an Observation-tracked
    /// property, the write invalidates any SwiftUI view whose body touched
    /// the workspace, mid-layout, and AppKit raises out of
    /// `-[NSWindow _postWindowNeedsLayout]` (`EXC_BREAKPOINT` via
    /// `+[NSApplication _crashOnException:]`). Neither property is read by
    /// any view (verified by grep at the time of writing: the only readers
    /// are `openPane`'s seeding chain and the resume path), so neither has
    /// any business notifying.
    ///
    /// Asserted through Observation itself, never through a source scan: a
    /// tracking closure registered over each property must NOT fire when
    /// the production entry point writes it. Positive control in the same
    /// body, so a tracking that was never registered cannot pass for "did
    /// not fire": a tracking over `windows.hosting`, read exactly the way
    /// `WorkstreamRailView.body` reads it (`hostedWorkstreams(in:)`) and so
    /// genuinely required to notify, DOES fire on `host(workstream:in:)`.
    /// And both values are still readable and correct afterward, with the
    /// broadcast still delivered, so the fix cannot be "stop writing them"
    /// (the seeding chain reads both).
    ///
    /// Production edit that makes it fail: the state at `00a7a9c` -
    /// `WindowRegistry.contentSizes` and `PaneWorkspace.lastContentSize`
    /// declared as tracked stored properties (no `@ObservationIgnored`).
    /// Either one tracked fails its own named assertion. Deleting the
    /// writes instead fails the value assertions; dropping `@Observable`
    /// from `WindowRegistry` fails the positive control.
    @Test func theLayoutPassWriteOfContentSizeNotifiesNoObserver() throws {
        let workspace = makeWorkspace()
        let workstream = try createWorkstream(workspace, "Crashing")
        let control = try createWorkstream(workspace, "Control")
        let window = openWindow(workspace, hosting: [workstream])
        // A hosted pane opened BEFORE any layout, so the call under test
        // takes the full path the crash stack took: store both sizes, then
        // broadcast into a non-empty hosted set (which is what spawns it).
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Hosted", workstreamID: workstream, select: false)
        let fake = try port(for: session)
        try #require(workspace.lastContentSize == nil, "premise: no layout has happened yet")
        try #require(workspace.windows.contentSizes[window] == nil, "premise: the window has not laid out yet")
        try #require(session.state == .idle, "premise: with no size known the pane waits for the broadcast")
        try #require(workspace.windows.window(hosting: control) == nil, "premise: the control workstream is hosted nowhere yet")

        let fired = FiredSet()
        withObservationTracking {
            _ = workspace.lastContentSize
        } onChange: {
            MainActor.assumeIsolated { fired.insert("lastContentSize") }
        }
        withObservationTracking {
            _ = workspace.windows.contentSizes
        } onChange: {
            MainActor.assumeIsolated { fired.insert("windows.contentSizes") }
        }
        withObservationTracking {
            _ = workspace.windows.hostedWorkstreams(in: window)
        } onChange: {
            MainActor.assumeIsolated { fired.insert("windows.hosting") }
        }

        let size = CGSize(width: 800, height: 600)
        workspace.contentSizeDidChange(windowID: window, size: size)

        #expect(!fired.names.contains("lastContentSize"), "PaneWorkspace.lastContentSize notified an observer from the layout-pass write; no view reads it, and a tracked write mid-layout is the crash")
        #expect(!fired.names.contains("windows.contentSizes"), "WindowRegistry.contentSizes notified an observer from the layout-pass write; no view reads it, and a tracked write mid-layout is the crash")
        #expect(!fired.names.contains("windows.hosting"), "premise: the write under test touched hosting, so the control below is not a control")

        // The behaviour that must not regress alongside the fix: both
        // values are stored and readable (the seeding chain reads them),
        // and the broadcast still reached the hosted pane.
        #expect(workspace.lastContentSize == size)
        #expect(workspace.windows.contentSizes[window] == size)
        #expect(session.state == .running, "the broadcast no longer spawns the hosted pane")
        #expect(fake.windowSizes.count == 1, "the broadcast no longer reaches the hosted pane: \(fake.windowSizes.count) winsize(s)")

        // Positive control: the tracking mechanism this test relies on
        // really does fire for a property a view reads.
        workspace.windows.host(workstream: control, in: window)
        #expect(fired.names.contains("windows.hosting"), "positive control: a tracking over windows.hosting did not fire on host(workstream:in:), so the negatives above prove nothing")
    }
}
