import AppKit
import Darwin
import Foundation
import Testing
import os
@testable import Flightdeck

/// P5.1 launch-time delegate wiring (plan `2026-09-11 Launch Wiring Defect -
/// Plan`, section 5: tests L1-L5 and N1-N3).
///
/// **L1 through L4 assert against the REAL launch, not a fixture.**
/// `FlightdeckTests` is hosted by `Flightdeck.app` itself, so by the time
/// any test here runs, the production `FlightdeckAppDelegate
/// .applicationDidFinishLaunching` has already executed for this process
/// (`SignalPolicyTests` leans on exactly this; `PaneWorkspace.bootstrap()`'s
/// doc comment states it again). `FlightdeckAppDelegate.launchedInstance` is
/// therefore populated by the app's own startup or by nothing at all - no
/// test in this file constructs the launched delegate, and none may call
/// `applicationDidFinishLaunching` on a delegate it built (that would
/// overwrite `launchedInstance` with a test object and corrupt L1-L4).
///
/// L5, N2 and N3 construct their OWN delegate over an injected, fake-backed
/// workspace and call `installLaunchWiring()` directly; they never touch the
/// launched instance. Workspace construction follows the recipe at
/// `PaneWorkspaceTests.makeWorkspace` verbatim: both store overrides
/// supplied (so `PaneWorkspace.init` takes `FlightdeckDatabase
/// .inMemoryPlaceholder()` and never opens the real, test-host-redirected
/// but PID-shared database), `FakeChildProcessPort`, a throwaway
/// `UserDefaults` locator, a stubbed branch probe, `spawnPermittedOverride:
/// true`, `quitDrainDuration: 0.05`. **No test here ever constructs a bare
/// `PaneWorkspace()`.**
///
/// `@MainActor` explicitly: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is
/// set on the app target only, and every type touched here
/// (`FlightdeckAppDelegate`, `PaneWorkspace`, `PaneSession`) is main-actor
/// isolated.
@MainActor
@Suite("FlightdeckAppDelegate launch wiring")
struct FlightdeckAppDelegateLaunchWiringTests {

    // MARK: - Fixtures (PaneWorkspaceTests.makeWorkspace, verbatim in substance)

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.launch-wiring-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName), "UserDefaults(suiteName:) returned nil for a fresh suite name")
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeWorkspace() throws -> (workspace: PaneWorkspace, workstream: WorkstreamID) {
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: try Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        let workstream = try #require(workspace.createWorkstream(name: "M"), "createWorkstream returned nil on a fresh in-memory workspace").id
        return (workspace, workstream)
    }

    /// P5.3: geometry is per window. Claims one window, hosts every
    /// workstream not yet hosted anywhere in it, makes it key, and
    /// broadcasts 800x600 to it - the state production presents when one
    /// window shows the rail. Key by default because `revealPane(id:)`
    /// (N2's `onNotificationTapped`) discharges through `setSelectedPaneID`
    /// only in the key window while the app is active (D1).
    private func layOut(_ workspace: PaneWorkspace) {
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        for workstream in workspace.workstreams.workstreams where workspace.windows.window(hosting: workstream.id) == nil {
            workspace.windows.host(workstream: workstream.id, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
    }

    private func port(for session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort, "session.port is not the FakeChildProcessPort the fixture injected")
    }

    private func makeTempDirectory() throws -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-launch-wiring-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// Opens one pane through `PaneWorkspace.openPane` (never `PaneSession`
    /// directly) after giving the workspace real content geometry, so the
    /// pane spawns against its fake port and reaches `.running` - the state
    /// `PaneSession.attention` requires before it can ever read `.needsYou`.
    private func openRunningPane(in workspace: PaneWorkspace, workstream: WorkstreamID, name: String, select: Bool) throws -> PaneSession {
        let session = workspace.openPane(projectID: nil, folderPath: try makeTempDirectory(), displayName: name, workstreamID: workstream, select: select)
        try #require(session.state == .running, "fixture premise: the pane did not reach .running against its fake port")
        return session
    }

    // MARK: - L1-L4: the real launch

    /// **L1, safety property P1, matrix row 1.** After the real launch, both
    /// delegate closures are non-nil, with no view involved. This is the
    /// reported symptom itself: `ConsoleRootView.onAppear`'s
    /// `NSApp.delegate as? FlightdeckAppDelegate` cast never succeeds, so
    /// neither closure has ever been assigned in any build to date.
    ///
    /// Production edit that makes it fail: delete the `installLaunchWiring()`
    /// call from `applicationDidFinishLaunching` (red on `onTerminate ==
    /// nil`), or delete the `launchedInstance = self` assignment (red at the
    /// `#require`, a DIFFERENT failure text - which is the point of setting
    /// `launchedInstance` before wiring: "launch never recorded itself" and
    /// "wiring never ran" stay distinguishable).
    @Test func theRealLaunchAssignedBothClosures() throws {
        let launched = try #require(
            FlightdeckAppDelegate.launchedInstance,
            "FlightdeckAppDelegate.launchedInstance is nil: applicationDidFinishLaunching never recorded the live delegate for this process"
        )
        #expect(launched.onTerminate != nil, "onTerminate is nil after the real launch: Cmd-Q would run no quit teardown at all")
        #expect(launched.onNotificationTapped != nil, "onNotificationTapped is nil after the real launch: tapping the attention notification would select nothing")
    }

    /// **L2, safety property P5's "does it run" half, matrix row 1.** The
    /// same real launch BOTH installed the SIGPIPE policy from its own
    /// `.appLaunch` call site AND ran the wiring - two facts about one
    /// launch, no ordering claim. `installSource` is first-caller-wins and
    /// the launch precedes every test, so anything other than `.appLaunch`
    /// means the launch's own install was displaced or removed. WHICH ran
    /// first is not observable from state after the fact; that is
    /// `LaunchWiringSourceScanTests` S5's job (it pins `SignalPolicy
    /// .install` as the first statement of `applicationDidFinishLaunching`).
    ///
    /// Production edit that makes it fail: remove `SignalPolicy.install(source:
    /// .appLaunch)` from `applicationDidFinishLaunching` (`installSource` is
    /// then either nil or `.processRunner`), or remove the
    /// `installLaunchWiring()` call (`launchWiringRunCount` stays 0).
    @Test func theRealLaunchInstalledTheSignalPolicyAndRanTheWiring() throws {
        #expect(SignalPolicy.installSource == .appLaunch, "the process-wide SIGPIPE policy was not installed by the app's own launch path")
        let launched = try #require(FlightdeckAppDelegate.launchedInstance, "launchedInstance is nil: the real launch never recorded itself")
        #expect(launched.launchWiringRunCount >= 1, "the real launch never ran installLaunchWiring()")
    }

    /// **L3, safety property P4, matrix row 4.** The launched delegate's
    /// wiring ran exactly once. A count, not a guard: a `hasWired`-style
    /// guard would MASK a second call site; the count REPORTS it.
    ///
    /// Production edit that makes it fail: call `installLaunchWiring()` a
    /// second time at the end of `applicationDidFinishLaunching` (red on
    /// `2 == 1`), or never call it (red on `0 == 1`).
    @Test func launchWiringRanExactlyOnce() throws {
        let launched = try #require(FlightdeckAppDelegate.launchedInstance, "launchedInstance is nil: the real launch never recorded itself")
        let count = launched.launchWiringRunCount
        #expect(count == 1, "installLaunchWiring() ran \(count) time(s) on the launched delegate; exactly 1 is the property")
    }

    /// **L4, safety property P2, matrix rows 20 and 21 - observation
    /// rewritten at P5.3 (row W24, the standing obligation discharged).**
    /// The workspace the launched delegate owns (the one the quit ladder
    /// will tear down) is the workspace the window actually rendered. The
    /// property is unchanged; the OBSERVATION is not. Until P5.3 the
    /// discriminator was `hasBootstrappedForTesting`, valid only while
    /// `ConsoleRootView.onAppear` was `bootstrap()`'s sole caller; P5.3
    /// moved `bootstrap()` to `applicationDidFinishLaunching`, so that flag
    /// became `true` on the delegate's workspace regardless of what the
    /// scene rendered, and the accessor was retired. The observation now
    /// is one only the SCENE can produce: `consoleRootViewAppearances`,
    /// incremented by `ConsoleRootView.onAppear` and by nothing else
    /// (`LaunchWiringSourceScanTests` T-S10 pins that single call site,
    /// which is what keeps this from going vacuous again).
    ///
    /// Bounded poll rather than an immediate read: the test harness starts
    /// after `applicationDidFinishLaunching`, and the window's first layout
    /// pass (which fires `onAppear`) is not guaranteed to have completed on
    /// the same run-loop turn. Two seconds of yielding is the cap; under
    /// the failing condition it never flips, so the cost of a red is the
    /// cap and nothing hangs.
    ///
    /// Production edit that makes it fail: reintroduce `@State private var
    /// workspace = PaneWorkspace()` in `FlightdeckApp` and hand THAT to
    /// `ConsoleRootView` while leaving the delegate's own (the plan's P2
    /// falsifier) - the delegate's workspace is then never appeared-in and
    /// this is red on `consoleRootViewAppearances == 0`. Or delete the
    /// `noteConsoleRootViewAppeared()` call from `onAppear` (also red
    /// here, and T-S10 names the missing caller) - which is the state
    /// before implementation.
    @Test func theLaunchedDelegatesWorkspaceIsTheOneTheSceneWouldRender() async throws {
        let launched = try #require(FlightdeckAppDelegate.launchedInstance, "launchedInstance is nil: the real launch never recorded itself")
        let workspace = launched.workspace
        Log.ui.info("L4: launched delegate \(String(describing: ObjectIdentifier(launched)), privacy: .public) owns workspace \(String(describing: ObjectIdentifier(workspace)), privacy: .public)")

        let deadline = Date().addingTimeInterval(2.0)
        while workspace.consoleRootViewAppearances < 1, Date() < deadline {
            await Task.yield()
        }

        #expect(
            workspace.consoleRootViewAppearances >= 1,
            "the launched delegate's PaneWorkspace was never appeared-in by ConsoleRootView: the scene rendered a DIFFERENT PaneWorkspace instance than the one Cmd-Q will tear down (or onAppear no longer calls noteConsoleRootViewAppeared())"
        )
    }

    /// **T-F8, P5.3 row F8' (re-scoped per plan correction 2.1) and row
    /// W1 (measured at settle S0.1).** The real launch: the delegate ran
    /// its own bootstrap exactly once (C-A), the closures are wired, the
    /// registries loaded without failure, and exactly ONE window is open
    /// and persisted once the launch window has adopted - the pid-keyed
    /// test-host database starts with zero `window` rows, and at the
    /// macOS 14 floor that is an ordinary one-window launch, never zero.
    /// Same bounded poll as L4, for the same reason.
    ///
    /// Production edit that makes it fail: remove the `runLaunchBootstrap()`
    /// call from `applicationDidFinishLaunching` (`launchBootstrapRunCount`
    /// reads 0 - the state before implementation); adopt without claiming
    /// a row (`windows.windows.count` reads 0 while `openWindowIDs` reads
    /// 1); claim without marking open (the reverse).
    @Test func theRealLaunchBootstrappedItsWorkspaceAndAdoptedExactlyOneWindow() async throws {
        let launched = try #require(FlightdeckAppDelegate.launchedInstance, "launchedInstance is nil: the real launch never recorded itself")
        #expect(launched.launchBootstrapRunCount == 1, "the real launch ran runLaunchBootstrap() \(launched.launchBootstrapRunCount) time(s); exactly 1 is the property")
        #expect(launched.onTerminate != nil)
        let workspace = launched.workspace

        let deadline = Date().addingTimeInterval(2.0)
        while workspace.windows.openWindowIDs.isEmpty, Date() < deadline {
            await Task.yield()
        }

        #expect(workspace.windows.openWindowIDs.count == 1, "the launch window did not adopt: \(workspace.windows.openWindowIDs.count) window(s) open")
        #expect(workspace.windows.windows.count == 1, "the launch window's adoption did not persist exactly one window row: \(workspace.windows.windows.count)")
        #expect(workspace.windows.loadFailure == nil, "the window registry failed to load at launch: \(workspace.windows.loadFailure ?? "")")
        #expect(workspace.workstreams.loadFailure == nil)
        #expect(workspace.registry.loadFailure == nil)
    }

    /// **T-C5, P5.3 row C5, property S3.2's SECOND falsifier.** Closing the
    /// last window does not terminate the app: children stay alive, the
    /// menu bar and Dock badge stay, and Cmd-Q is the only child-killing
    /// gesture. Asserted on a constructed delegate AND on the launched
    /// instance (the method takes a plain `NSApplication` and its body
    /// touches nothing). The first falsifier (T-C4) cannot reach this: with
    /// `true`, AppKit does the killing through termination and no edit to
    /// our own close path can show it. Settle S0.3 measured that this
    /// return value does reach AppKit through SwiftUI's proxy delegate.
    ///
    /// Production edit that makes it fail: return `true` (the state before
    /// implementation).
    @Test func closingTheLastWindowDoesNotTerminateTheApp() throws {
        let (workspace, _) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) == false, "closing the last window would terminate the app, killing every child without Cmd-Q")

        let launched = try #require(FlightdeckAppDelegate.launchedInstance, "launchedInstance is nil: the real launch never recorded itself")
        #expect(launched.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) == false)
    }

    // MARK: - L5: the binding, on a constructed delegate

    /// **L5, safety property P1's behavioural half, matrix rows 7 and 11.**
    /// `installLaunchWiring()` binds `onTerminate` to
    /// `terminateAllForApplicationQuit()` on the GIVEN workspace and no
    /// other: invoking the closure runs the three-phase quit sweep against
    /// the injected workspace's fake port (SIGTERM, then SIGKILL since the
    /// fake never reports exiting, then `terminateForApplicationQuit`) and
    /// empties `panes`/`closingPanes`/`selectedPaneID`, while a second,
    /// unrelated workspace built the same way is left untouched.
    ///
    /// Production edit that makes it fail: leave `installLaunchWiring()`
    /// empty (red at the `#require(delegate.onTerminate)`), bind it to
    /// something other than `terminateAllForApplicationQuit` (red on the
    /// fake's signal list), or bind it over a workspace other than
    /// `self.workspace` (red on `other.panes.count == 1` or on the given
    /// workspace's `panes.isEmpty`).
    @Test func installLaunchWiringBindsOnTerminateToTheGivenWorkspace() throws {
        let (workspace, workstream) = try makeWorkspace()
        let (other, otherWorkstream) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)

        layOut(workspace)
        layOut(other)
        let live = try openRunningPane(in: workspace, workstream: workstream, name: "Live", select: true)
        let closing = try openRunningPane(in: workspace, workstream: workstream, name: "Closing", select: false)
        let bystander = try openRunningPane(in: other, workstream: otherWorkstream, name: "Bystander", select: true)
        let fakeLive = try port(for: live)
        let fakeClosing = try port(for: closing)
        let fakeBystander = try port(for: bystander)

        // Row 11's shape: one pane already mid-close at quit time.
        workspace.closePane(id: closing.id)
        try #require(workspace.closingPaneIDsForTesting.contains(closing.id), "fixture premise: closePane did not move the pane into closingPanes")
        try #require(fakeClosing.signals.count == 1, "fixture premise: closePane did not record its own close-time SIGTERM")
        try #require(workspace.panes.count == 1, "fixture premise: expected exactly one live pane before quit")
        try #require(other.panes.count == 1, "fixture premise: expected exactly one bystander pane")

        delegate.installLaunchWiring()
        #expect(delegate.launchWiringRunCount == 1, "installLaunchWiring() did not count its own run")
        let onTerminate = try #require(delegate.onTerminate, "installLaunchWiring() left onTerminate nil")

        onTerminate()

        let liveSignals = fakeLive.signals.map { $0.signal }
        let closingSignals = fakeClosing.signals.map { $0.signal }
        #expect(liveSignals == [SIGTERM, SIGKILL], "the live pane did not get quit's SIGTERM then SIGKILL")
        #expect(fakeLive.terminateForQuitCount == 1)
        #expect(closingSignals == [SIGTERM, SIGTERM, SIGKILL], "the closing pane did not get quit's SIGTERM then SIGKILL after its own close-time SIGTERM")
        #expect(fakeClosing.terminateForQuitCount == 1)
        #expect(workspace.panes.isEmpty, "terminateAllForApplicationQuit did not run against the given workspace")
        #expect(workspace.closingPaneIDsForTesting.isEmpty)
        #expect(workspace.selectedPaneID == nil)

        // The closure is bound to THIS delegate's workspace, not to a
        // global or to whichever workspace was built last.
        #expect(other.panes.count == 1, "onTerminate reached a workspace the delegate was never given")
        #expect(fakeBystander.signals.isEmpty, "onTerminate signalled a pane in a workspace the delegate was never given")
        #expect(fakeBystander.terminateForQuitCount == 0)
    }

    // MARK: - L6/L7: the delegate method reaches the closure

    /// **L6, safety property P1's missing third link, matrix row 7.** L1
    /// proves `onTerminate` is non-nil after launch; L5 proves the closure
    /// runs the sweep on the given workspace; NEITHER proves that
    /// `applicationWillTerminate` (the method AppKit actually calls on
    /// Cmd-Q) invokes the closure. Deleting that method's one-line body
    /// reconstructs the user-visible symptom this slice exists to fix
    /// behind a fully green suite - found independently by review and by
    /// the falsifier. The method takes a plain `Notification` and its body
    /// touches no AppKit, so it is driven directly here on a constructed
    /// delegate, with the un-wired call first as the premise that the
    /// fixture can tell "sweep ran" from "sweep did not run".
    ///
    /// Production edit that makes it fail: delete `onTerminate?()` from
    /// `applicationWillTerminate` - red on `liveSignals == [SIGTERM,
    /// SIGKILL]` (actual `[]`), `terminateForQuitCount == 1` (actual `0`),
    /// and `workspace.panes.isEmpty` (actual one live pane).
    @Test func applicationWillTerminateRunsTheQuitSweepThroughOnTerminate() throws {
        let (workspace, workstream) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)
        layOut(workspace)
        let live = try openRunningPane(in: workspace, workstream: workstream, name: "Live", select: true)
        let fakeLive = try port(for: live)
        let willTerminate = Notification(name: NSApplication.willTerminateNotification, object: nil)

        // Premise: before wiring, the method is a no-op, so the assertions
        // below cannot pass by accident of construction.
        try #require(delegate.onTerminate == nil, "fixture premise: a freshly constructed delegate already has onTerminate set")
        delegate.applicationWillTerminate(willTerminate)
        try #require(fakeLive.signals.isEmpty, "fixture premise: applicationWillTerminate signalled the pane with onTerminate still nil")
        try #require(workspace.panes.count == 1, "fixture premise: applicationWillTerminate emptied panes with onTerminate still nil")

        delegate.installLaunchWiring()
        delegate.applicationWillTerminate(willTerminate)

        let liveSignals = fakeLive.signals.map { $0.signal }
        #expect(liveSignals == [SIGTERM, SIGKILL], "applicationWillTerminate did not run the quit sweep: the live pane got no SIGTERM/SIGKILL")
        #expect(fakeLive.terminateForQuitCount == 1, "applicationWillTerminate did not reach terminateForApplicationQuit on the live pane's port")
        #expect(workspace.panes.isEmpty, "applicationWillTerminate left panes populated: the sweep never ran")
        #expect(workspace.selectedPaneID == nil)
    }

    /// **L7, the closure stays the path.** `applicationWillTerminate`
    /// reaches the sweep THROUGH `onTerminate`, never by calling
    /// `workspace.terminateAllForApplicationQuit()` directly - the plan's
    /// 4.3 keeps the closures as closures precisely so the quit path stays
    /// swappable and testable (L5 is only a proof about production's quit
    /// path while this holds). Substitutes a recording closure and checks
    /// the method calls it once and touches the workspace not at all.
    ///
    /// Production edit that makes it fail: replace `onTerminate?()` in
    /// `applicationWillTerminate` with `workspace
    /// .terminateAllForApplicationQuit()` - red on `calls == 1` (actual
    /// `0`) and on `fakeLive.signals.isEmpty` (actual two signals).
    @Test func applicationWillTerminateInvokesOnTerminateNotTheWorkspaceDirectly() throws {
        let (workspace, workstream) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)
        layOut(workspace)
        let live = try openRunningPane(in: workspace, workstream: workstream, name: "Live", select: true)
        let fakeLive = try port(for: live)

        delegate.installLaunchWiring()
        try #require(delegate.onTerminate != nil, "fixture premise: installLaunchWiring left onTerminate nil")
        var calls = 0
        delegate.onTerminate = { calls += 1 }

        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification, object: nil))

        #expect(calls == 1, "applicationWillTerminate invoked the substituted onTerminate \(calls) time(s); exactly once is the contract")
        #expect(fakeLive.signals.isEmpty, "applicationWillTerminate bypassed onTerminate and swept the workspace directly")
        #expect(workspace.panes.count == 1)
    }

    // MARK: - N1-N3: the notification tap

    /// **N1, matrix row 5.** The identifier parse that guards the tap:
    /// `FlightdeckAppDelegate.userNotificationCenter(_:didReceive:
    /// withCompletionHandler:)` is `guard let uuid = UUID(uuidString:
    /// identifier) else { log; completionHandler(); return }` before it ever
    /// calls `onNotificationTapped`. `UNNotificationResponse` cannot be
    /// constructed in a test, so this test does NOT enter that method - it
    /// pins the parse the guard relies on (trailing junk after a valid UUID
    /// is rejected, not truncated to the UUID) and, as a text tripwire,
    /// that the guard still precedes the call in the delegate's source.
    /// That guard is newly load-bearing: until this slice the closure it
    /// protected was always nil, so a malformed identifier was harmless by
    /// accident.
    ///
    /// Production edit that makes it fail: replace `UUID(uuidString:
    /// identifier)` with a parse that tolerates trailing text (e.g.
    /// `UUID(uuidString: String(identifier.prefix(36)))`) - the tripwire
    /// half goes red; or move `onNotificationTapped?(` above the guard - the
    /// ordering half goes red. The pure parse assertions are Foundation's
    /// behaviour and cannot be broken by an edit to this app; they exist to
    /// document what the guard is relying on.
    @Test func aNonUUIDNotificationIdentifierIsDroppedNotTapped() throws {
        let valid = PaneID().rawValue.uuidString
        try #require(UUID(uuidString: valid) != nil, "premise: a bare PaneID uuidString must parse")
        #expect(UUID(uuidString: valid + " trailing") == nil)
        #expect(UUID(uuidString: valid + "x") == nil)
        #expect(UUID(uuidString: "") == nil)
        #expect(UUID(uuidString: "not-a-uuid") == nil)

        let thisFile = URL(fileURLWithPath: #filePath)
        let delegateFile = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Flightdeck/App/FlightdeckAppDelegate.swift")
        // Comment-stripped, via the scan suite's own stripper, so deleting
        // the guard while leaving a doc comment that quotes it cannot pass.
        let source = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: delegateFile, encoding: .utf8))
        try #require(!source.isEmpty, "the stripped delegate source is empty - the stripper or the file is broken")
        let guardRange = try #require(source.range(of: "guard let uuid = UUID(uuidString: identifier)"), "the delegate's CODE no longer parses the notification identifier with UUID(uuidString: identifier) - the row 5 guard is gone or reshaped")
        let callRange = try #require(source.range(of: "onNotificationTapped?("), "the delegate's CODE no longer invokes onNotificationTapped?( at all")
        #expect(guardRange.lowerBound < callRange.lowerBound, "the UUID guard no longer precedes the onNotificationTapped call in the delegate's source")
    }

    /// **N2, matrix row 15.** The closure `installLaunchWiring()` assigns to
    /// `onNotificationTapped` selects the named pane on the GIVEN workspace
    /// and, through `setSelectedPaneID`'s discharge, clears its needs-you.
    ///
    /// Production edit that makes it fail: leave `installLaunchWiring()`
    /// empty (red at the `#require`), bind `onNotificationTapped` to
    /// something that does not call `workspace.selectPane(id:)` (red on
    /// `selectedPaneID == b.id`), or route it through a path that selects
    /// without discharging (red on `needsYouSince == nil`).
    @Test func onNotificationTappedSelectsAndDischargesThePane() throws {
        let (workspace, workstream) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)
        layOut(workspace)
        let a = try openRunningPane(in: workspace, workstream: workstream, name: "A", select: true)
        let b = try openRunningPane(in: workspace, workstream: workstream, name: "B", select: false)
        b.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        try #require(b.attention == .needsYou, "fixture premise: PermissionRequest did not raise needs-you on b")
        try #require(b.attentionSignal.needsYouSince != nil, "fixture premise: needsYouSince not set on b")
        try #require(workspace.selectedPaneID == a.id, "fixture premise: a is not the selected pane")

        delegate.installLaunchWiring()
        let tapped = try #require(delegate.onNotificationTapped, "installLaunchWiring() left onNotificationTapped nil")

        tapped(b.id)

        #expect(workspace.selectedPaneID == b.id, "tapping b's notification did not select b")
        #expect(b.attentionSignal.needsYouSince == nil, "selecting b via the tap did not discharge its needs-you")
        #expect(b.attention != .needsYou)
    }

    /// **N3, matrix rows 16 and 17 (and the guard row 18 lands on).** The
    /// tap closure is a no-op for an id that names no LIVE pane: a pane
    /// already moved into `closingPanes`, an id never opened, and any id
    /// against a workspace with zero panes - which is exactly the state the
    /// quit sweep leaves, so this is also the only reachable stand-in for
    /// row 18 (a tap whose main-actor hop lands after quit cleared `panes`;
    /// `UNNotificationResponse` cannot be constructed, so the real hop is
    /// not fixture-reachable and is NOT claimed covered here).
    ///
    /// Production edit that makes it fail: leave `installLaunchWiring()`
    /// empty (red at the `#require`); or bind `onNotificationTapped` to a
    /// path that assigns `selectedPaneID` without `selectPane(id:)`'s
    /// `panes.contains(where:)` guard (red on `selectedPaneID == a.id` for
    /// the closing pane, whose id is a real `PaneID` the workspace still
    /// holds in `closingPanes`).
    @Test func onNotificationTappedForAClosedPaneIsANoOp() throws {
        let (workspace, workstream) = try makeWorkspace()
        let delegate = FlightdeckAppDelegate(workspace: workspace)
        layOut(workspace)
        let a = try openRunningPane(in: workspace, workstream: workstream, name: "A", select: true)
        let b = try openRunningPane(in: workspace, workstream: workstream, name: "B", select: false)
        workspace.closePane(id: b.id)
        try #require(workspace.closingPaneIDsForTesting.contains(b.id), "fixture premise: closePane did not move b into closingPanes")
        try #require(!workspace.panes.contains(where: { $0.id == b.id }), "fixture premise: b is still in panes after closePane")
        try #require(workspace.selectedPaneID == a.id, "fixture premise: a is not the selected pane")

        delegate.installLaunchWiring()
        let tapped = try #require(delegate.onNotificationTapped, "installLaunchWiring() left onNotificationTapped nil")

        tapped(b.id)
        #expect(workspace.selectedPaneID == a.id, "tapping a closing pane's notification changed the selection")

        tapped(PaneID())
        #expect(workspace.selectedPaneID == a.id, "tapping a never-opened id changed the selection")
        #expect(workspace.panes.count == 1)

        // Row 17: zero panes, the state the quit sweep leaves behind.
        let (empty, _) = try makeWorkspace()
        let emptyDelegate = FlightdeckAppDelegate(workspace: empty)
        emptyDelegate.installLaunchWiring()
        let tappedEmpty = try #require(emptyDelegate.onNotificationTapped, "installLaunchWiring() left onNotificationTapped nil on the zero-pane delegate")
        try #require(empty.panes.isEmpty, "fixture premise: the zero-pane workspace has panes")
        tappedEmpty(a.id)
        #expect(empty.selectedPaneID == nil, "a tap against a zero-pane workspace selected something")
        #expect(empty.panes.isEmpty)
    }
}
