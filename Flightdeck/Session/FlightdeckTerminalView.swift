import AppKit
import Foundation
import os
import SwiftTerm

/// The ONLY `TerminalView` this app constructs. Exists for two reasons now:
/// `TerminalViewDelegate.send(source:data:)` is not a keystroke callback, it
/// is the emulator's entire outbound channel, and only one kind of traffic
/// on it is evidence a human is attending to the pane; and, since the File
/// Drop Into Panes slice, this is also the only place a drag destination
/// for files, web links, and plain text can live (SwiftTerm itself has no
/// dragging-destination support at all).
///
/// Two funnels reach `terminalDelegate?.send` on macOS at the pinned
/// SwiftTerm revision `5d14406844143538cd8f8851d2d8a67c1fe443e5`:
/// `AppleTerminalView.send(data:)` (`Apple/AppleTerminalView.swift`, the
/// user-input funnel: every keystroke, paste, kitty event) and
/// `MacTerminalView.send(source:data:)` (`Mac/MacTerminalView.swift`,
/// declared `open`, reached only from `Terminal`'s own `tdel?.send`). This
/// class overrides the second, so it receives WHATEVER `Terminal` sends
/// through `tdel?.send` - five call sites in `Terminal.swift`, not all of
/// which are read. The measured/expected members are focus reports, mouse
/// reports, and device responses (below); **two further sites carry USER
/// INPUT**, read only at this review, not before: `Terminal
/// .sendUserInput(_:)` (`Terminal.swift:1936-1938`, whose own doc says
/// hosts should use it for "keyboard, paste, and programmatic input" - no
/// caller anywhere today, a public API a future SwiftTerm path or host
/// could reach), and `handleSemanticPromptClick(at:modifiers:)`
/// (`Terminal.swift:2338-2390`, reached from a real `mouseUp` at
/// `Mac/MacTerminalView.swift:2975`, sending either a synthesized SGR click
/// report or arrow keys). **This does not widen the routing** - both still
/// belong on this override, not on the keyboard path, because neither is
/// evidence the user read a needs-you prompt any more than a mouse or
/// device report is. The semantic-prompt route is additionally gated
/// behind mouse reporting DECLINING the event, `!isCurrentBufferAlternate`,
/// and `semanticInput == .armed`, so it cannot fire while Claude Code holds
/// modes 1000/1002/1003/1006 on the alt screen. The direction if it ever
/// does fire is OVER-raise, which row A20 names as the safe side - but
/// stated plainly rather than left implicit: **a user click that moves the
/// cursor in an OSC 133 prompt used to discharge the badge and, after this
/// override, does not.**
///
/// **Measured 2026-09-12 against this SwiftTerm revision, Claude Code
/// 2.1.257, macOS 26** (P5.1 amendment 1, sections A-D): focus-in (`ESC[I`,
/// 3 bytes) travels the emulator funnel once per pane arrival; mouse motion
/// produced zero delegate calls; focus-out (`ESC[O`) never fired across a
/// pane switch; click, drag, scroll and every device response are
/// unmeasured. Reachability is configuration-dependent on all three of
/// those versions (row A20): on any bump of any of them, re-add the probe
/// and re-drive the six gestures in amendment section A.1.
///
/// This is NOT a mouse-handler override and NOT a `hitTest` override. It
/// swallows nothing and drops nothing; every byte SwiftTerm generates still
/// reaches the child, in order, on the main thread. If `terminalDelegate`
/// does not resolve to a `PaneSession` (row A19), the bytes go through
/// `super.send(source:data:)` and the event is logged `.error` once - never
/// a silent drop, because a dropped device response hangs the child's query
/// and reads as a frozen TUI.
///
/// Lives in `Session/`, not `Attention/`: it enforces a `PaneSession`
/// invariant (Rule 1: the session owns the view), and
/// `AttentionSourceScanTests` forbids the token `terminalview` under
/// `Flightdeck/Attention/`.
///
/// **The override is the one production line no test can reach.** It is
/// deliberately ONE LINE, forwarding everything to `dispatchEmulatorReport`
/// below:
///
/// ```swift
/// override func send(source: Terminal, data: ArraySlice<UInt8>) {
///     dispatchEmulatorReport(data) { super.send(source: source, data: data) }
/// }
/// ```
///
/// `dispatchEmulatorReport` carries the whole decision - resolve
/// `terminalDelegate as? PaneSession`, forward to
/// `PaneSession.sendEmulatorReport` on success, fall back losslessly and
/// count the miss on failure - so the decision is testable without any test
/// importing `SwiftTerm`. Do not move logic into the override to
/// "simplify" it: a mutation confined to that one line survives by
/// construction, and that is a known, accepted gap (S1.6's own coverage
/// statement), not an oversight to close by relocating code into it.
final class FlightdeckTerminalView: TerminalView {
    /// Test seam, plain `Int`: how many emulator reports arrived while
    /// `terminalDelegate` did not resolve to a `PaneSession` (row A19).
    /// Counted on every such report; the `.error` log fires only when this
    /// reads 1, so a runaway is one line, not one per report - the counter
    /// is what makes "logged once" observable at all, since the log line
    /// itself is not.
    private(set) var unresolvedDelegateReportCount = 0

    /// Test seam: a `FlightdeckTerminalView` a test can construct without
    /// naming any SwiftTerm type (`TerminalOptions`) - the row A19 fixture,
    /// where `terminalDelegate` is nil by construction.
    convenience init() {
        self.init(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular), options: TerminalOptions(scrollback: 100))
    }

    /// The whole of the override's decision, factored out so a test can
    /// drive it with literal bytes and a closure standing in for
    /// `super.send(source:data:)` - a test cannot call the override itself,
    /// which takes a `Terminal` no test file can name. `fallback` is
    /// invoked ONLY when `terminalDelegate` is not a `PaneSession`; when it
    /// is, `data` goes to `PaneSession.sendEmulatorReport`. Split coverage,
    /// stated as such: the one line the override adds on top of this
    /// (`{ super.send(source: source, data: data) }`) is untestable without
    /// `import SwiftTerm`, the same shape as the delegate's one-line
    /// forward documented on `PaneSession.sendFromKeyboard`.
    ///
    /// **Row A19's fallback stays lossless even when the cast fails.** A
    /// dropped device-attribute response hangs the child's query and reads
    /// as a frozen TUI, which is why this always calls `fallback()` on a
    /// failed resolution rather than swallowing the bytes - the miss is
    /// recorded, never silently absorbed.
    func dispatchEmulatorReport(_ data: ArraySlice<UInt8>, fallback: () -> Void) {
        guard let session = terminalDelegate as? PaneSession else {
            unresolvedDelegateReportCount += 1
            if unresolvedDelegateReportCount == 1 {
                Log.session.error("FlightdeckTerminalView: terminalDelegate did not resolve to a PaneSession; falling back to super.send so bytes are never dropped")
            }
            fallback()
            return
        }
        session.sendEmulatorReport(data)
    }

    /// The one production line `dispatchEmulatorReport` above exists to
    /// keep this small: resolve the delegate, forward, and - only on a
    /// failed resolution - fall back to `super.send` so no byte is ever
    /// dropped. This line itself is untestable without `import SwiftTerm`
    /// (it names `Terminal`), which is exactly why the decision above lives
    /// in a plain-Swift method instead.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        dispatchEmulatorReport(data) { super.send(source: source, data: data) }
    }

    // MARK: - File Drop Into Panes

    /// Registered by `registerPaneDropTypes()`. `.fileURL` for a Finder
    /// drag, `.URL` for a browser link, `.string` for dragged plain text -
    /// see `PaneDropItem`'s own doc comment for why each is read per item
    /// rather than through `NSPasteboard.readObjects`.
    static let paneDropPasteboardTypes: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string]

    /// Called once from `PaneSession.init`. A property of the view
    /// instance, so it survives detach/reattach (Rule 1 pane switches,
    /// window moves) with no re-registration needed.
    func registerPaneDropTypes() {
        registerForDraggedTypes(Self.paneDropPasteboardTypes)
    }

    /// Reads every pasteboard item's three representations directly -
    /// deliberately never `NSPasteboard.readObjects(forClasses:)`, which
    /// silently skips an item carrying none of the requested classes and
    /// so cannot be used to detect (and refuse) a mixed drag.
    static func paneDropItems(from pasteboard: NSPasteboard) -> [PaneDropItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            PaneDropItem(
                fileURLString: item.string(forType: .fileURL),
                urlString: item.string(forType: .URL),
                text: item.string(forType: .string)
            )
        }
    }

    /// Side-effect free: reads the delegate's `PaneSessionState` (if any)
    /// and the child's live bracketed-paste mode, then defers to
    /// `PaneDropPlanner.decide`. Shared by both overrides below.
    func paneDropDecision(for items: [PaneDropItem]) -> PaneDropDecision {
        PaneDropPlanner.decide(
            items: items,
            state: (terminalDelegate as? PaneSession)?.state,
            bracketedPasteMode: terminal.bracketedPasteMode
        )
    }

    /// `nil` after a successful delivery; the refusal reason after a
    /// refusal. A test seam only: `deliverPaneDrop` WRITES this from the
    /// decision it already switched on, it does not read it back to decide
    /// its own return value.
    private(set) var lastPaneDropRefusal: PaneDropRefusal?
    /// Test seam: how many drops this view has delivered. Starts at 0.
    private(set) var deliveredPaneDropCount = 0

    /// On refuse: record the reason, log `.info` with the reason and item
    /// count (never the paths), send nothing, return `false`. On deliver:
    /// discard any in-progress IME composition (mirroring what SwiftTerm's
    /// own paste does before it sends), then route the payload through the
    /// PUBLIC `AppleTerminalView.send(data:)` funnel - the same door
    /// Cmd-V uses, so the OSC 133 submission scanner and the interrupt
    /// heuristic see the drop exactly as they would see a real paste, and
    /// the delegate discharges attention with reason `.keystroke` as a
    /// side effect of that same call. Never routes through
    /// `sendProgrammatically` or `sendEmulatorReport` (see those methods'
    /// own doc comments on `PaneSession`).
    @discardableResult
    func deliverPaneDrop(_ items: [PaneDropItem]) -> Bool {
        switch paneDropDecision(for: items) {
        case .refuse(let refusal):
            lastPaneDropRefusal = refusal
            Log.session.info("FlightdeckTerminalView: refused pane drop, reason=\(String(describing: refusal), privacy: .public), items=\(items.count, privacy: .public)")
            return false
        case .deliver(let payload):
            if hasMarkedText() {
                inputContext?.discardMarkedText()
                unmarkText()
            }
            send(data: payload[...])
            lastPaneDropRefusal = nil
            deliveredPaneDropCount += 1
            return true
        }
    }

    /// The accepted untestable glue (it needs a real `NSDraggingInfo`);
    /// everything it calls is testable. `draggingUpdated` is deliberately
    /// not implemented, so AppKit reuses this result and the decision runs
    /// at most twice per drag gesture.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        PaneDropPlanner.dragOperation(
            for: paneDropDecision(for: Self.paneDropItems(from: sender.draggingPasteboard)),
            sourceMask: sender.draggingSourceOperationMask
        )
    }

    /// The other half of the accepted untestable glue; re-decides from the
    /// pasteboard's CURRENT contents rather than trusting whatever
    /// `draggingEntered` returned, so a child that toggles bracketed paste
    /// between the two callbacks is handled correctly.
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        deliverPaneDrop(Self.paneDropItems(from: sender.draggingPasteboard))
    }
}
