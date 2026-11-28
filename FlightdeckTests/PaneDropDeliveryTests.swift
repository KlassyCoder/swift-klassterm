import AppKit
import CoreFoundation
import Foundation
import SwiftTerm
import Testing
@testable import Flightdeck

/// Delivery-route, IME, registration, and marker-drift coverage for the
/// File Drop Into Panes plan (section 8's D-rows) and its Amendment 1
/// (DX1/DX2/DL1/D7'/D8'). Drives the REAL `FlightdeckTerminalView
/// .deliverPaneDrop`/`paneDropDecision` on a view whose `terminalDelegate`
/// is a real `PaneSession` backed by `FakeChildProcessPort`, so a reroute
/// through `sendProgrammatically` or `sendEmulatorReport` (SP-7) fails here
/// even though `PaneDropFormatterTests` cannot see it.
///
/// Imports `SwiftTerm` (unlike `PaneDropFormatterTests`), the
/// `DisplayProfileTests.swift` precedent, for `feed(text:)`,
/// `setMarkedText`, `hasMarkedText`, `getTerminal()`, and
/// `EscapeSequences` (T10's drift guard against SwiftTerm's own markers).
@MainActor
@Suite("Pane drop delivery (File Drop Into Panes)")
struct PaneDropDeliveryTests {

    // MARK: - Fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.panedrop-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// `SendSplitTests.makeRunningSession()`'s recipe (plan section 8's
    /// D-fixture).
    private func makeRunningSession() throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        #expect(session.state == .running) // premise
        return (session, fake)
    }

    /// Raises needs-you THROUGH `AttentionCenter.route` with a registered
    /// token (`SendSplitTests.raiseThroughRouter`'s recipe), never by
    /// writing the signal directly.
    private func raiseThroughRouter(_ session: PaneSession) throws {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { id in id == session.id ? session : nil }
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: session.id) == true) // premise
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // premise
    }

    /// The D-fixture: `file:///tmp/a%20b.png`, whose escaped text is
    /// `"/tmp/a\\ b.png "` - `escape("/tmp/a b.png")` backslash-escapes the
    /// one space, and `content(for:)` appends one trailing space. Both
    /// halves of that arithmetic are independent of the formatter under
    /// test: this is a literal, not a recomputation.
    private static let dropURL = URL(fileURLWithPath: "/tmp/a b.png").absoluteString
    private static let dropItem = PaneDropItem(fileURLString: dropURL)
    private static let dropExpectedText = "/tmp/a\\ b.png "

    private static let bracketStart: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]
    private static let bracketEnd: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]

    // MARK: - T10: marker drift guard

    /// **T10.** Flightdeck's own marker bytes must stay byte-identical to
    /// SwiftTerm's `EscapeSequences.bracketedPasteStart`/`End`, so the pure,
    /// SwiftTerm-free formatter cannot silently drift from what the pinned
    /// SwiftTerm revision itself emits for a real paste.
    ///
    /// Production edit that makes this fail: change either marker constant
    /// in `PaneDropFormatter` without a matching SwiftTerm change.
    @Test func bracketMarkersMatchSwiftTermExactly() {
        #expect(PaneDropFormatter.bracketedPasteStart == EscapeSequences.bracketedPasteStart)
        #expect(PaneDropFormatter.bracketedPasteEnd == EscapeSequences.bracketedPasteEnd)
    }

    // MARK: - D1 (R1, R51)

    /// **D1 (R1, R51).** Bracketed paste on: exactly one write, markers
    /// plus escaped text plus markers - one element in `port.sentData` also
    /// pins R51 (the interrupt heuristic cannot fire, since the payload is
    /// one slice of more than one byte with no bare 0x03/0x1B outside the
    /// markers).
    ///
    /// Production edit that makes this fail: split the payload across
    /// multiple `send(data:)` calls, or fail to bump `deliveredPaneDropCount`.
    @Test func bracketedDeliveryIsOneWriteWithMarkers() throws {
        let (session, port) = try makeRunningSession()
        session.terminalView.feed(text: "\u{1b}[?2004h")
        #expect(session.terminalView.getTerminal().bracketedPasteMode == true) // premise

        let delivered = session.terminalView.deliverPaneDrop([Self.dropItem])

        let expectedPayload = Self.bracketStart + Array(Self.dropExpectedText.utf8) + Self.bracketEnd
        #expect(delivered == true)
        #expect(port.sentData == [expectedPayload])
        #expect(session.terminalView.deliveredPaneDropCount == 1)
        #expect(session.terminalView.lastPaneDropRefusal == nil)
    }

    // MARK: - D2 (R3)

    /// **D2 (R3).** No mode 2004: the write is the escaped text alone, no
    /// markers - including the case where the child toggled the mode on
    /// and back off again before the drop.
    ///
    /// Production edit that makes this fail: always wrap in markers
    /// regardless of `bracketedPasteMode`.
    @Test func unbracketedDeliveryIsTextOnly() throws {
        let (session, port) = try makeRunningSession()
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)
        #expect(port.sentData == [Array(Self.dropExpectedText.utf8)])
    }

    @Test func modeToggledOffAgainStillSendsTextOnly() throws {
        let (session, port) = try makeRunningSession()
        session.terminalView.feed(text: "\u{1b}[?2004h")
        session.terminalView.feed(text: "\u{1b}[?2004l")
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)
        #expect(port.sentData == [Array(Self.dropExpectedText.utf8)])
    }

    // MARK: - D3, mandatory (SP-7)

    /// **D3, mandatory / SP-7.** A drop discharges needs-you with reason
    /// `.keystroke`, exactly as Cmd-V does, because it travels the same
    /// public `AppleTerminalView.send(data:)` funnel. Asserts BOTH halves -
    /// the discharge AND the bytes reaching the port - so neither
    /// "sendProgrammatically instead" nor "sendEmulatorReport instead"
    /// passes alone: one loses the discharge, the other loses the bytes at
    /// the port `FakeChildProcessPort` records for THIS session.
    ///
    /// **The post-discharge assertion is `attention != .needsYou`, not
    /// `== .idle`.** `raiseThroughRouter` raises via a `PermissionRequest`,
    /// which also sets `PaneAttentionSignal.activePromptID` (the turn is
    /// open); `dischargeAttention(reason:)` never touches `activePromptID`,
    /// so with no `Stop` ever delivered, `attention` reads `.working` after
    /// the clear, not `.idle` - the exact same shape as the existing
    /// precedent `DischargeLedgerTests
    /// .typingIntoARaisedPaneRecordsKeystrokeAndStillDeliversTheBytes`
    /// (a real `sendFromKeyboard(_:)` after the same kind of raise), which
    /// asserts `session.attention != .needsYou` for identically this
    /// reason - see also that suite's
    /// `anExitedPanesLedgerIsWhateverLastClearedItWhileAttentionComesFromStateAlone`,
    /// whose doc comment states outright that `.working` after a
    /// `PermissionRequest` clear is deliberate, not a bug. `!= .needsYou`
    /// still distinguishes "discharged" from "not discharged" (the premise
    /// below proves it WAS `.needsYou` first).
    ///
    /// Production edit that makes this fail: route `deliverPaneDrop`'s
    /// deliver branch through `session.sendProgrammatically(_:)` or
    /// `session.sendEmulatorReport(_:)` instead of the public `send(data:)`.
    @Test func deliveryDischargesThroughTheKeyboardFunnelNotAnotherRoute() throws {
        let (session, port) = try makeRunningSession()
        try raiseThroughRouter(session)
        #expect(session.attention == .needsYou) // premise: raised before the drop

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)

        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .keystroke)
        #expect(port.sentData == [Array(Self.dropExpectedText.utf8)])
    }

    // MARK: - D4, mandatory (SP-1)

    /// **D4, mandatory / SP-1.** Every non-`.running` state a real
    /// `PaneSession` can reach refuses `.paneNotRunning` and sends nothing -
    /// driven through the real state machine (`restart()`, a real
    /// termination delivery, `close()`, a real preflight failure), not
    /// constructed by fiat. `.preflightFailed` is reached via a missing
    /// working directory (the existing
    /// `PaneSessionLifecycleTests.attemptSpawnFailsPreflightWhenWorkingDirectoryIsMissing`
    /// recipe), which is equivalent to a failing locator for this purpose:
    /// preflight fails before the locator is ever consulted either way.
    ///
    /// Production edit that makes this fail: widen `PaneDropPlanner.decide`'s
    /// running gate to admit `.terminating` or any other non-`.running`
    /// state.
    @Test func nonRunningStatesRefuseAndSendNothing() throws {
        let dropItem = Self.dropItem

        // Fresh: .idle, no attach.
        do {
            let fake = FakeChildProcessPort()
            let identity = PaneIdentity(folderPath: TestScratch.root.path)
            let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
            #expect(session.state == .idle) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // spawnPermitted: false, then laid out -> .awaitingGeometry.
        do {
            let fake = FakeChildProcessPort()
            let identity = PaneIdentity(folderPath: TestScratch.root.path)
            let session = PaneSession(identity: identity, port: fake, spawnPermitted: false, locator: try Self.succeedingLocator())
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            session.attach(to: container)
            session.containerDidLayout(size: container.bounds.size)
            #expect(session.state == .awaitingGeometry) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // running -> restart() -> .terminating(intent: .restart).
        do {
            let (session, fake) = try makeRunningSession()
            session.restart()
            #expect(session.state == .terminating(intent: .restart)) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // running -> child exits -> .exited.
        do {
            let (session, fake) = try makeRunningSession()
            fake.simulateTermination(generation: 1, rawWaitStatus: 0)
            #expect(session.state == .exited(rawWaitStatus: 0)) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // fresh -> close() -> .closed (markClosed() from .idle).
        do {
            let fake = FakeChildProcessPort()
            let identity = PaneIdentity(folderPath: TestScratch.root.path)
            let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
            session.close()
            #expect(session.state == .closed) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // initialState: .dormant.
        do {
            let fake = FakeChildProcessPort()
            let identity = PaneIdentity(folderPath: TestScratch.root.path)
            let session = PaneSession(
                identity: identity, port: fake, spawnPermitted: true,
                claudeSessionID: UUID(), initialState: .dormant, locator: try Self.succeedingLocator()
            )
            #expect(session.state == .dormant) // premise
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }

        // missing working directory -> .preflightFailed.
        do {
            let fake = FakeChildProcessPort()
            let missingPath = TestScratch.root
                .appendingPathComponent("flightdeck-panedrop-missing-\(UUID().uuidString)").path
            let identity = PaneIdentity(folderPath: missingPath)
            let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            session.attach(to: container)
            session.containerDidLayout(size: container.bounds.size)
            guard case .preflightFailed = session.state else {
                Issue.record("expected preflightFailed, got \(session.state)")
                return
            }
            let sentCountBefore = fake.sentData.count
            #expect(session.terminalView.deliverPaneDrop([dropItem]) == false)
            #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
            #expect(fake.sentData.count == sentCountBefore)
        }
    }

    // MARK: - D5 (R12, race)

    /// **D5 (R12).** The child exits while the drag hovers: `entered`
    /// (stood in for by `paneDropDecision`) said deliver, but by the time
    /// `perform` (stood in for by `deliverPaneDrop`) runs, the termination
    /// has already landed. `performDragOperation` must re-decide from the
    /// CURRENT state, not trust the earlier decision.
    ///
    /// Production edit that makes this fail: cache the `draggingEntered`
    /// decision and reuse it in `performDragOperation` instead of
    /// re-deciding.
    @Test func stateChangeBetweenEnteredAndPerformRefusesAtPerformTime() throws {
        let (session, port) = try makeRunningSession()
        guard case .deliver = session.terminalView.paneDropDecision(for: [Self.dropItem]) else {
            Issue.record("expected deliver at entered-time")
            return
        }
        port.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(session.state == .exited(rawWaitStatus: 0)) // premise

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == false)
        #expect(session.terminalView.lastPaneDropRefusal == .paneNotRunning)
        #expect(port.sentData.isEmpty)
    }

    // MARK: - D6 (SP-8, IME)

    /// **D6 / SP-8.** An in-progress IME composition is discarded before
    /// delivery, mirroring what SwiftTerm's own paste does - no composed
    /// text leaks into or after the dropped payload.
    ///
    /// Production edit that makes this fail: remove the
    /// `discardMarkedText()`/`unmarkText()` call before `send(data:)`.
    @Test func deliveryDiscardsAnInProgressIMEComposition() throws {
        let (session, port) = try makeRunningSession()
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise
        session.terminalView.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(session.terminalView.hasMarkedText() == true) // premise

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)

        #expect(session.terminalView.hasMarkedText() == false)
        #expect(port.sentData == [Array(Self.dropExpectedText.utf8)])
    }

    // MARK: - D7' (R53, registration)

    /// **D7' (R53).** Drop-type registration happens once, at
    /// `PaneSession.init`, before any attach - and, being a property of the
    /// view instance, survives a Rule 1 detach/reattach with no
    /// re-registration needed.
    ///
    /// **Corrected: checking `registeredDraggedTypes` only AFTER an attach
    /// cannot tell "registered once in `init`" apart from "re-registered on
    /// every `attach(to:)` call" - the after-attach premise the previous
    /// version of this test relied on would still pass under that edit.**
    /// `registerForDraggedTypes` is idempotent and `detach()` never
    /// unregisters anything, so moving the call into `attach(to:)` would
    /// still leave the three types registered after `makeRunningSession()`'s
    /// own internal attach, and still leave them registered after this
    /// test's own detach/reattach - nothing here would observably change.
    /// The genuinely discriminating check is the FIRST premise below, on a
    /// session that has never been attached at all: registration in `init`
    /// means it already reads true there; registration moved to
    /// `attach(to:)` would read empty, since attach has not run yet.
    ///
    /// Production edit that makes this fail: move `registerPaneDropTypes()`
    /// out of `PaneSession.init` into `attach(to:)` - the never-attached
    /// premise then reads empty instead of containing the three types.
    @Test func paneDropTypesSurviveDetachAndReattach() throws {
        let neverAttachedFake = FakeChildProcessPort()
        let neverAttachedIdentity = PaneIdentity(folderPath: TestScratch.root.path)
        let neverAttachedSession = PaneSession(identity: neverAttachedIdentity, port: neverAttachedFake, spawnPermitted: true, locator: try Self.succeedingLocator())
        let registeredBeforeAnyAttach = neverAttachedSession.terminalView.registeredDraggedTypes
        #expect(registeredBeforeAnyAttach.contains(.fileURL)) // premise: registered at construction, before any attach
        #expect(registeredBeforeAnyAttach.contains(.URL))
        #expect(registeredBeforeAnyAttach.contains(.string))

        let (session, _) = try makeRunningSession()
        let registered = session.terminalView.registeredDraggedTypes
        #expect(registered.contains(.fileURL))
        #expect(registered.contains(.URL))
        #expect(registered.contains(.string))

        session.detach()
        let freshContainer = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: freshContainer)

        let registeredAfter = session.terminalView.registeredDraggedTypes
        #expect(registeredAfter.contains(.fileURL))
        #expect(registeredAfter.contains(.URL))
        #expect(registeredAfter.contains(.string))
    }

    // MARK: - D8', mandatory (per-item pasteboard read)

    /// **D8', mandatory.** `paneDropItems(from:)` reads each pasteboard
    /// item's three representations directly - this is the exact item
    /// shape `NSPasteboard.readObjects(forClasses: [NSURL.self])` silently
    /// drops (Amendment 1 section 2's measured fact): a URL-plus-title item
    /// and a text-only item on the same pasteboard. Pinning both items
    /// survive, in order, is what proves the reader is per-item rather than
    /// `readObjects`-based. A second case confirms a real `NSURL` still
    /// round-trips through `.fileURL` exactly as production expects. A
    /// third case confirms the same for Finder's REAL shape: a live file
    /// REFERENCE URL string, read back byte-for-byte, never normalised or
    /// resolved at READ time (resolution is `path(fromFileURLString:)`'s
    /// job, tested separately).
    ///
    /// Production edit that makes this fail: revert to
    /// `pasteboard.readObjects(forClasses: [NSURL.self])` (the text-only
    /// item silently vanishes, and the first case's second array element
    /// disappears with no way to tell it was ever there).
    @Test func paneDropItemsReadsPerItemNeverThroughReadObjects() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.klassconcepts.Flightdeck.tests.filedrop.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()

        let itemA = NSPasteboardItem()
        itemA.setString("https://example.com/x", forType: .URL)
        itemA.setString("Example title", forType: .string)
        let itemB = NSPasteboardItem()
        itemB.setString("hello", forType: .string)
        pasteboard.writeObjects([itemA, itemB])

        let items = FlightdeckTerminalView.paneDropItems(from: pasteboard)
        #expect(items == [
            PaneDropItem(urlString: "https://example.com/x", text: "Example title"),
            PaneDropItem(text: "hello")
        ])

        pasteboard.clearContents()
        pasteboard.writeObjects([NSURL(fileURLWithPath: "/tmp/a b.png")])
        let secondRead = FlightdeckTerminalView.paneDropItems(from: pasteboard)
        #expect(secondRead.count == 1)
        #expect(secondRead.first?.fileURLString == "file:///tmp/a%20b.png")

        // Third case: Finder's REAL shape. Finder puts a file REFERENCE URL
        // string (`file:///.file/id=...`), never the plain absolute-path
        // form the second case above uses, under `public.file-url`. Built
        // with the same `CFURLCreateFileReferenceURL`/`CFURLGetString`
        // recipe as `PaneDropFormatterTests
        // .pathFromFileURLStringResolvesALiveFileReferenceURLLikeFinderProvides`
        // (never `(url as URL).absoluteString`, which - measured - returns
        // an already-resolved path for a bridged `CFURL`, not this literal
        // form). This pins that the READ is verbatim: `paneDropItems`
        // itself must not normalise or resolve the string; that happens
        // later, in `path(fromFileURLString:)`.
        pasteboard.clearContents()
        let directory = TestScratch.root
            .appendingPathComponent("panedrop-d8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let referenceFileURL = directory.appendingPathComponent("ref.png")
        try Data("x".utf8).write(to: referenceFileURL)

        guard let referenceCFURL = CFURLCreateFileReferenceURL(kCFAllocatorDefault, referenceFileURL as CFURL, nil)?.takeRetainedValue() else {
            Issue.record("premise: could not create a file reference URL for the fixture")
            return
        }
        guard let referenceURLString = CFURLGetString(referenceCFURL) as String? else {
            Issue.record("premise: could not read the reference URL's string form")
            return
        }
        #expect(referenceURLString.hasPrefix("file:///.file/id="), "premise: this is really a live reference URL string")

        let referenceItem = NSPasteboardItem()
        referenceItem.setString(referenceURLString, forType: .fileURL)
        pasteboard.writeObjects([referenceItem])

        let thirdRead = FlightdeckTerminalView.paneDropItems(from: pasteboard)
        #expect(thirdRead.count == 1)
        #expect(thirdRead.first?.fileURLString == referenceURLString)
    }

    // MARK: - D9 (R14)

    /// **D9 (R14).** A `terminalDelegate` that does not resolve to a
    /// `PaneSession` refuses `.paneUnavailable` - there is nothing to lose
    /// by refusing, unlike the emulator-report fallback (row A19), which
    /// must never drop bytes.
    ///
    /// Production edit that makes this fail: treat a `nil` state as
    /// `.paneNotRunning` instead of `.paneUnavailable`, or attempt delivery
    /// anyway.
    @Test func unresolvedDelegateRefusesAsPaneUnavailable() {
        let view = FlightdeckTerminalView()
        #expect(view.deliverPaneDrop([Self.dropItem]) == false)
        #expect(view.lastPaneDropRefusal == .paneUnavailable)
    }

    /// **A refusal never sticks past the next successful delivery on the
    /// same view.** `lastPaneDropRefusal` is a read of the LAST drop's
    /// outcome, not a latch: a refused drop (here, an empty drag,
    /// `.noUsableContent`) followed by a valid one on the same view must
    /// clear it back to `nil`, with the second drop's bytes still reaching
    /// the port.
    ///
    /// Production edit that makes this fail: only ever SET
    /// `lastPaneDropRefusal` (on refuse) and never clear it (on deliver) -
    /// `.noUsableContent` would then still read back after the second,
    /// successful drop.
    ///
    /// **Corrected: moving the `nil`-clear to the TOP of `deliverPaneDrop`
    /// (before deciding), rather than removing it, does NOT red this
    /// test.** The second call's decision is `.deliver`, so whether the
    /// clear runs unconditionally up front or specifically inside the
    /// `.deliver` branch, `lastPaneDropRefusal` reads `nil` either way at
    /// the end of that call - this test cannot tell those two shapes apart.
    @Test func aRefusalClearsOnTheNextSuccessfulDelivery() throws {
        let (session, port) = try makeRunningSession()

        #expect(session.terminalView.deliverPaneDrop([]) == false)
        #expect(session.terminalView.lastPaneDropRefusal == .noUsableContent) // premise: a real refusal happened first

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)

        #expect(session.terminalView.lastPaneDropRefusal == nil)
        #expect(port.sentData == [Array(Self.dropExpectedText.utf8)])
    }

    // MARK: - D10 (R4, kitty)

    /// **D10 (R4).** With kitty keyboard flags on AND mode 2004 on, the
    /// bytes are byte-identical to the plain-bracketed case (D1) - SwiftTerm's
    /// own paste only diverges from plain bracketed delivery when bracketed
    /// paste is OFF (the accepted residual, row R5).
    ///
    /// Production edit that makes this fail: branch on kitty flags inside
    /// `deliverPaneDrop`/`payload(text:bracketedPaste:)` and CSI-u encode
    /// the text even while bracketed paste is on.
    @Test func kittyFlagsWithBracketedPasteOnMatchesPlainBracketedDelivery() throws {
        let (session, port) = try makeRunningSession()
        session.terminalView.feed(text: "\u{1b}[>1u")
        session.terminalView.feed(text: "\u{1b}[?2004h")
        #expect(!session.terminalView.getTerminal().keyboardEnhancementFlags.isEmpty) // premise
        #expect(session.terminalView.getTerminal().bracketedPasteMode == true) // premise

        #expect(session.terminalView.deliverPaneDrop([Self.dropItem]) == true)

        let expectedPayload = Self.bracketStart + Array(Self.dropExpectedText.utf8) + Self.bracketEnd
        #expect(port.sentData == [expectedPayload])
    }

    // MARK: - DX1 (text delivery)

    /// **DX1.** Multi-line text delivers intact, INSIDE the markers, when
    /// bracketed paste is on; the same drop refuses `.needsBracketedPaste`
    /// (SP-2) and sends nothing when the mode is off - the paired
    /// permit/refusal for the text injection surface.
    ///
    /// Production edit that makes this fail: drop the bracketed-mode gate
    /// from `normalizedText`, or wrap unbracketed text in markers anyway.
    @Test func textDeliveryRoutesBytesInsideBracketsWhenModeIsOn() throws {
        let (session, port) = try makeRunningSession()
        session.terminalView.feed(text: "\u{1b}[?2004h")
        #expect(session.terminalView.getTerminal().bracketedPasteMode == true) // premise

        #expect(session.terminalView.deliverPaneDrop([PaneDropItem(text: "a\nb")]) == true)

        let expectedPayload = Self.bracketStart + [0x61, 0x0A, 0x62] + Self.bracketEnd
        #expect(port.sentData == [expectedPayload])
    }

    @Test func textDeliveryWithMultilineContentRefusesWhenModeIsOff() throws {
        let (session, port) = try makeRunningSession()
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise

        #expect(session.terminalView.deliverPaneDrop([PaneDropItem(text: "a\nb")]) == false)
        #expect(session.terminalView.lastPaneDropRefusal == .needsBracketedPaste)
        #expect(port.sentData.isEmpty)
    }

    // MARK: - DX2 (AR25, race)

    /// **DX2 (AR25).** The child toggles mode 2004 OFF between
    /// `draggingEntered` and `performDragOperation` (both main-thread, so
    /// the only interleaving that matters is call order): `perform` must
    /// re-decide with the LIVE mode, refusing a drop that looked
    /// deliverable a moment earlier.
    ///
    /// Production edit that makes this fail: cache the bracketed-paste mode
    /// read at `draggingEntered` time instead of re-reading it in
    /// `paneDropDecision` on every call.
    @Test func modeToggledOffBetweenEnteredAndPerformRefusesAtPerformTime() throws {
        let (session, port) = try makeRunningSession()
        session.terminalView.feed(text: "\u{1b}[?2004h")
        guard case .deliver = session.terminalView.paneDropDecision(for: [PaneDropItem(text: "a\nb")]) else {
            Issue.record("expected deliver while bracketed paste was on")
            return
        }
        session.terminalView.feed(text: "\u{1b}[?2004l")
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise

        #expect(session.terminalView.deliverPaneDrop([PaneDropItem(text: "a\nb")]) == false)
        #expect(session.terminalView.lastPaneDropRefusal == .needsBracketedPaste)
        #expect(port.sentData.isEmpty)
    }

    // MARK: - DL1 (link delivery)

    /// **DL1.** A dropped link is delivered as its raw, percent-encoded
    /// address - never backslash-escaped like a file path, and never with
    /// a trailing-space omission either (links join like files, with one
    /// trailing space).
    ///
    /// **The fixture link deliberately carries `?`, `&`, `=`, and the title
    /// carries a bare space.** A plain `https://example.com/x` link has no
    /// character `escape(_:)` (the file escaper) would ever touch, so a
    /// mutation routing links through it first would pass unnoticed here
    /// with that fixture. Verified with a scratch probe:
    /// `URL(string: "https://example.com/a?q=1&r=2")?.absoluteString` is
    /// byte-identical to the input (none of `?`/`&`/`=` need percent-
    /// encoding at these positions), while `escape(_:)` on that same string
    /// backslash-escapes `?`, `&`, and both `=` characters - so the two
    /// outcomes are visibly different if the wrong route is ever taken.
    ///
    /// Production edit that makes this fail: route links through
    /// `escape(_:)` before joining (this fixture would then arrive as
    /// `"https://example.com/a\\?q\\=1\\&r\\=2 "`, which Claude Code and
    /// Codex do not expect for a URL).
    @Test func linkDeliveryIsRawTextNeverEscaped() throws {
        let (session, port) = try makeRunningSession()
        #expect(session.terminalView.getTerminal().bracketedPasteMode == false) // premise

        #expect(session.terminalView.deliverPaneDrop([PaneDropItem(urlString: "https://example.com/a?q=1&r=2", text: "Example title")]) == true)

        #expect(port.sentData == [Array("https://example.com/a?q=1&r=2 ".utf8)])
    }
}
