import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 rows F4, F5, W13, W14 and property S3.6's second falsifier: the
/// Dock badge is one injected writer driven by a re-registering
/// `withObservationTracking` over `panesNeedingAttention.count`, written
/// `"N"` on any change and `nil` (never `"0"`) at zero, and NEVER the real
/// `NSApp.dockTile` under the test host.
///
/// Every raise goes through `AttentionCenter.route` with a registered
/// token, the production path, and always with a window open: with a
/// surface present the real notifier `PaneWorkspace.attention` carries
/// posts nothing (no authorization prompt under the test host). The
/// tracker's change handler is a main-actor continuation, not synchronous,
/// so every read polls with a bounded `Task.yield()` loop, the shape
/// `PaneWorkspaceTests.becomingActiveDischargesTheCurrentlySelectedPanesNeedsYou`
/// uses. The workspace is `bootstrap()`ed after construction so an
/// implementation that installs the tracker in either `init` or
/// `bootstrap()` is covered.
///
/// `nil` writes are tolerated but never required: an implementation that
/// clears the badge at install time (count 0 -> `nil`) is correct, so the
/// counting assertions read `compactMap { $0 }`.
@MainActor
@Suite("Dock badge (P5.3)")
struct DockBadgeTests {

    @MainActor
    private final class BadgeRecorder {
        var writes: [String?] = []
    }

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.dock-badge-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-dock-badge-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func makeDerivedDataRootOverride() -> URL {
        TestScratch.root
            .appendingPathComponent("flightdeck-dock-badge-tests-derived-\(UUID().uuidString)", isDirectory: true)
    }

    /// `recorder == nil` means NO writer is injected - the production
    /// default, which under the test host must install nothing (row W13).
    private func makeWorkspace(recorder: BadgeRecorder?) throws -> (workspace: PaneWorkspace, workstream: WorkstreamID, window: WindowID) {
        var writer: (@MainActor (String?) -> Void)?
        if let recorder {
            writer = { label in recorder.writes.append(label) }
        }
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            dockBadgeWriter: writer
        )
        workspace.bootstrap()
        let workstream = try #require(workspace.createWorkstream(name: "M")).id
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
        return (workspace, workstream, window)
    }

    private func openRunningPane(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID) throws -> (PaneSession, SpawnToken) {
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: name, workstreamID: workstream, select: false)
        try #require(session.state == .running, "fixture premise: \(name) did not reach .running")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: session.id), "fixture premise: the token did not register")
        return (session, token)
    }

    private func routeRaise(_ workspace: PaneWorkspace, _ session: PaneSession, token: SpawnToken, promptID: String) throws {
        try #require(!workspace.windows.openWindowIDs.isEmpty, "fixture rule: never route a raise with zero windows open, the real notifier would post")
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: promptID))
        try #require(session.attention == .needsYou, "fixture premise: the routed raise did not take")
    }

    /// Bounded, yield-based: returns once `recorder.writes` holds at least
    /// `count` non-nil entries, or after 200 turns.
    private func awaitWrites(_ recorder: BadgeRecorder, atLeast count: Int) async {
        for _ in 0..<200 {
            if recorder.writes.compactMap({ $0 }).count >= count { return }
            await Task.yield()
        }
    }

    private func awaitLastWriteIsNil(_ recorder: BadgeRecorder) async {
        for _ in 0..<200 {
            if let last = recorder.writes.last, last == nil { return }
            await Task.yield()
        }
    }

    // MARK: - Row F4: one raise, "1"

    /// **Row F4, property S3.6's second falsifier.** A raise routed through
    /// the registered token drives the injected writer to `"1"`. Production
    /// edit that makes it fail: delete the Dock badge write (`compactMap`
    /// reads `[]`); write the count only at zero windows.
    @Test func aRaiseThroughTheRouterWritesTheCountToTheInjectedWriter() async throws {
        let recorder = BadgeRecorder()
        let (workspace, workstream, _) = try makeWorkspace(recorder: recorder)
        let (session, token) = try openRunningPane(workspace, "A", in: workstream)
        try #require(recorder.writes.compactMap({ $0 }).isEmpty, "premise: nothing counted before the raise")

        try routeRaise(workspace, session, token: token, promptID: "p1")
        await awaitWrites(recorder, atLeast: 1)

        #expect(recorder.writes.compactMap { $0 } == ["1"])
        #expect(recorder.writes.last == "1")
    }

    // MARK: - Row W14: the tracker re-registers

    /// **Row W14, the race fixture (plan section 8).** Two consecutive
    /// raises on two panes, a yield between them: the writer sees `"1"`
    /// then `"2"`. ONE raise is not enough - a tracker that fires once and
    /// never re-registers passes a single-raise test; the second raise is
    /// the whole fixture. Production edit that makes it fail: register
    /// `withObservationTracking` once without re-registering as the FIRST
    /// action of its change handler (`compactMap` reads `["1"]`).
    @Test func twoConsecutiveRaisesWriteOneThenTwoBecauseTheTrackerReRegisters() async throws {
        let recorder = BadgeRecorder()
        let (workspace, workstream, _) = try makeWorkspace(recorder: recorder)
        let (a, tokenA) = try openRunningPane(workspace, "A", in: workstream)
        let (b, tokenB) = try openRunningPane(workspace, "B", in: workstream)

        try routeRaise(workspace, a, token: tokenA, promptID: "p1")
        await awaitWrites(recorder, atLeast: 1)
        try #require(recorder.writes.compactMap({ $0 }) == ["1"], "premise: the first raise was counted")

        try routeRaise(workspace, b, token: tokenB, promptID: "p2")
        await awaitWrites(recorder, atLeast: 2)

        #expect(recorder.writes.compactMap { $0 } == ["1", "2"], "the tracker did not fire for the second raise")
        #expect(workspace.panesNeedingAttention.count == 2)
    }

    // MARK: - Row F5: back to zero is nil, never "0"

    /// **Row F5, the clearer.** Raise, then discharge (select in the key
    /// window): the recorded sequence ends `nil`, and `"0"` was never
    /// written. CLAUDE.md's commonest failure shape is a status that can
    /// be set and never unset. Production edit that makes it fail: write
    /// `String(count)` unconditionally (`"0"` appears, the last write is
    /// not `nil`); never write on a decrease.
    @Test func dischargingTheLastRaiseWritesNilNeverZero() async throws {
        let recorder = BadgeRecorder()
        let (workspace, workstream, _) = try makeWorkspace(recorder: recorder)
        let (session, token) = try openRunningPane(workspace, "A", in: workstream)
        try routeRaise(workspace, session, token: token, promptID: "p1")
        await awaitWrites(recorder, atLeast: 1)
        try #require(recorder.writes.compactMap({ $0 }) == ["1"], "premise: the raise was counted")

        workspace.selectPane(id: session.id)
        try #require(session.attention != .needsYou, "premise: the selection in the key window discharged")
        await awaitLastWriteIsNil(recorder)

        let last = try #require(recorder.writes.last, "no write at all followed the discharge")
        #expect(last == nil, "the badge was not cleared after the last raise was answered: \(String(describing: last))")
        #expect(!recorder.writes.contains("0"), "the badge was written \"0\" instead of cleared")
    }

    // MARK: - Row W13: never the real Dock under the test host

    /// **Row W13.** With NO writer injected (the production default) the
    /// real `NSApp.dockTile.badgeLabel` is never written under the test
    /// host: a raise on such a workspace leaves it `nil`, and the positive
    /// control (a sibling workspace WITH a writer, same sequence) records
    /// `"1"` while the real tile still reads `nil` - the injected writer
    /// never touches the real tile either. Production edit that makes it
    /// fail: drop the `AppRuntimeConfig.isRunningUnderTestHost` gate on the
    /// real-writer path (`badgeLabel` reads `"1"` after the first raise,
    /// and a badge is left on the developer's Dock).
    @Test func noBadgeIsEverWrittenToTheRealDockTileUnderTheTestHost() async throws {
        try #require(AppRuntimeConfig.isRunningUnderTestHost, "premise: this suite runs under the test host")
        try #require(NSApp.dockTile.badgeLabel == nil, "premise: the real tile is clear before the test")

        let (unwired, workstream, _) = try makeWorkspace(recorder: nil)
        let (session, token) = try openRunningPane(unwired, "A", in: workstream)
        try routeRaise(unwired, session, token: token, promptID: "p1")
        for _ in 0..<50 { await Task.yield() }

        #expect(NSApp.dockTile.badgeLabel == nil, "a workspace with no injected writer wrote the real Dock tile under the test host")

        // Positive control: the same sequence with a writer is observable.
        let recorder = BadgeRecorder()
        let (wired, wiredWorkstream, _) = try makeWorkspace(recorder: recorder)
        let (wiredSession, wiredToken) = try openRunningPane(wired, "B", in: wiredWorkstream)
        try routeRaise(wired, wiredSession, token: wiredToken, promptID: "p2")
        await awaitWrites(recorder, atLeast: 1)

        #expect(recorder.writes.compactMap { $0 } == ["1"], "the positive control saw no write: the fixture cannot tell a guard from a missing tracker")
        #expect(NSApp.dockTile.badgeLabel == nil, "the injected writer reached the real Dock tile")
    }
}
