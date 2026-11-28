import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Rule 1 as an assertion: "the session owns the process; the view only
/// attaches." `detach()` must never signal the process or touch `state`,
/// and the buffer must survive being unattached, because a pane can be
/// hidden and shown again (pane show/hide, split drags) without the child
/// ever knowing.
///
/// `PaneSession.init(locator:)` takes the executable locator as a parameter
/// (default: the real one), so getting to `.running` needs no process-wide
/// `UserDefaults` mutation and no `.serialized` suite attribute - each test
/// hands `makeRunningSession` a scripted locator instead.
@MainActor
@Suite("PaneSession attachment")
struct PaneSessionAttachmentTests {

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.attachment-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeRunningSession(port: FakeChildProcessPort, container: NSView) -> PaneSession {
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: port, spawnPermitted: true, locator: Self.succeedingLocator())
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        return session
    }

    /// Fails on any of several distinct edits: (1) `detach()` calling
    /// `signalGroup` or `port.start`/`close`/`restart` instead of only
    /// `terminalView.removeFromSuperview()`; (2) `detach()` writing to
    /// `state`; (3) `attach(to:)`'s `.running` case dropping its
    /// `applyWindowSize(context: "attach")` call, which would leave
    /// `fake.windowSizes` unchanged across the reattach. Each of the three
    /// is independently falsifiable from the assertions below.
    @Test func detachSignalsNothingAndPreservesTheBufferThenAttachReappliesWinsize() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let session = makeRunningSession(port: fake, container: container)

        // Setup / positive proof: really running, really attached, and
        // one winsize application already recorded from the spawn.
        #expect(session.state == .running)
        #expect(session.isTerminalViewAttachedForTesting)
        #expect(fake.windowSizes.count == 1)

        // Feed bytes the way the port's delegate callback would.
        session.childProcessPort(fake, didReceive: ArraySlice(Array("hello".utf8)))
        #expect(session.visibleFirstLineForTesting.contains("hello"))

        session.detach()

        // Positive: detachment actually happened.
        #expect(!session.isTerminalViewAttachedForTesting)
        // Rule 1, the negative half: no signal, no second start.
        #expect(fake.signals.isEmpty)
        #expect(fake.startedRequests.count == 1)
        // State and buffer content are untouched by detach.
        #expect(session.state == .running)
        #expect(session.visibleFirstLineForTesting.contains("hello"))

        session.attach(to: container)

        #expect(session.isTerminalViewAttachedForTesting)
        // Positive: a winsize was re-applied on reattach (the third
        // required trigger, per the P1 plan's winsize section) - still
        // no signal was ever sent, and still no second spawn.
        #expect(fake.windowSizes.count == 2)
        #expect(fake.signals.isEmpty)
        #expect(fake.startedRequests.count == 1)
    }

    /// A pane that has been explicitly closed refuses `attach()` (transition
    /// 21). Fails if `attach(to:)` dropped its `state != .closed` guard.
    @Test func attachIsRefusedOnceClosed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let session = makeRunningSession(port: fake, container: container)

        session.close()
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(session.state == .closed)

        session.detach()
        #expect(!session.isTerminalViewAttachedForTesting) // setup proof

        session.attach(to: container)

        #expect(!session.isTerminalViewAttachedForTesting)
        #expect(session.state == .closed)
    }
}
