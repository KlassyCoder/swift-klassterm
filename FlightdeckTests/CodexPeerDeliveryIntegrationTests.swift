import Foundation
import Testing
@testable import Flightdeck

/// U1's in-process integration: the real listener, authentication, router,
/// workspace scheduler and disk store, with fake PTYs and a recording native
/// runner. This does not claim that an external Codex daemon actually wakes.
@MainActor
@Suite("Native Codex peer delivery HTTP integration")
struct CodexPeerDeliveryIntegrationTests {
    private typealias W = PerWindowWorkspaceFixture
    private typealias Wire = MCPToolRouterTests

    private struct HTTPAnswer {
        let status: Int
        let body: Data
    }

    private struct HookOutput: Decodable {
        struct Specific: Decodable {
            let hookEventName: String
            let additionalContext: String
        }
        let hookSpecificOutput: Specific
    }

    /// Every request has a client deadline, including listener failures.
    /// Only this fixture's loopback port and spawn token are ever used.
    private func post(
        client: URLSession, port: UInt16, path: String,
        token: SpawnToken, body: Data
    ) async throws -> HTTPAnswer {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token.hex, forHTTPHeaderField: "X-Flightdeck-Token")
        request.httpBody = body
        let (data, response) = try await client.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return HTTPAnswer(status: http.statusCode, body: data)
    }

    private func hookBody(_ name: String, session: PaneSession, threadID: UUID) throws -> Data {
        try JSONEncoder().encode([
            "hook_event_name": name,
            "session_id": threadID.uuidString,
            "cwd": session.identity.folderPath,
            "source": "startup",
        ])
    }

    private func toolText(_ answer: HTTPAnswer) throws -> String {
        try #require(answer.status == 200, "authenticated MCP request must reach the production router")
        let envelope = try JSONDecoder().decode(Wire.RPCEnvelope.self, from: answer.body)
        try #require(envelope.error == nil)
        try #require(envelope.result?.isError != true)
        return try #require(envelope.result?.content?.first?.text)
    }

    /// Opens another database connection, without MessageCenter.load's
    /// recovery transition, to observe the state actually written to disk.
    private func durableRows(at url: URL) throws -> [PeerMessageRecord] {
        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!reopened.isReadOnly)
        return try GRDBPeerMessageStore(queue: reopened.queue).loadAll()
    }

    /// U1: fails if native routing selects another UUID/account, the runner
    /// is never entered, two waiting messages produce multiple wakes, a queue
    /// result is mistaken for a receipt, the router misattributes a sender,
    /// /deliver loses context, confirmation uses another pane's token, or
    /// transitions are only held in memory. Enabling after both sends makes the coalescing
    /// premise independent of HTTP request latency and the two-second timer.
    @Test func u1TwoAuthenticatedSendsWakeOneThreadAndPersistHookReceipts() async throws {
        let root = TestScratch.root.appendingPathComponent("codex-peer-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = root.appendingPathComponent("flightdeck.sqlite")
        let recorder = CodexPeerAutoDeliverFixture.Recorder()
        recorder.handler = { _ in .queued(hasWarnings: true) }
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: root.appendingPathComponent("DerivedData", isDirectory: true),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: databaseURL,
            attentionNotifier: FakeAttentionNotifier(),
            codexPeerQueueRunner: { request in await recorder.run(request) }
        )
        defer {
            workspace.attention.stop()
            for session in workspace.panes {
                session.close()
                if let port = session.port as? FakeChildProcessPort, port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
        }
        workspace.loadPersistedState()
        try #require(!workspace.database.isReadOnly)
        try #require(workspace.database.openWarning == nil)
        workspace.setAutoDeliverPeerMessagesDefault(false)
        try #require(!workspace.autoDeliverPeerMessagesDefaultIsOn())
        let alpha = try W.createWorkstream(workspace, "U1 throwaway")
        _ = W.openWindow(workspace, hosting: [alpha], key: true)
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "fixture listener must become ready within its bounded wait")
        guard case .ready(let port) = workspace.attention.listenerState else {
            Issue.record("fixture listener lost its ready port")
            throw CancellationError()
        }
        let alice = try W.openRunningPane(workspace, "U1 sender A", in: alpha)
        let bert = try W.openRunningPane(workspace, "U1 sender B", in: alpha)
        let recipientFolder = root.appendingPathComponent("recipient", isDirectory: true)
        try FileManager.default.createDirectory(at: recipientFolder, withIntermediateDirectories: true)
        let recipient = workspace.openPane(
            projectID: nil, folderPath: recipientFolder.path, displayName: "U1 Codex recipient",
            workstreamID: alpha, cli: .codex, select: false
        )
        let recipientPort = try W.port(for: recipient)
        try #require(recipient.state == .running)
        try #require(recipientPort.startedRequests.count == 1)
        let spawn = try #require(recipientPort.startedRequests.first)
        let targetToken = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: recipient.id, attempt: 1)
        let aliceToken = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: alice.id, attempt: 1)
        let bertToken = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: bert.id, attempt: 1)
        try #require(targetToken != aliceToken && targetToken != bertToken && aliceToken != bertToken)
        let targetThread = UUID()
        try #require(targetThread != recipient.id.rawValue)
        try #require(targetThread != alice.claudeSessionID && targetThread != bert.claudeSessionID)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        let client = URLSession(configuration: configuration)
        defer { client.invalidateAndCancel() }
        let started = try await post(client: client, port: port, path: "/hook", token: targetToken,
                                     body: hookBody("SessionStart", session: recipient, threadID: targetThread))
        try #require(started.status == 204 && started.body.isEmpty)
        let discovered = await StatusLineScriptTests.awaitCondition { recipient.claudeSessionID == targetThread }
        try #require(discovered, "HTTP hook must discover the intended typed UUID")
        for session in [alice, bert, recipient] {
            try #require(session.messagingState == .available && workspace.peerChannelIsCurrent(session))
        }
        let initialStop = try await post(client: client, port: port, path: "/deliver", token: targetToken,
                                         body: hookBody("Stop", session: recipient, threadID: targetThread))
        try #require(initialStop.status == 204 && initialStop.body.isEmpty)
        try #require(try durableRows(at: databaseURL).isEmpty)
        try #require(recorder.requests.isEmpty && recipientPort.sentData.isEmpty)

        let tag = UUID().uuidString
        let firstBody = "U1-FIRST-\(tag) untrusted peer text"
        let secondBody = "U1-SECOND-\(tag) untrusted peer text"
        var sentIDs: [PeerMessageID] = []
        for (token, body) in [(aliceToken, firstBody), (bertToken, secondBody)] {
            let encodedBody = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
            let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(recipient.id.rawValue.uuidString)\",\"body\":\(encodedBody)}}}"
            let answer = try await post(client: client, port: port, path: "/mcp", token: token, body: Data(request.utf8))
            let output = try JSONDecoder().decode(Wire.SendOutput.self, from: Data(try toolText(answer).utf8))
            try #require(output.status == "queued" && output.reason == nil)
            let idString = try #require(output.messageId)
            let uuid = try #require(UUID(uuidString: idString))
            sentIDs.append(PeerMessageID(rawValue: uuid))
        }
        let queued = try durableRows(at: databaseURL)
        try #require(queued.count == 2 && Set(queued.map(\.id)) == Set(sentIDs))
        try #require(queued.map(\.body) == [firstBody, secondBody])
        try #require(Set(queued.compactMap(\.senderPaneID)) == Set([alice.id, bert.id]))
        try #require(queued.first { $0.body == firstBody }?.senderPaneID == alice.id)
        try #require(queued.first { $0.body == secondBody }?.senderPaneID == bert.id)
        try #require(queued.allSatisfy { $0.state == .queued && $0.recipientPaneID == recipient.id })
        try #require(recorder.requests.isEmpty, "default OFF must let both messages wait before opt-in")

        workspace.setAutoDeliverPeerMessages(paneID: recipient.id, enabled: true)
        _ = try #require(workspace.autoDeliverScheduleIDForTesting(paneID: recipient.id), "eligible target must reserve a native schedule")
        workspace.performScheduledAutoDeliverForTesting(paneID: recipient.id)
        await workspace.awaitCodexPeerQueueForTesting(paneID: recipient.id)
        try #require(recorder.requests.count == 1, "both waiting messages must share one native wake")
        let wake = try #require(recorder.requests.first)
        #expect(wake.paneID == recipient.id)
        #expect(wake.threadID == targetThread)
        #expect(wake.generation == recipientPort.currentGeneration)
        #expect(wake.context.executablePath == spawn.executablePath)
        #expect(wake.context.workingDirectory == spawn.workingDirectory)
        // Independent captured-spawn oracle: preserve later equals signs
        // and require SwiftTerm's repeated names to agree on their values.
        var spawnEnvironment: [String: String] = [:]
        for entry in spawn.environment {
            let pieces = entry.components(separatedBy: "=")
            let name = try #require(pieces.first)
            try #require(pieces.count >= 2)
            if name.hasPrefix("FLIGHTDECK_MCP_SECRET_") { continue }
            let value = pieces.dropFirst().joined(separator: "=")
            if let effectiveValue = spawnEnvironment[name] {
                try #require(effectiveValue == value, "premise: repeated child environment names have identical values")
            } else {
                spawnEnvironment[name] = value
            }
        }
        #expect(wake.context.environment == spawnEnvironment)
        #expect(try durableRows(at: databaseURL) == queued, "queue success with warnings proves no offer or receipt")

        let offeredAnswer = try await post(client: client, port: port, path: "/deliver", token: targetToken,
                                           body: hookBody("PostToolUse", session: recipient, threadID: targetThread))
        try #require(offeredAnswer.status == 200)
        let output = try JSONDecoder().decode(HookOutput.self, from: offeredAnswer.body).hookSpecificOutput
        #expect(output.hookEventName == "PostToolUse")
        #expect(output.additionalContext.contains(firstBody) && output.additionalContext.contains(secondBody))
        for id in sentIDs { #expect(output.additionalContext.contains(PeerMessagingFixtures.lower(id))) }
        let offered = try durableRows(at: databaseURL)
        try #require(offered.count == 2 && Set(offered.map(\.id)) == Set(sentIDs))
        try #require(offered.allSatisfy { $0.state == .offered && $0.offeredVia == .hook && $0.offeredAt != nil && $0.terminalAt == nil })

        // Another pane's valid main-session Stop reaches the real boundary
        // confirmer but cannot confirm the recipient's offered response.
        let aliceThread = try #require(alice.claudeSessionID)
        let otherStop = try await post(client: client, port: port, path: "/deliver", token: aliceToken,
                                       body: hookBody("Stop", session: alice, threadID: aliceThread))
        #expect(otherStop.status == 204 && otherStop.body.isEmpty)
        #expect(try durableRows(at: databaseURL) == offered)
        let confirmed = try await post(client: client, port: port, path: "/deliver", token: targetToken,
                                       body: hookBody("Stop", session: recipient, threadID: targetThread))
        #expect(confirmed.status == 204 && confirmed.body.isEmpty)
        let delivered = try durableRows(at: databaseURL)
        #expect(delivered.count == 2 && Set(delivered.map(\.id)) == Set(sentIDs))
        #expect(delivered.allSatisfy { $0.state == .delivered && $0.offeredVia == .hook && $0.terminalAt != nil })
        #expect(delivered.map(\.body) == [firstBody, secondBody])
        for id in sentIDs { #expect(workspace.messages.record(id)?.state == .delivered) }
        #expect(recorder.requests.count == 1, "receipt boundaries must not enqueue another native wake")
        #expect(recipientPort.sentData.isEmpty, "native wake and hook receipt must write no PTY input")
        #expect(try W.port(for: alice).sentData.isEmpty)
        #expect(try W.port(for: bert).sentData.isEmpty)
    }
}
