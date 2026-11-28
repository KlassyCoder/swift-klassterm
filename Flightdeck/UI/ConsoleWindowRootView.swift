import AppKit
import SwiftUI

/// P5.3 (plan section 6): the adoption shim between a `WindowGroup(id:
/// "console", for: WindowID.self)` scene and `ConsoleRootView`. Owns
/// NOTHING itself - it resolves the window id `ConsoleRootView` renders
/// with, and separately captures the backing real `NSWindow` for
/// `WindowRegistry.adopt(_:as:)` (frame restore, `isRestorable = false`).
///
/// Two separate resolutions, deliberately not one:
///
/// 1. **The id.** Resolved in `.task`, never in `body` (the project's own
///    rule against a one-time, geometry- or identity-dependent action
///    running from a SwiftUI body/update pass - CLAUDE.md, "Never trigger a
///    one-time... action from `updateNSView`/`updateUIView`"; `.task` is
///    this view's equivalent). `workspace.adoptWindow(presented:)` composes
///    `WindowRegistry.adoptPresented(_:)` (rows W2/W4/W5) with the
///    reopen-target/pending-request hosting decision (rows F1'/W17), and
///    writes the resolved id back into `presented` so SwiftUI's own state
///    restoration (if it ever restores this value) agrees with what the
///    registry actually claimed.
/// 2. **The real `NSWindow`.** Captured through `WindowCaptureAccessor`, a
///    one-view `NSViewRepresentable` reading `view.window` in
///    `viewDidMoveToWindow` (spike question 1's technique, measured-P5.0)
///    - the technique exists because nothing in SwiftUI hands a `Scene`'s
///    backing `NSWindow` directly. Only mounted once the id is already
///    known (`ConsoleRootView`'s own subtree), so the capture closure
///    always has a stable id to adopt against.
struct ConsoleWindowRootView: View {
    let workspace: PaneWorkspace
    let providers: AIProviderRegistry
    @Binding var presented: WindowID?

    @State private var windowID: WindowID?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let windowID {
                ConsoleRootView(workspace: workspace, providers: providers, windowID: windowID)
                    .background(
                        WindowCaptureAccessor { window in
                            workspace.windows.adopt(window, as: windowID)
                        }
                    )
            } else {
                Color.clear
            }
        }
        .task {
            guard windowID == nil else { return }
            let id = workspace.adoptWindow(presented: presented)
            presented = id
            windowID = id
            // Launch Window Restore: the launch window brings back every
            // other window that was open at quit. Empty on every later
            // adoption (one-shot), and after this window claimed its own
            // row, so it never reopens itself.
            for restoreID in workspace.takeWindowsToRestoreAtLaunch() {
                PaneCommands.restoreConsoleWindow(openWindow, id: restoreID)
            }
        }
    }
}

/// A zero-size `NSViewRepresentable` whose sole job is calling `onResolve`
/// exactly once with the real `NSWindow` this view ends up in.
/// `viewDidMoveToWindow` (not `makeNSView`, which runs before the view is
/// in any window hierarchy) is the one AppKit callback guaranteed to fire
/// once a window exists (measured-P5.0, spike question 1).
private struct WindowCaptureAccessor: NSViewRepresentable {
    let onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> ResolvingView {
        let view = ResolvingView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ResolvingView, context: Context) {
        // Nothing to update: the capture is one-shot, by design (see the
        // type's own `onResolve = nil` after firing).
    }

    final class ResolvingView: NSView {
        var onResolve: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            onResolve?(window)
            onResolve = nil
        }
    }
}
