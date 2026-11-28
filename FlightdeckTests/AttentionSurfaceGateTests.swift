import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 rows F3' and W12, property S3.6's first falsifier: `AttentionCenter
/// .route`'s notification gate widens from `!isAppActive` to
/// `!isAppActive || !anyAttentionSurfaceExists()`. Driven at the
/// `AttentionCenter` level with a `FakeAttentionNotifier` and a hand-set
/// surface closure, exactly as `AttentionCenterTests` drives the
/// `isAppActive` half - a workspace-level version would post through the
/// REAL notifier. The WIRING of the closure to `WindowRegistry` is
/// `PaneWorkspaceWindowTests.theAttentionSurfaceFollowsTheOpenWindowSetNotHosting`.
///
/// Both tests carry both directions in one body so neither can pass on a
/// setup that silently did nothing.
@MainActor
@Suite("Attention surface gate (P5.3)")
struct AttentionSurfaceGateTests {
    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.surface-gate-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// `AttentionCenterTests.makeRunningSession`, verbatim in substance.
    private func makeRunningSession() -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        #expect(session.state == .running) // setup
        return session
    }

    private func makeCenter(resolving sessions: [PaneSession], notifier: FakeAttentionNotifier) -> AttentionCenter {
        let center = AttentionCenter(listener: HookListener(), notifier: notifier)
        center.resolvePane = { id in sessions.first(where: { $0.id == id }) }
        return center
    }

    private func register(_ center: AttentionCenter, _ session: PaneSession) throws -> SpawnToken {
        let token = SpawnToken.mint()
        try #require(center.register(token: token, paneID: session.id))
        return token
    }

    /// **T-F3a, row F3'.** The app is ACTIVE and no window is open: a raise
    /// posts a system notification - the persistent-surface-is-gone case
    /// the widened gate exists for. The paired direction in the same body:
    /// the surface returns, a second pane raises, nothing is posted.
    /// Production edit that makes it fail: delete the `||
    /// !anyAttentionSurfaceExists()` arm of the gate (`posts.count` reads
    /// `0` after the first raise).
    @Test func aRaiseWhileActiveWithNoWindowOpenPostsANotification() throws {
        let a = makeRunningSession()
        let b = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: [a, b], notifier: notifier)
        let tokenA = try register(center, a)
        let tokenB = try register(center, b)
        center.isAppActive = true
        center.anyAttentionSurfaceExists = { false }

        center.route(token: tokenA, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(a.attention == .needsYou)
        #expect(notifier.posts.count == 1, "a raise with no window open and the app active posted nothing")
        #expect(notifier.posts.first?.paneID == a.id)

        center.anyAttentionSurfaceExists = { true }
        center.route(token: tokenB, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p2"))
        #expect(b.attention == .needsYou)
        #expect(notifier.posts.count == 1, "a raise with a window open and the app active posted")
    }

    /// **T-F3b, row W12.** The app is ACTIVE and one window is open (it
    /// hosts nothing; the predicate is "open", not "hosting"): a raise
    /// posts nothing. The positive control in the same body: the surface
    /// goes, a second pane raises, a notification is posted - so a gate
    /// that never posts cannot pass. Production edit that makes it fail:
    /// make the predicate "hosts a workstream" (an open, empty window reads
    /// `false` and the first raise posts); or post unconditionally.
    @Test func aRaiseWhileActiveWithAnOpenWindowPostsNothing() throws {
        let a = makeRunningSession()
        let b = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: [a, b], notifier: notifier)
        let tokenA = try register(center, a)
        let tokenB = try register(center, b)
        center.isAppActive = true
        center.anyAttentionSurfaceExists = { true }

        center.route(token: tokenA, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))

        #expect(a.attention == .needsYou)
        #expect(notifier.posts.isEmpty, "a raise with a window open and the app active posted a notification")

        // Positive control.
        center.anyAttentionSurfaceExists = { false }
        center.route(token: tokenB, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p2"))
        #expect(b.attention == .needsYou)
        #expect(notifier.posts.count == 1, "the positive control posted nothing: the fixture cannot tell the gate from a notifier that never posts")
        #expect(notifier.posts.first?.paneID == b.id)
    }

    /// The default is `{ true }` (plan section 7's deliberate choice): a
    /// bare `AttentionCenter` that never wires the closure behaves like an
    /// app WITH a window, so `AttentionCenterTests`' existing "no
    /// notification while active" cases keep their meaning. Production
    /// edit that makes it fail: default to `{ false }`.
    @Test func theSurfaceClosureDefaultsToTrueSoAnUnwiredCenterBehavesLikeAnAppWithAWindow() throws {
        let a = makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let center = makeCenter(resolving: [a], notifier: notifier)
        let token = try register(center, a)
        center.isAppActive = true

        #expect(center.anyAttentionSurfaceExists() == true)
        center.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(notifier.posts.isEmpty)
    }
}
