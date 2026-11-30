import Foundation
import Network
import Testing
@testable import KlassTerm

@Suite("MCP connection probe over HTTP")
struct MCPServerConnectionHTTPTests {
    private static let authorization = "Bearer synthetic-probe-canary"
    private static let negotiatedVersion = "2025-06-18"

    enum InitializeReply: CaseIterable, Sendable {
        case valid, html, malformed, trailingJSON, wrongID, missingID, booleanID, numericID
        case matchingError, invalidJSONRPC, unsupportedVersion, badCapabilities, badServerInfo
        case nullID, nullResult, resultAndError, resultAndNullError

        var outcome: MCPProbeOutcome {
            switch self {
            case .valid: .success
            case .unsupportedVersion: .failure(.unsupportedVersion)
            default: .failure(.protocolError)
            }
        }

        func body(for id: String, version: String = MCPServerConnectionHTTPTests.negotiatedVersion) -> String {
            let result = MCPServerConnectionHTTPTests.initializeResult(version: version)
            let error = #""error":{"code":-32603,"message":"synthetic-response-canary"}"#
            switch self {
            case .valid: return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#
            case .html: return "<html>not an MCP server</html>"
            case .malformed: return #"{"jsonrpc": "2.0", "#
            case .trailingJSON: return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}{}"#
            case .wrongID: return #"{"jsonrpc":"2.0","id":"other-attempt","result":\#(result)}"#
            case .missingID: return #"{"jsonrpc":"2.0","result":\#(result)}"#
            case .booleanID: return #"{"jsonrpc":"2.0","id":true,"result":\#(result)}"#
            case .numericID: return #"{"jsonrpc":"2.0","id":7,"result":\#(result)}"#
            case .matchingError: return #"{"jsonrpc":"2.0","id":\#(id),\#(error)}"#
            case .invalidJSONRPC: return #"{"jsonrpc":"1.0","id":\#(id),"result":\#(result)}"#
            case .unsupportedVersion:
                return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(MCPServerConnectionHTTPTests.initializeResult(version: "2099-01-01"))}"#
            case .badCapabilities:
                return #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2025-06-18","capabilities":[],"serverInfo":{"name":"Fixture","version":"1"}}}"#
            case .badServerInfo:
                return #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"Fixture"}}}"#
            case .nullID: return #"{"jsonrpc":"2.0","id":null,"result":\#(result)}"#
            case .nullResult: return #"{"jsonrpc":"2.0","id":\#(id),"result":null}"#
            case .resultAndError: return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result),\#(error)}"#
            case .resultAndNullError: return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result),"error":null}"#
            }
        }
    }

    /// C1. Treating HTTP status as success, loosening the response shape or skipping initialized breaks this matrix.
    @Test(arguments: InitializeReply.allCases)
    func initializeRequiresMatchingJSONBeforeNotification(_ reply: InitializeReply) async throws {
        let suppliedVersion = MCPFixtureValue<String?>(nil)
        let server = try MCPLoopbackHTTP { request, peer in
            if request.rpcMethod == "initialize", let id = request.encodedID {
                let type = reply == .html ? "text/html" : "application/json; charset=utf-8"
                // Choose a supported version other than the one the client offered.
                let version = request.offeredVersion == Self.negotiatedVersion ? "2025-11-25" : Self.negotiatedVersion
                suppliedVersion.update { $0 = version }
                peer.reply(200, headers: ["Content-Type": type], body: reply.body(for: id, version: version))
            } else {
                peer.reply(202)
            }
        }
        defer { server.stop() }

        let attempt = try await probe(server)
        defer { attempt.cancel() }
        try await attempt.requireOutcome(reply.outcome)
        let initialize = try #require(server.requests.first)
        try assertInitialize(initialize, endpoint: "/probe?draft=1")
        if reply == .valid {
            let negotiated = try #require(suppliedVersion.value)
            #expect(negotiated != initialize.offeredVersion)
            try assertNotification(try #require(server.requests.last), version: negotiated)
            #expect(server.requests.count == 2)
        } else {
            #expect(server.requests.count == 1, "refused initialize must produce no lifecycle follow-up")
        }
    }

    enum HeaderValue: CaseIterable, Sendable {
        case ascii, han, emoji, latin1, leadingSpace, trailingSpace, interiorTab

        var value: String {
            switch self {
            case .ascii: "A! ~  z"
            case .han: "漢"
            case .emoji: "🙂"
            case .latin1: "é"
            case .leadingSpace: " leading"
            case .trailingSpace: "trailing "
            case .interiorTab: "in\tside"
            }
        }
    }

    /// C1/B5. Dropping the HTTP transport's value check lets a permissive peer report success without the configured header.
    @Test(arguments: HeaderValue.allCases)
    func refusesLossyHeaderValuesBeforeOpeningConnection(_ header: HeaderValue) async throws {
        let server = try MCPLoopbackHTTP { request, peer in
            Self.respondToHealthyProbe(request, peer)
        }
        defer { server.stop() }
        let endpoint = "/probe?draft=1"
        let url = try await server.url(endpoint)
        let tester = MCPServerConnectionTester(timeout: .seconds(3))
        let attempt = MCPProbeAttempt(tester, .http(url: url, headers: ["Authorization": Self.authorization, "X-MCP-Fixture": header.value]))
        defer { attempt.cancel() }

        if header == .ascii {
            try await attempt.requireOutcome(.success)
            let requests = server.requests
            #expect(requests.count == 2)
            try assertInitialize(try #require(requests.first), endpoint: endpoint)
            try assertNotification(try #require(requests.last), endpoint: endpoint)
            #expect(requests.map { $0.headers["x-mcp-fixture"] } == ["A! ~  z", "A! ~  z"])
        } else {
            try await attempt.requireOutcome(.failure(.unsupportedHTTPHeaderValue))
            #expect(server.requests.isEmpty)
            #expect(server.peers.value.isEmpty, "A connection is observable even before the fixture can parse a request")
        }
    }

    enum StreamReply: CaseIterable, Sendable {
        case complete, missingDelimiter, truncated, junkAfterJSON, invalidUTF8
    }

    /// C2. Reading to EOF, decoding UTF-8 per chunk or treating every data line as an event breaks this matrix.
    @Test(arguments: StreamReply.allCases)
    func eventStreamCompletesOnMatchingFramedEvent(_ reply: StreamReply) async throws {
        let server = try MCPLoopbackHTTP { request, peer in
            guard request.rpcMethod == "initialize", let id = request.encodedID else {
                peer.reply(202)
                return
            }
            let unrelated = ": heartbeats do not count as events\r\nid: preceding\r\nevent: message\r\n"
                + "data: \(Self.unrelatedNotification)\r\n\r\n"
            let eventHead = #"data: {"jsonrpc":"2.0","id":\#(id),"result": "#
            let eventTail = "data: \(Self.initializeResult(name: "Café"))}"
            let event = unrelated + eventHead + "\r\n" + eventTail
            switch reply {
            case .complete:
                peer.stream(Self.splitStream(event + "\r\n\r\n"), finish: false)
            case .missingDelimiter:
                peer.stream(Self.splitStream(event + "\r\n"), finish: true)
            case .truncated:
                peer.stream(Self.splitStream(String(event.dropLast(5))), finish: true)
            case .junkAfterJSON:
                peer.stream(Self.splitStream(event + " junk\r\n\r\n"), finish: true)
            case .invalidUTF8:
                var bytes = Data((event + "\r\n\r\n").utf8)
                if let continuation = bytes.firstIndex(of: 0xa9) { bytes[continuation] = 0xff }
                peer.stream([bytes], finish: true)
            }
        }
        defer { server.stop() }

        let attempt = try await probe(server)
        defer { attempt.cancel() }
        let expected: MCPProbeOutcome = reply == .complete ? .success : .failure(.protocolError)
        try await attempt.requireOutcome(expected)
        try assertInitialize(try #require(server.requests.first), endpoint: "/probe?draft=1")
        if reply == .complete {
            try assertNotification(try #require(server.requests.last))
            #expect(server.requests.count == 2)
            let stream = try #require(server.peers.value.first)
            #expect(!stream.fixtureSentEOF.value, "the sender held the stream open through initialized")
            #expect(await probeEventually { stream.clientDisconnected.value })
        } else {
            #expect(server.requests.count == 1)
        }
    }

    enum LifecycleReply: CaseIterable, Sendable {
        case stateless, unauthorized, forbidden, ackWrongStatus, ackHasBody, sessionExpired
        case cleanupRejected, cleanupStalls

        var outcome: MCPProbeOutcome {
            switch self {
            case .stateless, .cleanupRejected, .cleanupStalls: .success
            case .unauthorized, .forbidden: .failure(.authenticationRequired)
            case .ackWrongStatus, .ackHasBody, .sessionExpired: .failure(.protocolError)
            }
        }

        var assignsSession: Bool {
            self == .sessionExpired || self == .cleanupRejected || self == .cleanupStalls
        }
    }

    /// C3. Swallowing a rejected notification, carrying the session into a retry or blocking on DELETE breaks this matrix.
    @Test(arguments: LifecycleReply.allCases)
    func honorsAcknowledgementAndBoundsSessionCleanup(_ reply: LifecycleReply) async throws {
        let session = "fixture-session-42"
        let stage = MCPFixtureValue(false)
        let server = try MCPLoopbackHTTP { request, peer in
            if stage.value {
                Self.respondToHealthyProbe(request, peer)
            } else if request.rpcMethod == "initialize", let id = request.encodedID {
                switch reply {
                case .unauthorized: peer.reply(401)
                case .forbidden: peer.reply(403)
                default:
                    var headers = ["Content-Type": "application/json"]
                    if reply.assignsSession { headers["MCP-Session-Id"] = session }
                    peer.reply(200, headers: headers, body: InitializeReply.valid.body(for: id))
                }
            } else if request.method == "DELETE" {
                if reply != .cleanupStalls { peer.reply(405) }
            } else {
                switch reply {
                case .ackWrongStatus: peer.reply(200)
                case .ackHasBody: peer.reply(202, body: "unexpected acknowledgement body")
                case .sessionExpired: peer.reply(404)
                default: peer.reply(202)
                }
            }
        }
        defer { server.stop() }
        let tester = MCPServerConnectionTester(timeout: .seconds(8))
        let attempt = try await probe(server, tester: tester)
        defer { attempt.cancel() }
        if reply == .cleanupStalls {
            try await attempt.requireEntry("the assigned session reached its DELETE") {
                server.requests.contains { $0.method == "DELETE" }
            }
        }
        try await attempt.requireOutcome(reply.outcome, within: .seconds(3))
        let initialRequests = server.requests
        let first = try #require(initialRequests.first)
        try assertInitialize(first, endpoint: "/probe?draft=1")
        if reply == .unauthorized || reply == .forbidden {
            #expect(initialRequests.count == 1)
        } else {
            #expect(initialRequests.filter { $0.method != "DELETE" }.map(\.rpcMethod) == ["initialize", "notifications/initialized"])
            let notification = try #require(initialRequests.first { $0.rpcMethod == "notifications/initialized" })
            try assertNotification(notification, session: reply.assignsSession ? session : nil)
        }
        if reply == .cleanupRejected || reply == .cleanupStalls {
            let cleanup = try #require(initialRequests.last)
            #expect(initialRequests.map(\.method) == ["POST", "POST", "DELETE"])
            #expect(cleanup.endpoint == first.endpoint)
            #expect(cleanup.headers["authorization"] == Self.authorization)
            #expect(cleanup.headers["mcp-session-id"] == session)
            #expect(cleanup.headers["mcp-protocol-version"] == Self.negotiatedVersion)
            if reply == .cleanupStalls {
                let held = try #require(server.peers.value.last)
                #expect(await probeEventually { held.clientDisconnected.value })
            }
        } else if reply == .stateless {
            #expect(initialRequests.map(\.method) == ["POST", "POST"])
        }

        stage.update { $0 = true }
        let retry = try await probe(server, tester: tester)
        defer { retry.cancel() }
        try await retry.requireOutcome(.success)
        let retryRequests = Array(server.requests.dropFirst(initialRequests.count))
        let retryInitialize = try #require(retryRequests.first)
        try assertInitialize(retryInitialize, endpoint: "/probe?draft=1")
        #expect(retryInitialize.encodedID != first.encodedID)
        try assertNotification(try #require(retryRequests.last))
        #expect(retryRequests.count == 2)
    }

    enum RejectedSession: CaseIterable, Sendable {
        case malformedWithSession, unsupportedVersionWithSession, malformedWithoutSession, malformedWithInvalidSession

        var assignsUsableID: Bool { self == .malformedWithSession || self == .unsupportedVersionWithSession }
    }

    /// C3. Losing the validated ID on initialize failure skips DELETE. Using the offered or rejected version changes the cleanup header.
    @Test(arguments: RejectedSession.allCases)
    func endsAssignedSessionWhenInitializeFails(_ reply: RejectedSession) async throws {
        let sessionID = "fixture-rejected-session"
        let server = try MCPLoopbackHTTP { request, peer in
            if request.method == "DELETE" {
                if reply != .malformedWithSession { peer.reply(405) }
                return
            }
            guard request.rpcMethod == "initialize", let id = request.encodedID else {
                peer.reply(202)
                return
            }
            var headers = ["Content-Type": "application/json"]
            if reply.assignsUsableID { headers["MCP-Session-Id"] = sessionID }
            if reply == .malformedWithInvalidSession { headers["MCP-Session-Id"] = "fixture invalid-session" }
            let initialize: InitializeReply = reply == .unsupportedVersionWithSession ? .unsupportedVersion : .malformed
            peer.reply(200, headers: headers, body: initialize.body(for: id))
        }
        defer { server.stop() }

        let endpoint = "/probe?draft=1"
        let tester = MCPServerConnectionTester(timeout: .seconds(8))
        let attempt = try await probe(server, endpoint: endpoint, tester: tester)
        defer { attempt.cancel() }
        let expected: MCPProbeOutcome = reply == .unsupportedVersionWithSession ? .failure(.unsupportedVersion) : .failure(.protocolError)
        try await attempt.requireOutcome(expected, within: .seconds(3))
        let requests = server.requests
        try assertInitialize(try #require(requests.first), endpoint: endpoint)
        let expectedMethods = reply.assignsUsableID ? ["POST", "DELETE"] : ["POST"]
        try #require(requests.map(\.method) == expectedMethods)
        guard reply.assignsUsableID else { return }

        let cleanup = try #require(requests.last)
        #expect(cleanup.endpoint == endpoint)
        #expect(cleanup.headers["authorization"] == Self.authorization)
        #expect(cleanup.headers["mcp-session-id"] == sessionID)
        #expect(cleanup.headers["mcp-protocol-version"] == "2025-03-26")
        #expect(cleanup.body.isEmpty)
        if reply == .malformedWithSession {
            let held = try #require(server.peers.value.dropFirst().first)
            #expect(!held.fixtureSentEOF.value)
            #expect(await probeEventually { held.clientDisconnected.value })
        }
    }

    enum Redirect: CaseIterable, Sendable {
        case crossOrigin302, crossOrigin307, crossOrigin308, sameOrigin307

        var status: Int {
            switch self {
            case .crossOrigin302: 302
            case .crossOrigin307, .sameOrigin307: 307
            case .crossOrigin308: 308
            }
        }
    }

    /// C4. Following a redirect leaks the canary to a route which positively records direct traffic.
    @Test(arguments: Redirect.allCases)
    func rejectsRedirectBeforeContactingItsTarget(_ redirect: Redirect) async throws {
        let destination = try MCPLoopbackHTTP { request, peer in
            Self.respondToHealthyProbe(request, peer)
        }
        defer { destination.stop() }
        let target = try await destination.url("/other")
        let source = try MCPLoopbackHTTP { request, peer in
            if request.endpoint == "/other" {
                Self.respondToHealthyProbe(request, peer)
            } else {
                let location = redirect == .sameOrigin307 ? "/other" : target.absoluteString
                peer.reply(redirect.status, headers: ["Location": location])
            }
        }
        defer { source.stop() }

        let attempt = try await probe(source)
        defer { attempt.cancel() }
        try await attempt.requireOutcome(.failure(.redirectRefused))
        try assertInitialize(try #require(source.requests.first), endpoint: "/probe?draft=1")
        #expect(source.requests.map(\.endpoint) == ["/probe?draft=1"])
        #expect(destination.requests.isEmpty)

        let detector = redirect == .sameOrigin307 ? source : destination
        let before = detector.requests.count
        let direct = try await probe(detector, endpoint: "/other")
        defer { direct.cancel() }
        try await direct.requireOutcome(.success)
        let captured = Array(detector.requests.dropFirst(before))
        try assertInitialize(try #require(captured.first), endpoint: "/other")
        try assertNotification(try #require(captured.last), endpoint: "/other")
        #expect(captured.count == 2)
    }

    enum InterruptedReply: CaseIterable, Sendable {
        case cancel, deadline, ongoingBytes
    }

    /// C5. Removing the external cancel, letting incoming bytes extend the deadline or abandoning the socket breaks this matrix.
    @Test(arguments: InterruptedReply.allCases)
    func closesInterruptedAttemptBeforeFreshHandshake(_ interruption: InterruptedReply) async throws {
        let stage = MCPFixtureValue(false)
        let server = try MCPLoopbackHTTP { request, peer in
            if stage.value {
                Self.respondToHealthyProbe(request, peer)
            } else if interruption == .ongoingBytes {
                peer.stream(Array(repeating: Data(": partial".utf8), count: 160), finish: false, interval: .milliseconds(40))
            }
        }
        defer { server.stop() }

        let timeout: Duration = interruption == .cancel ? .seconds(8) : .milliseconds(1500)
        let tester = MCPServerConnectionTester(timeout: timeout)
        let attempt = try await probe(server, tester: tester)
        defer { attempt.cancel() }
        try await attempt.requireEntry("the held request reached the loopback peer") { !server.requests.isEmpty }
        let initialize = try #require(server.requests.first)
        try assertInitialize(initialize, endpoint: "/probe?draft=1")
        let peer = try #require(server.peers.value.first)
        #expect(!peer.fixtureSentEOF.value)
        defer { peer.finish() }
        if interruption == .cancel { attempt.cancel() }
        let expected: MCPProbeOutcome = interruption == .cancel ? .failure(.cancelled) : .failure(.timedOut)
        try await attempt.requireOutcome(expected, within: .seconds(3))
        try #require(await probeEventually { peer.clientDisconnected.value }, "the client left the held socket open")
        if interruption == .ongoingBytes {
            #expect(peer.writtenStreamChunks.value > 2, "the test delivered progress without a complete event")
        } else {
            let oldID = try #require(initialize.encodedID)
            peer.reply(200, headers: ["Content-Type": "application/json"], body: InitializeReply.valid.body(for: oldID))
        }
        #expect(server.requests.count == 1)

        stage.update { $0 = true }
        let retry = try await probe(server, tester: tester)
        defer { retry.cancel() }
        try await retry.requireOutcome(.success)
        try assertNotification(try #require(server.requests.last))
        #expect(server.requests.map(\.rpcMethod) == ["initialize", "initialize", "notifications/initialized"])
    }

    enum BudgetReply: CaseIterable, Sendable {
        case jsonAtLimit, jsonOverLimit, streamAtLimit, streamOverLimit

        var fits: Bool { self == .jsonAtLimit || self == .streamAtLimit }
    }

    /// C6 HTTP. Comparing with >=, budgeting accepted frames only or resetting the stream count breaks this boundary.
    /// Rejecting the last available byte only in the SSE collector blocks the LF that dispatches the exact-limit event.
    @Test(arguments: BudgetReply.allCases)
    func countsConsumedResponseBytesIncludingUnusedPrefix(_ reply: BudgetReply) async throws {
        let limit = 512
        let sentPrefix = MCPFixtureValue<Data?>(nil)
        let withheldMatch = MCPFixtureValue<Data?>(nil)
        let server = try MCPLoopbackHTTP { request, peer in
            guard request.rpcMethod == "initialize", let id = request.encodedID else {
                peer.reply(202)
                return
            }
            let matching = InitializeReply.valid.body(for: id)
            switch reply {
            case .jsonAtLimit, .jsonOverLimit:
                let length = limit + (reply.fits ? 0 : 1)
                let padding = String(repeating: " ", count: max(0, length - matching.utf8.count))
                sentPrefix.update { $0 = Data((padding + matching).utf8) }
                peer.stream([Data(padding.utf8), Data(matching.utf8)], finish: true, contentType: "application/json")
            case .streamAtLimit:
                let skipped = "data: \(Self.unrelatedNotification)\n\n"
                let match = "data: \(matching)\n\n"
                let padding = String(repeating: "p", count: max(0, limit - skipped.utf8.count - match.utf8.count - 2))
                let comment = ":" + padding + "\n"
                let chunks = [skipped, comment, String(match.dropLast()), "\n"]
                sentPrefix.update { $0 = Data((skipped + comment + match).utf8) }
                peer.stream(chunks.map { Data($0.utf8) }, finish: false)
            case .streamOverLimit:
                let skipped = "data: \(Self.unrelatedNotification)\r\n\r\n"
                let unfinished = "data: " + String(repeating: "p", count: limit + 1 - skipped.utf8.count - 6)
                withheldMatch.update { $0 = Data(("\r\n\r\ndata: \(matching)\r\n\r\n").utf8) }
                sentPrefix.update { $0 = Data((skipped + unfinished).utf8) }
                peer.stream([Data(skipped.utf8), Data(unfinished.utf8)], finish: false)
            }
        }
        defer {
            if let withheld = withheldMatch.value { server.peers.value.first?.finishStream(with: withheld) }
            server.stop()
        }

        let tester = MCPServerConnectionTester(timeout: .seconds(3), responseByteLimit: limit)
        let attempt = try await probe(server, tester: tester)
        defer { attempt.cancel() }
        try await attempt.requireEntry("The fixture built the response bytes for the received initialize") { sentPrefix.value != nil }
        let prefix = try #require(sentPrefix.value)
        try #require(prefix.count == limit + (reply.fits ? 0 : 1))
        if reply == .streamAtLimit {
            try #require(prefix.range(of: Data("\n:p".utf8)) != nil, "A nonempty SSE comment fills the difference")
            try #require(!prefix.contains(0x0d), "Only LF can end a line in this fixture")
            try #require(prefix.suffix(2).elementsEqual([0x0a, 0x0a]), "The blank line dispatches the matching event on byte 512")
        }
        let expected: MCPProbeOutcome = reply.fits ? .success : .failure(.responseTooLarge)
        try await attempt.requireOutcome(expected)
        try assertInitialize(try #require(server.requests.first), endpoint: "/probe?draft=1")
        if reply.fits {
            try assertNotification(try #require(server.requests.last))
            #expect(server.requests.count == 2)
            if reply == .streamAtLimit {
                let stream = try #require(server.peers.value.first)
                #expect(!stream.fixtureSentEOF.value)
            }
        } else {
            #expect(server.requests.count == 1)
        }
    }

    private func probe(
        _ server: MCPLoopbackHTTP,
        endpoint: String = "/probe?draft=1",
        tester: MCPServerConnectionTester = MCPServerConnectionTester(timeout: .seconds(3))
    ) async throws -> MCPProbeAttempt {
        let url = try await server.url(endpoint)
        return MCPProbeAttempt(tester, .http(url: url, headers: ["Authorization": Self.authorization]))
    }

    private func assertInitialize(_ request: MCPHTTPRequest, endpoint: String) throws {
        #expect(request.method == "POST")
        #expect(request.endpoint == endpoint)
        #expect(request.headers["authorization"] == Self.authorization)
        #expect(request.headers["mcp-session-id"] == nil)
        #expect(request.headers["mcp-protocol-version"] == nil)
        #expect(request.headers["content-type"]?.hasPrefix("application/json") == true)
        let accept = try #require(request.headers["accept"])
        let media = Set(accept.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        #expect(media == ["application/json", "text/event-stream"])
        let json = try #require(request.json)
        let id = try #require(json["id"] as? String)
        #expect(!id.isEmpty)
        #expect(json["jsonrpc"] as? String == "2.0")
        #expect(json["method"] as? String == "initialize")
        let parameters = try #require(json["params"] as? [String: Any])
        let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
        let version = try #require(parameters["protocolVersion"] as? String)
        #expect(versions.contains(version))
        let capabilities = try #require(parameters["capabilities"] as? [String: Any])
        #expect(capabilities.isEmpty)
        let client = try #require(parameters["clientInfo"] as? [String: Any])
        #expect((client["name"] as? String)?.isEmpty == false)
        #expect((client["version"] as? String)?.isEmpty == false)
    }

    private func assertNotification(
        _ request: MCPHTTPRequest,
        session: String? = nil,
        endpoint: String = "/probe?draft=1",
        version: String = negotiatedVersion
    ) throws {
        #expect(request.method == "POST")
        #expect(request.endpoint == endpoint)
        #expect(request.headers["authorization"] == Self.authorization)
        #expect(request.headers["mcp-protocol-version"] == version)
        #expect(request.headers["mcp-session-id"] == session)
        let json = try #require(request.json)
        #expect(json["jsonrpc"] as? String == "2.0")
        #expect(json["method"] as? String == "notifications/initialized")
        #expect(!json.keys.contains("id"))
    }

    private static let unrelatedNotification = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"before initialize reply"}}"#

    private static func initializeResult(version: String = negotiatedVersion, name: String = "Fixture") -> String {
        #"{"protocolVersion":"\#(version)","capabilities":{},"serverInfo":{"name":"\#(name)","version":"fixture-1"}}"#
    }

    private static func respondToHealthyProbe(_ request: MCPHTTPRequest, _ peer: MCPHTTPPeer) {
        if request.rpcMethod == "initialize", let id = request.encodedID {
            peer.reply(200, headers: ["Content-Type": "application/json"], body: InitializeReply.valid.body(for: id))
        } else {
            peer.reply(202)
        }
    }

    private static func splitStream(_ stream: String) -> [Data] {
        // Each CR and its LF are in separate HTTP chunks, as are the two UTF-8 bytes of é.
        let data = Data(stream.utf8)
        var chunks: [Data] = []
        var start = data.startIndex
        for index in data.indices where data[index] == 13 || data[index] == 0xc3 {
            let end = data.index(after: index)
            chunks.append(data.subdata(in: start..<end))
            start = end
        }
        if start < data.endIndex { chunks.append(data.subdata(in: start..<data.endIndex)) }
        return chunks
    }
}

nonisolated enum MCPProbeOutcome: Equatable, Sendable {
    case success
    case failure(MCPConnectionTestFailure)
}

nonisolated final class MCPFixtureValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) { storage = initial }

    var value: Value { lock.withLock { storage } }

    func update<T>(_ edit: (inout Value) -> T) -> T { lock.withLock { edit(&storage) } }
}

nonisolated struct MCPProbeAttempt: Sendable {
    let outcome: MCPFixtureValue<MCPProbeOutcome?>
    private let task: Task<Void, Never>

    init(_ tester: MCPServerConnectionTester, _ configuration: MCPConnectionTestConfiguration) {
        let observed = MCPFixtureValue<MCPProbeOutcome?>(nil)
        outcome = observed
        task = Task {
            let result: MCPProbeOutcome = switch await tester.test(configuration) {
            case .success: .success
            case .failure(let failure): .failure(failure)
            }
            observed.update { $0 = result }
        }
    }

    func cancel() { task.cancel() }

    func requireOutcome(_ expected: MCPProbeOutcome, within timeout: Duration = .seconds(5)) async throws {
        try await requireCompletion(within: timeout)
        try #require(outcome.value == expected)
    }

    func requireOutcome(oneOf expected: [MCPProbeOutcome], within timeout: Duration = .seconds(5)) async throws {
        try await requireCompletion(within: timeout)
        let actual = try #require(outcome.value)
        try #require(expected.contains(actual))
    }

    private func requireCompletion(within timeout: Duration) async throws {
        let completed = await probeEventually(within: timeout) { outcome.value != nil }
        try #require(completed, "the production attempt must settle within the fixture budget")
    }

    func requireEntry(_ message: String, seen: () -> Bool) async throws {
        _ = await probeEventually { seen() || outcome.value != nil }
        let entered = seen()
        let earlyOutcome = entered ? nil : outcome.value
        try #require(earlyOutcome == nil, "\(message), but the probe finished before entering the gate")
        try #require(entered, "\(message)")
    }
}

nonisolated func probeEventually(within timeout: Duration = .seconds(4), _ predicate: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !predicate() && clock.now < deadline {
        do { try await clock.sleep(for: .milliseconds(10)) } catch { return false }
    }
    return predicate()
}

private nonisolated struct MCPHTTPRequest: Sendable {
    let method: String
    let endpoint: String
    let headers: [String: String]
    let body: Data

    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
    var rpcMethod: String? { json?["method"] as? String }
    var offeredVersion: String? { (json?["params"] as? [String: Any])?["protocolVersion"] as? String }

    var encodedID: String? {
        guard let id = json?["id"] as? String, let bytes = try? JSONEncoder().encode(id) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    init?(_ data: Data) {
        guard let separation = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<separation.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let fields = lines.first?.split(separator: " "), fields.count == 3,
              let method = fields.first, let endpoint = fields.dropFirst().first else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = pair.first, pair.count == 2, let value = pair.last else { return nil }
            headers[name.lowercased()] = value.trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap(Int.init) ?? 0
        let remaining = data[separation.upperBound...]
        guard length >= 0, remaining.count >= length else { return nil }
        self.method = String(method)
        self.endpoint = String(endpoint)
        self.headers = headers
        body = Data(remaining.prefix(length))
    }
}

private nonisolated final class MCPLoopbackHTTP: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "MCP probe HTTP fixture")
    private let port = MCPFixtureValue<UInt16?>(nil)
    private let stopped = MCPFixtureValue(false)
    private let recorded = MCPFixtureValue<[MCPHTTPRequest]>([])
    let peers = MCPFixtureValue<[MCPHTTPPeer]>([])
    var requests: [MCPHTTPRequest] { recorded.value }

    init(handle: @escaping @Sendable (MCPHTTPRequest, MCPHTTPPeer) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.includePeerToPeer = false
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            port.update { $0 = self.listener.port?.rawValue }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !stopped.value else {
                connection.cancel()
                return
            }
            let peer = MCPHTTPPeer(connection, queue: queue)
            peers.update { $0.append(peer) }
            peer.receiveRequest { [weak self, weak peer] request in
                guard let self, let peer else { return }
                recorded.update { $0.append(request) }
                handle(request, peer)
            }
        }
        listener.start(queue: queue)
    }

    func url(_ endpoint: String) async throws -> URL {
        let ready = await probeEventually { port.value != nil }
        try #require(ready, "the fixture must bind an ephemeral IPv4 loopback port")
        let port = try #require(port.value)
        return try #require(URL(string: "http://127.0.0.1:\(port)\(endpoint)"))
    }

    func stop() {
        queue.sync {
            stopped.update { $0 = true }
            listener.cancel()
            peers.value.forEach { $0.close() }
        }
    }
}

private nonisolated final class MCPHTTPPeer: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    let clientDisconnected = MCPFixtureValue(false)
    let fixtureSentEOF = MCPFixtureValue(false)
    let writtenStreamChunks = MCPFixtureValue(0)

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        connection.start(queue: queue)
    }

    func receiveRequest(_ accumulated: Data = Data(), handler: @escaping @Sendable (MCPHTTPRequest) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] part, _, complete, error in
            guard let self else { return }
            let data = accumulated + (part ?? Data())
            if let request = MCPHTTPRequest(data) {
                if complete || error != nil {
                    clientDisconnected.update { $0 = true }
                } else {
                    watchDisconnect()
                }
                handler(request)
            } else if !complete && error == nil && data.count < 32_768 {
                receiveRequest(data, handler: handler)
            }
        }
    }

    private func watchDisconnect() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, complete, error in
            guard let self else { return }
            if complete || error != nil {
                clientDisconnected.update { $0 = true }
            } else {
                watchDisconnect()
            }
        }
    }

    func reply(_ status: Int, headers: [String: String] = [:], body: String = "") {
        let payload = Data(body.utf8)
        let head = responseHead(status, headers: headers, framing: "Content-Length: \(payload.count)")
        send(head + payload, final: true)
    }

    func stream(
        _ pieces: [Data],
        finish: Bool,
        contentType: String = "text/event-stream; charset=utf-8",
        interval: DispatchTimeInterval = .milliseconds(5)
    ) {
        let head = responseHead(200, headers: ["Content-Type": contentType], framing: "Transfer-Encoding: chunked")
        send(head) { [weak self] in self?.stream(pieces[...], finish: finish, interval: interval) }
    }

    private func stream(_ pieces: ArraySlice<Data>, finish: Bool, interval: DispatchTimeInterval) {
        guard !clientDisconnected.value else { return }
        guard let piece = pieces.first else {
            if finish { finishStream() }
            return
        }
        send(Self.chunk(piece)) { [weak self] in
            guard let self else { return }
            writtenStreamChunks.update { $0 += 1 }
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                self?.stream(pieces.dropFirst(), finish: finish, interval: interval)
            }
        }
    }

    func finishStream(with last: Data? = nil) {
        let ending = Data("0\r\n\r\n".utf8)
        send((last.map(Self.chunk) ?? Data()) + ending, final: true)
    }

    func finish() {
        if !fixtureSentEOF.value { send(nil, final: true) }
    }

    func close() { connection.cancel() }

    private static func chunk(_ body: Data) -> Data {
        Data("\(String(body.count, radix: 16))\r\n".utf8) + body + Data("\r\n".utf8)
    }

    private func responseHead(_ status: Int, headers: [String: String], framing: String) -> Data {
        var head = "HTTP/1.1 \(status) Fixture\r\nConnection: close\r\n\(framing)\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        return Data((head + "\r\n").utf8)
    }

    private func send(_ data: Data?, final: Bool = false, done: (@Sendable () -> Void)? = nil) {
        if final { fixtureSentEOF.update { $0 = true } }
        connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true, completion: .contentProcessed { error in
            if error == nil { done?() }
        })
    }
}
