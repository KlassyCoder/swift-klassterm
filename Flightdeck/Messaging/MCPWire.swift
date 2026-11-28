import Foundation

/// A JSON-RPC request id, echoed with its own type (row T17): a bare JSON
/// number or a bare JSON string, never a wrapped object. Hand-written
/// `Codable`, never synthesized - the synthesized form for an enum with
/// associated values produces `{"number":7}`, not a bare `7`.
nonisolated enum JSONRPCID: Equatable, Sendable {
    case number(Int64)
    case string(String)
}

extension JSONRPCID: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        throw DecodingError.typeMismatch(
            JSONRPCID.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "a JSON-RPC id is a bare number or string")
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        }
    }
}

/// An arbitrary JSON value, decoded/encoded through `Codable` only - never
/// `JSONSerialization` (the `-1e999` crash finding this whole wire follows).
/// Used for `tools/call`'s `params.arguments`/`params._meta`, whose shape
/// this server does not fix in advance.
nonisolated enum JSONValue: Equatable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    /// `nil` unless this value is `.string`.
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// `nil` unless this value is `.object` and it carries `key`.
    subscript(key: String) -> JSONValue? {
        if case .object(let dictionary) = self { return dictionary[key] }
        return nil
    }
}

extension JSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
            return
        }
        if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        throw DecodingError.typeMismatch(
            JSONValue.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "unsupported JSON value")
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// What `MCPWire.parse` makes of one HTTP body.
nonisolated enum MCPParseOutcome: Equatable, Sendable {
    case request(id: JSONRPCID, method: String, params: Data?)
    case notification(method: String)
    case invalid(code: Int, message: String)
}

/// One HTTP answer on `/mcp`: a status and an optional JSON body.
nonisolated struct MCPHTTPResponse: Equatable, Sendable {
    let status: Int
    let body: Data?
    /// Amendment 2 (F8b): the tool offers this response carries, so a
    /// failed write can requeue them. `receive_messages` fills it.
    let offered: [PeerMessageID]

    init(status: Int, body: Data?, offered: [PeerMessageID] = []) {
        self.status = status
        self.body = body
        self.offered = offered
    }
}

/// JSON-RPC parse and encode for the stateless MCP server (plan section
/// 3.1). For a literal such as `-1e999`, `JSONSerialization` can produce an
/// `NSNumber` holding infinity for a non-finite number literal, where
/// `JSONDecoder` throws a normal, catchable error (measured, plan row M17).
nonisolated enum MCPWire {
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let fallbackProtocolVersion = "2025-06-18"
    static let toolNames = ["list_workstreams", "list_sessions", "send_message", "receive_messages", "get_usage"]

    /// Decodes one JSON-RPC 2.0 request/notification body. Unparseable JSON
    /// (trailing junk, `{}{}`, an empty body, a truncated object, a
    /// top-level batch array, a non-finite number) is `-32700` (parse
    /// error). Well-formed JSON that is not a valid request (missing/wrong
    /// `jsonrpc`, a non-string `method`) is `-32600` (invalid request). A
    /// duplicated JSON key keeps its first value (M17) - harmless, since the
    /// token authenticates, not the body.
    static func parse(_ body: Data) -> MCPParseOutcome {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: body) else {
            return .invalid(code: -32700, message: "Parse error")
        }
        guard envelope.jsonrpcIsExactly2 else {
            return .invalid(code: -32600, message: "Invalid Request")
        }
        guard envelope.methodPresent, let method = envelope.method else {
            return .invalid(code: -32600, message: "Invalid Request")
        }
        guard envelope.idPresent else {
            return .notification(method: method)
        }
        guard let id = envelope.id else {
            return .invalid(code: -32600, message: "Invalid Request")
        }
        let paramsData = envelope.params.flatMap { try? JSONEncoder().encode($0) }
        return .request(id: id, method: method, params: paramsData)
    }

    /// Echoes `requested` when it is one of `supportedProtocolVersions`;
    /// otherwise (including `nil`) answers `fallbackProtocolVersion`.
    static func negotiatedProtocolVersion(requested: String?) -> String {
        guard let requested, supportedProtocolVersions.contains(requested) else {
            return fallbackProtocolVersion
        }
        return requested
    }

    /// `{"jsonrpc":"2.0","id":<id>,"result":<resultJSON>}`, HTTP 200.
    /// Amendment 2 (F8b): `offered` names the tool offers this response
    /// carries, defaulted to `[]` for every tool but `receive_messages`.
    static func resultResponse(id: JSONRPCID, resultJSON: Data, offered: [PeerMessageID] = []) -> MCPHTTPResponse {
        guard let resultValue = try? JSONDecoder().decode(JSONValue.self, from: resultJSON) else {
            return MCPHTTPResponse(status: 200, body: nil)
        }
        let body = try? JSONEncoder().encode(ResultEnvelope(id: id, result: resultValue))
        return MCPHTTPResponse(status: 200, body: body, offered: offered)
    }

    /// `{"jsonrpc":"2.0","id":<id or null>,"error":{"code":...,"message":...}}`,
    /// at the given HTTP status. `id: nil` is rendered as an explicit
    /// `"id":null`, never omitted (row T7) - hand-written `encode(to:)`,
    /// since the synthesized form for an `Optional` stored property calls
    /// `encodeIfPresent`, which OMITS the key on `nil` rather than writing
    /// `null`.
    static func errorResponse(id: JSONRPCID?, code: Int, message: String, httpStatus: Int) -> MCPHTTPResponse {
        let body = try? JSONEncoder().encode(ErrorEnvelope(id: id, code: code, message: message))
        return MCPHTTPResponse(status: httpStatus, body: body)
    }

    private struct ResultEnvelope: Encodable {
        let id: JSONRPCID
        let result: JSONValue

        enum CodingKeys: String, CodingKey { case jsonrpc, id, result }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("2.0", forKey: .jsonrpc)
            try container.encode(id, forKey: .id)
            try container.encode(result, forKey: .result)
        }
    }

    private struct ErrorEnvelope: Encodable {
        let id: JSONRPCID?
        let code: Int
        let message: String

        enum CodingKeys: String, CodingKey { case jsonrpc, id, error }
        enum ErrorKeys: String, CodingKey { case code, message }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("2.0", forKey: .jsonrpc)
            if let id {
                try container.encode(id, forKey: .id)
            } else {
                try container.encodeNil(forKey: .id)
            }
            var errorContainer = container.nestedContainer(keyedBy: ErrorKeys.self, forKey: .error)
            try errorContainer.encode(code, forKey: .code)
            try errorContainer.encode(message, forKey: .message)
        }
    }

    /// A tolerant top-level parse: every field is captured as "present and
    /// well-typed" or not, never letting one field's wrong type throw away
    /// the whole envelope (the same tolerance `HookEvent`'s hand-written
    /// decoder uses) - only a body that fails to parse as a JSON object at
    /// all reaches the caller's `-32700` branch.
    private struct Envelope: Decodable {
        enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }

        let jsonrpcIsExactly2: Bool
        let methodPresent: Bool
        let method: String?
        let idPresent: Bool
        let id: JSONRPCID?
        let params: JSONValue?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let jsonrpc = try? container.decode(String.self, forKey: .jsonrpc) {
                jsonrpcIsExactly2 = jsonrpc == "2.0"
            } else {
                jsonrpcIsExactly2 = false
            }
            methodPresent = container.contains(.method)
            method = try? container.decode(String.self, forKey: .method)
            idPresent = container.contains(.id)
            id = try? container.decode(JSONRPCID.self, forKey: .id)
            params = container.contains(.params) ? try? container.decode(JSONValue.self, forKey: .params) : nil
        }
    }
}
