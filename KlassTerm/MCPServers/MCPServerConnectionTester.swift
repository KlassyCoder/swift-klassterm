import Foundation

nonisolated enum MCPConnectionTestConfiguration: Sendable {
    case http(url: URL, headers: [String: String])
    case stdio(command: String, arguments: [String], environment: [String: String], workingDirectory: URL)

    static let probeOwnedHTTPHeaders: Set<String> = [
        "accept", "connection", "content-length", "content-type", "expect", "host",
        "keep-alive", "mcp-protocol-version", "mcp-session-id", "proxy-authorization", "proxy-connection",
        "te", "trailer", "transfer-encoding", "upgrade",
    ]

    static func canSendHTTPHeaderValue(_ value: String) -> Bool {
        let bytes = value.utf8
        guard let first = bytes.first, let last = bytes.last,
              first != 0x20, last != 0x20
        else { return false }
        return bytes.allSatisfy { (0x20...0x7E).contains($0) }
    }
}

nonisolated enum MCPConnectionTestFailure: Error, Equatable, Sendable {
    case invalidConfiguration
    case unsupportedHTTPHeaderValue
    case missingCredential
    case credentialDestinationChanged
    case settingsChanged
    case launchFailed
    case unreachable
    case authenticationRequired
    case redirectRefused
    case protocolError
    case unsupportedVersion
    case responseTooLarge
    case timedOut
    case cancelled
    case cleanupFailed
}

nonisolated enum MCPConnectionTestStatus: Equatable, Sendable {
    case idle
    case testing
    case connected
    case failed(MCPConnectionTestFailure)

    var message: String? {
        switch self {
        case .idle: return nil
        case .testing: return "Testing connection"
        case .connected: return "Connection successful"
        case .failed(.invalidConfiguration): return "Check the connection fields and try again."
        case .failed(.unsupportedHTTPHeaderValue): return "Use printable ASCII in HTTP header values, with spaces only between characters."
        case .failed(.missingCredential): return "Enter the missing secure value and try again."
        case .failed(.credentialDestinationChanged): return "Re-enter the secure values to test this destination."
        case .failed(.settingsChanged): return "The saved settings changed. Reopen the editor to test them."
        case .failed(.launchFailed): return "Could not start the server. Check the command and environment."
        case .failed(.unreachable): return "Could not reach the server. Check the endpoint and server availability."
        case .failed(.authenticationRequired): return "The server refused authentication. Check the configured credentials."
        case .failed(.redirectRefused): return "The endpoint redirected. Enter the final endpoint to test it."
        case .failed(.protocolError): return "The server did not complete MCP initialization."
        case .failed(.unsupportedVersion): return "The server uses an unsupported MCP protocol version."
        case .failed(.responseTooLarge): return "The server response exceeded the connection test limit."
        case .failed(.timedOut): return "The connection test timed out."
        case .failed(.cancelled): return "Connection test cancelled."
        case .failed(.cleanupFailed): return "Could not stop the server cleanly after the connection test."
        }
    }
}

nonisolated protocol MCPServerConnectionTesting: Sendable {
    func test(_ configuration: MCPConnectionTestConfiguration) async -> Result<Void, MCPConnectionTestFailure>
}

nonisolated struct MCPServerConnectionTester: MCPServerConnectionTesting {
    private let timeout: Duration
    private let responseByteLimit: Int
    private let terminationGrace: Duration

    init(timeout: Duration = .seconds(10), responseByteLimit: Int = 65_536, terminationGrace: Duration = .milliseconds(250)) {
        self.timeout = timeout
        self.responseByteLimit = responseByteLimit
        self.terminationGrace = terminationGrace
    }

    func test(_ configuration: MCPConnectionTestConfiguration) async -> Result<Void, MCPConnectionTestFailure> {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        do {
            try Task.checkCancellation()
            let handshake = try MCPProbeHandshake()
            switch configuration {
            case .http(let url, let headers):
                let connection = try MCPHTTPConnection(url: url, headers: headers)
                try await connection.run(handshake, deadline: deadline, byteLimit: responseByteLimit)
            case .stdio(let command, let arguments, let environment, let directory):
                try await MCPStdioConnection.run(
                    command: command, arguments: arguments, environment: environment, directory: directory,
                    handshake: handshake, deadline: deadline, byteLimit: responseByteLimit, grace: terminationGrace
                )
            }
            try Task.checkCancellation()
            return .success(())
        } catch {
            if Task.isCancelled || error is CancellationError {
                return .failure(.cancelled)
            }
            if let failure = error as? MCPConnectionTestFailure {
                return .failure(failure)
            }
            return .failure(.unreachable)
        }
    }
}

nonisolated struct MCPProbeHandshake: Sendable {
    private let id: JSONRPCID
    let initialize: Data
    let initialized: Data

    init() throws {
        let requestID = UUID().uuidString
        id = .string(requestID)
        let encoder = JSONEncoder()
        initialize = try encoder.encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .string(requestID),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string(MCPWire.supportedProtocolVersions[0]),
                "capabilities": .object([:]),
                "clientInfo": .object([
                    "name": .string("KlassTerm"),
                    "version": .string(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"),
                ]),
            ]),
        ]))
        initialized = try encoder.encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized"),
        ]))
    }

    /// Returns nil only for a well-formed unrelated message. A matching RPC
    /// error and malformed messages end the handshake even on a live stream.
    func negotiatedVersion(in message: Data, allowsStdioVersion: Bool = false) throws -> String? {
        guard String(data: message, encoding: .utf8) != nil,
              !Self.hasTrailingComma(message),
              let envelope = try? JSONDecoder().decode(ResponseEnvelope.self, from: message),
              envelope.jsonrpc == "2.0"
        else { throw MCPConnectionTestFailure.protocolError }

        if let method = envelope.method {
            guard !method.isEmpty, envelope.result == nil, envelope.error == nil else {
                throw MCPConnectionTestFailure.protocolError
            }
            if let params = envelope.params {
                switch params {
                case .object, .array: break
                default: throw MCPConnectionTestFailure.protocolError
                }
            }
            return nil
        }

        guard let responseID = envelope.id, envelope.params == nil,
              (envelope.result != nil) != (envelope.error != nil)
        else { throw MCPConnectionTestFailure.protocolError }

        if let result = envelope.result {
            guard result != .null else { throw MCPConnectionTestFailure.protocolError }
        } else {
            guard case .object(let fields) = envelope.error,
                  case .number(let code) = fields["code"], Int64(exactly: code) != nil,
                  case .string = fields["message"]
            else { throw MCPConnectionTestFailure.protocolError }
        }

        guard responseID == id else { return nil }
        guard case .object(let result) = envelope.result,
              case .string(let version) = result["protocolVersion"],
              case .object = result["capabilities"],
              case .object(let server) = result["serverInfo"],
              case .string = server["name"], case .string = server["version"]
        else { throw MCPConnectionTestFailure.protocolError }

        guard MCPWire.supportedProtocolVersions.contains(version) || (allowsStdioVersion && version == "2024-11-05") else {
            throw MCPConnectionTestFailure.unsupportedVersion
        }
        return version
    }

    // Foundation accepts a comma before a closing JSON delimiter. Check
    // that extension outside strings before asking the decoder for types.
    private static func hasTrailingComma(_ message: Data) -> Bool {
        var inString = false
        var escaped = false
        var afterComma = false
        for byte in message {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5c {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
            } else {
                switch byte {
                case 0x09, 0x0a, 0x0d, 0x20: continue
                case 0x5d, 0x7d:
                    if afterComma { return true }
                default: break
                }
                afterComma = byte == 0x2c
                inString = byte == 0x22
            }
        }
        return false
    }

    private struct ResponseEnvelope: Decodable {
        private enum Field: String, CodingKey { case jsonrpc, id, method, result, error, params }

        let jsonrpc: String
        let id: JSONRPCID?
        let method: String?
        let result: JSONValue?
        let error: JSONValue?
        let params: JSONValue?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            jsonrpc = try fields.decode(String.self, forKey: .jsonrpc)
            id = fields.contains(.id) ? try fields.decode(JSONRPCID.self, forKey: .id) : nil
            method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
            result = fields.contains(.result) ? try fields.decode(JSONValue.self, forKey: .result) : nil
            error = fields.contains(.error) ? try fields.decode(JSONValue.self, forKey: .error) : nil
            params = fields.contains(.params) ? try fields.decode(JSONValue.self, forKey: .params) : nil
        }
    }
}

nonisolated struct MCPProbeResponseBudget: Sendable {
    private(set) var remaining: Int

    init(_ limit: Int) { remaining = limit }

    mutating func consumeByte() throws {
        guard remaining > 0 else { throw MCPConnectionTestFailure.responseTooLarge }
        remaining -= 1
    }
}

private nonisolated struct MCPHTTPConnection: Sendable {
    private let session: URLSession
    private let request: URLRequest

    init(url: URL, headers: [String: String]) throws {
        guard let endpoint = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = endpoint.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = endpoint.host, !host.isEmpty,
              endpoint.user == nil, endpoint.password == nil
        else { throw MCPConnectionTestFailure.invalidConfiguration }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        var names: Set<String> = []
        for (name, value) in headers {
            let lowercased = name.lowercased()
            guard MCPServerValidation.isValidHeaderName(name), names.insert(lowercased).inserted,
                  !MCPConnectionTestConfiguration.probeOwnedHTTPHeaders.contains(lowercased)
            else { throw MCPConnectionTestFailure.invalidConfiguration }
            guard MCPConnectionTestConfiguration.canSendHTTPHeaderValue(value) else {
                throw MCPConnectionTestFailure.unsupportedHTTPHeaderValue
            }
            guard MCPServerValidation.validateEntryValue(value, name: name, kind: .header) == nil else {
                throw MCPConnectionTestFailure.invalidConfiguration
            }
            request.setValue(value, forHTTPHeaderField: name)
            guard request.value(forHTTPHeaderField: name)?.utf8.elementsEqual(value.utf8) == true else {
                throw MCPConnectionTestFailure.invalidConfiguration
            }
        }
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        self.request = request

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: MCPHTTPProbeDelegate(), delegateQueue: nil)
    }

    func run(_ handshake: MCPProbeHandshake, deadline: ContinuousClock.Instant, byteLimit: Int) async throws {
        defer { session.invalidateAndCancel() }
        let initialization: (NegotiatedSession, MCPProbeResponseBudget)
        do {
            initialization = try await before(deadline) {
                var budget = MCPProbeResponseBudget(byteLimit)
                let negotiated = try await readInitialize(handshake, budget: &budget)
                return (negotiated, budget)
            }
        } catch let failure as InitializeFailure {
            // Use the HTTP compatibility version until negotiation succeeds.
            await endSession(failure.sessionID, protocolVersion: "2025-03-26", deadline: deadline)
            throw failure.primary
        }
        let (negotiated, budget) = initialization

        do {
            try await before(deadline) {
                try await notifyInitialized(handshake, negotiated: negotiated, budget: budget)
            }
        } catch {
            await endSession(negotiated.sessionID, protocolVersion: negotiated.version, deadline: deadline)
            throw error
        }
        await endSession(negotiated.sessionID, protocolVersion: negotiated.version, deadline: deadline)
    }

    private func endSession(_ sessionID: String?, protocolVersion: String, deadline: ContinuousClock.Instant) async {
        let now = ContinuousClock.now
        guard let sessionID, !Task.isCancelled, now < deadline else { return }
        let cleanupDeadline = min(deadline, now.advanced(by: .seconds(1)))
        _ = try? await before(cleanupDeadline) {
            let cleanup = lifecycleRequest(method: "DELETE", protocolVersion: protocolVersion, sessionID: sessionID)
            let (bytes, _) = try await session.bytes(for: cleanup)
            bytes.task.cancel()
        }
    }

    private func notifyInitialized(
        _ handshake: MCPProbeHandshake,
        negotiated: NegotiatedSession,
        budget: MCPProbeResponseBudget
    ) async throws {
        var budget = budget
        var notice = lifecycleRequest(method: "POST", protocolVersion: negotiated.version, sessionID: negotiated.sessionID)
        notice.httpBody = handshake.initialized
        notice.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (bytes, response) = try await session.bytes(for: notice)
        defer { bytes.task.cancel() }
        let reply = try checkedResponse(response)
        guard reply.statusCode == 202 else { throw MCPConnectionTestFailure.protocolError }
        for try await _ in bytes {
            try budget.consumeByte()
            throw MCPConnectionTestFailure.protocolError
        }
    }

    private struct NegotiatedSession: Sendable {
        let version: String
        let sessionID: String?
    }

    private struct InitializeFailure: Error {
        let primary: any Error
        let sessionID: String
    }

    private func readInitialize(_ handshake: MCPProbeHandshake, budget: inout MCPProbeResponseBudget) async throws -> NegotiatedSession {
        var initialize = request
        initialize.httpMethod = "POST"
        initialize.httpBody = handshake.initialize
        initialize.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (bytes, response) = try await session.bytes(for: initialize)
        defer { bytes.task.cancel() }
        let reply = try checkedResponse(response)
        guard reply.statusCode == 200 else { throw MCPConnectionTestFailure.protocolError }

        let sessionID = reply.value(forHTTPHeaderField: "MCP-Session-Id")
        if let sessionID, sessionID.isEmpty || !sessionID.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) {
            throw MCPConnectionTestFailure.protocolError
        }

        do {
            let mediaType = reply.mimeType?.lowercased()
            if mediaType == "text/event-stream" {
                var events = MCPProbeEventStream()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    try budget.consumeByte()
                    if let data = try events.consume(byte), let version = try handshake.negotiatedVersion(in: data) {
                        return NegotiatedSession(version: version, sessionID: sessionID)
                    }
                }
            } else if mediaType == "application/json" {
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    try budget.consumeByte()
                    data.append(byte)
                }
                if let version = try handshake.negotiatedVersion(in: data) {
                    return NegotiatedSession(version: version, sessionID: sessionID)
                }
            }
            throw MCPConnectionTestFailure.protocolError
        } catch {
            guard let sessionID else { throw error }
            throw InitializeFailure(primary: error, sessionID: sessionID)
        }
    }

    private func lifecycleRequest(method: String, protocolVersion: String, sessionID: String?) -> URLRequest {
        var followUp = request
        followUp.httpMethod = method
        followUp.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        followUp.setValue(sessionID, forHTTPHeaderField: "MCP-Session-Id")
        return followUp
    }

    private func checkedResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let reply = response as? HTTPURLResponse else { throw MCPConnectionTestFailure.protocolError }
        switch reply.statusCode {
        case 401, 403, 407: throw MCPConnectionTestFailure.authenticationRequired
        case 300...399: throw MCPConnectionTestFailure.redirectRefused
        default: return reply
        }
    }

    private func before<Value: Sendable>(
        _ deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw MCPConnectionTestFailure.timedOut }
        return try await withTaskCancellationHandler {
            do {
                return try await withThrowingTaskGroup(of: Value.self) { group in
                    group.addTask {
                        try Task.checkCancellation()
                        guard ContinuousClock.now < deadline else { throw MCPConnectionTestFailure.timedOut }
                        let result = try await operation()
                        guard ContinuousClock.now < deadline else { throw MCPConnectionTestFailure.timedOut }
                        return result
                    }
                    group.addTask {
                        try await ContinuousClock().sleep(until: deadline)
                        session.invalidateAndCancel()
                        throw MCPConnectionTestFailure.timedOut
                    }
                    defer { group.cancelAll() }
                    guard let result = try await group.next() else { throw MCPConnectionTestFailure.unreachable }
                    return result
                }
            } catch {
                try Task.checkCancellation()
                if ContinuousClock.now >= deadline { throw MCPConnectionTestFailure.timedOut }
                throw error
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}

private nonisolated final class MCPHTTPProbeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServerTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServerTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}

private nonisolated struct MCPProbeEventStream {
    private var line = Data()
    private var data: String?
    private var skipLF = false
    private var firstLine = true

    mutating func consume(_ byte: UInt8) throws -> Data? {
        let followsCR = skipLF
        skipLF = byte == 0x0d
        // CR is itself a line ending. If an LF follows, it belongs to
        // the same ending and still counts when consumed by the reader.
        if skipLF || (byte == 0x0a && !followsCR) {
            return try endLine()
        }
        if byte != 0x0a { line.append(byte) }
        return nil
    }

    private mutating func endLine() throws -> Data? {
        defer {
            firstLine = false
            line.removeAll(keepingCapacity: true)
        }
        let hasBOM = firstLine && line.starts(with: [0xef, 0xbb, 0xbf])
        guard let text = String(data: hasBOM ? Data(line.dropFirst(3)) : line, encoding: .utf8) else {
            throw MCPConnectionTestFailure.protocolError
        }
        if text.isEmpty {
            defer { data = nil }
            return data.map { Data($0.utf8) }
        }
        let field = text.utf8
        if field.elementsEqual("data".utf8) || field.starts(with: "data:".utf8) {
            var value = field.dropFirst(5)
            if value.first == 0x20 { value = value.dropFirst() }
            let text = String(decoding: value, as: UTF8.self)
            if data == nil { data = text } else { data?.append("\n" + text) }
        }
        return nil
    }
}
