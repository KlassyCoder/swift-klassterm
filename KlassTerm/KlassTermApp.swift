//
//  KlassTermApp.swift
//  KlassTerm
//

import SwiftUI

@main
struct KlassTermApp: App {
    /// P5.1: `KlassTermAppDelegate` owns the app's one `PaneWorkspace`, not
    /// this struct's `@State` - see that type's "P5.1 launch wiring" section.
    /// `KlassTermApp` is re-created by SwiftUI on demand, and an `@State`
    /// initial-value expression runs on EVERY construction, so a workspace
    /// held here could silently become an orphan the window never renders
    /// (plan `2026-09-11 Launch Wiring Defect - Plan`, F7). Reading
    /// `appDelegate.workspace` in `body` instead means the workspace the
    /// window renders and the workspace `applicationDidFinishLaunching`
    /// wired the quit ladder to are the same object, PROVIDED SwiftUI hands
    /// `body` the same delegate instance that received
    /// `applicationDidFinishLaunching`. The plan's own matrix row 21 does
    /// not claim that as a guarantee - "judged not plausible... carried by
    /// judgement, recorded as such" - it would mean SwiftUI registered one
    /// instance with `NSApp` and vended another. `KlassTermAppDelegateLaunchWiringTests`'
    /// L4 is what makes this checkable rather than merely believed: it
    /// compares the rendered workspace's `hasBootstrappedForTesting` flag
    /// against the launched delegate's own workspace at the real launch.
    @NSApplicationDelegateAdaptor(KlassTermAppDelegate.self) private var appDelegate

    // P5.3 (change C-C): `WindowGroup(id: "console", for: WindowID.self)`,
    // replacing the P1-era `Window("KlassTerm", id: "main")`. The
    // constraint that used to justify `Window` was never really "one
    // window" - it was Rule 1's: `PaneContainerView.attach` ->
    // `PaneSession.attach(to:)` makes `terminalView` a subview of exactly
    // one container (`terminalView.removeFromSuperview()` then `container
    // .addSubview(...)` - an `NSView` has exactly one superview), so a
    // workstream rendered by two windows at once would rip its panes'
    // terminal views out of the first window's containers. That constraint
    // survives unchanged into P5.3 as change C3 ("a workstream is hosted by
    // at most one window", `workstream.windowId` a single nullable FK) -
    // multiple windows are now supported precisely BECAUSE hosting is
    // structurally 1:1, not despite it.
    //
    // `WindowGroup(id:for:)` presents a `Binding<WindowID?>` to its content
    // closure - settle step S0.1 measured that this scene presents exactly
    // one window at launch with `presented == nil`, and a Dock-icon reopen
    // at zero windows lands in the same place. `ConsoleWindowRootView` is
    // the adoption shim that turns that `nil`/foreign/duplicate value into
    // a real, claimed `WindowID` (rows W2/W4/W5) via
    // `PaneWorkspace.adoptWindow(presented:)`. No `applicationShouldHandleReopen`
    // is implemented anywhere in this app (plan correction 2.2) - every
    // route into a window, including the Dock click, goes through this one
    // scene and this one adoption path.
    var body: some Scene {
        WindowGroup(id: "console", for: WindowID.self) { $presented in
            ConsoleWindowRootView(workspace: appDelegate.workspace, providers: appDelegate.workspace.aiProviders, presented: $presented)
        }
        .commands {
            PaneCommands(workspace: appDelegate.workspace)
        }

        // Pane Actions slice 4 (plan section 4.4): Cmd-, opens Settings >
        // Environment. Matrix row P16: this is a separate SwiftUI `Scene`
        // kind from the `WindowGroup` above, never routed through
        // `ConsoleWindowRootView`/`adoptWindow(presented:)`, so it is never
        // adopted as a console window.
        //
        // `KlassTermApp.swift` is not under `UI/` and is not
        // `App/PaneCommands.swift`, so it is outside `WindowScopedSelectionSourceScanTests`'
        // scanned set and may read `appDelegate.workspace` freely - this is
        // deliberately the ONE place that resolves what `SettingsView` needs
        // from the workspace, so `SettingsView`/`EnvironmentSettingsView`
        // (both under `UI/`) never hold a `PaneWorkspace` reference at all.
        Settings {
            SettingsView(
                environment: appDelegate.workspace.environment,
                projects: appDelegate.workspace.registry,
                displayProfiles: appDelegate.workspace.displayProfiles,
                aiProviders: appDelegate.workspace.aiProviders,
                affectedRunningPaneCount: { scope, variableName in
                    appDelegate.workspace.environment.affectedRunningPaneCount(scope: scope, variableName: variableName, livePanes: appDelegate.workspace.panes)
                },
                mcpServers: appDelegate.workspace.mcpServers,
                workstreams: appDelegate.workspace.workstreams,
                affectedRunningMCPPaneIDs: { scope, serverID in
                    appDelegate.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: serverID)
                },
                messages: appDelegate.workspace.messages,
                setAutoDeliverDefault: { appDelegate.workspace.setAutoDeliverPeerMessagesDefault($0) },
                usageThresholds: appDelegate.workspace.usageThresholds,
                codexNetworkAccess: appDelegate.workspace.codexNetworkAccessSettings,
                codexPanesUsingPreviousNetworkDefault: { appDelegate.workspace.codexPanesUsingPreviousNetworkDefault() }
            )
        }

        // Workstream Close and Project Manager, slice D (plan section 4.4,
        // row P1, safety property SP-14): a SINGLE-INSTANCE `Window` scene,
        // never a `WindowGroup` - a second "Manage Projects…" invocation
        // must raise the one existing window, not open a duplicate (MP-D1).
        // Declared AFTER the console `WindowGroup` above, which is U-3's
        // basis for "a Dock click at zero windows opens a console window,
        // never this one" (MP-D2 checks the real behaviour). Mints no
        // `WindowID` and never routes through `ConsoleWindowRootView`/
        // `adoptWindow(presented:)` - it is not a console window, the same
        // as Settings immediately above.
        Window("Projects", id: "projects") {
            ProjectsWindowView(
                workspace: appDelegate.workspace,
                services: ProjectSettingsServices(
                    environment: appDelegate.workspace.environment,
                    displayProfiles: appDelegate.workspace.displayProfiles,
                    mcpServers: appDelegate.workspace.mcpServers,
                    workstreams: appDelegate.workspace.workstreams,
                    affectedRunningPaneCount: { scope, variableName in
                        appDelegate.workspace.environment.affectedRunningPaneCount(scope: scope, variableName: variableName, livePanes: appDelegate.workspace.panes)
                    },
                    affectedRunningMCPPaneIDs: { scope in
                        appDelegate.workspace.affectedRunningMCPPaneIDs(scope: scope, serverID: nil)
                    }
                )
            )
        }
    }
}
