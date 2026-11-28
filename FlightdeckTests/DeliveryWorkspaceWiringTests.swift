import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice B: `/deliver` through the production
/// wiring. `PaneWorkspace` wires `attention.onDeliveryRequest` to
/// `MessageCenter.deliveryResponse` for the token's live pane (built by the
/// new `PeerDirectory.peerDeliveryTarget(for:)`), and
/// `attention.onDeliverySendFailed` to `noteResponseSendFailed`;
/// `AttentionCenter` forwards the listener's send-failure callback.
///
/// End-to-end rows use the workspace's own loopback listener and real
/// `curl` (`MessagingRouteTests.curl`): D1 and D10 end to end, D3 with the
/// pane's own instructions, T21's `/deliver` half (a registered token whose
/// pane no longer resolves answers `204`). D14's wiring moved to
/// `Amendment2DeliveryTests` (through the real listener's failing write). A window hosts
/// the workstream before any pane opens (the fixture's spawn premise).
///
/// **Every fixture holds `attention.now` on a controlled clock** (the shared
/// seam of commit 88ef6a1: the listener's `acceptedAt` and the workspace's
/// build-time `at:` both read it). A fixed clock makes the SP-6 1.0 s budget
/// immaterial to the content rows, which otherwise raced it under parallel
/// main-actor load; `theDeliverBudgetIsMeasuredOnTheSharedClock` drives the
/// same clock past the budget to prove the seam is live end to end.
@MainActor
@Suite("Delivery workspace wiring (Slice B)")
struct DeliveryWorkspaceWiringTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias R = MCPToolRouterTests
    private let t0 = PeerMessagingFixtures.t0

    struct HookOutput: Decodable {
        struct Specific: Decodable { let hookEventName: String; let additionalContext: String }
        let hookSpecificOutput: Specific
    }

    /// A clock the test drives: each read returns `current`, then advances
    /// it by `stepPerRead` (0 by default, so the clock is fixed).
    @MainActor
    final class ControlledClock {
        var current: Date
        var stepPerRead: TimeInterval = 0
        private(set) var reads = 0

        init(_ start: Date) {
            current = start
        }

        func read() -> Date {
            reads += 1
            let value = current
            current = current.addingTimeInterval(stepPerRead)
            return value
        }
    }

    struct Fixture {
        let workspace: PaneWorkspace
        let port: UInt16
        let workstream: WorkstreamID
        let alice: PaneSession
        let bert: PaneSession
        let router: MCPToolRouter
        let clock: ControlledClock
    }

    /// A workspace with its listener running, one hosted workstream
    /// "Alpha", and Alice and Bert (Claude) spawned against the listener.
    private func makeFixture() async throws -> Fixture {
        let workspace = try R.makeWorkspace(seed: FakeWorkstreamStore(), messages: InMemoryPeerMessageStore())
        workspace.loadPersistedState()
        let clock = ControlledClock(Date())
        workspace.attention.now = { clock.read() }
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "premise: the workspace's listener reached .ready")
        guard case .ready(let port) = workspace.attention.listenerState else { throw CancellationError() }
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        return Fixture(workspace: workspace, port: port, workstream: workstream, alice: alice, bert: bert, router: MCPToolRouter(directory: workspace, messages: workspace.messages), clock: clock)
    }

    private func send(_ fixture: Fixture, body: String) throws -> PeerMessageID {
        let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(fixture.bert.id.rawValue.uuidString)\",\"body\":\"\(body)\"}}}"
        let response = fixture.router.handle(callerPane: fixture.alice.id, callerToken: SpawnToken.mint(), body: Data(request.utf8), at: Date())
        let responseBody = try #require(response.body, "send_message answered")
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: responseBody)
        let text = try #require(envelope.result?.content?.first?.text, "a tool result")
        let output = try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8))
        let uuid = try #require(output.messageId.flatMap(UUID.init(uuidString:)), "queued: \(text)")
        return PeerMessageID(rawValue: uuid)
    }

    /// Bert's own hook event JSON: his folder as `cwd`, his session id.
    private func bertEvent(_ fixture: Fixture, _ name: String) throws -> String {
        let session = try #require(fixture.bert.claudeSessionID, "premise: Bert's Claude session id was minted at spawn")
        return "{\"hook_event_name\":\"\(name)\",\"session_id\":\"\(session.uuidString)\",\"cwd\":\"\(fixture.bert.identity.folderPath)\"}"
    }

    private func bertHeaders(_ fixture: Fixture) -> String {
        HookConfigWriter.attemptDirectory(paneID: fixture.bert.id, attempt: 1).appendingPathComponent("headers").path
    }

    // MARK: - D1, D10 end to end

    /// **Rows D1 and D10 end to end.** Alice's message to Bert; Bert's
    /// `PostToolUse` to the workspace's `/deliver` answers 200 JSON whose
    /// context carries the body (the message is `offered` via `hook`), and
    /// his `Stop` answers 204 and confirms it `delivered`.
    ///
    /// Production edit that makes this fail: leave `onDeliveryRequest`
    /// unwired (every request 204); resolve the pane from anything but the
    /// token.
    @Test func aDeliverRequestThroughTheWorkspaceOffersAndItsStopConfirms() async throws {
        let fixture = try await makeFixture()
        defer { fixture.workspace.attention.stop() }
        let id = try send(fixture, body: "end-to-end")
        let offer = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: bertHeaders(fixture), body: try bertEvent(fixture, "PostToolUse"))
        #expect(offer.code == "200", "\(offer.diagnostic)")
        #expect(offer.contentType.hasPrefix("application/json"))
        let decoded = try JSONDecoder().decode(HookOutput.self, from: offer.body)
        #expect(decoded.hookSpecificOutput.hookEventName == "PostToolUse")
        #expect(decoded.hookSpecificOutput.additionalContext.contains("end-to-end"))
        #expect(fixture.workspace.messages.record(id)?.offeredVia == .hook)

        let stop = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: bertHeaders(fixture), body: try bertEvent(fixture, "Stop"))
        #expect(stop.code == "204", "\(stop.diagnostic)")
        #expect(stop.body.isEmpty)
        #expect(fixture.workspace.messages.record(id)?.state == .delivered)
    }

    /// **SP-6 through the real listener, on the shared clock.** With the
    /// clock stepping 1.5 s per read, the listener's accept stamp and the
    /// workspace's build read are at least 1.5 s apart (more than the 1.0 s
    /// budget): Bert's `PostToolUse` answers 204, empty, and the message
    /// stays `queued`. Paired, same body: with the clock fixed, the same
    /// request answers 200 and offers it. Premise: the clock was read by
    /// the late request at least twice (accept and build).
    ///
    /// Production edit that makes this fail: the workspace building with
    /// `Date()` instead of `attention.now()`, or the listener stamping
    /// `acceptedAt` with `Date()` (either end off the shared clock makes
    /// the late request look on time); dropping the budget check.
    @Test func theDeliverBudgetIsMeasuredOnTheSharedClock() async throws {
        let fixture = try await makeFixture()
        defer { fixture.workspace.attention.stop() }
        let id = try send(fixture, body: "late-by-the-clock")
        let readsBefore = fixture.clock.reads
        fixture.clock.stepPerRead = 1.5
        let late = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: bertHeaders(fixture), body: try bertEvent(fixture, "PostToolUse"))
        #expect(fixture.clock.reads - readsBefore >= 2, "premise: both the accept stamp and the build read came from the shared clock")
        #expect(late.code == "204", "\(late.diagnostic)")
        #expect(late.body.isEmpty)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)

        fixture.clock.stepPerRead = 0
        let onTime = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: bertHeaders(fixture), body: try bertEvent(fixture, "PostToolUse"))
        #expect(onTime.code == "200", "paired positive: \(onTime.diagnostic)")
        #expect(fixture.workspace.messages.record(id)?.state == .offered)
    }

    /// **Row D3 through the workspace.** Bert's `SessionStart` answers his
    /// own instructions: his pane id and his workstream's name, and not the
    /// waiting body.
    ///
    /// Production edit that makes this fail: build the target with the
    /// wrong pane's names; offer bodies at `SessionStart`.
    @Test func aSessionStartThroughTheWorkspaceCarriesThePanesOwnInstructions() async throws {
        let fixture = try await makeFixture()
        defer { fixture.workspace.attention.stop() }
        _ = try send(fixture, body: "not-at-session-start")
        let result = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: bertHeaders(fixture), body: try bertEvent(fixture, "SessionStart"))
        #expect(result.code == "200", "\(result.diagnostic)")
        let text = try JSONDecoder().decode(HookOutput.self, from: result.body).hookSpecificOutput.additionalContext
        #expect(text.lowercased().contains(F.lower(fixture.bert.id)))
        #expect(text.contains("Alpha"))
        #expect(!text.contains("not-at-session-start"))
    }

    // MARK: - T21

    /// **Row T21, the `/deliver` half, and race X10 through the workspace.**
    /// While Bert is live his `PostToolUse` is offered m1 (the paired
    /// positive, same body). Then m2 is queued and Bert is closed: his token
    /// is still registered (the fake child never exits) but his pane no
    /// longer resolves, so the same `PostToolUse` answers 204 with nothing,
    /// and both messages stay `recipientDeleted`. A never-minted token is
    /// 401.
    ///
    /// Production edit that makes this fail: answer for a registered token
    /// without resolving a live pane; confirm or offer by token alone.
    @Test func aDeliverForAClosingPaneOffersNothing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.workspace.attention.stop() }
        let event = try bertEvent(fixture, "PostToolUse")
        let headers = bertHeaders(fixture)
        let first = try send(fixture, body: "offered-while-live")
        let live = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: headers, body: event)
        #expect(live.code == "200", "paired positive: Bert is offered while live: \(live.diagnostic)")
        let second = try send(fixture, body: "closed-before-delivery")
        fixture.workspace.closePane(id: fixture.bert.id)
        #expect(fixture.workspace.messages.record(second)?.state == .recipientDeleted, "premise")
        let closing = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: headers, body: event)
        #expect(closing.code == "204", "\(closing.diagnostic)")
        #expect(closing.body.isEmpty)
        #expect(fixture.workspace.messages.record(first)?.state == .recipientDeleted)
        #expect(fixture.workspace.messages.record(second)?.state == .recipientDeleted)

        let strangerHeaders = TestScratch.root.appendingPathComponent("fd-deliver-stranger-\(UUID().uuidString)")
        try Data("X-Flightdeck-Token: \(SpawnToken.mint().hex)\r\n".utf8).write(to: strangerHeaders)
        defer { try? FileManager.default.removeItem(at: strangerHeaders) }
        let stranger = await MessagingRouteTests.curl(port: fixture.port, path: "/deliver", headersPath: strangerHeaders.path, body: event)
        #expect(stranger.code == "401", "\(stranger.diagnostic)")
    }

    // MARK: - PeerDirectory.peerDeliveryTarget

    /// **The directory addition.** For a live terminal pane it reports the
    /// pane's folder, its known session id, its CLI, and its names; for an
    /// unknown id, `nil`.
    ///
    /// Production edit that makes this fail: a `folder` of `""` or a `nil`
    /// session id (the Slice A router's placeholders), which would make
    /// every delivery fail the main-session gate or skip D19.
    @Test func peerDeliveryTargetDescribesTheLivePane() async throws {
        let fixture = try await makeFixture()
        defer { fixture.workspace.attention.stop() }
        let target = try #require(fixture.workspace.peerDeliveryTarget(for: fixture.bert.id), "Bert has a live terminal session")
        #expect(target.paneID == fixture.bert.id)
        #expect(target.folder == fixture.bert.identity.folderPath)
        #expect(target.knownSessionID == fixture.bert.claudeSessionID)
        #expect(target.knownSessionID != nil, "premise: Claude minted an id")
        #expect(target.cli == .claude)
        #expect(target.displayName == "Bert")
        #expect(target.workstreamID == fixture.workstream)
        #expect(target.workstreamName == "Alpha")
        #expect(fixture.workspace.peerDeliveryTarget(for: PaneID()) == nil)
    }
}
