import AppKit
import os

/// A plain `NSView` that hosts one `PaneSession`'s `terminalView` and is the
/// AppKit-guaranteed source of the spawn trigger.
///
/// **`layout()`, never `updateNSView`, triggers the spawn.** AppKit runs
/// `layout()` for any view in the hierarchy that has been marked as needing
/// it, so unlike a SwiftUI `updateNSView` diff pass - which is not
/// guaranteed to fire again once the frame has been assigned once - this
/// cannot silently fail to happen. See the P1 plan's spawn-trigger section.
///
/// Owns no process state itself (Rule 1): every method here either
/// manipulates the view hierarchy or forwards to `PaneSession`, and never
/// touches `PaneSessionState` directly.
@MainActor
final class PaneContainerView: NSView {
    private(set) weak var session: PaneSession?

    /// Invoked at the end of every `layout()` pass, AFTER
    /// `session.containerDidLayout(size:)` - `PaneTerminalAttachment` wires
    /// this to `PaneWorkspace.contentSizeDidChange(_:)`, so the workspace
    /// learns the real pane-content rectangle from the one container that
    /// is ever actually laid out by AppKit, and can then broadcast it to
    /// every OTHER live session that has no container of its own (design
    /// note 5.4). Firing after `containerDidLayout(size:)`, not before,
    /// keeps this session's own spawn/winsize trigger first in line for its
    /// own geometry - the broadcast to every other pane is a secondary
    /// effect of the same layout pass, not a race with it.
    var onLayout: ((CGSize) -> Void)?

    /// Attaches `newSession`'s `terminalView` as this container's only
    /// subview. If a different session was previously attached, it is
    /// detached first (Rule 1: detaching never signals the outgoing
    /// session's process).
    func attach(_ newSession: PaneSession) {
        if let current = session, current !== newSession {
            Log.ui.info("PaneContainerView: replacing attached session \(current.identity.folderPath, privacy: .public) with \(newSession.identity.folderPath, privacy: .public)")
            detachSession()
        }
        session = newSession
        newSession.attach(to: self)
        // `attach(to:)` only adds the subview if it is not already this
        // container - explicitly invalidate layout so `layout()` is
        // guaranteed to run and discover the view's real bounds, even if
        // AppKit did not already schedule a pass off the `addSubview` call.
        needsLayout = true
        // `viewDidMoveToWindow` only fires when this CONTAINER joins a
        // window, not when a session is attached to a container that is
        // already in one - the latter is exactly what a session swap (the
        // obvious P2 move) does, and without this the terminal is left
        // unfocused until the user clicks it.
        focusTerminal()
    }

    /// Detaches the currently attached session's `terminalView`, if any -
    /// but only when THIS container still holds it (Amendment 1, section
    /// 11.2, defect M2 / SP-M4). A move (attach in the destination, then
    /// dismantle or swap in the source) can reach this call AFTER the
    /// destination has already re-attached the same session's view; without
    /// the guard this would rip that view back out of the destination,
    /// which SwiftUI's cross-window update order does not promise cannot
    /// happen (U-7). This container's own `session` reference is always
    /// cleared, whether or not the view was actually pulled.
    func detachSession() {
        if session?.terminalView.superview === self {
            session?.detach()
        }
        session = nil
    }

    /// Marking `needsLayout` here, not just relying on AppKit's own resize
    /// machinery, is what guarantees `layout()` runs for every geometry
    /// change this container goes through - including the very first one,
    /// before any process has spawned.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let session, session.terminalView.superview === self else { return }
        // Amendment 3, finding 5 (R3-5a): a container that no longer holds
        // its session's view (a move already re-attached it elsewhere,
        // U-7) must not re-frame it, resize its PTY, or report a layout
        // size for it - all three effects below are guarded by the same
        // `superview === self` check `detachSession()` already uses.
        //
        // Assign the frame FIRST: SwiftTerm's `setFrameSize` ->
        // `processSizeChange` chain recomputes `terminal.rows`/`.cols` as a
        // side effect of this assignment, so by the time
        // `containerDidLayout` runs, the terminal's own idea of its grid
        // size already reflects this container's real bounds.
        session.terminalView.frame = bounds
        session.containerDidLayout(size: bounds.size)
        onLayout?(bounds.size)
    }

    /// Explicitly returns first responder to the attached session's
    /// terminal view. `PaneTerminalAttachment` calls this whenever its
    /// focus token changes (a rail click, a sheet/panel dismissal) - AppKit
    /// does not automatically restore first responder after a modal sheet
    /// closes or a `Button` in another view claims it, and Claude Code's
    /// TUI needs keystrokes to reach `terminalView` without an extra click
    /// (recovery matrix: "rail click steals first responder from the
    /// terminal").
    func focusTerminal() {
        guard let window, let session, session.terminalView.superview === self else { return }
        // Amendment 3, finding 5 (R3-5b): the same guard as `layout()` and
        // `detachSession()` - a container that no longer holds its
        // session's view must not claim first responder for it either.
        window.makeFirstResponder(session.terminalView)
    }

    /// Claude Code's TUI reads keystrokes and uses mouse reporting - the
    /// terminal view must be the first responder whenever this container is
    /// actually in a window, so typing does not require an extra click.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusTerminal()
    }

    // Deliberately no `hitTest` override: clicks must reach the terminal
    // view unmodified. CLAUDE.md forbids intercepting anything above the
    // terminal view, and a custom `hitTest` is exactly the kind of thing
    // that would.
}
