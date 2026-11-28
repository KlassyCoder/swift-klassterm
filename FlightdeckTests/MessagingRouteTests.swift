import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: `/mcp` and `/deliver` on a real
/// loopback `HookListener`, driven by real `curl` (the
/// `HookListenerStatusLineTests` harness). Rows T6, T8 (403 on `/mcp`, 401
/// on `/deliver`), T5's HTTP half, D17 (the listener's trailing-junk row),
/// the `/deliver` answer's status and `Content-Type`, and SP-18 (`/hook`
/// still answers an empty `204` even with messaging wired).
///
/// The listener's closures are wired directly here, so these rows test
/// the listener alone; `MessagingWorkspaceWiringTests` covers the same
/// route through `PaneWorkspace`'s production wiring. What `/deliver`
/// answers with (content, confirmation, the response budget) is Slice B.
/// D16's oversize row is pinned at the parser
/// (`MessagingRequestParserTests`), because a listener that answers 413
/// and closes while curl is still sending makes curl's own report racy.
@MainActor
@Suite("Messaging routes on the listener (Slice A)")
struct MessagingRouteTests {
    @MainActor
    final class Calls {
        var mcp: [(token: SpawnToken, body: Data)] = []
        var deliver: [(token: SpawnToken, event: HookEvent)] = []
        var hook: [HookEvent] = []
        var mcpAnswer = MCPHTTPResponse(status: 200, body: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        var deliverAnswer = DeliveryAnswer(body: nil, offered: [])
    }

    struct Harness {
        let listener: HookListener
        let port: UInt16
        let token: SpawnToken
        let knownHeaders: String
        let unknownHeaders: String
        let directory: URL
        let calls: Calls
    }

    struct CurlResult: Sendable {
        let code: String
        let contentType: String
        let body: Data
        let diagnostic: String
    }

    private func makeHarness() async throws -> Harness {
        let listener = HookListener()
        let token = SpawnToken.mint()
        let calls = Calls()
        listener.isTokenAuthorized = { $0 == token }
        listener.onRequest = { _, event in calls.hook.append(event) }
        listener.onMCPRequest = { routedToken, body in
            calls.mcp.append((token: routedToken, body: body))
            return calls.mcpAnswer
        }
        listener.onDeliveryRequest = { routedToken, event, _, _ in
            calls.deliver.append((token: routedToken, event: event))
            return calls.deliverAnswer
        }
        listener.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = listener.state { return true }
            return false
        }
        try #require(ready, "premise: the loopback listener reached .ready")
        guard case .ready(let port) = listener.state else { throw CancellationError() }

        let directory = TestScratch.root.appendingPathComponent("fd messaging route \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let known = directory.appendingPathComponent("known")
        try Data("X-Flightdeck-Token: \(token.hex)\r\n".utf8).write(to: known)
        let unknown = directory.appendingPathComponent("unknown")
        try Data("X-Flightdeck-Token: \(SpawnToken.mint().hex)\r\n".utf8).write(to: unknown)
        return Harness(listener: listener, port: port, token: token, knownHeaders: known.path, unknownHeaders: unknown.path, directory: directory, calls: calls)
    }

    private func tearDown(_ harness: Harness) {
        harness.listener.stop()
        try? FileManager.default.removeItem(at: harness.directory)
    }

    nonisolated static func curl(port: UInt16, method: String = "POST", path: String, headersPath: String?, body: String?) async -> CurlResult {
        let bodyFile = TestScratch.root.appendingPathComponent("fd-messaging-route-\(UUID().uuidString).out")
        var arguments = ["--silent", "--show-error", "--output", bodyFile.path, "--write-out", "%{http_code}|%{content_type}", "--connect-timeout", "20", "--max-time", "30", "--request", method]
        if let headersPath {
            arguments += ["--header", "@\(headersPath)"]
        }
        arguments += ["--header", "Content-Type: application/json", "--header", "Expect:"]
        if let body {
            arguments += ["--data-binary", body]
        }
        arguments.append("http://127.0.0.1:\(port)\(path)")
        let finalArguments = arguments
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = finalArguments
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            do {
                try process.run()
            } catch {
                return CurlResult(code: "", contentType: "", body: Data(), diagnostic: "could not launch curl: \(error)")
            }
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let written = (try? Data(contentsOf: bodyFile)) ?? Data()
            try? FileManager.default.removeItem(at: bodyFile)
            let fields = String(decoding: out, as: UTF8.self).split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return CurlResult(
                code: fields.first ?? "",
                contentType: fields.dropFirst().first ?? "",
                body: written,
                diagnostic: "exit \(process.terminationStatus), stderr: \(String(decoding: err, as: UTF8.self))"
            )
        }.value
    }

    // MARK: - /mcp

    /// A registered token's `POST /mcp` reaches `onMCPRequest` with that
    /// token and the body unchanged, and the router's status and body are
    /// written back as `application/json`.
    ///
    /// Production edit that makes this fail: leave the route a 404; write
    /// the fixed empty response; drop the Content-Type.
    @Test func anMCPRequestFromARegisteredTokenReachesTheRouterAndItsAnswerIsWritten() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        let result = await Self.curl(port: harness.port, path: "/mcp", headersPath: harness.knownHeaders, body: request)
        #expect(result.code == "200", "\(result.diagnostic)")
        #expect(result.contentType.hasPrefix("application/json"))
        #expect(result.body == Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        #expect(harness.calls.mcp.count == 1)
        #expect(harness.calls.mcp.first?.token == harness.token)
        #expect(harness.calls.mcp.first?.body == Data(request.utf8))
    }

    /// **Row T8, `/mcp`.** An unknown (or retired) token is 403, never 401
    /// (a 401 invites an MCP client's OAuth discovery), and the router is
    /// never called.
    ///
    /// Production edit that makes this fail: reuse `/hook`'s 401; call the
    /// router before the registry check.
    @Test func anUnknownTokenOnMCPGets403AndNeverReachesTheRouter() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        let result = await Self.curl(port: harness.port, path: "/mcp", headersPath: harness.unknownHeaders, body: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        #expect(result.code == "403", "\(result.diagnostic)")
        #expect(harness.calls.mcp.isEmpty)
    }

    /// **Row T6 at the listener.** `GET /mcp` and `DELETE /mcp` are 405.
    ///
    /// Production edit that makes this fail: route GET to the router.
    @Test func getAndDeleteOnMCPAre405() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        for method in ["GET", "DELETE"] {
            let result = await Self.curl(port: harness.port, method: method, path: "/mcp", headersPath: harness.knownHeaders, body: nil)
            #expect(result.code == "405", "\(method): \(result.diagnostic)")
        }
        #expect(harness.calls.mcp.isEmpty)
    }

    /// **Row T5's HTTP half.** A router answer of 202 with no body is
    /// written as 202 with an empty body.
    ///
    /// Production edit that makes this fail: force 200; write `null`.
    @Test func aNotificationAnswerIs202WithNoBody() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        harness.calls.mcpAnswer = MCPHTTPResponse(status: 202, body: nil)
        let result = await Self.curl(port: harness.port, path: "/mcp", headersPath: harness.knownHeaders, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(result.code == "202", "\(result.diagnostic)")
        #expect(result.body.isEmpty)
        #expect(harness.calls.mcp.count == 1)
    }

    // MARK: - /deliver (transport only)

    /// **Row T8, `/deliver`.** An unknown token is 401, like `/hook`, and
    /// the delivery closure is never called. Paired: the registered token
    /// with an empty answer gets 204.
    ///
    /// Production edit that makes this fail: skip the registry check on
    /// `/deliver`; answer 403 there.
    @Test func aRetiredTokenOnDeliverGets401() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        let body = #"{"hook_event_name":"Stop"}"#
        let stranger = await Self.curl(port: harness.port, path: "/deliver", headersPath: harness.unknownHeaders, body: body)
        #expect(stranger.code == "401", "\(stranger.diagnostic)")
        #expect(harness.calls.deliver.isEmpty)
        let known = await Self.curl(port: harness.port, path: "/deliver", headersPath: harness.knownHeaders, body: body)
        #expect(known.code == "204", "\(known.diagnostic)")
        #expect(known.body.isEmpty)
        #expect(harness.calls.deliver.map { $0.event.hookEventName } == ["Stop"])
    }

    /// **Row D17.** A `/deliver` body with trailing junk is 400 and reaches
    /// nothing; the same body without the junk reaches the delivery
    /// closure (and never `onRequest`: `/deliver` does not feed attention).
    ///
    /// Production edit that makes this fail: a prefix decode; call
    /// `onRequest` for `/deliver`.
    @Test func deliverBodyWithTrailingJunkIs400() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        let valid = #"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_1"}"#
        let junk = await Self.curl(port: harness.port, path: "/deliver", headersPath: harness.knownHeaders, body: valid + " trailing")
        #expect(junk.code == "400", "\(junk.diagnostic)")
        #expect(harness.calls.deliver.isEmpty)
        let clean = await Self.curl(port: harness.port, path: "/deliver", headersPath: harness.knownHeaders, body: valid)
        #expect(clean.code == "204", "\(clean.diagnostic)")
        #expect(harness.calls.deliver.count == 1)
        #expect(harness.calls.hook.isEmpty, "/deliver never reaches the attention route")
    }

    /// A delivery answer with a body is written as 200 with exactly those
    /// bytes and `application/json`.
    ///
    /// Production edit that makes this fail: answer 204 regardless; append
    /// a newline; omit the Content-Type.
    @Test func aDeliveryAnswerWithABodyIs200JSON() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        let answer = Data(#"{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"fixture"}}"#.utf8)
        harness.calls.deliverAnswer = DeliveryAnswer(body: answer, offered: [PeerMessageID()])
        let result = await Self.curl(port: harness.port, path: "/deliver", headersPath: harness.knownHeaders, body: #"{"hook_event_name":"PostToolUse"}"#)
        #expect(result.code == "200", "\(result.diagnostic)")
        #expect(result.contentType.hasPrefix("application/json"))
        #expect(result.body == answer)
    }

    // MARK: - SP-18

    /// **SP-18.** With both messaging closures wired and ready to answer
    /// content, `/hook` still answers an empty 204 and still feeds
    /// `onRequest`; neither messaging closure runs. Claude injects even an
    /// async hook's stdout (M1), so a body here would reach the model.
    ///
    /// Production edit that makes this fail: send the delivery answer on
    /// `/hook`.
    @Test func theAttentionRouteStaysEmpty() async throws {
        let harness = try await makeHarness()
        defer { tearDown(harness) }
        harness.calls.deliverAnswer = DeliveryAnswer(body: Data(#"{"hookSpecificOutput":{}}"#.utf8), offered: [])
        let result = await Self.curl(port: harness.port, path: "/hook", headersPath: harness.knownHeaders, body: #"{"hook_event_name":"UserPromptSubmit"}"#)
        #expect(result.code == "204", "\(result.diagnostic)")
        #expect(result.body.isEmpty)
        #expect(harness.calls.hook.map { $0.hookEventName } == ["UserPromptSubmit"])
        #expect(harness.calls.deliver.isEmpty)
        #expect(harness.calls.mcp.isEmpty)
    }
}
