import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: `AttentionCenter.authorizedLivePane`,
/// the only source of an MCP caller's identity (SP-1). Same order as
/// `route`: token lookup, then the shared per-token rate bucket (burst 200,
/// refill 50/s, `AttentionCenter`'s existing constants), then
/// `resolvePane`.
@MainActor
@Suite("AttentionCenter.authorizedLivePane (Slice A)")
struct AuthorizedLivePaneTests {
    private let t0 = PeerMessagingFixtures.t0

    private func makePane() -> PaneSession {
        PaneSession(identity: PaneIdentity(folderPath: TestScratch.root.path), port: FakeChildProcessPort(), spawnPermitted: false, cli: .claude)
    }

    /// A registered token whose pane resolves yields exactly that pane; an
    /// unknown token yields nothing; a retired one yields nothing.
    ///
    /// Production edit that makes this fail: resolve by any registered
    /// pane; skip the registry lookup.
    @Test func aRegisteredTokenResolvesItsOwnPaneAndNothingElseDoes() {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        let pane = makePane()
        let other = makePane()
        center.resolvePane = { id in [pane, other].first { $0.id == id } }
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: pane.id))
        #expect(center.authorizedLivePane(token: token, at: t0) === pane)
        #expect(center.authorizedLivePane(token: SpawnToken.mint(), at: t0) == nil)
        center.retire(token: token)
        #expect(center.authorizedLivePane(token: token, at: t0) == nil)
    }

    /// Row T21's `/mcp` analogue: a registered token whose pane no longer
    /// resolves (the `closingPanes` window) yields nothing.
    ///
    /// Production edit that makes this fail: return a pane looked up some
    /// other way than `resolvePane`.
    @Test func aRegisteredTokenWithNoLivePaneResolvesToNothing() {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        let pane = makePane()
        var live = true
        center.resolvePane = { id in live && id == pane.id ? pane : nil }
        let token = SpawnToken.mint()
        center.register(token: token, paneID: pane.id)
        #expect(center.authorizedLivePane(token: token, at: t0) === pane, "premise: resolvable while live")
        live = false
        #expect(center.authorizedLivePane(token: token, at: t0) == nil)
    }

    /// The bucket is `route`'s own, shared: 200 status-line posts at t0
    /// drain it, so the next lookup at t0 is refused; one second later
    /// (50 tokens back) it resolves again.
    ///
    /// Production edit that makes this fail: give the MCP route its own
    /// bucket, or none.
    @Test func itSharesTheTokensRateBucket() {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        let pane = makePane()
        center.resolvePane = { id in id == pane.id ? pane : nil }
        let token = SpawnToken.mint()
        center.register(token: token, paneID: pane.id)
        #expect(center.authorizedLivePane(token: token, at: t0) === pane, "premise: resolvable with a full bucket")
        for _ in 1...199 {
            center.routeStatusLine(token: token, body: Data("{}".utf8), at: t0)
        }
        #expect(center.authorizedLivePane(token: token, at: t0) == nil, "1 + 199 = 200 draws at t0 drain the burst")
        #expect(center.authorizedLivePane(token: token, at: t0.addingTimeInterval(1)) === pane)
    }
}
