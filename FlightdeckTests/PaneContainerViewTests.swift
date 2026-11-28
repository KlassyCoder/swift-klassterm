import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// T2: `PaneContainerView` is never instantiated by any other test in this
/// target. `PaneSessionLifecycleTests.spawn(_:)` and
/// `PaneSessionAttachmentTests.makeRunningSession` both attach
/// `terminalView` to a bare `NSView` and call `session.containerDidLayout(size:)`
/// directly, which proves `PaneSession`'s reaction to a layout event but
/// never proves the real AppKit chain the spawn-trigger invariant depends
/// on: `PaneContainerView.setFrameSize` -> `needsLayout = true` -> AppKit's
/// own `layout()` pass -> `session.terminalView.frame = bounds` ->
/// `session.containerDidLayout(size:)`. Moving the spawn trigger back into
/// `PaneTerminalAttachment.updateNSView` - the exact P0 bug this slice
/// exists to fix - would fail no test without this file. This suite
/// exercises the real chain end to end, through actual `PaneContainerView`
/// instances.
///
/// No `import SwiftTerm`: `PaneContainerView`'s public surface (`attach`,
/// `detachSession`) never names a SwiftTerm type, only `PaneSession` and
/// plain `AppKit` types.
@MainActor
@Suite("PaneContainerView spawn trigger")
struct PaneContainerViewTests {

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.container-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// Fails if `PaneContainerView.layout()` stopped calling
    /// `session.containerDidLayout(size:)` after assigning
    /// `session.terminalView.frame = bounds`, or if `setFrameSize` stopped
    /// marking `needsLayout = true` (which is what guarantees AppKit
    /// actually runs `layout()` for this geometry change at all, including
    /// the very first one).
    @Test func attachThenRealAppKitLayoutTriggersExactlyOneSpawn() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())

        let container = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        container.attach(session)

        // Setup / positive proof: attach alone (before any real layout
        // pass) does not spawn.
        #expect(session.state == .awaitingGeometry)
        #expect(fake.startedRequests.isEmpty)

        container.setFrameSize(NSSize(width: 400, height: 300))
        // Forces AppKit's real layout pass to run now, synchronously, via
        // the `needsLayout` flag `setFrameSize` set above - this is the
        // link `updateNSView`-based spawning would not exercise.
        container.layoutSubtreeIfNeeded()

        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
    }

    /// F3. `PaneSessionLifecycleTests.postSpawnWinsizeHasNonZeroRowsAndColsAndMatchesLastWindowSize`
    /// attaches to a bare, never-laid-out `NSView`, so `terminalView.bounds`
    /// is `.zero` and SwiftTerm reports its unlaid-out default (80 cols x 25
    /// rows, 0x0 device pixels) - `ws_col > 0`/`ws_row > 0` there pass on
    /// that default, not on real geometry, and the pixel fields are never
    /// asserted at all. This is the only test in the target that spawns
    /// behind a REAL AppKit layout pass at a known size, so it is the only
    /// place a winsize disagreeing with the view's cell grid - CLAUDE.md's
    /// own words for the most common cause of a broken-looking embedded
    /// terminal - can actually be caught. Fails if `currentWindowSize()`
    /// stopped reading `terminalView.bounds`/`backingScaleFactor` (the pixel
    /// fields would read 0), or if the container's real 400x300 layout
    /// stopped reaching `terminal.cols`/`.rows` before `currentWindowSize()`
    /// runs (`ws_col`/`ws_row` would read SwiftTerm's unlaid-out 80x25
    /// default instead of whatever this container's real grid produces).
    @Test func postSpawnWinsizeReflectsRealLaidOutGeometryNotSwiftTermsDefault() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())

        let container = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        container.attach(session)
        container.setFrameSize(NSSize(width: 400, height: 300))
        container.layoutSubtreeIfNeeded()

        #expect(fake.windowSizes.count == 1)
        let size = try #require(fake.windowSizes.first, "premise: exactly one winsize was recorded")
        #expect(size.ws_xpixel > 0)
        #expect(size.ws_ypixel > 0)
        #expect(size.ws_col != 80 || size.ws_row != 25)
    }

    /// F5. `attachThenRealAppKitLayoutTriggersExactlyOneSpawn` proves the
    /// FIRST layout pass end to end, but `attach(_:)` (via `PaneSession.attach(to:)`'s
    /// `.idle` case) already sets `needsLayout = true` before `setFrameSize`
    /// is ever called, so deleting `needsLayout = true` from
    /// `PaneContainerView.setFrameSize` still passes every test in this
    /// file - the RESIZE path (a second geometry change after the pane is
    /// already running) had no coverage at all. Fails if `setFrameSize`
    /// stopped marking `needsLayout = true`, which is what lets AppKit run a
    /// second real `layout()` pass for a size change after the pane is
    /// already attached and running.
    @Test func resizeAfterRunningAppliesASecondWinsizeThroughRealLayout() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())

        let container = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        container.attach(session)
        container.setFrameSize(NSSize(width: 400, height: 300))
        container.layoutSubtreeIfNeeded() // drains the flag; spawns once

        #expect(fake.windowSizes.count == 1)
        #expect(session.state == .running)

        container.setFrameSize(NSSize(width: 600, height: 450))
        container.layoutSubtreeIfNeeded()

        #expect(fake.windowSizes.count == 2)
    }

    // MARK: - Amendment 1, row MV4 / SP-M4 / defect M2

    /// A session that never spawns (`spawnPermitted: false`): these tests
    /// are about which container holds the terminal view, not the process.
    /// Its own locator, built with `#require` rather than this suite's
    /// force-unwrapping helper.
    private static func unspawnedSession() throws -> PaneSession {
        let suiteName = "com.klassconcepts.Flightdeck.tests.container-move-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName), "fixture: a throwaway UserDefaults suite")
        defaults.removePersistentDomain(forName: suiteName)
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        return PaneSession(identity: identity, port: FakeChildProcessPort(), spawnPermitted: false, locator: locator)
    }

    /// **Row MV4 / SP-M4 (defect M2).** A move re-attaches the session's
    /// terminal view in the destination window's container B before the
    /// source container A dismantles (U-7: SwiftUI's update order across
    /// two windows is not a contract). A's `detachSession()` must then
    /// leave the view in B, and still clear A's own reference. The permit:
    /// B, which does hold the view, detaches it.
    ///
    /// Production edit that makes this fail: remove the
    /// `session.terminalView.superview === self` guard from
    /// `PaneContainerView.detachSession()` (mutation M-M4): A's detach
    /// removes the view from B, and B goes blank.
    @Test func aContainerNeverDetachesAViewAnotherContainerHolds() throws {
        let session = try Self.unspawnedSession()
        let a = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let b = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        a.attach(session)
        try #require(session.terminalView.superview === a, "premise: A holds the view first")
        b.attach(session)
        try #require(session.terminalView.superview === b, "premise: attaching in B moved the view into B")

        a.detachSession()

        #expect(session.terminalView.superview === b, "A's detach removed the view from B")
        #expect(a.session == nil, "A kept its reference to a session it no longer shows")
        #expect(b.session === session, "B lost its session")

        b.detachSession()
        #expect(session.terminalView.superview == nil, "the permit: B, which holds the view, did not detach it")
        #expect(b.session == nil, "B kept its reference after detaching")
    }

    /// **Row MV4, the swap path.** `attach(_:)` detaches the container's
    /// previous session first, through the same `detachSession()`: when A
    /// swaps to another session after B took A's old one, A must not pull
    /// the old session's view out of B.
    ///
    /// Production edit that makes this fail: the same guard removed (the
    /// first session's view is removed from B when A swaps).
    @Test func swappingSessionsNeverDetachesAViewAnotherContainerHolds() throws {
        let moved = try Self.unspawnedSession()
        let next = try Self.unspawnedSession()
        let a = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let b = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        a.attach(moved)
        b.attach(moved)
        try #require(moved.terminalView.superview === b, "premise: the moved session's view is in B")

        a.attach(next)

        #expect(moved.terminalView.superview === b, "A's swap removed the moved session's view from B")
        #expect(next.terminalView.superview === a, "A does not show its new session")
        #expect(a.session === next, "A does not hold its new session")
    }

    // MARK: - Amendment 3, finding 5 (R3-5a, R3-5b): a container that lost its view does nothing to it

    /// Counts `onLayout` calls; a class so the escaping closure mutates
    /// shared state rather than a captured copy.
    private final class LayoutCounter {
        var count = 0
    }

    /// A session on a fake port that WILL spawn at its first real layout,
    /// with its own `#require`-based locator.
    private static func spawningSession() throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let suiteName = "com.klassconcepts.Flightdeck.tests.container-guard-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName), "fixture: a throwaway UserDefaults suite")
        defaults.removePersistentDomain(forName: suiteName)
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        let port = FakeChildProcessPort()
        port.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: port, spawnPermitted: true, locator: locator)
        return (session, port)
    }

    /// **Row R3-5a.** Under U-7's order (the destination B attaches and lays
    /// out first), a later layout pass in the source A must not touch the
    /// session whose view B now holds: its frame stays B's 800x600, no
    /// further winsize reaches the PTY, and A reports no layout size. The
    /// permit: B's own layout pass still reports through B's `onLayout`.
    ///
    /// Production edit that makes this fail: remove the
    /// `session.terminalView.superview === self` guard from
    /// `PaneContainerView.layout()` (mutation M-R3-5a: the frame becomes
    /// 400x300, a winsize is applied, and A's counter reads 1).
    @Test func aContainerNeverLaysOutAViewAnotherContainerHolds() throws {
        let (session, port) = try Self.spawningSession()
        let a = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let b = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        a.attach(session)
        b.attach(session)
        b.needsLayout = true
        b.layoutSubtreeIfNeeded()
        try #require(session.terminalView.superview === b, "premise: B holds the view")
        try #require(session.state == .running, "premise: B's layout spawned the session")
        try #require(session.terminalView.frame.size == NSSize(width: 800, height: 600), "premise: the view is laid out at B's size")
        let winsizesBefore = port.windowSizes.count
        try #require(winsizesBefore >= 1, "premise: B's layout applied a winsize")

        let aLayouts = LayoutCounter()
        a.onLayout = { _ in aLayouts.count += 1 }
        a.needsLayout = true
        a.layoutSubtreeIfNeeded()

        #expect(session.terminalView.frame.size == NSSize(width: 800, height: 600), "A's layout re-framed a view B holds")
        #expect(port.windowSizes.count == winsizesBefore, "A's layout resized the PTY of a view B holds")
        #expect(aLayouts.count == 0, "A reported a layout size for a view it does not hold")

        let bLayouts = LayoutCounter()
        b.onLayout = { _ in bLayouts.count += 1 }
        b.needsLayout = true
        b.layoutSubtreeIfNeeded()
        #expect(bLayouts.count == 1, "the permit: B, which holds the view, did not report its layout")
    }

    /// **Row R3-5b.** A container that no longer holds its session's view
    /// never makes that view first responder in its own window. A and B
    /// each sit in their own offscreen `NSWindow`. The permit: B, which
    /// holds the view, does make it first responder in B's window (from a
    /// state where it is not, so the permit cannot pass on leftover state).
    ///
    /// **Unverified premise, stated:** whether AppKit's
    /// `makeFirstResponder` accepts a view that sits in another window is
    /// not documented. If it refuses, this test is green on current code
    /// and only mutation M-R3-5b's run says anything; the report flags it.
    ///
    /// Production edit that makes this fail: remove the guard from
    /// `PaneContainerView.focusTerminal()` (mutation M-R3-5b).
    @Test func aContainerNeverFocusesAViewAnotherContainerHolds() throws {
        let session = try Self.unspawnedSession()
        let windowA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let windowB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        let a = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let b = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        windowA.contentView = a
        windowB.contentView = b
        try #require(a.window === windowA, "premise: A is in window A")
        try #require(b.window === windowB, "premise: B is in window B")

        a.attach(session)
        b.attach(session)
        try #require(session.terminalView.superview === b, "premise: B holds the view")
        try #require(session.terminalView.window === windowB, "premise: the view is in window B")
        windowA.makeFirstResponder(nil)
        try #require(windowA.firstResponder !== session.terminalView, "premise: window A's first responder is not the view")

        a.focusTerminal()
        #expect(windowA.firstResponder !== session.terminalView, "A focused a view that sits in another window")

        windowB.makeFirstResponder(nil)
        try #require(windowB.firstResponder !== session.terminalView, "premise: window B's first responder was cleared")
        b.focusTerminal()
        #expect(windowB.firstResponder === session.terminalView, "the permit: B did not focus the view it holds")
    }
}
