import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: `PaneWorkspace`'s production wiring
/// of messaging (plan section 8). `messages.load()` in
/// `loadPersistedState` (S1), `noteRecipientRemoved` in `closePane` (M8),
/// `noteTokenRetired` from `wire(_:)`'s `onTokenRetired` (D9), the `/mcp`
/// route through the listener to the router with the caller taken from
/// the token (SP-1 end to end), `stale` after a listener port change
/// (T13), a moved pane keeping its queue (M11), and the real database
/// branch choosing the GRDB store (S1 across a relaunch).
///
/// Children are `FakeChildProcessPort`s; the listener, where a row needs
/// one, is the workspace's own real loopback listener, stopped at the end.
@MainActor
@Suite("Messaging workspace wiring (Slice A)")
struct MessagingWorkspaceWiringTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias R = MCPToolRouterTests
    private let t0 = PeerMessagingFixtures.t0

    /// `nil` defaults, constructed in the body: a default-argument
    /// expression is evaluated nonisolated, and both stores' initializers
    /// are main-actor isolated.
    private func makeWorkspace(messages: InMemoryPeerMessageStore? = nil, seed: FakeWorkstreamStore? = nil) throws -> PaneWorkspace {
        try R.makeWorkspace(seed: seed ?? FakeWorkstreamStore(), messages: messages ?? InMemoryPeerMessageStore())
    }

    private func startListener(_ workspace: PaneWorkspace) async throws -> UInt16 {
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "premise: the workspace's listener reached .ready")
        guard case .ready(let port) = workspace.attention.listenerState else { throw CancellationError() }
        return port
    }

    private func toolText(_ response: MCPHTTPResponse) throws -> String {
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(response.body, "the tool answered a body"))
        return try #require(envelope.result?.content?.first?.text, "a tool result carries one text item")
    }

    private func call(_ router: MCPToolRouter, caller: PaneID, token: SpawnToken = SpawnToken.mint(), tool: String, arguments: String = "{}", at now: Date? = nil) throws -> String {
        let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"\(tool)\",\"arguments\":\(arguments)}}"
        return try toolText(router.handle(callerPane: caller, callerToken: token, body: Data(body.utf8), at: now ?? t0))
    }

    private func send(_ router: MCPToolRouter, from caller: PaneID, to recipient: PaneID, body: String, at now: Date? = nil) throws -> PeerMessageID {
        let text = try call(router, caller: caller, tool: "send_message", arguments: "{\"toPaneId\":\"\(recipient.rawValue.uuidString)\",\"body\":\"\(body)\"}", at: now)
        let output = try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8))
        let id = try #require(output.messageId.flatMap(UUID.init(uuidString:)), "the send was stored: \(text)")
        return PeerMessageID(rawValue: id)
    }

    // MARK: - S1 through loadPersistedState

    /// **Row S1 wiring.** An `offered` row in the workspace's store is
    /// `unconfirmed` once the workspace loads its persisted state.
    ///
    /// Production edit that makes this fail: forget `messages.load()` in
    /// `loadPersistedState`.
    @Test func loadingTheWorkspaceRecoversOfferedAsUnconfirmed() throws {
        let store = InMemoryPeerMessageStore()
        let offered = try store.insert(F.record(from: PaneID(), to: PaneID(), state: .offered, offeredAt: t0, offeredVia: .tool))
        let workspace = try makeWorkspace(messages: store)
        workspace.loadPersistedState()
        #expect(workspace.messages.record(offered.id)?.state == .unconfirmed)
    }

    // MARK: - M8, M11

    /// **Row M8 wiring.** Closing Bert marks the message queued for him
    /// `recipientDeleted`; Cleo's stays `queued`.
    ///
    /// Production edit that makes this fail: forget
    /// `noteRecipientRemoved` in `closePane`, or call it for the wrong id.
    @Test func closingARecipientMarksItsMessagesRecipientDeleted() throws {
        let workspace = try makeWorkspace()
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        let cleo = try W.openRunningPane(workspace, "Cleo", in: workstream)
        let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
        let toBert = try send(router, from: alice.id, to: bert.id, body: "for bert")
        let toCleo = try send(router, from: alice.id, to: cleo.id, body: "for cleo")
        workspace.closePane(id: bert.id)
        #expect(workspace.messages.record(toBert)?.state == .recipientDeleted)
        #expect(workspace.messages.record(toCleo)?.state == .queued)
    }

    /// **Row M11.** Moving Bert to another workstream changes nothing about
    /// his queue (it is keyed by `PaneID`): he still pulls it, and he is
    /// listed under the new workstream.
    ///
    /// Production edit that makes this fail: key queues by workstream.
    @Test func movingAPaneKeepsItsQueue() throws {
        let workspace = try makeWorkspace()
        workspace.loadPersistedState()
        let alpha = try W.createWorkstream(workspace, "Alpha")
        let beta = try W.createWorkstream(workspace, "Beta")
        W.openWindow(workspace, hosting: [alpha, beta])
        let alice = try W.openRunningPane(workspace, "Alice", in: alpha)
        let bert = try W.openRunningPane(workspace, "Bert", in: alpha)
        let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
        let id = try send(router, from: alice.id, to: bert.id, body: "moved-but-kept")
        workspace.movePane(id: bert.id, toWorkstream: beta)
        let listed = try JSONDecoder().decode(R.ListSessionsOutput.self, from: Data(try call(router, caller: alice.id, tool: "list_sessions", arguments: "{\"workstreamId\":\"\(beta.rawValue.uuidString)\"}").utf8))
        #expect(listed.sessions.map { $0.paneId.lowercased() } == [F.lower(bert.id)])
        let pulled = try JSONDecoder().decode(R.ReceiveOutput.self, from: Data(try call(router, caller: bert.id, tool: "receive_messages").utf8))
        #expect(pulled.messages.joined().contains("moved-but-kept"))
        #expect(workspace.messages.record(id)?.state == .offered)
    }

    // MARK: - D9 through wire(_:)

    /// **Row D9 wiring.** Bert spawns with a live listener (so he holds a
    /// registered token), pulls Alice's message under that token, and his
    /// child exits: the message is `unconfirmed`. Premises: Bert's
    /// messaging read `.available` at spawn and the pull offered it.
    ///
    /// Production edit that makes this fail: forget `noteTokenRetired` in
    /// `onTokenRetired`.
    @Test func aChildExitRetiresTheTokenAndMakesItsOffersUnconfirmed() async throws {
        let workspace = try makeWorkspace()
        workspace.loadPersistedState()
        _ = try await startListener(workspace)
        defer { workspace.attention.stop() }
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        #expect(bert.messagingState == .available)
        let bertToken = try F.tokenFromHeadersFile(paneID: bert.id, attempt: 1)
        let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
        let id = try send(router, from: alice.id, to: bert.id, body: "exit-before-confirm")
        _ = try call(router, caller: bert.id, token: bertToken, tool: "receive_messages")
        #expect(workspace.messages.record(id)?.state == .offered, "premise: offered under Bert's token")
        let port = try W.port(for: bert)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        #expect(workspace.messages.record(id)?.state == .unconfirmed)
    }

    // MARK: - SP-1 end to end

    /// **SP-1 end to end.** A real `curl` POST to the workspace's own
    /// listener at `/mcp`, authenticated by Alice's headers file, calls
    /// `list_workstreams`, and `you` is Alice. The same request with a
    /// never-minted token is 403.
    ///
    /// Production edit that makes this fail: leave `onMCPRequest` unwired;
    /// take the caller from anything but `authorizedLivePane`.
    @Test func anMCPCallThroughTheWorkspaceIsAttributedToTheTokensPane() async throws {
        let workspace = try makeWorkspace()
        workspace.loadPersistedState()
        let port = try await startListener(workspace)
        defer { workspace.attention.stop() }
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        _ = try W.openRunningPane(workspace, "Bert", in: workstream)
        let headers = HookConfigWriter.attemptDirectory(paneID: alice.id, attempt: 1).appendingPathComponent("headers")
        try #require(FileManager.default.fileExists(atPath: headers.path), "premise: Alice spawned with a hook token")
        let request = #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_workstreams","arguments":{}}}"#
        let result = await MessagingRouteTests.curl(port: port, path: "/mcp", headersPath: headers.path, body: request)
        #expect(result.code == "200", "\(result.diagnostic)")
        let text = try toolText(MCPHTTPResponse(status: 200, body: result.body))
        let output = try JSONDecoder().decode(R.ListWorkstreamsOutput.self, from: Data(text.utf8))
        #expect(output.you.paneId.lowercased() == F.lower(alice.id))

        let strangerHeaders = TestScratch.root.appendingPathComponent("fd-mcp-stranger-\(UUID().uuidString)")
        try Data("X-Flightdeck-Token: \(SpawnToken.mint().hex)\r\n".utf8).write(to: strangerHeaders)
        defer { try? FileManager.default.removeItem(at: strangerHeaders) }
        let stranger = await MessagingRouteTests.curl(port: port, path: "/mcp", headersPath: strangerHeaders.path, body: request)
        #expect(stranger.code == "403", "\(stranger.diagnostic)")
    }

    // MARK: - T13

    /// **Row T13.** Alice spawned against the listener's first port reads
    /// `available`; after the listener is retried onto a different port,
    /// `list_sessions` reports her `stale` (her MCP config names the dead
    /// port until she respawns).
    ///
    /// Production edit that makes this fail: report `available` from
    /// `messagingState` alone, ignoring `messagingPort`.
    @Test func aPortChangeMarksRunningPanesStale() async throws {
        let workspace = try makeWorkspace()
        workspace.loadPersistedState()
        let firstPort = try await startListener(workspace)
        defer { workspace.attention.stop() }
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
        let before = try JSONDecoder().decode(R.ListSessionsOutput.self, from: Data(try call(router, caller: alice.id, tool: "list_sessions").utf8))
        #expect(before.sessions.first { $0.paneId.lowercased() == F.lower(alice.id) }?.messaging == "available")

        workspace.attention.retryListener()
        let moved = await StatusLineScriptTests.awaitCondition {
            if case .ready(let port) = workspace.attention.listenerState, port != firstPort { return true }
            return false
        }
        try #require(moved, "premise: the retried listener came up on a different port")
        let after = try JSONDecoder().decode(R.ListSessionsOutput.self, from: Data(try call(router, caller: alice.id, tool: "list_sessions").utf8))
        #expect(after.sessions.first { $0.paneId.lowercased() == F.lower(alice.id) }?.messaging == "stale")
    }

    // MARK: - S1 across a relaunch, real database

    /// **Row S1 across a relaunch, on the real database branch.** A
    /// workspace over a database file sends two messages and Bert pulls
    /// the first; a second workspace over the same file loads the first
    /// as `unconfirmed` and the second as `queued`, and the file itself
    /// holds exactly those states in `seq` order.
    ///
    /// Production edit that makes this fail: construct
    /// `InMemoryPeerMessageStore` on the real branch; register no `v12`
    /// migration.
    @Test func aWorkspaceOverARealDatabaseKeepsMessagesAcrossRelaunch() async throws {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-peer-relaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        var first: PaneWorkspace? = try makeDatabaseWorkspace(url)
        let firstIDs: (PeerMessageID, PeerMessageID)
        let sentAt: Date
        do {
            let workspace = try #require(first)
            workspace.loadPersistedState()
            let workstream = try W.createWorkstream(workspace, "Alpha")
            W.openWindow(workspace, hosting: [workstream])
            let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
            let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
            let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
            // This test enters production's wall-clock recovery on relaunch;
            // its creation clock must be fresh rather than the shared fixed t0.
            sentAt = Date()
            let pulled = try send(router, from: alice.id, to: bert.id, body: "pulled", at: sentAt)
            _ = try call(router, caller: bert.id, tool: "receive_messages", at: sentAt)
            let waiting = try send(router, from: alice.id, to: bert.id, body: "waiting", at: sentAt)
            let waitingRecord = try #require(workspace.messages.record(waiting))
            try #require(waitingRecord.createdAt == sentAt, "fixture premise: the waiting send uses the fresh recovery clock")
            try #require(waitingRecord.state == .queued, "fixture premise: the waiting message is queued before relaunch")
            firstIDs = (pulled, waiting)
        }
        first = nil

        let second = try makeDatabaseWorkspace(url)
        let observedAt = Date()
        let age = observedAt.timeIntervalSince(sentAt)
        // Seven days = 7 * 24 * 60 * 60 = 604800 seconds.
        try #require(age >= 0 && age < 604_800, "fixture premise: a backward clock jump or suspension past seven days invalidates the fresh-message setup")
        second.loadPersistedState()
        #expect(second.messages.record(firstIDs.0)?.state == .unconfirmed)
        #expect(second.messages.record(firstIDs.1)?.state == .queued)
        let states = try await SQLite3CLI.run(url.path, "SELECT state FROM peerMessage ORDER BY seq;").stdout
        #expect(states == "unconfirmed\nqueued")
    }

    private func makeDatabaseWorkspace(_ url: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: url,
            attentionNotifier: FakeAttentionNotifier()
        )
    }
}
