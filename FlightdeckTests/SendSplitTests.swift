import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.1 property S1.6 and rows A16, A17a, A17b, A18, A19, A31, A32: the
/// three-way send split. `TerminalViewDelegate.send(source:data:)` is the
/// emulator's entire outbound channel, not a keystroke callback, and only
/// user input on it is evidence a human is attending to the pane. After the
/// split, only a human clears a badge.
///
/// **This is hardening, not a defect fix** (amendment 1, section E.1). The
/// plan's original section 1.4 priced the emulator funnel as a live defect
/// at 30-120 calls per second from mouse motion; the measurement (section A)
/// refuted that: motion produces zero delegate calls, focus-out never fires
/// across a pane switch, and the only measured traveller is focus-in
/// (`ESC[I`, once per pane arrival), which on the selection path lands on a
/// pane selection has already discharged. What survives is narrower and
/// honestly unmeasured: a focus-in after a SHEET dismissal (A31) and any
/// device response while a badge is up (A32). No test here claims
/// otherwise; each test's doc comment says which world it models.
///
/// **Split coverage, stated as such, never claimed end to end.** No test
/// imports `SwiftTerm`, so nothing here constructs a `Terminal` or drives
/// AppKit first-responder changes. The T-S1.6 cases drive
/// `PaneSession.sendEmulatorReport` with literal byte slices (the byte path);
/// the view-route cases drive `FlightdeckTerminalView.dispatchEmulatorReport`
/// (the override's decision, minus the one untestable line that calls
/// `super`). Whether AppKit and SwiftTerm really emit those bytes on those
/// occasions is what the 2026-09-12 measurement covered, for the cases it
/// covered, and is re-driven on any SwiftTerm, Claude Code, or macOS bump
/// (row A20).
///
/// Byte literals and their provenance (xterm `ctlseqs`, SwiftTerm
/// `Terminal.sendFocusReport()`): focus-in `ESC[I` = `1B 5B 49`; focus-out
/// `ESC[O` = `1B 5B 4F`; SGR 1006 mouse report `CSI < Cb ; Cx ; Cy M`, with
/// motion adding 32 to the button code and "no button" being 3, so
/// motion-with-no-button is `Cb = 35`; a left-button press is `Cb = 0`;
/// primary DA reply `CSI ? 1 ; 2 c` (VT100 with AVO).
@MainActor
@Suite("Send split (P5.1)")
struct SendSplitTests {

    // MARK: - Byte fixtures

    /// `ESC[I`: focus-in. **Measured** to travel the emulator funnel.
    private static let focusIn: [UInt8] = [0x1B, 0x5B, 0x49]
    /// `ESC[O`: focus-out. **Measured NOT** to fire across a pane switch.
    private static let focusOut: [UInt8] = [0x1B, 0x5B, 0x4F]
    /// SGR motion, no button held, column 10, row 5.
    private static let sgrMotion: [UInt8] = Array("\u{1B}[<35;10;5M".utf8)
    /// SGR left-button press, column 10, row 5.
    private static let sgrPress: [UInt8] = Array("\u{1B}[<0;10;5M".utf8)
    /// Primary DA reply, VT100 with AVO.
    private static let da1Reply: [UInt8] = Array("\u{1B}[?1;2c".utf8)

    // MARK: - Fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.sendsplit-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeRunningSession() throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        #expect(session.state == .running) // setup
        return (session, fake)
    }

    /// Raises needs-you THROUGH `AttentionCenter.route` with a registered
    /// token (plan section 10's fixture for A16/A17), never by writing the
    /// signal directly, so the state the test then protects was produced by
    /// the production path. Returns the raise instant for the
    /// survives-unchanged assertion.
    private func raiseThroughRouter(_ session: PaneSession) throws -> Date {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { id in id == session.id ? session : nil }
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: session.id) == true) // setup
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup: the router applied it
        return try #require(session.attentionSignal.needsYouSince)
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-sendsplit-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// The `PaneWorkspaceTests.makeWorkspace()` recipe, for the two rows
    /// (A18, A31) whose fixture is a real selection change.
    private func makeLaidOutWorkspace() throws -> (workspace: PaneWorkspace, workstream: WorkstreamID) {
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            derivedDataRootOverride: TestScratch.root
                .appendingPathComponent("flightdeck-sendsplit-derived-\(UUID().uuidString)", isDirectory: true),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
        let workstream = try #require(workspace.createWorkstream(name: "M")?.id)
        // P5.3: geometry is per window. One claimed window hosting the
        // workstream, laid out once and key - the state production
        // presents when one window shows the rail. Keystroke discharge
        // (D4) is deliberately NOT window-conditional, so keyness here is
        // ordinary fixture state, not a precondition any test in this file
        // depends on.
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
        return (workspace, workstream)
    }

    private func openRunningPane(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, select: Bool) throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: name, workstreamID: workstream, select: select)
        #expect(session.state == .running) // setup
        let port = try #require(session.port as? FakeChildProcessPort)
        return (session, port)
    }

    /// The shared S1.6 body: an emulator report against a raised pane must
    /// leave the raise untouched (same `needsYouSince`, still `.needsYou`,
    /// ledger still `nil`) AND still reach the port as exactly those bytes,
    /// so the falsifying edit cannot be "fixed" by dropping them.
    private func assertEmulatorReportIsInertForAttention(_ bytes: [UInt8]) throws {
        let (session, port) = try makeRunningSession()
        let since = try raiseThroughRouter(session)

        session.sendEmulatorReport(ArraySlice(bytes))

        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.needsYouSince == since)
        #expect(session.lastDischargeReason == nil)
        #expect(session.lastDischargedAt == nil)
        #expect(port.sentData == [bytes])
    }

    // MARK: - S1.6, the byte path, one case per world

    // The five cases below pass identically and cannot distinguish their
    // payloads (`sendEmulatorReport` never inspects bytes), so the
    // epistemic label lives in each NAME as well as its comment: the
    // measured-production case is unqualified; `MeasuredUnreached` guards a
    // path the probe showed does not fire today; `Unmeasured` guards a path
    // nobody has driven. A listing must not read all five as confirmed.

    /// **T-S1.6a: `ESC[I`, focus-in. Models production exactly
    /// [measured].** This is the sequence the 2026-09-12 probe saw travel
    /// the emulator funnel, twice per pane switch round trip, three bytes
    /// each, no key pressed - the proof the callback is not a keystroke
    /// path. The original plan had this case drive `ESC[O`, the sequence
    /// that does NOT fire; the measurement bought this improvement.
    /// Falsifying edit (S1.6's own): route the emulator funnel back through
    /// the delegate (`sendFromKeyboard`) - the raise is lost and the ledger
    /// reads `.keystroke`.
    @Test func focusInReportNeverDischargesAndStillReachesTheChild() throws {
        try assertEmulatorReportIsInertForAttention(Self.focusIn)
    }

    /// **T-S1.6a2 / row A16: `ESC[O`, focus-out. Guards a source-reachable,
    /// production-UNREACHED path.** `resignFirstResponder` ->
    /// `setTerminalFocus(false)` -> `sendFocusReport()` exists in the pinned
    /// source, and the probe measured that it never fires across a pane
    /// switch: `detach()`'s `removeFromSuperview()` does not cause AppKit to
    /// resign first-responder status. **Re-drive at P5.3**, where window and
    /// responder churn (an explicit `makeFirstResponder` elsewhere, a sheet
    /// taking first responder) arrives; the guard stands regardless.
    @Test func focusOutReportMeasuredUnreachedNeverDischargesAndStillReachesTheChild() throws {
        try assertEmulatorReportIsInertForAttention(Self.focusOut)
    }

    /// **T-S1.6b / row A17a: SGR mouse motion, no button. Source-reachable,
    /// MEASURED-unreached.** Sustained motion across a live pane produced
    /// zero delegate calls. Three independent conditions could each be the
    /// false link (amendment section B), cheapest first: (1)
    /// `terminal.mouseMode` is not `.anyEvent` - Claude Code enables
    /// 1000/1002/1003/1006 but `mouseMode` is a single value and the last
    /// DECSET wins, and `.buttonEventTracking` (1002) sends nothing on plain
    /// motion by design; (2) `mouseMoved` is not delivered, since SwiftTerm's
    /// macOS 26 path routes movement through a shared per-window monitor
    /// whose registration may differ under a SwiftUI-hosted window; (3) the
    /// macOS 26 bounds early-return rejects the point. Cheapest check: log
    /// `getTerminal().mouseMode` once from a live pane.
    @Test func mouseMotionReportMeasuredUnreachedNeverDischargesAndStillReachesTheChild() throws {
        try assertEmulatorReportIsInertForAttention(Self.sgrMotion)
    }

    /// **T-S1.6c / row A17b: SGR button press. UNMEASURED, not unreached -
    /// the distinction is the point.** Click (`mouseDown`/`mouseUp` ->
    /// `sharedMouseEvent`, mode 1000 territory), drag (`mouseDragged` ->
    /// `sendButtonTracking()`), and scroll are three source branches
    /// different from motion's, and none was driven. A17a's negative must
    /// not be read as covering them. Structurally confined to the selected
    /// pane (only its view is in the hierarchy), which bounds the harm to a
    /// raise that arrived while the pane was already selected. Drive: click
    /// inside the terminal with the probe in place.
    @Test func mousePressReportUnmeasuredNeverDischargesAndStillReachesTheChild() throws {
        try assertEmulatorReportIsInertForAttention(Self.sgrPress)
    }

    /// **T-S1.6d / row A32: primary DA reply. UNMEASURED and unenumerable
    /// by reading either program.** Every such reply reaches the emulator
    /// funnel through `Terminal.sendResponse`; what decides WHEN one is
    /// emitted is when Claude Code queries its terminal, a property of
    /// Claude Code's binary that moves between releases. Partial negative:
    /// no traffic during a raised, untouched prompt, over an unstated
    /// duration. Unprobed: window resize, alt-screen transition, `/compact`,
    /// startup. The surviving instance of the original concern and the
    /// strongest remaining argument for the split: it converts an
    /// unenumerable question into a structural non-question.
    @Test func deviceAttributeReplyUnmeasuredNeverDischargesAndStillReachesTheChild() throws {
        try assertEmulatorReportIsInertForAttention(Self.da1Reply)
    }

    // MARK: - S1.6, the view's own route

    /// **S1.6, the routing half.** The five cases above prove
    /// `sendEmulatorReport` is inert for attention; this proves
    /// `FlightdeckTerminalView` actually sends the emulator funnel THERE
    /// when its delegate is the session, and not through the delegate's
    /// `sendFromKeyboard`. Driven through `dispatchEmulatorReport`, the
    /// override's whole decision minus the one line that calls `super`
    /// (split coverage: that line is untestable without `import SwiftTerm`).
    /// Falsifying edits: make the dispatch call `fallback()` unconditionally
    /// (`fallbackCalls` reads 1, nothing at the port); make it call the
    /// delegate's `send` (the raise is lost, ledger reads `.keystroke`).
    @Test func theViewRoutesAnEmulatorReportToSendEmulatorReportNotToTheKeyboardPath() throws {
        let (session, port) = try makeRunningSession()
        let since = try raiseThroughRouter(session)
        var fallbackCalls = 0

        session.terminalView.dispatchEmulatorReport(ArraySlice(Self.focusIn)) { fallbackCalls += 1 }

        #expect(port.sentData == [Self.focusIn])
        #expect(fallbackCalls == 0)
        #expect(session.terminalView.unresolvedDelegateReportCount == 0)
        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.needsYouSince == since)
        #expect(session.lastDischargeReason == nil)
    }

    // MARK: - Row A19: no resolvable session

    /// **Row A19.** A `FlightdeckTerminalView` whose `terminalDelegate` does
    /// not resolve to a `PaneSession` (nil, here - the bare construction)
    /// must still deliver every byte via the `super` route, in order, and
    /// count the event (logged `.error` once - the log itself is not
    /// observable, the counter that gates it is). Never a silent drop: a
    /// dropped DA response hangs the child's query, which reads as a frozen
    /// TUI. Falsifying edits: drop the `else` branch (nothing forwarded);
    /// forward without counting (`unresolvedDelegateReportCount` stays 0).
    @Test func anUnresolvedDelegateStillForwardsEveryByteThroughTheFallbackAndCountsIt() {
        let view = FlightdeckTerminalView()
        var forwarded: [[UInt8]] = []

        for bytes in [Self.focusIn, Self.da1Reply, Self.sgrPress] {
            view.dispatchEmulatorReport(ArraySlice(bytes)) { forwarded.append(bytes) }
        }

        #expect(forwarded == [Self.focusIn, Self.da1Reply, Self.sgrPress])
        #expect(view.unresolvedDelegateReportCount == 3)
    }

    // MARK: - Row A18: the measured common case

    /// **Row A18: a full pane switch away-and-back against a pane raised
    /// beforehand.** The measured common case: a rail click runs
    /// `selectPane(id:)` (which discharges `.selected` synchronously) and
    /// only afterwards makes the view first responder, producing `ESC[I`.
    /// So the focus-in lands on an already-clear signal and, under the
    /// ledger's clearing-condition rule, writes nothing.
    ///
    /// **Asserts the ledger, never the focus-in line count.** The probe saw
    /// two `ESC[I` lines per round trip, but the count is genuinely
    /// ambiguous (amendment section C): "one per arrival" and "one rail
    /// click bumps `focusToken` twice" are both consistent with it, and
    /// pinning either number pins an ordering nobody has established. This
    /// fixture sends two, the higher reading; the ledger figure is exactly
    /// one entry, `.selected`, under both readings, and `lastDischargedAt`
    /// is the instant of the selection, not of any focus-in.
    ///
    /// Falsifying edits: route focus-in through `sendFromKeyboard` (the
    /// ledger would still read `.selected` here because the focus-in
    /// clears nothing, which is exactly why A31 exists as the
    /// discriminating ordering); drop `port.send` from `sendEmulatorReport`
    /// (zero focus-in writes reach the child).
    @Test func aPaneSwitchAwayAndBackLeavesExactlyOneLedgerEntryTheSelection() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let (a, portA) = try openRunningPane(workspace, "A", in: workstream, select: true)
        let (b, _) = try openRunningPane(workspace, "B", in: workstream, select: false)
        #expect(workspace.selectedPaneID == a.id) // setup
        a.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(a.attention == .needsYou) // setup: raised while selected, nothing clears it
        #expect(a.lastDischargeReason == nil) // setup

        workspace.selectPane(id: b.id)
        #expect(a.attention == .needsYou) // setup: leaving does not clear
        let beforeReturn = Date()
        workspace.selectPane(id: a.id)
        let afterReturn = Date()
        let clearedAt = try #require(a.lastDischargedAt)
        #expect(a.lastDischargeReason == .selected)
        #expect(clearedAt >= beforeReturn)
        #expect(clearedAt <= afterReturn)

        // The focus-in reports the emulator sends on arrival - two, per the
        // higher of the two readings in amendment section C.
        a.sendEmulatorReport(ArraySlice(Self.focusIn))
        a.sendEmulatorReport(ArraySlice(Self.focusIn))

        #expect(a.lastDischargeReason == .selected)
        #expect(a.lastDischargedAt == clearedAt)
        #expect(a.attention != .needsYou)
        #expect(portA.sentData == [Self.focusIn, Self.focusIn])
        #expect(portA.sentData.allSatisfy { $0.count == 3 })
        #expect(portA.sentData.contains(Self.focusOut) == false)
    }

    // MARK: - Row A31: the one ordering where focus-in is not redundant

    /// **Row A31: a raise arrives while a sheet is up; the user dismisses
    /// it.** Pane A is selected and already clear. A sheet takes first
    /// responder. A hook raises needs-you on A while the sheet is up (the
    /// listener is independent of the sheet). Dismissal bumps `focusToken`
    /// -> `focusTerminal()` -> `becomeFirstResponder` -> `ESC[I`, with no
    /// selection change and no keystroke - and before the split that was a
    /// discharge of a raise the user never saw. **This is the surviving
    /// user-reachable instance of the original concern.** `[code-reading]`,
    /// unmeasured: the chain is read from `ConsoleRootView`'s three
    /// `onDismiss: { focusToken += 1 }` sites and `PaneContainerView
    /// .focusTerminal()`'s own doc comment, not observed. Drive by hand:
    /// probe in place, open the Worktrees sheet, raise via the router,
    /// dismiss, look for `1b 5b 49`.
    ///
    /// The fixture models the byte that dismissal produces, delivered on
    /// the emulator funnel against a raise that no selection has cleared;
    /// the raise must survive, the queue must still list the pane, and the
    /// bytes must still reach the child. Falsifying edit: route the
    /// emulator funnel through `sendFromKeyboard` - the raise is lost with
    /// no ledger entry any human action explains.
    @Test func aFocusInAfterSheetDismissalDoesNotDischargeARaiseTheUserNeverSaw() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let (a, portA) = try openRunningPane(workspace, "A", in: workstream, select: true)
        #expect(workspace.selectedPaneID == a.id) // setup: selected and clear
        #expect(a.attention == .idle) // setup
        #expect(a.lastDischargeReason == nil) // setup: nothing has ever cleared it

        // The sheet is up; the raise arrives through the router.
        let token = SpawnToken.mint()
        #expect(workspace.attention.register(token: token, paneID: a.id) == true) // setup
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        let since = try #require(a.attentionSignal.needsYouSince)
        #expect(a.attention == .needsYou) // setup
        #expect(workspace.attentionQueue.map(\.id) == [a.id]) // setup

        // Dismissal: `focusTerminal()` makes the view first responder and
        // the emulator reports focus-in to the child.
        a.sendEmulatorReport(ArraySlice(Self.focusIn))

        #expect(a.attention == .needsYou)
        #expect(a.attentionSignal.needsYouSince == since)
        #expect(a.lastDischargeReason == nil)
        #expect(workspace.attentionQueue.map(\.id) == [a.id])
        #expect(portA.sentData == [Self.focusIn])
    }
}
