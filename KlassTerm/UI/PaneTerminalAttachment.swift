import AppKit
import SwiftUI

/// Thin `NSViewRepresentable` over `PaneContainerView`.
///
/// **No spawn logic anywhere in this file, and none should ever be added.**
/// The spawn trigger is `PaneContainerView.layout()`, which AppKit
/// guarantees runs; `updateNSView` here only re-points the container at a
/// different session when the identity changes, mirroring how a real
/// multi-pane rail would swap panes with no process ever recreated.
///
/// No key handling, no `NSEvent` monitor, no `.onKeyPress` - CLAUDE.md
/// forbids intercepting anything above the terminal view.
struct PaneTerminalAttachment: NSViewRepresentable {
    let session: PaneSession

    /// Bumped by the caller (`ConsoleRootView`) on a rail click and on
    /// every sheet/panel dismissal - AppKit does not automatically restore
    /// first responder in either case, and Claude Code's TUI needs
    /// keystrokes to reach the terminal without an extra click (recovery
    /// matrix: "rail click steals first responder from the terminal"). A
    /// plain `Int` VALUE, not a `Bool` toggle or a `Date`: SwiftUI diffs
    /// `updateNSView` by value equality, so a monotonically increasing
    /// counter is what guarantees every distinct focus request is actually
    /// observed, including two requests that happen to land in the same
    /// render pass.
    let focusToken: Int

    /// Wired to `PaneWorkspace.contentSizeDidChange(_:)` - see
    /// `PaneContainerView.onLayout`'s doc comment for why this exists at
    /// the container level rather than being read directly off SwiftUI's
    /// own geometry.
    let onLayout: (CGSize) -> Void

    /// Holds the last focus token this attachment has already acted on, so
    /// `updateNSView` can tell "the token changed, focus again" apart from
    /// "SwiftUI re-ran this diff pass for an unrelated reason" - without
    /// this, EVERY `updateNSView` call would steal focus back to the
    /// terminal, including ones that have nothing to do with a focus
    /// request at all.
    final class Coordinator {
        var lastFocusToken: Int?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PaneContainerView {
        let container = PaneContainerView()
        container.onLayout = onLayout
        container.attach(session)
        context.coordinator.lastFocusToken = focusToken
        return container
    }

    func updateNSView(_ nsView: PaneContainerView, context: Context) {
        nsView.onLayout = onLayout

        // Object identity, NOT `PaneIdentity` equality: `PaneIdentity` is
        // (folder, branch) and is explicitly not unique per session (Rule
        // 4). Comparing identities would silently fail to re-attach when a
        // different `PaneSession` over the same folder replaces this one -
        // the obvious P2 move - leaving the container pointed at a stale,
        // possibly-detached session and the terminal reading blank.
        if nsView.session !== session {
            nsView.attach(session)
        }

        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            // Guarded: `nsView.attach(session)` just above already calls
            // `focusTerminal()` at its own end whenever the session
            // changed, so on a rail click (which bumps `focusToken` AND
            // changes `session` in the same SwiftUI diff pass) this branch
            // would otherwise call `focusTerminal()` a SECOND time. Because
            // Claude Code enables focus reporting, a redundant
            // `makeFirstResponder` on an already-current responder sends
            // the child a spurious `ESC[O`/`ESC[I` focus-out/focus-in pair
            // on every switch if `makeFirstResponder` does not itself
            // early-return - checking first responder here removes that
            // dependency on an AppKit implementation detail.
            if nsView.window?.firstResponder !== session.terminalView {
                nsView.focusTerminal()
            }
        }
    }

    static func dismantleNSView(_ nsView: PaneContainerView, coordinator: Coordinator) {
        nsView.detachSession()
    }
}
