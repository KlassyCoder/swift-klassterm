import AppKit
import UserNotifications
import os

/// Owns the AppKit lifecycle hooks that have no SwiftUI equivalent for this
/// app's P0 needs: installing the process-wide SIGPIPE policy before
/// anything else can write to a pipe, disabling window state restoration on
/// the macOS 14 floor, and terminating the running child process when the
/// app quits rather than leaving it orphaned.
///
/// P3: also the `UNUserNotificationCenterDelegate` for the one system
/// notification `UserNotificationAttentionNotifier` ever posts - tapping it
/// activates the app and selects the pane it named.
final class FlightdeckAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {

    /// Set by `installLaunchWiring()`, closing over `self.workspace`, so
    /// `applicationWillTerminate` can reach every live pane. P5.1 loosening,
    /// recorded rather than slipped in: this used to be set from
    /// `ConsoleRootView.onAppear` behind a `NSApp.delegate as?
    /// FlightdeckAppDelegate` cast that never succeeded under
    /// `@NSApplicationDelegateAdaptor` (which installs a `SwiftUI.AppDelegate`
    /// proxy, not this instance). The delegate now owns the app's one
    /// `PaneWorkspace` directly (a `Workspace/` type) instead of depending on
    /// a view to hand it over - narrower than "no UI or session type" but
    /// still no dependency on any `UI/` type or `PaneSession` (enforced by
    /// `LaunchWiringSourceScanTests`' S6). The closures remain closures so
    /// the quit and notification paths stay swappable and testable.
    ///
    /// Explicitly `@MainActor () -> Void`, not plain `() -> Void`: a stored
    /// closure's function type does not inherit this class's own
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default just because the
    /// class does, and `applicationWillTerminate` below calls this
    /// synchronously from its own `NS_SWIFT_UI_ACTOR` (`@MainActor`) body.
    var onTerminate: (@MainActor () -> Void)?

    /// Set by `installLaunchWiring()`, same shape as `onTerminate` - wired to
    /// `workspace.revealPane(id:)`, which selects the row (discharging its
    /// needs-you via `PaneWorkspace.setSelectedPaneID`'s own P3 addition)
    /// AND expands a collapsed workstream first.
    ///
    /// **Corrected at P5.1 (plan section 4.2):** this used to be
    /// `selectPane(id:)`, which does not expand a collapsed workstream -
    /// a live defect, since a notification can legitimately name a pane
    /// inside one: tapping it would activate the app, select the pane, and
    /// show a rail with nothing visibly selected.
    var onNotificationTapped: (@MainActor (PaneID) -> Void)?

    /// The section 8 backpressure measurement's instrument. Held here
    /// rather than left local to `applicationDidFinishLaunching` so it
    /// keeps running (and keeps its `latencies` history) for the app's
    /// whole lifetime, not just until that method returns. `start()` is a
    /// no-op unless `FlightdeckPerfProbe` is set in `UserDefaults.standard`
    /// - see that method's own doc comment.
    let mainQueueLatencyProbe = MainQueueLatencyProbe()

    // MARK: - P5.1 launch wiring
    //
    // `FlightdeckAppDelegate` owns the app's one `PaneWorkspace` (plan
    // section 4.2, mechanism M2). `FlightdeckApp` no longer holds its own
    // `@State PaneWorkspace`; it reads `appDelegate.workspace` in `body` for
    // both `ConsoleRootView` and `PaneCommands`, so the workspace the window
    // renders and the workspace the quit ladder tears down are, by
    // construction, the same object - never a lookup that can silently
    // resolve to an orphan instance.

    /// The app's one `PaneWorkspace`, owned here rather than by a view's
    /// `@State`, so the quit ladder and the notification tap reach the same
    /// workspace the window renders without any lookup that can silently
    /// yield nil. `LaunchWiringSourceScanTests`' S4 pins this as the ONLY
    /// `PaneWorkspace(` construction site in the app target.
    let workspace: PaneWorkspace

    /// Set once, at the top of `applicationDidFinishLaunching`, BEFORE
    /// `installLaunchWiring()` runs, so "launch never ran" and "wiring never
    /// ran" are two distinguishable reds rather than one. `weak`: the live
    /// delegate is retained by SwiftUI/AppKit for the process lifetime, and
    /// a delegate a test constructs must not be retained by a global.
    static private(set) weak var launchedInstance: FlightdeckAppDelegate?

    /// Incremented inside `installLaunchWiring()`. Never reset. Per
    /// INSTANCE, not `static`, deviating from the plan's named signature on
    /// purpose: tests L5/N2/N3 each call `installLaunchWiring()` on a
    /// delegate they construct themselves, and a process-wide counter would
    /// make test L3's `== 1` against the LAUNCHED delegate depend on test
    /// ordering. The property P4 pins ("the launched delegate was wired
    /// exactly once") is read through `launchedInstance`, so a per-instance
    /// count is the observation P4 actually needs.
    private(set) var launchWiringRunCount = 0

    /// P5.3 C-A: incremented inside `runLaunchBootstrap()`. Per instance,
    /// for the same reason `launchWiringRunCount` is.
    private(set) var launchBootstrapRunCount = 0

    /// P5.3 C-A: `workspace.bootstrap()`, called as the LAST statement of
    /// `applicationDidFinishLaunching` (row W26: after every consumer of a
    /// hook-driven event is installed, since `bootstrap()` starts the hook
    /// listener). Separate from `installLaunchWiring()` so L5/N2/N3 keep
    /// constructing a delegate and wiring it WITHOUT bootstrapping a
    /// workspace they did not ask to bootstrap.
    func runLaunchBootstrap() {
        launchBootstrapRunCount += 1
        workspace.bootstrap()
    }

    init(workspace: PaneWorkspace) {
        self.workspace = workspace
        super.init()
    }

    /// The initializer `@NSApplicationDelegateAdaptor` calls. The default
    /// lives in this BODY, never as `init(workspace: PaneWorkspace =
    /// PaneWorkspace())`: a default-argument expression constructing a
    /// main-actor-isolated type is the trap `PaneWorkspace.swift`'s
    /// `quitDrainDuration` doc comment already records (plan section 4.5).
    override convenience init() {
        self.init(workspace: PaneWorkspace())
    }

    /// Assigns `onTerminate` and `onNotificationTapped` over
    /// `self.workspace`. Unconditional overwrite; safe to call twice by
    /// value, and deliberately NOT guarded, so a second call site is caught
    /// by `launchWiringRunCount` rather than hidden by a guard.
    func installLaunchWiring() {
        let workspace = self.workspace
        // Strong capture, deliberately. This closure is the app's Cmd-Q /
        // `applicationWillTerminate` path, and the app is quitting either
        // way, so there is nothing to leak.
        onTerminate = {
            workspace.terminateAllForApplicationQuit()
        }
        // Tapping the one system notification `UserNotificationAttentionNotifier`
        // posts reveals (selects, discharging via `setSelectedPaneID`'s own
        // P3 addition, and expands a collapsed workstream first) the pane
        // it named. `revealPane(id:)` is a no-op if the id no longer names
        // a live pane.
        onNotificationTapped = { id in
            workspace.revealPane(id: id)
        }
        launchWiringRunCount += 1
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Deliberately the first statement, above everything else: a stray
        // pipe write anywhere later in launch is a live SIGPIPE risk. See
        // `SignalPolicy`'s doc comment for the crash this prevents.
        SignalPolicy.install(source: .appLaunch)

        // Recorded BEFORE installLaunchWiring() runs, so "launch never ran"
        // and "wiring never ran" are two distinguishable reds (plan section
        // 5, launchedInstance's own doc comment).
        Self.launchedInstance = self
        installLaunchWiring()

        mainQueueLatencyProbe.start()

        // Without this, AppKit inserts its own automatic "Show Next Tab" /
        // "Show Previous Tab" items on Shift-Cmd-] / Shift-Cmd-[ the moment
        // more than one window-tabbing-eligible window could exist - the
        // exact key equivalents `PaneCommands` uses for "Next Pane" /
        // "Previous Pane". Two menu items claiming the same key equivalent
        // is not a compile-time conflict; AppKit resolves it by picking
        // whichever item happens to win, which is not guaranteed to be
        // `PaneCommands`'s. Disabling automatic tabbing outright removes the
        // collision instead of relying on ordering.
        NSWindow.allowsAutomaticWindowTabbing = false

        // `restorationBehavior(.disabled)` is macOS 15+; this is the macOS
        // 14 floor's stand-in (apple-native-app.md, "Deployment targets and
        // the API floor"). `isRestorable` is an `NSWindow` instance
        // property, not a type property, so it is applied to every window
        // that exists at launch - this app's single `WindowGroup` window
        // exists by the time this delegate method runs.
        for window in NSApp.windows {
            window.isRestorable = false
        }

        // P3: never touch `UNUserNotificationCenter` under the test host -
        // see `UserNotificationAttentionNotifier`'s own header comment for
        // why (a modal authorization prompt appearing mid test run is
        // indistinguishable from the documented "test runner hung before
        // establishing connection" failure, and this app has already paid
        // for that confusion once).
        if !AppRuntimeConfig.isRunningUnderTestHost {
            UNUserNotificationCenter.current().delegate = self
        }

        // P5.3 (change C-A, row W26): the LAST statement, after every
        // consumer of a hook-driven event is installed above
        // (`installLaunchWiring()`'s `onTerminate`/`onNotificationTapped`,
        // and `UNUserNotificationCenter.current().delegate = self`) -
        // `bootstrap()` is what starts the hook listener, so nothing may
        // run after it that a hook event could reach before it is ready to
        // receive one. `LaunchWiringSourceScanTests`' T-W26 pins this
        // position; S5 pins `SignalPolicy.install` as the FIRST statement,
        // so this method's two ends are both scanned.
        runLaunchBootstrap()
    }

    /// P5.3 (change C-F): returns `false`, flipped from the P1-era `true`.
    /// Closing a window - any window, including the last one - no longer
    /// quits the app: `WindowRegistry.closeWindow(_:)` (production's own
    /// close path, `noteWindowWillClose -> closeWindow`) unhosts its
    /// workstreams and leaves every live child running (property S3.2,
    /// contains no `closePane` call and never will). The app now survives
    /// at zero windows, with the Dock
    /// badge (`PaneWorkspace`'s dock-badge tracker) as the one signal that
    /// something still needs attention, and Cmd-N or a Dock click as the
    /// way back (`ConsoleWindowRootView`'s adoption path). Cmd-Q
    /// (`applicationWillTerminate` -> `onTerminate?()`) is the app's ONLY
    /// remaining child-killing gesture. Settle step S0.3 measured that this
    /// return value genuinely reaches AppKit through SwiftUI's proxy
    /// delegate at zero windows.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Marks the quit before AppKit posts `willClose` for each open window,
    /// so those closes keep each window's workstreams hosted for relaunch
    /// instead of unhosting them as a user-driven window close does. Never
    /// cancels the quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        workspace.prepareForApplicationQuit()
        return .terminateNow
    }

    /// Terminates the running child (if any) before the process exits, so
    /// quitting the app never leaves `claude` (or the control child)
    /// orphaned. See CLAUDE.md's "Quitting the app kills every child, and
    /// that is accepted."
    ///
    /// **This is the SOLE quit-teardown path.** `ConsoleRootView` does not
    /// duplicate this via `.onDisappear` - see the comment there for why a
    /// second entry into `terminateForApplicationQuit()` from a
    /// view-lifecycle callback is actively wrong (it drives a terminal
    /// `state = .closed` on a session that has not actually quit). This
    /// depends on `applicationShouldTerminateAfterLastWindowClosed` above
    /// returning `true`: that is what guarantees closing the one window
    /// always reaches this method, so a live child is never left running
    /// with no teardown path at all.
    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// **Not `@MainActor`.** `UNUserNotificationCenterDelegate`'s methods
    /// are called on an arbitrary queue, not guaranteed main - unlike
    /// `NSApplicationDelegate`'s methods (which AppKit itself annotates
    /// `@MainActor`), so this class's own `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor` default does not apply to a protocol requirement whose
    /// declared type is plain `nonisolated`. The `Task { @MainActor in }`
    /// hop below is what actually reaches `onNotificationTapped` safely -
    /// the same shape `UserNotificationAttentionNotifier`'s own completion
    /// handlers use.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        Task { @MainActor in
            // `UserNotificationAttentionNotifier.post`'s identifier is the
            // pane's `PaneID.rawValue.uuidString` (matrix row 18) - a
            // malformed/unrecognised identifier (a notification from some
            // future, unrelated source) is logged and dropped rather than
            // crashing.
            guard let uuid = UUID(uuidString: identifier) else {
                Log.attention.error("FlightdeckAppDelegate: notification response identifier is not a UUID: \(identifier, privacy: .public)")
                completionHandler()
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            self.onNotificationTapped?(PaneID(uuid))
            completionHandler()
        }
    }
}
